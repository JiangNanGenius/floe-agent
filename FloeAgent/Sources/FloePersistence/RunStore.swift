// FloePersistence — Run / event-thread / usage / error / checkpoint store.
// See docs/ALPHA_DAILY_PLAN.md (Persistence v3). Append-only event thread;
// no secret-bearing payload is ever persisted.

import Foundation
import GRDB
import FloeCore
import FloeModels

/// A persisted agent run header.
public struct RunRecord: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var conversationID: UUID
    public var state: String
    public var goal: String
    public var startedAt: Date
    public var endedAt: Date?
    public var goalID: UUID?
    public var providerID: UUID?
    public var modelID: UUID?
    public var providerName: String?
    public var modelName: String?
    /// Immutable execution contract for this run. NULL is reserved for legacy
    /// rows whose historical mode could not be proven during migration.
    public var conversationMode: String?
    public var executionBinding: TaskExecutionBinding?

    public init(
        id: UUID,
        conversationID: UUID,
        state: String,
        goal: String,
        startedAt: Date,
        endedAt: Date? = nil,
        goalID: UUID? = nil,
        providerID: UUID? = nil,
        modelID: UUID? = nil,
        providerName: String? = nil,
        modelName: String? = nil,
        conversationMode: String? = nil,
        executionBinding: TaskExecutionBinding? = nil
    ) {
        self.id = id
        self.conversationID = conversationID
        self.state = state
        self.goal = goal
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.goalID = goalID
        self.providerID = providerID
        self.modelID = modelID
        self.providerName = providerName
        self.modelName = modelName
        self.conversationMode = conversationMode
        self.executionBinding = executionBinding
    }
}

/// Read-only keyset position; a cursor is never ownership authority.
public struct ConversationRunCursor: Sendable, Codable, Hashable {
    public var startedAt: Date
    public var runID: UUID
    public init(startedAt: Date, runID: UUID) { self.startedAt = startedAt; self.runID = runID }
}
public struct ConversationRunPage: Sendable, Hashable {
    public var runs: [RunRecord]
    public var earlierCursor: ConversationRunCursor?
    public var hasEarlier: Bool
    public init(runs: [RunRecord], earlierCursor: ConversationRunCursor?, hasEarlier: Bool) {
        self.runs = runs; self.earlierCursor = earlierCursor; self.hasEarlier = hasEarlier
    }
}

/// The latest run fields needed to render a conversation in the task list.
public struct ConversationRunSummary: Sendable, Equatable {
    public let state: String
    public let startedAt: Date
    public let modelID: UUID?

    public init(state: String, startedAt: Date, modelID: UUID?) {
        self.state = state
        self.startedAt = startedAt
        self.modelID = modelID
    }
}

/// Durable run + event-thread access. Events are append-only and ordered by
/// a per-run monotonic sequence; checkpoints upsert by run.
public protocol RunStore: Sendable {
    func saveRun(_ run: RunRecord) async throws
    func run(id: UUID) async throws -> RunRecord?
    func runs(conversationID: UUID) async throws -> [RunRecord]
    func recentRuns(conversationID: UUID, limit: Int) async throws -> [RunRecord]
    func latestRunSummaries(conversationIDs: [UUID]) async throws -> [UUID: ConversationRunSummary]
    func runPage(conversationID: UUID, before cursor: ConversationRunCursor?, limit: Int) async throws -> ConversationRunPage
    func nonTerminalRuns() async throws -> [RunRecord]
    func updateRunState(id: UUID, state: String, endedAt: Date?) async throws
    func assignGoal(runID: UUID, goalID: UUID) async throws

    /// Appends an event using the next sequence for the run (atomic per writer).
    @discardableResult
    func appendEvent(runID: UUID, kind: RunEventRecord.Kind, payloadJSON: String) async throws -> RunEventRecord
    func events(runID: UUID) async throws -> [RunEventRecord]
    func recentEvents(runID: UUID, limit: Int) async throws -> [RunEventRecord]
    func earlierEvents(runID: UUID, beforeSequence: Int, limit: Int) async throws -> [RunEventRecord]
    /// Reads only events newer than the caller's durable watermark.
    func events(runID: UUID, afterSequence: Int, limit: Int) async throws -> [RunEventRecord]

    func recordUsage(_ usage: RunUsageRecord) async throws
    func usage(runID: UUID) async throws -> [RunUsageRecord]

    func recordError(_ error: RunErrorRecord) async throws
    func errors(runID: UUID) async throws -> [RunErrorRecord]

    func saveCheckpoint(runID: UUID, conversationID: UUID, formatVersion: Int, state: String, bodyJSON: String) async throws
    func checkpointBody(runID: UUID) async throws -> String?
    func deleteCheckpoint(runID: UUID) async throws

    /// Aggregated usage statistics across all runs.
    func usageStatistics() async throws -> UsageStatistics
}

public extension RunStore {
    /// Compatibility for mocks/RAM stores. SQLite overrides with bounded SQL.
    func runPage(conversationID: UUID, before cursor: ConversationRunCursor?, limit: Int) async throws -> ConversationRunPage {
        let ordered = try await runs(conversationID: conversationID).sorted {
            ($0.startedAt, $0.id.uuidString) > ($1.startedAt, $1.id.uuidString)
        }
        let eligible = ordered.filter { run in
            cursor.map { (run.startedAt, run.id.uuidString) < ($0.startedAt, $0.runID.uuidString) } ?? true
        }
        let page = Array(eligible.prefix(min(100, max(1, limit))))
        return .init(runs: page, earlierCursor: page.last.map { .init(startedAt: $0.startedAt, runID: $0.id) }, hasEarlier: eligible.count > page.count)
    }
    func earlierEvents(runID: UUID, beforeSequence: Int, limit: Int) async throws -> [RunEventRecord] {
        Array(try await events(runID: runID).filter { $0.sequence < beforeSequence }.suffix(max(1, limit)))
    }
    func recentRuns(conversationID: UUID, limit: Int) async throws -> [RunRecord] {
        Array(try await runs(conversationID: conversationID).prefix(max(1, limit)))
    }

    func latestRunSummaries(conversationIDs: [UUID]) async throws -> [UUID: ConversationRunSummary] {
        var summaries: [UUID: ConversationRunSummary] = [:]
        for id in Set(conversationIDs) {
            try Task.checkCancellation()
            if let run = try? await recentRuns(conversationID: id, limit: 1).first {
                summaries[id] = .init(state: run.state, startedAt: run.startedAt, modelID: run.modelID)
            }
        }
        return summaries
    }

    func recentEvents(runID: UUID, limit: Int) async throws -> [RunEventRecord] {
        Array(try await events(runID: runID).suffix(max(1, limit)))
    }

    func events(runID: UUID, afterSequence: Int, limit: Int) async throws -> [RunEventRecord] {
        Array(try await events(runID: runID)
            .lazy.filter { $0.sequence > afterSequence }.prefix(max(1, limit)))
    }
}

/// One recent run, identified for binding an after-success schedule to a
/// CONCRETE upstream run.
public struct RecentRunSummary: Sendable, Hashable, Identifiable {
    public var id: UUID
    public var conversationID: UUID
    public var conversationTitle: String
    public var state: String
    public var startedAt: Date

    public init(
        id: UUID,
        conversationID: UUID,
        conversationTitle: String,
        state: String,
        startedAt: Date
    ) {
        self.id = id
        self.conversationID = conversationID
        self.conversationTitle = conversationTitle
        self.state = state
        self.startedAt = startedAt
    }
}

/// Aggregated token/cost usage across all runs.
public struct UsageStatistics: Sendable, Codable, Hashable {
    public var totalInputTokens: Int
    public var totalOutputTokens: Int
    public var totalTokens: Int
    public var totalRuns: Int
    public var cacheReadTokens: Int?
    public var cacheWriteTokens: Int?
    public var reasoningTokens: Int?
    public var averageTokensPerSecond: Double?
    public var averageTimeToFirstTokenMs: Double?
    public var averageDurationMs: Double?
    public var byDay: [DailyUsage]
    public var byConversation: [UsageBreakdown]
    public var byModel: [UsageBreakdown]
    public var byProvider: [UsageBreakdown]

    public init(
        totalInputTokens: Int,
        totalOutputTokens: Int,
        totalTokens: Int,
        totalRuns: Int,
        cacheReadTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        averageTokensPerSecond: Double? = nil,
        averageTimeToFirstTokenMs: Double? = nil,
        averageDurationMs: Double? = nil,
        byDay: [DailyUsage],
        byConversation: [UsageBreakdown] = [],
        byModel: [UsageBreakdown] = [],
        byProvider: [UsageBreakdown] = []
    ) {
        self.totalInputTokens = totalInputTokens
        self.totalOutputTokens = totalOutputTokens
        self.totalTokens = totalTokens
        self.totalRuns = totalRuns
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.averageTokensPerSecond = averageTokensPerSecond
        self.averageTimeToFirstTokenMs = averageTimeToFirstTokenMs
        self.averageDurationMs = averageDurationMs
        self.byDay = byDay
        self.byConversation = byConversation
        self.byModel = byModel
        self.byProvider = byProvider
    }
}

public struct UsageBreakdown: Sendable, Codable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var inputTokens: Int
    public var outputTokens: Int
    public var runs: Int
    public var cacheReadTokens: Int?
    public var cacheWriteTokens: Int?
    public var reasoningTokens: Int?
    public var averageTokensPerSecond: Double?
    public var averageTimeToFirstTokenMs: Double?
    public var averageDurationMs: Double?

    public init(
        id: String,
        label: String,
        inputTokens: Int,
        outputTokens: Int,
        runs: Int,
        cacheReadTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        averageTokensPerSecond: Double? = nil,
        averageTimeToFirstTokenMs: Double? = nil,
        averageDurationMs: Double? = nil
    ) {
        self.id = id
        self.label = label
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.runs = runs
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.averageTokensPerSecond = averageTokensPerSecond
        self.averageTimeToFirstTokenMs = averageTimeToFirstTokenMs
        self.averageDurationMs = averageDurationMs
    }

    /// Cache-normalized token volume. Provider adapters store OpenAI-style
    /// `input_tokens` without its cached subset, so each dimension appears
    /// exactly once here.
    public var totalTokens: Int {
        inputTokens + outputTokens + (cacheReadTokens ?? 0) + (cacheWriteTokens ?? 0)
    }
}

public struct DailyUsage: Sendable, Codable, Hashable, Identifiable {
    public var id: String { date }
    public var date: String
    public var inputTokens: Int
    public var outputTokens: Int
    public var cacheReadTokens: Int?
    public var cacheWriteTokens: Int?
    public var runs: Int

    public init(
        date: String,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        runs: Int
    ) {
        self.date = date
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.runs = runs
    }

    public var totalTokens: Int {
        inputTokens + outputTokens + (cacheReadTokens ?? 0) + (cacheWriteTokens ?? 0)
    }
}

/// SQLite/GRDB implementation of `RunStore`.
public actor SQLiteRunStore: RunStore {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    public func saveRun(_ run: RunRecord) async throws {
        try await database.writer { db in
            try db.execute(
                sql: """
                    INSERT INTO runs (
                        id, conversation_id, state, goal, started_at, ended_at, goal_id,
                        provider_id, model_id, provider_name_snapshot, model_name_snapshot,
                        conversation_mode, execution_binding_json
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        state = excluded.state,
                        goal = excluded.goal,
                        ended_at = excluded.ended_at,
                        provider_id = COALESCE(excluded.provider_id, runs.provider_id),
                        model_id = COALESCE(excluded.model_id, runs.model_id),
                        provider_name_snapshot = COALESCE(
                            excluded.provider_name_snapshot, runs.provider_name_snapshot
                        ),
                        model_name_snapshot = COALESCE(
                            excluded.model_name_snapshot, runs.model_name_snapshot
                        ),
                        conversation_mode = runs.conversation_mode,
                        execution_binding_json = COALESCE(runs.execution_binding_json, excluded.execution_binding_json)
                    """,
                arguments: [
                    run.id.uuidString,
                    run.conversationID.uuidString,
                    run.state,
                    run.goal,
                    PersistenceCodec.encode(run.startedAt),
                    run.endedAt.map(PersistenceCodec.encode),
                    run.goalID?.uuidString,
                    run.providerID?.uuidString,
                    run.modelID?.uuidString,
                    run.providerName,
                    run.modelName,
                    run.conversationMode,
                    try run.executionBinding?.encoded()
                ]
            )
        }
    }

    public func run(id: UUID) async throws -> RunRecord? {
        try await database.reader { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM runs WHERE id = ?",
                arguments: [id.uuidString]
            ) else { return nil }
            return try Self.run(from: row)
        }
    }

    public func runs(conversationID: UUID) async throws -> [RunRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM runs WHERE conversation_id = ? ORDER BY started_at DESC, id",
                arguments: [conversationID.uuidString]
            ).map(Self.run(from:))
        }
    }

    /// Recent runs across conversations with their owning conversation's
    /// title, for selecting the CONCRETE upstream run an after-success
    /// schedule is bound to. Bounded and read-only.
    public func recentRunSummaries(limit: Int = 20) async throws -> [RecentRunSummary] {
        try await database.reader { db in
            try Row.fetchAll(db, sql: """
                SELECT r.id AS id, r.conversation_id AS conversation_id,
                       COALESCE(c.title, '') AS title, r.state AS state,
                       r.started_at AS started_at
                FROM runs r
                LEFT JOIN conversations c ON c.id = r.conversation_id
                ORDER BY r.started_at DESC, r.id DESC
                LIMIT ?
                """, arguments: [max(1, min(limit, 100))]).map { row in
                RecentRunSummary(
                    id: UUID(uuidString: row["id"]) ?? UUID(),
                    conversationID: UUID(uuidString: row["conversation_id"]) ?? UUID(),
                    conversationTitle: row["title"],
                    state: row["state"],
                    startedAt: (try? PersistenceCodec.decodeDate(row["started_at"])) ?? Date()
                )
            }
        }
    }

    /// Bounded diagnostics from durable records, independent of the rolling
    /// device log. Never select goals, conversation text, arguments or outputs.
    public func diagnosticRunSummaries(limit: Int = 20) async throws -> [String] {
        try await database.reader { db in
            let rows = try Row.fetchAll(db, sql: "SELECT id, state, started_at FROM runs ORDER BY started_at DESC, id LIMIT ?", arguments: [min(50, max(1, limit))])
            return try rows.compactMap { row -> String? in
                guard let id = UUID(uuidString: row["id"]) else { return nil }
                let rawState: String = row["state"]
                let state = rawState.count <= 32 && rawState.allSatisfy({ $0.isASCII && $0.isLetter }) ? rawState : "unknown"
                let events = try Row.fetchAll(db, sql: "SELECT kind, COUNT(*) AS total FROM run_events WHERE run_id = ? GROUP BY kind", arguments: [id.uuidString])
                let known = Set(["status", "toolRequest", "toolResult", "error", "reasoning", "assistantText", "usage"])
                let counts = events.compactMap { event -> String? in
                    let kind: String = event["kind"], total: Int = event["total"]
                    return known.contains(kind) ? "\(kind)=\(total)" : nil
                }.sorted().joined(separator: " ")
                let outcomes = try Row.fetchAll(db, sql: """
                    SELECT json_extract(payload_json, '$.status') AS outcome, COUNT(*) AS total
                    FROM run_events WHERE run_id = ? AND kind = 'toolResult' AND json_valid(payload_json)
                    GROUP BY outcome
                    """, arguments: [id.uuidString])
                let receipts = outcomes.map { result -> String in
                    let value: String? = result["outcome"], total: Int = result["total"]
                    let status = value.flatMap { ["ok", "failed", "cancelled", "denied", "needsUser"].contains($0) ? $0 : nil } ?? "unknown"
                    return "\(status)=\(total)"
                }.sorted().joined(separator: " ")
                let time = try PersistenceCodec.decodeDate(row["started_at"])
                return "run=\(id.uuidString) started=\(ISO8601DateFormatter().string(from: time)) state=\(state) events[\(counts)] receipts[\(receipts)]"
            }
        }
    }

    public func runPage(conversationID: UUID, before cursor: ConversationRunCursor?, limit: Int) async throws -> ConversationRunPage {
        let bounded = min(100, max(1, limit))
        return try await database.reader { db in
            var arguments: StatementArguments = [conversationID.uuidString]
            let predicate: String
            if let cursor {
                predicate = "AND (started_at < ? OR (started_at = ? AND id < ?))"
                let date = PersistenceCodec.encode(cursor.startedAt)
                arguments += [date, date, cursor.runID.uuidString]
            } else { predicate = "" }
            arguments += [bounded + 1]
            let rows = try Row.fetchAll(db, sql: "SELECT * FROM runs WHERE conversation_id = ? \(predicate) ORDER BY started_at DESC, id DESC LIMIT ?", arguments: arguments)
            let page = try rows.prefix(bounded).map(Self.run(from:))
            return .init(runs: page, earlierCursor: page.last.map { .init(startedAt: $0.startedAt, runID: $0.id) }, hasEarlier: rows.count > bounded)
        }
    }

    public func recentRuns(conversationID: UUID, limit: Int) async throws -> [RunRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM runs
                    WHERE conversation_id = ?
                    ORDER BY started_at DESC, id DESC
                    LIMIT ?
                    """,
                arguments: [conversationID.uuidString, max(1, limit)]
            ).map(Self.run(from:))
        }
    }

    public func latestRuns(conversationIDs: [UUID]) async throws -> [UUID: RunRecord] {
        guard !conversationIDs.isEmpty else { return [:] }
        let batchSize = 300
        return try await database.reader { db in
            var result: [UUID: RunRecord] = [:]
            for offset in stride(from: 0, to: conversationIDs.count, by: batchSize) {
                let identifiers = conversationIDs[offset..<min(offset + batchSize, conversationIDs.count)]
                let placeholders = Array(repeating: "?", count: identifiers.count).joined(separator: ", ")
                let rows = try Row.fetchAll(
                    db,
                    sql: """
                        SELECT latest.* FROM conversations AS task
                        JOIN runs AS latest ON latest.id = (
                            SELECT candidate.id FROM runs AS candidate
                            WHERE candidate.conversation_id = task.id
                            ORDER BY candidate.started_at DESC, candidate.id DESC
                            LIMIT 1
                        )
                        WHERE task.id IN (\(placeholders))
                        """,
                    arguments: StatementArguments(identifiers.map(\.uuidString))
                )
                for row in rows {
                    let record = try Self.run(from: row)
                    result[record.conversationID] = record
                }
            }
            return result
        }
    }

    public func latestRunSummaries(conversationIDs: [UUID]) async throws -> [UUID: ConversationRunSummary] {
        guard !conversationIDs.isEmpty else { return [:] }
        let ids = String(decoding: try JSONEncoder().encode(Set(conversationIDs)), as: UTF8.self)
        return try await database.reader { db in
            // The v31 conversation cursor index supplies the first run for each
            // requested ID. One JSON binding also works beyond SQLite's parameter limit.
            let rows = try Row.fetchCursor(db, sql: """
                SELECT r.conversation_id, r.state, r.started_at, r.model_id
                FROM json_each(?) AS requested
                JOIN runs r ON r.id = (
                    SELECT id FROM runs
                    WHERE conversation_id = requested.value
                    ORDER BY started_at DESC, id DESC
                    LIMIT 1
                )
                """, arguments: [ids])
            let formatter = PersistenceCodec.fractionalDateFormatter()
            var summaries: [UUID: ConversationRunSummary] = [:]
            while let row = try rows.next() {
                guard let conversationID = UUID(uuidString: row["conversation_id"]),
                      let startedAt = try? PersistenceCodec.decodeDate(row["started_at"], fractional: formatter)
                else { continue }
                summaries[conversationID] = .init(
                    state: row["state"],
                    startedAt: startedAt,
                    modelID: (row["model_id"] as String?).flatMap(UUID.init(uuidString:))
                )
            }
            return summaries
        }
    }

    public func nonTerminalRuns() async throws -> [RunRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM runs
                    WHERE state NOT IN ('completed', 'failed', 'checkpointed', 'interrupted', 'cancelled', 'canceled')
                    ORDER BY started_at DESC, id DESC
                    """
            ).map(Self.run(from:))
        }
    }

    public func updateRunState(id: UUID, state: String, endedAt: Date?) async throws {
        try await database.writer { db in
            try db.execute(
                sql: "UPDATE runs SET state = ?, ended_at = ? WHERE id = ?",
                arguments: [state, endedAt.map(PersistenceCodec.encode), id.uuidString]
            )
        }
    }

    public func assignGoal(runID: UUID, goalID: UUID) async throws {
        try await database.writer { db in
            try db.execute(
                sql: "UPDATE runs SET goal_id = ? WHERE id = ?",
                arguments: [goalID.uuidString, runID.uuidString]
            )
        }
    }

    @discardableResult
    public func appendEvent(runID: UUID, kind: RunEventRecord.Kind, payloadJSON: String) async throws -> RunEventRecord {
        try await database.writer { db in
            let next = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(sequence), 0) + 1 FROM run_events WHERE run_id = ?",
                arguments: [runID.uuidString]
            ) ?? 1
            let record = RunEventRecord(
                runID: runID,
                sequence: next,
                kind: kind,
                payloadJSON: payloadJSON
            )
            try db.execute(
                sql: """
                    INSERT INTO run_events (id, run_id, sequence, kind, payload_json, created_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    record.id.uuidString,
                    runID.uuidString,
                    record.sequence,
                    record.kind.rawValue,
                    record.payloadJSON,
                    PersistenceCodec.encode(record.createdAt)
                ]
            )
            return record
        }
    }

    public func events(runID: UUID) async throws -> [RunEventRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM run_events WHERE run_id = ? ORDER BY sequence",
                arguments: [runID.uuidString]
            ).map(Self.event(from:))
        }
    }

    public func recentEvents(runID: UUID, limit: Int) async throws -> [RunEventRecord] {
        try await database.reader { db in
            let rows = try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM run_events
                    WHERE run_id = ?
                    ORDER BY sequence DESC
                    LIMIT ?
                    """,
                arguments: [runID.uuidString, max(1, limit)]
            )
            return try rows.reversed().map(Self.event(from:))
        }
    }

    public func earlierEvents(runID: UUID, beforeSequence: Int, limit: Int) async throws -> [RunEventRecord] {
        try await database.reader { db in
            let rows = try Row.fetchAll(db, sql: """
                SELECT * FROM run_events WHERE run_id = ? AND sequence < ?
                ORDER BY sequence DESC LIMIT ?
                """, arguments: [runID.uuidString, beforeSequence, max(1, limit)])
            return try rows.reversed().map(Self.event(from:))
        }
    }

    public func events(
        runID: UUID,
        afterSequence: Int,
        limit: Int
    ) async throws -> [RunEventRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM run_events
                    WHERE run_id = ? AND sequence > ?
                    ORDER BY sequence
                    LIMIT ?
                    """,
                arguments: [runID.uuidString, max(0, afterSequence), max(1, limit)]
            ).map(Self.event(from:))
        }
    }

    public func recordUsage(_ usage: RunUsageRecord) async throws {
        try await database.writer { db in
            try db.execute(
                sql: """
                    INSERT INTO run_usage (
                        id, run_id, input_tokens, output_tokens, cost_estimate, recorded_at,
                        cache_read_tokens, cache_write_tokens, reasoning_tokens, is_estimated,
                        total_duration_ms, time_to_first_token_ms, tokens_per_second
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    usage.id.uuidString,
                    usage.runID.uuidString,
                    usage.inputTokens,
                    usage.outputTokens,
                    usage.costEstimate,
                    PersistenceCodec.encode(usage.recordedAt),
                    usage.cacheReadTokens,
                    usage.cacheWriteTokens,
                    usage.reasoningTokens,
                    usage.isEstimated,
                    usage.totalDurationMs,
                    usage.timeToFirstTokenMs,
                    usage.tokensPerSecond
                ]
            )
        }
    }

    public func usage(runID: UUID) async throws -> [RunUsageRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM run_usage WHERE run_id = ? ORDER BY recorded_at, id",
                arguments: [runID.uuidString]
            ).map(Self.usage(from:))
        }
    }

    public func recordError(_ error: RunErrorRecord) async throws {
        try await database.writer { db in
            try db.execute(
                sql: """
                    INSERT INTO run_errors (id, run_id, kind, message, http_status, recoverable, recorded_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    error.id.uuidString,
                    error.runID.uuidString,
                    error.kind,
                    error.message,
                    error.httpStatus,
                    error.recoverable,
                    PersistenceCodec.encode(error.recordedAt)
                ]
            )
        }
    }

    public func errors(runID: UUID) async throws -> [RunErrorRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM run_errors WHERE run_id = ? ORDER BY recorded_at, id",
                arguments: [runID.uuidString]
            ).map(Self.error(from:))
        }
    }

    public func saveCheckpoint(
        runID: UUID,
        conversationID: UUID,
        formatVersion: Int,
        state: String,
        bodyJSON: String
    ) async throws {
        let now = PersistenceCodec.encode(Date())
        try await database.writer { db in
            try db.execute(
                sql: """
                    INSERT INTO checkpoints (run_id, conversation_id, format_version, state, body_json, created_at, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(run_id) DO UPDATE SET
                        format_version = excluded.format_version,
                        state = excluded.state,
                        body_json = excluded.body_json,
                        updated_at = excluded.updated_at
                    """,
                arguments: [runID.uuidString, conversationID.uuidString, formatVersion, state, bodyJSON, now, now]
            )
        }
    }

    public func checkpointBody(runID: UUID) async throws -> String? {
        try await database.reader { db in
            try String.fetchOne(
                db,
                sql: "SELECT body_json FROM checkpoints WHERE run_id = ?",
                arguments: [runID.uuidString]
            )
        }
    }

    public func deleteCheckpoint(runID: UUID) async throws {
        try await database.writer { db in
            try db.execute(sql: "DELETE FROM checkpoints WHERE run_id = ?", arguments: [runID.uuidString])
        }
    }

    // MARK: - Row mapping

    private static func run(from row: Row) throws -> RunRecord {
        guard
            let id = UUID(uuidString: row["id"]),
            let conversationID = UUID(uuidString: row["conversation_id"])
        else {
            throw FloeError.storageCorrupted("Invalid run identifiers")
        }
        let endedAt: Date? = try (row["ended_at"] as String?).map(PersistenceCodec.decodeDate)
        return RunRecord(
            id: id,
            conversationID: conversationID,
            state: row["state"],
            goal: row["goal"],
            startedAt: try PersistenceCodec.decodeDate(row["started_at"]),
            endedAt: endedAt,
            goalID: (row["goal_id"] as String?).flatMap(UUID.init(uuidString:)),
            providerID: (row["provider_id"] as String?).flatMap(UUID.init(uuidString:)),
            modelID: (row["model_id"] as String?).flatMap(UUID.init(uuidString:)),
            providerName: row["provider_name_snapshot"],
            modelName: row["model_name_snapshot"],
            conversationMode: row["conversation_mode"],
            executionBinding: try (row["execution_binding_json"] as String?).map(TaskExecutionBinding.decoded)
        )
    }

    private static func event(from row: Row) throws -> RunEventRecord {
        guard
            let id = UUID(uuidString: row["id"]),
            let runID = UUID(uuidString: row["run_id"]),
            let kind = RunEventRecord.Kind(rawValue: row["kind"])
        else {
            throw FloeError.storageCorrupted("Invalid run event")
        }
        return RunEventRecord(
            id: id,
            runID: runID,
            sequence: row["sequence"],
            kind: kind,
            payloadJSON: row["payload_json"],
            createdAt: try PersistenceCodec.decodeDate(row["created_at"])
        )
    }

    private static func usage(from row: Row) throws -> RunUsageRecord {
        guard
            let id = UUID(uuidString: row["id"]),
            let runID = UUID(uuidString: row["run_id"])
        else {
            throw FloeError.storageCorrupted("Invalid usage record")
        }
        return RunUsageRecord(
            id: id,
            runID: runID,
            inputTokens: row["input_tokens"],
            outputTokens: row["output_tokens"],
            cacheReadTokens: row["cache_read_tokens"],
            cacheWriteTokens: row["cache_write_tokens"],
            reasoningTokens: row["reasoning_tokens"],
            totalDurationMs: row["total_duration_ms"],
            timeToFirstTokenMs: row["time_to_first_token_ms"],
            tokensPerSecond: row["tokens_per_second"],
            isEstimated: row["is_estimated"],
            costEstimate: row["cost_estimate"],
            recordedAt: try PersistenceCodec.decodeDate(row["recorded_at"])
        )
    }

    private static func error(from row: Row) throws -> RunErrorRecord {
        guard
            let id = UUID(uuidString: row["id"]),
            let runID = UUID(uuidString: row["run_id"])
        else {
            throw FloeError.storageCorrupted("Invalid error record")
        }
        return RunErrorRecord(
            id: id,
            runID: runID,
            kind: row["kind"],
            message: row["message"],
            httpStatus: row["http_status"],
            recoverable: row["recoverable"],
            recordedAt: try PersistenceCodec.decodeDate(row["recorded_at"])
        )
    }

    public func usageStatistics() async throws -> UsageStatistics {
        try await database.reader { db in
            let totalRow = try Row.fetchOne(db, sql: """
                SELECT
                    COALESCE(SUM(input_tokens), 0) AS total_input,
                    COALESCE(SUM(output_tokens), 0) AS total_output,
                    SUM(cache_read_tokens) AS cache_read,
                    SUM(cache_write_tokens) AS cache_write,
                    SUM(reasoning_tokens) AS reasoning,
                    AVG(tokens_per_second) AS avg_tps,
                    AVG(time_to_first_token_ms) AS avg_ttft,
                    AVG(total_duration_ms) AS avg_duration,
                    COUNT(DISTINCT run_id) AS total_runs
                FROM run_usage
                """)
            let totalInput: Int = totalRow?["total_input"] ?? 0
            let totalOutput: Int = totalRow?["total_output"] ?? 0
            let totalRuns: Int = totalRow?["total_runs"] ?? 0
            let cacheRead: Int? = totalRow?["cache_read"]
            let cacheWrite: Int? = totalRow?["cache_write"]
            let reasoning: Int? = totalRow?["reasoning"]
            let averageTPS: Double? = totalRow?["avg_tps"]
            let averageTTFT: Double? = totalRow?["avg_ttft"]
            let averageDuration: Double? = totalRow?["avg_duration"]

            let dailyRows = try Row.fetchAll(db, sql: """
                SELECT
                    date(recorded_at) AS day,
                    COALESCE(SUM(input_tokens), 0) AS input,
                    COALESCE(SUM(output_tokens), 0) AS output,
                    SUM(cache_read_tokens) AS cache_read,
                    SUM(cache_write_tokens) AS cache_write,
                    COUNT(DISTINCT run_id) AS runs
                FROM run_usage
                GROUP BY date(recorded_at)
                ORDER BY day DESC
                LIMIT 30
                """)
            let byDay = dailyRows.map { row in
                DailyUsage(
                    date: row["day"],
                    inputTokens: row["input"],
                    outputTokens: row["output"],
                    cacheReadTokens: row["cache_read"],
                    cacheWriteTokens: row["cache_write"],
                    runs: row["runs"]
                )
            }

            let conversationRows = try Row.fetchAll(db, sql: """
                SELECT
                    r.conversation_id AS group_id,
                    COALESCE(NULLIF(c.title, ''), '') AS label,
                    COALESCE(SUM(u.input_tokens), 0) AS input,
                    COALESCE(SUM(u.output_tokens), 0) AS output,
                    SUM(u.cache_read_tokens) AS cache_read,
                    SUM(u.cache_write_tokens) AS cache_write,
                    SUM(u.reasoning_tokens) AS reasoning,
                    AVG(u.tokens_per_second) AS avg_tps,
                    AVG(u.time_to_first_token_ms) AS avg_ttft,
                    AVG(u.total_duration_ms) AS avg_duration,
                    COUNT(DISTINCT r.id) AS runs
                FROM run_usage u
                JOIN runs r ON r.id = u.run_id
                JOIN conversations c ON c.id = r.conversation_id
                GROUP BY r.conversation_id, c.title
                ORDER BY (
                    SUM(u.input_tokens) + SUM(u.output_tokens)
                    + COALESCE(SUM(u.cache_read_tokens), 0)
                    + COALESCE(SUM(u.cache_write_tokens), 0)
                ) DESC, label
                """)
            let modelRows = try Row.fetchAll(db, sql: """
                SELECT
                    COALESCE(r.model_id, 'legacy-model') AS group_id,
                    COALESCE(MAX(NULLIF(r.model_name_snapshot, '')), '') AS label,
                    COALESCE(SUM(u.input_tokens), 0) AS input,
                    COALESCE(SUM(u.output_tokens), 0) AS output,
                    SUM(u.cache_read_tokens) AS cache_read,
                    SUM(u.cache_write_tokens) AS cache_write,
                    SUM(u.reasoning_tokens) AS reasoning,
                    AVG(u.tokens_per_second) AS avg_tps,
                    AVG(u.time_to_first_token_ms) AS avg_ttft,
                    AVG(u.total_duration_ms) AS avg_duration,
                    COUNT(DISTINCT r.id) AS runs
                FROM run_usage u
                JOIN runs r ON r.id = u.run_id
                GROUP BY COALESCE(r.model_id, 'legacy-model')
                ORDER BY (
                    SUM(u.input_tokens) + SUM(u.output_tokens)
                    + COALESCE(SUM(u.cache_read_tokens), 0)
                    + COALESCE(SUM(u.cache_write_tokens), 0)
                ) DESC, label
                """)
            let providerRows = try Row.fetchAll(db, sql: """
                SELECT
                    COALESCE(r.provider_id, 'legacy-provider') AS group_id,
                    COALESCE(MAX(NULLIF(r.provider_name_snapshot, '')), '') AS label,
                    COALESCE(SUM(u.input_tokens), 0) AS input,
                    COALESCE(SUM(u.output_tokens), 0) AS output,
                    SUM(u.cache_read_tokens) AS cache_read,
                    SUM(u.cache_write_tokens) AS cache_write,
                    SUM(u.reasoning_tokens) AS reasoning,
                    AVG(u.tokens_per_second) AS avg_tps,
                    AVG(u.time_to_first_token_ms) AS avg_ttft,
                    AVG(u.total_duration_ms) AS avg_duration,
                    COUNT(DISTINCT r.id) AS runs
                FROM run_usage u
                JOIN runs r ON r.id = u.run_id
                GROUP BY COALESCE(r.provider_id, 'legacy-provider')
                ORDER BY (
                    SUM(u.input_tokens) + SUM(u.output_tokens)
                    + COALESCE(SUM(u.cache_read_tokens), 0)
                    + COALESCE(SUM(u.cache_write_tokens), 0)
                ) DESC, label
                """)

            return UsageStatistics(
                totalInputTokens: totalInput,
                totalOutputTokens: totalOutput,
                totalTokens: totalInput + totalOutput + (cacheRead ?? 0) + (cacheWrite ?? 0),
                totalRuns: totalRuns,
                cacheReadTokens: cacheRead,
                cacheWriteTokens: cacheWrite,
                reasoningTokens: reasoning,
                averageTokensPerSecond: averageTPS,
                averageTimeToFirstTokenMs: averageTTFT,
                averageDurationMs: averageDuration,
                byDay: byDay,
                byConversation: conversationRows.map(Self.usageBreakdown(from:)),
                byModel: modelRows.map(Self.usageBreakdown(from:)),
                byProvider: providerRows.map(Self.usageBreakdown(from:))
            )
        }
    }

    private static func usageBreakdown(from row: Row) -> UsageBreakdown {
        let rawLabel: String = row["label"]
        let label = rawLabel.isEmpty
            ? FloeL10n.l("persistence.run_store.legacy_usage_label")
            : rawLabel
        return UsageBreakdown(
            id: row["group_id"],
            label: label,
            inputTokens: row["input"],
            outputTokens: row["output"],
            runs: row["runs"],
            cacheReadTokens: row["cache_read"],
            cacheWriteTokens: row["cache_write"],
            reasoningTokens: row["reasoning"],
            averageTokensPerSecond: row["avg_tps"],
            averageTimeToFirstTokenMs: row["avg_ttft"],
            averageDurationMs: row["avg_duration"]
        )
    }
}
