// SPDX-License-Identifier: MPL-2.0

import AppKit
import FloeDeviceSync
import FloeMacSelfCore
import FloeMacToolbox
import FloePersistence
import FloeTools
import SwiftUI
import UniformTypeIdentifiers

enum MacSpacePage: Hashable {
    case files, toolbox
}

private enum MacWorkspaceDestination: Hashable {
    case temporary, newTask(UUID?)
    case taskCenter, projectTasks(UUID), space(MacSpacePage), creative, images, browser, conversation(UUID)
}

// The retained editor owns its original route, never the newly selected task.
private enum MacFileEditOrigin: Equatable {
    case space(MacSpaceFilesRoot)
    case task(UUID, draft: Bool)

    func permits(_ target: MacSpaceFilesRoot, project: UUID?) -> Bool {
        if case .project(let id) = target { return id == project }
        return project == nil && self == .space(target)
    }

    func belongs(to root: WorkspaceRecord, memberships: [UUID]) -> Bool {
        guard case .task(let id, _) = self else { return false }
        if root.kind == .project { return memberships == [root.id] }
        // A durable private workspace has its own UUID, unlike the draft's
        // provisional record. Its canonical leaf identifies the owning task.
        guard memberships.isEmpty, let relative = root.internalRelativePath else { return false }
        return MacAgentWorkspaceTools.personalTaskID(relativePath: relative) == id
    }

    func matches(task: UUID?, space: MacSpaceFilesRoot?) -> Bool {
        switch self {
        case .space(let root): return space == root
        case .task(let id, _): return task == id
        }
    }
}

private struct MacProjectFilePane: Hashable {
    let id: UUID
    let created: Date
    let bookmark: Data
    let target: AnyHashable
}

private enum MacTaskInspector: Hashable {
    case files, browser(UUID), changes(UUID), terminal(UUID), childAgents(UUID), progress(UUID)

    var ownerID: UUID? {
        switch self {
        case .files: nil
        case .browser(let id), .changes(let id), .terminal(let id), .childAgents(let id), .progress(let id): id
        }
    }
}

private struct MacTaskPermissionsPresentation: Identifiable {
    let id: UUID
    let isDraft: Bool
}

private struct MacTaskSchedulePresentation: Identifiable {
    let id: UUID
    let projectID: UUID?
}

/// A navigation request held while the user decides what to do with an
/// unsent RAM-only temporary chat draft.
private enum PendingTemporaryExit {
    case destination(MacWorkspaceDestination?)
    case newTask(UUID?)
    case openTask(UUID)
    case inspect(UUID, message: UUID?, selection: UUID, allowPendingRegistration: Bool)
    case source(MacSourceResult, selection: UUID)
}

struct MacTaskConnectionPresentation: Identifiable {
    let owner: MacTaskRemoteConnectionsOwner
    let catalog: MacRemoteConnectionsCatalog
    var id: UUID { owner.taskID }
}

// Keep the shared editor mounted above the conversation's .id. A route
// change must not discard unsaved text or expose it to the next task.
private struct MacQueueEditSheet: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let edit: HostAgentWorkspace.QueueEdit
    @Binding var active: HostAgentWorkspace.QueueEdit?
    @Binding var route: MacWorkspaceDestination?
    let drafts: MacWorkspaceDraftStore
    let returnToTask: () -> Void
    @State private var saving = false
    @FocusState private var shieldFocused: Bool

    private var task: UUID { edit.input.conversationID }
    private var available: Bool {
        active?.id == edit.id && route == .conversation(task) && workspace.canRecoverQueueText(edit)
    }

    var body: some View {
        let selection = workspace.draftSelectionID
        let visible = available
        PendingInputEditor(input: edit.input, isActive: { active?.id == edit.id }, onCopy: { text in
            guard available, !saving, selection == workspace.draftSelectionID else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }, onRestoreToComposer: { text in
            guard available, !saving, selection == workspace.draftSelectionID,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            // Only the edited text belongs to the user again. The row owns
            // its original attachments, whether it was dispatched or not.
            drafts.editor(for: task).append(text, source: .queueEdit)
            active = nil
        }, onSaveAsync: { text in
            guard !saving else { return .ignored }
            saving = true
            defer { saving = false }
            return await workspace.saveQueueEdit(edit, content: text) {
                available && selection == workspace.draftSelectionID
            }
        })
        .disabled(!visible || saving)
        .allowsHitTesting(visible && !saving)
        .accessibilityHidden(!visible)
        .opacity(visible ? 1 : 0)
        .transaction { $0.animation = nil }
        .frame(minWidth: 420, idealWidth: 500, minHeight: 270)
        .overlay {
            if !visible {
                VStack(spacing: 16) {
                    Text(MacPermissionsText.t("编辑内容仅在原任务中可用。关闭将放弃未保存的修改。",
                                              "Edits are available only in the original task. Closing discards unsaved changes."))
                        .focusable().focused($shieldFocused)
                        .onAppear { shieldFocused = true }
                    HStack {
                        Button(MacPermissionsText.t("放弃修改", "Discard edits"), role: .destructive) {
                            guard active?.id == edit.id, !saving else { return }
                            active = nil
                        }
                        Button(MacPermissionsText.t("回到原任务", "Return to original task")) {
                            guard active?.id == edit.id, !saving, route != .temporary,
                                  workspace.canReturnToQueueTask(edit) else { return }
                            returnToTask()
                        }
                        .disabled(route == .temporary || !workspace.canReturnToQueueTask(edit))
                    }
                    .disabled(saving)
                }
                .padding()
            }
        }
        .interactiveDismissDisabled(!visible || saving)
    }
}

struct MacWorkspaceRootView: View {
    #if FLOE_MAC_HOST_SMOKE
    static var smokeTaskCenterFrame: CGRect?
    static var smokeNewTaskFrame: CGRect?
    static var smokeTaskSearchFrame: CGRect?
    static var smokeTemporaryFrame: CGRect?
    static var smokeSpaceProjectPickerFrame: CGRect?
    static var smokeSidebarFrames: [String: CGRect] = [:]
    static let smokeRevealProjectRow = Notification.Name("FloeWorkbenchSmokeRevealProjectRow")
    #endif
    @ObservedObject var workspace: HostAgentWorkspace
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.floeAmbientActive) private var ambientActive
    let openSettings: () -> Void
    let openModelSettings: () -> Void
    let openPermissionSettings: () -> Void
    let openToolbox: (String) -> Void
    let openTerminal: (UUID, WorkspaceRecord) throws -> MacTaskTerminalOwner?
    let openConnections: (MacTaskTerminalOwner) -> MacTaskConnectionPresentation?
    let settingsContent: () -> AnyView
    let imageContent: (((URL) -> Bool)?) -> AnyView
    let creativeContent: (((URL) async -> Bool)?) -> AnyView
    var remembersFileRoot = true
    @ObservedObject var draftStore: MacWorkspaceDraftStore
    @ObservedObject var browserWorkbench: MacBrowserWorkbenchController
    let temporaryChat: MacTemporaryChatModel
    // Used only on first open and explicit navigation. A live AppStorage
    // subscription would invalidate the split view after every selection.
    private static let lastConversationKey = "floe.mac.workspace.lastConversation"
    private var lastConversation: String {
        get { UserDefaults.standard.string(forKey: Self.lastConversationKey) ?? "" }
        nonmutating set {
            guard newValue != lastConversation else { return }
            UserDefaults.standard.set(newValue, forKey: Self.lastConversationKey)
        }
    }
    @AppStorage("floe.mac.workspace.spaceProject") private var lastSpaceProject = ""
    @AppStorage("floe.mac.workspace.spaceFilesRoot") private var spaceFilesRootRaw = ""

    @State private var selectedDestination: MacWorkspaceDestination? = .newTask(nil)
    @State private var userNavigated = false
    @State private var pendingTemporaryExit: PendingTemporaryExit?
    @State private var confirmsTemporaryExit = false
    @State private var allowsTemporaryExit = false
    private var destination: MacWorkspaceDestination? {
        get { selectedDestination }
        nonmutating set {
            guard newValue != selectedDestination else { return }
            if interceptsTemporaryExit, newValue != .temporary {
                pendingTemporaryExit = .destination(newValue)
                confirmsTemporaryExit = true
                return
            }
            if selectedDestination == .temporary { temporaryChat.discard() }
            if newValue == .temporary { temporaryChat.begin() }
            selectedDestination = newValue
        }
    }

    /// Unsent temporary drafts stay in RAM only. Any real navigation away
    /// from the temporary surface must ask before discarding that draft and
    /// never flushes it into the ordinary on-disk draft store.
    private var interceptsTemporaryExit: Bool {
        selectedDestination == .temporary && !allowsTemporaryExit && temporaryChat.hasUnsentDraft
    }
    @State private var sidebarVisibility: NavigationSplitViewVisibility = .all
    @State private var imageReturnDestination: MacWorkspaceDestination = .space(.toolbox)
    @State private var creativeReturnDestination: MacWorkspaceDestination?
    @State private var creativeTaskBinding: (owner: UUID, workspace: UUID)?
    @State private var browserReturnDestination: MacWorkspaceDestination?
    @State private var restoredInitialDestination = false
    @State private var inspector: MacTaskInspector?
    @State private var currentTerminal: MacTaskTerminalOwner?
    @State private var currentConnections: MacTaskConnectionPresentation?
    @State private var remoteSheet: MacTaskConnectionPresentation?
    @State private var showTerminalError = false
    @State private var taskPermissions: MacTaskPermissionsPresentation?
    @State private var taskSchedule: MacTaskSchedulePresentation?
    @State private var browserExpanded = false
    @State private var compactDetail = false
    @State private var inspectorWidth: CGFloat = 340
    @GestureState private var dividerTranslation: CGFloat = 0
    @State private var editingQueuedInput: HostAgentWorkspace.QueueEdit?
    @State private var showsTaskSearch = false
    @State private var searchResultTarget: (conversation: UUID, message: UUID)?
    @State private var conversationFindRequest: UUID?
    @State private var fileFindRequest: UUID?
    @State private var taskCenterFindRequest: UUID?
    @State private var toolboxFindRequest: UUID?
    @State private var taskToRename: ConversationRecord?
    @State private var taskTitle = ""
    @State private var showRename = false
    @State private var showExportError = false
    @State private var isExportingConversation = false
    @State private var showMetadataError = false
    @State private var taskToDelete: ConversationRecord?
    @State private var showDelete = false
    @State private var taskToMove: ConversationRecord?
    @State private var showMove = false
    @State private var showMoveError = false
    @State private var spaceFilesRoot: MacSpaceFilesRoot = .conversations
    @State private var addingProject = false
    @State private var showProjectError = false
    @State private var projectToRename: WorkspaceRecord?
    @State private var projectName = ""
    @State private var showProjectRename = false
    @State private var showProjectFolderError = false
    @State private var retainedFileRoot: WorkspaceRecord?
    @State private var retainedFileOrigin: MacFileEditOrigin?
    private var displayedFileRoot: WorkspaceRecord? {
        if workspace.hasPendingWorkspaceFileChanges { return retainedFileRoot }
        return filesVisible ? preferredFileRoot : nil
    }
    @State private var openedFilesPane: AnyHashable?
    @State private var mountedFilePanel: UUID?
    @State private var expandedWorkspaceIDs: Set<UUID> = []

    private var boundLayout: some View {
        NavigationSplitView(columnVisibility: $sidebarVisibility) {
            sidebar
                .safeAreaInset(edge: .top, spacing: 0) {
                    HStack(spacing: 0) {
                        Spacer()
                        taskSearchButton
                        sidebarToggle(show: false)
                    }
                    .padding(.trailing, 8)
                    .frame(minHeight: FloeTheme.minimumTarget + 8)
                    .background { titlebarDragArea }
                    .background { MacSidebarWash() }
                    .background(FloeTheme.sidebarSurface)
                }
                .navigationSplitViewColumnWidth(min: 190, ideal: 220, max: 320)
                .ignoresSafeArea(.container, edges: .top)
        } detail: {
            workspacePanes
                .ignoresSafeArea(.container, edges: .top)
        }
        .navigationSplitViewStyle(.balanced)
        .coordinateSpace(name: "floe.workbench.window")
        .ignoresSafeArea(.container, edges: .top)
        .sheet(isPresented: $workspace.isSettingsPresented, content: settingsContent)
        .sheet(isPresented: $showsTaskSearch) { taskSearchSheet }
        .sheet(item: $editingQueuedInput) { edit in
            MacQueueEditSheet(workspace: workspace, edit: edit, active: $editingQueuedInput,
                              route: $selectedDestination, drafts: draftStore) {
                inspectTask(edit.input.conversationID)
            }
        }
        .sheet(item: $taskPermissions) { presentation in
            MacTaskPermissionsSheet(workspace: workspace, selectionID: presentation.id, isDraft: presentation.isDraft)
        }
        .sheet(item: $taskSchedule) { presentation in
            MacTaskScheduleView(center: workspace.taskSchedules, workspace: workspace, projectID: presentation.projectID,
                                originTaskID: presentation.id, openTask: openTask, reviewTask: reviewScheduleTask)
        }
        .sheet(item: $remoteSheet) { presentation in
            MacRemoteConnectionsView(owner: presentation.owner, catalog: presentation.catalog)
                .frame(width: 800, height: 570)
        }
        .onChange(of: workspace.draftSelectionID) { _, selection in
            if taskPermissions?.id != selection { taskPermissions = nil }
            workspace.sourceReveal = nil
        }
        .onChange(of: workspace.sourceReveal?.id, initial: true) { _, _ in
            guard let hit = workspace.sourceReveal else { return }
            workspace.sourceReveal = nil
            openSource(hit, selection: workspace.draftSelectionID)
        }
        .onReceive(workspace.taskNavigationRequests.compactMap { $0 }) { _ in openNotifiedTask() }
        .onChange(of: workspace.windowCommand?.id, initial: true) {
            guard let command = workspace.windowCommand else { return }
            workspace.windowCommand = nil
            switch command.action {
            case .newTask: startNewTask()
            case .findTask: findInActiveView()
            case .findTaskTitles: focusTaskSearch()
            case .toggleFiles: toggleInspector()
            case .openSpace(let page): destination = .space(page)
            case .stopTask: workspace.stop()
            }
        }
        .disabled(workspace.isTerminating)
        .background {
            if let sync = workspace.deviceHistorySync {
                MacDeviceAttentionObserver(workspace: workspace, sync: sync,
                                           inCenter: destination == .taskCenter || taskCenterProjectID != nil)
            }
        }
        .task { await workspace.prepare() }
        .task(id: workspace.isReady) {
            guard workspace.isReady, !restoredInitialDestination else { return }
            restoredInitialDestination = true
            // Restore the Space Files root (default conversations directory,
            // explicit project, or the remembered ad-hoc folder), migrating
            // the pre-project-UX remembered project when present.
            if remembersFileRoot {
                spaceFilesRoot = MacSpaceFilesRoot.restored(
                    raw: spaceFilesRootRaw.isEmpty ? nil : spaceFilesRootRaw,
                    legacyProjectRaw: lastSpaceProject,
                    projects: projects,
                    hasRememberedCustomFolder: UserDefaults.standard
                        .data(forKey: MacSpaceFilesRoot.customBookmarkKey) != nil,
                    remembers: remembersFileRoot)
            }
            openNotifiedTask()
            guard !userNavigated, destination == .newTask(nil) else { return }
            if remembersFileRoot, let savedID = UUID(uuidString: lastConversation),
               workspace.conversations.contains(where: { $0.id == savedID && $0.isVisibleInOrdinaryList }) {
                destination = .conversation(savedID)
            } else if workspace.selectedID != nil {
                await workspace.select(nil)
            }
        }
        .task(id: destinationConversationID) { [target = destinationConversationID] in
            guard !Task.isCancelled, workspace.isReady, let id = target,
                  destination == .conversation(id), id != workspace.selectedID else { return }
            if !workspace.stagedAttachments.isEmpty { workspace.clearStagedAttachments() }
            await workspace.select(id)
        }
        .onDisappear { draftStore.flush() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            draftStore.flushBeforeClosing()
        }
        .onChange(of: workspace.admittedDraftID) { _, id in
            if let id, case .newTask = destination, workspace.selectedID == id {
                destination = .conversation(id)
            }
        }
        .modifier(BrowserWorkbenchNavigation(browser: browserWorkbench, openURL: openInWorkbenchBrowser,
                                             show: showWorkbenchBrowser, returnToTask: returnFromWorkbenchBrowser))
        .onChange(of: browserWorkbench.taskPresentRequest?.nonce) { _, _ in
            guard let request = browserWorkbench.taskPresentRequest,
                  visibleTaskOwner == request.owner else { return }
            inspector = .browser(request.owner)
        }
        .onChange(of: destination) { previous, newDestination in
            if taskPermissions != nil { taskPermissions = nil }
            // Edits already schedule a coalesced write. Explicit close and
            // termination still flush. Switching should not encode a large
            // draft concurrently with restoration of the next transcript.
            if newDestination == .creative {
                creativeReturnDestination = previous
                let cameFromTask = switch previous {
                case .conversation(let id): id == workspace.selectedID
                case .newTask: workspace.selectedID == nil
                default: false
                }
                creativeTaskBinding = cameFromTask
                    ? workspace.fileWorkspaceForCurrentTask.map { (workspace.attachmentOwnerID, $0.id) }
                    : nil
            } else if previous == .creative {
                creativeReturnDestination = nil
                creativeTaskBinding = nil
            }
            if searchResultTarget != nil, newDestination != searchResultTarget.map({ .conversation($0.conversation) }) { searchResultTarget = nil }
            if conversationFindRequest != nil { conversationFindRequest = nil }
            if fileFindRequest != nil { fileFindRequest = nil }
            if toolboxFindRequest != nil { toolboxFindRequest = nil }
            if taskCenterFindRequest != nil { taskCenterFindRequest = nil }
            #if FLOE_MAC_HOST_SMOKE
            workspace.smokeSpacePage = activeSpacePage
            #endif
            if newDestination == nil { destination = .taskCenter }
            if !showsTask { inspector = nil }
            if let owner = inspector?.ownerID, owner != visibleTaskOwner { closeInspector() }
            guard remembersFileRoot else { return }
            if case .conversation(let id) = newDestination { lastConversation = id.uuidString }
            if case .newTask = newDestination { lastConversation = "" }
        }
        .onChange(of: showsTask, initial: true) { _, active in
            workspace.windowShowsTask = active
        }
        .onChange(of: inspector) { _, _ in browserExpanded = false }
        #if FLOE_MAC_HOST_SMOKE
        .onChange(of: browserVisible, initial: true) { _, shown in browserWorkbench.isPresented = shown }
        #endif
        .onChange(of: filesVisible ? preferredFileRoot : nil, initial: true) { _, root in
            if !workspace.hasPendingWorkspaceFileChanges { retainedFileRoot = root }
        }
        .onChange(of: filesVisible, initial: true) { _, visible in
            if visible { openedFilesPane = filesPaneIdentity }
        }
        .onChange(of: filesPaneIdentity) { _, identity in
            openedFilesPane = filesVisible ? identity : nil
        }
    }

    #if FLOE_MAC_HOST_SMOKE
    static var smokeBodyReads = 0
    #endif

    var body: some View {
        #if FLOE_MAC_HOST_SMOKE
        let _ = Self.smokeBodyReads += 1
        #endif
        boundLayout
        .alert("mac.workspace.rename", isPresented: $showRename) {
            TextField("mac.workspace.taskName", text: $taskTitle)
            Button("host.chat.cancel", role: .cancel) {}
            Button("host.chat.save") {
                guard let task = taskToRename else { return }
                let title = taskTitle
                updateTask(id: task.id, change: .rename(title))
            }
        }
        .alert("mac.workspace.exportFailed", isPresented: $showExportError) {
            Button("OK", role: .cancel) {}
        }
        .alert(workspaceText("终端暂不可用", "Terminal Unavailable"), isPresented: $showTerminalError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(workspaceText("请检查任务目录，或先结束此任务已打开的终端。", "Check the task folder, or stop this task’s open terminal first."))
        }
        .alert("mac.workspace.saveFailed", isPresented: $showMetadataError) {
            Button("OK", role: .cancel) {}
        }
        .alert("mac.workspace.moveFailed", isPresented: $showMoveError) {
            Button("OK", role: .cancel) {}
        }
        .alert("host.chat.workspaceSaveFailed", isPresented: $showProjectError) {
            Button("OK", role: .cancel) {}
        }
        .alert("mac.workspace.renameProject", isPresented: $showProjectRename, presenting: projectToRename) { project in
            TextField("mac.workspace.projectName", text: $projectName)
            Button("host.chat.cancel", role: .cancel) {}
            Button("host.chat.save") {
                let name = projectName
                Task { if !(await workspace.renameProject(project.id, name: name)) { showProjectError = true } }
            }
            .disabled(projectName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || projectName.utf8.count > 200)
        }
        .alert("mac.workspace.projectFolderUnavailable", isPresented: $showProjectFolderError) {
            Button("OK", role: .cancel) {}
        }
        .confirmationDialog("mac.workspace.moveTask", isPresented: $showMove, presenting: taskToMove) { task in
            ForEach(workspace.workspaces.filter { $0.kind == .project }) { project in
                Button { moveTask(task.id, to: project.id) } label: { Text(verbatim: project.name) }
            }
            Button("mac.workspace.moveToPersonal") { moveTask(task.id, to: nil) }
            Button("host.chat.cancel", role: .cancel) {}
        } message: { task in
            Text(task.workbenchDisplayTitle)
        }
        .alert(workspaceText("删除任务？", "Delete Task?"), isPresented: $showDelete, presenting: taskToDelete) { task in
            Button("host.chat.cancel", role: .cancel) {}
            Button(workspaceText("删除任务", "Delete Task"), role: .destructive) {
                updateTask(id: task.id, change: .delete)
            }
            .disabled(workspace.isTerminating || workspace.isTaskRunning(task.id))
        } message: { task in
            Text(workspaceText("「\(task.title)」及其会话记录将被永久删除。",
                               "“\(task.title)” and its conversation history will be deleted permanently."))
        }
        .alert(workspaceText("放弃未发送的草稿？", "Discard Unsent Draft?"), isPresented: Binding(
            get: { confirmsTemporaryExit },
            set: { presented in
                confirmsTemporaryExit = presented
                if !presented {
                    pendingTemporaryExit = nil
                    searchResultTarget = nil
                }
            }
        )) {
            Button(workspaceText("保留编辑", "Keep Editing"), role: .cancel) {
                pendingTemporaryExit = nil
                searchResultTarget = nil
            }
            .accessibilityIdentifier("mac.temporary.exit.keepEditing")
            Button(workspaceText("放弃并退出", "Discard & Leave"), role: .destructive) {
                confirmTemporaryExit()
            }
            .accessibilityIdentifier("mac.temporary.exit.discard")
        } message: {
            Text(workspaceText("临时聊天中的草稿不会自动保存到普通任务。保留编辑可留在当前对话继续输入；退出将丢弃这段未发送的草稿。",
                               "A temporary chat draft is never saved to a regular task automatically. Keep editing to stay here, or leave to discard the unsent draft."))
        }
    }

    private var workspacePanes: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let compact = width < 760
            let fullPanel = showsSpaceFiles || (showsTaskInspector && (compact || browserExpanded))
            let split = showsTaskInspector && !fullPanel
            let panelWidth = fullPanel ? width : (split ? clampedInspectorWidth(inspectorWidth - dividerTranslation, in: width) : 0)
            VStack(spacing: 0) {
                // The native window controls stay at the leading edge when the split collapses.
                header(leadingWindowInset: max(0, 84 - geometry.frame(in: .named("floe.workbench.window")).minX))
                Divider()
                HStack(spacing: 0) {
                    detail
                        .frame(width: max(0, width - panelWidth - (split ? 6 : 0)))
                        .frame(maxHeight: .infinity)
                        .clipped()
                        .environment(\.floeAmbientActive, ambientActive && !fullPanel)
                        .opacity(fullPanel ? 0 : 1)
                        .disabled(fullPanel)
                        .allowsHitTesting(!fullPanel)
                        .accessibilityHidden(fullPanel)
                    if split { inspectorDivider(in: width) }
                    inspectorPane
                        .frame(width: panelWidth)
                        .frame(maxHeight: .infinity)
                        .clipped()
                }
            }
            .frame(width: width, height: geometry.size.height)
            .background(FloeTheme.readingSurface)
            .onChange(of: compact, initial: true) { _, isCompact in compactDetail = isCompact }
        }
        #if FLOE_MAC_HOST_SMOKE
        .onChange(of: inspector == .files, initial: true) { _, shown in
            workspace.smokeInspectorShown = shown
        }
        .onChange(of: filesTakeDetail && showsTask, initial: true) { _, presented in
            workspace.smokeFilesTakeDetail = presented
        }
        #endif
    }

    private var inspectorPane: some View {
        ZStack {
            if filesVisible || openedFilesPane == filesPaneIdentity || workspace.hasPendingWorkspaceFileChanges {
                filesPane
            }
            if showsTask, let inspector { taskInspector(inspector) }
        }
    }

    @ViewBuilder
    private func taskInspector(_ panel: MacTaskInspector) -> some View {
        switch panel {
        case .files:
            EmptyView()
        case .browser(let owner):
            browserDetail(owner: owner, close: closeInspector)
        case .changes(let id):
            taskActivity(id, content: .changes)
        case .progress(let id):
            taskActivity(id, content: .progress)
        case .childAgents(let id):
            VStack(spacing: 0) {
                inspectorHeader(FloeTaskInspectorItem.childAgents.titleKey)
                MacChildTasksView(controller: workspace.childSubagents, conversationID: id, isInspector: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        case .terminal(let owner):
            if let currentTerminal, currentTerminal.taskID == owner {
                VStack(spacing: 0) {
                    inspectorHeader(FloeTaskInspectorItem.terminal.titleKey) {
                        if let currentConnections, currentConnections.id == owner {
                            Button(workspaceText("远程主机", "Remote Hosts"), systemImage: "network") {
                                remoteSheet = currentConnections
                            }
                            .accessibilityIdentifier("workspace.terminal.remoteHosts")
                        }
                    }
                    MacTaskTerminalInspector(owner: currentTerminal, connections: currentConnections?.owner, catalog: currentConnections?.catalog)
                        .id(owner)
                        .task { await currentConnections?.catalog.reload() }
                }
            }
        }
    }

    private func taskActivity(_ id: UUID, content: MacTaskActivityInspectorView.Content) -> some View {
        let title = content == .changes ? FloeTaskInspectorItem.changes.titleKey : FloeTaskInspectorItem.progress.titleKey
        let reader: MacTaskActivityArtifactReader?
        if content == .changes {
            reader = { receipt in try readTaskChange(receipt) }
        } else {
            reader = nil
        }
        return VStack(spacing: 0) {
            inspectorHeader(title) {
                if content == .changes, let owner = workspace.selectedConversationWorkspace,
                   workspace.selectedID == id, !workspace.isLoadingHistory {
                    MacTurnRecoveryButton(workspace: workspace, owner: owner, conversation: id)
                        .id(id)
                }
            }
            if workspace.selectedID == id, !workspace.isLoadingHistory {
                if content == .progress, let output = workspace.liveShellOutput(for: id).last {
                    MacLiveShellOutput(output: output, stop: workspace.stop)
                }
                MacTaskActivityInspectorView(
                    snapshot: .init(runs: workspace.transcriptRuns, events: workspace.transcriptEventsByRun),
                    content: content, artifactReader: reader
                )
                .id(inspector)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func inspectorHeader(_ title: LocalizedStringKey) -> some View {
        inspectorHeader(title) { EmptyView() }
    }

    private func inspectorHeader<Actions: View>(_ title: LocalizedStringKey, @ViewBuilder actions: () -> Actions) -> some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            actions()
            Button(action: closeInspector) { Image(systemName: "sidebar.trailing") }
                .accessibilityLabel(workspaceText("隐藏检查器", "Hide Inspector"))
        }.padding(10)
    }

    private func readTaskChange(_ receipt: ToolArtifactReference) throws -> Data? {
        let parts = receipt.relativePath.split(separator: "/")
        guard parts.count == 3, let runID = UUID(uuidString: String(parts[1])),
              workspace.transcriptRuns.contains(where: { $0.id == runID && $0.conversationID == workspace.selectedID }) else { return nil }
        return try FloeArtifactStore.verifiedData(receipt.relativePath, allowed: [.change], maxBytes: 512 * 1024,
                                                   expectedSHA256: receipt.sha256, root: workspace.runOutputArtifactRoot)
    }

    private func clampedInspectorWidth(_ requested: CGFloat, in width: CGFloat) -> CGFloat {
        min(max(requested, 280), min(520, width - 436))
    }

    private func inspectorDivider(in width: CGFloat) -> some View {
        Divider()
            .frame(width: 6)
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.set() }
                else { NSCursor.arrow.set() }
            }
            .gesture(
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .updating($dividerTranslation) { value, translation, _ in translation = value.translation.width }
                    .onEnded { value in
                        inspectorWidth = clampedInspectorWidth(inspectorWidth - value.translation.width, in: width)
                    }
            )
            .accessibilityHidden(true)
    }

    private var visibleFileOrigin: MacFileEditOrigin? {
        if showsSpaceFiles { return .space(spaceFilesRoot) }
        return visibleTaskOwner.map { .task($0, draft: workspace.selectedID == nil) }
    }

    private func registeredFileProject(_ root: WorkspaceRecord) -> Bool {
        let registered = workspace.workspaces.first { $0.id == root.id }
        return MacOfficeProjectGuard.matches(opened: root, expected: registered, current: registered)
    }

    private func taskStillBound(_ origin: MacFileEditOrigin, root: WorkspaceRecord) -> Bool {
        guard case .task(let id, _) = origin, workspace.scheduleMembership != nil,
              let members = workspace.projectTaskMembership,
              workspace.conversations.contains(where: { $0.id == id && $0.isVisibleInOrdinaryList }) else { return false }
        return origin.belongs(to: root, memberships: members.compactMap { $0.value.contains(id) ? $0.key : nil })
    }

    private var fileEditorParked: Bool {
        guard workspace.hasPendingWorkspaceFileChanges else { return false }
        guard filesVisible, let origin = retainedFileOrigin else { return true }
        let sameOrigin = origin.matches(task: visibleTaskOwner, space: showsSpaceFiles ? spaceFilesRoot : nil)
        guard let root = retainedFileRoot else {
            return !sameOrigin || !showsSpaceFiles || preferredFileRoot != nil || !origin.permits(spaceFilesRoot, project: nil)
        }
        guard let live = preferredFileRoot, root.id == live.id, root.kind == live.kind else { return true }
        if case .task(let id, let draft) = origin {
            if !sameOrigin && !showsSpaceFiles { return true }
            if !draft || workspace.selectedID == id || !sameOrigin {
                guard taskStillBound(origin, root: root) else { return true }
            }
        }
        if root.kind == .privateTask {
            return !sameOrigin || !currentTaskFileRootUsable || root.internalRelativePath != live.internalRelativePath
        }
        // The live project was checked by registeredTaskFileRoot or comes
        // directly from the Space picker. The original grant must still match.
        return !registeredFileProject(root)
    }

    private func returnToFileEditor(checkParent: () -> Bool) -> Bool {
        guard filesVisible, canSelectTask, workspace.hasPendingWorkspaceFileChanges,
              let origin = retainedFileOrigin else { return false }
        let project = retainedFileRoot.flatMap { $0.kind == .project ? $0.id : nil }
        if let root = retainedFileRoot, project != nil, !registeredFileProject(root) { return false }
        switch origin {
        case .space(let target):
            guard canSwitchSpaceRoot(to: target), checkParent() else { return false }
            selectSpaceRoot(target)
            return true
        case .task(let owner, let draft):
            guard let root = retainedFileRoot,
                  workspace.stagedAttachments.isEmpty || workspace.attachmentOwnerID == owner else { return false }
            if workspace.conversations.contains(where: { $0.id == owner }) {
                guard taskStillBound(origin, root: root), checkParent() else { return false }
                inspectTask(owner)
                guard destination == .conversation(owner), workspace.selectedID == owner else { return false }
            } else {
                guard draft, workspace.admittedDraftID != owner, !workspace.isTaskRunning(owner),
                      workspace.uncommittedDraftID == owner,
                      project != nil || origin.belongs(to: root, memberships: []), checkParent() else { return false }
                if workspace.selectedID != nil || workspace.selectedWorkspaceID != project {
                    performStartNewTask(in: project, recovering: owner)
                } else { destination = .newTask(project) }
                guard workspace.selectedID == nil, workspace.attachmentOwnerID == owner else { return false }
            }
            inspector = .files
            return true
        }
    }

    private var filesPane: some View {
        let selectionID = workspace.draftSelectionID
        let rootID = displayedFileRoot?.id
        let pane = filesPaneIdentity
        let originalRoot = displayedFileRoot
        let registration = workspace.workspaces.first { $0.kind == .project && $0.id == rootID }
        // A background round may refresh listings without replacing the local grant.
        let copyScopeCurrent: () -> Bool = {
            // retainedFileRoot protects an unsaved editor. It is not fresh write authority.
            guard filesVisible, !fileEditorParked, workspace.isReady, !workspace.isTerminating,
                  selectionID == workspace.draftSelectionID, pane == filesPaneIdentity else { return false }
            guard let originalRoot else {
                return showsSpaceFiles && preferredFileRoot == nil
                    && (spaceFilesRoot == .custom || spaceFilesRoot == .conversations)
            }
            guard let live = preferredFileRoot, live.id == originalRoot.id,
                  live.kind == originalRoot.kind, live.rootBookmark == originalRoot.rootBookmark,
                  live.internalRelativePath == originalRoot.internalRelativePath else { return false }
            if live.kind == .privateTask { return showsTask && currentTaskFileRootUsable }
            return MacOfficeProjectGuard.matches(opened: originalRoot, expected: registration,
                current: workspace.workspaces.first(where: { $0.id == live.id }))
        }
        return MacWorkspaceFilesView(
            insertInDraft: { text in
                guard !fileEditorParked, selectionID == workspace.draftSelectionID, rootID == displayedFileRoot?.id else { return }
                insertFileText(text)
            },
            canInsertInDraft: !fileEditorParked && canUseFileInTask,
            officeOwner: showsTask && currentTaskFileRootUsable && rootID == currentTaskFileRecord?.id
                ? workspace.selectedID : nil,
            officeReply: { owner in
                guard selectionID == workspace.draftSelectionID, workspace.selectedID == owner,
                      rootID == displayedFileRoot?.id, currentTaskFileRootUsable,
                      !workspace.isLoadingHistory, !workspace.isSending,
                      let reply = workspace.messages.last, reply.conversationID == owner, reply.role == "assistant"
                else { return nil }
                return reply.content
            },
            remembersRoot: remembersFileRoot && showsSpaceFiles,
            recoveryWorkspaceID: rootID,
            fixedRootBookmark: displayedFileRootBookmark,
            fixedRootURL: spaceFilesFixedURL,
            fixedPrivateWorkspace: displayedFileRoot?.kind == .privateTask ? displayedFileRoot : nil,
            privateTaskRootBase: workspace.personalTaskLeaseBase,
            managedConversationsRoot: workspace.defaultConversationsDirectory,
            recentlyDeletedDirectory: workspace.personalTaskLeaseBase.appendingPathComponent("RecentlyDeleted", isDirectory: true),
            workspaceRevision: workspace.workspaceRevision,
            taskAttachmentURLs: Set(workspace.stagedAttachments.map(\.url)),
            protectedDraftFiles: { draftStore.attachmentURLs.union(workspace.stagedAttachments.map(\.url)) },
            onFolderPicked: registerPickedFolder,
            onAttachmentsChanged: { files in
                guard !fileEditorParked, selectionID == workspace.draftSelectionID, rootID == displayedFileRoot?.id else { return }
                updateFileAttachments(files)
            },
            canChangeFiles: {
                !workspace.isTerminating && filesVisible && !fileEditorParked &&
                    selectionID == workspace.draftSelectionID && pane == filesPaneIdentity
            },
            officeRegistration: registration,
            officeScopeCurrent: { revision in revision == workspace.workspaceRevision && copyScopeCurrent() },
            copyScopeCurrent: copyScopeCurrent,
            draftSelectionID: selectionID,
            onPanelPresence: { instance, mounted in
                if mounted {
                    guard pane == filesPaneIdentity else { return }
                    mountedFilePanel = instance
                } else if mountedFilePanel == instance {
                    mountedFilePanel = nil
                }
            },
            isCurrentPanel: { instance in
                MacFilePanelGuard.accepts(instance, mounted: mountedFilePanel, samePane: pane == filesPaneIdentity,
                                          selection: selectionID, current: workspace.draftSelectionID)
            },
            onPendingChanges: { pending in
                guard workspace.hasPendingWorkspaceFileChanges != pending else { return }
                if pending { retainedFileRoot = displayedFileRoot }
                retainedFileOrigin = pending ? visibleFileOrigin : nil
                workspace.hasPendingWorkspaceFileChanges = pending
                if !pending { retainedFileRoot = filesVisible ? preferredFileRoot : nil }
            },
            layout: showsSpaceFiles ? .adaptive : .inspector,
            findRequest: fileFindRequest,
            rootFolderLabels: spaceRootFolderLabels,
            requiresTaskRoot: showsTask && (displayedFileRoot == nil || !currentTaskFileRootUsable),
            onChooseProject: chooseProjectForTask,
            parked: fileEditorParked,
            returnToEditor: { checkParent in
                guard pane == filesPaneIdentity, selectionID == workspace.draftSelectionID else { return false }
                return returnToFileEditor(checkParent: checkParent)
            }
        )
        .id(filesPaneIdentity)
        .opacity(filesVisible ? 1 : 0)
        .disabled(!filesVisible)
        .allowsHitTesting(filesVisible)
        .accessibilityHidden(!filesVisible)
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        sidebarNavigation.id("sidebar.navigation")
                        Divider().padding(.horizontal, 14)
                        sidebarHistory
                    }
                }
                #if FLOE_MAC_HOST_SMOKE
                .onReceive(NotificationCenter.default.publisher(for: Self.smokeRevealProjectRow)) { note in
                    guard note.object as? HostAgentWorkspace === workspace,
                          let id = note.userInfo?["project"] as? UUID else { return }
                    proxy.scrollTo(id, anchor: .top)
                }
                #endif
            }
            Divider()
            Button(action: openSettings) {
                Image(systemName: "gearshape")
                    .foregroundColor(theme?.accent(colorScheme))
                    .font(.system(size: 17))
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .help("more.settings")
            .accessibilityLabel("more.settings")
            .accessibilityIdentifier("sidebar.settings")
            #if FLOE_MAC_HOST_SMOKE
            .background(MacWorkbenchButtonFrameReader(marker: "sidebar.gear") { _ in })
            #endif
            .padding(.leading, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background { MacAmbientBackground() }
        .background { MacSidebarWash() }
        .background(FloeTheme.sidebarSurface)
    }

    private var sidebarNavigation: some View {
        VStack(spacing: 1) {
            sidebarLink(.newTask(nil), title: "workbench.new_task", icon: "square.and.pencil")
                .accessibilityIdentifier("sidebar.workbench.new_task")
                .disabled(!canSelectTask)
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { Self.smokeNewTaskFrame = $0 })
                #endif
            sidebarLink(.taskCenter, title: "app.floe_agent_app.task_center", icon: "checklist")
                .accessibilityIdentifier("workspace.taskCenter")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { Self.smokeTaskCenterFrame = $0 })
                #endif
            sidebarLink(.space(.files), title: "space.title", icon: "square.stack.3d.up")
                .accessibilityIdentifier("workspace.space")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { workspace.smokeSpaceFrame = $0 })
                #endif
            sidebarLink(.creative, title: "mac.creative.title", icon: "rectangle.and.pencil.and.ellipsis")
                .accessibilityIdentifier("workspace.creative")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { workspace.smokeCreativeFrame = $0 })
                #endif
        }
        .padding(8)
    }

    private var sidebarHistory: some View {
        LazyVStack(alignment: .leading, spacing: 1) {
            projectSidebar
            personalHistory
        }
        .padding(8)
    }

    @ViewBuilder
    private var projectSidebar: some View {
        HStack {
            sidebarHeading("workspace.title")
            Spacer(minLength: 4)
            Button(action: chooseProjectFolder) {
                Label("mac.workspace.addProject", systemImage: "plus")
                    .labelStyle(.iconOnly)
                    .macWorkspaceIconTarget()
            }
            .buttonStyle(.borderless)
            .help("mac.workspace.addProject")
            .accessibilityIdentifier("workspace.addProject")
            .disabled(!canChooseProject)
        }
        .padding(.trailing, 2)
        if workspace.projectTasksUnavailable {
            HStack {
                Text("mac.workspace.projectTasksUnavailable").foregroundStyle(.secondary)
                Button { Task { await workspace.retryProjectTasks() } } label: {
                    Text("host.chat.tryAgain")
                        .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
            }
            .font(.caption)
            .padding(.leading, 9)
        }
        ForEach(projects) { project in
            projectRow(project)
                .padding(.horizontal, 2)
                .disabled(!canSelectTask)
                #if FLOE_MAC_HOST_SMOKE
                .id(project.id)
                #endif
        }
    }

    private func projectRow(_ project: WorkspaceRecord) -> some View {
        let row = FloeWorkbenchProjectRow(
            workspaceID: project.id, name: project.name,
            isExpanded: Binding(
                get: { expandedWorkspaceIDs.contains(project.id) },
                set: { expanded in
                    if expanded { expandedWorkspaceIDs.insert(project.id) }
                    else { expandedWorkspaceIDs.remove(project.id) }
                }
            ),
            openWorkspace: { startNewTask(in: project.id) }
        ) {
            Button { startNewTask(in: project.id) } label: {
                Image(systemName: "plus")
                    .macWorkspaceIconTarget()
            }
            .buttonStyle(.borderless)
            .help(workspaceText("在\(project.name)新建任务", "New Task in \(project.name)"))
            .accessibilityLabel(workspaceText("在\(project.name)新建任务", "New Task in \(project.name)"))
            .accessibilityIdentifier("sidebar.workspace.new.\(project.id.uuidString)")
            #if FLOE_MAC_HOST_SMOKE
            .background(MacWorkbenchButtonFrameReader { frame in
                workspace.smokeProjectNewTaskFrames[project.id] = frame
            })
            #endif
        } content: {
            ForEach(workspace.sidebarHistory.projects[project.id] ?? []) {
                conversationSidebarRow($0)
            }
        }
        #if FLOE_MAC_HOST_SMOKE
        var instrumented = row
        instrumented.onDisclosureFrame = { frame in Self.smokeSidebarFrames["sidebar.workspace.disclosure." + project.id.uuidString] = frame }
        instrumented.onOpenFrame = { frame in workspace.smokeProjectNameFrames[project.id] = frame }
        return instrumented.contextMenu { projectActions(project) }
        #else
        return row.contextMenu { projectActions(project) }
        #endif
    }

    @ViewBuilder private func projectActions(_ project: WorkspaceRecord, includeBrowse: Bool = true) -> some View {
        Button("mac.workspace.projectTasks", systemImage: "checklist") { destination = .projectTasks(project.id) }
            .disabled(workspace.hasPendingWorkspaceFileChanges)
        if includeBrowse {
            Button("mac.workspace.browseFiles", systemImage: "folder") {
                selectSpaceRoot(.project(project.id))
            }
            .disabled(!canSwitchSpaceRoot(to: .project(project.id)))
        }
        Button("mac.workspace.revealProjectFolder", systemImage: "arrow.up.forward.app") { revealProjectFolder(project) }
        Button("workbench.new_task", systemImage: "square.and.pencil") { startNewTask(in: project.id) }
            .disabled(!canSelectTask)
        Divider()
        Button("mac.workspace.renameProject", systemImage: "pencil") {
            projectToRename = project
            projectName = project.name
            showProjectRename = true
        }
        .disabled(!workspace.isReady || workspace.isTerminating)
    }

    @ViewBuilder
    private var personalHistory: some View {
        if workspace.projectTaskMembership != nil || workspace.workspaces.isEmpty {
            let personal = workspace.sidebarHistory.personal
            if !personal.isEmpty {
                sidebarHeading("settings.all_workspaces_files_view.chat")
                ForEach(personal) { conversationSidebarRow($0) }
            }
        }
    }

    private func sidebarHeading(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.leading, 9)
            .padding(.vertical, 5)
            .accessibilityAddTraits(.isHeader)
    }

    private func conversationSidebarRow(_ conversation: ConversationRecord) -> some View {
        HStack(spacing: 2) {
            sidebarLink(.conversation(conversation.id), title: LocalizedStringKey(conversation.workbenchDisplayTitle),
                        icon: conversation.isPinned ? "pin" : "bubble.left", conversationTitle: conversation.workbenchDisplayTitle)
                .disabled(!canSelectTask && workspace.selectedID != conversation.id)
                .help(conversation.workbenchDisplayTitle)
            Menu {
                conversationActions(conversation)
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(.secondary)
                    .macWorkspaceIconTarget()
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel(workspaceText("\(conversation.workbenchDisplayTitle)的操作", "Actions for \(conversation.workbenchDisplayTitle)"))
            .help(workspaceText("任务操作", "Task Actions"))
            .accessibilityIdentifier("sidebar.task.actions.\(conversation.id.uuidString)")
            #if FLOE_MAC_HOST_SMOKE
            .background(MacWorkbenchButtonFrameReader { frame in
                Self.smokeSidebarFrames["sidebar.task.actions." + conversation.id.uuidString] = frame
            })
            #endif
        }
        .contextMenu { conversationActions(conversation) }
    }

    @ViewBuilder private func conversationActions(_ conversation: ConversationRecord) -> some View {
        let changing = !canSelectTask || workspace.isTaskRunning(conversation.id)
        if workspace.isTaskRunning(conversation.id) {
            Button("host.chat.stop", systemImage: "stop.circle") { workspace.stopTask(conversation.id) }
        }
        Button(LocalizedStringKey(conversation.isPinned ? "mac.workspace.unpin" : "mac.workspace.pin"),
               systemImage: conversation.isPinned ? "pin.slash" : "pin") {
            updateTask(id: conversation.id, change: .pin(!conversation.isPinned))
        }
        .disabled(changing)
        Button("mac.workspace.rename", systemImage: "pencil") {
            taskToRename = conversation
            taskTitle = conversation.title
            showRename = true
        }
        .disabled(changing)
        Button("mac.workspace.moveTask", systemImage: "folder") { chooseTaskWorkspace(conversation) }
            .disabled(changing)
        Button("mac.workspace.archiveTask", systemImage: "archivebox") {
            updateTask(id: conversation.id, change: .archive(true))
        }
        .disabled(changing)
        Button(workspaceText("删除任务…", "Delete Task…"), systemImage: "trash", role: .destructive) {
            confirmDelete(conversation)
        }
        .disabled(changing)
    }

    private func sidebarLink(_ route: MacWorkspaceDestination, title: LocalizedStringKey, icon: String,
                             conversationTitle: String? = nil) -> some View {
        sidebarLinkButton(route, primary: conversationTitle == nil) { highlighted in
            if let conversationTitle {
                Label { Text(verbatim: conversationTitle) } icon: { Image(systemName: icon) }
            } else {
                // A themed sidebar icon supplies its own accent. On a solid selected
                // row it must instead inherit the contrast color of the selection.
                if highlighted, theme != nil {
                    Label(title, systemImage: icon)
                } else {
                    FloeWorkbenchSidebarItem(title: title, systemImage: icon)
                }
            }
        }
    }

    private func sidebarLinkButton<Label: View>(_ route: MacWorkspaceDestination, primary: Bool,
                                                @ViewBuilder label: @escaping (Bool) -> Label) -> some View {
        let selected = destination == route || (route == .space(.files) && isInSpace)
        let highlighted = selected && primary
        let font: Font = if case .conversation = route { .callout } else { .body }
        return Button {
            if case .newTask(let projectID) = route { startNewTask(in: projectID) }
            else if case .conversation(let id) = route { openTask(id) }
            else { destination = route }
        } label: {
            HStack(spacing: 6) {
                label(highlighted)
                if route == .taskCenter, !workspace.deviceAttention.isEmpty {
                    let count = workspace.deviceAttention.count
                    Spacer(minLength: 0)
                    Text(String(count))
                        .font(.caption.monospacedDigit())
                        .padding(.horizontal, 6)
                        .background(.primary.opacity(0.12), in: Capsule())
                        .accessibilityLabel(workspaceText("设备任务待处理 \(count) 项", "Device tasks needing attention: \(count)"))
                        .accessibilityIdentifier("workspace.deviceAttention.count")
                }
                if case .conversation(let id) = route, workspace.isTaskRunning(id) {
                    Spacer(minLength: 0)
                    let approval = workspace.hasPendingApproval(in: id)
                    let question = workspace.isWaitingForAnswer(in: id)
                    Image(systemName: approval ? "hand.raised.fill" : (question ? "questionmark.bubble.fill" : "circle.fill"))
                        .font(.caption2)
                        .foregroundStyle(approval || question ? Color.orange : (theme?.accent(colorScheme) ?? .accentColor))
                        .accessibilityHidden(true)
                }
            }
            .labelStyle(MacWorkspaceLabelStyle(highlighted: highlighted, selected: selected,
                                               accent: theme?.accent(colorScheme)))
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .font(font.weight(selected ? .medium : .regular))
            .frame(minHeight: FloeTheme.minimumTarget)
            .background(selected && theme == nil ? Color.accentColor.opacity(highlighted ? 1 : 0.14) : Color.clear,
                        in: RoundedRectangle(cornerRadius: primary ? FloeTheme.minimumTarget / 2 : 6))
            .floeHolidaySelection(selected, solid: highlighted)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var canSelectTask: Bool {
        workspace.isReady && !workspace.isTerminating && !workspace.isAcceptingPlan
    }

    private var canEditVisibleDraft: Bool { canSelectTask && !workspace.isSending && !workspace.isLoadingHistory }

    private var projects: [WorkspaceRecord] { workspace.workspaces.filter { $0.kind == .project } }

    private var taskCenterProjectID: UUID? {
        if case .projectTasks(let id) = destination { return id }
        return nil
    }

    private var spaceProject: WorkspaceRecord? {
        if case .project(let id) = spaceFilesRoot { return projects.first { $0.id == id } }
        return nil
    }

    private var selectedTaskProject: WorkspaceRecord? {
        if workspace.selectedID != nil {
            let owner = workspace.selectedConversationWorkspace
            return owner?.kind == .project ? owner : nil
        }
        return projects.first { $0.id == workspace.selectedWorkspaceID }
    }

    /// The file workspace of the current task: the explicit project when the
    /// task is bound to one, otherwise the host-provided per-task workspace
    /// (every conversation, including the unsaved draft, owns one). Nil when
    /// the host cannot resolve the root; the task inspector then shows its
    /// unavailable state — never a saved or ad-hoc folder.
    private var currentTaskFileRecord: WorkspaceRecord? { workspace.fileWorkspaceForCurrentTask }

    // A discarded editor must not remount a cached, revoked registration.
    private var registeredTaskFileRoot: WorkspaceRecord? {
        guard let live = currentTaskFileRecord else { return nil }
        if live.kind == .project { return registeredFileProject(live) ? live : nil }
        guard let path = live.internalRelativePath,
              MacAgentWorkspaceTools.personalTaskID(relativePath: path) == visibleTaskOwner else { return nil }
        return live
    }

    private var preferredFileRoot: WorkspaceRecord? {
        switch destination {
        case .conversation(let id) where id == workspace.selectedID:
            guard workspace.conversations.contains(where: { $0.id == id && $0.isVisibleInOrdinaryList }) else { return nil }
            return registeredTaskFileRoot
        case .newTask where workspace.selectedID == nil:
            return registeredTaskFileRoot
        case .space(.files):
            return spaceProject
        default:
            return nil
        }
    }

    private var displayedFileRootBookmark: Data? {
        guard let record = displayedFileRoot, !record.rootBookmark.isEmpty else { return nil }
        return record.rootBookmark
    }

    /// The Space files default: the host's app-owned conversations directory,
    /// only while Space is the visible destination and no explicit project is
    /// selected. Task destinations always root at the per-task record.
    private var spaceFilesFixedURL: URL? {
        guard case .space(.files) = destination, case .conversations = spaceFilesRoot else { return nil }
        return workspace.defaultConversationsDirectory
    }

    /// Ownership labels for the immediate per-task folders of the default
    /// conversations root: real folder name (task UUID) → known conversation
    /// title. Space + default root only; project roots and task inspectors
    /// receive none, so nothing else is ever relabeled.
    private var spaceRootFolderLabels: [String: String] {
        guard case .space(.files) = destination, case .conversations = spaceFilesRoot else { return [:] }
        return workspace.conversations.reduce(into: [:]) { labels, conversation in
            labels[conversation.id.uuidString] = conversation.workbenchDisplayTitle
        }
    }

    /// Keep an editor mounted against its displayed scope until pending file
    /// work finishes. The new scope gets its own browser instance afterward.
    private var filesPaneIdentity: AnyHashable {
        if let record = displayedFileRoot {
            if record.kind == .project {
                return AnyHashable(MacProjectFilePane(id: record.id, created: record.createdAt,
                    bookmark: record.rootBookmark, target: AnyHashable(record.activeTarget)))
            }
            return AnyHashable(record.id)
        }
        if !workspace.hasPendingWorkspaceFileChanges && showsTask && filesVisible {
            return AnyHashable("unavailable-task-files")
        }
        return AnyHashable(spaceFilesRoot)
    }

    private var currentTaskFileRootUsable: Bool {
        guard let record = currentTaskFileRecord else { return false }
        return record.kind == .privateTask
            ? record.internalRelativePath != nil && record.isDisposableTaskWorkspace
            : !record.rootBookmark.isEmpty
    }

    private var canUseFileInTask: Bool {
        guard canEditVisibleDraft, !showsTask || destinationConversationID == workspace.selectedID else { return false }
        return currentTaskFileRootUsable && displayedFileRoot?.id == currentTaskFileRecord?.id
    }

    private var activeSpacePage: MacSpacePage? {
        if case .space(let page) = destination { return page }
        return nil
    }

    private var isInSpace: Bool {
        activeSpacePage != nil || (destination == .images && imageReturnDestination == .space(.toolbox))
    }

    private var showsSpaceFiles: Bool { activeSpacePage == .files }
    private var filesVisible: Bool { showsSpaceFiles || (showsTask && inspector == .files) }
    private var filesTakeDetail: Bool { showsSpaceFiles || (inspector == .files && inspectorTakesDetail) }
    private var showsTaskInspector: Bool { showsTask && inspector != nil }
    private var inspectorTakesDetail: Bool { showsTaskInspector && (compactDetail || browserExpanded) }
    private var browserVisible: Bool {
        if showsTask, case .browser = inspector { return true }
        return destination == .browser
    }

    private var showsTask: Bool {
        switch destination {
        case .newTask, .conversation: true
        default: false
        }
    }

    private var destinationConversationID: UUID? {
        if case .conversation(let id) = destination { return id }
        return nil
    }

    private var visibleTaskOwner: UUID? {
        switch destination {
        case .conversation(let id) where id == workspace.selectedID: id
        case .newTask where workspace.selectedID == nil: workspace.attachmentOwnerID
        default: nil
        }
    }

    private var recoverableDrafts: [(id: UUID, date: Date)] {
        var known = workspace.idsWithRuns
        known.formUnion(workspace.conversations.map(\.id))
        known.insert(workspace.uncommittedDraftID)
        return draftStore.uncommittedDrafts(excluding: known)
    }

    private var title: String {
        switch destination {
        case .newTask: String(localized: "mac.workspace.newTask")
        case .conversation(let id): workspace.conversations.first { $0.id == id }?.workbenchDisplayTitle
            ?? String(localized: "mac.workspace.untitledTask")
        case .projectTasks(let id): projects.first { $0.id == id }?.name ?? String(localized: "mac.workspace.taskCenter")
        case .space: String(localized: "space.title")
        case .creative: String(localized: "mac.creative.title")
        case .images: String(localized: "mac.settings.images")
        case .temporary: workspaceText("临时聊天", "Temporary Chat")
        case .browser: workspaceText("浏览器", "Browser")
        default: String(localized: "mac.workspace.taskCenter")
        }
    }

    private var titlebarDragArea: some View {
        Color.clear.contentShape(Rectangle()).gesture(WindowDragGesture())
            .accessibilityHidden(true)
    }

    private func sidebarToggle(show: Bool) -> some View {
        let label = show ? workspaceText("显示侧边栏", "Show Sidebar") : workspaceText("隐藏侧边栏", "Hide Sidebar")
        return Button {
            withAnimation { sidebarVisibility = show ? .all : .detailOnly }
        } label: {
            FloeWorkbenchControlIcon(systemImage: "sidebar.left")
                .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .help(label)
        .accessibilityIdentifier("workspace.sidebar.toggle")
        #if FLOE_MAC_HOST_SMOKE
        .background(MacWorkbenchButtonFrameReader(marker: show ? "sidebar.show" : "sidebar.hide") { _ in })
        #endif
    }

    private func header(leadingWindowInset: CGFloat) -> some View {
        HStack(spacing: 8) {
            if leadingWindowInset > 0 {
                sidebarToggle(show: true)
            }
            if destination == .images || inspectorTakesDetail {
                Button {
                    if destination == .images { destination = imageReturnDestination }
                    else { closeInspector() }
                } label: {
                    Label(LocalizedStringKey(showsTask ? "mac.workspace.backToTask" : "mac.workspace.back"),
                          systemImage: "chevron.left")
                        .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("workspace.detail.back")
            }
            if destination == .creative, let back = creativeReturnDestination {
                Button(action: { destination = back }) {
                    Label("mac.workspace.back", systemImage: "chevron.left")
                        .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                }
                .buttonStyle(.borderless)
                .accessibilityIdentifier("workspace.creative.return")
            }
            if let page = activeSpacePage {
                Picker("space.title", selection: Binding(get: { page }, set: { destination = .space($0) })) {
                    Text("mac.workspace.spaceFiles").tag(MacSpacePage.files)
                    Text("mac.workspace.toolbox").tag(MacSpacePage.toolbox)
                }
                .pickerStyle(.segmented)
                .controlSize(.large)
                .labelsHidden()
                .frame(width: 168)
                .accessibilityIdentifier("workspace.space.section")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { workspace.smokeSpacePickerFrame = $0 })
                #endif
                if showsSpaceFiles { spaceProjectControl }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).font(.headline).lineLimit(1)
                        .truncationMode(.tail)
                        .help(title)
                    if showsTask, !filesTakeDetail, destinationConversationID == workspace.selectedID,
                       let project = selectedTaskProject {
                        Text(verbatim: project.name)
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
            }
            Spacer(minLength: 0)
                .background { MacTitleScene().frame(height: 44) }
            headerActions
                .tint(theme?.accent(colorScheme))
        }
        .padding(.leading, leadingWindowInset > 0 ? leadingWindowInset : 16)
        .padding(.trailing, 12)
        .frame(minHeight: FloeTheme.minimumTarget + 8)
        .background { titlebarDragArea }
        .background { MacTitleWash() }
        .background(FloeTheme.sidebarSurface)
    }

    private var spaceProjectControl: some View {
        MacSpaceFilesRootPicker(
            projects: projects,
            root: spaceFilesRoot,
            defaultAvailable: workspace.defaultConversationsDirectory != nil,
            canAddProject: canChooseProject,
            canSwitch: canSwitchSpaceRoot,
            select: selectSpaceRoot,
            addProject: chooseProjectFolder
        ) { project in
            projectActions(project, includeBrowse: false)
        }
        #if FLOE_MAC_HOST_SMOKE
        .background(MacWorkbenchButtonFrameReader { Self.smokeSpaceProjectPickerFrame = $0 })
        #endif
    }

    /// Pending workspace-file edits may only move to the root that is
    /// already displayed; everything else would abandon unsaved work.
    private func canSwitchSpaceRoot(to target: MacSpaceFilesRoot) -> Bool {
        guard workspace.hasPendingWorkspaceFileChanges else { return true }
        let project = retainedFileRoot.flatMap { $0.kind == .project ? $0.id : nil }
        return retainedFileOrigin?.permits(target, project: project) == true
    }

    private var headerActions: some View {
        HStack(spacing: compactDetail ? 2 : 6) {
            if case .newTask = destination {
                Button { destination = .temporary } label: {
                    FloeWorkbenchControlIcon(systemImage: "bubble.left")
                        .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .disabled(!canSelectTask || workspace.composerProvider == nil)
                .accessibilityLabel(workspaceText("临时聊天", "Temporary Chat"))
                .help(workspaceText("临时聊天", "Temporary Chat"))
                .accessibilityIdentifier("home.temporary.toggle")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { Self.smokeTemporaryFrame = $0 })
                #endif
            }
            if activeSpacePage == .toolbox {
                Button(action: openImageWorkbench) {
                    Label("mac.settings.images", systemImage: "photo.badge.plus")
                        .frame(minHeight: FloeTheme.minimumTarget).contentShape(Rectangle())
                }
                .accessibilityIdentifier("workspace.toolbox.images")
            }
            if showsSpaceFiles {
                Button(workspaceText("画布", "Canvas"), systemImage: "rectangle.and.pencil.and.ellipsis") {
                    destination = .creative
                }
                .accessibilityIdentifier("workspace.space.canvas")
            }
            if workspace.isSending {
                if showsTask {
                    activeTaskStatus
                } else {
                    Button {
                        destination = workspace.selectedID.map(MacWorkspaceDestination.conversation)
                            ?? .newTask(workspace.selectedWorkspaceID)
                    } label: {
                        activeTaskStatus
                    }
                    .help("mac.workspace.returnToActiveTask")
                    .accessibilityLabel("mac.workspace.returnToActiveTask")
                    .accessibilityIdentifier("workspace.returnToActiveTask")
                }
            }
            if !workspace.backgroundTaskIDs.isEmpty {
                Menu {
                    let items = workspace.backgroundTaskIDs.map { id in
                        (id, workspace.conversations.first { $0.id == id }?.workbenchDisplayTitle
                            ?? String(localized: "mac.workspace.untitledTask"))
                    }
                    let prefixes = workspace.taskSwitchPrefixes(extra: items,
                        noProject: workspaceText("无项目", "No Project"))
                    ForEach(items, id: \.0) { item in
                        Button((prefixes[item.0] ?? "") + item.1) { openTask(item.0) }
                    }
                } label: {
                    Label("mac.workspace.backgroundTasks", systemImage: "square.stack")
                        .labelStyle(.iconOnly)
                        .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("mac.workspace.backgroundTasks")
            }
            if case .newTask(let projectID) = destination, !filesTakeDetail {
                let drafts = recoverableDrafts
                if !drafts.isEmpty {
                    let label = workspaceText("恢复未发送草稿", "Recover Unsent Draft")
                    Menu {
                        ForEach(drafts, id: \.id) { draft in
                            Button(draft.date.formatted(date: .abbreviated, time: .standard)) {
                                startNewTask(in: projectID, recovering: draft.id)
                            }
                        }
                    } label: {
                        FloeWorkbenchControlIcon(systemImage: "doc.badge.clock")
                            .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .accessibilityLabel(label)
                    .help(label)
                }
            }
            if showsTask && !inspectorTakesDetail {
                Menu {
                    ForEach(FloeTaskInspectorItem.allCases) { item in
                        if destinationConversationID != nil || [.workspaceFiles, .browser, .terminal].contains(item) {
                            Button(item.titleKey, systemImage: item.icon) { openInspector(item) }
                                .disabled(item == .terminal && !currentTaskFileRootUsable)
                                .accessibilityIdentifier(inspectorEntryID(item))
                        }
                    }
                    if workspace.goal != nil {
                        Button("mac.agent.editGoal", systemImage: "target") {
                            workspace.goalBuilderRequest = UUID()
                        }
                        .disabled(!canSelectTask || destinationConversationID != workspace.selectedID || workspace.isChangingSelectedGoal)
                        .accessibilityIdentifier("workspace.task.editGoal")
                    }
                    if let id = destinationConversationID {
                        Button(workspaceText("定时任务", "Scheduled Tasks"), systemImage: "calendar.badge.clock") {
                            let project = workspace.selectedConversationWorkspace.flatMap { $0.kind == .project ? $0.id : nil }
                            taskSchedule = MacTaskSchedulePresentation(id: id, projectID: project)
                        }
                        .accessibilityIdentifier("workspace.task.schedules")
                    }
                    if showsTaskInspector {
                        Divider()
                        Button(workspaceText("隐藏检查器", "Hide Inspector"), systemImage: "sidebar.trailing", action: closeInspector)
                    }
                } label: {
                    FloeWorkbenchControlIcon(systemImage: "sidebar.trailing")
                        .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .help(workspaceText("任务检查器", "Task Inspector"))
                .accessibilityLabel(workspaceText("任务检查器", "Task Inspector"))
                .accessibilityIdentifier("workspace.inspector.menu")
            }
            if let id = destinationConversationID, !inspectorTakesDetail, workspace.hasContextWindow(for: id) {
                MacContextUsageView(workspace: workspace, conversationID: id)
            }
            if case .conversation = destination, !inspectorTakesDetail {
                Button(action: findInActiveView) {
                    FloeWorkbenchControlIcon(systemImage: "magnifyingglass")
                        .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .help("mac.workspace.findConversation")
                .accessibilityLabel("mac.workspace.findConversation")
                .disabled(workspace.isLoadingHistory || destinationConversationID != workspace.selectedID)
                Menu {
                    Button(workspaceText("完整任务（含工具记录）", "Full Task with Tool Records"), systemImage: "doc.badge.gearshape") {
                        exportConversation(.structured)
                    }
                    Button(workspaceText("对话文本", "Conversation Text"), systemImage: "doc.plaintext") {
                        exportConversation(.plainText)
                    }
                    Button(workspaceText("对话 Markdown", "Conversation Markdown"), systemImage: "doc.richtext") {
                        exportConversation(.markdown)
                    }
                } label: {
                    FloeWorkbenchControlIcon(systemImage: "square.and.arrow.up")
                        .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                        .contentShape(Rectangle())
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .fixedSize()
                .accessibilityIdentifier("workspace.conversation.export")
                .help("mac.workspace.exportChat")
                .accessibilityLabel("mac.workspace.exportChat")
                .disabled(!canSelectTask || isExportingConversation || workspace.isLoadingHistory || workspace.isSending
                          || destinationConversationID != workspace.selectedID)
            }
        }
        .buttonStyle(.borderless)
    }

    private var activeTaskStatus: some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.small).accessibilityHidden(true)
            Text(runStatusTitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
    }

    private var runStatusTitle: LocalizedStringKey {
        if workspace.isStopping || workspace.runPhase == .cancelling {
            return "mac.workspace.runStopping"
        }
        if workspace.pendingApproval != nil { return "mac.agent.waitingForApproval" }
        if workspace.isReviewingApproval { return "mac.permissions.reviewing" }
        if workspace.runPhase == nil { return "mac.workspace.runPreparing" }
        return "mac.workspace.inspector.running"
    }

    private var currentToolImageWorkspace: MacToolImageWorkspace? {
        guard let conversation = destinationConversationID, conversation == workspace.selectedID,
              let owner = workspace.selectedConversationWorkspace else { return nil }
        return .init(conversationID: conversation, workspace: owner, privateTaskRootBase: workspace.personalTaskLeaseBase)
    }

    @ViewBuilder private var detail: some View {
        switch destination {
        case .newTask, .conversation:
            // Mount the task only when its messages, model, policy and pending
            // questions belong to the same completed selection. Avoid laying
            // out an empty composer followed by the full transcript.
            // Show the real streaming row immediately, without reusing the
            // previous owner's editor, file root, policy or approval controls.
            // Search and restored reading positions always take priority.
            if let id = destinationConversationID, searchResultTarget == nil,
               conversationFindRequest == nil, workspace.canShowLiveTail(for: id) {
                MacThreadTranscript.LiveAnswer(workspace: workspace, owner: id, resuming: true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .padding(16)
                    .id(id)
                    .allowsHitTesting(false)
            } else if !workspace.isReady || (destinationConversationID == workspace.selectedID &&
                (!workspace.isLoadingHistory || workspace.previewSelection == workspace.draftSelectionID)) {
                let draftOwner = destinationConversationID ?? workspace.attachmentOwnerID
                VStack(spacing: 0) {
                    if draftStore.exceedsCapacity(draftOwner) {
                        ErrorEventView(message: MacComposerInputText.t(
                            "草稿总量超过 32 MiB。这条草稿的最新修改仅保留在内存中。请缩短正文或清理其他草稿，腾出空间后会自动重试。",
                            "Drafts exceed 32 MiB. The latest changes to this draft are in memory only. Shorten it or clear other drafts to retry automatically."))
                            .padding(.horizontal)
                    } else if draftStore.hasArchiveError {
                        let language = Locale.preferredLanguages.first ?? "en"
                        ErrorEventView(message: language.hasPrefix("zh") ? "草稿保存失败。" : "The draft could not be saved.")
                            .padding(.horizontal)
                    }
                    if draftStore.hasQuarantinedDraft(draftOwner) {
                        ErrorEventView(message: MacComposerInputText.t(
                            "这条草稿损坏，原文件已另存。你可以继续编辑新草稿。",
                            "This draft was damaged. A backup was saved. You can continue with a new draft."))
                            .padding(.horizontal)
                    }
                    HostAgentWorkspaceView(workspace: workspace, workspaceDraft: draftStore.editor(for: draftOwner),
                                           captureDraftCommit: { draftStore.captureSendCommit(for: draftOwner) },
                                           openModelSettings: openModelSettings, openPermissionSettings: openPermissionSettings,
                                           openFiles: { inspector = .files }, openTaskPermissions: {
                                               taskPermissions = .init(id: workspace.draftSelectionID, isDraft: destinationConversationID == nil)
                                           },
                                           openImageWorkbench: openImageWorkbench,
                                           findRequest: conversationFindRequest,
                                           findConversationID: destinationConversationID,
                                           requestedMessageID: searchResultTarget?.conversation == destinationConversationID ? searchResultTarget?.message : nil,
                                           didHandleSearchResult: { conversation, message in
                                                if searchResultTarget?.conversation == conversation, searchResultTarget?.message == message {
                                                    searchResultTarget = nil
                                                }
                                            })
                        .onQueueEdit { input, selection in
                            guard editingQueuedInput == nil, destinationConversationID == input.conversationID,
                                  selection == workspace.draftSelectionID else { return }
                            guard let edit = workspace.beginQueueEdit(input, selection: selection) else {
                                workspace.notice = String(localized: "mac.agent.queueUnavailable")
                                return
                            }
                            editingQueuedInput = edit
                        }
                        .id(destinationConversationID ?? workspace.attachmentOwnerID)
                        .environment(\.macToolImageWorkspace, currentToolImageWorkspace)
                        .environment(\.macStartSourceDraft, { owner, link in
                            guard canSelectTask, workspace.selectedID == owner, destinationConversationID == owner,
                                  !workspace.hasPendingWorkspaceFileChanges else { return }
                            let id = UUID()
                            performStartNewTask(in: nil, recovering: id)
                            guard workspace.selectedID == nil, workspace.uncommittedDraftID == id else { return }
                            draftStore.setText(link.url.absoluteString + "\n", for: id)
                        })
                        .environment(\.openURL, OpenURLAction { url in
                            // Chat content is untrusted model output. http(s)
                            // links open inside the guarded workbench browser;
                            // only explicit safe system schemes keep system
                            // behavior; every other scheme (file, custom,
                            // credential-bearing) is discarded.
                            if MacBrowserAddress.allows(url) {
                                openInWorkbenchBrowser(url)
                                return .handled
                            }
                            if let scheme = url.scheme?.lowercased(), scheme == "mailto" || scheme == "tel" {
                                return .systemAction
                            }
                            return .handled
                        })
                }
            } else {
                // Fast switches must clear the old owner immediately, but a
                // native spinner mounted for one frame needlessly relays layout.
                Color.clear.overlay {
                    if workspace.previewSelection == workspace.draftSelectionID {
                        ProgressView("host.chat.opening")
                    }
                }
                    .task(id: workspace.draftSelectionID) {
                        let token = workspace.draftSelectionID
                        do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                        workspace.revealLoadingTranscript(selection: token)
                    }
            }
        case .temporary:
            MacTemporaryChatView(model: temporaryChat, provider: workspace.composerProvider, search: workspace.webSearch.access,
                                 save: workspace.keepTemporaryConversation,
                                 didKeep: { id in
                                     guard destination == .temporary else { return }
                                     if !temporaryChat.draft.isEmpty { draftStore.setText(temporaryChat.draft, for: id) }
                                     // Explicit Keep intentionally hands the draft
                                     // to the newly saved conversation.
                                     withTemporaryExitAllowed { destination = .conversation(id) }
                                 },
                                 onExit: { startNewTask(in: workspace.selectedWorkspaceID) })
        case .browser:
            browserDetail(owner: nil, close: returnFromWorkbenchBrowser)
        case .space(.toolbox):
            MacWorkspaceToolboxView(findRequest: toolboxFindRequest, openToolbox: openToolbox)
        case .space(.files): EmptyView()
        case .creative:
            creativeContent(saveCreativeResultToTask)
                #if FLOE_MAC_HOST_SMOKE
                .onAppear { workspace.smokeCreativeMounted = true }
                .onDisappear { workspace.smokeCreativeMounted = false }
                #endif
        case .images:
            imageWorkbench
        default:
            MacWorkspaceTaskCenter(workspace: workspace, projectID: taskCenterProjectID, findRequest: taskCenterFindRequest,
                                   onOpen: { inspectTask($0, allowPendingRegistration: true) },
                                   onReviewSchedule: reviewScheduleTask,
                                   onNew: { startNewTask(in: taskCenterProjectID) },
                                   onArchive: { updateTask(id: $0, change: .archive($1)) },
                                   onMove: chooseTaskWorkspace, onDelete: confirmDelete,
                                   didDeleteArchived: { draftStore.clear(for: $0) },
                                   onDeletedTask: { id in await cleanupDeletedTask(id) },
                                   onOpenMatch: { conversation, message in
                                       inspectTask(conversation, message: message)
                                   }, didArchiveTask: { id in Task { await taskDidLeaveHistory(id) } })
                .id(taskCenterProjectID)
        }
    }

    private var imageWorkbench: AnyView {
        switch imageReturnDestination {
        case .newTask, .conversation:
            imageContent { url in attachGeneratedImage(url) }
        default:
            imageContent(nil)
        }
    }

    private var saveCreativeResultToTask: ((URL) async -> Bool)? {
        guard let target = creativeTaskBinding else { return nil }
        return { source in
            guard destination == .creative, creativeTaskBinding?.owner == target.owner,
                  creativeTaskBinding?.workspace == target.workspace else { return false }
            let saved = await workspace.saveGeneratedMedia(source, owner: target.owner, workspaceID: target.workspace)
            if saved, destination == .creative, workspace.attachmentOwnerID == target.owner,
               let back = creativeReturnDestination {
                destination = back
                inspector = .files
            }
            return saved
        }
    }

    private func browserDetail(owner: UUID?, close: @escaping () -> Void) -> some View {
        // The page representable returns the session's existing WKWebView, so
        // the owner identity forces a remount when the binding changes; this
        // is what keeps a task's page from lingering under another owner.
        let toggleExpansion: (() -> Void)? = owner != nil && !compactDetail ? { browserExpanded.toggle() } : nil
        return browserWorkbench.makeWorkbenchView(
            owner: owner,
            onReturn: close,
            onOpenExternal: { NSWorkspace.shared.open($0) },
            expanded: browserExpanded,
            onToggleExpansion: toggleExpansion
        )
        .id(owner)
    }

    private func startNewTask() {
        startNewTask(in: nil)
    }

    private func startNewTask(in projectID: UUID?, recovering draftID: UUID? = nil) {
        if interceptsTemporaryExit {
            pendingTemporaryExit = .newTask(projectID)
            confirmsTemporaryExit = true
            return
        }
        performStartNewTask(in: projectID, recovering: draftID)
    }

    private func performStartNewTask(in projectID: UUID?, recovering draftID: UUID? = nil) {
        guard workspace.selectNewDraft(in: projectID, recovering: draftID) else { return }
        userNavigated = true
        if let projectID { expandedWorkspaceIDs.insert(projectID) }
        inspector = nil
        destination = .newTask(projectID)
    }

    private var canChooseProject: Bool {
        workspace.isReady && !workspace.isTerminating && !addingProject && !workspace.hasPendingWorkspaceFileChanges
    }

    private func selectSpaceRoot(_ root: MacSpaceFilesRoot) {
        guard canSwitchSpaceRoot(to: root) else { return }
        spaceFilesRoot = root
        if remembersFileRoot { spaceFilesRootRaw = root.persistedToken }
        destination = .space(.files)
    }

    private func revealProjectFolder(_ project: WorkspaceRecord) {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: project.rootBookmark,
                                 options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale), !stale else {
            showProjectFolderError = true
            return
        }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
            showProjectFolderError = true
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func chooseProjectForTask() {
        chooseProjectFolder(forTask: true)
    }

    private func chooseProjectFolder() {
        chooseProjectFolder(forTask: false)
    }

    private func chooseProjectFolder(forTask: Bool) {
        guard canChooseProject, let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "mac.workspace.addProjectAction")
        let selection = workspace.draftSelectionID
        let route = destination
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let folder = panel.url, route == destination,
                  !forTask || (workspace.draftSelectionID == selection && canEditVisibleDraft) else { return }
            registerProject(folder, openInSpace: !forTask)
        }
    }

    private func registerPickedFolder(_ folder: URL) {
        if showsSpaceFiles { registerProject(folder, openInSpace: true) }
        else if case .newTask = destination { registerProject(folder, openInSpace: false) }
    }

    private func registerProject(_ folder: URL, openInSpace: Bool) {
        guard canChooseProject else { return }
        let startingDestination = destination
        let startingSpaceRoot = spaceFilesRoot
        let startingDraftProjectID = workspace.selectedWorkspaceID
        let startingSelection = workspace.draftSelectionID
        addingProject = true
        Task {
            defer { addingProject = false }
            let root = folder.resolvingSymlinksInPath().standardizedFileURL
            guard let project = await workspace.addWorkspace(name: root.lastPathComponent, rootURL: root,
                                                             selectForNewTask: false) else {
                showProjectError = true
                return
            }
            expandedWorkspaceIDs.insert(project.id)
            guard destination == startingDestination, openInSpace || workspace.draftSelectionID == startingSelection else { return }
            if openInSpace, startingSpaceRoot == spaceFilesRoot {
                selectSpaceRoot(.project(project.id))
            } else if !openInSpace, case .newTask = destination, workspace.selectedID == nil,
                      startingDraftProjectID == workspace.selectedWorkspaceID {
                workspace.selectWorkspace(project.id)
            } else if !openInSpace, case .conversation(let id) = destination, workspace.selectedID == id, canEditVisibleDraft {
                if !(await workspace.moveTask(id, to: project.id)) { showMoveError = true }
            }
        }
    }

    private func openImageWorkbench() {
        guard let destination, destination != .images else { return }
        imageReturnDestination = destination
        self.destination = .images
    }

    /// In-app route for http(s) links tapped in chat. The shared scheme guard
    /// is the single authority here; unsafe URLs never reach this method
    /// because the chat openURL action discards them first.
    private func openInWorkbenchBrowser(_ url: URL) {
        guard MacBrowserAddress.allows(url) else { return }
        if let owner = visibleTaskOwner {
            browserWorkbench.openTaskURL(url, owner: owner)
            inspector = .browser(owner)
        } else if !showsTask {
            browserWorkbench.generalBrowser().open(url)
            showGeneralBrowser()
        }
    }

    private func showWorkbenchBrowser() {
        if let owner = visibleTaskOwner {
            browserWorkbench.taskSession(for: owner)
            inspector = .browser(owner)
        } else if !showsTask {
            showGeneralBrowser()
        }
    }

    private func showGeneralBrowser() {
        guard destination != .browser else { return }
        browserReturnDestination = destination
        destination = .browser
    }

    private func returnFromWorkbenchBrowser() {
        if case .browser = inspector {
            closeInspector()
        } else if destination == .browser {
            destination = browserReturnDestination ?? .taskCenter
            browserReturnDestination = nil
        }
    }

    private func attachGeneratedImage(_ url: URL) -> Bool {
        guard destination == .images, canEditVisibleDraft else { return false }
        switch imageReturnDestination {
        case .newTask:
            guard workspace.selectedID == nil else { return false }
        case .conversation(let id):
            guard workspace.selectedID == id else { return false }
        default:
            return false
        }
        guard !workspace.stageAttachments([url]).isEmpty else { return false }
        destination = imageReturnDestination
        return true
    }

    private func focusTaskSearch() {
        guard workspace.isReady, !workspace.isTerminating, !showsTaskSearch else { return }
        showsTaskSearch = true
        #if FLOE_MAC_HOST_SMOKE
        workspace.smokeTaskFindInvocations += 1
        #endif
    }

    private var taskSearchButton: some View {
        Button(action: focusTaskSearch) {
            FloeWorkbenchControlIcon(systemImage: "magnifyingglass")
                .macWorkspaceIconTarget()
        }
        .buttonStyle(.plain)
        .disabled(!workspace.isReady)
        .accessibilityLabel("mac.workspace.findTask")
        .help("mac.workspace.findTask")
        .accessibilityIdentifier("workspace.taskSearch.open")
        #if FLOE_MAC_HOST_SMOKE
        .background(MacWorkbenchButtonFrameReader { Self.smokeTaskSearchFrame = $0 })
        #endif
    }

    private var taskSearchSheet: some View {
        VStack(spacing: 0) {
            HStack {
                Text("chat.search.prompt").font(.headline)
                Spacer()
                Button("action.done") { showsTaskSearch = false }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("globalSearch.done")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            FloeConversationSearchList { query in
                let hits = try await workspace.taskContentMatches(query, archived: false)
                let prefixes = workspace.taskSwitchPrefixes(extra: hits.map { ($0.conversationID, $0.conversationTitle) },
                    noProject: workspaceText("无项目", "No Project"))
                return MacTaskSwitchNames.display(hits, prefixes: prefixes)
            } openMatch: { hit in
                guard canSelectTask || workspace.selectedID == hit.conversationID else { return }
                showsTaskSearch = false
                inspectTask(hit.conversationID, message: hit.messageID)
            }
            .listStyle(.inset)
        }
        .frame(minWidth: 460, idealWidth: 560, minHeight: 320, idealHeight: 420)
        #if FLOE_MAC_HOST_SMOKE
        .onAppear { workspace.smokeTaskSearchMounted = true }
        .onDisappear { workspace.smokeTaskSearchMounted = false }
        #endif
    }

    private func toggleInspector() {
        guard showsTask else { return }
        if inspector == .files { closeInspector() }
        else { inspector = .files }
    }

    private func closeInspector() {
        inspector = nil
        currentTerminal = nil
        currentConnections = nil
        remoteSheet = nil
        fileFindRequest = nil
    }

    private func findInActiveView() {
        if filesTakeDetail {
            fileFindRequest = UUID()
        } else if destination == .taskCenter || taskCenterProjectID != nil {
            taskCenterFindRequest = UUID()
        } else if activeSpacePage == .toolbox {
            toolboxFindRequest = UUID()
        } else if case .conversation(let id) = destination, id == workspace.selectedID {
            conversationFindRequest = UUID()
        } else {
            focusTaskSearch()
        }
    }

    private func insertFileText(_ text: String) {
        guard canUseFileInTask, filesVisible else { return }
        let id = workspace.selectedID
        let storageID = id ?? workspace.uncommittedDraftID
        let current = draftStore.text(for: storageID)
        draftStore.setText(current.isEmpty ? text : current + "\n\n" + text, for: storageID)
        if !showsTask { destination = id.map(MacWorkspaceDestination.conversation) ?? .newTask(workspace.selectedWorkspaceID) }
    }

    private func updateFileAttachments(_ files: [URL]) {
        guard canUseFileInTask else { return }
        let wanted = Set(files)
        let alreadyStaged = Set(workspace.stagedAttachments.map(\.url))
        for draft in workspace.stagedAttachments where !wanted.contains(draft.url) {
            workspace.unstageAttachment(draft.id)
        }
        let additions = files.filter { !alreadyStaged.contains($0) }
        let staged = workspace.stageAttachments(additions)
        if staged.count < additions.count {
            workspace.notice = String(localized: "mac.workspace.attachFailed")
        }
        if !showsTask && !additions.isEmpty {
            destination = workspace.selectedID.map(MacWorkspaceDestination.conversation) ?? .newTask(workspace.selectedWorkspaceID)
        }
    }

    private func reviewScheduleTask(_ id: UUID) -> Bool {
        // Never defer this tap through a temporary-exit prompt or a second
        // ordinary selection. The proof only applies to the current click.
        guard destination != .temporary, canSelectTask else { return false }
        workspace.navigate(to: id, recoverSafePoint: false)
        guard workspace.selectedID == id else { return false }
        userNavigated = true
        searchResultTarget = nil
        destination = .conversation(id)
        return true
    }

    private func openSource(_ hit: MacSourceResult, selection: UUID) {
        guard selection == workspace.draftSelectionID, canSelectTask,
              workspace.sourceLibrary?.isCurrent(hit) == true,
              let task = hit.conversationID, let message = hit.messageID,
              workspace.conversations.contains(where: { $0.id == task && $0.isVisibleInOrdinaryList }) else { return }
        if interceptsTemporaryExit {
            pendingTemporaryExit = .source(hit, selection: selection)
            confirmsTemporaryExit = true
            return
        }
        // Looking up evidence must not resume an interrupted operation.
        workspace.navigate(to: task, recoverSafePoint: false)
        guard workspace.selectedID == task else { return }
        userNavigated = true
        searchResultTarget = (task, message)
        destination = .conversation(task)
    }

    private func inspectTask(_ id: UUID, message: UUID? = nil, allowPendingRegistration: Bool = false) {
        let visible = workspace.conversations.first { $0.id == id }?.isVisibleInOrdinaryList
        guard canSelectTask, MacTaskInspection.canView(visible: visible,
            allowPendingRegistration: allowPendingRegistration, running: workspace.isTaskRunning(id)) else { return }
        if interceptsTemporaryExit {
            guard pendingTemporaryExit == nil else { return }
            pendingTemporaryExit = .inspect(id, message: message, selection: workspace.draftSelectionID,
                                            allowPendingRegistration: allowPendingRegistration)
            confirmsTemporaryExit = true
            return
        }
        // Keep this separate from ordinary sidebar selection. Never set the
        // destination first: its async selection fallback enables recovery.
        workspace.navigate(to: id, recoverSafePoint: false)
        guard workspace.selectedID == id else { return }
        userNavigated = true
        searchResultTarget = message.map { (id, $0) }
        destination = .conversation(id)
    }

    private func openTask(_ id: UUID) {
        guard canSelectTask || workspace.selectedID == id else { return }
        if interceptsTemporaryExit {
            pendingTemporaryExit = .openTask(id)
            confirmsTemporaryExit = true
            return
        }
        performOpenTask(id)
    }

    private func performOpenTask(_ id: UUID) {
        guard canSelectTask || workspace.selectedID == id else { return }
        userNavigated = true
        workspace.navigate(to: id)
        destination = .conversation(id)
    }

    private func confirmTemporaryExit() {
        let pending = pendingTemporaryExit
        pendingTemporaryExit = nil
        // The destination setter discards the RAM-only temporary session
        // (including its draft) only once the exit actually runs.
        withTemporaryExitAllowed {
            switch pending {
            case .destination(let target):
                destination = target
            case .newTask(let projectID):
                performStartNewTask(in: projectID)
            case .openTask(let id):
                performOpenTask(id)
            case .inspect(let id, let message, let selection, let allowPendingRegistration):
                guard destination == .temporary, workspace.draftSelectionID == selection else { return }
                inspectTask(id, message: message, allowPendingRegistration: allowPendingRegistration)
            case .source(let hit, let selection):
                openSource(hit, selection: selection)
            case nil:
                break
            }
        }
    }

    private func withTemporaryExitAllowed(_ body: () -> Void) {
        allowsTemporaryExit = true
        defer { allowsTemporaryExit = false }
        body()
    }

    private func openNotifiedTask() {
        guard workspace.isReady, let id = workspace.notificationTaskID else { return }
        workspace.notificationTaskID = nil
        inspectTask(id)
    }

    private func openInspector(_ item: FloeTaskInspectorItem) {
        switch item {
        case .workspaceFiles: inspector = .files
        case .browser: showWorkbenchBrowser()
        case .terminal: showTaskTerminal()
        case .changes: inspector = destinationConversationID.map(MacTaskInspector.changes)
        case .childAgents: inspector = destinationConversationID.map(MacTaskInspector.childAgents)
        case .progress: inspector = destinationConversationID.map(MacTaskInspector.progress)
        }
    }

    private func inspectorEntryID(_ item: FloeTaskInspectorItem) -> String {
        switch item {
        case .workspaceFiles: "workspace.files.open"
        case .browser: "workspace.browser.open"
        case .terminal: "workspace.terminal.open"
        default: "thread.inspector.open.\(item.rawValue)"
        }
    }

    private func showTaskTerminal() {
        guard let id = visibleTaskOwner, let root = currentTaskFileRecord else { return }
        do {
            guard let owner = try openTerminal(id, root) else { return }
            currentTerminal = owner
            currentConnections = workspace.selectedTaskPolicy?.remoteExecutionAllowed == false ? nil : openConnections(owner)
            inspector = .terminal(id)
        } catch { showTerminalError = true }
    }

    private func updateTask(id: UUID, change: FloeMacSelfRuntime.ConversationMetadataChange) {
        Task {
            let saved = await workspace.changeConversationMetadata(id: id, change: change)
            if !saved {
                showMetadataError = true
            } else {
                switch change {
                case .delete:
                    await cleanupDeletedTask(id)
                case .archive(true):
                    await taskDidLeaveHistory(id)
                default:
                    break
                }
            }
        }
    }

    /// Shared post-delete cleanup for single-row and bulk deletion: clears
    /// the durable draft and browser owner, closes a matching browser
    /// inspector, then reconciles selection/navigation if the deleted task
    /// was the one open in the detail column.
    private func cleanupDeletedTask(_ id: UUID) async {
        draftStore.clear(for: id)
        browserWorkbench.discard(owner: id)
        if inspector == .browser(id) { closeInspector() }
        if browserReturnDestination == .conversation(id) {
            browserReturnDestination = nil
        }
        await taskDidLeaveHistory(id)
    }

    private func taskDidLeaveHistory(_ id: UUID) async {
        if remembersFileRoot, lastConversation == id.uuidString { lastConversation = "" }
        if workspace.selectedID == id {
            workspace.clearStagedAttachments()
            await workspace.select(nil)
            destination = .taskCenter
        }
    }

    private func confirmDelete(_ task: ConversationRecord) {
        guard canSelectTask, !workspace.isTaskRunning(task.id) else { return }
        taskToDelete = task
        showDelete = true
    }

    private func chooseTaskWorkspace(_ task: ConversationRecord) {
        guard canSelectTask, !workspace.isTaskRunning(task.id) else { return }
        taskToMove = task
        showMove = true
    }

    private func moveTask(_ id: UUID, to workspaceID: UUID?) {
        Task {
            if !(await workspace.moveTask(id, to: workspaceID)) { showMoveError = true }
        }
    }

    private func workspaceText(_ chinese: String, _ english: String) -> String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? chinese : english
    }

    private enum ExportFormat: String {
        case structured = "jsonl"
        case plainText = "txt"
        case markdown = "md"
    }

    private func exportConversation(_ format: ExportFormat) {
        guard canSelectTask, !isExportingConversation, let id = destinationConversationID,
              id == workspace.selectedID else { return }
        let name = workspace.conversations.first { $0.id == id }?.title ?? String(localized: "mac.workspace.task")
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue) ?? .plainText]
        panel.nameFieldStringValue = "Floe Conversation.\(format.rawValue)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        isExportingConversation = true
        Task {
            defer { isExportingConversation = false }
            do {
                if format == .structured {
                    try await workspace.exportStructuredConversation(conversationID: id, to: url)
                    return
                }
                let messages = try await workspace.transcript(conversationID: id)
                let output = Self.readableTranscript(name: name, messages: messages, markdown: format == .markdown)
                try await Task.detached(priority: .utility) {
                    try Data(output.utf8).write(to: url, options: .atomic)
                }.value
            } catch {
                showExportError = true
            }
        }
    }

    static func markdownTranscript(name: String, messages: [PersistedMessage]) -> String {
        readableTranscript(name: name, messages: messages, markdown: true)
    }

    static func readableTranscript(name: String, messages: [PersistedMessage], markdown: Bool) -> String {
        var sections = [markdown ? "# \(name)" : name]
        sections += messages.compactMap { message in
            let role: String
            switch message.role {
            case "user": role = String(localized: "thread.role.user")
            case "assistant": role = String(localized: "thread.role.assistant")
            default: return nil
            }
            let text = CredentialMessagePart.clipboardText(message.content)
            let files = AttachmentChipItem.items(in: message.parts).map(\.name)
            let paragraphs = [text].compactMap { $0 } + files.map { markdown ? "- \($0)" : $0 }
            guard !paragraphs.isEmpty else { return nil }
            let body = paragraphs.joined(separator: "\n\n")
            return markdown ? "## \(role)\n\n\(body)" : "\(role): \(body)"
        }
        return sections.joined(separator: "\n\n") + "\n"
    }
}

extension ConversationRecord {
    var workbenchDisplayTitle: String {
        title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? String(localized: "mac.workspace.untitledTask")
            : title
    }
}

private extension View {
    func macWorkspaceIconTarget() -> some View {
        frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget).contentShape(Rectangle())
    }
}

/// Only the flexible interval between title and controls contains artwork.
/// A narrow titlebar can give that space back without clipping a title or moving a button.
private struct MacTitleScene: View {
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.floeHolidayStart) private var start

    var body: some View {
        if let theme {
            GeometryReader { bounds in
                let span = max(0, bounds.size.width - 8)
                let width = min(span, 296)
                let spread = theme.holiday ? min(150, max(0, span - width) * 0.48) : 0
                FloeThemeFrames(style: theme, start: start) { progress in
                    if spread > 0 {
                        // Keep both sets of light sources registered to the same artboard.
                        ZStack {
                            ForEach([true, false], id: \.self) { leading in
                                FloeRibbonArtwork(style: theme, progress: progress)
                                    .mask(LinearGradient(stops: [
                                        .init(color: .black, location: 0.36),
                                        .init(color: .clear, location: 0.51)
                                    ], startPoint: leading ? .leading : .trailing,
                                       endPoint: leading ? .trailing : .leading))
                                    .offset(x: leading ? -spread / 2 : spread / 2)
                            }
                        }
                    } else {
                        FloeRibbonArtwork(style: theme, progress: progress)
                    }
                }
                .frame(width: width, height: width * 72 / 480)
                .frame(width: bounds.size.width, height: bounds.size.height)
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct MacTitleWash: View {
    @Environment(\.floeHolidayTheme) private var theme

    var body: some View {
        if let theme {
            let intensity = Double(theme.wash) / 100
            ZStack {
                LinearGradient(colors: [theme.primary.color.opacity(intensity),
                                        theme.secondary.color.opacity(intensity * 0.35),
                                        theme.primary.color.opacity(intensity)],
                               startPoint: .leading, endPoint: .trailing)
                if let texture = theme.texture {
                    Image(decorative: texture, scale: 2).resizable(resizingMode: .tile)
                        .opacity(0.055)
                }
            }
            .clipped()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// Behind navigation and conversation chrome, never composited over user content.
/// File previews, editors, canvases and approval cards keep their opaque surfaces.
struct MacAmbientBackground: View {
    var openSpace = false
    @Environment(\.floeAmbientActive) private var active
    @Environment(\.floeAmbientEffect) private var effect
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if active && effect != "none" {
            FloeThemeAtmosphere(effect: effect, density: theme?.density ?? 2, speed: theme?.speed ?? 100,
                                wind: theme?.wind ?? 15, theme: theme, dark: scheme == .dark, openSpace: openSpace)
        }
    }
}

/// A continuation of the titlebar light, confined to the sidebar controls.
private struct MacSidebarWash: View {
    @Environment(\.floeHolidayTheme) private var theme

    var body: some View {
        if let theme {
            LinearGradient(colors: [theme.secondary.color, theme.primary.color],
                           startPoint: .topLeading, endPoint: .bottomTrailing)
                .opacity(Double(theme.wash) / 100)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }
}

private struct MacWorkspaceLabelStyle: LabelStyle {
    let highlighted: Bool
    let selected: Bool
    let accent: Color?

    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 9) {
            if selected, accent != nil {
                // The shared selection supplies contrasting text for both light and dark fills.
                configuration.icon.frame(width: 19)
                configuration.title
            } else {
                configuration.icon
                    .foregroundStyle(highlighted ? Color.white : (accent ?? FloeTheme.primary))
                    .frame(width: 19)
                configuration.title
                    .foregroundStyle(highlighted ? Color.white : Color.primary)
            }
        }
    }
}

/// Browser presentation and return requests, kept out of the root body chain
/// so the window expression stays within the type-check limit. Nonce-tagged
/// requests are observed on every publish, even when values repeat.
private struct BrowserWorkbenchNavigation: ViewModifier {
    @ObservedObject var browser: MacBrowserWorkbenchController
    let openURL: (URL) -> Void
    let show: () -> Void
    let returnToTask: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: browser.presentRequest) { _, request in
                guard let request else { return }
                switch request.presentation {
                case .url(let url): openURL(url)
                case .empty: show()
                }
            }
            .onChange(of: browser.returnRequest) { _, request in
                guard request != nil else { return }
                returnToTask()
            }
    }
}

// Coalesce state changes, not streamed text. No timer, network request,
// system notification or per-window persistence.
private struct MacDeviceAttentionObserver: View {
    @ObservedObject var workspace: HostAgentWorkspace
    @ObservedObject var sync: DeviceHistorySyncCenter
    let inCenter: Bool
    @Environment(\.scenePhase) private var phase

    private struct Trigger: Equatable {
        let input: HostAgentWorkspace.AttentionInput
        let identity: ObjectIdentifier
        let inCenter: Bool
        let phase: ScenePhase
    }

    var body: some View {
        let trigger = Trigger(input: workspace.attentionInput, identity: ObjectIdentifier(sync),
                              inCenter: inCenter, phase: phase)
        Color.clear.frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
            .task(id: trigger) {
                workspace.discardInvalidDeviceAttention()
                // Live cards can appear while the accepted receipt is still committing.
                if trigger.input.enabled && !trigger.input.cards.isEmpty {
                    try? await Task.sleep(for: .milliseconds(150))
                }
                guard !Task.isCancelled else { return }
                await workspace.refreshDeviceAttention()
            }
    }
}
