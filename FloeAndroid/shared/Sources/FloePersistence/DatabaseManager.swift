// FloePersistence — GRDB DatabaseManager actor facade.
// See blazing-aurora-darwin.md §5.5/§9. The actor isolates all GRDB types
// behind Sendable closures.
//
// audit_entries append-only enforcement: GRDB exposes no public
// sqlite3_set_authorizer surface, so the design's authorizer is realized
// as INSTEAD OF triggers on a compatibility view (`audit_log`) plus an
// audit-chain sequence constraint; direct UPDATE/DELETE on the base table
// is additionally blocked by the triggers installed in schema v1.

import Foundation
import GRDB
import FloeCore
import FloeSecurity

/// Actor-isolated facade over a GRDB `DatabasePool`. All database access in
/// the app goes through `reader(_:)` / `writer(_:)`.
public actor DatabaseManager {

    private let pool: DatabasePool?
    private let queue: DatabaseQueue?
    private var migrator = DatabaseMigrator()

    /// Pinned shipped schema marker (`user_version`). Migrations v53–v55
    /// apply by identifier while preserving the v52 marker. The device
    /// history migration advances it to 68 after those migrations apply.
    public static let currentSchemaVersion = 68

    public init(path: URL) throws {
        self.pool = try DatabasePool(path: path.path, configuration: Self.configuration())
        self.queue = nil
        Self.registerMigrations(into: &migrator)
    }

    private init(inMemory: Void) throws {
        self.pool = nil
        self.queue = try DatabaseQueue(configuration: Self.configuration())
        Self.registerMigrations(into: &migrator)
    }

    /// Registers every published migration in order. Migrations are never
    /// modified after release; new schema versions append new identifiers.
    private static func registerMigrations(into migrator: inout DatabaseMigrator) {
        V1Initial.register(into: &migrator)
        V2ConfigSync.register(into: &migrator)
        V3AgentDaily.register(into: &migrator)
        V4ModelPreferences.register(into: &migrator)
        V5Workspace.register(into: &migrator)
        V6AppSettings.register(into: &migrator)
        V7WorkbenchIntelligence.register(into: &migrator)
        V8TaskOwnership.register(into: &migrator)
        V9HarnessAndPermissions.register(into: &migrator)
        V10ConversationContinuity.register(into: &migrator)
        V11ArchiveCredentials.register(into: &migrator)
        V12RunningInputs.register(into: &migrator)
        V13PersonalizationMemory.register(into: &migrator)
        V14PlanGoalControls.register(into: &migrator)
        V15ProviderDisplayName.register(into: &migrator)
        V16ProviderCompatibilityAndPackageReview.register(into: &migrator)
        V17ModelReasoningEffort.register(into: &migrator)
        V18RunUsageDimensions.register(into: &migrator)
        V19DetailedRunUsage.register(into: &migrator)
        V20RunResponseTiming.register(into: &migrator)
        V21MemoryLifecycle.register(into: &migrator)
        V22RemoteDevices.register(into: &migrator)
        V23ModelPickerVisibility.register(into: &migrator)
        V24VideoModelRouting.register(into: &migrator)
        V25DeferredSyncPayloads.register(into: &migrator)
        V26CreativeMediaJobs.register(into: &migrator)
        V27CloudReleaseModes.register(into: &migrator)
        V28CanvasModelRouting.register(into: &migrator)
        V29ModelUseSurfaces.register(into: &migrator)
        V30MemoryOrganization.register(into: &migrator)
        V31TimelinePerformance.register(into: &migrator)
        V32CanvasRunContexts.register(into: &migrator)
        V33GeneratedAssetReservations.register(into: &migrator)
        V34RunConversationModes.register(into: &migrator)
        V35GeneralAuxiliaryLLM.register(into: &migrator)
        V36LocalWorkspaceCleanup.register(into: &migrator)
        V37TaskChecklists.register(into: &migrator)
        V38ImageAutonomy.register(into: &migrator)
        V39BackgroundJobs.register(into: &migrator)
        V40ExecutionEnvironments.register(into: &migrator)
        V41ConversationPurpose.register(into: &migrator)
        V42MediaJobOwners.register(into: &migrator)
        V43MediaJobIdempotency.register(into: &migrator)
        V44ConversationSearchIndexRepair.register(into: &migrator)
        V45AssetReferenceOps.register(into: &migrator)
        V46TaskLifecycle.register(into: &migrator)
        V47AndroidWorkspaceSources.register(into: &migrator)
        V48TaskPolicyConvergence.register(into: &migrator)
        V49UserQuestions.register(into: &migrator)
        V50ConversationPinning.register(into: &migrator)
        V51MailAccounts.register(into: &migrator)
        V52AndroidCodeClosure.register(into: &migrator)
        V53AndroidSystemConditions.register(into: &migrator)
        V54ExplicitExecutionMode.register(into: &migrator)
        V55ConversationContinuity.register(into: &migrator)
        V68DeviceHistoryPaging.register(into: &migrator)
        // Local navigation metadata only. No change to the portable history format.
        migrator.registerMigration("android-project-output-origins-v1") { db in
            try db.execute(sql: """
                CREATE TABLE android_project_output_origins (
                    workspace_id TEXT NOT NULL,
                    conversation_id TEXT NOT NULL,
                    run_id TEXT NOT NULL,
                    relative_path TEXT NOT NULL,
                    PRIMARY KEY (workspace_id, relative_path),
                    FOREIGN KEY (workspace_id) REFERENCES workspaces(id) ON DELETE CASCADE,
                    FOREIGN KEY (conversation_id) REFERENCES conversation_workspace_ownership(conversation_id) ON DELETE CASCADE
                ) STRICT;
                CREATE INDEX android_output_origin_task ON android_project_output_origins(conversation_id);
                CREATE TRIGGER android_project_output_detach AFTER UPDATE OF workspace_id ON conversation_workspace_ownership
                WHEN OLD.workspace_id <> NEW.workspace_id
                BEGIN
                    DELETE FROM android_project_output_origins WHERE conversation_id = OLD.conversation_id;
                END;
                """)
        }
    }

    private static func configuration() -> Configuration {
        var configuration = Configuration()
        configuration.prepareDatabase { db in
            // Enforce foreign keys for every connection in the pool or queue.
            try db.execute(sql: "PRAGMA foreign_keys = ON")
        }
        return configuration
    }

    /// In-memory database for tests.
    public static func inMemory() throws -> DatabaseManager {
        try DatabaseManager(inMemory: ())
    }

    /// Applies pending migrations. Registered migrations are never modified
    /// after release; new schema versions append new identifiers.
    public func migrate() throws {
        if let queue {
            try migrator.migrate(queue)
        } else if let pool {
            try migrator.migrate(pool)
        }
    }

    /// Read-only access. The closure runs outside the actor's serial
    /// executor via GRDB's concurrent reads (pool) or serially (queue).
    public func reader<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
        if let queue {
            return try await queue.read { db in try block(db) }
        }
        guard let pool else {
            throw FloeError.internalError("DatabaseManager has no configured reader")
        }
        return try await pool.read { db in try block(db) }
    }

    /// Serialized write access (GRDB guarantees a single writer at a time).
    public func writer<T: Sendable>(_ block: @Sendable (Database) throws -> T) async throws -> T {
        if let queue {
            return try await queue.write { db in try block(db) }
        }
        guard let pool else {
            throw FloeError.internalError("DatabaseManager has no configured writer")
        }
        return try await pool.write { db in try block(db) }
    }

    /// Current `PRAGMA user_version`, aligned with applied migrations.
    public func userVersion() async throws -> Int {
        try await reader { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
    }

    /// Identifiers of applied migrations.
    public func appliedMigrations() async throws -> [String] {
        try await reader { db in
            try String.fetchAll(db, sql: "SELECT identifier FROM grdb_migrations ORDER BY identifier")
        }
    }

    public func registeredMigrations() -> [String] {
        migrator.migrations
    }

    /// Closes the underlying pool/queue so the database file can be removed
    /// without an open SQLite connection. Tests that unlink a file-backed
    /// store must call this first; after it, the manager is unusable.
    public func close() async throws {
        if let pool { try await pool.close() }
        if let queue { try queue.close() }
    }
}

// MARK: - V50 conversation pinning (Android schema position 50)

/// Durable, optional sidebar pin for ordinary Android conversations.
///
/// The iOS reference registers the same row column as `V55ConversationPinning`
/// (Git object a59b4d40); the Android overlay's highest migration was v49, so
/// the additive `ALTER TABLE` is registered HERE as the ONE next-unused
/// position, v50. `pinned_at` stores the instant a row moved into the pinned
/// group; NULL means "not pinned", which is exactly the value every pre-v50
/// row already has, so historical data decodes unchanged with no backfill.
/// Pinned rows sort first within their existing group; the rest keep the
/// established `updated_at` recency order. Only the conversation row gains a
/// column: no table, constraint, trigger or index is renamed or removed, and
/// no parallel per-device pin store is introduced. Rename, archive, restore,
/// workspace moves and temporary-chat promotion write other columns/tables
/// and therefore leave the pin intact; a newly promoted ordinary chat starts
/// unpinned because its INSERT omits the column.
enum V50ConversationPinning {
    static func register(into migrator: inout DatabaseMigrator) {
        migrator.registerMigration("v50_conversation_pinning") { db in
            try db.execute(sql: "ALTER TABLE conversations ADD COLUMN pinned_at TEXT")
            try db.execute(sql: "PRAGMA user_version = 50")
        }
    }
}
