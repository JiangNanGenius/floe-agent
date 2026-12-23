// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.json.JSONObject

/**
 * Pairing-scoped coordinator for one project on one explicitly chosen Mac.
 *
 * Durability rules (matching 437 `MacBridgeProjectFollowUpCoordinator`):
 * - A manual continuation snapshot and its stable task ID are persisted before
 *   the first `followup.submit`; ambiguous outcomes re-query by ID first.
 * - Mac auto follow-up has its own per-project opt-in, independent of the local
 *   assistant switch. Disabling it or revoking a rule persists the revocation
 *   before any network call; reconnects flush only to the exact pinned Mac.
 * - Receipts are verified against owner, task, project, source and draft SHA-256
 *   before the app-private project IO is allowed to publish a new file.
 */
internal class PairedDraftCoordinator(
    val route: PairedDraftRoute,
    private val transport: PairedDraftTransport,
    private val store: PairedDraftStore,
    private val projectName: String,
    private val nowMillis: () -> Long = System::currentTimeMillis,
) {
    private val mutex = Mutex()
    private val revocationMutex = Mutex()

    val accountDigest: String get() = transport.accountDigest
    val expectedOwnerId: String get() = transport.expectedOwnerId

    fun hasPairing(): Boolean = transport.hasPairing()
    fun isAutoFollowUpEnabled(): Boolean = store.autoFollowUpEnabled(accountDigest)
    fun localAuthorizations(): List<PairedDraftAuthorization> = store.authorizations(accountDigest)
    fun localContinuations(): List<ContinuationSubmissionRecord> =
        store.continuations(accountDigest).filter { it.projectId == route.projectId }

    suspend fun supportsProjectFollowUp(): Boolean = transport.supportsProjectFollowUp()

    /** Verifies no other Mac holds a live grant for this project, then pins the route. */
    suspend fun open() = mutex.withLock {
        if (PairedDraftWire.canonicalUuid(route.projectId) != route.projectId) throw PairedDraftFailure.UnsafePath
        val existing = store.routes()
        for (old in existing) {
            if (old.projectId == route.projectId && old != route) {
                val rules = store.authorizations(old.accountDigest)
                if (rules.any { (!it.isRevoked || it.pendingRevocation) && it.expiresAtMillis > nowMillis() }) {
                    throw PairedDraftFailure.PreviousComputerActive
                }
            }
        }
        if (!transport.hasPairing()) throw PairedDraftFailure.Disconnected
        store.addRoute(route)
    }

    // MARK: - Manual one-time continuation (independent of auto follow-up)

    suspend fun prepareContinuation(
        sourcePath: String,
        notes: ByteArray,
        title: String? = null,
        requireConfirmation: Boolean = false,
    ): ContinuationSubmissionRecord = mutex.withLock {
        if (!PairedDraftWire.isMarkdownPath(sourcePath) || notes.isEmpty() ||
            notes.size > PairedDraftWire.MAXIMUM_NOTES_BYTES
        ) throw PairedDraftFailure.UnsafePath
        val sourceSha = PairedDraftWire.sha256Hex(notes)
        val fallback = sourcePath.substringAfterLast('/').substringBeforeLast('.')
        val cleanTitle = PairedDraftWire.sanitizedTitle(title.orEmpty(), fallback)
            ?: throw PairedDraftFailure.UnsafePath
        val reusable = store.continuations(accountDigest).firstOrNull {
            it.workspaceId == route.projectId && it.sourcePath == sourcePath &&
                it.sourceSha256 == sourceSha && it.title == cleanTitle &&
                it.requireConfirmation == requireConfirmation
        }
        if (reusable != null) return@withLock reusable

        val record = ContinuationSubmissionRecord(
            taskId = PairedDraftWire.newTaskId(),
            projectId = route.projectId,
            projectName = projectName,
            workspaceId = route.projectId,
            sourcePath = sourcePath,
            sourceSha256 = sourceSha,
            title = cleanTitle,
            requireConfirmation = requireConfirmation,
            createdAtMillis = nowMillis(),
        )
        store.writeContinuationSnapshot(accountDigest, record.taskId, notes)
        store.updateContinuations(accountDigest) { records -> records + record }
        record
    }

    suspend fun sendContinuation(record: ContinuationSubmissionRecord): PairedDraftTask {
        requireRecordScope(record)
        if (!transport.hasPairing()) throw PairedDraftFailure.Disconnected
        if (!transport.supportsProjectFollowUp()) throw PairedDraftFailure.OldVersion
        val payload = lockedPayload(record)
        return transport.submitFollowUpTask(payload)
    }

    suspend fun submitContinuation(
        sourcePath: String,
        notes: ByteArray,
        title: String? = null,
        requireConfirmation: Boolean = false,
    ): PairedDraftTask {
        val record = prepareContinuation(sourcePath, notes, title, requireConfirmation)
        return sendContinuation(record)
    }

    /**
     * Reconciles an outstanding request after an interruption or process restart.
     * Queries the Mac by the persisted task ID first; only submits (with the same
     * stable ID and verified snapshot) when the Mac proves it has no such task.
     */
    suspend fun resumeContinuation(record: ContinuationSubmissionRecord): PairedDraftTask {
        requireRecordScope(record)
        val found = transport.queryFollowUpTasks(taskId = record.taskId).firstOrNull()
        if (found != null) {
            if (found.sourcePath != record.sourcePath || found.sourceSha256 != record.sourceSha256 ||
                found.source.isProactive
            ) throw PairedDraftFailure.Invalid
            return found
        }
        return sendContinuation(record)
    }

    private fun lockedPayload(record: ContinuationSubmissionRecord): JSONObject {
        val snapshot = store.readContinuationSnapshot(accountDigest, record.taskId)
            ?: throw PairedDraftFailure.SourceChanged
        if (PairedDraftWire.sha256Hex(snapshot) != record.sourceSha256) throw PairedDraftFailure.SourceChanged
        return PairedDraftWire.submitRequest(
            taskId = record.taskId, projectId = record.projectId,
            sourcePath = record.sourcePath, notes = snapshot,
            title = record.title, requireConfirmation = record.requireConfirmation,
        )
    }

    private fun requireRecordScope(record: ContinuationSubmissionRecord) {
        if (record.projectId != route.projectId || record.workspaceId != route.projectId) {
            throw PairedDraftFailure.Invalid
        }
    }

    // MARK: - Query, confirm, cancel and verified receipt save

    suspend fun refreshTasks(proactiveOnly: Boolean = false): List<PairedDraftTask> {
        flushPendingRevocations()
        return transport.queryFollowUpTasks(proactiveOnly = proactiveOnly)
    }

    suspend fun confirmTask(taskId: String): PairedDraftTask {
        if (!isAutoFollowUpEnabled()) {
            val manual = localContinuations().any { it.taskId == taskId }
            if (!manual) {
                val remote = transport.queryFollowUpTasks(taskId = taskId).firstOrNull()
                    ?: throw PairedDraftFailure.Invalid
                if (remote.source.isProactive) throw PairedDraftFailure.ProactiveDisabled
            }
        }
        return transport.confirmFollowUpTask(taskId)
    }

    suspend fun cancelTask(taskId: String): PairedDraftTask = transport.cancelFollowUpTask(taskId)

    // Old peers expose a preview digest before confirmation. Never treat that
    // digest as authority to fetch or publish a receipt.
    private suspend fun confirmedTask(taskId: String): PairedDraftTask {
        val task = transport.queryFollowUpTasks(taskId = taskId).singleOrNull { it.id == taskId }
            ?: throw PairedDraftFailure.Invalid
        if (!task.canSave) throw PairedDraftFailure.ProjectConfirmationRequired
        return task
    }

    suspend fun receipt(taskId: String): PairedDraftReceipt {
        val task = confirmedTask(taskId)
        val receipt = transport.fetchFollowUpReceipt(taskId)
        if (!task.matchesConfirmedReceipt(receipt)) throw PairedDraftFailure.Invalid
        if (receipt.taskId != taskId || receipt.projectId != route.projectId ||
            receipt.workspaceId != route.projectId || receipt.ownerClientId != expectedOwnerId
        ) throw PairedDraftFailure.Invalid
        if (receipt.source.isProactive) {
            val knownRule = store.authorizations(accountDigest).any {
                it.ruleId == receipt.source.ruleId && it.projectId == route.projectId &&
                    it.workspaceId == route.projectId
            }
            if (!knownRule) throw PairedDraftFailure.Invalid
        } else {
            val local = localContinuations().firstOrNull { it.taskId == taskId }
            if (local != null && (local.sourcePath != receipt.sourcePath || local.sourceSha256 != receipt.sourceSha256)) {
                throw PairedDraftFailure.Invalid
            }
        }
        return receipt
    }

    /**
     * Saves an already verified receipt into the local project via the supplied
     * project IO (`ProjectFollowUpHost.pairedSave`), which re-checks [authorized]
     * on every chunk and publishes exclusively without overwriting user edits.
     */
    suspend fun saveReceiptToProject(
        receipt: PairedDraftReceipt,
        authorized: () -> Boolean,
        save: suspend (project: String, id: String, digest: String, body: ByteArray, authorized: () -> Boolean) -> String?,
    ): String {
        if (receipt.projectId != route.projectId || receipt.workspaceId != route.projectId ||
            receipt.ownerClientId != expectedOwnerId || receipt.sentExternally || receipt.executedCommand ||
            !PairedDraftWire.isMarkdownPath(receipt.sourcePath)
        ) throw PairedDraftFailure.Invalid
        val body = receipt.markdown.encodeToByteArray()
        if (body.isEmpty() || body.size > PairedDraftWire.MAXIMUM_DRAFT_BYTES ||
            PairedDraftWire.sha256Hex(body) != receipt.draftSha256
        ) throw PairedDraftFailure.Invalid
        if (!authorized() || !transport.hasPairing()) throw PairedDraftFailure.Disconnected
        if (receipt.requiresConfirmation || receipt.confirmedAtMillis == null) {
            throw PairedDraftFailure.ProjectConfirmationRequired
        }
        // Refresh the peer decision after any suspended read. The project host
        // additionally rechecks local ownership at each write boundary.
        if (!confirmedTask(receipt.taskId).matchesConfirmedReceipt(receipt)) throw PairedDraftFailure.Invalid
        if (!authorized() || !transport.hasPairing()) throw PairedDraftFailure.Disconnected
        return save(route.projectId, receipt.taskId, receipt.draftSha256, body) {
            authorized() && transport.hasPairing()
        }
            ?: throw PairedDraftFailure.SourceChanged
    }

    // MARK: - Separate Mac auto follow-up authorization

    suspend fun setAutoFollowUpEnabled(enabled: Boolean): List<String> {
        mutex.withLock {
            store.setAutoFollowUpEnabled(accountDigest, enabled)
            if (!enabled) {
                val now = nowMillis()
                store.updateAuthorizations(accountDigest) { records ->
                    records.map { record ->
                        if (!record.isRevoked || record.pendingRevocation) {
                            record.copy(
                                isRevoked = true, isPaused = true,
                                pendingRevocation = true, updatedAtMillis = now,
                            )
                        } else record
                    }
                }
            }
        }
        return flushPendingRevocations()
    }

    suspend fun authorizeProject(
        watchPath: String,
        intervalSeconds: Long,
        expiresAtMillis: Long,
        ownerLabel: String,
        confirmed: Boolean,
    ): PairedDraftAuthorization {
        if (!confirmed) throw PairedDraftFailure.ProjectConfirmationRequired
        if (!isAutoFollowUpEnabled()) throw PairedDraftFailure.ProactiveDisabled
        if (!PairedDraftWire.isSafeWatchPath(watchPath) || !PairedDraftWire.validInterval(intervalSeconds) ||
            !PairedDraftWire.validExpiry(expiresAtMillis, nowMillis())
        ) throw PairedDraftFailure.UnsafePath
        if (!transport.hasPairing()) throw PairedDraftFailure.Disconnected
        if (!transport.supportsProjectFollowUp()) throw PairedDraftFailure.OldVersion

        val intent = mutex.withLock {
            if (!isAutoFollowUpEnabled()) throw PairedDraftFailure.ProactiveDisabled
            val records = store.authorizations(accountDigest)
            val prior = records.firstOrNull {
                it.projectId == route.projectId && it.workspaceId == route.projectId && !it.isRevoked
            }
            if (prior != null) {
                if (prior.pendingRevocation) throw PairedDraftFailure.Remote("pendingRevocation")
                if (prior.watchPath != watchPath || prior.intervalSeconds != intervalSeconds) {
                    throw PairedDraftFailure.Remote("scheduleConflict")
                }
            }
            val now = nowMillis()
            val reserved = PairedDraftAuthorization(
                projectId = route.projectId,
                projectName = projectName,
                workspaceId = route.projectId,
                ruleId = prior?.ruleId ?: PairedDraftWire.newTaskId(),
                ruleVersion = (prior?.ruleVersion ?: 0L) + 1L,
                watchPath = watchPath,
                intervalSeconds = intervalSeconds,
                expiresAtMillis = expiresAtMillis,
                ownerLabel = ownerLabel,
                isPaused = false,
                isRevoked = false,
                pendingRevocation = false,
                pendingRegistration = true,
                pairingDigest = accountDigest,
                confirmedAtMillis = now,
                updatedAtMillis = now,
            )
            store.updateAuthorizations(accountDigest) { current ->
                current.filterNot { it.ruleId == reserved.ruleId } + reserved
            }
            reserved
        }

        val payload = PairedDraftWire.ruleSaveRequest(
            ruleId = intent.ruleId, version = intent.ruleVersion, projectId = route.projectId,
            ownerLabel = ownerLabel, watchPath = watchPath, intervalSeconds = intervalSeconds,
            expiresAtMillis = expiresAtMillis, isPaused = false, nowMillis = nowMillis(),
        )
        val saved = try {
            transport.saveFollowUpRule(payload)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: Throwable) {
            // Queue revocation of the exact reserved ID so a rule created before
            // a lost reply is never left active without local tracking.
            val now = nowMillis()
            store.updateAuthorizations(accountDigest) { current ->
                current.map { record ->
                    if (record.ruleId == intent.ruleId) {
                        record.copy(
                            pendingRegistration = false, isRevoked = true,
                            isPaused = true, pendingRevocation = true, updatedAtMillis = now,
                        )
                    } else record
                }
            }
            try {
                flushPendingRevocations()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                // The durable revocation outbox remains for the next reconnect.
            }
            throw failure
        }

        val switchedOff = !isAutoFollowUpEnabled()
        var revokeCancellation: CancellationException? = null
        if (switchedOff) {
            try {
                transport.revokeFollowUpRule(saved.id, saved.version)
            } catch (cancelled: CancellationException) {
                revokeCancellation = cancelled
            } catch (_: Exception) {
                // Persisted below with pendingRevocation = true for reconnect.
            }
        }
        val now = nowMillis()
        val settled = mutex.withLock {
            val latest = store.authorizations(accountDigest)
            val revokedDuringSave = latest.firstOrNull { it.ruleId == intent.ruleId }?.isRevoked == true
            val revoked = switchedOff || revokedDuringSave || saved.isRevoked
            val record = intent.copy(
                ruleVersion = if (switchedOff) saved.version + 1 else saved.version,
                isPaused = switchedOff || revokedDuringSave || saved.isPaused,
                isRevoked = revoked,
                pendingRevocation = revoked,
                pendingRegistration = false,
                updatedAtMillis = now,
            )
            store.updateAuthorizations(accountDigest) { current ->
                current.filterNot { it.ruleId == intent.ruleId } + record
            }
            record
        }
        if (revokeCancellation != null) throw revokeCancellation
        return settled
    }

    suspend fun setRulePaused(authorization: PairedDraftAuthorization, paused: Boolean): PairedDraftRule {
        requireGrantScope(authorization)
        if (!paused) {
            if (!isAutoFollowUpEnabled()) throw PairedDraftFailure.ProactiveDisabled
            if (authorization.isRevoked || authorization.pendingRevocation) throw PairedDraftFailure.ProactiveDisabled
            if (authorization.expiresAtMillis <= nowMillis()) throw PairedDraftFailure.UnsafePath
        }
        val saved = transport.pauseFollowUpRule(
            ruleId = authorization.ruleId,
            version = authorization.ruleVersion + 1,
            paused = paused,
        )
        store.updateAuthorizations(accountDigest) { records ->
            records.map { record ->
                if (record.ruleId == authorization.ruleId && record.projectId == authorization.projectId &&
                    record.workspaceId == authorization.workspaceId
                ) {
                    record.copy(
                        ruleVersion = saved.version, isPaused = saved.isPaused,
                        updatedAtMillis = nowMillis(),
                    )
                } else record
            }
        }
        return saved
    }

    suspend fun revokeProjectRule(authorization: PairedDraftAuthorization): List<String> {
        requireGrantScope(authorization)
        mutex.withLock {
            store.updateAuthorizations(accountDigest) { records ->
                records.map { record ->
                    if (record.ruleId == authorization.ruleId && record.projectId == authorization.projectId &&
                        record.workspaceId == authorization.workspaceId
                    ) {
                        record.copy(
                            isRevoked = true, isPaused = true,
                            pendingRevocation = true, updatedAtMillis = nowMillis(),
                        )
                    } else record
                }
            }
        }
        return flushPendingRevocations()
    }

    private fun requireGrantScope(authorization: PairedDraftAuthorization) {
        if (authorization.projectId != route.projectId || authorization.workspaceId != route.projectId ||
            authorization.pairingDigest != accountDigest
        ) throw PairedDraftFailure.Invalid
    }

    /**
     * Flushes durable revocations only to this exact Mac identity and project.
     * Never acquires [mutex], so callers holding [mutex] cannot deadlock with a
     * concurrent flush re-reading the store after network suspension.
     */
    suspend fun flushPendingRevocations(): List<String> = revocationMutex.withLock {
        val pending = store.authorizations(accountDigest).filter { it.pendingRevocation }
        if (pending.isEmpty()) return emptyList()
        if (!transport.hasPairing()) return pending.map { it.ruleId }
        val supported = try {
            transport.supportsProjectFollowUp()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            false
        }
        if (!supported) return pending.map { it.ruleId }

        val settled = HashSet<String>()
        for (item in pending) {
            if (item.pairingDigest != accountDigest) continue
            val remoteRules = try {
                transport.listFollowUpRules()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                continue
            }
            val remote = remoteRules.firstOrNull { it.id == item.ruleId }
            val revoked = try {
                if (remote != null) {
                    if (remote.projectId != item.projectId || remote.workspaceId != item.workspaceId) continue
                    remote.isRevoked || transport.revokeFollowUpRule(remote.id, maxOf(remote.version, item.ruleVersion))
                } else {
                    // Idempotent acknowledgement for an already-absent exact rule.
                    transport.revokeFollowUpRule(item.ruleId, item.ruleVersion)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                false
            }
            if (revoked) settled.add(item.ruleId)
        }
        if (settled.isEmpty()) return pending.map { it.ruleId }
        store.updateAuthorizations(accountDigest) { latest ->
            val now = nowMillis()
            latest.map { record ->
                if (record.pendingRevocation && record.isRevoked && record.ruleId in settled) {
                    record.copy(pendingRevocation = false, updatedAtMillis = now)
                } else record
            }
        }.filter { it.pendingRevocation }.map { it.ruleId }
    }
}
