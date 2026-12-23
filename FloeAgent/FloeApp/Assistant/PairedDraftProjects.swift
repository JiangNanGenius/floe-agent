// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeDeviceSync
import FloeExecution
import FloeModels
import FloeMacBridgeProtocol
import FloeAssistantKit
import FloeWorkspace

/// This index contains no notes, credentials or permissions. Each project's
/// coordinator persists its intent before contacting its one chosen Mac.
@MainActor
final class PairedDraftProjects {
    struct Route: Codable, Hashable {
        let project: UUID
        let local: String
        let remote: String
    }

    @MainActor private final class Session {
        let coordinator: MacBridgeProjectFollowUpCoordinator
        let center: MacBridgeProjectFollowUpCenter
        init(_ route: Route, sync: DeviceHistorySyncCenter, owner: PairedDraftProjects) {
            let transport = PairedDraftTransport(sync: sync, peerID: route.remote,
                projectID: route.project.uuidString, localID: route.local) { [weak owner] in
                    owner?.selected[route.project] == route && MacBridgeProactivePreference.isEnabled()
                }
            coordinator = MacBridgeProjectFollowUpCoordinator(transport: transport)
            center = MacBridgeProjectFollowUpCenter(coordinator: coordinator, client: transport)
        }
    }
    private var selected: [UUID: Route] = [:]
    private var sessions: [Route: Session] = [:]
    private let index = URL.applicationSupportDirectory.appending(path: "FloeAgent/PairedDrafts.json")

    private func routes() throws -> Set<Route> {
        guard FileManager.default.fileExists(atPath: index.path) else { return [] }
        return try JSONDecoder().decode(Set<Route>.self, from: Data(contentsOf: index))
    }

    private func session(_ route: Route, _ sync: DeviceHistorySyncCenter) -> Session {
        if let existing = sessions[route] { return existing }
        let created = Session(route, sync: sync, owner: self)
        sessions[route] = created
        return created
    }

    func open(_ route: Route, sync: DeviceHistorySyncCenter) async throws -> MacBridgeProjectFollowUpCenter {
        let existing = try routes()
        for old in existing where old.project == route.project && old != route {
            let owner = session(old, sync).coordinator
            let rules = try await owner.requiredProjectAuthorizations()
            if rules.contains(where: { (!$0.isRevoked || $0.pendingRevocation) && $0.expiresAt > Date() }) {
                throw ProjectFollowUpError.invalidInput(IDELanguageRunText.t(
                    "请先在原电脑停止这个项目的跟进，或等待授权到期。",
                    "Stop follow-ups on the previous computer or wait for its grant to expire."))
            }
        }
        guard try routes() == existing, sync.enabled, sync.fingerprint == route.local,
              sync.peers.contains(where: { $0.id == route.remote }) else { throw DeviceHistorySyncError.disconnected }
        if !existing.contains(route) {
            try FileManager.default.createDirectory(at: index.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(existing.union([route])).write(to: index, options: .atomic)
        }
        selected[route.project] = route
        return session(route, sync).center
    }

    func coordinator(for route: Route) -> MacBridgeProjectFollowUpCoordinator? {
        sessions[route]?.coordinator
    }

    func stop(sync: DeviceHistorySyncCenter?, closing: Bool, removed: UUID? = nil) async throws -> Bool {
        if closing {
            if let removed { selected.removeValue(forKey: removed) }
            else { selected.removeAll() }
        }
        var pending = false
        for route in try routes() where removed == nil || route.project == removed {
            guard let sync else { throw DeviceHistorySyncError.disconnected }
            let owner = session(route, sync).coordinator
            if closing {
                // Do not toggle global preferences while revoking just one project.
                for rule in try await owner.requiredProjectAuthorizations() where !rule.isRevoked || rule.pendingRevocation {
                    let result = await owner.revokeProjectRule(rule)
                    if result.contains(MacBridgeProjectFollowUpCoordinator.localPersistenceFailureSentinel) {
                        throw CocoaError(.fileWriteUnknown)
                    }
                }
            } else {
                _ = await owner.flushPendingRevocations()
            }
            let outstanding = try await owner.requiredProjectAuthorizations().filter(\.pendingRevocation)
            pending = pending || outstanding.contains(where: { $0.expiresAt > Date() })
        }
        return pending
    }
}

// MARK: - Assistant chat handoff

extension PairedDraftProjects {
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    /// Model-facing chat interface for the paired-Mac quotation handoff.
    ///
    /// Input contract:
    /// - `action` is exactly one of `mac_status`, `mac_send`, `mac_pause`,
    ///   `mac_receive`.
    /// - `workspaceID` selects the project. `mac_send` and `mac_receive`
    ///   require it and never infer a project; `mac_pause` accepts `nil` to
    ///   pause proactive follow-up on every paired route; `mac_status`
    ///   accepts `nil` to report every route.
    /// - `path` is the workspace-relative Markdown note path, `mac_send` only.
    /// - `id` is a quote-draft task UUID, `mac_receive` only; omit it to take
    ///   the single completed draft, or receive a disambiguation list.
    ///
    /// The host must present the exact note path / task to the user and obtain
    /// explicit confirmation before calling `mac_send` or `mac_receive`; this
    /// interface performs no interactive prompting itself. It never enrolls a
    /// route (only routes already persisted by the project picker with a
    /// still-paired peer are usable), never grants or widens follow-up
    /// permissions, never runs arbitrary commands, and reuses the production
    /// continuation/receipt flows byte for byte. Everything is fenced behind
    /// `ProactiveAssistantCenter.enabledKey` and refuses ephemeral sessions.
    /// Returns the user-facing status text; throws before any write when a
    /// route, project, note or task cannot be proven authorized, and a failed
    /// or retried call keeps existing files untouched.
    @MainActor
    func chat(environment: AppEnvironment, action: String, workspaceID: UUID?, path: String?, id: String?) async throws -> String {
        guard let parsed = PairedDraftChatCore.Action(rawValue: action) else {
            throw ProjectFollowUpError.invalidInput(t(
                "无法识别的操作「\(action)」。可用：mac_status、mac_send、mac_pause、mac_receive。",
                "Unknown action “\(action)”. Available: mac_status, mac_send, mac_pause, mac_receive."))
        }
        let sync = try chatSync(environment)
        switch parsed {
        case .status:
            return try await macStatus(environment: environment, sync: sync, workspaceID: workspaceID)
        case .send:
            return try await macSend(environment: environment, sync: sync, workspaceID: workspaceID, path: path)
        case .pause:
            return try await macPause(environment: environment, sync: sync, workspaceID: workspaceID)
        case .receive:
            return try await macReceive(environment: environment, sync: sync, workspaceID: workspaceID, id: id)
        }
    }

    private func chatSync(_ environment: AppEnvironment) throws -> DeviceHistorySyncCenter {
        guard UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey) else {
            throw ProjectFollowUpError.proactiveDisabled
        }
        guard !environment.isEphemeral else { throw AssistantError.sourceUnavailable }
        guard let sync = environment.deviceHistorySync?.center, sync.enabled else {
            throw DeviceHistorySyncError.disconnected
        }
        return sync
    }

    /// Only routes the user already created through the project picker, whose
    /// local identity still matches and whose peer is still paired. Chat can
    /// never add a route: enrolling stays a deliberate user action in the UI.
    private func chatLiveRoutes(sync: DeviceHistorySyncCenter, project: UUID?) throws -> [Route] {
        try routes().filter { route in
            (project == nil || route.project == project)
                && sync.fingerprint == route.local
                && sync.peers.contains(where: { $0.id == route.remote })
        }
    }

    private func chatPeerName(_ sync: DeviceHistorySyncCenter, route: Route) -> String {
        sync.peers.first(where: { $0.id == route.remote })?.name ?? route.remote
    }

    private func chatProject(_ environment: AppEnvironment, route: Route) throws -> WorkspaceRecord {
        guard let record = environment.workspaceCenter.workspaces.first(where: {
            $0.id == route.project && $0.kind == .project && $0.activeTarget == .local
        }) else { throw AssistantError.sourceUnavailable }
        return record
    }

    private func chatSingleRoute(sync: DeviceHistorySyncCenter, project: UUID) throws -> Route {
        let matches = try chatLiveRoutes(sync: sync, project: project)
        switch PairedDraftChatCore.pick(routes: matches) {
        case .none:
            throw ProjectFollowUpError.invalidInput(t(
                "这个项目还没有已配对的电脑路线。请先在“项目文件”里为它选择一台已配对电脑。",
                "This project has no paired-Mac route yet. Choose one for it in Project files first."))
        case .many(let routes):
            let names = routes.map { chatPeerName(sync, route: $0) }.joined(separator: t("、", ", "))
            throw ProjectFollowUpError.invalidInput(t(
                "这个项目已配对多台电脑（\(names)），请先在“项目文件”里只保留一台再操作。",
                "This project is paired with more than one Mac (\(names)). Keep one in Project files first."))
        case .one(let route):
            return route
        }
    }

    private func chatTaskState(_ state: BridgeProjectFollowUp.TaskState) -> String {
        switch state {
        case .pendingConfirmation: return t("待确认", "Pending Confirmation")
        case .completed: return t("草稿就绪", "Draft Ready")
        case .cancelled: return t("已取消", "Cancelled")
        case .failed: return t("需核对", "Needs Review")
        }
    }

    private func chatRuleStatus(_ rule: ProjectFollowUpAuthorization) -> String {
        if rule.pendingRevocation { return t("撤回待确认", "Revocation Pending") }
        if rule.pendingRegistration { return t("正在开启", "Enabling") }
        if rule.isRevoked { return t("已撤回", "Revoked") }
        if rule.isPaused { return t("已暂停", "Paused") }
        if rule.expiresAt <= Date() { return t("已过期", "Expired") }
        return t("跟进中", "Active")
    }

    private func macStatus(environment: AppEnvironment, sync: DeviceHistorySyncCenter, workspaceID: UUID?) async throws -> String {
        let known = try routes().filter { workspaceID == nil || $0.project == workspaceID }
        let live = try chatLiveRoutes(sync: sync, project: workspaceID)
        let stale = known.filter { route in !live.contains(route) }
        guard !known.isEmpty else {
            return t("还没有已配对的项目路线。在“项目文件”里为项目选择一台已配对电脑后会显示在这里。",
                     "No paired project routes yet. Choose a paired Mac from Project files to see it here.")
        }
        var sections: [String] = []
        for route in live.sorted(by: { $0.project.uuidString < $1.project.uuidString }) {
            let peer = chatPeerName(sync, route: route)
            let project = environment.workspaceCenter.workspaces.first(where: {
                $0.id == route.project && $0.kind == .project
            })
            let title = (project?.name ?? route.project.uuidString) + " · " + peer
            do {
                let owner = session(route, sync).coordinator
                let rules = try await owner.requiredProjectAuthorizations()
                let ruleText = rules.isEmpty
                    ? t("无主动跟进授权", "No proactive follow-up grants")
                    : rules.map({ rule in
                        "\(rule.watchPath) · \(chatRuleStatus(rule)) · \(rule.expiresAt.formatted(.dateTime.year().month().day()))"
                    }).joined(separator: "\n")
                let lists = try await owner.refreshTasks(projectID: route.project.uuidString)
                var taskLines = lists.continuation.map { "· \($0.title) · \(chatTaskState($0.state))" }
                taskLines += lists.proactive.map { "· \($0.title) · \(chatTaskState($0.state))" + t("（主动）", " (proactive)") }
                if taskLines.isEmpty { taskLines = [t("· 电脑上暂无接续任务", "· No continuation tasks on the Mac")] }
                let sent = Set(lists.continuation.map(\.id))
                let local = try await owner.continuationRecords(projectID: route.project.uuidString)
                let undelivered = local.filter { !sent.contains($0.id) }.count
                if undelivered > 0 {
                    taskLines.append(t("· 本地还有 \(undelivered) 份纪要未送达", "· \(undelivered) notes not yet delivered"))
                }
                sections.append(([title, ruleText] + taskLines).joined(separator: "\n"))
            } catch {
                sections.append(title + "\n" + t("· 暂时无法连接这台电脑核对状态", "· Could not reach this Mac to verify status"))
            }
        }
        for route in stale {
            sections.append(t("配对当前不可用", "Pairing currently unavailable") + " · "
                + chatPeerName(sync, route: route) + " · " + route.project.uuidString)
        }
        return sections.joined(separator: "\n\n")
    }

    private func chatReadNote(_ path: String, record: WorkspaceRecord,
                              workspace: WorkspaceCenter) async throws -> (Data, URL) {
        let lease = try await workspace.acquireDocumentRootOnly(record)
        defer { lease.release() }
        guard ProactiveAssistantCenter.allowed(path), BridgeProjectFollowUp.isMarkdownPath(path) else {
            throw AssistantError.sourceUnavailable
        }
        let paths = WorkspacePathGuard(rootURL: lease.url, maxReadBytes: BridgeProjectFollowUp.maximumNotesBytes)
        let url = try paths.resolve(path)
        guard !paths.isSecretPath(url),
              url.path == paths.rootURL.appendingPathComponent(path).standardizedFileURL.path else {
            throw AssistantError.sourceUnavailable
        }
        let text = try WorkspaceFileService(guard: paths).readFileForEditing(path).text
        return (Data(GlobalSourceTextPolicy.safeText(text).utf8), lease.url)
    }

    private func macSend(environment: AppEnvironment, sync: DeviceHistorySyncCenter,
                         workspaceID: UUID?, path: String?) async throws -> String {
        guard let workspaceID else {
            throw ProjectFollowUpError.invalidInput(t(
                "mac_send 需要提供 workspaceID。", "mac_send needs a workspaceID."))
        }
        guard let path, !path.isEmpty else {
            throw ProjectFollowUpError.invalidInput(t(
                "mac_send 需要提供要发送的纪要相对路径（.md）。",
                "mac_send needs the relative notes path (.md) to send."))
        }
        let route = try chatSingleRoute(sync: sync, project: workspaceID)
        let record = try chatProject(environment, route: route)
        let workspace = environment.workspaceCenter
        let owner = session(route, sync).coordinator
        // The production handoff: an identical note version reuses its stable
        // task ID, so a retried or duplicated request never creates two drafts.
        let (data, root) = try await chatReadNote(path, record: record, workspace: workspace)
        let digest = BridgeWire.digest(data)
        let history = try await owner.continuationRecords(projectID: record.id.uuidString)
        let submission: ContinuationSubmissionRecord
        let reused: Bool
        if let existing = history.last(where: { $0.sourcePath == path && $0.sourceSHA256 == digest }) {
            submission = existing
            reused = true
        } else {
            submission = try await owner.prepareContinuation(
                projectID: record.id.uuidString, projectName: record.name, workspaceRoot: root,
                sourcePath: path, notes: data,
                title: URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent)
            reused = false
        }
        let found = try await owner.refreshTasks(projectID: record.id.uuidString)
        if !found.continuation.contains(where: { $0.id == submission.id }) {
            let current = try await chatReadNote(path, record: record, workspace: workspace)
            guard BridgeWire.digest(current.0) == submission.sourceSHA256 else { throw AssistantError.sourceChanged }
            _ = try await owner.sendContinuation(submission)
        }
        let peer = chatPeerName(sync, route: route)
        return reused
            ? t("已按原任务重新发送给 \(peer) · \(submission.title)（任务 \(submission.id)）",
                "Re-sent to \(peer) · \(submission.title) (task \(submission.id))")
            : t("已交给 \(peer) 生成报价草稿 · \(submission.title)（任务 \(submission.id)）",
                "Sent to \(peer) to draft a quote · \(submission.title) (task \(submission.id))")
    }

    private func macPause(environment: AppEnvironment, sync: DeviceHistorySyncCenter, workspaceID: UUID?) async throws -> String {
        let matches = try chatLiveRoutes(sync: sync, project: workspaceID)
        switch PairedDraftChatCore.pick(routes: matches) {
        case .none:
            throw ProjectFollowUpError.invalidInput(t(
                workspaceID == nil
                    ? "当前没有已配对可用的电脑路线。"
                    : "这个项目还没有已配对的电脑路线。",
                workspaceID == nil
                    ? "No paired route is usable right now."
                    : "This project has no paired-Mac route yet."))
        case .many, .one:
            break
        }
        var lines: [String] = []
        for route in matches {
            let owner = session(route, sync).coordinator
            let active = try await owner.requiredProjectAuthorizations().filter {
                (!$0.isRevoked || $0.pendingRevocation) && !$0.isPaused && $0.expiresAt > Date()
            }
            var paused = 0
            for rule in active {
                _ = try await owner.setRulePaused(rule, paused: true)
                paused += 1
            }
            let project = environment.workspaceCenter.workspaces.first(where: {
                $0.id == route.project && $0.kind == .project
            })
            let title = (project?.name ?? route.project.uuidString) + " · " + chatPeerName(sync, route: route)
            lines.append(paused > 0
                ? t("\(title)：已暂停 \(paused) 条主动跟进（普通接续任务不受影响）。",
                    "\(title): paused \(paused) proactive follow-up(s). Manual continuation tasks are unaffected.")
                : t("\(title)：没有进行中的主动跟进。", "\(title): no active proactive follow-up."))
        }
        return lines.joined(separator: "\n")
    }

    private func macReceive(environment: AppEnvironment, sync: DeviceHistorySyncCenter,
                            workspaceID: UUID?, id: String?) async throws -> String {
        guard let workspaceID else {
            throw ProjectFollowUpError.invalidInput(t(
                "mac_receive 需要提供 workspaceID。", "mac_receive needs a workspaceID."))
        }
        let route = try chatSingleRoute(sync: sync, project: workspaceID)
        let record = try chatProject(environment, route: route)
        let workspace = environment.workspaceCenter
        let owner = session(route, sync).coordinator
        let lists = try await owner.refreshTasks(projectID: record.id.uuidString)
        let all = lists.continuation + lists.proactive
        let ready = all.filter { $0.draftSHA256 != nil && $0.state == .completed }
        let rest = all.filter { job in !ready.contains(where: { $0.id == job.id }) }
        let job: BridgeProjectFollowUp.QuoteDraftTask
        switch PairedDraftChatCore.pickJob(specified: id, ready: ready, rest: rest, idOf: { $0.id }) {
        case .one(let selected):
            job = selected
        case .noneReady:
            return t("这台电脑上还没有可接收的报价草稿。", "No quote drafts are ready on this Mac yet.")
        case .many(let candidates):
            let listing = candidates.map { "· \($0.id) \($0.title)" }.joined(separator: "\n")
            throw ProjectFollowUpError.invalidInput(t(
                "找到多份报价草稿，请用 id 指定一份：\n\(listing)",
                "Multiple quote drafts are ready. Pick one with id:\n\(listing)"))
        case .notReady(let selected):
            throw ProjectFollowUpError.invalidInput(t(
                "任务「\(selected.title)」当前状态为 \(chatTaskState(selected.state))，暂不能接收。",
                "Task “\(selected.title)” is currently \(chatTaskState(selected.state)) and cannot be received yet."))
        case .missing:
            throw ProjectFollowUpError.invalidInput(t(
                "找不到这条任务，请先用 mac_status 核对任务 ID。",
                "Task not found. Run mac_status to check the task IDs."))
        }
        // Verify the receipt against the task and the bytes before any write;
        // the deterministic file name plus exclusive publish below make a
        // repeat receive of the same draft idempotent and refuse to overwrite
        // any user edit with different bytes.
        let (receipt, body) = try await owner.receipt(taskID: job.id)
        guard let taskUUID = UUID(uuidString: job.id), receipt.taskID == job.id,
              receipt.projectID == record.id.uuidString, receipt.workspaceID == record.id.uuidString,
              receipt.sourceSHA256 == job.sourceSHA256, receipt.draftSHA256 == job.draftSHA256,
              BridgeWire.digest(Data(body.utf8)) == receipt.draftSHA256 else { throw AssistantError.idConflict }
        let lease = try await workspace.acquireDocumentRootOnly(record)
        defer { lease.release() }
        guard !job.source.isProactive
            || UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey) else {
            throw AssistantError.sourceUnavailable
        }
        let name = "Floe-quotation-" + taskUUID.uuidString + ".md"
        let paths = WorkspacePathGuard(rootURL: lease.url)
        let url = try paths.resolve(name)
        guard url.path == paths.rootURL.appendingPathComponent(name).path else { throw AssistantError.idConflict }
        try paths.assertWritable(url)
        try workspace.studioWriteGate.assertWritable(url)
        _ = try AssistantDraftFile.publish(body, to: url, maximumBytes: BridgeProjectFollowUp.maximumDraftBytes)
        NotificationCenter.default.post(name: .floeWorkspaceFilesDidSync, object: record.id)
        return t("已保存到项目 \(record.name) · \(name)",
                 "Saved in project \(record.name) · \(name)")
    }
}

// PAIRED_DRAFT_CHAT_CORE_BEGIN
/// Pure decision core for `chat`. Kept free of app services so the routing
/// and disambiguation rules can be exercised by a standalone harness.
private enum PairedDraftChatCore {
    enum Action: String, CaseIterable {
        case status = "mac_status"
        case send = "mac_send"
        case pause = "mac_pause"
        case receive = "mac_receive"
    }

    enum RoutePick {
        case none
        case one(PairedDraftProjects.Route)
        case many([PairedDraftProjects.Route])
    }

    static func pick(routes: [PairedDraftProjects.Route]) -> RoutePick {
        switch routes.count {
        case 0: return .none
        case 1: return .one(routes[0])
        default: return .many(routes)
        }
    }

    enum JobPick<Job> {
        case missing
        case notReady(Job)
        case noneReady
        case one(Job)
        case many([Job])
    }

    /// A specified id must match a known job and be ready, so a stale or
    /// consumed task is never silently reused; nil takes the only ready job.
    static func pickJob<Job>(specified id: String?, ready: [Job], rest: [Job],
                             idOf: (Job) -> String) -> JobPick<Job> {
        if let id, !id.isEmpty {
            if let job = ready.first(where: { idOf($0) == id }) { return .one(job) }
            if let job = rest.first(where: { idOf($0) == id }) { return .notReady(job) }
            return .missing
        }
        switch ready.count {
        case 0: return .noneReady
        case 1: return .one(ready[0])
        default: return .many(ready)
        }
    }
}
// PAIRED_DRAFT_CHAT_CORE_END

struct PairedDraftProjectsView: View {
    let project: WorkspaceRecord
    @ObservedObject var workspace: WorkspaceCenter
    @ObservedObject var sync: DeviceHistorySyncCenter
    @State private var destination: MacBridgeProjectFollowUpCenter?
    @State private var selected: PairedDraftProjects.Route?
    @State private var opening = false
    @State private var failure: String?
    @State private var show = false
    @State private var projectURL: URL?
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        List {
            if let failure { Text(failure).foregroundStyle(.red) }
            Section {
                ForEach(sync.peers) { peer in
                    Button {
                        opening = true
                        Task { await select(peer.id) }
                    } label: {
                        Label(peer.name, systemImage: "desktopcomputer")
                    }.disabled(opening)
                }
            } header: { Text(project.name) } footer: {
                Text(t("在 Mac 的设备设置中允许接续报价草稿。你可以交办一份纪要，或单独授权电脑跟进项目。",
                       "Allow quote drafts in the Mac’s device settings. Send a note once or authorize project follow-ups separately."))
            }
        }
        .navigationTitle(t("选择已配对电脑", "Choose a paired Mac") + " · Beta")
        .navigationDestination(isPresented: $show) {
            if let destination, let projectURL, let selected, sync.enabled,
               sync.fingerprint == selected.local, sync.peers.contains(where: { $0.id == selected.remote }),
               let coordinator = workspace.environment.proactiveAssistant.paired.coordinator(for: selected),
               workspace.workspaces.contains(where: { $0.id == project.id && $0.activeTarget == .local }) {
                MacBridgeProjectFollowUpView(project: .init(projectID: project.id.uuidString,
                    projectName: project.name, workspaceRoot: projectURL), center: destination)
                    .toolbar {
                        ToolbarItem(placement: .primaryAction) {
                            NavigationLink {
                                PairedDraftTransfer(project: project, workspace: workspace, center: destination,
                                                    coordinator: coordinator, projectURL: projectURL)
                            } label: {
                                Label(t("项目文件", "Project files"), systemImage: "folder")
                            }
                        }
                    }
            }
        }
        .onChange(of: show) { _, visible in if !visible { release() } }
        .onDisappear { if !show { release() } }
    }

    private func release() {
        projectURL = nil
        destination = nil
    }

    private func select(_ peer: String) async {
        defer { opening = false }
        do {
            guard let local = sync.fingerprint,
                  let current = workspace.workspaces.first(where: {
                      $0.id == project.id && $0.kind == .project && $0.activeTarget == .local
                  }) else { throw DeviceHistorySyncError.disconnected }
            let center = try await workspace.environment.proactiveAssistant.paired.open(
                .init(project: current.id, local: local, remote: peer), sync: sync)
            let root = try await workspace.acquireDocumentRootOnly(current)
            selected = .init(project: current.id, local: local, remote: peer)
            destination = center
            projectURL = root.url
            root.release()
            failure = nil
            show = true
        } catch let issue as ProjectFollowUpError { failure = issue.localizedDescription }
        catch { failure = t("请检查配对、连接和项目访问权限。", "Check pairing, connection and project access.") }
    }
}

private struct PairedDraftTransfer: View {
    let project: WorkspaceRecord
    @ObservedObject var workspace: WorkspaceCenter
    @ObservedObject var center: MacBridgeProjectFollowUpCenter
    let coordinator: MacBridgeProjectFollowUpCoordinator
    let projectURL: URL
    @State private var pending: [ContinuationSubmissionRecord] = []
    @State private var source: SelectedNote?
    @State private var busy = false
    @State private var message: String?
    @AppStorage("floe.proactiveAssistant.enabled") private var enabled = false

    private struct SelectedNote: Identifiable {
        let id: String
        let data: Data
    }

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        List {
            if let message { Text(message).foregroundStyle(.secondary) }
            if enabled {
                Section(t("从跟进资料交办", "Send a followed note")) {
                    ForEach(workspace.environment.proactiveAssistant.rules.filter {
                        $0.enabled && $0.source.workspaceID == project.id &&
                            BridgeProjectFollowUp.isMarkdownPath($0.source.sourceID)
                    }) { rule in
                        Button(rule.source.sourceID) {
                            run {
                                let data = try await read(rule.source.sourceID)
                                source = .init(id: rule.source.sourceID, data: data)
                            }
                        }
                    }
                }
            }
            if !pending.isEmpty {
                Section(t("核对接续进度", "Check outstanding requests")) {
                    ForEach(pending) { record in
                        Button(record.title) { run { try await resume(record) } }
                    }
                }
            }
            Section(t("保存到本项目", "Save to this project")) {
                ForEach(center.continuationTasks + (enabled ? center.proactiveTasks : [])) { job in
                    if job.projectID == project.id.uuidString, job.draftSHA256 != nil {
                        Button(job.title) { run { try await receive(job) } }
                    }
                }
            }
        }
        .disabled(busy)
        .navigationTitle(t("项目文件", "Project files"))
        .overlay { if busy { ProgressView() } }
        .task { await refresh() }
        .alert(t("交给这台电脑生成报价？", "Draft a quote on this Mac?"),
               isPresented: Binding(get: { source != nil }, set: { if !$0 { source = nil } }), presenting: source) { note in
            Button(t("发送纪要", "Send note")) { run { try await send(note) } }
            Button(t("取消", "Cancel"), role: .cancel) {}
        } message: { note in Text(verbatim: note.id) }
    }

    private func run(_ operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        message = nil
        Task {
            defer { busy = false }
            do { try await operation() }
            catch {
                message = t("请检查连接、文件版本和权限。已有文件已保留。", "Check the connection, file version and access. Existing files were kept.")
                await refresh()
            }
        }
    }

    private func refresh() async {
        await center.refresh()
        do {
            let records = try await coordinator.continuationRecords(projectID: project.id.uuidString)
            let known = Set(center.continuationTasks.map(\.id))
            pending = records.filter { !known.contains($0.id) }
        } catch { message = t("无法读取接续记录。", "Could not load the saved requests.") }
    }

    private func currentProject() throws -> WorkspaceRecord {
        guard let current = workspace.workspaces.first(where: {
            $0.id == project.id && $0.activeTarget == .local && $0.kind == .project
        }) else { throw AssistantError.sourceUnavailable }
        return current
    }

    private func read(_ path: String) async throws -> Data {
        let root = try await workspace.acquireDocumentRootOnly(currentProject())
        defer { root.release() }
        guard enabled, root.url.standardizedFileURL == projectURL.standardizedFileURL,
              workspace.environment.proactiveAssistant.rules.contains(where: {
                  $0.enabled && $0.source.workspaceID == project.id && $0.source.sourceID == path
              }), ProactiveAssistantCenter.allowed(path), BridgeProjectFollowUp.isMarkdownPath(path) else {
            throw AssistantError.sourceUnavailable
        }
        let paths = WorkspacePathGuard(rootURL: root.url, maxReadBytes: BridgeProjectFollowUp.maximumNotesBytes)
        let url = try paths.resolve(path)
        guard !paths.isSecretPath(url), url.path == paths.rootURL.appendingPathComponent(path).standardizedFileURL.path else {
            throw AssistantError.sourceUnavailable
        }
        let text = try WorkspaceFileService(guard: paths).readFileForEditing(path).text
        return Data(GlobalSourceTextPolicy.safeText(text).utf8)
    }

    private func send(_ note: SelectedNote) async throws {
        guard try await read(note.id) == note.data else { throw AssistantError.sourceChanged }
        let history = try await coordinator.continuationRecords(projectID: project.id.uuidString)
        if let existing = history.last(where: {
            $0.sourcePath == note.id && $0.sourceSHA256 == BridgeWire.digest(note.data)
        }) {
            try await resume(existing)
            return
        }
        guard try await read(note.id) == note.data else { throw AssistantError.sourceChanged }
        let record = try await coordinator.prepareContinuation(projectID: project.id.uuidString,
            projectName: project.name, workspaceRoot: projectURL, sourcePath: note.id, notes: note.data,
            title: URL(fileURLWithPath: note.id).deletingPathExtension().lastPathComponent)
        try await resume(record)
    }

    private func resume(_ record: ContinuationSubmissionRecord) async throws {
        let found = try await coordinator.refreshTasks(projectID: project.id.uuidString)
        if !found.continuation.contains(where: { $0.id == record.id }) {
            guard BridgeWire.digest(try await read(record.sourcePath)) == record.sourceSHA256 else {
                throw AssistantError.sourceChanged
            }
            _ = try await coordinator.sendContinuation(record)
        }
        await refresh()
        message = t("已交给电脑。", "Sent to the computer.")
    }

    private func receive(_ job: BridgeProjectFollowUp.QuoteDraftTask) async throws {
        let (receipt, body) = try await coordinator.receipt(taskID: job.id)
        guard let id = UUID(uuidString: job.id), receipt.taskID == job.id,
              receipt.workspaceID == project.id.uuidString, receipt.projectID == project.id.uuidString,
              receipt.sourceSHA256 == job.sourceSHA256, receipt.draftSHA256 == job.draftSHA256,
              BridgeWire.digest(Data(body.utf8)) == receipt.draftSHA256 else { throw AssistantError.idConflict }
        let lease = try await workspace.acquireDocumentRootOnly(currentProject())
        defer { lease.release() }
        guard lease.url.standardizedFileURL == projectURL.standardizedFileURL,
              !job.source.isProactive || enabled else { throw AssistantError.sourceUnavailable }
        let name = "Floe-quotation-" + id.uuidString + ".md"
        let paths = WorkspacePathGuard(rootURL: lease.url)
        let url = try paths.resolve(name)
        guard url.path == paths.rootURL.appendingPathComponent(name).path else { throw AssistantError.idConflict }
        try paths.assertWritable(url)
        try workspace.studioWriteGate.assertWritable(url)
        _ = try AssistantDraftFile.publish(body, to: url, maximumBytes: BridgeProjectFollowUp.maximumDraftBytes)
        NotificationCenter.default.post(name: .floeWorkspaceFilesDidSync, object: project.id)
        message = t("已保存到项目", "Saved in project") + " · " + name
    }
}
#endif
