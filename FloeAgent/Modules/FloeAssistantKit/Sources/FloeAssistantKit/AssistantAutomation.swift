// SPDX-License-Identifier: MPL-2.0
import CryptoKit
import Foundation
import GRDB

public struct AssistantRule: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let source: AssistantSourceKey
    public let enabled: Bool
    public let revision: String
    public let automaticKind: AssistantWork.Kind?
}

public struct AssistantWork: Identifiable, Equatable, Sendable, Codable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "floe_assistant_work"
    public enum Kind: String, Codable, Sendable {
        case quotation, summary, actionPlan

        public static func classify(_ items: [String]) -> Self {
            automaticKind(for: items) ?? .summary
        }

        /// Mixed requests can be summarized once but cannot inherit or create a grant.
        public static func automaticKind(for items: [String]) -> Self? {
            var kind: Self?
            for text in items {
                let plan = text.contains("行动计划") || text.contains("执行计划") ||
                    text.localizedCaseInsensitiveContains("action plan")
                let quote = text.contains("报价") || text.localizedCaseInsensitiveContains("quotation") ||
                    text.localizedCaseInsensitiveContains("quote ")
                guard !(plan && quote) else { return nil }
                let next: Self = plan ? .actionPlan : (quote ? .quotation : .summary)
                guard kind == nil || kind == next else { return nil }
                kind = next
            }
            return kind
        }
    }
    public enum State: String, Codable, Sendable {
        case ready, generating, staged, complete, stopped
    }
    public let id: UUID
    public let ruleID: UUID
    let generation: UUID
    public let workspaceID: UUID
    public internal(set) var sourceID: String
    var outputPath: String?
    public internal(set) var correctedFrom: UUID?
    public internal(set) var conversationID: UUID?
    public let revision: String
    public let kind: Kind
    public private(set) var state: State
    public let createdAt: Date
    public private(set) var draft: String?
    public private(set) var digest: String?
    public var version: AssistantSourceVersion {
        .init(key: .init(workspaceID: workspaceID, sourceID: sourceID), revision: revision)
    }
    public var filename: String { outputPath ?? "Floe-\(kind.rawValue)-\(id.uuidString).md" }

    static func planned(id: UUID, rule: FollowUpRecord, kind: Kind) -> Self {
        Self(id: id, ruleID: rule.id, generation: rule.generation, workspaceID: rule.workspaceID,
             sourceID: rule.sourceID, revision: rule.sourceRevision, kind: kind, state: .ready, createdAt: Date())
    }

    mutating func transition(to next: State, body: String?) throws {
        switch (state, next) {
        case (.ready, .generating), (.generating, .ready): break
        case (.generating, .staged):
            guard let body, body.utf8.count <= 128 * 1024,
                  !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AssistantError.invalidDraft }
            draft = body
            digest = Self.hash(body)
        case (.staged, .complete):
            guard let body, Self.hash(body) == digest else { throw AssistantError.idConflict }
            draft = nil
        case (.ready, .stopped), (.generating, .stopped), (.staged, .stopped):
            draft = nil
        default: throw AssistantError.idConflict
        }
        state = next
    }

    public static func hash(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

extension AssistantFollowUpStore {
    public init(url: URL) throws {
        try self.init(database: DatabaseQueue(path: url.path))
    }

    /// Stop all rules and revoke uncommitted drafts in one transaction.
    public func disableAll() throws {
        try database.write { db in
            try db.execute(sql: "UPDATE floe_assistant_follow_up SET enabled = 0, automaticKind = NULL")
            try db.execute(sql: "UPDATE floe_assistant_work SET state = 'stopped', draft = NULL WHERE state != 'complete'")
        }
    }

    public func rules() throws -> [AssistantRule] {
        try database.read { db in
            try FollowUpRecord.order(Column("rowid")).fetchAll(db).map {
                AssistantRule(id: $0.id, source: $0.key, enabled: $0.enabled, revision: $0.sourceRevision, automaticKind: $0.automaticKind)
            }
        }
    }

    /// Explicit refresh after a source edit. Retire only this unfinished
    /// attempt in the same transaction as selecting its successor.
    public func requestDraft(ruleID: UUID, version: AssistantSourceVersion, kind: AssistantWork.Kind,
                             replacing stale: AssistantWork? = nil) throws -> AssistantWork {
        try database.write { db in
            guard let rule = try FollowUpRecord.fetchOne(db, key: ruleID), rule.enabled,
                  rule.key == version.key, rule.sourceRevision == version.revision else { throw AssistantError.ruleChanged }
            if let stale {
                guard var old = try AssistantWork.fetchOne(db, key: stale.id),
                      old == stale, old.ruleID == ruleID, old.generation == rule.generation,
                      old.kind == kind, old.correctedFrom == nil, old.version.key == version.key,
                      old.revision != version.revision else { throw AssistantError.ruleChanged }
                try old.transition(to: .stopped, body: nil)
                try old.update(db)
            }
            if let job = try AssistantWork.filter(Column("ruleID") == ruleID && Column("generation") == rule.generation)
                .filter(Column("revision") == version.revision && Column("kind") == kind.rawValue)
                .filter(Column("correctedFrom") == nil && Column("state") != AssistantWork.State.stopped.rawValue)
                .filter(Column("outputPath") == nil || Column("outputPath") != "").fetchOne(db) {
                return job
            }
            let job = AssistantWork.planned(id: UUID(), rule: rule, kind: kind)
            try job.insert(db)
            return job
        }
    }

    /// Local navigation only. This link is never included in the plan file.
    public func linkTask(_ id: UUID, workspaceID: UUID, to plan: AssistantWork) throws {
        try database.write { db in
            guard var current = try AssistantWork.fetchOne(db, key: plan.id),
                  current == plan, current.workspaceID == workspaceID,
                  current.kind == .actionPlan, current.state == .complete,
                  !current.filename.isEmpty else { throw AssistantError.sourceChanged }
            current.conversationID = id
            try current.update(db)
        }
    }

    public func job(_ id: UUID) throws -> AssistantWork? {
        try database.read { try AssistantWork.fetchOne($0, key: id) }
    }

    public func jobs() throws -> [AssistantWork] {
        try database.read { db in
            try AssistantWork.order(Column("createdAt").desc).fetchAll(db)
        }
    }

    /// The UI only supplies a decision. Read live evidence before calling this
    /// transaction. A pending item cannot change projects or upgrade its own policy.
    func enqueue(_ item: AssistantSuggestion, remember: Bool, automatic: Bool) throws -> AssistantWork {
        try database.write { db in
            guard var rule = try FollowUpRecord.fetchOne(db, key: item.ruleID), rule.enabled,
                  rule.key == item.source.key, rule.sourceRevision == item.source.revision,
                  var suggestion = try SuggestionRecord.fetchOne(db, key: item.id),
                  suggestion.decision == .pending, suggestion.ruleID == rule.id,
                  suggestion.generation == rule.generation, suggestion.source == item.source,
                  !item.addedItems.isEmpty else { throw AssistantError.ruleChanged }
            let eligible = AssistantWork.Kind.automaticKind(for: item.addedItems)
            if (automatic || remember) && eligible == nil { throw AssistantError.ruleUnavailable }
            let kind = eligible ?? .summary
            if automatic {
                guard rule.automaticKind == kind, !remember else { throw AssistantError.ruleUnavailable }
            }
            if remember {
                rule.automaticKind = kind
                try rule.update(db)
            }
            suggestion.decision = .accepted
            try suggestion.update(db)
            // The user may already have requested this exact draft from
            // Following while the Today card was still visible.
            if let prior = try AssistantWork.filter(Column("ruleID") == rule.id && Column("generation") == rule.generation)
                .filter(Column("revision") == item.source.revision && Column("kind") == kind.rawValue)
                .filter(Column("correctedFrom") == nil && Column("state") != AssistantWork.State.stopped.rawValue)
                .filter(Column("outputPath") == nil || Column("outputPath") != "").fetchOne(db) {
                return prior
            }
            let job = AssistantWork.planned(id: item.id, rule: rule, kind: kind)
            try job.insert(db)
            return job
        }
    }

    /// Only the owner of the currently observed job state may advance it.
    /// A staged body survives termination between file creation and read-back.
    @discardableResult
    public func advance(_ observed: AssistantWork, to next: AssistantWork.State, body: String? = nil) throws -> AssistantWork {
        try database.write { db in
            guard var job = try AssistantWork.fetchOne(db, key: observed.id),
                  job.state == observed.state, job.generation == observed.generation,
                  job.version == observed.version, job.ruleID == observed.ruleID,
                  let rule = try FollowUpRecord.fetchOne(db, key: job.ruleID),
                  rule.enabled, rule.generation == job.generation else { throw AssistantError.ruleChanged }
            if next != .stopped && next != .complete {
                guard rule.sourceRevision == job.revision else { throw AssistantError.sourceChanged }
            }
            try job.transition(to: next, body: body)
            try job.update(db)
            return job
        }
    }
}

extension AssistantFollowUpStore {
    /// Called only for a committed workspace move or removal. Copies never inherit a rule.
    /// A nil destination removes the binding. An empty output path means deleted,
    /// distinct from legacy jobs whose destination is derived from their ID.
    public func updatePaths(in workspace: UUID, from: String, to: String?) throws -> Set<UUID> {
        func valid(_ path: String) -> Bool {
            path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
            }
        }
        guard valid(from), to.map(valid) ?? true else { throw AssistantError.sourceUnavailable }
        func affected(_ path: String) -> Bool { path == from || path.hasPrefix(from + "/") }
        func destination(_ path: String) -> String? {
            to.map { $0 + String(path.dropFirst(from.count)) }
        }
        return try database.write { db in
            let all = try FollowUpRecord.filter(Column("workspaceID") == workspace).fetchAll(db)
            var stopped = Set<UUID>()
            for var rule in all where affected(rule.sourceID) {
                if let path = destination(rule.sourceID) {
                    rule.sourceID = path
                    try db.execute(sql: "UPDATE floe_assistant_suggestion SET sourceID = ? WHERE ruleID = ?",
                                   arguments: [path, rule.id])
                } else {
                    stopped.insert(rule.id)
                    rule.enabled = false
                    rule.automaticKind = nil
                }
                try rule.update(db)
            }
            for var job in try AssistantWork.filter(Column("workspaceID") == workspace).fetchAll(db) {
                var changed = false
                if affected(job.sourceID), let path = destination(job.sourceID) {
                    job.sourceID = path
                    changed = true
                }
                if job.state == .complete, affected(job.filename) {
                    job.outputPath = destination(job.filename) ?? ""
                    changed = true
                } else if job.state != .complete && job.state != .stopped &&
                            (stopped.contains(job.ruleID) || affected(job.filename)
                             || (to == nil && affected(job.sourceID))) {
                    try job.transition(to: .stopped, body: nil)
                    changed = true
                }
                if changed { try job.update(db) }
            }
            return stopped
        }
    }

    public func isOutput(_ key: AssistantSourceKey) throws -> Bool {
        try database.read { db in
            try AssistantWork.filter(Column("workspaceID") == key.workspaceID && Column("outputPath") == key.sourceID)
                .fetchCount(db) > 0
        }
    }
}

public enum AssistantUsageError: Error, Sendable {
    case dailyLimit, frequentChanges
}

public struct AssistantUsage: Sendable {
    public var attempts: Int
    public var tokens: Int
    public var unknown: Int
}

extension AssistantFollowUpStore {
    /// Count dispatches even if the provider never responds. A zero daily
    /// setting means no user cap. The short burst check protects a single
    /// source from a save loop, without blocking unrelated work.
    public func beginAttempt(for job: AssistantWork, dailyLimit: Int = 0,
                             now: Date = Date(), calendar: Calendar = .current) throws -> UUID {
        try database.write { db in
            guard let live = try AssistantWork.fetchOne(db, key: job.id),
                  live.state == .generating, live.version == job.version,
                  let rule = try FollowUpRecord.fetchOne(db, key: live.ruleID),
                  rule.enabled, rule.generation == live.generation,
                  rule.sourceRevision == live.revision else { throw AssistantError.ruleChanged }
            let start = calendar.startOfDay(for: now).timeIntervalSince1970
            if dailyLimit > 0, try Int.fetchOne(db, sql: "SELECT count(*) FROM assistant_attempt WHERE start >= ?",
                                              arguments: [start]) ?? 0 >= dailyLimit {
                throw AssistantUsageError.dailyLimit
            }
            let recent = try Int.fetchOne(db, sql: "SELECT count(*) FROM assistant_attempt WHERE rule = ? AND start > ?",
                                          arguments: [live.ruleID, now.timeIntervalSince1970 - 120]) ?? 0
            guard recent < 3 else { throw AssistantUsageError.frequentChanges }
            let id = UUID()
            try db.execute(sql: "INSERT INTO assistant_attempt(id, job, rule, start) VALUES (?,?,?,?)",
                           arguments: [id, job.id, live.ruleID, now.timeIntervalSince1970])
            return id
        }
    }

    /// Streaming providers can repeat cumulative totals, or split prompt and
    /// completion usage into separate events. Never add repeated snapshots.
    public func recordUsage(id: UUID, input: Int, output: Int) throws {
        guard input >= 0, output >= 0 else { return }
        try database.write { db in
            try db.execute(sql: """
                UPDATE assistant_attempt SET input = max(ifnull(input,0),?), output = max(ifnull(output,0),?)
                WHERE id = ?
                """, arguments: [input, output, id])
        }
    }

    public func usage(on day: Date = Date(), calendar: Calendar = .current) throws -> AssistantUsage {
        guard let range = calendar.dateInterval(of: .day, for: day) else { throw AssistantError.invalidSelection }
        return try database.read { db in
            let row = try Row.fetchOne(db, sql: """
                SELECT count(*) AS attempts, ifnull(sum(input + output), 0) AS tokens,
                       count(*) - count(input) AS missing FROM assistant_attempt WHERE start >= ? AND start < ?
                """, arguments: [range.start.timeIntervalSince1970, range.end.timeIntervalSince1970])
            guard let row else { throw AssistantError.sourceUnavailable }
            return AssistantUsage(attempts: row["attempts"], tokens: row["tokens"], unknown: row["missing"])
        }
    }
}

extension AssistantFollowUpStore {
    /// Only the current, manually selected quote can become the basis for a
    /// recalculation. Never allow the model to specify a parent file path.
    public func recalculate(_ parent: AssistantWork, contents: String) throws -> AssistantWork {
        let updated = try AssistantQuote.recalculated(contents)
        let basis = AssistantWork.hash(contents)
        return try database.write { db in
            guard let current = try AssistantWork.fetchOne(db, key: parent.id),
                  current.state == .complete, current.kind == .quotation,
                  !current.filename.isEmpty, current.filename == parent.filename,
                  let rule = try FollowUpRecord.fetchOne(db, key: current.ruleID),
                  rule.enabled, rule.generation == current.generation else { throw AssistantError.ruleChanged }
            if updated == contents { return current }
            if let saved = try AssistantWork.filter(Column("correctedFrom") == parent.id && Column("revision") == basis)
                .filter(Column("state") != AssistantWork.State.stopped.rawValue).fetchOne(db) {
                return saved
            }
            var result = AssistantWork(id: UUID(), ruleID: current.ruleID, generation: current.generation,
                workspaceID: current.workspaceID, sourceID: current.filename, correctedFrom: current.id,
                revision: basis, kind: .quotation, state: .generating, createdAt: Date())
            try result.transition(to: .staged, body: updated)
            try result.insert(db)
            return result
        }
    }
}
