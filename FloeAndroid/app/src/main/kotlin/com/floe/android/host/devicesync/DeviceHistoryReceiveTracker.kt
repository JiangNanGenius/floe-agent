// SPDX-License-Identifier: MPL-2.0
package com.floe.android.host.devicesync

import com.floe.android.core.devicelink.DeviceWorkspaceReceipt

/** Active phase of one user-selected receive. */
internal enum class DeviceHistoryReceiveStage { NONE, HISTORY, ATTACHMENTS, WORKSPACE }

/**
 * Pure per-receive ledger for the history → attachments → workspace pipeline.
 * Committed work is recorded as it lands so a later failure, revocation or
 * user cancellation reports what was actually saved instead of either
 * claiming full success or pretending nothing was received.
 */
internal class DeviceHistoryReceiveTracker(
    private val includeWorkspace: Boolean,
) {
    var stage: DeviceHistoryReceiveStage = DeviceHistoryReceiveStage.HISTORY
        private set
    var historyReceived: Boolean = false
        private set
    var importedMessages: Int = 0
        private set
    var importedPages: Int = 0
        private set
    var attachmentPhaseRan: Boolean = false
        private set
    var attachmentOutcome: DeviceAttachmentRestoreOutcome? = null
        private set
    var workspaceHistoryReceived: Boolean = false
        private set
    var workspaceReceipt: DeviceWorkspaceReceipt? = null
        private set

    fun recordHistoryCommit(added: Int, paged: Boolean) {
        importedMessages += added
        if (paged) importedPages += 1
        historyReceived = true
    }

    fun beginAttachments() {
        stage = DeviceHistoryReceiveStage.ATTACHMENTS
        attachmentPhaseRan = true
    }

    fun recordAttachments(outcome: DeviceAttachmentRestoreOutcome) {
        attachmentPhaseRan = true
        attachmentOutcome = outcome
    }

    fun beginWorkspace() {
        workspaceHistoryReceived = true
        stage = DeviceHistoryReceiveStage.WORKSPACE
    }

    fun recordWorkspace(receipt: DeviceWorkspaceReceipt) {
        workspaceReceipt = receipt
    }

    val attachmentsUnresolved: Boolean
        get() = attachmentOutcome?.hasUnresolved == true

    /**
     * Terminal status once every requested stage returned. Never reports
     * unqualified success while attachments remain missing, failed, deferred
     * or unqueried; the workspace receipt (when present) is still published.
     */
    fun completedStatus(): DeviceHistoryStatus = when {
        attachmentsUnresolved -> DeviceHistoryStatus.ATTACHMENTS_PENDING
        includeWorkspace && workspaceReceipt != null -> DeviceHistoryStatus.WORKSPACE_RECEIVED
        else -> DeviceHistoryStatus.RECEIVED
    }

    /** Cancellation status reflects the phase that was actually interrupted. */
    fun cancelledStatus(): DeviceHistoryStatus = when (stage) {
        DeviceHistoryReceiveStage.WORKSPACE -> DeviceHistoryStatus.WORKSPACE_PAUSED
        else -> DeviceHistoryStatus.RECEIVE_PAUSED
    }

    fun applyTo(state: DeviceHistorySyncState): DeviceHistorySyncState = state.copy(
        importedMessages = importedMessages,
        importedPages = importedPages,
        restoredAttachments = attachmentOutcome?.restored ?: 0,
        failedAttachments = attachmentOutcome?.failed ?: 0,
        deferredAttachments = attachmentOutcome?.deferred ?: 0,
        attachmentPhaseRan = attachmentPhaseRan,
        attachmentQueryFailed = attachmentOutcome?.queryFailed ?: false,
        attachmentsRevoked = attachmentOutcome?.revoked ?: false,
        attachmentsInterrupted = attachmentOutcome?.interrupted ?: false,
        historyReceived = historyReceived,
        receivingWorkspace = includeWorkspace,
        receiveStage = stage,
        workspaceHistoryReceived = workspaceHistoryReceived,
        workspaceReceipt = workspaceReceipt,
    )
}
