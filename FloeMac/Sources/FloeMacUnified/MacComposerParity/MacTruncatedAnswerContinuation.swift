// SPDX-License-Identifier: MPL-2.0
//
// FloeMacUnified MacComposerParity — one-tap continuation of a final answer
// cut off by the provider's output length limit, aligned with iPad 1.9.8.
//
// The transcript button resumes the SAME durable run through the host seam;
// it never sends a synthetic user turn and never reads, clears or consumes
// the composer's unsent draft or staged attachments.

#if FLOE_UNIFIED_MAC
import Foundation
import SwiftUI
import FloeCore
import FloeAgentRuntime
import FloePersistence

/// Optional host capability implemented by `HostAgentWorkspace` (Main-owned).
/// Conforming `HostAgentWorkspace` to this protocol automatically enables the
/// transcript "Continue answer" button without further view wiring.
@MainActor
protocol MacTruncatedAnswerHosting: AnyObject {
    /// Re-proves the run's length-limit terminal marker, resumes the same run
    /// from the truncated prefix plus the continuation directive, preserves
    /// settled tool evidence, and leaves the composer draft/attachments alone.
    /// Returns `true` once the continuation has been durably admitted.
    func continueTruncatedAnswer(runID: UUID, selectedModelID: UUID?) async throws -> Bool
}

@MainActor
final class MacTruncatedAnswerContinuationModel: ObservableObject {
    @Published private(set) var inFlightRunID: UUID?
    private var inFlight: MacComposerParityPolicy.ContinuationRequest?

    /// Only the latest durable run of the visible conversation, idle and not
    /// superseded by a newer status/resume event, can offer one-tap continue.
    func proof(for runID: UUID, in conversationID: UUID?, workspace: HostAgentWorkspace) -> TruncatedAnswerContinuation? {
        guard let conversationID, workspace.selectedID == conversationID,
              !workspace.isSending, !workspace.isLoadingHistory, !workspace.historyLoadFailed,
              !workspace.isTerminating, !workspace.isAcceptingPlan,
              workspace.pendingQuestion == nil, workspace.pendingApproval == nil,
              let run = workspace.transcriptRuns.first, run.id == runID,
              run.conversationID == conversationID,
              let events = workspace.transcriptEventsByRun[runID] else { return nil }
        return ConversationRunService.truncatedAnswerContinuation(run: run, events: events)
    }

    func isContinuing(_ runID: UUID) -> Bool { inFlightRunID == runID }

    func continueAnswer(runID: UUID, conversationID: UUID?, workspace: HostAgentWorkspace,
                        resume: @escaping @MainActor (UUID, UUID?) async throws -> Bool) {
        guard let conversationID, let proof = proof(for: runID, in: conversationID, workspace: workspace) else { return }
        let owner = MacComposerParityPolicy.OwnerToken(
            conversationID: workspace.selectedID,
            draftSelectionID: workspace.draftSelectionID,
            modelID: workspace.composerProvider?.model.id
        )
        let decision = MacComposerParityPolicy.beginContinuation(
            runID: proof.runID, latestRunID: workspace.transcriptRuns.first?.id, owner: owner,
            inFlight: inFlight, isSending: workspace.isSending,
            isLoadingHistory: workspace.isLoadingHistory, isTerminating: workspace.isTerminating,
            provenTruncated: true
        )
        guard case .started(let request) = decision else { return }
        // Latch synchronously before the first suspension point so a double
        // click or a second row button cannot start the same resume twice.
        inFlight = request
        inFlightRunID = runID
        Task { @MainActor [weak self, weak workspace] in
            var failure: String?
            do {
                let admitted = try await resume(proof.runID, owner.modelID)
                if !admitted {
                    failure = FloeL10n.bilingual(
                        chinese: "暂时无法从截断处继续。请检查模型设置，或发送新消息开始下一轮。",
                        english: "Could not continue from the cut-off point. Check model settings, or send a new message to start another round.")
                }
            } catch {
                failure = error.localizedDescription
            }
            guard let self else { return }
            let outcome = MacComposerParityPolicy.finishContinuation(
                request, inFlight: self.inFlight,
                currentConversation: workspace?.selectedID,
                currentDraft: workspace?.draftSelectionID ?? UUID()
            )
            if outcome.clearLatch {
                self.inFlight = nil
                self.inFlightRunID = nil
            }
            if outcome.publishToVisibleOwner, let failure, let workspace {
                workspace.notice = failure
            }
        }
    }
}
#endif
