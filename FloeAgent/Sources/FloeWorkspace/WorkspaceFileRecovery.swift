// SPDX-License-Identifier: MPL-2.0
//
// WorkspaceFileRecovery — durable, copy-verified workspace recovery points
// for delete, overwrite, replace, patch and move/rename operations.
//
// Storage & safety invariants:
// - Payloads live in an App-private repository OUTSIDE the user workspace:
//   `<Application Support>/FloeAgent/WorkspaceRecovery/v1/<sha256(rootPath)>/`.
//   User directories and external mounts are never polluted, and ordinary
//   workspace tools cannot read, search, archive, export or commit them.
// - Every destructive or replacing mutation first COPIES + verifies the prior
//   state into a staging directory and atomically publishes `entry.json`
//   BEFORE touching the live original. A store failure aborts the mutation;
//   it never degrades into a permanent delete or blind overwrite.
// - Writes and single-entry loads are O(1) (`entries/<entryID>/` plus an empty
//   `batches/<batchID>/<entryID>.batch` marker); they never enumerate history.
// - Restores never overwrite an existing or concurrently changed file. Batch
//   restores preflight every pending entry and unwind newest-first.
// - Recovery payloads are verified by SHA-256 (files) or a deterministic
//   content-only tree digest (directories) before publication and again before
//   restore. Symlinks and special files are never followed into the store.

import Foundation
import Crypto
import FloeCore
import FloeTools
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

// MARK: - Public model

/// Trusted caller provenance grouped into one undoable batch. Never decoded
/// from model tool arguments; `WorkspaceToolEnvironment` fills it from the
/// runtime-issued `ToolContext`.
public struct WorkspaceRecoveryContext: Sendable, Equatable {
    public var taskID: UUID?
    public var runID: UUID?
    public var batchID: UUID

    public init(taskID: UUID? = nil, runID: UUID? = nil, batchID: UUID = UUID()) {
        self.taskID = taskID
        self.runID = runID
        self.batchID = batchID
    }
}

/// What happened to the workspace item when this recovery point was captured.
public enum WorkspaceRecoveryKind: String, Codable, Sendable, Equatable, CaseIterable, CustomStringConvertible {
    /// Item was removed from its live path; restoring recreates it when absent.
    case deleted
    /// Existing file was replaced by create-overwrite, write, import or binary commit.
    case overwritten
    /// Existing text file was changed by a unified diff.
    case patched
    /// Item moved from `path` to `destinationPath`; restoring moves it back.
    case moved

    public var description: String { rawValue }
}

/// One restorable workspace recovery point.
public struct WorkspaceRecoveryEntry: Identifiable, Codable, Sendable, Equatable {
    public let id: UUID
    /// Workspace-relative path restored by `restoreRecovery(_:)`. For a move,
    /// this is the original (pre-move) path. Remote entries use `Network/...`.
    public let path: String
    public let createdAt: Date
    public let batchID: UUID
    public let kind: WorkspaceRecoveryKind
    public let taskID: UUID?
    public let runID: UUID?
    /// Hybrid logical clock (microseconds + counter) so batch restore always
    /// unwinds in exact reverse order, including across service reopens.
    public let sequence: UInt64
    /// Originating operation, e.g. "deleteFile", "writeFile", "applyPatch", "moveFile".
    public let operation: String
    /// Post-move location for `.moved`; nil for other kinds.
    public let destinationPath: String?
    public let isDirectory: Bool
    /// True when `path` lives on a network mount (`Network/...`) and the
    /// verified bytes are held locally for an asynchronous remote restore.
    public let remoteIdentity: String?
    public let isRemote: Bool
    public let byteCount: Int64
    /// SHA-256 of captured file bytes, or the content-only tree digest for a
    /// directory (or CAD package + companion).
    public let sha256: String
    /// For `.overwritten` / `.patched`, SHA-256 of the replacement bytes
    /// written by that operation. Restore refuses to clobber anything else.
    public let resultingSHA256: String?
    /// True when a `.floecad` machining/printing companion was captured too.
    public let hasCompanion: Bool
    /// Non-nil once this entry has been restored (payload reclaimed).
    public internal(set) var restoredAt: Date?

    public var isRestored: Bool { restoredAt != nil }

    public init(
        id: UUID,
        path: String,
        createdAt: Date,
        batchID: UUID,
        kind: WorkspaceRecoveryKind,
        taskID: UUID? = nil,
        runID: UUID? = nil,
        sequence: UInt64 = 0,
        operation: String,
        destinationPath: String? = nil,
        isDirectory: Bool = false,
        isRemote: Bool = false,
        remoteIdentity: String? = nil,
        byteCount: Int64 = 0,
        sha256: String,
        resultingSHA256: String? = nil,
        hasCompanion: Bool = false,
        restoredAt: Date? = nil
    ) {
        self.id = id
        self.path = path
        self.createdAt = createdAt
        self.batchID = batchID
        self.kind = kind
        self.taskID = taskID
        self.runID = runID
        self.sequence = sequence
        self.operation = operation
        self.destinationPath = destinationPath
        self.isDirectory = isDirectory
        self.remoteIdentity = remoteIdentity
        self.isRemote = isRemote
        self.byteCount = byteCount
        self.sha256 = sha256
        self.resultingSHA256 = resultingSHA256
        self.hasCompanion = hasCompanion
        self.restoredAt = restoredAt
    }
}

/// Entries sharing one `batchID` (one tool batch, run or task action).
public struct WorkspaceRecoveryBatch: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let createdAt: Date
    public let taskID: UUID?
    public let runID: UUID?
    public let entries: [WorkspaceRecoveryEntry]

    public var pendingEntries: [WorkspaceRecoveryEntry] { entries.filter { !$0.isRestored } }
    public var isFullyRestored: Bool { !entries.isEmpty && pendingEntries.isEmpty }
}

/// Bounds and retention for durable workspace recovery captures.
public struct WorkspaceRecoveryPolicy: Sendable, Equatable {
    /// Maximum bytes captured for one file or directory tree (default 256 MiB).
    public var maxEntryBytes: Int64
    /// Maximum bytes captured across one batch (default 1 GiB).
    public var maxBatchBytes: Int64
    /// Maximum items in one batch (default 1,000; covers 500-file batches).
    public var maxBatchItems: Int
    /// Retention window used by `pruneExpiredRecovery()` (default 7 days;
    /// 0 disables age-based expiry).
    public var retentionDays: Int

    public init(
        maxEntryBytes: Int64 = 256 * 1_024 * 1_024,
        maxBatchBytes: Int64 = 1_024 * 1_024 * 1_024,
        maxBatchItems: Int = 1_000,
        retentionDays: Int = 7
    ) {
        self.maxEntryBytes = max(1, maxEntryBytes)
        self.maxBatchBytes = max(1, maxBatchBytes)
        self.maxBatchItems = max(1, maxBatchItems)
        self.retentionDays = max(0, retentionDays)
    }

    public static let `default` = WorkspaceRecoveryPolicy()
}

public enum WorkspaceRecoveryError: Error, Sendable, Equatable, LocalizedError {
    case entryNotFound(UUID)
    case batchNotFound(UUID)
    /// Destination exists or changed since capture; nothing was overwritten.
    case conflict(path: String, reason: String)
    case limitExceeded(limit: Int)
    /// Recovery metadata or payload failed integrity/containment verification.
    case corrupted(String)
    /// Recovery point could not be persisted; the original mutation was aborted.
    case storeUnavailable(String)
    /// Remote recovery requires the asynchronous network restore path.
    case unsupportedRemote(String)

    public var errorDescription: String? {
        let zh = FloeL10n.isChinese
        switch self {
        case .entryNotFound:
            return zh ? "恢复记录不存在或已被清理。" : "This recovery entry no longer exists."
        case .batchNotFound:
            return zh ? "恢复批次不存在或已被清理。" : "This recovery batch no longer exists."
        case .conflict(let path, let reason):
            return zh
                ? "无法恢复 \(path)：\(reason)。现有文件未被覆盖。"
                : "Could not restore \(path): \(reason). Existing files were not overwritten."
        case .limitExceeded(let limit):
            return zh
                ? "文件超出可恢复操作的大小限制（\(limit) 字节），操作已取消，原件未改动。"
                : "The item exceeds the recoverable operation limit (\(limit) bytes). Nothing was changed."
        case .corrupted(let detail):
            return zh
                ? "恢复数据校验失败，未执行恢复。\(detail)"
                : "Recovery data failed verification; nothing was restored. \(detail)"
        case .storeUnavailable(let detail):
            return zh
                ? "无法保存恢复点，操作已取消，原件未改动。\(detail)"
                : "The recovery point could not be saved, so the operation was cancelled. The original is untouched. \(detail)"
        case .unsupportedRemote(let path):
            return zh
                ? "远端文件 \(path) 需要通过工作区远端恢复通道写回。"
                : "Remote file \(path) must be restored through the workspace network recovery channel."
        }
    }
}

// MARK: - Content-only tree digest

/// Deterministic SHA-256 over relative paths, kinds, POSIX permission bits and
/// file content hashes. Unlike `WorkspaceDirectoryDeletionFingerprint` (which
/// binds live device/inode/timestamps for same-path CAS), this digest is
/// identical between an original tree and its verified recovery copy.
enum WorkspaceRecoveryTreeDigest {
    static let maximumItems = 10_000
    static let maximumDepth = 64

    struct Summary: Sendable, Equatable {
        var digest: String
        var byteCount: Int64
        var permissions: UInt32
        var modifiedAt: Date
    }

    static func capture(
        of directory: URL,
        maximumBytes: Int64,
        cancellation: CancellationToken? = nil
    ) throws -> Summary {
        #if canImport(Darwin) || canImport(Glibc)
        var rootInfo = stat()
        guard lstat(directory.path, &rootInfo) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
        guard rootInfo.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw WorkspaceRecoveryError.corrupted("Expected a directory payload")
        }
        var budget = Budget(maximumBytes: maximumBytes, cancellation: cancellation)
        var hash = SHA256()
        hash.update(data: Data("floe.workspace-recovery-tree.v1\0".utf8))
        let modified = try walk(directory, relativePath: "", depth: 0, info: rootInfo, hash: &hash, budget: &budget)
        return Summary(
            digest: hash.finalize().map { String(format: "%02x", $0) }.joined(),
            byteCount: budget.bytes,
            permissions: UInt32(rootInfo.st_mode & 0o777),
            modifiedAt: modified
        )
        #else
        throw WorkspaceRecoveryError.corrupted("Directory recovery is unsupported on this platform")
        #endif
    }

    #if canImport(Darwin) || canImport(Glibc)
    struct Budget {
        let maximumBytes: Int64
        let cancellation: CancellationToken?
        var items = 0
        var bytes: Int64 = 0

        mutating func check() throws {
            try cancellation?.throwIfCancelled()
            if Task.isCancelled { throw CancellationError() }
        }
    }

    static func modificationDate(of info: stat) -> Date {
        #if canImport(Darwin)
        let seconds = TimeInterval(info.st_mtimespec.tv_sec) + TimeInterval(info.st_mtimespec.tv_nsec) / 1e9
        #else
        let seconds = TimeInterval(info.st_mtim.tv_sec) + TimeInterval(info.st_mtim.tv_nsec) / 1e9
        #endif
        return Date(timeIntervalSince1970: seconds)
    }

    private static func walk(
        _ url: URL,
        relativePath: String,
        depth: Int,
        info: stat,
        hash: inout SHA256,
        budget: inout Budget
    ) throws -> Date {
        try budget.check()
        budget.items += 1
        guard budget.items <= maximumItems, depth <= maximumDepth else {
            throw WorkspaceRecoveryError.limitExceeded(limit: maximumItems)
        }
        let kind = info.st_mode & mode_t(S_IFMT)
        let permissions = UInt32(info.st_mode & 0o777)
        record(relativePath, into: &hash)
        if kind == mode_t(S_IFDIR) {
            hash.update(data: Data([0x44])) // "D"
            var mode = permissions.bigEndian
            withUnsafeBytes(of: &mode) { hash.update(bufferPointer: $0) }
            let names = try FileManager.default.contentsOfDirectory(atPath: url.path)
                .sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            for name in names {
                try budget.check()
                let child = url.appendingPathComponent(name)
                var childInfo = stat()
                guard lstat(child.path, &childInfo) == 0 else {
                    throw WorkspaceRecoveryError.conflict(path: relativePath, reason: "item changed while capturing")
                }
                let childKind = childInfo.st_mode & mode_t(S_IFMT)
                guard childKind == mode_t(S_IFREG) || childKind == mode_t(S_IFDIR) else {
                    throw WorkspaceRecoveryError.corrupted("Linked or special items cannot enter recovery storage")
                }
                let childRelative = relativePath.isEmpty ? name : relativePath + "/" + name
                _ = try walk(child, relativePath: childRelative, depth: depth + 1,
                             info: childInfo, hash: &hash, budget: &budget)
            }
            var after = stat()
            guard lstat(url.path, &after) == 0,
                  WorkspaceDirectoryDeletionFingerprint.signature(after) == WorkspaceDirectoryDeletionFingerprint.signature(info) else {
                throw WorkspaceRecoveryError.conflict(path: relativePath, reason: "folder changed while capturing")
            }
            return modificationDate(of: info)
        } else if kind == mode_t(S_IFREG) {
            hash.update(data: Data([0x46])) // "F"
            var mode = permissions.bigEndian
            withUnsafeBytes(of: &mode) { hash.update(bufferPointer: $0) }
            let size = Int64(info.st_size)
            guard size >= 0, size <= budget.maximumBytes - budget.bytes else {
                throw WorkspaceRecoveryError.limitExceeded(limit: Int(budget.maximumBytes))
            }
            let token = budget.cancellation
            let digest = try FloeDigest.sha256Hex(ofFileAt: url, isCancelled: { token?.isCancelled == true || Task.isCancelled })
            var after = stat()
            guard lstat(url.path, &after) == 0,
                  WorkspaceDirectoryDeletionFingerprint.signature(after) == WorkspaceDirectoryDeletionFingerprint.signature(info) else {
                throw WorkspaceRecoveryError.conflict(path: relativePath, reason: "file changed while capturing")
            }
            budget.bytes += size
            var byteCount = UInt64(size).bigEndian
            withUnsafeBytes(of: &byteCount) { hash.update(bufferPointer: $0) }
            hash.update(data: Data(hexString: digest))
            return modificationDate(of: info)
        } else {
            throw WorkspaceRecoveryError.corrupted("Linked or special items cannot enter recovery storage")
        }
    }

    private static func record(_ text: String, into hash: inout SHA256) {
        let bytes = Data(text.utf8)
        var length = UInt64(bytes.count).bigEndian
        withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
        hash.update(data: bytes)
    }
    #endif
}

private extension Data {
    init(hexString: String) {
        var data = Data()
        data.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2, limitedBy: hexString.endIndex) ?? hexString.endIndex
            if let byte = UInt8(hexString[index..<next], radix: 16) { data.append(byte) }
            index = next
        }
        self = data
    }
}

// MARK: - App-private durable store

/// On-disk envelope binding every recovery record to its canonical workspace
/// root so a copied store directory can never restore into another root.
private struct StoredRecoveryRecord: Codable {
    let version: Int
    let rootKey: String
    let entry: WorkspaceRecoveryEntry
}

/// One in-flight capture inside `<repository>/.staging/<uuid>`.
struct WorkspaceRecoveryStagedCapture {
    let directory: URL
    let payloadName: String
    let sha256: String
    let byteCount: Int64
    let permissions: UInt32
    let modifiedAt: Date
    var hasCompanion: Bool = false
    var companionSHA256: String?

    /// Combined digest recorded on the public entry. For a plain file or
    /// directory this equals `sha256`; for a CAD package with a companion it
    /// binds both trees so restoring either half alone is rejected.
    var combinedSHA256: String {
        guard let companionSHA256 else { return sha256 }
        return FloeDigest.sha256Hex(Data("cad-pair\0\(sha256)\0\(companionSHA256)".utf8))
    }
}

struct WorkspaceRecoveryStore: Sendable {
    static let formatVersion = 1
    static let maximumEntryMetadataBytes = 64 * 1_024

    let rootURL: URL
    let rootKey: String
    let policy: WorkspaceRecoveryPolicy
    /// Injected base directory (tests) or `Application Support/FloeAgent/WorkspaceRecovery/v1`.
    let baseURL: URL?
    /// Canonical workspace root plus any mounted external folder roots.
    let excludedWorkspaceRoots: [String]
    /// `FileManager` is not Sendable; access the shared delegate-free
    /// instance through a computed property like `WorkspaceFileService`.
    private var fileManager: FileManager { FileManager.default }

    init(rootURL: URL, policy: WorkspaceRecoveryPolicy = .default, baseURL: URL? = nil, excludedWorkspaceRoots: [String] = []) {
        let canonical = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        self.rootURL = canonical
        self.rootKey = FloeDigest.sha256Hex(Data(canonical.path.utf8))
        self.policy = policy
        self.baseURL = baseURL
        self.excludedWorkspaceRoots = [canonical.path] + excludedWorkspaceRoots
    }

    static func defaultBaseURL() throws -> URL {
        guard let support = try? fileManagerURL() else {
            throw WorkspaceRecoveryError.storeUnavailable("Application Support is unavailable.")
        }
        return support
            .appendingPathComponent("FloeAgent", isDirectory: true)
            .appendingPathComponent("WorkspaceRecovery", isDirectory: true)
            .appendingPathComponent("v1", isDirectory: true)
    }

    private static func fileManagerURL() throws -> URL? {
        try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
    }

    private static func hasRedirect(_ original: URL, resolved: URL) -> Bool {
        let path = original.standardizedFileURL.path
        if path == resolved.path { return false }
        return !((path.hasPrefix("/var/") || path.hasPrefix("/tmp/")) && "/private" + path == resolved.path)
    }

    func repositoryURL() throws -> URL {
        let original = try baseURL ?? Self.defaultBaseURL()
        let base = try WorkspacePathGuard.resolveComponents(original)
        // Resolve Apple's /var alias, never follow a redirected recovery directory.
        guard !Self.hasRedirect(original, resolved: base) else {
            throw WorkspaceRecoveryError.storeUnavailable("Recovery storage cannot traverse symbolic links.")
        }
        let repository = base.appendingPathComponent(rootKey, isDirectory: true)
        // Never allow an injected or redirected store to live inside the
        // workspace (or one of its mounted folders), where it could be read,
        // searched, archived, exported or recursively captured.
        for root in excludedWorkspaceRoots {
            let canonicalRoot = try WorkspacePathGuard.resolveComponents(URL(fileURLWithPath: root)).path
            let candidate = repository.path.lowercased()
            let workspace = canonicalRoot.lowercased()
            guard candidate != workspace, !candidate.hasPrefix(workspace + "/") else {
                throw WorkspaceRecoveryError.storeUnavailable("Recovery repository must stay outside the workspace and its mounts.")
            }
        }
        return repository
    }

    private func entriesURL(_ repository: URL) -> URL { repository.appendingPathComponent("entries", isDirectory: true) }
    private func batchesURL(_ repository: URL) -> URL { repository.appendingPathComponent("batches", isDirectory: true) }
    private func stagingURL(_ repository: URL) -> URL { repository.appendingPathComponent(".staging", isDirectory: true) }

    /// Ensures the per-root repository exists as real 0700 directories (never
    /// symlinks). Does not enumerate existing entries or batches.
    func ensureRepository() throws -> URL {
        let repository = try repositoryURL()
        let base = repository.deletingLastPathComponent()
        var ancestor = base.deletingLastPathComponent()
        var missing: [URL] = []
        while !fileManager.fileExists(atPath: ancestor.path), ancestor.path != "/" {
            missing.append(ancestor)
            ancestor = ancestor.deletingLastPathComponent()
        }
        try ensureRealDirectory(ancestor, create: false, privateDirectory: false)
        for parent in missing.reversed() {
            try ensureRealDirectory(parent, create: true, privateDirectory: true)
        }
        try ensureRealDirectory(base, create: true, privateDirectory: true)
        try ensureRealDirectory(repository, create: true, privateDirectory: true)
        try ensureRealDirectory(entriesURL(repository), create: true, privateDirectory: true)
        try ensureRealDirectory(batchesURL(repository), create: true, privateDirectory: true)
        try ensureRealDirectory(stagingURL(repository), create: true, privateDirectory: true)
        return repository
    }

    private func ensureRealDirectory(_ url: URL, create: Bool, privateDirectory: Bool) throws {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw WorkspaceRecoveryError.storeUnavailable("Recovery storage path is not a directory.")
            }
            let resolved = try WorkspacePathGuard.resolveComponents(url)
            guard !Self.hasRedirect(url, resolved: resolved) else {
                throw WorkspaceRecoveryError.storeUnavailable("Recovery storage cannot traverse symbolic links.")
            }
            return
        }
        guard create else { return }
        do {
            let attributes: [FileAttributeKey: Any]? = privateDirectory ? [.posixPermissions: NSNumber(value: 0o700)] : nil
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false, attributes: attributes)
        } catch {
            throw WorkspaceRecoveryError.storeUnavailable(error.localizedDescription)
        }
        guard lstat(url.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw WorkspaceRecoveryError.storeUnavailable("Recovery storage directory could not be created.")
        }
    }

    // MARK: Capture (O(1), no history enumeration)

    func makeStagingDirectory() throws -> URL {
        let repository = try ensureRepository()
        let url = stagingURL(repository).appendingPathComponent(UUID().uuidString.lowercased(), isDirectory: true)
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: NSNumber(value: 0o700)])
        } catch {
            throw WorkspaceRecoveryError.storeUnavailable(error.localizedDescription)
        }
        return url
    }

    /// Streams a regular file into `staging/<payloadName>` while hashing it,
    /// proving the source did not change during the copy and enforcing
    /// `maximumBytes`. A mismatched `expectedSHA256` throws `WorkspaceToolError.conflict`.
    func stageFile(
        at source: URL,
        in staging: URL,
        payloadName: String = "payload",
        maximumBytes: Int64,
        expectedSHA256: String? = nil,
        cancellation: CancellationToken? = nil
    ) throws -> WorkspaceRecoveryStagedCapture {
        #if canImport(Darwin) || canImport(Glibc)
        try cancellation?.throwIfCancelled()
        let sourceFD = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard sourceFD >= 0 else {
            if errno == ELOOP { throw WorkspaceToolError.escapesRoot(source.lastPathComponent) }
            throw CocoaError(.fileReadNoSuchFile)
        }
        defer { _ = close(sourceFD) }
        var before = stat()
        guard fstat(sourceFD, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw WorkspaceRecoveryError.conflict(path: source.lastPathComponent, reason: "not a regular file")
        }
        let size = Int64(before.st_size)
        guard size >= 0, size <= maximumBytes else {
            throw WorkspaceRecoveryError.limitExceeded(limit: Int(maximumBytes))
        }
        try assertFreeSpace(at: staging, needed: UInt64(size))

        let payload = staging.appendingPathComponent(payloadName)
        let destFD = open(payload.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard destFD >= 0 else { throw WorkspaceRecoveryError.storeUnavailable("Could not create recovery payload.") }
        var destOpen = true
        defer { if destOpen { _ = close(destFD) } }

        var hash = SHA256()
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: MemoryLayout<UInt8>.alignment)
        defer { buffer.deallocate() }
        var total: Int64 = 0
        while true {
            try cancellation?.throwIfCancelled()
            if Task.isCancelled { throw CancellationError() }
            let count = read(sourceFD, buffer, 1 << 20)
            if count < 0 {
                if errno == EINTR { continue }
                throw CocoaError(.fileReadUnknown)
            }
            if count == 0 { break }
            total += Int64(count)
            guard total <= maximumBytes else {
                throw WorkspaceRecoveryError.limitExceeded(limit: Int(maximumBytes))
            }
            let bytes = UnsafeRawBufferPointer(start: buffer, count: count)
            hash.update(bufferPointer: bytes)
            var written = 0
            while written < count {
                let n = write(destFD, buffer.advanced(by: written), count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw WorkspaceRecoveryError.storeUnavailable("Could not write recovery payload.")
                }
                written += n
            }
        }
        var after = stat()
        guard fstat(sourceFD, &after) == 0, total == size,
              WorkspaceDirectoryDeletionFingerprint.signature(before) == WorkspaceDirectoryDeletionFingerprint.signature(after) else {
            throw WorkspaceToolError.conflict(expected: "stable file", actual: "file changed while capturing")
        }
        guard fsync(destFD) == 0 else {
            throw WorkspaceRecoveryError.storeUnavailable("Could not flush recovery payload.")
        }
        _ = close(destFD); destOpen = false
        let permissions = UInt32(before.st_mode & 0o777)
        try fileManager.setAttributes([.posixPermissions: NSNumber(value: permissions)], ofItemAtPath: payload.path)
        let digest = hash.finalize().map { String(format: "%02x", $0) }.joined()
        if let expectedSHA256, expectedSHA256.lowercased() != digest {
            throw WorkspaceToolError.conflict(expected: expectedSHA256.lowercased(), actual: digest)
        }
        return WorkspaceRecoveryStagedCapture(
            directory: staging, payloadName: payloadName, sha256: digest, byteCount: total,
            permissions: permissions, modifiedAt: WorkspaceRecoveryTreeDigest.modificationDate(of: before)
        )
        #else
        throw WorkspaceRecoveryError.storeUnavailable("File recovery is unsupported on this platform")
        #endif
    }

    /// Copies a directory tree (refusing symlinks/special files) and verifies
    /// its content-only tree digest with a second pass before publication.
    func stageTree(
        at source: URL,
        in staging: URL,
        maximumBytes: Int64,
        cancellation: CancellationToken? = nil
    ) throws -> WorkspaceRecoveryStagedCapture {
        try cancellation?.throwIfCancelled()
        let before = try WorkspaceRecoveryTreeDigest.capture(of: source, maximumBytes: maximumBytes, cancellation: cancellation)
        try assertFreeSpace(at: staging, needed: UInt64(before.byteCount))
        let payload = staging.appendingPathComponent("payload", isDirectory: true)
        try fileManager.createDirectory(at: payload, withIntermediateDirectories: false)
        try copyTree(from: source, to: payload, maximumBytes: maximumBytes, cancellation: cancellation, sourceSummary: before)
        let copied = try WorkspaceRecoveryTreeDigest.capture(of: payload, maximumBytes: maximumBytes, cancellation: cancellation)
        let after = try WorkspaceRecoveryTreeDigest.capture(of: source, maximumBytes: maximumBytes, cancellation: cancellation)
        guard copied.digest == before.digest, after.digest == before.digest else {
            throw WorkspaceToolError.conflict(expected: "stable folder", actual: "folder changed while capturing")
        }
        return WorkspaceRecoveryStagedCapture(
            directory: staging, payloadName: "payload", sha256: before.digest, byteCount: before.byteCount,
            permissions: before.permissions, modifiedAt: before.modifiedAt
        )
    }

    /// Copies a verified CAD machining/printing companion into `staging/companion`.
    func stageCompanion(
        at source: URL,
        in staging: URL,
        maximumBytes: Int64,
        cancellation: CancellationToken? = nil
    ) throws -> String {
        let summary = try WorkspaceRecoveryTreeDigest.capture(of: source, maximumBytes: maximumBytes, cancellation: cancellation)
        try assertFreeSpace(at: staging, needed: UInt64(summary.byteCount))
        let destination = staging.appendingPathComponent("companion", isDirectory: true)
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: false)
        try copyTree(from: source, to: destination, maximumBytes: maximumBytes, cancellation: cancellation, sourceSummary: summary)
        let copied = try WorkspaceRecoveryTreeDigest.capture(of: destination, maximumBytes: maximumBytes, cancellation: cancellation)
        guard copied.digest == summary.digest else {
            throw WorkspaceToolError.conflict(expected: "stable machining data", actual: "machining data changed while capturing")
        }
        return copied.digest
    }

    /// Verified recursive copy using unique sibling temp names so a source
    /// child literally named `payload` can never collide with staging.
    func copyTree(
        from source: URL,
        to destination: URL,
        maximumBytes: Int64,
        cancellation: CancellationToken? = nil,
        sourceSummary: WorkspaceRecoveryTreeDigest.Summary? = nil
    ) throws {
        let names = try fileManager.contentsOfDirectory(atPath: source.path)
        for name in names {
            try cancellation?.throwIfCancelled()
            if Task.isCancelled { throw CancellationError() }
            let from = source.appendingPathComponent(name)
            let to = destination.appendingPathComponent(name)
            var info = stat()
            guard lstat(from.path, &info) == 0 else { throw CocoaError(.fileReadNoSuchFile) }
            let kind = info.st_mode & mode_t(S_IFMT)
            if kind == mode_t(S_IFDIR) {
                try fileManager.createDirectory(at: to, withIntermediateDirectories: false)
                try copyTree(from: from, to: to, maximumBytes: maximumBytes, cancellation: cancellation)
            } else if kind == mode_t(S_IFREG) {
                let tempName = ".floe-copy-" + UUID().uuidString.lowercased()
                _ = try stageFile(at: from, in: destination, payloadName: tempName, maximumBytes: maximumBytes, cancellation: cancellation)
                do {
                    try fileManager.moveItem(at: destination.appendingPathComponent(tempName), to: to)
                } catch {
                    try? fileManager.removeItem(at: destination.appendingPathComponent(tempName))
                    throw error
                }
            } else {
                throw WorkspaceRecoveryError.corrupted("Linked or special items cannot enter recovery storage")
            }
        }
        let summary = try sourceSummary ?? WorkspaceRecoveryTreeDigest.capture(of: source, maximumBytes: maximumBytes, cancellation: cancellation)
        try fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: summary.permissions), .modificationDate: summary.modifiedAt],
            ofItemAtPath: destination.path
        )
    }

    private func assertFreeSpace(at url: URL, needed: UInt64) throws {
        guard needed > 0 else { return }
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let available = values.volumeAvailableCapacityForImportantUsage, available >= 0 {
            guard UInt64(available) >= needed else { throw CocoaError(.fileWriteOutOfSpace) }
        } else if let attributes = try? fileManager.attributesOfFileSystem(forPath: url.path),
                  let available = attributes[.systemFreeSize] as? NSNumber {
            guard available.uint64Value >= needed else { throw CocoaError(.fileWriteOutOfSpace) }
        }
    }

    /// Atomically publishes a staged capture:
    /// 1. Write `entry.json` + fsync inside staging.
    /// 2. Rename staging -> `entries/<entryID>` (atomic on the same volume).
    /// 3. Create the empty `batches/<batchID>/<entryID>.batch` marker.
    /// If step 3 fails, step 2's entry directory is removed so an unindexed
    /// entry is never left behind. No existing entry is enumerated.
    func publish(_ staged: inout WorkspaceRecoveryStagedCapture, entry: WorkspaceRecoveryEntry) throws {
        let repository = try ensureRepository()
        let finalDirectory = entriesURL(repository).appendingPathComponent(entry.id.uuidString.lowercased(), isDirectory: true)
        guard !fileManager.fileExists(atPath: finalDirectory.path) else {
            throw WorkspaceRecoveryError.corrupted("Duplicate recovery entry identifier")
        }
        let record = StoredRecoveryRecord(version: Self.formatVersion, rootKey: rootKey, entry: entry)
        let encoded: Data
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            encoded = try encoder.encode(record)
        } catch {
            throw WorkspaceRecoveryError.storeUnavailable("Could not encode recovery metadata.")
        }
        let batchDirectory = batchesURL(repository).appendingPathComponent(entry.batchID.uuidString.lowercased(), isDirectory: true)
        let marker = batchDirectory.appendingPathComponent(entry.id.uuidString.lowercased() + ".batch")
        do {
            try encoded.write(to: staged.directory.appendingPathComponent("entry.json"), options: .atomic)
            try syncDirectory(staged.directory)
            try fileManager.moveItem(at: staged.directory, to: finalDirectory)
            do {
                try ensureRealDirectory(batchDirectory, create: true, privateDirectory: true)
                guard fileManager.createFile(atPath: marker.path, contents: Data()) else {
                    throw WorkspaceRecoveryError.storeUnavailable("Could not index recovery batch.")
                }
                try? syncDirectory(batchDirectory)
            } catch {
                try? fileManager.removeItem(at: finalDirectory)
                throw error
            }
        } catch let error as WorkspaceRecoveryError {
            throw error
        } catch {
            throw WorkspaceRecoveryError.storeUnavailable(error.localizedDescription)
        }
    }

    // MARK: Listing / loading

    /// O(1) lookup by entry ID.
    func loadEntry(_ id: UUID) throws -> (entry: WorkspaceRecoveryEntry, directory: URL) {
        let repository = try repositoryURL()
        guard fileManager.fileExists(atPath: entriesURL(repository).path) else {
            throw WorkspaceRecoveryError.entryNotFound(id)
        }
        try ensureRealDirectory(entriesURL(repository), create: false, privateDirectory: true)
        let candidate = entriesURL(repository).appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        var info = stat()
        guard lstat(candidate.path, &info) == 0 else { throw WorkspaceRecoveryError.entryNotFound(id) }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw WorkspaceRecoveryError.corrupted("Recovery entry directory is invalid")
        }
        let entry = try readEntry(in: candidate)
        guard entry.id == id else { throw WorkspaceRecoveryError.corrupted("Recovery entry identifier mismatch") }
        return (entry, candidate)
    }

    func listEntries(includeRestored: Bool = false) throws -> [WorkspaceRecoveryEntry] {
        let repository = try repositoryURL()
        guard fileManager.fileExists(atPath: entriesURL(repository).path) else { return [] }
        try ensureRealDirectory(entriesURL(repository), create: false, privateDirectory: true)
        let names = try fileManager.contentsOfDirectory(atPath: entriesURL(repository).path)
        var result: [WorkspaceRecoveryEntry] = []
        for name in names {
            guard let id = UUID(uuidString: name) else { continue }
            let directory = entriesURL(repository).appendingPathComponent(name, isDirectory: true)
            var info = stat()
            guard lstat(directory.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
                throw WorkspaceRecoveryError.corrupted("Recovery entry directory is invalid")
            }
            let entry = try readEntry(in: directory)
            guard entry.id == id else { throw WorkspaceRecoveryError.corrupted("Recovery entry identity mismatch") }
            if !includeRestored && entry.isRestored { continue }
            result.append(entry)
        }
        return Self.sortedNewestFirst(result)
    }

    /// Lists only one batch's markers, then loads those entries in O(batch).
    func listBatch(_ batchID: UUID, includeRestored: Bool = true) throws -> [WorkspaceRecoveryEntry] {
        let repository = try repositoryURL()
        let batchDirectory = batchesURL(repository).appendingPathComponent(batchID.uuidString.lowercased(), isDirectory: true)
        guard fileManager.fileExists(atPath: batchDirectory.path) else { return [] }
        var info = stat()
        guard lstat(batchDirectory.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR) else {
            throw WorkspaceRecoveryError.corrupted("Recovery batch directory is invalid")
        }
        let markers = try fileManager.contentsOfDirectory(atPath: batchDirectory.path)
        var result: [WorkspaceRecoveryEntry] = []
        for marker in markers where marker.hasSuffix(".batch") {
            let raw = String(marker.dropLast(".batch".count))
            guard let id = UUID(uuidString: raw) else { continue }
            let loaded = try loadEntry(id).entry
            guard loaded.batchID == batchID else {
                throw WorkspaceRecoveryError.corrupted("Recovery batch marker does not match its entry")
            }
            if !includeRestored && loaded.isRestored { continue }
            result.append(loaded)
        }
        return Self.sortedNewestFirst(result)
    }

    static func sortedNewestFirst(_ entries: [WorkspaceRecoveryEntry]) -> [WorkspaceRecoveryEntry] {
        entries.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            if lhs.sequence != rhs.sequence { return lhs.sequence > rhs.sequence }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private func readEntry(in directory: URL) throws -> WorkspaceRecoveryEntry {
        let url = directory.appendingPathComponent("entry.json")
        let attributes = try? fileManager.attributesOfItem(atPath: url.path)
        guard let size = (attributes?[.size] as? NSNumber)?.intValue, size >= 0, size <= Self.maximumEntryMetadataBytes else {
            throw WorkspaceRecoveryError.corrupted("Recovery metadata is missing or oversized")
        }
        do {
            let data = try Data(contentsOf: url)
            let record = try JSONDecoder().decode(StoredRecoveryRecord.self, from: data)
            guard record.version == Self.formatVersion, record.rootKey == rootKey,
                  !record.entry.path.isEmpty, record.entry.sha256.count == 64 else {
                throw WorkspaceRecoveryError.corrupted("Recovery record belongs to another workspace or is incomplete")
            }
            return record.entry
        } catch let error as WorkspaceRecoveryError {
            throw error
        } catch {
            throw WorkspaceRecoveryError.corrupted("Recovery metadata could not be decoded")
        }
    }

    /// Reclaims payload bytes after a successful restore while retaining the
    /// small receipt so batch retries skip already-restored items idempotently.
    func markRestored(_ entry: WorkspaceRecoveryEntry, in directory: URL, at date: Date = Date()) throws {
        var updated = entry
        updated.restoredAt = date
        let record = StoredRecoveryRecord(version: Self.formatVersion, rootKey: rootKey, entry: updated)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data: Data
        do { data = try encoder.encode(record) } catch {
            throw WorkspaceRecoveryError.storeUnavailable("Could not encode recovery receipt.")
        }
        do {
            try data.write(to: directory.appendingPathComponent("entry.json"), options: .atomic)
            try? fileManager.removeItem(at: directory.appendingPathComponent("payload"))
            try? fileManager.removeItem(at: directory.appendingPathComponent("companion"))
            try? syncDirectory(directory)
        } catch {
            throw WorkspaceRecoveryError.storeUnavailable(error.localizedDescription)
        }
    }

    /// Removes an entry completely (and its batch marker). Used to roll back a
    /// capture whose mutation failed with the original intact, and by explicit
    /// user purge / expiry actions.
    func discard(_ id: UUID, batchID: UUID) throws {
        let repository = try repositoryURL()
        let entryDirectory = entriesURL(repository).appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
        if fileManager.fileExists(atPath: entryDirectory.path) {
            try fileManager.removeItem(at: entryDirectory)
        }
        let batchDirectory = batchesURL(repository).appendingPathComponent(batchID.uuidString.lowercased(), isDirectory: true)
        let marker = batchDirectory.appendingPathComponent(id.uuidString.lowercased() + ".batch")
        try? fileManager.removeItem(at: marker)
        if let remaining = try? fileManager.contentsOfDirectory(atPath: batchDirectory.path), remaining.isEmpty {
            try? fileManager.removeItem(at: batchDirectory)
        }
    }

    func payloadURL(in entryDirectory: URL, named name: String = "payload") throws -> URL {
        let url = entryDirectory.appendingPathComponent(name)
        var info = stat()
        guard lstat(url.path, &info) == 0,
              [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(info.st_mode & mode_t(S_IFMT)) else {
            throw WorkspaceRecoveryError.corrupted("Recovery payload is missing or linked")
        }
        return url
    }

    /// Lazily removes abandoned staging directories and expired entries.
    /// Never invoked on the hot write path.
    func pruneExpired(now: Date = Date()) throws -> Int {
        let repository = try repositoryURL()
        if fileManager.fileExists(atPath: stagingURL(repository).path) {
            let stale = try fileManager.contentsOfDirectory(atPath: stagingURL(repository).path)
            for name in stale {
                try? fileManager.removeItem(at: stagingURL(repository).appendingPathComponent(name))
            }
        }
        guard policy.retentionDays > 0 else { return 0 }
        let cutoff = now.addingTimeInterval(-TimeInterval(policy.retentionDays) * 86_400)
        let all = try listEntries(includeRestored: true)
        var removed = 0
        for entry in all where entry.createdAt < cutoff {
            try discard(entry.id, batchID: entry.batchID)
            removed += 1
        }
        return removed
    }

    func usage() throws -> (bytes: Int64, entryCount: Int) {
        let all = try listEntries(includeRestored: false)
        return (all.reduce(Int64(0)) { $0 + $1.byteCount }, all.count)
    }

    private func syncDirectory(_ url: URL) throws {
        #if canImport(Darwin) || canImport(Glibc)
        let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw WorkspaceRecoveryError.storeUnavailable("Could not open recovery directory.") }
        defer { _ = close(fd) }
        guard fsync(fd) == 0 else { throw WorkspaceRecoveryError.storeUnavailable("Could not flush recovery directory.") }
        #endif
    }
}

// MARK: - WorkspaceFileService recovery API & restore engine

extension WorkspaceFileService {
    /// Active (not yet restored) recovery entries for this workspace, newest first.
    public func recoveryEntries() throws -> [WorkspaceRecoveryEntry] {
        try recoveryStore.listEntries(includeRestored: false)
    }

    /// O(1) lookup of one recovery entry by ID.
    public func recoveryEntry(_ id: UUID) throws -> WorkspaceRecoveryEntry {
        try recoveryStore.loadEntry(id).entry
    }

    /// Recovery entries including already-restored receipts (for batch status UI).
    public func recoveryEntries(includeRestored: Bool) throws -> [WorkspaceRecoveryEntry] {
        try recoveryStore.listEntries(includeRestored: includeRestored)
    }

    /// Recovery entries in one batch, newest first. Includes restored receipts
    /// so `restoreRecoveryBatch` can resume safely after a partial failure.
    public func recoveryEntries(inBatch batchID: UUID) throws -> [WorkspaceRecoveryEntry] {
        try recoveryStore.listBatch(batchID, includeRestored: true)
    }

    /// Groups recovery entries by `batchID`, newest batch first, so the IDE
    /// can offer whole-batch or single-item undo. Runs only when the recovery
    /// UI asks for it, never on the file-mutation hot path.
    public func recoveryBatches() throws -> [WorkspaceRecoveryBatch] {
        let repository = try recoveryStore.repositoryURL()
        let batchesDirectory = repository.appendingPathComponent("batches", isDirectory: true)
        guard FileManager.default.fileExists(atPath: batchesDirectory.path) else { return [] }
        let names = try FileManager.default.contentsOfDirectory(atPath: batchesDirectory.path)
        var batches: [WorkspaceRecoveryBatch] = []
        for name in names {
            guard let id = UUID(uuidString: name) else { continue }
            let entries = try recoveryStore.listBatch(id, includeRestored: true)
            guard let first = entries.first else { continue }
            batches.append(WorkspaceRecoveryBatch(
                id: id, createdAt: first.createdAt,
                taskID: first.taskID, runID: first.runID, entries: entries
            ))
        }
        return batches.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    /// Active recovery payload bytes and entry count for the recovery UI.
    public func recoveryStorageUsage() throws -> (bytes: Int64, entryCount: Int) {
        try recoveryStore.usage()
    }

    /// Removes abandoned staging files and entries older than
    /// `recoveryPolicy.retentionDays` (default 7 days). Returns entries removed.
    @discardableResult
    public func pruneExpiredRecovery(now: Date = Date()) throws -> Int {
        let lock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        lock.lock(); defer { lock.unlock() }
        return try recoveryStore.pruneExpired(now: now)
    }

    /// Permanently discards one recovery entry (confirmed recovery cleanup).
    public func purgeRecovery(_ id: UUID) throws {
        let lock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        lock.lock(); defer { lock.unlock() }
        let loaded = try recoveryStore.loadEntry(id)
        try recoveryStore.discard(loaded.entry.id, batchID: loaded.entry.batchID)
    }

    /// Restores one recovery point without overwriting any existing or
    /// concurrently modified file. Restoring an already-restored entry is a
    /// safe no-op. Remote (`Network/...`) entries fail closed here and use
    /// `WorkspaceToolEnvironment.restoreNetworkRecovery`.
    public func restoreRecovery(_ id: UUID) throws {
        let lock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        lock.lock(); defer { lock.unlock() }
        try Task.checkCancellation()
        let loaded = try recoveryStore.loadEntry(id)
        try restoreEntry(loaded.entry, in: loaded.directory)
    }

    /// Restores every pending entry in `batchID` newest-first. Preflights ALL
    /// pending entries before touching disk: any conflict aborts the batch
    /// without overwriting anything. When `expectedIDs` is supplied (runtime-
    /// bound approval), the exact pending batch membership are
    /// verified under the mutation lock before anything is restored. Without
    /// `expectedIDs`, already-restored items are skipped idempotently.
    public func restoreRecoveryBatch(_ id: UUID, expectedIDs: Set<UUID>? = nil) throws {
        let lock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        lock.lock(); defer { lock.unlock() }
        try Task.checkCancellation()
        let allEntries = try recoveryStore.listBatch(id, includeRestored: true)
        guard !allEntries.isEmpty else { throw WorkspaceRecoveryError.batchNotFound(id) }
        if let expectedIDs {
            guard Set(allEntries.filter { !$0.isRestored }.map(\.id)) == expectedIDs else {
                throw WorkspaceRecoveryError.conflict(
                    path: id.uuidString.lowercased(),
                    reason: "recovery batch changed since confirmation"
                )
            }
        }
        let entries = allEntries.filter { !$0.isRestored }
        guard !entries.isEmpty else { return }
        var plans: [(WorkspaceRecoveryEntry, URL)] = []
        for entry in entries {
            let loaded = try recoveryStore.loadEntry(entry.id)
            _ = try preflightRestore(entry, in: loaded.directory)
            plans.append((entry, loaded.directory))
        }
        for (entry, directory) in plans {
            try Task.checkCancellation()
            // Re-run preflight right before each commit in case an external
            // process changed a sibling destination during an earlier restore.
            try restoreEntry(entry, in: directory)
        }
    }

    // MARK: Capture helpers used by WorkspaceFileService mutations

    /// Captures an existing regular file into a new recovery entry. Returns
    /// nil when the existing bytes already equal `expectedNewSHA256` (no-op
    /// overwrite). Throws `WorkspaceRecoveryError.storeUnavailable` on failure
    /// so the caller aborts before replacing the original.
    @discardableResult
    func captureOverwriteIfNeeded(
        at url: URL,
        path: String,
        kind: WorkspaceRecoveryKind,
        operation: String,
        expectedNewSHA256: String?,
        recovery: WorkspaceRecoveryContext?,
        cancellation: CancellationToken? = nil
    ) throws -> WorkspaceRecoveryEntry? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { return nil }
        let store = recoveryStore
        let staging = try store.makeStagingDirectory()
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        let staged = try store.stageFile(
            at: url, in: staging, maximumBytes: recoveryPolicy.maxEntryBytes,
            expectedSHA256: nil, cancellation: cancellation
        )
        if let expectedNewSHA256, staged.sha256 == expectedNewSHA256.lowercased() {
            return nil
        }
        let context = recovery ?? self.recoveryContext
        var mutableStaged = staged
        let entry = WorkspaceRecoveryEntry(
            id: UUID(), path: path, createdAt: Date(), batchID: context?.batchID ?? UUID(),
            kind: kind, taskID: context?.taskID, runID: context?.runID,
            sequence: nextSequence(), operation: operation,
            isDirectory: false, byteCount: staged.byteCount, sha256: staged.sha256,
            resultingSHA256: expectedNewSHA256?.lowercased()
        )
        try store.publish(&mutableStaged, entry: entry)
        published = true
        return entry
    }

    /// Captures a file or directory (plus any `.floecad` companion) before a
    /// recoverable delete. The published entry is durable before the caller
    /// removes the original.
    func captureDeletion(
        at url: URL,
        path: String,
        isDirectory: Bool,
        expectedSHA256: String?,
        recovery: WorkspaceRecoveryContext?,
        sequence: UInt64,
        cancellation: CancellationToken? = nil
    ) throws -> WorkspaceRecoveryEntry {
        let store = recoveryStore
        let staging = try store.makeStagingDirectory()
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        var staged: WorkspaceRecoveryStagedCapture
        if isDirectory {
            staged = try store.stageTree(at: url, in: staging, maximumBytes: recoveryPolicy.maxEntryBytes, cancellation: cancellation)
            if let companion = try CADMachiningCompanion.existingCompanion(for: url, guard: guardResolver) {
                let companionDigest = try store.stageCompanion(
                    at: companion, in: staging, maximumBytes: recoveryPolicy.maxEntryBytes, cancellation: cancellation
                )
                staged.hasCompanion = true
                staged.companionSHA256 = companionDigest
            }
            if let expectedSHA256 {
                let live = try deletionMetadata(path, cancellation: cancellation)
                guard live.sha256 == expectedSHA256 else {
                    throw WorkspaceToolError.conflict(expected: expectedSHA256, actual: live.sha256)
                }
            }
        } else {
            staged = try store.stageFile(
                at: url, in: staging, maximumBytes: recoveryPolicy.maxEntryBytes,
                expectedSHA256: expectedSHA256, cancellation: cancellation
            )
        }
        let context = recovery ?? self.recoveryContext
        var mutableStaged = staged
        let entry = WorkspaceRecoveryEntry(
            id: UUID(), path: path, createdAt: Date(), batchID: context?.batchID ?? UUID(),
            kind: .deleted, taskID: context?.taskID, runID: context?.runID,
            sequence: sequence, operation: "deleteFile",
            isDirectory: isDirectory, byteCount: staged.byteCount,
            sha256: staged.combinedSHA256, hasCompanion: staged.hasCompanion
        )
        try store.publish(&mutableStaged, entry: entry)
        published = true
        return entry
    }

    /// Publishes a recovery entry for already-verified remote bytes so a
    /// network delete can proceed only when a reliable local copy exists.
    func captureRemoteDeletion(
        identity: String? = nil,
        replacingWith digest: String? = nil,
        path: String,
        bytes: Data,
        isDirectory: Bool,
        recovery: WorkspaceRecoveryContext?,
        sequence: UInt64,
        cancellation: CancellationToken? = nil
    ) throws -> WorkspaceRecoveryEntry {
        guard bytes.count <= recoveryPolicy.maxEntryBytes else {
            throw WorkspaceRecoveryError.limitExceeded(limit: Int(recoveryPolicy.maxEntryBytes))
        }
        let store = recoveryStore
        let staging = try store.makeStagingDirectory()
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        let source = staging.appendingPathComponent("remote-source")
        try bytes.write(to: source, options: .atomic)
        var staged = try store.stageFile(
            at: source, in: staging, maximumBytes: recoveryPolicy.maxEntryBytes,
            expectedSHA256: WorkspaceFileService.sha256Hex(of: bytes), cancellation: cancellation
        )
        try? FileManager.default.removeItem(at: source)
        let context = recovery ?? self.recoveryContext
        let entry = WorkspaceRecoveryEntry(
            id: UUID(), path: path, createdAt: Date(), batchID: context?.batchID ?? UUID(),
            kind: digest == nil ? .deleted : .overwritten, taskID: context?.taskID, runID: context?.runID,
            sequence: sequence, operation: digest == nil ? "deleteFile" : "writeFile",
            isDirectory: isDirectory, isRemote: true, remoteIdentity: identity,
            byteCount: staged.byteCount, sha256: staged.sha256, resultingSHA256: digest
        )
        try store.publish(&staged, entry: entry)
        published = true
        return entry
    }

    /// Verified local payload bytes for an asynchronous network restore.
    /// Marks the entry restored only after `commit` succeeds.
    public func withVerifiedRemoteRecoveryPayload<T>(
        _ id: UUID,
        _ commit: (Data) async throws -> T
    ) async throws -> T {
        let loaded = try recoveryStore.loadEntry(id)
        let entry = loaded.entry
        guard entry.isRemote, entry.kind == .deleted || entry.kind == .overwritten else {
            throw WorkspaceRecoveryError.corrupted("Not a restorable remote file entry")
        }
        guard !entry.isRestored else {
            throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "remote entry was already restored")
        }
        let payload = try recoveryStore.payloadURL(in: loaded.directory)
        let data = try Data(contentsOf: payload)
        guard data.count == entry.byteCount, WorkspaceFileService.sha256Hex(of: data) == entry.sha256 else {
            throw WorkspaceRecoveryError.corrupted("Remote recovery payload digest mismatch")
        }
        let result = try await commit(data)
        try WorkspaceMutationLocks.lock(for: guardResolver.rootURL).withLock {
            try recoveryStore.markRestored(entry, in: loaded.directory)
        }
        return result
    }

    /// Records an already-committed move so it can be undone by moving
    /// `destinationPath` back to `path`. If the record cannot be persisted,
    /// the move is rolled back and `storeUnavailable` is thrown.
    func recordMove(
        from: String,
        to: String,
        destinationURL: URL,
        recovery: WorkspaceRecoveryContext?,
        cancellation: CancellationToken? = nil
    ) throws {
        let isDirectory = (try? destinationURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
        let digest = try liveItemDigest(at: destinationURL, includeCompanion: true, cancellation: cancellation)
        let hasCompanion = isDirectory && (try? CADMachiningCompanion.existingCompanion(for: destinationURL, guard: guardResolver)) != nil
        let store = recoveryStore
        let staging = try store.makeStagingDirectory()
        var staged = WorkspaceRecoveryStagedCapture(
            directory: staging, payloadName: "payload", sha256: digest, byteCount: 0,
            permissions: 0o755, modifiedAt: Date(), hasCompanion: hasCompanion
        )
        var published = false
        defer { if !published { try? FileManager.default.removeItem(at: staging) } }
        let context = recovery ?? self.recoveryContext
        let entry = WorkspaceRecoveryEntry(
            id: UUID(), path: from, createdAt: Date(), batchID: context?.batchID ?? UUID(),
            kind: .moved, taskID: context?.taskID, runID: context?.runID,
            sequence: nextSequence(), operation: "moveFile", destinationPath: to,
            isDirectory: isDirectory, byteCount: 0, sha256: digest, hasCompanion: hasCompanion
        )
        try store.publish(&staged, entry: entry)
        published = true
    }

    func nextSequence() -> UInt64 {
        sequenceCounter.next()
    }

    // MARK: Restore implementation

    enum RestorePlan {
        case alreadyRestored
        case recreateFile(URL)
        case recreateDirectory(URL, companion: URL?)
        case replaceFile(URL, currentSHA256: String?)
        case moveBack
    }

    func restoreEntry(_ entry: WorkspaceRecoveryEntry, in directory: URL) throws {
        let plan = try preflightRestore(entry, in: directory)
        if case .alreadyRestored = plan {
            try recoveryStore.markRestored(entry, in: directory)
            return
        }
        try executeRestore(entry, in: directory, plan: plan)
    }

    func preflightRestore(_ entry: WorkspaceRecoveryEntry, in directory: URL) throws -> RestorePlan {
        if entry.isRestored { return .alreadyRestored }
        if entry.isRemote {
            throw WorkspaceRecoveryError.unsupportedRemote(entry.path)
        }
        let store = recoveryStore
        let payloadExists = FileManager.default.fileExists(atPath: directory.appendingPathComponent("payload").path)

        switch entry.kind {
        case .deleted:
            let target = try resolveRestoreTarget(entry.path)
            if !payloadExists, pathEntryExists(target) {
                // Crash between committing the restore and writing the receipt.
                if try liveItemDigest(at: target, includeCompanion: entry.hasCompanion) == entry.sha256 {
                    return .alreadyRestored
                }
            }
            guard !pathEntryExists(target) else {
                throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "an item already exists at the original path")
            }
            guard payloadExists else { throw WorkspaceRecoveryError.corrupted("Recovery payload is missing") }
            let payload = try store.payloadURL(in: directory)
            let companionPayload = try verifiedCompanionPayload(entry, in: directory)
            let actual = try combinedPayloadDigest(payload: payload, companion: companionPayload)
            guard actual == entry.sha256 else {
                throw WorkspaceRecoveryError.corrupted("Recovery payload digest does not match its receipt")
            }
            if entry.isDirectory {
                let companionTarget: URL?
                if entry.hasCompanion {
                    let candidate = CADMachiningCompanion.directory(forCADURL: target)
                    try guardResolver.assertWritable(candidate)
                    try CADMachiningCompanion.rejectLink(candidate.deletingLastPathComponent())
                    try CADMachiningCompanion.rejectLink(candidate)
                    try assertNotFrozen(candidate)
                    guard !pathEntryExists(candidate) else {
                        throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "machining storage already exists at the destination")
                    }
                    companionTarget = candidate
                } else { companionTarget = nil }
                return .recreateDirectory(target, companion: companionTarget)
            }
            return .recreateFile(target)

        case .overwritten, .patched:
            let target = try resolveRestoreTarget(entry.path)
            let currentSHA: String?
            if pathEntryExists(target) {
                var info = stat()
                guard lstat(target.path, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                    throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "destination is no longer a regular file")
                }
                let digest = try FloeDigest.sha256Hex(ofFileAt: target, isCancelled: { Task.isCancelled })
                if !payloadExists, digest == entry.sha256 { return .alreadyRestored }
                guard let expected = entry.resultingSHA256, digest == expected else {
                    throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "file changed after this edit")
                }
                currentSHA = digest
            } else {
                if !payloadExists { return .alreadyRestored }
                currentSHA = nil
            }
            guard payloadExists else { throw WorkspaceRecoveryError.corrupted("Recovery payload is missing") }
            let payload = try store.payloadURL(in: directory)
            guard try FloeDigest.sha256Hex(ofFileAt: payload) == entry.sha256 else {
                throw WorkspaceRecoveryError.corrupted("Recovery payload digest does not match its receipt")
            }
            return .replaceFile(target, currentSHA256: currentSHA)

        case .moved:
            guard let destinationPath = entry.destinationPath else {
                throw WorkspaceRecoveryError.corrupted("Move recovery entry has no destination")
            }
            let original = try resolveRestoreTarget(entry.path)
            let moved = try resolveRestoreTarget(destinationPath)
            if !pathEntryExists(moved), pathEntryExists(original),
               try liveItemDigest(at: original, includeCompanion: entry.hasCompanion) == entry.sha256 {
                return .alreadyRestored
            }
            guard !pathEntryExists(original) else {
                throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "an item already exists at the original path")
            }
            guard pathEntryExists(moved) else {
                throw WorkspaceRecoveryError.conflict(path: destinationPath, reason: "moved item is no longer at its destination")
            }
            let digest = try liveItemDigest(at: moved, includeCompanion: entry.hasCompanion)
            guard digest == entry.sha256 else {
                throw WorkspaceRecoveryError.conflict(path: destinationPath, reason: "moved item changed after the move")
            }
            return .moveBack
        }
    }

    func executeRestore(_ entry: WorkspaceRecoveryEntry, in directory: URL, plan: RestorePlan) throws {
        let store = recoveryStore
        switch plan {
        case .alreadyRestored:
            try store.markRestored(entry, in: directory)

        case .recreateFile(let target):
            let payload = try store.payloadURL(in: directory)
            let parent = target.deletingLastPathComponent()
            try guardResolver.assertWritable(target)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = try makeSiblingStaging(in: parent)
            defer { try? FileManager.default.removeItem(at: staging) }
            let capture = try store.stageFile(at: payload, in: staging, maximumBytes: recoveryPolicy.maxEntryBytes)
            let stagedFile = staging.appendingPathComponent("payload")
            guard capture.sha256 == entry.sha256 else {
                throw WorkspaceRecoveryError.corrupted("Staged restore digest mismatch")
            }
            try assertNotFrozen(target)
            guard !pathEntryExists(target) else {
                throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "destination appeared during restore")
            }
            try FileManager.default.moveItem(at: stagedFile, to: target)
            try? FileManager.default.setAttributes([.modificationDate: capture.modifiedAt], ofItemAtPath: target.path)
            guard try FloeDigest.sha256Hex(ofFileAt: target) == entry.sha256 else {
                throw WorkspaceRecoveryError.corrupted("Restored file read-back digest mismatch")
            }
            try store.markRestored(entry, in: directory)

        case .recreateDirectory(let target, let companionTarget):
            let payload = try store.payloadURL(in: directory)
            if let companionTarget {
                let companionPayload = try store.payloadURL(in: directory, named: "companion")
                try CADMachiningCompanion.restoreDeletedPair(
                    cadPayload: payload, companionPayload: companionPayload,
                    destinationCAD: target, expectedCombinedSHA256: entry.sha256,
                    guard: guardResolver, mutationGuard: mutationGuard
                )
            } else {
                let parent = target.deletingLastPathComponent()
                try guardResolver.assertWritable(target)
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                let staging = try makeSiblingStaging(in: parent)
                defer { try? FileManager.default.removeItem(at: staging) }
                try store.copyTree(from: payload, to: staging, maximumBytes: recoveryPolicy.maxEntryBytes)
                let stagedSummary = try WorkspaceRecoveryTreeDigest.capture(of: staging, maximumBytes: recoveryPolicy.maxEntryBytes)
                guard stagedSummary.digest == entry.sha256 else {
                    throw WorkspaceRecoveryError.corrupted("Staged restore tree digest mismatch")
                }
                try assertNotFrozen(target)
                guard !pathEntryExists(target) else {
                    throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "destination appeared during restore")
                }
                try FileManager.default.moveItem(at: staging, to: target)
            }
            try store.markRestored(entry, in: directory)

        case .replaceFile(let target, let currentSHA256):
            let payload = try store.payloadURL(in: directory)
            let parent = target.deletingLastPathComponent()
            try guardResolver.assertWritable(target)
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            let staging = try makeSiblingStaging(in: parent)
            defer { try? FileManager.default.removeItem(at: staging) }
            let capture = try store.stageFile(at: payload, in: staging, maximumBytes: recoveryPolicy.maxEntryBytes)
            let stagedFile = staging.appendingPathComponent("payload")
            guard capture.sha256 == entry.sha256 else {
                throw WorkspaceRecoveryError.corrupted("Staged restore digest mismatch")
            }
            try assertNotFrozen(target)
            if let currentSHA256 {
                let now = try FloeDigest.sha256Hex(ofFileAt: target)
                guard now == currentSHA256 else {
                    throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "file changed during restore")
                }
                guard rename(stagedFile.path, target.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            } else {
                guard !pathEntryExists(target) else {
                    throw WorkspaceRecoveryError.conflict(path: entry.path, reason: "destination appeared during restore")
                }
                try FileManager.default.moveItem(at: stagedFile, to: target)
            }
            try? FileManager.default.setAttributes([.modificationDate: capture.modifiedAt], ofItemAtPath: target.path)
            guard try FloeDigest.sha256Hex(ofFileAt: target) == entry.sha256 else {
                throw WorkspaceRecoveryError.corrupted("Restored file read-back digest mismatch")
            }
            try store.markRestored(entry, in: directory)

        case .moveBack:
            guard let destinationPath = entry.destinationPath else {
                throw WorkspaceRecoveryError.corrupted("Move recovery entry has no destination")
            }
            try performMove(destinationPath, to: entry.path, recovery: nil, cancellation: nil, recording: false)
            try store.markRestored(entry, in: directory)
        }
    }

    private func makeSiblingStaging(in parent: URL) throws -> URL {
        let staging = parent.appendingPathComponent(".floe-restore-" + UUID().uuidString.lowercased(), isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false)
        } catch {
            throw WorkspaceRecoveryError.storeUnavailable(error.localizedDescription)
        }
        return staging
    }

    func liveItemDigest(at url: URL, includeCompanion: Bool, cancellation: CancellationToken? = nil) throws -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw WorkspaceToolError.notFound(url.lastPathComponent) }
        let kind = info.st_mode & mode_t(S_IFMT)
        if kind == mode_t(S_IFREG) {
            return try FloeDigest.sha256Hex(ofFileAt: url, isCancelled: { cancellation?.isCancelled == true || Task.isCancelled })
        }
        guard kind == mode_t(S_IFDIR) else {
            throw WorkspaceRecoveryError.corrupted("Linked or special items cannot enter recovery storage")
        }
        let tree = try WorkspaceRecoveryTreeDigest.capture(of: url, maximumBytes: recoveryPolicy.maxEntryBytes, cancellation: cancellation)
        if includeCompanion, let companion = try CADMachiningCompanion.existingCompanion(for: url, guard: guardResolver) {
            let sidecar = try WorkspaceRecoveryTreeDigest.capture(of: companion, maximumBytes: recoveryPolicy.maxEntryBytes, cancellation: cancellation)
            return FloeDigest.sha256Hex(Data("cad-pair\0\(tree.digest)\0\(sidecar.digest)".utf8))
        }
        return tree.digest
    }

    private func verifiedCompanionPayload(_ entry: WorkspaceRecoveryEntry, in directory: URL) throws -> URL? {
        guard entry.hasCompanion else { return nil }
        return try recoveryStore.payloadURL(in: directory, named: "companion")
    }

    private func combinedPayloadDigest(payload: URL, companion: URL?) throws -> String {
        var info = stat()
        guard lstat(payload.path, &info) == 0 else { throw WorkspaceRecoveryError.corrupted("Recovery payload is missing") }
        let kind = info.st_mode & mode_t(S_IFMT)
        let primary: String
        if kind == mode_t(S_IFREG) {
            primary = try FloeDigest.sha256Hex(ofFileAt: payload)
        } else if kind == mode_t(S_IFDIR) {
            primary = try WorkspaceRecoveryTreeDigest.capture(of: payload, maximumBytes: recoveryPolicy.maxEntryBytes).digest
        } else {
            throw WorkspaceRecoveryError.corrupted("Recovery payload is not a regular file or directory")
        }
        guard let companion else { return primary }
        let sidecar = try WorkspaceRecoveryTreeDigest.capture(of: companion, maximumBytes: recoveryPolicy.maxEntryBytes).digest
        return FloeDigest.sha256Hex(Data("cad-pair\0\(primary)\0\(sidecar)".utf8))
    }

    /// Resolves a restore destination with strict no-symlink ancestor checks
    /// (matching `importUserFile`), root containment, reserved-store exclusion
    /// and the design-freeze/original-protection gate.
    func resolveRestoreTarget(_ path: String) throws -> URL {
        let url = try guardResolver.resolve(path)
        try rejectWorkspaceRootMutation(url, operation: "restore")
        let normalized = (path.trimmingCharacters(in: .whitespaces) as NSString).standardizingPath
        var cursor = guardResolver.rootURL
        for component in normalized.split(separator: "/") {
            cursor.appendPathComponent(String(component))
            var info = stat()
            if lstat(cursor.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) != S_IFLNK else {
                    throw WorkspaceRecoveryError.conflict(path: path, reason: "destination path contains a symbolic link")
                }
            } else if errno != ENOENT {
                throw WorkspaceToolError.escapesRoot(path)
            }
        }
        try assertNotFrozen(url)
        return url
    }

    func pathEntryExists(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
    }
}

/// Hybrid logical clock (microseconds since 1970, monotonically incremented
/// within the process) so reverse-order batch unwinding stays exact across
/// multiple service instances and reopens.
final class WorkspaceRecoverySequenceCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        let now = UInt64(max(0, Date().timeIntervalSince1970) * 1_000_000)
        value = max(value &+ 1, now)
        return value
    }
}
