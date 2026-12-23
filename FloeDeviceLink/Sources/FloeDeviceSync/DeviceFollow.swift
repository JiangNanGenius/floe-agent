// SPDX-License-Identifier: MPL-2.0
import Foundation

public enum DeviceFollowKind: String, Codable, Sendable { case quote, brief }
public enum DeviceFollowAction: String, Codable, Sendable { case pause, resume, stop }

public struct DeviceFollowCheck: Codable, Sendable, Equatable {
    public enum Outcome: String, Codable, Sendable { case draft, unchanged, empty, failed }
    public let at: Int64
    public let outcome: Outcome
    public let draft: String?
    public init(at: Int64, outcome: Outcome, draft: String? = nil) {
        self.at = at
        self.outcome = outcome
        self.draft = draft
    }
}

public struct DeviceFollowPlan: Codable, Sendable, Identifiable, Equatable {
    public enum State: String, Codable, Sendable { case active, paused, stopped }
    public var id: UUID { planID }
    public let planID: UUID
    public let once: Bool?
    public let folder: String
    public let kind: DeviceFollowKind
    public internal(set) var revision: Int
    public internal(set) var state: State
    public internal(set) var nextAt: Int64?
    public internal(set) var checks: [DeviceFollowCheck]

    public init(planID: UUID, folder: String, kind: DeviceFollowKind, revision: Int, state: State,
                nextAt: Int64? = nil, checks: [DeviceFollowCheck] = [], once: Bool? = nil) {
        self.once = once
        self.planID = planID
        self.folder = folder
        self.kind = kind
        self.revision = revision
        self.state = state
        self.nextAt = nextAt
        self.checks = checks
    }

    public static func permitsFolder(_ folder: String) -> Bool {
        folder == "." || (DeviceTaskProject.permitsFilePath(folder) && !folder.contains("\\") &&
            !folder.split(separator: "/").contains(where: { $0.hasSuffix(".") || $0.hasSuffix(" ") }))
    }

    func valid(for id: UUID?) -> Bool {
        planID == id && (once != true || (state != .paused && checks.count <= 1 && (checks.isEmpty || state == .stopped))) &&
        Self.permitsFolder(folder) && revision > 0 && revision <= Int(Int32.max) &&
        (state == .active) == (nextAt != nil) && (nextAt ?? 0) >= 0 && checks.count <= 7 &&
        zip(checks, checks.dropFirst()).allSatisfy { $0.at <= $1.at } &&
        checks.allSatisfy { item in
            guard item.at >= 0 else { return false }
            if let draft = item.draft {
                return item.outcome == .draft && draft.utf8.count <= 8192 &&
                    !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            return item.outcome != .draft
        }
    }
}
