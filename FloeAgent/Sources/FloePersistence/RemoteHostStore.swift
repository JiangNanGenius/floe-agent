import Foundation
import GRDB
import FloeCore

public struct KnownHostRecord: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var hostID: UUID
    public var address: String
    public var port: Int
    public var keyType: String
    public var fingerprintSHA256: String
    public var firstSeenAt: Date
    public var lastSeenAt: Date

    public init(
        id: UUID = UUID(),
        hostID: UUID,
        address: String,
        port: Int,
        keyType: String,
        fingerprintSHA256: String,
        firstSeenAt: Date = Date(),
        lastSeenAt: Date = Date()
    ) {
        self.id = id
        self.hostID = hostID
        self.address = address
        self.port = port
        self.keyType = keyType
        self.fingerprintSHA256 = fingerprintSHA256
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
    }
}

/// Persistence boundary used by SSH host-key validation. Host profile JSON is
/// supplied by FloeSSH to avoid a dependency cycle.
public actor RemoteHostStore {
    private let database: DatabaseManager

    nonisolated func usesDatabase(_ manager: DatabaseManager) -> Bool { database === manager }

    public init(database: DatabaseManager) {
        self.database = database
    }

    public func saveHost(
        id: UUID,
        displayName: String,
        address: String,
        port: Int,
        user: String,
        authJSON: String,
        jumpChainJSON: String,
        hostKeyPolicy: String,
        allowsLegacyAlgorithms: Bool,
        vncEndpointJSON: String?,
        deviceKind: String = "unspecified",
        isRemoteExecutionEnvironment: Bool = true,
        vncEndpointsJSON: String? = nil,
        auxiliaryConnectionsJSON: String? = nil,
        insertOnly: Bool = false
    ) async throws {
        let now = Self.encode(Date())
        try await database.writer { db in
            if insertOnly, try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM hosts WHERE id=?)",
                                              arguments: [id.uuidString]) == true {
                throw FloeError.validationFailed("SSH profile already exists")
            }
            try db.execute(
                sql: """
                    INSERT INTO hosts (
                        id, display_name, address, port, user, auth_json,
                        jump_chain_json, host_key_policy, allows_legacy_algorithms,
                        vnc_endpoint_json, device_kind,
                        is_remote_execution_environment, vnc_endpoints_json,
                        auxiliary_connections_json, created_at, updated_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(id) DO UPDATE SET
                        display_name = excluded.display_name,
                        address = excluded.address,
                        port = excluded.port,
                        user = excluded.user,
                        auth_json = excluded.auth_json,
                        jump_chain_json = excluded.jump_chain_json,
                        host_key_policy = excluded.host_key_policy,
                        allows_legacy_algorithms = excluded.allows_legacy_algorithms,
                        vnc_endpoint_json = excluded.vnc_endpoint_json,
                        device_kind = excluded.device_kind,
                        is_remote_execution_environment = excluded.is_remote_execution_environment,
                        vnc_endpoints_json = excluded.vnc_endpoints_json,
                        auxiliary_connections_json = excluded.auxiliary_connections_json,
                        updated_at = excluded.updated_at
                    """,
                arguments: [
                    id.uuidString, displayName, address, port, user, authJSON,
                    jumpChainJSON, hostKeyPolicy, allowsLegacyAlgorithms,
                    vncEndpointJSON, deviceKind, isRemoteExecutionEnvironment,
                    vncEndpointsJSON, auxiliaryConnectionsJSON, now, now
                ]
            )
        }
    }

    public func knownHost(address: String, port: Int, keyType: String) async throws -> KnownHostRecord? {
        try await database.reader { db in
            guard let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT * FROM known_hosts
                    WHERE address = ? AND port = ? AND key_type = ?
                    """,
                arguments: [address, port, keyType]
            ) else { return nil }
            return try Self.decode(row)
        }
    }

    /// Completes an actual first-use decision without replacing a different
    /// key saved while that decision was pending. The compare and insert share
    /// the real database writer transaction; an identical key is idempotent.
    public func trustIfAbsentOrMatching(_ record: KnownHostRecord) async throws -> Bool {
        try await database.writer { db in
            if let row = try Row.fetchOne(db,
                sql: "SELECT fingerprint_sha256 FROM known_hosts WHERE address = ? AND port = ? AND key_type = ?",
                arguments: [record.address, record.port, record.keyType]) {
                let existing: String = row["fingerprint_sha256"]
                return existing.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "=", with: "")
                    == record.fingerprintSHA256.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "=", with: "")
            }
            try db.execute(sql: """
                INSERT INTO known_hosts (id, host_id, address, port, key_type,
                    fingerprint_sha256, first_seen_at, last_seen_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                """, arguments: [record.id.uuidString, record.hostID.uuidString,
                    record.address, record.port, record.keyType, record.fingerprintSHA256,
                    Self.encode(record.firstSeenAt), Self.encode(record.lastSeenAt)])
            return true
        }
    }

    // Each platform registers this schema in its own migration sequence.
    // Policies are device-local. Neither StoredHost nor SSHAuthMethod carries them.
    static func installRotationSchema(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE ssh_rotation_policy (
                host_id TEXT PRIMARY KEY REFERENCES hosts(id) ON DELETE CASCADE,
                revision TEXT NOT NULL,
                enabled INTEGER NOT NULL DEFAULT 0 CHECK(enabled IN (0,1))
            ) STRICT;
            INSERT INTO ssh_rotation_policy(host_id, revision) SELECT id, hex(randomblob(16)) FROM hosts;
            CREATE TABLE ssh_profile_keys (
                id TEXT PRIMARY KEY,
                host_id TEXT NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
                address TEXT NOT NULL, port INTEGER NOT NULL, key_type TEXT NOT NULL,
                fingerprint_sha256 TEXT NOT NULL, first_seen_at TEXT NOT NULL, last_seen_at TEXT NOT NULL,
                verified INTEGER NOT NULL CHECK(verified IN (0,1)),
                UNIQUE(host_id,address,port,key_type)
            ) STRICT;
            CREATE TABLE ssh_rotation_history (
                id INTEGER PRIMARY KEY,
                host_id TEXT NOT NULL REFERENCES hosts(id) ON DELETE CASCADE,
                address TEXT NOT NULL, port INTEGER NOT NULL, key_type TEXT NOT NULL,
                previous TEXT NOT NULL, presented TEXT NOT NULL, changed_at TEXT NOT NULL,
                automatic INTEGER NOT NULL CHECK(automatic IN (0,1)),
                CHECK(previous <> presented)
            ) STRICT;
            CREATE INDEX ssh_history_host ON ssh_rotation_history(host_id, id);
            CREATE TRIGGER ssh_rotation_create AFTER INSERT ON hosts BEGIN
                INSERT INTO ssh_rotation_policy(host_id,revision) VALUES(NEW.id,hex(randomblob(16)));
            END;
            CREATE TRIGGER ssh_rotation_reset AFTER UPDATE ON hosts BEGIN
                UPDATE ssh_rotation_policy SET enabled=0, revision=hex(randomblob(16)) WHERE host_id=NEW.id;
                UPDATE ssh_profile_keys SET verified=0 WHERE host_id=NEW.id;
            END;
            """)
    }

    public struct RotationPolicy: Sendable, Equatable {
        public let enabled: Bool
        public let revision: String
        public let eligible: Bool
    }

    public struct RotationSnapshot: Sendable, Equatable {
        public let policy: RotationPolicy
        public let keyType: String
        public let known: KnownHostRecord?
        public let verifiedForProfile: Bool
        public var permitsAutomaticChange: Bool { policy.enabled && verifiedForProfile }
    }

    public struct RotationEvent: Sendable, Identifiable {
        public let id: Int64
        public let address: String
        public let port: Int
        public let keyType: String
        public let previous: String
        public let presented: String
        public let changedAt: String
        public let automatic: Bool
    }

    private static func policy(_ db: Database, _ host: StoredHost) throws -> RotationPolicy {
        guard let row = try Row.fetchOne(db, sql: "SELECT * FROM hosts WHERE id=?", arguments: [host.id.uuidString]),
              try storedHost(from: row) == host,
              let state = try Row.fetchOne(db, sql: """
                SELECT enabled,revision,EXISTS(
                    SELECT 1 FROM ssh_profile_keys WHERE host_id=? AND address=? AND port=? AND verified=1
                ) AS eligible FROM ssh_rotation_policy WHERE host_id=?
                """, arguments: [host.id.uuidString, host.address, host.port, host.id.uuidString])
        else { throw FloeError.validationFailed("SSH profile changed") }
        let registered: Bool = state["eligible"]
        return RotationPolicy(enabled: state["enabled"], revision: state["revision"],
                              eligible: registered && host.hostKeyPolicy == "trustOnFirstUse")
    }

    public func rotationPolicy(host: StoredHost) async throws -> RotationPolicy {
        try await database.reader { try Self.policy($0, host) }
    }

    /// For explicit native settings changes only. Never called by a tool or profile importer.
    public func setRotationPolicy(host: StoredHost, expected: RotationPolicy, enabled: Bool) async throws -> Bool {
        try await database.writer { db in
            try Task.checkCancellation()
            guard expected.enabled != enabled, !enabled || expected.eligible,
                  try Self.policy(db, host) == expected else { return false }
            try db.execute(sql: """
                UPDATE ssh_rotation_policy SET enabled=?,revision=hex(randomblob(16))
                WHERE host_id=? AND revision=?
                """, arguments: [enabled, host.id.uuidString, expected.revision])
            try Task.checkCancellation()
            return db.changesCount == 1
        }
    }

    private static func snapshot(_ db: Database, _ host: StoredHost, _ type: String) throws -> RotationSnapshot {
        let state = try policy(db, host)
        let local = try Row.fetchOne(db, sql: """
            SELECT * FROM ssh_profile_keys WHERE host_id=? AND address=? AND port=? AND key_type=?
            """, arguments: [host.id.uuidString, host.address, host.port, type])
        let known = try local ?? Row.fetchOne(db, sql: """
            SELECT * FROM known_hosts WHERE address=? AND port=? AND key_type=?
            """, arguments: [host.address, host.port, type])
        let verified: Bool = local?["verified"] ?? false
        return RotationSnapshot(policy: state, keyType: type, known: try known.map { try decode($0) },
                                verifiedForProfile: verified && state.eligible)
    }

    public func rotationSnapshot(host: StoredHost, keyType: String) async throws -> RotationSnapshot {
        try await database.reader { try Self.snapshot($0, host, keyType) }
    }

    public func stillCurrent(_ expected: RotationSnapshot, host: StoredHost) async throws -> Bool {
        try await database.reader { try Self.snapshot($0, host, expected.keyType) == expected }
    }

    private static func canonical(_ fingerprint: String) -> Bool {
        guard fingerprint.hasPrefix("SHA256:"), fingerprint.utf8.count == 50,
              let key = Data(base64Encoded: String(fingerprint.dropFirst(7)) + "="), key.count == 32 else { return false }
        return "SHA256:" + String(key.base64EncodedString().dropLast()) == fingerprint
    }

    private static func saveLocal(_ db: Database, _ key: KnownHostRecord) throws {
        let now = encode(Date())
        try db.execute(sql: """
            INSERT INTO ssh_profile_keys(id,host_id,address,port,key_type,fingerprint_sha256,first_seen_at,last_seen_at,verified)
                VALUES(?,?,?,?,?,?,?,?,1)
            ON CONFLICT(host_id,address,port,key_type) DO UPDATE SET id=excluded.id,
                fingerprint_sha256=excluded.fingerprint_sha256,first_seen_at=excluded.first_seen_at,
                last_seen_at=excluded.last_seen_at,verified=1
            """, arguments: [UUID().uuidString, key.hostID.uuidString, key.address, key.port, key.keyType,
                              key.fingerprintSHA256, now, now])
        guard db.changesCount == 1 else { throw FloeError.storageCorrupted("SSH key commit") }
    }

    /// Explicit login-success evidence for this profile. A shared address match,
    /// a host-key callback or a started shell alone must never call this method.
    public func registerAuthenticatedKey(_ expected: RotationSnapshot, host: StoredHost,
                                         presented: String, validUntil: ContinuousClock.Instant,
                                         isLive: @escaping @Sendable () -> Bool) async throws -> Bool {
        guard let old = expected.known, host.hostKeyPolicy == "trustOnFirstUse",
              old.address == host.address, old.port == host.port, old.keyType == expected.keyType,
              old.fingerprintSHA256 == presented, Self.canonical(presented) else { return false }
        return try await database.writer { db in
            try Task.checkCancellation()
            guard ContinuousClock.now < validUntil, isLive(),
                  try Self.snapshot(db, host, expected.keyType) == expected else { return false }
            if !expected.verifiedForProfile {
                try Self.saveLocal(db, KnownHostRecord(hostID: host.id, address: host.address, port: host.port,
                    keyType: old.keyType, fingerprintSHA256: presented))
            }
            try Task.checkCancellation()
            guard ContinuousClock.now < validUntil, isLive() else { throw CancellationError() }
            return true
        }
    }

    public func commitRotation(_ expected: RotationSnapshot, host: StoredHost, new: KnownHostRecord,
                               automatic: Bool, validUntil: ContinuousClock.Instant,
                               isLive: @escaping @Sendable () -> Bool) async throws -> Bool {
        guard let old = expected.known, host.hostKeyPolicy == "trustOnFirstUse",
              old.address == host.address, old.port == host.port, old.keyType == expected.keyType,
              new.hostID == host.id, new.address == host.address, new.port == host.port,
              new.keyType == expected.keyType, old.id != new.id, old.fingerprintSHA256 != new.fingerprintSHA256,
              Self.canonical(old.fingerprintSHA256), Self.canonical(new.fingerprintSHA256),
              !automatic || expected.permitsAutomaticChange else { return false }
        return try await database.writer { db in
            try Task.checkCancellation()
            guard ContinuousClock.now < validUntil, isLive(),
                  try Self.snapshot(db, host, expected.keyType) == expected else { return false }
            try Self.saveLocal(db, new)
            try db.execute(sql: """
                INSERT INTO ssh_rotation_history(host_id,address,port,key_type,previous,presented,changed_at,automatic)
                VALUES(?,?,?,?,?,?,?,?)
                """, arguments: [host.id.uuidString, new.address, new.port, new.keyType, old.fingerprintSHA256,
                                  new.fingerprintSHA256, Self.encode(Date()), automatic])
            guard db.changesCount == 1 else { throw FloeError.storageCorrupted("SSH history commit") }
            try Task.checkCancellation()
            guard ContinuousClock.now < validUntil, isLive() else { throw CancellationError() }
            return true
        }
    }

    public func rotationHistory(host: StoredHost) async throws -> [RotationEvent] {
        try await database.reader { db in
            _ = try Self.policy(db, host)
            return try Row.fetchAll(db, sql: """
                SELECT * FROM ssh_rotation_history WHERE host_id=? ORDER BY id DESC LIMIT 50
                """, arguments: [host.id.uuidString]).map {
                RotationEvent(id: $0["id"], address: $0["address"], port: $0["port"], keyType: $0["key_type"],
                              previous: $0["previous"], presented: $0["presented"], changedAt: $0["changed_at"],
                              automatic: $0["automatic"])
            }
        }
    }

    public func trust(_ record: KnownHostRecord) async throws {
        try await database.writer { db in
            try db.execute(
                sql: """
                    INSERT INTO known_hosts (
                        id, host_id, address, port, key_type, fingerprint_sha256,
                        first_seen_at, last_seen_at
                    ) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT(address, port, key_type) DO UPDATE SET
                        host_id = excluded.host_id,
                        fingerprint_sha256 = excluded.fingerprint_sha256,
                        last_seen_at = excluded.last_seen_at
                    """,
                arguments: [
                    record.id.uuidString, record.hostID.uuidString, record.address,
                    record.port, record.keyType, record.fingerprintSHA256,
                    Self.encode(record.firstSeenAt), Self.encode(record.lastSeenAt)
                ]
            )
        }
    }

    public func touch(id: UUID, at date: Date = Date()) async throws {
        try await database.writer { db in
            try db.execute(
                sql: "UPDATE known_hosts SET last_seen_at = ? WHERE id = ?",
                arguments: [Self.encode(date), id.uuidString]
            )
        }
    }

    // MARK: - Host profile reads (for the Hosts UI)

    /// A persisted host row, decoded into the profile field set the UI
    /// needs. Auth/jump/VNC JSON are returned raw for the caller (FloeSSH)
    /// to decode, avoiding a FloePersistence → FloeSSH dependency.
    public struct StoredHost: Sendable, Codable, Hashable, Identifiable {
        public var id: UUID
        public var displayName: String
        public var address: String
        public var port: Int
        public var user: String
        public var authJSON: String
        public var jumpChainJSON: String
        public var hostKeyPolicy: String
        public var allowsLegacyAlgorithms: Bool
        public var vncEndpointJSON: String?
        /// Optional for CloudKit compatibility with records created before v22.
        public var deviceKind: String?
        public var isRemoteExecutionEnvironment: Bool?
        public var vncEndpointsJSON: String?
        public var auxiliaryConnectionsJSON: String?

        public init(
            id: UUID, displayName: String, address: String, port: Int, user: String,
            authJSON: String, jumpChainJSON: String, hostKeyPolicy: String,
            allowsLegacyAlgorithms: Bool, vncEndpointJSON: String?,
            deviceKind: String? = nil,
            isRemoteExecutionEnvironment: Bool? = nil,
            vncEndpointsJSON: String? = nil,
            auxiliaryConnectionsJSON: String? = nil
        ) {
            self.id = id
            self.displayName = displayName
            self.address = address
            self.port = port
            self.user = user
            self.authJSON = authJSON
            self.jumpChainJSON = jumpChainJSON
            self.hostKeyPolicy = hostKeyPolicy
            self.allowsLegacyAlgorithms = allowsLegacyAlgorithms
            self.vncEndpointJSON = vncEndpointJSON
            self.deviceKind = deviceKind
            self.isRemoteExecutionEnvironment = isRemoteExecutionEnvironment
            self.vncEndpointsJSON = vncEndpointsJSON
            self.auxiliaryConnectionsJSON = auxiliaryConnectionsJSON
        }
    }

    /// All hosts in deterministic order (display name, then id).
    public func hosts() async throws -> [StoredHost] {
        try await database.reader { db in
            try Row.fetchAll(
                db,
                sql: "SELECT * FROM hosts ORDER BY display_name, id"
            ).map(Self.storedHost(from:))
        }
    }

    /// One host by id.
    public func host(id: UUID) async throws -> StoredHost? {
        try await database.reader { db in
            guard let row = try Row.fetchOne(
                db,
                sql: "SELECT * FROM hosts WHERE id = ?",
                arguments: [id.uuidString]
            ) else { return nil }
            return try Self.storedHost(from: row)
        }
    }

    public func saveHost(_ host: StoredHost) async throws {
        try await saveHost(
            id: host.id, displayName: host.displayName, address: host.address,
            port: host.port, user: host.user, authJSON: host.authJSON,
            jumpChainJSON: host.jumpChainJSON, hostKeyPolicy: host.hostKeyPolicy,
            allowsLegacyAlgorithms: host.allowsLegacyAlgorithms,
            vncEndpointJSON: host.vncEndpointJSON,
            deviceKind: host.deviceKind ?? "unspecified",
            isRemoteExecutionEnvironment: host.isRemoteExecutionEnvironment ?? true,
            vncEndpointsJSON: host.vncEndpointsJSON,
            auxiliaryConnectionsJSON: host.auxiliaryConnectionsJSON
        )
    }

    /// Deletes a host; known_hosts and sessions cascade per schema.
    public func deleteHost(id: UUID) async throws {
        try await database.writer { db in
            try db.execute(sql: "DELETE FROM hosts WHERE id = ?", arguments: [id.uuidString])
        }
    }

    private static func storedHost(from row: Row) throws -> StoredHost {
        guard let id = UUID(uuidString: row["id"]) else {
            throw FloeError.storageCorrupted("Invalid host identifier")
        }
        return StoredHost(
            id: id,
            displayName: row["display_name"],
            address: row["address"],
            port: row["port"],
            user: row["user"],
            authJSON: row["auth_json"],
            jumpChainJSON: row["jump_chain_json"],
            hostKeyPolicy: row["host_key_policy"],
            allowsLegacyAlgorithms: row["allows_legacy_algorithms"],
            vncEndpointJSON: row["vnc_endpoint_json"],
            deviceKind: row["device_kind"],
            isRemoteExecutionEnvironment: row["is_remote_execution_environment"],
            vncEndpointsJSON: row["vnc_endpoints_json"],
            auxiliaryConnectionsJSON: row["auxiliary_connections_json"]
        )
    }

    private static func encode(_ date: Date) -> String {
        ISO8601DateFormatter().string(from: date)
    }

    private static func decode(_ row: Row) throws -> KnownHostRecord {
        guard let id = UUID(uuidString: row["id"]),
              let hostID = UUID(uuidString: row["host_id"]),
              let firstSeen = ISO8601DateFormatter().date(from: row["first_seen_at"]),
              let lastSeen = ISO8601DateFormatter().date(from: row["last_seen_at"])
        else { throw FloeError.storageCorrupted("Invalid known-host record") }
        return KnownHostRecord(
            id: id,
            hostID: hostID,
            address: row["address"],
            port: row["port"],
            keyType: row["key_type"],
            fingerprintSHA256: row["fingerprint_sha256"],
            firstSeenAt: firstSeen,
            lastSeenAt: lastSeen
        )
    }
}
