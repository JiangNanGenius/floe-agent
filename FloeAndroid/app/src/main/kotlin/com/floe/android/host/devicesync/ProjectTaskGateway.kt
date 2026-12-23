// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.util.UUID
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

/** Bound to a single user-selected computer and grant. Never falls back to global v1. */
internal class ProjectTaskGateway(
    private val owner: String,
    val project: DeviceProject,
    private val journal: DeviceTaskJournal,
    private val valid: () -> Boolean,
    private val connect: suspend (suspend (DeviceV2Session) -> Unit) -> Unit,
) : DeviceRemoteTaskGateway {
    private val lock = Mutex()
    private var applied: DeviceProgress? = null

    override fun isPaired(peerId: String) = peerId == owner && valid()
    private fun checkOwner(id: String) {
        if (!isPaired(id)) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
    }
    override suspend fun remoteTaskPage(peerId: String, offset: Int): DeviceRemoteTaskPage =
        throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION)

    private suspend fun <T : Any> request(peerId: String, operation: suspend (DeviceV2Session) -> T): T =
        withContext(Dispatchers.IO) {
            lock.withLock {
                checkOwner(peerId)
                var value: T? = null
                connect { session ->
                    checkOwner(peerId)
                    value = operation(session)
                }
                checkOwner(peerId)
                checkNotNull(value)
            }
        }

    suspend fun local() = withContext(Dispatchers.IO) { checkOwner(owner); journal.state(owner, project) }

    private suspend fun execute(id: String, command: String?, retry: Boolean = false): DeviceTaskReceipt =
        request(id) { session ->
            val pending = journal.state(id, project).pending
            if (pending != null && command != null) throw DeviceHistorySyncException(DeviceHistorySyncError.BUSY)
            val original = pending ?: checkNotNull(command)
            if (pending == null) journal.begin(id, project, original)
            checkOwner(id)
            var result = session.submit(project, original, lookup = pending != null)
            if (pending != null && retry && result.state == "unknown") {
                checkOwner(id)
                result = session.submit(project, original, lookup = false)
            }
            checkOwner(id)
            journal.finish(id, project, original, result)
            result
        }

    suspend fun create(text: String) = execute(owner, DeviceTaskCommand.create(project, text))
    suspend fun reconcile(retry: Boolean = false) = execute(owner, null, retry)
    suspend fun result(task: UUID, run: UUID, path: String?, write: (ByteArray) -> Unit): Long = request(owner) {
        val count = it.result(project, task, run, path, write)
        if (project !in it.directory()) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
        count
    }

    override suspend fun remoteTaskDetail(peerId: String, taskId: UUID) = request(peerId) { session ->
        // Cursors never outlive their applied snapshot. A process restart or
        // another task requests a complete snapshot instead of a stale delta.
        val previous = applied?.takeIf { it.snapshot?.conversationID == taskId }
        val update = try { session.progress(project, taskId, previous?.cursor) }
        catch (failure: DeviceHistorySyncException) {
            if (previous == null || failure.error != DeviceHistorySyncError.CURSOR_EXPIRED) throw failure
            session.progress(project, taskId, null)
        }
        val detail = checkNotNull(update.snapshot ?: previous?.snapshot)
        checkOwner(peerId)
        applied = DeviceProgress(update.cursor, detail)
        detail
    }

    private suspend fun control(id: String, command: DeviceRemoteControlRequest): DeviceRemoteControlResponse {
        val receipt = execute(id, DeviceTaskCommand.control(project, command))
        if (receipt.state == "pending" || receipt.state == "unknown") {
            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        return receipt.response ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun resolveRemoteApproval(
        peerId: String,
        approval: DeviceRemoteApproval,
        decision: DeviceRemoteApprovalDecision,
    ): DeviceRemoteApprovalReceipt {
        val validated = decision.validated(approval)
        val response = control(peerId, DeviceRemoteControlRequest.ResolveApproval(
                    operationID = UUID.randomUUID(),
                    conversationID = approval.conversationID,
                    runID = approval.runID,
                    callID = approval.callID,
                    decision = validated,
                ))
        return (response as? DeviceRemoteControlResponse.Approval)?.approval
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun answerRemoteQuestion(
        peerId: String,
        question: DeviceRemoteQuestion,
        item: DeviceRemoteQuestionItem,
        answer: DeviceRemoteQuestionAnswer,
    ): DeviceRemoteQuestionReceipt {
        val validated = item.validated(answer)
        val response = control(peerId, DeviceRemoteControlRequest.AnswerQuestion(
                    operationID = UUID.randomUUID(),
                    target = question.target(item),
                    answer = validated,
                ))
        return (response as? DeviceRemoteControlResponse.Question)?.question
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun cancelRemoteQuestion(peerId: String, question: DeviceRemoteQuestion): DeviceRemoteQuestionReceipt {
        val response = control(peerId, DeviceRemoteControlRequest.CancelQuestion(
                    operationID = UUID.randomUUID(),
                    conversationID = question.conversationID,
                    runID = question.runID,
                    requestID = question.requestID,
                ))
        return (response as? DeviceRemoteControlResponse.Question)?.question
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun steerRemoteTask(peerId: String, taskId: UUID, runID: UUID, text: String): DeviceRemoteSteerReceipt {
        val response = control(peerId, DeviceRemoteControlRequest.Steer(UUID.randomUUID(), taskId, runID, text))
        return (response as? DeviceRemoteControlResponse.Steer)?.steer
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    override suspend fun stopRemoteTask(peerId: String, taskId: UUID, runID: UUID): DeviceRemoteStopReceipt {
        val response = control(peerId, DeviceRemoteControlRequest.Stop(UUID.randomUUID(), taskId, runID))
        return (response as? DeviceRemoteControlResponse.Stop)?.stop
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

}
