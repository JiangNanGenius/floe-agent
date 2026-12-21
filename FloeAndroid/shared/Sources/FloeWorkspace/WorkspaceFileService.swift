// FloeWorkspace — File service shared by agent tools and the inspector.
// See docs/ARCHITECTURE_AGENT_WORKSPACE.md §3/§6: every operation resolves
// through `WorkspacePathGuard`, honors cooperative cancellation, and enforces
// the output limits in the §6 tool table (≤200 entries/page, ≤64 KiB reads,
// ≤100 search hits with ≤200-character context, mtime+sha256 write-conflict
// detection, unified-diff subset for patches).

import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Android)
import Android
#endif
import Crypto
import FloeCore
import FloeTools

/// One committed filesystem mutation emitted synchronously while the
/// workspace mutation lock is still held. Observers (such as the project
/// output import journal) keep file-identity lineage aligned with explicit
/// workspace edits, moves and deletes. Observing grants no file authority.
public enum WorkspaceFileMutation: Sendable, Equatable {
    /// `continuesExistingFile` is true when an existing file was edited or
    /// atomically saved in place, and false when a brand-new directory entry
    /// was created at a previously vacant path.
    case wrote(path: String, identity: String?, sha256: String, continuesExistingFile: Bool)
    case moved(from: String, to: String)
    case deleted(path: String)
    /// A copy or fresh create landed at a path; any stale binding there is
    /// displaced rather than inherited by the new bytes.
    case displaced(path: String)
}

public protocol WorkspaceFileMutationObserver: Sendable {
    func workspaceFileService(rootURL: URL, didPerform mutation: WorkspaceFileMutation)
}

/// Process-wide mutation fan-out. Every `WorkspaceFileService` write path
/// already serializes on `ManagedFileMutationLock.shared`, so notifications
/// reach observers in the exact order the filesystem commits occurred.
public final class WorkspaceFileMutationHub: @unchecked Sendable {
    public static let shared = WorkspaceFileMutationHub()
    private let lock = NSLock()
    private var observers: [UUID: any WorkspaceFileMutationObserver] = [:]

    private init() {}

    @discardableResult
    public func register(_ observer: any WorkspaceFileMutationObserver) -> UUID {
        let id = UUID()
        lock.lock(); observers[id] = observer; lock.unlock()
        return id
    }

    public func unregister(_ id: UUID) {
        lock.lock(); observers.removeValue(forKey: id); lock.unlock()
    }

    func notify(rootURL: URL, mutation: WorkspaceFileMutation) {
        lock.lock()
        let current = Array(observers.values)
        lock.unlock()
        for observer in current {
            observer.workspaceFileService(rootURL: rootURL, didPerform: mutation)
        }
    }
}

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
    /// A 64 KiB window is a page bound, never a whole-file truncation.
    public var totalBytes: Int
    /// Decoded bytes of this page (a leading BOM counts as its real bytes).
    public var bytesReturned: Int { text.utf8.count }
    /// Exact UTF-8 byte boundary for the next page, nil at EOF.
    public var nextOffset: Int? { truncated ? byteOffset + bytesReturned : nil }

    public init(text: String, truncated: Bool, totalLines: Int, byteOffset: Int,
                totalBytes: Int? = nil) {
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
    /// Upper bound for the bytes `replaceBinaryFile` accepts as a source
    /// snapshot: the native Office AI "save the original" bridge streams
    /// snapshots up to this size with bounded buffers and never holds the
    /// whole document in memory. This is that API's own input budget; it
    /// does not relax the guard's model-text write caps for ordinary tool
    /// writes, and it fails closed above the bound.
    public static let officeBinaryReplacementBudget = 256 * 1024 * 1024
    /// Directories pruned during search (VCS internals, build products).
    private static let searchSkipDirectories: Set<String> = [
        ".git", ".svn", ".hg", "node_modules", ".build", "DerivedData", ".swiftpm"
    ]

    public let guardResolver: WorkspacePathGuard

    /// Optional gate invoked with the RESOLVED target URL before any mutation
    /// (create-overwrite, write, patch, binary write, binary replacement —
    /// once before streaming the replacement and again immediately before the
    /// final atomic commit — move source/destination, copy destination,
    /// delete). Reads never invoke it. The design freeze
    /// registry wires this to block ordinary writes to a frozen design
    /// original; the trusted design commit port constructs its service
    /// WITHOUT a gate (it is the verified adoption path).
    public let mutationGuard: (@Sendable (URL) throws -> Void)?

    /// `FileManager` is not Sendable; the shared instance is documented as
    /// safe to call from any thread (we never set a delegate), so we access
    /// it through this computed property instead of a stored one.
    private var fileManager: FileManager { FileManager.default }

    public init(
        guard guardResolver: WorkspacePathGuard,
        mutationGuard: (@Sendable (URL) throws -> Void)? = nil
    ) {
        self.guardResolver = guardResolver
        self.mutationGuard = mutationGuard
    }

    private func assertNotFrozen(_ url: URL) throws {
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
        // The workspace root is represented by an empty relative path in the file browser.
        let url = try guardResolver.resolve(path.isEmpty ? "." : path)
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
        for case let child as URL in enumerator {
            try cancellation?.throwIfCancelled()
            guard names.count < Self.maxDirectoryEntries else {
                throw WorkspaceToolError.tooLarge(limit: Self.maxDirectoryEntries)
            }
            names.append(child.lastPathComponent)
        }
        names.sort { $0.localizedStandardCompare($1) == .orderedAscending }

        if let nameContains {
            let needle = nameContains.trimmingCharacters(in: .whitespacesAndNewlines)
            if !needle.isEmpty {
                names = names.filter { $0.range(of: needle, options: .caseInsensitive) != nil }
            }
        }
        if !includeDirectories || !includeFiles {
            names = names.filter { name in
                let child = url.appendingPathComponent(name)
                let isDirectory = (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
                return isDirectory ? includeDirectories : includeFiles
            }
        }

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
    /// (0-based, clamped to the file size). Returns a truncation flag, the
    /// whole-file byte count and the file's total line count. The page is
    /// decoded on a real UTF-8 boundary; at most three incomplete suffix
    /// bytes stay for the next page and no replacement characters are ever
    /// produced.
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
        guard data.count <= guardResolver.maxReadBytes else {
            throw WorkspaceToolError.tooLarge(limit: guardResolver.maxReadBytes)
        }
        // ANDROID C08 delta: an agent text read must never present invented
        // text for binary bytes. The complete file is classified with the
        // shared UTF-8 policy (path extension alone never decides) so a
        // NUL-bearing or invalid file is a typed refusal; document/media/
        // archive tools remain the supported surfaces for those bytes. The
        // 64 KiB window, truncation, totalBytes and nextOffset reporting are
        // unchanged for real text.
        guard let whole = WorkspaceTextPolicy.decodeUTF8(data) else {
            throw WorkspaceToolError.unsupportedContent(
                "binary file is not readable as text; use a document, media or archive tool")
        }
        let clampedOffset = max(0, min(byteOffset, data.count))
        let page = try WorkspaceTextPage.decode(
            data: Data(data.dropFirst(clampedOffset).prefix(Self.readChunkBytes)),
            offset: clampedOffset, totalBytes: data.count, limit: limit)
        return FileContent(text: page.text, truncated: page.truncated,
                           totalLines: Self.lineCount(of: whole),
                           byteOffset: clampedOffset, totalBytes: data.count)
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
            byteOffset: 0,
            totalBytes: data.count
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
            // Same UTF-8 policy as reads/saves: NUL bytes and invalid UTF-8
            // are never coerced into a searchable document.
            guard let text = WorkspaceTextPolicy.decodeUTF8(data) else { continue }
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
        let existed = fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if existed {
            guard overwrite, !isDirectory.boolValue else {
                throw isDirectory.boolValue
                    ? WorkspaceToolError.alreadyExists(path)
                    : WorkspaceToolError.alreadyExistsOverwritable(path)
            }
        }
        try assertNotFrozen(url)
        return try performWrite(url, path: path, content: content, continuesExistingFile: existed)
    }

    /// Creates a new binary file (e.g. a verified DWG export), failing when the
    /// target already exists unless `overwrite` is true. Bytes are written
    /// atomically and the resulting SHA-256 is returned.
    @discardableResult
    public func createBinaryFile(
        _ path: String,
        data: Data,
        overwrite: Bool = false,
        cancellation: CancellationToken? = nil
    ) throws -> WriteOutcome {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        var isDirectory: ObjCBool = false
        let existed = fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory)
        if existed {
            guard overwrite, !isDirectory.boolValue else {
                throw isDirectory.boolValue
                    ? WorkspaceToolError.alreadyExists(path)
                    : WorkspaceToolError.alreadyExistsOverwritable(path)
            }
        }
        try assertNotFrozen(url)
        try guardResolver.assertWritableSize(bytes: data.count)
        try guardResolver.assertWritable(url)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        let mtime = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? Date().timeIntervalSince1970
        let digest = Self.sha256Hex(of: data)
        notifyMutation(.wrote(path: Self.normalizedRelativePath(path), identity: Self.fileIdentity(url),
                              sha256: digest, continuesExistingFile: existed))
        return WriteOutcome(bytesWritten: data.count, sha256: digest, mtime: mtime)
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
        return try performWrite(url, path: path, content: content, continuesExistingFile: exists)
    }

    /// Verify a real local/mounted draft before source finalization: the
    /// complete decoded text must round-trip to the exact on-disk bytes and
    /// the caller's observed digest must still match. A changed source, a
    /// non-UTF-8 draft or an encoding that would recode bytes is refused
    /// instead of writing a silently different document.
    public func verifiedSourceText(
        _ path: String,
        expectedSHA256: String,
        cancellation: CancellationToken? = nil
    ) throws -> String {
        try cancellation?.throwIfCancelled()
        let content = try readFileForEditing(path, cancellation: cancellation)
        let current = try metadata(path)
        let digest = Self.sha256Hex(of: Data(content.text.utf8))
        guard current.size == Int64(content.text.utf8.count), current.sha256 == digest else {
            throw WorkspaceToolError.conflict(
                expected: "stable byte-exact UTF-8 source",
                actual: "source changed or encoding does not round-trip")
        }
        guard expectedSHA256.lowercased() == current.sha256 else {
            throw WorkspaceToolError.conflict(expected: expectedSHA256, actual: current.sha256)
        }
        try cancellation?.throwIfCancelled()
        return content.text
    }

    /// Finalize a verified local/mounted UTF-8 draft without a second
    /// model-sized JSON body. The draft remains intact. Existing CAS,
    /// freeze, path and size checks in `createFile`/`writeFile` stay the
    /// only write authority: no target precondition means create-only (a
    /// retry cannot replace a target whose version was never observed),
    /// while observed target preconditions keep their conflict behavior and
    /// leave failed/conflicted originals untouched.
    @discardableResult
    public func writeFileFromSource(
        _ path: String,
        sourcePath: String,
        expectedSourceSHA256: String,
        expectedMtime: Double? = nil,
        expectedSHA256: String? = nil,
        cancellation: CancellationToken? = nil
    ) throws -> (outcome: WriteOutcome, content: String) {
        let lock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        lock.lock(); defer { lock.unlock() }
        try cancellation?.throwIfCancelled()
        guard try guardResolver.resolve(path) != guardResolver.resolve(sourcePath) else {
            throw WorkspaceToolError.invalidArguments("sourcePath and path must identify different files")
        }
        let content = try verifiedSourceText(
            sourcePath, expectedSHA256: expectedSourceSHA256, cancellation: cancellation)
        // Revalidate after the optional target baseline work and immediately
        // before the target writer.
        _ = try verifiedSourceText(
            sourcePath, expectedSHA256: expectedSourceSHA256, cancellation: cancellation)
        try cancellation?.throwIfCancelled()
        let outcome: WriteOutcome
        if expectedMtime != nil || expectedSHA256 != nil {
            outcome = try writeFile(path, content: content, expectedMtime: expectedMtime,
                                    expectedSHA256: expectedSHA256, cancellation: cancellation)
        } else {
            outcome = try createFile(path, content: content, overwrite: false,
                                     cancellation: cancellation)
        }
        return (outcome, content)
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
        let original = try WorkspaceTextEdit.decode(originalData)
        var lines = original.components(separatedBy: "\n")

        var applied = 0
        var added = 0
        var removed = 0
        // Adjust subsequent hunk positions by the net growth of earlier ones.
        var lineDelta = 0
        for hunk in hunks {
            try cancellation?.throwIfCancelled()
            let (zeroBased, startUnderflow) = hunk.oldStart.subtractingReportingOverflow(1)
            let (startIndex, startOverflow) = zeroBased.addingReportingOverflow(lineDelta)
            let (endIndex, endOverflow) = startIndex.addingReportingOverflow(hunk.oldLines.count)
            guard !startUnderflow, !startOverflow, !endOverflow,
                  startIndex >= 0, endIndex <= lines.count else {
                throw WorkspaceToolError.invalidPatch(
                    "hunk @@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@ is out of range"
                )
            }
            let window = Array(lines[startIndex..<endIndex])
            guard window == hunk.oldLines else {
                throw WorkspaceToolError.invalidPatch(
                    "context mismatch near line \(hunk.oldStart); file contents do not match the patch"
                )
            }
            lines.replaceSubrange(startIndex..<endIndex, with: hunk.newLines)
            let delta = hunk.newLines.count - hunk.oldLines.count
            let (nextDelta, deltaOverflow) = lineDelta.addingReportingOverflow(delta)
            guard !deltaOverflow else {
                throw WorkspaceToolError.invalidPatch("hunk line delta overflow")
            }
            lineDelta = nextDelta
            applied += 1
            added += hunk.addedCount
            removed += hunk.removedCount
        }

        let patched = lines.joined(separator: "\n")
        let outcome = try performWrite(url, path: path, content: patched, continuesExistingFile: true)
        return PatchOutcome(
            hunksApplied: applied,
            linesAdded: added,
            linesRemoved: removed,
            sha256: outcome.sha256
        )
    }

    // MARK: - Move / Delete

    /// Moves a file or directory. Both paths are resolved through the guard.
    public func move(
        _ from: String,
        to: String,
        cancellation: CancellationToken? = nil
    ) throws {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let source = try guardResolver.resolve(from)
        try rejectWorkspaceRootMutation(source, operation: "move")
        try assertNotFrozen(source)
        guard fileManager.fileExists(atPath: source.path) else {
            throw WorkspaceToolError.notFound(from)
        }
        let destination = try guardResolver.resolve(to)
        try rejectDescendantDestination(source: source, destination: destination, operation: "move")
        guard !fileManager.fileExists(atPath: destination.path) else {
            throw WorkspaceToolError.alreadyExists(to)
        }
        try assertNotFrozen(destination)
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        try fileManager.moveItem(at: source, to: destination)
        notifyMutation(.moved(from: Self.normalizedRelativePath(from), to: Self.normalizedRelativePath(to)))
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
        let parent = destination.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        try fileManager.copyItem(at: source, to: destination)
        notifyMutation(.displaced(path: Self.normalizedRelativePath(to)))
    }

    /// Imports an already user-selected file without applying the model payload
    /// limit. This is a trusted UI boundary, not a tool: callers must verify
    /// attachment/task ownership and hold any security-scoped source access.
    /// Streams into a same-directory temporary file, validates before a
    /// no-overwrite move, and preserves both the source and existing edits.
    /// `recordStagedFile` runs under the mutation lock after the staged bytes
    /// are verified and immediately before the no-overwrite commit, so a
    /// durable journal can bind the exact staged inode before it lands.
    @discardableResult
    public func importUserFile(
        from source: URL, to path: String, expectedSHA256: String?,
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
        // Use the guard's own canonical components on both sides. Foundation
        // may otherwise rewrite only the existing half of a /private/var path.
        let root = guardResolver.rootURL
        guard destination.path.hasPrefix(root.path + "/") else { throw WorkspaceToolError.escapesRoot(path) }
        // Reject symlink components even if their resolved target stays inside
        // the workspace; importing must not silently select another document.
        let lexical = root.appendingPathComponent(path)
        guard lexical.path == destination.path else { throw WorkspaceToolError.escapesRoot(path) }
        var cursor = lexical
        while cursor.path != root.path && cursor.path.hasPrefix(root.path + "/") {
            if (try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw WorkspaceToolError.escapesRoot(path)
            }
            cursor.deleteLastPathComponent()
        }
        guard !fileManager.fileExists(atPath: destination.path) else { throw WorkspaceToolError.alreadyExists(path) }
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
        try validateBeforeCommit?()
        try cancellation?.throwIfCancelled()
        // FileManager.moveItem never overwrites a destination appearing late.
        try fileManager.moveItem(at: staging, to: destination)
        let modified = try destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        return WriteOutcome(bytesWritten: count, sha256: digest, mtime: modified?.timeIntervalSince1970 ?? 0)
    }

    /// Atomically replaces an EXISTING workspace file with the bytes of an
    /// external source snapshot. This is the native Office AI "save the
    /// original" bridge: the AI-produced document is exported to a recoverable
    /// snapshot outside the workspace first, and this call commits those exact
    /// bytes over the original the user opened, under the same service policy
    /// every other write uses.
    ///
    /// Contract (service policy only — no new storage, permission or approval
    /// system):
    /// - The workspace mutation lock is held for the whole transaction, the
    ///   same `WorkspaceMutationLocks`/`ManagedFileMutationLock.shared`
    ///   serialization every other `WorkspaceFileService` write uses.
    /// - `expectedOriginalSHA256` is required and must match the digest of an
    ///   existing regular destination file. A missing original is a typed
    ///   conflict and is NEVER created silently; a digest mismatch means the
    ///   original changed since the caller read it.
    /// - The required original digest is verified before the expensive copy,
    ///   then rechecked by `AtomicFileCommitter`'s replace-if-unchanged policy
    ///   at the commit entry, and finally rechecked by this service inside the
    ///   pre-commit verification hook — the closest controllable point before
    ///   the atomic move/replace.
    /// - The source snapshot is never consumed: its bytes are streamed with a
    ///   bounded buffer into an owned same-directory transaction stage, which
    ///   is proven to be a regular, no-follow, exactly-sized file whose
    ///   digest matches the source and `expectedSourceSHA256` after EOF. The
    ///   source file stays intact on success, failure and cancellation.
    /// - `expectedSourceBytes`/`expectedSourceSHA256` must match the actual
    ///   streamed source (declared bytes outside 1...`officeBinaryReplacementBudget`
    ///   are refused before any copying; the source must not change size or
    ///   mtime during the copy). Whole-file RAM conversion is not used.
    /// - `mutationGuard`/freeze gate runs before the copy starts and again
    ///   inside the pre-commit hook immediately before the final commit, with
    ///   the path guards reasserted, so a late in-session change or a frozen
    ///   original is refused instead of overwritten.
    /// - Cancellation and every validation failure preserve both the original
    ///   and the source; only this service's owned unused stage is removed.
    /// - On success the returned `WriteOutcome` carries the real receipt:
    ///   committed byte count, the post-commit digest of the destination and
    ///   its new mtime.
    ///
    /// Concurrency honesty: the mutation lock serializes cooperating service
    /// writers and the digest checks are the existing staged-commit CAS policy.
    /// An arbitrary out-of-band program writing the same path can still race
    /// in the small window between the final verification and the filesystem
    /// move; no OS-level content compare-and-swap is claimed beyond what
    /// `AtomicFileCommitter` already provides.
    @discardableResult
    public func replaceBinaryFile(
        _ path: String,
        from source: URL,
        expectedOriginalSHA256: String,
        expectedSourceSHA256: String,
        expectedSourceBytes: Int,
        allowEmptySource: Bool = false,
        cancellation: CancellationToken? = nil
    ) throws -> WriteOutcome {
        let lock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        lock.lock(); defer { lock.unlock() }
        try cancellation?.throwIfCancelled()

        guard let originalDigest = Self.normalizedSHA256Hex(expectedOriginalSHA256) else {
            throw WorkspaceToolError.invalidArguments(
                "expectedOriginalSHA256 must be a full 64-hex-digit SHA-256"
            )
        }
        guard let sourceDigest = Self.normalizedSHA256Hex(expectedSourceSHA256) else {
            throw WorkspaceToolError.invalidArguments(
                "expectedSourceSHA256 must be a full 64-hex-digit SHA-256"
            )
        }
        guard expectedSourceBytes >= (allowEmptySource ? 0 : 1) else {
            throw WorkspaceToolError.invalidArguments("expectedSourceBytes is below the admitted minimum")
        }
        guard expectedSourceBytes <= Self.officeBinaryReplacementBudget else {
            throw WorkspaceToolError.tooLarge(limit: Self.officeBinaryReplacementBudget)
        }

        // Destination path policy — the same guard discipline `importUserFile`
        // applies: containment, secret exclusion, no symlinked ancestor may
        // silently select a different document's file.
        let destination = try guardResolver.resolve(path)
        try rejectWorkspaceRootMutation(destination, operation: "binary replacement")
        let root = guardResolver.rootURL.standardizedFileURL.resolvingSymlinksInPath()
        guard destination.path.hasPrefix(root.path + "/") else { throw WorkspaceToolError.escapesRoot(path) }
        let lexical = root.appendingPathComponent(path).standardizedFileURL
        var cursor = lexical
        while cursor.path != root.path && cursor.path.hasPrefix(root.path + "/") {
            if (try? cursor.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) == true {
                throw WorkspaceToolError.escapesRoot(path)
            }
            cursor.deleteLastPathComponent()
        }
        try guardResolver.assertWritable(destination)

        // The original must already exist as a regular file; a missing
        // original is a conflict, never a silent create.
        var destinationIsDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: destination.path, isDirectory: &destinationIsDirectory) else {
            throw WorkspaceToolError.conflict(
                expected: "existing original \(originalDigest)", actual: "missing original"
            )
        }
        guard !destinationIsDirectory.boolValue else { throw WorkspaceToolError.isDirectory(path) }
        let destinationAttributes = try fileManager.attributesOfItem(atPath: destination.path)
        guard (destinationAttributes[.type] as? FileAttributeType) == .typeRegular else {
            throw WorkspaceToolError.invalidArguments("replacement target is not a regular file: \(path)")
        }
        let destinationSize = (destinationAttributes[.size] as? NSNumber)?.intValue ?? 0
        guard destinationSize <= Self.officeBinaryReplacementBudget else {
            throw WorkspaceToolError.tooLarge(limit: Self.officeBinaryReplacementBudget)
        }

        // Required original digest, verified BEFORE the expensive copy.
        let originalNow = try FloeDigest.sha256Hex(
            ofFileAt: destination, isCancelled: { cancellation?.isCancelled == true }
        )
        guard originalNow == originalDigest else {
            throw WorkspaceToolError.conflict(
                expected: "sha256 \(originalDigest)", actual: "sha256 \(originalNow)"
            )
        }

        // The existing freeze gate must actually execute before any mutation
        // work for this target (a second execution runs pre-commit below).
        try assertNotFrozen(destination)

        // Source preconditions: a real, regular, non-symlink snapshot whose
        // on-disk size equals the caller's declared byte budget entry, and
        // which is not the original itself (the snapshot must stay
        // recoverable; replacing would consume it).
        guard fileManager.fileExists(atPath: source.path) else {
            throw WorkspaceToolError.notFound(source.lastPathComponent)
        }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
        let sourceBefore = try source.resourceValues(forKeys: keys)
        guard sourceBefore.isRegularFile == true, sourceBefore.isSymbolicLink != true else {
            throw WorkspaceToolError.invalidArguments("replacement requires a regular non-symlink source file")
        }
        guard sourceBefore.fileSize == expectedSourceBytes else {
            throw WorkspaceToolError.conflict(
                expected: "source size \(expectedSourceBytes)", actual: "source size \(sourceBefore.fileSize ?? -1)"
            )
        }
        // Same underlying file (hardlink or path alias) as the original would
        // consume the recoverable snapshot through the replacement, so both
        // the resolved-path form and the actual stat volume/file identity are
        // refused. Foundation's URLResourceKey has no file-identity key in
        // these toolchains, so this uses FileManager's documented attribute
        // keys; platforms without stat identity fall back to the path check.
        let sourceAttributes = try fileManager.attributesOfItem(atPath: source.path)
        let sourceSystemNumber = (sourceAttributes[.systemNumber] as? NSNumber)?.int64Value
        let sourceFileNumber = (sourceAttributes[.systemFileNumber] as? NSNumber)?.int64Value
        let destinationSystemNumber = (destinationAttributes[.systemNumber] as? NSNumber)?.int64Value
        let destinationFileNumber = (destinationAttributes[.systemFileNumber] as? NSNumber)?.int64Value
        let sameInode = sourceSystemNumber != nil && sourceSystemNumber == destinationSystemNumber
            && sourceFileNumber != nil && sourceFileNumber == destinationFileNumber
        guard source.standardizedFileURL.resolvingSymlinksInPath() != destination, !sameInode else {
            throw WorkspaceToolError.invalidArguments("replacement source must differ from the workspace original")
        }

        let parent = destination.deletingLastPathComponent()
        if let available = try fileManager.attributesOfFileSystem(forPath: parent.path)[.systemFreeSize] as? NSNumber,
           available.uint64Value < UInt64(expectedSourceBytes) {
            throw CocoaError(.fileWriteOutOfSpace)
        }
        let staging = parent.appendingPathComponent(".floe-binary-replace-" + UUID().uuidString)
        defer { try? fileManager.removeItem(at: staging) }
        guard fileManager.createFile(atPath: staging.path, contents: nil) else { throw CocoaError(.fileWriteUnknown) }

        // Stream the snapshot into the owned same-directory stage with a
        // bounded buffer; cancellation, growth, shrink and EOF are all proven
        // against the declared size. The source is opened read-only and is
        // never moved, truncated or deleted.
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        let output = try FileHandle(forWritingTo: staging)
        var stageHandleClosed = false
        defer { if !stageHandleClosed { try? output.close() } }
        var copied = 0
        while true {
            try cancellation?.throwIfCancelled()
            guard let chunk = try input.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
            guard copied <= expectedSourceBytes - chunk.count else {
                throw WorkspaceToolError.conflict(expected: "unchanged source snapshot", actual: "source grew")
            }
            try output.write(contentsOf: chunk)
            copied += chunk.count
        }
        // Flush and close the owned stage BEFORE any atomic adoption so the
        // staged bytes on disk are complete for the committer's verification
        // and the final move/replace.
        try output.synchronize()
        try output.close()
        stageHandleClosed = true
        let sourceAfter = try source.resourceValues(forKeys: keys)
        guard copied == expectedSourceBytes,
              sourceAfter.fileSize == sourceBefore.fileSize,
              sourceAfter.contentModificationDate == sourceBefore.contentModificationDate else {
            throw WorkspaceToolError.conflict(expected: "unchanged source snapshot", actual: "source changed")
        }
        let stagedDigest = try FloeDigest.sha256Hex(
            ofFileAt: staging, isCancelled: { cancellation?.isCancelled == true }
        )
        let sourceDigestNow = try FloeDigest.sha256Hex(
            ofFileAt: source, isCancelled: { cancellation?.isCancelled == true }
        )
        guard stagedDigest == sourceDigestNow, sourceDigestNow == sourceDigest else {
            throw WorkspaceToolError.conflict(
                expected: "sha256 \(sourceDigest)", actual: "source or staged copy changed"
            )
        }

        // Commit through the shared staged-commit path with its
        // replace-if-unchanged CAS. The committer re-checks the original
        // digest at commit entry; this service's verification hook is the
        // last controllable gate before the atomic move/replace.
        try cancellation?.throwIfCancelled()
        let policy = FileCommitPolicy(
            conflict: .replaceIfUnchanged(
                expectedSHA256: originalDigest, expectedMTime: nil, mtimeTolerance: 0
            ),
            maxBytes: Self.officeBinaryReplacementBudget,
            verifyBeforeCommit: { stagedURL in
                let fm = FileManager.default
                try self.assertNotFrozen(destination)
                let stagedKeys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                let stagedValues = try stagedURL.resourceValues(forKeys: stagedKeys)
                guard stagedValues.isRegularFile == true, stagedValues.isSymbolicLink != true,
                      stagedValues.fileSize == expectedSourceBytes else {
                    throw WorkspaceToolError.conflict(
                        expected: "owned transaction stage", actual: "staged file changed"
                    )
                }
                let stagedHash = try FloeDigest.sha256Hex(ofFileAt: stagedURL)
                guard stagedHash == sourceDigest else {
                    throw WorkspaceToolError.conflict(
                        expected: "sha256 \(sourceDigest)", actual: "staged file changed"
                    )
                }
                var originalStillThere: ObjCBool = false
                guard fm.fileExists(atPath: destination.path, isDirectory: &originalStillThere),
                      !originalStillThere.boolValue else {
                    throw WorkspaceToolError.conflict(
                        expected: "existing original \(originalDigest)", actual: "original missing at commit"
                    )
                }
                try self.guardResolver.assertWritable(destination)
                let originalFinal = try FloeDigest.sha256Hex(ofFileAt: destination)
                guard originalFinal == originalDigest else {
                    throw WorkspaceToolError.conflict(
                        expected: "sha256 \(originalDigest)", actual: "sha256 \(originalFinal)"
                    )
                }
            },
            checkCancellation: { try cancellation?.throwIfCancelled() }
        )
        let receipt = try AtomicFileCommitter.commit(stagedFile: staging, to: destination, policy: policy)
        // A committed replacement must have replaced an existing original; if
        // the platform reports otherwise this was an unintended create and the
        // contract is broken, so it is surfaced, not swallowed.
        guard receipt.replacedExisting else {
            throw WorkspaceToolError.conflict(
                expected: "replaced existing original \(originalDigest)",
                actual: "committed without an existing original"
            )
        }
        // The receipt digest must be the bytes we streamed, read back from the
        // committed destination itself.
        guard receipt.byteCount == expectedSourceBytes, receipt.sha256 == sourceDigest else {
            throw WorkspaceToolError.conflict(
                expected: "sha256 \(sourceDigest) in \(expectedSourceBytes) bytes",
                actual: "committed \(receipt.sha256) in \(receipt.byteCount) bytes"
            )
        }
        let modified = try destination.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        notifyMutation(.wrote(path: Self.normalizedRelativePath(path), identity: Self.fileIdentity(destination),
                              sha256: receipt.sha256, continuesExistingFile: true))
        return WriteOutcome(
            bytesWritten: receipt.byteCount,
            sha256: receipt.sha256,
            mtime: modified?.timeIntervalSince1970 ?? 0
        )
    }

    /// Deletes a file or directory. Non-empty directories are only removed
    /// when `recursive` is true; otherwise they are refused so a stray path
    /// cannot wipe a subtree silently.
    public func delete(
        _ path: String,
        recursive: Bool = false,
        cancellation: CancellationToken? = nil,
        preserveBeforeRemoval: (() throws -> Void)? = nil
    ) throws {
        let mutationLock = WorkspaceMutationLocks.lock(for: guardResolver.rootURL)
        mutationLock.lock(); defer { mutationLock.unlock() }

        try cancellation?.throwIfCancelled()
        let url = try guardResolver.resolve(path)
        try rejectWorkspaceRootMutation(url, operation: "delete")
        try assertNotFrozen(url)
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw WorkspaceToolError.notFound(path)
        }
        if isDirectory.boolValue && !recursive {
            let children = try fileManager.contentsOfDirectory(atPath: url.path)
            guard children.isEmpty else {
                throw WorkspaceToolError.invalidArguments(
                    "directory is not empty; use recursive delete to remove it: \(path)"
                )
            }
        }
        try preserveBeforeRemoval?()
        try cancellation?.throwIfCancelled()
        try fileManager.removeItem(at: url)
        notifyMutation(.deleted(path: Self.normalizedRelativePath(path)))
    }

    private func rejectWorkspaceRootMutation(_ url: URL, operation: String) throws {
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
        let oldLines = original.components(separatedBy: "\n")
        let newLines = modified.components(separatedBy: "\n")
        let hunks = Self.diffHunks(old: oldLines, new: newLines, context: 3)
        guard !hunks.isEmpty else { return "" }
        var out = "--- a/\(label)\n+++ b/\(label)\n"
        for hunk in hunks {
            out += "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@\n"
            for line in hunk.body { out += line + "\n" }
        }
        return out
    }

    // MARK: - Private helpers

    private func performWrite(_ url: URL, path: String, content: String,
                              continuesExistingFile: Bool) throws -> WriteOutcome {
        let data = Data(content.utf8)
        try guardResolver.assertWritableSize(bytes: data.count)
        try guardResolver.assertWritable(url)
        let parent = url.deletingLastPathComponent()
        try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        let mtime = (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date)?
            .timeIntervalSince1970 ?? Date().timeIntervalSince1970
        let digest = Self.sha256Hex(of: data)
        let normalized = Self.normalizedRelativePath(path)
        if continuesExistingFile {
            notifyMutation(.wrote(path: normalized, identity: Self.fileIdentity(url),
                                  sha256: digest, continuesExistingFile: true))
        } else {
            notifyMutation(.displaced(path: normalized))
        }
        return WriteOutcome(bytesWritten: data.count, sha256: digest, mtime: mtime)
    }

    private func notifyMutation(_ mutation: WorkspaceFileMutation) {
        WorkspaceFileMutationHub.shared.notify(rootURL: guardResolver.rootURL, mutation: mutation)
    }

    /// No-follow regular-file identity (`device:inode`) used by the import
    /// journal. Symlinks, directories and special entries return nil.
    public static func fileIdentity(_ url: URL) -> String? {
        var info = stat()
        guard lstat(url.path, &info) == 0,
              (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { return nil }
        return "\(info.st_dev):\(info.st_ino)"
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

    /// Normalizes a required full SHA-256 hex digest. Only a complete 64
    /// hex-digit string is accepted, lowercased; empty, short, long or
    /// non-hex input returns nil so callers fail closed instead of
    /// accidentally comparing against a prefix.
    static func normalizedSHA256Hex(_ value: String) -> String? {
        guard value.count == 64 else { return nil }
        let lowered = value.lowercased()
        guard lowered.allSatisfy(\.isHexDigit) else { return nil }
        return lowered
    }

    static func normalizedRelativePath(_ path: String) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed != "." else { return "" }
        return (trimmed as NSString).standardizingPath
    }

    static func relativePath(of path: String, under base: String) -> String {
        guard path.hasPrefix(base + "/") else { return path }
        return String(path.dropFirst(base.count + 1))
    }

    private static func decodePageToken(_ token: String?, count: Int) -> Int {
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

    struct DiffHunk: Sendable, Equatable {
        var oldStart: Int
        var oldCount: Int
        var newStart: Int
        var newCount: Int
        /// Lines expected in the file (context + removals, in order).
        var oldLines: [String]
        /// Replacement lines (context + additions, in order).
        var newLines: [String]
        var addedCount: Int
        var removedCount: Int
        /// Raw body lines for re-emission (diff generation only).
        var body: [String]
    }

    /// Parses a unified diff into hunks for one file. Multi-file patches
    /// (more than one `--- `/`+++ ` pair, or `diff --git` headers) throw
    /// `.invalidPatch`.
    static func parseUnifiedDiff(_ patch: String) throws -> [DiffHunk] {
        let lines = patch.components(separatedBy: "\n")
        var hunks: [DiffHunk] = []
        var index = 0
        var sawFileHeader = 0

        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("diff --git") {
                throw WorkspaceToolError.invalidPatch(
                    "multi-file patches are not supported; apply one file per call"
                )
            }
            if line.hasPrefix("--- ") {
                sawFileHeader += 1
                if sawFileHeader > 1 {
                    throw WorkspaceToolError.invalidPatch(
                        "multi-file patches are not supported; apply one file per call"
                    )
                }
                index += 1
                if index < lines.count, lines[index].hasPrefix("+++ ") {
                    index += 1
                }
                continue
            }
            if line.hasPrefix("@@") {
                let (hunk, consumed) = try parseHunk(Array(lines[index...]))
                hunks.append(hunk)
                index += consumed
                continue
            }
            index += 1
        }
        guard !hunks.isEmpty else {
            throw WorkspaceToolError.invalidPatch("no hunks found")
        }
        return hunks
    }

    private static func parseHunk(_ lines: [String]) throws -> (DiffHunk, Int) {
        guard let header = lines.first else {
            throw WorkspaceToolError.invalidPatch("truncated hunk")
        }
        // @@ -oldStart,oldCount +newStart,newCount @@
        let pattern = #"^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(
                  in: header, range: NSRange(header.startIndex..., in: header)
              ),
              let oldStartRange = Range(match.range(at: 1), in: header),
              let newStartRange = Range(match.range(at: 3), in: header),
              let oldStart = Int(header[oldStartRange]),
              let newStart = Int(header[newStartRange])
        else {
            throw WorkspaceToolError.invalidPatch("malformed hunk header: \(header)")
        }
        let oldCount = match.range(at: 2).location != NSNotFound
            ? Range(match.range(at: 2), in: header).flatMap { Int(header[$0]) } ?? 1
            : 1
        let newCount = match.range(at: 4).location != NSNotFound
            ? Range(match.range(at: 4), in: header).flatMap { Int(header[$0]) } ?? 1
            : 1

        var oldLines: [String] = []
        var newLines: [String] = []
        var added = 0
        var removed = 0
        var consumed = 1
        var seenOld = 0
        var seenNew = 0
        var bodyIndex = 1
        while bodyIndex < lines.count, seenOld < oldCount || seenNew < newCount {
            let line = lines[bodyIndex]
            if line.hasPrefix(#"\ "#) {
                // "\ No newline at end of file" marker: skip.
                bodyIndex += 1
                consumed += 1
                continue
            }
            guard let marker = line.first, marker == " " || marker == "-" || marker == "+" else {
                break
            }
            let content = String(line.dropFirst())
            switch marker {
            case " ":
                oldLines.append(content)
                newLines.append(content)
                seenOld += 1
                seenNew += 1
            case "-":
                oldLines.append(content)
                removed += 1
                seenOld += 1
            default: // "+"
                newLines.append(content)
                added += 1
                seenNew += 1
            }
            bodyIndex += 1
            consumed += 1
        }
        guard seenOld == oldCount, seenNew == newCount else {
            throw WorkspaceToolError.invalidPatch(
                "hunk truncated: expected -\(oldCount)/+\(newCount) lines, saw -\(seenOld)/+\(seenNew)"
            )
        }
        return (
            DiffHunk(
                oldStart: oldStart,
                oldCount: oldCount,
                newStart: newStart,
                newCount: newCount,
                oldLines: oldLines,
                newLines: newLines,
                addedCount: added,
                removedCount: removed,
                body: []
            ),
            consumed
        )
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
                if old[i] == new[j] {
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
            if old[i] == new[j] {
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
