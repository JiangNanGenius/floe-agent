import Foundation
import GRDB
import FloeCore

public enum ConfigSyncPendingAction: String, Codable, Sendable, Hashable {
    case save
    case delete
}

/// Secret-free synchronization metadata keyed by CloudKit record type and ID.
public struct ConfigSyncMetadata: Codable, Sendable, Hashable, Identifiable {
    public var recordType: String
    public var recordID: String
    public var fieldTimestamps: [String: Date]
    public var cloudChangeTag: String?
    public var cloudSystemFields: Data?
    /// Merged, secret-free remote payload waiting for referenced records.
    public var deferredRemotePayload: Data?
    public var pendingAction: ConfigSyncPendingAction?
    public var deletedAt: Date?
    public var updatedAt: Date

    public var id: String { "\(recordType):\(recordID)" }

    public init(
        recordType: String,
        recordID: String,
        fieldTimestamps: [String: Date] = [:],
        cloudChangeTag: String? = nil,
        cloudSystemFields: Data? = nil,
        deferredRemotePayload: Data? = nil,
        pendingAction: ConfigSyncPendingAction? = nil,
        deletedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.recordType = recordType
        self.recordID = recordID
        self.fieldTimestamps = fieldTimestamps
        self.cloudChangeTag = cloudChangeTag
        self.cloudSystemFields = cloudSystemFields
        self.deferredRemotePayload = deferredRemotePayload
        self.pendingAction = pendingAction
        self.deletedAt = deletedAt
        self.updatedAt = updatedAt
    }
}

public actor ConfigSyncMetadataStore {
    private let database: DatabaseManager

    public init(database: DatabaseManager) {
        self.database = database
    }

    public func save(_ metadata: ConfigSyncMetadata) async throws {
        try await database.writer { db in try Self.write(metadata, to: db) }
    }

    // Shared transaction codec: application-setting value and sync metadata
    // must commit together under one GRDB writer/CAS.
    static func write(_ metadata: ConfigSyncMetadata, to db: Database) throws {
        let encoder = JSONEncoder()
        if metadata.recordType != ApplicationSettingRecord.cloudRecordType { encoder.dateEncodingStrategy = .iso8601 }
        let timestamps = try encoder.encode(metadata.fieldTimestamps)
        guard let timestampsJSON = String(data: timestamps, encoding: .utf8) else {
            throw FloeError.internalError("Could not encode sync field timestamps")
        }
        try db.execute(
            sql: """
                INSERT INTO config_sync_metadata (
                    record_type, record_id, field_timestamps_json,
                    cloud_change_tag, cloud_system_fields, deferred_remote_payload,
                    pending_action, deleted_at, updated_at
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(record_type, record_id) DO UPDATE SET
                    field_timestamps_json = excluded.field_timestamps_json,
                    cloud_change_tag = excluded.cloud_change_tag,
                    cloud_system_fields = excluded.cloud_system_fields,
                    deferred_remote_payload = excluded.deferred_remote_payload,
                    pending_action = excluded.pending_action,
                    deleted_at = excluded.deleted_at,
                    updated_at = excluded.updated_at
                """,
            arguments: [
                metadata.recordType,
                metadata.recordID,
                timestampsJSON,
                metadata.cloudChangeTag,
                metadata.cloudSystemFields,
                metadata.deferredRemotePayload,
                metadata.pendingAction?.rawValue,
                Self.encode(metadata.deletedAt),
                Self.encode(metadata.updatedAt)
            ]
        )
    }

    public func metadata(recordType: String, recordID: String) async throws -> ConfigSyncMetadata? {
        try await database.reader { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM config_sync_metadata WHERE record_type = ? AND record_id = ?",
                arguments: [recordType, recordID]
            ) else { return nil }
            return try Self.decode(row)
        }
    }

    #if canImport(CloudKit)
    public enum DeletionResult: Sendable {
        case unchanged, changed, restage
    }

    /// CloudKit deletions have no modification clock. Never infer that a
    /// pending edit is older from the time at which this device saw a delete.
    /// A nil result means that the identity is outside the supported scope.
    public func commitRemoteDeletion(
        recordType type: String, recordID id: String,
        configuration: ModelConfigurationStore, hosts: RemoteHostStore?, credentials: CredentialStore?,
        resetPreferences: @escaping @Sendable (ModelSelectionPreferences) -> ModelSelectionPreferences
    ) async throws -> DeletionResult? {
        guard configuration.usesDatabase(database),
              type != "RemoteHostProfile" || hosts?.usesDatabase(database) == true,
              type != "CredentialDescriptor" || credentials?.usesDatabase(database) == true,
              (type == "Preference" ? id == "default" : UUID(uuidString: id)?.uuidString == id)
        else { return nil }

        return try await database.writer { db -> DeletionResult? in
            try Task.checkCancellation()
            func read(_ kind: String, _ key: String) throws -> ConfigSyncMetadata? {
                try Row.fetchOne(db, sql: """
                    SELECT * FROM config_sync_metadata WHERE record_type = ? AND record_id = ?
                    """, arguments: [kind, key]).map(Self.decode)
            }
            let previous = try read(type, id)
            if previous?.pendingAction == .delete || previous?.deletedAt != nil {
                // Includes a withdrawn descriptor retained locally. Only the
                // outgoing delete acknowledgment may retire its queued delete.
                return .unchanged
            }

            var dependentModels: [String] = []
            var hold = previous?.pendingAction == .save
            switch type {
            case "ProviderProfile":
                guard id != ProviderProfile.onDeviceProviderID.uuidString,
                      try String.fetchOne(db, sql: "SELECT kind FROM providers WHERE id = ?",
                                          arguments: [id]) != ProviderKind.local.rawValue else { return nil }
                dependentModels = try String.fetchAll(db, sql: "SELECT id FROM models WHERE provider_id = ?",
                                                      arguments: [id])
                for key in dependentModels where try read("ModelProfile", key)?.pendingAction == .save {
                    hold = true
                }
            case "ModelProfile":
                guard !ProviderProfile.onDeviceModelIDs.contains(where: { $0.uuidString == id }),
                      try String.fetchOne(db, sql: "SELECT provider_id FROM models WHERE id = ?",
                                          arguments: [id]) != ProviderProfile.onDeviceProviderID.uuidString
                else { return nil }
                dependentModels = [id]
            case "RemoteHostProfile":
                if try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(SELECT 1 FROM credential_records c JOIN config_sync_metadata m
                      ON m.record_type = 'CredentialDescriptor' AND m.record_id = c.id
                      WHERE c.host_id = ? AND m.pending_action = 'save')
                    """, arguments: [id]) == true { hold = true }
            case "CredentialDescriptor":
                if let row = try Row.fetchOne(db, sql: """
                    SELECT owner_kind, synchronizable, device_bound FROM credential_records WHERE id = ?
                    """, arguments: [id]) {
                    let owner: String = row["owner_kind"]
                    let synced: Bool = row["synchronizable"]
                    let deviceBound: Bool = row["device_bound"]
                    guard owner == "vault", synced, !deviceBound else { return nil }
                }
            case "Preference": break
            default: return nil
            }

            // Foreign keys may clear a pending selection even if the model
            // itself has no outstanding write.
            if !dependentModels.isEmpty, try read("Preference", "default")?.pendingAction == .save,
               let row = try Row.fetchOne(db, sql: "SELECT * FROM model_preferences WHERE id = 'default'") {
                let references = Set(dependentModels)
                for column in row.columnNames where column.hasSuffix("_model_id") {
                    if let key: String = row[column], references.contains(key) { hold = true }
                }
            }
            let now = Date()
            if hold {
                // Keep the live row and its clocks. Never use the deleted
                // server record's change tag, deferred bytes or system fields.
                var held = previous ?? ConfigSyncMetadata(recordType: type, recordID: id)
                held.pendingAction = .save
                held.deletedAt = nil
                held.cloudChangeTag = nil
                held.cloudSystemFields = nil
                held.deferredRemotePayload = nil
                try Self.write(held, to: db)
                return .restage
            }

            let changed: Bool
            switch type {
            case "ProviderProfile":
                try db.execute(sql: "DELETE FROM providers WHERE id = ?", arguments: [id])
                changed = db.changesCount > 0
                // Do not let an old deferred payload recreate a cascaded model.
                for key in dependentModels {
                    let child = try read("ModelProfile", key)
                    if child?.pendingAction == .delete || child?.deletedAt != nil { continue }
                    try Self.write(.init(recordType: "ModelProfile", recordID: key,
                                         deletedAt: now, updatedAt: now), to: db)
                }
            case "ModelProfile":
                try db.execute(sql: "DELETE FROM models WHERE id = ?", arguments: [id])
                changed = db.changesCount > 0
            case "RemoteHostProfile":
                try db.execute(sql: "DELETE FROM hosts WHERE id = ?", arguments: [id])
                changed = db.changesCount > 0
            case "CredentialDescriptor":
                try db.execute(sql: "DELETE FROM credential_records WHERE id = ?", arguments: [id])
                changed = db.changesCount > 0
            case "Preference":
                if let row = try Row.fetchOne(db, sql: "SELECT * FROM model_preferences WHERE id = 'default'") {
                    let old = try ConfigurationCodec.preferences(from: row)
                    let reset = resetPreferences(old)
                    changed = old != reset
                    if changed { try ModelConfigurationStore.writePreferences(reset, in: db) }
                } else {
                    changed = false
                }
            default: return nil
            }
            try Self.write(.init(recordType: type, recordID: id, deletedAt: now, updatedAt: now), to: db)
            return changed ? .changed : .unchanged
        }
    }
    #endif

    public func pending(limit: Int = 200) async throws -> [ConfigSyncMetadata] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM config_sync_metadata
                    WHERE pending_action IS NOT NULL
                    ORDER BY updated_at, record_type, record_id
                    LIMIT ?
                    """,
                arguments: [max(1, limit)]
            ).map(Self.decode)
        }
    }

    public func deferred(recordType: String, limit: Int = 200) async throws -> [ConfigSyncMetadata] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT * FROM config_sync_metadata
                    WHERE record_type = ? AND deferred_remote_payload IS NOT NULL
                    ORDER BY updated_at, record_id
                    LIMIT ?
                    """,
                arguments: [recordType, max(1, limit)]
            ).map(Self.decode)
        }
    }

    public func remove(recordType: String, recordID: String) async throws {
        try await database.writer { db in
            try db.execute(
                sql: "DELETE FROM config_sync_metadata WHERE record_type = ? AND record_id = ?",
                arguments: [recordType, recordID]
            )
        }
    }

    public static let engineStateCatalogKey = "sync.engine-state.catalog.v1"
    private struct EngineStateCatalog: Codable {
        var version = 1
        var supportedRecordTypes: [String]
        var stateSHA256: String
    }

    /// New clients atomically bind the supported decoder catalog to the exact
    /// opaque serialization. An older client may still use the raw overload;
    /// its changed state then invalidates this binding instead of silently
    /// skipping records it did not know how to apply.
    public func saveEngineState(_ serialization: Data, supportedRecordTypes: [String]) async throws {
        let catalog = Array(Set(supportedRecordTypes)).sorted()
        guard !catalog.isEmpty else { throw FloeError.invalidConfiguration("Missing sync record catalog") }
        let value = EngineStateCatalog(supportedRecordTypes: catalog, stateSHA256: FloeDigest.sha256Hex(serialization))
        let data = try JSONEncoder().encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw FloeError.storageCorrupted("Invalid engine state catalog")
        }
        try await database.writer { db in
            try Self.writeEngineState(serialization, to: db)
            try db.execute(sql: """
                INSERT INTO app_settings(key,value_json,updated_at) VALUES(?,?,?)
                ON CONFLICT(key) DO UPDATE SET value_json=excluded.value_json,updated_at=excluded.updated_at
                """, arguments: [Self.engineStateCatalogKey, json, Self.encode(Date())])
        }
    }

    public func engineState(supportedRecordTypes: [String]) async throws -> Data? {
        let catalog = Array(Set(supportedRecordTypes)).sorted()
        return try await database.reader { db in
            guard !catalog.isEmpty,
                  let state = try Data.fetchOne(db, sql: "SELECT serialization FROM sync_engine_state WHERE id = 1"),
                  let json = try String.fetchOne(db, sql: "SELECT value_json FROM app_settings WHERE key = ?",
                    arguments: [Self.engineStateCatalogKey]),
                  let binding = try? JSONDecoder().decode(EngineStateCatalog.self, from: Data(json.utf8)),
                  binding.version == 1, binding.supportedRecordTypes == catalog,
                  binding.stateSHA256 == FloeDigest.sha256Hex(state) else { return nil }
            return state
        }
    }

    /// Compatibility/raw diagnostic path. Deliberately does not bless a state
    /// with the new catalog: old-client rollback is detectable by the digest.
    public func saveEngineState(_ serialization: Data) async throws {
        try await database.writer { db in try Self.writeEngineState(serialization, to: db) }
    }

    private static func writeEngineState(_ serialization: Data, to db: Database) throws {
        try db.execute(
            sql: """
                INSERT INTO sync_engine_state (id, serialization, updated_at)
                VALUES (1, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                    serialization = excluded.serialization,
                    updated_at = excluded.updated_at
                """,
            arguments: [serialization, Self.encode(Date())]
        )
    }

    public func engineState() async throws -> Data? {
        try await database.reader { db in
            try Data.fetchOne(db, sql: "SELECT serialization FROM sync_engine_state WHERE id = 1")
        }
    }

    static func decode(_ row: Row) throws -> ConfigSyncMetadata {
        let timestampsJSON: String = row["field_timestamps_json"]
        let decoder = JSONDecoder()
        let recordType: String = row["record_type"]
        if recordType != ApplicationSettingRecord.cloudRecordType { decoder.dateDecodingStrategy = .iso8601 }
        let timestamps = try decoder.decode([String: Date].self, from: Data(timestampsJSON.utf8))
        let pendingRaw: String? = row["pending_action"]
        return ConfigSyncMetadata(
            recordType: row["record_type"],
            recordID: row["record_id"],
            fieldTimestamps: timestamps,
            cloudChangeTag: row["cloud_change_tag"],
            cloudSystemFields: row["cloud_system_fields"],
            deferredRemotePayload: row["deferred_remote_payload"],
            pendingAction: pendingRaw.flatMap(ConfigSyncPendingAction.init(rawValue:)),
            deletedAt: try Self.decode(row["deleted_at"]),
            updatedAt: try Self.decodeRequired(row["updated_at"])
        )
    }

    private static func encode(_ date: Date?) -> String? {
        date.map { ISO8601DateFormatter().string(from: $0) }
    }

    private static func decode(_ value: String?) throws -> Date? {
        guard let value else { return nil }
        guard let date = ISO8601DateFormatter().date(from: value) else {
            throw FloeError.storageCorrupted("Invalid sync metadata timestamp")
        }
        return date
    }

    private static func decodeRequired(_ value: String) throws -> Date {
        guard let date = ISO8601DateFormatter().date(from: value) else {
            throw FloeError.storageCorrupted("Invalid sync metadata timestamp")
        }
        return date
    }
}
