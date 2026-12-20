// SPDX-License-Identifier: MPL-2.0
//
// MacProjectRecoveryStore — descriptor-pinned write journal, content-addressed
// blob store and root-identity guard backing Mac file undo and project
// versions.
//
// Safety invariants:
//   * Every workspace path is standardized, checked against the shared secret
//     denylist, and opened component-by-component with
//     `openat(O_DIRECTORY | O_NOFOLLOW)` from the physical workspace root.
//     Regular files are opened `O_NOFOLLOW`, verified `st_nlink == 1` and
//     re-checked with `F_GETPATH` containment.
//   * The store binds `WorkspaceRecord.id` AND the physical root's
//     `(st_dev, st_ino)` in `identity.json`. A rebound bookmark or replaced
//     root directory fails closed with `.workspaceRebound`.
//   * Before an existing file is exchanged, its exact pre-write bytes are
//     persisted into the content-addressed blob store (write-ahead capture).
//     Only after the exchange commits and verifies is the post-write state
//     appended to the run's journal.
//   * The store lives under the app-owned Application Support container (or an
//     injected test root), never inside the user's project tree.

import Foundation
import Darwin
import FloeCore
import FloeMacBridgeProtocol

// MARK: - Active editor registry

/// Thread-safe registry of files currently open in a workspace text or Office
/// editor. Checked both when planning an undo and again inside the pinned
/// commit section, preventing a restore from racing an open buffer.
public final class MacWorkspaceEditorRegistry: @unchecked Sendable {
    public static let shared = MacWorkspaceEditorRegistry()

    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    public init() {}

    private static func key(_ url: URL) -> String {
        canonical(url.path)
    }

    private static func canonical(_ path: String) -> String {
        if let physical = MacProjectRecoveryStore.physicalPath(path) { return physical }
        // The leaf may have just been removed; canonicalize its parent too.
        let parent = (path as NSString).deletingLastPathComponent
        let leaf = (path as NSString).lastPathComponent
        if let physicalParent = MacProjectRecoveryStore.physicalPath(parent) {
            return physicalParent + "/" + leaf
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    public func didOpen(_ url: URL) {
        let path = Self.key(url)
        lock.lock()
        counts[path, default: 0] += 1
        lock.unlock()
    }

    public func didClose(_ url: URL) {
        let path = Self.key(url)
        lock.lock()
        if let count = counts[path] {
            if count <= 1 { counts.removeValue(forKey: path) }
            else { counts[path] = count - 1 }
        }
        lock.unlock()
    }

    public func contains(_ url: URL) -> Bool {
        let path = Self.key(url)
        lock.lock()
        defer { lock.unlock() }
        return (counts[path] ?? 0) > 0
    }

    public func containsPhysicalPath(_ physicalPath: String) -> Bool {
        let key = Self.canonical(physicalPath)
        lock.lock()
        defer { lock.unlock() }
        return (counts[key] ?? 0) > 0
    }
}

// MARK: - Pinned filesystem primitives

/// Physical workspace root pinned by device/inode.
public struct MacRecoveryWorkspaceRoot: Sendable, Equatable {
    public let physicalPath: String
    public let identity: MacRecoveryFileIdentity

    public init(url: URL) throws {
        guard let physical = MacProjectRecoveryStore.physicalPath(url.path) else {
            throw MacRecoveryError.storeUnavailable("workspace root does not resolve")
        }
        let home = MacProjectRecoveryStore.physicalPath(NSHomeDirectory())
        guard physical != "/", physical != home else {
            throw MacRecoveryError.destinationInvalid("root or home directory cannot be a workspace")
        }
        guard !BridgeAbsoluteFileRead.isSecretPath(physical) else {
            throw MacRecoveryError.secretPath(url.lastPathComponent)
        }
        let fd = try MacRecoveryFS.openPinnedDirectory(physicalPath: physical)
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw MacRecoveryError.notRegularFile(url.lastPathComponent)
        }
        physicalPath = physical
        identity = MacRecoveryFileIdentity(info)
    }
}

struct MacRecoveryPin {
    var parentFD: Int32
    var name: String
    var parentPhysicalPath: String
}

enum MacRecoveryFS {
    static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC

    static func isAmbiguousScalar(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        return category == .control || category == .format || CharacterSet.illegalCharacters.contains(scalar)
    }

    /// Standardizes a workspace-relative path without ever touching the
    /// filesystem; rejects absolute/tilde/trailing-slash paths, `..`, `.`,
    /// invisible/bidi scalars, over-long paths and sensitive names.
    static func standardizedRelativePath(_ path: String, allowRoot: Bool = false) throws -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard path == trimmed, !path.split(separator: "/").contains("..") else {
            throw MacRecoveryError.pathEscapesWorkspace(path)
        }
        guard !trimmed.isEmpty else { throw MacRecoveryError.invalidArguments("path must not be empty") }
        for scalar in trimmed.unicodeScalars where isAmbiguousScalar(scalar) {
            throw MacRecoveryError.invalidArguments("path contains invisible or direction-ambiguous characters")
        }
        guard !trimmed.hasPrefix("/"), !trimmed.hasPrefix("~") else {
            throw MacRecoveryError.pathEscapesWorkspace(path)
        }
        guard !trimmed.hasSuffix("/") else {
            throw MacRecoveryError.invalidArguments("trailing slash is not allowed")
        }
        if trimmed == "." {
            if allowRoot { return "." }
            throw MacRecoveryError.invalidArguments("path must name an item inside the workspace")
        }
        let standardized = (trimmed as NSString).standardizingPath
        var components: [String] = []
        for component in standardized.split(separator: "/", omittingEmptySubsequences: true) {
            let name = String(component)
            guard name != ".", name != ".." else { throw MacRecoveryError.pathEscapesWorkspace(path) }
            components.append(name)
        }
        let relative = components.joined(separator: "/")
        guard !relative.isEmpty else {
            if allowRoot { return "." }
            throw MacRecoveryError.invalidArguments("path must name an item inside the workspace")
        }
        guard relative.utf8.count <= BridgeAbsoluteFileRead.maximumPathBytes else {
            throw MacRecoveryError.invalidArguments("path is too long")
        }
        if BridgeAbsoluteFileRead.isSecretPath("/" + relative) {
            throw MacRecoveryError.secretPath(relative)
        }
        return relative
    }

    /// Opens a directory by walking from `/` one `O_NOFOLLOW` component at a
    /// time and verifying `(st_dev, st_ino)` against the canonical path at
    /// each step. Caller owns the returned descriptor.
    @discardableResult
    static func openPinnedDirectory(physicalPath: String, expected: MacRecoveryFileIdentity? = nil, create: Bool = false) throws -> Int32 {
        var descriptor = Darwin.open("/", directoryFlags)
        guard descriptor >= 0 else { throw MacRecoveryError.pathEscapesWorkspace("/") }
        var current = ""
        for component in physicalPath.split(separator: "/") {
            let name = String(component)
            var child = openat(descriptor, name, directoryFlags)
            if create, child < 0, errno == ENOENT,
               mkdirat(descriptor, name, 0o700) == 0 || errno == EEXIST {
                child = openat(descriptor, name, directoryFlags)
            }
            Darwin.close(descriptor)
            guard child >= 0 else { throw MacRecoveryError.notFound(name) }
            descriptor = child
            current += "/" + name
            var expectedInfo = stat(), pinned = stat()
            guard stat(current, &expectedInfo) == 0, fstat(descriptor, &pinned) == 0,
                  expectedInfo.st_dev == pinned.st_dev, expectedInfo.st_ino == pinned.st_ino,
                  (pinned.st_mode & S_IFMT) == S_IFDIR else {
                Darwin.close(descriptor)
                throw MacRecoveryError.pathEscapesWorkspace(current)
            }
        }
        if let expected {
            var pinned = stat()
            guard fstat(descriptor, &pinned) == 0,
                  UInt64(pinned.st_dev) == expected.device, UInt64(pinned.st_ino) == expected.inode else {
                Darwin.close(descriptor)
                throw MacRecoveryError.workspaceRebound
            }
        }
        return descriptor
    }

    /// Opens `relative` under `root`, creating missing intermediate
    /// directories (`mkdirat`) when `createMissing` is true, and runs `body`
    /// with the pinned leaf descriptor. Caller never closes the descriptor.
    static func withPinnedItem<T>(
        root: MacRecoveryWorkspaceRoot,
        relative: String,
        createMissing: Bool = false,
        directoryMode: mode_t = 0o700,
        _ body: (Int32, MacRecoveryFileIdentity) throws -> T
    ) throws -> T {
        let fd = try openPinnedItem(root: root, relative: relative, createMissing: createMissing, directoryMode: directoryMode)
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw MacRecoveryError.notFound(relative) }
        return try body(fd, MacRecoveryFileIdentity(info))
    }

    static func openPinnedItem(
        root: MacRecoveryWorkspaceRoot,
        relative: String,
        createMissing: Bool = false,
        directoryMode: mode_t = 0o700
    ) throws -> Int32 {
        let standardized = try standardizedRelativePath(relative, allowRoot: true)
        if standardized == "." {
            return try openPinnedDirectory(physicalPath: root.physicalPath, expected: root.identity)
        }
        var descriptor = try openPinnedDirectory(physicalPath: root.physicalPath, expected: root.identity)
        var current = root.physicalPath
        let components = standardized.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            let isLeaf = index == components.count - 1
            if isLeaf && !createMissing {
                let child = openat(descriptor, component, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                Darwin.close(descriptor)
                guard child >= 0 else {
                    if errno == ENOENT { throw MacRecoveryError.notFound(standardized) }
                    if errno == ELOOP { throw MacRecoveryError.symlinkOrLink(standardized) }
                    throw MacRecoveryError.locked(standardized)
                }
                return child
            }
            var info = stat()
            if fstatat(descriptor, component, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT, createMissing else {
                    Darwin.close(descriptor)
                    throw MacRecoveryError.notFound(standardized)
                }
                guard mkdirat(descriptor, component, directoryMode) == 0 || errno == EEXIST else {
                    Darwin.close(descriptor)
                    throw MacRecoveryError.storeUnavailable("could not create directory \(component)")
                }
            }
            let child = openat(descriptor, component, directoryFlags)
            Darwin.close(descriptor)
            guard child >= 0 else { throw MacRecoveryError.symlinkOrLink(standardized) }
            descriptor = child
            current += "/" + component
            var expectedInfo = stat(), pinned = stat()
            guard stat(current, &expectedInfo) == 0, fstat(descriptor, &pinned) == 0,
                  expectedInfo.st_dev == pinned.st_dev, expectedInfo.st_ino == pinned.st_ino else {
                Darwin.close(descriptor)
                throw MacRecoveryError.pathEscapesWorkspace(standardized)
            }
        }
        return descriptor
    }

    static func withPinnedTarget<T>(
        root: MacRecoveryWorkspaceRoot,
        relative: String,
        _ body: (MacRecoveryPin) throws -> T
    ) throws -> T {
        let standardized = try standardizedRelativePath(relative)
        let components = standardized.split(separator: "/").map(String.init)
        let parentRelative = components.dropLast().joined(separator: "/")
        let parentPhysical = components.count == 1
            ? root.physicalPath
            : root.physicalPath + "/" + parentRelative
        var descriptor = try openPinnedDirectory(physicalPath: root.physicalPath, expected: root.identity)
        var current = root.physicalPath
        for component in components.dropLast() {
            let child = openat(descriptor, component, directoryFlags)
            Darwin.close(descriptor)
            guard child >= 0 else {
                if errno == ENOENT { throw MacRecoveryError.notFound(parentRelative) }
                throw MacRecoveryError.symlinkOrLink(parentRelative)
            }
            descriptor = child
            current += "/" + component
            var expectedInfo = stat(), pinned = stat()
            guard stat(current, &expectedInfo) == 0, fstat(descriptor, &pinned) == 0,
                  expectedInfo.st_dev == pinned.st_dev, expectedInfo.st_ino == pinned.st_ino else {
                Darwin.close(descriptor)
                throw MacRecoveryError.pathEscapesWorkspace(current)
            }
        }
        defer { Darwin.close(descriptor) }
        return try body(MacRecoveryPin(parentFD: descriptor, name: components.last!, parentPhysicalPath: parentPhysical))
    }

    static func readAll(_ descriptor: Int32, limit: Int) throws -> Data {
        var output = Data()
        var offset: off_t = 0
        var buffer = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = buffer.withUnsafeMutableBytes { raw in
                Darwin.pread(descriptor, raw.baseAddress!, raw.count, offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw CocoaError(.fileReadUnknown) }
            if count == 0 { break }
            output.append(contentsOf: buffer[0..<count])
            offset += off_t(count)
            guard output.count <= limit else { throw MacRecoveryError.tooLarge(limit: limit) }
        }
        return output
    }

    static func writeAll(_ descriptor: Int32, data: Data) throws {
        var offset = 0
        let bytes = [UInt8](data)
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { raw in
                Darwin.pwrite(descriptor, raw.baseAddress!, raw.count, off_t(offset))
            }
            if written < 0 && errno == EINTR { continue }
            guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
            offset += written
        }
    }

    static func matches(_ expected: stat, named name: String, in parent: Int32, type: mode_t = S_IFREG) -> Bool {
        var actual = stat()
        return fstatat(parent, name, &actual, AT_SYMLINK_NOFOLLOW) == 0
            && actual.st_dev == expected.st_dev && actual.st_ino == expected.st_ino
            && (type == S_IFDIR || actual.st_nlink == 1) && (actual.st_mode & S_IFMT) == type
    }

    /// True when `path` equals `root` or is a descendant of `root`.
    static func isContained(_ path: String, in root: String) -> Bool {
        guard path.hasPrefix(root) else { return false }
        return path.count == root.count || path.hasPrefix(root + "/")
    }

    static func directoryEntries(_ dirFD: Int32) -> [String] {
        let stream = fdopendir(dup(dirFD))
        guard let stream else { return [] }
        defer { closedir(stream) }
        var names: [String] = []
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.append(name) }
        }
        return names.sorted()
    }

    /// Writes `data` to a private temp sibling inside `directoryFD`, fsyncs,
    /// verifies identity and atomically renames over `name`. `rename(2)`
    /// replaces the directory entry itself and never follows a leaf symlink.
    static func atomicWritePrivate(_ data: Data, directoryFD: Int32, name: String) throws {
        let temp = ".tmp-\(UUID().uuidString)"
        let fd = openat(directoryFD, temp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw MacRecoveryError.storeUnavailable("staging file could not be created") }
        var staged = stat()
        guard fstat(fd, &staged) == 0 else {
            Darwin.close(fd)
            unlinkat(directoryFD, temp, 0)
            throw MacRecoveryError.storeUnavailable("staging file could not be inspected")
        }
        defer {
            if matches(staged, named: temp, in: directoryFD) { unlinkat(directoryFD, temp, 0) }
            Darwin.close(fd)
        }
        try writeAll(fd, data: data)
        guard fsync(fd) == 0, try readAll(fd, limit: data.count) == data else {
            throw MacRecoveryError.storeUnavailable("staging file verification failed")
        }
        var existing = stat()
        if fstatat(directoryFD, name, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
            guard (existing.st_mode & S_IFMT) == S_IFREG, existing.st_nlink == 1 else {
                throw MacRecoveryError.corruptBlob(name)
            }
        }
        guard renameat(directoryFD, temp, directoryFD, name) == 0, fsync(directoryFD) == 0 else {
            throw MacRecoveryError.storeUnavailable("atomic rename failed: errno \(errno)")
        }
    }

    /// Publishes an already-written staged file under `targetName` without
    /// ever replacing an existing entry (`RENAME_EXCL`, hard-link fallback).
    static func publishExclusive(parentFD: Int32, stagedName: String, targetName: String) throws {
        var result = renameatx_np(parentFD, stagedName, parentFD, targetName, UInt32(RENAME_EXCL))
        if result != 0, errno == ENOTSUP || errno == EOPNOTSUPP {
            result = linkat(parentFD, stagedName, parentFD, targetName, 0)
            if result == 0 { unlinkat(parentFD, stagedName, 0) }
        }
        guard result == 0 else {
            if errno == EEXIST { throw MacRecoveryError.alreadyExists(targetName) }
            throw MacRecoveryError.storeUnavailable("exclusive publish failed: errno \(errno)")
        }
    }
}

// MARK: - Recovery store

public final class MacProjectRecoveryStore: @unchecked Sendable {
    public struct StoreIdentity: Codable, Equatable, Sendable {
        public static let formatVersion = 1
        public var version: Int
        public var workspaceID: UUID
        public var rootDevice: UInt64
        public var rootInode: UInt64
    }

    public static let didChangeNotification = Notification.Name("FloeMacWorkspaceRecoveryDidChange")
    /// Manual UI saves/duplicates/imports are journaled under this run ID so
    /// they never masquerade as an agent turn.
    public static let manualRunID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    public let workspaceID: UUID
    public let root: MacRecoveryWorkspaceRoot
    public let storeRootURL: URL
    public let policy: MacProjectRecoveryPolicy

    // Tools, reviews and version sheets open independent handles. Keep the
    // entire journal read/modify/write transaction serial across those handles.
    private static let locks = (0..<64).map { _ in NSRecursiveLock() }
    private static func lockFor(_ id: UUID) -> NSRecursiveLock {
        locks[Int(id.uuid.0) % locks.count]
    }
    var lock: NSRecursiveLock { Self.lockFor(workspaceID) }
    private let storeRootIdentity: MacRecoveryFileIdentity

    public static func defaultStoreRoot(workspaceID: UUID) throws -> URL {
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw MacRecoveryError.storeUnavailable("Application Support is unavailable")
        }
        return support
            .appendingPathComponent("FloeAgent", isDirectory: true)
            .appendingPathComponent("WorkspaceRecovery", isDirectory: true)
            .appendingPathComponent(workspaceID.uuidString, isDirectory: true)
    }

    public static func physicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    public convenience init(
        rootURL: URL,
        workspaceID: UUID,
        policy: MacProjectRecoveryPolicy = .default
    ) throws {
        let defaultRoot = try Self.defaultStoreRoot(workspaceID: workspaceID)
        try self.init(rootURL: rootURL, workspaceID: workspaceID, storeRoot: defaultRoot, policy: policy)
    }

    /// Designated initializer with an injectable `storeRoot` for isolated
    /// tests and smoke hosts (production uses `defaultStoreRoot`).
    public init(
        rootURL: URL,
        workspaceID: UUID,
        storeRoot: URL,
        policy: MacProjectRecoveryPolicy = .default
    ) throws {
        self.workspaceID = workspaceID
        self.root = try MacRecoveryWorkspaceRoot(url: rootURL)
        self.policy = policy
        let sharedLock = Self.lockFor(workspaceID)
        sharedLock.lock()
        defer { sharedLock.unlock() }
        // Canonicalize system aliases only. Never follow a substituted store
        // symlink and then chmod or populate its target.
        let path = storeRoot.path
        let rootURLPath = (path.hasPrefix("/var/") || path.hasPrefix("/tmp/")) ? "/private" + path : path
        guard !rootURLPath.split(separator: "/").contains(".."),
              rootURLPath != root.physicalPath, !rootURLPath.hasPrefix(root.physicalPath + "/"),
              !root.physicalPath.hasPrefix(rootURLPath + "/") else {
            throw MacRecoveryError.storeUnavailable("recovery store must be outside the project")
        }
        let fd = try MacRecoveryFS.openPinnedDirectory(physicalPath: rootURLPath, create: true)
        defer { Darwin.close(fd) }
        guard let physicalStore = Self.physicalPath(rootURLPath), physicalStore == rootURLPath else {
            throw MacRecoveryError.storeUnavailable("recovery store root does not resolve")
        }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR, info.st_uid == geteuid() else {
            throw MacRecoveryError.storeUnavailable("recovery store root is not an owned directory")
        }
        guard fchmod(fd, 0o700) == 0 else {
            throw MacRecoveryError.storeUnavailable("recovery store root permissions could not be secured")
        }
        storeRootURL = URL(fileURLWithPath: physicalStore, isDirectory: true)
        storeRootIdentity = MacRecoveryFileIdentity(info)

        let existing: StoreIdentity? = try withSubdirectory([], create: false) { dirFD in
            guard let data = try readOptionalFile(dirFD, name: "identity.json", limit: 16 * 1024) else { return nil }
            return try JSONDecoder().decode(StoreIdentity.self, from: data)
        }
        if let existing {
            guard existing.version == StoreIdentity.formatVersion,
                  existing.workspaceID == workspaceID,
                  existing.rootDevice == root.identity.device,
                  existing.rootInode == root.identity.inode else {
                throw MacRecoveryError.workspaceRebound
            }
        } else {
            let identity = StoreIdentity(version: StoreIdentity.formatVersion, workspaceID: workspaceID,
                                         rootDevice: root.identity.device, rootInode: root.identity.inode)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try withSubdirectory([], create: false) { dirFD in
                try MacRecoveryFS.atomicWritePrivate(try encoder.encode(identity), directoryFD: dirFD, name: "identity.json")
            }
        }
    }

    /// Re-verifies that the live workspace root is still the exact directory
    /// this store was opened for (guards against root rebinding mid-session).
    public func verifyRootBinding() throws {
        let descriptor = try MacRecoveryFS.openPinnedDirectory(physicalPath: root.physicalPath, expected: root.identity)
        Darwin.close(descriptor)
    }

    func directoryExists(_ components: [String]) -> Bool {
        (try? withSubdirectory(components, create: false) { _ in true }) ?? false
    }

    // MARK: Store directory tree

    /// Pins `<storeRoot>/<components...>` (all `O_NOFOLLOW`, euid-owned
    /// directories, optionally created `0700`) and runs `body`.
    @discardableResult
    func withSubdirectory<T>(_ components: [String], create: Bool, _ body: (Int32) throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        var descriptor = try MacRecoveryFS.openPinnedDirectory(
            physicalPath: storeRootURL.path, expected: storeRootIdentity)
        for component in components {
            guard !component.isEmpty, component != ".", component != "..", !component.contains("/") else {
                Darwin.close(descriptor)
                throw MacRecoveryError.invalidArguments("invalid store path component")
            }
            var info = stat()
            if fstatat(descriptor, component, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT, create else {
                    Darwin.close(descriptor)
                    throw MacRecoveryError.notFound(component)
                }
                guard mkdirat(descriptor, component, 0o700) == 0 || errno == EEXIST else {
                    Darwin.close(descriptor)
                    throw MacRecoveryError.storeUnavailable("could not create store directory \(component)")
                }
            }
            let child = openat(descriptor, component, MacRecoveryFS.directoryFlags)
            Darwin.close(descriptor)
            guard child >= 0 else { throw MacRecoveryError.symlinkOrLink(component) }
            descriptor = child
            var pinned = stat()
            guard fstat(descriptor, &pinned) == 0, (pinned.st_mode & S_IFMT) == S_IFDIR,
                  pinned.st_uid == geteuid() else {
                Darwin.close(descriptor)
                throw MacRecoveryError.storeUnavailable("store directory is not owned by this user")
            }
        }
        defer { Darwin.close(descriptor) }
        return try body(descriptor)
    }

    func readOptionalFile(_ directoryFD: Int32, name: String, limit: Int) throws -> Data? {
        let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            if errno == ENOENT { return nil }
            throw MacRecoveryError.storeUnavailable("could not open \(name)")
        }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_nlink == 1 else {
            throw MacRecoveryError.corruptBlob(name)
        }
        return try MacRecoveryFS.readAll(fd, limit: limit)
    }

    // MARK: Content-addressed blobs

    @discardableResult
    public func storeBlob(_ data: Data) throws -> (sha256: String, isNew: Bool) {
        let digest = FloeDigest.sha256Hex(data)
        let prefix = String(digest.prefix(2))
        return try withSubdirectory(["blobs", prefix], create: true) { dirFD in
            var existing = stat()
            if fstatat(dirFD, digest, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
                guard (existing.st_mode & S_IFMT) == S_IFREG, existing.st_nlink == 1 else {
                    throw MacRecoveryError.corruptBlob(digest)
                }
                if existing.st_size == data.count,
                   let existingData = try readOptionalFile(dirFD, name: digest, limit: data.count),
                   FloeDigest.sha256Hex(existingData) == digest {
                    return (digest, false)
                }
                // A damaged local cache entry is quarantined, never trusted.
                let quarantine = ".corrupt-\(UUID().uuidString)"
                guard renameat(dirFD, digest, dirFD, quarantine) == 0 else {
                    throw MacRecoveryError.corruptBlob(digest)
                }
            }
            let temp = ".tmp-\(UUID().uuidString)"
            let fd = openat(dirFD, temp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw MacRecoveryError.storeUnavailable("blob staging failed") }
            var staged = stat()
            guard fstat(fd, &staged) == 0 else {
                Darwin.close(fd); unlinkat(dirFD, temp, 0)
                throw MacRecoveryError.storeUnavailable("blob staging inspection failed")
            }
            defer {
                if MacRecoveryFS.matches(staged, named: temp, in: dirFD) { unlinkat(dirFD, temp, 0) }
                Darwin.close(fd)
            }
            try MacRecoveryFS.writeAll(fd, data: data)
            guard fsync(fd) == 0, try MacRecoveryFS.readAll(fd, limit: data.count) == data else {
                throw MacRecoveryError.storeUnavailable("blob verification failed")
            }
            try MacRecoveryFS.publishExclusive(parentFD: dirFD, stagedName: temp, targetName: digest)
            guard fsync(dirFD) == 0 else { throw MacRecoveryError.storeUnavailable("blob directory fsync failed") }
            return (digest, true)
        }
    }

    public func blobExists(_ sha256: String, byteCount: Int64) -> Bool {
        guard sha256.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return false
        }
        return (try? withSubdirectory(["blobs", String(sha256.prefix(2))], create: false) { dirFD in
            var info = stat()
            return fstatat(dirFD, sha256, &info, AT_SYMLINK_NOFOLLOW) == 0
                && (info.st_mode & S_IFMT) == S_IFREG && info.st_nlink == 1 && info.st_size == byteCount
        }) ?? false
    }

    public func loadBlob(_ sha256: String, expectedByteCount: Int? = nil) throws -> Data {
        guard sha256.count == 64, sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            throw MacRecoveryError.corruptBlob(sha256)
        }
        let limit = expectedByteCount ?? Int(policy.maxVersionTotalBytes)
        let data: Data = try withSubdirectory(["blobs", String(sha256.prefix(2))], create: false) { dirFD in
            guard let bytes = try readOptionalFile(dirFD, name: sha256, limit: limit) else {
                throw MacRecoveryError.notFound("recovery blob")
            }
            return bytes
        }
        guard FloeDigest.sha256Hex(data) == sha256,
              expectedByteCount == nil || data.count == expectedByteCount else {
            throw MacRecoveryError.corruptBlob(sha256)
        }
        return data
    }

    // MARK: Write-ahead capture & journal

    public struct PreparedWrite: Sendable {
        fileprivate let store: MacProjectRecoveryStore
        fileprivate let context: MacWorkspaceWriteContext
        fileprivate let before: MacRecoveryFileState

        /// Commits the post-write half after the workspace mutation has been
        /// published and verified on disk.
        @discardableResult
        public func commit(
            afterBytes: Data,
            afterIdentity: MacRecoveryFileIdentity,
            isText: Bool? = nil
        ) throws -> MacWorkspaceWriteRecord {
            let store = self.store
            try store.verifyRootBinding()
            let text = isText ?? (WorkspaceTextPolicy.decodeUTF8(afterBytes) != nil && !afterBytes.contains(0))
            var after = MacRecoveryFileState(
                exists: true,
                byteCount: afterBytes.count,
                sha256: FloeDigest.sha256Hex(afterBytes),
                identity: afterIdentity,
                isText: text
            )
            if afterBytes.count <= store.policy.maxSnapshotBytes {
                after.blobID = try store.storeBlob(afterBytes).sha256
            }
            let record = MacWorkspaceWriteRecord(
                id: UUID(), sequence: 0,
                workspaceID: store.workspaceID,
                rootDevice: store.root.identity.device, rootInode: store.root.identity.inode,
                conversationID: context.conversationID, runID: context.runID, callID: context.callID,
                tool: context.tool, operation: context.operation, path: context.path,
                before: before, after: after, createdAt: Date(), undoneAt: nil, undoneBy: nil
            )
            try store.appendRecord(record)
            return record
        }

        /// Commits a newly created directory record.
        @discardableResult
        public func commitDirectory(afterIdentity: MacRecoveryFileIdentity) throws -> MacWorkspaceWriteRecord {
            let record = MacWorkspaceWriteRecord(
                id: UUID(), sequence: 0,
                workspaceID: store.workspaceID,
                rootDevice: store.root.identity.device, rootInode: store.root.identity.inode,
                conversationID: context.conversationID, runID: context.runID, callID: context.callID,
                tool: context.tool, operation: context.operation, path: context.path,
                before: before, after: .directory(afterIdentity),
                createdAt: Date(), undoneAt: nil, undoneBy: nil
            )
            try store.appendRecord(record)
            return record
        }
    }

    /// Captures and persists the exact pre-write bytes BEFORE the caller
    /// exchanges the target file. If this throws, the caller must abort the
    /// mutation before commit.
    public func prepareWrite(
        context: MacWorkspaceWriteContext,
        beforeBytes: Data?,
        beforeIdentity: MacRecoveryFileIdentity?,
        beforeExists: Bool,
        beforeIsDirectory: Bool = false,
        beforeLinkCount: UInt16 = 1
    ) throws -> PreparedWrite {
        try verifyRootBinding()
        guard context.workspaceID == workspaceID else { throw MacRecoveryError.workspaceRebound }
        let path = try MacRecoveryFS.standardizedRelativePath(context.path)
        let before: MacRecoveryFileState
        if !beforeExists {
            before = .missing
        } else if beforeIsDirectory {
            before = .directory(beforeIdentity)
        } else if beforeLinkCount != 1 {
            before = MacRecoveryFileState(exists: true, byteCount: beforeBytes?.count ?? 0,
                                          identity: beforeIdentity, nonUndoableReason: .hardLinked)
        } else if let beforeBytes {
            let digest = FloeDigest.sha256Hex(beforeBytes)
            let isText = WorkspaceTextPolicy.decodeUTF8(beforeBytes) != nil && !beforeBytes.contains(0)
            if beforeBytes.count > policy.maxSnapshotBytes {
                before = MacRecoveryFileState(exists: true, byteCount: beforeBytes.count, sha256: digest,
                                              identity: beforeIdentity, isText: isText,
                                              nonUndoableReason: .captureTooLarge(limit: policy.maxSnapshotBytes))
            } else {
                let blob = try storeBlob(beforeBytes).sha256
                before = MacRecoveryFileState(exists: true, byteCount: beforeBytes.count, sha256: digest,
                                              blobID: blob, identity: beforeIdentity, isText: isText)
            }
        } else {
            before = MacRecoveryFileState(exists: true, byteCount: Int(beforeIdentity?.byteCount ?? 0),
                                          identity: beforeIdentity, nonUndoableReason: .baselineNotCaptured)
        }
        let normalized = MacWorkspaceWriteContext(
            workspaceID: context.workspaceID, conversationID: context.conversationID,
            runID: context.runID, callID: context.callID, tool: context.tool,
            operation: context.operation, path: path
        )
        return PreparedWrite(store: self, context: normalized, before: before)
    }

    /// Convenience for exclusive new-file publications (createFile, new
    /// writeFile, Save a Copy, Duplicate, Import, Office copy).
    @discardableResult
    public func recordCreated(
        context: MacWorkspaceWriteContext,
        afterBytes: Data,
        afterIdentity: MacRecoveryFileIdentity
    ) throws -> MacWorkspaceWriteRecord {
        try prepareWrite(context: context, beforeBytes: nil, beforeIdentity: nil, beforeExists: false)
            .commit(afterBytes: afterBytes, afterIdentity: afterIdentity)
    }

    @discardableResult
    public func recordDirectoryCreated(
        context: MacWorkspaceWriteContext,
        identity: MacRecoveryFileIdentity
    ) throws -> MacWorkspaceWriteRecord {
        try prepareWrite(context: context, beforeBytes: nil, beforeIdentity: nil, beforeExists: false)
            .commitDirectory(afterIdentity: identity)
    }

    private func journalComponents(conversationID: UUID?, runID: UUID) -> [String] {
        if let conversationID {
            return ["journal", conversationID.uuidString, "\(runID.uuidString).json"]
        }
        return ["journal", "_runs", "\(runID.uuidString).json"]
    }

    private func appendRecord(_ record: MacWorkspaceWriteRecord) throws {
        try withSubdirectory(["journal", record.conversationID?.uuidString ?? "_runs"], create: true) { dirFD in
            let name = "\(record.runID.uuidString).json"
            var journal: MacWorkspaceRunJournal
            if let data = try readOptionalFile(dirFD, name: name, limit: 16 * 1024 * 1024) {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .millisecondsSince1970
                journal = try decoder.decode(MacWorkspaceRunJournal.self, from: data)
                guard journal.workspaceID == workspaceID,
                      journal.rootDevice == root.identity.device,
                      journal.rootInode == root.identity.inode else {
                    throw MacRecoveryError.workspaceRebound
                }
            } else {
                journal = MacWorkspaceRunJournal(workspaceID: workspaceID,
                                                 rootDevice: root.identity.device,
                                                 rootInode: root.identity.inode,
                                                 conversationID: record.conversationID,
                                                 runID: record.runID)
            }
            var stamped = record
            stamped.sequence = journal.records.count
            journal.records.append(stamped)
            journal.updatedAt = Date()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoder.dateEncodingStrategy = .millisecondsSince1970
            try MacRecoveryFS.atomicWritePrivate(try encoder.encode(journal), directoryFD: dirFD, name: name)
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: workspaceID)
    }

    public func loadJournal(conversationID: UUID?, runID: UUID) throws -> MacWorkspaceRunJournal? {
        let components = journalComponents(conversationID: conversationID, runID: runID)
        guard directoryExists(Array(components.dropLast())) else { return nil }
        return try withSubdirectory(Array(components.dropLast()), create: false) { dirFD in
            guard let data = try readOptionalFile(dirFD, name: components.last!, limit: 16 * 1024 * 1024) else {
                return nil
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let journal = try decoder.decode(MacWorkspaceRunJournal.self, from: data)
            guard journal.workspaceID == workspaceID,
                  journal.rootDevice == root.identity.device,
                  journal.rootInode == root.identity.inode else {
                throw MacRecoveryError.workspaceRebound
            }
            return journal
        }
    }

    public func loadJournals(conversationID: UUID? = nil) throws -> [MacWorkspaceRunJournal] {
        guard directoryExists(["journal"]) else { return [] }
        let sessionFolders: [String] = try withSubdirectory(["journal"], create: false) { dirFD in
            if let conversationID { return [conversationID.uuidString] }
            var names: [String] = []
            let stream = fdopendir(dup(dirFD))
            guard let stream else { return [] }
            defer { closedir(stream) }
            while let entry = readdir(stream) {
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                }
                guard name != ".", name != ".." else { continue }
                var info = stat()
                if fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0, (info.st_mode & S_IFMT) == S_IFDIR {
                    names.append(name)
                }
            }
            return names.sorted()
        }
        var journals: [MacWorkspaceRunJournal] = []
        for folder in sessionFolders {
            let runFiles: [String] = try withSubdirectory(["journal", folder], create: false) { dirFD in
                let stream = fdopendir(dup(dirFD))
                guard let stream else { return [] }
                defer { closedir(stream) }
                var names: [String] = []
                while let entry = readdir(stream) {
                    let name = withUnsafePointer(to: &entry.pointee.d_name) {
                        $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { String(cString: $0) }
                    }
                    guard name.hasSuffix(".json"), !name.hasPrefix(".") else { continue }
                    names.append(name)
                }
                return names.sorted()
            }
            for file in runFiles {
                guard let raw = UUID(uuidString: String(file.dropLast(5))) else { continue }
                if let journal = try loadJournal(conversationID: folder == "_runs" ? nil : UUID(uuidString: folder), runID: raw) {
                    journals.append(journal)
                }
            }
        }
        return journals.sorted { $0.updatedAt > $1.updatedAt }
    }

    func updateJournals(_ mutate: (inout MacWorkspaceRunJournal) -> Void) throws {
        let journals = try loadJournals()
        for var journal in journals {
            let before = journal
            mutate(&journal)
            guard journal != before else { continue }
            journal.updatedAt = Date()
            let components = journalComponents(conversationID: journal.conversationID, runID: journal.runID)
            try withSubdirectory(Array(components.dropLast()), create: false) { dirFD in
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                encoder.dateEncodingStrategy = .millisecondsSince1970
                try MacRecoveryFS.atomicWritePrivate(try encoder.encode(journal), directoryFD: dirFD, name: components.last!)
            }
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: workspaceID)
    }

    // MARK: Shared pinned workspace helpers (used by undo & versions)

    func withWorkspaceTarget<T>(relative: String, _ body: (MacRecoveryPin) throws -> T) throws -> T {
        try verifyRootBinding()
        return try MacRecoveryFS.withPinnedTarget(root: root, relative: relative, body)
    }

    /// Inspects a leaf without following links. Returns `.missing` on ENOENT.
    func inspectLeaf(_ pin: MacRecoveryPin, captureLimit: Int) throws -> (state: MacRecoveryFileState, bytes: Data?) {
        var info = stat()
        guard fstatat(pin.parentFD, pin.name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            if errno == ENOENT { return (.missing, nil) }
            throw MacRecoveryError.storeUnavailable("lstat failed: errno \(errno)")
        }
        let kind = info.st_mode & S_IFMT
        if kind == S_IFLNK { throw MacRecoveryError.symlinkOrLink(pin.name) }
        if kind == S_IFDIR { return (.directory(MacRecoveryFileIdentity(info)), nil) }
        guard kind == S_IFREG else { throw MacRecoveryError.notRegularFile(pin.name) }
        guard info.st_nlink == 1 else { throw MacRecoveryError.symlinkOrLink(pin.name) }
        guard info.st_mode & (S_ISUID | S_ISGID) == 0 else { throw MacRecoveryError.symlinkOrLink(pin.name) }
        let fd = openat(pin.parentFD, pin.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw MacRecoveryError.locked(pin.name) }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw MacRecoveryError.locked(pin.name) }
        defer { flock(fd, LOCK_UN) }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_nlink == 1 else { throw MacRecoveryError.revisionChanged(pin.name) }
        let bytes = try MacRecoveryFS.readAll(fd, limit: captureLimit)
        guard MacRecoveryFS.matches(info, named: pin.name, in: pin.parentFD) else {
            throw MacRecoveryError.revisionChanged(pin.name)
        }
        let state = MacRecoveryFileState(
            exists: true,
            byteCount: bytes.count,
            sha256: FloeDigest.sha256Hex(bytes),
            identity: MacRecoveryFileIdentity(opened),
            isText: WorkspaceTextPolicy.decodeUTF8(bytes) != nil && !bytes.contains(0)
        )
        return (state, bytes)
    }
}
