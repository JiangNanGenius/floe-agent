// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.paireddraft

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.FloeDeviceLinkException
import kotlin.coroutines.cancellation.CancellationException
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.isActive
import org.json.JSONObject

/**
 * Project- and peer-pinned `projectDraft` transport over the authenticated
 * Device Link. Bound at selection time and never redirected to another peer.
 * Writes are sent at most once per call; recovery re-queries by stable ID.
 */
internal class PairedDraftTransport(
    private val gateway: PairedDraftGateway,
    val peerId: String,
    val projectId: String,
    private val localId: String,
    private val canRegisterAuto: () -> Boolean,
) {
    init {
        if (PairedDraftWire.canonicalUuid(projectId) != projectId) throw PairedDraftFailure.UnsafePath
    }

    val accountDigest: String get() = PairedDraftWire.accountDigest(peerId, localId, projectId)
    val expectedOwnerId: String get() = PairedDraftWire.ownerClientId(localId, projectId)

    @Volatile private var negotiated = false

    fun hasPairing(): Boolean = gateway.isPaired(peerId)

    suspend fun supportsProjectFollowUp(): Boolean {
        if (!hasPairing()) throw PairedDraftFailure.Disconnected
        if (!negotiated) {
            val reply = call("support")
            negotiated = PairedDraftWire.optionalString(reply, "capability") == PairedDraftWire.CAPABILITY
        }
        return negotiated
    }

    private suspend fun requireFollowUpSupport() {
        if (!supportsProjectFollowUp()) throw PairedDraftFailure.OldVersion
    }

    suspend fun submitFollowUpTask(payload: JSONObject): PairedDraftTask {
        requireFollowUpSupport()
        val taskId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(payload, "taskID"))
            ?: throw PairedDraftFailure.UnsafePath
        if (taskId != PairedDraftWire.optionalString(payload, "taskID")) throw PairedDraftFailure.UnsafePath
        val sourceSha = PairedDraftWire.optionalString(payload, "sourceSHA256")
            ?.takeIf(PairedDraftWire::validDigest) ?: throw PairedDraftFailure.UnsafePath
        val sourcePath = PairedDraftWire.optionalString(payload, "sourcePath")
            ?.takeIf(PairedDraftWire::isMarkdownPath) ?: throw PairedDraftFailure.UnsafePath
        val task = PairedDraftWire.parseTask(call("followup.submit", payload))
        if (task.id != taskId || task.projectId != projectId || task.workspaceId != projectId ||
            task.ownerClientId != expectedOwnerId || task.sourceSha256 != sourceSha ||
            task.sourcePath != sourcePath || task.source.isProactive
        ) throw PairedDraftFailure.Invalid
        return task
    }

    suspend fun confirmFollowUpTask(taskId: String): PairedDraftTask {
        requireValidTaskId(taskId)
        requireFollowUpSupport()
        val task = PairedDraftWire.parseTask(
            call("followup.confirm", JSONObject().put("taskID", taskId)),
        )
        if (task.id != taskId || task.projectId != projectId || task.workspaceId != projectId ||
            task.ownerClientId != expectedOwnerId
        ) throw PairedDraftFailure.Invalid
        return task
    }

    suspend fun cancelFollowUpTask(taskId: String): PairedDraftTask {
        requireValidTaskId(taskId)
        requireFollowUpSupport()
        val task = PairedDraftWire.parseTask(
            call("followup.cancel", JSONObject().put("taskID", taskId)),
        )
        if (task.id != taskId || task.projectId != projectId || task.workspaceId != projectId ||
            task.ownerClientId != expectedOwnerId
        ) throw PairedDraftFailure.Invalid
        return task
    }

    suspend fun queryFollowUpTasks(
        taskId: String? = null,
        proactiveOnly: Boolean = false,
    ): List<PairedDraftTask> {
        requireFollowUpSupport()
        val payload = JSONObject().put("limit", PairedDraftWire.MAXIMUM_TASKS_PER_QUERY)
        if (taskId != null) {
            requireValidTaskId(taskId)
            payload.put("taskID", taskId)
        }
        if (proactiveOnly) payload.put("proactiveOnly", true)
        val reply = call("followup.query", payload)
        val rows = PairedDraftWire.optionalArray(reply, "tasks") ?: throw PairedDraftFailure.Invalid
        if (rows.length() > PairedDraftWire.MAXIMUM_TASKS_PER_QUERY) throw PairedDraftFailure.Invalid
        val seen = HashSet<String>()
        return (0 until rows.length()).map { index ->
            val row = rows.get(index) as? JSONObject ?: throw PairedDraftFailure.Invalid
            val task = PairedDraftWire.parseTask(row)
            if (task.workspaceId != projectId || task.projectId != projectId ||
                task.ownerClientId != expectedOwnerId || !seen.add(task.id)
            ) throw PairedDraftFailure.Invalid
            task
        }
    }

    suspend fun fetchFollowUpReceipt(taskId: String): PairedDraftReceipt {
        requireValidTaskId(taskId)
        requireFollowUpSupport()
        val receipt = PairedDraftWire.parseReceipt(
            call("followup.receipt", JSONObject().put("taskID", taskId)),
        )
        if (receipt.workspaceId != projectId || receipt.projectId != projectId ||
            receipt.taskId != taskId || receipt.ownerClientId != expectedOwnerId
        ) throw PairedDraftFailure.Invalid
        return receipt
    }

    suspend fun saveFollowUpRule(payload: JSONObject): PairedDraftRule {
        requireFollowUpSupport()
        val ruleId = PairedDraftWire.canonicalUuid(PairedDraftWire.optionalString(payload, "ruleID"))
            ?: throw PairedDraftFailure.UnsafePath
        val version = PairedDraftWire.optionalInt64(payload, "ruleVersion")
            ?.takeIf { it >= 1 } ?: throw PairedDraftFailure.UnsafePath
        val rule = PairedDraftWire.parseRule(call("followup.rule.save", payload))
        if (rule.id != ruleId || rule.version != version || rule.projectId != projectId ||
            rule.workspaceId != projectId || rule.ownerClientId != expectedOwnerId
        ) throw PairedDraftFailure.Invalid
        return rule
    }

    suspend fun pauseFollowUpRule(ruleId: String, version: Long, paused: Boolean): PairedDraftRule {
        if (PairedDraftWire.canonicalUuid(ruleId) != ruleId || version < 1) throw PairedDraftFailure.UnsafePath
        requireFollowUpSupport()
        val rule = PairedDraftWire.parseRule(
            call(
                "followup.rule.pause",
                JSONObject()
                    .put("ruleID", ruleId)
                    .put("ruleVersion", version)
                    .put("isPaused", paused),
            ),
        )
        if (rule.id != ruleId || rule.projectId != projectId || rule.workspaceId != projectId ||
            rule.ownerClientId != expectedOwnerId
        ) throw PairedDraftFailure.Invalid
        return rule
    }

    suspend fun revokeFollowUpRule(ruleId: String, version: Long): Boolean {
        if (PairedDraftWire.canonicalUuid(ruleId) != ruleId || version < 1) throw PairedDraftFailure.UnsafePath
        requireFollowUpSupport()
        val reply = call(
            "followup.rule.revoke",
            JSONObject().put("ruleID", ruleId).put("ruleVersion", version),
        )
        if (PairedDraftWire.optionalString(reply, "ruleID") != ruleId ||
            PairedDraftWire.optionalBoolean(reply, "revoked") != true
        ) throw PairedDraftFailure.Invalid
        return true
    }

    suspend fun listFollowUpRules(): List<PairedDraftRule> {
        requireFollowUpSupport()
        val reply = call("followup.rule.list", JSONObject())
        val rows = PairedDraftWire.optionalArray(reply, "rules") ?: throw PairedDraftFailure.Invalid
        if (rows.length() > PairedDraftWire.MAXIMUM_RULES_PER_CLIENT) throw PairedDraftFailure.Invalid
        return (0 until rows.length()).map { index ->
            val row = rows.get(index) as? JSONObject ?: throw PairedDraftFailure.Invalid
            val rule = PairedDraftWire.parseRule(row)
            if (rule.workspaceId != projectId || rule.projectId != projectId ||
                rule.ownerClientId != expectedOwnerId
            ) throw PairedDraftFailure.Invalid
            rule
        }
    }

    private fun requireValidTaskId(taskId: String) {
        if (PairedDraftWire.canonicalUuid(taskId) != taskId) throw PairedDraftFailure.UnsafePath
    }

    private suspend fun call(action: String, input: JSONObject = JSONObject()): JSONObject {
        if (!hasPairing()) throw PairedDraftFailure.Disconnected
        val isResumeOrSave = action == "followup.rule.save" ||
            (action == "followup.rule.pause" && PairedDraftWire.optionalBoolean(input, "isPaused") != true)
        if (isResumeOrSave && !canRegisterAuto()) throw PairedDraftFailure.ProactiveDisabled

        val scoped = JSONObject(input.toString())
        if (action == "followup.query" || action == "followup.rule.list") {
            scoped.put("workspaceID", projectId)
            if (action == "followup.query") scoped.put("projectID", projectId)
        }
        if (PairedDraftWire.optionalString(scoped, "projectID")?.let { it != projectId } == true ||
            PairedDraftWire.optionalString(scoped, "workspaceID")?.let { it != projectId } == true
        ) throw PairedDraftFailure.UnsafePath

        val requestBytes = PairedDraftWire.encodeEnvelope(projectId, action, scoped)
        val replyBytes = try {
            gateway.requestProjectDraft(peerId, requestBytes)
        } catch (cancelled: CancellationException) {
            if (cancelled is TimeoutCancellationException && currentCoroutineContext().isActive) {
                throw PairedDraftFailure.Disconnected
            }
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            throw when (failure.error) {
                DeviceHistorySyncError.NOT_SHARED -> PairedDraftFailure.Denied
                DeviceHistorySyncError.UNSUPPORTED_VERSION -> PairedDraftFailure.OldVersion
                DeviceHistorySyncError.INVALID_RESPONSE -> PairedDraftFailure.Invalid
                else -> PairedDraftFailure.Disconnected
            }
        } catch (_: FloeDeviceLinkException) {
            throw PairedDraftFailure.Disconnected
        } catch (_: IllegalStateException) {
            throw PairedDraftFailure.Disconnected
        } catch (_: IllegalArgumentException) {
            throw PairedDraftFailure.Disconnected
        }
        if (!hasPairing()) throw PairedDraftFailure.Disconnected

        val decoded = try {
            JSONObject(replyBytes.decodeToString(throwOnInvalidSequence = true))
        } catch (_: Exception) {
            throw PairedDraftFailure.Invalid
        }
        if (PairedDraftWire.optionalString(decoded, "projectID")?.let { it != projectId } == true ||
            PairedDraftWire.optionalString(decoded, "workspaceID")?.let { it != projectId } == true
        ) throw PairedDraftFailure.Invalid
        return decoded
    }
}
