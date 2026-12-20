// FloeAndroidWorkspaceTools — P03 RUNNING bidirectional delta sync + recoverable trash.
//
// This extension lets an ALREADY-IMPORTED
// `WorkspaceTransferEngine` session run bounded live delta passes while Linux
// workloads keep running (no global runtime-UID quiescence required), without
// ever inferring deletion from absence:
//
//   Guest -> Core: `liveExportBegin` -> `exportStage` (existing PFD streaming)
//                  -> `liveExportCommit(tombstones:)`. Only staged entries and
//                  EXPLICIT tombstones that still match the session baseline
//                  are committed; every deletion moves the Core bytes into the
//                  recoverable `WorkspaceTrashStore` BEFORE unlinking.
//   Core -> Guest: `liveImportBegin(cursor:)` (fast metadata-fingerprint scan;
//                  SHA-256 only for changed/new files) -> `liveImportHeader` /
//                  `liveImportOpenData(token:index:)` -> `liveImportCommit`.
//                  Only entries the runtime actually verified+installed are
//                  adopted into `session.baseline`, so neither side echoes.
//
// Authorization assumptions (unchanged from G03/G04):
//  * `recheck(session, full:)` runs at every phase boundary (HMAC grant proof,
//    accepted root epoch, original run/operation currency).
//  * `hooks.commitGateProvider()` must return a real gate before ANY Core
//    mutation; absent/refusing gate aborts with zero destination writes.
//  * `hooks.dirtyPathsProvider(workspaceID)` protects unconfirmed editor
//    drafts from overwrite/deletion.
//  * All file effects run under `ManagedFileMutationLock.shared` with
//    no-follow descriptor verification and `AtomicFileCommitter` CAS.

import Foundation
import FloeCore
import FloeTools
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif

public enum WorkspaceLiveLimits {
    public static let batchEntries = 128
    public static let maxTombstones = 128
    public static let defaultRetentionDays = 7
    public static let minRetentionDays = 1
    public static let maxRetentionDays = 90
    public static let daySeconds: Int64 = 86_400
}

// MARK: - Fast scan fingerprint (READ-SIDE skip hint ONLY; never write trust)

struct WorkspaceLiveFingerprint: Equatable {
    let kind: WorkspaceBaselineEntry.Kind
    let size: Int64
    let mtimeSeconds: Int64
    let changeStamp: Int64

    static func stamp(_ path: String) -> Int64? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        #if canImport(Darwin)
        let changed = info.st_ctimespec
        #else
        let changed = info.st_ctim
        #endif
        return Int64(changed.tv_sec) &* 1_000_000_000 &+ Int64(changed.tv_nsec)
    }
}

struct WorkspaceLiveImportRecord {
    let entry: WorkspaceBaselineEntry
    let change: String // "created" | "modified" | "deleted"
}

// MARK: - Recoverable local trash (Core-side authoritative store)

public struct WorkspaceTrashItem: Sendable, Equatable {
    public let trashID: String
    public let relativePath: String
    public let kind: String
    public let size: Int64
    public let sha256: String
    public let linkTarget: String?
    public let deletedAtSeconds: Int64
    public let source: String

    public func dictionaryValue(retentionDays: Int) -> [String: Any] {
        [
            "trashID": trashID,
            "path": relativePath,
            "kind": kind,
            "size": size,
            "sha256": sha256,
            "linkTarget": linkTarget ?? NSNull(),
            "deletedAtMs": deletedAtSeconds * 1_000,
            "expiresAtMs": (deletedAtSeconds + Int64(retentionDays) * WorkspaceLiveLimits.daySeconds) * 1_000,
            "source": source,
        ]
    }
}

/// Per-workspace recoverable trash at `<storageRoot>/WorkspaceTrash/<workspaceID>`.
/// Unresolved conflict copies and unsaved drafts NEVER enter this store and
/// are never expired by its retention clock.
public final class WorkspaceTrashStore: @unchecked Sendable {
    public let workspaceRoot: String
    public let workspaceID: UUID
    public let trashRoot: String
    public let budgets: WorkspaceTransferBudgets
    // UI, terminal and model instantiate the store independently. Serialize
    // their mutations per workspace, with the managed writer lock first.
    private static let locks = (0..<32).map { _ in NSLock() }
    private var lock: NSLock { Self.locks[workspaceID.hashValue & 31] }

    public init(workspaceRoot: String, workspaceID: UUID, storageRoot: String,
                budgets: WorkspaceTransferBudgets = .defaults) {
        self.workspaceRoot = workspaceRoot
        self.workspaceID = workspaceID
        self.trashRoot = storageRoot + "/WorkspaceTrash/" + workspaceID.uuidString
        self.budgets = budgets
    }

    /// Derives `<storageRoot>` from the engine's `<storageRoot>/WorkspaceTransfers`.
    public static func storageRoot(fromTransferRoot transferRoot: String) -> String {
        (transferRoot as NSString).deletingLastPathComponent
    }

    private var policyURL: URL { URL(fileURLWithPath: trashRoot + "/policy.json") }
    private var itemsDirectory: String { trashRoot + "/items" }

    public func retentionDays() -> Int {
        lock.lock(); defer { lock.unlock() }
        return readPolicyLocked()
    }

    @discardableResult
    public func setRetentionDays(_ days: Int, nowSeconds: Int64 = Int64(Date().timeIntervalSince1970)) throws -> Int {
        guard days >= WorkspaceLiveLimits.minRetentionDays, days <= WorkspaceLiveLimits.maxRetentionDays else {
            throw WorkspaceTransferError.malformed
        }
        lock.lock(); defer { lock.unlock() }
        try ensureDirectoriesLocked()
        try writeJSONAtomicallyLocked(["retentionDays": days], to: policyURL.path)
        _ = sweepExpiredLocked(nowSeconds: nowSeconds, retentionDays: days)
        return days
    }

    /// Durably COPIES the file/symlink/directory tree into the trash BEFORE
    /// the caller unlinks anything. The original is NEVER moved or renamed
    /// here: a failure at ANY step (hash, copy, metadata fsync, publish)
    /// removes only our staging copy and leaves the original intact for the
    /// subsequent CAS/committer check.
    @discardableResult
    public func preserveBeforeDelete(relativePath: String, kind: WorkspaceBaselineEntry.Kind,
                                     linkTarget: String? = nil, source: String,
                                     nowSeconds: Int64 = Int64(Date().timeIntervalSince1970)) throws -> WorkspaceTrashItem {
        guard ["user", "guest", "core"].contains(source),
              (try? WorkspaceRelativePath.validate(relativePath, budgets: budgets)) != nil else {
            throw WorkspaceTransferError.pathUnsafe(code: "trashPath")
        }
        lock.lock(); defer { lock.unlock() }
        try ensureDirectoriesLocked()
        let trashID = Self.newID()
        let staging = trashRoot + "/.staging-" + trashID
        let published = itemsDirectory + "/" + trashID
        guard mkdir(staging, 0o700) == 0 else {
            throw WorkspaceTransferError.ioFailed(stage: "trashStage", errnoCode: Int32(errno))
        }
        var keepStaging = false
        defer { if !keepStaging { removeTreeNoFollow(staging) } }
        let sourcePath = workspaceRoot + "/" + relativePath
        let payloadPath = staging + "/payload"
        var size: Int64 = 0
        var digest = ""
        var actualLink: String? = nil
        switch kind {
        case .file:
            let fd = try openNoFollow(sourcePath)
            let hashed = WorkspaceDigest.sha256Hex(fromFd: fd, frameBytes: 65_536, isCancelled: { false })
            close(fd)
            guard case .success(let outcome) = hashed else {
                throw WorkspaceTransferError.ioFailed(stage: "trashHash", errnoCode: 5)
            }
            size = outcome.1; digest = outcome.0
            guard let copied = try? copyVerifiedFile(from: sourcePath, to: payloadPath, expectedSHA: digest),
                  copied == size else {
                throw WorkspaceTransferError.ioFailed(stage: "trashCopy", errnoCode: Int32(errno))
            }
        case .directory:
            guard WorkspaceNoFollow.kind(sourcePath) == .directory,
                  copyDirectoryTreeNoFollow(from: sourcePath, to: payloadPath, size: &size) else {
                throw WorkspaceTransferError.ioFailed(stage: "trashCopyDir", errnoCode: Int32(errno))
            }
        case .symlink:
            guard let target = linkTarget ?? WorkspaceNoFollow.readlink(sourcePath, limit: 2_048),
                  WorkspaceRelativePath.classifyLinkTarget(target, linkComponents: relativePath.split(separator: "/").map(String.init), budgets: budgets) == .relativeContained else {
                throw WorkspaceTransferError.pathUnsafe(code: "trashLinkEscape")
            }
            guard symlink(target, payloadPath) == 0 else {
                throw WorkspaceTransferError.ioFailed(stage: "trashSymlink", errnoCode: Int32(errno))
            }
            actualLink = target
        }
        let item = WorkspaceTrashItem(trashID: trashID, relativePath: relativePath, kind: kind.rawValue,
                                      size: size, sha256: digest, linkTarget: actualLink,
                                      deletedAtSeconds: nowSeconds, source: source)
        try writeJSONAtomicallyLocked([
            "trashID": item.trashID, "path": item.relativePath, "kind": item.kind,
            "size": item.size, "sha256": item.sha256, "linkTarget": item.linkTarget ?? NSNull(),
            "deletedAtSeconds": item.deletedAtSeconds, "source": item.source,
        ], to: staging + "/entry.json")
        _ = WorkspaceNoFollow.fsyncDirectory(staging)
        guard WorkspaceNoFollow.kind(published) == .missing, rename(staging, published) == 0 else {
            throw WorkspaceTransferError.ioFailed(stage: "trashPublish", errnoCode: Int32(errno))
        }
        _ = WorkspaceNoFollow.fsyncDirectory(itemsDirectory)
        keepStaging = true
        return item
    }

    /// Preserves bytes streamed from the RUNTIME guest (PFD) before the guest
    /// unlinks its copy, so the user-visible Core trash holds a verified copy.
    @discardableResult
    public func preserveStreamedGuestFile(relativePath: String, size: Int64, sha256: String,
                                          dataFd: Int32, nowSeconds: Int64 = Int64(Date().timeIntervalSince1970)) throws -> WorkspaceTrashItem {
        guard (try? WorkspaceRelativePath.validate(relativePath, budgets: budgets)) != nil, size >= 0,
              sha256.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
            throw WorkspaceTransferError.malformed
        }
        lock.lock(); defer { lock.unlock() }
        try ensureDirectoriesLocked()
        let trashID = Self.newID()
        let staging = trashRoot + "/.staging-" + trashID
        let published = itemsDirectory + "/" + trashID
        guard mkdir(staging, 0o700) == 0 else {
            throw WorkspaceTransferError.ioFailed(stage: "trashStage", errnoCode: Int32(errno))
        }
        var keepStaging = false
        defer { if !keepStaging { removeTreeNoFollow(staging) } }
        let payloadPath = staging + "/payload"
        let outFd = open(payloadPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard outFd >= 0 else { throw WorkspaceTransferError.ioFailed(stage: "trashOpen", errnoCode: Int32(errno)) }
        let copied = WorkspaceStreamCopier.copy(fromFd: dataFd, toFd: outFd, frameBytes: 65_536,
                                                maximumBytes: max(size, 1), isCancelled: { false },
                                                reserveGate: { _ in nil })
        close(outFd)
        guard case .success(let outcome) = copied, outcome.bytes == size, outcome.sha256 == sha256 else {
            throw WorkspaceTransferError.ioFailed(stage: "trashStreamMismatch", errnoCode: 5)
        }
        let item = WorkspaceTrashItem(trashID: trashID, relativePath: relativePath, kind: "file",
                                      size: size, sha256: sha256, linkTarget: nil,
                                      deletedAtSeconds: nowSeconds, source: "guest")
        try writeJSONAtomicallyLocked([
            "trashID": item.trashID, "path": item.relativePath, "kind": item.kind,
            "size": item.size, "sha256": item.sha256, "linkTarget": NSNull(),
            "deletedAtSeconds": item.deletedAtSeconds, "source": item.source,
        ], to: staging + "/entry.json")
        _ = WorkspaceNoFollow.fsyncDirectory(staging)
        guard rename(staging, published) == 0 else {
            throw WorkspaceTransferError.ioFailed(stage: "trashPublish", errnoCode: Int32(errno))
        }
        _ = WorkspaceNoFollow.fsyncDirectory(itemsDirectory)
        keepStaging = true
        return item
    }

    public func snapshot(nowSeconds: Int64 = Int64(Date().timeIntervalSince1970)) throws -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        let days = readPolicyLocked()
        _ = sweepExpiredLocked(nowSeconds: nowSeconds, retentionDays: days)
        let items = readItemsLocked().sorted { ($0.deletedAtSeconds, $0.trashID) > ($1.deletedAtSeconds, $1.trashID) }
        return [
            "retentionDays": days,
            "totalBytes": items.reduce(Int64(0)) { $0 + $1.size },
            "items": items.map { $0.dictionaryValue(retentionDays: days) },
        ]
    }

    /// Restores without overwriting: an occupied target returns
    /// `["ok": false, "code": "restoreConflict", "suggestedPath": ...]`.
    public func restore(trashID: String, destination: String? = nil,
                        isDirty: (String) -> Bool = { _ in false }) throws -> [String: Any] {
        guard trashID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else {
            throw WorkspaceTransferError.malformed
        }
        ManagedFileMutationLock.shared.lock()
        defer { ManagedFileMutationLock.shared.unlock() }
        lock.lock(); defer { lock.unlock() }
        let directory = itemsDirectory + "/" + trashID
        guard let item = readItemLocked(directory) else {
            return ["ok": false, "code": "notFound"]
        }
        let targetRelative = destination ?? item.relativePath
        guard (try? WorkspaceRelativePath.validate(targetRelative, budgets: budgets)) != nil else {
            return ["ok": false, "code": "pathUnsafe"]
        }
        if isDirty(targetRelative) { return ["ok": false, "code": "dirtyDraft"] }
        let target = workspaceRoot + "/" + targetRelative
        if WorkspaceNoFollow.kind(target) != .missing {
            return ["ok": false, "code": "restoreConflict",
                    "suggestedPath": suggestAvailableNameLocked(item.relativePath)]
        }
        let payload = directory + "/payload"
        if item.kind == "symlink" {
            guard let link = item.linkTarget, WorkspaceNoFollow.readlink(payload, limit: 2048) == link,
                  WorkspaceRelativePath.classifyLinkTarget(link, linkComponents: targetRelative.split(separator: "/").map(String.init), budgets: budgets) == .relativeContained
            else { return ["ok": false, "code": "pathUnsafe"] }
        }
        if item.kind == "file" {
            let fd = try openNoFollow(payload)
            let hashed = WorkspaceDigest.sha256Hex(fromFd: fd, frameBytes: 65_536, isCancelled: { false })
            close(fd)
            guard case .success(let outcome) = hashed, outcome.0 == item.sha256, outcome.1 == item.size else {
                return ["ok": false, "code": "payloadDigestMismatch"]
            }
        }
        var parent = workspaceRoot
        for component in targetRelative.split(separator: "/").dropLast() {
            parent += "/" + component
            switch WorkspaceNoFollow.kind(parent) {
            case .directory: continue
            case .missing:
                guard mkdir(parent, 0o755) == 0 else { return ["ok": false, "code": "parentUnavailable"] }
            default: return ["ok": false, "code": "parentNotDirectory"]
            }
        }
        // Re-check after preparing the destination hierarchy.
        guard WorkspaceNoFollow.kind(target) == .missing else {
            return ["ok": false, "code": "restoreConflict",
                    "suggestedPath": suggestAvailableNameLocked(targetRelative)]
        }
        guard rename(payload, target) == 0 else { return ["ok": false, "code": "restoreMoveFailed"] }
        _ = WorkspaceNoFollow.fsyncDirectory((target as NSString).deletingLastPathComponent)
        removeTreeNoFollow(directory)
        return ["ok": true, "restoredPath": targetRelative]
    }

    public func purge(itemID: String? = nil, confirmed: Bool) throws -> [String: Any] {
        guard confirmed else { throw WorkspaceTransferError.commitRefused(code: "confirmationRequired") }
        lock.lock(); defer { lock.unlock() }
        let targets: [WorkspaceTrashItem]
        if let itemID {
            guard itemID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else {
                return ["ok": true, "removed": 0, "reclaimedBytes": 0]
            }
            targets = readItemLocked(itemsDirectory + "/" + itemID).map { [$0] } ?? []
        } else {
            targets = readItemsLocked()
        }
        var removed = 0
        var reclaimed: Int64 = 0
        for item in targets where removeTreeNoFollow(itemsDirectory + "/" + item.trashID) {
            removed += 1; reclaimed += item.size
        }
        let remaining = readItemsLocked().reduce(Int64(0)) { $0 + $1.size }
        return ["ok": true, "removed": removed, "reclaimedBytes": reclaimed, "totalBytes": remaining]
    }

    public func suggestAvailableName(_ relativePath: String) -> String {
        lock.lock(); defer { lock.unlock() }
        return suggestAvailableNameLocked(relativePath)
    }

    // MARK: Trash internals (lock held)

    private func readPolicyLocked() -> Int {
        guard let data = try? Data(floeContentsOf: policyURL),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let days = (obj["retentionDays"] as? NSNumber)?.intValue,
              days >= WorkspaceLiveLimits.minRetentionDays, days <= WorkspaceLiveLimits.maxRetentionDays else {
            return WorkspaceLiveLimits.defaultRetentionDays
        }
        return days
    }

    private func ensureDirectoriesLocked() throws {
        try FileManager.default.createDirectory(atPath: itemsDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func readItemsLocked() -> [WorkspaceTrashItem] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: itemsDirectory)) ?? []
        return names.compactMap { name in
            guard !name.hasPrefix(".staging-") else { return nil }
            return readItemLocked(itemsDirectory + "/" + name)
        }
    }

    private func readItemLocked(_ directory: String) -> WorkspaceTrashItem? {
        guard WorkspaceNoFollow.kind(directory) == .directory,
              let data = try? Data(floeContentsOf: URL(fileURLWithPath: directory + "/entry.json")),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = obj["trashID"] as? String, id == (directory as NSString).lastPathComponent,
              id.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil,
              let path = obj["path"] as? String, (try? WorkspaceRelativePath.validate(path, budgets: budgets)) != nil,
              let kind = obj["kind"] as? String, ["file", "directory", "symlink"].contains(kind),
              let size = (obj["size"] as? NSNumber)?.int64Value, size >= 0,
              let deleted = (obj["deletedAtSeconds"] as? NSNumber)?.int64Value, deleted > 0,
              let source = obj["source"] as? String, ["user", "guest", "core"].contains(source) else { return nil }
        let digest = obj["sha256"] as? String ?? ""
        if kind == "file", digest.range(of: "^[0-9a-f]{64}$", options: .regularExpression) == nil { return nil }
        return WorkspaceTrashItem(trashID: id, relativePath: path, kind: kind, size: size,
                                  sha256: kind == "file" ? digest : "",
                                  linkTarget: obj["linkTarget"] as? String,
                                  deletedAtSeconds: deleted, source: source)
    }

    private func sweepExpiredLocked(nowSeconds: Int64, retentionDays: Int) -> (Int, Int64) {
        let cutoff = nowSeconds - Int64(retentionDays) * WorkspaceLiveLimits.daySeconds
        var removed = 0
        var bytes: Int64 = 0
        for item in readItemsLocked() where item.deletedAtSeconds <= cutoff {
            if removeTreeNoFollow(itemsDirectory + "/" + item.trashID) {
                removed += 1; bytes += item.size
            }
        }
        if removed > 0 { _ = WorkspaceNoFollow.fsyncDirectory(itemsDirectory) }
        return (removed, bytes)
    }

    private func suggestAvailableNameLocked(_ relativePath: String) -> String {
        let ns = relativePath as NSString
        let leaf = ns.lastPathComponent
        let parent = ns.deletingLastPathComponent
        let dot = leaf.lastIndex(of: ".").flatMap { $0 > leaf.startIndex ? $0 : nil }
        let stem = dot.map { String(leaf[..<$0]) } ?? leaf
        let ext = dot.map { String(leaf[$0...]) } ?? ""
        for ordinal in 1...999 {
            let candidateLeaf = "\(stem) (\(ordinal))\(ext)"
            let candidate = parent.isEmpty || parent == "." ? candidateLeaf : parent + "/" + candidateLeaf
            if WorkspaceNoFollow.kind(workspaceRoot + "/" + candidate) == .missing { return candidate }
        }
        return parent.isEmpty || parent == "." ? "\(stem)-restored\(ext)" : parent + "/\(stem)-restored\(ext)"
    }

    private func writeJSONAtomicallyLocked(_ object: [String: Any], to path: String) throws {
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        let temp = path + ".tmp-" + Self.newID()
        let fd = open(temp, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw WorkspaceTransferError.ioFailed(stage: "trashMetaOpen", errnoCode: Int32(errno)) }
        var written = 0
        var writeError: Int32 = 0
        data.withUnsafeBytes { raw in
            while written < raw.count {
                let n = write(fd, raw.baseAddress!.advanced(by: written), raw.count - written)
                if n < 0 { if errno == EINTR { continue }; writeError = Int32(errno); break }
                written += n
            }
        }
        if writeError == 0, fsync(fd) != 0 { writeError = Int32(errno) }
        close(fd)
        if writeError != 0 || rename(temp, path) != 0 {
            unlink(temp)
            throw WorkspaceTransferError.ioFailed(stage: "trashMetaWrite", errnoCode: writeError == 0 ? Int32(errno) : writeError)
        }
        _ = WorkspaceNoFollow.fsyncDirectory((path as NSString).deletingLastPathComponent)
    }

    private func openNoFollow(_ path: String) throws -> Int32 {
        switch WorkspaceNoFollow.openRegularNoFollow(path) {
        case .success(let fd): return fd
        case .failure(let error): throw error
        }
    }

    private func copyVerifiedFile(from: String, to: String, expectedSHA: String) throws -> Int64? {
        let inFd = try openNoFollow(from)
        defer { close(inFd) }
        let outFd = open(to, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard outFd >= 0 else { return nil }
        let result = WorkspaceStreamCopier.copy(fromFd: inFd, toFd: outFd, frameBytes: 65_536,
                                                maximumBytes: 1 << 30, isCancelled: { false },
                                                reserveGate: { _ in nil })
        if fsync(outFd) != 0 { close(outFd); unlink(to); return nil }
        close(outFd)
        guard case .success(let outcome) = result, outcome.sha256 == expectedSHA else { return nil }
        return outcome.bytes
    }

    /// Recursive NO-FOLLOW directory copy for trash recovery. Directories containing
    /// links fail closed, regular files are copied+fsynced,
    /// and special files fail the copy (never silently dropped).
    private func copyDirectoryTreeNoFollow(from source: String, to target: String, size: inout Int64) -> Bool {
        guard mkdir(target, 0o700) == 0 else { return false }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: source) else { return false }
        for name in names {
            let src = source + "/" + name
            let dst = target + "/" + name
            guard let meta = WorkspaceNoFollow.metadata(src) else { return false }
            switch meta.kind {
            case .directory:
                if !copyDirectoryTreeNoFollow(from: src, to: dst, size: &size) { return false }
            case .file:
                let fd: Int32
                switch WorkspaceNoFollow.openRegularNoFollow(src) {
                case .success(let value): fd = value
                case .failure: return false
                }
                let hashed = WorkspaceDigest.sha256Hex(fromFd: fd, frameBytes: 65_536, isCancelled: { false })
                close(fd)
                guard case .success(let outcome) = hashed,
                      let copied = try? copyVerifiedFile(from: src, to: dst, expectedSHA: outcome.0),
                      copied == outcome.1, copied <= budgets.totalBytes - size else { return false }
                size += copied
            case .symlink:
                // A directory may be restored at a shallower depth, where
                // a previously valid parent-relative link could escape.
                return false
            default:
                return false
            }
        }
        return WorkspaceNoFollow.fsyncDirectory(target)
    }

    @discardableResult
    private func removeTreeNoFollow(_ path: String) -> Bool {
        switch WorkspaceNoFollow.kind(path) {
        case .missing: return true
        case .directory:
            return (try? FileManager.default.removeItem(atPath: path)) != nil
        default:
            return unlink(path) == 0
        }
    }

    private static func newID() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...UInt8.max) }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - WorkspaceTransferEngine running delta entry points

extension WorkspaceTransferEngine {
    /// Guest -> Core: opens a bounded live delta staging window on an imported
    /// session WITHOUT settling or closing it.
    public func liveExportBegin(sessionKey: String) throws -> [String: Any] {
        guard let session = fetch(sessionKey) else { throw WorkspaceTransferError.noSession }
        try recheck(session, full: true)
        session.lock.lock()
        defer { session.lock.unlock() }
        guard session.importApplied, session.state == .baselineReady || session.state == .liveExporting else {
            throw WorkspaceTransferError.malformed
        }
        session.state = .liveExporting
        session.received.removeAll()
        session.receivedBySeq.removeAll()
        session.stagingTotalBytes = 0
        // Keep staging filenames unique across live passes and the final export.
        try session.journal.append(["record": "liveExportBegin"])
        return ["ok": true, "state": "staging", "budgets": session.binding.budgets.dictionaryValue]
    }

    /// Guest -> Core: commits ONLY the staged entries + EXPLICIT tombstones.
    /// Absence from the staged set NEVER deletes anything.
    public func liveExportCommit(sessionKey: String, request: [String: Any]) throws -> [String: Any] {
        guard let session = fetch(sessionKey) else { throw WorkspaceTransferError.noSession }
        try recheck(session, full: true)
        session.lock.lock()
        guard session.state == .liveExporting, let baseline = session.baseline else {
            session.lock.unlock(); throw WorkspaceTransferError.malformed
        }
        let received = session.received
        session.lock.unlock()

        let rawTombstones = (request["tombstones"] as? [[String: Any]]) ?? []
        guard rawTombstones.count <= WorkspaceLiveLimits.maxTombstones else {
            throw WorkspaceTransferError.budgetExceeded(code: "tombstones")
        }
        let binding = session.binding
        let dirtyPaths = hooks?.dirtyPathsProvider(binding.workspaceID) ?? []
        let trash = makeTrashStore(for: binding)

        // Fresh Core scan (actual bytes, no-follow).
        let currentScan = try WorkspaceBaselineScanner.scan(
            workspaceRoot: binding.workspaceRootPath,
            manifestPath: session.paths.sessionDirectory + "/live-current.jsonl",
            budgets: binding.budgets,
            isCancelled: { [weak self, weak session] in
                guard let self, let session else { return true }
                return isAbortedForLive(session)
            })
        var current: [String: WorkspaceBaselineEntry] = [:]
        for (key, entry) in currentScan.entries { current[key] = entry }

        // Three-way plan over STAGED entries only (never walks baseline for
        // implicit deletions).
        let receivedPaths = Set(received.map { $0.relativePath })
        var stagedBaseline = WorkspaceBaselineScan()
        stagedBaseline.entries = baseline.entries.filter { receivedPaths.contains($0.key) }
        let stagedPlan = try WorkspaceCommitPlanner.plan(
            baseline: stagedBaseline,
            received: received, current: current, budgets: binding.budgets)

        var tombstoneActions: [WorkspacePlannedAction] = []
        var tombstoneProofs: [String: WorkspaceBaselineEntry] = [:]
        for raw in rawTombstones {
            guard let path = raw["path"] as? String,
                  let kindRaw = raw["kind"] as? String,
                  let kind = WorkspaceBaselineEntry.Kind(rawValue: kindRaw),
                  (try? WorkspaceRelativePath.validate(path, budgets: binding.budgets)) != nil,
                  let base = baseline.entries[path], base.skipped == nil, base.kind == kind else {
                continue // unproven tombstone: refuse, never guess
            }
            if kind == .file, raw["digest"] as? String != base.digest { continue }
            if kind == .symlink, raw["linkTarget"] as? String != base.linkTarget { continue }
            guard let cur = current[path] else {
                tombstoneActions.append(WorkspacePlannedAction(relativePath: path, effect: nil, conflict: nil))
                tombstoneProofs[path] = base
                continue
            }
            if dirtyPaths.contains(path) || cur.skipped != nil || cur.kind != kind ||
                (kind == .file && cur.digest != base.digest) ||
                (kind == .symlink && cur.linkTarget != base.linkTarget) {
                tombstoneActions.append(WorkspacePlannedAction(relativePath: path, effect: nil,
                                                               conflict: .userEditedVsRuntimeDeleted))
                continue
            }
            tombstoneProofs[path] = base
            switch kind {
            case .file:
                tombstoneActions.append(WorkspacePlannedAction(relativePath: path,
                    effect: .deleteFile(expectedDigest: base.digest ?? ""), conflict: nil))
            case .directory:
                tombstoneActions.append(WorkspacePlannedAction(relativePath: path,
                    effect: .deleteDirectoryRmdir, conflict: nil))
            case .symlink:
                tombstoneActions.append(WorkspacePlannedAction(relativePath: path,
                    effect: .deleteSafeLink(expectedTarget: base.linkTarget ?? ""), conflict: nil))
            }
        }

        // Protect dirty drafts on writes too.
        let writePlan = stagedPlan.map { action -> WorkspacePlannedAction in
            if action.effect != nil, dirtyPaths.contains(action.relativePath) {
                return WorkspacePlannedAction(relativePath: action.relativePath, effect: nil,
                                              conflict: .userEditedVsRuntimeEdited,
                                              sourceStagingPath: action.sourceStagingPath,
                                              recordedDigest: action.recordedDigest)
            }
            return action
        }
        let actions = writePlan + tombstoneActions
        let planDigest = Self.livePlanDigest(of: actions)
        guard let hooks, let gate = hooks.commitGateProvider() else {
            throw WorkspaceTransferError.commitRefused(code: "gateAbsent")
        }
        let committer = WorkspaceCommitter(workspaceRoot: binding.workspaceRootPath,
                                           budgets: binding.budgets,
                                           journal: session.journal,
                                           conflictsDirectory: session.paths.conflictsDirectory,
                                           revalidate: { [weak self, weak session] in
            guard let self, let session else { return false }
            return lightCheck(session)
        }, gate: gate, trash: trash, dirtyPaths: { hooks.dirtyPathsProvider(binding.workspaceID) }, isCancelled: { [weak self, weak session] in
            guard let self, let session else { return true }
            return isAbortedForLive(session)
        })
        // The committer preserves trash under the same mutation lock as
        // digest verification and unlink, after the commit gate admitted it.
        let safeActions = actions
        let summary = committer.execute(safeActions, planDigest: planDigest,
                                        identity: (binding.projectID, binding.runID, binding.rootEpoch, sessionKey))

        // Advance session baseline for ACTUALLY applied paths only.
        let conflictedPaths = Set(summary.conflicts.map { $0.path })
        let failedPaths = Set(summary.failedEffects.map { $0.path })
        var committed: [[String: Any]] = []
        var adoptedProofs: [String: WorkspaceBaselineEntry?] = [:]
        for action in safeActions {
            let path = action.relativePath
            if conflictedPaths.contains(path) || failedPaths.contains(path) { continue }
            if tombstoneProofs[path] != nil {
                if WorkspaceNoFollow.kind(binding.workspaceRootPath + "/" + path) == .missing {
                    // `.some(nil)` via updateValue: assigning plain `nil` to a
                    // `[String: Entry?]` subscript would REMOVE the key and
                    // leave the stale baseline entry behind (resurrection).
                    adoptedProofs.updateValue(nil, forKey: path)
                    committed.append(["path": path, "deleted": true])
                }
            } else if receivedPaths.contains(path) {
                // Covers BOTH replacements AND brand-new paths (which have no
                // pre-commit `currentScan.entries[path]`): prove the ACTUAL
                // post-commit bytes/link on disk before acknowledging.
                if let verified = try? hashCurrentEntry(binding: binding, path: path) {
                    let verifiedOK: Bool
                    switch action.effect {
                    case nil:
                        verifiedOK = true
                    case .createFile, .replaceCAS:
                        verifiedOK = verified.kind == .file && verified.digest == action.recordedDigest
                    case .createEmptyDirectory:
                        verifiedOK = verified.kind == .directory
                    case .createSafeLink:
                        verifiedOK = verified.kind == .symlink && verified.linkTarget == action.linkTarget
                    default:
                        verifiedOK = false
                    }
                    if verifiedOK {
                        adoptedProofs.updateValue(verified, forKey: path)
                        var row = verified.dictionaryValue
                        row["deleted"] = false
                        committed.append(row)
                    }
                }
            } else if action.effect == nil, let cur = current[path] {
                adoptedProofs.updateValue(cur, forKey: path)
                var row = cur.dictionaryValue
                row["deleted"] = false
                committed.append(row)
            }
        }
        try persistLiveBaseline(session: session, updating: adoptedProofs)
        session.lock.lock()
        session.received.removeAll()
        session.receivedBySeq.removeAll()
        session.state = .baselineReady
        session.lock.unlock()
        let synced = summary.conflicts.isEmpty && summary.failedEffects.isEmpty && !summary.partialAbort
        return [
            "ok": true,
            "result": synced ? "synced" : (summary.partialAbort ? "aborted" : "conflict"),
            "committed": committed,
            "conflicts": summary.conflicts.map { ["path": $0.path, "kind": $0.kind.rawValue] },
            "waiting": summary.failedEffects.map { $0.path },
        ]
    }

    /// Core -> Guest: pages Core entries whose representation differs from
    /// `session.baseline`. Uses `(kind,size,mtime)` fingerprints to skip
    /// re-hashing untouched files; every transferred file is still hashed.
    public func liveImportBegin(sessionKey: String, request: [String: Any]) throws -> [String: Any] {
        guard let session = fetch(sessionKey) else { throw WorkspaceTransferError.noSession }
        try recheck(session, full: true)
        let cursor = (request["cursor"] as? NSNumber)?.intValue ?? 0
        guard cursor >= 0 else { throw WorkspaceTransferError.malformed }
        session.lock.lock()
        guard session.importApplied, session.state == .baselineReady || session.state == .liveExporting else {
            session.lock.unlock(); throw WorkspaceTransferError.malformed
        }
        if cursor > 0 && (session.liveImportToken == nil || session.livePage.upperBound != cursor) {
            session.lock.unlock()
            throw WorkspaceTransferError.malformed
        }
        if cursor == 0 {
            session.lock.unlock()
            try buildLiveImportDelta(session: session)
            session.lock.lock()
        }
        let token = session.liveImportToken ?? ""
        let all = session.liveImportEntries
        let start = min(cursor, all.count)
        let end = min(start + WorkspaceLiveLimits.batchEntries, all.count)
        session.livePage = start..<end
        let page = Array(all[start..<end])
        session.lock.unlock()
        let rows: [[String: Any]] = page.enumerated().map { offset, record in
            var row = record.entry.dictionaryValue
            row["index"] = start + offset
            row["change"] = record.change
            return row
        }
        return ["ok": true, "token": token, "done": end >= all.count, "entries": rows]
    }

    public func liveImportHeader(sessionKey: String, token: String, index: Int64) throws -> [String: Any] {
        guard let session = fetch(sessionKey) else { throw WorkspaceTransferError.noSession }
        try recheck(session, full: false)
        session.lock.lock()
        defer { session.lock.unlock() }
        guard session.liveImportToken == token, session.livePage.contains(Int(index)) else {
            throw WorkspaceTransferError.noSession
        }
        let entry = session.liveImportEntries[Int(index)].entry
        guard entry.kind == .file, entry.skipped == nil else { throw WorkspaceTransferError.malformed }
        return entry.dictionaryValue
    }

    public func liveImportOpenData(sessionKey: String, token: String, index: Int64) throws -> Int32 {
        guard let session = fetch(sessionKey) else { throw WorkspaceTransferError.noSession }
        try recheck(session, full: false)
        session.lock.lock()
        guard session.liveImportToken == token, session.livePage.contains(Int(index)) else {
            session.lock.unlock(); throw WorkspaceTransferError.noSession
        }
        let entry = session.liveImportEntries[Int(index)].entry
        session.lock.unlock()
        guard entry.kind == .file, entry.skipped == nil else { throw WorkspaceTransferError.malformed }
        let absolute = session.binding.workspaceRootPath + "/" + entry.relativePath
        let fd: Int32
        switch WorkspaceNoFollow.openRegularNoFollow(absolute) {
        case .success(let value): fd = value
        case .failure(let error): throw error
        }
        // Re-verify actual bytes; if Core changed mid-scan, refuse honestly.
        let hashed = WorkspaceDigest.sha256Hex(fromFd: fd, frameBytes: session.binding.budgets.frameBytes,
                                               isCancelled: { false })
        guard case .success(let outcome) = hashed, outcome.0 == entry.digest, outcome.1 == entry.size,
              lseek(fd, 0, SEEK_SET) == 0 else {
            close(fd)
            throw WorkspaceTransferError.ioFailed(stage: "changedSinceScan", errnoCode: 2)
        }
        return fd
    }

    /// Core -> Guest: adopts ONLY the entries the runtime verified+installed
    /// (and still absent tombstones), then re-baselines both sides.
    public func liveImportCommit(sessionKey: String, request: [String: Any]) throws -> [String: Any] {
        guard let session = fetch(sessionKey) else { throw WorkspaceTransferError.noSession }
        try recheck(session, full: true)
        session.lock.lock()
        guard let token = session.liveImportToken, token == request["token"] as? String else {
            session.lock.unlock(); throw WorkspaceTransferError.noSession
        }
        let records = session.liveImportEntries[session.livePage]
        let byPath = Dictionary(records.map { ($0.entry.relativePath, $0) }, uniquingKeysWith: { first, _ in first })
        session.lock.unlock()

        let applied = (request["applied"] as? [[String: Any]]) ?? []
        let deleted = Set((request["deleted"] as? [String]) ?? [])
        var updates: [String: WorkspaceBaselineEntry?] = [:]
        var adopted: [[String: Any]] = []
        for row in applied.prefix(WorkspaceLiveLimits.batchEntries * 2) {
            guard let path = row["path"] as? String, let record = byPath[path],
                  record.change != "deleted" else { continue }
            // Re-verify Core bytes still match what the runtime installed.
            guard let fresh = try? hashCurrentEntry(binding: session.binding, path: path),
                  fresh.digest == record.entry.digest, fresh.kind == record.entry.kind else { continue }
            updates.updateValue(fresh, forKey: path)
            var out = fresh.dictionaryValue; out["deleted"] = false
            adopted.append(out)
        }
        for path in deleted.prefix(WorkspaceLiveLimits.maxTombstones) {
            guard byPath[path]?.change == "deleted",
                  WorkspaceNoFollow.kind(session.binding.workspaceRootPath + "/" + path) == .missing else { continue }
            updates.updateValue(nil, forKey: path)
            adopted.append(["path": path, "deleted": true])
        }
        try persistLiveBaseline(session: session, updating: updates)
        session.lock.lock()
        // Acknowledging a page must not shrink the snapshot under the
        // guest's next absolute cursor or skip unacknowledged changes.
        if session.livePage.upperBound == session.liveImportEntries.count {
            session.liveImportToken = nil
            session.liveImportEntries = []
            session.liveImportSnapshot = [:]
        }
        session.livePage = session.livePage.upperBound..<session.livePage.upperBound
        session.state = .baselineReady
        session.lock.unlock()
        return ["ok": true, "adopted": adopted]
    }

    /// Grant-bound trash control (same Core store used by the App Facade).
    public func trashControl(sessionKey: String, request: [String: Any], dataFd: Int32?) throws -> [String: Any] {
        guard let session = fetch(sessionKey) else { throw WorkspaceTransferError.noSession }
        try recheck(session, full: true)
        let trash = makeTrashStore(for: session.binding)
        let dirty = hooks?.dirtyPathsProvider(session.binding.workspaceID) ?? []
        switch request["action"] as? String {
        case "list", "sweep":
            return ["ok": true] + (try trash.snapshot())
        case "setPolicy":
            guard let days = (request["retentionDays"] as? NSNumber)?.intValue else { throw WorkspaceTransferError.malformed }
            _ = try trash.setRetentionDays(days)
            return ["ok": true] + (try trash.snapshot())
        case "restore":
            guard let id = request["trashID"] as? String else { throw WorkspaceTransferError.malformed }
            return try trash.restore(trashID: id, destination: request["destination"] as? String,
                                     isDirty: { dirty.contains($0) })
        case "purge":
            return try trash.purge(itemID: request["trashID"] as? String,
                                   confirmed: (request["confirmed"] as? Bool) ?? false)
        case "preserveGuest":
            guard let path = request["path"] as? String, let fd = dataFd else { throw WorkspaceTransferError.malformed }
            let size = (request["size"] as? NSNumber)?.int64Value ?? -1
            let digest = request["sha256"] as? String ?? ""
            let item = try trash.preserveStreamedGuestFile(relativePath: path, size: size, sha256: digest, dataFd: fd)
            return ["ok": true, "trashID": item.trashID, "size": item.size, "sha256": item.sha256]
        default:
            throw WorkspaceTransferError.malformed
        }
    }

    // MARK: Live sync internals

    func makeTrashStore(for binding: WorkspaceGrantBinding) -> WorkspaceTrashStore {
        let storageRoot = WorkspaceTrashStore.storageRoot(fromTransferRoot: transferRoot ?? "")
        return WorkspaceTrashStore(workspaceRoot: binding.workspaceRootPath,
                                   workspaceID: binding.workspaceID, storageRoot: storageRoot,
                                   budgets: binding.budgets)
    }

    private func isAbortedForLive(_ session: Session) -> Bool {
        session.lock.lock(); defer { session.lock.unlock() }
        return session.abortRequested
    }

    private func buildLiveImportDelta(session: Session) throws {
        let binding = session.binding
        let root = binding.workspaceRootPath
        var queue = [""]
        var scanned: [String: WorkspaceBaselineEntry] = [:]
        var fingerprints: [String: WorkspaceLiveFingerprint] = [:]
        var totalBytes: Int64 = 0
        session.lock.lock()
        let priorBaseline = session.baseline?.entries ?? [:]
        let cachedFingerprints = session.liveFingerprints
        session.lock.unlock()

        while let prefix = queue.popLast() {
            if isAbortedForLive(session) { throw WorkspaceTransferError.cancelled }
            let level = prefix.isEmpty ? root : root + "/" + prefix
            guard WorkspaceNoFollow.kind(level) == .directory,
                  let names = try? FileManager.default.contentsOfDirectory(atPath: level) else {
                throw WorkspaceTransferError.ioFailed(stage: "liveScanDir", errnoCode: 5)
            }
            for name in names.sorted() {
                let relative = prefix.isEmpty ? name : prefix + "/" + name
                guard (try? WorkspaceRelativePath.validate(relative, budgets: binding.budgets)) != nil else { continue }
                guard scanned.count < binding.budgets.entryCount else {
                    throw WorkspaceTransferError.budgetExceeded(code: "entryCount")
                }
                let absolute = root + "/" + relative
                guard let meta = WorkspaceNoFollow.metadata(absolute),
                      let stamp = WorkspaceLiveFingerprint.stamp(absolute) else {
                    throw WorkspaceTransferError.ioFailed(stage: "liveStat", errnoCode: Int32(errno))
                }
                let fp = WorkspaceLiveFingerprint(
                    kind: meta.kind == .file ? .file : meta.kind == .directory ? .directory : .symlink,
                    size: meta.kind == .file ? meta.size : 0, mtimeSeconds: meta.mtimeSeconds, changeStamp: stamp)
                switch meta.kind {
                case .directory:
                    scanned[relative] = WorkspaceBaselineEntry(relativePath: relative, kind: .directory,
                                                               size: 0, mode: meta.mode, digest: nil)
                    fingerprints[relative] = fp
                    queue.append(relative)
                case .symlink:
                    guard let target = WorkspaceNoFollow.readlink(absolute, limit: binding.budgets.maximumLinkTargetBytes),
                          WorkspaceRelativePath.classifyLinkTarget(target, linkComponents: relative.split(separator: "/").map(String.init), budgets: binding.budgets) == .relativeContained else { continue }
                    scanned[relative] = WorkspaceBaselineEntry(relativePath: relative, kind: .symlink,
                                                               size: 0, mode: 0o777, digest: nil, linkTarget: target)
                    fingerprints[relative] = fp
                case .file:
                    guard meta.size <= binding.budgets.maximumEntryBytes,
                          totalBytes + meta.size <= binding.budgets.totalBytes else {
                        throw WorkspaceTransferError.budgetExceeded(code: "totalBytes")
                    }
                    totalBytes += meta.size
                    // Skip re-hashing ONLY when kind+size+mtime match the exact
                    // baseline representation we already proved.
                    if cachedFingerprints[relative] == fp, let known = priorBaseline[relative],
                       known.kind == .file, known.size == meta.size, known.digest != nil {
                        scanned[relative] = known
                    } else {
                        scanned[relative] = try hashCurrentEntry(binding: binding, path: relative)
                    }
                    if scanned[relative]?.digest == priorBaseline[relative]?.digest,
                       WorkspaceLiveFingerprint.stamp(absolute) == stamp {
                        fingerprints[relative] = fp
                    }
                default:
                    continue
                }
            }
        }
        var delta: [WorkspaceLiveImportRecord] = []
        for (path, entry) in scanned where entry.skipped == nil {
            if let prior = priorBaseline[path], prior.skipped == nil {
                if prior.kind != entry.kind || prior.size != entry.size ||
                    prior.digest != entry.digest || prior.linkTarget != entry.linkTarget {
                    delta.append(WorkspaceLiveImportRecord(entry: entry, change: "modified"))
                }
            } else {
                delta.append(WorkspaceLiveImportRecord(entry: entry, change: "created"))
            }
        }
        for (path, prior) in priorBaseline where prior.skipped == nil && scanned[path] == nil {
            // Never turn a filter, a transient IO failure or a replaced
            // ancestor into a deletion. Require proven absence under this root.
            var parent = root
            var missing = false
            for part in path.split(separator: "/") {
                parent += "/" + part
                let kind = WorkspaceNoFollow.kind(parent)
                if kind == .missing { missing = true; break }
                if kind != .directory { break }
            }
            guard missing else { continue }
            delta.append(WorkspaceLiveImportRecord(
                entry: WorkspaceBaselineEntry(relativePath: path, kind: prior.kind, size: 0, mode: 0,
                                              digest: nil, linkTarget: prior.linkTarget),
                change: "deleted"))
        }
        delta.sort { lhs, rhs in
            if lhs.change == "deleted" && rhs.change == "deleted" {
                return lhs.entry.relativePath > rhs.entry.relativePath
            }
            if (lhs.change == "deleted") != (rhs.change == "deleted") { return rhs.change == "deleted" }
            return lhs.entry.relativePath < rhs.entry.relativePath
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for index in bytes.indices { bytes[index] = UInt8.random(in: 0...UInt8.max) }
        let token = bytes.map { String(format: "%02x", $0) }.joined()
        session.lock.lock()
        session.liveImportToken = token
        session.liveImportEntries = delta
        session.liveImportSnapshot = scanned
        session.liveFingerprints = fingerprints
        session.lock.unlock()
    }

    private func hashCurrentEntry(binding: WorkspaceGrantBinding, path: String) throws -> WorkspaceBaselineEntry {
        let absolute = binding.workspaceRootPath + "/" + path
        guard let meta = WorkspaceNoFollow.metadata(absolute) else { throw WorkspaceTransferError.noSession }
        switch meta.kind {
        case .file:
            let fd: Int32
            switch WorkspaceNoFollow.openRegularNoFollow(absolute) {
            case .success(let value): fd = value
            case .failure(let error): throw error
            }
            defer { close(fd) }
            guard case .success(let outcome) = WorkspaceDigest.sha256Hex(
                fromFd: fd, frameBytes: binding.budgets.frameBytes, isCancelled: { false }) else {
                throw WorkspaceTransferError.ioFailed(stage: "liveHash", errnoCode: 5)
            }
            return WorkspaceBaselineEntry(relativePath: path, kind: .file, size: outcome.1,
                                          mode: meta.mode, digest: outcome.0)
        case .directory:
            return WorkspaceBaselineEntry(relativePath: path, kind: .directory, size: 0,
                                          mode: meta.mode, digest: nil)
        case .symlink:
            return WorkspaceBaselineEntry(relativePath: path, kind: .symlink, size: 0,
                                          mode: 0o777, digest: nil,
                                          linkTarget: WorkspaceNoFollow.readlink(absolute, limit: 2_048))
        default:
            throw WorkspaceTransferError.pathUnsafe(code: "specialFile")
        }
    }

    private func persistLiveBaseline(session: Session, updating updates: [String: WorkspaceBaselineEntry?]) throws {
        guard !updates.isEmpty else { return }
        session.lock.lock(); defer { session.lock.unlock() }
        guard var plan = session.baseline else { throw WorkspaceTransferError.noSession }
        for (path, entry) in updates {
            if let entry {
                plan.entries[path] = entry
            } else {
                plan.entries.removeValue(forKey: path)
            }
        }
        // Recompute counters from actual entries.
        var rebuilt = WorkspaceBaselineScan()
        rebuilt.entries = plan.entries
        for entry in plan.entries.values where entry.skipped == nil {
            switch entry.kind {
            case .file: rebuilt.totalMirroredBytes += entry.size; rebuilt.mirroredFileCount += 1
            case .directory: rebuilt.directoryCount += 1
            case .symlink: rebuilt.safeLinkCount += 1
            }
        }
        let tempManifest = session.paths.sessionDirectory + "/baseline-live-\(UUID().uuidString).jsonl"
        defer { try? FileManager.default.removeItem(atPath: tempManifest) }
        try WorkspaceBaselineScanner.writeManifest(manifestPath: tempManifest, plan: rebuilt,
                                                   budgets: session.binding.budgets)
        guard rename(tempManifest, session.paths.baselineManifest) == 0 else {
            throw WorkspaceTransferError.ioFailed(stage: "liveBaselineRename", errnoCode: Int32(errno))
        }
        _ = WorkspaceNoFollow.fsyncDirectory(session.paths.sessionDirectory)
        session.baseline = rebuilt
        session.mirroredKeys = rebuilt.entries.keys.filter { rebuilt.entries[$0]?.skipped == nil }.sorted()
        // Only a fresh scan may attach a fingerprint to proven bytes.
        for path in updates.keys { session.liveFingerprints.removeValue(forKey: path) }
    }

    private static func livePlanDigest(of actions: [WorkspacePlannedAction]) -> String {
        let joined = actions.compactMap { action -> String? in
            guard action.effect != nil else { return nil }
            return action.relativePath
        }.joined(separator: "\n")
        return FloeDigest.sha256Hex(Data(joined.utf8))
    }
}

private func + (lhs: [String: Any], rhs: [String: Any]) -> [String: Any] {
    lhs.merging(rhs) { _, new in new }
}
