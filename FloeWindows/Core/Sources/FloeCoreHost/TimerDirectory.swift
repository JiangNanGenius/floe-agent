// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeToolboxUtilities
#if os(Windows)
import WinSDK
#elseif canImport(Darwin)
import Darwin
#else
import Glibc
#endif

// Only the desktop launcher selects the verified private working directory.
// No directory, filename, archive or clock is accepted on the wire.
final class TimerDirectory {
    enum Failure: Error { case busy, unsafe }
    private let root: URL
    let store: ToolboxTimekeepingStore
    private var lockPath: String { root.appendingPathComponent("owner.lock").path }
    private var statePath: String { root.appendingPathComponent("state.json").path }

    init() throws {
        let base = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        root = base.appendingPathComponent("Timekeeping", isDirectory: true)
        store = ToolboxTimekeepingStore(url: root.appendingPathComponent("state.json"))
        try acquire(base)
        try verify()
    }

    #if os(Windows)
    // The launcher creates the directory with a private ACL. Keep the
    // directory open without FILE_SHARE_DELETE for this lease's lifetime.
    private var directory: HANDLE?
    private var owner: HANDLE?
    deinit {
        if let owner { _ = CloseHandle(owner) }
        if let directory { _ = CloseHandle(directory) }
    }

    private func checked(_ path: String, folder: Bool, lock: Bool = false) throws -> HANDLE {
        let handle = path.withCString(encodedAs: UTF16.self) {
            CreateFileW($0, lock ? DWORD(GENERIC_READ) | DWORD(bitPattern: GENERIC_WRITE) : DWORD(FILE_READ_ATTRIBUTES),
                        lock ? 0 : DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil,
                        lock ? DWORD(OPEN_ALWAYS) : DWORD(OPEN_EXISTING),
                        DWORD(FILE_FLAG_OPEN_REPARSE_POINT) | (folder ? DWORD(FILE_FLAG_BACKUP_SEMANTICS) : 0), nil)
        }
        guard let handle, handle != INVALID_HANDLE_VALUE else {
            if lock && GetLastError() == ERROR_SHARING_VIOLATION { throw Failure.busy }
            throw Failure.unsafe
        }
        var info = BY_HANDLE_FILE_INFORMATION()
        guard GetFileInformationByHandle(handle, &info),
              GetFileType(handle) == FILE_TYPE_DISK,
              info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_REPARSE_POINT) == 0,
              (info.dwFileAttributes & DWORD(FILE_ATTRIBUTE_DIRECTORY) != 0) == folder,
              folder || info.nNumberOfLinks == 1 else {
            _ = CloseHandle(handle)
            throw Failure.unsafe
        }
        return handle
    }

    private func acquire(_ base: URL) throws {
        let parent = try checked(base.path, folder: true)
        defer { _ = CloseHandle(parent) }
        directory = try checked(root.path, folder: true)
        owner = try checked(lockPath, folder: false, lock: true)
    }

    func verify() throws {
        guard owner != nil, directory != nil else { throw Failure.unsafe }
        let attributes = statePath.withCString(encodedAs: UTF16.self) { GetFileAttributesW($0) }
        if attributes == INVALID_FILE_ATTRIBUTES {
            guard GetLastError() == ERROR_FILE_NOT_FOUND else { throw Failure.unsafe }
            return
        }
        let file = try checked(statePath, folder: false)
        _ = CloseHandle(file)
    }
    #else
    // Same cooperative lease as MacSilentClockStore, including inode checks
    // after acquiring the lock and after every access to the Apple store.
    private var fd: Int32 = -1
    private var directory = stat()
    deinit { if fd >= 0 { _ = close(fd) } }

    private func privateDirectory(_ path: String) throws -> stat {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & 0o170000 == 0o040000,
              info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else { throw Failure.unsafe }
        return info
    }

    private func acquire(_ base: URL) throws {
        _ = try privateDirectory(base.path)
        guard mkdir(root.path, 0o700) == 0 || errno == EEXIST else { throw Failure.unsafe }
        directory = try privateDirectory(root.path)
        fd = open(lockPath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard fd >= 0 else { throw Failure.unsafe }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            if errno == EWOULDBLOCK { throw Failure.busy }
            throw Failure.unsafe
        }
    }

    private func safeFile(_ info: stat) -> Bool {
        info.st_mode & 0o170000 == 0o100000 && info.st_uid == geteuid() &&
            info.st_nlink == 1 && info.st_mode & 0o077 == 0
    }

    func verify() throws {
        let current = try privateDirectory(root.path)
        var held = stat(), named = stat(), file = stat()
        guard directory.st_dev == current.st_dev, directory.st_ino == current.st_ino,
              fd >= 0, fstat(fd, &held) == 0, safeFile(held), lstat(lockPath, &named) == 0,
              held.st_dev == named.st_dev, held.st_ino == named.st_ino else { throw Failure.unsafe }
        if lstat(statePath, &file) == 0 {
            guard safeFile(file) else { throw Failure.unsafe }
        } else if errno != ENOENT { throw Failure.unsafe }
    }
    #endif
}
