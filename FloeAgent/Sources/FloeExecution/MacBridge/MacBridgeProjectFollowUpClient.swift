import Foundation
import FloeMacBridgeProtocol

/// Authenticated project follow-up RPC surface. `MacBridgeClient` implements
/// this over the real signed loopback pairing channel; focused tests inject a
/// deterministic transport without a live Mac.
public protocol MacBridgeProjectFollowUpTransport: Sendable {
    func hasPairing() async -> Bool
    func supportsProjectFollowUp() async throws -> Bool
    func pairingIdentityDigest() async throws -> String
    func workspaceID(for root: URL) async -> String
    func submitFollowUpTask(_ payload: [String: BridgeValue]) async throws -> BridgeProjectFollowUp.QuoteDraftTask
    func confirmFollowUpTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask
    func cancelFollowUpTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask
    func queryFollowUpTasks(workspaceID: String?, projectID: String?, taskID: String?, proactiveOnly: Bool) async throws -> [BridgeProjectFollowUp.QuoteDraftTask]
    func fetchFollowUpReceipt(taskID: String) async throws -> (BridgeProjectFollowUp.QuoteDraftReceipt, String)
    func saveFollowUpRule(_ payload: [String: BridgeValue]) async throws -> BridgeProjectFollowUp.FollowUpRule
    func pauseFollowUpRule(ruleID: String, version: Int64, paused: Bool) async throws -> BridgeProjectFollowUp.FollowUpRule
    func revokeFollowUpRule(ruleID: String, version: Int64) async throws -> Bool
    func listFollowUpRules(workspaceID: String?) async throws -> [BridgeProjectFollowUp.FollowUpRule]
}

extension MacBridgeClient: MacBridgeProjectFollowUpTransport {
    /// Additive capability negotiated per trust generation. An older Bridge
    /// fails closed with an explicit update error instead of falling back to
    /// a shell command.
    public func supportsProjectFollowUp() async throws -> Bool {
        try requireSupportedPlatform()
        guard serverKey != nil else { throw BridgeFailure.disconnected }
        let generation = trustGeneration
        if let negotiatedCapabilities, negotiatedCapabilities.generation == generation {
            return negotiatedCapabilities.names.contains(BridgeProjectFollowUp.capability)
        }
        let response = try await call("ping")
        let names = Set(response["capabilities"]?.array?.compactMap(\.string) ?? [])
        if trustGeneration == generation {
            negotiatedCapabilities = (generation, names)
        }
        return names.contains(BridgeProjectFollowUp.capability)
    }

    /// Stable digest of the pinned Mac identity. Local project grants and
    /// revocation outboxes are namespaced by it so re-pairing another Mac
    /// never inherits this Mac's permissions.
    public func pairingIdentityDigest() async throws -> String {
        try requireSupportedPlatform()
        guard let serverKey else { throw BridgeFailure.disconnected }
        return BridgeWire.digest(serverKey)
    }

    private func requireFollowUpSupport() async throws {
        guard try await supportsProjectFollowUp() else { throw BridgeFailure.unsupportedProjectFollowUp }
    }

    private func expectedOwnerID() throws -> String {
        try restorePairingIdentity()
        guard let key else { throw BridgeFailure.disconnected }
        return BridgeWire.digest(key.publicKey.rawRepresentation)
    }

    public func submitFollowUpTask(_ payload: [String: BridgeValue]) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        try await requireFollowUpSupport()
        let validated = try BridgeProjectFollowUp.parseSubmitRequest(payload)
        let reply = try await call("followup.submit", payload)
        let task = try BridgeProjectFollowUp.parseTask(reply)
        guard task.id == validated.taskID, task.workspaceID == validated.workspaceID,
              task.ownerClientID == (try expectedOwnerID()) else { throw BridgeFailure.invalidResponse }
        return task
    }

    public func confirmFollowUpTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        try await requireFollowUpSupport()
        let task = try BridgeProjectFollowUp.parseTask(try await call("followup.confirm", ["taskID": .string(taskID)]))
        guard task.id == taskID, task.ownerClientID == (try expectedOwnerID()) else { throw BridgeFailure.invalidResponse }
        return task
    }

    public func cancelFollowUpTask(taskID: String) async throws -> BridgeProjectFollowUp.QuoteDraftTask {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        try await requireFollowUpSupport()
        let task = try BridgeProjectFollowUp.parseTask(try await call("followup.cancel", ["taskID": .string(taskID)]))
        guard task.id == taskID, task.ownerClientID == (try expectedOwnerID()) else { throw BridgeFailure.invalidResponse }
        return task
    }

    public func queryFollowUpTasks(
        workspaceID: String? = nil,
        projectID: String? = nil,
        taskID: String? = nil,
        proactiveOnly: Bool = false
    ) async throws -> [BridgeProjectFollowUp.QuoteDraftTask] {
        try await requireFollowUpSupport()
        var payload: [String: BridgeValue] = ["limit": .integer(100)]
        if let workspaceID { payload["workspaceID"] = .string(workspaceID) }
        if let projectID { payload["projectID"] = .string(projectID) }
        if let taskID {
            guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
            payload["taskID"] = .string(taskID)
        }
        if proactiveOnly { payload["proactiveOnly"] = .bool(true) }
        let reply = try await call("followup.query", payload)
        guard let rows = reply["tasks"]?.array, rows.count <= 100 else { throw BridgeFailure.invalidResponse }
        let owner = try expectedOwnerID()
        var seen = Set<String>()
        return try rows.map { row in
            guard let object = row.object else { throw BridgeFailure.invalidResponse }
            let task = try BridgeProjectFollowUp.parseTask(object)
            guard task.ownerClientID == owner, seen.insert(task.id).inserted else { throw BridgeFailure.invalidResponse }
            return task
        }
    }

    public func fetchFollowUpReceipt(taskID: String) async throws -> (BridgeProjectFollowUp.QuoteDraftReceipt, String) {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        try await requireFollowUpSupport()
        let (receipt, markdown) = try BridgeProjectFollowUp.parseReceipt(try await call("followup.receipt", ["taskID": .string(taskID)]))
        guard receipt.taskID == taskID, receipt.ownerClientID == (try expectedOwnerID()) else { throw BridgeFailure.invalidResponse }
        return (receipt, markdown)
    }

    public func saveFollowUpRule(_ payload: [String: BridgeValue]) async throws -> BridgeProjectFollowUp.FollowUpRule {
        try await requireFollowUpSupport()
        let reply = try BridgeProjectFollowUp.parseRule(try await call("followup.rule.save", payload))
        guard reply.id == payload["ruleID"]?.string,
              reply.version == payload["ruleVersion"]?.integer,
              reply.ownerClientID == (try expectedOwnerID()) else { throw BridgeFailure.invalidResponse }
        return reply
    }

    public func pauseFollowUpRule(ruleID: String, version: Int64, paused: Bool) async throws -> BridgeProjectFollowUp.FollowUpRule {
        guard UUID(uuidString: ruleID) != nil, version >= 1 else { throw BridgeFailure.unsafePath }
        try await requireFollowUpSupport()
        let reply = try BridgeProjectFollowUp.parseRule(try await call("followup.rule.pause", [
            "ruleID": .string(ruleID), "ruleVersion": .integer(version), "isPaused": .bool(paused),
        ]))
        guard reply.id == ruleID, reply.ownerClientID == (try expectedOwnerID()) else { throw BridgeFailure.invalidResponse }
        return reply
    }

    public func revokeFollowUpRule(ruleID: String, version: Int64) async throws -> Bool {
        guard UUID(uuidString: ruleID) != nil, version >= 1 else { throw BridgeFailure.unsafePath }
        try await requireFollowUpSupport()
        let reply = try await call("followup.rule.revoke", ["ruleID": .string(ruleID), "ruleVersion": .integer(version)])
        guard reply["ruleID"]?.string == ruleID, reply["revoked"]?.bool == true else { throw BridgeFailure.invalidResponse }
        return true
    }

    public func listFollowUpRules(workspaceID: String? = nil) async throws -> [BridgeProjectFollowUp.FollowUpRule] {
        try await requireFollowUpSupport()
        var payload: [String: BridgeValue] = [:]
        if let workspaceID { payload["workspaceID"] = .string(workspaceID) }
        let reply = try await call("followup.rule.list", payload)
        guard let rows = reply["rules"]?.array, rows.count <= BridgeProjectFollowUp.maximumRulesPerClient else {
            throw BridgeFailure.invalidResponse
        }
        let owner = try expectedOwnerID()
        return try rows.map { row in
            guard let object = row.object else { throw BridgeFailure.invalidResponse }
            let rule = try BridgeProjectFollowUp.parseRule(object)
            guard rule.ownerClientID == owner else { throw BridgeFailure.invalidResponse }
            return rule
        }
    }
}
