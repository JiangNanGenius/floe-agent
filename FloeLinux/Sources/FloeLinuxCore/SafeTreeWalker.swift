// SPDX-License-Identifier: MPL-2.0
// Descriptor-anchored bounded traversal for controlled Linux host inputs.
import Foundation
import Crypto
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// A point-in-time observation, not an atomic snapshot or an authority grant.
/// Callers must establish ownership and coordinate directory moves separately.
enum FloeLinuxSafeTreeWalker {
    struct Item {
        let relative: String
        let isDirectory: Bool
        let bytes: Int64
        let digest: Data
    }
    struct Snapshot {
        let isDirectory: Bool
        let items: [Item]
        let fileCount: Int
        let totalBytes: Int64
        let omittedCount: Int
        let omittedCountIsLowerBound: Bool
        let omittedReason: String?
        let directoriesVisited: Int
    }
    struct SummaryOptions {
        let maxEntries: Int
        let maxDepth: Int
        let isCancelled: () -> Bool
        let progress: (Int, Int64) -> Void
    }
    private final class State {
        var items: [Item] = []
        var files = 0
        var total: Int64 = 0
        var pathBytes = 0
        var omitted = 0
        var lowerBound = false
        var reason: String?
        var directories = 0
        func omit(_ why: String, lowerBound: Bool) {
            omitted += 1
            self.lowerBound = self.lowerBound || lowerBound
            if reason == nil { reason = why }
        }
    }
    private static let maximumEntries = 100_000
    private static let maximumDepth = 64
    private static let maximumPathBytes = 4096

    static func scan(_ raw: String, beforeEntryOpen: ((String) -> Void)? = nil,
                     summary: SummaryOptions? = nil) throws -> Snapshot {
        if let summary, summary.maxEntries < 0 || summary.maxDepth < 0 {
            throw FloeLinuxHostError.usage("summary limits must be nonnegative")
        }
        if summary?.isCancelled() == true { throw CancellationError() }
        guard !raw.isEmpty, !raw.utf8.contains(0) else { throw FloeLinuxHostError.usage("invalid digest subject") }
        let absolute = raw.hasPrefix("/") ? raw : FileManager.default.currentDirectoryPath + "/" + raw
        let path = FloeLinuxStateLayout.normalizeLexical(absolute)
        var original = stat()
        guard lstat(path, &original) == 0 else { throw FloeLinuxHostError.usage("digest subject unavailable") }
        let originalKind = original.st_mode & S_IFMT
        guard originalKind == S_IFREG || originalKind == S_IFDIR else {
            throw FloeLinuxHostError.usage("digest subject is not a regular file or directory")
        }
        // The final subject is not followed. Intermediate aliases are resolved
        // first (e.g. macOS /var), then descriptor-walked without symlinks.
        // An uncooperative same-user replacement between checks and open can
        // still expose a device open; this is not an OS sandbox.
        guard let resolved = realpath(path, nil) else { throw FloeLinuxHostError.internalError("cannot resolve digest subject") }
        defer { free(resolved) }
        guard let canonical = String(validatingCString: resolved) else { throw FloeLinuxHostError.usage("digest subject is not UTF-8") }
        let fd = try openCanonical(canonical)
        defer { _ = close(fd) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, sameIdentity(opened, original) else {
            throw FloeLinuxHostError.internalError("digest subject changed before open")
        }
        let kind = opened.st_mode & S_IFMT
        let state = State()
        if kind == S_IFREG {
            guard summary == nil else { throw FloeLinuxHostError.usage("workspace root must be a directory") }
            let result = try hashFile(fd, initial: opened, isCancelled: { false })
            state.items = [Item(relative: "", isDirectory: false, bytes: result.bytes, digest: result.digest)]
            state.total = result.bytes; state.files = 1
        } else if kind == S_IFDIR {
            _ = try walk(fd, prefix: "", depth: 0, state: state, beforeEntryOpen: beforeEntryOpen, summary: summary)
        } else {
            throw FloeLinuxHostError.usage("digest subject is not a regular file or directory")
        }
        if summary?.isCancelled() == true { throw CancellationError() }
        var final = stat()
        guard lstat(path, &final) == 0, sameIdentity(original, final) else {
            throw FloeLinuxHostError.internalError("digest subject path changed during scan")
        }
        return Snapshot(isDirectory: kind == S_IFDIR, items: state.items, fileCount: state.files,
                        totalBytes: state.total, omittedCount: state.omitted,
                        omittedCountIsLowerBound: state.lowerBound, omittedReason: state.reason,
                        directoriesVisited: state.directories)
    }

    private static func openCanonical(_ canonical: String) throws -> Int32 {
        let parts = canonical.split(separator: "/").map(String.init)
        var current = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard current >= 0 else { throw FloeLinuxHostError.internalError("cannot open filesystem root") }
        do {
            for (index, part) in parts.enumerated() {
                let directoryFlag: Int32 = index < parts.count - 1 ? O_DIRECTORY : 0
                let next = openat(current, part, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | directoryFlag)
                guard next >= 0 else { throw FloeLinuxHostError.internalError("digest subject changed or is inaccessible") }
                _ = close(current); current = next
            }
            return current
        } catch { _ = close(current); throw error }
    }

    /// Returns false after a summary file limit, retaining a lower-bound count.
    private static func walk(_ fd: Int32, prefix: String, depth: Int, state: State,
                             beforeEntryOpen: ((String) -> Void)?, summary: SummaryOptions?) throws -> Bool {
        if summary?.isCancelled() == true { throw CancellationError() }
        guard depth <= maximumDepth else { throw FloeLinuxHostError.usage("digest tree exceeds depth limit") }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & S_IFMT == S_IFDIR else { throw FloeLinuxHostError.internalError("digest directory unavailable") }
        let copy = fcntl(fd, F_DUPFD_CLOEXEC, 0)
        guard copy >= 0 else { throw FloeLinuxHostError.internalError("cannot duplicate directory") }
        guard let stream = fdopendir(copy) else { _ = close(copy); throw FloeLinuxHostError.internalError("cannot read digest directory") }
        defer { closedir(stream) }
        state.directories += 1
        var names: [String] = []
        while true {
            if summary?.isCancelled() == true { throw CancellationError() }
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw FloeLinuxHostError.internalError("cannot enumerate digest directory") }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: entry.pointee.d_name)) { String(validatingCString: $0) }
            }
            guard let name else { throw FloeLinuxHostError.usage("digest filename is not UTF-8") }
            if name == "." || name == ".." { continue }
            names.append(name)
            guard names.count <= maximumEntries else { throw FloeLinuxHostError.usage("digest tree exceeds entry limit") }
        }
        names.sort { $0.utf8.lexicographicallyPrecedes($1.utf8) }
        var keepWalking = true
        for name in names {
            if summary?.isCancelled() == true { throw CancellationError() }
            let relative = prefix.isEmpty ? name : prefix + "/" + name
            guard relative.utf8.count <= maximumPathBytes, state.items.count < maximumEntries else {
                throw FloeLinuxHostError.usage("digest tree exceeds path or entry limit")
            }
            let (nextPathBytes, overflow) = state.pathBytes.addingReportingOverflow(relative.utf8.count)
            guard !overflow, nextPathBytes <= 64 * 1_024 * 1_024 else { throw FloeLinuxHostError.usage("digest tree exceeds path byte limit") }
            state.pathBytes = nextPathBytes
            var observed = stat()
            guard fstatat(fd, name, &observed, AT_SYMLINK_NOFOLLOW) == 0 else { throw FloeLinuxHostError.internalError("digest entry disappeared") }
            let kind = observed.st_mode & S_IFMT
            if kind != S_IFREG && kind != S_IFDIR {
                if summary != nil { state.omit("symbolic link or unsupported entry", lowerBound: false); continue }
                throw FloeLinuxHostError.usage("digest tree contains a symlink or unsupported entry")
            }
            if let summary, kind == S_IFDIR, depth >= summary.maxDepth {
                state.omit("maximum depth reached", lowerBound: true); continue
            }
            if let summary, kind == S_IFREG, state.files >= summary.maxEntries {
                state.omit("maximum entry count reached", lowerBound: true); keepWalking = false; break
            }
            beforeEntryOpen?(relative)
            let flags: Int32 = O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK | (kind == S_IFDIR ? O_DIRECTORY : 0)
            let child = openat(fd, name, flags)
            if child < 0 {
                let failure = errno
                if summary != nil && (failure == EACCES || failure == EPERM) {
                    var checked = stat()
                    guard fstatat(fd, name, &checked, AT_SYMLINK_NOFOLLOW) == 0, sameIdentity(observed, checked) else {
                        throw FloeLinuxHostError.internalError("digest entry changed while inaccessible")
                    }
                    state.omit(kind == S_IFDIR ? "unreadable directory" : "unreadable file", lowerBound: kind == S_IFDIR)
                    continue
                }
                throw FloeLinuxHostError.internalError("digest entry changed or is inaccessible")
            }
            do {
                var opened = stat()
                guard fstat(child, &opened) == 0, sameIdentity(observed, opened) else { throw FloeLinuxHostError.internalError("digest entry changed before open") }
                if kind == S_IFDIR {
                    state.items.append(Item(relative: relative, isDirectory: true, bytes: 0, digest: Data()))
                    keepWalking = try walk(child, prefix: relative, depth: depth + 1, state: state, beforeEntryOpen: beforeEntryOpen, summary: summary)
                } else {
                    let result = try hashFile(child, initial: opened, isCancelled: { summary?.isCancelled() == true })
                    state.items.append(Item(relative: relative, isDirectory: false, bytes: result.bytes, digest: result.digest))
                    let (sum, overflow) = state.total.addingReportingOverflow(result.bytes)
                    guard !overflow else { throw FloeLinuxHostError.usage("digest byte count overflow") }
                    state.total = sum; state.files += 1
                    if state.files == 32 || state.files % 1024 == 0 { summary?.progress(state.files, state.total) }
                }
                var finalName = stat()
                guard fstatat(fd, name, &finalName, AT_SYMLINK_NOFOLLOW) == 0, sameIdentity(opened, finalName) else { throw FloeLinuxHostError.internalError("digest entry path changed") }
                _ = close(child)
            } catch { _ = close(child); throw error }
            if !keepWalking { break }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, unchanged(before, after) else { throw FloeLinuxHostError.internalError("digest directory changed during scan") }
        return keepWalking
    }

    private static func hashFile(_ fd: Int32, initial: stat, isCancelled: () -> Bool) throws -> (bytes: Int64, digest: Data) {
        var hash = SHA256(), buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var count: Int64 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            let amount = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
            if amount < 0 { if errno == EINTR { continue }; throw FloeLinuxHostError.internalError("digest file read failed") }
            if amount == 0 { break }
            hash.update(data: Data(buffer.prefix(amount)))
            let (next, overflow) = count.addingReportingOverflow(Int64(amount))
            guard !overflow else { throw FloeLinuxHostError.usage("digest byte count overflow") }
            count = next
        }
        var after = stat()
        guard fstat(fd, &after) == 0, unchanged(initial, after), count == Int64(after.st_size) else {
            throw FloeLinuxHostError.internalError("digest file changed during read")
        }
        return (count, Data(hash.finalize()))
    }

    private static func sameIdentity(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino && (a.st_mode & S_IFMT) == (b.st_mode & S_IFMT)
    }
    private static func unchanged(_ a: stat, _ b: stat) -> Bool {
        guard sameIdentity(a, b), a.st_size == b.st_size else { return false }
        #if canImport(Darwin)
        return a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec && a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec
        #else
        return a.st_mtim.tv_sec == b.st_mtim.tv_sec && a.st_mtim.tv_nsec == b.st_mtim.tv_nsec && a.st_ctim.tv_sec == b.st_ctim.tv_sec && a.st_ctim.tv_nsec == b.st_ctim.tv_nsec
        #endif
    }
}
