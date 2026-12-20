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
    /// The App composer's explicit `agent|chat|plan|goal` selection recorded at
    /// launch. NULL is honest absence (legacy rows, internal launches, or a
    /// caller that never sent one) and is never presented as a user choice.
    /// Provenance/UI/recovery only: the permission contract remains the
    /// persisted task policy plus `conversationMode`.
    public var explicitExecutionMode: String?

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
        explicitExecutionMode: String? = nil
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
        self.explicitExecutionMode = explicitExecutionMode
    }
}

/// Durable run + event-thread access. Events are append-only and ordered by
/// a per-run monotonic sequence; checkpoints upsert by run.
public protocol RunStore: Sendable {
    func saveRun(_ run: RunRecord) async throws
    func run(id: UUID) async throws -> RunRecord?
    func runs(conversationID: UUID) async throws -> [RunRecord]
    func recentRuns(conversationID: UUID, limit: Int) async throws -> [RunRecord]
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

    /// First decodable status for this run, without loading its chat or tool history.
    func firstStatus<Value: Sendable>(
        runID: UUID, decode: @Sendable (RunEventRecord) -> Value?
    ) async throws -> Value?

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
    func firstStatus<Value: Sendable>(
        runID: UUID, decode: @Sendable (RunEventRecord) -> Value?
    ) async throws -> Value? {
        guard let end = try await recentEvents(runID: runID, limit: 1).last?.sequence else { return nil }
        var after = 0
        while after < end {
            try Task.checkCancellation()
            let page = try await events(runID: runID, afterSequence: after, limit: 64)
            guard let next = page.last?.sequence, next > after else { break }
            for event in page where event.sequence <= end && event.kind == .status {
                if let value = decode(event) { return value }
            }
            after = next
        }
        return nil
    }

    func earlierEvents(runID: UUID, beforeSequence: Int, limit: Int) async throws -> [RunEventRecord] {
        Array(try await events(runID: runID).filter { $0.sequence < beforeSequence }.suffix(max(1, limit)))
    }
    func recentRuns(conversationID: UUID, limit: Int) async throws -> [RunRecord] {
        Array(try await runs(conversationID: conversationID).prefix(max(1, limit)))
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
    /// Internal (not private): the additive typed stop-settlement capability
    /// in `RunStopSettlement.swift` is an extension of THIS exact store, so
    /// it must reach the same `DatabaseManager` instance. Nothing public is
    /// widened and no second store is created.
    let database: DatabaseManager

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
                        conversation_mode, explicit_execution_mode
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
                        explicit_execution_mode = COALESCE(
                            runs.explicit_execution_mode, excluded.explicit_execution_mode
                        )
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
                    run.explicitExecutionMode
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

    public func nonTerminalRuns() async throws -> [RunRecord] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM runs
                    WHERE state NOT IN ('completed', 'failed', 'checkpointed', 'interrupted')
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

    public func firstStatus<Value: Sendable>(
        runID: UUID, decode: @Sendable (RunEventRecord) -> Value?
    ) async throws -> Value? {
        try Task.checkCancellation()
        return try await database.reader { db in
            let cursor = try Row.fetchCursor(db, sql: """
                SELECT * FROM run_events WHERE run_id = ? AND kind = 'status'
                ORDER BY sequence
                """, arguments: [runID.uuidString])
            while let row = try cursor.next() {
                try Task.checkCancellation()
                if let value = decode(try Self.event(from: row)) { return value }
            }
            return nil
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
            explicitExecutionMode: row["explicit_execution_mode"]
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

// MARK: - Android G02 explicit user resume activation (2026-10-21)
//
// ADDITIVE ONLY (job-7aee250f9d0f4a12): every original declaration and byte
// above is unchanged; this narrow seam is the ONE durable admission for an
// explicit user resume (`run.retry`) of the SAME run row.
//
// Why it lives here: the resume must (a) COMMIT the original resume state
// transition and (b) advance the ORIGINAL activation identity with a NATIVE
// `userResume` status marker whose own durable event UUID is part of the fold
// it proves. One writer transaction therefore:
//   1. refuses the COMPLETED (final) and every other non-resumable state with
//      the ORIGINAL retry vocabulary — a refusal writes no row, event or
//      proof;
//   2. performs the ORIGINAL `updateRunState(…, "preparing", nil)` semantics
//      CONDITIONALLY: `UPDATE runs SET state='preparing', ended_at=NULL
//      WHERE id/conversation/state match`, and proves `changesCount == 1`.
//      That is the committed state CAS — a snapshot can never contradict the
//      marker, and a concurrent second admission for the same expected state
//      sees `preparing` and refuses. startedAt, goal/goalID, provider/model
//      snapshots, mode and every other column are untouched;
//   3. INSERTs the `userResume` marker (its event id enters the fold);
//   4. computes the resulting proof with the ORIGINAL identity helper;
//   5. UPDATEs that exact marker with the proof.
// Any throw rolls the WHOLE transaction back (no half transition, no orphan
// marker). No table, schema, column, public command, tuple or authority is
// added; `RunActivationIdentity` still decides every proof, and only trusted
// native admission calls this.
//
// The capability protocol keeps the frozen `RunStore` protocol (and therefore
// the protected iOS source) byte-identical: the domain proves the seam with a
// typed cast, and the ORIGINAL `EphemeralRunStore` never conforms, so a
// temporary launch structurally cannot mint a durable resume marker.

/// Narrow capability: explicit native user-resume activation marker writer.
public protocol ResumeActivationRunStore: Sendable {
    /// Commits the ORIGINAL `preparing` resume transition and ONE `userResume`
    /// activation marker for an existing run, re-proving its conversation
    /// identity and expected durable state in the same writer transaction.
    /// Returns the committed activation proof, or nil when the row is not
    /// resumable/matching (nothing is written in that case).
    @discardableResult
    func beginUserResume(runID: UUID, conversationID: UUID,
                         expectedState: String) async throws -> String?

    /// Incarnation-bound variant used by explicit `run.retry`: in the SAME
    /// writer transaction it additionally re-proves that the caller's captured
    /// activation marker is still the run's CURRENT incarnation and that no
    /// newer typed userStop settlement exists. An old retry can therefore
    /// never reopen a run that a newer Stop already settled, and a retry can
    /// never resume from a superseded incarnation. An absent identity fails
    /// closed; it must not silently select the legacy unbound path.
    @discardableResult
    func beginUserResume(runID: UUID, conversationID: UUID,
                         expectedState: String,
                         expectedIncarnation: String?,
                         observedSettlementSequence: Int?) async throws
        -> RunIncarnation?

    /// Automatic dependency continuation must also bind the exact latest
    /// status row observed at its park boundary, in the same writer.
    @discardableResult
    func beginDependencyResume(runID: UUID, conversationID: UUID,
                               expectedIncarnation: String?,
                               observedSettlementSequence: Int?,
                               expectedParkSequence: Int) async throws
        -> RunIncarnation?

    /// Explicit Continue: compare the observed status and stop watermarks in
    /// the writer. A legacy run without an activation can be bootstrapped
    /// only after its complete history is checked in that same transaction.
    func beginVerifiedUserResume(runID: UUID, conversationID: UUID,
                                 expectedState: String,
                                 expectedIncarnation: String?,
                                 observedSettlementSequence: Int?,
                                 expectedStatusSequence: Int) async throws
        -> RunIncarnation?
}

public extension ResumeActivationRunStore {
    func beginVerifiedUserResume(runID: UUID, conversationID: UUID,
                                 expectedState: String,
                                 expectedIncarnation: String?,
                                 observedSettlementSequence: Int?,
                                 expectedStatusSequence: Int) async throws
        -> RunIncarnation? { nil }
    func beginDependencyResume(runID: UUID, conversationID: UUID,
                               expectedIncarnation: String?,
                               observedSettlementSequence: Int?,
                               expectedParkSequence: Int) async throws
        -> RunIncarnation? { nil }
    @discardableResult
    func beginUserResume(runID: UUID, conversationID: UUID,
                         expectedState: String,
                         expectedIncarnation: String?,
                         observedSettlementSequence: Int?) async throws
        -> RunIncarnation? {
        // A non-SQLite conformer cannot prove the new incarnation; fail
        // honestly instead of minting a marker without a derived identity.
        nil
    }
}

extension SQLiteRunStore: ResumeActivationRunStore {
    @discardableResult
    public func beginUserResume(runID: UUID, conversationID: UUID,
                                expectedState: String) async throws -> String? {
        guard let committed = try await commitUserResume(
            runID: runID, conversationID: conversationID,
            expectedState: expectedState,
            expectedIncarnation: nil,
            observedSettlementSequence: nil) else { return nil }
        return committed.activationProof
    }

    @discardableResult
    public func beginUserResume(runID: UUID, conversationID: UUID,
                                expectedState: String,
                                expectedIncarnation: String?,
                                observedSettlementSequence: Int?) async throws
        -> RunIncarnation? {
        guard expectedIncarnation != nil else { return nil }
        guard let committed = try await commitUserResume(
            runID: runID, conversationID: conversationID,
            expectedState: expectedState,
            expectedIncarnation: expectedIncarnation,
            observedSettlementSequence: observedSettlementSequence)
        else { return nil }
        return committed.incarnation
    }

    public func beginDependencyResume(runID: UUID, conversationID: UUID,
                                      expectedIncarnation: String?,
                                      observedSettlementSequence: Int?,
                                      expectedParkSequence: Int) async throws
        -> RunIncarnation? {
        guard let committed = try await commitUserResume(
            runID: runID, conversationID: conversationID,
            expectedState: "checkpointed",
            expectedIncarnation: expectedIncarnation,
            observedSettlementSequence: observedSettlementSequence,
            expectedStatusSequence: expectedParkSequence,
            allowLegacyBootstrap: expectedIncarnation == nil) else { return nil }
        return committed.incarnation
    }

    public func beginVerifiedUserResume(runID: UUID, conversationID: UUID,
                                        expectedState: String,
                                        expectedIncarnation: String?,
                                        observedSettlementSequence: Int?,
                                        expectedStatusSequence: Int) async throws
        -> RunIncarnation? {
        let committed = try await commitUserResume(
            runID: runID, conversationID: conversationID,
            expectedState: expectedState,
            expectedIncarnation: expectedIncarnation,
            observedSettlementSequence: observedSettlementSequence,
            expectedStatusSequence: expectedStatusSequence,
            allowLegacyBootstrap: expectedIncarnation == nil)
        return committed?.incarnation
    }

    /// A separate admission for one specific length stop. A normal retry
    /// can never reopen a completed answer.
    public func beginLengthContinuation(runID: UUID, conversationID: UUID,
        terminalSequence: Int, expectedIncarnation: String?,
        observedSettlementSequence: Int?, expectedStatusSequence: Int
    ) async throws -> RunIncarnation? {
        try await commitUserResume(
            runID: runID, conversationID: conversationID, expectedState: "completed",
            expectedIncarnation: expectedIncarnation,
            observedSettlementSequence: observedSettlementSequence,
            expectedStatusSequence: expectedStatusSequence,
            allowLegacyBootstrap: expectedIncarnation == nil,
            lengthStop: terminalSequence)?.incarnation
    }

    /// ONE writer transaction shared by both public overloads. It commits the
    /// ORIGINAL `preparing` resume transition, appends/dates the `userResume`
    /// marker, and (when requested) re-proves the caller's source incarnation
    /// and observed Stop watermark in the SAME transaction. The derived
    /// incarnation is returned so the caller can publish the NEW identity on
    /// its ownership before any further suspension.
    private func commitUserResume(
        runID: UUID, conversationID: UUID,
        expectedState: String,
        expectedIncarnation: String?,
        observedSettlementSequence: Int?,
        expectedStatusSequence: Int? = nil,
        allowLegacyBootstrap: Bool = false,
        lengthStop: Int? = nil
    ) async throws -> (activationProof: String, incarnation: RunIncarnation)? {
        // The ORIGINAL retry-admissible vocabulary (the same states the
        // original `run.retry` guard admits): every active state plus the
        // three recoverable ones. `completed` is FINAL, `idle` and any
        // unknown state are not resumable — refused HERE as well, so even a
        // direct caller can never mint a resume marker for such a row.
        let admissible: Set<String> = [
            "preparing", "streamingModel", "waitingApproval", "executingTool",
            "compacting", "paused", "interrupted", "verifying", "cancelling",
            "failed", "checkpointed",
        ]
        guard admissible.contains(expectedState) || (expectedState == "completed" && lengthStop != nil) else { return nil }
        return try await database.writer { db in
            // Read the exact row identity + state in the writer. The state
            // pre-check is the same CAS condition; a foreign/advanced row
            // writes nothing.
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT state, started_at FROM runs WHERE id = ? AND conversation_id = ?",
                arguments: [runID.uuidString, conversationID.uuidString])
            else { return nil }
            let state: String = row["state"]
            guard state == expectedState else { return nil }
            if let lengthStop {
                guard let last = try String.fetchOne(db, sql: """
                    SELECT id FROM runs WHERE conversation_id = ? ORDER BY started_at DESC, id LIMIT 1
                    """, arguments: [conversationID.uuidString]), last == runID.uuidString,
                    let terminal = try Row.fetchOne(db, sql: """
                    SELECT sequence, payload_json FROM run_events WHERE run_id = ? AND kind = 'terminal'
                    ORDER BY sequence DESC LIMIT 1
                    """, arguments: [runID.uuidString]),
                    (terminal["sequence"] as Int) == lengthStop,
                    let payload = RunStopSettlementStoreCore.jsonObject(terminal["payload_json"]),
                    let reason = payload["stopReason"] as? String,
                    reason == "maxTokens" || reason == "length" else { return nil }
                let later = try String.fetchCursor(db, sql: """
                    SELECT payload_json FROM run_events WHERE run_id = ? AND kind = 'status' AND sequence > ?
                    """, arguments: [runID.uuidString, lengthStop])
                while let json = try later.next() {
                    guard let value = RunStopSettlementStoreCore.jsonObject(json),
                          value["state"] == nil else { return nil }
                }
            }
            if let expectedStatusSequence {
                let latest = try Int.fetchOne(db, sql: """
                    SELECT COALESCE(MAX(sequence), 0) FROM run_events
                    WHERE run_id = ? AND kind = 'status'
                    """, arguments: [runID.uuidString])
                guard latest == expectedStatusSequence else { return nil }
            }
            let startedAt: String = row["started_at"]
            if allowLegacyBootstrap {
                // Do not interpret an old checkpoint as a successful Stop.
                // A full streaming scan rules out an old/malformed activation
                // hidden past the bounded normal lookup before bootstrapping.
                guard expectedStatusSequence != nil,
                      try RunStopSettlementStoreCore.latestIncarnation(
                        db: db, runID: runID, conversationID: conversationID,
                        startedAt: startedAt) == nil else { return nil }
                let statuses = try String.fetchCursor(db, sql: """
                    SELECT payload_json FROM run_events
                    WHERE run_id = ? AND kind = 'status' ORDER BY sequence
                    """, arguments: [runID.uuidString])
                while let payload = try statuses.next() {
                    guard let object = RunStopSettlementStoreCore.jsonObject(payload),
                          (object["state"] as? String) != "preparing",
                          object["floeLegacyBootstrap"] == nil else { return nil }
                }
                let latestStop = try RunStopSettlementStoreCore.latestSettlementSequence(
                    db: db, runID: runID, conversationID: conversationID)
                guard latestStop == observedSettlementSequence else { return nil }
                let bootstrap = try JSONSerialization.data(withJSONObject: [
                    "state": state,
                    "floeLegacyBootstrap": ["version": 1],
                ], options: [.sortedKeys])
                _ = try RunStopSettlementStoreCore.appendStatus(
                    db: db, runID: runID,
                    payload: String(decoding: bootstrap, as: UTF8.self))
                guard try RunStopSettlementStoreCore.latestIncarnation(
                    db: db, runID: runID, conversationID: conversationID,
                    startedAt: startedAt) != nil else {
                    throw FloeError.storageCorrupted("Legacy bootstrap identity unavailable")
                }
            }
            if let expectedIncarnation {
                // Prove the EXACT source incarnation before any mutation.
                guard let current = try RunStopSettlementStoreCore
                    .latestIncarnation(
                        db: db, runID: runID,
                        conversationID: conversationID,
                        startedAt: startedAt),
                      current.proof == expectedIncarnation else {
                    return nil
                }
                // Only a Stop NEWER than the caller's observed watermark may
                // refuse the retry. A Stop that already settled the run
                // before the user pressed Continue is exactly what retry is
                // allowed to reopen.
                if let settlementSequence = try RunStopSettlementStoreCore
                    .latestSettlementSequence(
                        db: db, runID: runID,
                        conversationID: conversationID),
                   settlementSequence > (observedSettlementSequence ?? 0) {
                    return nil
                }
            }
            // ORIGINAL updateRunState semantics, conditionally: the row must
            // still belong to this conversation and still be in the caller's
            // expected state. changesCount == 1 is the committed transition
            // (the same writer CAS a fresh launch proves); 0 means a foreign
            // or advanced row and NOTHING else is written.
            try db.execute(
                sql: """
                    UPDATE runs SET state = ?, ended_at = NULL
                    WHERE id = ? AND conversation_id = ? AND state = ?
                    """,
                arguments: ["preparing", runID.uuidString,
                            conversationID.uuidString, expectedState])
            guard db.changesCount == 1 else {
                if allowLegacyBootstrap {
                    throw FloeError.storageCorrupted("Legacy resume state changed")
                }
                return nil
            }
            let markerID = UUID()
            let sequence = try Int.fetchOne(
                db,
                sql: "SELECT COALESCE(MAX(sequence), 0) + 1 FROM run_events WHERE run_id = ?",
                arguments: [runID.uuidString]) ?? 1
            let now = Date()
            let provisional = try JSONSerialization.data(withJSONObject: [
                "state": "preparing",
                "floeActivation": ["version": 1, "kind": "userResume"],
            ], options: [.sortedKeys])
            try db.execute(
                sql: """
                    INSERT INTO run_events (id, run_id, sequence, kind, payload_json, created_at)
                    VALUES (?, ?, ?, ?, ?, ?)
                    """,
                arguments: [
                    markerID.uuidString,
                    runID.uuidString,
                    sequence,
                    RunEventRecord.Kind.status.rawValue,
                    String(decoding: provisional, as: UTF8.self),
                    PersistenceCodec.encode(now),
                ])
            guard let proof = try RunActivationIdentity.current(
                db: db, conversationID: conversationID) else {
                throw FloeError.storageCorrupted("Resume activation owner disappeared")
            }
            let committed = try JSONSerialization.data(withJSONObject: [
                "state": "preparing",
                "floeActivation": ["version": 1, "kind": "userResume", "proof": proof],
            ], options: [.sortedKeys])
            try db.execute(
                sql: "UPDATE run_events SET payload_json = ? WHERE id = ?",
                arguments: [
                    String(decoding: committed, as: UTF8.self),
                    markerID.uuidString,
                ])
            let incarnation = RunStopSettlementStoreCore.makeIncarnation(
                runID: runID, conversationID: conversationID,
                eventID: markerID, sequence: sequence,
                source: .activation, activationKind: "userResume",
                activationProof: proof, startedAt: startedAt)
            return (proof, incarnation)
        }
    }
}
