// FloeWorkspace — Move / delete tools.
// See docs/ARCHITECTURE_AGENT_WORKSPACE.md §6: moveFile and deleteFile.
// Both paths pass through WorkspacePathGuard; delete is limited to files
// and empty directories and carries the `deletesFiles` risk label.

import Foundation
import FloeCore
import FloeModels
import FloeTools

// MARK: - Shared Studio-aware move coordination

/// Implemented by the App's workspace coordinator so assistant `moveFile` and
/// the IDE share one binding and live-session migration path. Declared in
/// `FloeWorkspace` to keep the dependency direction App → Workspace.
@MainActor
public protocol WorkspaceMoveHandling: AnyObject {
    /// Canonical root currently open in this handler, if any.
    var workspaceMoveRoot: URL? { get }
    /// True for the app's shared workspace center; used as a tie-breaker when
    /// several windows have the same root open without an affected session.
    var prefersSharedWorkspaceMoves: Bool { get }
    /// Whether this handler owns live Studio sessions under `from`.
    func hasStudioSessions(under from: String) -> Bool
    /// Throws when a save is in flight or `to` collides with a live session.
    func ensureStudioMoveAllowed(from: String, to: String) throws
    /// Performs the guarded move plus durable binding and session migration.
    func performWorkspaceMove(from: String, to: String) throws
    /// Re-keys this handler's own live sessions after another handler moved.
    func relocateStudioSessionsAfterMove(from: String, to: String)
}

/// Process-local registry connecting `workspace.moveFile` to live App/IDE
/// centers and to durable Studio bindings when the owning workspace is closed.
@MainActor
public final class WorkspaceMoveBridge {
    public static let shared = WorkspaceMoveBridge()

    public typealias WorkspaceIDResolver = @MainActor (URL) async -> UUID?
    public typealias BindingMoveCommitter = @MainActor (UUID, URL, String, String) -> Void

    private struct Entry {
        let id: UUID
        weak var handler: (any WorkspaceMoveHandling)?
        var order: UInt64
    }

    private var entries: [String: [Entry]] = [:]
    private var sequence: UInt64 = 0
    private var resolver: WorkspaceIDResolver?
    private var committer: BindingMoveCommitter?

    public init() {}

    /// Installed by the App layer; resolves a closed workspace's identity and
    /// commits its path-keyed bindings after the guarded move succeeds.
    public func installAppHooks(
        resolveWorkspaceID: @escaping WorkspaceIDResolver,
        commitBindingMove: @escaping BindingMoveCommitter
    ) {
        resolver = resolveWorkspaceID
        committer = commitBindingMove
    }

    public func register(_ handler: any WorkspaceMoveHandling, id: UUID, rootURL: URL) {
        let key = Self.key(for: rootURL)
        var list = entries[key] ?? []
        list.removeAll { $0.id == id || $0.handler == nil }
        sequence &+= 1
        list.append(Entry(id: id, handler: handler, order: sequence))
        entries[key] = list
    }

    public func unregister(id: UUID) {
        for key in Array(entries.keys) {
            entries[key]?.removeAll { $0.id == id || $0.handler == nil }
            if entries[key]?.isEmpty == true { entries.removeValue(forKey: key) }
        }
    }

    /// Checks every live center sharing this root so a move from the IDE or
    /// the assistant never races a save in another window.
    public func ensureMoveAllowed(rootURL: URL, from: String, to: String) throws {
        for handler in liveHandlers(for: Self.key(for: rootURL)) {
            try handler.ensureStudioMoveAllowed(from: from, to: to)
        }
    }

    /// Re-keys sibling centers after one center committed the move.
    public func notifyDidMove(rootURL: URL, from: String, to: String, source: any WorkspaceMoveHandling) {
        for handler in liveHandlers(for: Self.key(for: rootURL)) where handler !== source {
            handler.relocateStudioSessionsAfterMove(from: from, to: to)
        }
    }

    /// Routes a local assistant move through the same coordinator as the IDE,
    /// or migrates closed-workspace bindings around the guarded move. Returns
    /// nil when no App handler/binding owns this root (pure headless use).
    public func performMove(
        from rawFrom: String,
        to rawTo: String,
        service: WorkspaceFileService,
        cancellation: CancellationToken
    ) async throws -> ToolExecutionOutput? {
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()
        let from = WorkspaceFileService.normalizedRelativePath(rawFrom)
        let to = WorkspaceFileService.normalizedRelativePath(rawTo)
        try WorkspaceFileService.validateStudioProjectMove(source: from, destination: to)
        guard !from.isEmpty, !to.isEmpty else {
            throw WorkspaceToolError.invalidArguments("The workspace root cannot be moved")
        }
        // Mounted folders never carry Studio bindings; keep their plain move.
        guard from.split(separator: "/").first != "Mounts",
              to.split(separator: "/").first != "Mounts" else { return nil }
        let root = service.guardResolver.rootURL
        let key = Self.key(for: root)
        if let handler = selectHandler(for: key, from: from) {
            return try performWithHandler(handler, service: service, from: from, to: to, cancellation: cancellation)
        }
        guard let workspaceID = await resolver?(root) else { return nil }
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()
        // A center may have opened this root while the store lookup awaited.
        if let handler = selectHandler(for: key, from: from) {
            return try performWithHandler(handler, service: service, from: from, to: to, cancellation: cancellation)
        }
        return try performClosedMove(
            workspaceID: workspaceID, root: root, service: service,
            from: from, to: to, cancellation: cancellation
        )
    }

    /// Synchronous locked commit so Swift 6 never sees lock/unlock in an
    /// asynchronous context; the store lookup above finishes before locking.
    private func performClosedMove(
        workspaceID: UUID,
        root: URL,
        service: WorkspaceFileService,
        from: String,
        to: String,
        cancellation: CancellationToken
    ) throws -> ToolExecutionOutput {
        try WorkspaceMutationLocks.lock(for: root).withLock {
            let target = try service.guardResolver.resolve(to)
            let relativePath = service.receiptPath(to, resolved: target)
            let sourcePath = service.receiptPath(from)
            try service.move(from, to: to, cancellation: cancellation)
            committer?(workspaceID, root, from, to)
            let summary = "moved=\(from) -> \(to)" + WorkspaceFileChangeEvidence.paths(
                relativePath, from: sourcePath, kind: Self.kind(of: target))
            return WorkspaceToolSupport.output(summary)
        }
    }

    private func performWithHandler(
        _ handler: any WorkspaceMoveHandling,
        service: WorkspaceFileService,
        from: String,
        to: String,
        cancellation: CancellationToken
    ) throws -> ToolExecutionOutput {
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()
        let sourcePath = service.receiptPath(from)
        try handler.performWorkspaceMove(from: from, to: to)
        let target = try? service.guardResolver.resolve(to)
        let relativePath = target.flatMap { service.receiptPath(to, resolved: $0) }
        let summary = "moved=\(from) -> \(to)" + WorkspaceFileChangeEvidence.paths(
            relativePath, from: sourcePath, kind: target.flatMap { Self.kind(of: $0) })
        return WorkspaceToolSupport.output(summary)
    }

    private func liveHandlers(for key: String) -> [any WorkspaceMoveHandling] {
        var list = entries[key] ?? []
        list.removeAll { $0.handler == nil }
        entries[key] = list.isEmpty ? nil : list
        return list.compactMap(\.handler).filter { Self.key(for: $0.workspaceMoveRoot) == key }
    }

    private func selectHandler(for key: String, from: String) -> (any WorkspaceMoveHandling)? {
        let candidates = liveHandlers(for: key)
        if let active = candidates.first(where: { $0.hasStudioSessions(under: from) }) { return active }
        return candidates.first(where: { $0.prefersSharedWorkspaceMoves }) ?? candidates.last
    }

    private static func key(for url: URL?) -> String {
        guard let url else { return "" }
        return url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func kind(of url: URL) -> String? {
        guard let type = try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType
        else { return nil }
        switch type {
        case .typeRegular: return "file"
        case .typeDirectory: return "directory"
        default: return nil
        }
    }
}

// MARK: - workspace.moveFile

/// Moves (or renames) a file or directory within the workspace.
public struct WorkspaceMoveFileTool: AgentTool {
    public struct Arguments: Decodable, Sendable {
        public var from: String
        public var to: String
        public var scope: String?

        public init(from: String, to: String, scope: String? = nil) {
            self.from = from
            self.to = to
            self.scope = scope
        }
    }

    public static let name = "workspace.moveFile"
    public static let toolDescription =
        "Move or rename a workspace file or directory. Both paths must stay inside the workspace; the destination must not already exist. Keep the extension on Studio project files (.floework, .floeeda, .floegis, .floemap, .floebuilding)."
    public static let parametersJSON = #"""
    {
      "type": "object",
      "properties": {
        "from": {"type": "string", "description": "Current workspace-relative path"},
        "to": {"type": "string", "description": "New workspace-relative path (must not exist)"}
      },
      "required": ["from", "to"],
      "additionalProperties": false
    }
    """#
    public static let riskLabels: Set<RiskLabel> = [.writesFiles]
    public static let isSideEffecting = true

    private let environment: WorkspaceToolEnvironment
    public init(environment: WorkspaceToolEnvironment) {
        self.environment = environment
    }

    public func validate(_ args: Arguments) throws {
        if args.from.trimmingCharacters(in: .whitespaces).isEmpty {
            throw WorkspaceToolError.invalidArguments("from must not be empty")
        }
        if args.to.trimmingCharacters(in: .whitespaces).isEmpty {
            throw WorkspaceToolError.invalidArguments("to must not be empty")
        }
        try WorkspaceFileService.validateStudioProjectMove(source: args.from, destination: args.to)
    }

    public func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        try Task.checkCancellation()
        try WorkspaceToolSupport.rejectHostScope(context.scope)
        if let scope = args.scope, scope != "local" {
            throw WorkspaceToolError.unsupportedScope(scope)
        }
        try context.authorizeWorkspacePath(args.from)
        try context.authorizeWorkspacePath(args.to)
        let fromRoute = try await environment.networkRoute(path: args.from, context: context)
        let toRoute = try await environment.networkRoute(path: args.to, context: context)
        if let fromRoute, let toRoute {
            guard fromRoute.mount.id == toRoute.mount.id else {
                throw NetworkWorkspaceError(code: .unsupported, stage: "move", retryable: false, safeDetail: "Moving between different network mounts is not supported; copy then delete explicitly.")
            }
            let metadata = try await fromRoute.adapter.metadata(path: fromRoute.relativePath)
            try await fromRoute.adapter.move(from: fromRoute.relativePath, to: toRoute.relativePath, expectedEntityTag: metadata.entityTag)
            let moved: NetworkWorkspaceFileMetadata?
            if metadata.entityTag?.isEmpty == false { moved = metadata }
            else { moved = try? await toRoute.adapter.metadata(path: toRoute.relativePath) }
            let paths = WorkspaceFileChangeEvidence.paths(WorkspaceFileChangeEvidence.networkPath(toRoute),
                from: WorkspaceFileChangeEvidence.networkPath(fromRoute), kind: moved.map { $0.isDirectory ? "directory" : "file" })
            return WorkspaceToolSupport.output("moved=\(args.from) -> \(args.to) network=true" + paths)
        } else if fromRoute != nil || toRoute != nil {
            throw NetworkWorkspaceError(code: .unsupported, stage: "move", retryable: false, safeDetail: "Moving between local and network storage is not supported; use copy then delete explicitly.")
        }
        let service = try environment.makeService(context: context)
        if let coordinated = try await WorkspaceMoveBridge.shared.performMove(
            from: args.from, to: args.to, service: service, cancellation: context.cancellation
        ) {
            return coordinated
        }
        return try service.managedFileOutput("moved=\(args.from) -> \(args.to)", from: args.from, path: args.to) {
            try service.move(args.from, to: args.to, cancellation: context.cancellation)
        }
    }
}

// MARK: - workspace.deleteFile

/// Deletes a file or directory.
public struct WorkspaceDeleteFileTool: AgentTool {
    public struct Arguments: Decodable, Sendable {
        public var path: String
        public var recursive: Bool?
        public var scope: String?

        public init(path: String, recursive: Bool? = nil, scope: String? = nil) {
            self.path = path
            self.recursive = recursive
            self.scope = scope
        }
    }

    public static let name = "workspace.deleteFile"
    public static let toolDescription =
        "Delete a workspace file or directory. Non-empty directories require recursive=true. This cannot be undone."
    public static let parametersJSON = #"""
    {
      "type": "object",
      "properties": {
        "path": {"type": "string", "description": "Workspace-relative path to delete"},
        "recursive": {"type": "boolean", "description": "Set true to remove a non-empty directory and its contents"}
      },
      "required": ["path"],
      "additionalProperties": false
    }
    """#
    public static let riskLabels: Set<RiskLabel> = [.writesFiles, .deletesFiles]
    public static let isSideEffecting = true

    private let environment: WorkspaceToolEnvironment
    public init(environment: WorkspaceToolEnvironment) {
        self.environment = environment
    }

    public func validate(_ args: Arguments) throws {
        if args.path.trimmingCharacters(in: .whitespaces).isEmpty {
            throw WorkspaceToolError.invalidArguments("path must not be empty")
        }
    }

    public func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        try WorkspaceToolSupport.rejectHostScope(context.scope)
        if let scope = args.scope, scope != "local" {
            throw WorkspaceToolError.unsupportedScope(scope)
        }
        try context.authorizeWorkspacePath(args.path)
        if let route = try await environment.networkRoute(path: args.path, context: context) {
            let metadata = try await route.adapter.metadata(path: route.relativePath)
            if metadata.isDirectory, args.recursive == true {
                throw NetworkWorkspaceError(code: .unsupported, stage: "delete", retryable: false, safeDetail: "Recursive network deletion is intentionally unsupported; delete children explicitly.")
            }
            try await route.adapter.delete(path: route.relativePath, expectedEntityTag: metadata.entityTag)
            let summary = "deleted=\(args.path) recursive=false network=true"
            // WebDAV accepts HTTP 202. Acknowledgment alone doesn't establish
            // that this path has disappeared. Optional readback cannot turn
            // an already accepted delete into a retryable mutation.
            if route.mount.transport == .webDAV {
                do {
                    _ = try await route.adapter.metadata(path: route.relativePath)
                    return WorkspaceToolSupport.output(summary + " paths={}")
                } catch let error as NetworkWorkspaceError where error.code == .notFound {
                    // The server confirms absence.
                } catch { return WorkspaceToolSupport.output(summary + " paths={}") }
            }
            return WorkspaceToolSupport.output(summary + WorkspaceFileChangeEvidence.paths(
                WorkspaceFileChangeEvidence.networkPath(route), kind: metadata.isDirectory ? "directory" : "file"))
        }
        let service = try environment.makeService(context: context)
        return try service.managedFileOutput("deleted=\(args.path) recursive=\(args.recursive ?? false)", path: args.path) {
            try service.delete(args.path, recursive: args.recursive ?? false, cancellation: context.cancellation)
        }
    }
}

// MARK: - workspace.copyFile

/// Copies a file or directory within the workspace.
public struct WorkspaceCopyFileTool: AgentTool {
    public struct Arguments: Decodable, Sendable {
        public var from: String
        public var to: String
        public var scope: String?

        public init(from: String, to: String, scope: String? = nil) {
            self.from = from
            self.to = to
            self.scope = scope
        }
    }

    public static let name = "workspace.copyFile"
    public static let toolDescription =
        "Copy a workspace file or directory to a new path. The destination must not already exist."
    public static let parametersJSON = #"""
    {
      "type": "object",
      "properties": {
        "from": {"type": "string", "description": "Current workspace-relative path"},
        "to": {"type": "string", "description": "New workspace-relative path (must not exist)"}
      },
      "required": ["from", "to"],
      "additionalProperties": false
    }
    """#
    public static let riskLabels: Set<RiskLabel> = [.writesFiles]
    public static let isSideEffecting = true

    private let environment: WorkspaceToolEnvironment
    public init(environment: WorkspaceToolEnvironment) {
        self.environment = environment
    }

    public func validate(_ args: Arguments) throws {
        if args.from.trimmingCharacters(in: .whitespaces).isEmpty {
            throw WorkspaceToolError.invalidArguments("from must not be empty")
        }
        if args.to.trimmingCharacters(in: .whitespaces).isEmpty {
            throw WorkspaceToolError.invalidArguments("to must not be empty")
        }
    }

    public func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        try WorkspaceToolSupport.rejectHostScope(context.scope)
        if let scope = args.scope, scope != "local" {
            throw WorkspaceToolError.unsupportedScope(scope)
        }
        try context.authorizeWorkspacePath(args.from)
        try context.authorizeWorkspacePath(args.to)
        let fromRoute = try await environment.networkRoute(path: args.from, context: context)
        let toRoute = try await environment.networkRoute(path: args.to, context: context)
        if let fromRoute, let toRoute {
            return try await copyNetwork(args, from: fromRoute, to: toRoute, context: context)
        } else if fromRoute != nil || toRoute != nil {
            throw NetworkWorkspaceError(code: .unsupported, stage: "copy", retryable: false, safeDetail: "Use workspace.readFile/writeFile for an explicit bounded local/network transfer.")
        }
        let service = try environment.makeService(context: context)
        return try service.managedFileOutput("copied=\(args.from) -> \(args.to)", from: args.from, path: args.to) {
            try service.copy(args.from, to: args.to, cancellation: context.cancellation)
        }
    }

    func copyNetwork(_ args: Arguments, from fromRoute: NetworkWorkspaceMountRegistry.Route,
                     to toRoute: NetworkWorkspaceMountRegistry.Route, context: ToolContext) async throws -> ToolExecutionOutput {
        guard fromRoute.mount.id == toRoute.mount.id else {
            throw NetworkWorkspaceError(code: .unsupported, stage: "copy", retryable: false, safeDetail: "Copying between different network mounts is not supported.")
        }
        let source = try await fromRoute.adapter.metadataForCopy(path: fromRoute.relativePath)
        guard !source.isDirectory else { throw WorkspaceToolError.isDirectory(args.from) }
        guard source.byteCount >= 0 else {
            throw WorkspaceToolError.invalidArguments("The source file has no confirmed byte length")
        }
        let limit = min(environment.maxReadBytes, environment.maxWriteBytes)
        guard source.byteCount <= limit else { throw WorkspaceToolError.tooLarge(limit: limit) }
        // A one-byte range on an empty resource verifies that the server has
        // no bytes. When the read budget itself is zero, the confirmed
        // empty length is checked again below without requesting a byte.
        let readLimit = min(environment.maxReadBytes, max(1, Int(source.byteCount)))
        let data = readLimit == 0 ? Data() : try await fromRoute.adapter.read(path: fromRoute.relativePath, offset: 0, limit: readLimit)
        guard data.count == source.byteCount else {
            throw WorkspaceToolError.invalidArguments("Incomplete source file; refresh it before copying")
        }
        if !data.isEmpty, source.entityTag?.isEmpty != false, source.modifiedAt == nil {
            let verified = try await fromRoute.adapter.read(path: fromRoute.relativePath, offset: 0, limit: readLimit)
            guard verified == data else { throw WorkspaceToolError.conflict(expected: "stable source file", actual: "source changed") }
        }
        let current = try await fromRoute.adapter.metadataForCopy(path: fromRoute.relativePath)
        guard current == source else { throw WorkspaceToolError.conflict(expected: "stable source file", actual: "source changed") }
        try context.cancellation.throwIfCancelled()
        try Task.checkCancellation()
        let copied = try await toRoute.adapter.write(path: toRoute.relativePath, data: data, expectedEntityTag: nil)
        guard !copied.isDirectory, copied.byteCount == data.count else {
            var output = WorkspaceToolSupport.output("Cannot confirm the completed copy. Inspect the destination before retrying.")
            output.outcomeUnknown = true
            return output
        }
        let summary = "copied=\(args.from) -> \(args.to) network=true"
        let paths = WorkspaceFileChangeEvidence.paths(WorkspaceFileChangeEvidence.networkPath(toRoute),
            from: WorkspaceFileChangeEvidence.networkPath(fromRoute), kind: "file", change: .saved)
        return WorkspaceToolSupport.output(summary + paths)
    }
}
