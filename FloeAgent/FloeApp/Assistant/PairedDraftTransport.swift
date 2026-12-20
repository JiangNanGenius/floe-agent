// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeDeviceSync
import FloeExecution
import FloeMacBridgeProtocol

private enum DraftConnectionFailure: LocalizedError {
    case denied, oldVersion, disconnected, invalid

    var errorDescription: String? {
        let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        switch self {
        case .denied: return zh ? "请在 Mac 的设备设置中允许这台设备接续报价草稿。" : "Allow quote drafts for this device in the Mac’s device settings."
        case .oldVersion: return zh ? "请更新电脑上的 Floe 后重试。" : "Update Floe on the computer and try again."
        case .disconnected: return zh ? "无法连接电脑，请检查网络和设备同步设置。" : "Can't reach the computer. Check the network and device sync settings."
        case .invalid: return zh ? "无法核对任务，请刷新后重试。" : "Could not verify the task. Refresh and try again."
        }
    }
}

/// Bound at selection time, never redirected to another available device.
/// Device Link authenticates both peers. Local Bridge remains loopback only.
actor PairedDraftTransport: MacBridgeProjectFollowUpTransport {
    private weak var sync: DeviceHistorySyncCenter?
    let peerID: String
    let projectID: String
    private let localID: String
    private let account: String
    private var negotiated = false
    private let canRegister: @MainActor @Sendable () -> Bool

    init(sync: DeviceHistorySyncCenter, peerID: String, projectID: String, localID: String,
         canRegister: @escaping @MainActor @Sendable () -> Bool) {
        self.canRegister = canRegister
        self.sync = sync
        self.peerID = peerID
        self.projectID = projectID
        self.localID = localID
        account = BridgeWire.digest(Data(("device-draft-v1/" + peerID + "/" + localID + "/" + projectID).utf8))
    }

    func hasPairing() async -> Bool {
        guard let sync else { return false }
        return await MainActor.run {
            sync.enabled && sync.fingerprint == localID && sync.peers.contains { $0.id == peerID }
        }
    }

    func pairingIdentityDigest() async throws -> String { account }
    func workspaceID(for root: URL) async -> String { projectID }

    private func expectedOwnerID() throws -> String {
        BridgeWire.digest(Data(("device-draft-v1/" + localID + "/" + projectID).utf8))
    }

    private func call(_ action: String, _ input: [String: BridgeValue] = [:]) async throws -> [String: BridgeValue] {
        guard let sync, await hasPairing() else { throw DeviceHistorySyncError.disconnected }
        if action == "followup.rule.save" || (action == "followup.rule.pause" && input["isPaused"]?.bool != true) {
            guard await canRegister() else { throw DeviceHistorySyncError.notShared }
        }
        var scoped = input
        if action == "followup.query" || action == "followup.rule.list" {
            scoped["workspaceID"] = .string(projectID)
            if action == "followup.query" { scoped["projectID"] = .string(projectID) }
        }
        if let project = scoped["projectID"], project.string != projectID { throw BridgeFailure.unsafePath }
        if let workspace = scoped["workspaceID"], workspace.string != projectID { throw BridgeFailure.unsafePath }
        let data = try BridgeWire.encode(["version": BridgeValue.integer(1), "projectID": .string(projectID),
                                          "action": .string(action), "input": .object(scoped)])
        let result: Data
        do {
            result = try await sync.requestProjectDraft(from: peerID, payload: data)
        } catch DeviceHistorySyncError.notShared {
            throw DraftConnectionFailure.denied
        } catch DeviceHistorySyncError.unsupportedVersion {
            throw DraftConnectionFailure.oldVersion
        } catch DeviceHistorySyncError.invalidResponse {
            throw DraftConnectionFailure.invalid
        } catch {
            throw DraftConnectionFailure.disconnected
        }
        guard await hasPairing() else { throw DeviceHistorySyncError.disconnected }
        let decoded = try BridgeWire.decode([String: BridgeValue].self, from: result)
        if let project = decoded["projectID"], project.string != projectID { throw BridgeFailure.invalidResponse }
        if let workspace = decoded["workspaceID"], workspace.string != projectID { throw BridgeFailure.invalidResponse }
        return decoded
    }

    func supportsProjectFollowUp() async throws -> Bool {
        guard await hasPairing() else { throw DeviceHistorySyncError.disconnected }
        if !negotiated {
            negotiated = try await call("support")["capability"]?.string == BridgeProjectFollowUp.capability
        }
        return negotiated
    }

    private func requireFollowUpSupport() async throws {
        guard try await supportsProjectFollowUp() else { throw BridgeFailure.unsupportedProjectFollowUp }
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
            guard task.workspaceID == self.projectID, task.projectID == self.projectID, task.ownerClientID == owner, seen.insert(task.id).inserted else { throw BridgeFailure.invalidResponse }
            return task
        }
    }

    public func fetchFollowUpReceipt(taskID: String) async throws -> (BridgeProjectFollowUp.QuoteDraftReceipt, String) {
        guard UUID(uuidString: taskID) != nil else { throw BridgeFailure.unsafePath }
        try await requireFollowUpSupport()
        let (receipt, markdown) = try BridgeProjectFollowUp.parseReceipt(try await call("followup.receipt", ["taskID": .string(taskID)]))
        guard receipt.workspaceID == projectID, receipt.projectID == projectID, receipt.taskID == taskID, receipt.ownerClientID == (try expectedOwnerID()) else { throw BridgeFailure.invalidResponse }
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
            guard rule.workspaceID == self.projectID, rule.projectID == self.projectID, rule.ownerClientID == owner else { throw BridgeFailure.invalidResponse }
            return rule
        }
    }
}

#endif
