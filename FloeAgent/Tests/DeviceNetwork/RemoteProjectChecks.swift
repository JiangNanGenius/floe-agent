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
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var detail: DeviceRemoteTaskDetail
    var mutations: [UUID] = []
    var requests: [DeviceTaskRequest] = []
    var noRoute = false, lostReply = false, expired = false, revoked = false
    var failChunk = false, corrupt = false
    var delayLastChunk = false
    var delayed: CheckedContinuation<Void, Never>?
    var released = false
    let file = Data(repeating: 51, count: 405_001)

    init() {
        detail = .init(conversationID: conversation, title: "North",
                       run: .init(runID: run, answerText: "first"))
    }

    lazy var host = DeviceTaskHost(directory: root.appendingPathComponent("host"), projects: { [unowned self] id in
        guard id == "phone", !revoked else { throw DeviceHistorySyncError.notShared }
        return [project]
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
       result: { [unowned self] _, request in request.path == nil ? Data("完成".utf8) : file })

    func session() -> RemoteProjectSession {
        .init(peer: peer, journal: .init(directory: root.appendingPathComponent("index")), folder: root) {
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
            if self.delayLastChunk, request.offset == 393216 {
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
        let response = try Data(contentsOf: client.result!)
        precondition(response == Data("完成".utf8))
        f.corrupt = true
        client.fetch(path: "outputs/report.pdf")
        try await waitForDownload(client)
        precondition(client.result == nil)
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
