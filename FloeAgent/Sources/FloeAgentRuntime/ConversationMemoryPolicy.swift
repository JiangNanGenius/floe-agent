import Foundation
import GRDB
import FloePersistence

/// Persists a primary model's decision against the owning run. This local
/// transaction never generates another model request.
public struct ConversationMemoryPolicy: Sendable {
    public enum SaveResult: Equatable, Sendable { case none, saved, rejected }

    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    public func isPaused(conversationID: UUID) async throws -> Bool {
        try await database.reader { db in
            try Bool.fetchOne(db, sql: "SELECT paused FROM conversation_memory_policy WHERE conversation_id=?",
                arguments: [conversationID.uuidString]) ?? false
        }
    }

    /// Also fences runs created before the migration when the user resumes
    /// them through the normal chat entry point.
    public func prepare(runID: UUID, conversationID: UUID) async throws -> Bool {
        try await database.writer { db in
            let arguments: StatementArguments = [runID.uuidString, conversationID.uuidString]
            try db.execute(sql: """
                UPDATE runs SET memory_capture='pending'
                WHERE id=? AND conversation_id=? AND memory_capture IS NULL
                    AND state NOT IN ('completed', 'cancelled')
                """, arguments: arguments)
            return try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM runs WHERE id=? AND conversation_id=? AND memory_capture IS NOT NULL)
                """, arguments: arguments) == true
        }
    }

    @discardableResult
    public func commit(_ intent: ConversationMemoryIntent?, runID: UUID, conversationID: UUID) async throws -> SaveResult {
        try await database.writer { db in
            let owner = conversationID.uuidString
            let run = runID.uuidString
            guard let row = try Row.fetchOne(db, sql: """
                SELECT rowid AS run_order FROM runs
                WHERE id=? AND conversation_id=? AND memory_capture='pending'
                    AND state NOT IN ('completed', 'cancelled', 'failed')
                """, arguments: [run, owner]) else { return .none }
            let runOrder: Int64 = row["run_order"]
            let existing = try Row.fetchOne(db, sql: """
                SELECT p.paused,r.rowid AS last_run_order FROM conversation_memory_policy p
                LEFT JOIN runs r ON r.id=p.last_run_id AND r.conversation_id=p.conversation_id
                WHERE p.conversation_id=?
                """, arguments: [owner])
            let lastTransition: Int64 = existing?["last_run_order"] ?? 0
            var paused: Bool = existing?["paused"] ?? false
            let action = intent?.action ?? .skipTurn
            let transition = action == .pauseThread || action == .resumeThread
            let current = runOrder > lastTransition
            if transition, current, action == .pauseThread || existing != nil {
                paused = action == .pauseThread
                try db.execute(sql: """
                    INSERT INTO conversation_memory_policy(conversation_id,paused,last_run_id) VALUES (?,?,?)
                    ON CONFLICT(conversation_id) DO UPDATE SET paused=excluded.paused,last_run_id=excluded.last_run_id
                    """, arguments: [owner, paused, run])
                if paused {
                    try db.execute(sql: """
                        UPDATE runs SET memory_capture='excluded'
                        WHERE conversation_id=? AND rowid<?
                        """, arguments: [owner, runOrder])
                    try Self.retractAutomaticMemories(conversation: owner, database: db)
                }
            }
            let remember = intent?.remember
            let capture: String
            if !current || paused || remember != nil || action == .skipTurn || action == .pauseThread {
                capture = "excluded"
            } else {
                // A reply can quote old protected history even after the
                // user resumes memory. Only fresh user text is eligible then.
                let hasProtectedHistory = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM runs WHERE conversation_id=? AND rowid<?
                        AND memory_capture IN ('pending', 'excluded', 'userOnly'))
                    """, arguments: [owner, runOrder]) == true
                capture = existing == nil && !hasProtectedHistory ? "eligible" : "userOnly"
            }
            try db.execute(sql: "UPDATE runs SET memory_capture=? WHERE id=? AND memory_capture='pending'",
                arguments: [capture, run])
            guard current, let remember else { return .none }
            return try Self.saveExplicitFact(remember, run: run, conversation: conversationID, database: db)
        }
    }

    private static func saveExplicitFact(
        _ fact: String, run: String, conversation: UUID, database db: Database
    ) throws -> SaveResult {
        let text = fact.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, text.utf8.count <= 1_024,
              let row = try Row.fetchOne(db, sql: """
                 SELECT m.id FROM messages m WHERE m.conversation_id=? AND m.role='user'
                 AND m.rowid <= (SELECT MAX(u.rowid) FROM messages u
                    WHERE u.run_id=? AND u.conversation_id=m.conversation_id AND u.role='user')
                 AND instr(m.content,?)>0 ORDER BY m.rowid DESC LIMIT 1
                 """, arguments: [conversation.uuidString, run, text]),
              let messageID = UUID(uuidString: row["id"]) else { return .rejected }
        let evidence = [MemoryEvidenceReference(messageID: messageID, excerpt: text)]
        let candidate = MemoryCandidate(scope: .userProfile, content: text,
            confidence: 1, stability: 1, importance: 0.5, origin: .explicitUserRequest,
            evidence: evidence, originConversationID: conversation)
        guard BoundedMemoryReviewPolicy().disposition(for: candidate) == .activate else { return .rejected }
        if let prior = try Row.fetchOne(db, sql: """
            SELECT id,status FROM memory_entries WHERE scope='user' AND workspace_id IS NULL
                AND conversation_id IS NULL AND normalized_content=?
            """, arguments: [text.lowercased()]),
           let id = UUID(uuidString: prior["id"]) {
            if (prior["status"] as String) == "active" {
                // Explicit consent is independent of the prior automatic source.
                try db.execute(sql: "UPDATE memory_entries SET source_kind='explicitUserRequest' WHERE id=?", arguments: [id.uuidString])
                return .saved
            }
            return .rejected
        }
        let entry = MemoryEntry(scope: .userProfile, status: .active, content: text, confidence: 1,
            importance: 0.5, sourceKind: .explicitUserRequest, originConversationID: conversation)
        try SQLiteIntelligenceStore.saveMemory(entry, evidence: evidence, in: db)
        return .saved
    }

    private static func retractAutomaticMemories(conversation owner: String, database db: Database) throws {
        let indexed = try db.tableExists("global_memory_sources")
        let independentLinks = indexed ? """
            AND NOT EXISTS (SELECT 1 FROM global_memory_links l JOIN global_memory_sources s ON s.id=l.source_id
                WHERE l.memory_id=e.id AND s.available=1 AND s.excluded=0
                  AND (s.id NOT LIKE 'message:%' OR s.owner_id<>?))
            """ : ""
        var arguments: StatementArguments = [owner, owner]
        if indexed { arguments += [owner] }
        let ids = try String.fetchAll(db, sql: """
            SELECT e.id FROM memory_entries e WHERE e.source_kind='automaticTurnReview' AND e.origin_conversation_id=?
              AND NOT EXISTS (SELECT 1 FROM memory_evidence ev JOIN messages m ON m.id=ev.message_id
                WHERE ev.memory_id=e.id AND m.conversation_id<>?) \(independentLinks)
            """, arguments: arguments)
        let now = Date()
        for raw in ids {
            if let id = UUID(uuidString: raw) {
                try SQLiteIntelligenceStore.deleteMemory(id, revision: Int64(now.timeIntervalSince1970 * 1_000),
                    deletedAt: now.ISO8601Format(), db: db)
            }
        }
        try db.execute(sql: "DELETE FROM memory_candidates WHERE origin='automaticTurnReview' AND origin_conversation_id=?",
            arguments: [owner])
        guard indexed else { return }
        let sources = "SELECT id FROM global_memory_sources WHERE owner_id=? AND id LIKE 'message:%'"
        try db.execute(sql: "DELETE FROM global_memory_fts WHERE chunk_id IN (SELECT id FROM global_memory_chunks WHERE source_id IN (\(sources)))", arguments: [owner])
        try db.execute(sql: "DELETE FROM global_memory_chunks WHERE source_id IN (\(sources))", arguments: [owner])
        try db.execute(sql: "DELETE FROM global_memory_jobs WHERE source_id IN (\(sources))", arguments: [owner])
        try db.execute(sql: "DELETE FROM global_memory_links WHERE source_id IN (\(sources))", arguments: [owner])
        try db.execute(sql: "UPDATE global_memory_sources SET available=0,revision='' WHERE owner_id=? AND id LIKE 'message:%'", arguments: [owner])
    }
}
