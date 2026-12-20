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
        .navigationTitle(t("选择已配对电脑", "Choose a paired Mac"))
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
