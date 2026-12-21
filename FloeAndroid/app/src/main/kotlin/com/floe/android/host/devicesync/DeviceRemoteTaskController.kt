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
import com.floe.android.core.devicelink.DeviceRemoteSteerReceipt
import com.floe.android.core.devicelink.DeviceRemoteStopReceipt
import com.floe.android.core.devicelink.DeviceRemoteTaskDetail
import com.floe.android.core.devicelink.DeviceRemoteTaskPage
import com.floe.android.core.devicelink.DeviceRemoteTaskSummary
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
        pollJob?.cancel()
        pollJob = null
        mutable.value = DeviceRemoteTaskListState(
            availability = if (gateway.isPaired(peerId)) DeviceRemoteListAvailability.LOADING
                else DeviceRemoteListAvailability.UNPAIRED,
        )
        updatePolling()
    }

    private fun updatePolling() {
        val shouldPoll = visible && foreground && mutable.value.availability !in TERMINAL_AVAILABILITY
        sessionToken += 1
        pollJob?.cancel()
        pollJob = null
        if (!shouldPoll) return
        val token = sessionToken
        pollJob = scope.launch {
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
                mutable.update { it.copy(availability = DeviceRemoteListAvailability.UNPAIRED) }
                updatePolling()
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
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (token != sessionToken) return
            when (failure.error) {
                DeviceHistorySyncError.UNSUPPORTED_VERSION -> {
                    mutable.update { it.copy(availability = DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE) }
                    updatePolling()
                }
                DeviceHistorySyncError.NOT_SHARED -> {
                    mutable.update {
                        it.copy(
                            availability = if (gateway.isPaired(peerId)) {
                                DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION
                            } else {
                                DeviceRemoteListAvailability.UNPAIRED
                            },
                        )
                    }
                    updatePolling()
                }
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
                DeviceHistorySyncError.UNSUPPORTED_VERSION -> {
                    mutable.update { it.copy(availability = DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE) }
                    updatePolling()
                }
                DeviceHistorySyncError.NOT_SHARED -> {
                    mutable.update {
                        it.copy(
                            availability = if (gateway.isPaired(peerId)) {
                                DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION
                            } else {
                                DeviceRemoteListAvailability.UNPAIRED
                            },
                        )
                    }
                    updatePolling()
                }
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
            DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION,
            DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE,
            DeviceRemoteListAvailability.UNPAIRED,
        )
    }
}

internal data class DeviceRemoteTaskDetailState(
    val detail: DeviceRemoteTaskDetail? = null,
    val failed: Boolean = false,
    val connectionLost: Boolean = false,
    val actionInFlight: Boolean = false,
    val stoppingRunID: UUID? = null,
    val notice: DeviceRemoteNotice? = null,
) {
    val isStopping: Boolean
        get() = stoppingRunID?.let { detail?.confirmedTerminal(it) == null } == true

    val confirmedTerminal: com.floe.android.core.devicelink.DeviceRemoteTerminalReceipt?
        get() = stoppingRunID?.let { detail?.confirmedTerminal(it) }

    val canInteractWithRun: Boolean
        get() = detail?.run?.let { it.isActive && !isStopping && !actionInFlight } == true
}

/**
 * Foreground-only live detail and command controller for one remote task.
 *
 * Commands are sent at most once per user action. A disconnect during a
 * command drops the connection and reconciles via a read-only [refresh];
 * the command is never resent automatically. A stop stays "stopping" until
 * the host's detail proves a durable terminal receipt via [confirmedTerminal].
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
        sessionToken += 1
        pollJob?.cancel()
        pollJob = null
        mutable.value = DeviceRemoteTaskDetailState(
            failed = !gateway.isPaired(peerId),
        )
        updatePolling()
    }

    private fun updatePolling() {
        val shouldPoll = visible && foreground && !mutable.value.failed
        sessionToken += 1
        pollJob?.cancel()
        pollJob = null
        if (!shouldPoll) return
        val token = sessionToken
        pollJob = scope.launch {
            while (isActive && token == sessionToken) {
                refresh()
                if (!isActive || token != sessionToken || mutable.value.failed) break
                delay(pollIntervalMillis)
            }
        }
    }

    suspend fun refresh() {
        val token = sessionToken
        try {
            val next = gateway.remoteTaskDetail(peerId, taskId)
            if (token != sessionToken) return
            mutable.update {
                val confirmed = it.stoppingRunID?.let { run -> next.confirmedTerminal(run) } != null
                it.copy(
                    detail = next,
                    failed = false,
                    connectionLost = false,
                    notice = if (confirmed) DeviceRemoteNotice.Stopped else it.notice,
                )
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (failure: DeviceHistorySyncException) {
            if (token != sessionToken) return
            when (failure.error) {
                DeviceHistorySyncError.NOT_SHARED, DeviceHistorySyncError.UNSUPPORTED_VERSION -> {
                    mutable.update { it.copy(failed = true) }
                    updatePolling()
                }
                else -> markConnectionLost(token)
            }
        } catch (failure: Exception) {
            markConnectionLost(token)
        }
    }

    private fun markConnectionLost(token: Long) {
        if (token != sessionToken) return
        mutable.update {
            it.copy(connectionLost = true, failed = it.detail == null)
        }
    }

    private suspend fun runCommand(
        action: DeviceRemoteAction,
        reconciled: () -> Boolean = { false },
        operation: suspend () -> Unit,
    ) {
        if (mutable.value.actionInFlight) return
        val token = sessionToken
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
                DeviceHistorySyncError.NOT_SHARED -> {
                    mutable.update { it.copy(notice = DeviceRemoteNotice.Revoked) }
                    refresh()
                }
                else -> {
                    mutable.update { it.copy(notice = DeviceRemoteNotice.Failed(action)) }
                    refresh()
                }
            }
        } catch (failure: Exception) {
            if (token != sessionToken) return
            mutable.update { it.copy(notice = DeviceRemoteNotice.Failed(action)) }
            refresh()
        } finally {
            if (token == sessionToken) mutable.update { it.copy(actionInFlight = false) }
        }
    }

    suspend fun resolveApproval(approval: DeviceRemoteApproval, decision: DeviceRemoteApprovalDecision) {
        // Validate remember scopes locally before any bytes reach the wire.
        val validated = decision.validated(approval)
        val action = if (validated.allow) DeviceRemoteAction.APPROVAL else DeviceRemoteAction.DENIAL
        runCommand(action, reconciled = { mutable.value.detail?.pendingApproval?.id != approval.id }) {
            gateway.resolveRemoteApproval(peerId, approval, validated)
        }
    }

    suspend fun answerQuestion(
        question: DeviceRemoteQuestion,
        item: DeviceRemoteQuestionItem,
        answer: DeviceRemoteQuestionAnswer,
    ) {
        val validated = item.validated(answer)
        runCommand(DeviceRemoteAction.ANSWER, reconciled = {
            mutable.value.detail?.pendingQuestion?.cardIdentity != question.cardIdentity
        }) {
            gateway.answerRemoteQuestion(peerId, question, item, validated)
        }
    }

    suspend fun cancelQuestion(question: DeviceRemoteQuestion) {
        runCommand(DeviceRemoteAction.DECLINE, reconciled = {
            mutable.value.detail?.pendingQuestion?.cardIdentity != question.cardIdentity
        }) {
            gateway.cancelRemoteQuestion(peerId, question)
        }
    }

    suspend fun steer(text: String): Boolean {
        val run = mutable.value.detail?.run ?: return false
        if (!run.isActive || mutable.value.isStopping) return false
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

    suspend fun stopTask() {
        val run = mutable.value.detail?.run ?: return
        if (!run.isActive || mutable.value.stoppingRunID != null) return
        val token = sessionToken
        mutable.update { it.copy(stoppingRunID = run.runID) }
        runCommand(DeviceRemoteAction.STOP, reconciled = {
            mutable.value.detail?.confirmedTerminal(run.runID) != null
        }) {
            gateway.stopRemoteTask(peerId, taskId, run.runID)
        }
        if (token != sessionToken) return
        refresh()
        if (token == sessionToken && mutable.value.detail?.confirmedTerminal(run.runID) != null) {
            mutable.update { it.copy(notice = DeviceRemoteNotice.Stopped) }
        }
    }
}
