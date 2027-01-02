// SPDX-License-Identifier: MPL-2.0
// Compile alongside MacDataLocation.swift. Pass a second writable volume's
// scratch parent as the optional argument to also exercise cross-volume moves.
import Darwin
import Foundation
import SQLite3

@main
struct MacDataLocationChecks {
    enum TestFailure: Error { case expectedRejection, unexpectedResult }

    static func require(_ condition: Bool) throws {
        if !condition { throw TestFailure.unexpectedResult }
    }
    static func reject(_ action: () throws -> Void) throws {
        do { try action() } catch { return }
        throw TestFailure.expectedRejection
    }
    static func database(_ root: URL, create: Bool) throws {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        let path = root.appendingPathComponent("floe.sqlite").path
        try require(sqlite3_open_v2(path, &db, create ? SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        if create {
            try require(sqlite3_exec(db, "CREATE TABLE workspaces(root_bookmark BLOB); CREATE TABLE tasks(note TEXT); INSERT INTO tasks VALUES('kept');", nil, nil, nil) == SQLITE_OK)
            try require(chmod(path, 0o600) == 0)
        }
        var row: OpaquePointer?
        defer { sqlite3_finalize(row) }
        try require(sqlite3_prepare_v2(db, "SELECT note FROM tasks", -1, &row, nil) == SQLITE_OK)
        try require(sqlite3_step(row) == SQLITE_ROW && String(cString: sqlite3_column_text(row, 0)) == "kept")
    }

    static func main() throws {
        let fm = FileManager.default
        func fixture(_ parent: URL) throws -> URL {
            let url = parent.appendingPathComponent("Floe-" + UUID().uuidString, isDirectory: true)
            try require(mkdir(url.path, 0o700) == 0)
            return url
        }
        guard let temp = realpath(fm.temporaryDirectory.path, nil) else { throw TestFailure.unexpectedResult }
        defer { free(temp) }
        let base = try fixture(URL(fileURLWithPath: String(cString: temp), isDirectory: true))
        defer { try? fm.removeItem(at: base) }
        let original = base.appendingPathComponent("Floe Mac Agent", isDirectory: true)
        let parent = try fixture(base)
        let moved = parent.appendingPathComponent(original.lastPathComponent, isDirectory: true)
        let start = { try MacDataLocation(original: original, validateLayout: { root in
            try require(FileManager.default.fileExists(atPath: root.appendingPathComponent("PrivateTasks").path))
        }) }
        try require(mkdir(original.path, 0o700) == 0)
        try require(mkdir(original.appendingPathComponent("PrivateTasks").path, 0o700) == 0)
        try Data("text".utf8).write(to: original.appendingPathComponent("PrivateTasks/file.txt"))
        try database(original, create: true)
        do {
            let location = try start()
            try require(try location.resolve() == original)
            try reject { _ = try start() }
            try reject { try location.schedule(parent: original) }
            try reject { try location.schedule(parent: parent, projects: [parent]) }
            try location.schedule(parent: parent)
            try require(try location.pending == moved)
            try location.schedule(parent: nil)
            try require(try location.resolve() == original)
            try location.schedule(parent: parent)
            try require(try location.current == original)
        }
        let session = try start()
        try require(mkdir(moved.path, 0o700) == 0)
        try reject { _ = try session.resolve() }
        try database(original, create: false)
        try require(rmdir(moved.path) == 0)
        try require(try session.resolve() == moved)
        try database(moved, create: false)
        try require(try Data(contentsOf: moved.appendingPathComponent("PrivateTasks/file.txt")) == Data("text".utf8))
        let offline = parent.appendingPathComponent("offline")
        try fm.moveItem(at: moved, to: offline)
        try reject { _ = try session.resolve() }
        try require(!fm.fileExists(atPath: original.path))
        try fm.moveItem(at: offline, to: moved)
        try session.schedule(parent: base)
        try fm.moveItem(at: moved, to: original) // interrupted after rename
        try require(try session.resolve() == original)
        try database(original, create: false)
        print("PASS same volume, lease, overlap, cancel, collision, offline and recovery")
        if CommandLine.arguments.count == 2 {
            let external = try fixture(URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath())
            defer { try? fm.removeItem(at: external) }
            try session.schedule(parent: external)
            let copy = try session.resolve()
            try database(copy, create: false)
            try require(try Data(contentsOf: copy.appendingPathComponent("PrivateTasks/file.txt")) == Data("text".utf8))
            let backup = try fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("Floe Mac Agent.backup-") }
            guard let backup else { throw TestFailure.unexpectedResult }
            try database(backup, create: false)
            try session.schedule(parent: base)
            try database(session.resolve(), create: false)
            print("PASS cross-volume move, retained backup and return")
        }
    }
}
