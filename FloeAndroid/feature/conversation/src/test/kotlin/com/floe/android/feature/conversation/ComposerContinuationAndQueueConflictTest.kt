// SPDX-License-Identifier: MPL-2.0
package com.floe.android.feature.conversation

import androidx.compose.ui.text.TextFieldValue
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** P02 focused regressions: truncated-answer continuation latch/draft safety,
 * queued-edit version-conflict protection and bilingual presentation keys. */
class ComposerContinuationAndQueueConflictTest {
    private val session = ConversationSessionToken("conv-1", 0L)

    private class ContinuationHost(
        private val delegate: RecordingHost = RecordingHost(),
        var accepted: Boolean = true,
    ) : ConversationUiCallbacks by delegate {
        val calls = mutableListOf<String>()
        override fun continueTruncatedAnswer(session: ConversationSessionToken, runId: String): Boolean {
            calls += runId
            return accepted
        }
    }

    private fun truncatedState(): ThreadUiState = threadState(
        session = session,
        selectedRunId = "run-1",
        runStateName = "completed",
        liveStateName = "completed",
        canContinue = true,
    ).copy(
        canContinue = true,
        canContinueTruncatedAnswer = true,
        continuationTitle = "Continue",
    )

    @Test
    fun continueTruncatedAnswerLatchesSynchronouslyAndNeverTouchesDraftOrAttachments() {
        val host = ContinuationHost()
        val holder = ConversationFlowHolder(host, "conv-1")
        holder.applyHostSnapshot(truncatedState())
        holder.onDraftChange(TextFieldValue("Keep this draft while continuing"))

        assertEquals(ConversationFlowResult.Accepted, holder.continueTruncatedAnswer())
        assertTrue(holder.isContinuingAnswer.value)
        assertEquals(listOf("run-1"), host.calls)
        // A second tap while in flight is refused without a second dispatch.
        assertEquals(
            ConversationFlowResult.Rejected(ConversationRejectedReason.RUN_NOT_CONTINUABLE),
            holder.continueTruncatedAnswer(),
        )
        assertEquals(1, host.calls.size)
        assertEquals("Keep this draft while continuing", holder.draft.value.text)

        // The ordinary Continue entry routes to the same continuation once.
        assertEquals(
            ConversationFlowResult.Rejected(ConversationRejectedReason.RUN_NOT_CONTINUABLE),
            holder.retry(),
        )
        assertEquals(1, host.calls.size)

        // A real state transition past the cut releases the latch.
        holder.applyHostSnapshot(truncatedState().copy(
            runStateName = "streamingModel", liveStateName = "streamingModel",
            isRunning = true, canContinue = false, canContinueTruncatedAnswer = false,
        ))
        assertFalse(holder.isContinuingAnswer.value)
        assertEquals("Keep this draft while continuing", holder.draft.value.text)
    }

    @Test
    fun refusedContinuationReleasesLatchAndHostWithoutContinuationLaneStaysHonest() {
        val host = ContinuationHost(accepted = false)
        val holder = ConversationFlowHolder(host, "conv-1")
        holder.applyHostSnapshot(truncatedState())
        assertEquals(
            ConversationFlowResult.Rejected(ConversationRejectedReason.HOST_UNAVAILABLE),
            holder.continueTruncatedAnswer(),
        )
        assertFalse(holder.isContinuingAnswer.value)

        // Default ConversationUiCallbacks refusal (no continuation lane).
        val plain = ConversationFlowHolder(RecordingHost(), "conv-1")
        plain.applyHostSnapshot(truncatedState())
        assertEquals(
            ConversationFlowResult.Rejected(ConversationRejectedReason.HOST_UNAVAILABLE),
            plain.continueTruncatedAnswer(),
        )
        assertFalse(plain.isContinuingAnswer.value)
    }

    @Test
    fun continuationPresentationUsesAlignedTruncatedTitleKey() {
        assertEquals(
            FloeContinuationPresentation.ANSWER_TRUNCATED_TITLE_KEY,
            FloeContinuationPresentation.titleKey("completed", null, canContinueTruncatedAnswer = true),
        )
        assertEquals(
            "state_paused",
            FloeContinuationPresentation.titleKey("checkpointed", null, canContinueTruncatedAnswer = false),
        )
    }

    @Test
    fun queuedEditVersionConflictBlocksStaleOverwriteAndPreservesUserText() {
        val base = RecordingHost()
        val host = ContinuationHost(base)
        val original = PendingInputUi(
            id = "in-1", content = "Original queued prompt",
            status = PendingInputStatusUi.QUEUED, mode = RunningInputModeUi.QUEUE,
            executionModeRaw = "agent", position = 1,
            bodyState = PendingInputBodyStateUi.COMPLETE, inputVersion = "v1",
        )
        val holder = ConversationFlowHolder(host, "conv-1")
        holder.applyHostSnapshot(threadState(session, pendingInputs = listOf(original)).copy(
            pendingInputBodies = mapOf("in-1" to PendingInputBodyUi.Ready(original.content, "v1")),
        ))
        holder.openPendingInputEditor("in-1")

        // Another writer updates the row while the user is editing.
        val updated = original.copy(content = "Concurrent update", inputVersion = "v2")
        holder.applyHostSnapshot(threadState(session, pendingInputs = listOf(updated)))

        assertTrue(PendingInputQueueLogic.hasVersionConflict("v1", "v2"))
        assertFalse(PendingInputQueueLogic.canSaveEditedBody("v1", "v2", bodyProven = true, text = "My edit"))
        assertEquals(
            ConversationFlowResult.Rejected(ConversationRejectedReason.INPUT_INSUFFICIENT),
            holder.editPendingInput("in-1", "My edit", expectedVersion = "v1"),
        )
        assertEquals(0, base.count("editPendingInput"))
        assertEquals("in-1", holder.editingPendingInputId.value)

        // Explicit recovery restores the user's edit into the composer draft
        // without touching the durable queue row.
        holder.restorePendingInputToComposer("My edit")
        assertNull(holder.editingPendingInputId.value)
        assertEquals("My edit", holder.draft.value.text)
        assertEquals(0, base.count("editPendingInput"))
        assertEquals(0, base.count("removePendingInput"))
    }

    @Test
    fun queuedEditSaveGateMatchesExactVersionAndExplicitReloadRequestsFreshBody() {
        val base = RecordingHost().apply { pendingBodyReadAccepted = true }
        val holder = ConversationFlowHolder(base, "conv-1")
        val original = PendingInputUi(
            id = "in-1", content = "Original", status = PendingInputStatusUi.QUEUED,
            mode = RunningInputModeUi.QUEUE, executionModeRaw = "agent", position = 1,
            bodyState = PendingInputBodyStateUi.COMPLETE, inputVersion = "v1",
        )
        holder.applyHostSnapshot(threadState(session, pendingInputs = listOf(original)))
        assertTrue(PendingInputQueueLogic.canSaveEditedBody("v1", "v1", bodyProven = true, text = "Changed"))
        assertFalse(PendingInputQueueLogic.canSaveEditedBody("v1", "v1", bodyProven = true, text = "   "))
        assertFalse(PendingInputQueueLogic.canSaveEditedBody("v1", "v1", bodyProven = false, text = "Changed"))

        val updated = original.copy(content = "Concurrent", inputVersion = "v2")
        holder.applyHostSnapshot(threadState(session, pendingInputs = listOf(updated)))
        assertTrue(holder.reloadPendingInputBody("in-1"))
        assertEquals(1, base.count("requestPendingInputBody"))
    }

    @Test
    fun projectImportEntryGateOnlyPermitsAvailableNonBusyCards() {
        assertTrue(RunOutputCardPresentation.isActionable(RunOutputCardPresentation.AVAILABLE))
        assertTrue(RunOutputCardPresentation.permitsAction(null))
        assertTrue(RunOutputCardPresentation.permitsAction(RunOutputCardPresentation.ACTION_SAVED))
        assertFalse(RunOutputCardPresentation.permitsAction(RunOutputCardPresentation.ACTION_SAVING))
        assertTrue(RunOutputCardPresentation.showsBusy(RunOutputCardPresentation.ACTION_PREPARING_EDIT))
        assertFalse(RunOutputCardPresentation.isActionable(RunOutputCardPresentation.MISSING))
    }
}
