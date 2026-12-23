// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

internal enum class PairedDraftAvailability {
    LOADING,
    READY,
    SUPPORT_UNCONFIRMED,
    REQUIRES_PEER_UPDATE,
    REQUIRES_HOST_AUTHORIZATION,
    PREVIOUS_COMPUTER_ACTIVE,
    UNPAIRED,
    FAILED,
}

internal sealed interface PairedDraftNotice {
    data object Sent : PairedDraftNotice
    data object UnconfirmedSubmit : PairedDraftNotice
    data object Confirmed : PairedDraftNotice
    data object Cancelled : PairedDraftNotice
    data class Saved(val fileName: String) : PairedDraftNotice
    data object RuleSaved : PairedDraftNotice
    data object RevocationSettled : PairedDraftNotice
    data object RevocationPending : PairedDraftNotice
    data class Failed(val failure: PairedDraftFailure) : PairedDraftNotice
}

internal data class PairedDraftUiState(
    val availability: PairedDraftAvailability = PairedDraftAvailability.LOADING,
    val busy: Boolean = false,
    val autoEnabled: Boolean = false,
    val pendingRevocationCount: Int = 0,
    val rules: List<PairedDraftAuthorization> = emptyList(),
    val tasks: List<PairedDraftTask> = emptyList(),
    val outstanding: List<ContinuationSubmissionRecord> = emptyList(),
    val sources: List<String>? = null,
    val notice: PairedDraftNotice? = null,
)

/**
 * Foreground-only controller for one `(project, localDevice, Mac)` route.
 *
 * Polling re-reads actual Mac state only while visible and resumed. Mutations
 * are sent at most once per user gesture; a disconnect during a mutation
 * reconciles with a read-only refresh and surfaces an explicit notice instead
 * of blindly replaying the write.
 */
internal class PairedDraftController(
    private val gateway: PairedDraftGateway,
    private val store: PairedDraftStore,
    val route: PairedDraftRoute,
    projectName: String,
    private val scope: CoroutineScope,
    private val pollIntervalMillis: Long = 4_000L,
) {
    private val transport = PairedDraftTransport(
        gateway = gateway,
        peerId = route.remotePeerId,
        projectId = route.projectId,
        localId = route.localId,
        canRegisterAuto = { store.autoFollowUpEnabled(route.accountDigest) },
    )
    private val coordinator = PairedDraftCoordinator(
        route = route,
        transport = transport,
        store = store,
        projectName = projectName,
    )

    private val mutable = MutableStateFlow(PairedDraftUiState())
    val state = mutable.asStateFlow()

    private val refreshMutex = Mutex()
    private var sessionToken = 0L
    private var visible = false
    private var foreground = false
    private var pollJob: Job? = null

    fun setVisible(value: Boolean) {
        if (visible == value) return
        visible = value
        if (!value) sessionToken += 1
        updatePolling()
    }

    fun setForeground(value: Boolean) {
        if (foreground == value) return
        foreground = value
        updatePolling()
    }

    fun invalidate() {
        sessionToken += 1
        pollJob?.cancel()
        pollJob = null
        mutable.value = PairedDraftUiState(
            availability = if (isReadyPairing()) PairedDraftAvailability.LOADING else PairedDraftAvailability.UNPAIRED,
            autoEnabled = store.autoFollowUpEnabled(route.accountDigest),
        )
        updatePolling()
    }

    private fun isReadyPairing(): Boolean =
        route.localId.isNotBlank() && gateway.isPaired(route.remotePeerId)

    private fun updatePolling(afterRefresh: Boolean = false) {
        val shouldPoll = visible && foreground && mutable.value.availability !in TERMINAL_AVAILABILITY
        if (!shouldPoll) {
            pollJob?.cancel()
            pollJob = null
            return
        }
        if (pollJob?.isActive == true) return
        val token = sessionToken
        pollJob = scope.launch {
            if (afterRefresh) delay(pollIntervalMillis)
            while (isActive && token == sessionToken) {
                refresh()
                if (!isActive || token != sessionToken || mutable.value.availability in TERMINAL_AVAILABILITY) break
                delay(pollIntervalMillis)
            }
        }
    }

    suspend fun refresh() {
        val token = sessionToken
        if (!isReadyPairing()) {
            if (token == sessionToken) {
                clearAccess(PairedDraftAvailability.UNPAIRED)
            }
            return
        }
        var probing = false
        try {
            refreshMutex.withLock {
                coordinator.open()
                // Mac 1.11.40 closes the stream on an unknown operation. A lost
                // support reply alone proves neither an old peer nor a network outage.
                probing = true
                val supported = coordinator.supportsProjectFollowUp()
                probing = false
                if (token != sessionToken) return
                if (!supported) {
                    clearAccess(PairedDraftAvailability.REQUIRES_PEER_UPDATE)
                    return
                }
                val tasks = coordinator.refreshTasks()
                val known = tasks.mapTo(HashSet()) { it.id }
                if (token != sessionToken) return
                mutable.update {
                    it.copy(
                        availability = PairedDraftAvailability.READY,
                        autoEnabled = coordinator.isAutoFollowUpEnabled(),
                        pendingRevocationCount = coordinator.localAuthorizations().count { rule -> rule.pendingRevocation },
                        rules = coordinator.localAuthorizations(),
                        tasks = tasks,
                        outstanding = coordinator.localContinuations().filterNot { record -> record.taskId in known },
                    )
                }
                // A manual retry can leave a terminal state with no poller.
                updatePolling(afterRefresh = true)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: PairedDraftFailure) {
            if (token != sessionToken) return
            applyFailure(failure, probing)
        } catch (failure: Exception) {
            if (token == sessionToken) applyFailure(PairedDraftFailure.Disconnected, probing)
        }
    }

    private fun clearAccess(availability: PairedDraftAvailability) {
        sessionToken += 1
        mutable.value = PairedDraftUiState(availability = availability)
        pollJob?.cancel()
        pollJob = null
        updatePolling(afterRefresh = true)
    }

    private fun applyFailure(failure: PairedDraftFailure, probing: Boolean) {
        val availability = when (failure) {
            PairedDraftFailure.OldVersion -> PairedDraftAvailability.REQUIRES_PEER_UPDATE
            PairedDraftFailure.Denied -> PairedDraftAvailability.REQUIRES_HOST_AUTHORIZATION
            PairedDraftFailure.PreviousComputerActive -> PairedDraftAvailability.PREVIOUS_COMPUTER_ACTIVE
            PairedDraftFailure.Disconnected -> when {
                !isReadyPairing() -> PairedDraftAvailability.UNPAIRED
                probing -> PairedDraftAvailability.SUPPORT_UNCONFIRMED
                else -> PairedDraftAvailability.FAILED
            }
            else -> PairedDraftAvailability.FAILED
        }
        if (availability in TERMINAL_AVAILABILITY ||
            availability == PairedDraftAvailability.REQUIRES_HOST_AUTHORIZATION
        ) return clearAccess(availability)
        mutable.update {
            it.copy(
                availability = availability,
                autoEnabled = store.autoFollowUpEnabled(route.accountDigest),
                pendingRevocationCount = runCatching {
                    coordinator.localAuthorizations().count { rule -> rule.pendingRevocation }
                }.getOrDefault(it.pendingRevocationCount),
                rules = runCatching { coordinator.localAuthorizations() }.getOrDefault(it.rules),
                notice = if (availability == PairedDraftAvailability.FAILED && failure !is PairedDraftFailure.Disconnected) {
                    PairedDraftNotice.Failed(failure)
                } else it.notice,
            )
        }
        updatePolling()
    }

    suspend fun loadSources(readSources: suspend (String) -> List<String>?): Boolean {
        val token = sessionToken
        if (mutable.value.availability != PairedDraftAvailability.READY) return false
        val paths = try {
            readSources(route.projectId)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (_: Exception) {
            null
        }
        if (token != sessionToken || mutable.value.availability != PairedDraftAvailability.READY) return false
        if (paths == null) {
            mutable.update { it.copy(sources = null, notice = PairedDraftNotice.Failed(PairedDraftFailure.SourceChanged)) }
            return false
        }
        mutable.update { it.copy(sources = paths.filter(PairedDraftWire::isMarkdownPath).distinct().sorted()) }
        return true
    }

    suspend fun sendNote(sourcePath: String, readNote: suspend (project: String, path: String, authorized: () -> Boolean) -> ByteArray?) {
        if (!PairedDraftWire.isMarkdownPath(sourcePath)) {
            mutable.update { it.copy(notice = PairedDraftNotice.Failed(PairedDraftFailure.UnsafePath)) }
            return
        }
        runMutation { token ->
            val authorized = { token == sessionToken && gateway.isPaired(route.remotePeerId) }
            val bytes = readNote(route.projectId, sourcePath, authorized)
            if (token != sessionToken) return@runMutation
            if (bytes == null) throw PairedDraftFailure.SourceChanged
            try {
                coordinator.submitContinuation(sourcePath, bytes)
            } catch (failure: PairedDraftFailure) {
                if (failure == PairedDraftFailure.Disconnected && token == sessionToken) {
                    refresh()
                    if (token == sessionToken) {
                        mutable.update { it.copy(notice = PairedDraftNotice.UnconfirmedSubmit) }
                    }
                    return@runMutation
                }
                throw failure
            }
            if (token == sessionToken) {
                mutable.update { it.copy(notice = PairedDraftNotice.Sent) }
            }
        }
    }

    suspend fun resume(record: ContinuationSubmissionRecord) {
        runMutation {
            coordinator.resumeContinuation(record)
            if (it == sessionToken) mutable.update { state -> state.copy(notice = PairedDraftNotice.Sent) }
        }
    }

    suspend fun confirmTask(taskId: String) {
        runMutation {
            coordinator.confirmTask(taskId)
            if (it == sessionToken) mutable.update { state -> state.copy(notice = PairedDraftNotice.Confirmed) }
        }
    }

    suspend fun cancelTask(taskId: String) {
        runMutation {
            coordinator.cancelTask(taskId)
            if (it == sessionToken) mutable.update { state -> state.copy(notice = PairedDraftNotice.Cancelled) }
        }
    }

    suspend fun saveDraft(
        taskId: String,
        authorized: () -> Boolean,
        save: suspend (project: String, id: String, digest: String, body: ByteArray, authorized: () -> Boolean) -> String?,
    ) {
        runMutation { token ->
            val task = mutable.value.tasks.singleOrNull { it.id == taskId && it.canSave }
                ?: throw PairedDraftFailure.ProjectConfirmationRequired
            val receipt = coordinator.receipt(taskId)
            if (token != sessionToken) return@runMutation
            val name = coordinator.saveReceiptToProject(
                receipt = receipt,
                authorized = {
                    val current = mutable.value
                    token == sessionToken && current.availability == PairedDraftAvailability.READY &&
                        current.tasks.any { it.id == task.id && it.matchesConfirmedReceipt(receipt) } &&
                        (!task.source.isProactive || current.autoEnabled) && authorized()
                },
                save = save,
            )
            if (token == sessionToken) mutable.update { it.copy(notice = PairedDraftNotice.Saved(name)) }
        }
    }

    suspend fun setAutoEnabled(enabled: Boolean) {
        runMutation {
            val pending = coordinator.setAutoFollowUpEnabled(enabled)
            if (it == sessionToken) {
                mutable.update {
                    it.copy(
                        autoEnabled = enabled,
                        notice = when {
                            enabled -> null
                            pending.isEmpty() -> PairedDraftNotice.RevocationSettled
                            else -> PairedDraftNotice.RevocationPending
                        },
                    )
                }
            }
        }
    }

    suspend fun authorizeAuto(watchPath: String, intervalSeconds: Long, expiresAtMillis: Long) {
        runMutation {
            coordinator.authorizeProject(
                watchPath = watchPath, intervalSeconds = intervalSeconds,
                expiresAtMillis = expiresAtMillis, ownerLabel = "Android", confirmed = true,
            )
            if (it == sessionToken) mutable.update { state -> state.copy(notice = PairedDraftNotice.RuleSaved) }
        }
    }

    suspend fun setRulePaused(rule: PairedDraftAuthorization, paused: Boolean) {
        runMutation {
            coordinator.setRulePaused(rule, paused)
            if (it == sessionToken) mutable.update { state -> state.copy(notice = PairedDraftNotice.RuleSaved) }
        }
    }

    suspend fun revokeRule(rule: PairedDraftAuthorization) {
        runMutation {
            val pending = coordinator.revokeProjectRule(rule)
            if (it == sessionToken) {
                mutable.update {
                    it.copy(
                        notice = if (pending.isEmpty()) PairedDraftNotice.RevocationSettled
                            else PairedDraftNotice.RevocationPending,
                    )
                }
            }
        }
    }

    private suspend fun runMutation(block: suspend (Long) -> Unit) {
        if (!isReadyPairing()) return clearAccess(PairedDraftAvailability.UNPAIRED)
        if (mutable.value.busy || mutable.value.availability != PairedDraftAvailability.READY) return
        val token = sessionToken
        mutable.update { it.copy(busy = true, notice = null) }
        try {
            block(token)
            if (token == sessionToken) refresh()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: PairedDraftFailure) {
            if (token == sessionToken) {
                if (failure == PairedDraftFailure.Denied || failure == PairedDraftFailure.OldVersion) {
                    applyFailure(failure, probing = false)
                    return
                }
                if (failure == PairedDraftFailure.Disconnected) refresh()
                if (token == sessionToken) mutable.update { it.copy(notice = PairedDraftNotice.Failed(failure)) }
            }
        } catch (_: Exception) {
            if (token == sessionToken) {
                refresh()
                if (token == sessionToken) {
                    mutable.update { it.copy(notice = PairedDraftNotice.Failed(PairedDraftFailure.Disconnected)) }
                }
            }
        } finally {
            if (token == sessionToken) mutable.update { it.copy(busy = false) }
        }
    }

    private companion object {
        val TERMINAL_AVAILABILITY = setOf(
            PairedDraftAvailability.SUPPORT_UNCONFIRMED,
            PairedDraftAvailability.REQUIRES_PEER_UPDATE,
            PairedDraftAvailability.PREVIOUS_COMPUTER_ACTIVE,
            PairedDraftAvailability.UNPAIRED,
        )
    }
}
