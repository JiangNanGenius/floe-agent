#if os(macOS)
import Foundation
import Darwin
import FloeMacBridgeProtocol

/// Starts the Mac-owned offline scan loop at most once without touching
/// actor-isolated state from `BridgeService`'s nonisolated initializer.
nonisolated final class BridgeFollowUpTimerBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: Task<Void, Never>?

    func start(_ body: @escaping @Sendable () async -> Void) {
        lock.withLock {
            guard task == nil else { return }
            task = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { break }
                    await body()
                }
            }
        }
    }

    func stop() {
        let running = lock.withLock { () -> Task<Void, Never>? in
            let current = task
            task = nil
            return current
        }
        running?.cancel()
    }
}

/// Durable, pairing- and workspace-scoped quote-draft continuation and
/// proactive follow-up engine. Owned exclusively by `BridgeService`'s actor.
///
/// No method in this engine starts a process, opens a network connection or
/// sends a message. Proactive scans only read bounded Markdown notes inside
/// the authorized workspace and persist drafts awaiting explicit confirmation.
struct BridgeProjectFollowUpEngine {
    // Private to this engine. Keep the public rule object flat for previous
    // readers, and never attach local file identities to tasks on the wire.
    private struct FolderPin: Codable, Equatable, Sendable {
        var scope: String
        var watch: String
        var directories: [String]
        var ready: Bool { directories.count == (watch == "." ? 0 : watch.split(separator: "/").count) }
    }

    private struct StoredRule: Codable {
        let rule: BridgeProjectFollowUp.FollowUpRule
        let pin: FolderPin?
        private enum Local: String, CodingKey { case macFolderV1 }

        init(_ rule: BridgeProjectFollowUp.FollowUpRule, _ pin: FolderPin?) {
            self.rule = rule
            self.pin = pin
        }

        init(from decoder: Decoder) throws {
            rule = try BridgeProjectFollowUp.FollowUpRule(from: decoder)
            pin = try decoder.container(keyedBy: Local.self).decodeIfPresent(FolderPin.self, forKey: .macFolderV1)
        }

        func encode(to encoder: Encoder) throws {
            try rule.encode(to: encoder)
            var fields = encoder.container(keyedBy: Local.self)
            try fields.encodeIfPresent(pin, forKey: .macFolderV1)
        }
    }

    private struct StoredTask: Codable, Sendable {
        var task: BridgeProjectFollowUp.QuoteDraftTask
        var submissionDigest: String
        var pin: FolderPin? = nil
    }

    private struct ClientState: Sendable {
        var rules: [String: BridgeProjectFollowUp.FollowUpRule] = [:]
        var tasks: [String: StoredTask] = [:]
        var pins: [String: FolderPin] = [:]
    }

    private let paths: BridgePaths
    private let caches: URL
    private var loaded: [String: ClientState] = [:]

    init(paths: BridgePaths) {
        self.paths = paths
        self.caches = paths.caches
    }

    private func stateRoot(_ clientID: String) throws -> URL {
        guard BridgeWire.validID(clientID) else { throw BridgeFailure.authentication }
        return try BridgePaths.safe("State/ProjectFollowUp/" + clientID, under: paths.root)
    }

    private mutating func load(_ clientID: String) throws -> ClientState {
        if let existing = loaded[clientID] { return existing }
        let root = try stateRoot(clientID)
        var state = ClientState()
        let rulesURL = try BridgePaths.safe("rules.json", under: root)
        let tasksURL = try BridgePaths.safe("tasks.json", under: root)
        if FileManager.default.fileExists(atPath: rulesURL.path) {
            do {
                let saved = try BridgeWire.decode([String: StoredRule].self, from: Data(contentsOf: rulesURL))
                state.rules = saved.mapValues(\.rule)
                state.pins = saved.compactMapValues(\.pin)
            } catch {
                throw BridgeFailure.remote("The saved project follow-up rules could not be read; they were not modified.")
            }
        }
        if FileManager.default.fileExists(atPath: tasksURL.path) {
            do {
                state.tasks = try BridgeWire.decode([String: StoredTask].self, from: Data(contentsOf: tasksURL))
            } catch {
                throw BridgeFailure.remote("The saved project follow-up tasks could not be read; they were not modified.")
            }
        }
        loaded[clientID] = state
        return state
    }

    /// Read the existing journals after a restart. Client IDs are one-way
    /// hashes; bind them back to the authenticated peer and project before
    /// exposing any contents to the local review sheet.
    mutating func pairedProjects(peer: String) throws -> [PairedDraftHost.Project] {
        let base = try BridgePaths.safe("State/ProjectFollowUp", under: paths.root)
        guard FileManager.default.fileExists(atPath: base.path) else { return [] }
        var projects: [PairedDraftHost.Project] = []
        for client in try FileManager.default.contentsOfDirectory(atPath: base.path).sorted()
            where client.utf8.count == 64 && BridgeWire.validID(client) {
            let state = try load(client)
            let rules = state.rules.values.sorted { $0.id < $1.id }
            let tasks = state.tasks.values.map(\.task).sorted { $0.createdAt > $1.createdAt }
            guard let project = rules.first?.projectID ?? tasks.first?.projectID,
                  UUID(uuidString: project)?.uuidString == project,
                  client == PairedDraftHost.clientID(peer: peer, project: project) else { continue }
            guard rules.allSatisfy({ $0.ownerClientID == client && $0.projectID == project && $0.workspaceID == project }),
                  tasks.allSatisfy({ $0.ownerClientID == client && $0.projectID == project && $0.workspaceID == project })
            else { throw BridgeFailure.invalidResponse }
            let visible = rules.map { displayed($0, clientID: client, state: state) }
            projects.append(.init(id: project, rules: visible, tasks: tasks))
        }
        return projects
    }

    private func persistRules(_ clientID: String, _ state: ClientState) throws {
        let rules = state.rules.mapValues { StoredRule($0, state.pins[$0.id]) }
        let root = try stateRoot(clientID)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = root.appendingPathComponent("rules.json")
        try BridgeWire.encode(rules).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func persistTasks(_ clientID: String, _ tasks: [String: StoredTask]) throws {
        let root = try stateRoot(clientID)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let url = root.appendingPathComponent("tasks.json")
        try BridgeWire.encode(tasks).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func workspaceRoot(_ workspaceID: String, create: Bool) throws -> URL {
        guard BridgeProjectFollowUp.validWorkspaceID(workspaceID) else { throw BridgeFailure.unsafePath }
        let root = try paths.managed("Workspaces", id: workspaceID)
        if create {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        }
        guard (try root.resourceValues(forKeys: [.isDirectoryKey])).isDirectory == true else {
            throw BridgeFailure.unsafePath
        }
        return root.resolvingSymlinksInPath().standardizedFileURL
    }

    // MARK: - Ordinary continuation and stable-ID lifecycle

    mutating func submit(clientID: String, payload: [String: BridgeValue], now: Date = Date()) throws -> [String: BridgeValue] {
        let submission = try BridgeProjectFollowUp.parseSubmitRequest(payload)
        var state = try load(clientID)
        if let existing = state.tasks[submission.taskID] {
            guard existing.task.ownerClientID == clientID,
                  existing.task.workspaceID == submission.workspaceID,
                  existing.submissionDigest == submission.submissionDigest else {
                throw BridgeFailure.ambiguous
            }
            return BridgeProjectFollowUp.taskPayload(existing.task, deduplicated: true)
        }
        guard state.tasks.count < BridgeProjectFollowUp.maximumTasksPerClient else {
            throw BridgeFailure.remote("This Mac has too many saved follow-up tasks. Clean up finished tasks before adding another.")
        }
        let root = try workspaceRoot(submission.workspaceID, create: true)
        let notesText = String(decoding: submission.notes, as: UTF8.self)
        let extraction = BridgeQuoteDraftExtractor.extract(from: notesText)
        let requiresConfirmation = submission.requireConfirmation
        let draft = BridgeQuoteDraftExtractor.render(
            taskID: submission.taskID, title: submission.title,
            sourcePath: submission.sourcePath, sourceSHA256: submission.sourceSHA256,
            extraction: extraction, requiresConfirmation: requiresConfirmation)
        let draftData = Data(draft.utf8)
        guard draftData.count <= BridgeProjectFollowUp.maximumDraftBytes else { throw BridgeFailure.invalidResponse }
        let draftDigest = BridgeWire.digest(draftData)
        let draftPath = BridgeProjectFollowUp.draftPath(taskID: submission.taskID)
        let receiptPath = BridgeProjectFollowUp.receiptPath(taskID: submission.taskID)
        let receipt = BridgeProjectFollowUp.QuoteDraftReceipt(
            taskID: submission.taskID, projectID: submission.projectID,
            workspaceID: submission.workspaceID, ownerClientID: clientID,
            source: .continuation, sourcePath: submission.sourcePath,
            sourceSHA256: submission.sourceSHA256, draftRelativePath: draftPath,
            draftSHA256: draftDigest, title: submission.title,
            customer: extraction.customer, currency: extraction.currency,
            lineItems: extraction.lineItems, totalAmount: extraction.totalAmount,
            notes: extraction.notes, requiresConfirmation: requiresConfirmation,
            confirmedAt: requiresConfirmation ? nil : now, createdAt: now)
        try commitOrVerify(submission.notes, relativePath: "Inputs/\(submission.taskID).md",
                           under: try stateRoot(clientID), expectedExistingSHA256: nil, privateState: true)
        try commitOrVerify(draftData, relativePath: draftPath, under: root, expectedExistingSHA256: nil)
        try commitOrVerify(BridgeWire.encode(receipt), relativePath: receiptPath, under: root, expectedExistingSHA256: nil)
        let task = BridgeProjectFollowUp.QuoteDraftTask(
            id: submission.taskID, projectID: submission.projectID,
            workspaceID: submission.workspaceID, ownerClientID: clientID,
            source: .continuation, sourcePath: submission.sourcePath,
            sourceSHA256: submission.sourceSHA256, title: submission.title,
            state: requiresConfirmation ? .pendingConfirmation : .completed,
            createdAt: now, updatedAt: now, confirmedAt: requiresConfirmation ? nil : now,
            draftRelativePath: draftPath, receiptRelativePath: receiptPath, draftSHA256: draftDigest)
        state.tasks[task.id] = StoredTask(task: task, submissionDigest: submission.submissionDigest)
        try persistTasks(clientID, state.tasks)
        loaded[clientID] = state
        return BridgeProjectFollowUp.taskPayload(task)
    }

    mutating func confirm(clientID: String, taskID: String, now: Date = Date()) throws -> [String: BridgeValue] {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        var state = try load(clientID)
        guard var stored = state.tasks[taskID], stored.task.ownerClientID == clientID else {
            throw BridgeFailure.remote("This follow-up task is unavailable for this paired device.")
        }
        if stored.task.state == .completed {
            return BridgeProjectFollowUp.taskPayload(stored.task, deduplicated: true)
        }
        guard stored.task.state == .pendingConfirmation else {
            throw BridgeFailure.remote("This follow-up task can no longer be confirmed.")
        }
        let root = try workspaceRoot(stored.task.workspaceID, create: false)
        // Check the same bytes whose digest authorizes the subsequent replacement.
        let checked = try verifiedDraft(clientID: clientID, taskID: taskID, localReview: true)
        var receipt = checked.receipt
        receipt.requiresConfirmation = false
        receipt.confirmedAt = now
        try commitOrVerify(BridgeWire.encode(receipt), relativePath: BridgeProjectFollowUp.receiptPath(taskID: taskID),
                           under: root, expectedExistingSHA256: checked.receiptDigest) {
            try requireOriginal(stored, in: state, clientID: clientID)
        }
        stored.task.state = .completed
        stored.task.confirmedAt = now
        stored.task.updatedAt = now
        state.tasks[taskID] = stored
        try persistTasks(clientID, state.tasks)
        loaded[clientID] = state
        return BridgeProjectFollowUp.taskPayload(stored.task)
    }

    mutating func cancel(clientID: String, taskID: String, now: Date = Date()) throws -> [String: BridgeValue] {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        var state = try load(clientID)
        guard var stored = state.tasks[taskID], stored.task.ownerClientID == clientID else {
            throw BridgeFailure.remote("This follow-up task is unavailable for this paired device.")
        }
        // Terminal tasks keep their durable receipt; cancelling is idempotent.
        guard !stored.task.state.isTerminal else {
            return BridgeProjectFollowUp.taskPayload(stored.task, deduplicated: true)
        }
        stored.task.state = .cancelled
        stored.task.cancelledAt = now
        stored.task.updatedAt = now
        state.tasks[taskID] = stored
        try persistTasks(clientID, state.tasks)
        loaded[clientID] = state
        return BridgeProjectFollowUp.taskPayload(stored.task)
    }

    mutating func query(clientID: String, payload: [String: BridgeValue]) throws -> [String: BridgeValue] {
        let state = try load(clientID)
        if let taskID = payload["taskID"]?.string {
            guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
            guard let stored = state.tasks[taskID], stored.task.ownerClientID == clientID else {
                return ["tasks": .array([])]
            }
            return ["tasks": .array([.object(BridgeProjectFollowUp.taskPayload(stored.task))])]
        }
        let workspaceID = payload["workspaceID"]?.string
        let projectID = payload["projectID"]?.string
        let proactiveOnly = payload["proactiveOnly"]?.bool ?? false
        let limit = min(max(Int(payload["limit"]?.integer ?? 50), 1), 100)
        let tasks = state.tasks.values.map(\.task)
            .filter { task in
                task.ownerClientID == clientID
                    && (workspaceID == nil || task.workspaceID == workspaceID)
                    && (projectID == nil || task.projectID == projectID)
                    && (!proactiveOnly || task.source.isProactive)
            }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(limit)
        return ["tasks": .array(tasks.map { .object(BridgeProjectFollowUp.taskPayload($0)) })]
    }

    // Both legacy RPC and paired Device Link export only final receipts. No
    // wire parameter, including a caller-provided preview flag, relaxes this.
    mutating func receipt(clientID: String, taskID: String) throws -> [String: BridgeValue] {
        let checked = try verifiedDraft(clientID: clientID, taskID: taskID, localReview: false)
        return BridgeProjectFollowUp.receiptPayload(checked.receipt, markdown: checked.markdown)
    }

    mutating func localPreview(clientID: String, taskID: String) throws -> (BridgeProjectFollowUp.QuoteDraftReceipt, String) {
        let checked = try verifiedDraft(clientID: clientID, taskID: taskID, localReview: true)
        return (checked.receipt, checked.markdown)
    }

    private mutating func verifiedDraft(clientID: String, taskID: String, localReview: Bool) throws
        -> (receipt: BridgeProjectFollowUp.QuoteDraftReceipt, markdown: String, receiptDigest: String) {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        let state = try load(clientID)
        guard let stored = state.tasks[taskID], stored.task.ownerClientID == clientID,
              let draftPath = stored.task.draftRelativePath,
              let receiptPath = stored.task.receiptRelativePath,
              let expectedDigest = stored.task.draftSHA256 else {
            throw BridgeFailure.remote("No draft receipt is available for this task.")
        }
        let pendingReview = localReview && stored.task.state == .pendingConfirmation
        guard pendingReview || (stored.task.state == .completed && stored.task.confirmedAt != nil),
              draftPath == BridgeProjectFollowUp.draftPath(taskID: taskID),
              receiptPath == BridgeProjectFollowUp.receiptPath(taskID: taskID) else {
            throw BridgeFailure.remote("This quote is not ready for collection.")
        }
        try requireOriginal(stored, in: state, clientID: clientID)
        let root = try workspaceRoot(stored.task.workspaceID, create: false)
        let draftURL = try BridgePaths.safe(draftPath, under: root)
        let receiptURL = try BridgePaths.safe(receiptPath, under: root)
        let draftBytes = try readRegularFile(draftURL, limit: BridgeProjectFollowUp.maximumDraftBytes)
        let receiptBytes = try readRegularFile(receiptURL, limit: 256 * 1_024)
        guard BridgeWire.digest(draftBytes) == expectedDigest else {
            throw BridgeFailure.remote("The quote draft changed on the Mac after it was recorded. Review the workspace copy.")
        }
        let receipt = try BridgeWire.decode(BridgeProjectFollowUp.QuoteDraftReceipt.self, from: receiptBytes)
        guard receipt.taskID == taskID, receipt.ownerClientID == clientID,
              receipt.workspaceID == stored.task.workspaceID, receipt.projectID == stored.task.projectID,
              receipt.source == stored.task.source, receipt.sourcePath == stored.task.sourcePath,
              receipt.sourceSHA256 == stored.task.sourceSHA256, receipt.draftRelativePath == draftPath,
              receipt.draftSHA256 == expectedDigest,
              receipt.sentExternally == false, receipt.executedCommand == false else {
            throw BridgeFailure.invalidResponse
        }
        try requireOriginal(stored, in: state, clientID: clientID)
        if !pendingReview {
            guard !receipt.requiresConfirmation, let confirmation = receipt.confirmedAt,
                  confirmation == stored.task.confirmedAt else { throw BridgeFailure.invalidResponse }
        }
        return (receipt, String(decoding: draftBytes, as: UTF8.self), BridgeWire.digest(receiptBytes))
    }

    // MARK: - Proactive follow-up rules

    mutating func saveRule(clientID: String, payload: [String: BridgeValue], now: Date = Date()) throws -> [String: BridgeValue] {
        let input = try BridgeProjectFollowUp.parseRuleSaveRequest(payload, now: now)
        var state = try load(clientID)
        if let existing = state.rules[input.ruleID] {
            guard existing.ownerClientID == clientID, existing.workspaceID == input.workspaceID else {
                throw BridgeFailure.authentication
            }
            guard !existing.isRevoked else {
                throw BridgeFailure.remote("This follow-up rule was revoked. Create a new rule to start again.")
            }
            guard input.version > existing.version else {
                throw BridgeFailure.remote("The follow-up rule changed on this Mac. Refresh before saving.")
            }
            let original = try checked(existing, clientID: clientID, previous: state.pins[input.ruleID])
            var updated = existing
            updated.version = input.version
            updated.projectID = input.projectID
            updated.ownerLabel = input.ownerLabel
            updated.watchPath = input.watchPath
            updated.intervalSeconds = input.intervalSeconds
            updated.expiresAt = input.expiresAt
            updated.isPaused = input.isPaused
            updated.updatedAt = now
            // A changed watch folder or resumed rule gets a fresh schedule;
            // already-seen item digests are retained so nothing duplicates.
            updated.nextScanAt = input.isPaused ? nil : now
            let newPin = try capture(updated, clientID: clientID)
            guard newPin.scope == original.scope,
                  updated.watchPath != original.watch || newPin.directories.starts(with: original.directories)
            else { throw Self.reselect }
            state.pins[input.ruleID] = newPin
            state.rules[input.ruleID] = updated
            try persistRules(clientID, state)
            loaded[clientID] = state
            return BridgeProjectFollowUp.rulePayload(updated)
        }
        guard state.rules.count < BridgeProjectFollowUp.maximumRulesPerClient else {
            throw BridgeFailure.remote("This Mac has too many follow-up rules for this device.")
        }
        let rule = BridgeProjectFollowUp.FollowUpRule(
            id: input.ruleID, version: input.version, projectID: input.projectID,
            workspaceID: input.workspaceID, ownerClientID: clientID,
            ownerLabel: input.ownerLabel, watchPath: input.watchPath,
            intervalSeconds: input.intervalSeconds, expiresAt: input.expiresAt,
            isPaused: input.isPaused, createdAt: now, updatedAt: now,
            nextScanAt: input.isPaused ? nil : now)
        _ = try workspaceRoot(input.workspaceID, create: true)
        state.pins[rule.id] = try capture(rule, clientID: clientID)
        state.rules[rule.id] = rule
        try persistRules(clientID, state)
        loaded[clientID] = state
        return BridgeProjectFollowUp.rulePayload(rule)
    }

    mutating func pauseRule(clientID: String, payload: [String: BridgeValue], now: Date = Date()) throws -> [String: BridgeValue] {
        guard let ruleID = payload["ruleID"]?.string, UUID(uuidString: ruleID) != nil,
              let version = payload["ruleVersion"]?.integer, version >= 1,
              let paused = payload["isPaused"]?.bool else { throw BridgeFailure.unsafePath }
        var state = try load(clientID)
        guard var rule = state.rules[ruleID], rule.ownerClientID == clientID else {
            throw BridgeFailure.remote("This follow-up rule is unavailable for this paired device.")
        }
        guard !rule.isRevoked else { return BridgeProjectFollowUp.rulePayload(rule) }
        if !paused {
            state.pins[ruleID] = try checked(rule, clientID: clientID, previous: state.pins[ruleID])
        }
        if rule.isPaused == paused { return BridgeProjectFollowUp.rulePayload(rule) }
        guard version >= rule.version else {
            throw BridgeFailure.remote("The follow-up rule changed on this Mac. Refresh before pausing or resuming.")
        }
        rule.version = version
        rule.isPaused = paused
        rule.updatedAt = now
        rule.nextScanAt = paused ? nil : now
        state.rules[ruleID] = rule
        try persistRules(clientID, state)
        loaded[clientID] = state
        return BridgeProjectFollowUp.rulePayload(rule)
    }

    mutating func revokeRule(clientID: String, payload: [String: BridgeValue], now: Date = Date()) throws -> [String: BridgeValue] {
        guard let ruleID = payload["ruleID"]?.string, UUID(uuidString: ruleID) != nil else {
            throw BridgeFailure.unsafePath
        }
        var state = try load(clientID)
        guard var rule = state.rules[ruleID] else {
            // Revocation of an unknown/already-removed rule is idempotent so a
            // reconnecting client can always confirm shutdown.
            return ["ruleID": .string(ruleID), "revoked": .bool(true), "deduplicated": .bool(true)]
        }
        guard rule.ownerClientID == clientID else { throw BridgeFailure.authentication }
        if !rule.isRevoked {
            rule.isRevoked = true
            rule.isPaused = true
            rule.version = min(rule.version + 1, 1_000_000)
            rule.updatedAt = now
            rule.nextScanAt = nil
            state.rules[ruleID] = rule
            for (id, var stored) in state.tasks where stored.task.source.ruleID == ruleID && stored.task.state == .pendingConfirmation {
                stored.task.state = .cancelled
                stored.task.cancelledAt = now
                stored.task.updatedAt = now
                state.tasks[id] = stored
            }
            loaded.removeValue(forKey: clientID)
            try persistTasks(clientID, state.tasks)
            try persistRules(clientID, state)
            loaded[clientID] = state
        }
        var reply = BridgeProjectFollowUp.rulePayload(rule)
        reply["revoked"] = .bool(true)
        return reply
    }

    mutating func listRules(clientID: String, payload: [String: BridgeValue]) throws -> [String: BridgeValue] {
        let state = try load(clientID)
        let workspaceID = payload["workspaceID"]?.string
        let rules = state.rules.values
            .filter { $0.ownerClientID == clientID && (workspaceID == nil || $0.workspaceID == workspaceID) }
            .map { displayed($0, clientID: clientID, state: state) }
            .sorted { $0.createdAt < $1.createdAt }
        return ["rules": .array(rules.map { .object(BridgeProjectFollowUp.rulePayload($0)) })]
    }

    /// Pairing revocation revokes every rule and cancels unconfirmed items for
    /// the disconnected client. Historical confirmed receipts stay on disk.
    mutating func revokeAll(clientID: String, now: Date = Date()) throws {
        var state = try load(clientID)
        var changedRules = false
        var changedTasks = false
        for (id, var rule) in state.rules where !rule.isRevoked {
            rule.isRevoked = true
            rule.isPaused = true
            rule.version = min(rule.version + 1, 1_000_000)
            rule.updatedAt = now
            rule.nextScanAt = nil
            state.rules[id] = rule
            changedRules = true
        }
        for (id, var stored) in state.tasks where stored.task.state == .pendingConfirmation {
            stored.task.state = .cancelled
            stored.task.cancelledAt = now
            stored.task.updatedAt = now
            state.tasks[id] = stored
            changedTasks = true
        }
        if changedTasks { try persistTasks(clientID, state.tasks) }
        if changedRules { try persistRules(clientID, state) }
        loaded.removeValue(forKey: clientID)
    }

    // MARK: - Offline periodic discovery

    /// Scans every persisted active rule whose deadline passed. Called by the
    /// Bridge's Mac-side timer (independent of phone connectivity) and before
    /// read queries so a reconnecting phone immediately sees new items.
    mutating func runDueScans(now: Date = Date()) {
        let base = paths.root.appendingPathComponent("State/ProjectFollowUp", isDirectory: true)
        guard let clients = try? FileManager.default.contentsOfDirectory(atPath: base.path) else { return }
        for clientID in clients.sorted() where BridgeWire.validID(clientID) {
            guard var state = try? load(clientID) else { continue }
            var tasksChanged = repairPendingProactiveDrafts(clientID: clientID, state: &state, now: now)
            var rulesChanged = false
            var pendingMaterialization: [(task: BridgeProjectFollowUp.QuoteDraftTask, notes: Data)] = []
            for (ruleID, var rule) in state.rules where rule.isActive(at: now) {
                if let next = rule.nextScanAt, next > now { continue }
                // Missing proof is not a completed scan. Keep both the journal
                // and dedup history untouched until the original scope returns.
                guard let pin = try? checked(rule, clientID: clientID, previous: state.pins[ruleID]) else { continue }
                do {
                    // Persist each newly observed component before accepting any input.
                    if pin != state.pins[ruleID] {
                        state.pins[ruleID] = pin
                        try persistRules(clientID, state)
                    }
                    let discovered = pin.ready ? try scan(rule: rule, pin: pin, clientID: clientID, now: now, existingTasks: state.tasks) : []
                    if !discovered.isEmpty {
                        guard try checked(rule, clientID: clientID, previous: pin) == pin else { throw Self.reselect }
                        for item in discovered { try item.file.recheck() }
                    }
                    for item in discovered {
                        state.tasks[item.task.id] = StoredTask(task: item.task, submissionDigest: "proactive:" + item.digest, pin: pin)
                        rule.seenItemDigests.append(item.digest)
                        pendingMaterialization.append((item.task, item.notes))
                        tasksChanged = true
                    }
                    if rule.seenItemDigests.count >= BridgeProjectFollowUp.maximumSeenItemsPerRule {
                        // Fail closed rather than dropping dedup history and
                        // re-importing old notes on a later scan.
                        rule.seenItemDigests = Array(rule.seenItemDigests.suffix(BridgeProjectFollowUp.maximumSeenItemsPerRule))
                        rule.isPaused = true
                        rule.nextScanAt = nil
                    } else {
                        rule.nextScanAt = now.addingTimeInterval(TimeInterval(rule.intervalSeconds))
                    }
                    rule.lastScanAt = now
                    rule.updatedAt = now
                    state.rules[ruleID] = rule
                    rulesChanged = true
                } catch {
                    // Transient workspace errors back off for one interval
                    // without losing dedup state or stopping other rules.
                    rule.lastScanAt = now
                    rule.nextScanAt = now.addingTimeInterval(TimeInterval(rule.intervalSeconds))
                    state.rules[ruleID] = rule
                    rulesChanged = true
                }
            }
            do {
                // Persist the exact task IDs, creation times and seen digests
                // BEFORE writing workspace files. A crash after this point
                // resumes with the same identity instead of minting a new one.
                if tasksChanged { try persistTasks(clientID, state.tasks) }
                if rulesChanged { try persistRules(clientID, state) }
                if tasksChanged || rulesChanged { loaded[clientID] = state }
            } catch {
                loaded.removeValue(forKey: clientID)
                continue
            }
            for item in pendingMaterialization {
                guard let stored = state.tasks[item.task.id] else { continue }
                _ = try? materialize(stored: stored, state: state, notes: item.notes, clientID: clientID)
            }
        }
    }

    private struct DiscoveredNote {
        let task: BridgeProjectFollowUp.QuoteDraftTask
        let notes: Data
        let digest: String
        let file: FileVersion
    }

    private func scan(
        rule: BridgeProjectFollowUp.FollowUpRule, pin: FolderPin,
        clientID: String,
        now: Date,
        existingTasks: [String: StoredTask]
    ) throws -> [DiscoveredNote] {
        guard rule.action == .quoteDraft, rule.ownerClientID == clientID,
              BridgeProjectFollowUp.isSafeWatchPath(rule.watchPath) else { return [] }
        let root = try workspaceRoot(rule.workspaceID, create: false)
        let watchRoot = rule.watchPath == "." ? root : try BridgePaths.safe(rule.watchPath, under: root)
        guard let enumerator = FileManager.default.enumerator(
            at: watchRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let seen = Set(rule.seenItemDigests)
        var candidates: [(path: String, file: FileVersion, digest: String, data: Data)] = []
        for case let file as URL in enumerator {
            guard enumerator.level <= BridgeProjectFollowUp.maximumScanDepth else {
                enumerator.skipDescendants(); continue
            }
            guard candidates.count < BridgeProjectFollowUp.maximumWatchFiles else { break }
            let relative = file.pathComponents.suffix(enumerator.level).joined(separator: "/")
            let workspaceRelative = rule.watchPath == "." ? relative : rule.watchPath + "/" + relative
            guard BridgeProjectFollowUp.isMarkdownPath(workspaceRelative) else {
                if (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard let selected = try? FileVersion(file, limit: BridgeProjectFollowUp.maximumNotesBytes),
                  selected.size > 0 else { continue }
            let data = try readNote(workspaceRelative, file: selected, rule: rule, pin: pin, clientID: clientID)
            let sourceSHA256 = BridgeWire.digest(data)
            let digest = BridgeProjectFollowUp.itemDigest(ruleID: rule.id, sourcePath: workspaceRelative, sourceSHA256: sourceSHA256)
            guard !seen.contains(digest), !candidates.contains(where: { $0.digest == digest }) else { continue }
            candidates.append((workspaceRelative, selected, digest, data))
        }
        var result: [DiscoveredNote] = []
        let room = max(0, BridgeProjectFollowUp.maximumSeenItemsPerRule - rule.seenItemDigests.count)
        for candidate in candidates.prefix(room) {
            let taskID = BridgeProjectFollowUp.deterministicTaskID(for: candidate.digest)
            guard existingTasks[taskID] == nil else { continue }
            let text = String(decoding: candidate.data, as: UTF8.self)
            let fallback = URL(fileURLWithPath: candidate.path).deletingPathExtension().lastPathComponent
            let title = BridgeProjectFollowUp.sanitizedTitle(fallback, fallback: "Quote Draft") ?? "Quote Draft"
            let extraction = BridgeQuoteDraftExtractor.extract(from: text)
            let draft = BridgeQuoteDraftExtractor.render(
                taskID: taskID, title: title, sourcePath: candidate.path,
                sourceSHA256: BridgeWire.digest(candidate.data),
                extraction: extraction, requiresConfirmation: true)
            let draftData = Data(draft.utf8)
            guard draftData.count <= BridgeProjectFollowUp.maximumDraftBytes else { continue }
            let task = BridgeProjectFollowUp.QuoteDraftTask(
                id: taskID, projectID: rule.projectID, workspaceID: rule.workspaceID,
                ownerClientID: clientID, source: .proactive(ruleID: rule.id, ruleVersion: rule.version),
                sourcePath: candidate.path, sourceSHA256: BridgeWire.digest(candidate.data),
                title: title, state: .pendingConfirmation, createdAt: now, updatedAt: now,
                draftRelativePath: BridgeProjectFollowUp.draftPath(taskID: taskID),
                receiptRelativePath: BridgeProjectFollowUp.receiptPath(taskID: taskID),
                draftSHA256: BridgeWire.digest(draftData))
            result.append(DiscoveredNote(task: task, notes: candidate.data, digest: candidate.digest, file: candidate.file))
        }
        return result
    }

    /// Rebuilds any proactive draft whose intent was persisted before an
    /// interruption but whose workspace files were not yet committed. Uses the
    /// persisted `createdAt` and verifies the source digest before writing.
    private mutating func repairPendingProactiveDrafts(
        clientID: String,
        state: inout ClientState,
        now: Date
    ) -> Bool {
        var changed = false
        for (id, stored) in state.tasks where stored.task.source.isProactive && stored.task.state == .pendingConfirmation {
            let task = stored.task
            // Do not consult private Inputs or mark the old task failed if its
            // original folder is missing. The owner may still restore or cancel.
            do { try requireOriginal(stored, in: state, clientID: clientID) } catch { continue }
            do {
                let root = try workspaceRoot(task.workspaceID, create: false)
                let draftURL = try BridgePaths.safe(BridgeProjectFollowUp.draftPath(taskID: id), under: root)
                let receiptURL = try BridgePaths.safe(BridgeProjectFollowUp.receiptPath(taskID: id), under: root)
                let inputURL = try BridgePaths.safe("Inputs/\(id).md", under: try stateRoot(clientID))
                let draftOK = (try? readRegularFile(draftURL, limit: BridgeProjectFollowUp.maximumDraftBytes))
                    .map { BridgeWire.digest($0) == task.draftSHA256 } ?? false
                let receiptOK = (try? readRegularFile(receiptURL, limit: 256 * 1_024)) != nil
                let notes: Data
                let input: FileVersion?
                if FileManager.default.fileExists(atPath: inputURL.path) {
                    let version = try FileVersion(inputURL, limit: BridgeProjectFollowUp.maximumNotesBytes)
                    notes = try readRegularFile(version)
                    guard BridgeWire.digest(notes) == task.sourceSHA256 else { throw BridgeFailure.ambiguous }
                    if draftOK && receiptOK { continue }
                    input = version
                } else {
                    input = nil
                    guard let id = task.source.ruleID, let rule = state.rules[id], let pin = stored.pin else {
                        throw Self.reselect
                    }
                    let sourceURL = try BridgePaths.safe(task.sourcePath, under: root)
                    let source = try FileVersion(sourceURL, limit: BridgeProjectFollowUp.maximumNotesBytes)
                    let sourceBytes = try readNote(task.sourcePath, file: source, rule: rule, pin: pin, clientID: clientID)
                    guard BridgeWire.digest(sourceBytes) == task.sourceSHA256 else {
                        throw BridgeFailure.remote("The source note changed before its draft was saved.")
                    }
                    notes = sourceBytes
                }
                if try materialize(stored: stored, state: state, notes: notes, clientID: clientID, input: input) {
                    state.tasks[id]?.task.updatedAt = now
                    changed = true
                }
            } catch FileVersion.Changed.duringRead {
                // No stable version was observed. Keep the pending task intact.
                continue
            } catch {
                do { try requireOriginal(stored, in: state, clientID: clientID) } catch { continue }
                state.tasks[id]?.task.state = .failed
                state.tasks[id]?.task.failureReason = "Source note unavailable or changed before the draft could be saved."
                state.tasks[id]?.task.updatedAt = now
                changed = true
            }
        }
        return changed
    }

    @discardableResult
    private func materialize(stored: StoredTask, state: ClientState, notes: Data, clientID: String,
                             input: FileVersion? = nil) throws -> Bool {
        let task = stored.task
        func check() throws {
            try requireOriginal(stored, in: state, clientID: clientID)
            try input?.recheck()
        }
        try check()
        guard notes.count <= BridgeProjectFollowUp.maximumNotesBytes,
              BridgeWire.digest(notes) == task.sourceSHA256 else { throw BridgeFailure.unsafePath }
        let root = try workspaceRoot(task.workspaceID, create: false)
        let extraction = BridgeQuoteDraftExtractor.extract(from: String(decoding: notes, as: UTF8.self))
        let draft = BridgeQuoteDraftExtractor.render(
            taskID: task.id, title: task.title, sourcePath: task.sourcePath,
            sourceSHA256: task.sourceSHA256, extraction: extraction, requiresConfirmation: true)
        let draftData = Data(draft.utf8)
        guard let expectedDraftDigest = task.draftSHA256, BridgeWire.digest(draftData) == expectedDraftDigest else {
            throw BridgeFailure.invalidResponse
        }
        let draftPath = BridgeProjectFollowUp.draftPath(taskID: task.id)
        let receiptPath = BridgeProjectFollowUp.receiptPath(taskID: task.id)
        let receipt = BridgeProjectFollowUp.QuoteDraftReceipt(
            taskID: task.id, projectID: task.projectID, workspaceID: task.workspaceID,
            ownerClientID: clientID, source: task.source, sourcePath: task.sourcePath,
            sourceSHA256: task.sourceSHA256, draftRelativePath: draftPath,
            draftSHA256: expectedDraftDigest, title: task.title,
            customer: extraction.customer, currency: extraction.currency,
            lineItems: extraction.lineItems, totalAmount: extraction.totalAmount,
            notes: extraction.notes, requiresConfirmation: true, confirmedAt: nil, createdAt: task.createdAt)
        if input == nil {
            try commitOrVerify(notes, relativePath: "Inputs/\(task.id).md",
                               under: try stateRoot(clientID), expectedExistingSHA256: nil, privateState: true, check: check)
        }
        try commitOrVerify(draftData, relativePath: draftPath, under: root, expectedExistingSHA256: nil, check: check)
        try commitOrVerify(BridgeWire.encode(receipt), relativePath: receiptPath, under: root, expectedExistingSHA256: nil, check: check)
        return true
    }

    // MARK: - Descriptor-checked file helpers

    private static var reselect: BridgeFailure {
        let chinese = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        return .remote(chinese ? "无法核对原目录。请重新选择目录并新建跟进，原稿已保留。"
                               : "Cannot verify the original folder. Select it again and create a new follow-up. Existing drafts were kept.")
    }

    /// A paired grant has its own home. Bind to that scope, client, rule,
    /// project and physical ancestors. Only an absent suffix may appear later.
    private func capture(_ rule: BridgeProjectFollowUp.FollowUpRule, clientID: String) throws -> FolderPin {
        try withFolder(rule, clientID: clientID) { _, pin in pin }
    }

    private func withFolder<T>(_ rule: BridgeProjectFollowUp.FollowUpRule, clientID: String,
                               visit: (Int32, FolderPin) throws -> T) throws -> T {
        guard rule.ownerClientID == clientID, BridgeProjectFollowUp.validWorkspaceID(rule.workspaceID),
              BridgeProjectFollowUp.isSafeWatchPath(rule.watchPath) else { throw BridgeFailure.unsafePath }
        var fd = Darwin.open(paths.root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.reselect }
        defer { Darwin.close(fd) }
        func identity() throws -> String {
            var info = stat()
            guard Darwin.fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else { throw Self.reselect }
            return "\(info.st_dev):\(info.st_ino):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        }
        func enter(_ name: String) throws -> Bool {
            let next = Darwin.openat(fd, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            if next < 0, errno == ENOENT { return false }
            guard next >= 0 else { throw Self.reselect }
            Darwin.close(fd)
            fd = next
            return true
        }
        // Match the opened capability as well as the grant-specific logical
        // home. Moving that home and linking it back must not revive a pin.
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard Darwin.fcntl(fd, F_GETPATH, &buffer) != -1 else { throw Self.reselect }
        let opened = URL(fileURLWithPath: String(cString: buffer)).standardizedFileURL.path
        guard opened == paths.root.resolvingSymlinksInPath().standardizedFileURL.path else { throw Self.reselect }
        var parts = [paths.root.standardizedFileURL.path, opened, clientID, rule.id, rule.projectID,
                     rule.workspaceID, try identity()]
        for part in ["Workspaces", rule.workspaceID] {
            guard try enter(part) else { throw Self.reselect }
            parts.append(try identity())
        }
        var pin = FolderPin(scope: BridgeWire.digest(Data(parts.joined(separator: "\0").utf8)),
                            watch: rule.watchPath, directories: [])
        if rule.watchPath != "." {
            for part in rule.watchPath.split(separator: "/") {
                guard try enter(String(part)) else { break }
                pin.directories.append(try identity())
            }
        }
        return try visit(fd, pin)
    }

    private func readNote(_ path: String, file: FileVersion, rule: BridgeProjectFollowUp.FollowUpRule,
                          pin: FolderPin, clientID: String) throws -> Data {
        let prefix = rule.watchPath == "." ? "" : rule.watchPath + "/"
        guard BridgeProjectFollowUp.isMarkdownPath(path), path.hasPrefix(prefix) else { throw Self.reselect }
        let parts = path.dropFirst(prefix.count).split(separator: "/")
        guard let name = parts.last else { throw Self.reselect }
        return try withFolder(rule, clientID: clientID) { watch, current in
            guard pin.ready, current == pin else { throw Self.reselect }
            var parent = watch
            defer { if parent != watch { Darwin.close(parent) } }
            for part in parts.dropLast() {
                let next = Darwin.openat(parent, String(part), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw Self.reselect }
                if parent != watch { Darwin.close(parent) }
                parent = next
            }
            let fd = Darwin.openat(parent, String(name), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            return try readRegularFile(file, descriptor: fd)
        }
    }

    private func checked(_ rule: BridgeProjectFollowUp.FollowUpRule, clientID: String,
                         previous: FolderPin?) throws -> FolderPin {
        guard let previous else { throw Self.reselect }
        let current = try capture(rule, clientID: clientID)
        guard current.scope == previous.scope, current.watch == previous.watch,
              current.directories.starts(with: previous.directories) else { throw Self.reselect }
        return current
    }

    private func displayed(_ rule: BridgeProjectFollowUp.FollowUpRule,
                           clientID: String, state: ClientState) -> BridgeProjectFollowUp.FollowUpRule {
        var display = rule
        if !rule.isRevoked, !rule.isPaused,
           (try? checked(rule, clientID: clientID, previous: state.pins[rule.id])) == nil {
            display.isPaused = true
            display.nextScanAt = nil
        }
        return display
    }

    private func requireOriginal(_ stored: StoredTask, in state: ClientState, clientID: String) throws {
        guard let id = stored.task.source.ruleID else { return }
        // Already confirmed receipts do not need live watch access. Keep legacy
        // digest-verified history, but enforce the workspace for pinned receipts.
        if stored.task.state == .completed, stored.pin == nil { return }
        guard var rule = state.rules[id], rule.id == id,
              stored.task.ownerClientID == clientID, stored.task.projectID == rule.projectID,
              stored.task.workspaceID == rule.workspaceID, let pin = stored.pin, pin.ready
        else { throw Self.reselect }
        if stored.task.state == .completed {
            rule.watchPath = "."
            guard try capture(rule, clientID: clientID).scope == pin.scope else { throw Self.reselect }
            return
        }
        guard !rule.isRevoked, pin == state.pins[id],
              try checked(rule, clientID: clientID, previous: pin) == pin
        else { throw Self.reselect }
    }

    /// Ephemeral. Only a single observation is pinned; the next scan may accept
    /// a legitimate new version and still deduplicates on path + content digest.
    private struct FileVersion {
        enum Changed: Error { case duringRead }
        let url: URL
        let limit: Int
        let size: Int64
        private let stamp: String

        init(_ url: URL, limit: Int) throws {
            var info = stat()
            guard Darwin.lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_dev >= 0, info.st_size >= 0, info.st_size <= Int64(limit) else {
                throw BridgeFailure.unsafePath
            }
            self.url = url
            self.limit = limit
            size = info.st_size
            stamp = BridgeAbsoluteFileReader.identity(of: info)
        }

        func recheck(_ fd: Int32? = nil) throws {
            var info = stat()
            if let fd {
                guard Darwin.fstat(fd, &info) == 0, matches(info) else { throw Changed.duringRead }
            }
            guard Darwin.lstat(url.path, &info) == 0, matches(info) else { throw Changed.duringRead }
        }

        private func matches(_ info: stat) -> Bool {
            (info.st_mode & S_IFMT) == S_IFREG && info.st_dev >= 0 && info.st_size == size
                && BridgeAbsoluteFileReader.identity(of: info) == stamp
        }
    }

    private func readRegularFile(_ url: URL, limit: Int) throws -> Data {
        try readRegularFile(FileVersion(url, limit: limit))
    }

    private func readRegularFile(_ file: FileVersion, descriptor supplied: Int32? = nil) throws -> Data {
        let descriptor = supplied ?? Darwin.open(file.url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw FileVersion.Changed.duringRead }
        defer { Darwin.close(descriptor) }
        try file.recheck(descriptor)
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let bytes = try handle.read(upToCount: file.limit + 1)
        try file.recheck(descriptor)
        guard let bytes, bytes.count <= file.limit,
              Int64(bytes.count) == file.size else { throw FileVersion.Changed.duringRead }
        return bytes
    }

    private func commitOrVerify(
        _ data: Data,
        relativePath: String,
        under root: URL,
        expectedExistingSHA256: String?,
        privateState: Bool = false,
        check: () throws -> Void = {}
    ) throws {
        try check()
        let destination = try BridgePaths.safe(relativePath, under: root)
        if privateState {
            // Private Bridge state directory: create parents without following links.
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            let url = try BridgePaths.safe(relativePath, under: root)
            if FileManager.default.fileExists(atPath: url.path) {
                let existing = try readRegularFile(url, limit: BridgeProjectFollowUp.maximumNotesBytes)
                guard BridgeWire.digest(existing) == BridgeWire.digest(data) else { throw BridgeFailure.ambiguous }
                return
            }
            try check()
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            return
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            let existing = try readRegularFile(destination, limit: BridgeProjectFollowUp.maximumDraftBytes)
            if BridgeWire.digest(existing) == BridgeWire.digest(data) { return }
            guard let expectedExistingSHA256,
                  BridgeWire.digest(existing) == expectedExistingSHA256 else {
                throw BridgeFailure.remote("A different draft or receipt already exists at this path. Both copies were kept.")
            }
        } else if expectedExistingSHA256 != nil {
            throw BridgeFailure.remote("The saved receipt was removed on the Mac; review the workspace before continuing.")
        }
        let stage = caches.appendingPathComponent("followup-" + UUID().uuidString)
        guard FileManager.default.createFile(atPath: stage.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw BridgeFailure.remote("Cannot stage the quote draft.")
        }
        defer { try? FileManager.default.removeItem(at: stage) }
        try BridgeSafeFileSystem.commit(staged: stage, relativePath: relativePath,
                                        under: root, expectedSHA256: expectedExistingSHA256,
                                        checkCancellation: check)
        try check()
    }
}
#endif
