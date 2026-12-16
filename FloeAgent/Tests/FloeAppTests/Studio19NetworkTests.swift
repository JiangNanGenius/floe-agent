// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
@preconcurrency import Network
import Testing
import FloePersistence
import FloeWorkspace
@testable import FloeApp

/// Single-file DAV peer. All mutable state belongs to the listener queue.
/// Each request uses a new connection so a failed reply never reuses a socket.
private nonisolated final class StudioDAVPeer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "org.floeagent.studio19.dav")
    private var data = Data()
    private var revision = 0
    private var tag: String { (weakTag ? "W/" : "") + "\"r\(revision)\"" }
    private var weakTag = false
    private var unavailable = false
    private var loseReadback = false
    private var concurrentEdit: Data?
    private var changeAfterGet: Data?
    private var conditions: [String] = []
    var stored: Data { queue.sync { data } }
    var putConditions: [String] { queue.sync { conditions } }
    func serve(_ file: Data, weak: Bool = false) {
        queue.sync { data = file; revision += 1; weakTag = weak }
    }
    func editDuringNextPut(_ file: Data) { queue.sync { concurrentEdit = file } }
    func editDuringNextGet(_ file: Data) { queue.sync { changeAfterGet = file } }
    func disconnectAfterNextPut() { queue.sync { loseReadback = true } }
    func setOffline(_ value: Bool) { queue.sync { unavailable = value } }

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
            let method = String(start[0]), path = String(start[1])
            self.respond(connection, method: method, path: path, headers: headers, body: Data(body.prefix(length)))
        }
    }

    private func respond(_ connection: NWConnection, method: String, path: String, headers: [String: String], body: Data) {
        func send(_ status: String, _ payload: Data = Data(), mime: String = "application/octet-stream") {
            var reply = Data(("HTTP/1.1 \(status)\r\nConnection: close\r\nCache-Control: no-store\r\n"
                + "Content-Type: \(mime)\r\nContent-Length: \(payload.count)\r\nETag: \(tag)\r\n\r\n").utf8)
            reply.append(payload)
            connection.send(content: reply, completion: .contentProcessed { _ in connection.cancel() })
        }
        guard !unavailable else { connection.cancel(); return }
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
            if let changeAfterGet { data = changeAfterGet; self.changeAfterGet = nil; revision += 1 }
        case "PUT":
            conditions.append(headers["if-match"] ?? "")
            if let concurrentEdit { data = concurrentEdit; self.concurrentEdit = nil; revision += 1 }
            guard !weakTag, headers["if-match"] == tag else { send("412 Precondition Failed"); return }
            data = body
            revision += 1
            send("204 No Content")
            if loseReadback { loseReadback = false; unavailable = true }
        default: send("405 Method Not Allowed")
        }
    }
}

@MainActor @Suite(.serialized)
struct Studio19NetworkTests {
    private func withWorkspace(_ body: @MainActor (WorkspaceCenter, WorkspaceFileActionScope) async throws -> Void) async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        let id = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: id, title: "Studio DAV QA", createdAt: now, updatedAt: now))
        func cleanup() async {
            for mount in center.networkWorkspaceMounts { try? await center.removeNetworkMount(id: mount.id) }
            let root = center.currentRootURL
            center.closeCurrentWorkspace()
            try? await environment.conversationStore.deleteConversation(id: id)
            if let root { try? FileManager.default.removeItem(at: root) }
        }
        do {
            _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: id, title: "Studio DAV QA")
            try await environment.conversationStore.setArchived(id: id, archived: true)
            try await center.openTaskWorkspace(conversationID: id)
            try await body(center, WorkspaceFileActionScope(center: center))
            await cleanup()
        } catch { await cleanup(); throw error }
    }

    private func mount(_ endpoint: URL, center: WorkspaceCenter, readOnly: Bool = false) async throws -> String {
        let mount = try await center.addNetworkMount(name: "QA", transport: .webDAV, endpoint: endpoint,
            rootPath: "projects", username: "", password: "", readOnly: readOnly)
        return mount.virtualRoot + "/report.floework"
    }

    @Test func webDAVSessionRetriesOfflineEditsAndKeepsBothOnRacingWrite() async throws {
        let peer = try StudioDAVPeer()
        defer { peer.stop() }
        let endpoint = try await peer.start()
        let library = try await PersonalContentService.shared.library()
        var records: [PersonalContentRecord] = []
        func cleanup() async {
            for record in records { _ = try? await library.softDelete(library.resolve(record.id).record) }
        }
        do {
            try await withWorkspace { center, scope in
                let seed = try await PersonalContentService.shared.create(kind: .document, title: "报告")
                records.append(seed)
                let source = try await PersonalContentService.shared.originalFile(seed.id)
                let original = Data("QA 第一版".utf8)
                try original.write(to: source, options: .atomic)
                let archive = scope.root.appendingPathComponent("initial.floework")
                _ = try await PortableWorkOriginal.export(seed, sourceID: seed.id, target: archive)
                let initial = try Data(contentsOf: archive)
                peer.serve(initial)
                let path = try await mount(endpoint, center: center)
                let project = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
                records.append(project.record)
                #expect(project.isRemote)
                #expect(project.record.id != seed.id)
                let session = try center.attachStudio(project)
                session.begin()
                let edit = try await PersonalContentService.shared.originalFile(project.record.id)
                #expect(try Data(contentsOf: edit) == original)
                let second = Data("本地修改，请在网络恢复后写回。".utf8)
                peer.setOffline(true)
                try second.write(to: edit, options: .atomic)
                await session.flush()
                #expect(session.state == .waiting)
                #expect(peer.stored == initial)
                #expect(try Data(contentsOf: edit) == second)
                peer.setOffline(false)
                peer.disconnectAfterNextPut()
                await session.flush()
                #expect(session.state == .waiting)
                #expect(peer.stored != initial)
                #expect(peer.putConditions == ["\"r1\""])
                peer.setOffline(false)
                await session.flush()
                try #require(session.state == .saved)
                #expect(peer.putConditions == ["\"r1\""])
                let recovered = scope.root.appendingPathComponent("independent.floework")
                try peer.stored.write(to: recovered)
                let restored = try await PortableWorkOriginal.restore(file: recovered).0
                records.append(restored)
                let independentlyRead = try await PersonalContentService.shared.originalFile(restored.id)
                #expect(try Data(contentsOf: independentlyRead) == second)
                let reopened = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
                if reopened.record.id != project.record.id { records.append(reopened.record) }
                #expect(reopened.record.id == project.record.id)
                peer.editDuringNextPut(initial)
                let third = Data("另一个版本".utf8)
                try third.write(to: edit, options: .atomic)
                await session.end()
                #expect(session.state == .conflict)
                #expect(peer.putConditions == ["\"r1\"", "\"r2\""])
                #expect(peer.stored == initial)
                #expect(try Data(contentsOf: edit) == third)
                peer.serve(initial, weak: true)
                let copy = try await WorkspaceProfessionalProject.importCopy(path, scope: scope, center: center)
                records.append(copy)
                let imported = try await PersonalContentService.shared.originalFile(copy.id)
                #expect(try Data(contentsOf: imported) == original)
                #expect(copy.id != project.record.id)
            }
            await cleanup()
        } catch { await cleanup(); throw error }
    }

    @Test func sameLengthReadRaceAndDifferentMountCannotReuseWriteAuthority() async throws {
        let peer = try StudioDAVPeer()
        defer { peer.stop() }
        let endpoint = try await peer.start()
        try await withWorkspace { center, scope in
            peer.serve(Data([0, 1, 2]))
            let first = try await mount(endpoint, center: center)
            peer.editDuringNextGet(Data([3, 4, 5]))
            do {
                _ = try await center.studioRead(first, scope: scope)
                Issue.record("Read accepted a stale body after its strong ETag changed")
            } catch StudioSyncError.conflict {}
            let stable = try await center.studioRead(first, scope: scope)
            #expect(stable.data == Data([3, 4, 5]))
            let second = try await mount(endpoint, center: center)
            try #require(first != second)
            do {
                _ = try await center.studioReplace(second, scope: scope, previous: stable, data: Data([6]))
                Issue.record("Another mount reused the original mount's authority")
            } catch StudioSyncError.conflict {}
            #expect(peer.putConditions.isEmpty)
            #expect(peer.stored == stable.data)
        }
    }

    @Test func webDAVReadbackLossIsReconciledWithoutASecondPut() async throws {
        let peer = try StudioDAVPeer()
        defer { peer.stop() }
        let endpoint = try await peer.start()
        try await withWorkspace { center, scope in
            peer.serve(Data([0, 1, 2]))
            let path = try await mount(endpoint, center: center)
            let first = try await center.studioRead(path, scope: scope)
            let value = Data(repeating: 0xfa, count: 90_000)
            peer.disconnectAfterNextPut()
            do {
                _ = try await center.studioReplace(path, scope: scope, previous: first, data: value)
                Issue.record("Unverified write reported as saved")
            } catch let error as NetworkWorkspaceError {
                #expect(error.code == .networkUnreachable && error.retryable)
            } catch StudioSyncError.offline {
                // The client may normalize a lost reply to a pending save.
            } catch {
                let failure = error as NSError
                #expect(failure.domain == NSURLErrorDomain && failure.code == NSURLErrorNetworkConnectionLost)
            }
            #expect(peer.stored == value)
            peer.setOffline(false)
            let confirmed = try await center.studioReplace(path, scope: scope, previous: first, data: value)
            #expect(confirmed.data == value)
            #expect(confirmed.version == "\"r2\"")
            peer.serve(Data([4, 5, 6]))
            do {
                _ = try await center.studioReplace(path, scope: scope, previous: confirmed, data: value)
                Issue.record("Stale project replaced an external edit")
            } catch StudioSyncError.conflict {}
            #expect(peer.putConditions == ["\"r1\""])
            #expect(peer.stored == Data([4, 5, 6]))
        }
    }

    @Test func weakETagAndReadOnlyMountNeverPut() async throws {
        let peer = try StudioDAVPeer()
        defer { peer.stop() }
        let endpoint = try await peer.start()
        try await withWorkspace { center, scope in
            for readOnly in [false, true] {
                peer.serve(Data([0, 1, 2]), weak: !readOnly)
                let path = try await mount(endpoint, center: center, readOnly: readOnly)
                let file = try await center.studioRead(path, scope: scope)
                #expect(file.version == nil)
                do {
                    _ = try await center.studioReplace(path, scope: scope, previous: file, data: Data([3]))
                    Issue.record("An unversioned or read-only file was updated")
                } catch StudioSyncError.copyRequired {}
                do {
                    _ = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
                    Issue.record("Unverified source opened for in-place editing")
                } catch StudioSyncError.copyRequired {}
            }
            #expect(peer.putConditions.isEmpty)
        }
    }
}
#endif
