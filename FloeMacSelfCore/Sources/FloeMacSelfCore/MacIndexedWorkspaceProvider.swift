// SPDX-License-Identifier: MPL-2.0
//
// MacIndexedWorkspaceProvider — read-only, anchored workspace file source for
// FloeMacSelfCore global memory/search.
//
// Integration contract (provided by the host module, NOT redeclared here):
//   * GlobalSourceProvider, GlobalSourceModels, GlobalSourceTextPolicy,
//     GlobalSourceJobError (from FloeApp/Memory/GlobalSources).
//   * GlobalWorkspaceReadLease(workspaceID:ownerID:root:release:).
//   * FloeCore: PDFKitGate, SecretRedactor, FloeDigest; FloeAgentRuntime:
//     MemoryContentDigest.
//   * FloeDocuments: OfficeDocumentKind(url:), OfficeDocumentService.inspect(url:).
//
// Security & lifecycle invariants:
//   1. Every inventory page, read and accessibility check re-acquires the host
//      lease; an indexed descriptor or relative path never grants access.
//   2. A descriptor is bound to the canonical root path + device + inode at
//      scan time. Root rebinding, root replacement or a symlinked root fails
//      closed with `.sourceChanged` instead of reading another directory.
//   3. Paths are validated lexically AND walked with descriptor-relative
//      `openat(..., O_NOFOLLOW | O_DIRECTORY)` / `fstatat(..., AT_SYMLINK_NOFOLLOW)`.
//      Neither files nor ancestor directories may be symbolic links, and the
//      whole descriptor chain is re-verified before and after extraction.
//   4. Hidden files/directories, credential shapes, sensitive directories,
//      build/dependency directories and compiled binary artifacts are excluded.
//   5. Each workspace is traversed at most once per scan generation; batched
//      pages are served from a bounded, TTL-limited in-memory cache (with
//      in-flight scan coalescing), never by re-walking `dropFirst(offset)`.
//   6. Plain text/code is decoded strictly; PDF text layers run inside
//      `PDFKitGate`; `.docx`/`.xlsx`/`.pptx` use `FloeDocuments`. Matching
//      `PersonalOfficeDocument`, workbook cells are indexed ONLY with complete
//      visible-sheet/row/column evidence and presentations index public slides
//      ONLY (never speaker notes). Scanned PDFs, images, media, legacy Office
//      and unknown formats are indexed by filename/title ONLY
//      (`.needsTextExtraction`) — no OCR or guessed text.
//   7. Moves, deletions, replacements, permission revocation and mid-read edits
//      fail closed (`read` throws, `isAccessible` is false, failed workspace
//      leases report `unavailableOwners` without implying owner deletion).

import Foundation
import Darwin
import FloeCore
import FloeAgentRuntime
import FloeDocuments
#if canImport(PDFKit)
import PDFKit
#endif

// MARK: - Limits & observation

nonisolated struct MacIndexedWorkspaceProviderLimits: Sendable, Equatable {
    /// Maximum size of any single indexed file (16 MiB, matching iOS GlobalSources).
    var maximumFileBytes: Int
    /// Maximum extracted characters for PDF/Office bodies before failing closed to filename-only.
    var maximumExtractedCharacters: Int
    /// Maximum characters returned in one snapshot (matches GlobalSourceTextPolicy.chunks).
    var maximumSnapshotCharacters: Int
    /// Maximum PDF pages inspected for a text layer.
    var maximumPDFPages: Int
    /// Maximum admissible files in one workspace scan.
    var maximumFilesPerWorkspace: Int
    /// Maximum relative path depth (number of `/`-separated components).
    var maximumDepth: Int
    /// Maximum workspace scans retained in memory at once.
    var maximumCachedWorkspaces: Int
    /// Maximum total descriptors retained across cached workspaces.
    var maximumCachedDescriptors: Int
    /// How long a single-traversal scan may serve subsequent batched pages.
    var cacheLifetime: TimeInterval
    /// Wall-clock budget for one file's extraction (checked at page/field/chunk boundaries).
    var extractionSeconds: Double

    init(
        maximumFileBytes: Int = 16 * 1_024 * 1_024,
        maximumExtractedCharacters: Int = 200_000,
        maximumSnapshotCharacters: Int = 1_000_000,
        maximumPDFPages: Int = 64,
        maximumFilesPerWorkspace: Int = 20_000,
        maximumDepth: Int = 32,
        maximumCachedWorkspaces: Int = 8,
        maximumCachedDescriptors: Int = 50_000,
        cacheLifetime: TimeInterval = 60,
        extractionSeconds: Double = 12
    ) {
        self.maximumFileBytes = max(1, maximumFileBytes)
        self.maximumExtractedCharacters = max(1, maximumExtractedCharacters)
        self.maximumSnapshotCharacters = max(1, min(1_000_000, maximumSnapshotCharacters))
        self.maximumPDFPages = max(1, maximumPDFPages)
        self.maximumFilesPerWorkspace = max(1, maximumFilesPerWorkspace)
        self.maximumDepth = max(1, maximumDepth)
        self.maximumCachedWorkspaces = max(1, maximumCachedWorkspaces)
        self.maximumCachedDescriptors = max(self.maximumFilesPerWorkspace, maximumCachedDescriptors)
        self.cacheLifetime = max(0.1, cacheLifetime)
        self.extractionSeconds = max(0.1, min(30, extractionSeconds))
    }
}

/// Internal test/diagnostic seam. Never used to grant access or alter policy.
nonisolated struct MacIndexedWorkspaceObserver: Sendable {
    var didScanWorkspace: (@Sendable (UUID) -> Void)?
    var didReadFile: (@Sendable (UUID) -> Void)?

    init(
        didScanWorkspace: (@Sendable (UUID) -> Void)? = nil,
        didReadFile: (@Sendable (UUID) -> Void)? = nil
    ) {
        self.didScanWorkspace = didScanWorkspace
        self.didReadFile = didReadFile
    }
}

// MARK: - Path, exclusion and revision policy

nonisolated enum MacWorkspaceSourcePolicy {
    /// `mac-native-text-2` excludes hidden XLSX rows/columns/sheets and PPTX
    /// speaker notes. Older `mac-native-text-1` revisions fail closed on read,
    /// search re-verification and validation, and are re-extracted on refresh.
    static let extractorRevision = "mac-native-text-2"

    /// Non-hidden build/dependency directories excluded in addition to every
    /// dot-directory (`.git`, `.build`, `.swiftpm`, `.ssh`, `.aws`, `.gnupg`,
    /// `.next`, `.gradle`, `.venv`, `.cache`, etc.).
    private static let excludedDirectories: Set<String> = [
        "node_modules", "bower_components", "build", "dist", "out", "target",
        "deriveddata", "pods", "carthage", "checkouts", "__pycache__",
        "venv", "virtualenv", "coverage", "htmlcov", "xcuserdata",
        "cmake-build-debug", "cmake-build-release", "cmake-build-relwithdebinfo",
        "cmake-build-minsizerel"
    ]

    /// Compiled/packaged build outputs that are never useful source text.
    private static let excludedArtifactExtensions: Set<String> = [
        "o", "obj", "a", "lib", "so", "dylib", "dll", "exe", "class",
        "jar", "war", "ear", "pyc", "pyo", "pyd", "beam", "elc", "bc",
        "framework", "xcframework", "bundle", "app", "appex", "ipa", "apk",
        "aab", "dsym", "pch", "gch", "swiftmodule", "swiftdoc", "lockb",
        "pack", "xcuserstate", "d", "gcda", "gcno", "profraw", "profdata"
    ]

    /// Additional credential/key containers beyond GlobalSourceTextPolicy and
    /// WorkspacePathGuard's shared lists.
    private static let sensitiveExactNames: Set<String> = [
        "credentials", "credentials.json", "secrets.json", "secrets.yaml", "secrets.yml",
        "service-account.json", "serviceaccountkey.json", "token.json", "tokens.json",
        "auth.json", "id_token", "access_token", "refresh_token", "secring.gpg", "trustdb.gpg"
    ]
    private static let sensitivePrefixes: [String] = [
        "id_dsa", "id_ecdsa", "id_ed25519", "authkey_", "serviceaccountkey"
    ]
    private static let sensitiveExtensions: Set<String> = [
        "jks", "kdbx", "p8", "keychain", "gpg", "asc", "sig", "mobileprovision", "provisionprofile"
    ]

    /// Plain-text and source-code extensions decoded as strict Unicode text.
    static let plainTextExtensions: Set<String> = [
        "txt", "text", "md", "markdown", "mdx", "rst", "adoc", "asciidoc",
        "json", "jsonc", "json5", "csv", "tsv", "html", "htm", "xhtml",
        "xml", "xsl", "xslt", "svg", "plist", "entitlements",
        "yaml", "yml", "toml", "ini", "cfg", "conf", "properties",
        "swift", "swiftinterface", "m", "mm", "c", "h", "cc", "cpp", "cxx", "hpp", "hh",
        "py", "pyi", "rb", "php", "pl", "pm", "lua", "r", "jl", "ex", "exs", "erl", "hrl",
        "js", "jsx", "mjs", "cjs", "ts", "tsx", "mts", "cts", "coffee",
        "css", "scss", "sass", "less", "styl", "vue", "svelte", "astro",
        "java", "kt", "kts", "scala", "groovy", "gradle", "clj", "cljs", "dart",
        "go", "rs", "zig", "nim", "crystal", "hx",
        "cs", "fs", "fsx", "vb", "sql", "graphql", "gql", "proto", "thrift",
        "sh", "bash", "zsh", "fish", "ps1", "bat", "cmd", "awk", "sed",
        "dockerfile", "containerfile", "make", "mk", "cmake", "ninja",
        "tf", "tfvars", "hcl", "rego", "diff", "patch", "log", "po", "pot", "strings"
    ]

    static func isExcludedDirectoryName(_ name: String) -> Bool {
        if name.isEmpty || name.hasPrefix(".") { return true }
        let lowered = name.lowercased()
        if excludedDirectories.contains(lowered) || lowered.hasPrefix("cmake-build-") { return true }
        return !GlobalSourceTextPolicy.permittedName(name)
    }

    static func isExcludedFileName(_ name: String) -> Bool {
        if name.isEmpty || name.hasPrefix(".") { return true }
        guard GlobalSourceTextPolicy.permittedName(name) else { return true }
        let lowered = name.lowercased()
        if sensitiveExactNames.contains(lowered) { return true }
        if sensitivePrefixes.contains(where: { lowered.hasPrefix($0) }) { return true }
        let ext = (lowered as NSString).pathExtension
        if sensitiveExtensions.contains(ext) || excludedArtifactExtensions.contains(ext) { return true }
        // Never index filenames that themselves carry credential-shaped values
        // (e.g. `password=...txt`, `sk-....md`, PEM headers).
        if SecretRedactor.redact(name) != name || GlobalSourceTextPolicy.safeText(name) != name { return true }
        return false
    }

    static func isPermittedRelativePath(_ relativePath: String, maximumDepth: Int) -> Bool {
        guard let components = validatedComponents(relativePath, maximumDepth: maximumDepth) else { return false }
        for (index, component) in components.enumerated() {
            if index == components.count - 1 {
                if isExcludedFileName(component) { return false }
            } else if isExcludedDirectoryName(component) {
                return false
            }
        }
        return GlobalSourceTextPolicy.permittedName(relativePath)
    }

    static func isPermittedRelativeDirectory(_ relativePath: String, maximumDepth: Int) -> Bool {
        guard let components = validatedComponents(relativePath, maximumDepth: maximumDepth) else { return false }
        return !components.contains(where: isExcludedDirectoryName)
    }

    private static func validatedComponents(_ relativePath: String, maximumDepth: Int) -> [String]? {
        guard !relativePath.isEmpty, !relativePath.contains("\0"),
              !relativePath.hasPrefix("/"), !relativePath.hasPrefix("~") else { return nil }
        let raw = relativePath.split(separator: "/", omittingEmptySubsequences: false)
        guard !raw.isEmpty, raw.count <= maximumDepth else { return nil }
        let components = raw.map(String.init)
        for component in components where component.isEmpty || component == "." || component == ".."
            || component.utf8.count > 255 {
            return nil
        }
        return components
    }

    static func isSafeTitle(_ title: String) -> Bool {
        !title.isEmpty && title.utf8.count <= 1_024
            && SecretRedactor.redact(title) == title
            && GlobalSourceTextPolicy.safeText(title) == title
    }

    static func isPlainTextFile(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        if name == "makefile" || name == "dockerfile" || name == "containerfile"
            || name == "gemfile" || name == "rakefile" || name == "podfile"
            || name == "vagrantfile" || name == "brewfile" || name == "justfile" { return true }
        return plainTextExtensions.contains(url.pathExtension.lowercased())
    }

    /// Tentative inventory availability before any body bytes are read.
    static func inventoryAvailability(for url: URL) -> GlobalSourceAvailability {
        let ext = url.pathExtension.lowercased()
        if isPlainTextFile(url) || ext == "pdf" || OfficeDocumentKind(url: url) != nil {
            return .available
        }
        return .needsTextExtraction
    }

    static func rootToken(path: String, device: UInt64, inode: UInt64) -> String {
        MemoryContentDigest.make("mac-ws-root-v1|\(path)|\(device)|\(inode)")
    }

    static func sourceID(workspaceID: UUID, rootToken: String, relativePath: String) -> String {
        "workspace:\(workspaceID.uuidString):" + MemoryContentDigest.make("\(rootToken):\(relativePath)")
    }

    static func revision(rootToken: String, fingerprint: MacWorkspaceFileFingerprint) -> String {
        [
            "mac-ws-file-v1", rootToken, extractorRevision,
            String(fingerprint.device), String(fingerprint.inode), String(fingerprint.bytes),
            String(fingerprint.modifiedSeconds), String(fingerprint.modifiedNanoseconds)
        ].joined(separator: "|")
    }

    static func expectedRootToken(fromRevision revision: String) -> String? {
        let parts = revision.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 8, parts[0] == "mac-ws-file-v1", parts[2] == extractorRevision,
              !parts[1].isEmpty else { return nil }
        return String(parts[1])
    }

    static func workspaceListToken(_ ids: [UUID]) -> String {
        MemoryContentDigest.make(ids.map(\.uuidString).joined(separator: ","))
    }

    static func cursor(listToken: String, scanID: String, workspaceIndex: Int, offset: Int) -> String {
        "macws1|\(listToken)|\(scanID)|\(workspaceIndex)|\(offset)"
    }

    static func parseCursor(
        _ cursor: String?
    ) throws -> (listToken: String?, scanID: String, workspaceIndex: Int, offset: Int) {
        guard let cursor else { return (nil, UUID().uuidString, 0, 0) }
        let parts = cursor.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "macws1",
              parts[1].count == 64, UUID(uuidString: String(parts[2])) != nil,
              let index = Int(parts[3]), index >= 0,
              let offset = Int(parts[4]), offset >= 0 else {
            throw GlobalSourceJobError.unavailable
        }
        return (String(parts[1]), String(parts[2]), index, offset)
    }
}

// MARK: - Filesystem identity & anchored descriptor-relative I/O

nonisolated struct MacWorkspaceFileFingerprint: Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let bytes: Int64
    let modifiedSeconds: Int64
    let modifiedNanoseconds: Int64

    init(_ value: stat) {
        device = UInt64(UInt32(bitPattern: value.st_dev))
        inode = UInt64(value.st_ino)
        bytes = value.st_size
        modifiedSeconds = Int64(value.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
    }

    var modifiedDate: Date {
        Date(timeIntervalSince1970: TimeInterval(modifiedSeconds) + TimeInterval(modifiedNanoseconds) / 1_000_000_000)
    }
}

nonisolated struct MacWorkspaceRootIdentity: Equatable, Sendable {
    let canonicalPath: String
    let device: UInt64
    let inode: UInt64
    let token: String

    /// Verifies that `root` is a real directory (never a user symlink, modulo
    /// Darwin's fixed top-level `/var`, `/etc` and `/tmp` aliases) and returns
    /// its stable canonical path + device + inode identity. Resolving with
    /// `lstat` per component avoids Foundation's `standardizedFileURL` rewriting
    /// `/private/var` back to `/var` on newer macOS releases.
    static func verify(_ root: URL) throws -> MacWorkspaceRootIdentity {
        let canonicalPath = try MacWorkspaceFileIO.canonicalPathAllowingSystemAliases(root)
        let fd = try MacWorkspaceFileIO.openDirectory(atPath: canonicalPath)
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            throw GlobalSourceJobError.unavailable
        }
        var pathInfo = stat()
        guard lstat(canonicalPath, &pathInfo) == 0,
              (pathInfo.st_mode & S_IFMT) == S_IFDIR,
              MacWorkspaceFileFingerprint(pathInfo).device == MacWorkspaceFileFingerprint(info).device,
              MacWorkspaceFileFingerprint(pathInfo).inode == MacWorkspaceFileFingerprint(info).inode else {
            throw GlobalSourceJobError.sourceChanged
        }
        let fingerprint = MacWorkspaceFileFingerprint(info)
        return MacWorkspaceRootIdentity(
            canonicalPath: canonicalPath,
            device: fingerprint.device,
            inode: fingerprint.inode,
            token: MacWorkspaceSourcePolicy.rootToken(
                path: canonicalPath, device: fingerprint.device, inode: fingerprint.inode
            )
        )
    }
}

/// Holds an anchored chain of directory descriptors from the workspace root to
/// the leaf file. Re-verifying the chain detects ancestor swaps, renames,
/// symlink substitution and leaf replacement even while a parser re-opens the
/// URL by path.
nonisolated final class MacAnchoredFile: @unchecked Sendable {
    let url: URL
    let fingerprint: MacWorkspaceFileFingerprint
    private let rootPath: String
    private let rootDevice: UInt64
    private let rootInode: UInt64
    private let components: [String]
    private let directoryFDs: [Int32]
    private let fileFD: Int32
    private let lock = NSLock()
    private var closed = false

    private init(
        url: URL,
        fingerprint: MacWorkspaceFileFingerprint,
        rootPath: String,
        rootDevice: UInt64,
        rootInode: UInt64,
        components: [String],
        directoryFDs: [Int32],
        fileFD: Int32
    ) {
        self.url = url
        self.fingerprint = fingerprint
        self.rootPath = rootPath
        self.rootDevice = rootDevice
        self.rootInode = rootInode
        self.components = components
        self.directoryFDs = directoryFDs
        self.fileFD = fileFD
    }

    deinit { close() }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        if fileFD >= 0 { Darwin.close(fileFD) }
        for fd in directoryFDs where fd >= 0 { Darwin.close(fd) }
    }

    static func open(
        rootIdentity: MacWorkspaceRootIdentity,
        relativePath: String,
        maximumBytes: Int
    ) throws -> MacAnchoredFile {
        let rootFD = try MacWorkspaceFileIO.openDirectory(atPath: rootIdentity.canonicalPath)
        var directoryFDs: [Int32] = [rootFD]
        var fileFD: Int32 = -1
        do {
            try verifyRoot(rootIdentity)
            let components = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard !components.isEmpty else { throw GlobalSourceJobError.excluded }
            for component in components.dropLast() {
                let parent = directoryFDs[directoryFDs.count - 1]
                let next = try MacWorkspaceFileIO.openChildDirectory(parent: parent, name: component)
                directoryFDs.append(next)
            }
            let parent = directoryFDs[directoryFDs.count - 1]
            let leaf = components[components.count - 1]
            var leafInfo = stat()
            guard fstatat(parent, leaf, &leafInfo, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw MacWorkspaceFileIO.mapPOSIX(errno)
            }
            guard (leafInfo.st_mode & S_IFMT) == S_IFREG else { throw GlobalSourceJobError.excluded }
            guard leafInfo.st_size >= 0, leafInfo.st_size <= Int64(maximumBytes) else {
                throw GlobalSourceJobError.unavailable
            }
            let fd = try MacWorkspaceFileIO.openRegularFile(parent: parent, name: leaf)
            fileFD = fd
            var openedInfo = stat()
            guard fstat(fd, &openedInfo) == 0,
                  (openedInfo.st_mode & S_IFMT) == S_IFREG,
                  MacWorkspaceFileFingerprint(openedInfo).device == MacWorkspaceFileFingerprint(leafInfo).device,
                  MacWorkspaceFileFingerprint(openedInfo).inode == MacWorkspaceFileFingerprint(leafInfo).inode else {
                throw GlobalSourceJobError.sourceChanged
            }
            let result = MacAnchoredFile(
                url: URL(fileURLWithPath: rootIdentity.canonicalPath)
                    .appendingPathComponent(relativePath, isDirectory: false),
                fingerprint: MacWorkspaceFileFingerprint(openedInfo),
                rootPath: rootIdentity.canonicalPath,
                rootDevice: rootIdentity.device,
                rootInode: rootIdentity.inode,
                components: components,
                directoryFDs: directoryFDs,
                fileFD: fd
            )
            try result.verifyStillAnchored()
            return result
        } catch {
            if fileFD >= 0 { Darwin.close(fileFD) }
            for fd in directoryFDs { Darwin.close(fd) }
            throw error
        }
    }

    func readAll(maximumBytes: Int, budget: MacWorkspaceExtractionBudget) throws -> Data {
        lock.lock()
        let isClosed = closed
        lock.unlock()
        guard !isClosed else { throw GlobalSourceJobError.unavailable }
        var data = Data()
        data.reserveCapacity(min(Int(clamping: fingerprint.bytes), maximumBytes))
        var buffer = [UInt8](repeating: 0, count: 64 * 1_024)
        while true {
            try budget.check()
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fileFD, base, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw GlobalSourceJobError.unavailable
            }
            if count == 0 { break }
            guard count <= maximumBytes - data.count else { throw GlobalSourceJobError.sourceChanged }
            data.append(contentsOf: buffer.prefix(count))
        }
        try verifyStillAnchored()
        guard Int64(data.count) == fingerprint.bytes else { throw GlobalSourceJobError.sourceChanged }
        return data
    }

    /// Confirms the root directory, every intermediate directory descriptor and
    /// the leaf descriptor still name the exact same filesystem objects with
    /// unchanged size/mtime, without traversing any symlink.
    func verifyStillAnchored() throws {
        try Self.verifyRootPath(rootPath, device: rootDevice, inode: rootInode)
        for index in 0..<(directoryFDs.count - 1) {
            var childOnDisk = stat()
            guard fstatat(directoryFDs[index], components[index], &childOnDisk, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw GlobalSourceJobError.sourceChanged
            }
            guard (childOnDisk.st_mode & S_IFMT) == S_IFDIR else { throw GlobalSourceJobError.excluded }
            var opened = stat()
            guard fstat(directoryFDs[index + 1], &opened) == 0,
                  (opened.st_mode & S_IFMT) == S_IFDIR,
                  MacWorkspaceFileFingerprint(childOnDisk).device == MacWorkspaceFileFingerprint(opened).device,
                  MacWorkspaceFileFingerprint(childOnDisk).inode == MacWorkspaceFileFingerprint(opened).inode else {
                throw GlobalSourceJobError.sourceChanged
            }
        }
        guard let parent = directoryFDs.last else { throw GlobalSourceJobError.unavailable }
        var leafNow = stat()
        guard fstatat(parent, components[components.count - 1], &leafNow, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw MacWorkspaceFileIO.mapPOSIX(errno)
        }
        var openedLeaf = stat()
        guard fstat(fileFD, &openedLeaf) == 0,
              (leafNow.st_mode & S_IFMT) == S_IFREG,
              MacWorkspaceFileFingerprint(leafNow) == fingerprint,
              MacWorkspaceFileFingerprint(openedLeaf) == fingerprint else {
            throw GlobalSourceJobError.sourceChanged
        }
    }

    private static func verifyRoot(_ identity: MacWorkspaceRootIdentity) throws {
        try verifyRootPath(identity.canonicalPath, device: identity.device, inode: identity.inode)
    }

    private static func verifyRootPath(_ path: String, device: UInt64, inode: UInt64) throws {
        var current = stat()
        guard lstat(path, &current) == 0, (current.st_mode & S_IFMT) == S_IFDIR,
              MacWorkspaceFileFingerprint(current).device == device,
              MacWorkspaceFileFingerprint(current).inode == inode else {
            throw GlobalSourceJobError.sourceChanged
        }
    }
}

nonisolated enum MacWorkspaceFileIO {
    /// Darwin's fixed top-level compatibility symlinks (relative targets).
    private static let systemAliases: [String: String] = [
        "/var": "private/var",
        "/etc": "private/etc",
        "/tmp": "private/tmp"
    ]

    /// Lexically normalizes `.`/`..` via `standardizedFileURL`, then resolves
    /// each existing component with `lstat`. Only Darwin's fixed top-level
    /// aliases may be symlinks; any user/workspace symlink component throws
    /// `.excluded` so a rebound link can never redirect a workspace root.
    static func canonicalPathAllowingSystemAliases(_ url: URL) throws -> String {
        guard url.isFileURL, !url.path.contains("\0") else { throw GlobalSourceJobError.unavailable }
        let components = url.standardizedFileURL.path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        var resolved = ""
        for component in components {
            let next = resolved.isEmpty ? "/" + component : resolved + "/" + component
            var info = stat()
            guard lstat(next, &info) == 0 else { throw mapPOSIX(errno) }
            if (info.st_mode & S_IFMT) == S_IFLNK {
                guard resolved.isEmpty,
                      let target = systemAliases[next],
                      (try? FileManager.default.destinationOfSymbolicLink(atPath: next)) == target else {
                    throw GlobalSourceJobError.excluded
                }
                resolved = "/" + target
            } else {
                resolved = next
            }
        }
        return resolved.isEmpty ? "/" : resolved
    }

    static func openDirectory(atPath path: String) throws -> Int32 {
        let fd = path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { throw mapPOSIX(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(fd)
            throw GlobalSourceJobError.excluded
        }
        return fd
    }

    static func openChildDirectory(parent: Int32, name: String) throws -> Int32 {
        let fd = name.withCString { Darwin.openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { throw mapPOSIX(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
            Darwin.close(fd)
            throw GlobalSourceJobError.excluded
        }
        return fd
    }

    static func openRegularFile(parent: Int32, name: String) throws -> Int32 {
        // O_NONBLOCK prevents hanging if a regular file is swapped for a FIFO
        // between fstatat and openat; it is a no-op for regular files.
        let fd = name.withCString { Darwin.openat(parent, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard fd >= 0 else { throw mapPOSIX(errno) }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            throw GlobalSourceJobError.excluded
        }
        return fd
    }

    /// Anchored single-file fingerprint used by post-extraction revision checks.
    static func fingerprint(
        rootIdentity: MacWorkspaceRootIdentity,
        relativePath: String,
        maximumBytes: Int
    ) throws -> MacWorkspaceFileFingerprint {
        let anchored = try MacAnchoredFile.open(
            rootIdentity: rootIdentity, relativePath: relativePath, maximumBytes: maximumBytes
        )
        defer { anchored.close() }
        return anchored.fingerprint
    }

    static func mapPOSIX(_ code: Int32) -> GlobalSourceJobError {
        switch code {
        case ELOOP, ENOTDIR:
            return .excluded
        case ENOENT, ESTALE:
            return .sourceChanged
        default:
            return .unavailable
        }
    }
}

// MARK: - Bounded extraction budget & parsers

nonisolated struct MacWorkspaceExtractionBudget: Sendable {
    let deadline: ContinuousClock.Instant

    init(seconds: Double) {
        deadline = .now.advanced(by: .milliseconds(Int64(max(0.1, min(30, seconds)) * 1_000)))
    }

    func check() throws {
        try Task.checkCancellation()
        guard ContinuousClock.now < deadline else { throw GlobalSourceJobError.unavailable }
    }
}

nonisolated enum MacWorkspaceTextExtractor {
    /// Strict plain-text/code decoding. Binary payloads masquerading as text
    /// (NUL bytes in the leading window) or undecodable encodings return nil so
    /// the file is indexed by filename only.
    static func plainText(_ data: Data, limits: MacIndexedWorkspaceProviderLimits) -> String? {
        guard !data.isEmpty else { return nil }
        let utf16 = isUTF16(data)
        // UTF-16 ASCII text legitimately contains NUL bytes; only apply the
        // binary NUL heuristic to non-UTF-16 streams.
        if !utf16, data.prefix(8_192).contains(0) { return nil }
        let decoded: String? = utf16
            ? String(data: data, encoding: .utf16)
            : String(data: data, encoding: .utf8)
        guard var text = decoded else { return nil }
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : text
    }

    private static func isUTF16(_ data: Data) -> Bool {
        data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF])
    }

    #if canImport(PDFKit)
    /// Extracts only the real PDF text layer through the shared serialized
    /// `PDFKitGate`. Scanned/raster pages contribute nothing and are never OCR'd;
    /// a PDF with no text layer returns nil (filename-only indexing).
    static func pdfText(
        _ data: Data,
        limits: MacIndexedWorkspaceProviderLimits,
        budget: MacWorkspaceExtractionBudget
    ) throws -> String? {
        guard data.starts(with: Data("%PDF-".utf8)) else { return nil }
        return try PDFKitGate.run {
            try budget.check()
            guard let document = PDFDocument(data: data),
                  !document.isLocked, document.allowsCopying,
                  document.pageCount > 0, document.pageCount <= limits.maximumPDFPages else { return nil }
            var parts: [String] = []
            var characters = 0
            for index in 0..<document.pageCount {
                try budget.check()
                guard let page = document.page(at: index) else { return nil }
                let value = (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !value.isEmpty else { continue }
                let added = value.count + (parts.isEmpty ? 0 : 1)
                guard added <= limits.maximumExtractedCharacters - characters else { return nil }
                characters += added
                parts.append(value)
            }
            guard !parts.isEmpty else { return nil }
            return parts.joined(separator: "\n")
        }
    }
    #endif

    /// Bounded OOXML extraction via FloeDocuments (`docx`/`xlsx`/`pptx`).
    /// `expectedSHA256` proves the package inspected by `OfficeDocumentService`
    /// is byte-for-byte the snapshot already read through the anchored fd.
    /// Only fields with complete visibility evidence pass the same projection as the Office editor.
    static func officeText(
        url: URL,
        expectedSHA256: String,
        limits: MacIndexedWorkspaceProviderLimits,
        budget: MacWorkspaceExtractionBudget
    ) throws -> String? {
        try budget.check()
        let document = try OfficeDocumentService.inspect(url: url)
        try budget.check()
        guard document.sha256 == expectedSHA256, document.fields.count < 20_000 else {
            throw GlobalSourceJobError.sourceChanged
        }
        let admitted = try FloeMacOfficeProjection.project(document, fileName: url.lastPathComponent).fields
        var parts: [String] = []
        var characters = 0
        for field in admitted {
            try budget.check()
            let value = field.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            let added = value.count + (parts.isEmpty ? 0 : 1)
            guard added <= limits.maximumExtractedCharacters - characters else { return nil }
            characters += added
            parts.append(value)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: "\n")
    }
}

// MARK: - Single-traversal scan & bounded page cache

nonisolated enum MacWorkspaceScanner {
    static func scan(
        workspaceID: UUID,
        ownerID: String,
        providerID: String,
        rootIdentity: MacWorkspaceRootIdentity,
        limits: MacIndexedWorkspaceProviderLimits,
        observer: MacIndexedWorkspaceObserver?
    ) throws -> [GlobalSourceDescriptor] {
        let rootURL = URL(fileURLWithPath: rootIdentity.canonicalPath, isDirectory: true)
        let rootFD = try MacWorkspaceFileIO.openDirectory(atPath: rootIdentity.canonicalPath)
        defer { Darwin.close(rootFD) }
        guard let enumerator = FileManager.default.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { throw GlobalSourceJobError.unavailable }

        let prefix = rootIdentity.canonicalPath.hasSuffix("/")
            ? rootIdentity.canonicalPath
            : rootIdentity.canonicalPath + "/"
        var descriptors: [GlobalSourceDescriptor] = []
        observer?.didScanWorkspace?(workspaceID)

        for case let url as URL in enumerator {
            try Task.checkCancellation()
            // `enumerator` already yields normalized paths rooted at `rootURL`.
            // Do NOT re-apply `standardizedFileURL` here: newer macOS rewrites
            // `/private/var` to `/var`, which would break prefix stripping.
            guard url.path.hasPrefix(prefix) else {
                enumerator.skipDescendants()
                continue
            }
            let relative = String(url.path.dropFirst(prefix.count))
            let values: URLResourceValues
            do {
                values = try url.resourceValues(forKeys: [
                    .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey
                ])
            } catch {
                if (error as? CocoaError)?.code == .fileReadNoPermission { enumerator.skipDescendants() }
                continue
            }
            // Never follow or descend into symlinks, hidden entries or policy-excluded directories.
            // FileManager's enumerator already does not traverse symlinked
            // directories; calling skipDescendants() on a non-directory symlink
            // would pop the pending children of the previous real directory.
            if values.isSymbolicLink == true {
                if values.isDirectory == true { enumerator.skipDescendants() }
                continue
            }
            if values.isDirectory == true {
                if values.isHidden == true
                    || !MacWorkspaceSourcePolicy.isPermittedRelativeDirectory(
                        relative, maximumDepth: limits.maximumDepth - 1
                    ) {
                    enumerator.skipDescendants()
                }
                continue
            }
            let title = url.lastPathComponent
            guard values.isRegularFile == true,
                  values.isHidden != true,
                  MacWorkspaceSourcePolicy.isPermittedRelativePath(relative, maximumDepth: limits.maximumDepth),
                  MacWorkspaceSourcePolicy.isSafeTitle(title) else { continue }

            // Re-stat through the anchored O_NOFOLLOW chain so the revision is
            // bound to the real file identity, not a swapped path.
            let fingerprint: MacWorkspaceFileFingerprint
            do {
                fingerprint = try MacWorkspaceFileIO.fingerprint(
                    rootIdentity: rootIdentity, relativePath: relative, maximumBytes: limits.maximumFileBytes
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
            guard descriptors.count < limits.maximumFilesPerWorkspace else {
                throw GlobalSourceJobError.unavailable
            }
            descriptors.append(GlobalSourceDescriptor(
                id: MacWorkspaceSourcePolicy.sourceID(
                    workspaceID: workspaceID, rootToken: rootIdentity.token, relativePath: relative
                ),
                providerID: providerID,
                kind: .workspaceFile,
                ownerID: ownerID,
                revision: MacWorkspaceSourcePolicy.revision(rootToken: rootIdentity.token, fingerprint: fingerprint),
                title: title,
                locator: relative,
                workspaceID: workspaceID,
                modifiedAt: fingerprint.modifiedDate,
                availability: MacWorkspaceSourcePolicy.inventoryAvailability(for: url)
            ))
        }
        return descriptors.sorted { $0.locator < $1.locator }
    }
}

private actor MacWorkspaceScanCache {
    struct Key: Hashable, Sendable {
        let workspaceID: UUID
        let scanID: String
    }

    struct Entry: Sendable {
        let key: Key
        let ownerID: String
        let rootToken: String
        let descriptors: [GlobalSourceDescriptor]
        let createdAt: ContinuousClock.Instant
        var lastUsedAt: ContinuousClock.Instant
    }

    private struct InFlight {
        let rootToken: String
        let task: Task<Entry, Error>
    }

    private var entries: [Key: Entry] = [:]
    private var inFlight: [Key: InFlight] = [:]
    private let maximumEntries: Int
    private let maximumDescriptors: Int
    private let lifetime: Duration

    init(limits: MacIndexedWorkspaceProviderLimits) {
        maximumEntries = limits.maximumCachedWorkspaces
        maximumDescriptors = limits.maximumCachedDescriptors
        lifetime = .milliseconds(Int64(limits.cacheLifetime * 1_000))
    }

    func freshEntry(for key: Key, rootToken: String) -> Entry? {
        pruneExpired()
        guard let entry = entries[key], entry.rootToken == rootToken else { return nil }
        var updated = entry
        updated.lastUsedAt = .now
        entries[key] = updated
        return updated
    }

    func cachedOrScan(
        key: Key,
        ownerID: String,
        rootToken: String,
        operation: @escaping @Sendable () throws -> [GlobalSourceDescriptor]
    ) async throws -> Entry {
        if let cached = freshEntry(for: key, rootToken: rootToken) { return cached }
        if let running = inFlight[key], running.rootToken == rootToken {
            return try await running.task.value
        }
        let task = Task.detached(priority: .utility) {
            let descriptors = try operation()
            let now = ContinuousClock.now
            return Entry(
                key: key,
                ownerID: ownerID,
                rootToken: rootToken,
                descriptors: descriptors,
                createdAt: now,
                lastUsedAt: now
            )
        }
        inFlight[key] = InFlight(rootToken: rootToken, task: task)
        do {
            let entry = try await task.value
            if inFlight[key]?.task == task { inFlight.removeValue(forKey: key) }
            insert(entry)
            return entry
        } catch {
            if inFlight[key]?.task == task { inFlight.removeValue(forKey: key) }
            throw error
        }
    }

    func invalidate(workspaceID: UUID) {
        for key in entries.keys where key.workspaceID == workspaceID { entries.removeValue(forKey: key) }
    }

    private func insert(_ entry: Entry) {
        pruneExpired()
        entries[entry.key] = entry
        var total = entries.values.reduce(0) { $0 + $1.descriptors.count }
        while entries.count > maximumEntries || (total > maximumDescriptors && entries.count > 1) {
            let oldest = entries.values
                .filter { $0.key != entry.key }
                .min { $0.lastUsedAt < $1.lastUsedAt }?
                .key
            guard let oldest else { break }
            total -= entries.removeValue(forKey: oldest)?.descriptors.count ?? 0
        }
    }

    private func pruneExpired() {
        let now = ContinuousClock.now
        entries = entries.filter { $0.value.createdAt.duration(to: now) < lifetime }
    }
}

// MARK: - Provider

nonisolated struct MacIndexedWorkspaceProvider: GlobalSourceProvider {
    static let defaultID = "mac.indexed-workspaces.v1"

    nonisolated let id: String
    let workspaceIDs: @Sendable () async throws -> [UUID]
    let acquire: @Sendable (UUID) async throws -> GlobalWorkspaceReadLease
    let limits: MacIndexedWorkspaceProviderLimits
    private let cache: MacWorkspaceScanCache
    private let observer: MacIndexedWorkspaceObserver?

    init(
        workspaceIDs: @escaping @Sendable () async throws -> [UUID],
        acquire: @escaping @Sendable (UUID) async throws -> GlobalWorkspaceReadLease,
        limits: MacIndexedWorkspaceProviderLimits = .init(),
        id: String = MacIndexedWorkspaceProvider.defaultID,
        observer: MacIndexedWorkspaceObserver? = nil
    ) {
        self.workspaceIDs = workspaceIDs
        self.acquire = acquire
        self.limits = limits
        self.id = id
        self.cache = MacWorkspaceScanCache(limits: limits)
        self.observer = observer
    }

    /// Inventories authorized project workspaces in deterministic UUID order.
    /// A `nil` cursor starts a fresh scan generation; within that generation
    /// each workspace is walked ONCE and subsequent cursors slice the cached
    /// snapshot while still re-acquiring and re-verifying the host read lease.
    func inventory(cursor: String?, limit: Int) async throws -> GlobalSourcePage {
        let parsed = try MacWorkspaceSourcePolicy.parseCursor(cursor)
        let ids = Array(Set(try await workspaceIDs())).sorted { $0.uuidString < $1.uuidString }
        let listToken = MacWorkspaceSourcePolicy.workspaceListToken(ids)
        if let expectedToken = parsed.listToken, expectedToken != listToken {
            // Any workspace added/removed/reordered mid-pagination aborts this
            // pass rather than letting markMissing treat shifted sources as deleted.
            throw GlobalSourceJobError.unavailable
        }
        let pageLimit = min(128, max(1, limit))
        guard parsed.workspaceIndex < ids.count else {
            return GlobalSourcePage(sources: [], nextCursor: nil)
        }

        let scanID = parsed.scanID
        var workspaceIndex = parsed.workspaceIndex
        var offset = parsed.offset
        var page: [GlobalSourceDescriptor] = []
        var unavailableOwners = Set<String>()

        while workspaceIndex < ids.count {
            try Task.checkCancellation()
            let workspaceID = ids[workspaceIndex]
            let cacheKey = MacWorkspaceScanCache.Key(workspaceID: workspaceID, scanID: scanID)
            let lease: GlobalWorkspaceReadLease
            do {
                lease = try await acquire(workspaceID)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                unavailableOwners.insert(workspaceID.uuidString)
                workspaceIndex += 1
                offset = 0
                continue
            }

            let entry: MacWorkspaceScanCache.Entry
            do {
                guard lease.workspaceID == workspaceID, !lease.ownerID.isEmpty else {
                    throw GlobalSourceJobError.excluded
                }
                let rootIdentity = try MacWorkspaceRootIdentity.verify(lease.root)
                if let cached = await cache.freshEntry(for: cacheKey, rootToken: rootIdentity.token) {
                    guard cached.ownerID == lease.ownerID else { throw GlobalSourceJobError.excluded }
                    entry = cached
                } else {
                    let ownerID = lease.ownerID
                    let providerID = id
                    let rootToken = rootIdentity.token
                    let limits = limits
                    let observer = observer
                    entry = try await cache.cachedOrScan(
                        key: cacheKey, ownerID: ownerID, rootToken: rootToken
                    ) {
                        try MacWorkspaceScanner.scan(
                            workspaceID: workspaceID,
                            ownerID: ownerID,
                            providerID: providerID,
                            rootIdentity: rootIdentity,
                            limits: limits,
                            observer: observer
                        )
                    }
                }
            } catch is CancellationError {
                await lease.release()
                throw CancellationError()
            } catch let error as GlobalSourceJobError where error != .sourceChanged || offset == 0 {
                // A workspace that cannot be scanned starts as unavailable
                // (never implying owner deletion). If the root changes
                // mid-pagination (offset > 0, .sourceChanged), abort the pass
                // below so one seenToken never mixes two different roots.
                await lease.release()
                await cache.invalidate(workspaceID: workspaceID)
                unavailableOwners.insert(lease.ownerID.isEmpty ? workspaceID.uuidString : lease.ownerID)
                workspaceIndex += 1
                offset = 0
                continue
            } catch {
                await lease.release()
                throw error
            }
            await lease.release()

            if offset >= entry.descriptors.count {
                workspaceIndex += 1
                offset = 0
                continue
            }
            let slice = entry.descriptors.dropFirst(offset).prefix(pageLimit - page.count)
            page.append(contentsOf: slice)
            offset += slice.count
            if offset < entry.descriptors.count || page.count == pageLimit {
                let next: String?
                if offset < entry.descriptors.count {
                    next = MacWorkspaceSourcePolicy.cursor(
                        listToken: listToken, scanID: scanID, workspaceIndex: workspaceIndex, offset: offset
                    )
                } else if workspaceIndex + 1 < ids.count {
                    next = MacWorkspaceSourcePolicy.cursor(
                        listToken: listToken, scanID: scanID, workspaceIndex: workspaceIndex + 1, offset: 0
                    )
                } else {
                    next = nil
                }
                return GlobalSourcePage(
                    sources: page, nextCursor: next, unavailableOwners: unavailableOwners.sorted()
                )
            }
            workspaceIndex += 1
            offset = 0
        }
        return GlobalSourcePage(sources: page, nextCursor: nil, unavailableOwners: unavailableOwners.sorted())
    }

    /// Re-acquires the workspace lease, proves the root was not rebound,
    /// verifies the exact anchored file revision before AND after extraction,
    /// and always releases the lease on success, failure or cancellation.
    func read(_ source: GlobalSourceDescriptor) async throws -> GlobalSourceSnapshot {
        guard source.providerID == id, source.kind == .workspaceFile,
              let workspaceID = source.workspaceID,
              let expectedRootToken = MacWorkspaceSourcePolicy.expectedRootToken(fromRevision: source.revision),
              MacWorkspaceSourcePolicy.isPermittedRelativePath(source.locator, maximumDepth: limits.maximumDepth),
              MacWorkspaceSourcePolicy.isSafeTitle(source.title) else {
            throw GlobalSourceJobError.unavailable
        }
        let lease = try await acquire(workspaceID)
        do {
            guard lease.workspaceID == workspaceID, lease.ownerID == source.ownerID else {
                throw GlobalSourceJobError.excluded
            }
            let rootIdentity = try MacWorkspaceRootIdentity.verify(lease.root)
            guard rootIdentity.token == expectedRootToken else {
                throw GlobalSourceJobError.sourceChanged
            }
            let snapshot = try await Self.runUtility { [limits, observer] in
                try Task.checkCancellation()
                let budget = MacWorkspaceExtractionBudget(seconds: limits.extractionSeconds)
                let anchored = try MacAnchoredFile.open(
                    rootIdentity: rootIdentity,
                    relativePath: source.locator,
                    maximumBytes: limits.maximumFileBytes
                )
                defer { anchored.close() }
                observer?.didReadFile?(workspaceID)

                let initialRevision = MacWorkspaceSourcePolicy.revision(
                    rootToken: rootIdentity.token, fingerprint: anchored.fingerprint
                )
                guard initialRevision == source.revision else { throw GlobalSourceJobError.sourceChanged }

                let data = try anchored.readAll(maximumBytes: limits.maximumFileBytes, budget: budget)
                let ext = anchored.url.pathExtension.lowercased()
                let extracted: String?
                if MacWorkspaceSourcePolicy.isPlainTextFile(anchored.url) {
                    extracted = MacWorkspaceTextExtractor.plainText(data, limits: limits)
                } else if ext == "pdf" {
                    #if canImport(PDFKit)
                    extracted = try MacWorkspaceTextExtractor.pdfText(data, limits: limits, budget: budget)
                    #else
                    extracted = nil
                    #endif
                } else if OfficeDocumentKind(url: anchored.url) != nil {
                    guard data.starts(with: [0x50, 0x4B]) else { throw GlobalSourceJobError.sourceChanged }
                    let digest = FloeDigest.sha256Hex(data)
                    try anchored.verifyStillAnchored()
                    extracted = try MacWorkspaceTextExtractor.officeText(
                        url: anchored.url, expectedSHA256: digest, limits: limits, budget: budget
                    )
                    try anchored.verifyStillAnchored()
                } else {
                    extracted = nil
                }
                try budget.check()
                try anchored.verifyStillAnchored()

                let after = try MacWorkspaceFileIO.fingerprint(
                    rootIdentity: rootIdentity,
                    relativePath: source.locator,
                    maximumBytes: limits.maximumFileBytes
                )
                guard MacWorkspaceSourcePolicy.revision(rootToken: rootIdentity.token, fingerprint: after)
                        == source.revision else {
                    throw GlobalSourceJobError.sourceChanged
                }

                var descriptor = source
                let body: String
                let truncated: Bool
                if let extracted, !extracted.isEmpty {
                    let safe = GlobalSourceTextPolicy.safeText(extracted)
                    let bounded = String(safe.prefix(limits.maximumSnapshotCharacters))
                    body = SecretRedactor.redact(bounded)
                    truncated = safe.count > limits.maximumSnapshotCharacters
                    descriptor.availability = .available
                } else {
                    // Scanned PDFs, images, media, archives, legacy Office and
                    // empty/undecodable files are searchable by title ONLY.
                    body = source.title
                    truncated = false
                    descriptor.availability = .needsTextExtraction
                }
                return GlobalSourceSnapshot(source: descriptor, text: body, truncated: truncated)
            }
            await lease.release()
            return snapshot
        } catch {
            await lease.release()
            throw error
        }
    }

    /// Re-checks native ownership, root binding, exact revision and container
    /// readability on every accessibility probe, matching the iOS provider.
    func isAccessible(_ source: GlobalSourceDescriptor) async -> Bool {
        guard source.providerID == id else { return false }
        return (try? await read(source)) != nil
    }

    /// Runs blocking Darwin/PDFKit/ZIPFoundation work on a utility thread rather
    /// than blocking Swift's cooperative executor, propagating cancellation.
    private static func runUtility<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        let task = Task.detached(priority: .utility, operation: work)
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }
}
