import Foundation
import CryptoKit
import Testing
import FloeCore
@testable import FloeExecution
import FloeMacBridgeProtocol
@testable import FloeApp

/// Deterministic in-memory Mac peer for iOS coordinator qualification. It
/// mirrors the Mac engine's stable-ID dedup and receipt digest checks without
/// touching a live pairing, Keychain, simulator device or network.
private actor MockFollowUpMac: MacBridgeProjectFollowUpTransport {
    var pairingDigest: String
    var paired = true
    var online = true
    var supportsFollowUp = true
    private(set) var rules: [String: BridgeProjectFollowUp.FollowUpRule] = [:]
    private(set) var tasks: [String: BridgeProjectFollowUp.QuoteDraftTask] = [:]
    private(set) var taskPayloads: [String: [String: BridgeValue]] = [:]
    private(set) var revokedRuleIDs: [String] = []
    private(set) var confirmCalls = 0
    var failNextSubmitAfterCommit = false
    var onRevoke: (@Sendable (String) async -> Void)?

    init(pairingDigest: String = String(repeating: "a", count: 64)) {
        self.pairingDigest = pairingDigest
    }

    func hasPairing() async -> Bool { paired }
    func supportsProjectFollowUp() async throws -> Bool {
        guard paired else { throw BridgeFailure.disconnected }
        guard online else { throw BridgeFailure.disconnected }
        return supportsFollowUp
    }
    func pairingIdentityDigest() async throws -> String {
        guard paired else { throw BridgeFailure.disconnected }
        return pairingDigest
    }
    func workspaceID(for root: URL) async -> String {
        BridgeWire.digest(Data(root.resolvingSymlinksInPath().standardizedFileURL.path.utf8))
    }

    func saveFollowUpRule(_ payload: [String: BridgeValue]) async throws -> BridgeProjectFollowUp.FollowUpRule {
        guard online, supportsFollowUp else { throw BridgeFailure.unsupportedProjectFollowUp }
        let input = try BridgeProjectFollowUp.parseRuleSaveRequest(payload, now: Date())
        if let existing = rules[input.ruleID], existing.version >= input.version, !existing.isRevoked {
            throw BridgeFailure.remote("stale version")
        }
        let rule = BridgeProjectFollowUp.FollowUpRule(
            id: input.ruleID, version: input.version, projectID: input.projectID,
            workspaceID: input.workspaceID, ownerClientID: String(repeating: "c", count: 64),
            ownerLabel: input.ownerLabel, watchPath: input.watchPath,
            intervalSeconds: input.intervalSeconds, expiresAt: input.expiresAt,
            isPaused: input.isPaused, createdAt: Date(), updatedAt: Date())
        rules[rule.id] = rule
        return rule
    }

    func pauseFollowUpRule(ruleID: String, version: Int64, paused: Bool) async throws -> BridgeProjectFollowUp.FollowUpRule {
        guard online, var rule = rules[ruleID] else { throw BridgeFailure.disconnected }
        rule.isPaused = paused; rule.version = version; rule.updatedAt = Date()
        rules[ruleID] = rule
        return rule
    }

    func revokeFollowUpRule(ruleID: String, version: Int64) async throws -> Bool {
        if let onRevoke { await onRevoke(ruleID) }
        guard online, supportsFollowUp else { throw BridgeFailure.disconnected }
        revokedRuleIDs.append(ruleID)
        if var rule = rules[ruleID] {
            rule.isRevoked = true; rule.isPaused = true; rule.version += 1
            rules[ruleID] = rule
        }
        for (id, var task) in tasks where task.source.ruleID == ruleID && task.state == .pendingConfirmation {
            task.state = .cancelled; tasks[id] = task
        }
        return true
    }

    func listFollowUpRules(workspaceID: String?) async throws -> [BridgeProjectFollowUp.FollowUpRule] {
        guard online else { throw BridgeFailure.disconnected }
        return rules.values.filter { workspaceID == nil || $0.workspaceID == workspaceID }
    }

    func submitFollowUpTask(_ payload: [String: BridgeValue]) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        guard online, supportsFollowUp else { throw BridgeFailure.disconnected }
        let input = try BridgeProjectFollowUp.parseSubmitRequest(payload)
        if let existing = tasks[input.taskID] {
            guard taskPayloads[input.taskID]?["sourceSHA256"] == .string(input.sourceSHA256) else { throw BridgeFailure.ambiguous }
            return existing
        }
        let markdown = "# Quote Draft\n\n| Item | Amount |\n| --- | ---: |\n| Design | 500 |\n"
        let task = BridgeProjectFollowUp.QuoteDraftTask(
            id: input.taskID, projectID: input.projectID, workspaceID: input.workspaceID,
            ownerClientID: String(repeating: "c", count: 64), source: .continuation,
            sourcePath: input.sourcePath, sourceSHA256: input.sourceSHA256, title: input.title,
            state: input.requireConfirmation ? .pendingConfirmation : .completed,
            createdAt: Date(), updatedAt: Date(), confirmedAt: input.requireConfirmation ? nil : Date(),
            draftRelativePath: BridgeProjectFollowUp.draftPath(taskID: input.taskID),
            receiptRelativePath: BridgeProjectFollowUp.receiptPath(taskID: input.taskID),
            draftSHA256: BridgeWire.digest(Data(markdown.utf8)))
        tasks[task.id] = task
        taskPayloads[task.id] = payload
        if failNextSubmitAfterCommit {
            failNextSubmitAfterCommit = false
            throw BridgeFailure.ambiguous
        }
        return task
    }

    func confirmFollowUpTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        confirmCalls += 1
        guard online, var task = tasks[taskID] else { throw BridgeFailure.disconnected }
        task.state = .completed; task.confirmedAt = Date(); tasks[taskID] = task
        return task
    }

    func cancelFollowUpTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        guard online, var task = tasks[taskID] else { throw BridgeFailure.disconnected }
        task.state = .cancelled; tasks[taskID] = task
        return task
    }

    func queryFollowUpTasks(workspaceID: String?, projectID: String?, taskID: String?, proactiveOnly: Bool) async throws -> [BridgeProjectFollowUp.QuoteDraftTask] {
        guard online else { throw BridgeFailure.disconnected }
        return tasks.values.filter {
            (workspaceID == nil || $0.workspaceID == workspaceID)
                && (projectID == nil || $0.projectID == projectID)
                && (taskID == nil || $0.id == taskID)
                && (!proactiveOnly || $0.source.isProactive)
        }
    }

    func fetchFollowUpReceipt(taskID: String) async throws -> (BridgeProjectFollowUp.QuoteDraftReceipt, String) {
        guard online, let task = tasks[taskID] else { throw BridgeFailure.disconnected }
        let markdown = "# Quote Draft\n\n| Item | Amount |\n| --- | ---: |\n| Design | 500 |\n"
        let receipt = BridgeProjectFollowUp.QuoteDraftReceipt(
            taskID: taskID, projectID: task.projectID, workspaceID: task.workspaceID,
            ownerClientID: task.ownerClientID, source: task.source, sourcePath: task.sourcePath,
            sourceSHA256: task.sourceSHA256, draftRelativePath: task.draftRelativePath!,
            draftSHA256: BridgeWire.digest(Data(markdown.utf8)), title: task.title,
            customer: nil, currency: "CNY", lineItems: [.init(item: "Design", amount: 500, currency: "CNY")],
            totalAmount: 500, notes: [], requiresConfirmation: task.requiresConfirmation,
            confirmedAt: task.confirmedAt, createdAt: task.createdAt)
        return (receipt, markdown)
    }

    func seedProactiveTask(projectID: String, workspaceID: String, ruleID: String) -> String {
        let id = UUID().uuidString
        tasks[id] = BridgeProjectFollowUp.QuoteDraftTask(
            id: id, projectID: projectID, workspaceID: workspaceID,
            ownerClientID: String(repeating: "c", count: 64),
            source: .proactive(ruleID: ruleID, ruleVersion: 1),
            sourcePath: "notes/new.md", sourceSHA256: String(repeating: "d", count: 64),
            title: "Discovered", state: .pendingConfirmation, createdAt: Date(), updatedAt: Date(),
            draftRelativePath: BridgeProjectFollowUp.draftPath(taskID: id),
            receiptRelativePath: BridgeProjectFollowUp.receiptPath(taskID: id),
            draftSHA256: String(repeating: "e", count: 64))
        return id
    }
}

@Suite("Paired Mac project follow-up on iOS", .serialized)
struct PairedProjectFollowUpTests {
    private func makeHarness(digest: String = String(repeating: "a", count: 64)) throws -> (MacBridgeProjectFollowUpCoordinator, MockFollowUpMac, UserDefaults, URL) {
        let suite = "floe-followup-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let mac = MockFollowUpMac(pairingDigest: digest)
        let coordinator = MacBridgeProjectFollowUpCoordinator(
            transport: mac, storageRoot: storage,
            isProactiveEnabled: { MacBridgeProactivePreference.isEnabled(in: UserDefaults(suiteName: suite) ?? .standard) },
            setProactiveEnabled: { value in UserDefaults(suiteName: suite)?.set(value, forKey: MacBridgeProactivePreference.defaultsKey) })
        return (coordinator, mac, defaults, storage)
    }

    private func context() -> (String, String, URL) {
        ("project-1", "Quote Project", URL(fileURLWithPath: "/tmp/quote-project"))
    }

    @Test("Beta switch defaults off and a never-paired device can toggle on and off cleanly")
    func defaultOffAndUnpairedToggle() async throws {
        let (coordinator, mac, defaults, storage) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: storage) }
        #expect(!MacBridgeProactivePreference.isEnabled(in: defaults))
        #expect(!(await coordinator.isProactiveEnabled()))

        let offResult = await coordinator.setProactiveEnabledDetailed(false)
        #expect(offResult == .revocationSettled)
        let onResult = await coordinator.setProactiveEnabledDetailed(true)
        #expect(onResult == .enabled)
        #expect(MacBridgeProactivePreference.isEnabled(in: defaults))
        let offAgain = await coordinator.setProactiveEnabled(false)
        #expect(offAgain.isEmpty)

        await mac.setPaired(false)
        #expect(try await coordinator.authorizations().isEmpty)
        #expect(await coordinator.flushPendingRevocations().isEmpty)
    }

    @Test("Proactive rules require both the Beta switch and independent project confirmation")
    func doubleGateAuthorization() async throws {
        let (coordinator, mac, _, storage) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: storage) }
        let (projectID, name, root) = context()
        _ = await coordinator.setProactiveEnabled(true)
        await #expect(throws: ProjectFollowUpError.projectConfirmationRequired) {
            _ = try await coordinator.authorizeProject(
                projectID: projectID, projectName: name, workspaceRoot: root,
                watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
                ownerLabel: "Mac", confirmed: false)
        }
        #expect(await mac.rules.isEmpty)

        await coordinator.setProactiveEnabled(false)
        await #expect(throws: ProjectFollowUpError.proactiveDisabled) {
            _ = try await coordinator.authorizeProject(
                projectID: projectID, projectName: name, workspaceRoot: root,
                watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
                ownerLabel: "Mac", confirmed: true)
        }

        _ = await coordinator.setProactiveEnabled(true)
        let grant = try await coordinator.authorizeProject(
            projectID: projectID, projectName: name, workspaceRoot: root,
            watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
            ownerLabel: "Studio Mac", confirmed: true)
        #expect(!grant.pendingRegistration)
        #expect(grant.pairingDigest == String(repeating: "a", count: 64))
        #expect(await mac.rules.count == 1)
    }

    @Test("Turning Beta off while offline queues durable revocation, never auto-resumes, and settles on reconnect")
    func offlineRevocationOutboxAndNoAutoResume() async throws {
        let (coordinator, mac, _, storage) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: storage) }
        let (projectID, name, root) = context()
        _ = await coordinator.setProactiveEnabled(true)
        let grant = try await coordinator.authorizeProject(
            projectID: projectID, projectName: name, workspaceRoot: root,
            watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
            ownerLabel: "Mac", confirmed: true)

        await mac.setOnline(false)
        let pending = await coordinator.setProactiveEnabled(false)
        #expect(pending == [grant.ruleID])
        #expect(try await coordinator.pendingRevocations().map(\.ruleID) == [grant.ruleID])

        // Turning Beta back on while offline does not resume or recreate rules.
        let reenabled = await coordinator.setProactiveEnabled(true)
        #expect(reenabled == [grant.ruleID])
        #expect(try await coordinator.pendingRevocations().count == 1)

        await mac.setOnline(true)
        #expect(await coordinator.flushPendingRevocations().isEmpty)
        #expect(try await coordinator.pendingRevocations().isEmpty)
        let remoteRule = try #require(await mac.rules[grant.ruleID])
        #expect(remoteRule.isRevoked)
        #expect(await mac.rules.count == 1)
        #expect(await mac.revokedRuleIDs == [grant.ruleID])
    }

    @Test("Manual continuation works with Beta off, stays separate, and retries with the same stable task ID")
    func manualContinuationAndStableRetry() async throws {
        let (coordinator, mac, _, storage) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: storage) }
        let (projectID, name, root) = context()
        let notes = Data("# Meeting\n- Design 2 days x 250 CNY\n".utf8)
        let record = try await coordinator.prepareContinuation(
            projectID: projectID, projectName: name, workspaceRoot: root,
            sourcePath: "notes/meeting.md", notes: notes, title: "Quote")
        await mac.setFailNextSubmitAfterCommit(true)
        await #expect(throws: BridgeFailure.self) { _ = try await coordinator.sendContinuation(record) }

        // Re-tapping submit with the same content after the ambiguous failure
        // must reuse the original stable task ID rather than minting a new one.
        let retried = try await coordinator.submitContinuation(
            projectID: projectID, projectName: name, workspaceRoot: root,
            sourcePath: "notes/meeting.md", notes: notes, title: "Quote")
        #expect(retried.id == record.taskID)
        #expect(retried.state == .completed)
        #expect(await mac.tasks.count == 1)

        let lists = try await coordinator.refreshTasks(projectID: projectID)
        #expect(lists.continuation.map(\.id) == [record.taskID])
        #expect(lists.proactive.isEmpty)

        // Turning the Beta switch off revokes proactive rules and leaves
        // manual continuation tasks intact.
        _ = await coordinator.setProactiveEnabled(true)
        let grant = try await coordinator.authorizeProject(
            projectID: projectID, projectName: name, workspaceRoot: root,
            watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
            ownerLabel: "Mac", confirmed: true)
        _ = await mac.seedProactiveTask(projectID: projectID, workspaceID: record.workspaceID, ruleID: grant.ruleID)
        _ = await coordinator.setProactiveEnabled(false)
        let afterOff = try await coordinator.refreshTasks(projectID: projectID)
        #expect(afterOff.continuation.map(\.id) == [record.taskID])
        #expect(afterOff.proactive.first?.state == .cancelled)
    }

    @Test("Persistence failure returns the sentinel and never blanket-revokes remote rules")
    func persistenceFailureSentinel() async throws {
        let (coordinator, mac, _, storage) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: storage) }
        let (projectID, name, root) = context()
        _ = await coordinator.setProactiveEnabled(true)
        _ = try await coordinator.authorizeProject(
            projectID: projectID, projectName: name, workspaceRoot: root,
            watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
            ownerLabel: "Mac", confirmed: true)
        // Replace the pairing scope directory with a regular file so saving the
        // outbox deterministically fails even when tests run as an admin user.
        let scope = storage.appendingPathComponent(String(repeating: "a", count: 64))
        try FileManager.default.removeItem(at: scope)
        try Data("blocked".utf8).write(to: scope)

        let result = await coordinator.setProactiveEnabledDetailed(false)
        guard case .persistenceFailed = result else {
            Issue.record("Expected persistenceFailed, got \(result)")
            return
        }
        #expect(await mac.revokedRuleIDs.isEmpty)
        #expect(await mac.rules.values.allSatisfy { !$0.isRevoked })
    }

    @Test("A grant added reentrantly during revocation flush is not overwritten")
    func reentrantFlushPreservesNewGrant() async throws {
        let (coordinator, mac, _, storage) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: storage) }
        let (projectID, name, root) = context()
        _ = await coordinator.setProactiveEnabled(true)
        let first = try await coordinator.authorizeProject(
            projectID: projectID, projectName: name, workspaceRoot: root,
            watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
            ownerLabel: "Mac", confirmed: true)
        await mac.setOnline(false)
        _ = await coordinator.setProactiveEnabled(false)
        #expect(try await coordinator.pendingRevocations().count == 1)

        await mac.setOnline(true)
        await mac.setOnRevoke { _ in
            _ = await coordinator.setProactiveEnabled(true)
            _ = try? await coordinator.authorizeProject(
                projectID: "project-2", projectName: "Second Project", workspaceRoot: root,
                watchPath: "meetings", intervalSeconds: 600, expiresAt: Date().addingTimeInterval(86_400),
                ownerLabel: "Mac", confirmed: true)
        }
        let remaining = await coordinator.flushPendingRevocations()
        #expect(remaining.isEmpty)
        let grants = try await coordinator.authorizations()
        #expect(grants.count == 2)
        #expect(grants.first { $0.ruleID == first.ruleID }?.pendingRevocation == false)
        #expect(grants.contains { $0.projectID == "project-2" && !grants.first(where: { $0.projectID == "project-2" })!.pendingRevocation })
    }

    @Test("Switching paired Macs never sends another Mac's queued revocation")
    func pairingSwitchIsolation() async throws {
        let macADigest = String(repeating: "a", count: 64)
        let macBDigest = String(repeating: "b", count: 64)
        let (coordinator, mac, _, storage) = try makeHarness(digest: macADigest)
        defer { try? FileManager.default.removeItem(at: storage) }
        let (projectID, name, root) = context()
        _ = await coordinator.setProactiveEnabled(true)
        let grantA = try await coordinator.authorizeProject(
            projectID: projectID, projectName: name, workspaceRoot: root,
            watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
            ownerLabel: "Mac A", confirmed: true)
        await mac.setOnline(false)
        _ = await coordinator.setProactiveEnabled(false)

        // Pair Mac B while Mac A's revocation is still queued.
        await mac.setDigest(macBDigest)
        await mac.setOnline(true)
        _ = await coordinator.flushPendingRevocations()
        #expect(await mac.revokedRuleIDs.isEmpty)

        // Re-pair Mac A: its queued revocation is delivered to Mac A only.
        await mac.setDigest(macADigest)
        #expect(await coordinator.flushPendingRevocations().isEmpty)
        #expect(await mac.revokedRuleIDs == [grantA.ruleID])
    }

    @Test("Old Bridge degrades safely and Beta-off confirm refuses unknown provenance")
    func legacyDegradationAndUnknownConfirm() async throws {
        let (coordinator, mac, _, storage) = try makeHarness()
        defer { try? FileManager.default.removeItem(at: storage) }
        let (projectID, name, root) = context()
        await mac.setSupportsFollowUp(false)
        do {
            _ = try await coordinator.submitContinuation(
                projectID: projectID, projectName: name, workspaceRoot: root,
                sourcePath: "notes/a.md", notes: Data("note".utf8), title: "Quote")
            Issue.record("Expected unsupportedProjectFollowUp")
        } catch BridgeFailure.unsupportedProjectFollowUp {
            // Expected safe degradation for an older companion.
        }
        #expect(await mac.tasks.isEmpty)

        await mac.setSupportsFollowUp(true)
        _ = await coordinator.setProactiveEnabled(true)
        let grant = try await coordinator.authorizeProject(
            projectID: projectID, projectName: name, workspaceRoot: root,
            watchPath: "notes", intervalSeconds: 300, expiresAt: Date().addingTimeInterval(86_400),
            ownerLabel: "Mac", confirmed: true)
        let proactiveID = await mac.seedProactiveTask(projectID: projectID, workspaceID: grant.workspaceID, ruleID: grant.ruleID)
        _ = await coordinator.setProactiveEnabled(false)

        // Offline lookup cannot prove provenance -> must not confirm.
        await mac.setOnline(false)
        await #expect(throws: (any Error).self) { _ = try await coordinator.confirmTask(taskID: proactiveID) }
        #expect(await mac.confirmCalls == 0)

        await mac.setOnline(true)
        await #expect(throws: ProjectFollowUpError.proactiveDisabled) {
            _ = try await coordinator.confirmTask(taskID: proactiveID)
        }
        #expect(await mac.confirmCalls == 0)
    }
}

private extension MockFollowUpMac {
    func setPaired(_ value: Bool) { paired = value }
    func setOnline(_ value: Bool) { online = value }
    func setSupportsFollowUp(_ value: Bool) { supportsFollowUp = value }
    func setDigest(_ value: String) { pairingDigest = value }
    func setFailNextSubmitAfterCommit(_ value: Bool) { failNextSubmitAfterCommit = value }
    func setOnRevoke(_ hook: (@Sendable (String) async -> Void)?) { onRevoke = hook }
}

// MARK: - Signed MacBridgeClient wire negotiation

#if targetEnvironment(simulator)
private enum FollowUpWireProtocol {
    typealias Handler = @Sendable (BridgeRequest) throws -> BridgeResponse
    nonisolated(unsafe) static var handler: Handler?
    nonisolated(unsafe) static var methods: [String] = []
    private static let lock = NSLock()

    static func install(_ handler: @escaping Handler) {
        lock.withLock { Self.handler = handler; Self.methods = [] }
    }
    static func recorded() -> [String] { lock.withLock { methods } }

    static func exchange(_ bytes: Data) throws -> Data {
        let packet = try BridgeWire.decode(BridgeRequest.self, from: bytes)
        try packet.verify()
        FollowUpWireProtocol.lock.withLock { FollowUpWireProtocol.methods.append(packet.body.method) }
        guard let handler = FollowUpWireProtocol.lock.withLock({ FollowUpWireProtocol.handler }) else {
            throw BridgeFailure.disconnected
        }
        return try BridgeWire.encode(try handler(packet))
    }
}

@Suite("MacBridgeClient follow-up wire negotiation", .serialized)
struct MacBridgeFollowUpWireTests {
    private func makeClient(capabilities: [String], tamperOwner: Bool = false) throws -> (MacBridgeClient, Curve25519.Signing.PrivateKey, URL) {
        let clientKey = Curve25519.Signing.PrivateKey()
        let serverKey = Curve25519.Signing.PrivateKey()
        let owner = BridgeWire.digest(clientKey.publicKey.rawRepresentation)
        let storage = FileManager.default.temporaryDirectory.appendingPathComponent("floe-wire-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: storage, withIntermediateDirectories: true)
        let client = MacBridgeClient(clientKey: clientKey, serverKey: serverKey.publicKey.rawRepresentation,
                                     fixtureExchange: FollowUpWireProtocol.exchange)
        FollowUpWireProtocol.install { request in
            var body = BridgeResponseBody(id: request.body.id, serverKey: serverKey.publicKey.rawRepresentation)
            let effectiveOwner = tamperOwner ? String(repeating: "f", count: 64) : owner
            switch request.body.method {
            case "ping":
                body.result = ["capabilities": .array(capabilities.map(BridgeValue.string))]
            case "followup.submit":
                let input = try BridgeProjectFollowUp.parseSubmitRequest(request.body.payload)
                body.result = BridgeProjectFollowUp.taskPayload(BridgeProjectFollowUp.QuoteDraftTask(
                    id: input.taskID, projectID: input.projectID, workspaceID: input.workspaceID,
                    ownerClientID: effectiveOwner, source: .continuation, sourcePath: input.sourcePath,
                    sourceSHA256: input.sourceSHA256, title: input.title,
                    state: input.requireConfirmation ? .pendingConfirmation : .completed,
                    createdAt: Date(), updatedAt: Date(), confirmedAt: input.requireConfirmation ? nil : Date(),
                    draftRelativePath: BridgeProjectFollowUp.draftPath(taskID: input.taskID),
                    receiptRelativePath: BridgeProjectFollowUp.receiptPath(taskID: input.taskID),
                    draftSHA256: String(repeating: "1", count: 64)))
            case "followup.rule.save":
                let input = try BridgeProjectFollowUp.parseRuleSaveRequest(request.body.payload, now: Date())
                body.result = BridgeProjectFollowUp.rulePayload(BridgeProjectFollowUp.FollowUpRule(
                    id: input.ruleID, version: input.version, projectID: input.projectID,
                    workspaceID: input.workspaceID, ownerClientID: effectiveOwner,
                    ownerLabel: input.ownerLabel, watchPath: input.watchPath,
                    intervalSeconds: input.intervalSeconds, expiresAt: input.expiresAt,
                    createdAt: Date(), updatedAt: Date()))
            case "followup.rule.revoke":
                let id = request.body.payload["ruleID"]?.string ?? ""
                body.result = ["ruleID": .string(id), "revoked": .bool(true)]
            case "followup.query":
                body.result = ["tasks": .array([])]
            default:
                body.result = [:]
            }
            return try BridgeResponse(body: body, key: serverKey)
        }
        return (client, clientKey, storage)
    }

    @Test("The public mobile client cannot use the Mac loopback endpoint")
    func mobileClientRetainsPlatformGate() async throws {
        let client = MacBridgeClient()
        #expect(await client.hasPairing() == false)
        await #expect(throws: FloeError.self) { _ = try await client.supportsProjectFollowUp() }
    }

    @Test("A companion without projectFollowUpV1 fails before any mutation is sent")
    func legacyCompanionSendsNoMutation() async throws {
        let (client, _, storage) = try makeClient(capabilities: ["terminal", "files"])
        defer { try? FileManager.default.removeItem(at: storage) }
        let notes = Data("# Note\n".utf8)
        let payload = try BridgeProjectFollowUp.submitRequest(
            taskID: UUID().uuidString, projectID: "p1", workspaceID: "ws1",
            sourcePath: "notes/a.md", notes: notes, title: "Quote")
        do {
            _ = try await client.submitFollowUpTask(payload)
            Issue.record("Expected unsupportedProjectFollowUp")
        } catch BridgeFailure.unsupportedProjectFollowUp { }
        do {
            _ = try await client.revokeFollowUpRule(ruleID: UUID().uuidString, version: 1)
            Issue.record("Expected unsupportedProjectFollowUp")
        } catch BridgeFailure.unsupportedProjectFollowUp { }
        #expect(FollowUpWireProtocol.recorded() == ["ping"])
    }

    @Test("Capabilities cache per trust generation and mismatched owner receipts are rejected")
    func negotiationCacheAndOwnerPin() async throws {
        let (client, _, storage) = try makeClient(capabilities: [BridgeProjectFollowUp.capability], tamperOwner: true)
        defer { try? FileManager.default.removeItem(at: storage) }
        #expect(try await client.supportsProjectFollowUp())
        #expect(try await client.supportsProjectFollowUp())
        #expect(FollowUpWireProtocol.recorded() == ["ping"])

        let notes = Data("# Note\n".utf8)
        let payload = try BridgeProjectFollowUp.submitRequest(
            taskID: UUID().uuidString, projectID: "p1", workspaceID: "ws1",
            sourcePath: "notes/a.md", notes: notes, title: "Quote")
        await #expect(throws: BridgeFailure.self) { _ = try await client.submitFollowUpTask(payload) }
        #expect(FollowUpWireProtocol.recorded() == ["ping", "followup.submit"])
    }
}

#endif
