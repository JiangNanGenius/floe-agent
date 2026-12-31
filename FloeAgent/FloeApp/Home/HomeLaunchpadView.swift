// FloeApp — Home launchpad: the quiet start-work surface.
//
// SPDX-License-Identifier: MPL-2.0
//
// Home is where work STARTS — a calm, input-first surface — not a
// conversation-history page (that is Chat). The launchpad centers a large
// composer under the app icon and welcome line, with real quick entries
// into existing surfaces (workspace files, documents via the composer,
// hosts, providers). Entries that have no backing feature yet are shown
// disabled and honest — nothing simulates success.
//
// The thread only exists after the first message is sent; Home then
// pushes it on Home's own navigation stack without touching Chat's
// selection.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import FloeCore
import FloeModels
import FloePersistence

/// The Home root: start-work launchpad.
struct HomeLaunchpadView: View {
    @Environment(\.floeHolidayTheme) private var theme
    @ObservedObject private var center: ConversationCenter
    @StateObject private var viewModel: HomeLaunchpadViewModel
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.continuousVoiceWindowID) private var voiceWindowID
    @State private var showsDraftPermissions = false
    private let designStart: Bool
    private let onTaskCreated: (@MainActor (UUID) -> Void)?

    init(center: ConversationCenter, workspaceID: UUID? = nil,
         draftStorageID: UUID = ComposerDraftStore.homeDraftID,
         initialDraft: String? = nil, designStart: Bool = false,
         designLaunchBindingProvider: (@MainActor () -> DesignLaunchBinding?)? = nil,
         onTaskCreated: (@MainActor (UUID) -> Void)? = nil) {
        self.center = center
        self.designStart = designStart
        self.onTaskCreated = onTaskCreated
        // Only the canonical Home composer may take Shortcuts drafts.
        // Creative design entry (designStart) and any foreign draft identity
        // never consume the queue, so a wrong route cannot take over.
        let acceptsShortcutInbox = draftStorageID == ComposerDraftStore.homeDraftID
            && !designStart && !ComposerDraftStore.isHomeComposerUITestEnabled
        _viewModel = StateObject(wrappedValue: HomeLaunchpadViewModel(
            center: center,
            selectedProjectID: workspaceID,
            draftStorageID: draftStorageID,
            initialDraft: initialDraft,
            designLaunchBindingProvider: designLaunchBindingProvider,
            acceptsShortcutInbox: acceptsShortcutInbox
        ))
    }

    var body: some View {
        GeometryReader { proxy in
            ViewThatFits(in: .vertical) {
                header
                welcomeText
                Color.clear.accessibilityHidden(true)
            }
            .padding(.horizontal, 24)
            .frame(maxWidth: 720)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(alignment: .leading, spacing: 12) {
                    composer
                }
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 8)
                .frame(maxWidth: 720)
                .frame(maxWidth: .infinity)
                .background(theme == nil ? FloeTheme.readingSurface.opacity(0.98) : Color.clear)
            }
            // The composer input caps at one third of the actually
            // available height (rotation, split, dynamic type).
            .environment(\.composerHeightBudget, proxy.size.height)
        }
        .floePageSurface(base: FloeTheme.readingSurface, prominent: true)
        .navigationTitle(LocalizedStringKey(launchTitleKey))
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await viewModel.load()
            // Durable FIFO delivery: the view model only accepts into an
            // empty, idle composer, acknowledges only while the entry-
            // specific handoff receipt is verified on disk beside the placed
            // text, and keeps every other entry safely queued.
            await viewModel.acceptShortcutInbox()
            // Only an already confirmed New Task choice is consumed here.
            await center.environment.shareIntakeCenter.refresh()
            if acceptsExternalTaskImports {
                await environment.importDestinationCenter
                    .applyConfirmedNewTaskEnvelopes(to: viewModel)
            }
        }
        .onReceive(environment.importDestinationCenter.$confirmedNewTaskRevision) { revision in
            guard revision > 0, acceptsExternalTaskImports else { return }
            Task {
                await environment.importDestinationCenter
                    .applyConfirmedNewTaskEnvelopes(to: viewModel)
            }
        }
        .onReceive(environment.shareIntakeCenter.$pending) { _ in
            guard acceptsExternalTaskImports else { return }
            Task {
                await environment.importDestinationCenter
                    .applyConfirmedNewTaskEnvelopes(to: viewModel)
            }
        }
        .onReceive(environment.continuousVoicePresentation.$returnedDraft) { returned in
            guard let returned, returned.windowID == voiceWindowID,
                  returned.ownerID == viewModel.draftStorageID else { return }
            viewModel.draft = returned.text
            viewModel.attachments = returned.attachments
            Task { @MainActor in environment.continuousVoicePresentation.consumeReturnedDraft(returned.id) }
        }
        .onReceive(NotificationCenter.default.publisher(for: FloeShortcutInbox.didEnqueue)) { _ in
            // A Shortcuts run just placed a draft while Home is open: update
            // the count and, if the composer is free, deliver it now.
            Task { await viewModel.acceptShortcutInbox() }
        }
        // A Settings change reloads the center asynchronously; both the stored
        // default and the offered model list can change under an open Home
        // screen. Re-validate against the fixed fallback order instead of
        // leaving a disabled/deleted model selected (which used to disable
        // send and show "no model configured").
        .onChange(of: center.modelPreferences) { _, _ in
            viewModel.reconcileModelSelection()
        }
        .onChange(of: center.availableAgentModels.map(\.id)) { _, _ in
            viewModel.reconcileModelSelection()
        }
        .toolbar {
            if !designStart {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: startTemporaryChatEntry) {
                        Label("chat.temporary.toggle", systemImage: "bubble.left")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(Color.secondary)
                    }
                    .disabled(!viewModel.canStartTemporaryChat)
                    .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                    .accessibilityLabel("chat.temporary.toggle")
                    .accessibilityIdentifier("home.temporary.toggle")
                    .accessibilityHint("chat.temporary.toggle.hint")
                    .help(String(localized: "chat.temporary.toggle.hint"))
                }
            }
        }
        .sheet(isPresented: $showsDraftPermissions) {
            DraftTaskPermissionsSheet(
                policy: $viewModel.draftPolicy,
                isLocalModel: viewModel.usesLocalModel
            )
        }
    }

    // MARK: - Header: brand mark + welcome

    private var header: some View {
        let image = AppIconImage.current
        let ordinaryHome = !designStart && onTaskCreated == nil
            && viewModel.draftStorageID == ComposerDraftStore.homeDraftID && center.temporarySession == nil
        return FloeWorkbenchWelcomeHeader(
            icon: Image(uiImage: image ?? UIImage()),
            showsHoliday: ordinaryHome && image != nil
        ) {
            HomeWelcomeText(key: launchPromptKey)
        }
    }

    private var welcomeText: some View {
        HomeWelcomeText(key: launchPromptKey)
            .font(.title2.weight(.semibold))
            .multilineTextAlignment(.center)
            .accessibilityAddTraits(.isHeader)
    }

    // MARK: - Composer (centered, prominent)

    private var acceptsExternalTaskImports: Bool {
        !designStart && viewModel.draftStorageID == ComposerDraftStore.homeDraftID
            && !ComposerDraftStore.isHomeComposerUITestEnabled
    }

    private var launchTitleKey: String {
        if designStart { return "design.conversation.start_title" }
        return viewModel.agentMode == .chat ? "chat.new.title" : "workbench.new_task"
    }

    private var launchPromptKey: String {
        if designStart { return "design.conversation.start_prompt" }
        return viewModel.agentMode == .chat ? "chat.new.prompt" : "home.welcome"
    }

    private var composer: some View {
        VStack(spacing: 0) {
            if !designStart {
                ShareIntakeCard(
                    center: center.environment.shareIntakeCenter,
                    destination: viewModel
                )
            }
            if viewModel.showsShortcutInboxBanner {
                shortcutInboxBar
            }
            if !viewModel.pendingApprovals.isEmpty {
                approvalsStrip
            }
            if !viewModel.hasConfiguredProvider {
                FloeModelSetupBanner(actionTitle: "setup.launcher.open") { router.presentedSetup = .manual }
            }
            if let error = viewModel.actionError {
                errorBar(error)
            }
            taskComposer
                #if DEBUG
                .frame(maxWidth: ComposerBalanceFixture.active ? 320 : .infinity)
                #endif
        }
    }

    private var continuousVoiceAction: (() -> Void)? {
        guard !designStart else { return nil }
        return { openContinuousVoice() }
    }

    #if DEBUG
    // A display-only choice for geometry tests. Keep credentials and the
    // actual model selection untouched on the shared simulator.
    private static let layoutModel = ModelProfile(
        providerID: UUID(), remoteModelID: "layout", displayName: "k3.1-pro",
        limits: .init(contextTokens: 16384, maxOutputTokens: 2048), capabilities: [.text, .tools])
    #endif

    private var taskComposer: some View {
        #if DEBUG
        let fixture = ComposerDraftStore.isHomeComposerUITestEnabled
            && ProcessInfo.processInfo.arguments.contains("--ui-test-model-layout") ? Self.layoutModel : nil
        #else
        let fixture: ModelProfile? = nil
        #endif
        return ThreadComposerView(
            draft: $viewModel.draft,
            selectedModelID: fixture.map { .constant($0.id) } ?? $viewModel.selectedModelID,
            models: fixture.map { [$0] } ?? viewModel.availableModels,
            modelName: fixture?.displayName ?? viewModel.activeModelName,
            providerConfigured: viewModel.hasConfiguredProvider,
            isRunning: false,
            canSend: viewModel.canSend,
            projects: viewModel.availableProjects,
            selectedProjectID: $viewModel.selectedProjectID,
            executionTarget: $viewModel.executionTarget,
            agentMode: $viewModel.agentMode,
            attachments: $viewModel.attachments,
            onSend: sendTask,
            onStop: {},
            onContinuousVoice: continuousVoiceAction,
            onPermissions: { showsDraftPermissions = true },
            approvalMode: viewModel.draftPolicy.approvalMode,
            draftIdentity: viewModel.draftStorageID,
            isDraftConsumedBySend: viewModel.isConsumingDraft,
            notesDraftID: viewModel.draftConversationID
        )
    }

    // MARK: - Status strips

    private func openContinuousVoice() {
        guard let voiceWindowID,
              let (_, model) = center.providerAndModel(modelID: viewModel.selectedModelID) else { return }
        // Keep the Home selection for the conversation after voice exits.
        // The voice driver applies Chat only to its own turns.
        // CARRY THE ACTUAL TEMPORARY IDENTITY: while a RAM-only 临时聊天
        // session exists, voice continues THAT conversation — a first
        // utterance must never defer-create a persisted thread. Temporary
        // sessions own a text-only ceiling: Home's staged attachments are
        // never granted to a temporary voice round.
        let temporaryConversationID = center.temporarySession?.conversation.id
        let request = ContinuousVoiceRequest(
            windowID: voiceWindowID, conversationID: temporaryConversationID, modelID: model.id,
            workspaceID: viewModel.selectedProjectID,
            attachments: temporaryConversationID == nil ? viewModel.attachments : [],
            onConversationCreated: { id in router.openThreadFromHome(id) },
            draftOwnerID: viewModel.draftStorageID,
            onAttachmentsConsumed: { files in
                let ids = Set(files.map(\.id))
                viewModel.attachments.removeAll { ids.contains($0.id) }
            },
            reasoningDraftOwnerID: viewModel.draftConversationID,
            preferredModeForNewConversation: viewModel.agentMode
        )
        if environment.continuousVoicePresentation.present(request) {
            environment.voiceInput.stop()
            environment.speechService.stop()
        }
    }

    /// Compact actionable notice for queued Shortcuts drafts. It only shows
    /// when entries are actually waiting; taking a draft is explicit when
    /// the composer is busy and automatic once it is free again.
    private var shortcutInboxBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "tray.and.arrow.down")
                .foregroundStyle(FloeTheme.primary)
                .accessibilityHidden(true)
            Text(FloeL10n.plural("shortcuts.inbox.waiting", count: viewModel.shortcutInboxCount))
                .font(FloeTheme.Typography.metadata)
            Spacer()
            Button("shortcuts.inbox.take") {
                Task { await viewModel.acceptShortcutInbox() }
            }
            .buttonStyle(.bordered)
            .disabled(!viewModel.canAcceptShortcutDraft)
            .frame(minHeight: FloeTheme.minimumTarget)
            .accessibilityIdentifier("home.shortcuts.inbox.take")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(FloeTheme.primary.opacity(0.08))
    }

    private var approvalsStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(viewModel.pendingApprovals) { approval in
                    Button {
                        router.openConversation(approval.conversationID, runID: approval.runID)
                    } label: {
                        Label(
                            approval.toolCall.toolName,
                            systemImage: "exclamationmark.shield.fill"
                        )
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(FloeTheme.pending)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(FloeTheme.pending.opacity(0.12), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .frame(minHeight: FloeTheme.minimumTarget)
                    .accessibilityLabel(
                        String(localized: "approval.required")
                            + " " + approval.toolCall.toolName
                    )
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
    }

    private func errorBar(_ message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "xmark.octagon")
                .foregroundStyle(FloeTheme.destructive)
                .accessibilityHidden(true)
            Text(message)
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.destructive)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(FloeTheme.destructive.opacity(0.08))
    }

    // MARK: - Actions

    /// New Task remains ordinary by default. Temporary chat is an explicit
    /// header action on the already-open launchpad, with no extra chooser.
    private func startTemporaryChatEntry() {
        Task {
            if let conversationID = await viewModel.startTemporaryChat() {
                router.openConversation(conversationID)
            }
        }
    }

    /// Sends the draft and opens the new thread on Home's own stack.
    private func sendTask() {
        // Both inline and expanded-editor sends freeze the visible choice
        // at the UI action, before the unstructured launch task can suspend.
        let modeSelection = viewModel.captureTaskMode()
        Task {
            if let conversationID = await viewModel.sendNewTask(modeSelection: modeSelection) {
                if let onTaskCreated {
                    onTaskCreated(conversationID)
                } else {
                    router.openThreadFromHome(conversationID)
                }
            }
        }
    }
}

/// Animate glyph drawing rather than splitting the sentence into views, so
/// native wrapping, Dynamic Type, and VoiceOver keep one stable text layout.
private struct HomeWelcomeText: View {
    let key: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var revealed = false
    @State private var forceStatic = false

    var body: some View {
        Text(LocalizedStringKey(key))
            .textRenderer(HomeWelcomeRenderer(progress: reduceMotion || revealed ? 1 : 0,
                                               isStatic: reduceMotion || forceStatic))
            .onAppear {
                guard !revealed else { return }
                if reduceMotion { finish() }
                else { withAnimation(.linear(duration: 0.8)) { revealed = true } }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { finish() }
            }
            .onChange(of: reduceMotion) { _, reduced in
                if reduced { finish() }
            }
            .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
                finish()
            }
    }

    private func finish() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { revealed = true; forceStatic = true }
    }
}

private struct HomeWelcomeRenderer: TextRenderer {
    var progress: Double
    var isStatic = false
    var displayPadding: EdgeInsets { EdgeInsets(top: 0, leading: 0, bottom: 6, trailing: 0) }
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        if isStatic {
            for line in layout { context.draw(line) }
            return
        }
        let slices = layout.flatMap { $0 }.flatMap { $0 }
        let count = max(slices.count - 1, 1)
        for (index, slice) in slices.enumerated() {
            let start = Double(index) / Double(count) * 0.55
            let phase = min(max((progress - start) / 0.45, 0), 1)
            let eased = 1 - pow(1 - phase, 3)
            var glyphContext = context
            glyphContext.opacity *= eased
            glyphContext.translateBy(x: 0, y: 5 * (1 - eased))
            glyphContext.draw(slice)
        }
    }
}

/// Reads the built app icon (the flowing cyan-blue-violet loop brand
/// mark) so Home uses the real asset instead of any drawn mascot.
enum AppIconImage {
    static var current: UIImage? {
        guard let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
              let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
              let files = primary["CFBundleIconFiles"] as? [String],
              let name = files.last else {
            return UIImage(named: "AppIcon")
        }
        return UIImage(named: name)
    }
}
#endif
