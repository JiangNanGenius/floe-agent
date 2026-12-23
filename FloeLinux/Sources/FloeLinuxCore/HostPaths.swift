// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Validated on-disk layout for one execution-mode state root. All checks are
/// fail-closed: nothing here chmods, creates parents, or follows symlinks to
/// "fix" a layout. The OS user is the trust boundary.
public struct FloeLinuxStateLayout: Sendable, Equatable {
    public let stateRoot: String
    public let workspace: String
    public let owner: String

    public static let journalName = "journal.jsonl"
    public static let leaseName = "owner.lock"
    public static let cancelRequestName = "cancel-request.json"
    public static let runsDirectoryName = "runs"

    public var journalPath: String { "\(stateRoot)/\(Self.journalName)" }
    public var leasePath: String { "\(stateRoot)/\(Self.leaseName)" }
    public var cancelRequestPath: String { "\(stateRoot)/\(Self.cancelRequestName)" }
    public var runsDirectoryPath: String { "\(stateRoot)/\(Self.runsDirectoryName)" }

    public func runArtifactsPath(runID: UUID) -> String {
        "\(runsDirectoryPath)/\(runID.uuidString)"
    }

    /// Create only the requested leaf. Never silently repair an existing root.
    public static func initialize(_ path: String) throws -> FloeLinuxStateLayout {
        guard !path.isEmpty, !path.utf8.contains(0) else { throw FloeLinuxHostError.usage("invalid state root") }
        let absolute = path.hasPrefix("/") ? path : FileManager.default.currentDirectoryPath + "/" + path
        if mkdir(normalizeLexical(absolute), 0o700) != 0 && errno != EEXIST {
            throw FloeLinuxHostError.invalidStateLayout("cannot create state root")
        }
        return try validateStateRootOnly(path)
    }

    /// Read-only validation for commands that only touch the state root
    /// (status/list/cancel/recover/results). Workspace and owner are left
    /// empty; those commands must not use them.
    public static func validateStateRootOnly(_ stateRoot: String) throws -> FloeLinuxStateLayout {
        let root = try validatedAbsoluteDirectory(
            stateRoot,
            label: "state root",
            requireOwner: true,
            requirePrivatePermissions: true
        )
        return FloeLinuxStateLayout(stateRoot: root, workspace: "", owner: "")
    }

    /// Validates the full ownership tuple and returns the resolved layout.
    public static func validate(
        stateRoot: String,
        workspace: String,
        owner: String
    ) throws -> FloeLinuxStateLayout {
        let ownerError = validateOwner(owner)
        if let ownerError { throw FloeLinuxHostError.invalidStateLayout(ownerError) }

        let root = try validatedAbsoluteDirectory(stateRoot, label: "state root", requireOwner: true, requirePrivatePermissions: true)
        let space = try validatedAbsoluteDirectory(workspace, label: "workspace", requireOwner: true, requirePrivatePermissions: false)
        // Resolve intermediate aliases as well. A workspace reached via a
        // symlinked parent must not include private history or captured output.
        let realRoot = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        let realSpace = URL(fileURLWithPath: space).resolvingSymlinksInPath().path
        if isPath(root, nestedInside: space) || isPath(space, nestedInside: root)
            || isPath(realRoot, nestedInside: realSpace) || isPath(realSpace, nestedInside: realRoot) {
            throw FloeLinuxHostError.invalidStateLayout("state root and workspace must not be nested inside each other")
        }
        return FloeLinuxStateLayout(stateRoot: root, workspace: space, owner: owner)
    }

    static func validateOwner(_ owner: String) -> String? {
        if owner.isEmpty { return "owner must not be empty" }
        if owner.count > 64 { return "owner must be at most 64 characters" }
        if owner.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            return "owner must not contain control characters"
        }
        return nil
    }

    /// Absolute, existing, directory checks. With `requirePrivatePermissions`
    /// the directory must be owned by the euid and have exactly 0700 bits;
    /// otherwise it only needs to be an euid-owned directory (workspace data
    /// keeps its own permissions, but must not be a symlink root).
    static func validatedAbsoluteDirectory(
        _ raw: String,
        label: String,
        requireOwner: Bool,
        requirePrivatePermissions: Bool
    ) throws -> String {
        var path = raw
        if path.isEmpty { throw FloeLinuxHostError.invalidStateLayout("\(label) path must not be empty") }
        if !path.hasPrefix("/") {
            let cwd = FileManager.default.currentDirectoryPath
            path = cwd + "/" + path
        }
        // Normalize "." and ".." segments lexically without touching the disk.
        let normalized = normalizeLexical(path)
        guard let info = FloePOSIX.lstatPath(normalized) else {
            throw FloeLinuxHostError.invalidStateLayout("\(label) '\(normalized)' does not exist")
        }
        if info.isSymbolicLink {
            throw FloeLinuxHostError.invalidStateLayout("\(label) '\(normalized)' must not be a symbolic link")
        }
        guard info.isDirectory else {
            throw FloeLinuxHostError.invalidStateLayout("\(label) '\(normalized)' is not a directory")
        }
        if requireOwner, info.uid != FloePOSIX.effectiveUID {
            throw FloeLinuxHostError.invalidStateLayout("\(label) '\(normalized)' must be owned by the current user")
        }
        if requirePrivatePermissions {
            guard let bits = FloePOSIX.permissionBits(normalized), bits == 0o700 else {
                throw FloeLinuxHostError.invalidStateLayout("\(label) '\(normalized)' must have exactly 0700 permissions")
            }
        }
        return normalized
    }

    /// Lexical normalization of an absolute path: collapses `.`/`..` without
    /// resolving symlinks, keeping the path inside its literal hierarchy.
    static func normalizeLexical(_ path: String) -> String {
        var parts: [String] = []
        for segment in path.split(separator: "/", omittingEmptySubsequences: true) {
            if segment == "." { continue }
            if segment == ".." {
                if !parts.isEmpty { parts.removeLast() }
                continue
            }
            parts.append(String(segment))
        }
        return "/" + parts.joined(separator: "/")
    }

    static func isPath(_ path: String, nestedInside other: String) -> Bool {
        let p = normalizeLexical(path)
        let o = normalizeLexical(other)
        if p == o || o == "/" { return true }
        return p.hasPrefix(o + "/")
    }
}

/// Owner identity for one host process.
public struct FloeLinuxHostIdentity: Sendable, Equatable {
    public let owner: String
    public let pid: Int32
    public let bootTime: Date

    public init(owner: String, pid: Int32 = getpid(), bootTime: Date = Date()) {
        self.owner = owner
        self.pid = pid
        self.bootTime = bootTime
    }
}
