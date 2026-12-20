// SPDX-License-Identifier: MPL-2.0
//
// MacProjectVersions — manual project versions with incremental,
// content-addressed storage, pre-save size/omission estimates, comparison and
// verified restore into a separate empty directory outside the live workspace.
//
// Capture walks the workspace strictly by descriptor (`openat(O_NOFOLLOW)`
// per component, `fstatat(AT_SYMLINK_NOFOLLOW)` + before/after identity
// checks), never follows symlinks, skips credential paths using the shared
// `BridgeAbsoluteFileRead.isSecretPath` denylist, and records every omitted
// item with a user-readable reason.

import Foundation
import Darwin
import FloeCore
import FloeMacBridgeProtocol

public extension MacProjectRecoveryStore {

    // MARK: Estimate & save

    /// Scans the live workspace without persisting blobs and reports how many
    /// bytes a new version would actually add to the store versus reuse.
    func estimateVersion() throws -> MacProjectVersionEstimate {
        lock.lock()
        defer { lock.unlock() }
        let scan = try scanWorkspace(persistBlobs: false)
        return MacProjectVersionEstimate(
            fileCount: scan.files.count, totalBytes: scan.totalBytes,
            newBytes: scan.newBytes, reusedBytes: scan.reusedBytes,
            newFileCount: scan.newFileCount, reusedFileCount: scan.reusedFileCount,
            omissions: scan.omissions, omissionTotalCount: scan.omissionTotalCount
        )
    }

    /// Captures a manual project version. Unchanged blobs already present in
    /// the store are reused (`reusedBytes`); only new content is written.
    @discardableResult
    func saveVersion(
        name: String,
        note: String? = nil,
        conversationID: UUID? = nil,
        runID: UUID? = nil
    ) throws -> MacProjectVersionManifest {
        lock.lock()
        defer { lock.unlock() }
        try verifyRootBinding()
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = trimmed.isEmpty
            ? MacRecoveryText.t("版本 \(Self.versionTimestamp())", "Version \(Self.versionTimestamp())")
            : String(trimmed.prefix(120))
        let scan = try scanWorkspace(persistBlobs: true)
        let latest = try listVersions().first
        let manifest = MacProjectVersionManifest(
            version: MacProjectVersionManifest.formatVersion,
            id: UUID(), workspaceID: workspaceID,
            rootDevice: root.identity.device, rootInode: root.identity.inode,
            name: title, note: note.map { String($0.prefix(500)) }, createdAt: Date(),
            conversationID: conversationID, runID: runID,
            parentVersionID: latest?.id,
            files: scan.files, totalBytes: scan.totalBytes,
            newBytes: scan.newBytes, reusedBytes: scan.reusedBytes,
            omissions: scan.omissions, omissionTotalCount: scan.omissionTotalCount
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .millisecondsSince1970
        try withSubdirectory(["versions"], create: true) { dirFD in
            try MacRecoveryFS.atomicWritePrivate(try encoder.encode(manifest), directoryFD: dirFD,
                                                 name: "\(manifest.id.uuidString).json")
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: workspaceID)
        return manifest
    }

    private static func versionTimestamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        return formatter.string(from: Date())
    }

    // MARK: Listing & comparison

    func listVersions() throws -> [MacProjectVersionManifest] {
        lock.lock()
        defer { lock.unlock() }
        guard directoryExists(["versions"]) else { return [] }
        let names: [String] = try withSubdirectory(["versions"], create: false) { dirFD in
            MacRecoveryFS.directoryEntries(dirFD).filter { $0.hasSuffix(".json") && !$0.hasPrefix(".") }
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        var versions: [MacProjectVersionManifest] = []
        for name in names {
            guard UUID(uuidString: String(name.dropLast(5))) != nil else { continue }
            let manifest: MacProjectVersionManifest? = try withSubdirectory(["versions"], create: false) { dirFD in
                guard let data = try readOptionalFile(dirFD, name: name, limit: 32 * 1024 * 1024) else { return nil }
                return try decoder.decode(MacProjectVersionManifest.self, from: data)
            }
            if let manifest {
                guard manifest.workspaceID == workspaceID,
                      manifest.rootDevice == root.identity.device,
                      manifest.rootInode == root.identity.inode else {
                    throw MacRecoveryError.workspaceRebound
                }
                versions.append(manifest)
            }
        }
        return versions.sorted {
            if $0.createdAt != $1.createdAt { return $0.createdAt > $1.createdAt }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    func compare(_ base: MacProjectVersionManifest, to target: MacProjectVersionManifest) -> MacProjectVersionComparison {
        Self.compare(base.files, to: target.files)
    }

    func compareWithCurrent(_ version: MacProjectVersionManifest) throws -> MacProjectVersionComparison {
        lock.lock()
        defer { lock.unlock() }
        let scan = try scanWorkspace(persistBlobs: false)
        return Self.compare(version.files, to: scan.files)
    }

    private static func compare(
        _ before: [String: MacProjectVersionEntry],
        to after: [String: MacProjectVersionEntry]
    ) -> MacProjectVersionComparison {
        let paths = Set(before.keys).union(after.keys).sorted()
        let items = paths.map { path -> MacProjectVersionComparisonItem in
            let old = before[path], new = after[path]
            let change: MacProjectVersionChange
            switch (old, new) {
            case (nil, _?): change = .added
            case (_?, nil): change = .deleted
            case (let a?, let b?):
                change = (a.sha256 == b.sha256 && a.byteCount == b.byteCount) ? .unchanged : .modified
            case (nil, nil): change = .unchanged
            }
            return MacProjectVersionComparisonItem(path: path, change: change, before: old, after: new)
        }
        return MacProjectVersionComparison(items: items)
    }

    /// Unified text diff between `version[path]` and `other[path]` (or the
    /// live workspace file when `other` is nil). Returns nil for binary,
    /// missing-on-both-sides or over-cap comparisons.
    func diff(
        for path: String,
        in version: MacProjectVersionManifest,
        against other: MacProjectVersionManifest? = nil
    ) throws -> String? {
        let standardized = try MacRecoveryFS.standardizedRelativePath(path)
        let oldEntry = other?.files[standardized]
        let newEntry = version.files[standardized]
        if oldEntry == nil && newEntry == nil { return nil }
        if let a = oldEntry, let b = newEntry, a.sha256 == b.sha256 { return "" }
        let limit = policy.maxSnapshotBytes
        func loadText(_ entry: MacProjectVersionEntry?) throws -> String? {
            guard let entry, entry.isText, entry.byteCount <= limit else { return nil }
            return WorkspaceTextPolicy.decodeUTF8(try loadBlob(entry.sha256, expectedByteCount: Int(entry.byteCount)))
        }
        let oldText: String
        if other != nil {
            guard let text = try loadText(oldEntry) else { return nil }
            oldText = text
        } else if let live = oldEntry {
            let data: Data = try withWorkspaceTarget(relative: standardized) { pin in
                let fd = openat(pin.parentFD, pin.name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else { throw MacRecoveryError.notFound(standardized) }
                defer { Darwin.close(fd) }
                return try MacRecoveryFS.readAll(fd, limit: limit)
            }
            guard let text = WorkspaceTextPolicy.decodeUTF8(data),
                  FloeDigest.sha256Hex(data) == live.sha256 else { return nil }
            oldText = text
        } else {
            oldText = ""
        }
        guard let newText = try loadText(newEntry) else { return nil }
        return MacRecoveryTextDiff.unifiedDiff(before: oldText, after: newText, path: standardized)
    }

    // MARK: Restore into a separate directory

    /// Restores a version into a NEW or EMPTY directory outside the live
    /// workspace. Every file is published with `RENAME_EXCL` and verified
    /// against its manifest SHA-256; existing files are never overwritten.
    @discardableResult
    func restoreVersion(
        _ version: MacProjectVersionManifest,
        to destination: URL
    ) throws -> MacProjectVersionRestoreResult {
        lock.lock()
        defer { lock.unlock() }
        try verifyRootBinding()
        guard version.workspaceID == workspaceID,
              version.rootDevice == root.identity.device,
              version.rootInode == root.identity.inode else {
            throw MacRecoveryError.workspaceRebound
        }
        let leaf = destination.lastPathComponent
        guard !leaf.isEmpty, (try? MacRecoveryFS.standardizedRelativePath(leaf)) == leaf else {
            throw MacRecoveryError.destinationInvalid("invalid destination folder name")
        }
        let parentURL = destination.deletingLastPathComponent()
        guard let parentPhysical = Self.physicalPath(parentURL.path) else {
            throw MacRecoveryError.destinationInvalid("parent folder does not exist")
        }
        let destinationPhysical = parentPhysical + "/" + leaf
        let home = Self.physicalPath(NSHomeDirectory()) ?? NSHomeDirectory()
        guard destinationPhysical != "/", destinationPhysical != home,
              !MacRecoveryFS.isContained(destinationPhysical, in: root.physicalPath),
              !MacRecoveryFS.isContained(root.physicalPath, in: destinationPhysical),
              !MacRecoveryFS.isContained(destinationPhysical, in: storeRootURL.path),
              !MacRecoveryFS.isContained(storeRootURL.path, in: destinationPhysical) else {
            throw MacRecoveryError.destinationInsideWorkspace
        }
        guard !BridgeAbsoluteFileRead.isSecretPath(destinationPhysical) else {
            throw MacRecoveryError.secretPath(leaf)
        }

        let parentFD = try MacRecoveryFS.openPinnedDirectory(physicalPath: parentPhysical)
        defer { Darwin.close(parentFD) }
        if mkdirat(parentFD, leaf, 0o755) != 0 {
            guard errno == EEXIST else {
                throw MacRecoveryError.destinationInvalid("could not create destination folder")
            }
        }
        let rootFD = openat(parentFD, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard rootFD >= 0 else { throw MacRecoveryError.destinationInvalid("destination is not a real folder") }
        defer { Darwin.close(rootFD) }
        var rootInfo = stat()
        guard fstat(rootFD, &rootInfo) == 0, (rootInfo.st_mode & S_IFMT) == S_IFDIR,
              rootInfo.st_uid == geteuid(), MacRecoveryFS.directoryEntries(rootFD).isEmpty else {
            throw MacRecoveryError.destinationNotEmpty(leaf)
        }

        var restoredFiles = 0
        var restoredBytes: Int64 = 0
        for path in version.files.keys.sorted() {
            guard let entry = version.files[path] else { continue }
            let standardized = try MacRecoveryFS.standardizedRelativePath(path)
            guard standardized == path, !BridgeAbsoluteFileRead.isSecretPath("/" + path) else {
                throw MacRecoveryError.secretPath(path)
            }
            let data = try loadBlob(entry.sha256, expectedByteCount: Int(entry.byteCount))
            let dirFD = try openOrCreateDestinationParents(rootFD: rootFD, relative: path)
            defer { if dirFD != rootFD { Darwin.close(dirFD) } }
            let name = (path as NSString).lastPathComponent
            let temp = ".floe-restore-\(UUID().uuidString)"
            let fd = openat(dirFD, temp, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw MacRecoveryError.storeUnavailable("restore staging failed") }
            var staged = stat()
            guard fstat(fd, &staged) == 0 else {
                Darwin.close(fd); unlinkat(dirFD, temp, 0)
                throw MacRecoveryError.storeUnavailable("restore staging inspection failed")
            }
            defer {
                if MacRecoveryFS.matches(staged, named: temp, in: dirFD) { unlinkat(dirFD, temp, 0) }
                Darwin.close(fd)
            }
            try MacRecoveryFS.writeAll(fd, data: data)
            guard fchmod(fd, mode_t(entry.permissions & 0o777)) == 0, fsync(fd) == 0,
                  try MacRecoveryFS.readAll(fd, limit: data.count) == data else {
                throw MacRecoveryError.corruptBlob(entry.sha256)
            }
            try MacRecoveryFS.publishExclusive(parentFD: dirFD, stagedName: temp, targetName: name)
            guard fsync(dirFD) == 0 else { throw MacRecoveryError.storeUnavailable("restore fsync failed") }
            restoredFiles += 1
            restoredBytes += entry.byteCount
        }
        return MacProjectVersionRestoreResult(
            restoredFiles: restoredFiles, restoredBytes: restoredBytes,
            omittedItems: version.omissions
        )
    }

    private func openOrCreateDestinationParents(rootFD: Int32, relative: String) throws -> Int32 {
        let components = relative.split(separator: "/").map(String.init)
        guard components.count > 1 else { return rootFD }
        var descriptor = rootFD
        for component in components.dropLast() {
            var info = stat()
            if fstatat(descriptor, component, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                guard errno == ENOENT, mkdirat(descriptor, component, 0o755) == 0 || errno == EEXIST else {
                    if descriptor != rootFD { Darwin.close(descriptor) }
                    throw MacRecoveryError.storeUnavailable("could not create restore folder \(component)")
                }
            }
            let child = openat(descriptor, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else {
                if descriptor != rootFD { Darwin.close(descriptor) }
                throw MacRecoveryError.symlinkOrLink(component)
            }
            if descriptor != rootFD { Darwin.close(descriptor) }
            descriptor = child
        }
        return descriptor
    }

    // MARK: Descriptor-relative workspace scanner

    private struct ScanResult {
        var files: [String: MacProjectVersionEntry] = [:]
        var totalBytes: Int64 = 0
        var newBytes: Int64 = 0
        var reusedBytes: Int64 = 0
        var newFileCount = 0
        var reusedFileCount = 0
        var omissions: [MacProjectVersionOmission] = []
        var omissionTotalCount = 0

        mutating func omit(_ path: String, _ reason: MacProjectOmissionReason, byteCount: Int64? = nil) {
            omissionTotalCount += 1
            if omissions.count < 500 {
                omissions.append(MacProjectVersionOmission(path: path, reason: reason, byteCount: byteCount))
            }
        }
    }

    /// Internal staging / displaced-inode siblings left by the atomic text
    /// writers are not project content and are never versioned.
    private static func isInternalArtifact(_ name: String) -> Bool {
        [".floe-previous-", ".floe-agent-", ".floe-edit-", ".floe-duplicate-",
         ".floe-office-", ".floe-restore-", ".floe-import-"].contains { name.hasPrefix($0) }
    }

    private func scanWorkspace(persistBlobs: Bool) throws -> ScanResult {
        try verifyRootBinding()
        let rootFD = try MacRecoveryFS.openPinnedDirectory(physicalPath: root.physicalPath, expected: root.identity)
        defer { Darwin.close(rootFD) }
        var result = ScanResult()
        try scanDirectory(dirFD: rootFD, relative: "", rootFD: rootFD, persistBlobs: persistBlobs, into: &result)
        result.omissions.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
        return result
    }

    private func scanDirectory(
        dirFD: Int32,
        relative: String,
        rootFD: Int32,
        persistBlobs: Bool,
        into result: inout ScanResult
    ) throws {
        try Task.checkCancellation()
        for name in MacRecoveryFS.directoryEntries(dirFD) {
            try Task.checkCancellation()
            guard !Self.isInternalArtifact(name) else { continue }
            let path = relative.isEmpty ? name : relative + "/" + name
            guard path.utf8.count <= BridgeAbsoluteFileRead.maximumPathBytes,
                  !name.unicodeScalars.contains(where: { MacRecoveryFS.isAmbiguousScalar($0) }) else {
                result.omit(path, .unsupportedType)
                continue
            }
            if BridgeAbsoluteFileRead.isSecretPath("/" + path) {
                result.omit(path, .sensitive)
                continue
            }
            var info = stat()
            guard fstatat(dirFD, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                result.omit(path, .changedDuringCapture)
                continue
            }
            let kind = info.st_mode & S_IFMT
            switch kind {
            case S_IFDIR:
                if policy.excludedDirectories.contains(name) {
                    result.omit(path, .excludedDirectory)
                    continue
                }
                let child = openat(dirFD, name, MacRecoveryFS.directoryFlags)
                guard child >= 0 else {
                    result.omit(path, .unreadable)
                    continue
                }
                var pinned = stat()
                guard fstat(child, &pinned) == 0, pinned.st_dev == info.st_dev, pinned.st_ino == info.st_ino else {
                    Darwin.close(child)
                    result.omit(path, .changedDuringCapture)
                    continue
                }
                try scanDirectory(dirFD: child, relative: path, rootFD: rootFD,
                                  persistBlobs: persistBlobs, into: &result)
                Darwin.close(child)
            case S_IFLNK:
                result.omit(path, .symlink)
            case S_IFREG:
                let size = Int64(info.st_size)
                guard info.st_nlink == 1 else {
                    result.omit(path, .hardLinked, byteCount: size)
                    continue
                }
                guard info.st_mode & (S_ISUID | S_ISGID) == 0 else {
                    result.omit(path, .unsupportedType, byteCount: size)
                    continue
                }
                guard size <= policy.maxVersionFileBytes else {
                    result.omit(path, .tooLarge(limit: policy.maxVersionFileBytes), byteCount: size)
                    continue
                }
                guard result.totalBytes + size <= policy.maxVersionTotalBytes else {
                    result.omit(path, .versionByteBudgetExceeded, byteCount: size)
                    continue
                }
                let fd = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                guard fd >= 0 else {
                    result.omit(path, .unreadable, byteCount: size)
                    continue
                }
                var opened = stat()
                guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
                      opened.st_size == info.st_size,
                      opened.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
                      opened.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
                    Darwin.close(fd)
                    result.omit(path, .changedDuringCapture, byteCount: size)
                    continue
                }
                let bytes: Data
                do {
                    bytes = try MacRecoveryFS.readAll(fd, limit: Int(policy.maxVersionFileBytes))
                } catch {
                    Darwin.close(fd)
                    result.omit(path, .unreadable, byteCount: size)
                    continue
                }
                var after = stat()
                let unchanged = fstat(fd, &after) == 0
                    && after.st_dev == opened.st_dev && after.st_ino == opened.st_ino
                    && after.st_size == opened.st_size
                    && after.st_ctimespec.tv_sec == opened.st_ctimespec.tv_sec
                    && after.st_ctimespec.tv_nsec == opened.st_ctimespec.tv_nsec
                    && bytes.count == Int(opened.st_size)
                    && MacRecoveryFS.matches(opened, named: name, in: dirFD)
                Darwin.close(fd)
                guard unchanged else {
                    result.omit(path, .changedDuringCapture, byteCount: size)
                    continue
                }
                let digest = FloeDigest.sha256Hex(bytes)
                let alreadyStored = blobExists(digest, byteCount: Int64(bytes.count))
                if persistBlobs && !alreadyStored {
                    _ = try storeBlob(bytes)
                }
                let isText = WorkspaceTextPolicy.decodeUTF8(bytes) != nil && !bytes.contains(0)
                result.files[path] = MacProjectVersionEntry(
                    sha256: digest, byteCount: Int64(bytes.count),
                    permissions: UInt16(opened.st_mode & 0o777), isText: isText
                )
                result.totalBytes += Int64(bytes.count)
                if alreadyStored {
                    result.reusedBytes += Int64(bytes.count)
                    result.reusedFileCount += 1
                } else {
                    result.newBytes += Int64(bytes.count)
                    result.newFileCount += 1
                }
            default:
                result.omit(path, .unsupportedType)
            }
        }
    }
}
