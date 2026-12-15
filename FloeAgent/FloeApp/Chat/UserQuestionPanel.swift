#if canImport(UIKit)
import SwiftUI
import FloeModels
import FloePersistence
import FloeCore

/// A navigation shortcut only. Answers are still entered on the owning
/// thread, never copied into a different task or a notification payload.
@MainActor
struct PendingQuestionMenu: View {
    @ObservedObject var questions: AppUserQuestionIntegration
    @ObservedObject var center: ConversationCenter
    var excluding: UUID? = nil
    @EnvironmentObject private var router: AppRouter

    private var conversations: [ConversationRecord] {
        guard !questions.pending.isEmpty else { return [] }
        return center.conversations.filter { row in
            guard row.isVisibleInOrdinaryList, row.id != excluding,
                  let snapshot = questions.pending[row.id], !snapshot.isEphemeral,
                  snapshot.currentQuestion != nil else { return false }
            return true
        }
    }

    var body: some View {
        let rows = conversations
        if !rows.isEmpty {
            Menu {
                ForEach(rows) { row in
                    if let snapshot = questions.pending[row.id], let current = snapshot.currentQuestion {
                        Button {
                            Task { @MainActor in
                                guard let fresh = try? await questions.coordinator.pendingSnapshot(conversationID: row.id),
                                      fresh.requestID == snapshot.requestID, fresh.runID == snapshot.runID,
                                      !fresh.isEphemeral, fresh.currentQuestion?.questionID == current.questionID,
                                      fresh.currentQuestion?.revision == current.revision,
                                      center.conversations.contains(where: { $0.id == row.id && $0.isVisibleInOrdinaryList })
                                else {
                                    await questions.restore(conversationID: row.id)
                                    return
                                }
                                router.openConversation(row.id, runID: fresh.runID)
                            }
                        } label: {
                            Text(verbatim: title(for: row))
                        }
                    }
                }
            } label: {
                Label(FloeL10n.bilingual(chinese: "等我回答 · \(rows.count)", english: "Awaiting reply · \(rows.count)"),
                      systemImage: "questionmark.bubble")
                    .font(.subheadline.weight(.medium))
                    .frame(minHeight: 44)
            }
            .accessibilityIdentifier("thread.pendingQuestions")
        }
    }

    private func title(for row: ConversationRecord) -> String {
        let title = row.title.isEmpty ? String(localized: "chat.untitled") : row.title
        let workspace = center.environment.workspaceCenter
        guard let id = workspace.projectWorkspaceID(for: row.id),
              let name = workspace.workspaces.first(where: { $0.id == id })?.name else { return title }
        return name + " · " + title
    }
}

@MainActor
struct UserQuestionPanel: View {
    @ObservedObject var questions: AppUserQuestionIntegration
    let conversationID: UUID
    var maximumHeight: CGFloat? = nil

    var body: some View {
        Group {
            if let snapshot = questions.pending[conversationID] {
                ScrollView {
                    UserQuestionCardSurface(snapshot: snapshot, questions: questions)
                        .id(snapshot.requestID + ":" + snapshot.questions.map { String($0.revision) }.joined(separator: ":"))
                }
                .frame(maxHeight: maximumHeight)
            }
        }
        .task(id: conversationID) { await questions.restore(conversationID: conversationID) }
    }
}

@MainActor
private struct UserQuestionCardSurface: View {
    @ObservedObject var questions: AppUserQuestionIntegration
    @StateObject private var model: UserQuestionCardModel
    @EnvironmentObject private var voiceInput: VoiceInputController
    @Environment(\.continuousVoiceActive) private var continuousVoiceActive
    @State private var dictationBase = ""
    @State private var dictationField: UserQuestionCardInputField?
    @State private var dictationInputRevision: Int?
    @State private var voiceTarget: String?
    @State private var preparation: Task<Void, Never>?

    init(snapshot: UserQuestionWaitingSnapshot, questions: AppUserQuestionIntegration) {
        self.questions = questions
        _model = StateObject(wrappedValue: UserQuestionCardModel(snapshot: snapshot))
    }

    var body: some View {
        UserQuestionCardView(
            model: model,
            onSubmit: { target, answer in
                stopDictation()
                model.markSubmitting()
                Task { @MainActor in
                    if await questions.center.submit(target: target, answer: answer) {
                        model.markSubmissionSucceeded()
                    } else {
                        model.markSubmissionFailed(String(localized: questions.center.errorMessage == nil
                            ? "user_question.card.answer_changed" : "user_question.card.retry_save"))
                    }
                }
            },
            onCancel: { _ in
                stopDictation()
                Task {
                    do { try await questions.coordinator.cancelRequest(requestID: model.snapshot.requestID) }
                    catch { model.markSubmissionFailed(String(localized: "user_question.card.retry_save")) }
                }
            },
            onRequestDictation: continuousVoiceActive ? nil : { target in beginDictation(target) }
        )
        .onAppear {
            model.onDraftChanged = { target, answer in
                Task { await questions.center.saveDraft(target: target, answer: answer) }
            }
        }
        .onChange(of: voiceInput.transcript) { _, text in
            guard let current = model.currentTarget,
                  questions.dictationQuestionID == current.questionID,
                  let dictationField, model.dictationField == dictationField,
                  model.inputRevision == dictationInputRevision else { return }
            // Recognizers replace cumulative partials; never append each
            // partial to the previous partial or to the ordinary composer.
            model.setDictatedText(dictationBase + (dictationBase.isEmpty || text.isEmpty ? "" : " ") + text,
                                  field: dictationField)
        }
        .onChange(of: model.index) { _, _ in stopDictation() }
        .onChange(of: model.inputRevision) { _, _ in stopDictation() }
        .onChange(of: model.dictationField) { _, _ in stopDictation() }
        .onDisappear {
            model.persistCurrentDraft()
            stopDictation()
        }
    }

    private func beginDictation(_ target: UserQuestionAnswerTarget) {
        if questions.dictationQuestionID == target.questionID,
           voiceInput.state.hasSession || voiceInput.state == .requestingPermission {
            voiceInput.stop()
            model.persistCurrentDraft()
            return
        }
        preparation?.cancel()
        questions.dictationQuestionID = target.questionID
        voiceTarget = target.questionID
        dictationBase = model.dictationText
        dictationField = model.dictationField
        dictationInputRevision = model.inputRevision
        preparation = Task { @MainActor in
            await voiceInput.stopAndWait()
            guard !Task.isCancelled, questions.dictationQuestionID == target.questionID,
                  model.currentTarget?.questionID == target.questionID,
                  model.inputRevision == dictationInputRevision,
                  model.dictationField == dictationField else { return }
            voiceInput.requestStart()
        }
    }

    private func stopDictation() {
        preparation?.cancel()
        preparation = nil
        dictationField = nil
        dictationInputRevision = nil
        guard let voiceTarget, questions.dictationQuestionID == voiceTarget else { return }
        voiceInput.stop()
        questions.dictationQuestionID = nil
        self.voiceTarget = nil
    }
}
#endif
