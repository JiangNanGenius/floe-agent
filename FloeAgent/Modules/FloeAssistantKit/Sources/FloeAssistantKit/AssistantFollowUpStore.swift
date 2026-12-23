// SPDX-License-Identifier: MPL-2.0
import Foundation
import GRDB

struct FollowUpRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "floe_assistant_follow_up"
    var id: UUID
    var workspaceID: UUID
    var sourceID: String
    var generation: UUID
    var sourceRevision: String
    var openItemDigests: [String]
    var enabled: Bool
    var automaticKind: AssistantWork.Kind?

    var key: AssistantSourceKey { .init(workspaceID: workspaceID, sourceID: sourceID) }
}

enum SuggestionDecision: String, Codable, Sendable {
    case pending, accepted, dismissed
}

struct SuggestionRecord: Codable, FetchableRecord, PersistableRecord, Sendable {
    static let databaseTableName = "floe_assistant_suggestion"
    var id: UUID
    var ruleID: UUID
    var workspaceID: UUID
    var sourceID: String
    var generation: UUID
    var sourceRevision: String
    var addedItemDigests: [String]
    var decision: SuggestionDecision

    var source: AssistantSourceVersion {
        .init(key: .init(workspaceID: workspaceID, sourceID: sourceID), revision: sourceRevision)
    }
}

public struct AssistantFollowUpStore: Sendable {
    let database: any DatabaseWriter

    public init(database: any DatabaseWriter) throws {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("floe_assistant_follow_up_v1") { db in
            try db.create(table: FollowUpRecord.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("workspaceID", .blob).notNull()
                table.column("sourceID", .text).notNull()
                table.column("generation", .blob).notNull()
                table.column("sourceRevision", .text).notNull()
                table.column("openItemDigests", .text).notNull()
                table.column("enabled", .boolean).notNull()
            }
            try db.create(table: SuggestionRecord.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("ruleID", .blob).notNull().references(FollowUpRecord.databaseTableName)
                table.column("workspaceID", .blob).notNull().indexed()
                table.column("sourceID", .text).notNull()
                table.column("generation", .blob).notNull()
                table.column("sourceRevision", .text).notNull()
                table.column("addedItemDigests", .text).notNull()
                table.column("decision", .text).notNull()
                table.uniqueKey(["ruleID", "generation", "sourceRevision"])
            }
        }
        migrator.registerMigration("floe_assistant_automation_v2") { db in
            try db.create(table: AssistantWork.databaseTableName) { table in
                table.primaryKey("id", .blob)
                table.column("ruleID", .blob).notNull().indexed()
                table.column("generation", .blob).notNull()
                table.column("workspaceID", .blob).notNull()
                table.column("sourceID", .text).notNull()
                table.column("revision", .text).notNull()
                table.column("kind", .text).notNull()
                table.column("state", .text).notNull()
                table.column("createdAt", .datetime).notNull()
                table.column("draft", .text)
                table.column("digest", .text)
            }
            try db.alter(table: FollowUpRecord.databaseTableName) { table in
                table.add(column: "automaticKind", .text)
            }
        }
        migrator.registerMigration("floe_assistant_paths_v3") { db in
            try db.alter(table: AssistantWork.databaseTableName) { table in
                table.add(column: "outputPath", .text)
            }
        }
        migrator.registerMigration("floe_assistant_usage_v4") { db in
            try db.create(table: "assistant_attempt") { table in
                table.primaryKey("id", .blob)
                table.column("job", .blob).notNull().indexed()
                table.column("rule", .blob).notNull().indexed()
                table.column("start", .double).notNull().indexed()
                table.column("input", .integer)
                table.column("output", .integer)
            }
        }
        migrator.registerMigration("floe_assistant_recalculation_v5") { db in
            try db.alter(table: AssistantWork.databaseTableName) { table in
                table.add(column: "correctedFrom", .blob)
            }
        }
        migrator.registerMigration("floe_assistant_plan_task_v6") { db in
            try db.alter(table: AssistantWork.databaseTableName) { table in
                table.add(column: "conversationID", .blob)
            }
        }
        migrator.registerMigration("floe_assistant_context_v7") { db in
            try db.execute(sql: """
                CREATE TABLE assistantPrivateNote (id TEXT PRIMARY KEY, payload BLOB NOT NULL);
                CREATE TABLE assistantPrivatePause (id INTEGER PRIMARY KEY CHECK(id = 1));
                """)
        }
        try migrator.migrate(database)
        self.database = database
    }

    func enable(id: UUID, source: AssistantSourceVersion, baseline: [String], expected: FollowUpRecord?) throws {
        try database.write { db in
            let original = try FollowUpRecord.fetchOne(db, key: id)
            if let original {
                guard original.key == source.key else { throw AssistantError.idConflict }
            }
            guard original?.generation == expected?.generation, original?.enabled == expected?.enabled else {
                throw AssistantError.ruleChanged
            }
            if original?.enabled == true { return }
            let duplicate = try FollowUpRecord
                .filter(Column("workspaceID") == source.key.workspaceID && Column("sourceID") == source.key.sourceID)
                .filter(Column("enabled") == true).fetchCount(db)
            guard duplicate == 0 else { throw AssistantError.idConflict }
            try FollowUpRecord(
                id: id, workspaceID: source.key.workspaceID, sourceID: source.key.sourceID,
                generation: UUID(), sourceRevision: source.revision, openItemDigests: baseline, enabled: true
            ).save(db)
        }
    }

    public func stop(_ id: UUID, workspaceID: UUID) throws { try pause(id: id, workspaceID: workspaceID) }

    func pause(id: UUID, workspaceID: UUID) throws {
        try database.write { db in
            guard var rule = try FollowUpRecord.fetchOne(db, key: id), rule.workspaceID == workspaceID else {
                throw AssistantError.ruleUnavailable
            }
            rule.enabled = false
            rule.automaticKind = nil
            try db.execute(sql: """
                UPDATE floe_assistant_work SET state = 'stopped', draft = NULL
                WHERE ruleID = ? AND state != 'complete'
                """, arguments: [id])
            try rule.update(db)
        }
    }

    /// Revoke the source and clear its suggestion history. Published outputs
    /// live in the user's project and remain accessible from Activity.
    public func forget(ruleID: UUID, workspaceID: UUID) throws {
        try database.write { db in
            guard let current = try FollowUpRecord.fetchOne(db, key: ruleID),
                  current.workspaceID == workspaceID else { throw AssistantError.ruleUnavailable }
            try db.execute(sql: "DELETE FROM floe_assistant_suggestion WHERE ruleID = ?", arguments: [ruleID])
            try db.execute(sql: "DELETE FROM floe_assistant_work WHERE ruleID = ? AND state != 'complete'", arguments: [ruleID])
            try current.delete(db)
        }
    }

    func rule(id: UUID) throws -> FollowUpRecord? {
        try database.read { try FollowUpRecord.fetchOne($0, key: id) }
    }

    func recordEvaluation(_ evaluated: FollowUpRecord, revision: String, digests: [String]) throws -> UUID? {
        try database.write { db in
            guard var current = try FollowUpRecord.fetchOne(db, key: evaluated.id), current.enabled,
                  current.generation == evaluated.generation, current.key == evaluated.key else { throw AssistantError.ruleChanged }

            let prior = try SuggestionRecord
                .filter(Column("ruleID") == current.id)
                .filter(Column("generation") == current.generation)
                .filter(Column("sourceRevision") == current.sourceRevision)
                .fetchOne(db)
            if current.sourceRevision == revision { return prior?.id }
            guard current.sourceRevision == evaluated.sourceRevision else { throw AssistantError.ruleChanged }

            let pending = prior.flatMap { $0.decision == .pending ? $0 : nil }
            let original = Set(current.openItemDigests)
            let outstanding = Set(pending?.addedItemDigests ?? [])
            let actionable = digests.filter { !original.contains($0) || outstanding.contains($0) }
            current.sourceRevision = revision
            current.openItemDigests = digests
            try current.update(db)
            guard !actionable.isEmpty else { return nil }

            // A revision can reformat a note while its additions are still pending. Keep one card
            // and advance its evidence to the latest revision instead of losing the open items.
            // A user can undo back to a previously evaluated version. Preserve its
            // original decision instead of colliding with the unique revision key.
            if let previous = try SuggestionRecord
                .filter(Column("ruleID") == current.id && Column("generation") == current.generation)
                .filter(Column("sourceRevision") == revision).fetchOne(db) {
                return previous.decision == .pending ? previous.id : nil
            }
            if var pending {
                pending.sourceRevision = revision
                pending.addedItemDigests = actionable
                try pending.update(db)
                return pending.id
            }

            let suggestion = SuggestionRecord(
                id: UUID(), ruleID: current.id, workspaceID: current.workspaceID, sourceID: current.sourceID,
                generation: current.generation, sourceRevision: revision, addedItemDigests: actionable, decision: .pending
            )
            try suggestion.insert(db)
            return suggestion.id
        }
    }

    func pending(workspaceID: UUID) throws -> [SuggestionRecord] {
        try database.read { db in
            try SuggestionRecord.fetchAll(db, sql: """
                SELECT suggestion.*
                FROM floe_assistant_suggestion suggestion
                JOIN floe_assistant_follow_up rule ON suggestion.ruleID = rule.id
                WHERE suggestion.workspaceID = ? AND suggestion.decision = 'pending' AND rule.enabled
                  AND suggestion.generation = rule.generation AND suggestion.sourceRevision = rule.sourceRevision
                ORDER BY suggestion.rowid DESC
                """, arguments: [workspaceID])
        }
    }

    func suggestion(id: UUID, workspaceID: UUID) throws -> SuggestionRecord {
        try database.read { db in
            guard let record = try SuggestionRecord.fetchOne(db, key: id), record.workspaceID == workspaceID else {
                throw AssistantError.suggestionUnavailable
            }
            return record
        }
    }

    func decide(id: UUID, workspaceID: UUID, decision: SuggestionDecision, expectedSource: AssistantSourceVersion? = nil) throws {
        try database.write { db in
            guard var record = try SuggestionRecord.fetchOne(db, key: id), record.workspaceID == workspaceID else {
                throw AssistantError.suggestionUnavailable
            }
            if let expectedSource, record.source != expectedSource { throw AssistantError.sourceChanged }
            if record.decision == decision { return }
            guard record.decision == .pending else { throw AssistantError.suggestionUnavailable }
            if decision == .accepted {
                guard let rule = try FollowUpRecord.fetchOne(db, key: record.ruleID), rule.enabled,
                      rule.generation == record.generation, rule.sourceRevision == record.sourceRevision else {
                    throw AssistantError.ruleChanged
                }
            }
            record.decision = decision
            try record.update(db)
        }
    }
}
