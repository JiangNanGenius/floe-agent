// FloePersistence — durable running-input queue and steer promotion store.

import Foundation
import GRDB
import FloeCore
import FloeModels

public protocol RunningInputStore: Sendable {
    func enqueue(_ input: PendingUserInput) async throws -> PendingUserInput
    /// Additive provenance overload: stores that can persist the composer's
    /// EXPLICIT `agent|chat|plan|goal` selection do so; a RAM-only store keeps
    /// the row's existing semantics. nil means the caller never provided a
    /// selection and records honest absence — never a guessed Agent.
    func enqueue(_ input: PendingUserInput,
                 explicitExecutionMode: String?) async throws -> PendingUserInput
    /// The recorded explicit composer selection for one durable row. nil for
    /// legacy rows, unlabeled envelopes and RAM-only stores (never a guess).
    func explicitExecutionMode(id: UUID) async throws -> String?
    /// Idempotent by-id write used by temporary-chat promotion: inserts the
    /// row with its exact identity/position/status, or updates every mutable
    /// column when it already exists. Never mints a new id or position.
    func upsert(_ input: PendingUserInput) async throws
    func pending(conversationID: UUID) async throws -> [PendingUserInput]
    func input(id: UUID) async throws -> PendingUserInput?
    func updateContent(id: UUID, content: String) async throws
    /// Revision-checked edit: refuses to overwrite a row whose `updatedAt`
    /// no longer matches the snapshot the editor opened (concurrent edit,
    /// consumption or removal must never silently discard the user's draft).
    func updateContent(id: UUID, content: String, expectedUpdatedAt: Date) async throws
    /// Wire-revision variant (`RunWireRevision.inputVersion(updatedAt:)`):
    /// compares the exact persisted ISO-8601 `updated_at` token inside the
    /// SAME atomic write so no Date round-trip can alias two distinct stamps.
    func updateContent(id: UUID, content: String, expectedVersion: String) async throws
    func cancel(id: UUID) async throws
    func reorder(conversationID: UUID, orderedIDs: [UUID]) async throws
    func claimNextQueued(conversationID: UUID) async throws -> PendingUserInput?
    func beginSteerPromotion(id: UUID, expectedRunID: UUID) async throws -> PendingUserInput?
    func markSteerAccepted(id: UUID, runID: UUID) async throws
    func markConsumed(id: UUID, runID: UUID) async throws
    func restoreQueued(id: UUID) async throws
    func recoverTransientInputs() async throws
}

public extension RunningInputStore {
    /// Default: stores without explicit-mode storage keep the original row
    /// write byte-identical. The durable SQLite store overrides this.
    func enqueue(_ input: PendingUserInput,
                 explicitExecutionMode: String?) async throws -> PendingUserInput {
        try await enqueue(input)
    }

    /// Default: no provenance is stored (RAM-only lanes / legacy fixtures).
    func explicitExecutionMode(id: UUID) async throws -> String? { nil }

    /// Fallback for RAM-backed or decorating stores; SQLite overrides this
    /// with a single atomic writer transaction.
    func updateContent(id: UUID, content: String, expectedUpdatedAt: Date) async throws {
        guard let current = try await input(id: id) else {
            throw FloeError.notFound("Pending input \(id.uuidString)")
        }
        guard current.updatedAt == expectedUpdatedAt else {
            throw FloeError.validationFailed("Queued input changed while it was being edited")
        }
        try await updateContent(id: id, content: content)
    }

    /// Fallback for RAM-backed or decorating stores; SQLite overrides this
    /// with a single atomic writer transaction on the exact `updated_at` text.
    func updateContent(id: UUID, content: String, expectedVersion: String) async throws {
        guard let current = try await input(id: id) else {
            throw FloeError.notFound("Pending input \(id.uuidString)")
        }
        guard PersistenceCodec.encode(current.updatedAt) == expectedVersion else {
            throw FloeError.validationFailed("Queued input changed while it was being edited")
        }
        try await updateContent(id: id, content: content)
    }
}

public actor SQLiteRunningInputStore: RunningInputStore {
    public static let maximumPendingPerConversation = 100
    private let database: DatabaseManager

    public init(database: DatabaseManager) { self.database = database }

    public func enqueue(_ input: PendingUserInput) async throws -> PendingUserInput {
        try await enqueue(input, explicitExecutionMode: nil)
    }

    public func enqueue(_ input: PendingUserInput,
                        explicitExecutionMode: String?) async throws -> PendingUserInput {
        let trimmed = input.content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FloeError.validationFailed("Input must not be empty") }
        if let explicitExecutionMode {
            // The durable row's provenance is a closed vocabulary. The launch
            // mode itself is still `execution_mode`; a mismatch is refused by
            // the launch lane, not silently repaired here.
            guard ["agent", "chat", "plan", "goal"].contains(explicitExecutionMode) else {
                throw FloeError.validationFailed("Unknown explicit execution mode")
            }
        }
        return try await database.writer { db in
            let count = try Int.fetchOne(db, sql: """
                SELECT COUNT(*) FROM pending_user_inputs
                WHERE conversation_id = ? AND status IN ('queued', 'promoting', 'steerPending')
                """, arguments: [input.conversationID.uuidString]) ?? 0
            guard count < Self.maximumPendingPerConversation else {
                throw FloeError.validationFailed("The running-input queue is full")
            }
            let position = (try Int64.fetchOne(db, sql: """
                SELECT COALESCE(MAX(position), 0) + 1 FROM pending_user_inputs
                WHERE conversation_id = ? AND status IN ('queued', 'promoting', 'steerPending')
                """, arguments: [input.conversationID.uuidString])) ?? 1
            var value = input
            value.content = trimmed
            value.position = position
            value.updatedAt = Date()
            try Self.insert(value, db: db, explicitExecutionMode: explicitExecutionMode)
            return value
        }
    }

    public func explicitExecutionMode(id: UUID) async throws -> String? {
        try await database.reader { db in
            try String.fetchOne(
                db,
                sql: "SELECT explicit_execution_mode FROM pending_user_inputs WHERE id = ?",
                arguments: [id.uuidString])
        }
    }

    public func upsert(_ input: PendingUserInput) async throws {
        try await database.writer { db in
            try Self.insert(input, db: db, orReplace: true)
        }
    }

    public func pending(conversationID: UUID) async throws -> [PendingUserInput] {
        try await database.reader { db in
            try Row.fetchAll(db, sql: """
                SELECT * FROM pending_user_inputs
                WHERE conversation_id = ? AND status IN ('queued', 'promoting', 'steerPending')
                ORDER BY position, created_at, id
                """, arguments: [conversationID.uuidString]).map(Self.decode)
        }
    }

    public func input(id: UUID) async throws -> PendingUserInput? {
        try await database.reader { db in
            try Row.fetchOne(db, sql: "SELECT * FROM pending_user_inputs WHERE id = ?", arguments: [id.uuidString])
                .map(Self.decode)
        }
    }

    public func updateContent(id: UUID, content: String) async throws {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FloeError.validationFailed("Input must not be empty") }
        try await database.writer { db in
            try db.execute(sql: """
                UPDATE pending_user_inputs SET content = ?, updated_at = ?
                WHERE id = ? AND status = 'queued'
                """, arguments: [trimmed, PersistenceCodec.encode(Date()), id.uuidString])
            guard db.changesCount == 1 else {
                throw FloeError.validationFailed("Only queued input can be edited")
            }
        }
    }

    public func updateContent(id: UUID, content: String, expectedUpdatedAt: Date) async throws {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FloeError.validationFailed("Input must not be empty") }
        try await database.writer { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT status, updated_at FROM pending_user_inputs WHERE id = ?",
                arguments: [id.uuidString]
            ) else {
                throw FloeError.notFound("Pending input \(id.uuidString)")
            }
            let status: String = row["status"]
            let storedUpdatedAt: String = row["updated_at"]
            guard status == "queued" else {
                throw FloeError.validationFailed("Only queued input can be edited")
            }
            guard try PersistenceCodec.decodeDate(storedUpdatedAt) == expectedUpdatedAt else {
                throw FloeError.validationFailed("Queued input changed while it was being edited")
            }
            // ISO-8601 fractional encoding is millisecond-precision; keep the
            // revision strictly monotonic even for two edits in the same tick.
            let nextDate = max(Date(), expectedUpdatedAt.addingTimeInterval(0.002))
            try db.execute(sql: """
                UPDATE pending_user_inputs SET content = ?, updated_at = ?
                WHERE id = ? AND status = 'queued' AND updated_at = ?
                """, arguments: [trimmed, PersistenceCodec.encode(nextDate), id.uuidString, storedUpdatedAt])
            guard db.changesCount == 1 else {
                throw FloeError.validationFailed("Queued input changed while it was being edited")
            }
        }
    }

    public func updateContent(id: UUID, content: String, expectedVersion: String) async throws {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw FloeError.validationFailed("Input must not be empty") }
        guard let expectedDate = try? PersistenceCodec.decodeDate(expectedVersion) else {
            throw FloeError.validationFailed("Invalid queued input version")
        }
        try await database.writer { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT status, updated_at FROM pending_user_inputs WHERE id = ?",
                arguments: [id.uuidString]
            ) else {
                throw FloeError.notFound("Pending input \(id.uuidString)")
            }
            let status: String = row["status"]
            let storedUpdatedAt: String = row["updated_at"]
            guard status == "queued" else {
                throw FloeError.validationFailed("Only queued input can be edited")
            }
            guard storedUpdatedAt == expectedVersion,
                  try PersistenceCodec.decodeDate(storedUpdatedAt) == expectedDate else {
                throw FloeError.validationFailed("Queued input changed while it was being edited")
            }
            let nextDate = max(Date(), expectedDate.addingTimeInterval(0.002))
            try db.execute(sql: """
                UPDATE pending_user_inputs SET content = ?, updated_at = ?
                WHERE id = ? AND status = 'queued' AND updated_at = ?
                """, arguments: [trimmed, PersistenceCodec.encode(nextDate), id.uuidString, expectedVersion])
            guard db.changesCount == 1 else {
                throw FloeError.validationFailed("Queued input changed while it was being edited")
            }
        }
    }

    public func cancel(id: UUID) async throws {
        try await database.writer { db in
            try db.execute(sql: """
                UPDATE pending_user_inputs SET status = 'cancelled', updated_at = ?
                WHERE id = ? AND status = 'queued'
                """, arguments: [PersistenceCodec.encode(Date()), id.uuidString])
            guard db.changesCount == 1 else {
                throw FloeError.validationFailed("Only queued input can be removed")
            }
        }
    }

    public func reorder(conversationID: UUID, orderedIDs: [UUID]) async throws {
        try await database.writer { db in
            let current = try String.fetchAll(db, sql: """
                SELECT id FROM pending_user_inputs
                WHERE conversation_id = ? AND status = 'queued'
                ORDER BY position, created_at, id
                """, arguments: [conversationID.uuidString])
            guard Set(current) == Set(orderedIDs.map(\.uuidString)), current.count == orderedIDs.count else {
                throw FloeError.validationFailed("Queue changed while it was being reordered")
            }
            let now = PersistenceCodec.encode(Date())
            for (index, id) in orderedIDs.enumerated() {
                try db.execute(sql: """
                    UPDATE pending_user_inputs SET position = ?, updated_at = ?
                    WHERE id = ? AND conversation_id = ? AND status = 'queued'
                    """, arguments: [index + 1, now, id.uuidString, conversationID.uuidString])
            }
        }
    }

    public func claimNextQueued(conversationID: UUID) async throws -> PendingUserInput? {
        try await database.writer { db in
            guard let row = try Row.fetchOne(db, sql: """
                SELECT * FROM pending_user_inputs
                WHERE conversation_id = ? AND status = 'queued' AND execution_mode != 'browserHandoff'
                ORDER BY position, created_at, id LIMIT 1
                """, arguments: [conversationID.uuidString]) else { return nil }
            let value = try Self.decode(row)
            try db.execute(sql: """
                UPDATE pending_user_inputs SET status = 'promoting', updated_at = ?
                WHERE id = ? AND status = 'queued'
                """, arguments: [PersistenceCodec.encode(Date()), value.id.uuidString])
            guard db.changesCount == 1 else { return nil }
            var claimed = value
            claimed.status = .promoting
            return claimed
        }
    }

    public func beginSteerPromotion(id: UUID, expectedRunID: UUID) async throws -> PendingUserInput? {
        try await database.writer { db in
            try db.execute(sql: """
                UPDATE pending_user_inputs
                SET status = 'promoting', mode = 'steer', target_run_id = ?, updated_at = ?
                WHERE id = ? AND status = 'queued'
                """, arguments: [expectedRunID.uuidString, PersistenceCodec.encode(Date()), id.uuidString])
            guard db.changesCount == 1,
                  let row = try Row.fetchOne(db, sql: "SELECT * FROM pending_user_inputs WHERE id = ?", arguments: [id.uuidString])
            else { return nil }
            return try Self.decode(row)
        }
    }

    public func markSteerAccepted(id: UUID, runID: UUID) async throws {
        try await database.writer { db in
            try db.execute(sql: """
                UPDATE pending_user_inputs
                SET status = 'steerPending', target_run_id = ?, updated_at = ?
                WHERE id = ? AND status = 'promoting'
                """, arguments: [runID.uuidString, PersistenceCodec.encode(Date()), id.uuidString])
        }
    }

    public func markConsumed(id: UUID, runID: UUID) async throws {
        try await database.writer { db in
            let now = PersistenceCodec.encode(Date())
            try db.execute(sql: """
                UPDATE pending_user_inputs
                SET status = 'consumed', consumed_run_id = ?, consumed_at = ?, updated_at = ?
                WHERE id = ? AND status IN ('promoting', 'steerPending')
                """, arguments: [runID.uuidString, now, now, id.uuidString])
        }
    }

    public func restoreQueued(id: UUID) async throws {
        try await database.writer { db in
            try db.execute(sql: """
                UPDATE pending_user_inputs
                SET status = 'queued', mode = 'queue', target_run_id = NULL, updated_at = ?
                WHERE id = ? AND status IN ('promoting', 'steerPending')
                """, arguments: [PersistenceCodec.encode(Date()), id.uuidString])
        }
    }

    public func recoverTransientInputs() async throws {
        try await database.writer { db in
            try db.execute(sql: """
                UPDATE pending_user_inputs
                SET status = 'queued',
                    mode = CASE WHEN execution_mode = 'browserHandoff' THEN 'steer' ELSE 'queue' END,
                    target_run_id = CASE WHEN execution_mode = 'browserHandoff' THEN target_run_id ELSE NULL END,
                    updated_at = ?
                WHERE status IN ('promoting', 'steerPending') AND consumed_run_id IS NULL
                """, arguments: [PersistenceCodec.encode(Date())])
        }
    }

    private static func insert(_ value: PendingUserInput, db: Database,
                               orReplace: Bool = false,
                               explicitExecutionMode: String? = nil) throws {
        let attachments = try String(decoding: JSONEncoder().encode(value.attachments), as: UTF8.self)
        let columns = """
            id, conversation_id, target_run_id, content, mode, status, position,
            attachments_json, selected_model_id, workspace_id, execution_mode,
            explicit_execution_mode, consumed_run_id, created_at, updated_at, consumed_at
            """
        let sql: String = if orReplace {
            """
            INSERT INTO pending_user_inputs (\(columns))
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
                conversation_id = excluded.conversation_id,
                target_run_id = excluded.target_run_id,
                content = excluded.content,
                mode = excluded.mode,
                status = excluded.status,
                position = excluded.position,
                attachments_json = excluded.attachments_json,
                selected_model_id = excluded.selected_model_id,
                workspace_id = excluded.workspace_id,
                execution_mode = excluded.execution_mode,
                explicit_execution_mode = COALESCE(
                    pending_user_inputs.explicit_execution_mode,
                    excluded.explicit_execution_mode
                ),
                consumed_run_id = excluded.consumed_run_id,
                created_at = excluded.created_at,
                updated_at = excluded.updated_at,
                consumed_at = excluded.consumed_at
            """
        } else {
            """
            INSERT INTO pending_user_inputs (\(columns))
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """
        }
        try db.execute(sql: sql, arguments: [
                value.id.uuidString, value.conversationID.uuidString, value.targetRunID?.uuidString,
                value.content, value.mode.rawValue, value.status.rawValue, value.position,
                attachments, value.selectedModelID?.uuidString, value.workspaceID?.uuidString,
                value.executionMode, explicitExecutionMode, value.consumedRunID?.uuidString,
                PersistenceCodec.encode(value.createdAt), PersistenceCodec.encode(value.updatedAt),
                value.consumedAt.map(PersistenceCodec.encode)
            ])
    }

    private static func decode(_ row: Row) throws -> PendingUserInput {
        guard let id = UUID(uuidString: row["id"]),
              let conversationID = UUID(uuidString: row["conversation_id"]),
              let mode = RunningInputMode(rawValue: row["mode"]),
              let status = PendingUserInputStatus(rawValue: row["status"])
        else { throw FloeError.storageCorrupted("Invalid pending user input") }
        let rawAttachments: String = row["attachments_json"]
        let attachments = try JSONDecoder().decode([AttachmentRef].self, from: Data(rawAttachments.utf8))
        return PendingUserInput(
            id: id,
            conversationID: conversationID,
            targetRunID: (row["target_run_id"] as String?).flatMap(UUID.init(uuidString:)),
            content: row["content"], mode: mode, status: status, position: row["position"],
            attachments: attachments,
            selectedModelID: (row["selected_model_id"] as String?).flatMap(UUID.init(uuidString:)),
            workspaceID: (row["workspace_id"] as String?).flatMap(UUID.init(uuidString:)),
            executionMode: row["execution_mode"],
            consumedRunID: (row["consumed_run_id"] as String?).flatMap(UUID.init(uuidString:)),
            createdAt: try PersistenceCodec.decodeDate(row["created_at"]),
            updatedAt: try PersistenceCodec.decodeDate(row["updated_at"]),
            consumedAt: (row["consumed_at"] as String?).flatMap { try? PersistenceCodec.decodeDate($0) }
        )
    }
}
