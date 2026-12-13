// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceHistoryCatalog
import com.floe.android.core.devicelink.DeviceHistoryOffer
import com.floe.android.core.devicelink.DeviceWorkspaceReceipt
import java.util.UUID
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class DeviceHistoryReceiveTrackerTest {
    private val task = UUID.fromString("10000000-0000-0000-0000-000000000001")
    private val authority = DeviceSyncAuthority(attachmentRestore = true, workspaceConvergence = true)

    @Test
    fun textOnlyPagedReceiveCompletesAsReceived() {
        val tracker = DeviceHistoryReceiveTracker(includeWorkspace = false)
        assertEquals(DeviceHistoryReceiveStage.HISTORY, tracker.stage)
        tracker.recordHistoryCommit(10, paged = true)
        tracker.recordHistoryCommit(5, paged = true)
        assertEquals(DeviceHistoryStatus.RECEIVED, tracker.completedStatus())
        val state = tracker.applyTo(DeviceHistorySyncState())
        assertTrue(state.historyReceived)
        assertEquals(2, state.importedPages)
        assertEquals(15, state.importedMessages)
        assertFalse(state.attachmentPhaseRan)
        assertFalse(state.attachmentsUnresolved)
    }

    @Test
    fun combinedReceiveWithCompleteAttachmentsCompletesWorkspace() {
        val tracker = DeviceHistoryReceiveTracker(includeWorkspace = true)
        tracker.recordHistoryCommit(3, paged = true)
        tracker.beginAttachments()
        assertEquals(DeviceHistoryReceiveStage.ATTACHMENTS, tracker.stage)
        tracker.recordAttachments(DeviceAttachmentRestoreOutcome(restored = 2))
        tracker.beginWorkspace()
        assertEquals(DeviceHistoryReceiveStage.WORKSPACE, tracker.stage)
        val receipt = DeviceWorkspaceReceipt(files = 4, directories = 1, conflicts = 0)
        tracker.recordWorkspace(receipt)
        assertEquals(DeviceHistoryStatus.WORKSPACE_RECEIVED, tracker.completedStatus())
        val state = tracker.applyTo(DeviceHistorySyncState())
        assertEquals(receipt, state.workspaceReceipt)
        assertEquals(2, state.restoredAttachments)
        assertFalse(state.attachmentsUnresolved)
    }

    @Test
    fun macPerOfferAttachmentSwitchOffKeepsV1SelectionAndSkipsAttachmentPhase() {
        val macOffer = DeviceHistoryOffer(
            id = task, title = "Mac conversation", workspaceFiles = true,
            workspaceSyncVersion = 2, attachmentTransfer = null,
        )
        val catalog = DeviceHistoryCatalog(listOf(macOffer), historyPages = true, attachmentTransfer = true)
        assertFalse(AndroidHostScopeContract.importsAttachments(authority, true, catalog, task))
        val tracker = DeviceHistoryReceiveTracker(includeWorkspace = true)
        tracker.recordHistoryCommit(6, paged = true)
        tracker.beginWorkspace()
        tracker.recordWorkspace(DeviceWorkspaceReceipt(files = 1, directories = 0, conflicts = 0))
        assertEquals(DeviceHistoryStatus.WORKSPACE_RECEIVED, tracker.completedStatus())
        val state = tracker.applyTo(DeviceHistorySyncState())
        assertFalse(state.attachmentPhaseRan)
        assertNull(attachmentOutcomeOf(state))
    }

    @Test
    fun partialAttachmentsNeverReportUnqualifiedSuccessWhenWorkspaceCompletes() {
        val tracker = DeviceHistoryReceiveTracker(includeWorkspace = true)
        tracker.recordHistoryCommit(5, paged = false)
        tracker.beginAttachments()
        tracker.recordAttachments(DeviceAttachmentRestoreOutcome(restored = 2, failed = 1, deferred = 2))
        tracker.beginWorkspace()
        tracker.recordWorkspace(DeviceWorkspaceReceipt(files = 4, directories = 1, conflicts = 0))

        assertEquals(DeviceHistoryStatus.ATTACHMENTS_PENDING, tracker.completedStatus())
        val state = tracker.applyTo(DeviceHistorySyncState())
        assertTrue(state.attachmentsUnresolved)
        assertEquals(2, state.restoredAttachments)
        assertEquals(1, state.failedAttachments)
        assertEquals(2, state.deferredAttachments)
        assertEquals(4, state.workspaceReceipt?.files)
        assertTrue(state.workspaceHistoryReceived)
    }

    @Test
    fun queryFailureRevocationAndDisconnectEachBlockUnqualifiedSuccess() {
        val outcomes = listOf(
            DeviceAttachmentRestoreOutcome(queryFailed = true),
            DeviceAttachmentRestoreOutcome(restored = 1, deferred = 3, interrupted = true, revoked = true),
            DeviceAttachmentRestoreOutcome(deferred = 2, interrupted = true, revoked = false),
            DeviceAttachmentRestoreOutcome(restored = 511, deferred = 1),
        )
        for (outcome in outcomes) {
            val tracker = DeviceHistoryReceiveTracker(includeWorkspace = true)
            tracker.recordHistoryCommit(1, paged = false)
            tracker.beginAttachments()
            tracker.recordAttachments(outcome)
            tracker.beginWorkspace()
            tracker.recordWorkspace(DeviceWorkspaceReceipt(files = 1, directories = 0, conflicts = 0))
            assertEquals(DeviceHistoryStatus.ATTACHMENTS_PENDING, tracker.completedStatus())
            assertTrue(tracker.applyTo(DeviceHistorySyncState()).attachmentsUnresolved)
        }
    }

    @Test
    fun cancellationStatusReflectsActualInterruptedStageAndKeepsCommittedCounts() {
        val history = DeviceHistoryReceiveTracker(includeWorkspace = false)
        history.recordHistoryCommit(12, paged = true)
        assertEquals(DeviceHistoryStatus.RECEIVE_PAUSED, history.cancelledStatus())
        assertEquals(12, history.applyTo(DeviceHistorySyncState()).importedMessages)

        val combined = DeviceHistoryReceiveTracker(includeWorkspace = true)
        combined.recordHistoryCommit(5, paged = true)
        combined.beginAttachments()
        combined.recordAttachments(DeviceAttachmentRestoreOutcome(restored = 1, deferred = 2, interrupted = true))
        assertEquals(DeviceHistoryStatus.RECEIVE_PAUSED, combined.cancelledStatus())
        val pausedAttachments = combined.applyTo(DeviceHistorySyncState())
        assertEquals(1, pausedAttachments.restoredAttachments)
        assertEquals(2, pausedAttachments.deferredAttachments)
        assertTrue(pausedAttachments.attachmentsInterrupted)

        combined.beginWorkspace()
        assertEquals(DeviceHistoryStatus.WORKSPACE_PAUSED, combined.cancelledStatus())
        val pausedWorkspace = combined.applyTo(DeviceHistorySyncState())
        assertTrue(pausedWorkspace.historyReceived)
        assertTrue(pausedWorkspace.workspaceHistoryReceived)
        assertEquals(5, pausedWorkspace.importedMessages)
        assertEquals(1, pausedWorkspace.restoredAttachments)
        assertNull(pausedWorkspace.workspaceReceipt)
    }

    @Test
    fun repeatedPullResumesCommittedCursorAndRetriesOnlyMissingAttachments() {
        // Pass 1 commits 10 messages, restores A, fails B, defers C.
        val first = DeviceHistoryReceiveTracker(includeWorkspace = true)
        first.recordHistoryCommit(10, paged = true)
        first.beginAttachments()
        first.recordAttachments(DeviceAttachmentRestoreOutcome(restored = 1, failed = 1, deferred = 1))
        first.beginWorkspace()
        first.recordWorkspace(DeviceWorkspaceReceipt(files = 2, directories = 0, conflicts = 0))
        assertEquals(DeviceHistoryStatus.ATTACHMENTS_PENDING, first.completedStatus())

        // Pass 2 resumes from the committed v2 cursor: a terminal page adds 0
        // messages, then the still-missing B and C are restored.
        val second = DeviceHistoryReceiveTracker(includeWorkspace = true)
        second.recordHistoryCommit(0, paged = true)
        second.beginAttachments()
        second.recordAttachments(DeviceAttachmentRestoreOutcome(restored = 2))
        second.beginWorkspace()
        second.recordWorkspace(DeviceWorkspaceReceipt(files = 2, directories = 0, conflicts = 0))
        assertEquals(DeviceHistoryStatus.WORKSPACE_RECEIVED, second.completedStatus())
        val state = second.applyTo(DeviceHistorySyncState())
        assertTrue(state.historyReceived)
        assertEquals(1, state.importedPages)
        assertEquals(0, state.importedMessages)
        assertEquals(2, state.restoredAttachments)
        assertEquals(0, state.failedAttachments)
        assertEquals(0, state.deferredAttachments)
        assertFalse(state.attachmentsUnresolved)
    }

    private fun attachmentOutcomeOf(state: DeviceHistorySyncState): DeviceAttachmentRestoreOutcome? =
        if (!state.attachmentPhaseRan) null else DeviceAttachmentRestoreOutcome(
            restored = state.restoredAttachments,
            failed = state.failedAttachments,
            deferred = state.deferredAttachments,
            interrupted = state.attachmentsInterrupted,
            revoked = state.attachmentsRevoked,
            queryFailed = state.attachmentQueryFailed,
        )
}
