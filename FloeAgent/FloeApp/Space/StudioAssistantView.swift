// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UIKit
import QuickLook
import FloeCore
import FloePersistence
import FloeModels
import FloeNotes

struct EditorAssistantCloseButton: View {
    var accessibilityID = "studio.assistant.close"
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("notes.notes_assistant_panel.close_assistant", systemImage: "xmark")
                .labelStyle(.iconOnly)
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier(accessibilityID)
    }
}

/// One persisted work conversation; presentation never chooses a read/edit mode.
struct StudioAssistantView: View {
    let document: StudioAssistantDocument
    var onClose: (() -> Void)? = nil
    var composerInput: ThreadComposerInput? = nil
    var onInputConsumed: (UUID) -> Void = { _ in }
    var embedded = false
    var showsMeetingHelp = true
    init(record: PersonalContentRecord, composerInput: ThreadComposerInput? = nil, onInputConsumed: @escaping (UUID) -> Void = { _ in }, onClose: (() -> Void)? = nil, embedded: Bool = false, showsMeetingHelp: Bool = true) {
        self.init(document: .personal(record), onClose: onClose, embedded: embedded, showsMeetingHelp: showsMeetingHelp)
        self.composerInput = composerInput
        self.onInputConsumed = onInputConsumed
    }
    init(document: StudioAssistantDocument, onClose: (() -> Void)? = nil, embedded: Bool = false, showsMeetingHelp: Bool = true) {
        self.document = document; self.onClose = onClose; self.embedded = embedded; self.showsMeetingHelp = showsMeetingHelp
    }

    var body: some View {
        // A reused host must drop its conversation, archive and any pending
        // restart together before the next document can display its thread.
        StudioAssistantSession(document: document, onClose: onClose, composerInput: composerInput,
                               onInputConsumed: onInputConsumed, embedded: embedded, showsMeetingHelp: showsMeetingHelp)
            .id(document.id)
    }
}

/// The current editor supplies a read-only capture on explicit user request.
/// The assistant session, not a shared workspace, owns the staged attachment.
struct StudioSelectionSource: Sendable {
    struct Capture: Sendable {
        let name: String
        let bytes: Data
        var image = false
        var locate: (@MainActor @Sendable () -> Bool)? = nil
    }
    let ownerID: UUID
    let title: String
    let capture: @MainActor @Sendable () async throws -> Capture
}

extension EnvironmentValues {
    @Entry var studioSelectionSource: StudioSelectionSource? = nil
    /// The work actually open in the hosting editor, when this assistant is
    /// presented inside that editor. Delivery sheets and standalone chats
    /// leave it nil (or reset it) so they never pose as the open editor.
    @Entry var studioEditorWorkID: UUID? = nil
}

/// Shared compact chrome for assistant controls: a 30–34 pt visual surface,
/// a 16–18 pt symbol and a full 44 pt accessibility hit target.
enum StudioCompactControlMetrics {
    static let visualSize: CGFloat = 32
    static let touchTarget: CGFloat = FloeTheme.minimumTarget
    static let iconSize: CGFloat = 17
}

/// Icon-only label that stays 32 pt visually even when a bordered style or a
/// 44 pt outer hit frame is applied by the caller.
struct StudioCompactIconLabel: View {
    let systemName: String
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: StudioCompactControlMetrics.iconSize, weight: .medium))
            .foregroundStyle(FloeTheme.primary.opacity(isEnabled ? 1 : 0.45))
            .frame(width: StudioCompactControlMetrics.visualSize, height: StudioCompactControlMetrics.visualSize)
            .background(FloeTheme.primary.opacity(isEnabled ? 0.10 : 0.04), in: Circle())
    }
}

private struct StudioAssistantSession: View {
    let document: StudioAssistantDocument
    let onClose: (() -> Void)?
    let composerInput: ThreadComposerInput?
    let onInputConsumed: (UUID) -> Void
    let embedded: Bool
    let showsMeetingHelp: Bool
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss
    @State private var conversationID: UUID?
    @State private var diagnostic: String?
    @State private var restarting = false
    @State private var showingArchive = false
    @Environment(\.studioSelectionSource) private var selectionSource
    @State private var selectionInput: ThreadComposerInput?
    @State private var reviewInput: ThreadComposerInput?
    @State private var capturing = false
    @State private var locate: (@MainActor @Sendable () -> Bool)?
    @State private var deliveryRecord: PersonalContentRecord?
    @State private var referencePage: UIImage?
    @State private var previewing = false

    var body: some View {
        Group {
            if embedded {
                assistantContent
            } else {
                NavigationStack {
                    assistantContent
                        .navigationTitle(title + " · " + document.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                EditorAssistantCloseButton {
                                    if let onClose { onClose() } else { dismiss() }
                                }
                            }
                        }
                }
            }
        }
        .presentationDetents([.large])
        .sheet(isPresented: $showingArchive) {
            EditorAssistantArchiveView(owner: .file(document.id), center: environment.conversationCenter)
        }
        .sheet(isPresented: $previewing) {
            NavigationStack {
                if let referencePage {
                    Image(uiImage: referencePage).resizable().scaledToFit()
                        .navigationTitle(IDELanguageRunText.t("引用时的页面", "Page at capture"))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { Button(IDELanguageRunText.t("完成", "Done")) { previewing = false } }
                }
            }
        }
        .task { await prepare() }
        .task(id: capturing) {
            guard capturing, let selectionSource, selectionSource.ownerID == document.id,
                  let conversationID else { return }
            await stageSelection(selectionSource, conversationID)
        }
    }
    private var title: String {
        document.isMeeting ? IDELanguageRunText.t("会议助手", "Meeting assistant")
            : IDELanguageRunText.t("作品助手", "Work assistant")
    }
    @MainActor private func stageSelection(_ source: StudioSelectionSource, _ id: UUID) async {
        defer { capturing = false }
        do {
            let capture = try await source.capture()
            try Task.checkCancellation()
            guard conversationID == id, !restarting else { return }
            var attachment: AttachmentRef
            if capture.image {
                attachment = try environment.filesCenter.registerPhotoData(capture.bytes,
                    displayName: capture.name, recordRecent: false)
                attachment.conversationID = id
            } else {
                attachment = try environment.filesCenter.registerContextJSON(capture.bytes,
                    displayName: capture.name, conversationID: id)
            }
            selectionInput = ThreadComposerInput(text: "", attachments: [attachment])
            referencePage = capture.image ? UIImage(data: capture.bytes) : nil
            locate = capture.locate
            diagnostic = nil
        } catch is CancellationError { }
        catch {
            diagnostic = IDELanguageRunText.t("无法引用。请确认页面已打开，或重新选择对象或片段。",
                "Unable to attach. Check the open page or select an object or clip again.")
        }
    }
    @ViewBuilder private var quoteActions: some View {
        if let selectionSource, selectionSource.ownerID == document.id {
            Button(selectionSource.title, systemImage: "quote.bubble") {
                capturing = true
            }
            .font(.subheadline)
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .frame(minHeight: StudioCompactControlMetrics.touchTarget)
            .disabled(capturing || restarting || selectionInput != nil || composerInput != nil)
            .accessibilityIdentifier("studio.assistant.quote")
            if capturing { ProgressView().controlSize(.small) }
            if referencePage != nil {
                Button(IDELanguageRunText.t("预览", "Preview")) { previewing = true }
                    .font(.subheadline)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .frame(minHeight: StudioCompactControlMetrics.touchTarget)
            } else if let locate {
                Button(IDELanguageRunText.t("定位", "Locate")) {
                    if locate() {
                        if let onClose { onClose() } else { dismiss() }
                    } else {
                        diagnostic = IDELanguageRunText.t("作品或选区已变化，请重新引用。",
                                                         "The work or selection changed. Quote it again.")
                    }
                }
                .font(.subheadline)
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .frame(minHeight: StudioCompactControlMetrics.touchTarget)
            }
        }
    }
    private var assistantContent: some View {
        VStack(spacing: 0) {
            if let conversationID {
                HStack(spacing: 4) {
                    ScrollView(.horizontal) {
                        HStack(spacing: 8) { quoteActions }.fixedSize()
                    }
                    .scrollIndicators(.hidden)
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .fixedSize(horizontal: false, vertical: true)
                    if case .personal(let record) = document, !StudioDeliveryArea.choices(record.kind).isEmpty {
                        Button { deliveryRecord = record } label: {
                            StudioCompactIconLabel(systemName: "shippingbox")
                        }
                        .buttonStyle(.plain)
                        .frame(width: StudioCompactControlMetrics.touchTarget, height: StudioCompactControlMetrics.touchTarget)
                        .contentShape(Rectangle())
                        .accessibilityLabel(IDELanguageRunText.t("检查与交付", "Review & deliver"))
                        .accessibilityIdentifier("studio.assistant.delivery")
                        .disabled(restarting || capturing)
                    }
                    StudioBriefButton(document: document, conversationID: conversationID,
                                      canStageReview: canStageReview, onStageReview: stageReview)
                        .id(conversationID)
                        .frame(maxWidth: 180)
                        .disabled(restarting)
                    Menu {
                        Button("notes.assistant.restart", systemImage: "arrow.counterclockwise") {
                            Task { await restart(conversationID) }
                        }.disabled(restarting || capturing || selectionInput != nil)
                        Button(IDELanguageRunText.t("归档会话", "Archived conversations"), systemImage: "archivebox") {
                            showingArchive = true
                        }
                    } label: {
                        StudioCompactIconLabel(systemName: "ellipsis")
                    }
                    .buttonStyle(.plain)
                    .frame(width: StudioCompactControlMetrics.touchTarget, height: StudioCompactControlMetrics.touchTarget)
                    .contentShape(Rectangle())
                    .accessibilityLabel(IDELanguageRunText.t("助手会话", "Assistant conversations"))
                    .accessibilityIdentifier("studio.assistant.sessions")
                    .sheet(item: $deliveryRecord) { record in
                        StudioDeliveryPanel(record: record, canOpenAssistant: false, ask: canStageReview ? { text in
                            guard canStageReview else { return }
                            reviewInput = ThreadComposerInput(text: text, attachments: [], sendImmediately: false)
                        } : nil)
                        // A standalone assistant opened from Delivery is not
                        // the editor surface and must keep its open actions.
                        .environment(\.studioEditorWorkID, nil)
                    }
                }
                .padding(.horizontal, 12)
                if let diagnostic { Text(diagnostic).font(.callout).foregroundStyle(.red).padding(8) }
            }
            if document.isMeeting && showsMeetingHelp {
                Text(IDELanguageRunText.t("可回答会议问题、整理笔记和待办，或导出 Word", "Ask about the meeting, organize notes and to-dos, or export to Word"))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
            Group {
                if let conversationID {
                    ThreadDetailView(conversationID: conversationID, center: environment.conversationCenter,
                        composerInput: selectionInput ?? reviewInput ?? composerInput, embedded: true, documentAssistant: true,
                        ownsNavigationTitle: false, onInputConsumed: { id in
                            if selectionInput?.id == id { selectionInput = nil }
                            else if reviewInput?.id == id { reviewInput = nil }
                            else { onInputConsumed(id) }
                        })
                        .id(conversationID)
                        .disabled(restarting)
                } else if let diagnostic {
                    ContentUnavailableView {
                        Label(IDELanguageRunText.t("助手暂未打开", "Unable to open assistant"), systemImage: "exclamationmark.triangle")
                    } description: { Text(diagnostic) } actions: {
                        Button(IDELanguageRunText.t("重试", "Retry")) { Task { await prepare() } }
                    }
                } else { ProgressView() }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("studio.assistant.content")
    }
    private var canStageReview: Bool {
        !restarting && !capturing && selectionInput == nil && reviewInput == nil && composerInput == nil
    }

    /// Fills only this assistant's composer for explicit user review. An
    /// existing draft is appended to by `ThreadDetailView`, never replaced,
    /// and `sendImmediately` stays false so nothing is sent or authorized.
    @MainActor private func stageReview(_ attention: StudioAssistantProjectBrief.Attention) {
        guard canStageReview else { return }
        reviewInput = ThreadComposerInput(text: attention.reviewRequest, attachments: [], sendImmediately: false)
    }

    @MainActor private func restart(_ previous: UUID) async {
        guard !restarting else { return }
        restarting = true
        defer { restarting = false }
        do {
            environment.voiceInput.stop()
            let next = try await environment.studioCoordinator.restartAssistant(for: document, expectedConversationID: previous)
            guard conversationID == previous else { return }
            selectionInput = nil
            reviewInput = nil
            referencePage = nil
            locate = nil
            conversationID = next
            diagnostic = nil
        } catch { diagnostic = error.localizedDescription }
    }

    @MainActor private func prepare() async {
        diagnostic = nil
        do {
            let id = try await environment.studioCoordinator.assistant(for: document)
            try Task.checkCancellation()
            conversationID = id
        } catch is CancellationError { }
        catch { diagnostic = error.localizedDescription }
    }
}

/// Keep the conversation usable before the optional local snapshot is ready.
/// Existing conversations only request metadata when the user opens the sheet.
private struct StudioBriefButton: View {
    let document: StudioAssistantDocument
    let conversationID: UUID
    let canStageReview: Bool
    let onStageReview: (StudioAssistantProjectBrief.Attention) -> Void
    @EnvironmentObject private var environment: AppEnvironment
    @State private var opening: StudioAssistantProjectBrief?
    @State private var showing = false
    @State private var current: StudioAssistantProjectBrief?
    @State private var refreshing = false
    @State private var requestID = UUID()

    private var title: String { IDELanguageRunText.t("工程概览", "Project overview") }
    var body: some View {
        Button { current = nil; showing = true } label: {
            ViewThatFits(in: .horizontal) {
                if let opening {
                    Label(opening.compact, systemImage: "list.bullet.rectangle")
                        .font(.subheadline)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 10)
                        .frame(height: StudioCompactControlMetrics.visualSize)
                        .background(FloeTheme.primary.opacity(0.10), in: Capsule())
                }
                StudioCompactIconLabel(systemName: "list.bullet.rectangle")
            }
            .frame(minWidth: StudioCompactControlMetrics.touchTarget, minHeight: StudioCompactControlMetrics.touchTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(opening?.compact ?? "")
        .accessibilityIdentifier("studio.assistant.brief")
        .task {
            guard let recent = try? await environment.runStore.recentRuns(conversationID: conversationID, limit: 1),
                  recent.isEmpty, let value = try? await environment.studioCoordinator.projectBrief(
                    for: document, conversationID: conversationID), !Task.isCancelled else { return }
            opening = value
        }
        .onReceive(NotificationCenter.default.publisher(for: .floeStudioDocumentDidChange)) { note in
            guard (note.object as? UUID) == document.id else { return }
            opening = nil
            current = nil
            if showing { requestID = UUID() }
        }
        .sheet(isPresented: $showing) {
            NavigationStack {
                Group {
                    if let current {
                        List {
                            Section(IDELanguageRunText.t("项目结构", "Project structure")) {
                                ForEach(current.rows, id: \.self) { field in
                                    LabeledContent(field.title, value: current.formatted(field))
                                }
                            }
                            if !current.attention.isEmpty {
                                Section {
                                    ForEach(current.attention, id: \.self) { item in
                                        Button {
                                            onStageReview(item)
                                            showing = false
                                        } label: {
                                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                                Label(item.title, systemImage: "exclamationmark.circle")
                                                    .foregroundStyle(.primary)
                                                Spacer(minLength: 4)
                                                Image(systemName: "text.badge.plus")
                                                    .font(.callout)
                                                    .foregroundStyle(.secondary)
                                            }
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .disabled(!canStageReview)
                                        .accessibilityHint(IDELanguageRunText.t("填入当前作品助手的输入框，确认后再发送",
                                                                                "Fills the work assistant's composer for you to review and send"))
                                        .accessibilityIdentifier("studio.assistant.brief.issue.\(item.rawValue)")
                                    }
                                } header: {
                                    Text(IDELanguageRunText.t("需要关注", "Needs attention"))
                                } footer: {
                                    if !canStageReview {
                                        Text(IDELanguageRunText.t("请先处理输入框中待确认的引用或请求。",
                                                                  "Review the pending quote or request in the composer first."))
                                    } else {
                                        Text(IDELanguageRunText.t("点击问题可将复核请求填入当前作品助手输入框，不会自动发送。",
                                                                  "Tap an issue to fill the work assistant's composer. Nothing is sent automatically."))
                                    }
                                }
                            }
                            Text(IDELanguageRunText.t("概览在本机生成，打开时不会向模型发送请求。",
                                "Generated locally. Opening this overview does not contact a model."))
                                .font(.footnote).foregroundStyle(.secondary).listRowBackground(Color.clear)
                        }
                    } else if refreshing { ProgressView() }
                    else {
                        ContentUnavailableView(IDELanguageRunText.t("暂时无法显示概览", "Overview unavailable"),
                            systemImage: "doc.text.magnifyingglass",
                            description: Text(IDELanguageRunText.t("请保存工程后刷新。大型工程可直接在编辑器中查看。",
                                "Save the project and refresh. Large projects can be reviewed in the editor.")))
                    }
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(IDELanguageRunText.t("刷新", "Refresh"), systemImage: "arrow.clockwise") {
                            requestID = UUID()
                        }.disabled(refreshing)
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button(IDELanguageRunText.t("完成", "Done")) { showing = false }
                    }
                }
                .task(id: requestID) {
                    refreshing = true
                    current = nil
                    let value = try? await environment.studioCoordinator.projectBrief(
                        for: document, conversationID: conversationID, refresh: true)
                    guard !Task.isCancelled else { return }
                    current = value
                    refreshing = false
                }
            }
            .presentationDetents([.medium, .large])
        }
    }
}

/// File-specific archive; never queries or presents ordinary chat history.
struct EditorAssistantArchiveView: View {
    let owner: ConversationEditorOwnership?
    let noteDocumentID: UUID?
    let notesStore: NotesStore?
    let center: ConversationCenter
    init(owner: ConversationEditorOwnership, center: ConversationCenter) {
        self.owner = owner; self.noteDocumentID = nil; self.notesStore = nil; self.center = center
    }
    init(noteDocumentID: UUID, store: NotesStore, center: ConversationCenter) {
        self.owner = nil; self.noteDocumentID = noteDocumentID; self.notesStore = store; self.center = center
    }
    @Environment(\.dismiss) private var dismiss
    @State private var records: [ConversationRecord] = []
    @State private var error: String?
    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
                if records.isEmpty && error == nil {
                    Text(IDELanguageRunText.t("暂无归档会话", "No archived conversations"))
                        .foregroundStyle(.secondary)
                }
                ForEach(records) { record in
                    NavigationLink {
                        EditorAssistantArchivedHistory(record: record, environment: center.environment)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(record.title)
                            Text(record.archivedAt ?? record.updatedAt, style: .date).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle(IDELanguageRunText.t("此文件的归档会话", "This file’s archived conversations"))
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("完成", "Done")) { dismiss() } } }
            .task {
                do {
                    if let owner {
                        if owner.kind == .canvas {
                            records = try await center.environment.conversationStore.editorConversations(kind: .canvas, containerID: owner.containerID).filter { $0.archivedAt != nil }
                        } else {
                            records = try await center.environment.conversationStore.editorConversations(owner: owner).filter { $0.archivedAt != nil }
                        }
                    } else if let noteDocumentID {
                        guard let notes = notesStore else { throw NoteError.resourceUnavailable }
                        var history: [ConversationRecord] = []
                        for id in try await notes.assistantHistory(documentID: noteDocumentID) {
                            if let row = try await center.environment.conversationStore.conversation(id: id),
                               row.purpose == .notes, row.archivedAt != nil { history.append(row) }
                        }
                        records = ConversationListOrdering.sorted(history)
                    }
                }
                catch { self.error = error.localizedDescription }
            }
        }
    }
}

/// Persisted passive content only. No conversation controller, composer,
/// approval/question cards, retry/continue, permission editor or tool widgets.
struct EditorAssistantArchivedHistory: View {
    let record: ConversationRecord
    let environment: AppEnvironment
    @State private var messages: [PersistedMessage] = []
    @State private var runs: [RunRecord] = []
    @State private var runEvents: [UUID: [RunEventRecord]] = [:]
    @State private var cursor: ConversationMessageCursor?
    @State private var hasEarlier = false
    @State private var loading = false
    @State private var error: String?
    @State private var previewURL: URL?
    @StateObject private var workspace: WorkspaceCenter

    init(record: ConversationRecord, environment: AppEnvironment) {
        self.record = record; self.environment = environment
        _workspace = StateObject(wrappedValue: WorkspaceCenter(environment: environment, publishesSharedState: false))
    }
    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 20) {
                if hasEarlier { Button(IDELanguageRunText.t("更早的消息", "Earlier messages")) { Task { await load() } }.disabled(loading) }
                if let error { Text(error).foregroundStyle(.red) }
                ForEach(messages) { message in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(message.role == "user" ? IDELanguageRunText.t("你", "You") : IDELanguageRunText.t("助手", "Assistant"))
                            .font(.caption).foregroundStyle(.secondary)
                        Text(message.content).textSelection(.enabled)
                        AttachmentChipRow(items: AttachmentChipItem.items(in: message.parts), alignment: .leading,
                            onOpen: { item in Task { await preview(message: message, attachmentID: item.attachmentID) } })
                        ChatMessageFooter(sentAt: message.createdAt, messageID: message.id.uuidString,
                                          userText: message.role == "user" ? message.content : nil)
                    }
                }
                ForEach(runs) { run in
                    DisclosureGroup(IDELanguageRunText.t("运行详情：", "Run details: ") + run.goal) {
                        ForEach(runEvents[run.id] ?? []) { event in
                            Text(event.payloadJSON).font(.caption.monospaced()).textSelection(.enabled)
                        }
                        .task {
                            if runEvents[run.id] == nil {
                                do { runEvents[run.id] = try await environment.runStore.events(runID: run.id) }
                                catch { self.error = error.localizedDescription }
                            }
                        }
                    }
                }
            }.frame(maxWidth: .infinity, alignment: .leading).padding()
        }
        .navigationTitle(record.title)
        .quickLookPreview($previewURL)
        .task {
            if messages.isEmpty { await load() }
            do { runs = try await environment.runStore.recentRuns(conversationID: record.id, limit: 100) }
            catch { self.error = error.localizedDescription }
        }
    }
    @MainActor private func load() async {
        guard !loading else { return }
        loading = true; defer { loading = false }
        do {
            let page = try await environment.conversationStore.messagePage(conversationID: record.id, before: cursor, limit: 100)
            messages = page.messages + messages
            cursor = page.earlierCursor; hasEarlier = page.hasEarlier
        } catch { self.error = error.localizedDescription }
    }
    @MainActor private func preview(message: PersistedMessage, attachmentID: UUID?) async {
        do {
            let request = ChatAttachmentOpenRequest(conversationID: record.id, messageID: message.id, attachmentID: attachmentID)
            let path = try await ChatAttachmentOpenAdapter.prepare(request, store: environment.conversationStore,
                resolveURL: { try environment.filesCenter.resolveURL(for: $0) }, workspace: workspace)
            guard let service = workspace.fileService else { throw ChatAttachmentOpenError.unavailable }
            previewURL = try service.guardResolver.resolve(path)
        } catch { self.error = error.localizedDescription }
    }
}
#endif
