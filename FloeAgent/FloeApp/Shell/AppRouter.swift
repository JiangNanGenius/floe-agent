// FloeApp — App-wide navigation router and scene-phase wiring.
//
// SPDX-License-Identifier: MPL-2.0
//
// One router instance drives the adaptive sidebar workbench on both idioms.
// It owns compatibility destinations, column visibility, the currently selected
// conversation/run/host identifiers, and the scene-phase →
// PlatformBackgroundPolicy forwarding (moved out of the view layer).

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import Foundation
import FloeCore

/// One root-level design page presentation: the typed target and the SAME
/// original conversation it belongs to. Identifiable by its own id so
/// repeated entries replace cleanly.
struct DesignPageRequest: Identifiable, Hashable, Sendable {
    let id = UUID()
    let target: DesignTarget
    let conversationID: UUID
}

enum SetupPresentation: String, Identifiable, Hashable, Sendable {
    case firstLaunch
    case manual
    var id: String { rawValue }
}

/// The one source of truth for the work surface. Home, history rows,
/// workspace rows and newly-created tasks all project this same selection;
/// there is no independent Home-vs-Chat conversation state to become stale.
enum WorkbenchSelection: Hashable, Sendable {
    case overview
    case assistant
    case newTask(workspaceID: UUID?)
    case workspace(UUID)
    case conversation(UUID)
}

/// Pure per-window lifecycle bookkeeping. `AppRouter` remains shared navigation
/// state, while every WindowGroup content instance supplies its own stable ID.
/// Removing a scene drops its last phase so a discarded foreground window can
/// never keep the app-wide aggregate falsely active.
struct AppScenePhaseAggregation: Sendable, Equatable {
    private(set) var phasesBySceneID: [String: PolicyScenePhase] = [:]

    static func effectivePhase(
        for phases: [PolicyScenePhase]
    ) -> PolicyScenePhase {
        if phases.contains(.active) { return .active }
        if phases.contains(.inactive) { return .inactive }
        // No remaining window is equivalent to app-wide background for
        // resources shared across scenes (SSH/VNC owners in particular).
        return .background
    }

    var effectivePhase: PolicyScenePhase {
        Self.effectivePhase(for: Array(phasesBySceneID.values))
    }

    /// Returns the new aggregate only when this scene report changes it.
    /// Callers can therefore keep app-wide resources stable when a background
    /// window coexists with another active window.
    @discardableResult
    mutating func report(
        _ phase: PolicyScenePhase,
        sceneID: String
    ) -> PolicyScenePhase? {
        let previousEffectivePhase = effectivePhase
        phasesBySceneID[sceneID] = phase
        let newEffectivePhase = effectivePhase
        return newEffectivePhase == previousEffectivePhase ? nil : newEffectivePhase
    }

    struct Removal: Sendable, Equatable {
        var removedPhase: PolicyScenePhase
        /// The new aggregate, or nil when another scene keeps it unchanged.
        var effectivePhaseChange: PolicyScenePhase?
    }

    @discardableResult
    mutating func remove(sceneID: String) -> Removal? {
        let previousEffectivePhase = effectivePhase
        guard let removedPhase = phasesBySceneID.removeValue(forKey: sceneID) else {
            return nil
        }
        let newEffectivePhase = effectivePhase
        return Removal(
            removedPhase: removedPhase,
            effectivePhaseChange: newEffectivePhase == previousEffectivePhase
                ? nil
                : newEffectivePhase
        )
    }
}

/// Navigation state and background-policy wiring for the whole app.
/// Views bind to this; they never hold policy or selection state of their own.
@MainActor
final class AppRouter: ObservableObject {
    private var hasExplicitLaunchTarget = false
    private var scenePhaseAggregation = AppScenePhaseAggregation()
    /// Remote session owners are app-wide. Serialize effective scene changes
    /// so a slow background suspension cannot finish after a newer foreground
    /// reconciliation and leave the shared owners paused.
    private var remoteScenePhaseTask: Task<Void, Never>?
    private var conversationRouteAvailability = ConversationRouteAvailability()
    private var conversationAvailabilityTask: Task<Void, Never>?
    @Published private(set) var isValidatingConversation = false

    // MARK: - Selection

    /// Compatibility destination for deep links and legacy callers.
    @Published var selection: AppDestination = .home

    /// The active iPad sidebar selection, including promoted More sections.
    @Published var sidebarSelection: SidebarSelection? = .workbench(.newTask(workspaceID: nil))

    /// iPad split-view column visibility.
    @Published var columnVisibility: NavigationSplitViewVisibility = .doubleColumn

    // MARK: - Cross-screen selection

    /// Canonical workbench selection shared by every idiom and entry point.
    @Published var workbenchSelection: WorkbenchSelection = .newTask(workspaceID: nil) {
        didSet {
            guard oldValue != workbenchSelection else { return }
            conversationRouteAvailability.selectionChanged(to: selectedConversationID)
            conversationAvailabilityTask?.cancel()
            conversationAvailabilityTask = nil
            isValidatingConversation = false
            // Switching the selected conversation in the sidebar must never
            // leave the right-hand inspector pinned to the previous task's
            // workspace (stale file tree / preview for a conversation the
            // user no longer sees). Repoint workspace-backed inspector panes
            // to the newly selected conversation, or close them when no
            // conversation is selected anymore.
            if let route = inspectorRoute {
                switch route.content {
                case .changes, .workspaceFiles, .browser, .progress, .childAgents, .permissions:
                    if let conversationID = selectedConversationID,
                       conversationID != route.conversationID {
                        inspectorRoute = InspectorRoute(content: route.content, conversationID: conversationID)
                    } else if selectedConversationID == nil {
                        inspectorRoute = nil
                    }
                case .terminal:
                    break
                }
            }
        }
    }
    /// The single compact-navigation projection of `workbenchSelection`.
    /// A user-driven NavigationStack pop writes this binding directly, so
    /// reconcile the canonical selection here as well as in router methods.
    @Published var workbenchPath: [UUID] = [] {
        didSet {
            if let id = workbenchPath.last {
                if workbenchSelection != .conversation(id) {
                    workbenchSelection = .conversation(id)
                }
            } else if case .conversation = workbenchSelection {
                workbenchSelection = .newTask(workspaceID: nil)
                selectedRunID = nil
                if case .workbench = sidebarSelection {
                    sidebarSelection = .workbench(.newTask(workspaceID: nil))
                }
            }
        }
    }
    /// iPhone More navigation path. It also gives Home quick actions a
    /// single cross-idiom way to open a concrete settings surface.
    @Published var morePath: [MoreDestination] = []
    /// Run currently inspected (thread detail / runs history), if any.
    @Published var selectedRunID: UUID?
    /// Host currently inspected (host detail / terminal / VNC), if any.
    @Published var selectedHostID: UUID?
    /// A single app-wide setup sheet shared by iPhone and iPad routes.
    @Published var presentedSetup: SetupPresentation?

    /// Compatibility projections for feature views while their callers move
    /// to `workbenchSelection`. Both aliases read and write the same state.
    var selectedConversationID: UUID? {
        get {
            guard case .conversation(let id) = workbenchSelection else { return nil }
            return id
        }
        set {
            if let newValue {
                workbenchSelection = .conversation(newValue)
                workbenchPath = [newValue]
            } else if case .conversation = workbenchSelection {
                workbenchSelection = .newTask(workspaceID: nil)
                workbenchPath = []
            }
        }
    }

    var homeDetailConversationID: UUID? {
        get { selectedConversationID }
        set { selectedConversationID = newValue }
    }

    var homePath: [UUID] {
        get { workbenchPath }
        set { setWorkbenchPath(newValue) }
    }

    var chatPath: [UUID] {
        get { workbenchPath }
        set { setWorkbenchPath(newValue) }
    }

    // MARK: - Inspector (iPad trailing pane / iPhone sheet)

    /// What the inspector column/sheet should display.
    enum InspectorContent: String, Identifiable, Hashable, Sendable {
        case changes
        case workspaceFiles
        case browser
        case terminal
        case progress
        case childAgents
        case permissions
        var id: String { rawValue }
    }

    struct InspectorRoute: Identifiable, Hashable, Sendable {
        var content: InspectorContent
        var conversationID: UUID
        var parentRunID: UUID? = nil
        var id: String {
            let base = "\(content.rawValue).\(conversationID.uuidString)"
            return parentRunID.map { base + "." + $0.uuidString } ?? base
        }
    }

    /// The inspector is a trailing pane inside the stable iPad detail column,
    /// or a sheet on iPhone. Its route is independent of sidebar visibility.
    @Published var inspectorRoute: InspectorRoute?
    @Published var presentedSettings = false

    /// Root-level design conversation page request (preview-first workbench
    /// for one bound task). Presented from the APP ROOT — not from a thread
    /// or message bubble — because a presenter inside a live thread re-
    /// renders on every run event, and iPad popovers anchored there dismiss
    /// spontaneously. The root does not churn, so the page stays up for the
    /// whole design session (fullscreen, rotation, decisions).
    @Published var presentedDesignPage: DesignPageRequest?

    /// Canvas destination navigation (creative routing): the canvas id
    /// opens through the SAME canvas surface as every other canvas.
    @Published var presentedCanvasID: UUID?
    @Published var presentsCanvas = false

    /// Convenience flag derived from inspectorContent (views bind to
    /// this; FileInspectorView reads the content).
    var inspectorVisible: Bool { inspectorRoute != nil }

    /// Browser/tool presentation must retain the user's sidebar choice.
    func showInspector(_ content: InspectorContent) {
        guard let conversationID = selectedConversationID else { return }
        inspectorRoute = InspectorRoute(content: content, conversationID: conversationID)
    }

    /// Close only the inspector; do not reopen a collapsed sidebar.
    func hideInspector() {
        inspectorRoute = nil
    }

    // MARK: - Background policy

    /// Runtime-selected background policy (see Platform/).
    let backgroundPolicy: any PlatformBackgroundPolicy

#if DEBUG
    /// M0 technical validation model, kept reachable under More →
    /// Diagnostics in DEBUG builds.
    let diagnostics = M0DiagnosticsModel()
#endif

    init() {
        if UIDevice.current.userInterfaceIdiom == .pad {
            backgroundPolicy = iPadBackgroundPolicy()
        } else {
            backgroundPolicy = iPhoneBackgroundPolicy()
        }
        BackgroundPolicyRegistry.shared.install(backgroundPolicy)
    }

    /// Called exactly once by the App lifecycle entry point. Keeping BGTask
    /// registration out of router construction avoids duplicate identifier
    /// registration when SwiftUI rebuilds scenes.
    func registerBackgroundTasksAtAppLaunch() {
        backgroundPolicy.registerTasks()
    }

    /// Feeds a SwiftUI scene-phase transition into the background policy
    /// and reconciles remote sessions (suspend on background, reconcile on
    /// active). The center owns the honest session lifecycle.
    func handleScenePhase(
        _ phase: ScenePhase,
        sceneID: String,
        environment: AppEnvironment
    ) {
        let reportedPhase = policyPhase(for: phase)
        let effectivePhaseChange = scenePhaseAggregation.report(
            reportedPhase,
            sceneID: sceneID
        )
        backgroundPolicy.handleScenePhase(reportedPhase, sceneID: sceneID)
        environment.backgroundRunCoordinator.handleScenePhase(phase, sceneID: sceneID)
        if let effectivePhaseChange {
            enqueueRemoteScenePhase(
                effectivePhaseChange,
                center: environment.remoteSessionCenter
            )
            if effectivePhaseChange == .active, environment.persistenceReady {
                Task { await environment.conversationCenter.refreshOnForeground() }
                // Guest Git writes cannot post a host notification. Refresh
                // the open source-control pane independently of cloud sync.
                Task { await environment.sourceControlCenter.refreshOnForeground() }
            }
        }
    }

    /// SwiftUI normally publishes `.background` before discarding a scene, but
    /// scene destruction is not required to preserve that callback ordering.
    /// Explicitly downgrade the coordinator's existing per-ID entry before
    /// removing our own record so no stale `.active` value survives the window.
    func removeScene(sceneID: String, environment: AppEnvironment) {
        guard let removal = scenePhaseAggregation.remove(sceneID: sceneID) else { return }
        backgroundPolicy.handleScenePhase(.background, sceneID: sceneID)
        environment.backgroundRunCoordinator.handleScenePhase(
            .background,
            sceneID: sceneID
        )
        if let effectivePhaseChange = removal.effectivePhaseChange {
            enqueueRemoteScenePhase(
                effectivePhaseChange,
                center: environment.remoteSessionCenter
            )
        }
    }

    private func enqueueRemoteScenePhase(
        _ phase: PolicyScenePhase,
        center: RemoteSessionCenter
    ) {
        let precedingTask = remoteScenePhaseTask
        remoteScenePhaseTask = Task { @MainActor in
            await precedingTask?.value
            guard !Task.isCancelled else { return }
            switch phase {
            case .background:
                await center.handleScenePhase(.background)
            case .active:
                await center.handleScenePhase(.active)
            case .inactive:
                await center.handleScenePhase(.inactive)
            }
        }
    }

    /// Reconciles remote session state after a cold launch: any session
    /// not explicitly disconnected is honestly unknown (never paused).
    func reconcileOnLaunch(environment: AppEnvironment) {
        reconcileInitialNavigation()
        Task { @MainActor in
            await environment.remoteSessionCenter.reconcileOnLaunch()
        }
    }

    /// The existing launch default only; remote-session maintenance stays in
    /// reconcileOnLaunch. Kept separate so routing contracts need no VM work.
    func reconcileInitialNavigation() {
        if !hasExplicitLaunchTarget {
            startNewTask()
            hideInspector()
        }
    }

    /// Navigates to a primary destination. On iPhone this switches tabs;
    /// on iPad it also moves the sidebar selection.
    func navigate(to destination: AppDestination) {
        selection = destination
        switch destination {
        case .home, .chat:
            sidebarSelection = .workbench(workbenchSelection)
        case .files, .browser, .hosts, .more:
            sidebarSelection = .primary(destination)
        }
    }

    /// Opens a concrete More destination on both idioms: a pushed screen
    /// on iPhone and the promoted sidebar section on iPad.
    func openMore(_ destination: MoreDestination) {
        // Menu/sidebar actions and validated entry/intake deliveries are
        // explicit navigation, just as openConversation is. A later launch
        // reconciliation must not replace their destination with New Task.
        hasExplicitLaunchTarget = true
        selection = .more
        sidebarSelection = .more(destination)
        morePath = [destination]
    }

    /// Delivers a ROUTED destination conversation in the foreground: any
    /// root-owned modal that would hide it (the canvas destination cover,
    /// the design page cover) is dismissed FIRST — after a real canvas→
    /// ordinary-task handoff the destination must actually be visible, not
    /// open underneath the still-presented canvas. Only foreground routes
    /// reach this method (the routing service gates delivery on the
    /// initiating run); late/background routes are suppressed, so nothing
    /// here can steal focus from another surface.
    func presentRoutedDestination(_ conversationID: UUID) {
        presentsCanvas = false
        presentedCanvasID = nil
        presentedDesignPage = nil
        openConversation(conversationID)
    }

    /// Presents a ROUTED canvas destination through the same canvas cover
    /// every canvas uses. The design page cover (also a root full-screen
    /// cover) is dismissed first so the two covers never stack.
    func presentRoutedCanvas(_ canvasID: UUID) {
        presentedDesignPage = nil
        presentedCanvasID = canvasID
        presentsCanvas = true
    }

    /// Opens one conversation through the idiom-appropriate presentation.
    /// Keeping this operation here prevents Home and Chat from drifting into
    /// separate navigation behavior.
    func openConversation(_ conversationID: UUID, runID: UUID? = nil) {
        hasExplicitLaunchTarget = true
        syncInspectorOnConversationSwitch(conversationID)
        workbenchSelection = .conversation(conversationID)
        workbenchPath = [conversationID]
        selectedRunID = runID
        navigate(to: .home)
    }

    /// Opens a freshly-started task while keeping Home as the visible entry
    /// point. Home and history still project the same canonical workbench
    /// selection, so switching tabs cannot resurrect an older thread.
    func openThreadFromHome(_ conversationID: UUID, runID: UUID? = nil) {
        syncInspectorOnConversationSwitch(conversationID)
        workbenchSelection = .conversation(conversationID)
        workbenchPath = [conversationID]
        selectedRunID = runID
        navigate(to: .home)
    }

    /// Switching conversations keeps the right-side workspace in sync: a
    /// workspace-bound pane (files / changes) retargets to the newly selected
    /// task so its own workspace mounts and restores its persisted state,
    /// instead of vanishing or, worse, showing the previous task's files.
    /// Conversation-agnostic tools (browser, terminal, progress) keep the
    /// previous hide-on-switch behaviour.
    private func syncInspectorOnConversationSwitch(_ conversationID: UUID) {
        guard let route = inspectorRoute, route.conversationID != conversationID else { return }
        switch route.content {
        case .workspaceFiles, .changes:
            inspectorRoute = InspectorRoute(content: route.content, conversationID: conversationID)
        case .browser, .terminal, .progress, .childAgents, .permissions:
            hideInspector()
        }
    }

    func showAssistant() {
        hideInspector()
        workbenchSelection = .assistant
        workbenchPath = []
        selectedRunID = nil
        sidebarSelection = .workbench(.assistant)
        selection = .home
    }

    func showOverview() {
        workbenchSelection = .overview
        workbenchPath = []
        selectedRunID = nil
        sidebarSelection = .workbench(.overview)
        selection = .home
    }

    func startNewTask(workspaceID: UUID? = nil) {
        hideInspector()
        workbenchSelection = .newTask(workspaceID: workspaceID)
        workbenchPath = []
        selectedRunID = nil
        sidebarSelection = .workbench(workbenchSelection)
        selection = .home
    }

    func selectWorkspace(_ workspaceID: UUID) {
        hideInspector()
        workbenchSelection = .workspace(workspaceID)
        workbenchPath = []
        selectedRunID = nil
        sidebarSelection = .workbench(workbenchSelection)
        selection = .home
    }

    /// A filtered sidebar list cannot prove deletion. Keep the current surface
    /// while an exact store lookup checks a missing ID; only confirmed absence
    /// repairs selection. A failed lookup is not a navigation instruction.
    func reconcileConversations(_ listedIDs: Set<UUID>,
        verifyExists: @escaping @MainActor (UUID) async throws -> Bool) {
        conversationRouteAvailability.selectionChanged(to: selectedConversationID)
        let request = conversationRouteAvailability.beginCheck(listedIDs: listedIDs)
        conversationAvailabilityTask?.cancel()
        conversationAvailabilityTask = nil
        guard let request else { isValidatingConversation = false; return }
        isValidatingConversation = true
        conversationAvailabilityTask = Task { @MainActor [weak self] in
            let evidence: ConversationRouteAvailability.Evidence
            do { evidence = try await verifyExists(request.conversationID) ? .present : .missing }
            catch {
                if !Task.isCancelled { FloeLogger(category: .app).warning("conversationExistenceCheckUnavailable") }
                evidence = .unavailable
            }
            guard !Task.isCancelled, let self else { return }
            let decision = self.conversationRouteAvailability.resolve(request, evidence: evidence)
            guard decision != .ignoreObsolete else { return }
            self.conversationAvailabilityTask = nil
            self.isValidatingConversation = false
            if case .removeSelected(let id) = decision, self.selectedConversationID == id {
                self.startNewTask()
            }
        }
    }

    private func setWorkbenchPath(_ path: [UUID]) {
        workbenchPath = path
        if let id = path.last {
            workbenchSelection = .conversation(id)
        } else if case .conversation = workbenchSelection {
            workbenchSelection = .newTask(workspaceID: nil)
            selectedRunID = nil
        }
    }

    private func policyPhase(for phase: ScenePhase) -> PolicyScenePhase {
        switch phase {
        case .active: .active
        case .inactive: .inactive
        case .background: .background
        @unknown default: .inactive
        }
    }
}
#endif
