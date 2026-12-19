// FloeAppTests — A02/A03 Studio move migration, B02 remote failure recovery,
// B04 session retirement fencing, and root-only background Studio centers.
//
// Target membership: add `Tests/FloeAppTests/Studio434SessionTests.swift` to
// the explicit FloeAppTests source list in `FloeAgent/project.yml` (Main-owned).
//
// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
@preconcurrency import Network
import Testing
import FloeCore
import FloeModels
import FloePersistence
import FloeTools
import FloeWorkspace
@testable import FloeApp

/// Single-file WebDAV peer for remote Studio write/readback fault injection.
/// All mutable state is confined to the listener queue.
private nonisolated final class Studio434DAVPeer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "org.floeagent.studio434.dav")
    private var data = Data()
    private var revision = 0
    private var tag: String { "\"r\(revision)\"" }
    private var offline = false
    private var nextPutStatus: Int?
    private var concurrentEdit: Data?
    private var dropReplyAfterPut = false
    private var dropConnectionAfterPut = false
    private var putCount = 0
    private var conditions: [String] = []

    var stored: Data { queue.sync { data } }
    var puts: Int { queue.sync { putCount } }
    var putConditions: [String] { queue.sync { conditions } }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .init("127.0.0.1"), port: .any)
        listener = try NWListener(using: parameters, on: .any)
    }

    func start() async throws -> URL {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { connection.cancel(); return }
            connection.start(queue: self.queue)
            self.receive(connection, partial: Data())
        }
        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    listener.stateUpdateHandler = nil
                    if let port = listener.port { continuation.resume(returning: port.rawValue) }
                    else { continuation.resume(throwing: URLError(.cannotConnectToHost)) }
                case .failed(let error):
                    listener.stateUpdateHandler = nil
                    continuation.resume(throwing: error)
                default: break
                }
            }
            listener.start(queue: queue)
        }
        guard let url = URL(string: "http://127.0.0.1:\(port)/dav") else { throw URLError(.badURL) }
        return url
    }

    func stop() { listener.cancel() }
    func serve(_ file: Data) { queue.sync { data = file; revision += 1 } }
    func setOffline(_ value: Bool) { queue.sync { offline = value } }
    func failNextPut(status: Int) { queue.sync { nextPutStatus = status } }
    func editDuringNextPut(_ file: Data) { queue.sync { concurrentEdit = file } }
    /// Commits the PUT, then drops connectivity so the readback GET fails.
    func loseReadbackAfterNextPut() { queue.sync { dropReplyAfterPut = true } }
    /// Applies a concurrent edit, then drops the PUT reply without storing ours.
    func raceEditAndDropPut(_ file: Data) { queue.sync { concurrentEdit = file; dropConnectionAfterPut = true } }

    private func receive(_ connection: NWConnection, partial: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] bytes, _, done, error in
            guard let self, let bytes, error == nil, !bytes.isEmpty, partial.count + bytes.count <= 2 << 20
            else { connection.cancel(); return }
            let request = partial + bytes
            guard let split = request.range(of: Data("\r\n\r\n".utf8)) else {
                if done { connection.cancel() } else { self.receive(connection, partial: request) }
                return
            }
            let lines = String(decoding: request[..<split.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let start = lines[0].split(separator: " ")
            var headers: [String: String] = [:]
            for line in lines.dropFirst() {
                let fields = line.split(separator: ":", maxSplits: 1)
                if fields.count == 2 { headers[fields[0].lowercased()] = fields[1].trimmingCharacters(in: .whitespaces) }
            }
            guard start.count == 3, let length = Int(headers["content-length"] ?? "0"), (0...2 << 20).contains(length)
            else { connection.cancel(); return }
            let body = request[split.upperBound...]
            guard body.count >= length else {
                if done { connection.cancel() } else { self.receive(connection, partial: request) }
                return
            }
            self.respond(connection, method: String(start[0]), path: String(start[1]),
                         headers: headers, body: Data(body.prefix(length)))
        }
    }

    private func respond(_ connection: NWConnection, method: String, path: String,
                         headers: [String: String], body: Data) {
        func send(_ status: String, _ payload: Data = Data(), mime: String = "application/octet-stream") {
            var reply = Data(("HTTP/1.1 \(status)\r\nConnection: close\r\nCache-Control: no-store\r\n"
                + "Content-Type: \(mime)\r\nContent-Length: \(payload.count)\r\nETag: \(tag)\r\n\r\n").utf8)
            reply.append(payload)
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
        guard !offline else { connection.cancel(); return }
        let file = "/dav/projects/report.floework"
        let directory = path == "/dav/projects" || path == "/dav/projects/"
        guard path == file || (method == "PROPFIND" && directory) else { send("404 Not Found"); return }
        switch method {
        case "PROPFIND":
            guard headers["depth"] == (directory ? "1" : "0") else { send("400 Bad Request"); return }
            let folder = directory ? "<d:response><d:href>/dav/projects/</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>" : ""
            let xml = """
            <d:multistatus xmlns:d="DAV:">\(folder)
            <d:response><d:href>\(file)</d:href><d:propstat><d:prop><d:resourcetype/>
            <d:getcontentlength>\(data.count)</d:getcontentlength><d:getetag>\(tag)</d:getetag>
            </d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response></d:multistatus>
            """
            send("207 Multi-Status", Data(xml.utf8), mime: "application/xml")
        case "GET":
            send("200 OK", data)
        case "PUT":
            putCount += 1
            conditions.append(headers["if-match"] ?? "")
            if let concurrentEdit {
                data = concurrentEdit; revision += 1; self.concurrentEdit = nil
                if dropConnectionAfterPut { dropConnectionAfterPut = false; connection.cancel(); return }
            }
            if let status = nextPutStatus {
                nextPutStatus = nil
                let reason = status == 507 ? "Insufficient Storage" : (status == 403 ? "Forbidden" : "Error")
                send("\(status) \(reason)")
                return
            }
            guard headers["if-match"] == tag else { send("412 Precondition Failed"); return }
            data = body
            revision += 1
            send("204 No Content")
            if dropReplyAfterPut { dropReplyAfterPut = false; offline = true }
        default:
            send("405 Method Not Allowed")
        }
    }
}

private final class Studio434Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}

@MainActor
private final class Studio434Fixture {
    let environment: AppEnvironment
    let store: SQLiteWorkspaceStore
    let root: URL
    let owner: WorkspaceRecord
    let center: WorkspaceCenter
    var records: [PersonalContentRecord] = []
    var workspaces: [UUID] = []
    var extraDirectories: [URL] = []

    init(label: String) async throws {
        environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        store = SQLiteWorkspaceStore(database: environment.database)
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Studio434-\(label)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        owner = try await WorkspaceCenter.ensureWorkspaceRecord(forDirectory: root, name: label, store: store)
        workspaces.append(owner.id)
        center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        try await center.openWorkspace(id: owner.id)
    }

    func makeScope() throws -> WorkspaceFileActionScope { try WorkspaceFileActionScope(center: center) }

    @discardableResult
    func track(_ record: PersonalContentRecord) -> PersonalContentRecord {
        if !records.contains(where: { $0.id == record.id }) { records.append(record) }
        return record
    }

    func makeWork(title: String, name: String, parent: String = "") async throws -> (PersonalContentRecord, String) {
        let work = try await PersonalContentService.shared.create(kind: .document, title: title)
        track(work)
        let path = try await WorkspaceProfessionalProject.create(work, name: name, parent: parent, scope: makeScope(), center: center)
        return (work, path)
    }

    func moveTool(for root: URL? = nil) -> WorkspaceMoveFileTool {
        let pinned = root ?? self.root
        return WorkspaceMoveFileTool(environment: WorkspaceToolEnvironment(rootProvider: { pinned }))
    }

    func toolContext(for root: URL? = nil) -> ToolContext {
        ToolContext(runID: UUID(), workspaceRootURL: root ?? self.root, cancellation: CancellationToken())
    }

    func exportedText(_ url: URL) async throws -> String {
        let restored = try await PortableWorkOriginal.restore(file: url).0
        track(restored)
        let file = try await PersonalContentService.shared.originalFile(restored.id)
        return try String(contentsOf: file, encoding: .utf8)
    }

    func archiveBytes(_ record: PersonalContentRecord) async throws -> Data {
        let stage = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: stage) }
        let file = stage.appendingPathComponent("Seed.floework")
        _ = try await PortableWorkOriginal.export(record, sourceID: record.id, target: file)
        return try Data(contentsOf: file)
    }

    func cleanup() async {
        let activeScope = try? WorkspaceFileActionScope(center: center)
        if let activeScope {
            for record in records {
                if let origin = WorkspaceProfessionalProject.origin(record.id) {
                    WorkspaceProfessionalProject.forget(origin.path, scope: activeScope)
                }
            }
        }
        center.closeCurrentWorkspace()
        for id in workspaces { try? await store.deleteWorkspace(id: id) }
        let library = try? await PersonalContentService.shared.library()
        for record in records {
            StudioProjectHistory.purge(record.id)
            if let library { _ = try? await library.softDelete(library.resolve(record.id).record) }
        }
        for directory in extraDirectories { try? FileManager.default.removeItem(at: directory) }
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor @Suite("Studio 434 move, remote recovery and session exit", .serialized)
struct Studio434SessionTests {
    private func withFixture(_ label: String, _ body: (Studio434Fixture) async throws -> Void) async throws {
        let fixture = try await Studio434Fixture(label: label)
        do {
            try await body(fixture)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    // MARK: - A02/A03 shared move migration

    @Test func assistantMoveMigratesParentDirectoryAndSurvivesWorkspaceSwitch() async throws {
        try await withFixture("MoveA") { fixture in
            let otherRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("Studio434-MoveB-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
            fixture.extraDirectories.append(otherRoot)
            let other = try await WorkspaceCenter.ensureWorkspaceRecord(
                forDirectory: otherRoot, name: "MoveB", store: fixture.store)
            fixture.workspaces.append(other.id)

            let (work, path) = try await fixture.makeWork(title: "移动原件", name: "说明", parent: "资料")
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: fixture.makeScope())
            let session = try fixture.center.attachStudio(project)
            session.begin()
            let source = try await PersonalContentService.shared.originalFile(work.id)
            try Data("第一版修改".utf8).write(to: source, options: .atomic)
            session.schedule()
            #expect(session.state == .waiting)
            #expect(!session.busy)

            // Assistant move of the parent directory (with a "./" spelling)
            // while the 2s debounce is pending migrates the live session.
            let output = try await fixture.moveTool().execute(
                .init(from: "./资料", to: "归档"), context: fixture.toolContext())
            #expect(output.summary.contains("moved=资料 -> 归档"))
            // The tool moves the directory. The child path belongs to the session receipt below.
            #expect(output.summary.contains(#""path":"归档""#))
            #expect(output.summary.contains(#""from":"资料""#))
            #expect(project.request.relativePath == "归档/说明.floework")
            #expect(fixture.center.studioSessions["归档/说明.floework"] === session)
            #expect(fixture.center.studioSessions["资料/说明.floework"] == nil)
            #expect(WorkspaceProfessionalProject.origin(work.id)
                    == .init(workspaceID: fixture.owner.id, path: "归档/说明.floework"))

            await session.flush()
            try #require(session.state == .saved)
            #expect(try await fixture.exportedText(fixture.root.appendingPathComponent("归档/说明.floework")) == "第一版修改")

            // Switch the UI to another workspace; an assistant move in A must
            // only touch A's binding/files, never B's visible center.
            try await fixture.center.openWorkspace(id: other.id)
            _ = try await fixture.moveTool().execute(
                .init(from: "归档/说明.floework", to: "归档/重命名.floework"), context: fixture.toolContext())
            #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("归档/说明.floework").path))
            #expect(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("归档/重命名.floework").path))
            #expect(WorkspaceProfessionalProject.origin(work.id)?.path == "归档/重命名.floework")
            #expect(fixture.center.currentWorkspace?.id == other.id)
            #expect(fixture.center.studioSessions.isEmpty)
        }
    }

    @Test func moveFileBlocksRemovingOrSwappingProjectSuffix() async throws {
        try await withFixture("Suffix") { fixture in
            let (work, path) = try await fixture.makeWork(title: "工程", name: "report")
            try Data("plain".utf8).write(to: fixture.root.appendingPathComponent("notes.txt"))
            try Data("eda".utf8).write(to: fixture.root.appendingPathComponent("board.floeeda"))
            let tool = fixture.moveTool()
            let context = fixture.toolContext()

            let rejected: [(String, String)] = [
                ("report.floework", "report"),
                ("report.floework", "report.txt"),
                ("report.floework", "report.floework.bak"),
                ("board.floeeda", "board.floegis"),
                ("notes.txt", "notes.floework")
            ]
            for (from, to) in rejected {
                do {
                    _ = try await tool.execute(.init(from: from, to: to), context: context)
                    Issue.record("Expected suffix refusal for \(from) -> \(to)")
                } catch let error as WorkspaceToolError {
                    guard case .invalidArguments = error else {
                        Issue.record("Expected invalidArguments, got \(error)")
                        continue
                    }
                }
                do {
                    try fixture.center.move(from: from, to: to)
                    Issue.record("IDE move should refuse \(from) -> \(to) too")
                } catch let error as WorkspaceToolError {
                    guard case .invalidArguments = error else {
                        Issue.record("Expected IDE invalidArguments, got \(error)")
                        continue
                    }
                }
            }
            #expect(try String(contentsOf: fixture.root.appendingPathComponent("notes.txt"), encoding: .utf8) == "plain")
            #expect(WorkspaceProfessionalProject.origin(work.id)?.path == path)

            // Keeping the exact project suffix across directories stays allowed.
            _ = try await tool.execute(.init(from: "report.floework", to: "sub/report.floework"), context: context)
            #expect(WorkspaceProfessionalProject.origin(work.id)?.path == "sub/report.floework")
        }
    }

    // MARK: - B02 remote failure recovery

    @Test func saveDiagnosticsSeparatesOfflineFromPersistentPermissionAndCapacity() {
        let offline = NetworkWorkspaceError(code: .networkUnreachable, stage: "write", retryable: true, safeDetail: "unreachable")
        #expect(StudioSaveDiagnostics.classify(offline, isRemote: true).state == .waiting)
        #expect(StudioSaveDiagnostics.classify(StudioSyncError.offline, isRemote: true).state == .waiting)
        #expect(StudioSaveDiagnostics.classify(URLError(.notConnectedToInternet), isRemote: true).state == .waiting)

        let denied = NetworkWorkspaceError(code: .authenticationFailed, stage: "write", retryable: false, safeDetail: "WebDAV returned HTTP 403.")
        let deniedResult = StudioSaveDiagnostics.classify(denied, isRemote: true)
        #expect(deniedResult.state == .failed)
        #expect(!deniedResult.detail.contains("networkMount."))
        #expect(deniedResult.detail.contains(FloeL10n.isChinese ? "权限" : "permission"))

        // WebDAV maps 507 to retryable 5xx, but capacity is persistent until freed.
        let full = NetworkWorkspaceError(code: .remoteRejected, stage: "write", retryable: true, safeDetail: "WebDAV returned HTTP 507.")
        let fullResult = StudioSaveDiagnostics.classify(full, isRemote: true)
        #expect(fullResult.state == .failed)
        #expect(fullResult.detail.contains(FloeL10n.isChinese ? "空间" : "storage"))

        #expect(StudioSaveDiagnostics.classify(CocoaError(.fileWriteOutOfSpace), isRemote: false).state == .failed)
        #expect(StudioSaveDiagnostics.classify(CocoaError(.fileWriteNoPermission), isRemote: false).state == .failed)
        #expect(StudioSaveDiagnostics.classify(StudioSyncError.copyRequired, isRemote: true).state == .failed)
        #expect(StudioSaveDiagnostics.classify(StudioSyncError.conflict, isRemote: true).state == .conflict)
    }

    @Test func webDAVPersistentErrorsEnterFailedAndRecoverOnRetryWhileOfflineWaits() async throws {
        let peer = try Studio434DAVPeer()
        defer { peer.stop() }
        let endpoint = try await peer.start()
        try await withFixture("DAV") { fixture in
            let seed = fixture.track(try await PersonalContentService.shared.create(kind: .document, title: "远端报告"))
            let initial = try await fixture.archiveBytes(seed)
            peer.serve(initial)
            let mount = try await fixture.center.addNetworkMount(
                name: "QA", transport: .webDAV, endpoint: endpoint, rootPath: "projects",
                username: "", password: "", readOnly: false)
            let path = mount.virtualRoot + "/report.floework"
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: fixture.makeScope())
            fixture.track(project.record)
            let session = try fixture.center.attachStudio(project)
            session.begin()
            let edit = try await PersonalContentService.shared.originalFile(project.record.id)

            try Data("权限失败后重试".utf8).write(to: edit, options: .atomic)
            peer.failNextPut(status: 403)
            await session.flush()
            #expect(session.state == .failed)
            #expect(session.detail?.contains("networkMount.") == false)
            #expect(session.detail?.contains(FloeL10n.isChinese ? "权限" : "permission") == true)
            #expect(peer.stored == initial)

            try Data("容量失败后重试".utf8).write(to: edit, options: .atomic)
            peer.failNextPut(status: 507)
            await session.flush()
            #expect(session.state == .failed)
            #expect(session.detail?.contains(FloeL10n.isChinese ? "空间" : "storage") == true)
            #expect(peer.stored == initial)

            peer.setOffline(true)
            await session.flush()
            #expect(session.state == .waiting)
            #expect(peer.stored == initial)

            peer.setOffline(false)
            await session.flush()
            try #require(session.state == .saved)
            let recovered = fixture.root.appendingPathComponent("recovered.floework")
            try peer.stored.write(to: recovered)
            #expect(try await fixture.exportedText(recovered) == "容量失败后重试")
        }
    }

    @Test func remoteConflictKeepsBothVersionsAndSaveWorkingCopyExportsLocalCopy() async throws {
        let peer = try Studio434DAVPeer()
        defer { peer.stop() }
        let endpoint = try await peer.start()
        try await withFixture("Conflict") { fixture in
            let seed = fixture.track(try await PersonalContentService.shared.create(kind: .document, title: "冲突原件"))
            peer.serve(try await fixture.archiveBytes(seed))
            let mount = try await fixture.center.addNetworkMount(
                name: "QA", transport: .webDAV, endpoint: endpoint, rootPath: "projects",
                username: "", password: "", readOnly: false)
            let path = mount.virtualRoot + "/report.floework"
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: fixture.makeScope())
            fixture.track(project.record)
            let session = try fixture.center.attachStudio(project)
            session.begin()
            let edit = try await PersonalContentService.shared.originalFile(project.record.id)

            let other = fixture.track(try await PersonalContentService.shared.create(kind: .document, title: "远端另一版"))
            let otherFile = try await PersonalContentService.shared.originalFile(other.id)
            try Data("远端另一版内容".utf8).write(to: otherFile, options: .atomic)
            let external = try await fixture.archiveBytes(other)
            peer.editDuringNextPut(external)
            try Data("本地冲突修改".utf8).write(to: edit, options: .atomic)
            await session.flush()

            #expect(session.state == .conflict)
            #expect(peer.stored == external)
            #expect(try String(contentsOf: edit, encoding: .utf8) == "本地冲突修改")

            let copyPath = try await session.saveWorkingCopy()
            #expect(!fixture.center.isNetworkWorkspacePath(copyPath))
            #expect(try await fixture.exportedText(fixture.root.appendingPathComponent(copyPath)) == "本地冲突修改")
            #expect(peer.stored == external)
            #expect(session.detail?.contains(FloeL10n.isChinese ? "两个版本" : "Both versions") == true)
        }
    }

    @Test func readbackFailureAfterPutReconcilesWithoutSecondPutOrOverwritingRace() async throws {
        let peer = try Studio434DAVPeer()
        defer { peer.stop() }
        let endpoint = try await peer.start()
        try await withFixture("Readback") { fixture in
            peer.serve(Data("v1".utf8))
            let mount = try await fixture.center.addNetworkMount(
                name: "QA", transport: .webDAV, endpoint: endpoint, rootPath: "projects",
                username: "", password: "", readOnly: false)
            let path = mount.virtualRoot + "/report.floework"
            let scope = try fixture.makeScope()
            let first = try await fixture.center.studioRead(path, scope: scope)
            let value = Data("v2-confirmed".utf8)

            peer.loseReadbackAfterNextPut()
            await #expect(throws: StudioSyncError.self) {
                _ = try await fixture.center.studioReplace(path, scope: scope, previous: first, data: value)
            }
            #expect(peer.stored == value)
            #expect(peer.puts == 1)
            peer.setOffline(false)
            let confirmed = try await fixture.center.studioReplace(path, scope: scope, previous: first, data: value)
            #expect(confirmed.data == value)
            #expect(peer.puts == 1)

            // A dropped PUT reply after a third-party edit must surface conflict,
            // never blindly overwrite the third-party bytes.
            peer.raceEditAndDropPut(Data("third-party".utf8))
            await #expect(throws: StudioSyncError.conflict) {
                _ = try await fixture.center.studioReplace(path, scope: scope, previous: confirmed, data: Data("ours".utf8))
            }
            #expect(peer.stored == Data("third-party".utf8))
            #expect(peer.puts == 2)
        }
    }

    // MARK: - B04 session exit fencing & live lookup

    @Test func retireFencesLateCommitsAndAttachRefusesDroppingUnsavedSession() async throws {
        try await withFixture("Retire") { fixture in
            let (work, path) = try await fixture.makeWork(title: "旧会话", name: "shared")
            let scope = try fixture.makeScope()
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: scope)
            let session = try fixture.center.attachStudio(project)
            session.begin()
            #expect(StudioProjectSession.live(id: work.id) === session)

            let source = try await PersonalContentService.shared.originalFile(work.id)
            try Data("尚未写回的编辑".utf8).write(to: source, options: .atomic)
            session.schedule()
            #expect(session.hasUnsavedWork)

            // Retiring hands unsaved local work to record-ID delivery and
            // removes only this session from the weak live index.
            let handedOff = Studio434Flag()
            let observer = NotificationCenter.default.addObserver(
                forName: Notification.Name("FloeStudioWorkCommitted"), object: nil, queue: nil
            ) { [id = work.id] note in
                if note.object as? UUID == id { handedOff.set() }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            fixture.center.closeCurrentWorkspace()
            #expect(handedOff.isSet)
            #expect(StudioProjectSession.live(id: work.id) == nil)
            #expect(session.center == nil)
            #expect(try String(contentsOf: source, encoding: .utf8) == "尚未写回的编辑")

            let gate = StudioWriteGate()
            let ticket = try gate.begin(root: fixture.root, relativePath: path, sessionID: session.sessionID)
            gate.invalidate(sessionID: session.sessionID)
            await #expect(throws: CancellationError.self) {
                try gate.assertWritable(fixture.root.appendingPathComponent(path))
            }
            gate.end(ticket)

            // Reopening recovers the Space working copy; a second project at
            // the same path cannot silently evict that unsaved session.
            try await fixture.center.openWorkspace(id: fixture.owner.id)
            let recovered = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: fixture.makeScope())
            #expect(recovered.record.id == work.id)
            let liveSession = try fixture.center.attachStudio(recovered)
            #expect(liveSession.state == .waiting)
            #expect(!liveSession.presenting)

            let other = fixture.track(try await PersonalContentService.shared.create(kind: .document, title: "替代工程"))
            let otherArchive = try await fixture.archiveBytes(other)
            WorkspaceProfessionalProject.forget(path, scope: try fixture.makeScope())
            try otherArchive.write(to: fixture.root.appendingPathComponent(path), options: .atomic)
            let replacement = try await WorkspaceProfessionalProject.open(
                path, center: fixture.center, scope: fixture.makeScope(), reloadOriginal: true)
            fixture.track(replacement.record)
            #expect(replacement.record.id != work.id)
            do {
                _ = try fixture.center.attachStudio(replacement)
                Issue.record("Unsaved session must not be silently retired by a replacement")
            } catch PersonalFileActionError.busy {
                #expect(fixture.center.studioSessions[path] === liveSession)
                #expect(StudioProjectSession.live(id: work.id) === liveSession)
            }
        }
    }

    // MARK: - Coordinator seams: configureStudioRoot + sandbox bookmarks

    @Test func configureStudioRootUsesLeaseWithoutMountsSharedStateOrLastOpened() async throws {
        try await withFixture("BgRoot") { fixture in
            let (work, path) = try await fixture.makeWork(title: "后台写回", name: "report")
            let origin = try #require(WorkspaceProfessionalProject.origin(work.id))
            let store = fixture.store
            let before = try #require(try await store.workspace(id: fixture.owner.id))

            let link = WorkspaceCenter.CloudWorkspaceLink(
                id: UUID(), name: "Remote", hostID: UUID(), remotePath: "docs",
                daemonPort: 8765, createdAt: Date(), cleanupOnConversationDelete: false)
            try JSONEncoder().encode([link]).write(
                to: fixture.root.appendingPathComponent(".floe-cloud-workspaces.json"), options: .atomic)

            let external = FileManager.default.temporaryDirectory
                .appendingPathComponent("Studio434-Mount-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: external, withIntermediateDirectories: true)
            fixture.extraDirectories.append(external)
            try Data("mounted".utf8).write(to: external.appendingPathComponent("item.txt"))
            // A project may not mount external folders. Simulate a different
            // registry owner so the root-only center must not inherit its mount.
            WorkspaceMountRegistry.shared.register(rootURL: fixture.root, mounts: [external.lastPathComponent: external])
            defer { WorkspaceMountRegistry.shared.unregister(rootURL: fixture.root) }
            #expect(!WorkspaceMountRegistry.shared.mounts(for: fixture.root).isEmpty)

            let lease = try await fixture.center.acquireDocumentRootOnly(before)
            let background = WorkspaceCenter(environment: fixture.environment, publishesSharedState: false)
            try background.configureStudioRoot(before, lease: lease)
            #expect(background.currentWorkspace?.id == before.id)
            #expect(background.isCloudWorkspacePath("Cloud/Remote/a.floework"))
            // No external mounts are activated on the root-only center.
            let mountName = external.lastPathComponent
            if let resolvedMount = try background.fileService?.guardResolver.resolve("Mounts/\(mountName)/item.txt") {
                #expect(!FileManager.default.fileExists(atPath: resolvedMount.path))
            }
            await #expect(throws: FloeError.self) {
                try background.configureStudioRoot(before, lease: lease)
            }
            let shared = WorkspaceCenter(environment: fixture.environment, publishesSharedState: true)
            await #expect(throws: FloeError.self) {
                try shared.configureStudioRoot(before, lease: lease)
            }

            let source = try await PersonalContentService.shared.originalFile(work.id)
            try Data("后台助手写回内容".utf8).write(to: source, options: .atomic)
            let bound = try await WorkspaceProfessionalProject.bound(work.id, origin: origin, center: background)
            try await bound.save(center: background)
            #expect(try await fixture.exportedText(fixture.root.appendingPathComponent(path)) == "后台助手写回内容")

            let after = try #require(try await store.workspace(id: fixture.owner.id))
            #expect(after.lastOpenedAt == before.lastOpenedAt)
            background.closeCurrentWorkspace()
            // Closing the isolated center leaves lease lifetime to the caller.
            #expect(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(path).path))
            lease.release()
        }
    }

    @Test func sandboxBookmarkProjectOpensAndLeasesWithoutExternalScope() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let store = SQLiteWorkspaceStore(database: environment.database)
        let sandboxRoot = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent("tmp/Studio434-Sandbox-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: sandboxRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandboxRoot) }
        #expect(WorkspaceCenter.isAppOwnedWorkspacePath(WorkspaceCenter.canonicalWorkspacePath(sandboxRoot)))
        #expect(!WorkspaceCenter.isAppOwnedWorkspacePath("/private/var/mobile/Library/Studio434External"))

        let owner = try await WorkspaceCenter.ensureWorkspaceRecord(forDirectory: sandboxRoot, name: "Sandbox", store: store)
        defer { Task { @MainActor in try? await store.deleteWorkspace(id: owner.id) } }
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        try await center.openWorkspace(id: owner.id)
        #expect(center.currentWorkspace?.id == owner.id)
        center.closeCurrentWorkspace()

        let lease = try await center.acquireMemorySourceRoot(owner)
        #expect(FileManager.default.fileExists(atPath: lease.root.path))
        await lease.release()
    }
}
#endif
