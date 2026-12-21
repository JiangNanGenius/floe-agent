// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
import FloeCore
import FloeWorkspace
import GRDB

public enum ProjectOutputJournalError: Error, Sendable, Equatable {
    /// The path is missing, not a regular non-symlink file, or its live
    /// device/inode no longer matches the staged/confirmed import identity.
    case idConflict
}

/// Local receipt index for explicit chat-to-project imports on Android.
///
/// Ported from iOS `FloeAssistantKit/ProjectOutputJournal.swift` onto GRDB.
/// It lives in its own app-owned SQLite file (`FloeAgent/project-imports.sqlite`
/// under the accepted storage root) and never alters `DatabaseManager`'s
/// published migration identifiers or `user_version`. The journal never grants
/// file access: callers must revalidate the source receipt, ordinary task and
/// managed workspace root before querying or confirming a binding.
public struct ProjectOutputJournal: Sendable {
    private let db: DatabaseQueue

    public struct Binding: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
        public static let databaseTableName = "android_output_import"
        public let operation: UUID
        public let task: UUID
        public let workspace: UUID
        /// SHA-256 of the canonical project root path (`rootID(_:)`).
        public let root: String
        /// Exact saved output identity (`RunOutputFile.outputID`).
        public let output: String
        /// Immutable source snapshot SHA-256 from the sealed output receipt.
        public let digest: String
        public private(set) var path: String
        /// Latest proven regular-file identity (`device:inode`). Updated only
        /// when the workspace file service commits an explicit edit/move.
        public private(set) var identity: String
        /// Latest proven content digest (equals `digest` until edited).
        public private(set) var currentDigest: String
        public private(set) var completed: Bool
        public let created: Date

        public init(operation: UUID, task: UUID, workspace: UUID, root: String,
                    output: String, digest: String, path: String, identity: String,
                    currentDigest: String, completed: Bool, created: Date) {
            self.operation = operation
            self.task = task
            self.workspace = workspace
            self.root = root
            self.output = output
            self.digest = digest
            self.path = path
            self.identity = identity
            self.currentDigest = currentDigest
            self.completed = completed
            self.created = created
        }

        fileprivate mutating func relocate(_ newPath: String) { path = newPath }
        fileprivate mutating func trackEdit(identity: String, digest: String) {
            self.identity = identity
            self.currentDigest = digest
            self.completed = true
        }
        fileprivate mutating func markCompleted() { completed = true }
    }

    public init(url: URL) throws {
        let parent = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        var configuration = Configuration()
        configuration.busyMode = .timeout(5)
        db = try DatabaseQueue(path: url.path, configuration: configuration)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS android_output_import (
                    operation BLOB PRIMARY KEY NOT NULL,
                    task BLOB NOT NULL,
                    workspace BLOB NOT NULL,
                    root TEXT NOT NULL,
                    output TEXT NOT NULL,
                    digest TEXT NOT NULL,
                    path TEXT NOT NULL,
                    identity TEXT NOT NULL,
                    currentDigest TEXT NOT NULL,
                    completed INTEGER NOT NULL,
                    created DATETIME NOT NULL
                );
                CREATE INDEX IF NOT EXISTS android_output_import_owner
                    ON android_output_import(task, root, output, digest);
                CREATE INDEX IF NOT EXISTS android_output_import_path
                    ON android_output_import(root, path);
                CREATE INDEX IF NOT EXISTS android_output_import_workspace
                    ON android_output_import(workspace);
                """)
        }
    }

    /// Canonical root identity shared with iOS `ChatImportHistory.rootID`.
    public static func rootID(_ root: URL) -> String {
        FloeDigest.sha256Hex(Data(root.standardizedFileURL.resolvingSymlinksInPath().path.utf8))
    }

    /// No-follow POSIX regular-file identity (`device:inode`). A symlink is
    /// never followed or accepted as an imported output.
    public static func identity(_ url: URL) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else {
            throw ProjectOutputJournalError.idConflict
        }
        return "\(info.st_dev):\(info.st_ino)"
    }

    /// Records the exact staged inode under the workspace mutation lock,
    /// immediately before `WorkspaceFileService.importUserFile` renames it
    /// into place. Because the destination is still vacant at that point,
    /// any older binding at the same `(root, path)` was already displaced.
    @discardableResult
    public func stage(task: UUID, workspace: UUID, root: String, output: String,
                      digest: String, path: String, file: URL) throws -> Binding {
        let stagedIdentity = try Self.identity(file)
        return try db.write { db in
            try db.execute(sql: "DELETE FROM android_output_import WHERE root = ? AND path = ?",
                           arguments: [root, path])
            let row = Binding(operation: UUID(), task: task, workspace: workspace, root: root,
                              output: output, digest: digest, path: path, identity: stagedIdentity,
                              currentDigest: digest, completed: false, created: Date())
            try row.insert(db)
            guard let saved = try Binding.fetchOne(db, key: row.operation) else {
                throw ProjectOutputJournalError.idConflict
            }
            return saved
        }
    }

    public func bindings(task: UUID, root: String, output: String, digest: String) throws -> [Binding] {
        try db.read { db in
            try Binding.fetchAll(db, sql: """
                SELECT * FROM android_output_import
                WHERE task = ? AND root = ? AND output = ? AND digest = ?
                ORDER BY created DESC, rowid DESC
                """, arguments: [task, root, output, digest])
        }
    }

    public func binding(task: UUID, root: String, output: String,
                        digest: String, path: String) throws -> Binding? {
        try db.read { db in
            try Binding.fetchOne(db, sql: """
                SELECT * FROM android_output_import
                WHERE task = ? AND root = ? AND output = ? AND digest = ? AND path = ?
                ORDER BY created DESC, rowid DESC LIMIT 1
                """, arguments: [task, root, output, digest, path])
        }
    }

    /// Confirms that the committed destination still names the exact staged
    /// regular-file inode and verified bytes. A same-content collision at a
    /// different inode can never be adopted as this import. Returns the
    /// persisted binding with `completed == true`.
    @discardableResult
    public func confirm(_ binding: Binding, at url: URL,
                        digest digestOf: (URL) throws -> String) throws -> Binding {
        guard try Self.identity(url) == binding.identity,
              try digestOf(url) == binding.currentDigest,
              try Self.identity(url) == binding.identity else {
            throw ProjectOutputJournalError.idConflict
        }
        return try db.write { db in
            guard let current = try Binding.fetchOne(db, key: binding.operation),
                  current.path == binding.path, current.identity == binding.identity else {
                throw ProjectOutputJournalError.idConflict
            }
            try db.execute(sql: "UPDATE android_output_import SET completed = 1 WHERE operation = ?",
                           arguments: [binding.operation])
            guard let saved = try Binding.fetchOne(db, key: binding.operation), saved.completed else {
                throw ProjectOutputJournalError.idConflict
            }
            return saved
        }
    }

    /// Adopts an in-place edit of an already-proven inode (for example a
    /// shell append that kept the same device/inode before confirmation)
    /// without ever rewriting the file's bytes.
    @discardableResult
    public func confirmEdited(_ binding: Binding, at url: URL,
                              digest digestOf: (URL) throws -> String) throws -> Binding {
        guard try Self.identity(url) == binding.identity else {
            throw ProjectOutputJournalError.idConflict
        }
        let editedDigest = try digestOf(url)
        guard try Self.identity(url) == binding.identity else {
            throw ProjectOutputJournalError.idConflict
        }
        return try db.write { db in
            guard var current = try Binding.fetchOne(db, key: binding.operation),
                  current.path == binding.path, current.identity == binding.identity else {
                throw ProjectOutputJournalError.idConflict
            }
            current.trackEdit(identity: binding.identity, digest: editedDigest)
            try current.update(db)
            return current
        }
    }

    /// Keeps confirmed bindings aligned with explicit workspace edits,
    /// atomic editor saves, binary replacements, moves and deletes. Fresh
    /// creates and copies displace stale rows rather than inheriting them.
    public func record(_ mutation: WorkspaceFileMutation, root: String) throws {
        switch mutation {
        case .wrote(let path, let identity, let digest, let continuesExistingFile):
            try db.write { db in
                if continuesExistingFile, let identity {
                    try db.execute(sql: """
                        UPDATE android_output_import
                        SET identity = ?, currentDigest = ?, completed = 1
                        WHERE root = ? AND path = ?
                        """, arguments: [identity, digest, root, path])
                } else {
                    try db.execute(sql: "DELETE FROM android_output_import WHERE root = ? AND path = ?",
                                   arguments: [root, path])
                }
            }
        case .moved(let from, let to):
            try relocated(root: root, from: from, to: to)
        case .deleted(let path), .displaced(let path):
            try relocated(root: root, from: path, to: nil)
        }
    }

    public func remove(_ binding: Binding) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM android_output_import WHERE operation = ?",
                           arguments: [binding.operation])
        }
    }

    public func remove(workspace: UUID) throws {
        try db.write { db in
            try db.execute(sql: "DELETE FROM android_output_import WHERE workspace = ?",
                           arguments: [workspace])
        }
    }

    /// Moves are emitted by the file service after the corresponding move.
    /// Deleted or displaced bindings may never be inherited by a new file.
    public func relocated(root: String, from: String, to: String?) throws {
        try db.write { db in
            let rows = try Binding.filter(Column("root") == root).fetchAll(db)
            func matches(_ path: String, _ prefix: String) -> Bool {
                path == prefix || path.hasPrefix(prefix + "/")
            }
            for var row in rows {
                if matches(row.path, from) {
                    if let to {
                        let destination = to + String(row.path.dropFirst(from.count))
                        try db.execute(sql: """
                            DELETE FROM android_output_import
                            WHERE root = ? AND path = ? AND operation <> ?
                            """, arguments: [root, destination, row.operation])
                        row.relocate(destination)
                        try row.update(db)
                    } else {
                        try row.delete(db)
                    }
                } else if let to, matches(row.path, to) {
                    try row.delete(db)
                }
            }
        }
    }
}
