// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeDeviceLink
@testable import FloeDeviceSync

@Suite(.serialized) struct DeviceNetworkV2Tests {
    @Test func vectors() throws {
        let directory = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("docs/vectors/device-network-v2")
        struct Sample: Decodable {
            struct Case: Decodable {
                let wireRequest: DeviceHistorySync.Request
                let wireResponse: DeviceHistorySync.Reply
            }
            let cases: [Case]
        }
        for file in ["tasks.json", "network.json"] {
            let url = directory.appendingPathComponent(file)
            let rows = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
            for row in rows.cases {
                let payload = try #require(row.wireRequest.remotePayload)
                switch row.wireRequest.operation {
                case .deviceTask:
                    let request = try JSONDecoder().decode(DeviceTaskRequest.self, from: payload)
                    try request.validate()
                    if let bytes = row.wireResponse.remotePayload {
                        try JSONDecoder().decode(DeviceTaskReply.self, from: bytes).validate(for: request)
                    }
                case .deviceNetwork:
                    let request = try JSONDecoder().decode(DeviceNetworkMessage.self, from: payload)
                    if let bytes = row.wireResponse.remotePayload {
                        try JSONDecoder().decode(DeviceNetworkMessage.self, from: bytes).checkReply(to: request)
                    }
                default: Issue.record("Unexpected wire operation")
                }
            }
        }
    }

    private func service(_ identity: FloeDeviceLinkIdentity, _ peers: [String]) async throws -> (DeviceHistorySync, UInt16) {
        let link = try await FloeDeviceLink.bind(identity: identity, trustedEndpointIDs: Set(peers), relay: .disabled,
                                                 bindAddress: "127.0.0.1:0")
        let service = DeviceHistorySync(link: link, shares: Dictionary(uniqueKeysWithValues: peers.map { ($0, Set<UUID>()) }),
                                        source: .init(list: { _ in [] }, export: { _ in Data() }))
        return (service, try #require(link.listeningPort))
    }

    @Test(.timeLimit(.minutes(1))) func encryptedForwarding() async throws {
        let a = FloeDeviceLinkIdentity.generate(), b = FloeDeviceLinkIdentity.generate(), c = FloeDeviceLinkIdentity.generate()
        let (client, cp) = try await service(a, [b.endpointID, c.endpointID])
        let (host, hp) = try await service(b, [a.endpointID, c.endpointID])
        let (center, _) = try await service(c, [a.endpointID, b.endpointID])
        let router = DeviceNetworkHost()
        let participants = Set([a.endpointID, b.endpointID])
        var roles = DeviceNetworkRoles()
        roles.forwarder = true
        roles.center = true
        try await router.configure(roles: roles, members: participants, forwarding: participants)
        await center.installNetwork(taskHost: nil, networkHost: router)
        let target = DeviceNetworkHost()
        await host.installNetwork(taskHost: nil, networkHost: target)
        await center.start()
        await client.start()
        await host.start()
        do {
            let ingress = try await client.openDeviceChannel(to: center.localAddress)
            let egress = try await host.openDeviceChannel(to: center.localAddress)
            let left = try DeviceNetworkRelay(channel: ingress, localIrohPort: cp, peers: [b.endpointID])
            let right = try DeviceNetworkRelay(channel: egress, localIrohPort: hp, peers: [a.endpointID])
            let pump1 = Task { try await left.run() }
            let pump2 = Task { try await right.run() }
            defer { pump1.cancel(); pump2.cancel() }
            let route = try await left.route(to: b.endpointID)
            #expect(route.directAddresses != hostAddress(hp))
            #expect(route.relayURL == nil)
            let start = ContinuousClock.now
            let nested = try await deviceDeadline(.seconds(12)) { try await client.openDeviceChannel(to: route) }
            #expect(nested.peerID == b.endpointID)
            #expect(try await nested.network(.init(.roles)).forwarder == false)
            let total = await router.forwardedPackets, size = await router.forwardedBytes
            let inbound = await left.delivered, outbound = await right.delivered
            print("Nested Iroh packets=\(total) bytes=\(size) toClient=\(inbound) toHost=\(outbound) duration=\(start.duration(to: .now))")
            #expect(total > 0 && size > 0 && inbound > 0 && outbound > 0)
            nested.close()
            await left.stop()
            await right.stop()
        } catch {
            await center.stop(); await client.stop(); await host.stop()
            throw error
        }
        await center.stop(); await client.stop(); await host.stop()
    }
    private func hostAddress(_ port: UInt16) -> [String] { ["127.0.0.1:\(port)"] }
}

extension DeviceNetworkV2Tests {
    @Test func rejectUnapprovedRelayHints() async throws {
        let link = try await FloeDeviceLink.bind(identity: .generate(), trustedEndpointIDs: [], relay: .disabled,
                                                 bindAddress: "127.0.0.1:0")
        let id = FloeDeviceLinkIdentity.generate().endpointID
        let hint = "https://unapproved.invalid/"
        #expect(throws: FloeDeviceLinkError.relayNotAllowed) {
            try link.admittedAddress(.init(endpointID: id, relayURL: hint))
        }
        let direct = try link.admittedAddress(.init(endpointID: id, relayURL: hint, directAddresses: ["127.0.0.1:1"]))
        #expect(direct.relayURL == nil && direct.directAddresses == ["127.0.0.1:1"])
        try await link.close()
        let custom = try await FloeDeviceLink.bind(identity: .generate(), trustedEndpointIDs: [],
                       relay: .custom(URL(string: "https://127.0.0.1:1/")!), bindAddress: "127.0.0.1:0")
        #expect(throws: FloeDeviceLinkError.relayNotAllowed) {
            try custom.admittedAddress(.init(endpointID: id, relayURL: hint))
        }
        #expect(try custom.admittedAddress(.init(endpointID: id, relayURL: "https://127.0.0.1:1/")).relayURL != nil)
        try await custom.close()
    }

    @Test func membershipAndRevocation() async throws {
        let a = FloeDeviceLinkIdentity.generate().endpointID, b = FloeDeviceLinkIdentity.generate().endpointID
        let hub = DeviceNetworkHost()
        var roles = DeviceNetworkRoles()
        roles.forwarder = true
        roles.center = true
        try await hub.configure(roles: roles, members: [a,b], forwarding: [a,b])
        let now = ContinuousClock.now
        let registration = DeviceNetworkMessage.register(roles: roles, address: .init(endpointID: b))
        _ = try await hub.handle(a, payload: deviceCanonical(registration), now: now)
        let members = try deviceCanonical(DeviceNetworkMessage(.members))
        let data = try await hub.handle(b, payload: members, now: now)
        let result = try JSONDecoder().decode(DeviceNetworkMessage.self, from: data)
        #expect(try result.members?.first?.address().endpointID == a)
        let expired = try await hub.handle(b, payload: members, now: now + .seconds(61))
        #expect(try JSONDecoder().decode(DeviceNetworkMessage.self, from: expired).members?.isEmpty == true)
        let send = try deviceCanonical(DeviceNetworkMessage.exchange([.init(to: FloeDeviceLink.networkID(b), bytes: Data([1]))]))
        _ = try await hub.handle(a, payload: send)
        try await hub.configure(roles: roles, members: [], forwarding: [b])
        await #expect(throws: DeviceHistorySyncError.notShared) { try await hub.handle(a, payload: send) }
        let empty = try await hub.handle(b, payload: deviceCanonical(DeviceNetworkMessage.exchange([])))
        #expect(try JSONDecoder().decode(DeviceNetworkMessage.self, from: empty).packets?.isEmpty == true)
    }

    @MainActor private final class TestHost {
        let project = DeviceTaskProject(projectID: UUID(), grantID: UUID(), name: "Synthetic", files: false)
        var active = true
        var count = 0
        var answer = "one"
        let task = UUID(), run = UUID()
        func make(_ folder: URL) -> DeviceTaskHost {
            DeviceTaskHost(directory: folder, projects: { [self] _ in
                guard active else { throw DeviceHistorySyncError.notShared }
                return [project]
            }, mutate: { [self] _, request in
                count += 1
                if request.text == "interrupt" { throw DeviceHistorySyncError.disconnected }
                return DeviceTaskReceipt(operationID: request.operationID!, state: .accepted, conversationID: task, runID: run)
            }, snapshot: { [self] _, _ in
                .init(conversationID: task, title: answer, version: UInt64.random(in: 0...1000))
            }, result: { _, _ in Data(repeating: 1, count: 420000) })
        }
    }

    @Test @MainActor func durableOperations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let fixture = TestHost()
        let first = fixture.make(root)
        let project = fixture.project
        let id = UUID()
        let request = DeviceTaskRequest.create(project: project, operationID: id, text: "task")
        let data = try deviceCanonical(request)
        let original = try await first.handle("peer", payload: data)
        let host = fixture.make(root)
        #expect(try await host.handle("peer", payload: data) == original)
        #expect(fixture.count == 1)
        let mismatch = try deviceCanonical(DeviceTaskRequest.create(project: project, operationID: id, text: "other"))
        await #expect(throws: DeviceHistorySyncError.conflict) { try await host.handle("peer", payload: mismatch) }
        let unknown = try deviceCanonical(DeviceTaskRequest.receipt(project: project, operationID: id))
        let other = try await host.handle("another", payload: unknown)
        #expect(try JSONDecoder().decode(DeviceTaskReply.self, from: other).receipt?.state == .unknown)
        let progress = try deviceCanonical(DeviceTaskRequest.progress(project: project, conversationID: fixture.task))
        await #expect(throws: DeviceHistorySyncError.notShared) { try await host.handle("another", payload: progress) }
        let changed = try await host.handle("peer", payload: progress)
        let cursor = try JSONDecoder().decode(DeviceTaskReply.self, from: changed).nextCursor
        let next = try deviceCanonical(DeviceTaskRequest.progress(project: project, conversationID: fixture.task, after: cursor))
        let same = try await host.handle("peer", payload: next)
        #expect(try JSONDecoder().decode(DeviceTaskReply.self, from: same).changed == false)
        fixture.answer = "two"
        let delta = try await host.handle("peer", payload: next)
        #expect(try JSONDecoder().decode(DeviceTaskReply.self, from: delta).detail?.title == "two")
        let file = try deviceCanonical(DeviceTaskRequest.result(project: project, conversationID: fixture.task, runID: fixture.run, path: "one.txt"))
        await #expect(throws: DeviceHistorySyncError.notShared) { try await host.handle("peer", payload: file) }
        let interrupted = try deviceCanonical(DeviceTaskRequest.create(project: project, operationID: UUID(), text: "interrupt"))
        await #expect(throws: DeviceHistorySyncError.disconnected) { try await host.handle("peer", payload: interrupted) }
        let retry = try await fixture.make(root).handle("peer", payload: interrupted)
        #expect(try JSONDecoder().decode(DeviceTaskReply.self, from: retry).receipt?.state == .pending)
        #expect(fixture.count == 2)
        fixture.active = false
        await #expect(throws: DeviceHistorySyncError.notShared) { try await host.handle("peer", payload: unknown) }
        await #expect(throws: DeviceHistorySyncError.notShared) { try await host.handle("peer", payload: data) }
    }
}
