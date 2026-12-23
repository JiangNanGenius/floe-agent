// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels

/// Evidence for one committed output file.
public struct FloeLinuxCommittedOutput: Sendable, Codable, Equatable {
    public var relativePath: String
    public var absolutePath: String
    public var sha256: String
    public var bytes: Int64

    public init(relativePath: String, absolutePath: String, sha256: String, bytes: Int64) {
        self.relativePath = relativePath
        self.absolutePath = absolutePath
        self.sha256 = sha256
        self.bytes = bytes
    }
}

/// fd-anchored atomic output commit. The workspace directory is pinned with
/// `O_DIRECTORY|O_NOFOLLOW`; each parent is opened without following a
/// symlink and the staging and publish operations use the same parent FD.
/// A concurrent rename can still move that opened directory out of the
/// workspace and make the returned absolute path stale; this primitive alone
/// does not establish safe production workspace ownership. Existing
/// destinations fail with EEXIST and are never replaced.
public enum FloeLinuxOutputCommit {
    // Internal fault injection is used only by component tests.
    struct TestHooks {
        var sync: (Int32) -> Int32 = { FloePOSIX.fsyncFD($0) }
        var afterLink: () -> Void = {}
    }
    /// Pins an arbitrary private directory descriptor (state-root side).
    public static func pinDirectoryFD(_ path: String) throws -> Int32 {
        let (fd, code) = FloePOSIX.openFile(path, flags: O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw FloeLinuxHostError.invalidStateLayout(
                "cannot pin directory '\(path)': \(FloePOSIX.errorText(code))"
            )
        }
        guard let info = FloePOSIX.fstatFD(fd), info.isDirectory, info.uid == FloePOSIX.effectiveUID else {
            _ = close(fd)
            throw FloeLinuxHostError.invalidStateLayout("pinned directory '\(path)' failed identity checks")
        }
        return fd
    }

    /// Pins a workspace directory descriptor after re-validating identity.
    public static func pinWorkspace(_ path: String) throws -> Int32 {
        try pinDirectoryFD(path)
    }

    public static func validateRelativePath(_ raw: String) throws -> String {
        var path = raw
        while path.hasPrefix("/") { path.removeFirst() }
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !parts.isEmpty else {
            throw FloeLinuxHostError.usage("output path must not be empty")
        }
        for part in parts {
            if part == ".." || part == "." || part.contains("\0") {
                throw FloeLinuxHostError.usage("output path '\(raw)' must stay inside the workspace")
            }
        }
        return parts.joined(separator: "/")
    }

    /// Walk each component from its already-pinned parent. The returned
    /// descriptor is owned by the caller and never follows a symlink.
    static func ensureParent(dirfd: Int32, relative: String, sync: (Int32) -> Int32) throws -> (Int32, String) {
        let parts = relative.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard parts.count >= 1 else { throw FloeLinuxHostError.usage("empty output path") }
        var currentFD = fcntl(dirfd, F_DUPFD_CLOEXEC, 0)
        guard currentFD >= 0 else { throw FloeLinuxHostError.internalError("cannot duplicate output directory") }
        do {
            for segment in parts.dropLast() {
                let created = mkdirat(currentFD, segment, 0o700) == 0
                if !created {
                    let code = errno
                    guard code == EEXIST else {
                        throw FloeLinuxHostError.internalError("cannot create output directory: \(FloePOSIX.errorText(code))")
                    }
                }
                // Also sync on EEXIST: a previous attempt may have created
                // this directory and failed before its parent was durable.
                let syncError = sync(currentFD)
                guard syncError == 0 else {
                    throw FloeLinuxHostError.internalError("output parent sync failed: \(FloePOSIX.errorText(syncError))")
                }
                let next = openat(currentFD, segment, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
                guard next >= 0 else { throw FloeLinuxHostError.invalidStateLayout("cannot pin output parent component") }
                _ = close(currentFD)
                currentFD = next
            }
            return (currentFD, parts.last!)
        } catch {
            _ = close(currentFD)
            throw error
        }
    }

    /// Commits bytes as a new regular file inside the pinned directory.
    /// - Parameters:
    ///   - verifyReadbackLimit: above this many bytes only size/mode are
    ///     re-verified; at or below it the full content hash is re-checked.
    @discardableResult
    public static func commit(
        data: Data,
        pinnedDirectoryFD dirfd: Int32,
        relativePath rawRelative: String,
        workspaceAbsolutePath: String,
        verifyReadbackLimit: Int = 8 << 20
    ) throws -> FloeLinuxCommittedOutput {
        try commitImpl(data: data, pinnedDirectoryFD: dirfd, relativePath: rawRelative,
                       workspaceAbsolutePath: workspaceAbsolutePath, verifyReadbackLimit: verifyReadbackLimit,
                       hooks: TestHooks())
    }

    static func commitImpl(data: Data, pinnedDirectoryFD dirfd: Int32, relativePath rawRelative: String,
                           workspaceAbsolutePath: String, verifyReadbackLimit: Int = 8 << 20,
                           hooks: TestHooks) throws -> FloeLinuxCommittedOutput {
        let relative = try validateRelativePath(rawRelative)
        let (parentFD, fileName) = try ensureParent(dirfd: dirfd, relative: relative, sync: hooks.sync)
        defer { _ = close(parentFD) }
        let parentParts = relative.split(separator: "/").dropLast().map(String.init)
        let tempName = ".floe-output-\(UUID().uuidString).tmp"
        let stagingFD = openat(parentFD, tempName, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard stagingFD >= 0 else {
            throw FloeLinuxHostError.internalError("cannot stage output: \(FloePOSIX.errorText(errno))")
        }
        defer { _ = close(stagingFD) }
        var published = false

        do {
            var written = 0
            try data.withUnsafeBytes { buffer in
                guard let base = buffer.baseAddress else { return }
                while written < data.count {
                    let count = write(stagingFD, base.advanced(by: written), data.count - written)
                    if count < 0 {
                        let code = errno
                        if code == EINTR { continue }
                        throw FloeLinuxHostError.internalError("output write failed: \(FloePOSIX.errorText(code))")
                    }
                    guard count > 0 else { throw FloeLinuxHostError.internalError("output write made no progress") }
                    written += count
                }
            }
            guard let stagedInfo = FloePOSIX.fstatFD(stagingFD),
                  stagedInfo.isRegularFile, stagedInfo.nlink == 1, stagedInfo.size == data.count else {
                throw FloeLinuxHostError.internalError("staged output failed identity checks")
            }
            let fileSync = hooks.sync(stagingFD)
            guard fileSync == 0 else { throw FloeLinuxHostError.internalError("output staging sync failed: \(FloePOSIX.errorText(fileSync))") }
            guard pathMatches(workspaceAbsolutePath, rootFD: dirfd, parentFD: parentFD, components: parentParts) else {
                throw FloeLinuxHostError.invalidStateLayout("output parent changed before publication")
            }
            let linkResult = linkat(parentFD, tempName, parentFD, fileName, 0)
            guard linkResult == 0 else {
                let code = errno
                if code == EEXIST {
                    throw FloeLinuxHostError.outputAlreadyExists("\(workspaceAbsolutePath)/\(relative)")
                }
                throw FloeLinuxHostError.internalError("output commit failed: \(FloePOSIX.errorText(code))")
            }
            published = true
            hooks.afterLink()
            // Staging name is now an extra link to the committed inode; drop it.
            guard unlinkat(parentFD, tempName, 0) == 0 else {
                throw FloeLinuxHostError.outputCommitUncertain("staging cleanup failed for \(relative)")
            }
            let parentSync = hooks.sync(parentFD)
            guard parentSync == 0 else {
                throw FloeLinuxHostError.outputCommitUncertain("directory sync failed for \(relative)")
            }
            guard pathMatches(workspaceAbsolutePath, rootFD: dirfd, parentFD: parentFD, components: parentParts) else {
                throw FloeLinuxHostError.outputCommitUncertain("output directory moved during publication: \(relative)")
            }

            // Post-commit verification on the pinned descriptor.
            let committedFD = openat(parentFD, fileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
            guard committedFD >= 0 else {
                throw FloeLinuxHostError.internalError("committed output cannot be re-opened for verification")
            }
            defer { _ = close(committedFD) }
            guard let info = FloePOSIX.fstatFD(committedFD), info.isRegularFile, info.size == data.count else {
                throw FloeLinuxHostError.internalError("committed output failed identity checks")
            }
            if data.count <= verifyReadbackLimit {
                let digest = try FloeDigest.sha256Hex(ofFileAt: URL(fileURLWithPath: "/dev/fd/\(committedFD)"))
                let expected = FloeDigest.sha256Hex(data)
                guard digest == expected else {
                    throw FloeLinuxHostError.internalError("committed output content hash mismatch")
                }
            }
            return FloeLinuxCommittedOutput(
                relativePath: relative,
                absolutePath: "\(workspaceAbsolutePath)/\(relative)",
                sha256: FloeDigest.sha256Hex(data),
                bytes: Int64(data.count)
            )
        } catch {
            // Best-effort staging cleanup on the failure path.
            _ = unlinkat(parentFD, tempName, 0)
            if published {
                if case FloeLinuxHostError.outputCommitUncertain = error { throw error }
                throw FloeLinuxHostError.outputCommitUncertain("post-publication verification failed for \(relative): \(error)")
            }
            throw error
        }
    }

    /// Point-in-time validation only; another process may rename a directory
    /// again afterwards. It is not a substitute for workspace ownership.
    private static func pathMatches(_ root: String, rootFD: Int32, parentFD: Int32, components: [String]) -> Bool {
        var current = open(root, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard current >= 0 else { return false }
        defer { _ = close(current) }
        guard sameDirectory(current, rootFD) else { return false }
        for component in components {
            let next = openat(current, component, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            guard next >= 0 else { return false }
            _ = close(current)
            current = next
        }
        return sameDirectory(current, parentFD)
    }

    private static func sameDirectory(_ a: Int32, _ b: Int32) -> Bool {
        var left = stat(), right = stat()
        return fstat(a, &left) == 0 && fstat(b, &right) == 0
            && (left.st_mode & S_IFMT) == S_IFDIR && (right.st_mode & S_IFMT) == S_IFDIR
            && left.st_dev == right.st_dev && left.st_ino == right.st_ino
    }
}
