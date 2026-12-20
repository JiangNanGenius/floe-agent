// SPDX-License-Identifier: MPL-2.0
#if os(macOS)
import Foundation
import FloeMacBridgeProtocol

/// A peer grant gets a dedicated storage root. The transport has no route
/// into the local Bridge RPC dispatcher or the Mac user's other workspaces.
actor PairedDraftHost {
    private let directory: URL
    private var engines: [UUID: BridgeProjectFollowUpEngine] = [:]
    private var lastTick = Date.distantPast

    init(directory: URL) {
        self.directory = directory
    }

    private func paths(for grant: UUID) throws -> BridgePaths {
        let home = directory.appendingPathComponent(grant.uuidString, isDirectory: true)
        for url in [directory, home] {
            guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else {
                throw BridgeFailure.unsafePath
            }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        return try BridgePaths(home: home)
    }

    func workspace(for grant: UUID) throws -> URL {
        try paths(for: grant).root.appendingPathComponent("Workspaces", isDirectory: true)
    }

    private func prepare(_ grant: UUID) throws {
        if engines[grant] == nil {
            engines[grant] = try BridgeProjectFollowUpEngine(paths: paths(for: grant))
        }
    }

    func poll(active: Set<UUID>, now: Date = Date()) {
        engines = engines.filter { active.contains($0.key) }
        guard now < lastTick || now.timeIntervalSince(lastTick) >= 30 else { return }
        lastTick = now
        for grant in active {
            do { try prepare(grant) } catch { continue }
            engines[grant]?.runDueScans(now: now)
        }
    }

    func handle(peer: String, grant: UUID, request: Data) throws -> Data {
        guard request.count <= 600 * 1024 else { throw BridgeFailure.invalidResponse }
        let envelope = try BridgeWire.decode([String: BridgeValue].self, from: request)
        guard envelope["version"]?.integer == 1, let action = envelope["action"]?.string,
              let p = envelope["input"]?.object,
              let project = envelope["projectID"]?.string, UUID(uuidString: project)?.uuidString == project,
              p["projectID"].map({ $0.string == project }) ?? true,
              p["workspaceID"].map({ $0.string == project }) ?? true else { throw BridgeFailure.invalidResponse }
        // ID-only operations (including cancel/revoke) must select the
        // project's own journal before the engine resolves a task or rule.
        let client = BridgeWire.digest(Data(("device-draft-v1/" + peer + "/" + project).utf8))
        try prepare(grant)
        let answer: [String: BridgeValue]
        func task() throws -> String {
            guard let id = p["taskID"]?.string, UUID(uuidString: id) != nil else {
                throw BridgeFailure.invalidResponse
            }
            return id
        }
        switch action {
        case "support":
            answer = ["capability": .string(BridgeProjectFollowUp.capability)]
        case "followup.submit":
            answer = try engines[grant]!.submit(clientID: client, payload: p)
        case "followup.query":
            answer = try engines[grant]!.query(clientID: client, payload: p)
        case "followup.confirm":
            answer = try engines[grant]!.confirm(clientID: client, taskID: task())
        case "followup.cancel":
            answer = try engines[grant]!.cancel(clientID: client, taskID: task())
        case "followup.receipt":
            answer = try engines[grant]!.receipt(clientID: client, taskID: task())
        case "followup.rule.save":
            answer = try engines[grant]!.saveRule(clientID: client, payload: p)
        case "followup.rule.pause":
            answer = try engines[grant]!.pauseRule(clientID: client, payload: p)
        case "followup.rule.list":
            answer = try engines[grant]!.listRules(clientID: client, payload: p)
        case "followup.rule.revoke":
            answer = try engines[grant]!.revokeRule(clientID: client, payload: p)
        default:
            throw BridgeFailure.unsupportedProjectFollowUp
        }
        return try BridgeWire.encode(answer)
    }
}
#endif
