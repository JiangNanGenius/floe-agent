// SPDX-License-Identifier: MPL-2.0

import CryptoKit
import Darwin
import Foundation

/// The host is the authority for the binding and application write policy.
/// The directory handle pins that root for the lifetime of a transfer.
public struct DeviceWorkspaceRoot: Sendable {
    public let scope: String
    public let url: URL
    let guardCurrent: @Sendable () async throws -> Void
    let mutate: @Sendable (URL, @Sendable () throws -> Void) throws -> Void
    let release: @Sendable () -> Void

    public init(scope: String, url: URL, guardCurrent: @escaping @Sendable () async throws -> Void,
                mutate: @escaping @Sendable (URL, @Sendable () throws -> Void) throws -> Void = { _, operation in
                    try operation()
                },
                release: @escaping @Sendable () -> Void = {}) {
        self.scope = scope
        self.url = url
        self.guardCurrent = guardCurrent
        self.mutate = mutate
        self.release = release
    }
}

private final class WorkspaceDescriptor: Sendable {
    let number: Int32

    init(_ number: Int32) throws {
        guard number >= 0 else { throw Self.failure() }
        self.number = number
    }

    deinit { close(number) }

    func info() throws -> stat {
        var value = stat()
        guard fstat(number, &value) == 0 else { throw Self.failure() }
        return value
    }

    func hasName(_ name: String) -> Bool {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return buffer.withUnsafeMutableBufferPointer { bytes in
            guard let pointer = bytes.baseAddress, fcntl(number, F_GETPATH, pointer) == 0,
                  let path = String(validatingCString: pointer) else { return false }
            return path.split(separator: "/").last.map(String.init) == name
        }
    }

    static func failure() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}

struct DeviceWorkspaceFileStamp: Sendable, Equatable {
    let device: dev_t
    let inode: ino_t
    let size: Int64
    private let modifiedSeconds: Int
    private let modifiedNanoseconds: Int
    private let changedSeconds: Int
    private let changedNanoseconds: Int

    fileprivate init(_ value: stat) {
        device = value.st_dev
        inode = value.st_ino
        size = value.st_size
        modifiedSeconds = value.st_mtimespec.tv_sec
        modifiedNanoseconds = value.st_mtimespec.tv_nsec
        changedSeconds = value.st_ctimespec.tv_sec
        changedNanoseconds = value.st_ctimespec.tv_nsec
    }
}

final class DeviceWorkspaceDirectory: Sendable {
    /// The lease mutation runs synchronously inside the call; the box only
    /// carries the outcome back through the `@Sendable` closure boundary.
    private final class MutationOutcome<T>: @unchecked Sendable {
        var value: T
        init(_ value: T) { self.value = value }
    }

    struct FileVersion: Sendable, Equatable {
        let stamp: DeviceWorkspaceFileStamp
        let digest: String
    }

    struct Scanned: Sendable {
        let entry: DeviceWorkspaceEntry
        let stamp: DeviceWorkspaceFileStamp?
    }

    final class StagedFile {
        fileprivate let name: String
        fileprivate let root: WorkspaceDescriptor
        private let output: FileHandle
        fileprivate var fileDescriptor: Int32 { output.fileDescriptor }
        private var hasher = SHA256()
        private var size: Int64 = 0

        fileprivate init(root: WorkspaceDescriptor) throws {
            self.root = root
            name = DeviceWorkspacePath.temporaryPrefix + UUID().uuidString
            let number = openat(root.number, name, O_CREAT | O_EXCL | O_NOFOLLOW | O_WRONLY | O_CLOEXEC, 0o600)
            guard number >= 0 else { throw WorkspaceDescriptor.failure() }
            output = FileHandle(fileDescriptor: number, closeOnDealloc: true)
        }

        deinit { _ = unlinkat(root.number, name, 0) }

        func append(_ bytes: Data) throws {
            try output.write(contentsOf: bytes)
            hasher.update(data: bytes)
            size += Int64(bytes.count)
        }

        func seal(size expectedSize: Int64, digest: String) throws {
            guard size == expectedSize, DeviceWorkspaceDigest.hex(hasher.finalize()) == digest else {
                throw DeviceHistorySyncError.invalidResponse
            }
            try output.synchronize()
        }
    }

    let lease: DeviceWorkspaceRoot
    private let descriptor: WorkspaceDescriptor
    private let identity: DeviceWorkspaceFileStamp

    init(_ lease: DeviceWorkspaceRoot) throws {
        do {
            let descriptor = try WorkspaceDescriptor(open(lease.url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
            identity = try DeviceWorkspaceFileStamp(descriptor.info())
            self.descriptor = descriptor
            self.lease = lease
        } catch {
            lease.release()
            throw error
        }
    }

    deinit { lease.release() }

    func validate() async throws {
        try Task.checkCancellation()
        try await lease.guardCurrent()
        try validateVisibleRoot()
    }

    private func validateVisibleRoot() throws {
        var value = stat()
        guard lstat(lease.url.path, &value) == 0, value.st_mode & S_IFMT == S_IFDIR,
              value.st_dev == identity.device, value.st_ino == identity.inode else {
            throw DeviceHistorySyncError.conflict
        }
    }

    func scan() throws -> [Scanned] {
        var files: [Scanned] = []
        var regularBytes: Int64 = 0
        try scan(descriptor, prefix: "", results: &files, regularBytes: &regularBytes)
        return files.sorted { $0.entry.path.utf8.lexicographicallyPrecedes($1.entry.path.utf8) }
    }

    private func scan(_ directory: WorkspaceDescriptor, prefix: String, results: inout [Scanned],
                      regularBytes: inout Int64) throws {
        let duplicate = dup(directory.number)
        guard duplicate >= 0 else { throw WorkspaceDescriptor.failure() }
        guard let entries = fdopendir(duplicate) else {
            let failure = WorkspaceDescriptor.failure()
            close(duplicate)
            throw failure
        }
        defer { closedir(entries) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(entries) else {
                if errno != 0 { throw WorkspaceDescriptor.failure() }
                return
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(validatingCString: $0) }
            }
            guard let name else { continue }
            let path = prefix + name
            guard DeviceWorkspacePath.isSyncable(path), let metadata = try info(in: directory, name: name),
                  metadata.st_dev == identity.device else { continue }
            let type = metadata.st_mode & S_IFMT
            if type == S_IFDIR {
                try Self.checkCount(results.count)
                results.append(.init(entry: .init(directory: path), stamp: nil))
                let child = try openDirectory(name, in: directory)
                try scan(child, prefix: path + "/", results: &results, regularBytes: &regularBytes)
            } else if type == S_IFREG, metadata.st_nlink == 1 {
                try Self.checkCount(results.count)
                let size = metadata.st_size
                guard size <= DeviceWorkspaceManifest.maximumFileBytes,
                      size <= DeviceWorkspaceManifest.maximumTotalBytes - regularBytes else {
                    throw DeviceHistorySyncError.tooLarge
                }
                let file = try openFile(name, in: directory)
                guard let file else { throw DeviceHistorySyncError.conflict }
                let version = try fileVersion(file)
                guard version.stamp == DeviceWorkspaceFileStamp(metadata) else { throw DeviceHistorySyncError.conflict }
                regularBytes += size
                results.append(.init(entry: .init(file: path, size: size, digest: version.digest), stamp: version.stamp))
            }
        }
    }

    private static func checkCount(_ count: Int) throws {
        guard count < DeviceWorkspaceManifest.maximumEntries else { throw DeviceHistorySyncError.tooLarge }
    }

    func read(_ item: Scanned, offset: Int64, count: Int) throws -> Data {
        let file = try file(at: item.entry.path)
        guard let file, let stamp = item.stamp, try file.info().matches(stamp) else {
            throw DeviceHistorySyncError.conflict
        }
        let bytes = try read(file, offset: offset, count: count)
        guard bytes.count == count, try file.info().matches(stamp) else { throw DeviceHistorySyncError.conflict }
        return bytes
    }

    func version(at path: String) throws -> FileVersion? {
        guard let file = try file(at: path) else { return nil }
        return try fileVersion(file)
    }

    func matches(_ item: Scanned) throws -> Bool {
        guard let expected = item.stamp, let file = try file(at: item.entry.path) else { return false }
        return try file.info().matches(expected)
    }

    func stage() throws -> StagedFile {
        try validateVisibleRoot()
        return try StagedFile(root: descriptor)
    }

    func createDirectory(at path: String) throws {
        try lease.mutate(lease.url.appending(path: path)) {
            try self.validateVisibleRoot()
            try Task.checkCancellation()
            _ = try self.parent(of: path + "/.", create: true)
        }
    }

    func commit(_ staged: StagedFile, path: String, replacing expected: FileVersion?) throws {
        let source = staged.root
        let temporaryName = staged.name
        let temporaryDescriptor = staged.fileDescriptor
        try lease.mutate(lease.url.appending(path: path)) {
            try self.validateVisibleRoot()
            try Task.checkCancellation()
            guard let (parent, name) = try self.parent(of: path, create: true) else {
                throw DeviceHistorySyncError.conflict
            }
            let existing = try self.info(in: parent, name: name)
            if let expected {
                guard let existing, let file = try self.openFile(name, in: parent),
                      try file.info().matches(expected.stamp) else { throw DeviceHistorySyncError.conflict }
                guard fchmod(temporaryDescriptor, existing.st_mode & 0o777) == 0 else {
                    throw WorkspaceDescriptor.failure()
                }
                guard renameat(source.number, temporaryName, parent.number, name) == 0 else {
                    throw WorkspaceDescriptor.failure()
                }
            } else {
                guard existing == nil else { throw DeviceHistorySyncError.conflict }
                guard renameatx_np(source.number, temporaryName, parent.number, name, UInt32(RENAME_EXCL)) == 0 else {
                    if errno == EEXIST { throw DeviceHistorySyncError.conflict }
                    throw WorkspaceDescriptor.failure()
                }
            }
        }
    }

    func conflictPath(for entry: DeviceWorkspaceEntry) -> String {
        let digest = entry.digest ?? DeviceWorkspaceDigest.hex(SHA256.hash(data: Data(entry.path.utf8)))
        return DeviceWorkspacePath.conflicts + "/" + digest + "/" + entry.path
    }

    enum RemovalOutcome: Sendable, Equatable {
        /// The exact baseline file was removed.
        case removed
        /// The path could not be proven to be the exact confirmed baseline,
        /// or the binding rejected the mutation. The local file (if any) is
        /// kept.
        case preserved
    }

    enum RelocationOutcome: Sendable, Equatable {
        /// The baseline file was moved to the destination path.
        case moved
        /// The destination already held identical bytes; the source spelling
        /// was removed instead.
        /// The source, destination, or binding was not an exact safe case.
        /// Nothing was changed.
        case preserved
    }

    /// A source file proven (outside the mutation) to be the exact confirmed
    /// baseline identity. The stamp pins dev/inode/timestamps so the guarded
    /// mutation can prove it is collapsing the same file it verified.
    private struct VerifiedSource {
        let path: String
        let version: FileVersion
    }

    /// Removes the confirmed baseline file. `pathHint` (the exact spelling
    /// recorded when both sides confirmed the entry) is tried first; the
    /// comparison-key scan only covers entries confirmed before paths were
    /// recorded or re-spelled locally. Anything that cannot be proven to be
    /// the exact baseline identity is preserved, never deleted.
    @discardableResult
    func remove(locatingKey key: String, digest: String, pathHint: String?) throws -> RemovalOutcome {
        try validateVisibleRoot()
        guard let target = try resolve(key: key, digest: digest, pathHint: pathHint) else { return .preserved }
        let outcome = MutationOutcome<RemovalOutcome>(.preserved)
        try lease.mutate(lease.url.appending(path: target.path)) {
            try self.validateVisibleRoot()
            try Task.checkCancellation()
            guard let (parent, name) = try self.parent(of: target.path, create: false),
                  let file = try self.openFile(name, in: parent),
                  try file.info().matches(target.version.stamp) else { return }
            guard unlinkat(parent.number, name, 0) == 0 else {
                throw WorkspaceDescriptor.failure()
            }
            outcome.value = .removed
        }
        return outcome.value
    }

    /// Move an unchanged shared file to the workspace's visible recovery
    /// folder. Both parent paths are opened under the pinned root.
    func trash(locatingKey key: String, digest: String, pathHint: String?) throws -> RemovalOutcome {
        try validateVisibleRoot()
        guard let target = try resolve(key: key, digest: digest, pathHint: pathHint) else { return .preserved }
        let destination = "\(DeviceWorkspacePath.conflicts)/Removed/\(UUID().uuidString)/\(target.path)"
        return try relocate(target, to: destination) ? .removed : .preserved
    }

    func move(locatingKey key: String, digest: String, pathHint: String?, to destination: String) throws -> RelocationOutcome {
        try validateVisibleRoot()
        guard DeviceWorkspacePath.isSyncable(destination) else { throw DeviceHistorySyncError.invalidResponse }
        guard let target = try resolve(key: key, digest: digest, pathHint: pathHint) else { return .preserved }
        return try relocate(target, to: destination) ? .moved : .preserved
    }

    private func relocate(_ target: VerifiedSource, to destination: String) throws -> Bool {
        let outcome = MutationOutcome(false)
        try lease.mutate(lease.url.appending(path: target.path)) {
            try self.lease.mutate(self.lease.url.appending(path: destination)) {
                try self.validateVisibleRoot()
                try Task.checkCancellation()
                guard let (sourceParent, sourceName) = try self.parent(of: target.path, create: false),
                      let (targetParent, targetName) = try self.parent(of: destination, create: true),
                      let source = try self.openFile(sourceName, in: sourceParent),
                      try source.info().matches(target.version.stamp),
                      let onDisk = try self.info(in: sourceParent, name: sourceName),
                      onDisk.matches(target.version.stamp) else { return }
                if renameatx_np(sourceParent.number, sourceName, targetParent.number, targetName, UInt32(RENAME_EXCL)) == 0 {
                    outcome.value = true
                } else if errno != EEXIST {
                    throw WorkspaceDescriptor.failure()
                }
            }
        }
        return outcome.value
    }

    /// Proves a baseline identity before its mutation is leased. The path
    /// hint gives the exact spelling without a tree walk; the key scan is
    /// the fallback for legacy baselines.
    private func resolve(key: String, digest: String, pathHint: String?) throws -> VerifiedSource? {
        if let pathHint, DeviceWorkspacePath.isSyncable(pathHint),
           DeviceWorkspacePath.comparisonKey(pathHint) == key,
           let version = try version(at: pathHint), version.digest == digest {
            return VerifiedSource(path: pathHint, version: version)
        }
        return try locate(key: key, digest: digest).map {
            VerifiedSource(path: $0.path, version: $0.version)
        }
    }

    private struct LocatedFile {
        let path: String
        let version: FileVersion
    }

    /// Walks names only (content is hashed solely for the exact key match)
    /// to find the file carrying `key`. Returns nil when absent or ambiguous
    /// so callers converge only on an exact, unique, verified identity.
    /// Each level opens an independent descriptor so repeated tombstone
    /// lookups never share a directory read offset with the lease root.
    private func locate(key: String, digest: String) throws -> LocatedFile? {
        try locate(in: descriptor, prefix: "", key: key, digest: digest)
    }

    private func locate(in directory: WorkspaceDescriptor, prefix: String,
                        key: String, digest: String) throws -> LocatedFile? {
        let number = openat(directory.number, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard number >= 0 else { throw WorkspaceDescriptor.failure() }
        guard let entries = fdopendir(number) else {
            let failure = WorkspaceDescriptor.failure()
            close(number)
            throw failure
        }
        defer { closedir(entries) }
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(entries) else {
                if errno != 0 { throw WorkspaceDescriptor.failure() }
                return nil
            }
            let name = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(validatingCString: $0) }
            }
            guard let name else { continue }
            let path = prefix + name
            guard DeviceWorkspacePath.isSyncable(path), let metadata = try info(in: directory, name: name),
                  metadata.st_dev == identity.device else { continue }
            let type = metadata.st_mode & S_IFMT
            if type == S_IFDIR {
                let child = try openDirectory(name, in: directory)
                if let found = try locate(in: child, prefix: path + "/", key: key, digest: digest) {
                    return found
                }
            } else if type == S_IFREG, metadata.st_nlink == 1,
                      DeviceWorkspacePath.comparisonKey(path) == key {
                guard let file = try openFile(name, in: directory) else { return nil }
                let version = try fileVersion(file)
                guard version.digest == digest else { continue }
                return LocatedFile(path: path, version: version)
            }
        }
    }

    private func file(at path: String) throws -> WorkspaceDescriptor? {
        guard let (parent, name) = try parent(of: path, create: false) else { return nil }
        return try openFile(name, in: parent)
    }

    private func parent(of path: String, create: Bool) throws -> (WorkspaceDescriptor, String)? {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { throw DeviceHistorySyncError.invalidResponse }
        var current = descriptor
        for component in parts.dropLast() {
            if try info(in: current, name: component) == nil {
                guard create else { return nil }
                guard mkdirat(current.number, component, 0o755) == 0 || errno == EEXIST else {
                    throw WorkspaceDescriptor.failure()
                }
            }
            current = try openDirectory(component, in: current)
        }
        return (current, name)
    }

    private func openDirectory(_ name: String, in parent: WorkspaceDescriptor) throws -> WorkspaceDescriptor {
        guard let metadata = try info(in: parent, name: name),
              metadata.st_mode & S_IFMT == S_IFDIR, metadata.st_dev == identity.device else {
            throw DeviceHistorySyncError.conflict
        }
        let child = try WorkspaceDescriptor(openat(parent.number, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        let opened = try child.info()
        guard opened.st_dev == identity.device, opened.st_ino == metadata.st_ino, child.hasName(name) else {
            throw DeviceHistorySyncError.conflict
        }
        return child
    }

    private func openFile(_ name: String, in parent: WorkspaceDescriptor) throws -> WorkspaceDescriptor? {
        guard let metadata = try info(in: parent, name: name) else { return nil }
        guard metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1,
              metadata.st_dev == identity.device else { throw DeviceHistorySyncError.conflict }
        let file = try WorkspaceDescriptor(openat(parent.number, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        let opened = try file.info()
        guard opened.matches(DeviceWorkspaceFileStamp(metadata)), opened.st_mode & S_IFMT == S_IFREG,
              opened.st_nlink == 1, file.hasName(name) else { throw DeviceHistorySyncError.conflict }
        return file
    }

    private func info(in directory: WorkspaceDescriptor, name: String) throws -> stat? {
        var value = stat()
        if fstatat(directory.number, name, &value, AT_SYMLINK_NOFOLLOW) == 0 { return value }
        if errno == ENOENT { return nil }
        throw WorkspaceDescriptor.failure()
    }

    private func fileVersion(_ file: WorkspaceDescriptor) throws -> FileVersion {
        let stamp = try DeviceWorkspaceFileStamp(file.info())
        guard stamp.size <= DeviceWorkspaceManifest.maximumFileBytes else { throw DeviceHistorySyncError.conflict }
        var hasher = SHA256()
        var offset: Int64 = 0
        while offset < stamp.size {
            try Task.checkCancellation()
            let count = Int(min(1 << 20, stamp.size - offset))
            let bytes = try read(file, offset: offset, count: count)
            guard !bytes.isEmpty else { throw DeviceHistorySyncError.conflict }
            hasher.update(data: bytes)
            offset += Int64(bytes.count)
        }
        guard try file.info().matches(stamp) else { throw DeviceHistorySyncError.conflict }
        return FileVersion(stamp: stamp, digest: DeviceWorkspaceDigest.hex(hasher.finalize()))
    }

    private func read(_ file: WorkspaceDescriptor, offset: Int64, count: Int) throws -> Data {
        var data = Data(count: count)
        let length = try data.withUnsafeMutableBytes { buffer in
            let length = pread(file.number, buffer.baseAddress, count, offset)
            guard length >= 0 else { throw WorkspaceDescriptor.failure() }
            return length
        }
        data.count = length
        return data
    }
}

private extension stat {
    func matches(_ stamp: DeviceWorkspaceFileStamp) -> Bool {
        DeviceWorkspaceFileStamp(self) == stamp
    }
}

extension DeviceWorkspaceRoot {
    /// Consume this lease once. Read only the requested regular file through
    /// the same no-follow descriptors and policy as workspace transfers.
    public func taskFile(_ path: String) async throws -> Data {
        let directory = try DeviceWorkspaceDirectory(self)
        return try await directory.taskFile(path)
    }
}

extension DeviceWorkspaceDirectory {
    fileprivate func taskFile(_ path: String) async throws -> Data {
        try await validate()
        guard DeviceWorkspacePath.isSyncable(path), !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }),
              let file = try file(at: path) else { throw DeviceHistorySyncError.notShared }
        let stamp = try DeviceWorkspaceFileStamp(file.info())
        guard (0...32 * 1024 * 1024).contains(stamp.size) else { throw DeviceHistorySyncError.tooLarge }
        var bytes = Data()
        while bytes.count < stamp.size {
            try Task.checkCancellation()
            let part = try read(file, offset: Int64(bytes.count), count: min(393216, Int(stamp.size) - bytes.count))
            guard !part.isEmpty else { throw DeviceHistorySyncError.conflict }
            bytes.append(part)
        }
        try await validate()
        guard try file.info().matches(stamp), let current = try self.file(at: path),
              try current.info().matches(stamp) else { throw DeviceHistorySyncError.conflict }
        return bytes
    }
}

extension DeviceWorkspaceDirectory {
    private func followFolder(_ path: String) throws -> WorkspaceDescriptor {
        guard DeviceFollowPlan.permitsFolder(path) else { throw DeviceHistorySyncError.notShared }
        var current = descriptor
        if path != "." {
            for name in path.split(separator: "/") { current = try openDirectory(String(name), in: current) }
        }
        return current
    }

    func followBinding(_ folder: String) throws -> String {
        let info = try followFolder(folder).info()
        return deviceDigest(Data("\(lease.scope)\0\(info.st_dev):\(info.st_ino)".utf8))
    }

    func followInputs(_ folder: String, binding: String) async throws -> [DeviceFollowDraft.Input] {
        let parent = try followFolder(folder)
        let before = try DeviceWorkspaceFileStamp(parent.info())
        guard try followBinding(folder) == binding,
              deviceDigest(Data("\(lease.scope)\0\(before.device):\(before.inode)".utf8)) == binding
        else { throw DeviceHistorySyncError.conflict }
        let fd = dup(parent.number)
        guard fd >= 0 else { throw WorkspaceDescriptor.failure() }
        guard let entries = fdopendir(fd) else {
            let error = WorkspaceDescriptor.failure()
            close(fd)
            throw error
        }
        defer { closedir(entries) }
        var rows: [DeviceFollowDraft.Input] = []
        var seen = 0, total: Int64 = 0
        var stamps: [(String, DeviceWorkspaceFileStamp)] = []
        while true {
            try Task.checkCancellation()
            errno = 0
            guard let item = readdir(entries) else {
                if errno != 0 { throw WorkspaceDescriptor.failure() }
                break
            }
            seen += 1
            guard seen <= 4096 else { throw DeviceHistorySyncError.tooLarge }
            let raw = withUnsafePointer(to: &item.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 256) { String(validatingCString: $0) }
            }
            guard let name = raw, DeviceFollowDraft.accepts(name) else { continue }
            let path = folder == "." ? name : folder + "/" + name
            guard DeviceTaskProject.permitsFilePath(path), let metadata = try info(in: parent, name: name),
                  metadata.st_mode & S_IFMT == S_IFREG, metadata.st_nlink == 1, metadata.st_dev == identity.device else { continue }
            let stamp = DeviceWorkspaceFileStamp(metadata)
            total += stamp.size
            guard rows.count < 64, (0...262144).contains(stamp.size), total <= 2 * 1024 * 1024
            else { throw DeviceHistorySyncError.tooLarge }
            try await validate()
            guard try followBinding(folder) == binding,
                  let file = try openFile(name, in: parent), try file.info().matches(stamp)
            else { throw DeviceHistorySyncError.conflict }
            let bytes = try read(file, offset: 0, count: Int(stamp.size))
            guard bytes.count == stamp.size, try file.info().matches(stamp),
                  let text = String(data: bytes, encoding: .utf8), !text.utf8.contains(0)
            else { throw DeviceHistorySyncError.invalidResponse }
            rows.append(.init(name: name, text: text))
            stamps.append((name, stamp))
        }
        try await validate()
        guard try followBinding(folder) == binding, try parent.info().matches(before) else { throw DeviceHistorySyncError.conflict }
        for (name, stamp) in stamps {
            guard let info = try info(in: parent, name: name), info.matches(stamp) else { throw DeviceHistorySyncError.conflict }
        }
        return rows.sorted { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }
    }
}
