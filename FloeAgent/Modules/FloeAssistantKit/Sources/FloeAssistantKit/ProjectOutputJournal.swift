// SPDX-License-Identifier: MPL-2.0
import Foundation
import GRDB

/// Local receipt index for explicit chat-to-project imports. Never grants file
/// access. The caller must revalidate the source receipt and destination scope.
public struct ProjectOutputJournal: Sendable {
    private let db: DatabaseQueue
    public struct Binding: Codable, FetchableRecord, PersistableRecord, Sendable, Equatable {
        public static let databaseTableName = "output_import"
        public let operation: UUID
        public let task: UUID
        public let root: String
        public let output: String
        public let digest: String
        public private(set) var path: String
        public let identity: String
        public private(set) var completed: Bool
        fileprivate let created: Date
        fileprivate mutating func relocate(_ newPath: String) { path = newPath }
    }

    public init(url: URL) throws {
        db = try DatabaseQueue(path: url.path)
        try db.write { db in
            try db.execute(sql: """
                CREATE TABLE IF NOT EXISTS output_import (
                    operation BLOB PRIMARY KEY NOT NULL, task BLOB NOT NULL, root TEXT NOT NULL,
                    output TEXT NOT NULL, digest TEXT NOT NULL, path TEXT NOT NULL,
                    identity TEXT NOT NULL, completed INTEGER NOT NULL, created DATETIME NOT NULL
                );
                CREATE INDEX IF NOT EXISTS import_destination ON output_import(root, path);
                CREATE INDEX IF NOT EXISTS import_owner ON output_import(task, root, output);
                """)
        }
    }

    public static func identity(_ url: URL) throws -> String {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let device = attributes[.systemNumber] as? NSNumber,
              let inode = attributes[.systemFileNumber] as? NSNumber,
              attributes[.type] as? FileAttributeType == .typeRegular else { throw AssistantError.idConflict }
        return "\(device):\(inode)"
    }

    /// The importer holds the workspace mutation lock, has checked for
    /// collisions, and is about to rename this exact staged inode into place.
    @discardableResult
    public func stage(task: UUID, root: String, output: String, digest: String, path: String, file: URL) throws -> Binding {
        let id = try Self.identity(file)
        return try db.write { db in
            let row = Binding(operation: UUID(), task: task, root: root, output: output, digest: digest,
                              path: path, identity: id, completed: false, created: Date())
            try db.execute(sql: "DELETE FROM output_import WHERE root = ? AND path = ?", arguments: [root, path])
            try row.insert(db)
            guard let saved = try Binding.fetchOne(db, key: row.operation) else { throw AssistantError.idConflict }
            return saved
        }
    }

    public func bindings(task: UUID, root: String, output: String, digest: String) throws -> [Binding] {
        try db.read { db in
            try Binding.fetchAll(db, sql: """
                SELECT * FROM output_import WHERE task = ? AND root = ? AND output = ? AND digest = ?
                ORDER BY created DESC, rowid DESC
                """, arguments: [task, root, output, digest])
        }
    }

    /// Independently check the final file. A same-content collision without the
    /// matching staged file identity cannot be adopted as a successful write.
    public func confirm(_ binding: Binding, at url: URL, digest: (URL) throws -> String) throws {
        guard try Self.identity(url) == binding.identity, try digest(url) == binding.digest,
              try Self.identity(url) == binding.identity else { throw AssistantError.idConflict }
        try db.write { db in
            guard let current = try Binding.fetchOne(db, key: binding.operation),
                  current.path == binding.path, current.identity == binding.identity else {
                throw AssistantError.idConflict
            }
            try db.execute(sql: "UPDATE output_import SET completed = 1 WHERE operation = ?", arguments: [binding.operation])
        }
    }

    /// Moves are emitted by the IDE after the corresponding file operation.
    /// Deleted or displaced bindings may never be inherited by a new file.
    public func relocated(root: String, from: String, to: String?) throws {
        try db.write { db in
            let rows = try Binding.filter(Column("root") == root).fetchAll(db)
            func matches(_ path: String, _ prefix: String) -> Bool { path == prefix || path.hasPrefix(prefix + "/") }
            for var row in rows {
                if matches(row.path, from) {
                    if let to {
                        row.relocate(to + String(row.path.dropFirst(from.count)))
                        try row.update(db)
                    } else { try row.delete(db) }
                } else if let to, matches(row.path, to) {
                    try row.delete(db)
                }
            }
        }
    }
}
