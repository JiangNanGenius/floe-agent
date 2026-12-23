#if os(macOS)
import Foundation
import Testing
import CryptoKit
import FloeMacBridgeProtocol
@testable import FloeMacBridgeApp

@Suite("Mac Bridge project follow-up service", .serialized)
struct BridgeProjectFollowUpServiceTests {
    private let server = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x71, count: 32))
    private let clientA = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x72, count: 32))
    private let clientB = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(repeating: 0x73, count: 32))

    private func makeService() throws -> (URL, BridgeService) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floe-followup-svc-\(UUID().uuidString)")
        let service = try BridgeService(paths: BridgePaths(home: root), signingKey: server)
        return (root, service)
    }

    private func pair(_ client: Curve25519.Signing.PrivateKey, service: BridgeService) async throws {
        let nonce = UUID().uuidString + UUID().uuidString
        _ = try await rpc("pair", ["name": .string("Fixture Phone"), "nonce": .string(nonce)], client: client, service: service)
        let attempt = try #require(await service.pairingSnapshot().pending.first)
        let verification = BridgeWire.pairingVerification(
            clientKey: client.publicKey.rawRepresentation,
            serverKey: server.publicKey.rawRepresentation, nonce: nonce)
        #expect(try await service.approve(
            BridgeWire.digest(client.publicKey.rawRepresentation),
            attemptID: attempt.attemptID, verification: verification, allow: true))
    }

    @discardableResult
    private func rpc(
        _ method: String,
        _ payload: [String: BridgeValue],
        client: Curve25519.Signing.PrivateKey,
        service: BridgeService,
        requestID: UUID = UUID()
    ) async throws -> [String: BridgeValue] {
        let body = BridgeRequestBody(clientKey: client.publicKey.rawRepresentation,
                                     method: method, payload: payload, id: requestID)
        let request = try BridgeRequest(body: body, key: client)
        let delivery = try await service.respondForDelivery(request)
        defer { service.finishDelivery(delivery.lease) }
        return try BridgeWire.decode(BridgeResponse.self, from: delivery.data)
            .verified(for: body, pinnedKey: server.publicKey.rawRepresentation)
    }

    private func workspaceRoot(_ root: URL, id: String) -> URL {
        root.appendingPathComponent("Library/Application Support/Floe Bridge/Workspaces/\(id)")
    }

    @Test("Capability is advertised and an unpaired caller cannot touch follow-up RPCs")
    func capabilityAndAuthentication() async throws {
        let (root, service) = try makeService()
        defer { try? FileManager.default.removeItem(at: root) }
        try await pair(clientA, service: service)
        let ping = try await rpc("ping", [:], client: clientA, service: service)
        #expect(ping["capabilities"]?.array?.contains(.string(BridgeProjectFollowUp.capability)) == true)
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("ping", [:], client: clientB, service: service)
        }

        let notes = Data("# Notes\n- Design 2 days x 100 CNY\n".utf8)
        let payload = try BridgeProjectFollowUp.submitRequest(
            taskID: UUID().uuidString, projectID: "p1", workspaceID: "ws1",
            sourcePath: "notes/a.md", notes: notes, title: "Quote")
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.submit", payload, client: clientB, service: service)
        }
    }

    @Test("Manual continuation persists, deduplicates reconnects, confirms, reads real receipts and cancels")
    func continuationLifecycleAndReconnect() async throws {
        let (root, service) = try makeService()
        defer { try? FileManager.default.removeItem(at: root) }
        try await pair(clientA, service: service)
        try await pair(clientB, service: service)
        let wsID = "workspace-quote-1"
        let taskID = UUID().uuidString
        let notes = Data("""
        # 报价沟通纪要
        客户：测试客户
        | 项目 | 数量 | 单位 | 单价 | 金额 |
        | --- | ---: | --- | ---: | ---: |
        | 设计 | 2 | 天 | 1000 | 2000 |
        """.utf8)
        let payload = try BridgeProjectFollowUp.submitRequest(
            taskID: taskID, projectID: "project-quote", workspaceID: wsID,
            sourcePath: "notes/meeting.md", notes: notes, title: "测试报价", requireConfirmation: true)

        let first = try BridgeProjectFollowUp.parseTask(try await rpc("followup.submit", payload, client: clientA, service: service))
        #expect(first.state == .pendingConfirmation)
        let (preview, _) = try await service.localFollowUpPreview(
            clientID: BridgeWire.digest(clientA.publicKey.rawRepresentation), taskID: taskID)
        #expect(preview.requiresConfirmation && preview.confirmedAt == nil)
        for extra in [false, true] {
            var input = ["taskID": BridgeValue.string(taskID)]
            if extra { input["preview"] = .bool(true) }
            let request = input
            await #expect(throws: BridgeFailure.self) {
                _ = try await rpc("followup.receipt", request, client: clientA, service: service)
            }
        }
        #expect(first.ownerClientID == BridgeWire.digest(clientA.publicKey.rawRepresentation))

        // Same request ID is rejected by the wire replay ledger.
        let replayID = UUID()
        _ = try await rpc("followup.query", ["taskID": .string(taskID)], client: clientA, service: service, requestID: replayID)
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.confirm", ["taskID": .string(taskID)], client: clientA, service: service, requestID: replayID)
            _ = try await rpc("followup.confirm", ["taskID": .string(taskID)], client: clientA, service: service, requestID: replayID)
        }

        // A new request ID after reconnect with the same stable task ID deduplicates.
        let retried = try BridgeProjectFollowUp.parseTask(try await rpc("followup.submit", payload, client: clientA, service: service))
        #expect(retried.id == taskID)
        let allTasks = try await rpc("followup.query", ["workspaceID": .string(wsID)], client: clientA, service: service)
        #expect(allTasks["tasks"]?.array?.count == 1)

        // Same task ID with different notes fails closed instead of overwriting.
        let changed = try BridgeProjectFollowUp.submitRequest(
            taskID: taskID, projectID: "project-quote", workspaceID: wsID,
            sourcePath: "notes/meeting.md", notes: Data("different".utf8), title: "测试报价", requireConfirmation: true)
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.submit", changed, client: clientA, service: service)
        }

        // Another paired client cannot query, confirm, cancel or read the receipt.
        let otherView = try await rpc("followup.query", ["taskID": .string(taskID)], client: clientB, service: service)
        #expect(otherView["tasks"]?.array?.isEmpty == true)
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.confirm", ["taskID": .string(taskID)], client: clientB, service: service)
        }
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.receipt", ["taskID": .string(taskID)], client: clientB, service: service)
        }

        let confirmed = try BridgeProjectFollowUp.parseTask(try await rpc("followup.confirm", ["taskID": .string(taskID)], client: clientA, service: service))
        #expect(confirmed.state == .completed)
        #expect(confirmed.confirmedAt != nil)

        let (receipt, markdown) = try BridgeProjectFollowUp.parseReceipt(
            try await rpc("followup.receipt", ["taskID": .string(taskID)], client: clientA, service: service))
        #expect(receipt.taskID == taskID)
        #expect(receipt.totalAmount == 2000)
        #expect(receipt.sentExternally == false)
        #expect(receipt.executedCommand == false)
        let onDisk = try Data(contentsOf: workspaceRoot(root, id: wsID)
            .appendingPathComponent(BridgeProjectFollowUp.draftPath(taskID: taskID)))
        #expect(String(decoding: onDisk, as: UTF8.self) == markdown)

        // Tampering with the workspace draft invalidates the receipt.
        try Data("tampered".utf8).write(to: workspaceRoot(root, id: wsID)
            .appendingPathComponent(BridgeProjectFollowUp.draftPath(taskID: taskID)))
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.receipt", ["taskID": .string(taskID)], client: clientA, service: service)
        }

        let secondID = UUID().uuidString
        let secondPayload = try BridgeProjectFollowUp.submitRequest(
            taskID: secondID, projectID: "project-quote", workspaceID: wsID,
            sourcePath: "notes/second.md", notes: notes, title: "Second", requireConfirmation: true)
        _ = try await rpc("followup.submit", secondPayload, client: clientA, service: service)
        let cancelled = try BridgeProjectFollowUp.parseTask(try await rpc("followup.cancel", ["taskID": .string(secondID)], client: clientA, service: service))
        #expect(cancelled.state == .cancelled)
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.receipt", ["taskID": .string(secondID)], client: clientA, service: service)
        }
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.confirm", ["taskID": .string(secondID)], client: clientA, service: service)
        }
    }

    @Test("Path escape, symlink watch folder and secret note paths are rejected")
    func pathEscapeRejected() async throws {
        let (root, service) = try makeService()
        defer { try? FileManager.default.removeItem(at: root) }
        try await pair(clientA, service: service)
        let wsID = "workspace-escape"
        let wsRoot = workspaceRoot(root, id: wsID)
        try FileManager.default.createDirectory(at: wsRoot, withIntermediateDirectories: true)
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: wsRoot.appendingPathComponent("linked"), withDestinationURL: outside)

        let save = BridgeProjectFollowUp.ruleSaveRequest(
            ruleID: UUID().uuidString, version: 1, projectID: "p1", workspaceID: wsID,
            ownerLabel: "Mac", watchPath: "linked", intervalSeconds: 60,
            expiresAt: Date().addingTimeInterval(3_600))
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.rule.save", save, client: clientA, service: service)
        }
        let escapingSave = BridgeProjectFollowUp.ruleSaveRequest(
            ruleID: UUID().uuidString, version: 1, projectID: "p1", workspaceID: wsID,
            ownerLabel: "Mac", watchPath: "../outside", intervalSeconds: 60,
            expiresAt: Date().addingTimeInterval(3_600))
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.rule.save", escapingSave, client: clientA, service: service)
        }
        let secret = try BridgeProjectFollowUp.submitRequest(
            taskID: UUID().uuidString, projectID: "p1", workspaceID: wsID,
            sourcePath: "notes/.env", notes: Data("SECRET=1".utf8), title: "Secret")
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.submit", secret, client: clientA, service: service)
        }
    }

    @Test("Offline scans deduplicate, honor version/pause/expiry/revoke, and survive mid-commit restart")
    func offlineScanAndCrashRecovery() async throws {
        let (root, service) = try makeService()
        defer { try? FileManager.default.removeItem(at: root) }
        try await pair(clientA, service: service)
        let wsID = "workspace-offline"
        let wsRoot = workspaceRoot(root, id: wsID)
        let notesDir = wsRoot.appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        let note = Data("# Sync\n- 开发 4 小时 x 250 元\n".utf8)
        try note.write(to: notesDir.appendingPathComponent("sync.md"))

        let ruleID = UUID().uuidString
        let now = Date()
        let save = BridgeProjectFollowUp.ruleSaveRequest(
            ruleID: ruleID, version: 1, projectID: "project-offline", workspaceID: wsID,
            ownerLabel: "Studio Mac", watchPath: "notes", intervalSeconds: 60,
            expiresAt: now.addingTimeInterval(3_600))
        _ = try await rpc("followup.rule.save", save, client: clientA, service: service)

        // Phone goes offline; the Mac timer discovers the note on its own.
        await service.runProjectFollowUpScans(now: now)
        let rulesReply = try await rpc("followup.rule.list", ["workspaceID": .string(wsID)], client: clientA, service: service)
        let ruleRow = try #require(rulesReply["rules"]?.array?.first?.object)
        #expect(ruleRow["seenCount"]?.integer == 1)
        let itemDigest = BridgeProjectFollowUp.itemDigest(
            ruleID: ruleID, sourcePath: "notes/sync.md", sourceSHA256: BridgeWire.digest(note))

        let pendingReply = try await rpc("followup.query", ["proactiveOnly": .bool(true)], client: clientA, service: service)
        let pendingTasks = try (pendingReply["tasks"]?.array ?? []).map { try BridgeProjectFollowUp.parseTask($0.object ?? [:]) }
        #expect(pendingTasks.count == 1)
        let discovered = try #require(pendingTasks.first)
        #expect(discovered.state == .pendingConfirmation)
        #expect(discovered.id == BridgeProjectFollowUp.deterministicTaskID(for: itemDigest))

        // Reconnect + repeated scans do not duplicate the item.
        await service.runProjectFollowUpScans(now: now.addingTimeInterval(120))
        let again = try await rpc("followup.query", ["proactiveOnly": .bool(true)], client: clientA, service: service)
        #expect(again["tasks"]?.array?.count == 1)

        // Stale version save is rejected.
        await #expect(throws: BridgeFailure.self) {
            _ = try await rpc("followup.rule.save", save, client: clientA, service: service)
        }

        // Pause stops discovery of a second note; resume picks it up once.
        _ = try await rpc("followup.rule.pause", ["ruleID": .string(ruleID), "ruleVersion": .integer(2), "isPaused": .bool(true)], client: clientA, service: service)
        try Data("# Second\n- 测试 1 小时 x 100 元\n".utf8).write(to: notesDir.appendingPathComponent("second.md"))
        await service.runProjectFollowUpScans(now: now.addingTimeInterval(200))
        #expect(try await rpc("followup.query", ["proactiveOnly": .bool(true)], client: clientA, service: service)["tasks"]?.array?.count == 1)
        _ = try await rpc("followup.rule.pause", ["ruleID": .string(ruleID), "ruleVersion": .integer(3), "isPaused": .bool(false)], client: clientA, service: service)
        await service.runProjectFollowUpScans(now: now.addingTimeInterval(201))
        let resumed = try await rpc("followup.query", ["proactiveOnly": .bool(true)], client: clientA, service: service)
        #expect(resumed["tasks"]?.array?.count == 2)

        // Simulate a crash after intent persistence but before workspace files
        // were committed: a fresh service instance repairs the exact same task.
        let thirdPath = notesDir.appendingPathComponent("crash.md")
        let thirdNote = Data("# Crash\n- 修复 3 小时 x 300 元\n".utf8)
        try thirdNote.write(to: thirdPath)
        let stateRoot = root.appendingPathComponent("Library/Application Support/Floe Bridge/State/ProjectFollowUp/\(BridgeWire.digest(clientA.publicKey.rawRepresentation))")
        let tasksURL = stateRoot.appendingPathComponent("tasks.json")
        let rulesURL = stateRoot.appendingPathComponent("rules.json")
        let savedTasks = try Data(contentsOf: tasksURL)
        let savedRules = try Data(contentsOf: rulesURL)
        let digest = BridgeProjectFollowUp.itemDigest(ruleID: ruleID, sourcePath: "notes/crash.md", sourceSHA256: BridgeWire.digest(thirdNote))
        let crashID = BridgeProjectFollowUp.deterministicTaskID(for: digest)
        await service.runProjectFollowUpScans(now: now.addingTimeInterval(400))
        // Roll back workspace files for crash.md while keeping the persisted intent.
        let draftsDir = wsRoot.appendingPathComponent(BridgeProjectFollowUp.internalDirectory)
        let afterCrashTasks = try await rpc("followup.query", ["proactiveOnly": .bool(true)], client: clientA, service: service)
        #expect(afterCrashTasks["tasks"]?.array?.count == 3)
        try? FileManager.default.removeItem(at: draftsDir.appendingPathComponent("drafts/\(crashID).md"))
        try? FileManager.default.removeItem(at: draftsDir.appendingPathComponent("receipts/\(crashID).json"))
        _ = savedTasks; _ = savedRules; _ = rulesURL

        let restarted = try BridgeService(paths: BridgePaths(home: root), signingKey: server)
        // Note: pairing store is reloaded from disk; approve persisted pairings.
        await restarted.runProjectFollowUpScans(now: now.addingTimeInterval(401))
        let recovered = await restarted.projectFollowUpOverview().first { $0.clientID == BridgeWire.digest(clientA.publicKey.rawRepresentation) }
        let repaired = try #require(recovered?.tasks.first { $0.id == crashID })
        #expect(repaired.state == .pendingConfirmation)
        let repairedReceipt = try await restarted.localFollowUpPreview(clientID: BridgeWire.digest(clientA.publicKey.rawRepresentation), taskID: crashID)
        #expect(repairedReceipt.0.taskID == crashID)
        let allDrafts = try FileManager.default.contentsOfDirectory(atPath: draftsDir.appendingPathComponent("drafts").path)
        #expect(allDrafts.filter { $0 == "\(crashID).md" }.count == 1)

        // Revoking the rule cancels remaining pending items and blocks resume.
        _ = try await rpc("followup.rule.revoke", ["ruleID": .string(ruleID), "ruleVersion": .integer(4)], client: clientA, service: service)
        let resumeAttempt = try BridgeProjectFollowUp.parseRule(try await rpc(
            "followup.rule.pause", ["ruleID": .string(ruleID), "ruleVersion": .integer(5), "isPaused": .bool(false)],
            client: clientA, service: service))
        #expect(resumeAttempt.isRevoked)
        #expect(resumeAttempt.isPaused)
        try Data("# After revoke\n- 设计 1 天 x 500 元\n".utf8).write(to: notesDir.appendingPathComponent("after.md"))
        await service.runProjectFollowUpScans(now: now.addingTimeInterval(600))
        let afterRevoke = try await rpc("followup.query", ["proactiveOnly": .bool(true)], client: clientA, service: service)
        #expect(afterRevoke["tasks"]?.array?.count == 3)
        let states = (afterRevoke["tasks"]?.array ?? []).compactMap { $0.object?["state"]?.string }
        #expect(states.allSatisfy { $0 == "cancelled" })
    }

    @Test("Pairing revocation revokes rules and cancels unconfirmed discoveries")
    func pairingRevocationCleansUp() async throws {
        let (root, service) = try makeService()
        defer { try? FileManager.default.removeItem(at: root) }
        try await pair(clientA, service: service)
        let wsID = "workspace-revoke"
        let notesDir = workspaceRoot(root, id: wsID).appendingPathComponent("notes")
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        try Data("# A\n- 设计 1 天 x 100 元\n".utf8).write(to: notesDir.appendingPathComponent("a.md"))
        let ruleID = UUID().uuidString
        _ = try await rpc("followup.rule.save", BridgeProjectFollowUp.ruleSaveRequest(
            ruleID: ruleID, version: 1, projectID: "p1", workspaceID: wsID,
            ownerLabel: "Mac", watchPath: "notes", intervalSeconds: 60,
            expiresAt: Date().addingTimeInterval(3_600)), client: clientA, service: service)
        await service.runProjectFollowUpScans()
        try await service.revoke(BridgeWire.digest(clientA.publicKey.rawRepresentation))
        let overview = await service.projectFollowUpOverview()
        #expect(overview.isEmpty)
        let clientState = try BridgePaths(home: root).root
            .appendingPathComponent("State/ProjectFollowUp/\(BridgeWire.digest(clientA.publicKey.rawRepresentation))/rules.json")
        let rules = try BridgeWire.decode([String: BridgeProjectFollowUp.FollowUpRule].self, from: Data(contentsOf: clientState))
        #expect(rules[ruleID]?.isRevoked == true)
    }
}
#endif
