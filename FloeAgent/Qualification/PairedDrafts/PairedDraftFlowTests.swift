// SPDX-License-Identifier: MPL-2.0
import Testing
import Foundation
@testable import FloeDeviceSync
import FloeDeviceLink
import FloeMacBridgeProtocol
enum FlowFailure: Error { case unavailable, wrongResult }
struct PairedDraftFlowTests {
    @Test @MainActor func testRecoveryAndOfflineFollowUp() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        func make(_ id: String) -> DeviceHistorySyncCenter {
            let key = root.appending(path: id + ".key")
            return DeviceHistorySyncCenter(settingsURL: root.appending(path: id + ".json"),
                identityStorage: .init(load: { try? Data(contentsOf: key) }, save: { try $0.write(to: key, options: .atomic) }),
                source: .init(list: { _ in [] }, export: { _, _ in Data() }),
                localTasks: { [] }, importHistory: { _, _ in 0 })
        }
        let mac = make("mac"), phone = make("mobile")
        let path = root.appending(path: "mac-state")
        let host = PairedDraftHost(directory: path)
        mac.installDraftHost(showFolder: {_ in}) { peer, grant, bytes in
            try await host.handle(peer: peer, grant: grant, request: bytes)
        }
        do {
            await mac.activate()
            await phone.activate()
            await mac.setEnabled(true)
            await phone.setEnabled(true)
            guard let left = mac.pairingCode, let right = phone.pairingCode,
                  let local = phone.fingerprint, let remote = mac.fingerprint else { throw FlowFailure.unavailable }
            func localTicket(_ code: String) throws -> DeviceHistoryPairingTicket {
                let parsed = try DeviceHistoryPairingTicket(code: code)
                if ProcessInfo.processInfo.environment["FLOE_DRAFT_ADDRESS_MODE"] == "advertised" {
                    return parsed
                }
                // Both endpoints run here. Keep port and identity, force loopback for isolation.
                guard let endpoint = parsed.address.directAddresses.first(where: { !$0.contains("[") }),
                      let port = endpoint.split(separator: ":").last else { throw FlowFailure.unavailable }
                let loopback = DeviceHistoryPairingTicket(address: .init(endpointID: parsed.id, directAddresses: ["127.0.0.1:" + String(port)]))
                return try DeviceHistoryPairingTicket(code: loopback.code())
            }
            await mac.pair(try localTicket(right), named: "mobile")
            await phone.pair(try localTicket(left), named: "mac")
            let project = UUID().uuidString
            let transport = PairedDraftTransport(sync: phone, peerID: remote, projectID: project, localID: local, canRegister: { true })
            await mac.setDraftAccess(for: local, enabled: true)
            guard let grant = mac.activeDraftGrants.first, try await transport.supportsProjectFollowUp() else { throw FlowFailure.unavailable }
            let input = Data("# Meeting\n- Design 2 days x 100 CNY\n".utf8)
            let jobID = UUID().uuidString
            let submit = try BridgeProjectFollowUp.submitRequest(taskID: jobID, projectID: project, workspaceID: project,
                sourcePath: "notes/job.md", notes: input, title: "Quote")
            _ = try await transport.submitFollowUpTask(submit)
            let rule = try await transport.saveFollowUpRule(BridgeProjectFollowUp.ruleSaveRequest(
                ruleID: UUID().uuidString, version: 1, projectID: project, workspaceID: project,
                ownerLabel: "mobile", watchPath: "notes", intervalSeconds: 60, expiresAt: Date().addingTimeInterval(7200)))
            await phone.pause()
            let restarted = PairedDraftHost(directory: path)
            let folder = try await restarted.workspace(for: grant).appending(path: project + "/notes")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("Proposal\n- Install 3 days x 150 CNY\n".utf8).write(to: folder.appending(path: "second.md"))
            await restarted.poll(active: mac.activeDraftGrants, now: Date().addingTimeInterval(75))
            await restarted.poll(active: mac.activeDraftGrants, now: Date().addingTimeInterval(150))
            mac.installDraftHost(showFolder: {_ in}) { peer, grant, bytes in
                try await restarted.handle(peer: peer, grant: grant, request: bytes)
            }
            await phone.activate()
            let (proof, body) = try await transport.fetchFollowUpReceipt(taskID: jobID)
            guard proof.sourceSHA256 == BridgeWire.digest(input), body.contains("Design"),
                  proof.draftSHA256 == BridgeWire.digest(Data(body.utf8)) else { throw FlowFailure.wrongResult }
            _ = try await transport.submitFollowUpTask(submit)
            let jobs = try await transport.queryFollowUpTasks()
            guard jobs.count == 2, let follow = jobs.first(where: { $0.source.isProactive }) else { throw FlowFailure.wrongResult }
            let (later, content) = try await transport.fetchFollowUpReceipt(taskID: follow.id)
            guard content.contains("Install"), !later.sentExternally, !later.executedCommand else { throw FlowFailure.wrongResult }
            _ = try await transport.confirmFollowUpTask(taskID: follow.id)
            _ = try await transport.revokeFollowUpRule(ruleID: rule.id, version: rule.version)
            try input.write(to: folder.appending(path: "after.md"))
            await restarted.poll(active: mac.activeDraftGrants, now: Date().addingTimeInterval(300))
            guard try await transport.queryFollowUpTasks().count == 2 else { throw FlowFailure.wrongResult }
            #expect(mac.peers.first?.trustsRemoteControl == false)
            await phone.pause()
            await mac.pause()
        } catch {
            await phone.pause()
            await mac.pause()
            throw error
        }
    }
}
