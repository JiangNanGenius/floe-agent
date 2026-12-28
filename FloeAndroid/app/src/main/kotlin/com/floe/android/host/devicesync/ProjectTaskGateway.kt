// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.*
import java.io.File
import java.io.OutputStream
import java.util.UUID
import org.json.JSONObject
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock

// Keep only the identity, never an answer body. A cancellation covers the request.
internal data class ProjectQuestionResult(
    val task: UUID, val run: UUID, val request: String,
    val target: DeviceRemoteQuestionAnswerTarget?,
    val notice: DeviceRemoteNotice.QuestionResult,
) {
    fun closes(q: DeviceRemoteQuestion): Boolean = notice.closed &&
        task == q.conversationID && run == q.runID && request == q.requestID &&
        (target == null || q.currentQuestion?.let { q.target(it) } == target)
}

// DeviceV2Session checks the envelope, command and response IDs. For a question
// both the original round and its specific control reply must be available.
internal fun DeviceTaskReceipt.questionResult(original: String?): ProjectQuestionResult? {
    if (state != "accepted" || original == null) return null
    val body = JSONObject(original).optJSONObject("command") ?: return null
    if (body.optString("operation") !in setOf("answerQuestion", "cancelQuestion")) return null
    val command = DeviceRemoteControlRequest.decode(body.toString().encodeToByteArray())
    val action = when (command) {
        is DeviceRemoteControlRequest.AnswerQuestion -> DeviceRemoteAction.ANSWER
        is DeviceRemoteControlRequest.CancelQuestion -> DeviceRemoteAction.DECLINE
        else -> return null
    }
    val question = (response as? DeviceRemoteControlResponse.Question)?.question
    val target = (command as? DeviceRemoteControlRequest.AnswerQuestion)?.target
    val conversation = conversationID
    val round = runID
    if (question == null || conversation == null || round == null ||
        question.operationID != command.operationID || conversation != command.conversationID || round != command.runID)
        throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    return ProjectQuestionResult(conversation, round, checkNotNull(command.requestID),
        target, DeviceRemoteNotice.QuestionResult(action, question))
}

/** Bound to a single user-selected computer and grant. Never falls back to global v1. */
internal class ProjectTaskGateway(
    private val owner: String,
    val project: DeviceProject,
    private val journal: DeviceTaskJournal,
    private val valid: () -> Boolean,
    private val connect: suspend (suspend (DeviceV2Session) -> Unit) -> Unit,
) : DeviceRemoteTaskGateway {
    private val lock = Mutex()
    private var settledQuestion: ProjectQuestionResult? = null
    private val grantCurrent = journal.bind(owner, project)
    @Volatile private var applied: DeviceProgress? = null
    // Only record explicit evidence from this grant, under the request lock.
    // A terminal-only snapshot is normal, but cannot bring back a known older round.
    private val superseded = mutableSetOf<Pair<UUID, UUID>>()

    override fun isPaired(peerId: String) = peerId == owner && grantCurrent() && valid()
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

    // Share retain's monitor only around local operations, never a network or picker wait.
    private fun <T> owned(block: () -> T) = synchronized(journal) {
        checkOwner(owner)
        block()
    }

    suspend fun local() = withContext(Dispatchers.IO) { owned { journal.state(owner, project) } }

    private suspend fun execute(
        id: String, command: String?, retry: Boolean = false, expected: String? = null,
        validate: () -> Unit = {},
    ): DeviceTaskReceipt =
        request(id) { session ->
            val prior = owned {
                validate()
                val prior = journal.state(id, project)
                if (expected != null && prior.pending != expected)
                    throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
                if (prior.pending != null && command != null) throw DeviceHistorySyncException(DeviceHistorySyncError.BUSY)
                if (prior.pending == null) {
                    if (command == null) throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
                    journal.begin(id, project, command)
                }
                prior
            }
            val pending = prior.pending
            val waitingStop = prior.pendingStop()
            val original = pending ?: checkNotNull(command)
            checkOwner(id)
            var result = session.submit(project, original, lookup = pending != null)
            if (waitingStop != null && (result.state == "pending" || result.state == "unknown")) {
                // A receipt lookup cannot issue another stop. Read without a cursor and
                // never replace the detail or verified bytes currently open in the UI.
                checkOwner(id)
                val terminal = try {
                    session.progress(project, waitingStop.conversationID, null).snapshot?.currentTerminal
                } catch (e: DeviceHistorySyncException) {
                    // A missing task is not evidence that the entire project was withdrawn.
                    if (e.error != DeviceHistorySyncError.NOT_SHARED) throw e
                    checkOwner(id)
                    if (project !in session.directory()) {
                        owned { journal.invalidate(id, project) }
                        throw e
                    }
                    null
                }
                currentCoroutineContext().ensureActive()
                if (terminal != null && terminal.runID == waitingStop.runID &&
                    terminal.conversationID == waitingStop.conversationID &&
                    (terminal.conversationID to terminal.runID) !in superseded &&
                    terminal.outcome in setOf(DeviceRemoteTerminalOutcome.COMPLETED,
                        DeviceRemoteTerminalOutcome.FAILED, DeviceRemoteTerminalOutcome.CANCELLED)) {
                    owned { journal.endStopWait(id, project, waitingStop) }
                }
                return@request result
            }
            if (pending != null && waitingStop == null && retry && result.state == "unknown") {
                checkOwner(id)
                result = session.submit(project, original, lookup = false)
            }
            // An accepted envelope alone cannot settle a stop, including on receipt lookup.
            // The session already validates any supplied run, operation ID and nested reply.
            if (result.state == "accepted" && result.response == null &&
                JSONObject(original).optJSONObject("command")?.optString("operation") == "stop")
                throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
            val outcome = result.questionResult(original)
            owned {
                journal.finish(id, project, original, result)
                if (outcome?.notice?.closed == true) settledQuestion = outcome
            }
            result
        }

    suspend fun create(text: String) = execute(owner, DeviceTaskCommand.create(project, text))
    suspend fun reconcile(retry: Boolean = false, expected: String? = null) = execute(owner, null, retry, expected)

    suspend fun dismissStopWait(expected: DeviceRemoteControlRequest.Stop) = withContext(Dispatchers.IO) {
        lock.withLock {
            currentCoroutineContext().ensureActive()
            owned { journal.endStopWait(owner, project, expected) }
        }
    }

    private fun requireCompleted(task: UUID, run: UUID) {
        checkOwner(owner)
        val snapshot = applied?.snapshot
        if (snapshot?.conversationID != task || snapshot.completedResultRun != run)
            throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
    }

    // Until the digest and final directory check pass, no destination can be opened.
    suspend fun stageResult(cache: File, task: UUID, run: UUID, path: String?): StagedResult {
        var temp: File? = null
        try {
            return request(owner) { session ->
                requireCompleted(task, run)
                val part = File.createTempFile("remote-result-", ".part", cache)
                temp = part
                val size = part.outputStream().buffered().use { out ->
                    session.result(project, task, run, path) {
                        requireCompleted(task, run)
                        out.write(it)
                    }
                }
                requireCompleted(task, run)
                check(part.length() == size)
                if (project !in session.directory()) {
                    owned { journal.invalidate(owner, project) }
                    throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
                }
                StagedResult(task, run, part, size, path)
            }
        } catch (failure: Throwable) {
            temp?.delete()
            throw failure
        }
    }

    inner class StagedResult internal constructor(
        private val task: UUID, private val run: UUID, private val part: File, private val size: Long,
        private val path: String?,
    ) {
        @Volatile private var discarded = false
        @Volatile private var preview: File? = null
        // Only this verified transfer can be saved again. No URI, open handle or
        // retry job is kept. Never send another write to an attempted document.
        private val destinations = mutableSetOf<String>()
        private val saving = java.util.concurrent.atomic.AtomicBoolean(false)
        @Volatile private var retryable = false
        private val current: Boolean get() = !discarded && isPaired(owner) &&
            applied?.snapshot?.let { it.conversationID == task && it.completedResultRun == run } == true
        val canSaveAs: Boolean get() = retryable && current
        // A project file may also be named reply.txt. Only the original request
        // distinguishes that file from the completed round's text.
        val isFinalReply: Boolean get() = path == null
        val hasPreview: Boolean get() = preview != null
        // This only determines which previous preview belongs to the card.
        // Dispatch still requires a fresh directory and round in view().
        fun canView(peerId: String, taskId: UUID, runId: UUID, relative: String?): Boolean =
            peerId == owner && relative != null && path == relative && taskId == task && runId == run &&
                hasPreview && current

        // A name for the document picker and the temporary FileProvider copy only.
        // Never carry a parent path, a bidi override or a disguised suffix into either.
        val displayName = if (path == null) "reply.txt" else path.substringAfterLast('/').takeIf {
            it.isNotBlank() && it.trim() == it && !it.startsWith('.') &&
                it.none { ch -> ch.isISOControl() || ch.category == CharCategory.FORMAT ||
                    ch.category == CharCategory.LINE_SEPARATOR || ch.category == CharCategory.PARAGRAPH_SEPARATOR }
        } ?: "attachment"

        @Synchronized fun discard() {
            discarded = true
            retryable = false
            destinations.clear()
            part.delete()
            preview?.let { copy ->
                copy.delete()
                copy.parentFile?.delete()
            }
            preview = null
        }

        // Reuse the exact verified bytes. The user's destination is never stored or shared.
        // Failure to retain a preview cannot undo a completed document save.
        @Synchronized private fun retainPreview() {
            if (discarded || size !in 1L..(128L shl 20) || path == null || displayName == "attachment") return
            val root = File(part.parentFile, "message-attachment-previews")
            val folder = File(root, UUID.randomUUID().toString())
            val copy = File(folder, displayName)
            if (!folder.mkdirs()) return
            try {
                if (part.setReadOnly() && part.renameTo(copy)) preview = copy
            } finally {
                if (preview == null) folder.delete()
            }
        }

        // The document picker pauses foreground polling. Both publishing and viewing
        // need live proof of the original round, not just the cached completion.
        private suspend fun checkFreshRound(
            directory: suspend (String) -> List<DeviceProject>,
            copy: File? = null,
        ) {
            checkCurrent()
            if (project !in directory(owner)) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
            checkCurrent()
            request<Unit>(owner) { session ->
                checkCurrent()
                val detail = session.progress(project, task, null).snapshot
                kotlinx.coroutines.currentCoroutineContext().ensureActive()
                checkCurrent()
                if (detail?.conversationID != task || detail.completedResultRun != run) {
                    if (detail?.conversationID == task) {
                        val currentRun = detail.run?.runID ?: detail.lastTerminal?.runID
                        if (currentRun != null && currentRun != run) superseded.add(task to run)
                    }
                    applied = null
                    throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
                }
                if (copy != null) check(copy.isFile && copy.length() == size)
            }
            kotlinx.coroutines.currentCoroutineContext().ensureActive()
            checkCurrent()
        }

        // Never refetch mutable source bytes, re-submit, or open the user's saved document.
        suspend fun view(directory: suspend (String) -> List<DeviceProject>, dispatch: (File) -> Unit) {
            try {
                checkCurrent()
                val copy = checkNotNull(preview)
                checkFreshRound(directory, copy)
                check(copy === preview)
                dispatch(copy)
            } catch (e: DeviceHistorySyncException) {
                if (e.error == DeviceHistorySyncError.NOT_SHARED) discard()
                throw e
            }
        }

        private fun checkCurrent() {
            check(!discarded)
            requireCompleted(task, run)
        }

        // The system picker may return after a new run, a grant change or navigation.
        suspend fun save(
            directory: suspend (String) -> List<DeviceProject>, keepPreview: Boolean = false,
            destinationKey: String? = null, open: () -> OutputStream,
        ): Long {
            check(!hasPreview && saving.compareAndSet(false, true))
            try {
                retryable = false
                checkFreshRound(directory)
                return withContext(Dispatchers.IO) {
                    part.inputStream().use { input ->
                        check(input.channel.size() == size)
                        ensureActive()
                        checkCurrent()
                        val fresh = synchronized(this@StagedResult) {
                            checkCurrent()
                            if (destinationKey == null) destinations.isEmpty()
                            else destinations.add(destinationKey)
                        }
                        if (!fresh) {
                            retryable = true
                            error("Choose a different document")
                        }
                        try {
                            open().use { output ->
                                val bytes = ByteArray(64 * 1024)
                                var copied = 0L
                                while (true) {
                                    val count = input.read(bytes)
                                    if (count < 0) break
                                    ensureActive()
                                    checkCurrent()
                                    output.write(bytes, 0, count)
                                    copied += count
                                }
                                check(copied == size)
                                copied
                            }
                        } catch (failure: Exception) {
                            ensureActive()
                            checkCurrent()
                            // Keep only the complete private input, never the provider's
                            // empty or partial document. A new gesture must recheck the run.
                            retryable = destinationKey != null && part.isFile &&
                                part.length() == size && part.setReadOnly()
                            throw failure
                        }.also {
                            ensureActive()
                            checkCurrent()
                            if (keepPreview) {
                                try { retainPreview() } catch (_: SecurityException) { /* The saved copy is independent. */ }
                            }
                        }
                    }
                }
            } finally {
                try {
                    if (!hasPreview && !canSaveAs) discard()
                } finally { saving.set(false) }
            }
        }
    }

    override suspend fun remoteTaskDetail(peerId: String, taskId: UUID) = request(peerId) { session ->
        // Cursors never outlive their applied snapshot. A process restart or
        // another task requests a complete snapshot instead of a stale delta.
        val previous = applied?.takeIf { it.snapshot?.conversationID == taskId }
        val update = try { session.progress(project, taskId, previous?.cursor) }
        catch (failure: DeviceHistorySyncException) {
            if (failure.error == DeviceHistorySyncError.NOT_SHARED ||
                failure.error == DeviceHistorySyncError.UNSUPPORTED_VERSION) applied = null
            if (previous == null || failure.error != DeviceHistorySyncError.CURSOR_EXPIRED) throw failure
            applied = null
            checkOwner(peerId)
            session.progress(project, taskId, null)
        }
        val detail = checkNotNull(update.snapshot ?: previous?.snapshot)
        val terminal = detail.lastTerminal
        val run = detail.run
        if (run != null && detail.pendingQuestion?.let { it.runID != run.runID } == true) {
            applied = null
            throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
        }
        if (terminal != null && (terminal.conversationID != taskId ||
                (run != null && !run.isActive && run.runID != terminal.runID))) {
            applied = null
            throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
        }
        checkOwner(peerId)
        val round = run?.runID ?: terminal?.runID
        if (round != null && (taskId to round) in superseded) {
            throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
        }
        val oldResult = previous?.snapshot?.completedResultRun
        if (round != null && oldResult != null && oldResult != round) superseded.add(taskId to oldResult)
        if (run != null && terminal != null && terminal.runID != run.runID) {
            superseded.add(taskId to terminal.runID)
        }
        val visible = if (detail.pendingQuestion?.let { settledQuestion?.closes(it) } == true)
            detail.copy(pendingQuestion = null) else detail
        applied = DeviceProgress(update.cursor, visible)
        visible
    }

    // Recheck the actual card after taking the request mutex. A refresh may have
    // replaced the task, run or pending item while the tap was queued.
    private suspend fun control(
        id: String,
        command: DeviceRemoteControlRequest,
        matches: (DeviceRemoteTaskDetail) -> Boolean = { it.isRunning && it.run?.runID == command.runID },
    ): DeviceRemoteControlResponse {
        val receipt = execute(id, DeviceTaskCommand.control(project, command)) {
            val current = applied?.snapshot
            if (current == null || current.conversationID != command.conversationID ||
                ((command is DeviceRemoteControlRequest.AnswerQuestion || command is DeviceRemoteControlRequest.CancelQuestion) &&
                    current.pendingQuestion?.let { settledQuestion?.closes(it) } == true) || !matches(current))
                throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
        }
        if (receipt.state == "pending" || receipt.state == "unknown") {
            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        if (receipt.state != "accepted" && (command is DeviceRemoteControlRequest.Stop ||
                command is DeviceRemoteControlRequest.AnswerQuestion ||
                command is DeviceRemoteControlRequest.CancelQuestion)) throw DeviceHistorySyncException(DeviceHistorySyncError.CONFLICT)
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
                )) { current ->
            current.pendingApproval?.reviewKey == approval.reviewKey
        }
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
                )) { matchesQuestion(it, question) && question.currentQuestion == item }
        return (response as? DeviceRemoteControlResponse.Question)?.question
            ?: throw DeviceHistorySyncException(DeviceHistorySyncError.INVALID_RESPONSE)
    }

    private fun matchesQuestion(detail: DeviceRemoteTaskDetail, question: DeviceRemoteQuestion): Boolean {
        val card = detail.pendingQuestion ?: return false
        return card.runID == question.runID && card.requestID == question.requestID &&
            card.toolCallID == question.toolCallID && card.state == question.state &&
            card.currentQuestion != null && card.currentQuestion == question.currentQuestion
    }

    override suspend fun cancelRemoteQuestion(peerId: String, question: DeviceRemoteQuestion): DeviceRemoteQuestionReceipt {
        val response = control(peerId, DeviceRemoteControlRequest.CancelQuestion(
                    operationID = UUID.randomUUID(),
                    conversationID = question.conversationID,
                    runID = question.runID,
                    requestID = question.requestID,
                )) { matchesQuestion(it, question) }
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
