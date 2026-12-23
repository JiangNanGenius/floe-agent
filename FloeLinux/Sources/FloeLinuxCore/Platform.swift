// SPDX-License-Identifier: MPL-2.0
//
// Thin POSIX layer shared by the Linux host. Darwin and Glibc are the only
// supported targets; both paths implement the same fail-closed semantics.
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#else
#error("FloeLinuxCore supports Darwin and Glibc targets only")
#endif
import Foundation

public enum FloePOSIX {
    /// Human-readable errno text, path-free.
    public static func errorText(_ code: Int32) -> String {
        guard let message = strerror(code) else { return "errno \(code)" }
        return String(cString: message)
    }

    /// Current effective uid of the process.
    public static var effectiveUID: uid_t { geteuid() }

    public struct StatInfo: Sendable, Equatable {
        public var mode: mode_t
        public var uid: uid_t
        public var nlink: nlink_t
        public var size: off_t
        public var isDirectory: Bool
        public var isRegularFile: Bool
        public var isSymbolicLink: Bool
    }

    /// lstat(2) without following the final symlink component.
    public static func lstatPath(_ path: String) -> StatInfo? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return StatInfo(
            mode: info.st_mode,
            uid: info.st_uid,
            nlink: info.st_nlink,
            size: info.st_size,
            isDirectory: (info.st_mode & S_IFMT) == S_IFDIR,
            isRegularFile: (info.st_mode & S_IFMT) == S_IFREG,
            isSymbolicLink: (info.st_mode & S_IFMT) == S_IFLNK
        )
    }

    /// fstat(2) on an already-open descriptor (no path race).
    public static func fstatFD(_ fd: Int32) -> StatInfo? {
        var info = stat()
        guard fstat(fd, &info) == 0 else { return nil }
        return StatInfo(
            mode: info.st_mode,
            uid: info.st_uid,
            nlink: info.st_nlink,
            size: info.st_size,
            isDirectory: (info.st_mode & S_IFMT) == S_IFDIR,
            isRegularFile: (info.st_mode & S_IFMT) == S_IFREG,
            isSymbolicLink: (info.st_mode & S_IFMT) == S_IFLNK
        )
    }

    /// File permission bits (mode & 0o7777) of a path, without following symlinks.
    public static func permissionBits(_ path: String) -> UInt32? {
        guard let info = lstatPath(path) else { return nil }
        return UInt32(info.mode) & 0o7777
    }

    /// fsync(2) a descriptor; returns errno on failure.
    @discardableResult
    public static func fsyncFD(_ fd: Int32) -> Int32 {
        return fsync(fd) == 0 ? 0 : errno
    }

    /// fsync the directory holding `path` by opening it with O_DIRECTORY.
    @discardableResult
    public static func fsyncDirectory(of path: String) -> Int32 {
        let dir = (path as NSString).deletingLastPathComponent
        let fd = open(dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return errno }
        defer { _ = close(fd) }
        return fsyncFD(fd)
    }

    /// open(2) a path with explicit flags, returning (fd, errno).
    public static func openFile(_ path: String, flags: Int32, mode: mode_t = 0) -> (fd: Int32, errno: Int32) {
        let fd = open(path, flags | O_CLOEXEC, mode)
        return fd >= 0 ? (fd, 0) : (-1, errno)
    }

    /// flock(2) on an open descriptor.
    public static func flockFD(_ fd: Int32, operation: Int32) -> Int32 {
        return flock(fd, operation) == 0 ? 0 : errno
    }
}
