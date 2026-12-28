// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceRemoteApproval
import com.floe.android.core.devicelink.DeviceRemoteApprovalDecision
import com.floe.android.core.devicelink.DeviceRemoteApprovalReceipt
import com.floe.android.core.devicelink.DeviceRemoteControlLimits
import com.floe.android.core.devicelink.DeviceRemoteControlRequest
import com.floe.android.core.devicelink.DeviceRemoteQuestion
import com.floe.android.core.devicelink.DeviceRemoteQuestionAnswer
import com.floe.android.core.devicelink.DeviceRemoteQuestionItem
import com.floe.android.core.devicelink.DeviceRemoteQuestionReceipt
import com.floe.android.core.devicelink.DeviceRemoteQuestionRequestState
import com.floe.android.core.devicelink.DeviceRemoteQuestionSelectionMode
import com.floe.android.core.devicelink.DeviceRemoteQuestionSensitivity
import com.floe.android.core.devicelink.DeviceRemoteSteerReceipt
import com.floe.android.core.devicelink.DeviceRemoteStopReceipt
import com.floe.android.core.devicelink.DeviceRemoteTaskDetail
import com.floe.android.core.devicelink.DeviceRemoteTaskPage
import com.floe.android.core.devicelink.DeviceRemoteTaskSummary
import com.floe.android.core.devicelink.DeviceRemoteTerminalOutcome
import com.floe.android.core.devicelink.DeviceRemoteTerminalReceipt
import com.floe.android.core.devicelink.DeviceRemoteRunPhase
import java.util.UUID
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

// The sheet identity is stricter than cardIdentity, which does not include the run.
internal data class RemoteAnswerCard(
    val peer: String, val scope: Pair<Long, Any>?, val task: UUID, val run: UUID,
    val request: String, val call: String, val createdAt: Long,
    val state: DeviceRemoteQuestionRequestState, val item: DeviceRemoteQuestionItem,
) {
    companion object {
        fun from(peer: String, scope: Pair<Long, Any>?, task: UUID, detail: DeviceRemoteTaskDetail?): RemoteAnswerCard? {
            val question = detail?.pendingQuestion ?: return null
            val item = question.currentQuestion ?: return null
            if (question.state != DeviceRemoteQuestionRequestState.AWAITING_ANSWER &&
                question.state != DeviceRemoteQuestionRequestState.AWAITING_OPTIONAL) return null
            if (detail.conversationID != task || question.conversationID != task ||
                detail.run?.let { it.runID != question.runID } == true) return null
            return RemoteAnswerCard(peer, scope, task, question.runID, question.requestID,
                question.toolCallID, question.createdAtMillis, question.state, item)
        }
    }
}

// A single-choice draft may keep an inactive alternative. Only the active choice goes on the wire.
internal fun DeviceRemoteQuestionItem.togglePreset(draft: DeviceRemoteQuestionAnswer, id: String): DeviceRemoteQuestionAnswer {
    val single = selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE
    val ids = draft.selectedOptionIDs
    return draft.copy(
        selectedOptionIDs = when {
            id in ids -> ids - id
            single -> listOf(id)
            else -> ids + id
        },
        customText = if (single && answerSensitivity == DeviceRemoteQuestionSensitivity.CREDENTIAL) null else draft.customText,
    )
}

internal fun DeviceRemoteQuestionItem.editOther(draft: DeviceRemoteQuestionAnswer, text: String): DeviceRemoteQuestionAnswer {
    val value = text.take(8_192)
    val exclusive = selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE && value.isNotBlank()
    return draft.copy(selectedOptionIDs = if (exclusive) emptyList() else draft.selectedOptionIDs, customText = value)
}

internal fun DeviceRemoteQuestionItem.hasInactiveOther(draft: DeviceRemoteQuestionAnswer): Boolean =
    selectionMode == DeviceRemoteQuestionSelectionMode.SINGLE && draft.selectedOptionIDs.isNotEmpty() &&
        !draft.customText.isNullOrBlank()

internal fun DeviceRemoteQuestionItem.submission(draft: DeviceRemoteQuestionAnswer): DeviceRemoteQuestionAnswer {
    if (isTextOnly) return validated(DeviceRemoteQuestionAnswer(freeText = draft.freeText))
    return validated(draft.copy(
        selectedOptionIDs = options.map { it.id }.filter { it in draft.selectedOptionIDs },
        customText = if (hasInactiveOther(draft)) null else draft.customText,
    ))
}

// One ordinary answer can bridge an Activity recreation. Never use a Bundle or a task journal.
internal class RemoteAnswerRotationSlot {
    private var held: Pair<RemoteAnswerCard, DeviceRemoteQuestionAnswer>? = null

    fun keep(card: RemoteAnswerCard?, answer: DeviceRemoteQuestionAnswer) {
        held = if (card?.scope != null &&
            card.item.answerSensitivity == DeviceRemoteQuestionSensitivity.ORDINARY &&
            (answer.selectedOptionIDs.isNotEmpty() || !answer.customText.isNullOrEmpty() || !answer.freeText.isNullOrEmpty())
        ) card to answer else null
    }

    fun matching(card: RemoteAnswerCard?): DeviceRemoteQuestionAnswer? = held?.takeIf { it.first == card }?.second
    fun clear() { held = null }
}

/** Host operations used by the remote task list and detail controllers. */
internal interface DeviceRemoteTaskGateway {
    fun isPaired(peerId: String): Boolean
    suspend fun remoteTaskPage(peerId: String, offset: Int = 0): DeviceRemoteTaskPage
    suspend fun remoteTaskDetail(peerId: String, taskId: UUID): DeviceRemoteTaskDetail
    suspend fun resolveRemoteApproval(
        peerId: String,
        approval: DeviceRemoteApproval,
        decision: DeviceRemoteApprovalDecision,
    ): DeviceRemoteApprovalReceipt
    suspend fun answerRemoteQuestion(
        peerId: String,
        question: DeviceRemoteQuestion,
        item: DeviceRemoteQuestionItem,
        answer: DeviceRemoteQuestionAnswer,
    ): DeviceRemoteQuestionReceipt
    suspend fun cancelRemoteQuestion(peerId: String, question: DeviceRemoteQuestion): DeviceRemoteQuestionReceipt
    suspend fun steerRemoteTask(peerId: String, taskId: UUID, runID: UUID, text: String): DeviceRemoteSteerReceipt
    suspend fun stopRemoteTask(peerId: String, taskId: UUID, runID: UUID): DeviceRemoteStopReceipt
}

internal enum class DeviceRemoteListAvailability {
    LOADING,
    READY,
    REQUIRES_HOST_AUTHORIZATION,
    REQUIRES_PEER_UPDATE,
    UNPAIRED,
    FAILED,
}

internal enum class DeviceRemoteAction { APPROVAL, DENIAL, ANSWER, DECLINE, GUIDANCE, STOP }

/** Typed user-facing outcome; rendered in English or Simplified Chinese by the UI. */
internal sealed interface DeviceRemoteNotice {
    data object Stopped : DeviceRemoteNotice
    data class QuestionResult(val action: DeviceRemoteAction, val receipt: DeviceRemoteQuestionReceipt) : DeviceRemoteNotice {
        val applied get() = receipt.accepted && !receipt.alreadySettled
        val closed get() = receipt.accepted || receipt.alreadySettled
    }
    data class Unconfirmed(val action: DeviceRemoteAction) : DeviceRemoteNotice
    data object Revoked : DeviceRemoteNotice
    data class Failed(val action: DeviceRemoteAction) : DeviceRemoteNotice
    data object RunEndedBeforeGuidance : DeviceRemoteNotice
}

internal data class DeviceRemoteTaskListState(
    val availability: DeviceRemoteListAvailability = DeviceRemoteListAvailability.LOADING,
    val tasks: List<DeviceRemoteTaskSummary> = emptyList(),
    val totalCount: Int = 0,
    val hasMore: Boolean = false,
    val isLoadingMore: Boolean = false,
    val connectionLost: Boolean = false,
)

/**
 * Foreground-only paginated task list for one paired peer.
 *
 * Polling runs only while both [setVisible] and [setForeground] are true.
 * Hiding, backgrounding, unpairing or revoking bumps [sessionToken], so any
 * late reply from a retired view or revoked peer is discarded without touching
 * the current state. Read-only page loads may be retried by the next poll;
 * this controller never sends mutations.
 */
internal class DeviceRemoteTaskListController(
    private val gateway: DeviceRemoteTaskGateway,
    private val peerId: String,
    private val scope: CoroutineScope,
    private val pollIntervalMillis: Long = 1_500L,
) {
    private val mutable = MutableStateFlow(DeviceRemoteTaskListState())
    val state = mutable.asStateFlow()

    private val refreshMutex = Mutex()
    private var sessionToken = 0L
    private var loadedPages = 1
    private var nextOffset = 0
    private var visible = false
    private var foreground = false
    private var pollJob: Job? = null

    fun setVisible(value: Boolean) {
        if (visible == value) return
        visible = value
        updatePolling()
    }

    fun setForeground(value: Boolean) {
        if (foreground == value) return
        foreground = value
        updatePolling()
    }

    /** Immediately isolates this list from any in-flight request (peer switch, revoke, unpair). */
    fun invalidate() {
        sessionToken += 1
        loadedPages = 1
        nextOffset = 0
        pollJob?.cancel()
        pollJob = null
        mutable.value = DeviceRemoteTaskListState(
            availability = if (gateway.isPaired(peerId)) DeviceRemoteListAvailability.LOADING
                else DeviceRemoteListAvailability.UNPAIRED,
        )
        updatePolling()
    }

    private fun clearAccess(availability: DeviceRemoteListAvailability) {
        loadedPages = 1
        nextOffset = 0
        mutable.value = DeviceRemoteTaskListState(availability = availability)
        // A paired Mac can grant access while this sheet is open. Re-probe only
        // the read-only list after a delay; never replay a task command.
        updatePolling(afterRefresh = true)
    }

    private fun updatePolling(afterRefresh: Boolean = false) {
        val shouldPoll = visible && foreground && mutable.value.availability !in TERMINAL_AVAILABILITY
        sessionToken += 1
        pollJob?.cancel()
        pollJob = null
        if (!shouldPoll) return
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
        if (!gateway.isPaired(peerId)) {
            if (token == sessionToken) {
                clearAccess(DeviceRemoteListAvailability.UNPAIRED)
            }
            return
        }
        try {
            refreshMutex.withLock {
                val first = gateway.remoteTaskPage(peerId, offset = 0)
                if (token != sessionToken) return
                val merged = mutableListOf<DeviceRemoteTaskSummary>()
                val seen = HashSet<UUID>()
                for (task in first.tasks) if (seen.add(task.conversationID)) merged.add(task)
                var more = first.hasMore
                var pages = 1
                var offset = first.tasks.size
                if (loadedPages > 1 && more) {
                    for (pageIndex in 1 until loadedPages) {
                        val page = gateway.remoteTaskPage(
                            peerId,
                            offset = offset,
                        )
                        if (token != sessionToken) return
                        for (task in page.tasks) if (seen.add(task.conversationID)) merged.add(task)
                        more = page.hasMore
                        pages = pageIndex + 1
                        offset += page.tasks.size
                        if (!more || page.tasks.isEmpty()) break
                    }
                }
                if (token != sessionToken) return
                loadedPages = pages
                nextOffset = offset
                mutable.update {
                    it.copy(
                        availability = DeviceRemoteListAvailability.READY,
                        tasks = merged,
                        totalCount = first.totalCount,
                        hasMore = more && merged.size < first.totalCount,
                        connectionLost = false,
                    )
                }
                if (visible && foreground && pollJob?.isActive != true) updatePolling(afterRefresh = true)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (token != sessionToken) return
            when (failure.error) {
                DeviceHistorySyncError.UNSUPPORTED_VERSION ->
                    clearAccess(DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE)
                DeviceHistorySyncError.NOT_SHARED -> clearAccess(
                    if (gateway.isPaired(peerId)) DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION
                    else DeviceRemoteListAvailability.UNPAIRED,
                )
                else -> markConnectionLost(token)
            }
        } catch (failure: Exception) {
            markConnectionLost(token)
        }
    }

    private fun markConnectionLost(token: Long) {
        if (token != sessionToken) return
        mutable.update {
            it.copy(
                connectionLost = true,
                availability = if (it.tasks.isEmpty()) DeviceRemoteListAvailability.FAILED else it.availability,
            )
        }
    }

    suspend fun loadMore() = refreshMutex.withLock { loadMoreLocked() }

    private suspend fun loadMoreLocked() {
        val snapshot = mutable.value
        if (!snapshot.hasMore || snapshot.isLoadingMore) return
        val token = sessionToken
        mutable.update { it.copy(isLoadingMore = true) }
        try {
            val page = gateway.remoteTaskPage(peerId, offset = nextOffset)
            if (token != sessionToken) return
            val seen = snapshot.tasks.mapTo(HashSet()) { it.conversationID }
            val merged = snapshot.tasks + page.tasks.filter { seen.add(it.conversationID) }
            loadedPages += 1
            nextOffset += page.tasks.size
            mutable.update {
                it.copy(
                    tasks = merged,
                    totalCount = page.totalCount,
                    hasMore = page.hasMore,
                    connectionLost = false,
                )
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (token != sessionToken) return
            when (failure.error) {
                DeviceHistorySyncError.UNSUPPORTED_VERSION ->
                    clearAccess(DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE)
                DeviceHistorySyncError.NOT_SHARED -> clearAccess(
                    if (gateway.isPaired(peerId)) DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION
                    else DeviceRemoteListAvailability.UNPAIRED,
                )
                else -> mutable.update { it.copy(connectionLost = true) }
            }
        } catch (failure: Exception) {
            if (token == sessionToken) mutable.update { it.copy(connectionLost = true) }
        } finally {
            if (token == sessionToken) mutable.update { it.copy(isLoadingMore = false) }
        }
    }

    private companion object {
        val TERMINAL_AVAILABILITY = setOf(
            DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE,
            DeviceRemoteListAvailability.UNPAIRED,
        )
    }
}

// Equal snapshots can arrive with different ByteArray instances. Reset the
// review on a changed proposal, even if its run and call ID were reused.
internal val DeviceRemoteApproval.reviewKey
    get() = copy(argumentsJSON = null) to argumentsJSON?.let { java.nio.ByteBuffer.wrap(it).asReadOnlyBuffer() }

// A task can have a previous terminal while another run owns the screen.
internal val DeviceRemoteTaskDetail.currentTerminal: DeviceRemoteTerminalReceipt?
    get() {
        val receipt = lastTerminal ?: return null
        val snapshot = run
        if (isRunning || pendingApproval != null || pendingQuestion != null ||
            receipt.conversationID != conversationID || !receipt.unconfirmedReason.isNullOrBlank() ||
            snapshot != null && snapshot.runID != receipt.runID) return null
        if (receipt.outcome == DeviceRemoteTerminalOutcome.COMPLETED && snapshot != null &&
            (snapshot.phase != DeviceRemoteRunPhase.ENDED || snapshot.stopping)) return null
        return confirmedTerminal(receipt.runID)
    }

internal val DeviceRemoteTaskDetail.completedResultRun: UUID?
    get() = currentTerminal?.takeIf { it.outcome == DeviceRemoteTerminalOutcome.COMPLETED }?.runID

private val DeviceRemoteTaskDetail.roundID: UUID?
    get() = run?.runID ?: lastTerminal?.runID

private val DeviceRemoteTaskDetail.cancelling: Boolean
    get() = run?.let { it.isActive && (it.stopping || it.phase == DeviceRemoteRunPhase.CANCELLING) } == true

private fun DeviceRemoteNotice?.isStopError() =
    this is DeviceRemoteNotice.Failed && action == DeviceRemoteAction.STOP ||
        this is DeviceRemoteNotice.Unconfirmed && action == DeviceRemoteAction.STOP

internal data class DeviceRemoteTaskDetailState(
    val detail: DeviceRemoteTaskDetail? = null,
    val failed: Boolean = false,
    val connectionLost: Boolean = false,
    val actionInFlight: Boolean = false,
    val stoppingRunID: UUID? = null,
    val notice: DeviceRemoteNotice? = null,
    // Keep an outstanding system picker mounted, but fence taps until a live read.
    val rechecking: Boolean = false,
    // A pause and the next read may be conflated into one Compose frame.
    val decisionEpoch: Long = 0L,
) {
    val confirmedTerminal: DeviceRemoteTerminalReceipt?
        get() = detail?.currentTerminal?.takeIf { it.runID == stoppingRunID }

    val isStopping: Boolean
        get() = detail?.cancelling == true || (stoppingRunID != null && confirmedTerminal == null)

    val visibleTerminal: DeviceRemoteTerminalReceipt?
        get() = if (failed || connectionLost || isStopping) null else detail?.currentTerminal

    val resultRunID: UUID?
        get() = if (actionInFlight || visibleTerminal == null) null else detail?.completedResultRun

    val failedWithoutOutput: Boolean
        get() = visibleTerminal?.outcome == DeviceRemoteTerminalOutcome.FAILED && detail?.run?.answerText.isNullOrBlank()

    val showIncompleteOutput: Boolean
        get() = when (visibleTerminal?.outcome) {
            DeviceRemoteTerminalOutcome.FAILED -> !failedWithoutOutput
            DeviceRemoteTerminalOutcome.INTERRUPTED -> true
            else -> false
        }

    val canInteractWithRun: Boolean
        get() = detail?.run?.let { it.isActive && !isStopping && !actionInFlight && !rechecking && !failed && !connectionLost } == true
}

/**
 * Foreground-only live detail and command controller for one remote task.
 *
 * Commands are sent at most once per user action. A disconnect during a
 * command drops the connection and reconciles via a read-only [refresh];
 * the command is never resent automatically. A tap locks the command, not the run.
 * Only an accepted stop or a cancelling host snapshot signals stopping.
 */
internal class DeviceRemoteTaskDetailController(
    private val gateway: DeviceRemoteTaskGateway,
    private val peerId: String,
    private val taskId: UUID,
    private val scope: CoroutineScope,
    private val pollIntervalMillis: Long = 1_000L,
) {
    private val mutable = MutableStateFlow(DeviceRemoteTaskDetailState())
    val state = mutable.asStateFlow()

    private var sessionToken = 0L
    private var commandOwner: Any? = null
    private var visible = false
    private var foreground = false
    private var pollJob: Job? = null

    fun setVisible(value: Boolean) {
        if (visible == value) return
        visible = value
        updatePolling()
    }

    fun setForeground(value: Boolean) {
        if (foreground == value) return
        foreground = value
        updatePolling()
    }

    fun invalidate() {
        commandOwner = null
        sessionToken += 1
        pollJob?.cancel()
        pollJob = null
        mutable.value = DeviceRemoteTaskDetailState(
            failed = !gateway.isPaired(peerId),
        )
        updatePolling()
    }

    // Fence delayed reads and commands immediately, even if the device remains paired.
    private fun clearAccess() {
        commandOwner = null
        mutable.value = DeviceRemoteTaskDetailState(failed = true, notice = DeviceRemoteNotice.Revoked)
        updatePolling()
    }

    private fun updatePolling(afterRefresh: Boolean = false) {
        val shouldPoll = visible && foreground && !mutable.value.failed
        sessionToken += 1
        pollJob?.cancel()
        pollJob = null
        if (!shouldPoll) {
            mutable.update {
                if (it.detail == null) it else it.copy(rechecking = true, decisionEpoch = sessionToken)
            }
            return
        }
        val token = sessionToken
        pollJob = scope.launch {
            if (afterRefresh) delay(pollIntervalMillis)
            while (isActive && token == sessionToken) {
                refresh()
                if (!isActive || token != sessionToken || mutable.value.failed) break
                delay(pollIntervalMillis)
            }
        }
    }

    // A toolbar refresh can overlap polling. Reject a delayed delivery, but
    // never ignore loss of access for this live session.
    private var issuedRead = 0L
    private var settledRead = 0L

    suspend fun refresh() {
        if (!gateway.isPaired(peerId)) return clearAccess()
        val token = sessionToken
        if (mutable.value.rechecking && (!visible || !foreground)) return
        val read = ++issuedRead
        try {
            val next = gateway.remoteTaskDetail(peerId, taskId)
            if (token != sessionToken) return
            if (!gateway.isPaired(peerId)) return clearAccess()
            if (read < settledRead) return
            settledRead = read
            mutable.update {
                val terminal = next.currentTerminal
                val changedRun = next.roundID != it.detail?.roundID
                it.copy(
                    detail = next,
                    rechecking = false,
                    failed = false,
                    connectionLost = false,
                    stoppingRunID = if (changedRun) null else it.stoppingRunID,
                    notice = when {
                        it.notice == DeviceRemoteNotice.Revoked -> null
                        it.notice is DeviceRemoteNotice.QuestionResult &&
                            (next.run?.runID != it.detail?.run?.runID ||
                                next.pendingQuestion?.cardIdentity != it.detail?.pendingQuestion?.cardIdentity) -> null
                        !changedRun && terminal?.outcome == DeviceRemoteTerminalOutcome.CANCELLED &&
                            terminal.runID == it.stoppingRunID -> DeviceRemoteNotice.Stopped
                        it.notice == DeviceRemoteNotice.Stopped -> null
                        it.notice.isStopError() && (changedRun || terminal != null || next.cancelling) -> null
                        else -> it.notice
                    },
                )
            }
            if (visible && foreground && pollJob?.isActive != true) updatePolling(afterRefresh = true)
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (token != sessionToken) return
            when (failure.error) {
                DeviceHistorySyncError.NOT_SHARED, DeviceHistorySyncError.UNSUPPORTED_VERSION -> {
                    clearAccess()
                }
                else -> markConnectionLost(token, read)
            }
        } catch (failure: Exception) {
            markConnectionLost(token, read)
        }
    }

    private fun markConnectionLost(token: Long, read: Long) {
        if (token != sessionToken || read < settledRead) return
        settledRead = read
        mutable.update {
            it.copy(connectionLost = true, failed = it.detail == null,
                notice = it.notice.takeUnless { notice -> notice == DeviceRemoteNotice.Stopped })
        }
    }

    private suspend fun runCommand(
        action: DeviceRemoteAction,
        reconciled: () -> Boolean = { false },
        operation: suspend () -> Unit,
    ) {
        if (!gateway.isPaired(peerId)) return clearAccess()
        val snapshot = mutable.value
        if (snapshot.failed || snapshot.connectionLost || snapshot.detail == null ||
            snapshot.actionInFlight || snapshot.rechecking) return
        val token = sessionToken
        val owner = Any()
        commandOwner = owner
        mutable.update { it.copy(actionInFlight = true, notice = null) }
        try {
            operation()
            if (token == sessionToken) refresh()
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (token != sessionToken) return
            when (failure.error) {
                DeviceHistorySyncError.DISCONNECTED -> {
                    refresh()
                    if (token == sessionToken && !reconciled()) {
                        mutable.update { it.copy(notice = DeviceRemoteNotice.Unconfirmed(action)) }
                    }
                }
                DeviceHistorySyncError.NOT_SHARED, DeviceHistorySyncError.UNSUPPORTED_VERSION -> clearAccess()
                else -> {
                    val unverified = failure.error == DeviceHistorySyncError.INVALID_RESPONSE &&
                        (action == DeviceRemoteAction.ANSWER || action == DeviceRemoteAction.DECLINE)
                    mutable.update { it.copy(notice = if (unverified) DeviceRemoteNotice.Unconfirmed(action)
                        else DeviceRemoteNotice.Failed(action)) }
                    refresh()
                }
            }
        } catch (failure: Exception) {
            if (token != sessionToken) return
            mutable.update { it.copy(notice = DeviceRemoteNotice.Failed(action)) }
            refresh()
        } finally {
            // Backgrounding invalidates delivery, not the outstanding operation.
            // Only its own completion can unlock it. Reconcile by reading, never by replay.
            if (commandOwner === owner) {
                commandOwner = null
                val crossedPause = token != sessionToken
                mutable.update { it.copy(actionInFlight = false, rechecking = it.rechecking || crossedPause) }
                if (crossedPause && visible && foreground) updatePolling()
            }
        }
    }

    suspend fun resolveApproval(approval: DeviceRemoteApproval, decision: DeviceRemoteApprovalDecision) {
        val reviewed = approval.reviewKey
        if (mutable.value.detail?.pendingApproval?.reviewKey != reviewed) return
        // Validate remember scopes locally before any bytes reach the wire.
        val validated = decision.validated(approval)
        val action = if (validated.allow) DeviceRemoteAction.APPROVAL else DeviceRemoteAction.DENIAL
        runCommand(action, reconciled = { mutable.value.detail?.pendingApproval?.reviewKey != reviewed }) {
            gateway.resolveRemoteApproval(peerId, approval, validated)
        }
    }

    suspend fun answerQuestion(
        question: DeviceRemoteQuestion,
        item: DeviceRemoteQuestionItem,
        answer: DeviceRemoteQuestionAnswer,
    ) {
        val validated = item.validated(answer)
        val pending = mutable.value.detail?.pendingQuestion ?: return
        if (pending.cardIdentity != question.cardIdentity || pending.currentQuestion != item) return
        questionCommand(question, DeviceRemoteAction.ANSWER) {
            gateway.answerRemoteQuestion(peerId, question, item, validated)
        }
    }

    suspend fun cancelQuestion(question: DeviceRemoteQuestion) {
        if (mutable.value.detail?.pendingQuestion?.cardIdentity != question.cardIdentity) return
        questionCommand(question, DeviceRemoteAction.DECLINE) {
            gateway.cancelRemoteQuestion(peerId, question)
        }
    }

    // A disappearing card cannot tell us which answer won. Only the command receipt can.
    private suspend fun questionCommand(
        question: DeviceRemoteQuestion,
        action: DeviceRemoteAction,
        send: suspend () -> DeviceRemoteQuestionReceipt,
    ) {
        fun sameCard(detail: DeviceRemoteTaskDetail?): Boolean {
            val current = detail?.pendingQuestion ?: return false
            return current.conversationID == question.conversationID && current.runID == question.runID &&
                current.requestID == question.requestID && current.toolCallID == question.toolCallID &&
                current.currentQuestion == question.currentQuestion && current.state == question.state
        }
        if (!sameCard(mutable.value.detail)) return
        runCommand(action) {
            val owner = commandOwner
            val outcome = DeviceRemoteNotice.QuestionResult(action, send())
            if (owner != null && owner === commandOwner && gateway.isPaired(peerId)) mutable.update {
                val detail = it.detail
                if (detail == null || detail.run?.let { run -> run.runID != question.runID } == true ||
                    (detail.pendingQuestion != null && !sameCard(detail))) it
                else it.copy(notice = outcome,
                    detail = if (outcome.closed) detail.copy(pendingQuestion = null) else detail)
            }
        }
    }

    suspend fun steer(text: String, expectedRun: UUID? = mutable.value.detail?.run?.runID): Boolean {
        val run = mutable.value.detail?.run ?: return false
        if (run.runID != expectedRun || !mutable.value.canInteractWithRun) return false
        val trimmed = text.trim { it.isWhitespace() }
        if (trimmed.isEmpty()) return false
        // Local bound check identical to DeviceRemoteControlRequest.Steer.validated().
        DeviceRemoteControlRequest.Steer(UUID.randomUUID(), taskId, run.runID, text).validated()
        val token = sessionToken
        var accepted = false
        runCommand(DeviceRemoteAction.GUIDANCE) {
            val receipt = gateway.steerRemoteTask(peerId, taskId, run.runID, text)
            accepted = receipt.accepted
            if (!receipt.accepted && token == sessionToken) {
                mutable.update { it.copy(notice = DeviceRemoteNotice.RunEndedBeforeGuidance) }
            }
        }
        return accepted && token == sessionToken
    }

    suspend fun stopTask(expectedRun: UUID? = mutable.value.detail?.run?.runID) {
        val run = mutable.value.detail?.run ?: return
        if (run.runID != expectedRun || !mutable.value.canInteractWithRun || mutable.value.stoppingRunID != null) return
        val token = sessionToken
        runCommand(DeviceRemoteAction.STOP) {
            // runCommand owns the in-flight lock and the subsequent read-only refresh.
            // A busy journal, lost receipt or rejected stop must never latch that lock.
            val owner = commandOwner
            val failed = DeviceRemoteNotice.Failed(DeviceRemoteAction.STOP)
            val unknown = DeviceRemoteNotice.Unconfirmed(DeviceRemoteAction.STOP)
            val notice: DeviceRemoteNotice? = try {
                val receipt = gateway.stopRemoteTask(peerId, taskId, run.runID)
                when {
                    receipt.accepted -> null
                    receipt.terminal?.confirmed == true -> unknown // The run may have finished naturally.
                    else -> failed
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (failure: DeviceHistorySyncException) {
                when (failure.error) {
                    DeviceHistorySyncError.NOT_SHARED, DeviceHistorySyncError.UNSUPPORTED_VERSION -> throw failure
                    DeviceHistorySyncError.BUSY, DeviceHistorySyncError.CONFLICT -> failed
                    else -> unknown
                }
            } catch (_: Exception) {
                unknown
            }
            if (token != sessionToken || owner !== commandOwner) return@runCommand
            mutable.update { state ->
                val detail = state.detail
                if (detail == null || detail.conversationID != taskId || detail.run?.runID != run.runID ||
                    !detail.isRunning) state
                else state.copy(
                    stoppingRunID = if (notice == null) run.runID else null,
                    notice = notice.takeUnless { detail.cancelling },
                )
            }
        }
    }
}
