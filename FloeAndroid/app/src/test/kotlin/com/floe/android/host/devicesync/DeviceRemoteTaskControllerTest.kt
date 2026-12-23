// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistorySyncError
import com.floe.android.core.devicelink.DeviceHistorySyncException
import com.floe.android.core.devicelink.DeviceRemoteApproval
import com.floe.android.core.devicelink.DeviceRemoteApprovalDecision
import com.floe.android.core.devicelink.DeviceRemoteApprovalReceipt
import com.floe.android.core.devicelink.DeviceRemoteApprovalResolution
import com.floe.android.core.devicelink.DeviceRemoteFileGrantScope
import com.floe.android.core.devicelink.DeviceRemoteQuestion
import com.floe.android.core.devicelink.DeviceRemoteQuestionAnswer
import com.floe.android.core.devicelink.DeviceRemoteQuestionItem
import com.floe.android.core.devicelink.DeviceRemoteQuestionOption
import com.floe.android.core.devicelink.DeviceRemoteQuestionReceipt
import com.floe.android.core.devicelink.DeviceRemoteQuestionSelectionMode
import com.floe.android.core.devicelink.DeviceRemoteRunPhase
import com.floe.android.core.devicelink.DeviceRemoteRunSnapshot
import com.floe.android.core.devicelink.DeviceRemoteSteerReceipt
import com.floe.android.core.devicelink.DeviceRemoteStopReceipt
import com.floe.android.core.devicelink.DeviceRemoteTaskDetail
import com.floe.android.core.devicelink.DeviceRemoteTaskPage
import com.floe.android.core.devicelink.DeviceRemoteTaskSummary
import com.floe.android.core.devicelink.DeviceRemoteTerminalOutcome
import com.floe.android.core.devicelink.DeviceRemoteTerminalReceipt
import com.floe.android.core.devicelink.DeviceRemoteToolGrantScope
import java.util.UUID
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.async
import kotlinx.coroutines.delay
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class DeviceRemoteTaskControllerTest {
    private val peerId = "peer-mac-1"
    private val taskId = UUID.fromString("10000000-0000-0000-0000-0000000000a1")
    private val runId = UUID.fromString("20000000-0000-0000-0000-0000000000b2")
    private val workspaceId = UUID.fromString("30000000-0000-0000-0000-0000000000c3")

    private inner class FakeGateway(private val pairedPeer: String = peerId) : DeviceRemoteTaskGateway {
        var paired = true
        var pageHandler: suspend (Int) -> DeviceRemoteTaskPage = { offset ->
            DeviceRemoteTaskPage(offset, 0, false, emptyList())
        }
        var detailHandler: suspend () -> DeviceRemoteTaskDetail = {
            DeviceRemoteTaskDetail(taskId, "Report")
        }
        var approvalCalls = 0
        var approvalHandler: suspend () -> DeviceRemoteApprovalReceipt = {
            DeviceRemoteApprovalReceipt(UUID.randomUUID(), DeviceRemoteApprovalResolution.ACCEPTED)
        }
        var answerCalls = 0
        var cancelCalls = 0
        var steerCalls = 0
        var stopCalls = 0
        var stopHandler: suspend () -> DeviceRemoteStopReceipt = {
            DeviceRemoteStopReceipt(UUID.randomUUID(), true, null)
        }

        override fun isPaired(peerId: String): Boolean = paired && peerId == pairedPeer

        override suspend fun remoteTaskPage(peerId: String, offset: Int): DeviceRemoteTaskPage = pageHandler(offset)

        override suspend fun remoteTaskDetail(peerId: String, taskId: UUID): DeviceRemoteTaskDetail = detailHandler()

        override suspend fun resolveRemoteApproval(
            peerId: String,
            approval: DeviceRemoteApproval,
            decision: DeviceRemoteApprovalDecision,
        ): DeviceRemoteApprovalReceipt {
            approvalCalls += 1
            return approvalHandler()
        }

        override suspend fun answerRemoteQuestion(
            peerId: String,
            question: DeviceRemoteQuestion,
            item: DeviceRemoteQuestionItem,
            answer: DeviceRemoteQuestionAnswer,
        ): DeviceRemoteQuestionReceipt {
            answerCalls += 1
            return DeviceRemoteQuestionReceipt(UUID.randomUUID(), true)
        }

        override suspend fun cancelRemoteQuestion(peerId: String, question: DeviceRemoteQuestion): DeviceRemoteQuestionReceipt {
            cancelCalls += 1
            return DeviceRemoteQuestionReceipt(UUID.randomUUID(), true)
        }

        override suspend fun steerRemoteTask(peerId: String, taskId: UUID, runID: UUID, text: String): DeviceRemoteSteerReceipt {
            steerCalls += 1
            return DeviceRemoteSteerReceipt(UUID.randomUUID(), true, UUID.randomUUID(), true)
        }

        override suspend fun stopRemoteTask(peerId: String, taskId: UUID, runID: UUID): DeviceRemoteStopReceipt {
            stopCalls += 1
            return stopHandler()
        }
    }

    private fun summary(index: Int) = DeviceRemoteTaskSummary(UUID.nameUUIDFromBytes("task-$index".toByteArray()), "Task $index")

    @Test
    fun listPaginatesLoadMoreAndRefreshesLoadedPages() = runBlocking {
        val gateway = FakeGateway()
        val all = (0 until 450).map(::summary)
        val offsets = mutableListOf<Int>()
        gateway.pageHandler = { offset ->
            offsets += offset
            val slice = all.drop(offset).take(200)
            DeviceRemoteTaskPage(offset, all.size, offset + slice.size < all.size, slice)
        }
        val controller = DeviceRemoteTaskListController(gateway, peerId, this, pollIntervalMillis = 60_000)
        controller.refresh()
        assertEquals(200, controller.state.value.tasks.size)
        assertTrue(controller.state.value.hasMore)

        controller.loadMore()
        assertEquals(400, controller.state.value.tasks.size)
        assertTrue(controller.state.value.hasMore)

        controller.refresh()
        assertEquals(400, controller.state.value.tasks.size)
        assertTrue(controller.state.value.hasMore)
        controller.loadMore()
        assertEquals(450, controller.state.value.tasks.size)
        assertFalse(controller.state.value.hasMore)
        assertEquals(listOf(0, 200, 0, 200, 400), offsets)
    }

    @Test
    fun listDistinguishesLegacyUnauthorizedUnpairedAndFailed() = runBlocking {
        val gateway = FakeGateway()
        val controller = DeviceRemoteTaskListController(gateway, peerId, this, pollIntervalMillis = 60_000)

        gateway.pageHandler = { throw DeviceHistorySyncException(DeviceHistorySyncError.UNSUPPORTED_VERSION) }
        controller.refresh()
        assertEquals(DeviceRemoteListAvailability.REQUIRES_PEER_UPDATE, controller.state.value.availability)

        gateway.pageHandler = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
        controller.refresh()
        assertEquals(DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION, controller.state.value.availability)

        gateway.paired = false
        controller.refresh()
        assertEquals(DeviceRemoteListAvailability.UNPAIRED, controller.state.value.availability)

        gateway.paired = true
        gateway.pageHandler = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        controller.refresh()
        assertEquals(DeviceRemoteListAvailability.FAILED, controller.state.value.availability)
        assertTrue(controller.state.value.connectionLost)
    }

    @Test
    fun lateListResultAfterInvalidationIsDiscarded() = runBlocking {
        val gateway = FakeGateway()
        val gate = CompletableDeferred<Unit>()
        gateway.pageHandler = {
            gate.await()
            DeviceRemoteTaskPage(0, 1, false, listOf(summary(1)))
        }
        val controller = DeviceRemoteTaskListController(gateway, peerId, this, pollIntervalMillis = 60_000)
        val pending = async { controller.refresh() }
        yield()
        gateway.paired = false
        controller.invalidate()
        gate.complete(Unit)
        pending.await()
        assertEquals(DeviceRemoteListAvailability.UNPAIRED, controller.state.value.availability)
        assertTrue(controller.state.value.tasks.isEmpty())
    }

    @Test
    fun revokedListDropsRowsAndPollingRestartsWithoutManualRefresh() = runBlocking {
        val gateway = FakeGateway()
        val controller = DeviceRemoteTaskListController(gateway, peerId, this, pollIntervalMillis = 20)
        var reads = 0
        gateway.pageHandler = { offset ->
            reads++
            if (offset != 0) throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED)
            DeviceRemoteTaskPage(0, 2, true, listOf(summary(0)))
        }
        controller.setVisible(true)
        controller.setForeground(true)
        try {
            yield()
            controller.loadMore()
            assertEquals(DeviceRemoteListAvailability.REQUIRES_HOST_AUTHORIZATION, controller.state.value.availability)
            assertTrue(controller.state.value.tasks.isEmpty())
            assertFalse(controller.state.value.hasMore)
            assertFalse(controller.state.value.isLoadingMore)
            kotlinx.coroutines.withTimeout(2000) {
                while (controller.state.value.availability != DeviceRemoteListAvailability.READY) delay(5)
            }
            val last = reads
            kotlinx.coroutines.withTimeout(2000) { while (reads == last) delay(5) }
        } finally {
            controller.setVisible(false)
        }
    }

    @Test
    fun revocationBeatsLateReadAndRegrantOnlyRestoresFreshDetail() = runBlocking {
        val gateway = FakeGateway()
        val controller = DeviceRemoteTaskDetailController(gateway, peerId, taskId, this, pollIntervalMillis = 20)
        val old = DeviceRemoteTaskDetail(taskId, "Old", run = DeviceRemoteRunSnapshot(
            runId, 1_778_305_200_000L, phase = DeviceRemoteRunPhase.RUNNING,
        ))
        gateway.detailHandler = { old }
        controller.setVisible(true)
        controller.setForeground(true)
        try {
            yield()
            assertEquals("Old", controller.state.value.detail?.title)
            val gate = CompletableDeferred<Unit>()
            gateway.detailHandler = { gate.await(); old }
            val inflight = async { controller.refresh() }
            yield()
            gateway.detailHandler = { throw DeviceHistorySyncException(DeviceHistorySyncError.NOT_SHARED) }
            controller.refresh()
            gate.complete(Unit)
            inflight.await()
            assertNull(controller.state.value.detail)
            assertTrue(controller.state.value.failed)
            assertFalse(controller.steer("stale"))
            controller.stopTask()
            assertEquals(0, gateway.steerCalls + gateway.stopCalls)
            var reads = 0
            gateway.detailHandler = { reads++; DeviceRemoteTaskDetail(taskId, "New") }
            controller.refresh()
            assertNull(controller.state.value.notice)
            assertEquals("New", controller.state.value.detail?.title)
            kotlinx.coroutines.withTimeout(2000) { while (reads < 2) delay(5) }
        } finally {
            controller.setVisible(false)
        }
    }

    @Test
    fun switchingPeersDiscardsDelayedDetailAndNeverReusesThePreviousApproval() = runBlocking {
        val first = FakeGateway()
        val old = DeviceRemoteTaskDetailController(first, peerId, taskId, this)
        val gate = CompletableDeferred<Unit>()
        val approval = DeviceRemoteApproval(
            conversationID = taskId, runID = runId, workspaceID = workspaceId,
            callID = "old", toolName = "workspace.writeFile",
        )
        first.detailHandler = { gate.await(); DeviceRemoteTaskDetail(taskId, "Old", pendingApproval = approval) }
        val pending = async { old.refresh() }
        yield()
        old.invalidate()
        val next = FakeGateway("peer-mac-2")
        val second = DeviceRemoteTaskDetailController(next, "peer-mac-2", taskId, this)
        second.refresh()
        gate.complete(Unit)
        pending.await()
        old.resolveApproval(approval, DeviceRemoteApprovalDecision.DENY)
        second.resolveApproval(approval, DeviceRemoteApprovalDecision.DENY)
        assertNull(old.state.value.detail)
        assertEquals("Report", second.state.value.detail?.title)
        assertNull(second.state.value.detail?.pendingApproval)
        assertEquals(0, first.approvalCalls + next.approvalCalls)
    }

    @Test
    fun pollingRunsOnlyWhileVisibleAndForeground() = runBlocking {
        val gateway = FakeGateway()
        var calls = 0
        gateway.pageHandler = {
            calls += 1
            DeviceRemoteTaskPage(0, 0, false, emptyList())
        }
        val controller = DeviceRemoteTaskListController(gateway, peerId, this, pollIntervalMillis = 20)
        controller.setVisible(true)
        controller.setForeground(false)
        delay(70)
        assertEquals(0, calls)

        controller.setForeground(true)
        delay(75)
        assertTrue("Expected foreground polling, got $calls", calls >= 2)

        controller.setForeground(false)
        val atBackground = calls
        delay(70)
        assertEquals(atBackground, calls)

        controller.setVisible(false)
        controller.setForeground(true)
        delay(70)
        assertEquals(atBackground, calls)
    }

    @Test
    fun disconnectedApprovalReconcilesFromReadWithoutResending() = runBlocking {
        val gateway = FakeGateway()
        val approval = DeviceRemoteApproval(
            conversationID = taskId, runID = runId, workspaceID = workspaceId,
            callID = "call-1", toolName = "workspace.writeFile",
            rememberFileScopes = listOf(DeviceRemoteFileGrantScope.TASK),
        )
        var pending: DeviceRemoteApproval? = approval
        gateway.detailHandler = { DeviceRemoteTaskDetail(taskId, "Report", pendingApproval = pending) }
        // Mac applied the approval, but the reply was lost on the wire.
        gateway.approvalHandler = {
            pending = null
            throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED)
        }
        val controller = DeviceRemoteTaskDetailController(gateway, peerId, taskId, this, pollIntervalMillis = 60_000)
        controller.refresh()
        controller.resolveApproval(approval, DeviceRemoteApprovalDecision.allow(DeviceRemoteFileGrantScope.TASK))

        assertEquals(1, gateway.approvalCalls)
        assertNull("Reconciled read proves approval is no longer pending", controller.state.value.detail?.pendingApproval)
        assertNull("Observed state wins; no false unconfirmed warning", controller.state.value.notice)

        // When the read cannot prove the mutation applied, surface unconfirmed — still without resending.
        pending = approval
        controller.refresh()
        gateway.approvalHandler = { throw DeviceHistorySyncException(DeviceHistorySyncError.DISCONNECTED) }
        controller.resolveApproval(approval, DeviceRemoteApprovalDecision.DENY)
        assertEquals(2, gateway.approvalCalls)
        assertEquals(DeviceRemoteNotice.Unconfirmed(DeviceRemoteAction.DENIAL), controller.state.value.notice)
    }

    @Test
    fun controlsStayBoundToTheDisplayedRunAndRejectedStopAllowsRetry() = runBlocking {
        val gateway = FakeGateway()
        val next = UUID.randomUUID()
        gateway.detailHandler = {
            DeviceRemoteTaskDetail(taskId, "Report", run = DeviceRemoteRunSnapshot(next, 1_778_305_200_000L))
        }
        val controller = DeviceRemoteTaskDetailController(gateway, peerId, taskId, this)
        controller.refresh()
        controller.stopTask(runId)
        assertFalse(controller.steer("Old instruction", runId))
        assertEquals(0, gateway.stopCalls + gateway.steerCalls)
        gateway.stopHandler = { DeviceRemoteStopReceipt(UUID.randomUUID(), accepted = false) }
        controller.stopTask(next)
        assertFalse(controller.state.value.isStopping)
        assertEquals(DeviceRemoteNotice.Failed(DeviceRemoteAction.STOP), controller.state.value.notice)
        gateway.stopHandler = { DeviceRemoteStopReceipt(UUID.randomUUID(), accepted = true) }
        controller.stopTask(next)
        assertTrue(controller.state.value.isStopping)
        assertEquals(2, gateway.stopCalls)
    }

    @Test
    fun stopShowsStoppedOnlyAfterHostConfirmsDurableTerminalState() = runBlocking {
        val gateway = FakeGateway()
        var terminal: DeviceRemoteTerminalReceipt? = null
        var stopping = false
        gateway.detailHandler = {
            DeviceRemoteTaskDetail(
                conversationID = taskId,
                title = "Report",
                run = if (terminal == null) {
                    DeviceRemoteRunSnapshot(runId, 1_778_305_200_000L, phase = if (stopping) DeviceRemoteRunPhase.CANCELLING else DeviceRemoteRunPhase.RUNNING, stopping = stopping)
                } else {
                    null
                },
                lastTerminal = terminal,
            )
        }
        gateway.stopHandler = {
            stopping = true
            DeviceRemoteStopReceipt(UUID.randomUUID(), accepted = true, terminal = null)
        }
        val controller = DeviceRemoteTaskDetailController(gateway, peerId, taskId, this, pollIntervalMillis = 60_000)
        controller.refresh()
        controller.stopTask()

        assertEquals(1, gateway.stopCalls)
        assertTrue(controller.state.value.isStopping)
        assertTrue(controller.state.value.notice != DeviceRemoteNotice.Stopped)

        controller.refresh()
        assertTrue("Active cancelling run is still stopping", controller.state.value.isStopping)

        terminal = DeviceRemoteTerminalReceipt(
            runId, taskId, DeviceRemoteTerminalOutcome.CANCELLED, confirmed = true, finishedAtMillis = 1_778_308_200_000L,
        )
        controller.refresh()
        assertFalse(controller.state.value.isStopping)
        assertEquals(DeviceRemoteNotice.Stopped, controller.state.value.notice)
        assertEquals(DeviceRemoteTerminalOutcome.CANCELLED, controller.state.value.confirmedTerminal?.outcome)
    }

    @Test
    fun approvalAndQuestionValidateLocallyBeforeSending() = runBlocking {
        val gateway = FakeGateway()
        val approval = DeviceRemoteApproval(
            conversationID = taskId, runID = runId, workspaceID = workspaceId,
            callID = "call-1", toolName = "exec.shell",
            rememberFileScopes = listOf(DeviceRemoteFileGrantScope.TASK),
            rememberToolScopes = listOf(DeviceRemoteToolGrantScope.TASK),
        )
        gateway.detailHandler = { DeviceRemoteTaskDetail(taskId, "Report", pendingApproval = approval) }
        val controller = DeviceRemoteTaskDetailController(gateway, peerId, taskId, this, pollIntervalMillis = 60_000)
        controller.refresh()

        try {
            controller.resolveApproval(approval, DeviceRemoteApprovalDecision.allow(rememberTool = DeviceRemoteToolGrantScope.SESSION))
            fail("Unoffered remember scope must be rejected locally")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.INVALID_RESPONSE, failure.error)
        }
        assertEquals(0, gateway.approvalCalls)

        val question = DeviceRemoteQuestion(
            requestID = "req-1", conversationID = taskId, runID = runId, toolCallID = "ask-1",
            createdAtMillis = 0, updatedAtMillis = 0,
            questions = listOf(
                DeviceRemoteQuestionItem(
                    questionID = "q1", text = "Pick",
                    options = listOf(DeviceRemoteQuestionOption("a", "A")),
                    selectionMode = DeviceRemoteQuestionSelectionMode.SINGLE,
                ),
            ),
        )
        try {
            controller.answerQuestion(question, question.currentQuestion!!, DeviceRemoteQuestionAnswer(customText = "other", selectedOptionIDs = listOf("a")))
            fail("Single-select plus custom text must be rejected locally")
        } catch (failure: DeviceHistorySyncException) {
            assertEquals(DeviceHistorySyncError.INVALID_RESPONSE, failure.error)
        }
        assertEquals(0, gateway.answerCalls)
    }
}
