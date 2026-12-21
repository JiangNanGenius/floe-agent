// FloeWorkspace — File service shared by agent tools and the inspector.
// See docs/ARCHITECTURE_AGENT_WORKSPACE.md §3/§6: every operation resolves
// through `WorkspacePathGuard`, honors cooperative cancellation, and enforces
// the output limits in the §6 tool table (≤200 entries/page, ≤64 KiB reads,
// ≤100 search hits with ≤200-character context, mtime+sha256 write-conflict
// detection, unified-diff subset for patches).

import Foundation
import Crypto
import FloeCore
import FloeTools
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

/// One entry in a directory listing.
public struct FileNode: Sendable, Equatable {
    public var name: String
    public var relativePath: String
    public var isDirectory: Bool
    public var size: Int64

    public init(name: String, relativePath: String, isDirectory: Bool, size: Int64) {
        self.name = name
        self.relativePath = relativePath
        self.isDirectory = isDirectory
        self.size = size
    }
}

/// One page of a lazy directory listing.
public struct DirectoryPage: Sendable, Equatable {
    public var entries: [FileNode]
    /// Opaque cursor for the next page; nil when the listing is exhausted.
    public var nextPageToken: String?

    public init(entries: [FileNode], nextPageToken: String?) {
        self.entries = entries
        self.nextPageToken = nextPageToken
    }
}

/// Result of a bounded file read.
public struct FileContent: Sendable, Equatable {
    public var text: String
    /// True when the file continues past the returned window.
    public var truncated: Bool
    /// Total number of lines in the file (always reported, even when the
    /// window is truncated).
    public var totalLines: Int
    /// Byte offset of the returned window within the file.
    public var byteOffset: Int
    /// Whole-file byte count, independent from this page's decoded text.
    public var totalBytes: Int
    public var bytesReturned: Int { text.utf8.count }
    /// Exact UTF-8 byte boundary for the next page, nil at EOF.
    public var nextOffset: Int? { truncated ? byteOffset + bytesReturned : nil }

    public init(text: String, truncated: Bool, totalLines: Int, byteOffset: Int, totalBytes: Int? = nil) {
        self.text = text
        self.truncated = truncated
        self.totalLines = totalLines
        self.byteOffset = byteOffset
        self.totalBytes = totalBytes ?? byteOffset + text.utf8.count
    }
}

/// One search hit with bounded context.
public struct SearchHit: Sendable, Equatable {
    public var relativePath: String
    public var lineNumber: Int
    /// Matching line trimmed to ≤200 characters.
    public var context: String

    public init(relativePath: String, lineNumber: Int, context: String) {
        self.relativePath = relativePath
        self.lineNumber = lineNumber
        self.context = context
    }
}

/// Outcome of a successful write.
public struct WriteOutcome: Sendable, Equatable {
    public var bytesWritten: Int
    public var sha256: String
    /// File modification date after the write (seconds since 1970).
    public var mtime: Double

    public init(bytesWritten: Int, sha256: String, mtime: Double) {
        self.bytesWritten = bytesWritten
        self.sha256 = sha256
        self.mtime = mtime
    }
}

/// Outcome of a successfully applied patch.
public struct PatchOutcome: Sendable, Equatable {
    public var hunksApplied: Int
    public var linesAdded: Int
    public var linesRemoved: Int
    public var sha256: String

    public init(hunksApplied: Int, linesAdded: Int, linesRemoved: Int, sha256: String) {
        self.hunksApplied = hunksApplied
        self.linesAdded = linesAdded
        self.linesRemoved = linesRemoved
        self.sha256 = sha256
    }
}

/// File metadata snapshot.
public struct WorkspaceFileMetadata: Sendable, Equatable {
    public var relativePath: String
    public var size: Int64
    /// Modification date, seconds since 1970.
    public var mtime: Double
    /// Uniform Type Identifier, best effort.
    public var uti: String
    public var sha256: String
    public var isSymlink: Bool
    public var isDirectory: Bool

    public init(
        relativePath: String,
        size: Int64,
        mtime: Double,
        uti: String,
        sha256: String,
        isSymlink: Bool,
        isDirectory: Bool
    ) {
        self.relativePath = relativePath
        self.size = size
        self.mtime = mtime
        self.uti = uti
        self.sha256 = sha256
        self.isSymlink = isSymlink
        self.isDirectory = isDirectory
    }
}

/// File operations confined to a workspace root. Shared by the agent file
/// tools (T04) and the file inspector (T05).
public struct WorkspaceFileService: Sendable {

    /// Directory listing page size.
    public static let pageSize = 200
    /// Maximum bytes returned by a single `readFile` call (64 KiB).
    public static let readChunkBytes = 64 * 1024
    /// Maximum search hits per query.
    public static let maxSearchHits = 100
    /// Maximum context characters per search hit.
    public static let maxHitContextCharacters = 200
    /// Hard bounds for hostile or exceptionally large File Provider trees.
    public static let maxDirectoryEntries = 5_000
    public static let maxSearchFiles = 10_000
    /// Directories pruned during search (VCS internals, build products).
    private static let searchSkipDirectories: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "DerivedData", ".swiftpm"
    ]

    public let guardResolver: WorkspacePathGuard

    /// Optional gate invoked with the RESOLVED target URL before any mutation
    /// (create-overwrite, write, patch, binary write, move source/destination,
    /// copy destination, delete). Reads never invoke it. The design freeze
    /// registry wires this to block ordinary writes to a frozen design
    /// original; the trusted design commit port constructs its service
    /// WITHOUT a gate (it is the verified adoption path).
    public let mutationGuard: (@Sendable (URL) throws -> Void)?

    /// Optional trusted task/run provenance attached to recovery points
    /// captured by this service. Never decoded from model arguments.
    public let recoveryContext: WorkspaceRecoveryContext?
    /// Bounds and retention for durable workspace recovery points.
    public let recoveryPolicy: WorkspaceRecoveryPolicy
    /// Optional App-private recovery repository base (defaults to
    /// `Application Support/FloeAgent/WorkspaceRecovery/v1`, outside the
    /// workspace so user folders are never polluted or exported).
    public let recoveryStoreBaseURL: URL?
    let sequenceCounter = WorkspaceRecoverySequenceCounter()

    /// `FileManager` is not Sendable; the shared instance is documented as
    /// safe to call from any thread (we never set a delegate), so we access
    /// it through this computed property instead of a stored one.
    private var fileManager: FileManager { FileManager.default }

    public init(
        guard guardResolver: WorkspacePathGuard,
        mutationGuard: (@Sendable (URL) throws -> Void)? = nil,
        recoveryContext: WorkspaceRecoveryContext? = nil,
        recoveryPolicy: WorkspaceRecoveryPolicy = .default,
        recoveryStoreBaseURL: URL? = nil
    ) {
        self.guardResolver = guardResolver
        self.mutationGuard = mutationGuard
        self.recoveryContext = recoveryContext
        self.recoveryPolicy = recoveryPolicy
        self.recoveryStoreBaseURL = recoveryStoreBaseURL
    }

    var recoveryStore: WorkspaceRecoveryStore {
        WorkspaceRecoveryStore(
            rootURL: guardResolver.rootURL,
            policy: recoveryPolicy,
            baseURL: recoveryStoreBaseURL,
            excludedWorkspaceRoots: guardResolver.mountRootURLs.map(\.path)
        )
    }

    func rejectRecoveryStoreMutation(_ url: URL) throws {
        let store = recoveryStore
        if let repository = try? store.repositoryURL() {
            let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path.lowercased()
            let root = repository.path.lowercased()
            if candidate == root || candidate.hasPrefix(root + "/") {
                throw WorkspaceToolError.secretFile(url.lastPathComponent)
            }
        }
    }

    func assertNotFrozen(_ url: URL) throws {
        try mutationGuard?(url)
    }

    // MARK: - Listing

    /// Lists a directory one page at a time (lazy loading). Directories sort
    /// before files; both are ordered by localized name. Optional filters are
    /// applied before pagination so page tokens stay consistent.
    public func listDirectory(
        _ path: String,
        pageToken: String?,
        nameContains: String? = nil,
        includeDirectories: Bool = true,
        includeFiles: Bool = true,
        cancellation: CancellationToken? = nil
    ) throws -> DirectoryPage {
        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        guard isDirectory.boolValue else {
            throw WorkspaceToolError.invalidArguments("path is not a directory: \(path)")
        }

        guard let enumerator = fileManager.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles, .skipsSubdirectoryDescendants]
        ) else {
            throw WorkspaceToolError.notFound(path)
        }
        var names: [String] = []
        names.reserveCapacity(min(Self.maxDirectoryEntries, Self.pageSize * 2))
        let needle = nameContains?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var scanned = 0
        for case let child as URL in enumerator {
            try cancellation?.throwIfCancelled()
            guard scanned < Self.maxDirectoryEntries else {
                throw WorkspaceToolError.tooLarge(limit: Self.maxDirectoryEntries)
            }
            scanned += 1
            let name = child.lastPathComponent
            if !needle.isEmpty, name.range(of: needle, options: .caseInsensitive) == nil { continue }
            if !includeDirectories || !includeFiles {
                let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                guard isDirectory ? includeDirectories : includeFiles else { continue }
            }
            names.append(name)
        }
        names.sort { $0.localizedStandardCompare($1) == .orderedAscending }

        let startIndex = Self.decodePageToken(pageToken, count: names.count)
        let endIndex = min(startIndex + Self.pageSize, names.count)

        var entries: [FileNode] = []
        entries.reserveCapacity(endIndex - startIndex)
        let baseRelative = Self.normalizedRelativePath(path)
        for name in names[startIndex..<endIndex] {
            try cancellation?.throwIfCancelled()
            let child = url.appendingPathComponent(name)
            let childIsDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            let size = (try? fileManager.attributesOfItem(atPath: child.path)[.size] as? NSNumber)?
                .int64Value ?? 0
            let relative = baseRelative.isEmpty ? name : baseRelative + "/" + name
            entries.append(FileNode(name: name, relativePath: relative, isDirectory: childIsDirectory, size: size))
        }
        entries.sort { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }

        let nextToken = endIndex < names.count ? String(endIndex) : nil
        return DirectoryPage(entries: entries, nextPageToken: nextToken)
    }

    // MARK: - Reading

    /// Reads up to `readChunkBytes` from `path`, starting at byte `offset`
    /// (0-based, clamped to the file size). Returns a truncation flag and
    /// the file's total line count.
    public func readFile(
        _ path: String,
        byteOffset: Int = 0,
        limit: Int = WorkspaceFileService.readChunkBytes,
        cancellation: CancellationToken? = nil
    ) throws -> FileContent {
        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        guard !isDirectory.boolValue else {
            throw WorkspaceToolError.isDirectory(path)
        }
        try guardResolver.assertReadableSize(url)

        let data = try Data(floeContentsOf: url)
        let clampedOffset = max(0, min(byteOffset, data.count))
        guard data.count <= guardResolver.maxReadBytes else {
            throw WorkspaceToolError.tooLarge(limit: guardResolver.maxReadBytes)
        }
        let window = try WorkspaceTextPage.decode(
            data: Data(data.dropFirst(clampedOffset).prefix(Self.readChunkBytes)),
            offset: clampedOffset, totalBytes: data.count, limit: limit)
        try cancellation?.throwIfCancelled()
        let whole = String(decoding: data, as: UTF8.self)
        return FileContent(text: window.text, truncated: window.truncated,
            totalLines: Self.lineCount(of: whole), byteOffset: clampedOffset, totalBytes: data.count)
    }

    /// Reads a complete UTF-8-compatible text file for interactive editing.
    ///
    /// Agent reads stay chunked at 64 KiB, but an editor must never save a
    /// truncated window over the original file. Editable files therefore use
    /// the stricter of the workspace read and write limits and fail closed
    /// when the complete contents cannot be loaded and saved safely.
    public func readFileForEditing(
        _ path: String,
        cancellation: CancellationToken? = nil
    ) throws -> FileContent {
        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        guard !isDirectory.boolValue else {
            throw WorkspaceToolError.isDirectory(path)
        }
        try guardResolver.assertReadableSize(url)

        let data = try Data(floeContentsOf: url)
        guard data.count <= guardResolver.maxWriteBytes else {
            throw WorkspaceToolError.tooLarge(limit: guardResolver.maxWriteBytes)
        }
        // Content classification is bounded by the shared text policy (the
        // read itself is already capped above). A leading UTF-8 BOM is kept
        // as U+FEFF so read/modify/write remains byte-exact; invalid UTF-8 or
        // NUL-bearing bytes are refused, never decoded lossily.
        guard let text = WorkspaceTextPolicy.decodeUTF8(data) else {
            throw WorkspaceToolError.invalidArguments("file is not editable text: \(path)")
        }
        return FileContent(
            text: text,
            truncated: false,
            totalLines: Self.lineCount(of: text),
            byteOffset: 0
        )
    }

    // MARK: - Search

    /// Case-insensitive substring search over file and directory *names*
    /// beneath `path` (defaults to the root). Returns at most `maxResults`
    /// relative paths; directories carry a trailing "/".
    public func searchFileNames(
        query: String,
        in path: String = "",
        maxResults: Int = WorkspaceFileService.maxSearchHits,
        cancellation: CancellationToken? = nil
    ) throws -> [String] {
        try cancellation?.throwIfCancelled()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceToolError.invalidArguments("query must not be empty")
        }
        let startURL = path.isEmpty
            ? guardResolver.rootURL
            : try guardResolver.resolve(path)
        var startIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: startURL.path, isDirectory: &startIsDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        let cappedResults = max(1, min(maxResults, Self.maxSearchHits))
        let basePath = guardResolver.rootURL.path
        var hits: [String] = []

        if !startIsDirectory.boolValue {
            if startURL.lastPathComponent.range(of: trimmed, options: .caseInsensitive) != nil {
                hits.append(Self.relativePath(of: startURL.path, under: basePath))
            }
            return hits
        }
        guard let enumerator = fileManager.enumerator(
            at: startURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var visited = 0
        for case let url as URL in enumerator {
            try cancellation?.throwIfCancelled()
            visited += 1
            guard visited <= Self.maxSearchFiles else {
                throw WorkspaceToolError.tooLarge(limit: Self.maxSearchFiles)
            }
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            let isDirectory = values.isDirectory == true
            if isDirectory, Self.searchSkipDirectories.contains(url.lastPathComponent) {
                enumerator.skipDescendants()
                continue
            }
            guard isDirectory || values.isRegularFile == true else { continue }
            guard !guardResolver.isSecretPath(url) else { continue }
            guard url.lastPathComponent.range(of: trimmed, options: .caseInsensitive) != nil else { continue }
            var relative = Self.relativePath(of: url.path, under: basePath)
            if isDirectory, !relative.hasSuffix("/") { relative += "/" }
            hits.append(relative)
            if hits.count >= cappedResults { break }
        }
        return hits
    }

    /// Case-insensitive substring search over text files beneath `path`
    /// (defaults to the root). Returns at most `maxSearchHits` hits; each
    /// hit's context is trimmed to `maxHitContextCharacters`.
    public func search(
        query: String,
        in path: String = "",
        maxResults: Int = WorkspaceFileService.maxSearchHits,
        cancellation: CancellationToken? = nil
    ) throws -> [SearchHit] {
        try cancellation?.throwIfCancelled()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WorkspaceToolError.invalidArguments("query must not be empty")
        }
        let startURL = path.isEmpty
            ? guardResolver.rootURL
            : try guardResolver.resolve(path)
        var startIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: startURL.path, isDirectory: &startIsDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }

        let cappedResults = max(1, min(maxResults, Self.maxSearchHits))
        var hits: [SearchHit] = []
        let basePath = guardResolver.rootURL.path

        let files = startIsDirectory.boolValue
            ? try enumerateTextFiles(under: startURL, cancellation: cancellation)
            : [startURL]
        for file in files {
            try cancellation?.throwIfCancelled()
            if hits.count >= cappedResults { break }
            guard !guardResolver.isSecretPath(file) else { continue }
            guard let size = (try? fileManager.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?
                .intValue, size <= guardResolver.maxReadBytes else { continue }
            guard let data = try? Data(contentsOf: file) else { continue }
            guard Self.looksLikeText(data) else { continue }
            let text = String(decoding: data, as: UTF8.self)
            let relative = Self.relativePath(of: file.path, under: basePath)
            var lineNumber = 0
            for line in text.components(separatedBy: .newlines) {
                lineNumber += 1
                if hits.count >= cappedResults { break }
                guard line.range(of: trimmed, options: .caseInsensitive) != nil else { continue }
                let context = String(line.prefix(Self.maxHitContextCharacters))
                hits.append(SearchHit(relativePath: relative, lineNumber: lineNumber, context: context))
            }
        }
        return hits
    }

    // MARK: - Writing

    /// Creates a new file, failing when the target already exists unless
    /// `overwrite` is true. Existing directories are never overwritten.
    @discardableResult
    public func createFile(
        _ path: String,
        content: String,
        overwrite: Bool = false,
        cancellation: CancellationToken? = nil
    ) throws -> WriteOutcome {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard overwrite, !isDirectory.boolValue else {
                throw isDirectory.boolValue
                    ? WorkspaceToolError.alreadyExists(path)
                    : WorkspaceToolError.alreadyExistsOverwritable(path)
            }
        }
        try assertNotFrozen(url)
        try cancellation?.throwIfCancelled()
        try Task.checkCancellation()
        return try performWrite(url, path: path, content: content, recoveryKind: .overwritten, operation: "createFile", cancellation: cancellation)
    }

    /// Creates a new binary file (e.g. a verified DWG export), failing when the
    /// target already exists unless `overwrite` is true. Bytes are written
    /// atomically and the resulting SHA-256 is returned.
    @discardableResult
    public func createBinaryFile(
        _ path: String,
        data: Data,
        overwrite: Bool = false,
        replacing expected: WorkspaceFileMetadata? = nil,
        cancellation: CancellationToken? = nil
    ) throws -> WriteOutcome {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        if let expected {
            // Keep the original selection and the commit in one workspace mutation.
            // A removed or redirected document must never become a new file.
            guard overwrite, !expected.isDirectory, !expected.isSymlink,
                  url.standardizedFileURL == guardResolver.rootURL.appendingPathComponent(path).standardizedFileURL,
                  try fileManager.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType == .typeRegular,
                  try deletionMetadata(path, cancellation: cancellation) == expected else {
                throw WorkspaceToolError.conflict(expected: "selected document", actual: "file changed")
            }
        }
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            guard overwrite, !isDirectory.boolValue else {
                throw isDirectory.boolValue
                    ? WorkspaceToolError.alreadyExists(path)
                    : WorkspaceToolError.alreadyExistsOverwritable(path)
            }
        }
        try assertNotFrozen(url)
        try guardResolver.assertWritableSize(bytes: data.count)
        try guardResolver.assertWritable(url)
        try rejectRecoveryStoreMutation(url)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let captured = try captureOverwriteIfNeeded(
            at: url, path: Self.normalizedRelativePath(path), kind: .overwritten,
            operation: "createBinaryFile", expectedNewSHA256: Self.sha256Hex(of: data),
            recovery: nil, cancellation: cancellation
        )
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            if let captured { try? recoveryStore.discard(captured.id, batchID: captured.batchID) }
            throw error
        }
        // Wake observers after the commit without exposing paths or text.
        if ["md", "txt"].contains(url.pathExtension.lowercased()) {
            NotificationCenter.default.post(name: Notification.Name("FloeAssistantSourceDidCommit"), object: nil)
        }
        let mtime = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? Date().timeIntervalSince1970
        return WriteOutcome(bytesWritten: data.count, sha256: Self.sha256Hex(of: data), mtime: mtime)
    }

    /// Creates a directory (and any missing intermediate parents). Fails when
    /// a file already exists at the target path.
    public func createDirectory(
        _ path: String,
        cancellation: CancellationToken? = nil
    ) throws {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                throw WorkspaceToolError.alreadyExists(path)
            }
            throw WorkspaceToolError.invalidArguments("A file already exists at \(path)")
        }
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
    }

    /// Writes `content` to `path` with optimistic-concurrency checking.
    ///
    /// When `expectedMtime`/`expectedSHA256` are provided and the file
    /// exists, both must match the current on-disk state; a mismatch throws
    /// `.conflict` and nothing is overwritten. When the file does not exist,
    /// the expectations must be absent (creating through `writeFile` with a
    /// stale expectation is a conflict).
    @discardableResult
    public func writeFile(
        _ path: String,
        content: String,
        expectedMtime: Double? = nil,
        expectedSHA256: String? = nil,
        cancellation: CancellationToken? = nil
    ) throws -> WriteOutcome {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        let exists = fileManager.fileExists(atPath: url.path)
        if exists {
            if expectedMtime != nil || expectedSHA256 != nil {
                let actualMtime = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
                    .timeIntervalSince1970 ?? 0
                let actualSHA = Self.sha256Hex(of: try Data(contentsOf: url))
                if let expectedMtime, abs(actualMtime - expectedMtime) > 1.0 {
                    throw WorkspaceToolError.conflict(
                        expected: "mtime \(expectedMtime)", actual: "mtime \(actualMtime)"
                    )
                }
                if let expectedSHA256, actualSHA.lowercased() != expectedSHA256.lowercased() {
                    throw WorkspaceToolError.conflict(
                        expected: "sha256 \(expectedSHA256)", actual: "sha256 \(actualSHA)"
                    )
                }
            }
        } else if expectedMtime != nil || expectedSHA256 != nil {
            throw WorkspaceToolError.conflict(
                expected: "existing file", actual: "missing file"
            )
        }
        try assertNotFrozen(url)
        try cancellation?.throwIfCancelled()
        try Task.checkCancellation()
        return try performWrite(url, path: path, content: content, recoveryKind: .overwritten, operation: "writeFile", cancellation: cancellation)
    }

    // MARK: - Patch

    /// Applies a standard unified diff (single-file subset) to `path`.
    /// Hunks are applied sequentially; if any hunk fails, nothing is written.
    /// Multi-file patches are rejected up front.
    @discardableResult
    public func applyPatch(
        _ path: String,
        patch: String,
        cancellation: CancellationToken? = nil
    ) throws -> PatchOutcome {
        try applyPatchWithChange(path, patch: patch, cancellation: cancellation).outcome
    }

    func applyPatchWithChange(
        _ path: String, patch: String, expectedSHA256: String? = nil, cancellation: CancellationToken?
    ) throws -> (outcome: PatchOutcome, changed: Bool, path: String?, reversal: String?) {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        guard !isDirectory.boolValue else {
            throw WorkspaceToolError.isDirectory(path)
        }
        try guardResolver.assertReadableSize(url)
        try assertNotFrozen(url)

        let hunks = try Self.parseUnifiedDiff(patch)
        let originalData = try Data(floeContentsOf: url)
        let digest = Self.sha256Hex(of: originalData)
        try WorkspaceTextEdit.check(expectedSHA256, actual: digest)
        let original = try WorkspaceTextEdit.decode(originalData)
        let application: WorkspaceTextMutationContract.Application
        do {
            application = try WorkspaceTextMutationContract.apply(hunks: hunks, to: original) {
                try cancellation?.throwIfCancelled()
            }
        } catch let error as WorkspaceTextMutationContract.ContractError {
            throw WorkspaceToolError.invalidPatch(error.reason)
        }
        let patched = application.text
        let outcome = try performWrite(url, path: path, content: patched, recoveryKind: .patched, operation: "applyPatch", cancellation: cancellation)
        let patchOutcome = PatchOutcome(
            hunksApplied: application.hunksApplied,
            linesAdded: application.linesAdded,
            linesRemoved: application.linesRemoved,
            sha256: outcome.sha256
        )
        let saved = writtenFile(outcome, baseline: .existing(original), content: patched, path: receiptPath(path, resolved: url))
        return (patchOutcome, !originalData.elementsEqual(patched.utf8), saved.path, saved.reversal)
    }

    // MARK: - Move / Delete

    /// Native Studio project packages whose suffix selects their editor and
    /// durable local binding. Renaming must never strip or swap this suffix.
    public static let studioProjectExtensions: Set<String> = [
        "floeeda", "floegis", "floemap", "floebuilding", "floework"
    ]

    /// Refuses moves that would detach a Studio project from its format (or
    /// disguise an ordinary file/directory as a Studio package). Moving a
    /// parent directory keeps every descendant's suffix intact and is allowed.
    public static func validateStudioProjectMove(source: String, destination: String) throws {
        let sourceExt = (normalizedRelativePath(source) as NSString).pathExtension.lowercased()
        let destinationExt = (normalizedRelativePath(destination) as NSString).pathExtension.lowercased()
        guard sourceExt != destinationExt else { return }
        if studioProjectExtensions.contains(sourceExt) {
            let ext = "." + sourceExt
            throw WorkspaceToolError.invalidArguments(FloeL10n.isChinese
                ? "移动或重命名工程时，请保留 \(ext) 扩展名，不要去掉或改成其他格式。"
                : "Keep the \(ext) extension when moving or renaming a project; don’t remove or change its format.")
        }
        if studioProjectExtensions.contains(destinationExt) {
            let ext = "." + destinationExt
            throw WorkspaceToolError.invalidArguments(FloeL10n.isChinese
                ? "不能将普通文件或文件夹重命名为 \(ext) 工程；请在工程中另存或导出。"
                : "A plain file or folder can’t be renamed to a \(ext) project; save or export from a project instead.")
        }
    }

    /// Moves a file or directory. Both paths are resolved through the guard.
    /// Every local move/rename records an undoable recovery entry; if that
    /// record cannot be persisted the move is rolled back.
    public func move(
        _ from: String,
        to: String,
        cancellation: CancellationToken? = nil
    ) throws {
        try performMove(from, to: to, recovery: nil, cancellation: cancellation)
    }

    func performMove(
        _ from: String,
        to: String,
        recovery: WorkspaceRecoveryContext?,
        cancellation: CancellationToken? = nil,
        recording: Bool = true
    ) throws {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        try Self.validateStudioProjectMove(source: from, destination: to)
        let source = try guardResolver.resolve(from)
        try rejectWorkspaceRootMutation(source, operation: "move")
        try rejectRecoveryStoreMutation(source)
        try assertNotFrozen(source)
        guard fileManager.fileExists(atPath: source.path) else {
            throw WorkspaceToolError.notFound(from)
        }
        let destination = try guardResolver.resolve(to)
        try rejectRecoveryStoreMutation(destination)
        try rejectDescendantDestination(source: source, destination: destination, operation: "move")
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw WorkspaceToolError.alreadyExists(to)
        }
        try assertNotFrozen(destination)
        let sourcePath = Self.normalizedRelativePath(from)
        let destinationPath = Self.normalizedRelativePath(to)
        if recording {
            _ = try recoveryStore.ensureRepository()
        }
        if try !CADMachiningCompanion.transferIfPresent(source: source, destination: destination, copy: false,
            guard: guardResolver, mutationGuard: mutationGuard, cancellation: cancellation) {
            let parent = destination.deletingLastPathComponent()
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            try fileManager.moveItem(at: source, to: destination)
        }
        guard recording else { return }
        do {
            try recordMove(from: sourcePath, to: destinationPath, destinationURL: destination, recovery: recovery, cancellation: cancellation)
        } catch {
            // Do not recurse into a failing recovery store or let a cancelled
            // token prevent rollback. performMove still refuses collisions.
            do {
                try performMove(to, to: from, recovery: nil, cancellation: nil, recording: false)
            } catch let rollback {
                throw WorkspaceRecoveryError.storeUnavailable("Could not undo move: " + rollback.localizedDescription)
            }
            throw error
        }
    }

    /// Copies a file or directory (recursively) within the workspace.
    public func copy(
        _ from: String,
        to: String,
        cancellation: CancellationToken? = nil
    ) throws {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let source = try guardResolver.resolve(from)
        try rejectWorkspaceRootMutation(source, operation: "copy")
        guard fileManager.fileExists(atPath: source.path) else {
            throw WorkspaceToolError.notFound(from)
        }
        let destination = try guardResolver.resolve(to)
        try rejectDescendantDestination(source: source, destination: destination, operation: "copy")
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw WorkspaceToolError.alreadyExists(to)
        }
        try assertNotFrozen(destination)
        if try CADMachiningCompanion.transferIfPresent(source:source,destination:destination,copy:true,
            guard:guardResolver,mutationGuard:mutationGuard,cancellation:cancellation) { return }
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        try fileManager.copyItem(at: source, to: destination)
    }

    /// Imports an already user-selected file without applying the model payload
    /// limit. This is a trusted UI boundary, not a tool: callers must verify
    /// attachment/task ownership and hold any security-scoped source access.
    /// Streams into a same-directory temporary file, validates before a
    /// no-overwrite move, and preserves both the source and existing edits.
    @discardableResult
    public func importUserFile(
        from source: URL, to path: String, expectedSHA256: String?,
        replacing selected: WorkspaceFileMetadata? = nil,
        cancellation: CancellationToken? = nil,
        recordStagedFile: (@Sendable (URL) throws -> Void)? = nil,
        validateBeforeCommit: (@Sendable () throws -> Void)? = nil
    ) throws -> WriteOutcome {
        let lock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        lock.lock(); defer { lock.unlock() }
        try cancellation?.throwIfCancelled()
        let destination = try guardResolver.resolve(path)
        try rejectWorkspaceRootMutation(destination, operation: "import")
        try guardResolver.assertWritable(destination)
        try assertNotFrozen(destination)
        // resolve() and rootURL share WorkspacePathGuard's component-wise
        // physical path. Re-standardizing this root can turn /private/var
        // into /var while a new destination still starts with /private/var.
        let root = guardResolver.rootURL
        guard destination.path.hasPrefix(root.path + "/") else { throw WorkspaceToolError.escapesRoot(path) }
        // Reject symlink components even if their resolved target stays inside
        // the workspace; importing must not silently select another document.
        let normalized = (path.trimmingCharacters(in: .whitespaces) as NSString).standardizingPath
        var cursor = root
        for component in normalized.split(separator: "/") {
            cursor.appendPathComponent(String(component))
            var info = stat()
            if lstat(cursor.path, &info) == 0 {
                guard (info.st_mode & S_IFMT) != S_IFLNK else {
                    throw WorkspaceToolError.escapesRoot(path)
                }
            } else if errno != ENOENT {
                throw WorkspaceToolError.escapesRoot(path)
            }
        }
        guard selected != nil || !fileManager.fileExists(atPath: destination.path) else { throw WorkspaceToolError.alreadyExists(path) }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let before = try source.resourceValues(forKeys: keys)
        guard before.isRegularFile == true, before.isSymbolicLink != true,
              let expectedSize = before.fileSize, expectedSize > 0 else {
            throw WorkspaceToolError.invalidArguments("Import requires a nonempty regular file")
        }
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        if let available = try fileManager.attributesOfFileSystem(forPath: parent.path)[.systemFreeSize] as? NSNumber,
           available.uint64Value < UInt64(expectedSize) {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let staging = parent.appendingPathComponent(".floe-import-" + UUID().uuidString)
        defer { try? fileManager.removeItem(at: staging) }
        guard fileManager.createFile(atPath: staging.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }
        var count = 0
        while true {
            try cancellation?.throwIfCancelled()
            guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            guard count <= expectedSize - chunk.count else {
                throw WorkspaceToolError.conflict(expected: "unchanged attachment", actual: "source grew")
            }
            try output.write(contentsOf: chunk)
            count += chunk.count
        }
        try output.synchronize()
        let after = try source.resourceValues(forKeys: keys)
        guard count == expectedSize, after.fileSize == before.fileSize,
              after.contentModificationDate == before.contentModificationDate else {
            throw WorkspaceToolError.conflict(expected: "unchanged attachment", actual: "source changed")
        }
        let digest = try FloeDigest.sha256Hex(ofFileAt: staging, isCancelled: { cancellation?.isCancelled == true })
        let sourceDigest = try FloeDigest.sha256Hex(ofFileAt: source, isCancelled: { cancellation?.isCancelled == true })
        guard digest == sourceDigest, expectedSHA256.map({ $0.isEmpty || $0.lowercased() == digest }) ?? true else {
            throw WorkspaceToolError.conflict(expected: "attachment digest", actual: "source changed")
        }
        try cancellation?.throwIfCancelled()
        try guardResolver.assertWritable(destination)
        try assertNotFrozen(destination)
        try recordStagedFile?(staging)
        try cancellation?.throwIfCancelled()
        try validateBeforeCommit?()
        if let selected {
            guard !selected.isDirectory, !selected.isSymlink,
                  try guardResolver.resolve(path) == destination,
                  try fileManager.attributesOfItem(atPath: destination.path)[.type] as? FileAttributeType == .typeRegular,
                  try deletionMetadata(path, cancellation: cancellation) == selected else {
                throw WorkspaceToolError.conflict(expected: "selected document", actual: "file changed")
            }
            let captured = try captureOverwriteIfNeeded(
                at: destination, path: Self.normalizedRelativePath(path), kind: .overwritten,
                operation: "importUserFile", expectedNewSHA256: digest,
                recovery: nil, cancellation: cancellation
            )
            do {
                try cancellation?.throwIfCancelled()
                try assertNotFrozen(destination)
                guard rename(staging.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            } catch {
                if let captured { try? recoveryStore.discard(captured.id, batchID: captured.batchID) }
                throw error
            }
        } else {
            // FileManager.moveItem never overwrites a destination appearing late.
            try fileManager.moveItem(at: staging, to: destination)
        }
        let modified = try destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return WriteOutcome(bytesWritten: count, sha256: digest, mtime: modified?.timeIntervalSince1970 ?? 0)
    }

    /// Deletes a file or directory recoverably. A verified recovery point is
    /// persisted BEFORE the original is removed; if recovery storage fails,
    /// the delete fails closed and the original stays untouched. Non-empty
    /// directories are only removed when `recursive` is true.
    public func delete(
        _ path: String,
        recursive: Bool = false,
        expectedMetadata: WorkspaceFileMetadata? = nil,
        expectedResolvedURL: URL? = nil,
        cancellation: CancellationToken? = nil
    ) throws {
        try performDelete(
            path, recursive: recursive, expectedMetadata: expectedMetadata,
            expectedResolvedURL: expectedResolvedURL, recovery: nil, cancellation: cancellation
        )
    }

    @discardableResult
    func performDelete(
        _ path: String,
        recursive: Bool = false,
        expectedMetadata: WorkspaceFileMetadata? = nil,
        expectedResolvedURL: URL? = nil,
        recovery: WorkspaceRecoveryContext? = nil,
        sequence: UInt64? = nil,
        cancellation: CancellationToken? = nil
    ) throws -> WorkspaceRecoveryEntry {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        if let expectedResolvedURL, url.standardizedFileURL.resolvingSymlinksInPath() != expectedResolvedURL.standardizedFileURL {
            throw WorkspaceToolError.conflict(expected: "selected file location", actual: "file moved")
        }
        try rejectWorkspaceRootMutation(url, operation: "delete")
        try rejectRecoveryStoreMutation(url)
        try assertNotFrozen(url)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        func verifySelection(includingCompanion: Bool) throws {
            guard expectedMetadata != nil || includingCompanion else { return }
            let actual = try deletionMetadata(path, cancellation: cancellation)
            guard expectedMetadata == nil || actual == expectedMetadata else {
                throw WorkspaceToolError.conflict(expected: "selected file version", actual: "file changed")
            }
        }
        if isDirectory.boolValue && !recursive {
            let children = try fileManager.contentsOfDirectory(atPath: url.path)
            guard children.isEmpty else {
                throw WorkspaceToolError.invalidArguments(
                    "directory is not empty; use recursive delete to remove it: \(path)"
                )
            }
        }
        let canonicalPath = Self.normalizedRelativePath(path)
        if isDirectory.boolValue {
            try verifySelection(includingCompanion: false)
            if let companion = try CADMachiningCompanion.existingCompanion(for: url, guard: guardResolver) {
                try assertNotFrozen(companion)
            }
            let entry = try captureDeletion(
                at: url, path: canonicalPath, isDirectory: true,
                expectedSHA256: expectedMetadata?.sha256, recovery: recovery,
                sequence: sequence ?? nextSequence(), cancellation: cancellation
            )
            do {
                if try CADMachiningCompanion.deleteIfPresent(source: url,
                    guard: guardResolver, mutationGuard: mutationGuard, cancellation: cancellation,
                    verifySelection: { try verifySelection(includingCompanion: true) }) {
                    return entry
                }
                try assertNotFrozen(url)
                try cancellation?.throwIfCancelled()
                try fileManager.removeItem(at: url)
                return entry
            } catch {
                // removeItem can leave a partial tree. Preserve its only complete backup.
                if (try? liveItemDigest(at: url, includeCompanion: entry.hasCompanion)) == entry.sha256 {
                    try? recoveryStore.discard(entry.id, batchID: entry.batchID)
                }
                throw error
            }
        }
        try verifySelection(includingCompanion: false)
        let entry = try captureDeletion(
            at: url, path: canonicalPath, isDirectory: false,
            expectedSHA256: expectedMetadata?.sha256, recovery: recovery,
            sequence: sequence ?? nextSequence(), cancellation: cancellation
        )
        do {
            try assertNotFrozen(url)
            try cancellation?.throwIfCancelled()
            try fileManager.removeItem(at: url)
            return entry
        } catch {
            if fileManager.fileExists(atPath: url.path) {
                try? recoveryStore.discard(entry.id, batchID: entry.batchID)
            }
            throw error
        }
    }

    /// Two-phase recoverable batch delete grouped under one `batchID`.
    /// Phase 1 validates every path (rejecting duplicates, nested descendants,
    /// directories without `recursive`, frozen/secret paths and stale
    /// `expectedMetadata`) and captures ALL recovery points within policy
    /// budgets before anything is removed. Phase 2 removes the originals; if
    /// an I/O failure interrupts phase 2, completed items remain restorable as
    /// one batch. Never falls back to permanent deletion.
    @discardableResult
    public func deleteBatch(
        _ paths: [String],
        recursive: Bool = false,
        expectedMetadata: [String: WorkspaceFileMetadata]? = nil,
        recovery: WorkspaceRecoveryContext? = nil,
        cancellation: CancellationToken? = nil
    ) throws -> [WorkspaceRecoveryEntry] {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        guard !paths.isEmpty, paths.count <= recoveryPolicy.maxBatchItems else {
            throw WorkspaceToolError.invalidArguments("paths must contain 1...\(recoveryPolicy.maxBatchItems) entries")
        }
        let normalized = paths.map { Self.normalizedRelativePath($0) }
        guard normalized.allSatisfy({ !$0.isEmpty }), Set(normalized).count == normalized.count else {
            throw WorkspaceToolError.invalidArguments("paths must not contain empty or duplicate entries")
        }
        for path in normalized where normalized.contains(where: { $0 != path && path.hasPrefix($0 + "/") }) {
            throw WorkspaceToolError.invalidArguments("paths must not contain both a folder and its descendant: \(path)")
        }

        struct PlannedDelete {
            let raw: String
            let canonical: String
            let url: URL
            let isDirectory: Bool
            let expected: WorkspaceFileMetadata?
        }
        var plans: [PlannedDelete] = []
        plans.reserveCapacity(paths.count)
        // Phase 1a: validate every path and CAS precondition before capturing.
        for (raw, canonical) in zip(paths, normalized) {
            try cancellation?.throwIfCancelled()
            let url = try guardResolver.resolve(raw)
            try rejectWorkspaceRootMutation(url, operation: "delete")
            try rejectRecoveryStoreMutation(url)
            try assertNotFrozen(url)
            var isDirectory: ObjCBool = false
            guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                throw WorkspaceToolError.notFound(raw)
            }
            if isDirectory.boolValue && !recursive {
                let children = try fileManager.contentsOfDirectory(atPath: url.path)
                guard children.isEmpty else {
                    throw WorkspaceToolError.invalidArguments(
                        "directory is not empty; use recursive delete to remove it: \(raw)"
                    )
                }
            }
            if isDirectory.boolValue, recursive,
               let companion = try CADMachiningCompanion.existingCompanion(for: url, guard: guardResolver) {
                try assertNotFrozen(companion)
            }
            let expected = expectedMetadata?[raw] ?? expectedMetadata?[canonical]
            if let expected {
                let actual = try deletionMetadata(raw, cancellation: cancellation)
                guard actual == expected else {
                    throw WorkspaceToolError.conflict(expected: "selected file version", actual: "file changed")
                }
            }
            plans.append(PlannedDelete(raw: raw, canonical: canonical, url: url, isDirectory: isDirectory.boolValue, expected: expected))
        }

        // Phase 1b: capture every recovery point before removing any original.
        let batchContext = recovery ?? self.recoveryContext ?? WorkspaceRecoveryContext()
        let grouped = WorkspaceRecoveryContext(taskID: batchContext.taskID, runID: batchContext.runID, batchID: batchContext.batchID)
        var captured: [(PlannedDelete, WorkspaceRecoveryEntry)] = []
        captured.reserveCapacity(plans.count)
        var totalBytes: Int64 = 0
        do {
            for plan in plans {
                try cancellation?.throwIfCancelled()
                let entry = try captureDeletion(
                    at: plan.url, path: plan.canonical, isDirectory: plan.isDirectory,
                    expectedSHA256: plan.expected?.sha256, recovery: grouped,
                    sequence: nextSequence(), cancellation: cancellation
                )
                captured.append((plan, entry))
                totalBytes += entry.byteCount
                guard totalBytes <= recoveryPolicy.maxBatchBytes else {
                    throw WorkspaceRecoveryError.limitExceeded(limit: Int(recoveryPolicy.maxBatchBytes))
                }
            }
        } catch {
            for (_, entry) in captured { try? recoveryStore.discard(entry.id, batchID: entry.batchID) }
            throw error
        }

        // Phase 2: remove originals; completed items stay restorable as a batch.
        var completed: [WorkspaceRecoveryEntry] = []
        completed.reserveCapacity(captured.count)
        for (plan, entry) in captured {
            do {
                try cancellation?.throwIfCancelled()
                try assertNotFrozen(plan.url)
                if plan.isDirectory, recursive, try CADMachiningCompanion.deleteIfPresent(
                    source: plan.url, guard: guardResolver, mutationGuard: mutationGuard, cancellation: cancellation,
                    verifySelection: {
                        if let expected = plan.expected {
                            guard try deletionMetadata(plan.raw, cancellation: cancellation) == expected else {
                                throw WorkspaceToolError.conflict(expected: "selected file version", actual: "file changed")
                            }
                        }
                    }
                ) {
                    completed.append(entry)
                    continue
                }
                if let expected = plan.expected {
                    guard try deletionMetadata(plan.raw, cancellation: cancellation) == expected else {
                        throw WorkspaceToolError.conflict(expected: "selected file version", actual: "file changed")
                    }
                }
                try fileManager.removeItem(at: plan.url)
                completed.append(entry)
            } catch {
                if (try? liveItemDigest(at: plan.url, includeCompanion: entry.hasCompanion)) == entry.sha256 {
                    try? recoveryStore.discard(entry.id, batchID: entry.batchID)
                }
                for (_, pending) in captured.dropFirst(completed.count + 1) {
                    try? recoveryStore.discard(pending.id, batchID: pending.batchID)
                }
                throw error
            }
        }
        return completed
    }

    func rejectWorkspaceRootMutation(_ url: URL, operation: String) throws {
        guard url.standardizedFileURL != guardResolver.rootURL.standardizedFileURL else {
            throw WorkspaceToolError.invalidArguments(
                "The workspace root cannot be the target of \(operation)"
            )
        }
    }

    private func rejectDescendantDestination(
        source: URL,
        destination: URL,
        operation: String
    ) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory),
              isDirectory.boolValue else { return }
        let sourcePath = source.standardizedFileURL.path
        let destinationPath = destination.standardizedFileURL.path
        guard !destinationPath.hasPrefix(sourcePath + "/") else {
            throw WorkspaceToolError.invalidArguments(
                "A directory cannot be the destination of its own \(operation)"
            )
        }
    }

    /// UI deletion CAS returns no file bytes and hashes with bounded memory.
    /// It does not relax the ordinary metadata/read tool's read budget.
    public func deletionMetadata(_ path: String, cancellation: CancellationToken? = nil) throws -> WorkspaceFileMetadata {
        // This is the same recursive mutation lock used by delete(). No lock
        // crosses await, and commit's verification stays inside its transaction.
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }
        try Task.checkCancellation()
        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        let before = try fileManager.attributesOfItem(atPath: url.path)
        let directory = before[.type] as? FileAttributeType == .typeDirectory
        let digest: String
        if directory {
            #if canImport(Darwin) || canImport(Glibc)
            let companion = try CADMachiningCompanion.existingCompanion(for: url, guard: guardResolver)
            digest = try WorkspaceDirectoryDeletionFingerprint.capture(url, companion: companion, cancellation: cancellation)
            #else
            throw WorkspaceDeletionScanError.unsupported
            #endif
        } else {
            digest = try FloeDigest.sha256Hex(ofFileAt: url, isCancelled: { cancellation?.isCancelled == true || Task.isCancelled })
        }
        let after = try fileManager.attributesOfItem(atPath: url.path)
        guard (before[.modificationDate] as? Date) == (after[.modificationDate] as? Date),
              (before[.size] as? NSNumber) == (after[.size] as? NSNumber),
              (before[.systemFileNumber] as? NSNumber) == (after[.systemFileNumber] as? NSNumber) else {
            throw WorkspaceToolError.conflict(expected: "stable selected file", actual: "file changed")
        }
        return WorkspaceFileMetadata(relativePath: Self.normalizedRelativePath(path),
            size: (after[.size] as? NSNumber)?.int64Value ?? 0,
            mtime: (after[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0,
            uti: (try? url.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier) ?? Self.fallbackUTI(for: url),
            sha256: digest, isSymlink: after[.type] as? FileAttributeType == .typeSymbolicLink, isDirectory: directory)
    }

    // MARK: - Metadata

    /// Returns size/mtime/UTI/sha256/symlink metadata for a path.
    public func metadata(_ path: String) throws -> WorkspaceFileMetadata {
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        try guardResolver.assertReadableSize(url)
        let attributes = try fileManager.attributesOfItem(atPath: url.path)
        let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let isSymlink = (attributes[.type] as? FileAttributeType) == .typeSymbolicLink
        let uti = (try? url.resourceValues(forKeys: [.typeIdentifierKey]).typeIdentifier)
            ?? Self.fallbackUTI(for: url)
        let sha: String
        if isDirectory.boolValue {
            sha = ""
        } else {
            sha = Self.sha256Hex(of: try Data(contentsOf: url))
        }
        return WorkspaceFileMetadata(
            relativePath: Self.normalizedRelativePath(path),
            size: size,
            mtime: mtime,
            uti: uti,
            sha256: sha,
            isSymlink: isSymlink,
            isDirectory: isDirectory.boolValue
        )
    }

    // MARK: - Diff

    /// Generates a standard unified diff between two texts (context 3).
    /// Pure function; no file access.
    public func diff(original: String, modified: String, label: String = "file") -> String {
        WorkspaceFileChangeEvidence.diff(original: original, modified: modified, label: label) ?? ""
    }

    // MARK: - Private helpers

    private func performWrite(
        _ url: URL,
        path: String,
        content: String,
        recoveryKind: WorkspaceRecoveryKind = .overwritten,
        operation: String = "writeFile",
        cancellation: CancellationToken? = nil
    ) throws -> WriteOutcome {
        let data = Data(content.utf8)
        // Text tools only write plain text. A NUL byte makes the result binary
        // and unreadable by the same tools, so refuse it before the atomic
        // commit; binary producers use createBinaryFile/import paths instead.
        guard !data.contains(0) else {
            throw WorkspaceToolError.invalidArguments(
                "Text writes cannot contain NUL bytes; use a binary/document tool for binary data: \(path)")
        }
        try guardResolver.assertWritableSize(bytes: data.count)
        try guardResolver.assertWritable(url)
        try rejectRecoveryStoreMutation(url)
        let parent = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        // Persist a verified recovery point BEFORE overwriting an existing
        // regular file. Store failure aborts the write with the original intact.
        let captured = try captureOverwriteIfNeeded(
            at: url, path: Self.normalizedRelativePath(path), kind: recoveryKind,
            operation: operation, expectedNewSHA256: Self.sha256Hex(of: data),
            recovery: nil, cancellation: cancellation
        )
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            if let captured { try? recoveryStore.discard(captured.id, batchID: captured.batchID) }
            throw error
        }
        // Wake observers after the commit without exposing paths or text.
        if ["md", "txt"].contains(url.pathExtension.lowercased()) {
            NotificationCenter.default.post(name: Notification.Name("FloeAssistantSourceDidCommit"), object: nil)
        }
        let mtime = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? Date().timeIntervalSince1970
        return WriteOutcome(bytesWritten: data.count, sha256: Self.sha256Hex(of: data), mtime: mtime)
    }

    private func enumerateTextFiles(under root: URL, cancellation: CancellationToken?) throws -> [URL] {
        guard let enumerator = fileManager.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }
        var files: [URL] = []
        for case let url as URL in enumerator {
            try cancellation?.throwIfCancelled()
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true {
                if Self.searchSkipDirectories.contains(url.lastPathComponent) {
                    enumerator.skipDescendants()
                }
                continue
            }
            guard values.isRegularFile == true else { continue }
            guard !guardResolver.isSecretPath(url) else { continue }
            guard files.count < Self.maxSearchFiles else {
                throw WorkspaceToolError.tooLarge(limit: Self.maxSearchFiles)
            }
            files.append(url)
        }
        return files
    }

    static func lineCount(of text: String) -> Int {
        if text.isEmpty { return 0 }
        var count = 1
        for character in text where character == "\n" { count += 1 }
        if text.hasSuffix("\n") { count -= 1 }
        return count
    }

    static func looksLikeText(_ data: Data) -> Bool {
        let sample = data.prefix(1024)
        return !sample.contains(0)
    }

    static func sha256Hex(of data: Data) -> String {
        FloeDigest.sha256Hex(data)
    }

    public static func normalizedRelativePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "." else { return "" }
        return (trimmed as NSString).standardizingPath
    }

    static func relativePath(of path: String, under base: String) -> String {
        guard path.hasPrefix(base + "/") else { return path }
        return String(path.dropFirst(base.count + 1))
    }

    static func decodePageToken(_ token: String?, count: Int) -> Int {
        guard let token, let index = Int(token) else { return 0 }
        return max(0, min(index, count))
    }

    private static func fallbackUTI(for url: URL) -> String {
        let ext = url.pathExtension.lowercased()
        switch ext {
        case "txt", "md", "markdown": return "public.plain-text"
        case "json": return "public.json"
        case "swift", "py", "js", "ts", "c", "h", "cpp": return "public.source-code"
        case "html", "htm": return "public.html"
        case "png": return "public.png"
        case "jpg", "jpeg": return "public.jpeg"
        case "pdf": return "com.adobe.pdf"
        default: return "public.data"
        }
    }

    // MARK: - Unified diff parsing / generation

    // The parsed-hunk shape and the single-file unified-diff parser live in
    // the shared `WorkspaceTextMutationContract` so the Mac pinned-descriptor
    // tool lane applies patches with byte-identical semantics; the historical
    // nested name is kept so diff generation and existing tests stay stable.
    typealias DiffHunk = WorkspaceTextMutationContract.Hunk

    /// Accept standard diff -u and one complete git diff. Paths inside the
    /// envelope are display metadata. The separately authorized path is the
    /// sole destination, and file additions, deletions and renames are excluded.
    static func parseUnifiedDiff(_ patch: String) throws -> [DiffHunk] {
        do {
            return try WorkspaceTextMutationContract.parseUnifiedDiff(patch)
        } catch let error as WorkspaceTextMutationContract.ContractError {
            throw WorkspaceToolError.invalidPatch(error.reason)
        }
    }

    /// Myers-free diff: computes hunks by longest-common-subsequence over
    /// lines. Workspace files are bounded by the guard's size caps, so an
    /// O(n·m) LCS is acceptable and far simpler than Myers.
    static func diffHunks(old: [String], new: [String], context: Int) -> [DiffHunk] {
        let edits = lcsEdits(old: old, new: new)
        guard !edits.isEmpty else { return [] }
        return groupEdits(edits, old: old, new: new, context: context)
    }

    /// One atomic edit step from the LCS backtrace.
    private enum Edit: Equatable {
        case keep(Int)   // index into old
        case remove(Int) // index into old
        case add(Int)    // index into new
    }

    private static func lcsEdits(old: [String], new: [String]) -> [Edit] {
        let n = old.count
        let m = new.count
        guard n > 0, m > 0 else {
            var edits: [Edit] = old.indices.map { .remove($0) }
            edits.append(contentsOf: new.indices.map { .add($0) })
            return edits
        }
        var table = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                if old[i].utf8.elementsEqual(new[j].utf8) {
                    table[i][j] = table[i + 1][j + 1] + 1
                } else {
                    table[i][j] = max(table[i + 1][j], table[i][j + 1])
                }
            }
        }
        var edits: [Edit] = []
        var i = 0
        var j = 0
        while i < n, j < m {
            if old[i].utf8.elementsEqual(new[j].utf8) {
                edits.append(.keep(i))
                i += 1
                j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                edits.append(.remove(i))
                i += 1
            } else {
                edits.append(.add(j))
                j += 1
            }
        }
        while i < n { edits.append(.remove(i)); i += 1 }
        while j < m { edits.append(.add(j)); j += 1 }
        return edits
    }

    private static func groupEdits(
        _ edits: [Edit], old: [String], new: [String], context: Int
    ) -> [DiffHunk] {
        // Find change regions, then expand by context and merge overlaps.
        var regions: [(start: Int, end: Int)] = [] // edit indices [start, end)
        var cursor = 0
        while cursor < edits.count {
            switch edits[cursor] {
            case .keep:
                cursor += 1
            case .remove, .add:
                let start = cursor
                while cursor < edits.count {
                    if case .keep = edits[cursor] { break }
                    cursor += 1
                }
                regions.append((start, cursor))
            }
        }
        guard !regions.isEmpty else { return [] }

        let expanded: [(start: Int, end: Int)] = regions.map {
            (max(0, $0.start - context), min(edits.count, $0.end + context))
        }
        var merged: [(start: Int, end: Int)] = []
        for region in expanded {
            if let last = merged.last, region.start <= last.end {
                merged[merged.count - 1].end = max(last.end, region.end)
            } else {
                merged.append(region)
            }
        }

        return merged.map { region in
            var body: [String] = []
            var oldStart = 0
            var newStart = 0
            var oldCount = 0
            var newCount = 0
            var oldCursor = 0
            var newCursor = 0
            for (index, edit) in edits.enumerated() {
                if index < region.start {
                    switch edit {
                    case .keep: oldCursor += 1; newCursor += 1
                    case .remove: oldCursor += 1
                    case .add: newCursor += 1
                    }
                    continue
                }
                if index >= region.end { break }
                if index == region.start {
                    oldStart = oldCursor + 1
                    newStart = newCursor + 1
                }
                switch edit {
                case .keep(let oldIndex):
                    body.append(" " + old[oldIndex])
                    oldCursor += 1; newCursor += 1
                    oldCount += 1; newCount += 1
                case .remove(let oldIndex):
                    body.append("-" + old[oldIndex])
                    oldCursor += 1
                    oldCount += 1
                case .add(let newIndex):
                    body.append("+" + new[newIndex])
                    newCursor += 1
                    newCount += 1
                }
            }
            // oldCount/newCount of zero means "insertion/deletion at start";
            // unified diff then counts position from 0.
            if oldCount == 0 { oldStart = max(0, oldStart - 1) }
            if newCount == 0 { newStart = max(0, newStart - 1) }
            return DiffHunk(
                oldStart: oldStart,
                oldCount: oldCount,
                newStart: newStart,
                newCount: newCount,
                oldLines: [],
                newLines: [],
                addedCount: 0,
                removedCount: 0,
                body: body
            )
        }
    }
}


/// Only deletion preparation uses these bounds; ordinary reads keep their own
/// budgets. The UI displays an actionable reason before it offers confirmation.
enum WorkspaceDeletionScanError: Error, LocalizedError {
    case limit, symbolicLink, unsupported
    var errorDescription: String? {
        let chinese = (Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first ?? "en").hasPrefix("zh")
        switch self {
        case .limit:
            return chinese
                ? "文件夹太大或层级太深，暂时无法安全删除。请分批删除较小的子文件夹或单个文件。"
                : "This folder is too large or too deeply nested to delete safely. Delete smaller subfolders or individual files."
        case .symbolicLink:
            return chinese
                ? "文件夹包含链接。请先在系统“文件”中单独管理链接，再删除文件夹。"
                : "This folder contains links. Manage those links individually in Files before deleting the folder."
        case .unsupported:
            return chinese
                ? "文件夹包含暂不支持的项目。请先单独处理这些项目，再删除文件夹。"
                : "This folder contains unsupported items. Manage those items individually before deleting the folder."
        }
    }
}

#if canImport(Darwin) || canImport(Glibc)
/// Descriptor-relative traversal never follows a child link. Both complete
/// passes share ONE deadline; delete() invokes this under its existing lock.
enum WorkspaceDirectoryDeletionFingerprint {
    static let maximumItems = 10_000
    static let maximumDepth = 64
    static let maximumBytes: Int64 = 256 * 1_024 * 1_024
    static let maximumPathBytes = 4 * 1_024 * 1_024
    static let maximumSeconds = 15.0

    struct Pass {
        var hash = SHA256()
        var items = 0
        var contentBytes: Int64 = 0
        var pathBytes = 0
        var discoveredItems = 1
        var discoveredNameBytes = 0
        let deadline: TimeInterval
        let cancellation: CancellationToken?
        func check() throws {
            if cancellation?.isCancelled == true || Task.isCancelled { throw CancellationError() }
            guard ProcessInfo.processInfo.systemUptime <= deadline else { throw WorkspaceDeletionScanError.limit }
        }
        mutating func record(_ text: String) {
            let bytes = Data(text.utf8)
            var length = UInt64(bytes.count).bigEndian
            withUnsafeBytes(of: &length) { hash.update(bufferPointer: $0) }
            hash.update(data: bytes)
        }
        mutating func begin(path: String, info: stat, depth: Int) throws {
            try check(); items += 1; pathBytes += path.utf8.count
            guard items <= WorkspaceDirectoryDeletionFingerprint.maximumItems,
                  depth <= WorkspaceDirectoryDeletionFingerprint.maximumDepth,
                  pathBytes <= WorkspaceDirectoryDeletionFingerprint.maximumPathBytes else { throw WorkspaceDeletionScanError.limit }
            record(path); record(WorkspaceDirectoryDeletionFingerprint.signature(info))
        }
    }

    static func capture(_ url: URL, companion: URL?, cancellation: CancellationToken?) throws -> String {
        let deadline = ProcessInfo.processInfo.systemUptime + maximumSeconds
        let descriptor = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw WorkspaceDeletionScanError.unsupported }
        defer { _ = close(descriptor) }
        var initial = stat()
        guard fstat(descriptor, &initial) == 0 else { throw WorkspaceDeletionScanError.unsupported }
        func scan() throws -> String {
            var pass = Pass(deadline: deadline, cancellation: cancellation)
            pass.record("floe.directory-delete.v1")
            try walk(descriptor, relativePath: "", depth: 0, pass: &pass)
            if let companion {
                let sidecar = open(companion.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard sidecar >= 0 else { throw changed() }
                defer { _ = close(sidecar) }
                pass.record("floe.cad-companion.v1")
                try walk(sidecar, relativePath: companion.lastPathComponent, depth: 0, pass: &pass)
            }
            try pass.check()
            return pass.hash.finalize().map { String(format: "%02x", $0) }.joined()
        }
        let first = try scan(), second = try scan()
        var final = stat()
        guard fstat(descriptor, &final) == 0, signature(initial) == signature(final), first == second else { throw changed() }
        return first
    }

    static func walk(_ descriptor: Int32, relativePath: String, depth: Int, pass: inout Pass) throws {
        var before = stat()
        guard fstat(descriptor, &before) == 0 else { throw changed() }
        try pass.begin(path: relativePath, info: before, depth: depth)
        let kind = before.st_mode & mode_t(S_IFMT)
        if kind == mode_t(S_IFREG) {
            guard before.st_size >= 0, Int64(before.st_size) <= maximumBytes - pass.contentBytes else { throw WorkspaceDeletionScanError.limit }
            pass.contentBytes += Int64(before.st_size)
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
            var digest = SHA256(), readBytes: Int64 = 0
            while true {
                try pass.check()
                let bytes = try handle.read(upToCount: 1 << 20) ?? Data()
                if bytes.isEmpty { break }
                readBytes += Int64(bytes.count)
                guard readBytes <= Int64(before.st_size) else { throw changed() }
                digest.update(data: bytes)
            }
            guard readBytes == Int64(before.st_size) else { throw changed() }
            pass.record("file"); pass.record(digest.finalize().map { String(format: "%02x", $0) }.joined())
        } else if kind == mode_t(S_IFDIR) {
            pass.record("directory")
            let names = try children(descriptor, pass: &pass)
            pass.record(String(names.count))
            for name in names {
                try pass.check()
                var selected = stat()
                guard fstatat(descriptor, name, &selected, AT_SYMLINK_NOFOLLOW) == 0 else { throw changed() }
                let selectedKind = selected.st_mode & mode_t(S_IFMT)
                if selectedKind == mode_t(S_IFLNK) { throw WorkspaceDeletionScanError.symbolicLink }
                guard selectedKind == mode_t(S_IFREG) || selectedKind == mode_t(S_IFDIR) else { throw WorkspaceDeletionScanError.unsupported }
                let flags = O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | (selectedKind == mode_t(S_IFDIR) ? O_DIRECTORY : 0)
                let child = openat(descriptor, name, flags)
                guard child >= 0 else { throw changed() }
                defer { _ = close(child) }
                var opened = stat()
                guard fstat(child, &opened) == 0, signature(selected) == signature(opened) else { throw changed() }
                try walk(child, relativePath: relativePath.isEmpty ? name : relativePath + "/" + name, depth: depth + 1, pass: &pass)
                var bound = stat()
                guard fstatat(descriptor, name, &bound, AT_SYMLINK_NOFOLLOW) == 0, signature(selected) == signature(bound) else { throw changed() }
            }
        } else if kind == mode_t(S_IFLNK) {
            throw WorkspaceDeletionScanError.symbolicLink
        } else { throw WorkspaceDeletionScanError.unsupported }
        var after = stat()
        guard fstat(descriptor, &after) == 0, signature(before) == signature(after) else { throw changed() }
    }

    static func children(_ descriptor: Int32, pass: inout Pass) throws -> [String] {
        // A fresh open description avoids inheriting a consumed directory
        // offset when the second pass visits the same descriptor.
        let listing = openat(descriptor, ".", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard listing >= 0 else { throw changed() }
        guard let directory = fdopendir(listing) else { _ = close(listing); throw changed() }
        defer { _ = closedir(directory) }
        var names: [String] = [], nameBytes = 0
        while true {
            try pass.check(); errno = 0
            guard let entry = readdir(directory) else {
                guard errno == 0 else { throw changed() }; break
            }
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(validatingCString: $0) }
            }
            guard let name else { throw WorkspaceDeletionScanError.unsupported }
            if name == "." || name == ".." { continue }
            names.append(name); nameBytes += name.utf8.count
            pass.discoveredItems += 1; pass.discoveredNameBytes += name.utf8.count
            guard pass.discoveredItems <= maximumItems, pass.discoveredNameBytes <= maximumPathBytes,
                  names.count <= maximumItems - pass.items, nameBytes <= maximumPathBytes else { throw WorkspaceDeletionScanError.limit }
        }
        return names.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    static func signature(_ info: stat) -> String {
        #if canImport(Darwin)
        let time = "\(info.st_mtimespec.tv_sec):\(info.st_mtimespec.tv_nsec):\(info.st_ctimespec.tv_sec):\(info.st_ctimespec.tv_nsec):\(info.st_birthtimespec.tv_sec):\(info.st_birthtimespec.tv_nsec)"
        #else
        let time = "\(info.st_mtim.tv_sec):\(info.st_mtim.tv_nsec):\(info.st_ctim.tv_sec):\(info.st_ctim.tv_nsec)"
        #endif
        return "\(info.st_dev):\(info.st_ino):\(info.st_mode):\(info.st_nlink):\(info.st_uid):\(info.st_gid):\(info.st_size):" + time
    }
    static func changed() -> WorkspaceToolError { .conflict(expected: "stable selected folder", actual: "folder changed") }
}
#endif
