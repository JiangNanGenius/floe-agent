// SPDX-License-Identifier: MPL-2.0

import AppKit
import Combine
import Security

struct MacWebProject: Equatable, Identifiable, Sendable {
    let id: UUID
    let name: String
    let scope: String
}

@MainActor final class MacWebGrant {
    let project: MacWebProject
    let id = UUID()
    var revoked = false
    let files: Bool
    init(_ project: MacWebProject, files: Bool) { self.project = project; self.files = files }
}

struct MacWebRun: Sendable {
    let task = UUID()
    let run = UUID()
}

struct MacWebProgress: Sendable {
    let status: String
    var answer = ""
    var canStop = false
}

@MainActor protocol MacWebTaskSource: AnyObject {
    var webModelReady: Bool { get }
    func webProjects(_ ids: Set<UUID>?) async -> [MacWebProject]
    func webStart(_ run: MacWebRun, text: String, grant: MacWebGrant,
                  active: @escaping @MainActor @Sendable () -> Bool) async -> Bool
    func webProgress(_ run: MacWebRun, project: UUID, detail: Bool) async throws -> MacWebProgress
    func webStop(_ run: MacWebRun) -> Bool
}

@MainActor final class MacWebUI: ObservableObject {
    @Published private(set) var enabled = false
    @Published private(set) var port: UInt16?
    @Published private(set) var failure = false
    @Published private(set) var allowed: [UUID: MacWebGrant] = [:]
    private var listener: MacWebServer?
    private weak var source: (any MacWebTaskSource)?
    private var assets: [String: MacWebReply] = [:]
    private var ticket: Credential?
    private var token: Credential?
    private var epoch = UUID()
    private var entries: [Entry] = []
    private var operations: [UUID: Operation] = [:]
    // A retired operation can never re-create a task after disabling and re-enabling.
    private var used = Set<UUID>()
    private struct Credential {
        let value: String
        let expiry: ContinuousClock.Instant
        func accepts(_ supplied: String?) -> Bool {
            ContinuousClock.now < expiry && supplied == value
        }
        init(seconds: Int) throws {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, 32, &bytes) == errSecSuccess else { throw MacWebError.unavailable }
            value = Data(bytes).base64EncodedString().replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
            expiry = .now + .seconds(seconds)
        }
    }
    private struct Entry {
        let id: UUID
        let owner: UUID
        let grant: UUID
        let run: MacWebRun
        let prompt: String
    }
    private enum Operation: Equatable {
        case create(UUID, String)
        case stop(UUID)
    }
    private struct Project: Encodable { let id: UUID; let name: String }
    private struct Row: Encodable {
        let id: UUID, projectID: UUID
        let title: String, status: String
        let prompt: String?, answer: String?
        let canStop: Bool
    }
    private struct State: Encodable {
        let device = "Mac", platform = "macos"
        let projects: [Project], tasks: [Row]
        let notice: String?
    }

    func enable(_ workspace: any MacWebTaskSource, resources: URL? = Bundle.main.resourceURL) {
        guard !enabled else { return }
        failure = false
        let current = epoch
        do {
            guard let resources else { throw MacWebError.unavailable }
            for (name, mime) in [("index.html","text/html; charset=utf-8"), ("app.css","text/css; charset=utf-8"),
                                 ("app.js","text/javascript; charset=utf-8"), ("brand.png","image/png")] {
                let url = resources.appendingPathComponent(name)
                let info = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                guard info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize,
                      (1...4_194_304).contains(size) else { throw MacWebError.unavailable }
                assets["/" + name] = .init(status: 200, mime: mime, data: try Data(contentsOf: url))
            }
            assets["/"] = assets["/index.html"]
            source = workspace
            let server = try MacWebServer { [weak self] request in
                guard let self, self.epoch == current else { throw MacWebError.unauthorized }
                return try await self.respond(request)
            }
            listener = server
            enabled = true
            server.start { [weak self] port in
                guard let self, self.epoch == current else { return }
                guard let port, port > 0 else { self.disable(); self.failure = true; return }
                self.port = port
            }
        } catch { disable(); failure = true }
    }

    func disable() {
        epoch = UUID()
        ticket = nil
        token = nil
        listener?.stop()
        listener = nil
        port = nil
        enabled = false
        // Web access ends here. An admitted run belongs to the desktop.
        allowed.removeAll()
        entries.removeAll()
        operations.removeAll()
        assets.removeAll()
        source = nil
    }

    func setAllowed(_ project: MacWebProject, _ value: Bool, files: Bool = false) {
        guard enabled else { return }
        if let old = allowed[project.id] {
            if value && old.project.scope == project.scope && old.files == files { return }
            old.revoked = true
            allowed[project.id] = nil
            entries.removeAll { $0.owner == project.id }
        }
        if value { allowed[project.id] = MacWebGrant(project, files: files) }
    }

    func openingURL() throws -> URL {
        guard enabled, let port else { throw MacWebError.unavailable }
        let fresh = try Credential(seconds: 60)
        guard let url = URL(string: "http://127.0.0.1:\(port)/#" + fresh.value) else { throw MacWebError.unavailable }
        ticket = fresh
        return url
    }

    #if FLOE_MAC_HOST_SMOKE
    var smokeOpen: ((URL) -> Bool)?
    #endif

    private func open(_ url: URL) -> Bool {
        #if FLOE_MAC_HOST_SMOKE
        if let smokeOpen { return smokeOpen(url) }
        #endif
        return NSWorkspace.shared.open(url)
    }

    func openBrowser() {
        guard let url = try? openingURL(), open(url) else {
            ticket = nil
            failure = true
            return
        }
        failure = false
    }

    private func reserve(_ operation: Operation, id: UUID) throws -> Bool {
        if let old = operations[id] {
            guard old == operation else { throw MacWebError.conflict }
            return false
        }
        guard !used.contains(id) else { throw MacWebError.conflict }
        guard used.count < 8192, operations.count < 256 else { throw MacWebError.busy }
        used.insert(id)
        operations[id] = operation
        return true
    }

    private func respond(_ request: MacWebRequest) async throws -> MacWebReply {
        guard let source, enabled else { throw MacWebError.unauthorized }
        let path = request.path
        if request.method == "GET", let asset = assets[path] { return asset }
        func fields(_ keys: Set<String>) throws -> [String: String] {
            guard let values = try? JSONDecoder().decode([String: String].self, from: request.body),
                  Set(values.keys) == keys else { throw MacWebError.bad }
            return values
        }
        if request.method == "POST", path == "/api/pair" {
            let input = try fields(["ticket"])
            guard ticket?.accepts(input["ticket"]) == true else { throw MacWebError.unauthorized }
            ticket = nil
            let session = try Credential(seconds: 900)
            token = session
            return try .json(["token": session.value])
        }
        guard let auth = request.authorization, auth.hasPrefix("Bearer ") else { throw MacWebError.unauthorized }
        let value = String(auth.dropFirst(7))
        let current = epoch
        let valid: @MainActor @Sendable () -> Bool = { [weak self] in
            self?.epoch == current && self?.token?.accepts(value) == true
        }
        guard valid() else { throw MacWebError.unauthorized }
        let grants = allowed
        let records = await source.webProjects(Set(grants.keys))
        guard valid() else { throw MacWebError.unauthorized }
        let projects = records.compactMap { record -> Project? in
            guard let grant = grants[record.id], grant === allowed[record.id],
                  grant.project.scope == record.scope else { return nil }
            return Project(id: grant.id, name: record.name)
        }
        func row(_ item: Entry, detail: Bool) async throws -> Row {
            guard projects.contains(where: { $0.id == item.grant }), allowed[item.owner]?.id == item.grant
            else { throw MacWebError.forbidden }
            let progress = try await source.webProgress(item.run, project: item.owner, detail: detail)
            guard valid(), allowed[item.owner]?.id == item.grant else { throw MacWebError.forbidden }
            return Row(id: item.id, projectID: item.grant, title: String(item.prompt.prefix(72)),
                       status: progress.status, prompt: detail ? item.prompt : nil,
                       answer: detail ? String(progress.answer.suffix(65536)) : nil, canStop: progress.canStop)
        }
        if request.method == "GET", path == "/api/state" {
            var tasks: [Row] = []
            for item in entries.reversed() {
                if let summary = try? await row(item, detail: false) { tasks.append(summary) }
            }
            guard valid(), projects.allSatisfy({ p in allowed.values.contains { $0.id == p.id } }) else {
                throw MacWebError.unauthorized
            }
            let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
            var notice: String?
            if projects.isEmpty { notice = zh ? "请先在 Mac 设置的通用页选择项目。" : "Choose projects in Mac Settings → General." }
            else if !source.webModelReady { notice = zh ? "请在 Mac 配置支持工具的主模型。" : "Configure a tool-capable primary model on your Mac." }
            return try .json(State(projects: projects, tasks: tasks, notice: notice))
        }
        if request.method == "POST", path == "/api/tasks" {
            let body = try fields(["projectID","operationID","text"])
            guard let id = UUID(uuidString: body["operationID"] ?? ""),
                  let grantID = UUID(uuidString: body["projectID"] ?? ""),
                  let text = body["text"]?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty, text.utf8.count <= 16384, !text.utf8.contains(0) else { throw MacWebError.bad }
            guard projects.contains(where: { $0.id == grantID }), let grant = allowed.values.first(where: { $0.id == grantID })
            else { throw MacWebError.forbidden }
            if let existing = entries.first(where: { $0.id == id }) {
                guard operations[id] == .create(grantID,text) else { throw MacWebError.conflict }
                return try .json(await row(existing, detail: true))
            }
            guard source.webModelReady else { throw MacWebError.unavailable }
            guard entries.count < 64 else { throw MacWebError.busy }
            guard try reserve(.create(grantID,text), id: id) else { throw MacWebError.conflict }
            let run = MacWebRun()
            guard await source.webStart(run, text: text, grant: grant, active: valid) else { throw MacWebError.unavailable }
            guard epoch == current, allowed[grant.project.id] === grant else { throw MacWebError.forbidden }
            let entry = Entry(id: id, owner: grant.project.id, grant: grant.id, run: run, prompt: text)
            entries.append(entry)
            guard valid() else { throw MacWebError.unauthorized }
            return try .json(await row(entry, detail: true))
        }
        let parts = path.components(separatedBy: "/")
        guard parts.count == 4 || parts.count == 5, parts.prefix(3) == ["","api","tasks"],
              let id = UUID(uuidString: parts[3]), let item = entries.first(where: { $0.id == id })
        else { throw MacWebError.missing }
        if request.method == "GET", parts.count == 4 { return try .json(await row(item, detail: true)) }
        guard request.method == "POST", parts.count == 5, parts[4] == "stop" else { throw MacWebError.missing }
        let body = try fields(["operationID"])
        guard let op = UUID(uuidString: body["operationID"] ?? "") else { throw MacWebError.bad }
        let before = try await row(item, detail: false)
        if try reserve(.stop(id), id: op) {
            guard before.canStop, source.webStop(item.run) else { throw MacWebError.conflict }
        }
        return try .json(await row(item, detail: true))
    }
}

#if FLOE_UNIFIED_MAC
import SwiftUI

struct MacWebUISettings: View {
    #if FLOE_MAC_HOST_SMOKE
    static var toggleFrame: CGRect?
    static var openFrame: CGRect?
    #endif
    @ObservedObject var workspace: HostAgentWorkspace
    @ObservedObject var web: MacWebUI
    @State private var projects: [MacWebProject] = []
    @State private var loading = false

    var body: some View {
        Section {
            HStack {
                Text("WebUI")
                Spacer()
                if web.enabled {
                    Button(MacPermissionsText.t("打开网页", "Open in Browser")) { web.openBrowser() }
                        .buttonStyle(.borderless)
                        .disabled(web.port == nil)
                        .accessibilityIdentifier("settings.general.webUI.open")
                        #if FLOE_MAC_HOST_SMOKE
                        .background(MacWorkbenchButtonFrameReader { Self.openFrame = $0 })
                        #endif
                }
                Toggle("WebUI", isOn: Binding(get: { web.enabled }, set: { on in
                    if on { web.enable(workspace) } else { web.disable() }
                }))
                .labelsHidden()
                .toggleStyle(.switch)
                .accessibilityIdentifier("settings.general.webUI.enabled")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { Self.toggleFrame = $0 })
                #endif
            }
            if web.enabled {
                DisclosureGroup(MacPermissionsText.t("项目访问", "Project Access")) {
                    if !loading && projects.isEmpty {
                        Text(MacPermissionsText.t("请先在侧栏添加项目。", "Add a project in the sidebar first."))
                            .foregroundStyle(.secondary)
                    }
                    ForEach(projects) { project in
                        let grant = web.allowed[project.id]
                        let selected = grant?.project.scope == project.scope
                        Toggle(project.name, isOn: Binding(get: { selected }, set: { web.setAllowed(project, $0) }))
                        if selected {
                            Toggle(MacPermissionsText.t("允许读取项目文件，写入前询问", "Read project files and ask before writing"),
                                   isOn: Binding(get: { grant?.files == true }, set: { web.setAllowed(project, true, files: $0) }))
                                .padding(.leading, 18)
                        }
                    }
                    Text(MacPermissionsText.t("审批和答题请回到 Mac。关闭网页访问后，任务继续运行。", "Approve and answer on your Mac. Tasks continue when web access is off."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            if web.failure {
                Text(MacPermissionsText.t("无法打开本机网页，请重试。", "Could not open the local page. Try again."))
                    .foregroundStyle(.orange)
            }
        }
        .task(id: web.enabled) {
            guard web.enabled else { projects = []; return }
            loading = true
            let current = await workspace.webProjects(nil)
            guard !Task.isCancelled else { return }
            projects = current
            loading = false
        }
    }
}
#endif
