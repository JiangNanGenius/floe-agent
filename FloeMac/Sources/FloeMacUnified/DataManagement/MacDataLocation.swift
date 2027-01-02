// SPDX-License-Identifier: MPL-2.0

import Darwin
import Foundation
import SQLite3

/// Kept outside the movable tree. A pending request is consumed only before
/// the first Agent window in a process, before any of its stores are opened.
final class MacDataLocation: Sendable {
    enum Failure: Error { case unavailable, busy, invalidDestination, project, verification }

    private struct Identity: Codable, Equatable {
        let volume: String
        let inode: UInt64

        init(_ url: URL, directory: Bool = true) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0,
                  info.st_mode & S_IFMT == (directory ? S_IFDIR : S_IFREG),
                  let physical = realpath(url.path, nil) else { throw Failure.unavailable }
            defer { free(physical) }
            guard String(cString: physical) == url.path,
                  let volume = try url.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
            else { throw Failure.unavailable }
            self.volume = volume
            inode = info.st_ino
        }
    }

    private struct Destination: Codable {
        let parent: URL
        let identity: Identity
    }

    private struct Record: Codable {
        let root: URL
        let directory: Identity
        let database: Identity
        var pending: Destination?

        init(_ root: URL) throws {
            self.root = root
            directory = try Identity(root)
            database = try Identity(root.appendingPathComponent("floe.sqlite"), directory: false)
        }

        func verify(at url: URL) throws {
            guard try Identity(url) == directory,
                  try Identity(url.appendingPathComponent("floe.sqlite"), directory: false) == database
            else { throw Failure.unavailable }
        }
    }

    let original: URL
    private let file: URL
    private let lease: Int32
    private var manager: FileManager { .default }

    private let validateLayout: @Sendable (URL) throws -> Void

    init(original: URL, validateLayout: @escaping @Sendable (URL) throws -> Void) throws {
        self.validateLayout = validateLayout
        self.original = original
        let control = original.deletingLastPathComponent()
            .appendingPathComponent(".\(original.lastPathComponent).location", isDirectory: true)
        if mkdir(control.path, 0o700) != 0 && errno != EEXIST { throw Failure.unavailable }
        let fd = open(control.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o7777 == 0o700,
              flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            close(fd)
            throw Failure.busy
        }
        lease = fd
        file = control.appendingPathComponent("location.json")
    }

    deinit { close(lease) }

    private func read() throws -> Record? {
        var info = stat()
        if lstat(file.path, &info) != 0 {
            if errno == ENOENT { return nil }
            throw Failure.unavailable
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_nlink == 1,
              info.st_size < 32768 else { throw Failure.unavailable }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        guard record.root.isFileURL, record.root.lastPathComponent == original.lastPathComponent else {
            throw Failure.unavailable
        }
        return record
    }

    private func save(_ record: Record) throws {
        try JSONEncoder().encode(record).write(to: file, options: .atomic)
    }

    var current: URL { get throws { try read()?.root ?? original } }
    var pending: URL? { get throws { try read()?.pending.map { destination($0.parent) } } }

    /// Reopening Agent in the same process must not consume a new request.
    func checkedCurrent() throws -> URL {
        guard let record = try read() else { return original }
        try record.verify(at: record.root)
        try validateLayout(record.root)
        return record.root
    }

    private func destination(_ parent: URL) -> URL {
        parent.appendingPathComponent(original.lastPathComponent, isDirectory: true)
    }

    private func validate(_ parent: URL, source: URL) throws {
        let target = destination(parent)
        var info = stat()
        guard parent.isFileURL, parent.path != "/", access(parent.path, W_OK | X_OK) == 0,
              lstat(target.path, &info) != 0, errno == ENOENT,
              !overlaps(target, source), !overlaps(target, file) else { throw Failure.invalidDestination }
        // Check actual ancestors too, including case-insensitive filesystem aliases.
        var ancestor = parent
        let identity = try Identity(source)
        let control = file.deletingLastPathComponent()
        while ancestor.path != "/" {
            guard ancestor.path != control.path, try Identity(ancestor) != identity else { throw Failure.invalidDestination }
            ancestor.deleteLastPathComponent()
        }
    }

    private func overlaps(_ a: URL, _ b: URL) -> Bool {
        let lhs = a.path.lowercased() + "/", rhs = b.path.lowercased() + "/"
        return lhs.hasPrefix(rhs) || rhs.hasPrefix(lhs)
    }

    func schedule(parent: URL?, projects: [URL] = []) throws {
        let saved = try read()
        let root = saved?.root ?? original
        try saved?.verify(at: root)
        var record = try Record(root)
        if let parent {
            try validate(parent, source: root)
            guard !projects.contains(where: { overlaps(destination(parent), $0) }) else { throw Failure.project }
            record.pending = try Destination(parent: parent, identity: Identity(parent))
        }
        try save(record)
    }

    /// Crash recovery: a same-volume rename preserves both identities. A
    /// disconnected volume must never result in a fresh, empty database.
    func resolve() throws -> URL {
        guard let record = try read() else { return original }
        if let request = record.pending, !manager.fileExists(atPath: record.root.path) {
            let moved = destination(request.parent)
            try record.verify(at: moved)
            try validateLayout(moved)
            try save(Record(moved))
            return moved
        }
        try record.verify(at: record.root)
        try validateLayout(record.root)
        guard let request = record.pending else { return record.root }
        let source = record.root, target = destination(request.parent)
        guard try Identity(request.parent) == request.identity else { throw Failure.invalidDestination }
        try validate(request.parent, source: source)
        let locks = try manager.contentsOfDirectory(atPath: source.path)
            .filter { $0.hasPrefix(".floe-self-authority-v2-") && $0.hasSuffix(".lock") }
        var descriptors = [Int32]()
        defer { for fd in descriptors { close(fd) } }
        for name in locks {
            let fd = open(source.appendingPathComponent(name).path, O_RDWR | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw Failure.busy }
            descriptors.append(fd)
            guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw Failure.busy }
        }
        try checkDatabase(source, target: target)
        if record.directory.volume == request.identity.volume {
            try renameExclusive(source, target)
            do {
                try record.verify(at: target)
                try validateLayout(target)
                try save(Record(target))
            } catch {
                try renameExclusive(target, source)
                throw error
            }
        } else {
            let staging = request.parent.appendingPathComponent(".floe-move-" + UUID().uuidString, isDirectory: true)
            guard mkdir(staging.path, 0o700) == 0 else { throw Failure.invalidDestination }
            defer { try? manager.removeItem(at: staging) }
            let copy = destination(staging)
            try manager.copyItem(at: source, to: copy)
            try verifyCopy(source, copy)
            try validateLayout(copy)
            try checkDatabase(copy, target: target)
            try record.verify(at: source)
            try renameExclusive(copy, target)
            try save(Record(target))
            let backup = source.deletingLastPathComponent()
                .appendingPathComponent(source.lastPathComponent + ".backup-" + UUID().uuidString)
            try? renameExclusive(source, backup)
        }
        return target
    }

    private func renameExclusive(_ source: URL, _ target: URL) throws {
        guard renamex_np(source.path, target.path, UInt32(RENAME_EXCL)) == 0 else { throw Failure.invalidDestination }
    }

    private func checkDatabase(_ root: URL, target: URL) throws {
        let database = root.appendingPathComponent("floe.sqlite")
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(database.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOFOLLOW, nil) == SQLITE_OK
        else { throw Failure.verification }
        var check: OpaquePointer?
        defer { sqlite3_finalize(check) }
        guard sqlite3_prepare_v2(db, "PRAGMA quick_check", -1, &check, nil) == SQLITE_OK,
              sqlite3_step(check) == SQLITE_ROW, let value = sqlite3_column_text(check, 0),
              String(cString: value) == "ok" else { throw Failure.verification }
        var rows: OpaquePointer?
        defer { sqlite3_finalize(rows) }
        let sql = "SELECT root_bookmark FROM workspaces WHERE length(root_bookmark) > 0"
        guard sqlite3_prepare_v2(db, sql, -1, &rows, nil) == SQLITE_OK else { throw Failure.verification }
        while true {
            let status = sqlite3_step(rows)
            if status == SQLITE_DONE { return }
            guard status == SQLITE_ROW, let bytes = sqlite3_column_blob(rows, 0) else { throw Failure.verification }
            let bookmark = Data(bytes: bytes, count: Int(sqlite3_column_bytes(rows, 0)))
            var stale = false
            if let project = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI, .withoutMounting],
                                      relativeTo: nil, bookmarkDataIsStale: &stale),
               overlaps(target, project.resolvingSymlinksInPath()) { throw Failure.project }
        }
    }

    private func verifyCopy(_ source: URL, _ copy: URL) throws {
        var a = stat(), b = stat()
        guard lstat(source.path, &a) == 0, lstat(copy.path, &b) == 0,
              a.st_mode == b.st_mode, b.st_uid == geteuid() else { throw Failure.verification }
        switch a.st_mode & S_IFMT {
        case S_IFDIR:
            let names = try manager.contentsOfDirectory(atPath: source.path)
            guard try Set(names) == Set(manager.contentsOfDirectory(atPath: copy.path)) else { throw Failure.verification }
            for name in names {
                try verifyCopy(source.appendingPathComponent(name), copy.appendingPathComponent(name))
            }
        case S_IFLNK:
            guard try manager.destinationOfSymbolicLink(atPath: source.path) ==
                    manager.destinationOfSymbolicLink(atPath: copy.path) else { throw Failure.verification }
        case S_IFREG:
            guard a.st_size == b.st_size, manager.contentsEqual(atPath: source.path, andPath: copy.path)
            else { throw Failure.verification }
        default: throw Failure.verification
        }
    }
}
