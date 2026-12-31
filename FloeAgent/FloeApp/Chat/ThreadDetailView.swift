// FloeApp — Canonical foldable thread detail.
//
// SPDX-License-Identifier: MPL-2.0
//
// One conversation's execution thread: persisted run events in sequence
// order, a live snapshot while the selected run is non-terminal, pending
// approval cards, and a composer (glass) for the next run. Every state —
// loading, streaming, waiting-approval, failed, terminal — is explicit;
// nothing invents live data.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import Combine
import FloeModels
import FloePersistence
import FloeSecurity
import FloeAgentRuntime
import FloeCore

private struct ThreadNavigationTitle: ViewModifier {
    let title: String
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        if enabled { content.navigationTitle(title) } else { content }
    }
}

private struct AutomaticReadSignal: Equatable {
    let loaded: Bool
    let runID: UUID?
    let runState: String?
    let lastEventID: UUID?
    let running: Bool
    let draining: Bool
    let lastMessageID: UUID?
    let enabled: Bool
}

/// One requested scroll to a persisted message. The id makes two successive
/// requests for the same message distinct (prev/next can land on one row).
struct ThreadScrollRequest: Equatable {
    let id = UUID()
    let messageID: UUID
}

/// A user-selected context normally staged for review. A focused action may
/// explicitly request one immediate send without consuming an existing draft.
struct ThreadComposerInput: Identifiable {
    let id = UUID()
    let text: String
    let attachments: [AttachmentRef]
    var sendImmediately = false
}

@MainActor
private struct ThreadDraftTransferSheet: View {
    @ObservedObject var model: ThreadDetailViewModel
    @EnvironmentObject private var router: AppRouter
    @Environment(\.dismiss) private var dismiss
    @State private var preview: Preview?
    @State private var busy = false
    @State private var notice: String?

    private struct Preview {
        let source: ComposerDraftEntry
        let generation: Int
        let conversation: ConversationRecord
        let previous: ComposerDraftEntry?
    }

    private var center: ConversationCenter { model.center }
    private var targets: [ConversationRecord] {
        let workspaces = center.environment.workspaceCenter
        let project = workspaces.projectWorkspaceID(for: model.conversationID)
        return center.conversations.filter {
            $0.id != model.conversationID && $0.isVisibleInOrdinaryList
                && workspaces.projectWorkspaceID(for: $0.id) == project
        }
    }

    private var unavailable: String {
        IDELanguageRunText.t("无法安全移动，请检查草稿、附件和目标会话。原草稿已保留。",
                             "Check the draft, attachments and destination. Your original draft was kept.")
    }

    var body: some View {
        NavigationStack {
            List {
                if let notice { Text(notice).foregroundStyle(.secondary) }
                if let preview {
                    Section(IDELanguageRunText.t("移至", "Move to")) {
                        Text(verbatim: preview.conversation.title)
                    }
                    if let existing = preview.previous, !existing.text.isEmpty || !existing.attachments.isEmpty {
                        Section(IDELanguageRunText.t("已有草稿将保留", "Existing draft will be kept")) {
                            draftRows(existing)
                        }
                    }
                    Section(IDELanguageRunText.t("追加内容", "Content to append")) {
                        draftRows(preview.source)
                    }
                    Button(IDELanguageRunText.t("移动并打开", "Move and open")) {
                        busy = true
                        Task { await move(preview) }
                    }
                } else {
                    Section {
                        ForEach(targets) { row in
                            Button {
                                let store = ComposerDraftStore.shared
                                guard let source = store.entry(for: model.conversationID),
                                      source.text == model.draft, source.attachments == model.attachments else {
                                    notice = unavailable
                                    return
                                }
                                notice = nil
                                preview = Preview(source: source, generation: model.draftGeneration,
                                                  conversation: row, previous: store.entry(for: row.id))
                            } label: {
                                Text(verbatim: row.title.isEmpty ? String(localized: "chat.untitled") : row.title)
                                    .lineLimit(2)
                            }
                        }
                        if targets.isEmpty {
                            Text(IDELanguageRunText.t("没有可选的会话", "No eligible conversations"))
                        }
                    } footer: {
                        Text(IDELanguageRunText.t("仅限同一项目内的普通会话。未关联项目的会话可互相移动草稿。",
                                                   "Move between ordinary chats in the same project, or between chats without a project."))
                    }
                }
                if busy { ProgressView() }
            }
            .disabled(busy)
            .navigationTitle(IDELanguageRunText.t("移动草稿", "Move draft"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel") {
                        if preview != nil { preview = nil } else { dismiss() }
                    }.disabled(busy)
                }
            }
        }
        .interactiveDismissDisabled(busy)
    }

    @ViewBuilder private func draftRows(_ entry: ComposerDraftEntry) -> some View {
        if !entry.text.isEmpty { Text(verbatim: entry.text).lineLimit(8) }
        ForEach(entry.attachments) { ref in
            Label(ref.displayName, systemImage: "paperclip").lineLimit(2)
        }
    }

    private func move(_ selected: Preview) async {
        defer { busy = false }
        let source = model.conversationID, target = selected.conversation.id
        let environment = center.environment
        do {
            guard try await environment.conversationStore.conversation(id: source)?.isVisibleInOrdinaryList == true,
                  try await environment.conversationStore.conversation(id: target)?.isVisibleInOrdinaryList == true,
                  !center.isFileAssistantConversation(source), !center.isFileAssistantConversation(target) else {
                notice = unavailable
                return
            }
            let project = try await environment.workspaceCenter.readProjectWorkspaceID(for: source)
            guard try await environment.workspaceCenter.readProjectWorkspaceID(for: target) == project,
                  model.selectedProjectID == project else { notice = unavailable; return }
            for ref in selected.source.attachments {
                let url = try environment.filesCenter.resolveURL(for: ref)
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                guard FileManager.default.isReadableFile(atPath: url.path) else { notice = unavailable; return }
            }
            let result = await ComposerDraftStore.shared.moveDraft(
                from: source, source: selected.source, to: target, target: selected.previous
            ) {
                !model.isTemporary && model.shouldPersistDraftEdits && !model.isConsumingDraft
                    && !model.isConversationMissing && model.draftGeneration == selected.generation
                    && model.draft == selected.source.text && model.attachments == selected.source.attachments
                    && model.selectedProjectID == project
                    && center.conversations.contains(where: { $0.id == source && $0.isVisibleInOrdinaryList })
                    && targets.contains(where: { $0.id == target })
            }
            switch result {
            case .moved:
                model.draft = ""
                model.attachments = []
                dismiss()
                router.openConversation(target)
            case .sourceRetained:
                preview = nil
                notice = IDELanguageRunText.t("草稿已有变动，请核对两边的内容。", "The draft changed. Check both conversations.")
            case .unavailable:
                preview = nil
                notice = unavailable
            }
        } catch { notice = unavailable }
    }
}

/// The canonical thread: messages + run events for one conversation.
struct ThreadDetailView: View {
    /// Identity of a delegated child opened from a delegate card.
    private struct PresentedChildRun: Identifiable {
        let id: UUID
    }

    @StateObject private var viewModel: ThreadDetailViewModel
    @State private var transcriptFocus = TranscriptComposerFocus()
    /// In-chat find is owned by the view (not the business view model); its
    /// providers read/reveal through the view model only.
    @StateObject private var search: ThreadSearchModel
    /// A pending scroll to an exact message (in-chat find or a global-search
    /// jump). A fresh token makes repeated requests to the same row real.
    @State private var scrollRequest: ThreadScrollRequest?
    /// Explicit jump to a pending approval card in this run's timeline.
    @State private var approvalJump: ThreadTranscriptJump?
    @State private var importedDeviceHistoryRevision: UInt64 = 0
    @State private var repeatRequest: TaskScheduleSheet.RepeatRequest?
    @State private var scheduleDetail: ScheduleDetailRequest?
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var designEntryState: DesignEntryStateCenter
    @State private var globalApproval: AgentMode = .human
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.showsComposerBrowserPreview) private var showsComposerBrowserPreview
    @Environment(\.helpSceneID) private var helpSceneID
    @Environment(\.helpSettingsOpenAction) private var helpSettingsOpenAction
    @State private var imagePlaygroundHostID = UUID().uuidString
    @Environment(\.continuousVoiceWindowID) private var voiceWindowID
    @Environment(\.continuousVoiceActive) private var continuousVoiceActive
    @StateObject private var automaticRead = ChatAutomaticReadController()
    @State private var autoReadEnabled = false
    private var editingPendingInput: PendingInputEditModel? { viewModel.pendingInputEdit }
    private var pendingInputEditSheet: Binding<PendingInputEditModel?> {
        Binding(
            get: { viewModel.pendingInputEdit },
            set: { if $0 == nil { viewModel.dismissPendingInputEdit() } }
        )
    }
    @State private var showingGoalBuilder = false
    @State private var editingGoal: ConversationGoal?
    @State private var goalPendingDeletion: ConversationGoal?
    @State private var showingPermissionsSheet = false
    /// This task's execution-location sheet. Only a saved ordinary chat may
    /// open it; Notes, canvas-embedded threads and temporary chats never do.
    @State private var showingTaskEnvironment = false
    @State private var showingDraftTransfer = false
    @State private var taskEnvironmentEligible = false
    /// Full temporary-chat explanation (lifecycle, tools/cloud, voice) opened
    /// from the compact badge menu's About action.
    @State private var showsTemporaryAbout = false
    @State private var showingUsageDetails = false
    /// Last usage snapshot handed to the popover. Retained until the next
    /// open so a dismissal never collapses the presented content to an empty
    /// view while the transition is in flight.
    @State private var presentedUsageSummary: ThreadUsageSummary?
    @State private var selectedImportantFile: ImportantFileShortcut?
    @State private var selectedGame: ChatGameProjectLink?
    @State private var selectedAttachment: ChatAttachmentOpenRequest?
    @State private var structuredExport: TaskExportFile?
    @State private var answerForNotes: String?
    @State private var exporting = false
    @State private var showsChecklist = false
    @State private var hiddenPlanConfirmations: Set<ThreadPlanConfirmationPresentationKey> = []
    @State private var consumedInputID: UUID?
    @State private var initialLoadFinished = false
    @State private var linuxStartup = ThreadLinuxStartup()
    @State private var refreshingMediaJobs = false
    /// The delegated child opened from a delegate card's "View" action. The
    /// sheet renders the same durable transcript view the child-agents
    /// inspector pushes (one source of truth, no second registry).
    @State private var presentedChild: PresentedChildRun?
    /// Natural-language design page for this conversation's frozen launch
    /// binding (same conversation/run/workspace; embedded + fullscreen).
    /// Presented from the APP ROOT (AppRouter): a sheet anchored here would
    /// dismiss spontaneously while the live thread re-renders behind it.
    /// (`router` is declared at the top of this view.)
    private let composerInput: ThreadComposerInput?
    private let onSaveToNotes: ((String) -> Void)?
    private let embedded: Bool
    private let documentAssistant: Bool
    private let personalAssistant: Bool
    private let ownsNavigationTitle: Bool
    private let onInputConsumed: (UUID) -> Void

    private var saveAnswerToNotes: ((String) -> Void)? {
        if let onSaveToNotes { return onSaveToNotes }
        guard !viewModel.isTemporary, !documentAssistant else { return nil }
        return { answerForNotes = $0 }
    }

    private var presentedPendingPlan: PlanDraft? {
        guard let plan = viewModel.latestPlan, plan.awaitsConfirmation,
              plan.conversationID == viewModel.conversationID,
              !hiddenPlanConfirmations.contains(.init(plan)) else { return nil }
        return plan
    }

    init(conversationID: UUID, center: ConversationCenter, composerInput: ThreadComposerInput? = nil, embedded: Bool = false, documentAssistant: Bool = false, ownsNavigationTitle: Bool = true, personalAssistant: Bool = false, onSaveToNotes: ((String) -> Void)? = nil, onInputConsumed: @escaping (UUID) -> Void = { _ in }) {
        self.composerInput = composerInput
        self.embedded = embedded
        self.documentAssistant = documentAssistant
        self.ownsNavigationTitle = ownsNavigationTitle
        self.personalAssistant = personalAssistant
        self.onSaveToNotes = onSaveToNotes
        self.onInputConsumed = onInputConsumed
        _viewModel = StateObject(wrappedValue: ThreadDetailViewModel(conversationID: conversationID, center: center))
        _search = StateObject(wrappedValue: ThreadSearchModel())
    }

    @MainActor private func consumeComposerInputIfReady() {
        guard let input = composerInput, consumedInputID != input.id else { return }
        if input.sendImmediately {
            // Wait until the conversation's model, mode and run are restored.
            // A cancelled presentation keeps the request with its owner.
            guard initialLoadFinished else { return }
            consumedInputID = input.id
            onInputConsumed(input.id)
            Task { await viewModel.sendExplicitAssistantRequest(input.text) }
            return
        }
        viewModel.draft += (viewModel.draft.isEmpty ? "" : "\n\n") + input.text
        let existing = Set(viewModel.attachments.map(\.id))
        viewModel.attachments.append(contentsOf: input.attachments.filter { !existing.contains($0.id) })
        consumedInputID = input.id
        onInputConsumed(input.id)
    }

    private func threadContent(_ proxy: GeometryProxy) -> some View {
        VStack(spacing: 0) {
            // The temporary state lives in the compact top-header entry
            // (badge + action menu). There is deliberately no persistent
            // banner: the ordinary chat layout is reused unchanged.
            if horizontalSizeClass == .compact, !embedded, showsRunStateReadout,
               viewModel.selectedRunWaitingForJobs || effectiveRunState != nil {
                HStack {
                    runStateReadout.lineLimit(2)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, viewModel.pendingApprovals.isEmpty ? 4 : 0)
                .background(.bar)
            }
            if let checklist = viewModel.presentedTaskChecklist {
                checklistStatus(checklist)
            }
            if presentedPendingPlan != nil {
                intelligenceStatus
            }
            Divider()
            if !viewModel.importantFiles.isEmpty {
                importantFilesStrip
                Divider()
            }
            // Exactly one top row: find replaces the linked-schedule pill
            // while active instead of stacking chrome.
            if search.isActive {
                ThreadSearchBar(model: search)
                Divider()
            } else if !embedded, let capsule = viewModel.linkedScheduleCapsule {
                TaskScheduleCapsuleView(
                    state: capsule,
                    onOpenDetail: {
                        scheduleDetail = ScheduleDetailRequest(scheduleID: capsule.scheduleID)
                    },
                    onChanged: {
                        Task { await viewModel.loadLinkedSchedules() }
                    }
                )
                Divider()
            }
            #if canImport(UIKit) && canImport(MapKit)
            if !documentAssistant, !embedded, !viewModel.isTemporary, !search.isActive {
                ToolboxConversationRoutesBar(conversationID: viewModel.conversationID)
            }
            #endif
            threadScroll
                // A tap on a message or the surrounding space returns to
                // reading. Let the controls and selection gestures go first.
                .scrollDismissesKeyboard(.never)
                .contentShape(Rectangle())
                .gesture(TapGesture().onEnded { transcriptFocus.returnToReading() })
            if !documentAssistant, !embedded, !viewModel.isTemporary, !search.isActive {
                PendingQuestionMenu(questions: environment.userQuestions, center: viewModel.center,
                                    excluding: viewModel.conversationID)
            }
            if let progress = parallelSubtaskProgress {
                ParallelSubtaskProgressLine(active: progress.active, completed: progress.completed) {
                    openParallelSubtasks(progress.children)
                }
                Divider()
            }
            UserQuestionPanel(
                questions: environment.userQuestions,
                conversationID: viewModel.conversationID,
                maximumHeight: min(proxy.size.height * (horizontalSizeClass == .compact ? 0.35 : 0.45), 360)
            )
            .padding(.horizontal)
            TaskMacBridgeAvailability(conversationID: viewModel.conversationID, runID: viewModel.selectedRunID)
            TaskRuntimePreparationBanner(runID: viewModel.selectedRunID)
            Group {
                if let status = viewModel.compactionStatus {
                    HStack(spacing: 8) {
                        if viewModel.isCompacting { ProgressView().controlSize(.small) }
                        Text(status).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(.horizontal).padding(.vertical, 8)
                    .accessibilityIdentifier("thread.compaction.status")
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: viewModel.compactionStatus)
            if let error = viewModel.actionError {
                errorBanner(error)
            }
            Group {
                if viewModel.canContinue {
                    continuationBar
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: viewModel.canContinue)
            if let goal = viewModel.activeGoal {
                goalStatusRow(goal)
            }
            composer(availableHeight: proxy.size.height)
        }
    }

    private func receiveVoiceDraft(_ returned: ContinuousVoiceReturnedDraft?) {
        guard let returned, returned.windowID == voiceWindowID,
              returned.ownerID == viewModel.conversationID else { return }
        if viewModel.isTemporary {
            viewModel.draft += (viewModel.draft.isEmpty || returned.text.isEmpty ? "" : "\n\n") + returned.text
        } else {
            viewModel.draft = returned.text
            viewModel.attachments = returned.attachments
        }
        Task { @MainActor in environment.continuousVoicePresentation.consumeReturnedDraft(returned.id) }
    }

    private func observedContent(_ proxy: GeometryProxy) -> some View {
        threadContent(proxy)
            .floePageSurface(base: FloeTheme.readingSurface)
            // Hardware-keyboard find. The menu row carries the visible
            // shortcut too; this zero-size button makes ⌘F work while the
            // thread has focus without adding another permanent control.
            .background {
                Button("") { beginSearch() }
                    .keyboardShortcut("f", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            // The composer input caps at one third of the actually
            // available height — rotation, split and dynamic-type relayouts
            // all funnel through this proxy.
            .helpPresentationHost(
                center: environment.contentUpdateCenter.helpCenter,
                sceneID: helpSceneID ?? "",
                currentConversationID: viewModel.isTemporary ? nil : viewModel.conversationID,
                currentRunID: !viewModel.isTemporary && viewModel.isRunning ? viewModel.selectedRun?.id : nil,
                settingsDestination: { target in
                    AnyView(SettingsRootView(environment: environment, initialHelpTarget: target)
                        .environmentObject(router))
                },
                onOpenSettings: { helpSettingsOpenAction($0) }
            )
            .environment(linuxStartup)
            .task(id: (viewModel.isRunning || viewModel.selectedRunWaitingForJobs) ? viewModel.selectedRunID : nil) {
                await linuxStartup.observe(runID: (viewModel.isRunning || viewModel.selectedRunWaitingForJobs) ? viewModel.selectedRunID : nil,
                                           service: environment.linuxGuestService)
            }
            .environment(\.nativeToolDiagnostics, NativeToolDiagnosticViewScope(
                conversationID: viewModel.conversationID, runID: viewModel.selectedRun?.id,
                observations: viewModel.nativeToolDiagnostics))
            .environment(\.composerHeightBudget, proxy.size.height)
            .environment(\.chatInlineContentScope, ChatInlineContentScope(
                conversationID: viewModel.conversationID, isTemporary: viewModel.isTemporary))
            .environment(\.gitHubSourceReturn, GitHubSourceReturnAction(conversationID: viewModel.conversationID) { runID in
                // Capture this canonical host; Notes stays inside its own
                // editor instead of opening its private assistant as Chat.
                Task { @MainActor in
                    await viewModel.selectRun(runID)
                    if !embedded && !documentAssistant {
                        router.openConversation(viewModel.conversationID, runID: runID)
                    }
                }
            })
            .modifier(ThreadNavigationTitle(title: viewModel.taskTitle.isEmpty ? String(localized: "thread.title") : viewModel.taskTitle, enabled: ownsNavigationTitle))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { if !embedded { stateToolbar } }
            .task {
                let model = viewModel
                search.connect(provider: { [weak model] query in
                    await model?.searchHits(for: query) ?? ThreadSearchResult(hits: [], includesDurableHistory: false)
                }, reveal: { [weak model] hit in
                    await model?.revealSearchHit(hit) ?? false
                })
                if !embedded { viewModel.selectedRunID = router.selectedRunID }
                await viewModel.load()
                guard !Task.isCancelled else { return }
                initialLoadFinished = true
                consumeComposerInputIfReady()
                if !embedded {
                    // Execution locations belong to SAVED ordinary tasks only.
                    // Notes assistants are embedded, and temporary sessions
                    // have no durable task row; both stay ineligible even if a
                    // caller ever changes their presentation.
                    if let conversation = try? await environment.conversationStore
                        .conversation(id: viewModel.conversationID) {
                        taskEnvironmentEligible = !viewModel.isConversationMissing
                            && conversation.purpose == .ordinary
                            && conversation.visibility == .normal
                    } else {
                        taskEnvironmentEligible = false
                    }
                }
                // Re-derive the shared design-entry state when a thread
                // opens: bootstrap-time refresh can race design-service
                // initialization, and run-end updates land here too.
                await environment.designEntryState.refresh(
                    conversationID: viewModel.conversationID, environment: environment)
                // A global search result opened this thread: reveal its exact
                // message after the bounded first page has loaded.
                if let id = await viewModel.consumePendingSearchJump() {
                    scrollRequest = ThreadScrollRequest(messageID: id)
                }
            }
            .task(id: search.query) {
                guard search.isActive else { return }
                if search.hasQuery {
                    try? await Task.sleep(for: .milliseconds(180))
                }
                guard !Task.isCancelled else { return }
                await search.search()
            }
            .onChange(of: search.focusedMessageID) { _, id in
                guard let id else { return }
                scrollRequest = ThreadScrollRequest(messageID: id)
            }
            .onChange(of: scrollRequest) { _, _ in approvalJump = nil }
            .onChange(of: viewModel.conversationID) { _, _ in approvalJump = nil }
            .onChange(of: viewModel.isRunning) { _, running in
                // A schedule can be created by a tool during this run; once
                // the run settles, re-read the trusted linkage so the pill
                // appears without reopening the conversation.
                if !running {
                    Task { await viewModel.loadLinkedSchedules() }
                }
            }
            .onReceive(NotificationCenter.default.publisher(
                for: ThreadSearchJumpCenter.notification)) { notice in
                guard let conversationID = notice.userInfo?["conversationID"] as? UUID,
                      conversationID == viewModel.conversationID else { return }
                Task {
                    if let id = await viewModel.consumePendingSearchJump() {
                        scrollRequest = ThreadScrollRequest(messageID: id)
                    }
                }
            }
            .task(id: composerInput?.id) {
                consumeComposerInputIfReady()
            }
            .onReceive(NotificationCenter.default.publisher(for: .floeInteractiveMessageDidChange)) { notice in
                if let message = notice.object as? PersistedMessage { viewModel.presentCommittedMessage(message) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .floeDeviceHistoryDidImport)) { notice in
                guard notice.object as? UUID == viewModel.conversationID else { return }
                importedDeviceHistoryRevision &+= 1
            }
            .task(id: importedDeviceHistoryRevision) {
                guard importedDeviceHistoryRevision != 0 else { return }
                await viewModel.refreshImportedDeviceHistory()
            }
            .onDisappear {
                automaticRead.cancel()
                viewModel.stopLiveUpdates()
            }
            .onReceive(environment.continuousVoicePresentation.$returnedDraft) { receiveVoiceDraft($0) }
            .onReceive(environment.settingsCenter.$defaultAgentMode) { globalApproval = $0 }
            .onReceive(environment.ttsSettingsService.$snapshot) { settings in
                autoReadEnabled = settings.autoReadEnabled
            }
            .onChange(of: automaticReadSignal, initial: true) { _, _ in
                refreshAutomaticRead()
            }

    }

    var body: some View {
        GeometryReader { proxy in
            observedContent(proxy)
            .modifier(LocalSettingsPresenter(center: viewModel.center,
                                             requests: viewModel.center.settingRequests,
                                             conversationID: viewModel.conversationID))
            .sheet(item: $structuredExport) { file in
                TaskExportShareSheet(url: file.url, lease: file.lease)
            }
            .sheet(isPresented: Binding(get: { answerForNotes != nil }, set: { if !$0 { answerForNotes = nil } })) {
                if let answerForNotes {
                    SaveChatAnswerToNotesSheet(text: answerForNotes, conversationID: viewModel.conversationID)
                }
            }
            .sheet(item: $repeatRequest) { request in
                TaskScheduleSheet(repeating: request) { await viewModel.loadLinkedSchedules() }
            }
            .sheet(item: $scheduleDetail, onDismiss: {
                Task { await viewModel.loadLinkedSchedules() }
            }) { request in
                TaskScheduleDetailView(scheduleID: request.scheduleID)
            }
            .sheet(item: $presentedChild) { child in
                NavigationStack {
                    ChildAgentDetailView(childRunID: child.id)
                }
            }
            .sheet(isPresented: $showingDraftTransfer) {
                ThreadDraftTransferSheet(model: viewModel)
            }
            .sheet(isPresented: $showingTaskEnvironment) {
                // Dismissal never cancels an in-flight migration: the job is
                // owned by the center service and resumes on reopen.
                TaskExecutionEnvironmentView(
                    environment: environment,
                    conversationID: viewModel.conversationID)
            }
            .sheet(isPresented: $showsTemporaryAbout) {
                TemporaryChatAboutSheet()
            }
            .sheet(item: pendingInputEditSheet) { edit in
                PendingInputEditor(
                    input: edit.input,
                    isActive: {
                        viewModel.pendingInputEdit == nil
                            || viewModel.pendingInputEdit?.id == edit.id
                    },
                    onRestoreToComposer: { text in
                        viewModel.restorePendingInputEditToComposer(edit, text: text)
                    },
                    onSaveAsync: { text in
                        await viewModel.savePendingInputEdit(edit, text: text)
                    }
                )
            }
            .sheet(isPresented: $showingGoalBuilder) {
                GoalBuilderSheet(goal: editingGoal, errorMessage: viewModel.actionError) { objective, criteria, blockers, stops in
                    if let editingGoal {
                        return await viewModel.editGoal(editingGoal, objective: objective, criteria: criteria,
                            blockingConditions: blockers, stoppingConditions: stops)
                    }
                    return await viewModel.createGoal(objective: objective, criteria: criteria,
                        blockingConditions: blockers, stoppingConditions: stops)
                }
            }
            .confirmationDialog(IDELanguageRunText.t("删除目标？", "Delete goal?"),
                isPresented: Binding(get: { goalPendingDeletion != nil }, set: { if !$0 { goalPendingDeletion = nil } }),
                titleVisibility: .visible, presenting: goalPendingDeletion) { goal in
                Button(IDELanguageRunText.t("删除目标", "Delete goal"), role: .destructive) {
                    Task { await viewModel.deleteGoal(goal) }
                }
            } message: { _ in
                Text(IDELanguageRunText.t("目标将停止后续自动推进，本轮仍会继续。对话、文件和已有结果会保留。",
                    "The Goal will stop advancing to future rounds. This round continues. Your conversation, files and results will be kept."))
            }
            .sheet(isPresented: $showingPermissionsSheet) {
                NavigationStack {
                    TaskPermissionsInspectorView(
                        conversationID: viewModel.conversationID,
                        isLocalModel: viewModel.usesLocalModel
                    )
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("action.done") { showingPermissionsSheet = false }
                            }
                        }
                }
                .presentationDetents([.medium, .large])
            }
            .fullScreenCover(item: $selectedGame) { link in
                ChatGameProjectScreen(link: link, environment: environment)
            }
            .sheet(item: $selectedAttachment) { request in
                ChatAttachmentOpenSheet(request: request, environment: environment).id(request.id)
            }
            .sheet(item: $selectedImportantFile) { file in
                NavigationStack {
                    FilePreviewView(
                        relativePath: file.path,
                        center: environment.workspaceCenter,
                        conversationID: viewModel.conversationID,
                        onDeleted: { if selectedImportantFile?.path == file.path { selectedImportantFile = nil } }
                    )
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("workspace.workspace_canvas_view.done") { selectedImportantFile = nil }
                        }
                    }
                }
            }
        }
        .appleImagePlaygroundHost(
            service: environment.appleImagePlaygroundService,
            sceneID: imagePlaygroundHostID,
            visibleConversationIDs: [viewModel.conversationID],
            active: scenePhase == .active && imagePlaygroundCanPresent)
    }

    /// Keep the original conversation binding while another local sheet is open;
    /// only new native-image requests are deferred by this presentability gate.
    private var imagePlaygroundCanPresent: Bool {
        !continuousVoiceActive && structuredExport == nil && scheduleDetail == nil && presentedChild == nil
            && !showingTaskEnvironment && !showsTemporaryAbout && editingPendingInput == nil
            && !showingGoalBuilder && !showingPermissionsSheet && selectedGame == nil && selectedAttachment == nil
            && selectedImportantFile == nil && !showingUsageDetails
    }

    private func checklistStatus(_ checklist: TaskChecklist) -> some View {
        DisclosureGroup(isExpanded: $showsChecklist) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(checklist.steps) { step in
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: checklistIcon(step.status))
                                .foregroundStyle(step.status == .completed ? Color.green : Color.secondary)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(step.title).font(.subheadline)
                                if !step.evidence.isEmpty {
                                    Text(step.evidence.joined(separator: " · ")).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 240)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(checklist.title).lineLimit(1)
                    if let step = checklist.currentStep {
                        Text(FloeL10n.l("chat.thread_detail_view.current", step.title)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer()
                Text(checklist.progressSummary)
                    .monospacedDigit().foregroundStyle(.secondary)
            }.font(.subheadline)
        }
        .padding(.horizontal, 14).padding(.vertical, 8)
        .accessibilityIdentifier("thread.checklist")
    }

    private func checklistIcon(_ status: TaskChecklist.Step.Status) -> String {
        switch status {
        case .pending: "circle"
        case .inProgress: "arrow.trianglehead.2.clockwise.rotate.90"
        case .completed: "checkmark.circle.fill"
        case .blocked: "pause.circle"
        case .cancelled: "minus.circle"
        }
    }

    private var importantFilesStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("chat.thread_detail_view.key_files", systemImage: "doc.text.magnifyingglass")
                    .font(FloeTheme.Typography.metadata.weight(.semibold))
                Spacer()
                Button("chat.thread_detail_view.all_files") { router.showInspector(.workspaceFiles) }
                    .font(FloeTheme.Typography.metadata)
            }
            .padding(.horizontal, 12)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(viewModel.importantFiles) { file in
                        Button {
                            selectedImportantFile = file
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: icon(for: file.path))
                                VStack(alignment: .leading, spacing: 1) {
                                    Text((file.path as NSString).lastPathComponent)
                                        .lineLimit(1)
                                    Text(file.action)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(FloeTheme.Typography.metadata)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(FloeTheme.groupedSurface, in: RoundedRectangle(cornerRadius: 9))
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("chat.thread_detail_view.open", systemImage: "doc.text") { selectedImportantFile = file }
                            Button("chat.thread_detail_view.copy_path", systemImage: "doc.on.doc") {
                                UIPasteboard.general.string = file.path
                            }
                        }
                        .accessibilityLabel("\(file.action) \(file.path)")
                    }
                }
                .padding(.horizontal, 12)
            }
        }
        .padding(.vertical, 8)
        .background(FloeTheme.readingSurface)
    }

    private func icon(for path: String) -> String {
        switch (path as NSString).pathExtension.lowercased() {
        case "py": "chevron.left.forwardslash.chevron.right"
        case "js", "ts", "mjs", "cjs": "curlybraces"
        case "html", "htm": "safari"
        case "csv": "tablecells"
        case "md", "markdown": "doc.richtext"
        case "pdf": "doc.fill"
        default: "doc.text"
        }
    }

    @ViewBuilder
    private var intelligenceStatus: some View {
        if let plan = presentedPendingPlan {
            ThreadPlanReview(plan: plan, isAccepting: viewModel.isAcceptingPlan,
                             onDismiss: { hiddenPlanConfirmations.insert(.init(plan)) }) { execution in
                Task { await viewModel.acceptLatestPlan(as: execution) }
            }
        }
    }

    private func openGoalBuilder(_ goal: ConversationGoal? = nil) {
        editingGoal = goal ?? viewModel.activeGoal
        showingGoalBuilder = true
    }

    private func goalStatusRow(_ goal: ConversationGoal) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 8) {
                Button { openGoalBuilder(goal) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(alignment: .firstTextBaseline) {
                            Label("goal.title", systemImage: "target").font(.subheadline.weight(.semibold))
                            Spacer(minLength: 8)
                            Text(viewModel.goalStatusTitle(goal.status))
                                .font(.caption).foregroundStyle(.secondary)
                                .accessibilityIdentifier("thread.goal.status")
                        }
                        Text(goal.objective).font(.subheadline).lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(IDELanguageRunText.t("编辑目标", "Edit goal"))
                .accessibilityValue(goal.objective)
                .accessibilityIdentifier("thread.goal.editSummary")
                .disabled(viewModel.isChangingGoal)
                Group {
                    if viewModel.isChangingGoal {
                        ProgressView().controlSize(.small).accessibilityLabel("goal.updating")
                    } else if viewModel.canResumeGoal {
                        Button("goal.resume", systemImage: "play.fill") {
                            Task { await viewModel.resumeActiveGoal() }
                        }
                        .accessibilityIdentifier("thread.goal.resume")
                    } else if viewModel.canPauseGoal {
                        Button("goal.pause", systemImage: "pause.fill") {
                            Task { await viewModel.pauseActiveGoal() }
                        }
                        .accessibilityIdentifier("thread.goal.pause")
                    }
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .frame(minWidth: 44, minHeight: 44)
                Menu {
                    if viewModel.canResumeGoal && viewModel.canPauseGoal {
                        Button("goal.pause", systemImage: "pause.fill") {
                            Task { await viewModel.pauseActiveGoal() }
                        }
                    }
                    Button(IDELanguageRunText.t("编辑目标", "Edit goal"), systemImage: "pencil") {
                        openGoalBuilder(goal)
                    }.accessibilityIdentifier("thread.goal.edit")
                    Button(IDELanguageRunText.t("删除目标", "Delete goal"), systemImage: "trash", role: .destructive) {
                        goalPendingDeletion = goal
                    }.accessibilityIdentifier("thread.goal.delete")
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(IDELanguageRunText.t("目标操作", "Goal actions"))
                .accessibilityIdentifier("thread.goal.actions")
                .disabled(viewModel.isChangingGoal)
            }
            ProgressView(value: Double(goal.steps.filter { $0.status == .completed }.count),
                         total: Double(max(1, goal.steps.count)))
                .accessibilityLabel("goal.progress")
            if let reason = viewModel.goalBlockedReason(goal) {
                Text(reason).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("thread.goal.blockedReason")
            }
            if goal.status == .paused, viewModel.isRunning {
                Text(IDELanguageRunText.t("长期目标已暂停，本轮继续执行。可用输入框的停止按钮结束本轮。",
                    "Long-term advancement is paused; this round continues. Use Stop in the composer to end this round."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if goal.status == .verifying && goal.acceptanceCriteria.contains(where: \.requiresUserConfirmation) {
                Button("goal.confirm_complete") {
                    Task { await viewModel.confirmGoalCompletion() }
                }
                .disabled(viewModel.isChangingGoal)
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(FloeTheme.groupedSurface)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("thread.goal")
    }

    // MARK: - Thread content

    private var threadScroll: some View {
        let timeline = viewModel.timeline
        let jump = approvalJump ?? scrollRequest.flatMap { request in
            viewModel.timelineID(forMessageID: request.messageID).map {
                ThreadTranscriptJump(id: request.id, rowID: $0)
            }
        }
        return ThreadTranscriptViewport(
            ready: viewModel.hasLoaded, searchIsActive: search.isActive, jump: jump,
            updates: ThreadTranscriptUpdates(textBytes: viewModel.liveStreamedText.utf8.count,
                reasoningBytes: viewModel.liveReasoningText.utf8.count, eventCount: viewModel.events.count,
                messageCount: viewModel.messages.count, isRunning: viewModel.isRunning,
                latestRowID: timeline.last?.id),
            firstRowID: timeline.first?.id, hasEarlierMessages: viewModel.hasEarlierMessages,
            loadingEarlierMessages: viewModel.loadingEarlierMessages,
            loadEarlier: {
                let previous = viewModel.messages.first?.id
                await viewModel.loadEarlierMessages()
                return previous != viewModel.messages.first?.id
            }
        ) { layout in
            ThreadTimelineRows(items: timeline, rowIDs: viewModel.timelineIDs, isRunning: viewModel.isRunning) {
                timelineRow($0, layout: layout)
            }

            #if canImport(AlarmKit)
            // A successful timer can precede any model text, including
            // while this run is parked in task.wait. Supply only its
            // unassigned cards until a real answer body takes over.
            if !viewModel.isTemporary, !search.isActive,
               !timeline.contains(where: {
                   if case .liveAssistantTail = $0 { return true }
                   return false
               }),
               let runID = viewModel.selectedRun?.id,
               legacyAnswerID(runID: runID) == nil {
                let timerProjection = viewModel.timerSources(runID: runID, isStreaming: true)
                if !timerProjection.isEmpty {
                    InlineAnswerBodyView(source: "")
                        .environment(\.inlineTimerProjection, timerProjection)
                }
            }
            #endif

            if viewModel.isRunning, viewModel.liveStateName == "preparingToolCall" {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("state.preparing_tool_call")
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("thread.tool_call.preparing")
            }

            if let usage = viewModel.usageSummary {
                ThreadUsageFooter(summary: usage)
            }

            if !embedded && viewModel.events.isEmpty && viewModel.messages.isEmpty {
                ContentUnavailableView {
                    Label("thread.empty", systemImage: "text.bubble")
                } description: {
                    Text("thread.empty.hint")
                }
            }
        }
        .id(viewModel.conversationID)
    }

    @ViewBuilder
    private func timelineRow(_ item: ThreadTimelineItem, layout: ThreadTranscriptLayout) -> some View {
        switch item {
        case .earlierEvents(let runID):
            // Visibility and real scroll gestures demand bounded pages.
            // Never move the reader to manufacture a new visibility edge.
            ThreadEarlierActivityRow(viewModel: viewModel, runID: runID,
                                     viewportFrame: layout.viewportFrame,
                                     scrollDemand: layout.earlierActivityDemand)
        case .userMessage(let message):
            if search.isActive,
               !viewModel.searchHighlightRanges(
                    for: message.id, query: search.query).isEmpty {
                ThreadSearchHighlightedUserMessage(
                    text: viewModel.searchVisibleText(for: message),
                    ranges: viewModel.searchHighlightRanges(
                        for: message.id, query: search.query))
            } else {
                MessageBubble(message: message, onRetryConfirmedPlan: viewModel.canRetryConfirmedPlan(message) ? { snapshot in
                    Task { await viewModel.retryConfirmedPlan(snapshot) }
                } : nil, onOpenAttachment: { item in
                    selectedAttachment = ChatAttachmentOpenRequest(conversationID: message.conversationID,
                        messageID: message.id, attachmentID: item.attachmentID)
                })
            }

        case .assistantMessage(let text, let idSuffix, _):
            // A task-level assistant message may carry REAL returned
            // attachments (e.g. the adopted design result returned by the
            // publication port). Render them through the same shared chip
            // surface; assistantText events resolve to no message and render
            // exactly as before.
            let persisted = UUID(uuidString: idSuffix).flatMap { messageID in
                viewModel.messages.first { $0.id == messageID && $0.role == "assistant" }
            }
            // The visible assistant text can come from an assistantText
            // EVENT (normal final replies) or from a persisted message
            // (legacy/task-level rows). Highlight the rendered visible text
            // in both cases; flatten Markdown first so search offsets belong
            // to the displayed string, never to source syntax.
            let searchQuery = search.isActive
                ? ConversationSearchQuery(raw: search.query)
                : ConversationSearchQuery(raw: "")
            // A visible phrase may cross Markdown delimiters. Match the
            // same projection used by retrieval, never raw source bytes.
            let visibleSearchText = searchQuery.isEmpty ? ""
                : ConversationSearchText.visibleText(role: "assistant", content: text)
            let searchRanges = searchQuery.ranges(in: visibleSearchText)
            // Bind timer creations to this exact durable answer. Search rows
            // flatten the body and get no cards.
            let owningRunID = answerRunID(persisted: persisted, idSuffix: idSuffix)
            #if canImport(AlarmKit)
            let timerProjection: [InlineTimerCardSource] = searchRanges.isEmpty
                ? owningRunID.map { runID in
                    viewModel.timerSources(runID: runID, answerID: UUID(uuidString: idSuffix),
                                           legacyAnswerID: legacyAnswerID(runID: runID))
                } ?? [] : []
            #endif
            Group {
            if !searchRanges.isEmpty {
                ThreadSearchHighlightedAssistantMessage(
                    text: visibleSearchText,
                    ranges: searchRanges)
            } else if let persisted {
                MessageBubble(message: persisted, displayedText: text, onSaveToNotes: saveAnswerToNotes,
                    onContinueInteractive: { value in viewModel.draft += (viewModel.draft.isEmpty ? "" : "\n\n") + value },
                    onOpenAttachment: { item in
                        selectedAttachment = ChatAttachmentOpenRequest(conversationID: persisted.conversationID,
                            messageID: persisted.id, attachmentID: item.attachmentID)
                    })
            } else if text.contains("```floe-interactive\n"), let sourceID = UUID(uuidString: idSuffix),
                      let source = viewModel.events.first(where: { $0.id == sourceID && $0.kind == .assistantText }) {
                InteractiveAnswerView(message: .init(id: sourceID, conversationID: viewModel.conversationID,
                    role: "assistant", content: text, createdAt: source.createdAt, runID: source.runID),
                    onContinue: { value in viewModel.draft += (viewModel.draft.isEmpty ? "" : "\n\n") + value }, onSaveToNotes: saveAnswerToNotes)
            } else {
                AssistantMessageView(
                    text: text, isStreaming: false,
                    allowsReadAloud: !viewModel.isRunning && viewModel.selectedRunID.flatMap {
                        FinalAnswerSpeech.answer(runID: $0, events: viewModel.events, messages: viewModel.messages)
                    }?.id.uuidString == idSuffix,
                    // Per-message playback ownership (primary SpeechService API):
                    // the timeline id IS the durable message id when persisted.
                    speechOwnerID: UUID(uuidString: idSuffix),
                    onSaveToNotes: saveAnswerToNotes,
                    helpRunID: UUID(uuidString: idSuffix).flatMap { sourceID in
                        viewModel.events.first(where: { $0.id == sourceID && $0.kind == .assistantText })?.runID
                    }
                )
            }
            }
            #if canImport(AlarmKit)
            .environment(\.inlineTimerProjection, timerProjection)
            #endif
            #if canImport(UIKit)
            if personalAssistant, let persisted, persisted.runID == nil {
                AssistantDeliveryLink(assistant: environment.proactiveAssistant, messageID: persisted.id)
            }
            #endif
            if searchRanges.isEmpty, let owningRunID, let answerID = UUID(uuidString: idSuffix),
               let run = viewModel.runs.first(where: { $0.id == owningRunID }) {
                if (viewModel.eventsByRun[owningRunID] ?? []).contains(where: { $0.id == answerID && $0.kind == .assistantText }) {
                    RunFileChangesDisclosure(runID: owningRunID, conversationID: run.conversationID, answerEventID: answerID)
                } else if RunStateLocalizer.isTerminal(run.state), legacyAnswerID(runID: owningRunID) == answerID {
                    RunFileChangesDisclosure(runID: owningRunID, conversationID: run.conversationID)
                }
            }

        case .event(let event):
            // Continuation lives in the single pinned continuationBar above
            // the composer; timeline rows keep the durable error/notice record
            // without repeating the same Continue button.
            ThreadEventView(
                event: event,
                isLive: viewModel.isRunning,
                hasError: viewModel.events.contains { $0.kind == .error },
                decisionSummary: decisionSummary(for: event),
                childRun: childRun(for: event),
                onOpenChild: { openChild($0) },
                conversationID: viewModel.conversationID,
                toolDetailExpansion: viewModel.toolDetailExpansion(for: event)
            )

        case .stepGroup(let events, let isLatest):
            StepGroupView(
                events: events,
                isLatest: isLatest,
                isLive: viewModel.isRunning && events.contains { $0.runID == viewModel.selectedRunID },
                hasError: events.contains { $0.kind == .error },
                liveFinishedTools: events.contains { $0.runID == viewModel.selectedRunID }
                    ? viewModel.liveFinishedTools : [:],
                pendingApprovals: viewModel.pendingApprovals,
                decisions: viewModel.decisionAnnotations,
                childRunRecords: viewModel.childRunRecords,
                onOpenChild: { openChild($0) },
                conversationID: viewModel.conversationID,
                onOpenGameFiles: documentAssistant || viewModel.isTemporary ? nil : { projectID in
                    selectedGame = ChatGameProjectLink(conversationID: viewModel.conversationID, projectID: projectID)
                },
                toolDetailExpansion: { viewModel.toolDetailExpansion(for: $0) },
                onToolCompletionsPresented: events.first?.runID == viewModel.selectedRunID
                    ? { viewModel.toolCompletionsPresented($0) } : nil,
                onResolveApproval: { approval, decision in
                    Task { await viewModel.resolve(approval, decision: decision) }
                }
            )

        case .terminal(let event):
            TerminalEventRow(event: event)

        case .missingFinalMessage:
            MissingFinalMessageRow()

        case .liveReasoning:
            ReasoningBlockView(
                text: viewModel.liveReasoningText,
                isStreaming: true
            )

        case .liveAssistantTail:
            Group {
                AssistantMessageView(
                    text: viewModel.liveStreamedText,
                    isStreaming: true, helpRunID: viewModel.selectedRun?.id
                )
                .onGeometryChange(for: Bool.self) { [viewport = layout.viewportFrame] geometry in
                    let frame = geometry.frame(in: .global)
                    return viewport.height > 0 && frame.height >= viewport.height * 0.8
                        && frame.minY <= viewport.minY + 8
                } action: { reachedTop in
                    if reachedTop { layout.pauseForReading?() }
                }
            }
            #if canImport(AlarmKit)
            // The streaming tail is the run's in-progress answer body:
            // project confirmed timers whose reference the stream omitted.
            .environment(\.inlineTimerProjection, viewModel.selectedRunID.map { runID in
                viewModel.timerSources(runID: runID, isStreaming: true)
            } ?? [])
            #endif

        case .liveThinking:
            ModelResponseWaitingView(title: RunStateLocalizer.responseWaitingTitle(
                for: viewModel.liveStateName ?? viewModel.selectedRun?.state))

        case .approval(let approval):
            ApprovalCardView(approval: approval) { decision in
                Task { await viewModel.resolve(approval, decision: decision) }
            }
        }
    }

    /// Read only the body's proven loaded run. An unbound legacy message
    /// may adopt timers only when it is one run's actual terminal fallback;
    /// arbitrary task-level messages never borrow the selected run.
    private func answerRunID(persisted: PersistedMessage?, idSuffix: String) -> UUID? {
        if let runID = persisted?.runID { return runID }
        if let eventID = UUID(uuidString: idSuffix),
           let found = viewModel.eventsByRun.first(where: { _, events in
               events.contains { $0.id == eventID && $0.kind == .assistantText }
           })?.key {
            return found
        }
        guard let messageID = persisted?.id else { return nil }
        let legacyRuns = viewModel.runs.filter { legacyAnswerID(runID: $0.id) == messageID }
        return legacyRuns.count == 1 ? legacyRuns.first?.id : nil
    }

    /// Match ThreadTimeline's legacy fallback selection from already-loaded
    /// state: terminal run, no rendered assistantText, then its last bound
    /// non-interactive assistant message or last unbound message in its window.
    private func legacyAnswerID(runID: UUID) -> UUID? {
        guard let run = viewModel.runs.first(where: { $0.id == runID }),
              RunStateLocalizer.isTerminal(run.state) else { return nil }
        let events = viewModel.eventsByRun[runID] ?? []
        guard !events.contains(where: { event in
            guard event.kind == .assistantText,
                  let payload = try? JSONDecoder().decode([String: String].self,
                    from: Data(event.payloadJSON.utf8)) else { return false }
            return !(payload["text"] ?? "").isEmpty
        }) else { return nil }
        let directlyBound = viewModel.messages.filter {
            $0.runID == runID && $0.role == "assistant" && !$0.parts.contains { $0.kind == .interactive }
        }
        let upperBound = run.endedAt ?? .distantFuture
        let candidates = directlyBound.isEmpty ? viewModel.messages.filter {
            $0.runID == nil && $0.role == "assistant"
                && $0.createdAt >= run.startedAt
                && $0.createdAt <= upperBound.addingTimeInterval(2)
        } : directlyBound
        guard let latest = candidates.last, !latest.content.isEmpty else { return nil }
        return latest.id
    }

    // MARK: - State toolbar (status + Stop/Retry + inspector)

    /// Markdown export of the conversation (title + user/assistant turns).
    private var exportMarkdown: String? {
        let messages = viewModel.messages
        guard !messages.isEmpty else { return nil }
        let title = viewModel.taskTitle.isEmpty ? FloeL10n.l("tab.chat") : viewModel.taskTitle
        var lines: [String] = ["# \(title)", ""]
        for message in messages {
            let role = message.role == "user" ? FloeL10n.l("hosts.user") : FloeL10n.l("chat.thread_detail_view.assistant")
            lines.append("## \(role)")
            lines.append("")
            // The trusted design confirmation exports as the same concise
            // localized summary the conversation shows, never the internal
            // target/grant payload. Every other message stays verbatim.
            lines.append(exportSummary(for: message) ?? message.content)
            lines.append("")
        }
        return lines.joined(separator: "\n")
    }

    /// Plain-text export of the conversation (title + user/assistant turns).
    private var exportText: String? {
        let messages = viewModel.messages
        guard !messages.isEmpty else { return nil }
        let title = viewModel.taskTitle.isEmpty ? FloeL10n.l("tab.chat") : viewModel.taskTitle
        let body = messages
            .map { message -> String in
                let role = message.role == "user" ? FloeL10n.l("hosts.user") : FloeL10n.l("chat.thread_detail_view.assistant")
                let content = exportSummary(for: message) ?? message.content
                return "\(role): \(content)"
            }
            .joined(separator: "\n\n")
        return "\(title)\n\n\(body)"
    }

    /// One export line for a message: the decision-specific concise sentence
    /// for a validated proposal decision, the existing concise notice summary
    /// for other trusted internal notices, nil (verbatim) otherwise.
    private func exportSummary(for message: PersistedMessage) -> String? {
        if let notice = ProposalDecisionPresentation.trustedNotice(for: message) {
            return notice.summary
        }
        return InternalNoticeProjection.userFacingSummary(for: message)
    }

    /// The compact decision line shown inside the matching tool step, when
    /// this event's call carries a projected automatic decision. Scoped to the
    /// event's OWN run: raw provider call ids repeat across runs, so a notice
    /// correlated to another run's call must never decorate this row.
    private func decisionSummary(for event: RunEventRecord) -> String? {
        let payload = ConversationCenter.decodePayload(event.payloadJSON)
        let callID = payload["callID"] ?? payload["id"] ?? ""
        let summaries = ThreadRunScopedResolution.decisionSummaries(
            callID: callID, runID: event.runID, in: viewModel.decisionAnnotations)
        return summaries.isEmpty ? nil : summaries.joined(separator: "\n")
    }

    /// The durable delegated-child record for this event's call, when the
    /// persisted relation maps the delegate call id to a child run OF THIS
    /// RUN. Run scoping is required: call ids are provider-supplied and repeat
    /// across runs, and the deep link must open the child this call created.
    private func childRun(for event: RunEventRecord) -> ChildRunRecord? {
        let payload = ConversationCenter.decodePayload(event.payloadJSON)
        let callID = payload["callID"] ?? payload["id"] ?? ""
        return ThreadRunScopedResolution.child(
            callID: callID, parentRunID: event.runID, in: viewModel.childRunRecords)
    }

    /// Opens the delegated child's durable transcript when the specific child
    /// is known; otherwise falls back to the child-agents inspector list for
    /// this conversation. Both render the same `ChildAgentDetailView` over the
    /// lifecycle owner's store — one UI source of truth.
    private func openChild(_ childRun: ChildRunRecord?) {
        if let childRun {
            presentedChild = PresentedChildRun(id: childRun.id)
        } else {
            router.inspectorRoute = AppRouter.InspectorRoute(
                content: .childAgents, conversationID: viewModel.conversationID)
        }
    }

    /// Live delegated children of the SELECTED run (parallel background
    /// work). Derived from the view model's durable child records — the same
    /// records the delegate cards and the child-agents inspector read — so
    /// the line never builds a second view of the run. `completed` counts
    /// ONLY real `.completed` children of this round: cancelled/failed/
    /// interrupted children are never reported as done. The line shows while
    /// at least one child is still active and passes all children from this turn
    /// to the detail entry.
    private var parallelSubtaskProgress: (active: Int, completed: Int, children: [ChildRunRecord])? {
        guard !viewModel.isTemporary, let runID = viewModel.selectedRun?.id else { return nil }
        let delegated = viewModel.childRunRecords.filter {
            $0.parentRunID == runID && $0.delegateCallID != nil
        }
        let active = delegated.filter { !$0.state.isTerminal }
        guard !active.isEmpty else { return nil }
        let completed = delegated.filter { $0.state == .completed }.count
        return (active.count, completed, delegated)
    }

    /// One compact progress line opens the EXISTING subtask detail: a single
    /// child opens its durable transcript directly; several open the shared
    /// child-agents inspector. No new registry, no duplicate entry.
    private func openParallelSubtasks(_ children: [ChildRunRecord]) {
        if children.count == 1, let child = children.first {
            presentedChild = PresentedChildRun(id: child.id)
        } else {
            router.inspectorRoute = AppRouter.InspectorRoute(
                content: .childAgents, conversationID: viewModel.conversationID, parentRunID: children.first?.parentRunID)
        }
    }

    /// Opens the find bar and focuses its field. The composer draft,
    /// attachments and selection are untouched; closing find does not move
    /// the reader away from the current hit.
    private func beginSearch() {
        search.begin()
    }

    @ToolbarContentBuilder
    private var stateToolbar: some ToolbarContent {
        if !embedded {
            temporaryToolbarItems
        }
        ToolbarItem(placement: .topBarTrailing) {
            usageToolbarHost
        }
        // Natural-language design page entry — the SHARED, published entry
        // state (derived from durable binding/envelope/capability truth,
        // refreshed at launch/restore/run-end). Ordinary Q&A gets nothing;
        // creative tasks stay conversation-first until a REAL artifact.
        let entry = designEntryState.presentation(for: viewModel.conversationID)
        if entry == .openWorkbench || entry == .viewArtifactEntry {
            ToolbarItem(placement: horizontalSizeClass == .compact ? .secondaryAction : .topBarTrailing) {
                Button {
                    guard let target = DesignLaunchBindingStore.load(
                        conversationID: viewModel.conversationID)?.target else { return }
                    router.presentedDesignPage = DesignPageRequest(
                        target: target, conversationID: viewModel.conversationID)
                } label: {
                    Label("design.page.open", systemImage: "square.on.square.dashed")
                }
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .accessibilityIdentifier("thread.designPage")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button {
                    beginSearch()
                } label: {
                    Label(ThreadSearchCopy.placeholder, systemImage: "magnifyingglass")
                }
                .accessibilityIdentifier("thread.find.menu")
                Divider()
                if !viewModel.isTemporary {
                if !documentAssistant, !embedded, taskEnvironmentEligible,
                   !viewModel.isConsumingDraft, viewModel.shouldPersistDraftEdits,
                   !viewModel.draft.isEmpty || !viewModel.attachments.isEmpty {
                    Button {
                        showingDraftTransfer = true
                    } label: {
                        Label(IDELanguageRunText.t("移动草稿…", "Move draft…"), systemImage: "arrow.right.square")
                    }
                    .accessibilityIdentifier("thread.draft.move")
                }
                if taskEnvironmentEligible, !documentAssistant, !embedded, let request = reusableRequest {
                    Button { repeatRequest = request } label: {
                        Label(IDELanguageRunText.t("按计划重复此任务…", "Schedule this task…"), systemImage: "calendar.badge.plus")
                    }
                    .accessibilityIdentifier("thread.schedule.repeat")
                }
                if taskEnvironmentEligible {
                    Button {
                        showingTaskEnvironment = true
                    } label: {
                        Label(IDELanguageRunText.t("任务运行位置", "Task Environment"),
                              systemImage: "shippingbox")
                    }
                    .accessibilityIdentifier("thread.taskEnvironment.menu")
                    Divider()
                }
                Button(refreshingMediaJobs ? "chat.thread_detail_view.refreshing_media_tasks" : "chat.thread_detail_view.refresh_media_task_status", systemImage: "arrow.clockwise") {
                    refreshingMediaJobs = true
                    Task {
                        defer { refreshingMediaJobs = false }
                        await viewModel.refreshMediaJobs()
                    }
                }
                .disabled(refreshingMediaJobs)
                Button(viewModel.activeGoal == nil ? FloeL10n.l("chat.thread_detail_view.set_goal_directly")
                    : IDELanguageRunText.t("编辑目标", "Edit goal"), systemImage: "target") {
                    openGoalBuilder()
                }
                Button(exporting ? "chat.thread_detail_view.exporting" : "chat.thread_detail_view.export_full_task_including_tool_results", systemImage: "doc.badge.gearshape") {
                    exporting = true
                    Task {
                        defer { exporting = false }
                        if let result = await viewModel.exportStructuredConversation() {
                            structuredExport = TaskExportFile(url: result.url, lease: result.lease)
                        }
                    }
                }.disabled(exporting)
                if let exportText {
                    ShareLink(item: exportText) {
                        Label("chat.thread_detail_view.export_conversation_text", systemImage: "square.and.arrow.up")
                    }
                }
                if let exportMarkdown {
                    ShareLink(item: exportMarkdown) {
                        Label("chat.thread_detail_view.export_conversation_markdown", systemImage: "doc.richtext")
                    }
                }
                Divider()
                }
                ForEach(FloeTaskInspectorItem.allCases) { item in
                    if (!viewModel.isTemporary || item == .progress),
                       let content = AppRouter.InspectorContent(rawValue: item.rawValue) {
                        inspectorButton(item.titleKey, icon: item.icon, content: content)
                    }
                }
                if router.inspectorVisible {
                    Divider()
                    Button("chat.thread_detail_view.hide_inspector", systemImage: "sidebar.right") { router.hideInspector() }
                }
            } label: {
                if viewModel.isTemporary {
                    Label("chat.thread_detail_view.progress", systemImage: "chart.bar")
                } else {
                    Label("inspector.files", systemImage: "sidebar.right")
                }
            }
            .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
            .accessibilityLabel(viewModel.isTemporary
                ? Text("chat.thread_detail_view.progress") : Text("inspector.files"))
            .accessibilityIdentifier("thread.inspector.menu")
        }
        ToolbarItem(placement: .topBarTrailing) {
            BackgroundPiPToolbarButton(
                videoService: environment.backgroundVideoService,
                isRunActive: viewModel.isRunning
                    || environment.backgroundRunCoordinator
                        .shouldOfferVisualSurfaceControl(conversationID: viewModel.conversationID)
            )
            .pipAudioQuickSettings(center: environment.settingsCenter, audioService: environment.pipAudioService)
        }
        // Stop stays available in the top bar while a run is active (including
        // approval/question waits). Continue has ONE home: continuationBar
        // above the composer, which also explains the stop reason and model.
        ToolbarItem(placement: .topBarTrailing) {
            if viewModel.isRunning {
                Button(role: .destructive) {
                    Task { await viewModel.cancel() }
                } label: {
                    Label("action.stop", systemImage: "stop.circle")
                }
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .accessibilityLabel("action.stop")
            }
        }
        if horizontalSizeClass != .compact, showsRunStateReadout {
            ToolbarItem(placement: .topBarTrailing) { runStateReadout }
        }
    }

    /// Effective run state for the top status, falling back to the durable
    /// selected run before the first live snapshot arrives.
    private var effectiveRunState: String? {
        viewModel.displayedRunState ?? viewModel.selectedRun?.state
    }

    /// While `continuationBar` already presents a stopped/truncated run and
    /// its recovery action, the top bar does not repeat that terminal status.
    /// Pending approvals always keep the actionable status reachable.
    private var showsRunStateReadout: Bool {
        !viewModel.canContinue || !viewModel.pendingApprovals.isEmpty
    }

    /// Finds the realized timeline row hosting this pending approval: either
    /// its standalone legacy row or the step group owning its tool request.
    private func approvalRowID(for approval: PendingApproval, in timeline: [ThreadTimelineItem]) -> String? {
        for item in timeline {
            switch item {
            case .approval(let candidate) where candidate.matches(runID: approval.runID, callID: approval.id):
                return item.id
            case .stepGroup(let events, _):
                let ownsCall = events.contains { event in
                    guard event.runID == approval.runID,
                          event.kind == .toolRequest || event.kind == .toolResult else { return false }
                    let payload = ConversationCenter.decodePayload(event.payloadJSON)
                    return (payload["callID"] ?? payload["id"]) == approval.id
                }
                if ownsCall { return item.id }
            default:
                continue
            }
        }
        return nil
    }

    private func jumpToPendingApproval() {
        let approvals = viewModel.pendingApprovals
        guard !approvals.isEmpty else { return }
        let timeline = viewModel.timeline
        let rowID = approvals.lazy.compactMap { approvalRowID(for: $0, in: timeline) }.first
            ?? timeline.last?.id
        guard let rowID else { return }
        approvalJump = ThreadTranscriptJump(rowID: rowID)
    }

    @ViewBuilder private var runStateReadout: some View {
        if !viewModel.pendingApprovals.isEmpty {
            let approvals = viewModel.pendingApprovals
            // An approval waiting off-screen (reader scrolled up) stays one
            // tap away even while the keyboard or question panel is open.
            Button(action: jumpToPendingApproval) {
                HStack(spacing: 4) {
                    Image(systemName: "hand.raised.circle.fill")
                        .accessibilityHidden(true)
                    Text(RunStateLocalizer.title(for: "waitingApproval"))
                    if approvals.count > 1 {
                        Text(verbatim: "· \(approvals.count)")
                            .monospacedDigit()
                    }
                    Image(systemName: "arrow.down.circle")
                        .accessibilityHidden(true)
                }
                .font(FloeTheme.Typography.metadata.weight(.semibold))
                .foregroundStyle(FloeTheme.pending)
                .frame(minHeight: FloeTheme.minimumTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(String(localized: "approval.required") + " · " + approvals[0].toolCall.toolName))
            .accessibilityHint(Text(IDELanguageRunText.t("跳转到审批卡片", "Jump to the approval card")))
            .accessibilityIdentifier("thread.run_state.waitingApproval")
        } else if viewModel.selectedRunWaitingForJobs {
            // A run parked for outstanding background jobs is WAITING, not
            // finished: the durable `checkpointed` reason says so.
            Text(ChatBilingualCatalog.localized(
                key: "state.waiting_for_background_work",
                en: "Waiting for background work", zh: "等待后台作业"))
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.pending)
                .accessibilityIdentifier("thread.run_state.awaitingDependency")
        } else if let state = effectiveRunState {
            Text(RunStateLocalizer.title(for: state))
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(RunStateLocalizer.color(for: state))
                .accessibilityLabel(Text(RunStateLocalizer.title(for: state)))
                .accessibilityIdentifier("thread.run_state.\(state)")
        }
    }

    // MARK: - Temporary chat (active state + Keep/End)

    /// Active temporary session: a compact top-header badge menu carrying the
    /// concise explanation plus the Keep and End actions — no persistent
    /// banner takes chat space. Starting a temporary chat belongs to the New
    /// Task launchpad entry ONLY (`home.temporary.toggle`); an ordinary saved
    /// chat never shows a temporary switch here, so a saved conversation can
    /// never be converted implicitly from its own thread.
    @ToolbarContentBuilder
    private var temporaryToolbarItems: some ToolbarContent {
        if viewModel.isTemporary {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    // A SHORT lifecycle header that fits the native menu's
                    // disabled-item clamp; the full lifecycle, tool/cloud and
                    // voice details stay readable behind the enabled About
                    // action below (a 3-line menu row clipped the long text).
                    Text("chat.temporary.header")
                        .accessibilityIdentifier("chat.temporary.hint")
                    Button {
                        showsTemporaryAbout = true
                    } label: {
                        Label("chat.temporary.about", systemImage: "info.circle")
                    }
                    .accessibilityIdentifier("chat.temporary.about")
                    Button {
                        Task { await viewModel.keepTemporaryChat() }
                    } label: {
                        switch viewModel.temporaryKeepState {
                        case .saving:
                            Label("chat.temporary.keep", systemImage: "tray.and.arrow.down")
                        case .partialRetry:
                            Label("chat.temporary.keepPartialRetry", systemImage: "tray.and.arrow.down")
                        case .failed:
                            Label("chat.temporary.keepFailedRetry", systemImage: "tray.and.arrow.down")
                        case .idle:
                            Label("chat.temporary.keep", systemImage: "tray.and.arrow.down")
                        }
                    }
                    .disabled(viewModel.temporaryKeepState == .saving)
                    .accessibilityLabel("chat.temporary.keep")
                    .accessibilityIdentifier("chat.temporary.keep")
                    Button(role: .destructive) {
                        endTemporaryChatFromHeader()
                    } label: {
                        Label("chat.temporary.end", systemImage: "xmark.circle")
                    }
                    .accessibilityLabel("chat.temporary.end")
                    .accessibilityIdentifier("chat.temporary.end")
                } label: {
                    // Explicit compact word + icon: a toolbar Label collapses
                    // to icon-only in compact layouts, which made the active
                    // temporary state indistinguishable from an ordinary
                    // chat's generic bubble. Same small native header menu,
                    // just a visible state word ("Temporary"/"临时").
                    HStack(spacing: 4) {
                        Image(systemName: "bubble.left.fill")
                        Text("chat.temporary.badge")
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(FloeTheme.primary)
                }
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .accessibilityLabel("chat.temporary.badge")
                .accessibilityIdentifier("chat.temporary.badge")
                .help(String(localized: "chat.temporary.banner"))
            }
        }
    }

    /// Explicit End from the compact header menu: the session is destroyed
    /// synchronously by the view model, then the caller routes to the
    /// restored ordinary conversation or the fresh-task surface.
    private func endTemporaryChatFromHeader() {
        Task {
            guard let target = await viewModel.endTemporaryChat() else { return }
            switch target {
            case .openConversation(let id):
                router.openConversation(id)
            case .openNewTask:
                router.startNewTask()
            }
        }
    }

    /// The context-usage ring and its popover host.
    ///
    /// Build 231 TestFlight feedback trapped in UIKit's
    /// `_UIZoomTransitionController.startInteractiveTransition` while
    /// SwiftUI's `UIKitPopoverBridge.dismissAndReset` dismissed a
    /// popover inside `ViewGraph.updateOutputs`. The
    /// stack matches that popover-dismissal class; this ring was the chat
    /// screen's only toolbar popover mounted on a conditionally-created
    /// source, so an approval resume or a usage tick could remove the
    /// presenter while the presentation was live.
    ///
    /// This host is mounted for the toolbar's lifetime; only the ring inside
    /// it is conditional. Availability loss and run switches clear the
    /// presented state explicitly so a later run's usage cannot resurrect
    /// it, and compact widths use the platform's default adaptation (a sheet
    /// on iPhone), avoiding the forced compact popover presentation.
    private var usageToolbarHost: some View {
        ZStack {
            if usageAvailability, let usage = viewModel.contextUsageSummary {
                Button {
                    // Capture the snapshot before presenting: the presented
                    // content must not collapse to an empty view if the run's
                    // usage disappears while SwiftUI tears the presentation
                    // down. It is replaced on the next open.
                    presentedUsageSummary = usage
                    showingUsageDetails = true
                } label: {
                    ContextUsageRing(fraction: usage.contextFraction)
                }
                .buttonStyle(.plain)
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .accessibilityLabel("chat.thread_detail_view.view_context_usage")
                .accessibilityValue(
                    usage.contextTokens > 0
                        ? "\(TokenUnitFormatter.string(usage.contextTokens)) / \(TokenUnitFormatter.string(usage.contextWindowTokens))"
                        : String(localized: "chat.context_usage.pending")
                )
            }
        }
        .onChange(of: usageAvailability) { _, available in
            if !available { showingUsageDetails = false }
        }
        .onChange(of: viewModel.selectedRun?.id) { _, _ in
            showingUsageDetails = false
        }
        .popover(isPresented: usageDetailsPresented) {
            if let summary = presentedUsageSummary {
                ContextUsageDetails(summary: summary)
                    .presentationCompactAdaptation(.automatic)
                    .presentationDetents([.medium])
            }
        }
    }

    /// Whether the ring currently has a source. The presented flag is derived
    /// from this so it can never outlive its data, while the explicit
    /// `onChange` above also clears the stored flag (otherwise the next run's
    /// usage would immediately re-present the popover).
    private var usageAvailability: Bool {
        (viewModel.contextUsageSummary?.contextWindowTokens ?? 0) > 0
    }

    private var usageDetailsPresented: Binding<Bool> {
        Binding(
            get: { showingUsageDetails && usageAvailability },
            set: { showingUsageDetails = $0 }
        )
    }

    private func inspectorButton(
        _ title: LocalizedStringKey,
        icon: String,
        content: AppRouter.InspectorContent
    ) -> some View {
        Button(title, systemImage: icon) { router.showInspector(content) }
            .accessibilityIdentifier("thread.inspector.open.\(content.rawValue)")
    }

    // MARK: - Error banner (honest failure surface)

    private func errorBanner(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "xmark.octagon")
                .foregroundStyle(FloeTheme.destructive)
                .accessibilityHidden(true)
            Text(message)
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.destructive)
            Spacer()
            Button {
                viewModel.dismissActionError()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.plain)
            .foregroundStyle(FloeTheme.destructive)
            .accessibilityLabel("chat.thread_detail_view.dismiss_error")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(FloeTheme.destructive.opacity(0.08))
    }

    private var continuationBar: some View {
        let compact = horizontalSizeClass == .compact
        return Group {
            if compact {
                VStack(alignment: .leading, spacing: 8) {
                    continuationSummary
                    continuationButton
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(spacing: 10) {
                    continuationSummary
                    Spacer(minLength: 4)
                    continuationButton
                }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(FloeTheme.pending.opacity(0.08))
    }

    private var continuationSummary: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: viewModel.canContinueTruncatedAnswer
                  ? "text.badge.plus"
                  : (viewModel.selectedRun?.state == "failed" ? "exclamationmark.circle" : "pause.circle"))
                .foregroundStyle(FloeTheme.pending)
                .padding(.top, 1)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(viewModel.continuationTitle)
                    .font(FloeTheme.Typography.metadata.weight(.semibold))
                Text(viewModel.continuationDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let modelDetail = viewModel.continuationModelDetail {
                    Text(modelDetail)
                        .font(.caption)
                        .foregroundStyle(viewModel.needsProvider ? FloeTheme.destructive : .secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var continuationButton: some View {
        Button {
            viewModel.retry()
        } label: {
            HStack(spacing: 6) {
                if viewModel.isContinuing {
                    ProgressView().controlSize(.small)
                }
                Label(viewModel.continueActionTitle,
                      systemImage: viewModel.canContinueTruncatedAnswer ? "text.badge.plus" : "play.fill")
                    .lineLimit(1)
            }
        }
        .buttonStyle(.borderedProminent)
        .frame(minHeight: FloeTheme.minimumTarget)
        .disabled(viewModel.needsProvider || viewModel.isContinuing)
        .accessibilityLabel(viewModel.continueActionTitle)
        .accessibilityIdentifier(viewModel.canContinueTruncatedAnswer
            ? "thread.continue_answer" : "thread.continue")
    }

    // MARK: - Composer (glass; reading surfaces stay opaque)

    @ViewBuilder
    private func composer(availableHeight: CGFloat) -> some View {
        if viewModel.isConversationMissing {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.and.exclamationmark.bubble.right")
                    .foregroundStyle(FloeTheme.pending)
                Text("chat.select_or_new")
                    .font(FloeTheme.Typography.metadata)
                Spacer()
            }
            .padding()
            .background(FloeTheme.pending.opacity(0.08))
            .accessibilityIdentifier("thread.conversation_missing")
        } else {
            VStack(spacing: 0) {
                if showsComposerBrowserPreview, !embedded, !documentAssistant, !viewModel.isTemporary,
                   structuredExport == nil, answerForNotes == nil, scheduleDetail == nil, presentedChild == nil,
                   !showingTaskEnvironment, editingPendingInput == nil, !showingGoalBuilder, !showingPermissionsSheet,
                   selectedAttachment == nil, selectedImportantFile == nil {
                    TaskBrowserLivePreview(center: environment.browserCenter,
                                           conversationID: viewModel.conversationID, inlineImage: false)
                }
                let composerInputs = viewModel.pendingInputs.filter {
                    $0.executionMode != BrowserControlNotice.executionMode && !["browserHandoff", "browserReturnComment"].contains($0.executionMode)
                }
                if !composerInputs.isEmpty {
                    // A long queue scrolls inside a bounded band instead of
                    // pushing the composer, Stop and Send off the screen.
                    let maxQueueHeight = min(180, max(96, availableHeight * 0.26))
                    ViewThatFits(in: .vertical) {
                        pendingInputQueue(composerInputs)
                        ScrollView {
                            pendingInputQueue(composerInputs)
                        }
                        .scrollBounceBehavior(.basedOnSize)
                        .frame(maxHeight: maxQueueHeight)
                    }
                    .frame(maxHeight: maxQueueHeight)
                }
                if viewModel.needsProvider {
                    addProviderBar
                }
                inlineTaskComposer
            }
        }
    }

    private func pendingInputQueue(_ inputs: [PendingUserInput]) -> some View {
        PendingInputQueueView(
            inputs: inputs,
            canSteer: viewModel.isRunning,
            onEdit: { viewModel.beginEditingPendingInput($0) },
            onDelete: { input in Task { await viewModel.removePendingInput(input) } },
            onMove: { input, offset in Task { await viewModel.movePendingInput(input, offset: offset) } },
            onSteer: { input in Task { await viewModel.promotePendingInput(input) } },
            onDemote: { input in Task { await viewModel.demotePendingInput(input) } }
        )
    }

    private var threadContinuousVoiceAction: (() -> Void)? {
        guard !documentAssistant else { return nil }
        return { openContinuousVoice() }
    }

    private var inlineTaskComposer: some View {
        ThreadComposerView(
            draft: $viewModel.draft,
            selectedModelID: $viewModel.selectedModelID,
            models: viewModel.availableModels,
            modelName: viewModel.selectedModelName,
            providerConfigured: !viewModel.needsProvider,
            isRunning: viewModel.isRunning,
            runningInputMode: Binding(
                get: { viewModel.runningInputMode },
                set: { viewModel.selectRunningInputMode($0) }
            ),
            canSend: viewModel.canSend,
            projects: viewModel.availableProjects,
            projectSelectionLocked: true,
            selectedProjectID: $viewModel.selectedProjectID,
            executionTarget: $viewModel.executionTarget,
            agentMode: Binding(
                get: { viewModel.effectiveAgentMode },
                set: { viewModel.selectAgentMode($0) }
            ),
            attachments: $viewModel.attachments,
            transcriptFocus: transcriptFocus,
            onSend: {
                // Sending owns the composer from this point. End any
                // in-flight dictation first so late partial results
                // cannot mutate the already-submitted prompt.
                environment.voiceInput.stop()
                automaticRead.cancel()
                Task { await viewModel.send(localComposer: true) }
            },
            onStop: {
                automaticRead.cancel()
                Task { await viewModel.cancel() }
            },
            onContinuousVoice: threadContinuousVoiceAction,
            onManualCompact: { viewModel.requestManualCompaction() },
            onEditGoal: viewModel.activeGoal == nil ? nil : { openGoalBuilder() },
            onModelApplied: { previous, incoming in
                // Recoverable history cleanup BEFORE the smaller-context
                // model's first dispatch. Silent when the history already
                // fits; surfaces only real outcomes on the existing status
                // line. Never blocks or reverses the user's model choice.
                viewModel.handleModelSwitchForHistory(previousModelID: previous, incoming: incoming)
            },
            onPermissions: { showingPermissionsSheet = true },
            approvalMode: EditorApprovalInheritance.effectiveMode(saved: viewModel.taskPolicy.approvalMode, global: globalApproval),
            approvalInherited: viewModel.taskPolicy.approvalMode == nil,
            contextID: viewModel.conversationID,
            isDraftConsumedBySend: viewModel.isConsumingDraft,
            embedded: embedded,
            documentAssistant: documentAssistant,
            personalAssistant: personalAssistant,
            temporary: viewModel.isTemporary,
            draftPersistenceEnabled: viewModel.shouldPersistDraftEdits,
            onDraftEdited: { viewModel.noteDraftEditedByUser() }
        )
    }

    private var addProviderBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "antenna.radiowaves.left.and.right")
                .foregroundStyle(FloeTheme.pending)
                .accessibilityHidden(true)
            Text("chat.add_provider.hint")
                .font(FloeTheme.Typography.metadata)
            Spacer()
            Button("setup.launcher.open") { router.presentedSetup = .manual }
                .buttonStyle(.bordered)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(FloeTheme.pending.opacity(0.08))
    }

    private var reusableRequest: TaskScheduleSheet.RepeatRequest? {
        guard !viewModel.isTemporary, !viewModel.isRunning,
              let run = viewModel.selectedRun, run.state == "completed",
              run.conversationID == viewModel.conversationID else { return nil }
        let text = viewModel.messages.filter {
            $0.role == "user" && $0.conversationID == run.conversationID && $0.runID == run.id
        }.map { viewModel.searchVisibleText(for: $0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: "\n\n")
        guard !text.isEmpty else { return nil }
        return .init(id: run.id, conversationID: run.conversationID,
                     workspaceID: viewModel.selectedProjectID, prompt: text)
    }

    private func openContinuousVoice() {
        guard !viewModel.isRunning, let voiceWindowID,
              let (_, model) = environment.conversationCenter.providerAndModel(
                modelID: viewModel.selectedModelID
              ) else { return }
        // Voice turns use their own Chat ceiling; opening and closing voice
        // never changes the user's durable composer mode.
        let request = ContinuousVoiceRequest(
            windowID: voiceWindowID, conversationID: viewModel.conversationID,
            modelID: model.id, workspaceID: viewModel.selectedProjectID,
            attachments: viewModel.isTemporary ? [] : viewModel.attachments,
            onConversationCreated: { _ in },
            onModelSelected: { viewModel.selectedModelID = $0 },
            onAttachmentsConsumed: { files in
                let ids = Set(files.map(\.id))
                viewModel.attachments.removeAll { ids.contains($0.id) }
            }
        )
        if environment.continuousVoicePresentation.present(request) {
            environment.voiceInput.stop()
            environment.speechService.stop()
        }
    }

    private var automaticReadSignal: AutomaticReadSignal {
        AutomaticReadSignal(
            loaded: viewModel.hasLoadedSpeechHistory, runID: viewModel.selectedRunID,
            runState: viewModel.runs.first?.state, lastEventID: viewModel.events.last?.id,
            running: viewModel.isRunning, draining: viewModel.isDraining,
            lastMessageID: viewModel.messages.last?.id,
            enabled: autoReadEnabled && !continuousVoiceActive && !documentAssistant
        )
    }

    private func makeAutomaticReadStream(_ id: UUID) -> ChatReadAloudStream {
        let handle = environment.speechService.beginStream(id: id)
        return ChatReadAloudStream(
            append: { handle.append($0) }, finish: { handle.finish() }, cancel: { handle.cancel() }
        )
    }

    private func refreshAutomaticRead() {
        guard viewModel.hasLoadedSpeechHistory else { return }
        automaticRead.establishHistoryBaseline(
            viewModel.messages.suffix(80).map(\.id) + viewModel.events.suffix(200).map(\.id),
            completedRunIDs: viewModel.runs.filter { $0.state == "completed" }.map(\.id)
        )
        let enabled = automaticReadSignal.enabled
            && viewModel.selectedRunID == viewModel.runs.first?.id
        if !enabled { automaticRead.cancel() }
        guard !viewModel.isRunning, !viewModel.isDraining,
              viewModel.selectedRun?.state == "completed",
              let runID = viewModel.selectedRunID,
              let final = FinalAnswerSpeech.answer(runID: runID, events: viewModel.events, messages: viewModel.messages) else { return }
        automaticRead.observeFinalMessages(
            [(id: final.id, runID: Optional(final.runID), text: AnswerSpeechText.spokenText(
                final.text, settings: environment.ttsSettingsService.snapshot))],
            enabled: enabled, makeStream: makeAutomaticReadStream
        )
    }
}

private struct ThreadUsageFooter: View {
    let summary: ThreadUsageSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 12) {
                Label("\(formatted(summary.inputTokens))", systemImage: "arrow.up")
                Label("\(formatted(summary.outputTokens))", systemImage: "arrow.down")
                Text(FloeL10n.l("chat.thread_detail_view.total", formatted(summary.totalTokens)))
                if summary.isEstimatedLive {
                    Text("chat.thread_detail_view.live_estimate")
                        .foregroundStyle(.tertiary)
                }
            }
            .font(FloeTheme.Typography.metadata)
            .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Text(FloeL10n.l("chat.thread_detail_view.context_reuse", reported(summary.cacheReadTokens)))
                Text(FloeL10n.l("chat.thread_detail_view.reasoning_usage", reported(summary.reasoningTokens)))
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
            HStack(spacing: 12) {
                Text(FloeL10n.l("chat.thread_detail_view.context_reuse_rate", percent(summary.cacheHitRate)))
                Text(FloeL10n.l("chat.thread_detail_view.generation_speed", speed(summary.tokensPerSecond)))
                Text(FloeL10n.l("chat.thread_detail_view.first_response", duration(summary.timeToFirstTokenMs)))
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(10)
        .background(FloeTheme.groupedSurface, in: RoundedRectangle(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func formatted(_ value: Int) -> String {
        TokenUnitFormatter.string(value)
    }

    private func reported(_ value: Int?) -> String {
        value.map(formatted) ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }

    private func percent(_ value: Double?) -> String {
        value.map { $0.formatted(.percent.precision(.fractionLength(1))) } ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }

    private func speed(_ value: Double?) -> String {
        value.map { FloeL10n.plural("settings.usage_statistics_view.fragments_sec", count: Int($0.rounded()), $0.formatted(.number.precision(.fractionLength(1)))) } ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }

    private func duration(_ value: Int?) -> String {
        value.map {
            "\((Double($0) / 1_000).formatted(.number.precision(.fractionLength(2))))s"
        } ?? FloeL10n.l("settings.usage_statistics_view.not_reported")
    }
}

/// A persisted message: user goals render as right-aligned bubbles with
/// attachment chips; other roles (final assistant answers) render as
/// Markdown in the left-aligned reading column.
private struct MessageBubble: View {
    let message: PersistedMessage
    var displayedText: String? = nil
    var onSaveToNotes: ((String) -> Void)? = nil
    var onContinueInteractive: ((String) -> Void)? = nil
    var onRetryConfirmedPlan: ((PlanConfirmationSnapshot) -> Void)? = nil
    var onOpenAttachment: ((AttachmentChipItem) -> Void)? = nil
    @EnvironmentObject private var router: AppRouter
    /// Explicit design entrance: one chosen attachment of this message as a typed
    /// chat-attachment target (original task + exact attachment identity).
    @State private var designTarget: DesignTarget?

    private var attachmentItems: [AttachmentChipItem] {
        AttachmentChipItem.items(in: message.parts)
    }

    /// Explicit typed design entry for ONE attachment. Multi-attachment
    /// messages list every file/image attachment as its own entry — never a
    /// first-attachment or current-selection heuristic.
    private func attachmentDesignTarget(attachmentID: UUID) -> DesignTarget {
        DesignOwnerTargets.chatAttachment(
            conversationID: message.conversationID,
            messageID: message.id,
            attachmentID: attachmentID)
    }

    private func openAttachmentDesign(_ item: AttachmentChipItem) {
        guard let id = item.attachmentID else { return }
        designTarget = attachmentDesignTarget(attachmentID: id)
    }

    var body: some View {
        Group {
            if let confirmation = PlanConfirmationSnapshot.from(message: message) {
                ConfirmedPlanMessageCard(snapshot: confirmation,
                    onRetryStart: onRetryConfirmedPlan.map { action in { action(confirmation) } })
            } else if message.role == "user" {
                UserMessageBubble(text: displayedText ?? message.content, attachments: attachmentItems,
                    onOpenAttachment: onOpenAttachment, onDesignAttachment: openAttachmentDesign)
            } else if InteractiveAnswerView.contains(message, text: displayedText) {
                VStack(alignment: .leading, spacing: 12) {
                    InteractiveAnswerView(message: message, displayedText: displayedText,
                        onContinue: onContinueInteractive, onSaveToNotes: onSaveToNotes)
                    AttachmentChipRow(items: attachmentItems, alignment: .leading, onOpen: onOpenAttachment, onDesign: openAttachmentDesign)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    AssistantMessageView(
                        text: displayedText ?? message.content, isStreaming: false,
                        speechOwnerID: message.id,
                        onSaveToNotes: onSaveToNotes, attachments: attachmentItems,
                        onOpenAttachment: onOpenAttachment, onDesignAttachment: openAttachmentDesign,
                        helpRunID: message.runID)
                    let results = message.parts.filter { $0.metadata["deviceHistory.tool"] != nil }
                    if !results.isEmpty {
                        DisclosureGroup(IDELanguageRunText.t("工具结果", "Tool Results")) {
                            ForEach(results) { result in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(verbatim: result.metadata["deviceHistory.tool"] ?? "")
                                        .font(.subheadline.weight(.medium))
                                    Text(verbatim: result.text ?? "")
                                        .font(.caption.monospaced()).textSelection(.enabled)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 4)
                            }
                        }
                        .font(.subheadline)
                    }
                }
            }
        }
        // Keep the text-selection gesture owned by the rendered text.
        // Attachment actions live on each attachment chip, not the message.
        .onChange(of: designTarget, initial: false) { _, target in
            // The per-attachment design entry opens the SAME conversation's
            // design page (preview + conversation), never a second chat and
            // never the old form — presented from the stable app root.
            guard let target else { return }
            router.presentedDesignPage = DesignPageRequest(
                target: target, conversationID: message.conversationID)
            designTarget = nil
        }
    }
}
private struct TaskExportFile: Identifiable {
    let id = UUID()
    let url: URL
    let lease: ScratchLeaseToken
}

/// One compact line for the selected run's live parallel subtasks, keeping
/// this round's completed count on the same line ("2 in progress · 1
/// completed"). Tapping it opens the existing subtask detail (transcript or
/// the shared inspector); it renders nothing when no delegated child is
/// active.
private struct ParallelSubtaskProgressLine: View {
    let active: Int
    let completed: Int
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: "person.2")
                    .accessibilityHidden(true)
                Text(title)
                    .lineLimit(1)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .accessibilityHidden(true)
            }
            .font(FloeTheme.Typography.metadata.weight(.medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("thread.parallelSubtasks")
    }

    private var title: String {
        guard completed > 0 else {
            return ChatBilingualCatalog.localized(
                key: "chat.thread_detail_view.parallel_subtasks_running",
                en: String(format: "%d subtask(s) in progress", active),
                zh: String(format: "%d 个子任务进行中", active))
        }
        return ChatBilingualCatalog.localized(
            key: "chat.thread_detail_view.parallel_subtasks_progress",
            en: String(format: "%d in progress · %d completed", active, completed),
            zh: String(format: "%d 项并行中 · %d 项已完成", active, completed))
    }
}

private struct TaskExportShareSheet: UIViewControllerRepresentable {
    let url: URL
    let lease: ScratchLeaseToken
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            lease.release()
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Full readable temporary-chat explanation opened from the badge menu.
///
/// The native menu row itself only fits a short lifecycle header; every
/// disclosure (immediate discard semantics, the read-only tool ceiling and
/// the provider's own processing policy, the voice-processing note) stays
/// fully readable here instead of being clipped or removed.
struct TemporaryChatAboutSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("chat.temporary.banner")
                        .accessibilityIdentifier("chat.temporary.about.lifecycle")
                    Text("chat.temporary.about.tools")
                        .accessibilityIdentifier("chat.temporary.about.tools")
                    Text("chat.temporary.voiceNote")
                        .accessibilityIdentifier("chat.temporary.voice.note")
                }
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("chat.temporary.about.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(String(localized: "providers.save.done")) { dismiss() }
                        .frame(minHeight: FloeTheme.minimumTarget)
                        .accessibilityIdentifier("chat.temporary.about.done")
                }
            }
        }
    }
}
#endif
