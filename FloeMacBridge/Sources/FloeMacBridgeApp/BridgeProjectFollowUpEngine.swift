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
    private struct StoredTask: Codable, Sendable {
        var task: BridgeProjectFollowUp.QuoteDraftTask
        var submissionDigest: String
    }

    private struct ClientState: Sendable {
        var rules: [String: BridgeProjectFollowUp.FollowUpRule] = [:]
        var tasks: [String: StoredTask] = [:]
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
                state.rules = try BridgeWire.decode([String: BridgeProjectFollowUp.FollowUpRule].self, from: Data(contentsOf: rulesURL))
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
            projects.append(.init(id: project, rules: rules, tasks: tasks))
        }
        return projects
    }

    private func persistRules(_ clientID: String, _ rules: [String: BridgeProjectFollowUp.FollowUpRule]) throws {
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
                           under: root, expectedExistingSHA256: checked.receiptDigest)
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
              receipt.sourceSHA256 == stored.task.sourceSHA256, receipt.draftRelativePath == draftPath,
              receipt.draftSHA256 == expectedDigest,
              receipt.sentExternally == false, receipt.executedCommand == false else {
            throw BridgeFailure.invalidResponse
        }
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
        _ = try workspaceRoot(input.workspaceID, create: true)
        if try watchDirectoryExists(input.watchPath, workspaceID: input.workspaceID) == false {
            // A missing watch folder is allowed (the user may create it later),
            // but an existing non-directory or symlink was already rejected.
        }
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
            state.rules[input.ruleID] = updated
            try persistRules(clientID, state.rules)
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
        state.rules[rule.id] = rule
        try persistRules(clientID, state.rules)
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
        if rule.isPaused == paused { return BridgeProjectFollowUp.rulePayload(rule) }
        guard version >= rule.version else {
            throw BridgeFailure.remote("The follow-up rule changed on this Mac. Refresh before pausing or resuming.")
        }
        rule.version = version
        rule.isPaused = paused
        rule.updatedAt = now
        rule.nextScanAt = paused ? nil : now
        state.rules[ruleID] = rule
        try persistRules(clientID, state.rules)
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
            try persistTasks(clientID, state.tasks)
            try persistRules(clientID, state.rules)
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
        if changedRules { try persistRules(clientID, state.rules) }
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
                do {
                    let discovered = try scan(rule: rule, clientID: clientID, now: now, existingTasks: state.tasks)
                    for item in discovered {
                        state.tasks[item.task.id] = StoredTask(task: item.task, submissionDigest: "proactive:" + item.digest)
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
                if rulesChanged { try persistRules(clientID, state.rules) }
                if tasksChanged || rulesChanged { loaded[clientID] = state }
            } catch {
                loaded.removeValue(forKey: clientID)
                continue
            }
            for item in pendingMaterialization {
                _ = try? materialize(task: item.task, notes: item.notes, clientID: clientID)
            }
        }
    }

    private struct DiscoveredNote {
        let task: BridgeProjectFollowUp.QuoteDraftTask
        let notes: Data
        let digest: String
    }

    private func scan(
        rule: BridgeProjectFollowUp.FollowUpRule,
        clientID: String,
        now: Date,
        existingTasks: [String: StoredTask]
    ) throws -> [DiscoveredNote] {
        guard rule.action == .quoteDraft, rule.ownerClientID == clientID,
              BridgeProjectFollowUp.isSafeWatchPath(rule.watchPath) else { return [] }
        guard try watchDirectoryExists(rule.watchPath, workspaceID: rule.workspaceID) else { return [] }
        let root = try workspaceRoot(rule.workspaceID, create: false)
        let watchRoot = rule.watchPath == "." ? root : try BridgePaths.safe(rule.watchPath, under: root)
        guard let enumerator = FileManager.default.enumerator(
            at: watchRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        let seen = Set(rule.seenItemDigests)
        var candidates: [(path: String, url: URL, digest: String, data: Data)] = []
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
            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard values.isSymbolicLink != true, values.isRegularFile == true else { continue }
            guard let size = values.fileSize, size > 0, size <= BridgeProjectFollowUp.maximumNotesBytes else { continue }
            let data = try readRegularFile(file, limit: BridgeProjectFollowUp.maximumNotesBytes)
            let sourceSHA256 = BridgeWire.digest(data)
            let digest = BridgeProjectFollowUp.itemDigest(ruleID: rule.id, sourcePath: workspaceRelative, sourceSHA256: sourceSHA256)
            guard !seen.contains(digest), !candidates.contains(where: { $0.digest == digest }) else { continue }
            candidates.append((workspaceRelative, file, digest, data))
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
            result.append(DiscoveredNote(task: task, notes: candidate.data, digest: candidate.digest))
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
            do {
                let root = try workspaceRoot(task.workspaceID, create: false)
                let draftURL = try BridgePaths.safe(BridgeProjectFollowUp.draftPath(taskID: id), under: root)
                let receiptURL = try BridgePaths.safe(BridgeProjectFollowUp.receiptPath(taskID: id), under: root)
                let inputURL = try BridgePaths.safe("Inputs/\(id).md", under: try stateRoot(clientID))
                let draftOK = (try? readRegularFile(draftURL, limit: BridgeProjectFollowUp.maximumDraftBytes))
                    .map { BridgeWire.digest($0) == task.draftSHA256 } ?? false
                let receiptOK = (try? readRegularFile(receiptURL, limit: 256 * 1_024)) != nil
                let inputOK = (try? readRegularFile(inputURL, limit: BridgeProjectFollowUp.maximumNotesBytes))
                    .map { BridgeWire.digest($0) == task.sourceSHA256 } ?? false
                if draftOK && receiptOK && inputOK { continue }
                let notes: Data
                if inputOK {
                    notes = try readRegularFile(inputURL, limit: BridgeProjectFollowUp.maximumNotesBytes)
                } else {
                    let sourceURL = try BridgePaths.safe(task.sourcePath, under: root)
                    let sourceBytes = try readRegularFile(sourceURL, limit: BridgeProjectFollowUp.maximumNotesBytes)
                    guard BridgeWire.digest(sourceBytes) == task.sourceSHA256 else {
                        throw BridgeFailure.remote("The source note changed before its draft was saved.")
                    }
                    notes = sourceBytes
                }
                if try materialize(task: task, notes: notes, clientID: clientID) {
                    state.tasks[id]?.task.updatedAt = now
                    changed = true
                }
            } catch {
                state.tasks[id]?.task.state = .failed
                state.tasks[id]?.task.failureReason = "Source note unavailable or changed before the draft could be saved."
                state.tasks[id]?.task.updatedAt = now
                changed = true
            }
        }
        return changed
    }

    @discardableResult
    private func materialize(task: BridgeProjectFollowUp.QuoteDraftTask, notes: Data, clientID: String) throws -> Bool {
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
        try commitOrVerify(notes, relativePath: "Inputs/\(task.id).md",
                           under: try stateRoot(clientID), expectedExistingSHA256: nil, privateState: true)
        try commitOrVerify(draftData, relativePath: draftPath, under: root, expectedExistingSHA256: nil)
        try commitOrVerify(BridgeWire.encode(receipt), relativePath: receiptPath, under: root, expectedExistingSHA256: nil)
        return true
    }

    // MARK: - Descriptor-checked file helpers

    private func watchDirectoryExists(_ watchPath: String, workspaceID: String) throws -> Bool {
        let root = try workspaceRoot(workspaceID, create: false)
        let url = watchPath == "." ? root : try BridgePaths.safe(watchPath, under: root)
        var info = stat()
        if lstat(url.path, &info) != 0 {
            if errno == ENOENT { return false }
            throw BridgeFailure.unsafePath
        }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw BridgeFailure.unsafePath }
        return true
    }

    private func readRegularFile(_ url: URL, limit: Int) throws -> Data {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw BridgeFailure.unsafePath }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0, info.st_size <= Int64(limit) else { throw BridgeFailure.unsafePath }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit,
              Int64(data.count) == info.st_size else { throw BridgeFailure.unsafePath }
        return data
    }

    private func commitOrVerify(
        _ data: Data,
        relativePath: String,
        under root: URL,
        expectedExistingSHA256: String?,
        privateState: Bool = false
    ) throws {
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
                                        under: root, expectedSHA256: expectedExistingSHA256)
    }
}
#endif
