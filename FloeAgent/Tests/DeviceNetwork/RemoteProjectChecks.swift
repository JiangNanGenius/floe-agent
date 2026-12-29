// SPDX-License-Identifier: MPL-2.0
// Standalone Swift 6 client checks. Run via run_checks.sh.
// Real host and ledger, with isolated fixture projects and scripted task results.
import CryptoKit
import Foundation
import FloeDeviceLink
@testable import FloeDeviceSync

@MainActor
private final class HostFixture {
    var project = DeviceTaskProject(projectID: UUID(), grantID: UUID(), name: "North", files: true)
    let peer = "desktop"
    let conversation = UUID(), run = UUID()
    // In an isolated retrieval-only run Foundation may ignore TMPDIR.
    // Keep the same per-fixture UUID and never clear the supplied parent.
    let root: URL = {
        let parent: URL
        if CommandLine.arguments.dropFirst().elementsEqual(["--retrieval-only"]),
           let path = ProcessInfo.processInfo.environment["FLOE_RETRIEVAL_TMP"], path.hasPrefix("/") {
            parent = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            parent = FileManager.default.temporaryDirectory
        }
        return parent.appendingPathComponent(UUID().uuidString, isDirectory: true)
    }()
    var detail: DeviceRemoteTaskDetail
    var mutations: [UUID] = []
    var requests: [DeviceTaskRequest] = []
    var noRoute = false, lostReply = false, expired = false, revoked = false
    var failChunk = false, corrupt = false
    var delayLastChunk = false
    var holdProgress = false
    var holdOperation: DeviceTaskRequest.Operation?
    var missingFile = false
    var emptyDirectory = false
    var delayed: CheckedContinuation<Void, Never>?
    var released = false
    var file = Data(repeating: 51, count: 405_001)

    init() {
        detail = .init(conversationID: conversation, title: "North",
                       run: .init(runID: run, answerText: "first"))
    }

    lazy var host = DeviceTaskHost(directory: root.appendingPathComponent("host"), projects: { [unowned self] id in
        guard id == "phone", !revoked else { throw DeviceHistorySyncError.notShared }
        return emptyDirectory ? [] : [project]
    }, mutate: { [unowned self] _, request in
        let id = request.operationID!
        mutations.append(id)
        var result: DeviceRemoteControlResponse?
        switch request.command {
        case .steer: result = .steer(.init(operationID: id, accepted: true))
        case .answerQuestion, .cancelQuestion: result = .question(.init(operationID: id, accepted: true))
        case .resolveApproval: result = .approval(.init(operationID: id, accepted: true))
        case .stop: result = .stop(.init(operationID: id, accepted: true))
        case nil: precondition(request.text == "Build north")
        default: preconditionFailure()
        }
        return .init(operationID: id, state: .accepted, conversationID: conversation, runID: run, response: result)
    }, snapshot: { [unowned self] _, _ in detail },
       result: { [unowned self] _, request in
           if request.path != nil && missingFile { throw DeviceHistorySyncError.notShared }
           return request.path == nil ? Data("完成".utf8) : file
       })

    func session(journal: RemoteWorkJournal? = nil) -> RemoteProjectSession {
        .init(peer: peer, journal: journal ?? .init(directory: root.appendingPathComponent("index")), folder: root) {
            [unowned self] request, peer in
            precondition(peer == self.peer)
            self.requests.append(request)
            if self.noRoute { throw DeviceHistorySyncError.disconnected }
            if self.expired && request.after != nil {
                self.expired = false
                throw DeviceHistorySyncError.cursorExpired
            }
            if request.offset == 393216, self.failChunk {
                self.failChunk = false
                throw DeviceHistorySyncError.disconnected
            }
            let payload = try await self.host.handle("phone", payload: JSONEncoder().encode(request))
            // Hold an already-authorized reply beyond revocation. Transport may
            // complete an in-flight receive even after the caller cancelled.
            if self.holdOperation == request.operation || (self.delayLastChunk && request.offset == 393216)
                || (self.holdProgress && request.operation == .progress) {
                await withCheckedContinuation { self.delayed = $0 }
                self.released = true
            }
            if self.lostReply {
                self.lostReply = false
                throw DeviceHistorySyncError.disconnected
            }
            var reply = try JSONDecoder().decode(DeviceTaskReply.self, from: payload)
            if self.corrupt, request.offset == 393216 { reply.digest = String(repeating: "0", count: 64) }
            return reply
        }
    }
}

@main
struct RemoteProjectChecks {
    @MainActor static func main() async throws {
        if CommandLine.arguments.count == 3 {
            try await coldStart(stage: CommandLine.arguments[1], root: URL(fileURLWithPath: CommandLine.arguments[2]))
            return
        }
        try await verifyJournalFences(holdReceipt: false)
        try await verifyJournalFences(holdReceipt: true)
        try await verifyRetrieval()
        if CommandLine.arguments.dropFirst().elementsEqual(["--retrieval-only"]) { return }
        try verifyWire()
        try await verifyLocalPeers()
        let f = HostFixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        var client = f.session()
        await client.refresh()
        precondition(client.selected == nil)
        await client.create("Build north")
        precondition(f.mutations.isEmpty)
        client.select(f.project)
        f.lostReply = true
        await client.create("Build north")
        precondition(client.pending != nil && !client.canRetry && f.mutations.count == 1)
        client = f.session()
        await client.refresh()
        client.select(f.project)
        await client.refresh()
        precondition(f.requests.suffix(2).map(\.operation) == [.receipt, .progress])
        precondition(client.detail?.run?.answerText == "first" && client.tasks.count == 1)
        await client.refresh()
        precondition(f.requests.last?.after != nil && client.detail?.run?.answerText == "first")
        f.expired = true
        f.detail.run?.answerText = "second"
        await client.refresh()
        precondition(f.requests.last?.after == nil && client.detail?.run?.answerText == "second")

        let start = ContinuousClock.now
        for i in 1...20 {
            let before = ContinuousClock.now
            f.noRoute = true
            await client.refresh()
            precondition(client.state == .reconnecting)
            f.detail.run?.answerText = "round \(i)"
            f.noRoute = false
            await client.refresh()
            precondition(client.detail?.run?.answerText == "round \(i)" && before.duration(to: .now) < .seconds(15))
        }
        print("20 simulated transport drops + snapshot replacements:", start.duration(to: .now))

        client.suspend()
        precondition(client.detail == nil && client.selected == nil && client.tasks.isEmpty)
        client.resume()
        await client.refresh()
        precondition(client.detail?.conversationID == f.conversation && f.requests.last?.after == nil)
        let id = UUID()
        f.noRoute = true
        await client.control(.steer(operationID: id, conversationID: f.conversation, runID: f.run, text: "Revise"))
        f.noRoute = false
        client = f.session()
        await client.refresh()
        client.select(f.project)
        await client.retry()
        precondition(f.mutations.count == 1)
        await client.refresh()
        precondition(client.canRetry && f.requests.last(where: { $0.operationID == id })?.operation == .receipt)
        await client.retry()
        precondition(f.mutations.last == id && client.pending == nil)
        client.open(f.conversation)
        let q = DeviceRemoteQuestion(requestID: "Q", conversationID: f.conversation, runID: f.run,
                                     toolCallID: "T", questions: [.init(questionID: "1", text: "Size?")])
        f.detail.pendingQuestion = q
        await client.refresh()
        var stale = q.target(for: q.questions[0])
        stale.expectedRevision += 1
        await client.control(.answerQuestion(operationID: UUID(), target: stale, answer: .init(freeText: "20")))
        precondition(f.mutations.count == 2)
        await client.control(.answerQuestion(operationID: UUID(), target: q.target(for: q.questions[0]),
                                              answer: .init(freeText: "20")))
        f.detail.pendingQuestion?.questions[0].answerSensitivity = .credential
        await client.refresh()
        await client.control(.answerQuestion(operationID: UUID(), target: q.target(for: q.questions[0]),
                                              answer: .init(freeText: "blocked")))
        precondition(f.mutations.count == 3)
        await client.control(.cancelQuestion(operationID: UUID(), conversationID: f.conversation,
                                             runID: f.run, requestID: "Q"))
        f.detail.pendingQuestion = nil
        f.detail.pendingApproval = .init(conversationID: f.conversation, runID: f.run, workspaceID: f.project.projectID,
                                         callID: "approve", toolName: "example")
        await client.refresh()
        await client.control(.resolveApproval(operationID: UUID(), conversationID: f.conversation,
                                             runID: f.run, callID: "approve", decision: .allow()))
        f.detail.pendingApproval = nil
        await client.control(.stop(operationID: UUID(), conversationID: f.conversation, runID: f.run))
        precondition(Set(f.mutations).count == 6 && client.pending == nil)
        f.detail.run?.phase = .ended
        f.detail.lastTerminal = .init(runID: f.run, conversationID: f.conversation, outcome: .completed, confirmed: true)
        await client.refresh()
        for bad in ["/secret", "a/../b", ".env", "a//b", "a\\b", "a/", "secret.pem", "folder/a.p12"] {
            client.fetch(path: bad)
            precondition(!client.downloading)
        }
        client.fetch(path: nil)
        try await waitForDownload(client)
        let replyURL = client.result!
        let response = try Data(contentsOf: replyURL)
        precondition(response == Data("完成".utf8))
        f.corrupt = true
        client.fetch(path: "outputs/report.pdf")
        try await waitForDownload(client)
        precondition(client.result == replyURL && client.resultPath == nil && client.notice == .invalidResult)
        precondition((try? Data(contentsOf: replyURL)) == response)
        f.corrupt = false
        f.failChunk = true
        client.fetch(path: "outputs/report.pdf")
        try await waitForDownload(client)
        let url = client.result!
        let file = try Data(contentsOf: url)
        precondition(file == f.file && f.requests.suffix(2).map(\.offset) == [393216, 393216])
        let old = f.project
        f.delayLastChunk = true
        client.fetch(path: "outputs/report.pdf")
        for _ in 0..<300 where f.delayed == nil { try await Task.sleep(for: .milliseconds(10)) }
        guard let late = f.delayed else { preconditionFailure("Missing final chunk") }
        precondition(client.downloading && client.received == 393216)
        f.revoked = true
        await client.refresh()
        precondition(client.state == .revoked && client.selected == nil && client.detail == nil && client.result == nil)
        late.resume()
        for _ in 0..<300 where !f.released { try await Task.sleep(for: .milliseconds(10)) }
        precondition(f.released && !client.downloading && client.result == nil && client.received == 0)
        f.revoked = false
        f.project = .init(projectID: old.projectID, grantID: UUID(), name: old.name, files: true)
        // Regranting the same project cannot revive the previous task, even
        // if the old conversation and run identifiers are known.
        for grant in [old, f.project] {
            for request in [DeviceTaskRequest.progress(project: grant, conversationID: f.conversation, after: nil),
                            .result(project: grant, conversationID: f.conversation, runID: f.run, offset: 0, path: nil),
                            .receipt(project: grant, operationID: f.mutations[0])] {
                do {
                    _ = try await f.host.handle("phone", payload: JSONEncoder().encode(request))
                    preconditionFailure("Old task exposed after regrant")
                } catch DeviceHistorySyncError.notShared { }
            }
        }
        client = f.session()
        await client.refresh()
        client.select(f.project)
        precondition(client.tasks.isEmpty && client.pending == nil)
        try await Task.sleep(for: .milliseconds(100))
        precondition(!FileManager.default.fileExists(atPath: url.path))
        let leftover = try FileManager.default.contentsOfDirectory(atPath: f.root.path)
        precondition(Set(leftover).isSubset(of: ["host", "index"]))
        print("PASS late final chunk discarded, old task progress/result/receipt denied across grants")
        print("PASS explicit selection, cold receipt, same-ID retry, cursor, controls, grant cleanup, digest and chunk resume")
    }

    @MainActor private static func waitForDownload(_ client: RemoteProjectSession) async throws {
        for _ in 0..<500 where client.downloading { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!client.downloading)
    }
}

extension RemoteProjectChecks {
    @MainActor private static func coldStart(stage: String, root: URL) async throws {
        let project = DeviceTaskProject(projectID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
                                        grantID: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!,
                                        name: "Cold", files: false)
        let marker = root.appendingPathComponent("operation")
        let journal = RemoteWorkJournal(directory: root.appendingPathComponent("client"))
        let observed = Counters()
        let subject = RemoteProjectSession(peer: "computer", journal: journal, folder: root) { request, _ in
            var reply = DeviceTaskReply(request.operation)
            switch request.operation {
            case .directory: reply.projects = stage == "revoke" ? [] : [project]
            case .create:
                precondition(stage == "send")
                let disk = RemoteWorkJournal(directory: root.appendingPathComponent("client"))
                try disk.prune { _ in false }
                precondition(disk.pending.first?.id == request.operationID)
                try Data(request.operationID!.uuidString.utf8).write(to: marker, options: .withoutOverwriting)
                throw DeviceHistorySyncError.disconnected
            case .receipt:
                let saved = try String(contentsOf: marker, encoding: .utf8)
                precondition(request.operationID?.uuidString == saved)
                observed.round += 1
                reply.receipt = .init(operationID: request.operationID!, state: .pending)
            default: preconditionFailure()
            }
            return reply
        }
        await subject.refresh()
        if stage == "revoke" || stage == "after" {
            precondition(journal.pending.isEmpty && journal.tasks.isEmpty)
            let bytes = try Data(contentsOf: root.appendingPathComponent("client/operations.json"))
            precondition(tryNoPending(bytes))
            print("PASS process", stage)
            return
        }
        subject.select(project)
        if stage == "send" { await subject.create("Unacknowledged request") }
        else {
            await subject.refresh()
            await subject.retry()
            precondition(observed.round == 1 && !subject.canRetry)
        }
        precondition(journal.pending.count == 1)
        print("PASS process", stage)
    }

    private static func tryNoPending(_ data: Data) -> Bool {
        guard let index = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let pending = index["pending"] as? [Any] else { return false }
        return pending.isEmpty
    }

    private static func verifyWire() throws {
        let root = URL(fileURLWithPath: "docs/vectors/device-network-v2")
        for name in ["tasks", "network"] {
            let data = try Data(contentsOf: root.appendingPathComponent(name + ".json"))
            let cases = try JSONSerialization.jsonObject(with: data) as! [String: Any]
            for entry in cases["cases"] as! [[String: Any]] {
                func frame(_ key: String) -> Data? {
                    guard let frame = entry[key] as? [String: Any], let raw = frame["remotePayload"] as? String else { return nil }
                    return Data(base64Encoded: raw)
                }
                if name == "tasks" {
                    let request = try JSONDecoder().decode(DeviceTaskRequest.self, from: frame("wireRequest")!)
                    try request.validate()
                    if let reply = frame("wireResponse") {
                        try JSONDecoder().decode(DeviceTaskReply.self, from: reply).validate(for: request)
                    }
                } else {
                    let message = try JSONDecoder().decode(DeviceNetworkMessage.self, from: frame("wireRequest")!)
                    if let reply = frame("wireResponse") {
                        try JSONDecoder().decode(DeviceNetworkMessage.self, from: reply).checkReply(to: message)
                    }
                }
            }
        }
        print("PASS Swift protocol frames")
    }

    @MainActor private static func verifyLocalPeers() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ name: String) -> DeviceHistorySyncCenter {
            let key = FloeDeviceLinkIdentity.generate().privateKeyBytes()
            return .init(settingsURL: root.appendingPathComponent(name + ".json"),
                         identityStorage: .init(load: { key }, save: { _ in preconditionFailure() }),
                         source: .init(list: { _ in [] }, export: { _, _ in Data() }),
                         localTasks: { [] }, importHistory: { _, _ in 0 })
        }
        let mobile = make("client"), computer = make("host")
        let primary = make("primary"), backup = make("backup"), member = make("member")
        let project = DeviceLocalProject(id: UUID(), name: "North", scope: "fixture")
        let task = UUID(), run = UUID()
        let counts = Counters()
        computer.installTaskHost(.init(directory: root.appendingPathComponent("ledger"), projects: { [weak computer] id in
            guard let computer else { throw DeviceHistorySyncError.unavailable }
            return try await computer.grantedProjects(for: id)
        }, mutate: { _, request in
            counts.creates += 1
            return .init(operationID: request.operationID!, state: .accepted, conversationID: task, runID: run)
        }, snapshot: { _, request in
            guard request.conversationID == task else { throw DeviceHistorySyncError.notShared }
            return .init(conversationID: task, title: "Remote", run: .init(runID: run, answerText: "round \(counts.round)"))
        }, result: { _, _ in Data() }), projects: { [project] })
        await computer.activate()
        await computer.setEnabled(true)
        await mobile.activate()
        await mobile.setEnabled(true)
        do {
            guard let phone = mobile.fingerprint, let peer = computer.fingerprint,
                  let phoneCode = mobile.pairingCode, let peerCode = computer.pairingCode else {
                throw DeviceHistorySyncError.unavailable
            }
            // Keep test packets on the host, even if Iroh advertises a VPN address.
            func localTicket(_ code: String) throws -> DeviceHistoryPairingTicket {
                let address = try DeviceHistoryPairingTicket(code: code).address
                guard let port = address.directAddresses.first?.split(separator: ":").last,
                      UInt16(port) != nil else { throw DeviceHistorySyncError.unavailable }
                return .init(address: .init(endpointID: address.endpointID, directAddresses: ["127.0.0.1:\(port)"]))
            }
            await mobile.pair(try localTicket(peerCode), named: "Computer")
            await computer.pair(try localTicket(phoneCode), named: "Client")
            var roles = computer.networkRoles
            roles.executor = true
            await computer.setNetworkRoles(roles)
            let client = RemoteProjectSession(peer: peer, journal: .init(directory: root.appendingPathComponent("bookmarks")),
                                              folder: root, exchange: { request, peer in
                do { return try await mobile.deviceTask(request, from: peer) }
                catch { print(request.operation, String(describing: error)); throw error }
            })
            await client.refresh()
            for _ in 0..<3 where client.state == .reconnecting {
                try await Task.sleep(for: .milliseconds(100))
                await client.refresh(forceDirectory: true)
            }
            guard client.state == .revoked else { throw DeviceHistorySyncError.disconnected }
            await computer.setTaskAccess(project, for: phone, enabled: true)
            precondition(computer.peers.first?.trustsRemoteControl == false)
            await client.refresh(forceDirectory: true)
            guard let authorized = client.projects.first, !authorized.files else { throw DeviceHistorySyncError.notShared }
            client.select(authorized)
            await client.create("Build north")
            await client.refresh()
            precondition(client.detail?.conversationID == task)
            var times: [Duration] = []
            for i in 1...20 {
                counts.round = i
                let start = ContinuousClock.now
                await computer.pause()
                await computer.activate()
                repeat {
                    await client.refresh()
                    if client.detail?.run?.answerText == "round \(i)" { break }
                    try await Task.sleep(for: .milliseconds(100))
                } while start.duration(to: .now) < .seconds(15)
                let elapsed = start.duration(to: .now)
                guard client.detail?.run?.answerText == "round \(i)", elapsed < .seconds(15) else {
                    print("Failed at round", i, client.state, elapsed)
                    throw DeviceHistorySyncError.disconnected
                }
                times.append(elapsed)
            }
            precondition(counts.creates == 1)
            print("PASS 20 same-machine Iroh restarts, max:", times.max()!)
            // Exercise the same roster and role APIs that back the device list.
            // The executor remains directly reachable while directory availability changes.
            await member.activate()
            await member.setEnabled(true)
            let centers = [primary, backup]
            for (index, center) in centers.enumerated() {
                await center.activate()
                await center.setEnabled(true)
                let ticket = try localTicket(center.pairingCode!)
                await mobile.pair(ticket, named: "Center \(index)")
                await member.pair(ticket, named: "Center \(index)")
                await center.pair(try localTicket(phoneCode), named: "Phone")
                await center.pair(try localTicket(member.pairingCode!), named: "Member")
                var config = center.networkRoles
                config.center = true
                await center.setNetworkRoles(config)
                await center.setNetworkAccess(phone, directory: true, forwarding: false)
                await center.setNetworkAccess(member.fingerprint!, directory: true, forwarding: false)
            }
            var routes = mobile.networkRoles
            routes.primary = primary.fingerprint
            routes.backup = backup.fingerprint
            routes.name = "Discovered"
            await member.setNetworkRoles(routes)
            for _ in 0..<60 where member.connectedCenters.count != 2 { try await Task.sleep(for: .milliseconds(100)) }
            guard member.connectedCenters.count == 2 else { throw DeviceHistorySyncError.disconnected }
            routes.name = "Phone"
            await mobile.setNetworkRoles(routes)
            for _ in 0..<60 where mobile.connectedCenters.count != 2 { try await Task.sleep(for: .milliseconds(100)) }
            guard mobile.connectedCenters.count == 2,
                  mobile.networkMembers.count == 1, let candidate = mobile.networkMembers.first,
                  try candidate.address().endpointID == member.fingerprint else { throw DeviceHistorySyncError.invalidResponse }
            precondition(!mobile.peers.contains { $0.id == member.fingerprint })
            try await mobile.pairMember(candidate)
            precondition(mobile.peers.last?.id == member.fingerprint && mobile.peers.last?.trustsRemoteControl == false)
            do {
                _ = try await mobile.deviceTask(.directory, from: routes.primary!)
                throw DeviceHistorySyncError.invalidResponse
            } catch DeviceHistorySyncError.unsupportedVersion {}
            var switches: [Duration] = []
            for turn in 1...20 {
                let start = ContinuousClock.now
                let target = turn % 2
                let expected = target == 1 ? routes.backup! : routes.primary!
                client.suspend()
                await mobile.pause()
                await centers[1 - target].pause()
                await centers[target].activate()
                await mobile.activate()
                client.resume()
                counts.round += 1
                repeat {
                    if mobile.connectedCenters == [expected] {
                        await client.refresh()
                        if client.detail?.run?.answerText == "round \(counts.round)" { break }
                    }
                    try await Task.sleep(for: .milliseconds(100))
                } while start.duration(to: .now) < .seconds(15)
                let elapsed = start.duration(to: .now)
                guard mobile.connectedCenters == [expected], mobile.networkRoles == routes,
                      client.detail?.run?.answerText == "round \(counts.round)",
                      client.detail?.conversationID == task, counts.creates == 1, elapsed < .seconds(15) else {
                    print("Failed directory recovery", turn, client.state, elapsed)
                    throw DeviceHistorySyncError.disconnected
                }
                switches.append(elapsed)
            }
            print("PASS roster, paired identity, old peer, 20 alternate directory reconnects with original direct executor, max:", switches.max()!)
            await computer.setTaskAccess(project, for: phone, enabled: false)
            await client.refresh()
            precondition(client.state == .revoked && client.detail == nil && client.tasks.isEmpty)
            for center in [mobile, computer, primary, backup, member] { await center.pause() }
        } catch {
            for center in [mobile, computer, primary, backup, member] { await center.pause() }
            throw error
        }
    }

    @MainActor private final class Counters {
        var creates = 0
        var round = 0
    }
}

extension RemoteProjectChecks {
    @MainActor private static func eventually(_ condition: @MainActor () -> Bool) async throws {
        for _ in 0..<500 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        preconditionFailure("Timed out waiting for a retrieval boundary")
    }

    // Hold a genuine accepted response. A session at the project list
    // and a session that reset its detail must both fail closed immediately.
    @MainActor private static func verifyJournalFences(holdReceipt: Bool) async throws {
        let f = HostFixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: f.root) }
        let index = f.root.appendingPathComponent("index")
        let journal = RemoteWorkJournal(directory: index)
        let a = f.session(journal: journal)
        let b = f.session(journal: journal)
        let list = f.session(journal: journal)
        let project = f.project
        let old = RemoteWorkScope(peer: f.peer, project: project.projectID, grant: project.grantID)
        let seed = RemoteWorkJournal.Pending(scope: old, id: UUID(), conversation: nil,
            payload: try JSONEncoder().encode(RemoteProjectSession.Mutation.create("Earlier")))
        await a.refresh()
        try journal.begin(seed)
        try journal.finish(seed, accepted: UUID())
        await list.refresh()
        guard let stamp = list.stamp(for: project) else { preconditionFailure("Missing list stamp") }
        precondition(a.selectListed(project, stamp: stamp))
        let task = a.tasks[0]
        precondition(a.openListed(task, stamp: stamp))
        a.open(nil)
        precondition(a.conversation == nil && a.detail == nil && a.tasks == [task])
        let id = UUID()
        if holdReceipt {
            f.lostReply = true
            await a.create("Build north", operationID: id)
            f.holdOperation = .receipt
        } else {
            f.holdOperation = .create
        }
        let inFlight = Task { @MainActor in
            if holdReceipt { await a.refresh() }
            else { await a.create("Build north", operationID: id) }
        }
        try await eventually { f.delayed != nil }
        guard let late = f.delayed, let record = a.pending else { preconditionFailure("No delayed receipt") }
        precondition(record.id == id && list.hasPending(project) && f.mutations == [id])
        f.holdOperation = nil
        if holdReceipt {
            // Temporary denial preserves the ledger. Re-listing exactly
            // the same peer/project/grant must still change the stamp.
            journal.denyDirectory(journal.beginDirectory(f.peer), peer: f.peer)
            await b.refresh()
            precondition(b.projects == [project] && b.stamp(for: project) != stamp)
        } else {
            let saved = f.root.appendingPathComponent("saved-index")
            try fm.moveItem(at: index, to: saved)
            try Data("block".utf8).write(to: index)
            f.project = .init(projectID: project.projectID, grantID: UUID(), name: project.name, files: true)
            await b.refresh()
            precondition(b.state == .storageFailure)
            try fm.removeItem(at: index)
            try fm.moveItem(at: saved, to: index)
        }
        // No view lifecycle callback, refresh or disk cleanup on A.
        precondition(a.accessChanged && a.selected == nil && a.projects.isEmpty)
        precondition(a.pending == nil && a.pendingMutation == nil && a.tasks.isEmpty && !a.canRetry)
        precondition(list.projects.isEmpty && !list.hasPending(project))
        precondition(!list.selectListed(project, stamp: stamp))
        precondition(!list.openListed(task, stamp: stamp))
        precondition(journal.tasks == [task] && journal.pending == [record])
        late.resume()
        await inFlight.value
        precondition(a.conversation == nil && !a.sending && !a.openListed(task, stamp: stamp))
        precondition(journal.tasks == [task] && journal.pending == [record])
        let disk = RemoteWorkJournal(directory: index)
        try disk.prune { _ in false }
        precondition(disk.tasks == [task] && disk.pending == [record])
        if holdReceipt {
            // Only a current receipt lookup can consume the pending ID.
            precondition(!b.selectListed(project, stamp: stamp))
            b.select(project)
            precondition(!b.openListed(task, stamp: stamp) && b.pending == record)
            await b.refresh()
            precondition(b.conversation == f.conversation && b.pending == nil && b.tasks.count == 2)
            precondition(f.requests.filter { $0.operation == .receipt }.count == 2)
        } else {
            await b.refresh(forceDirectory: true)
            precondition(journal.tasks.isEmpty && journal.pending.isEmpty)
            b.select(f.project)
            guard let current = b.currentStamp else { preconditionFailure("New grant unavailable") }
            let renewed = RemoteWorkScope(peer: f.peer, project: f.project.projectID, grant: f.project.grantID)
            let fresh = RemoteWorkJournal.Pending(scope: renewed, id: id, conversation: nil, payload: record.payload)
            try journal.begin(fresh)
            a.discardStaleSnapshot()
            await a.retry()
            precondition(b.pending == fresh && b.currentStamp == current && journal.pending == [fresh])
        }
        precondition(f.mutations == [id])
    }

    @MainActor private static func verifyRetrieval() async throws {
        let f = HostFixture()
        let fm = FileManager.default
        defer { try? fm.removeItem(at: f.root) }
        let index = f.root.appendingPathComponent("index")
        let journal = RemoteWorkJournal(directory: index)
        let client = f.session(journal: journal)
        await client.refresh()
        client.select(f.project)
        await client.create("Build north")
        f.detail.run?.phase = .ended
        f.detail.lastTerminal = .init(runID: f.run, conversationID: f.conversation, outcome: .completed, confirmed: true)
        await client.refresh()
        let path = "out/one.pdf"
        client.fetch(path: path)
        try await waitForDownload(client)
        guard let first = client.result else { preconditionFailure("No initial result") }
        precondition(client.resultPath == path && (try? Data(contentsOf: first)) == f.file)

        f.corrupt = true
        client.fetch(path: "other/one.pdf")
        try await waitForDownload(client)
        precondition(client.result == first && client.resultPath == path && client.notice == .invalidResult)
        f.corrupt = false
        f.delayLastChunk = true
        client.fetch(path: "other/one.pdf")
        try await eventually { f.delayed != nil }
        precondition(client.result == nil && fm.fileExists(atPath: first.path))
        client.cancelDownload()
        precondition(client.result == first)
        f.delayed!.resume()
        try await eventually { f.released }
        f.delayLastChunk = false
        f.delayed = nil
        precondition(client.result == first && (try? Data(contentsOf: first)) == f.file)

        // The same path can now contain different bytes, with the same
        // length and terminal. The host reads the file at request time.
        f.file = Data(repeating: 52, count: f.file.count)
        client.fetch(path: path)
        try await waitForDownload(client)
        guard let current = client.result else { preconditionFailure("No updated file") }
        precondition(current != first && client.resultPath == path && (try? Data(contentsOf: current)) == f.file)
        try await eventually { !fm.fileExists(atPath: first.path) }
        client.fetch(path: nil)
        try await waitForDownload(client)
        guard let next = client.result else { preconditionFailure("No replacement") }
        precondition(next != first && client.resultPath == nil && (try? Data(contentsOf: next)) == Data("完成".utf8))
        try await eventually { !fm.fileExists(atPath: current.path) }

        let scope = RemoteWorkScope(peer: f.peer, project: f.project.projectID, grant: f.project.grantID)
        let taskB = UUID()
        let create = RemoteWorkJournal.Pending(scope: scope, id: UUID(), conversation: nil,
                                              payload: try JSONEncoder().encode(RemoteProjectSession.Mutation.create("B")))
        try journal.begin(create)
        try journal.finish(create, accepted: taskB)
        let request = UUID()
        let command = DeviceRemoteControlRequest.stop(operationID: request, conversationID: taskB, runID: UUID())
        let pending = RemoteWorkJournal.Pending(scope: scope, id: request, conversation: taskB,
                                               payload: try JSONEncoder().encode(RemoteProjectSession.Mutation.control(command)))
        // Another view starts B while A's denied file is being fetched.
        f.missingFile = true
        f.holdProgress = true
        client.fetch(path: "missing.txt")
        try journal.begin(pending)
        try await eventually { f.delayed != nil }
        precondition(client.result == nil && fm.fileExists(atPath: next.path))
        precondition(f.requests.suffix(3).map(\.operation) == [.result, .directory, .progress])
        precondition(f.requests.last?.after == nil)
        f.holdProgress = false
        f.delayed!.resume()
        try await eventually { client.result == next }
        precondition(journal.pending == [pending] && Set(journal.tasks.map(\.id)) == [taskB, f.conversation])
        precondition(!f.requests.contains { $0.operationID == request })
        precondition(client.notice == .notFetched && f.mutations.count == 1)
        try journal.finish(pending, accepted: nil)
        await client.refresh(forceDirectory: true)

        // Same UUID with a changed terminal must evict, never revive on recovery.
        f.detail.lastTerminal?.outcome = .failed
        await client.refresh()
        precondition(client.result == nil && !client.canFetch)
        try await eventually { !fm.fileExists(atPath: next.path) }
        f.detail.lastTerminal?.outcome = .completed
        await client.refresh()
        precondition(client.result == nil && client.canFetch)
        client.fetch(path: nil)
        try await waitForDownload(client)
        let third = client.result!
        f.detail.lastTerminal?.confirmed = false
        await client.refresh()
        precondition(client.result == nil && !client.canFetch)
        try await eventually { !fm.fileExists(atPath: third.path) }
        f.detail.lastTerminal?.confirmed = true
        await client.refresh()
        client.fetch(path: nil)
        try await waitForDownload(client)
        let fourth = client.result!
        f.detail.run = .init(runID: UUID(), answerText: "Another run")
        client.fetch(path: "missing.txt")
        try await eventually { client.conversation == nil && client.state == .ready }
        precondition(client.result == nil && client.detail == nil && client.selected == f.project)
        precondition(journal.tasks.contains { $0.id == taskB })
        try await eventually { !fm.fileExists(atPath: fourth.path) }

        f.detail.run = .init(runID: f.run, answerText: "Original")
        f.detail.run?.phase = .ended
        client.open(f.conversation)
        await client.refresh()
        client.fetch(path: nil)
        try await waitForDownload(client)
        let fifth = client.result!
        client.suspend()
        precondition(client.result == nil && !client.downloading)
        try await eventually { !fm.fileExists(atPath: fifth.path) }
        client.resume()
        await client.refresh()
        client.fetch(path: nil)
        try await waitForDownload(client)
        let sixth = client.result!
        // A valid empty directory removes sharing before the index can fail.
        let saved = f.root.appendingPathComponent("index.saved")
        try fm.moveItem(at: index, to: saved)
        try Data("block".utf8).write(to: index)
        f.emptyDirectory = true
        await client.refresh(forceDirectory: true)
        precondition(client.state == .storageFailure && client.result == nil && client.selected == nil)
        try await eventually { !fm.fileExists(atPath: sixth.path) }
        try fm.removeItem(at: index)
        try fm.moveItem(at: saved, to: index)
        await client.refresh(forceDirectory: true)
        precondition(journal.tasks.isEmpty && client.projects.isEmpty && journal.pending.isEmpty)

        // Shared row/session. An old empty directory cannot prune a newer grant.
        let stale = journal.beginDirectory(f.peer)
        let renewed = DeviceTaskProject(projectID: f.project.projectID, grantID: UUID(), name: "New", files: true)
        let scope2 = RemoteWorkScope(peer: f.peer, project: renewed.projectID, grant: renewed.grantID)
        try journal.applyDirectory([renewed], ticket: journal.beginDirectory(f.peer), peer: f.peer)
        let fresh = RemoteWorkJournal.Pending(scope: scope2, id: UUID(), conversation: nil, payload: create.payload)
        try journal.begin(fresh)
        do {
            try journal.applyDirectory([], ticket: stale, peer: f.peer)
            preconditionFailure("A stale directory was applied")
        } catch is CancellationError {}
        journal.denyDirectory(stale, peer: f.peer)
        precondition(journal.pending == [fresh] && journal.stamp(scope2, files: true) != nil)
        journal.denyDirectory(journal.beginDirectory(f.peer), peer: f.peer)
        precondition(journal.pending == [fresh] && journal.stamp(scope2, files: true) == nil)
        try journal.applyDirectory([], ticket: journal.beginDirectory(f.peer), peer: f.peer)
        precondition(journal.pending.isEmpty)
        print("PASS verified replacement, task isolation, terminal changes, delayed replies and revocation")
    }
}
