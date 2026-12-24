// FloeApp — SwiftUI app entry point (iOS/iPadOS only).
//
// SPDX-License-Identifier: MPL-2.0
//
// iPhone shows exactly five locked tabs (Workbench, Files, Browser, Hosts, More) in
// a TabView; iPad shows a three-column NavigationSplitView with a functional
// sidebar, a content column, and a detail column. Both idioms are driven by
// one AppRouter so navigation state and scene-phase background-policy
// wiring are shared.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import AVFoundation
import Combine
import FloeCore
import FloeModels
import FloePersistence
import FloeLocalModelCatalog
import FloeCAD
import FloeCanvasUI
import FloeDiagramUI
import FloeBiologyUI
import FloeChemistryUI
import FloeElectronicsUI
import FloeManufacturingUI
import FloeGameDeveloperUI
import FloeGameWebKit
import FloeExecution
import FloeToolboxWorkbenches
#if canImport(AppIntents)
import AppIntents
#endif

final class FloeApplicationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        if let levelMask = ToolboxLevelPhonePresentation.orientationMask(for: window) { return levelMask }
        let idiom = window?.traitCollection.userInterfaceIdiom ?? UIDevice.current.userInterfaceIdiom
        return idiom == .pad ? .all : .allButUpsideDown
    }

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        MacMetalCacheLocation.prepare()
        RuntimeDiagnostics.shared.start()
        Task {
            await WhisperModelStore.shared.restoreInstallation()
            await LocalSpeechModelStore.shared.restoreInstallation()
        }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in await FloeAgentApp.liveEnvironment.apnsCenter.didRegister(token: deviceToken) }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Task { @MainActor in FloeAgentApp.liveEnvironment.apnsCenter.didFailRegistration(error) }
    }

    func application(_ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any],
                     fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void) {
        if APNsNotificationIntake.background(userInfo: userInfo,
            center: { FloeAgentApp.liveEnvironment.apnsCenter }, completion: completionHandler) { return }
        completionHandler(.noData)
    }

    func applicationWillTerminate(_ application: UIApplication) {
        RuntimeDiagnostics.shared.normalTermination()
        // UIKit cannot await this callback. This last best-effort barrier is
        // capped at 100ms; ordinary/scene logging never uses a blocking flush.
        _ = FloeLogger.buffer.flushBeforeTermination()
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        // All callbacks join the one process-owned graph. Registering the
        // bootstrap atomically with each completion accounts for cold launch
        // before UIKit can release this background execution opportunity.
        let bootstrap: @Sendable () async -> Void = {
            // TTS shares the speech downloader but keeps its own persisted
            // request/retirement policy and installation owner.
            await LocalSpeechModelStore.shared.restoreInstallation()
            await FloeAgentApp.liveEnvironment.backgroundRunCoordinator.runDownloadWakeBootstrap()
        }
        if identifier == WhisperDownloadCoordinator.identifier {
            WhisperDownloadCoordinator.shared.registerBackgroundCompletion(completionHandler, bootstrap: bootstrap)
        } else if identifier == MediaArtifactDownloadCoordinator.sessionIdentifier {
            MediaArtifactBackgroundEvents.shared.register(completionHandler, bootstrap: bootstrap)
        } else if identifier == JobDownloadCoordinator.sessionIdentifier {
            JobDownloadBackgroundEvents.shared.register(completionHandler, bootstrap: bootstrap)
        } else {
            LocalModelBackgroundEvents.shared.register(
                identifier: identifier,
                completion: completionHandler,
                bootstrap: bootstrap
            )
        }
    }
}

@main
struct FloeAgentApp: App {
    // App reconstruction must not open another database/service graph while
    // SwiftUI retains the original StateObject and system action dependency.
    @MainActor static let liveEnvironment = AppEnvironment.live()
    @UIApplicationDelegateAdaptor(FloeApplicationDelegate.self) private var applicationDelegate
    @Environment(\.scenePhase) private var applicationPhase
    @StateObject private var environment: AppEnvironment
    @StateObject private var router: AppRouter
    @AppStorage(FloeUserAgreement.storageKey) private var acceptedAgreement = ""

    private var showsMainWindow: Bool {
        FloeUserAgreement.bypassForTesting || FloeUserAgreement.hasAccepted(
            acceptedAgreement)
    }

    private var mainWindowForeground: Bool? {
        guard showsMainWindow, environment.persistenceReady else { return false }
        switch applicationPhase {
        case .active: return true
        case .background: return false
        case .inactive: return nil
        @unknown default: return nil
        }
    }

    init() {
        MacMetalCacheLocation.prepare()
        // Apply the saved in-app language before any catalog lookup.
        FloeL10n.bootstrap()
        // Route Floe-owned CAD workbench chrome to the same catalog. A missing
        // key falls back to the panel's English text.
        let catalog: @Sendable (String) -> String? = { key in
            let value = FloeL10n.localized(key: key)
            return value == key ? nil : value
        }
        let bilingual: @Sendable (String, String) -> String = FloeL10n.bilingual
        FloeCADStrings.localizer = catalog
        CanvasStrings.localizer = catalog
        FloeDiagramUIStrings.localizer = bilingual
        FloeBiologyUIStrings.localizer = bilingual
        ChemistryUIStrings.localizer = bilingual
        FloeElectronicsUIStrings.localizer = bilingual
        FloeManufacturingUIStrings.localizer = bilingual
        GameDeveloperStrings.localizer = bilingual
        GameSaveManagerLocale.localizer = bilingual
        // Most UI runs disable animations to avoid continuous spinners
        // delaying XCUITest's idle checks. Gesture/rendering qualification
        // must explicitly preserve the normal UIKit animation behavior.
        let uiTestArguments = ProcessInfo.processInfo.arguments
        if uiTestArguments.contains("-ui-testing"),
           !uiTestArguments.contains("--ui-test-preserve-animations") {
            UIView.setAnimationsEnabled(false)
        }
        let environment = Self.liveEnvironment
        #if canImport(AppIntents)
        // System actions join the same app-owned service graph, including
        // headless invocations. They never create a second environment.
        AppDependencyManager.shared.add(dependency: environment)
        FloeShortcutsRuntime.shared.install(environment: environment)
        #endif
        #if DEBUG
        AppEnvironment.qualificationLaunchEnvironment = environment
        if ComposerDraftStore.isHomeComposerUITestEnabled {
            ComposerDraftStore.shared.clear(conversationID: ComposerDraftStore.homeDraftID)
        }
        #endif
        let router = AppRouter()
        _environment = StateObject(wrappedValue: environment)
        _router = StateObject(wrappedValue: router)
        // A notification tap can be delivered while UIKit connects the first
        // scene, before RootView's bootstrap task runs. Install the existing
        // notification delegate now; its readiness gate defers navigation
        // until persistence and the foreground route subscribers are ready.
        // Leaving this coordinator lazy drops cold-launch response actions.
        _ = environment.backgroundRunCoordinator
        router.registerBackgroundTasksAtAppLaunch()
        // Creative routing / canvas handoff navigation seam: foreground-only
        // delivery through the real router (late or replayed routes never
        // steal focus — the router service gates on the active run).
        CreativeDestinationRouter.navigator = { conversationID in
            router.presentRoutedDestination(conversationID)
        }
        // Foreground truth for routing: the initiating run must be the
        // SELECTED conversation's active run, OR the user must be looking at
        // the very canvas that owns the run (root canvas cover). Background
        // runs and switched conversations answer false — navigation is
        // honestly suppressed (no focus stealing from late/background runs).
        let centerRef = environment.conversationCenter
        let contextStore = CanvasRunContextStore(database: environment.database)
        CreativeDestinationRouter.foregroundRunProbe = { runID in
            guard let record = centerRef.activeRuns.values.first(where: { $0.id == runID })
            else { return false }
            if router.workbenchSelection == .conversation(record.conversationID) {
                return true
            }
            // Canvas-cover foreground: the run's durable canvas binding is
            // the canvas currently presented through the root cover.
            guard router.presentsCanvas,
                  let context = try? await contextStore.context(runID: runID)
            else { return false }
            return context.canvasID == router.presentedCanvasID
        }
        CreativeDestinationRouter.canvasNavigator = { canvasID in
            router.presentRoutedCanvas(canvasID)
        }
    }

    var body: some Scene {
        // SwiftUI may reevaluate its escaping scene builder on AsyncRenderer.
        // Construct this main-actor service tree synchronously; keep the
        // nonescaping content initializer until the SDK preserves its executor.
        WindowGroup(content: {
            FloeUserAgreementGate { entryBeforeAgreement in
                mainWindow(entryBeforeAgreement: entryBeforeAgreement)
            }
        })
        .commands {
            if showsMainWindow { FloeAgentCommands(router: router) }
        }
        // The App phase covers all windows, including the first-launch agreement.
        .onChange(of: applicationPhase, initial: true) { _, phase in
            UIApplication.shared.isIdleTimerDisabled = phase == .active || phase == .inactive
        }
        .onChange(of: mainWindowForeground, initial: true) { _, foreground in
            if let foreground {
                environment.deviceHistorySync?.setForeground(foreground)
                if foreground { environment.scheduleLinuxPrestartOnLaunch() }
            }
        }
    }

    private func mainWindow(entryBeforeAgreement: Binding<URL?>) -> some View {
        Group {
            #if DEBUG
            if VoiceComposerUITestMode.isEnabled {
                VoiceComposerUITestHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-ui-testing"),
                      ProcessInfo.processInfo.arguments.contains("--ui-test-compact-skillhub") {
                NavigationStack { SkillsView(center: environment.skillsCenter) }
                    .frame(maxWidth: 390)
                    .environment(\.horizontalSizeClass, .compact)
            } else if ProcessInfo.processInfo.arguments.contains("--ui-test-long-reasoning"),
               ProcessInfo.processInfo.arguments.contains("-ui-testing") {
                LongReasoningTestHarness()
            } else if ProcessInfo.processInfo.arguments.contains("--ui-test-workbench-fixture"),
                      ProcessInfo.processInfo.arguments.contains("-ui-testing") {
                // Synthetic media workbench fixture for primary CUA
                // acceptance on iPad and iPhone.
                WorkbenchUITestHarness()
            } else if ProcessInfo.processInfo.arguments.contains("--ui-test-cad-fixture"),
                      ProcessInfo.processInfo.arguments.contains("-ui-testing") {
                // Deterministic native CAD fixture: the REAL workbench on a
                // 100×60×10 plate with a Ø10 through-hole. No workspace,
                // grant or credential setup required.
                CADWorkbenchFixtureHarness()
            } else if ProcessInfo.processInfo.arguments.contains("--ui-test-canvas-cad-fixture"),
                      ProcessInfo.processInfo.arguments.contains("-ui-testing") {
                // Deterministic canvas fixture: an ordinary canvas with
                // one canvas-owned native CAD node, for the node preview +
                // explicit "Open CAD workbench" entry acceptance.
                CanvasCADEntryFixtureHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-ui-testing"),
                      ProcessInfo.processInfo.arguments.contains(
                        EngineeringPreviewEntryFixture.launchArgument) {
                // Six real engineering-preview entry surfaces over ONE
                // owned CAD GLB. The route is chosen by launch argument;
                // no product navigation is replaced.
                EngineeringPreviewEntryFixtureHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-ui-testing"),
                      ProcessInfo.processInfo.arguments.contains(IDERunWebPreviewFixture.launchArgument),
                      let previewURL = IDERunWebPreviewFixture.previewURL {
                // Native acceptance for the IDE web-service terminal only:
                // the REAL terminal/browser views over an in-memory fake
                // job and a page served by the UI test process. No durable
                // job, workspace/DB write, provider or microphone is used.
                IDERunWebPreviewFixtureHarness(
                    center: environment.workspaceCenter, previewURL: previewURL)
            } else {
                RootView(entryBeforeAgreement: entryBeforeAgreement)
            }
            #else
            RootView(entryBeforeAgreement: entryBeforeAgreement)
            #endif
        }
            .background(LinuxStartupSceneMonitor().allowsHitTesting(false))
            .environmentObject(environment)
            .environment(\.gameIDERunExtensionProvider,
                         GameIDERunExtensionProvider(environment: environment))
            .environmentObject(router)
            .environmentObject(environment.voiceInput)
            .environmentObject(environment.speechService)
            .environmentObject(environment.ttsSettingsService)
            .environmentObject(environment.designEntryState)
            .apnsReleasePresentation(center: environment.apnsCenter)
            .environmentObject(environment.skillAuthoring)
            .modifier(SkillAuthoringPresentationHost(coordinator: environment.skillAuthoring, router: router))
            .task {
                #if DEBUG
                // Hosted actual-entry acceptance parks the entire scene
                // startup here, before bootstrap or any scene follow-up.
                // The test releases it after driving the real App Intents.
                await FloeEntryQualification.awaitSceneBootstrapBarrierIfRequested()
                #endif
                await environment.bootstrap()
                await environment.apnsCenter.reconcile()
                #if DEBUG
                FloeEntryQualification.noteSceneBootstrapReturned()
                // Temporary-chat GUI acceptance: optionally preset a
                // separate session with synthetic in-RAM messages and
                // navigate to it (DEBUG/simulator/launch-arg gated).
                await TemporaryChatUITestFixture.presetSessionIfRequested(
                    router: router,
                    center: environment.conversationCenter
                )
                // Multi-image gallery acceptance: seed the real chat with
                // TWO locally rendered, digest-verified GeneratedImages
                // artifacts and open it. No provider request or paid
                // generation is involved; normal launches skip this.
                await MultiImageArtifactUITestFixture.prepareIfRequested(
                    environment: environment,
                    router: router
                )
                #if DEBUG && targetEnvironment(simulator)
                await SVGChatUITestFixture.prepareIfRequested(environment: environment, router: router)
                await NativeAnswerUITestFixture.prepareIfRequested(environment: environment, router: router)
                #endif
                #endif
            }
    }
}

/// Hardware-keyboard command surface shared by iPad and Mac Catalyst-style
/// keyboard navigation. Canvas editing shortcuts intentionally use Option for
/// node-level operations so normal text editing keeps Command-C/V/Z semantics.
private struct FloeAgentCommands: Commands {
    let router: AppRouter
    @FocusedValue(\.canvasKeyboardActions) private var canvas

    var body: some Commands {
        CommandGroup(after: .newItem) {
            Button("workbench.new_task") { router.startNewTask() }
                .keyboardShortcut("n", modifiers: .command)
        }

        CommandGroup(replacing: .appSettings) {
            Button("app.floe_agent_app.settings") { router.presentedSettings = true }
                .keyboardShortcut(",", modifiers: .command)
        }

        CommandMenu(FloeL10n.l("app.floe_agent_app.navigation")) {
            Button("tab.workbench") { router.navigate(to: .home) }
                .keyboardShortcut("1", modifiers: [.command, .shift])
            Button("notes.notes_root_view.notes") { router.openMore(.notes) }
            Button("app.floe_agent_app.creative") { router.openMore(.creative) }
                .keyboardShortcut("c", modifiers: [.command, .shift])
            Button("app.floe_agent_app.task_center") { router.openMore(.runs) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("app.floe_agent_app.files") { router.navigate(to: .files) }
                .keyboardShortcut("o", modifiers: [.command, .shift])
        }

        CommandMenu(FloeL10n.l("settings.settings_root_view.canvas")) {
            Button("app.floe_agent_app.undo_canvas") { canvas?.undo() }
                .keyboardShortcut("z", modifiers: [.command, .option])
                .disabled(canvas?.canUndo != true)
            Button("app.floe_agent_app.redo_canvas") { canvas?.redo() }
                .keyboardShortcut("z", modifiers: [.command, .option, .shift])
                .disabled(canvas?.canRedo != true)
            Divider()
            Button("app.floe_agent_app.select_and_move") { canvas?.chooseTool(0) }
                .keyboardShortcut("1", modifiers: .option)
            Button("Apple Pencil") { canvas?.chooseTool(1) }
                .keyboardShortcut("2", modifiers: .option)
            Button("workspace.workspace_canvas_view.eraser") { canvas?.chooseTool(2) }
                .keyboardShortcut("3", modifiers: .option)
            Button("workspace.workspace_canvas_view.connector") { canvas?.chooseTool(3) }
                .keyboardShortcut("4", modifiers: .option)
            Button("canvas.node.card") { canvas?.createCard() }
                .keyboardShortcut("5", modifiers: .option)
            Button("canvas.node.text") { canvas?.createText() }
                .keyboardShortcut("6", modifiers: .option)
            Button("canvas.node.shape") { canvas?.createShape() }
                .keyboardShortcut("7", modifiers: .option)
            Divider()
            Button("app.floe_agent_app.duplicate_selected_nodes") { canvas?.copy() }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(canvas?.hasNodeSelection != true)
            Button("app.floe_agent_app.paste_canvas_nodes") { canvas?.paste() }
                .keyboardShortcut("v", modifiers: [.command, .option])
                .disabled(canvas == nil)
            Button("app.floe_agent_app.duplicate") { canvas?.duplicate() }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(canvas?.hasNodeSelection != true)
            Button("app.floe_agent_app.select_all_canvas_content") { canvas?.selectAll() }
                .keyboardShortcut("a", modifiers: [.command, .option])
                .disabled(canvas == nil)
            Button("app.floe_agent_app.delete_selected_canvas_content") { canvas?.delete() }
                .keyboardShortcut(.delete, modifiers: .option)
                .disabled(canvas?.hasNodeSelection != true && canvas?.hasInkSelection != true)
            Button("app.floe_agent_app.group") { canvas?.group() }
                .keyboardShortcut("g", modifiers: [.command, .option])
                .disabled(canvas?.canGroup != true)
            Button("app.floe_agent_app.ungroup") { canvas?.ungroup() }
                .keyboardShortcut("g", modifiers: [.command, .option, .shift])
                .disabled(canvas?.canUngroup != true)
            Button("app.floe_agent_app.understand_and_organize_handwriting") { canvas?.interpretInk() }
                .keyboardShortcut(.return, modifiers: [.command, .option])
                .disabled(canvas?.hasInkSelection != true)
            Divider()
            Button("app.floe_agent_app.nudge_left") { canvas?.nudge(-4, 0) }
                .keyboardShortcut(.leftArrow, modifiers: .option)
                .disabled(canvas?.hasNodeSelection != true)
            Button("app.floe_agent_app.nudge_right") { canvas?.nudge(4, 0) }
                .keyboardShortcut(.rightArrow, modifiers: .option)
                .disabled(canvas?.hasNodeSelection != true)
            Button("app.floe_agent_app.nudge_up") { canvas?.nudge(0, -4) }
                .keyboardShortcut(.upArrow, modifiers: .option)
                .disabled(canvas?.hasNodeSelection != true)
            Button("app.floe_agent_app.nudge_down") { canvas?.nudge(0, 4) }
                .keyboardShortcut(.downArrow, modifiers: .option)
                .disabled(canvas?.hasNodeSelection != true)
            Divider()
            Button("app.floe_agent_app.zoom_in") { canvas?.zoomIn() }
                .keyboardShortcut("+", modifiers: .command)
                .disabled(canvas == nil)
            Button("app.floe_agent_app.zoom_out") { canvas?.zoomOut() }
                .keyboardShortcut("-", modifiers: .command)
                .disabled(canvas == nil)
            Button("app.floe_agent_app.fit_canvas") { canvas?.resetView() }
                .keyboardShortcut("0", modifiers: .command)
                .disabled(canvas == nil)
        }
    }
}

/// Idiom-adaptive root: a task-first sidebar workbench on both iPhone and
/// iPad. Scene-phase transitions are forwarded to
/// the router, which owns the background policy.
struct RootView: View {
    @Binding var entryBeforeAgreement: URL?
    @EnvironmentObject private var router: AppRouter
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("floe.settings.appearance") private var appearanceValue = "system"
    /// SceneStorage belongs to one WindowGroup content instance even though
    /// navigation and the environment remain app-wide shared objects.
    @SceneStorage("floe.windowSceneIdentity") private var sceneID = UUID().uuidString
    @State private var helpSettingsTarget: HelpSettingsTarget?
    @State private var latexOpenRequest:LaTeXOpenRequest?
    @State private var expandedWorkspaceIDs: Set<UUID> = []
    /// Sidebar conversation selection: the row long press opens the native
    /// context menu (Pin/Unpin, Rename, Move, Multi-select, Archive, Delete)
    /// and ONLY Multi-select reveals the inline circles in this list. While
    /// the mode is open this column's own navigation bar carries the platform
    /// editing controls (Done · count · Select All · actions menu); bulk
    /// archive/delete run through the existing task bulk engine, and
    /// navigation / temporary-session ownership is untouched.
    @StateObject private var inlineSelection = InlineConversationSelectionModel()
    @State private var renamingConversation: ConversationRecord?
    @AppStorage("floe.proactiveAssistant.enabled") private var assistantEnabled = false
    @AppStorage("floe.proactiveAssistant.openPending") private var assistantTap = false
    @State private var showsConversationSearch = false
    @State private var deletingConversation: ConversationRecord?
    @State private var deletingWorkspace: WorkspaceRecord?
    @State private var presentedCanvasWorkspace: WorkspaceRecord?
    @State private var canvasPresenceRevision = 0
    @State private var preferredCompactColumn: NavigationSplitViewColumn = .detail
    @State private var isPhoneSidebarOpen = false
    /// Foreground notification banner (terminal/approval events that would
    /// otherwise duplicate a system alert).
    @ObservedObject private var taskBannerCenter = TaskBannerCenter.shared
    /// Persisted list typography and iPad sidebar width (Build265).
    @ObservedObject private var layoutPreferences = LayoutPreferences.shared
    /// Scene-bound foldable display capability. Proven hinge hardware keeps
    /// the stable NavigationSplitView shell across open/close (system
    /// collapse handles compact), so fold/unfold never remounts the editor
    /// session identities below. Never persisted across hardware.
    @StateObject private var foldableSupport = FoldableDisplayState()
    @State private var iPadWindowWidth: CGFloat = 0
    @State private var inspectorPreviewSpace: InspectorPreviewSpace = .none
    /// Linux session/service deep link destination, optionally focused on the
    /// environment the notification came from.
    private struct ExecutionEnvironmentRequest: Identifiable {
        let id = UUID()
        var linuxEnvironmentID: String? = nil
        var connectMac = false
    }
    @State private var presentedExecutionEnvironment: ExecutionEnvironmentRequest?
    @State private var launchPresentationReady = false
    private struct QueuedEntry: Identifiable {
        let id = UUID()
        let route: FloeAppEntryRoute
    }
    @State private var pendingEntry: QueuedEntry?
    @State private var entryNavigationReady = false
    @State private var entryNotice: String?
    @State private var continuousVoiceActive = false
    /// Compact 导入手记 / 导入任务 / 导入画布 chooser for ambiguous inbound
    /// entries. Presentation never navigates; only an explicit action may.
    @State private var presentedDestination: ImportDestinationRequest?
    @State private var lastPresentedDestination: ImportDestinationRequest?
    @State private var destinationNoticeTask: Task<Void, Never>?

    private enum InspectorPreviewSpace: Equatable, Sendable {
        case none, controls, image

        init(height: CGFloat) {
            if height >= 550 { self = .image }
            else if height >= 330 { self = .controls }
            else { self = .none }
        }
    }

    /// UITest runs pin a deterministic layout: `-ui-testing` forces the
    /// compact (iPhone-style) tab layout; `-ui-testing-ipad` additionally
    /// forces the regular split layout for the iPad suite, regardless of
    /// the size class the test host reports.
    private var forceCompactForUITest: Bool {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-ui-testing") else { return false }
        return !arguments.contains("-ui-testing-ipad")
    }

    #if DEBUG
    private static let holidayUITestDate: Date? = {
        let process = ProcessInfo.processInfo
        guard process.arguments.contains("-ui-testing"),
              let raw = process.environment["FLOE_UI_TEST_HOLIDAY_DAY"],
              raw.utf8.count == 8, let day = Int(raw), (10000101...99991231).contains(day) else { return nil }
        return Calendar(identifier: .gregorian).date(from: DateComponents(
            year: day / 10000, month: day / 100 % 100, day: day % 100, hour: 12
        ))
    }()
    #endif

    private var forceRegularForUITest: Bool {
        ProcessInfo.processInfo.arguments.contains("-ui-testing-ipad")
    }

    /// One tappable in-app banner for foreground terminal/approval events.
    /// The tap performs the exact same deep link a system notification would,
    /// so routing behavior does not depend on how the event was presented.
    @ViewBuilder
    private var foregroundBanner: some View {
        if let banner = taskBannerCenter.banner {
            Button {
                BackgroundRunCoordinator.route(deepLink: banner.deepLink)
                taskBannerCenter.dismiss()
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text(banner.title).font(.subheadline.weight(.semibold))
                    Text(banner.body)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                        .lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.secondary.opacity(0.25))
                )
            }
            .buttonStyle(.plain)
            .padding(.horizontal)
            .padding(.top, 8)
            .accessibilityIdentifier("task.banner")
        }
    }

    // Opaque compiler boundaries keep the existing root shell, modifier
    // order and state ownership intact as scene integrations grow.
    private var entryConfiguredRoot: some View {
        Group {
            if FoldableMountGate.showsBootChrome(
                persistenceReady: environment.persistenceReady,
                mountResolved: foldableSupport.snapshot.isMountResolved) {
                // Existing boot chrome (no new spinner). The foldable mount
                // decision is bounded: the attach-time initial hinge update
                // answers immediately on 27.1 hardware and a deadline
                // guarantees ordinary mounting everywhere else, so this gate
                // cannot stall — it only ensures the ONE shell/container
                // choice freezes before any editor mounts or route delivers.
                persistenceState
            } else if FoldableLayoutEngine.selectRootShell(
                snapshot: foldableSupport.snapshot,
                isPadIdiom: UIDevice.current.userInterfaceIdiom == .pad,
                mountResolved: foldableSupport.snapshot.isMountResolved,
                forceRegularForUITest: forceRegularForUITest,
                forceCompactForUITest: forceCompactForUITest) == .splitView {
                // Outermost shell is chosen from the FROZEN decision + idiom
                // only — never live width/size-class — so rotation, stage
                // resizing and late foldable evidence cannot replace the
                // mounted tree. Size-adaptive layout stays inside each shell.
                iPadRoot
            } else {
                iPhoneRoot
                    #if DEBUG
                    // Exercise the compact drawer, not the unfolded phone sidebar, on the pinned iPad.
                    .frame(width: forceCompactForUITest && ProcessInfo.processInfo.arguments.contains("--ui-test-phone-width") ? 390 : nil)
                    #endif
            }
        }
        .browserPreviewPresenter(center: environment.browserCenter,
                                 owner: ordinaryBrowserPreviewVisible ? router.selectedConversationID : nil)
        // Foldable detection is scene/window-bound. The probe observes the
        // real iOS 27.1 hinge context (initial state arrives on attach) and
        // system division regions; the outermost shell then follows the
        // frozen mount choice (idiom selects only the ordinary navigation
        // shell — size adaptation lives inside the shells). The snapshot is
        // a plain environment value so isolated hosts and pre-27.1 systems
        // need no provider.
        .modifier(StorageAvailabilityNotice())
        .modifier(FoldableCapabilityProbeModifier(state: foldableSupport))
        .modifier(MacBridgeRecommendationModifier(
            presentationReady: launchPresentationReady && entryNavigationReady
                && environment.persistenceReady && !destinationPresentationBlocked
                && presentedDestination == nil && !showsConversationSearch
                && environment.heavyRuntimeConflictCenter.pending == nil,
            onConnect: {
                presentedExecutionEnvironment = ExecutionEnvironmentRequest(connectMac: true)
            }
        ))
        .background(alignment: .bottomTrailing) {
            BackgroundPiPSceneSource(videoService: environment.backgroundVideoService)
        }
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                DocumentIntakeBanner(center: environment.documentIntakeCenter, sceneID: sceneID)
                if let entryNotice {
                    HStack {
                        Text(entryNotice).font(.subheadline)
                        Spacer(minLength: 8)
                        Button("action.done") { self.entryNotice = nil }
                            .frame(minHeight: 44)
                    }
                    .padding(.horizontal, 12)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal)
                }
                foregroundBanner
            }
        }
        .onOpenURL { handleEntryURL($0) }
        .onAppear {
            if let url = entryBeforeAgreement {
                entryBeforeAgreement = nil
                handleEntryURL(url)
            }
        }
        .fullScreenCover(item:$latexOpenRequest) {request in LaTeXOriginalEditor(projectID:request.id)}
        .task(id: "\(entryNavigationReady)-\(pendingEntry?.id.uuidString ?? "none")") {
            await deliverPendingEntry()
        }
        .onReceive(environment.importDestinationCenter.$destinationRequest) { request in
            if request != nil { takeDestinationRequestIfNeeded() }
        }
        .onChange(of: continuousVoiceActive) { _, active in
            // A live continuous-voice session keeps its own modal surface;
            // the chooser waits instead of interrupting it, then resumes.
            if !active { takeDestinationRequestIfNeeded() }
        }
        .onChange(of: destinationPresentationBlocked) { _, blocked in
            if !blocked { takeDestinationRequestIfNeeded() }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { takeDestinationRequestIfNeeded() }
        }
        .onReceive(router.objectWillChange.receive(on: DispatchQueue.main)) { _ in
            // Settings / setup / design page / canvas and other router
            // presentations flip through here; after a dismissal hop the
            // chooser retries itself if a request is still waiting. The
            // peek/confirm design means a blocked attempt consumes nothing.
            takeDestinationRequestIfNeeded()
        }
        .sheet(item: $presentedDestination, onDismiss: destinationChooserDismissed) { request in
            makeImportDestinationSheet(for: request)
                .presentationDetents([.medium, .large])
        }
    }

    private var sceneObservedRoot: some View {
        entryConfiguredRoot
        .onReceive(environment.documentIntakeCenter.$presentation) { _ in
            presentPendingDocument()
        }
        .onChange(of: entryNavigationReady) { _, ready in
            if ready { presentPendingDocument() }
        }
        .onAppear {
            configureDocumentRouting()
            foldableSupport.startMountResolutionDeadline()
            DocumentIntakeRoutingRegistry.shared.setActive(scenePhase == .active, sceneID: sceneID)
            GitHubActionsJobCenter.shared.scenePhaseChanged(active: scenePhase == .active, sceneID: sceneID)
        }
        .onChange(of: scenePhase, initial: true) { _, newPhase in
            DocumentIntakeRoutingRegistry.shared.setActive(newPhase == .active, sceneID: sceneID)
            router.handleScenePhase(
                newPhase,
                sceneID: sceneID,
                environment: environment
            )
            // IDE GitHub Actions runs live on GitHub, not in this process.
            // Launch/foreground re-reads every durable record and resumes
            // bounded polling; background stops the local poll only, never the
            // remote run.
            GitHubActionsJobCenter.shared.scenePhaseChanged(active: newPhase == .active, sceneID: sceneID)
            if newPhase == .active, environment.persistenceReady {
                // The optional local preload is root-owned: a genuine
                // foreground return (or the launch readiness transition) may
                // re-arm one warm attempt after memory pressure. Duplicate
                // active notifications and settings entry never do.
                Task { await environment.voiceRecognitionPreload.activate(
                    foreground: true, persistenceReady: true) }
            }
            if newPhase == .active || newPhase == .background {
                // App state avoids retiring a shared model when another window
                // still owns the foreground. Active playback retires on completion.
                let foreground = UIApplication.shared.applicationState != .background
                Task { await environment.speechService.setLocalSpeechForeground(foreground) }
                #if canImport(UIKit) && canImport(WhisperKit)
                // The warm enhanced recognition model follows the same
                // residency policy: idle foreground keeps it, background
                // releases it, and a session that still owns it retires when
                // it ends — never underneath live decoding.
                Task { await SpeechRecognitionRuntime.live.setForeground(foreground) }
                #endif
            }
            if newPhase != .active {
                environment.voiceInput.handleScenePhase(newPhase)
                if newPhase == .background {
                    Task { await environment.voiceRecognitionPreload.setForeground(false) }
                }
                // Let the owned writer finish without holding the scene's UI
                // callback. Unique names keep concurrent iPad scene leases
                // separate; policy expiry and later release are idempotent.
                let logPolicy = router.backgroundPolicy
                let logLease = logPolicy.beginShortCompletion(
                    name: "Flush diagnostics \(UUID().uuidString)"
                )
                FloeLogger.buffer.flush { _ in
                    Task { @MainActor in
                        // Lease callbacks weakly reference their policy. Keep
                        // this scene's owner alive even if its window closes.
                        withExtendedLifetime(logPolicy) { logLease.release() }
                    }
                }
            }
        }
        .onDisappear {
            DocumentIntakeRoutingRegistry.shared.setActive(false, sceneID: sceneID)
            // A full-screen editor can cover this view while its scene is
            // still active. View disappearance alone must not pause cloud jobs.
            if scenePhase != .active {
                GitHubActionsJobCenter.shared.sceneDidDisappear(sceneID: sceneID)
            }
            router.removeScene(sceneID: sceneID, environment: environment)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) {
            environment.voiceInput.handleAudioInterruption($0)
        }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.routeChangeNotification)) {
            environment.voiceInput.handleAudioRouteChange($0)
        }
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification)
            .receive(on: DispatchQueue.main)) { _ in
            // Observe primary changes from every settings entry point. The
            // coordinator neither re-arms nor retries for unrelated edits.
            Task { await environment.voiceRecognitionPreload.syncPrimaryRoute() }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: NSUbiquitousKeyValueStore.didChangeExternallyNotification
        )) { _ in
            Self.importCanvasSyncPreferenceFromCloud()
        }
        .task(id: environment.persistenceReady) {
            entryNavigationReady = false
            launchPresentationReady = false
            guard environment.persistenceReady else { return }
            if scenePhase == .active {
                await environment.voiceRecognitionPreload.activate(
                    foreground: true, persistenceReady: true)
            }
            Self.importCanvasSyncPreferenceFromCloud()
            NSUbiquitousKeyValueStore.default.synchronize()
            // Repair only rows left by a previous process before settings or
            // UI reloads can yield to a newly-created run.
            await environment.conversationCenter.reconcileInterruptedRunsOnLaunch()
            // Publish local task history before optional provider probes.
            // Launch-critical settings already came from bootstrap; network
            // diagnostics must not leave an otherwise ready sidebar empty.
            await environment.workspaceCenter.reload()
            router.reconcileOnLaunch(environment: environment)
            await environment.conversationCenter.reload()
            // Publish the first widget snapshot only after launch recovery
            // and history reload; the center observes real changes after this.
            environment.widgetSnapshotCenter.start(
                observing: environment.conversationCenter
            )
            // Entry/deeplink routes stay queued (existing pendingEntry
            // machinery) until the one frozen foldable mount decision lands,
            // so delivery always happens inside the final root shell — never
            // through a shell that a late decision would replace.
            entryNavigationReady = FoldableMountGate.entryRoutesReady(
                persistenceReady: environment.persistenceReady,
                mountResolved: foldableSupport.snapshot.isMountResolved)
            await environment.settingsCenter.load()
            await environment.conversationCenter.resumeSafeRunsAfterForeground()
            await environment.backgroundRunCoordinator.reconcileSchedulesAfterLaunch()
            await presentOnboardingIfNeeded()
            launchPresentationReady = true
        }
        .onChange(of: foldableSupport.snapshot.isMountResolved) { _, resolved in
            if resolved && environment.persistenceReady {
                entryNavigationReady = true
            }
        }
        .environment(\.continuousVoiceWindowID, sceneID)
        .onReceive(environment.continuousVoicePresentation.$request) { request in
            continuousVoiceActive = request != nil
        }
        .modifier(ContinuousVoiceRootModifier(
            presentation: environment.continuousVoicePresentation,
            environment: environment, windowID: sceneID
        ))
        .modifier(ToolboxNavigationPresenter(
            voice: environment.continuousVoicePresentation, windowID: sceneID,
            openVoice: openNavigationVoice, openConversation: openNavigationConversation
        ))
        .onReceive(environment.conversationCenter.$conversations) { conversations in
            // The durable list is SQLite-only by design; the ACTIVE temporary
            // session is additionally available, so a reload during a
            // temporary thread cannot classify its selected id as deleted
            // and bounce to New Task. The temporary id is never added to the
            // saved history list itself.
            var available = Set(conversations.map(\.id))
            if let session = environment.conversationCenter.temporarySession {
                available.insert(session.conversation.id)
            }
            router.reconcileConversations(available, verifyExists: { id in
                // Ordinary history omits archived document assistants. Prove
                // existence through the same store, retaining the live RAM
                // temporary-session exception without inserting it in history.
                if environment.conversationCenter.temporarySession?.conversation.id == id { return true }
                let record = try await environment.conversationStore.conversation(id: id)
                return record != nil
                    || environment.conversationCenter.temporarySession?.conversation.id == id
            })
        }
        .onChange(of: router.inspectorRoute) { _, _ in
            reconcileTemporaryInspectorRoute()
            keepInspectorColumnsReadable()
        }
        .onChange(of: environment.conversationCenter.temporarySession?.incarnation) { _, _ in
            reconcileTemporaryInspectorRoute()
        }
        .onChange(of: router.workbenchSelection) { _, selection in
            environment.previewCenter.select(router.selectedConversationID)
            if let voice = environment.continuousVoicePresentation.request,
               voice.windowID == sceneID {
                if case .conversation(let selectedID) = selection,
                   selectedID == environment.continuousVoicePresentation.activeConversationID {
                    // Home's first utterance may create and select its own
                    // conversation without closing the stable voice surface.
                } else {
                    environment.continuousVoicePresentation.dismiss(voice.id)
                }
            }
        }
        .onChange(of: router.selection) { _, destination in
            guard destination != .home,
                  let voice = environment.continuousVoicePresentation.request,
                  voice.windowID == sceneID else { return }
            environment.continuousVoicePresentation.dismiss(voice.id)
        }
        .onReceive(NotificationCenter.default.publisher(for: .floeOpenConversation)) { notification in
            if let id = notification.userInfo?["conversationID"] as? UUID {
                router.openConversation(id)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .floeOpenExecutionEnvironment)) { notification in
            // A Linux session/service notification routes to the execution
            // surface, focused on its own environment when the payload names
            // one. It never opens a conversation the id did not identify.
            presentedExecutionEnvironment = ExecutionEnvironmentRequest(
                linuxEnvironmentID: notification.userInfo?["environmentID"] as? String
            )
        }
    }

    var body: some View {
        sceneObservedRoot
        .onChange(of: assistantEnabled) { _, enabled in
            if !enabled, router.workbenchSelection == .assistant { router.startNewTask() }
        }
        .onChange(of: assistantTap && assistantEnabled && entryNavigationReady && scenePhase == .active, initial: true) { _, present in
            guard present else { return }
            assistantTap = false
            router.showAssistant()
        }
        .task(id: assistantEnabled && entryNavigationReady && scenePhase == .active) {
            guard assistantEnabled, entryNavigationReady, scenePhase == .active else { return }
            repeat {
                await environment.proactiveAssistant.refresh()
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            } while !Task.isCancelled
        }
        .task(id: entryNavigationReady && scenePhase == .active) {
            guard entryNavigationReady, scenePhase == .active,
                  UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.remoteStopKey)
                    || UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.remoteAckKey) else { return }
            await environment.proactiveAssistant.flushRemoteStop()
        }
        .onReceive(NotificationCenter.default.publisher(for: ProactiveAssistantCenter.changed)
            .merge(with: NotificationCenter.default.publisher(for: .floeWorkspaceFilesDidSync))
            .debounce(for: .milliseconds(800), scheduler: DispatchQueue.main)) { _ in
            guard assistantEnabled, entryNavigationReady, scenePhase == .active else { return }
            Task { await environment.proactiveAssistant.refresh() }
        }
        .sheet(item: $presentedExecutionEnvironment) { request in
            NavigationStack {
                Group {
                    if request.connectMac {
                        MacBridgeConnectionView(startPairingOnEntry: true)
                    } else {
                        ExecutionEnvironmentView(
                            center: environment.settingsCenter,
                            initialEnvironmentID: request.linuxEnvironmentID
                        )
                    }
                }
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("action.done") { presentedExecutionEnvironment = nil }
                    }
                }
            }
            .environmentObject(environment)
        }
        .sheet(item: $router.presentedSetup, onDismiss: markDismissedSetupSkipped) { _ in
            OnboardingView(center: environment.conversationCenter)
                .presentationSizing(.page)
        }
        .sheet(isPresented: settingsPresentation, onDismiss: { helpSettingsTarget = nil }) {
            // Settings owns its regular-width split navigation. Wrapping that
            // split in another stack makes detail toolbar buttons and
            // NavigationLinks appear enabled while their taps are dropped.
            SettingsRootView(environment: environment, initialHelpTarget: helpSettingsTarget)
                .environmentObject(router)
                .environment(\.continuousVoiceActive, continuousVoiceActive)
                .presentationSizing(.page)
        }
        .fullScreenCover(item: $router.presentedDesignPage) { request in
            // The preview-first design workbench for ONE bound task,
            // presented from the STABLE app root: a presenter inside a live
            // thread re-renders on every run event and iPad popovers
            // anchored there dismiss spontaneously. Same conversation, same
            // run context, no second chat. A full-screen cover (not a
            // page-sized form sheet) gives the preview the whole available
            // window — no dimmed margins around an in-sheet "fullscreen".
            DesignConversationPageView(
                target: request.target,
                conversationID: request.conversationID,
                environment: environment)
                .environmentObject(router)
        }
        .modifier(CanvasDestinationCover(environment: environment))
        .sheet(isPresented: $showsConversationSearch) {
            NavigationStack {
                ConversationSearchView()
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("action.done") { showsConversationSearch = false }
                        }
                    }
            }
            .environmentObject(environment)
            .environmentObject(router)
        }
        .sheet(item: $renamingConversation) { conversation in
            TaskRenameSheet(conversation: conversation) { title in
                try await environment.conversationCenter.renameConversation(
                    id: conversation.id,
                    title: title
                )
            }
        }
        .fullScreenCover(item: $presentedCanvasWorkspace) { workspace in
            WorkspaceCanvasView(canvasID: workspace.id, name: workspace.name, workspace: workspace)
                .environmentObject(environment)
        }

        .alert("app.floe_agent_app.the_local_model_needs_the_linux",
            isPresented: Binding(
                get: { environment.heavyRuntimeConflictCenter.pending != nil },
                set: { presented in
                    // Any dismissal that is not one of the two buttons defers:
                    // the arbiter only stops guests after an explicit confirm.
                    if !presented { environment.heavyRuntimeConflictCenter.resolve(.deferLocalModel) }
                }
            )
        ) {
            Button("workspace.workspace_canvas_view.cancel", role: .cancel) {
                environment.heavyRuntimeConflictCenter.resolve(.deferLocalModel)
            }
            Button("app.floe_agent_app.stop_and_continue", role: .destructive) {
                environment.heavyRuntimeConflictCenter.resolve(.stopGuestsAndProceed)
            }
        } message: {
            Text(Self.heavyRuntimeConflictMessage(environment.heavyRuntimeConflictCenter.pending))
        }
        .alert("app.floe_agent_app.delete_task", isPresented: Binding(
            get: { deletingConversation != nil },
            set: { if !$0 { deletingConversation = nil } }
        )) {
            Button("workspace.workspace_canvas_view.cancel", role: .cancel) { deletingConversation = nil }
            Button("workspace.workspace_canvas_view.delete", role: .destructive) {
                guard let target = deletingConversation else { return }
                deletingConversation = nil
                Task { try? await environment.conversationCenter.deleteConversation(id: target.id) }
            }
        } message: {
            Text("app.floe_agent_app.the_task_private_workspace_and_temporary")
        }
        .task {
            #if DEBUG
            LinuxStartupImagePromptUITestFixture.runIfEnabled()
            #endif
        }
        .confirmationDialog("settings.files_settings_view.remove_workspace_2",
            isPresented: Binding(
                get: { deletingWorkspace != nil },
                set: { if !$0 { deletingWorkspace = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("localmodels.remove", role: .destructive) {
                guard let target = deletingWorkspace else { return }
                deletingWorkspace = nil
                Task { try? await environment.workspaceCenter.deleteWorkspace(id: target.id) }
            }
            Button("workspace.workspace_canvas_view.cancel", role: .cancel) { deletingWorkspace = nil }
        } message: {
            Text("app.floe_agent_app.only_the_project_entry_in_floe")
        }
        .preferredColorScheme(resolvedColorScheme)
        .environment(\.locale, resolvedLocale)
        // Terminal schedule-cleanup popup, attached exactly once at the app
        // root (Home lane owner; this lane only wires the call). It gates on
        // persistenceReady + scene active internally and never re-wraps the
        // navigation shell or changes editor identity.
        .floeScheduleCleanupPopup(environment: environment)
        // Root-owned sheets/covers must inherit this scene snapshot too.
        // Apply outside their presentation modifiers, not only to content.
        .environment(\.foldableDisplay, foldableSupport.snapshot)
        .floeHolidayHost(ready: entryNavigationReady && environment.persistenceReady)
        #if DEBUG
        .environment(\.floeHolidayPreviewDate, Self.holidayUITestDate)
        #endif
        .environment(\.helpSceneID, sceneID)
        .environment(\.helpSettingsOpenAction, HelpSettingsOpenAction { target in
            helpSettingsTarget = target
        })
        #if canImport(AlarmKit) && !targetEnvironment(macCatalyst)
        .environment(\.systemAlarmController, environment.systemAlarmControlling)
        #endif
    }

    private var settingsPresentation: Binding<Bool> {
        Binding(get: {
            router.presentedSettings || helpSettingsTarget != nil
        }, set: { presented in
            if !presented {
                helpSettingsTarget = nil
                router.presentedSettings = false
            }
        })
    }

    private func makeImportDestinationSheet(for request: ImportDestinationRequest) -> ImportDestinationSheet {
        ImportDestinationSheet(
            request: request,
            center: environment.importDestinationCenter,
            onNotes: { Task { await resolveDestination(.notes, request) } },
            onTask: { target in Task { await resolveDestination(.task, request, taskTarget: target) } },
            onCanvas: { target in Task { await resolveDestination(.canvas, request, canvasTarget: target) } },
            onCancel: { cancelDestinationPresentation(request) },
            onPresented: { environment.importDestinationCenter.confirmPresentation(request) }
        )
    }

    private func cancelDestinationPresentation(_ request: ImportDestinationRequest) {
        environment.importDestinationCenter.cancelPresentation(request)
        presentedDestination = nil
    }

    private func destinationChooserDismissed() {
        // A completed choice has already settled its origin; dismissal only
        // cancels an outstanding chooser and preserves its durable source.
        if let request = lastPresentedDestination {
            environment.importDestinationCenter.cancelPresentation(request)
        }
        lastPresentedDestination = nil
    }

    private func configureDocumentRouting() {
        // AppRouter is shared across scenes; the registry checks the exact
        // originating scene and its separate Notes document identity.
        environment.documentIntakeCenter.setRoutingEligibility { [weak router] presentation in
            guard let router else { return false }
            return DocumentIntakeRoutingRegistry.shared.canPresent(
                presentation, currentRoute: DocumentIntakeRouteSnapshot(router: router))
        }
    }

    private func handleEntryURL(_ url: URL) {
        do {
            let route = try FloeAppEntryRoute.parse(url)
            if case .externalFile(let file) = route {
                // Acquire the provider scope in this callback, not after boot.
                configureDocumentRouting()
                DocumentIntakeRoutingRegistry.shared.setActive(scenePhase == .active, sceneID: sceneID)
                // Common file formats opened from outside are ambiguous
                // about their destination; own-format restores (.floenote /
                // .floecanvas) keep their existing unambiguous destination.
                let ambiguous = ImportDestinationCenter.isAmbiguousExternalOpen(file)
                // The requirement is written into the staged entry
                // atomically before publish (fail-closed), so no side
                // journal can silently default an interrupted arrival.
                if let eventID = environment.documentIntakeCenter.submit(
                    file,
                    sceneID: sceneID,
                    destinationChoiceRequired: ambiguous
                ) {
                    DocumentIntakeRoutingRegistry.shared.capture(
                        DocumentIntakeRouteSnapshot(router: router), sceneID: sceneID, eventID: eventID)
                }
            } else {
                pendingEntry = QueuedEntry(route: route)
                entryNotice = nil
            }
        } catch {
            entryNotice = FloeL10n.l("app.entry.invalid_link")
        }
    }

    private func deliverPendingEntry() async {
        guard entryNavigationReady, environment.persistenceReady,
              let entry = pendingEntry else { return }
        let selection = router.workbenchSelection
        let entrySidebarSelection = router.sidebarSelection
        do {
            switch entry.route {
            case .newTask:
                router.startNewTask()
            case .task(let id):
                let record = try await environment.conversationStore.conversation(id: id)
                try Task.checkCancellation()
                guard pendingEntry?.id == entry.id else { return }
                guard router.workbenchSelection == selection else {
                    pendingEntry = nil
                    return
                }
                guard let record, record.archivedAt == nil, record.purpose == .ordinary, record.visibility == .normal else {
                    entryNotice = FloeL10n.l("app.entry.task_unavailable")
                    break
                }
                if record.isPersonalAssistant {
                    if assistantEnabled { router.showAssistant() }
                    else { entryNotice = FloeL10n.l("app.entry.task_unavailable") }
                } else { router.openConversation(id) }
            case .note(let id):
                guard let store = try await NotesRepository.shared.existingStore() else {
                    entryNotice = FloeL10n.l("shortcuts.note.unavailable")
                    break
                }
                let note = try await store.document(id)
                try Task.checkCancellation()
                guard pendingEntry?.id == entry.id else { return }
                guard router.workbenchSelection == selection,
                      router.sidebarSelection == entrySidebarSelection else {
                    pendingEntry = nil
                    return
                }
                guard note.deletedAt == nil else {
                    entryNotice = FloeL10n.l("shortcuts.note.unavailable")
                    break
                }
                environment.documentIntakeCenter.presentSystemNote(
                    documentID: id, title: note.title, sceneID: sceneID)
                router.openMore(.notes)
            case .work(let id):
                let location=try? await PersonalContentService.shared.library().resolve(id)
                if location == nil {
                    _ = try await environment.latexComposition.host()
                    _ = try await environment.latexComposition.original(id)
                    try Task.checkCancellation()
                    guard pendingEntry?.id==entry.id,router.workbenchSelection==selection,router.sidebarSelection==entrySidebarSelection else {pendingEntry=nil;return}
                    latexOpenRequest = .init(id:id)
                    break
                }
                guard let value=location else {throw PersonalContentError.missingDocument}
                try Task.checkCancellation()
                guard pendingEntry?.id == entry.id else { return }
                guard router.workbenchSelection == selection,
                      router.sidebarSelection == entrySidebarSelection else {
                    pendingEntry = nil
                    return
                }
                environment.studioOpenRequest = StudioOpenRequest(record: value.record, sceneID: sceneID)
                router.openMore(.notes)
            case .shareInbox(let id):
                await environment.shareIntakeCenter.refresh()
                try Task.checkCancellation()
                guard pendingEntry?.id == entry.id else { return }
                if let id, !environment.shareIntakeCenter.pending.contains(where: { $0.id == id }) {
                    entryNotice = FloeL10n.l("app.entry.share_unavailable")
                } else {
                    // Ambiguous arrival: never navigate on arrival alone
                    // (a live Temporary Chat stays exactly where it is).
                    // The durable envelope is already staged; this only
                    // queues/presents the explicit destination choice over
                    // the current context. Navigation happens only after
                    // the user taps 导入任务.
                    await environment.importDestinationCenter.observeShareArrival(focusedEnvelopeID: id)
                    takeDestinationRequestIfNeeded()
                }
            case .externalFile:
                break
            }
        } catch is CancellationError {
            if pendingEntry?.id == entry.id, router.workbenchSelection != selection {
                pendingEntry = nil
            }
            return
        } catch {
            if pendingEntry?.id == entry.id, router.workbenchSelection == selection {
                entryNotice = FloeL10n.l("app.entry.open_failed")
            }
        }
        if pendingEntry?.id == entry.id { pendingEntry = nil }
    }

    // MARK: Inbound destination choice

    /// While another modal surface (voice, Settings, setup, design page,
    /// Canvas, batch/rename/delete sheets, execution environment) is
    /// presented, SwiftUI cannot reliably present the chooser here. The
    /// request is only PEEKED, never consumed, until the chooser actually
    /// appears; these surfaces retry through the signals above. Nothing is
    /// navigated away or discarded to force it onscreen.
    private var destinationPresentationBlocked: Bool {
        continuousVoiceActive
            || router.presentedSettings
            || router.presentedSetup != nil
            || router.presentedDesignPage != nil
            || presentedCanvasWorkspace != nil
            || renamingConversation != nil
            || deletingConversation != nil
            || deletingWorkspace != nil
            || presentedExecutionEnvironment != nil
    }

    /// Shows the chooser over the CURRENT surface only, and only when no
    /// other modal owns the presentation slot.
    private func takeDestinationRequestIfNeeded() {
        guard presentedDestination == nil, !destinationPresentationBlocked else { return }
        let center = environment.importDestinationCenter
        guard let request = center.peekDestinationRequest() else { return }
        center.beginPresentation()
        lastPresentedDestination = request
        presentedDestination = request
    }

    /// Only an explicit choice lands here, and only then may this scene
    /// navigate. The durable ledger has already recorded the destination by
    /// the time the action returns.
    private func resolveDestination(
        _ destination: ImportDestination,
        _ request: ImportDestinationRequest,
        canvasTarget: CanvasDestinationTarget? = nil,
        taskTarget: TaskDestinationTarget? = nil
    ) async {
        let center = environment.importDestinationCenter
        let result = await center.perform(
            destination,
            for: request,
            canvasTarget: canvasTarget,
            taskTarget: taskTarget
        )
        switch result {
        case .taskReady(let target):
            presentedDestination = nil
            switch target {
            case .newTask:
                // Task destination = the existing Home draft / normal composer
                // through the reviewed share card. This attaches nothing and
                // starts nothing by itself.
                router.startNewTask()
            case .existing:
                // The confirmed task's durable draft slot already holds the
                // merge (receipt-verified). No navigation, no send.
                showDestinationNotice(FloeL10n.l("import.destination.task_imported"))
            }
        case .notesQueued:
            // Re-arm the routing fence at SELECTION time (not arrival), so
            // the existing staged import completes without stealing
            // navigation if the user moved on meanwhile.
            if case .documentEvent(let eventID) = request.origin {
                DocumentIntakeRoutingRegistry.shared.capture(
                    DocumentIntakeRouteSnapshot(router: router),
                    sceneID: sceneID,
                    eventID: eventID
                )
            }
            presentedDestination = nil
        case .notesImported(let documentCount):
            presentedDestination = nil
            showDestinationNotice(FloeL10n.plural(
                "share.intake.notes_imported",
                count: documentCount
            ))
        case .canvasReady(let itemCount):
            // No navigation: insertion into a canvas stays a user action in
            // the Canvas surface. The files are durable material now.
            presentedDestination = nil
            showDestinationNotice(FloeL10n.plural(
                "import.destination.canvas_imported",
                count: itemCount
            ))
        case .deferred, .failed:
            // Keep the sheet open with its concise reason line; the source
            // stays exactly as it was (no task, no note, no canvas, no
            // removal).
            break
        }
        takeDestinationRequestIfNeeded()
    }

    private func showDestinationNotice(_ message: String) {
        destinationNoticeTask?.cancel()
        entryNotice = message
        destinationNoticeTask = Task {
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled else { return }
            if entryNotice == message { entryNotice = nil }
        }
    }

    private func presentPendingDocument() {
        guard entryNavigationReady,
              let presentation = environment.documentIntakeCenter.takePresentation(sceneID: sceneID)
        else { return }
        if presentation.kind == .building, let projectID = presentation.documentID {
            pendingEntry = QueuedEntry(route: .work(projectID))
        } else if presentation.kind == .floeCanvas {
            guard let canvasID = presentation.canvasID else { return }
            guard presentedCanvasWorkspace == nil,
                  !router.presentsCanvas || router.presentedCanvasID == canvasID else {
                environment.documentIntakeCenter.deferPresentation(presentation)
                return
            }
            router.presentRoutedCanvas(canvasID)
        } else {
            environment.documentIntakeCenter.presentNotes(presentation)
            router.openMore(.notes)
        }
    }

    private static func importCanvasSyncPreferenceFromCloud() {
        let cloud = NSUbiquitousKeyValueStore.default
        let key = "creative.canvas.sync.enabled"
        guard cloud.object(forKey: key) != nil else { return }
        UserDefaults.standard.set(cloud.bool(forKey: key), forKey: key)
    }

    /// Maps the appearance preference to a concrete color scheme (nil = follow
    /// the system).
    private var resolvedColorScheme: ColorScheme? {
        switch AppearancePreference(rawValue: appearanceValue) ?? .system {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }

    /// Concrete locale rooted on FloeL10n. Reading `languageOverride`
    /// keeps this view subscribed to in-session language changes so the
    /// environment locale (and every keyed view under it) refreshes.
    private var resolvedLocale: Locale {
        _ = environment.settingsCenter.languageOverride
        return FloeL10n.swiftUILocale
    }

    @ViewBuilder
    private var persistenceState: some View {
        if let error = environment.bootstrapError {
            ContentUnavailableView {
                Label(FloeL10n.l(environment.bootstrapStorageFull ? "storage.capacity.title" : "storage.unavailable"),
                      systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                if environment.bootstrapStorageFull {
                    Text("storage.capacity.startup_failed")
                    Text("storage.capacity.guidance")
                    if environment.isEphemeral { Text("storage.capacity.reopen") }
                } else {
                    Text(error)
                }
            } actions: {
                if !environment.isEphemeral {
                    Button("action.retry") { Task { await environment.bootstrap() } }
                }
            }
            .background(FloeTheme.readingSurface)
        } else {
            ProgressView("storage.preparing")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(FloeTheme.readingSurface)
        }
    }

    private func openNavigationConversation(_ id: UUID) -> Bool {
        guard environment.conversationCenter.conversations.contains(where: { $0.id == id }) else { return false }
        let voice = environment.continuousVoicePresentation
        if let request = voice.request, request.windowID == sceneID, voice.activeConversationID != id {
            voice.dismiss(request.id)
        }
        router.openConversation(id)
        return true
    }

    private func openNavigationVoice(conversationID: UUID?, modelID: UUID?) -> Bool {
        let center = environment.conversationCenter
        let voice = environment.continuousVoicePresentation
        if let request = voice.request { return request.windowID == sceneID }
        guard let (_, model) = center.providerAndModel(modelID: modelID) else { return false }
        let existing = conversationID.flatMap { id in
            center.conversations.contains { $0.id == id } || center.isTemporaryConversation(id) ? id : nil
        } ?? router.selectedConversationID
        let request = ContinuousVoiceRequest(
            windowID: sceneID, conversationID: existing, modelID: model.id,
            workspaceID: nil, attachments: [], onConversationCreated: { id in router.openConversation(id) },
            preferredModeForNewConversation: .chat
        )
        guard voice.present(request) else { return false }
        environment.voiceInput.stop()
        environment.speechService.stop()
        return true
    }

    /// Presents first-run onboarding until a provider+model is configured.
    private func presentOnboardingIfNeeded() async {
        #if DEBUG
        // UI tests that exercise an unrelated settings flow must not race the
        // launch-time CloudKit grace period and have the first-run sheet appear
        // over the control they are testing. This flag is DEBUG-only and does
        // not alter production onboarding behavior.
        if ProcessInfo.processInfo.arguments.contains("--ui-test-skip-onboarding") {
            ConversationCenter.persistOnboardingSkippedMarker(true)
            router.presentedSetup = nil
            return
        }
        if ProcessInfo.processInfo.arguments.contains("--ui-test-force-onboarding") {
            router.presentedSetup = .firstLaunch
            return
        }
        #endif
        await environment.conversationCenter.reconcileOnboardingForLaunch()
        if environment.conversationCenter.modelPreferences.onboardingStatus == .unseen,
           UserDefaults.standard.bool(forKey: ConversationCenter.onboardingSkippedDefaultsKey) {
            var preferences = environment.conversationCenter.modelPreferences
            preferences.onboardingStatus = .skipped
            try? await environment.conversationCenter.saveModelPreferences(preferences)
            return
        }
        if environment.conversationCenter.modelPreferences.onboardingStatus == .unseen {
            // Give an existing private-CloudKit configuration a brief chance
            // to arrive, without making launch dependent on network health.
            try? await Task.sleep(for: .seconds(2))
            await environment.conversationCenter.reconcileOnboardingForLaunch()
        }
        if environment.conversationCenter.modelPreferences.onboardingStatus == .unseen {
            router.presentedSetup = .firstLaunch
        }
    }

    /// Bounded, redacted conflict description: counts only. The environment
    /// IDs themselves are internal identifiers and are not shown in the alert.
    private static func heavyRuntimeConflictMessage(
        _ pending: HeavyRuntimeConflictCenter.PendingConflict?
    ) -> String {
        guard let pending else { return "" }
        var parts: [String] = []
        if pending.guestCount > 0 {
            parts.append(FloeL10n.l("app.floe_agent_app.linux_environments_count", pending.guestCount))
        }
        if pending.serviceCount > 0 {
            parts.append(FloeL10n.l("app.floe_agent_app.local_services_count", pending.serviceCount))
        }
        let running = parts.isEmpty
            ? FloeL10n.l("exec.linux.env_title")
            : parts.joined(separator: FloeL10n.l("app.floe_agent_app.list_separator"))
        return FloeL10n.l("app.floe_agent_app.local_models_and_linux_environments_cannot",
                          running)
    }

    private func markDismissedSetupSkipped() {
        let center = environment.conversationCenter
        guard center.modelPreferences.onboardingStatus == .unseen else { return }
        // Interactive sheet dismissal is synchronous. Persist this tiny local
        // marker immediately so a force-quit cannot resurrect onboarding while
        // the durable DB/CloudKit preference save is still being scheduled.
        ConversationCenter.persistOnboardingSkippedMarker(true)
        Task {
            var preferences = center.modelPreferences
            preferences.onboardingStatus = .skipped
            try? await center.saveModelPreferences(preferences)
        }
    }

    // MARK: - iPhone: task workbench with a native sidebar drawer

    private var iPhoneRoot: some View {
        GeometryReader { proxy in
            let drawerWidth = min(390, max(300, proxy.size.width - 44))
            let inspector = presentableInspectorRoute
            // Top safe area is respected by this GeometryReader, so neither
            // the content column nor the drawer collides with the system
            // status bar. Overlay scrims and drawer backgrounds still extend
            // behind it through their own .ignoresSafeArea().
            ZStack(alignment: .leading) {
                // ONE stable adaptive workbench: the mounted primary content
                // and the sidebar keep their structural slots through fold,
                // resize and drawer transitions. Compact keeps the existing
                // drawer; a wide (unfolded) phone window gets a persistent
                // sidebar inside this SAME phone shell. The frozen outer
                // iPhoneRoot/iPadRoot choice is never re-evaluated.
                AdaptivePhoneShell(
                    isDrawerOpen: $isPhoneSidebarOpen,
                    preferredSidebarWidth: layoutPreferences.settings.sidebarWidth,
                    blocksDrawerGesture: presentableInspectorRoute != nil,
                    onDismissInspector: presentableInspectorRoute == nil
                        ? nil
                        : { router.hideInspector() }
                ) {
                    contentColumn
                        .environment(\.showsComposerBrowserPreview, ordinaryBrowserPreviewVisible &&
                            !isPhoneSidebarOpen && presentableInspectorRoute == nil)
                } sidebar: {
                    sidebarColumn
                }

                ZStack(alignment: .trailing) {
                    if let route = inspector {
                        Color.black.opacity(0.18)
                            .ignoresSafeArea()
                            .onTapGesture { router.hideInspector() }
                            .transition(reduceMotion ? .identity : .opacity)
                        NavigationStack { InspectorColumnView(route: route).id(route.id) }
                            .floeRouteFade(route)
                            .frame(width: drawerWidth, height: proxy.size.height)
                            .background(FloeTheme.readingSurface)
                            .shadow(radius: 12)
                            .transition(FloeTheme.panelTransition(from: .trailing, reduceMotion: reduceMotion))
                            .accessibilityIdentifier("phone.inspector.drawer")
                    }
                }
                .animation(FloeTheme.panelAnimation(reduceMotion: reduceMotion), value: inspector != nil)
            }
        }
        .onChange(of: router.workbenchSelection) { _, _ in
            isPhoneSidebarOpen = false
        }
        .onChange(of: router.sidebarSelection) { _, _ in
            // Creative mode and plugins change the sidebar route without
            // changing the selected task. Close the phone drawer for them too.
            isPhoneSidebarOpen = false
        }
    }

    // MARK: - iPad: task surface with an on-demand inspector

    @ViewBuilder
    private var iPadRoot: some View {
        // Keep the stable outer split and the on-demand parallel pane. Its
        // header belongs to the pane's layout, rather than the shared bar.
        NavigationSplitView(columnVisibility: $router.columnVisibility) {
            sidebarColumn
                .collapseSidebarOnRightSwipe {
                    withAnimation(FloeTheme.panelAnimation(reduceMotion: reduceMotion)) {
                        router.columnVisibility = .detailOnly
                    }
                }
        } detail: {
            let inspector = presentableInspectorRoute
            HStack(spacing: 0) {
                contentColumn.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .environment(\.showsComposerBrowserPreview, ordinaryBrowserPreviewVisible &&
                        !showsBrowserInFilePane && presentableInspectorRoute?.content != .browser)
                if let inspectorRoute = inspector {
                    VStack(spacing: 0) {
                        InspectorPaneHeader(content: inspectorRoute.content) {
                            router.hideInspector()
                        }
                        NavigationStack {
                            InspectorColumnView(route: inspectorRoute, embedded: true).id(inspectorRoute.id)
                        }
                        .floeRouteFade(inspectorRoute)
                        if showsBrowserInFilePane {
                            TaskBrowserLivePreview(center: environment.browserCenter,
                                                  conversationID: inspectorRoute.conversationID,
                                                  inlineImage: inspectorPreviewSpace == .image)
                        }
                    }
                    .frame(minWidth: 360, idealWidth: 430, maxWidth: 520)
                    .onGeometryChange(for: InspectorPreviewSpace.self) {
                        InspectorPreviewSpace(height: $0.size.height)
                    } action: { space in
                        inspectorPreviewSpace = space
                    }
                    .overlay(alignment: .leading) {
                        Rectangle().fill(FloeTheme.separator).frame(width: 1).allowsHitTesting(false)
                    }
                    .transition(FloeTheme.panelTransition(from: .trailing, reduceMotion: reduceMotion))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("ipad.inspector.column")
                }
            }
            .animation(FloeTheme.panelAnimation(reduceMotion: reduceMotion), value: inspector != nil)
            .toolbar {
                if let route = presentableInspectorRoute {
                    ToolbarItem(placement: .principal) {
                        InspectorTaskTitle(center: environment.conversationCenter,
                                           conversationID: route.conversationID)
                    }
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .onGeometryChange(for: CGFloat.self) { proxy in proxy.size.width } action: { width in
            iPadWindowWidth = width
            keepInspectorColumnsReadable()
        }
    }

    private var ordinaryBrowserPreviewVisible: Bool {
        !destinationPresentationBlocked && presentedDestination == nil && !showsConversationSearch &&
            latexOpenRequest == nil && environment.heavyRuntimeConflictCenter.pending == nil
    }

    private var showsBrowserInFilePane: Bool {
        // The small-height pane reserves its file toolbar and at least one 44pt file row.
        // The surrounding task surface keeps presenting an open browser across this layout change.
        guard ordinaryBrowserPreviewVisible, iPadWindowWidth >= 900, inspectorPreviewSpace != .none,
              let route = presentableInspectorRoute,
              route.conversationID == router.selectedConversationID else { return false }
        return route.content == .workspaceFiles || route.content == .changes
    }

    private func keepInspectorColumnsReadable() {
        guard presentableInspectorRoute != nil, iPadWindowWidth > 0 else { return }
        // Keep the existing split and editor identities. At a narrow iPad
        // window, make room for the task and its inspector by collapsing the
        // conversation list instead of squeezing the task to a few letters.
        let requiredWidth = layoutPreferences.settings.sidebarWidth + 360 + 360
        if Double(iPadWindowWidth) < requiredWidth, router.columnVisibility != .detailOnly {
            router.columnVisibility = .detailOnly
        }
    }

    /// Shared information architecture. NavigationSplitView projects this
    /// as a first column on iPad and a native drawer on iPhone.
    private var sidebarColumn: some View {
        SidebarObservationHost(center: environment.conversationCenter, workspaces: environment.workspaceCenter) { history in
            sidebarContent(history)
        }
        .navigationSplitViewColumnWidth(
            min: LayoutSettings.sidebarMinimumWidth,
            ideal: layoutPreferences.settings.sidebarWidth,
            max: LayoutSettings.sidebarMaximumWidth)
    }

    private func sidebarContent(_ history: SidebarConversationIndex) -> some View {
        VStack(spacing: 0) {
            List(selection: $router.sidebarSelection) {
                Section {
                    FloeWorkbenchSidebarItem(title: "workbench.new_task", systemImage: "square.and.pencil")
                        .floeSidebarSelection(router.sidebarSelection == SidebarSelection.workbench(.newTask(workspaceID: nil)))
                        .tag(SidebarSelection.workbench(.newTask(workspaceID: nil)))
                        .accessibilityIdentifier("sidebar.workbench.new_task")
                    FloeWorkbenchSidebarItem(title: "app.floe_agent_app.task_center", systemImage: "checklist")
                        .floeSidebarSelection(router.sidebarSelection == SidebarSelection.workbench(.overview))
                        .tag(SidebarSelection.workbench(.overview))
                        .accessibilityIdentifier("sidebar.task_center")
                    if assistantEnabled {
                        Label(IDELanguageRunText.t("助理", "Assistant"), systemImage: "sparkles")
                            .floeSidebarSelection(router.sidebarSelection == SidebarSelection.workbench(.assistant))
                            .tag(SidebarSelection.workbench(.assistant))
                            .accessibilityIdentifier("sidebar.proactiveAssistant")
                    }
                    FloeWorkbenchSidebarItem(title: "space.title", systemImage: "square.stack.3d.up")
                        .floeSidebarSelection(router.sidebarSelection == SidebarSelection.more(.notes))
                        .tag(SidebarSelection.more(.notes))
                        .accessibilityIdentifier("sidebar.notes")
                    FloeWorkbenchSidebarItem(title: "app.floe_agent_app.creative", systemImage: "rectangle.and.pencil.and.ellipsis")
                        .floeSidebarSelection(router.sidebarSelection == SidebarSelection.more(.creative))
                        .tag(SidebarSelection.more(.creative))
                        .accessibilityIdentifier("sidebar.creative")
                    FloeWorkbenchSidebarItem(title: "plugins.title", systemImage: "puzzlepiece.extension")
                        .floeSidebarSelection(router.sidebarSelection == SidebarSelection.more(.skills))
                        .tag(SidebarSelection.more(.skills))
                        .accessibilityIdentifier("sidebar.skills")
                }
                if !history.projects.isEmpty {
                    Section("workspace.title") {
                        ForEach(history.projects) { workspace in
                            let _ = canvasPresenceRevision
                            let hasCanvas = WorkspaceCanvasRegistry.exists(workspaceID: workspace.id)
                            FloeWorkbenchProjectRow(
                                workspaceID: workspace.id, name: workspace.name,
                                isExpanded: Binding(
                                    get: { expandedWorkspaceIDs.contains(workspace.id) },
                                    set: { expanded in
                                        if expanded { expandedWorkspaceIDs.insert(workspace.id) }
                                        else { expandedWorkspaceIDs.remove(workspace.id) }
                                    }
                                ),
                                openWorkspace: {
                                    router.selectWorkspace(workspace.id)
                                    Task { try? await environment.workspaceCenter.openWorkspace(id: workspace.id) }
                                }
                            ) {
                                workspaceAddControl(workspace, hasCanvas: hasCanvas)
                            } content: {
                                if hasCanvas {
                                    Button {
                                        presentedCanvasWorkspace = workspace
                                    } label: {
                                        Label("settings.settings_root_view.canvas", systemImage: "rectangle.and.pencil.and.ellipsis")
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("sidebar.workspace.canvas.\(workspace.id.uuidString)")
                                }
                                ForEach(history.byProject[workspace.id] ?? []) { conversation in
                                    conversationSidebarRow(conversation)
                                }
                            }
                            .contextMenu {
                                Button(role: .destructive) {
                                    deletingWorkspace = workspace
                                } label: {
                                    Label("settings.files_settings_view.remove_workspace", systemImage: "trash")
                                }
                            }
                        }
                    }
                }
                if !history.chats.isEmpty {
                    Section("settings.all_workspaces_files_view.chat") {
                        ForEach(history.chats) { conversation in
                            conversationSidebarRow(conversation)
                        }
                    }
                }
            }
            .floeThemeSidebarSurface()
            .accessibilityIdentifier("sidebar.list")
            .disabled(inlineSelection.busy)
            FloeWorkbenchSidebarFooter { router.presentedSettings = true }
        }
        .navigationTitle("app.name")
        // Same inline bar as the split sidebar on iPad (sidebars always
        // render small titles); this keeps the compact drawer's own bar
        // compact instead of promoting a large title when the mode opens.
        .navigationBarTitleDisplayMode(.inline)
        // Corrected multi-select presentation: the editing controls are REAL
        // navigation-bar items of this column (the iPad split's sidebar bar,
        // the compact drawer's own NavigationStack bar) — Done leading, count
        // as the bar's principal status, Select All + one native actions menu
        // trailing. Nothing is inserted above the list and no second strip is
        // drawn below it; the ordinary title bar is untouched while the mode
        // is closed, and `router.sidebarSelection` is never modified here.
        .toolbar {
            if inlineSelection.isActive {
                InlineSelectionEditingToolbar(
                    model: inlineSelection,
                    visibleIDs: { inlineSidebarVisibleIDs(history) },
                    center: environment.conversationCenter,
                    selectedItems: { inlineSidebarSelectedItems(history) },
                    onRename: { conversationID in
                        if let record = environment.conversationCenter.conversations.first(
                            where: { $0.id == conversationID }) {
                            renamingConversation = record
                        }
                    },
                    moveTargets: {
                        history.projects.map {
                            InlineMoveTarget(id: $0.id, name: $0.name)
                        }
                    },
                    onMove: { conversationID, workspaceID in
                        Task {
                            try? await environment.conversationCenter.moveConversation(
                                id: conversationID, to: workspaceID)
                        }
                    }
                )
            } else {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showsConversationSearch = true
                    } label: {
                        Image(systemName: "magnifyingglass")
                    }
                    .accessibilityLabel("chat.search.prompt")
                    .accessibilityIdentifier("globalSearch.open")
                }
            }
        }
        .task {
            await environment.workspaceCenter.reload()
            await environment.conversationCenter.reload()
        }
        .onChange(of: router.sidebarSelection) { oldValue, newValue in
            if oldValue == .more(.notes), newValue != .more(.notes) { environment.leaveToolboxSurface() }
            applySidebarSelection(newValue)
            preferredCompactColumn = .detail
            discardTemporarySessionOnContentLeave(old: oldValue, new: newValue)
        }
        .inlineConversationSelectionChrome(
            model: inlineSelection,
            center: environment.conversationCenter,
            showsReceiptAlert: true,
            afterRun: {
                // Real reload only: the center republishes, the existing
                // router reconciliation updates selection/navigation, and an
                // open conversation that was archived/deleted follows the
                // established route — nothing is fabricated.
                await environment.conversationCenter.reload()
            }
        )
        .onChange(of: inlineSelection.isActive ? inlineSidebarVisibleIDs(history) : []) { _, ids in
            if inlineSelection.isActive {
                inlineSelection.pruneInvisible(ids)
            }
        }
    }

    /// Leaving the visible conversation surface — another chat, New Task, a
    /// workspace, overview, or a primary/more destination — explicitly ends
    /// an active temporary chat exactly once: the session is discarded and
    /// its owned run cancelled, EVEN mid-generation or mid-Keep. An
    /// in-flight Keep is settled atomically first: a committed promotion is
    /// ordinary truth and survives with normal history/lifecycle; no
    /// resumable temporary state remains after the leave. Rotation,
    /// fullscreen editing and content-view rebuilds never change the
    /// sidebar selection, so they cannot discard; background/foreground
    /// transitions are NOT navigation leaves and never destroy the session.
    /// An inspector inherited from an ordinary thread can be retargeted by
    /// AppRouter when the selected conversation changes. Temporary chats have
    /// no workspace/browser/terminal/child bindings: never mount such a pane
    /// for that identity, even for a frame before the route is reconciled.
    /// An inspector still owned by another ordinary task keeps its own scope.
    private var presentableInspectorRoute: AppRouter.InspectorRoute? {
        guard let route = router.inspectorRoute else { return nil }
        if environment.conversationCenter.isTemporaryConversation(route.conversationID),
           route.content != .progress {
            return nil
        }
        return route
    }

    private func reconcileTemporaryInspectorRoute() {
        if router.inspectorRoute != nil, presentableInspectorRoute == nil {
            router.hideInspector()
        }
    }

    private func discardTemporarySessionOnContentLeave(
        old oldSelection: SidebarSelection?,
        new newSelection: SidebarSelection?
    ) {
        guard oldSelection != newSelection,
              case .workbench(.conversation(let visibleID)) = oldSelection
        else { return }
        // A toggle-on attempt whose eligibility transaction is still
        // suspended must not publish a temporary session after the user left
        // this conversation: cancel it first (the attempt's own continuation
        // restores anything a committed removal deleted). This runs for
        // every leave, with or without an already-published session.
        environment.conversationCenter.cancelPendingTemporaryToggle(for: visibleID)
        guard let session = environment.conversationCenter.temporarySession,
              session.conversation.id == visibleID
        else { return }
        // The expected identity is captured HERE (synchronously, with the
        // guard) and bound into the destroy: a late task from an old view
        // can never act on a replacement session — not even one that reuses
        // the same conversation UUID (the incarnation distinguishes epochs).
        let incarnation = session.incarnation
        Task {
            await environment.conversationCenter.endTemporaryChat(
                expectedConversationID: visibleID,
                expectedIncarnation: incarnation)
        }
    }

    /// One sidebar conversation row. An ORDINARY row shows no trailing
    /// ellipsis and no circles. A long press opens the NATIVE context menu
    /// (Pin/Unpin, Rename, Move, Multi-select, Archive, Delete) — it never
    /// enters selection directly. Only the Multi-select item activates the
    /// inline circles HERE and selects this row: the circle REPLACES the
    /// leading conversation bubble (one leading glyph per row, stable title
    /// baseline and row height), a tap toggles without navigating, and the
    /// row stays `selectionDisabled` so the release can never commit a list
    /// selection — the opened-conversation highlight keeps meaning "open",
    /// never a checkbox. The context menu and the per-row conflicting
    /// controls stay hidden while a selection is open; the normal swipe
    /// actions cover archive/delete outside it. Done exits and restores the
    /// ordinary rows plus the current conversation. `router.sidebarSelection`
    /// is never touched by the mode, so the open conversation and
    /// temporary-session ownership are unaffected.
    @ViewBuilder
    private func conversationSidebarRow(_ conversation: ConversationRecord) -> some View {
        let base = HStack(spacing: 8) {
            if inlineSelection.isActive {
                InlineSelectionCircle(
                    conversationID: conversation.id,
                    isSelected: inlineSelection.selectedIDs.contains(conversation.id)
                )
                Text(conversation.title.isEmpty
                     ? String(localized: "chat.untitled") : conversation.title)
            } else {
                Label(conversation.title.isEmpty
                      ? String(localized: "chat.untitled") : conversation.title,
                      systemImage: "bubble.left")
            }
            Spacer(minLength: 0)
            ConversationActivityBadge(conversationID: conversation.id, center: environment.conversationCenter,
                onOpen: inlineSelection.isActive ? nil : { runID in router.openConversation(conversation.id, runID: runID) })
        }
        .lineLimit(1)
        .floeSidebarSelection(router.sidebarSelection == SidebarSelection.workbench(.conversation(conversation.id)))
        .tag(SidebarSelection.workbench(.conversation(conversation.id)))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sidebar.conversation.\(conversation.id.uuidString)")
        .inlineSelectionRowTraits(model: inlineSelection, conversationID: conversation.id)
        .contentShape(Rectangle())
        .conversationRowContextMenu(
            selectionModel: inlineSelection,
            actions: sidebarRowMenuActions(conversation)
        )

        if inlineSelection.isActive {
            base
                .selectionDisabled(true)
                .onTapGesture {
                    inlineSelection.toggle(conversation.id)
                }
        } else {
            base
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button {
                        Task { try? await environment.conversationCenter.archiveConversation(id: conversation.id) }
                    } label: { Label("app.floe_agent_app.archive", systemImage: "archivebox") }
                    .tint(.orange)
                    Button(role: .destructive) { deletingConversation = conversation } label: {
                        Label("workspace.workspace_canvas_view.delete", systemImage: "trash")
                    }
                }
        }
    }

    /// The row's native context-menu actions: durable pin toggle on the
    /// conversation row itself (temporary RAM chats are never listed here,
    /// and the center refuses them anyway), the former per-row rename/move/
    /// archive/delete commands unchanged, and Multi-select as the ONLY
    /// selection entry. Move offers the same project workspaces the old
    /// menu did; archive/delete reuse the existing single-task lifecycle
    /// commands and confirmations.
    private func sidebarRowMenuActions(_ conversation: ConversationRecord) -> ConversationRowMenuActions {
        ConversationRowMenuActions(
            isPinned: conversation.pinnedAt != nil,
            onPinToggle: {
                let pinNext = conversation.pinnedAt == nil
                Task {
                    do {
                        try await environment.conversationCenter.setConversationPinned(
                            id: conversation.id, pinned: pinNext)
                    } catch {
                        // The only reachable refusal is a temporary-session
                        // pin; sidebar rows are durable conversations, so a
                        // failure here is a storage error. Row commands stay
                        // quiet like the existing archive/delete paths.
                        FloeLogger(category: .app).warning(
                            "conversationPinToggleFailed id=\(conversation.id.uuidString) pinned=\(pinNext)"
                        )
                    }
                }
            },
            onRename: {
                renamingConversation = conversation
            },
            moveTargets: {
                environment.workspaceCenter.projectWorkspaces.map {
                    InlineMoveTarget(id: $0.id, name: $0.name)
                }
            },
            onMove: { workspaceID in
                Task {
                    try? await environment.conversationCenter.moveConversation(
                        id: conversation.id,
                        to: workspaceID
                    )
                }
            },
            onMultiSelect: {
                inlineSelection.startMultiSelect(with: conversation.id)
            },
            onArchive: {
                Task { try? await environment.conversationCenter.archiveConversation(id: conversation.id) }
            },
            onDelete: {
                deletingConversation = conversation
            }
        )
    }

    /// Sidebar conversation rows the user can currently see: expanded
    /// project workspaces plus the Chat section. Collapsed rows are NOT
    /// visible and are pruned from any pending selection.
    private func inlineSidebarVisibleIDs(_ history: SidebarConversationIndex) -> Set<UUID> {
        Set(history.visibleRecords(expandedProjectIDs: expandedWorkspaceIDs).map(\.id))
    }

    private func inlineSidebarSelectedItems(_ history: SidebarConversationIndex) -> [TaskBulkItem] {
        history.visibleRecords(expandedProjectIDs: expandedWorkspaceIDs)
            .filter { inlineSelection.selectedIDs.contains($0.id) }
            .map { TaskBulkItem(id: $0.id, title: InlineSelectionCopy.untitled($0.title)) }
    }

    @ViewBuilder
    private func workspaceAddControl(_ workspace: WorkspaceRecord, hasCanvas: Bool) -> some View {
        if hasCanvas {
            Button {
                router.startNewTask(workspaceID: workspace.id)
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(FloeL10n.l("app.floe_agent_app.new_task_in", workspace.name))
        } else {
            Menu {
                Button {
                    router.startNewTask(workspaceID: workspace.id)
                } label: {
                    Label("app.floe_agent_app.new_regular_chat", systemImage: "square.and.pencil")
                }
                Button {
                    do {
                        try WorkspaceCanvasRegistry.createIfNeeded(workspace: workspace)
                        canvasPresenceRevision += 1
                        expandedWorkspaceIDs.insert(workspace.id)
                        presentedCanvasWorkspace = workspace
                    } catch {
                        FloeLogger(category: .app).error(
                            "canvasCreateFailed workspace=\(workspace.id.uuidString)"
                        )
                    }
                } label: {
                    Label("workspace.workspace_canvas_view.new_canvas", systemImage: "rectangle.and.pencil.and.ellipsis")
                }
            } label: {
                Image(systemName: "plus")
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(FloeL10n.l("app.floe_agent_app.new_in", workspace.name))
        }
    }

    /// Column 2 renders the canonical workbench selection or the selected
    /// primary/More destination.
    private var contentColumn: some View {
        let destination = router.sidebarSelection ?? .workbench(router.workbenchSelection)
        return destinationContent(destination)
            .floeRouteFade(destination)
            .modifier(FloeShellRibbon())
            .overlay {
                if ordinaryBrowserPreviewVisible && !isPhoneSidebarOpen && presentableInspectorRoute?.content != .browser {
                    FloeShellAtmosphere(openSurface: isOpenWelcome(destination))
                }
            }
    }

    private func isOpenWelcome(_ destination: SidebarSelection) -> Bool {
        switch destination {
        case .workbench(.newTask), .workbench(.workspace):
            return environment.conversationCenter.temporarySession == nil
        default: return false
        }
    }

    @ViewBuilder
    private func destinationContent(_ destination: SidebarSelection) -> some View {
        switch destination {
        case .workbench(let selection):
            switch selection {
            case .assistant:
                if assistantEnabled {
                    ProactiveAssistantView(environment: environment, inWorkbench: true)
                }
            case .overview:
                PhoneRootNavigationContainer {
                    HomeOverviewView(center: environment.conversationCenter)
                }
            case .newTask(let workspaceID):
                NavigationStack {
                    HomeLaunchpadView(
                        center: environment.conversationCenter,
                        workspaceID: workspaceID
                    )
                    .modifier(PhoneRootNavigationToolbar())
                }
            case .workspace(let workspaceID):
                NavigationStack {
                    HomeLaunchpadView(
                        center: environment.conversationCenter,
                        workspaceID: workspaceID
                    )
                    .modifier(PhoneRootNavigationToolbar())
                }
            case .conversation(let conversationID):
                NavigationStack {
                    ThreadDetailView(
                        conversationID: conversationID,
                        center: environment.conversationCenter
                    )
                    .modifier(PhoneRootNavigationToolbar())
                }
                .id(conversationID)
            }
        case .primary(let destination):
            if destination == .home || destination == .chat {
                PhoneRootNavigationContainer {
                    HomeOverviewView(center: environment.conversationCenter)
                }
            } else {
                PhoneRootNavigationContainer {
                    PrimaryDestinationView(destination, environment: environment)
                }
            }
        case .more(let sub):
            switch sub {
            case .notes, .skills, .memory, .settings:
                // These destinations already own their navigation shell.
                MoreListView(selection: sub)
            default:
                PhoneRootNavigationContainer {
                    MoreListView(selection: sub)
                }
            }
        }
    }

    private func applySidebarSelection(_ selection: SidebarSelection?) {
        guard let selection else { return }
        switch selection {
        case .workbench(.assistant):
            if assistantEnabled { router.showAssistant() } else { router.startNewTask() }
        case .workbench(.overview):
            router.showOverview()
        case .workbench(.newTask(let workspaceID)):
            router.startNewTask(workspaceID: workspaceID)
        case .workbench(.workspace(let workspaceID)):
            router.selectWorkspace(workspaceID)
            Task { try? await environment.workspaceCenter.openWorkspace(id: workspaceID) }
        case .workbench(.conversation(let conversationID)):
            router.workbenchSelection = .conversation(conversationID)
            router.workbenchPath = [conversationID]
            router.selection = .home
        case .primary(let destination):
            router.navigate(to: destination)
        case .more(let destination):
            router.openMore(destination)
        }
    }
}

/// The on-demand inspector column (iPad third column / iPhone sheet).
private struct InspectorTaskTitle: View {
    @ObservedObject var center: ConversationCenter
    let conversationID: UUID

    var body: some View {
        Text(center.conversations.first(where: { $0.id == conversationID })?.title
             ?? IDELanguageRunText.t("任务", "Task"))
            .font(.headline).lineLimit(1)
    }
}

private struct InspectorPaneHeader: View {
    let content: AppRouter.InspectorContent
    let collapse: () -> Void

    private var title: String {
        switch content {
        case .browser: IDELanguageRunText.t("浏览器", "Browser")
        case .terminal: IDELanguageRunText.t("终端", "Terminal")
        case .progress: IDELanguageRunText.t("执行进度", "Progress")
        case .childAgents: IDELanguageRunText.t("子任务", "Subtasks")
        case .permissions: IDELanguageRunText.t("权限", "Permissions")
        case .changes: IDELanguageRunText.t("修改", "Changes")
        case .workspaceFiles: IDELanguageRunText.t("文件", "Files")
        }
    }

    var body: some View {
        ZStack {
            Text(title).font(.headline).lineLimit(1)
                .padding(.horizontal, 52)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("inspector.title")
            HStack {
                Button("chat.thread_detail_view.hide_inspector", systemImage: "sidebar.trailing", action: collapse)
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("inspector.collapse")
                Spacer(minLength: 0)
            }
        }
        .padding(.horizontal, 8)
        .background(.bar)
        .overlay(alignment: .bottom) { Divider() }
    }
}

private struct InspectorColumnView: View {
    let route: AppRouter.InspectorRoute
    var embedded = false
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var router: AppRouter
    @State private var workspaceMountState: WorkspaceMountState = .idle
    @State private var workspaceMountAttempt = 0
    @State private var terminalOwner: LocalTerminalOwner?
    @State private var displayOwner: LocalLinuxDisplayOwner?
    @State private var showsRemoteTerminal = false

    private enum WorkspaceMountState: Equatable {
        case idle
        case loading
        case mounted
        case failed(String)
    }

    var body: some View {
        Group {
            switch route.content {
            case .changes, .workspaceFiles:
                workspaceBackedContent
            case .browser:
                BrowserView(center: environment.browserCenter, onClose: {
                    if router.inspectorRoute == route { router.hideInspector() }
                })
            case .terminal:
                VStack(spacing: 0) {
                    Picker(IDELanguageRunText.t("终端", "Terminal"), selection: $showsRemoteTerminal) {
                        Text(IDELanguageRunText.t("本地工作区", "Local workspace")).tag(false)
                        Text(IDELanguageRunText.t("远程 SSH", "Remote SSH")).tag(true)
                    }
                    .pickerStyle(.segmented)
                    .padding()
                    .accessibilityIdentifier("terminal.destination")
                    if showsRemoteTerminal {
                        HostListView(center: environment.remoteSessionCenter)
                    } else {
                        workspaceBackedContent
                    }
                }
            case .progress:
                TaskProgressInspectorView(conversationID: route.conversationID)
            case .childAgents:
                ChildAgentsInspectorView(conversationID: route.conversationID, parentRunID: route.parentRunID)
                    .id(route.id)
            case .permissions:
                TaskPermissionsInspectorView(conversationID: route.conversationID)
            }
        }
        .toolbar {
            if !embedded {
                ToolbarItem(placement: .topBarLeading) {
                    Button("chat.thread_detail_view.hide_inspector", systemImage: "sidebar.trailing", action: router.hideInspector)
                    .accessibilityIdentifier("inspector.collapse")
                }
            }
        }
        .task(id: "\(route.id).\(workspaceMountAttempt)") {
            let conversationID = route.conversationID
            switch route.content {
            case .changes, .workspaceFiles, .terminal:
                workspaceMountState = .loading
                terminalOwner = nil
                displayOwner = nil
                do {
                    try await environment.workspaceCenter.openTaskWorkspace(
                        conversationID: conversationID
                    )
                    guard !Task.isCancelled else { return }
                    if route.content == .terminal,
                       let workspace = environment.workspaceCenter.currentWorkspace,
                       let root = environment.workspaceCenter.currentRootURL {
                        terminalOwner = environment.localTerminals.owner(workspaceID: workspace.id, root: root, conversationID: conversationID)
                        displayOwner = environment.localLinuxDisplays.owner(conversationID: conversationID, workspaceRoot: root)
                    }
                    workspaceMountState = .mounted
                } catch is CancellationError {
                    return
                } catch {
                    workspaceMountState = .failed(error.localizedDescription)
                }
            case .browser:
                environment.browserCenter.bind(to: conversationID)
            case .progress, .childAgents, .permissions:
                break
            }
        }
    }

    @ViewBuilder
    private var workspaceBackedContent: some View {
        switch workspaceMountState {
        case .mounted:
            if route.content == .terminal {
                if let terminalOwner {
                    LocalTerminalView(owner: terminalOwner, embedded: true, display: displayOwner)
                        .accessibilityIdentifier("terminal.local.workspace")
                } else {
                    ContentUnavailableView {
                        Label(IDELanguageRunText.t("本地终端不可用", "Local terminal unavailable"), systemImage: "terminal")
                    } actions: {
                        Button(IDELanguageRunText.t("重试", "Retry")) { workspaceMountAttempt += 1 }
                    }
                }
            } else if route.content == .changes {
                TaskChangesInspectorView(conversationID: route.conversationID)
            } else {
                FileInspectorView(center: environment.workspaceCenter, conversationID: route.conversationID)
                    .background(FloeTheme.readingSurface)
            }
        case .failed(let message):
            ContentUnavailableView {
                Label("app.floe_agent_app.the_workspace_could_not_be_mounted", systemImage: "folder.badge.questionmark")
            } description: {
                Text(message)
            } actions: {
                Button("settings.document_recovery_list_view.retry") { workspaceMountAttempt += 1 }
                    .buttonStyle(.borderedProminent)
            }
        case .idle, .loading:
            ProgressView("app.floe_agent_app.mounting_task_workspace")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(FloeTheme.readingSurface)
        }
    }
}

/// Routes a primary destination to its root screen. Every root is a real
/// navigation-titled screen with a localized empty state — never a promise
/// of a future milestone.
private struct PrimaryDestinationView: View {
    let destination: AppDestination
    let environment: AppEnvironment

    init(_ destination: AppDestination, environment: AppEnvironment) {
        self.destination = destination
        self.environment = environment
    }

    var body: some View {
        switch destination {
        case .home:
            HomeLaunchpadView(center: environment.conversationCenter)
        case .chat:
            ConversationListView(center: environment.conversationCenter)
        case .files:
            FilesView(center: environment.filesCenter)
        case .browser:
            BrowserView(center: environment.browserCenter)
        case .hosts:
            HostListView(center: environment.remoteSessionCenter)
        case .more:
            MoreView(center: environment.conversationCenter)
        }
    }
}

/// Creative-routing canvas destination cover. Extracted so the app body
/// stays type-checkable; the design workbench sheet stays inline above.
private struct CanvasDestinationCover: ViewModifier {
    @EnvironmentObject private var router: AppRouter
    let environment: AppEnvironment

    func body(content: Content) -> some View {
        content
            .fullScreenCover(isPresented: $router.presentsCanvas) {
                if let canvasID = router.presentedCanvasID {
                    CanvasDestinationOpener(canvasID: canvasID, environment: environment)
                        .environmentObject(environment)
                }
            }
    }
}

/// The More list: Runs, Providers, Settings, and Diagnostics. As the iPhone
/// More tab root it pushes sub-screens; as the
/// iPad content column it renders the sidebar-selected section directly.
private struct MoreListView: View {
    /// When set (iPad content column), that section's screen is embedded
    /// here; when nil (iPhone More tab), the full list pushes sub-screens.
    let selection: MoreDestination?

    var body: some View {
        if let selection {
            MoreDestinationView(selection)
        } else {
            List {
                ForEach(MoreDestination.visibleCases) { sub in
                    NavigationLink(value: sub) {
                        Label(sub.title, systemImage: sub.systemImage)
                    }
                }
            }
            .navigationTitle("tab.more")
            .navigationDestination(for: MoreDestination.self) { sub in
                MoreDestinationView(sub)
            }
        }
    }
}

/// Routes a More sub-destination to its real screen.
private struct MoreDestinationView: View {
    let sub: MoreDestination

    @EnvironmentObject private var environment: AppEnvironment

    init(_ sub: MoreDestination) {
        self.sub = sub
    }

    var body: some View {
        switch sub {
        case .notes:
            SpaceRootView()
        case .creative:
            CreativeModeHubView()
        case .runs:
            RunsHistoryView(viewModel: MoreViewModel(center: environment.conversationCenter))
        case .setupGuide:
            SetupGuideLauncherView()
        case .providers:
            ProviderListView(center: environment.conversationCenter)
        case .auxiliaryModels:
            AuxiliaryModelsView(center: environment.conversationCenter)
        case .skills:
            NavigationStack {
                SkillsView(center: environment.skillsCenter)
                    .modifier(PhoneRootNavigationToolbar())
            }
        case .memory:
            NavigationStack {
                MemoryView(center: environment.memoryCenter)
                    .modifier(PhoneRootNavigationToolbar())
            }
        case .settings:
            SettingsRootView(environment: environment)
        case .diagnostics:
            DiagnosticsAboutView(center: environment.settingsCenter)
        }
    }
}

private struct TaskRenameSheet: View {
    let conversation: ConversationRecord
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String
    @State private var errorMessage: String?
    @State private var isSaving = false

    init(conversation: ConversationRecord, save: @escaping (String) async throws -> Void) {
        self.conversation = conversation
        self.save = save
        _title = State(initialValue: conversation.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("app.floe_agent_app.task_name", text: $title)
                if let errorMessage {
                    Text(errorMessage).foregroundStyle(FloeTheme.destructive)
                }
            }
            .navigationTitle("app.floe_agent_app.rename_task")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.save") {
                        Task {
                            isSaving = true
                            defer { isSaving = false }
                            do { try await save(title); dismiss() }
                            catch { errorMessage = error.localizedDescription }
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSaving)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct SidebarConversationIndex: Equatable, Sendable {
    let projects: [WorkspaceRecord]
    let byProject: [UUID: [ConversationRecord]]
    let chats: [ConversationRecord]

    init(conversations: [ConversationRecord], workspaces: [WorkspaceRecord], owners: [UUID: UUID]) {
        projects = workspaces.filter { $0.kind == .project }
        let projectIDs = Set(projects.map(\.id))
        let privateIDs = Set(workspaces.lazy.filter { $0.kind == .privateTask }.map(\.id))
        var grouped: [UUID: [ConversationRecord]] = [:]
        var ungrouped: [ConversationRecord] = []
        // Iterating in recency order preserves the order in every section.
        for conversation in conversations {
            guard let owner = owners[conversation.id] else { continue }
            if privateIDs.contains(owner) {
                ungrouped.append(conversation)
            } else if projectIDs.contains(owner) {
                grouped[owner, default: []].append(conversation)
            }
        }
        byProject = grouped
        chats = ungrouped
    }

    func visibleRecords(expandedProjectIDs: Set<UUID>) -> [ConversationRecord] {
        var records: [ConversationRecord] = []
        for project in projects where expandedProjectIDs.contains(project.id) {
            records.append(contentsOf: byProject[project.id] ?? [])
        }
        records.append(contentsOf: chats)
        return records
    }
}

@MainActor
private final class SidebarHistoryModel: ObservableObject {
    @Published private(set) var index: SidebarConversationIndex
    private var observation: AnyCancellable?

    init(center: ConversationCenter, workspaces: WorkspaceCenter) {
        index = SidebarConversationIndex(
            conversations: center.conversations,
            workspaces: workspaces.workspaces,
            owners: workspaces.conversationWorkspaceIDs
        )
        observation = Publishers.Merge3(
            center.$conversations.removeDuplicates().dropFirst().map { _ in () },
            workspaces.$workspaces.removeDuplicates().dropFirst().map { _ in () },
            workspaces.$conversationWorkspaceIDs.removeDuplicates().dropFirst().map { _ in () }
        )
        // The workspace reload publishes records and ownership in the same
        // turn. Read both committed fields together after those emissions.
        .debounce(for: .zero, scheduler: DispatchQueue.main)
        .sink { [weak self, weak center, weak workspaces] in
            guard let self, let center, let workspaces else { return }
            let next = SidebarConversationIndex(
                conversations: center.conversations,
                workspaces: workspaces.workspaces,
                owners: workspaces.conversationWorkspaceIDs
            )
            if index != next { index = next }
        }
    }
}

/// Run updates reach the activity badges without rebuilding the sidebar rows.
private struct SidebarObservationHost<Content: View>: View {
    @StateObject private var history: SidebarHistoryModel
    private let content: (SidebarConversationIndex) -> Content

    init(
        center: ConversationCenter,
        workspaces: WorkspaceCenter,
        @ViewBuilder content: @escaping (SidebarConversationIndex) -> Content
    ) {
        _history = StateObject(wrappedValue: SidebarHistoryModel(center: center, workspaces: workspaces))
        self.content = content
    }

    var body: some View { content(history.index) }
}

#if DEBUG
/// Deterministic UI-test entry for the real cold-start consent prompt. It
/// calls the production decision path with synthetic ids, so tapping either
/// button exercises the actual alert/resolution, while the subsequent
/// provenance re-read still compares the REAL resident disk and therefore
/// never triggers an upgrade during the test.
private enum LinuxStartupImagePromptUITestFixture {
    @MainActor private static var started = false

    static func runIfEnabled() {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("-ui-testing"),
              arguments.contains("--ui-test-linux-upgrade-prompt") else { return }
        Task { @MainActor in
            guard !started else { return }
            started = true
            let context = LinuxGuestStartupImageContext(
                environmentID: "ui-test-linux-upgrade",
                installedImageID: "ui-test-installed-image",
                currentImageID: LinuxGuestImageDistributionCatalog.defaultImageID
            )
            _ = await FloePlatformServices.shared.decideLinuxStartupImage(context)
        }
    }
}
#endif

#endif


#if canImport(UIKit)
/// A split view can put its toolbar outside the detail's bounds. Reserve the
/// strip in the detail itself so artwork never sits on the first row or tools.
// A native sidebar already draws a full-row selection. Keep that shape
// and hit region; apply the palette to the label without an inner capsule.
extension View {
    func floeSidebarSelection(_ selected: Bool) -> some View {
        modifier(FloeSidebarSelection(selected: selected))
    }
}

private struct FloeSidebarSelection: ViewModifier {
    let selected: Bool
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if let theme {
            let accent = theme.accent(scheme)
            content.tint(accent).foregroundColor(selected ? accent : nil)
        } else {
            content
        }
    }
}

struct FloeShellRibbon: ViewModifier {
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.floeHolidayStart) private var start
    @Environment(\.verticalSizeClass) private var verticalSize

    func body(content: Content) -> some View {
        let height: CGFloat = theme == nil ? 0 : (verticalSize == .compact ? 16 : 30)
        content.padding(.top, height)
            .overlay(alignment: .top) {
                if let theme {
                    FloeThemeRibbon(style: theme, start: start, chrome: true)
                        .frame(height: height)
                        .clipped()
                        .accessibilityHidden(true)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// Keep the middle reading column and the composer clear. Sheets and document
/// editors own their surfaces and never inherit this overlay.
private struct FloeShellAtmosphere: View {
    let openSurface: Bool
    @Environment(\.verticalSizeClass) private var verticalSize
    @Environment(\.floeAmbientEffect) private var effect
    @Environment(\.floeAmbientActive) private var active
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if active && !openSurface && theme != nil && (effect == "fireworks" || effect == "meteors") {
            // These trajectories originate away from the margins. In split view
            // the reading-column mask would completely hide them. Restrict them
            // to the reserved header strip, including while the keyboard is up.
            let strip: CGFloat = verticalSize == .compact ? 16 : 30
            FloeThemeAtmosphere(effect: effect, density: theme?.density ?? 2, speed: theme?.speed ?? 100,
                                wind: theme?.wind ?? 15, theme: theme, dark: scheme == .dark)
                .frame(height: strip * 2)
                .frame(height: strip, alignment: .top)
                .clipped()
                .frame(maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        } else if active {
            FloeThemeAtmosphere(effect: effect, density: theme?.density ?? 2, speed: theme?.speed ?? 100,
                                wind: theme?.wind ?? 15, theme: theme, dark: scheme == .dark,
                                openSpace: openSurface)
                .mask {
                    GeometryReader { proxy in
                        if openSurface {
                            // The scene protects the logo. Fade out over the input controls.
                            LinearGradient(stops: [
                                .init(color: .black, location: 0.7),
                                .init(color: .clear, location: 0.86)
                            ], startPoint: .top, endPoint: .bottom)
                        } else {
                            let margin = max(12, (proxy.size.width - 740) * 0.5)
                            let fade = min(0.26, margin / max(1, proxy.size.width))
                            LinearGradient(stops: [
                                .init(color: .black, location: 0), .init(color: .black.opacity(0.8), location: fade * 0.5),
                                .init(color: .clear, location: fade), .init(color: .clear, location: 1 - fade),
                                .init(color: .black.opacity(0.8), location: 1 - fade * 0.5), .init(color: .black, location: 1)
                            ], startPoint: .leading, endPoint: .trailing)
                        }
                    }
                }
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}
#endif
