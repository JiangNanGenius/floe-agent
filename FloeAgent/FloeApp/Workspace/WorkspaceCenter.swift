// FloeApp — Workspace coordinator (UI-facing seam for workspaces).
//
// SPDX-License-Identifier: MPL-2.0
//
// See docs/ARCHITECTURE_AGENT_WORKSPACE.md §3/§4: the single UI entry point
// for workspace CRUD, security-scoped bookmark resolution (resolve + stale
// refresh + touchLastOpened, same pattern as FilesCenter), the per-root
// WorkspaceFileService, recent files, inspector state persistence, and the
// optional FLOE.md agent instruction file (read through the guard, ≤16 KiB,
// never persisted). The agent tool root provider registered in T04 is
// rebound to the currently opened workspace root.

#if canImport(SwiftUI) && canImport(UIKit)
import Darwin
import Foundation
import SwiftUI
import FloeCore
import FloeModels
import FloePersistence
import FloeWorkspace
import FloeExecution
import FloeSync
import FloeDeviceSync

/// Coordinates workspaces for the UI layer. Views bind only to this center,
/// never to WorkspaceStore or WorkspaceFileService directly.
@MainActor
final class WorkspaceCenter: ObservableObject {

    private struct RemoteDirectoryResponse: Decodable {
        struct Entry: Decodable {
            let name: String
            let directory: Bool
            let bytes: Int64
        }
        let entries: [Entry]
    }

    private struct RemoteFileResponse: Decodable {
        let dataBase64: String

        private enum CodingKeys: String, CodingKey {
            case dataBase64 = "data_base64"
        }
    }

    struct WorkspaceMount: Codable, Hashable, Identifiable, Sendable {
        var id: String { name }
        var name: String
        var bookmark: Data
        var addedAt: Date
    }

    struct CloudWorkspaceLink: Codable, Hashable, Identifiable, Sendable {
        var id: UUID
        var name: String
        var hostID: UUID
        var remotePath: String
        var daemonPort: Int
        var createdAt: Date
        /// Nil preserves old records and means "external, never delete".
        var cleanupOnConversationDelete: Bool?
    }

    struct TaskRootLease: Sendable {
        let url: URL
        let release: @Sendable () -> Void
    }

    /// All persisted workspaces in deterministic name order.
    @Published private(set) var workspaces: [WorkspaceRecord] = []
    /// Canonical v8 ownership, used by the sidebar tree. One conversation
    /// appears under exactly one project or under Chats.
    @Published private(set) var conversationWorkspaceIDs: [UUID: UUID] = [:]
    /// The currently opened workspace, if any.
    @Published private(set) var currentWorkspace: WorkspaceRecord?
    /// Recent files of the current workspace (most recent first).
    @Published private(set) var recentFiles: [RecentFile] = []
    /// Body of the current workspace's FLOE.md, when present and readable.
    @Published private(set) var instructionsBody: String?
    /// Honest error surface for the last failed workspace action.
    @Published var actionError: String?
    /// A save conflict surfaced by the text editor (file changed on disk).
    @Published var conflict: WorkspaceFileConflict?
    /// Active virtual folders currently reachable as `Mounts/<name>`.
    @Published private(set) var activeMountNames: [String] = []
    /// Cloud workspace markers currently linked into the private workspace.
    @Published private(set) var cloudWorkspaceLinks: [CloudWorkspaceLink] = []
    /// SMB/WebDAV roots available below `Network/<name>`.
    @Published private(set) var networkWorkspaceMounts: [NetworkWorkspaceMount] = []

    /// A write conflict on a workspace file: the editor's base snapshot no
    /// longer matches the on-disk mtime/sha256. Identifiable so it can drive
    /// `.alert(item:)`.
    struct WorkspaceFileConflict: Identifiable, Sendable {
        let id = UUID()
        let relativePath: String
        let detail: String
    }

    let environment: AppEnvironment
    private let store: SQLiteWorkspaceStore
    /// Settings browsing owns its own security scopes and never rebinds the
    /// active conversation's legacy tool root or process-wide mount registry.
    private let publishesSharedState: Bool
    var studioSessions: [String: StudioProjectSession] = [:]
    /// Fences in-flight Studio saves when their session retires or the
    /// workspace closes, so a late commit cannot write into a replacement.
    let studioWriteGate = StudioWriteGate()
    let moveHandlerID = UUID()
    private let networkRegistry: NetworkWorkspaceMountRegistry

    /// File service for the current workspace root, built on open.
    private(set) var fileService: WorkspaceFileService?
    /// Resolved root URL of the current workspace (security-scoped access
    /// stays started while the workspace is open).
    private(set) var currentRootURL: URL?
    private var currentRootUsesSecurityScope = false
    private var currentMountScopeURLs: [URL] = []
    /// Invalidates completions from older asynchronous open requests. SwiftUI
    /// pickers can change selection again while bookmark refresh is awaiting.
    private var openGeneration: UInt64 = 0
    /// Makes “add to context” idempotent across rapid taps and SwiftUI task
    /// re-entry. Durable attachment metadata provides the relaunch check.
    private var contextAttachmentKeysInFlight: Set<String> = []
    /// Diagnostics for task-root drift: remembers the root path each
    /// conversation resolved to earlier in this process so a later run
    /// resolving somewhere else is visible in the logs.
    private var resolvedTaskRootPaths: [UUID: String] = [:]
    private let logger = FloeLogger(category: .app)

    /// Maximum size of the agent instruction file body (16 KiB).
    static let instructionsMaxBytes = 16 * 1024
    /// Conventional agent instruction file name (see ARCHITECTURE §7.3).
    static let instructionsFileName = "FLOE.md"
    private static let mountsDirectoryName = "WorkspaceMounts"
    private static let cloudLinksFileName = ".floe-cloud-workspaces.json"
    private static let networkMountsDirectoryName = "NetworkWorkspaceMounts"

    init(environment: AppEnvironment, publishesSharedState: Bool = true) {
        self.publishesSharedState = publishesSharedState
        self.networkRegistry = publishesSharedState ? .shared : NetworkWorkspaceMountRegistry()
        self.environment = environment
        self.store = SQLiteWorkspaceStore(database: environment.database)
        let store = self.store
        WorkspaceMoveBridge.shared.installAppHooks(
            resolveWorkspaceID: { root in
                await Self.workspaceID(forRoot: root, store: store)
            },
            commitBindingMove: { workspaceID, root, from, to in
                WorkspaceProfessionalProject.moved(from: from, to: to, workspaceID: workspaceID, root: root)
            }
        )
    }

    deinit {
        let handlerID = moveHandlerID
        Task { @MainActor in WorkspaceMoveBridge.shared.unregister(id: handlerID) }
        // An isolated settings browser may be dismissed with a document still
        // open. Balance only its own scopes; the conversation owns registries.
        if !publishesSharedState {
            if currentRootUsesSecurityScope { currentRootURL?.stopAccessingSecurityScopedResource() }
            currentMountScopeURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        }
    }

    // MARK: - Listing & creation

    /// Reloads the workspace list from the store.
    func reload() async {
        do {
            let index = try await store.workspaceIndex()
            workspaces = index.records
            conversationWorkspaceIDs = index.owners
            actionError = nil
        } catch is CancellationError {
            // SwiftUI cancels view-bound reload tasks during navigation. That
            // is an expected lifecycle event, not a workspace failure modal.
        } catch {
            actionError = error.localizedDescription
        }
    }

    var projectWorkspaces: [WorkspaceRecord] {
        workspaces.filter { $0.kind == .project }
    }

    func workspaceID(for conversationID: UUID) -> UUID? {
        conversationWorkspaceIDs[conversationID]
    }

    /// Only external projects belong in the composer project picker. A task's
    /// app-owned private workspace has an intentionally empty bookmark and
    /// must never be opened through the security-scoped project path.
    func projectWorkspaceID(for conversationID: UUID) -> UUID? {
        guard let id = conversationWorkspaceIDs[conversationID],
              workspaces.first(where: { $0.id == id })?.kind == .project else {
            return nil
        }
        return id
    }

    func readProjectWorkspaceID(for conversationID: UUID) async throws -> UUID? {
        guard let workspace = try await store.ownedWorkspace(conversationID: conversationID),
              workspace.kind == .project else { return nil }
        return workspace.id
    }

    /// Ensures a Drawing Assistant review conversation has a canonical
    /// execution workspace BEFORE its first run. `RunLaunchStore` is
    /// fail-closed for an existing conversation without an ownership row —
    /// exactly the staged-Canvas failure primary CUA observed on send
    /// ("Conversation has no canonical workspace"). This reuses the same
    /// services as normal task creation:
    ///
    /// * A review opened from a workspace document links the conversation to
    ///   that workspace.
    /// * A staged Canvas draft gets the conversation's own app-owned
    ///   private-task workspace (the canvas agent's rule), never a project's
    ///   workspace and never the first workspace in the list.
    ///
    /// Existing ownership is authoritative and never replaced; a conflicting
    /// requested workspace is refused exactly like the launch store would.
    @discardableResult
    func ensureReviewConversationWorkspace(
        conversationID: UUID,
        workspaceID: UUID?,
        title: String
    ) async throws -> UUID {
        let resolved = try await Self.ensureReviewConversationWorkspace(
            conversationID: conversationID,
            workspaceID: workspaceID,
            title: title,
            store: store
        )
        await reload()
        return resolved
    }

    /// Store-injected variant of `ensureReviewConversationWorkspace` so the
    /// launch-initialization contract is testable without the app-lifetime
    /// environment graph.
    nonisolated static func ensureReviewConversationWorkspace(
        conversationID: UUID,
        workspaceID: UUID?,
        title: String,
        store: any WorkspaceStore
    ) async throws -> UUID {
        if let existing = try await store.workspaceID(conversationID: conversationID) {
            if let workspaceID, workspaceID != existing {
                throw FloeError.validationFailed(String(
                    localized: "engineering.review.workspaceChanged"))
            }
            return existing
        }
        guard let workspaceID else {
            // No workspace in scope (Canvas staged draft): the conversation
            // owns an app-owned private-task execution workspace, exactly
            // like a new chat or the canvas agent. The staged CAD identity
            // itself stays the durable canvas draft binding; this workspace
            // is only the run's task root.
            let workspace = try await store.ensureWorkspace(
                conversationID: conversationID,
                title: title
            )
            return workspace.id
        }
        guard try await store.workspace(id: workspaceID) != nil else {
            throw FloeError.notFound("workspace \(workspaceID.uuidString)")
        }
        try await store.linkConversation(
            workspaceID: workspaceID,
            conversationID: conversationID
        )
        return workspaceID
    }

    /// Creates a workspace from a picked directory URL (security-scoped).
    /// The URL is bookmarked immediately; only the bookmark enters the
    /// database — never file contents or secrets.
    @discardableResult
    func addWorkspace(fromDirectory url: URL, name: String?) async throws -> WorkspaceRecord {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }

        let bookmark = try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let record = WorkspaceRecord(
            name: (name?.isEmpty == false ? name : nil) ?? url.lastPathComponent,
            rootBookmark: bookmark
        )
        try await store.saveWorkspace(record)
        await reload()
        return record
    }

    /// Persists durable access to an external directory picked for a template
    /// environment, reusing the WorkspaceRecord/security-scoped bookmark
    /// mechanism `addWorkspace` already establishes for Files workspaces. The
    /// fileImporter's scope only lives for the submit call; the bookmark is
    /// what lets a relaunched process resolve the folder and start
    /// security-scoped access again.
    ///
    /// Idempotent by canonical folder: a project record whose bookmark
    /// already resolves to this directory keeps its id, name, target and
    /// conversation ownership (only a stale bookmark is refreshed in place),
    /// and no duplicate record is created. The folder itself is never copied,
    /// moved or modified.
    @discardableResult
    func ensureWorkspaceRecord(forDirectory url: URL, name: String? = nil) async throws -> WorkspaceRecord {
        let record = try await Self.ensureWorkspaceRecord(
            forDirectory: url,
            name: name,
            store: store
        )
        await reload()
        return record
    }

    /// Store-injected variant of `ensureWorkspaceRecord(forDirectory:name:)`
    /// so the durable-access contract is testable without the app-lifetime
    /// environment graph. Matching goes through the resolved bookmark, not
    /// the raw path string: a picker can return a different spelling of a
    /// folder an existing project record already owns, and a duplicate record
    /// would split that folder's ownership.
    nonisolated static func ensureWorkspaceRecord(
        forDirectory url: URL,
        name: String?,
        store: any WorkspaceStore
    ) async throws -> WorkspaceRecord {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let canonical = canonicalWorkspacePath(url)

        for existing in try await store.workspaces() {
            guard existing.kind == .project else { continue }
            var isStale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: existing.rootBookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else { continue }
            guard canonicalWorkspacePath(resolved) == canonical else { continue }
            guard isStale,
                  let refreshed = try? resolved.bookmarkData(
                      options: [],
                      includingResourceValuesForKeys: nil,
                      relativeTo: nil
                  ) else { return existing }
            var updated = existing
            updated.rootBookmark = refreshed
            updated.updatedAt = Date()
            try await store.saveWorkspace(updated)
            return updated
        }

        let bookmark = try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        let record = WorkspaceRecord(
            name: (name?.isEmpty == false ? name : nil) ?? url.lastPathComponent,
            rootBookmark: bookmark
        )
        try await store.saveWorkspace(record)
        return record
    }

    /// Deletes a workspace record. User-selected project directories are never
    /// touched; app-owned private task directories are removed with the record.
    func deleteWorkspace(id: UUID) async throws {
        let deleting = try await store.workspace(id: id)
        // Validate the cleanup target before removing its database record.
        // Other app-owned workspaces can share the privateTask storage kind
        // but do not belong to PrivateTasks and must never be deleted here.
        if let deleting, deleting.kind == .privateTask,
           let relative = deleting.internalRelativePath {
            _ = try privateWorkspaceDirectory(relative: relative)
        }
        if deleting?.kind == .privateTask, !(try await store.conversations(workspaceID: id)).isEmpty {
            throw FloeError.validationFailed(FloeL10n.l("workspace.workspace_center.delete_or_move_out_the_tasks"))
        }
        if currentWorkspace?.id == id {
            closeCurrentWorkspace()
        }
        try await environment.intelligenceStore.preserveMemoriesBeforeWorkspaceDeletion(
            workspaceID: id,
            ownerLabel: deleting?.name ?? FloeL10n.l("workspace.workspace_center.deleted_workspaces")
        )
        try await store.deleteWorkspace(id: id)
        if UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey) {
            environment.proactiveAssistant.projectRemoved(id)
        }
        if let deleting, deleting.kind == .privateTask {
            try removePrivateWorkspaceDirectory(deleting)
        }
        try removeWorkspaceMountRecords(id: id)
        try await SQLiteWorkspaceStore(database: environment.database).finishLocalCleanup(workspaceID: id)
        await environment.credentialVault.drainDeletionQueue()
        await reload()
    }

    /// Called on launch and after task deletion. Pending rows survive failure;
    /// ownership is checked again so replay never removes an active workspace.
    func retryPendingLocalCleanup() async -> [UUID: String] {
        var failures: [UUID: String] = [:]
        let cleanupStore = SQLiteWorkspaceStore(database: environment.database)
        do {
            for pending in try await cleanupStore.pendingLocalCleanup() {
                do {
                    guard try await store.conversations(workspaceID: pending.workspaceID).isEmpty else { continue }
                    let records = try await store.workspaces()
                    guard !records.contains(where: {
                        $0.id != pending.workspaceID && $0.internalRelativePath == pending.relativePath
                    }) else { continue }
                    if let record = try await store.workspace(id: pending.workspaceID) {
                        guard record.kind == .privateTask,
                              record.internalRelativePath == pending.relativePath else {
                            throw FloeError.validationFailed("Workspace cleanup ownership changed")
                        }
                        try await deleteWorkspace(id: pending.workspaceID)
                    } else {
                        try removePrivateWorkspaceDirectory(relative: pending.relativePath)
                        try removeWorkspaceMountRecords(id: pending.workspaceID)
                        try await cleanupStore.finishLocalCleanup(workspaceID: pending.workspaceID)
                    }
                } catch { failures[pending.workspaceID] = error.localizedDescription }
            }
        } catch { actionError = error.localizedDescription }
        if !failures.isEmpty { actionError = FloeL10n.l("workspace.workspace_center.some_task_files_are_not_cleaned") }
        return failures
    }

    private func removeWorkspaceMountRecords(id: UUID) throws {
        for url in [try mountsStoreURL(workspaceID: id), try networkMountsStoreURL(workspaceID: id)] {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    private func removePrivateWorkspaceDirectory(_ record: WorkspaceRecord) throws {
        guard record.kind == .privateTask, let relative = record.internalRelativePath else { return }
        try removePrivateWorkspaceDirectory(relative: relative)
    }

    private func removePrivateWorkspaceDirectory(relative: String) throws {
        let target = try privateWorkspaceDirectory(relative: relative)
        if FileManager.default.fileExists(atPath: target.path) {
            try FileManager.default.removeItem(at: target)
        }
    }

    private func privateWorkspaceDirectory(relative: String) throws -> URL {
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard components.count == 2, components[0] == "PrivateTasks", UUID(uuidString: String(components[1])) != nil else {
            throw FloeError.validationFailed("Invalid private workspace path")
        }
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        )
        let managedRoot = support.appendingPathComponent("FloeAgent", isDirectory: true)
            .resolvingSymlinksInPath().appendingPathComponent("PrivateTasks", isDirectory: true).standardizedFileURL
        // Foundation can spell the system data directory as /var or
        // /private/var. Check each owned leaf without following links.
        func isDirectoryOrMissing(_ url: URL) -> Bool {
            var entry = stat()
            if lstat(url.path, &entry) == 0 { return entry.st_mode & S_IFMT == S_IFDIR }
            return errno == ENOENT
        }
        guard isDirectoryOrMissing(managedRoot) else {
            throw FloeError.validationFailed("Invalid private workspace root")
        }
        let target = managedRoot.appendingPathComponent(String(components[1]), isDirectory: true)
        guard isDirectoryOrMissing(target) else {
            throw FloeError.validationFailed("Invalid private workspace path")
        }
        return target
    }

    // MARK: - Opening

    /// Opens a workspace: resolves its security-scoped bookmark (refreshing
    /// it when stale), touches last-opened, loads recent files and FLOE.md,
    /// and points the T04 agent tool root provider at the resolved root.
    func openWorkspace(id: UUID) async throws {
        openGeneration &+= 1
        let generation = openGeneration
        guard let record = try await store.workspace(id: id) else {
            throw FloeError.notFound("workspace \(id.uuidString)")
        }
        guard generation == openGeneration else { return }
        let url = try await resolveRoot(record)
        guard generation == openGeneration else { return }
        // Explicitly selected local projects can live inside this app's own
        // sandbox container, where security-scope start returns false. Only
        // verified app-owned paths skip the external scope requirement.
        let appOwned = Self.isAppOwnedWorkspacePath(Self.canonicalWorkspacePath(url))
        let scoped = !appOwned && url.startAccessingSecurityScopedResource()
        guard scoped || appOwned else {
            throw FloeError.validationFailed("Workspace folder is not accessible")
        }
        guard generation == openGeneration else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return
        }

        do { try await FloePlatformServices.shared.prepareWorkspaceEnvironment(root: url) }
        catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            throw error
        }
        guard generation == openGeneration else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return
        }

        // Stop accessing the previously opened root before switching.
        await flushStudioSessions()
        guard generation == openGeneration else {
            if scoped { url.stopAccessingSecurityScopedResource() }
            return
        }
        closeCurrentWorkspace(invalidatePendingOpen: false)

        currentRootURL = url
        currentRootUsesSecurityScope = scoped
        let mounts = try activateMounts(for: record, rootURL: url)
        await activateNetworkMounts(for: record, rootURL: url)
        guard generation == openGeneration else { return }
        fileService = makeFileService(rootURL: url, mounts: mounts)
        var opened = record
        opened.lastOpenedAt = Date()
        currentWorkspace = opened
        WorkspaceMoveBridge.shared.register(self, id: moveHandlerID, rootURL: url)
        if publishesSharedState { Self.sharedRootOverride = url }

        try await store.touchLastOpened(id: id)
        guard generation == openGeneration else { return }
        await reloadRecentFiles()
        guard generation == openGeneration else { return }
        await loadInstructions()
    }

    /// Closes the current workspace and releases its security scope.
    func closeCurrentWorkspace() {
        closeCurrentWorkspace(invalidatePendingOpen: true)
    }

    private func closeCurrentWorkspace(invalidatePendingOpen: Bool) {
        if invalidatePendingOpen { openGeneration &+= 1 }
        WorkspaceMoveBridge.shared.unregister(id: moveHandlerID)
        studioWriteGate.invalidateAll()
        if currentRootUsesSecurityScope, let url = currentRootURL {
            url.stopAccessingSecurityScopedResource()
        }
        if let root = currentRootURL {
            if publishesSharedState { WorkspaceMountRegistry.shared.unregister(rootURL: root) }
            Task { [networkRegistry] in await networkRegistry.unregister(rootURL: root) }
        }
        currentMountScopeURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        currentMountScopeURLs = []
        activeMountNames = []
        cloudWorkspaceLinks = []
        networkWorkspaceMounts = []
        currentRootUsesSecurityScope = false
        currentRootURL = nil
        for session in studioSessions.values { session.retire() }
        studioSessions.removeAll()
        fileService = nil
        currentWorkspace = nil
        recentFiles = []
        instructionsBody = nil
        if publishesSharedState { Self.sharedRootOverride = nil }
    }

    /// Resolves a workspace root bookmark, refreshing it in the store when
    /// stale (same pattern as FilesCenter.resolveURL).
    private func resolveRoot(_ record: WorkspaceRecord) async throws -> URL {
        var isStale = false
        let url = try URL(
            resolvingBookmarkData: record.rootBookmark,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
        if isStale {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            if let refreshed = try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                var updated = record
                updated.rootBookmark = refreshed
                updated.updatedAt = Date()
                try await store.saveWorkspace(updated)
            }
        }
        return url
    }

    /// Read-only background source lease. Does not rebind a conversation, register
    /// mounts, create a missing directory or change the visible workspace.
    func acquireMemorySourceRoot(_ record: WorkspaceRecord) async throws -> GlobalWorkspaceReadLease {
        let root: URL
        let scoped: Bool
        if record.kind == .privateTask {
            guard let relative = record.internalRelativePath else { throw FloeError.notFound("Workspace root") }
            root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: false).appendingPathComponent("FloeAgent", isDirectory: true).appendingPathComponent(relative, isDirectory: true)
            scoped = false
        } else {
            root = try await resolveRoot(record)
            let appOwned = Self.isAppOwnedWorkspacePath(Self.canonicalWorkspacePath(root))
            scoped = !appOwned && root.startAccessingSecurityScopedResource()
            guard scoped || appOwned else { throw FloeError.unauthorized }
        }
        var directory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &directory), directory.boolValue else {
            if scoped { root.stopAccessingSecurityScopedResource() }
            throw FloeError.notFound("Workspace root")
        }
        return GlobalWorkspaceReadLease(workspaceID: record.id, ownerID: record.id.uuidString, root: root,
            release: { if scoped { root.stopAccessingSecurityScopedResource() } })
    }

    /// Holds only the original workspace root/security scope. Document writes
    /// must separately validate ownership and their exact file identity; this
    /// lease deliberately does not register or unregister shared mounts.
    func acquireDocumentRootOnly(_ record: WorkspaceRecord, ownerConversationID: UUID? = nil) async throws -> TaskRootLease {
        if record.kind == .privateTask, record.internalRelativePath == nil {
            guard let ownerConversationID, try await store.workspaceID(conversationID: ownerConversationID) == record.id else {
                throw FloeError.unauthorized
            }
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: false)
            let root = support.appendingPathComponent("FloeAgent/PrivateTasks", isDirectory: true)
                .appendingPathComponent(ownerConversationID.uuidString, isDirectory: true)
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                throw FloeError.notFound("Workspace root")
            }
            return TaskRootLease(url: root, release: {})
        }
        let rootLease = try await acquireMemorySourceRoot(record)
        return TaskRootLease(url: rootLease.root, release: { Task { await rootLease.release() } })
    }

    /// The local binding is resolved independently of the visible file tree.
    /// A sender or receiver can never choose a root supplied by the network.
    func acquireDeviceWorkspaceRoot(conversationID: UUID, receiving: Bool) async throws -> DeviceWorkspaceRoot {
        let record = try await deviceWorkspaceRecord(conversationID: conversationID, receiving: receiving)
        let lease: TaskRootLease
        if record.kind == .privateTask {
            let relative = record.internalRelativePath ?? "PrivateTasks/\(conversationID.uuidString)"
            let components = relative.split(separator: "/", omittingEmptySubsequences: false)
            guard components.count == 2, components[0] == "PrivateTasks",
                  UUID(uuidString: String(components[1])) == conversationID else {
                throw DeviceHistorySyncError.unavailable
            }
            let support = URL.applicationSupportDirectory.appending(path: "FloeAgent", directoryHint: .isDirectory)
                .resolvingSymlinksInPath()
            let root = support.appending(path: relative, directoryHint: .isDirectory)
            guard root.resolvingSymlinksInPath().path == root.path else { throw DeviceHistorySyncError.unavailable }
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            guard root.resolvingSymlinksInPath().path == root.path else { throw DeviceHistorySyncError.unavailable }
            lease = TaskRootLease(url: root, release: {})
        } else {
            lease = try await acquireDocumentRootOnly(record, ownerConversationID: conversationID)
        }
        do {
            let root = lease.url.resolvingSymlinksInPath()
            guard let identity = DesignFreezeRegistry.fileIdentity(of: root) else { throw DeviceHistorySyncError.unavailable }
            let checked = try await deviceWorkspaceRecord(conversationID: conversationID, receiving: receiving)
            guard record.id == checked.id, record.kind == checked.kind,
                  record.internalRelativePath == checked.internalRelativePath else {
                throw DeviceHistorySyncError.notShared
            }
            if record.kind == .project && record.rootBookmark != checked.rootBookmark {
                let refreshed = try await acquireDocumentRootOnly(checked, ownerConversationID: conversationID)
                defer { refreshed.release() }
                guard refreshed.url.resolvingSymlinksInPath() == root else { throw DeviceHistorySyncError.notShared }
            }
            let scope = FloeDigest.sha256Hex(Data("\(checked.id)\0\(root.path)\0\(identity.device):\(identity.inode)".utf8))
            return DeviceWorkspaceRoot(scope: scope, url: root, guardCurrent: { [weak self] in
                guard let self else { throw DeviceHistorySyncError.unavailable }
                let current = try await self.deviceWorkspaceRecord(conversationID: conversationID, receiving: receiving)
                guard current.id == checked.id, current.kind == checked.kind,
                      current.internalRelativePath == checked.internalRelativePath,
                      current.rootBookmark == checked.rootBookmark,
                      let pinned = DesignFreezeRegistry.fileIdentity(of: root),
                      pinned.device == identity.device, pinned.inode == identity.inode else {
                    throw DeviceHistorySyncError.notShared
                }
            }, mutate: { url, operation in
                let lock = ManagedFileMutationLock.shared
                lock.lock()
                defer { lock.unlock() }
                guard DesignFreezeRegistry.shared.protection(for: url) == nil else { throw DeviceHistorySyncError.busy }
                try operation()
            }, release: lease.release)
        } catch {
            lease.release()
            throw error
        }
    }

    private func deviceWorkspaceRecord(conversationID: UUID, receiving: Bool) async throws -> WorkspaceRecord {
        guard let conversation = try await environment.conversationStore.conversation(id: conversationID),
              conversation.isVisibleInOrdinaryList,
              let record = try await store.ownedWorkspace(conversationID: conversationID),
              record.activeTarget == .local else { throw DeviceHistorySyncError.unavailable }
        if receiving {
            let owners = try await store.conversations(workspaceID: record.id)
            guard !environment.conversationCenter.deviceWorkspaceIsBusy(conversations: Set(owners)) else {
                throw DeviceHistorySyncError.busy
            }
        }
        return record
    }

    func deviceWorkspaceDidImport(conversationID: UUID) async {
        guard let workspaceID = try? await store.workspaceID(conversationID: conversationID) else { return }
        await reload()
        NotificationCenter.default.post(name: .floeWorkspaceFilesDidSync, object: workspaceID)
    }

    /// Acquires the root belonging to a specific task. Private chats receive
    /// an app-owned directory; projects receive their security-scoped root.
    /// The caller must release the lease when the run becomes terminal.
    func acquireTaskRoot(_ record: WorkspaceRecord, conversationID: UUID) async throws -> TaskRootLease {
        if record.kind == .privateTask {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory,
                in: .userDomainMask,
                appropriateFor: nil,
                create: true
            )
            let relative = record.internalRelativePath ?? "PrivateTasks/\(conversationID.uuidString)"
            let root = support.appendingPathComponent("FloeAgent", isDirectory: true)
                .appendingPathComponent(relative, isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            recordTaskRootResolution(conversationID: conversationID, root: root)
            let activation = try activateMountsForLease(for: record, rootURL: root)
            await activateNetworkMounts(for: record, rootURL: root, publishToInspector: false)
            return TaskRootLease(url: root, release: {
                WorkspaceMountRegistry.shared.unregister(rootURL: root)
                Task { await NetworkWorkspaceMountRegistry.shared.unregister(rootURL: root) }
                activation.scopeURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            })
        }

        let root = try await resolveRoot(record)
        let appOwned = Self.isAppOwnedWorkspacePath(Self.canonicalWorkspacePath(root))
        let scoped = !appOwned && root.startAccessingSecurityScopedResource()
        guard scoped || appOwned else {
            throw FloeError.validationFailed("Workspace folder is not accessible")
        }
        recordTaskRootResolution(conversationID: conversationID, root: root)
        let activation = try activateMountsForLease(for: record, rootURL: root)
        await activateNetworkMounts(for: record, rootURL: root, publishToInspector: false)
        return TaskRootLease(url: root, release: {
            WorkspaceMountRegistry.shared.unregister(rootURL: root)
            Task { await NetworkWorkspaceMountRegistry.shared.unregister(rootURL: root) }
            activation.scopeURLs.forEach { $0.stopAccessingSecurityScopedResource() }
            if scoped { root.stopAccessingSecurityScopedResource() }
        })
    }

    /// Records the root resolved for a run and warns when the same
    /// conversation drifts to a different root within this process.
    /// Diagnostics only; never changes resolution behavior.
    private func recordTaskRootResolution(conversationID: UUID, root: URL) {
        let path = root.standardizedFileURL.path
        if let previous = resolvedTaskRootPaths[conversationID], previous != path {
            logger.warning(
                "taskRootDrift conversation=\(conversationID.uuidString) previous=\(previous) current=\(path)"
            )
        }
        resolvedTaskRootPaths[conversationID] = path
        logger.info("taskRootResolved conversation=\(conversationID.uuidString) root=\(path)")
    }

    /// Rebinds the visible file inspector to the selected task's immutable
    /// owner. It closes the previous tree immediately so switching tasks can
    /// never flash or operate on stale files.
    func openTaskWorkspace(conversationID: UUID) async throws {
        openGeneration &+= 1
        let generation = openGeneration
        let record: WorkspaceRecord
        if let owned = try await store.ownedWorkspace(conversationID: conversationID) {
            record = owned
        } else {
            guard let conversation = try await environment.conversationStore.conversation(id: conversationID) else {
                throw FloeError.notFound("conversation \(conversationID.uuidString)")
            }
            record = try await store.ensureWorkspace(conversationID: conversationID, title: conversation.title)
        }
        guard generation == openGeneration else { throw CancellationError() }
        conversationWorkspaceIDs[conversationID] = record.id
        if let index = workspaces.firstIndex(where: { $0.id == record.id }) {
            if workspaces[index] != record { workspaces[index] = record }
        } else {
            workspaces.append(record)
        }
        if record.kind == .project {
            if isOpen(record) { return }
            try await openWorkspace(id: record.id)
            return
        }
        let relative = record.internalRelativePath ?? "PrivateTasks/\(conversationID.uuidString)"
        try await openPrivateWorkspace(record, relative: relative, generation: generation)
    }

    /// Opens the App-owned game files directly from their persisted workspace record.
    func openAppOwnedWorkspace(id: UUID) async throws {
        openGeneration &+= 1
        let generation = openGeneration
        guard let record = try await store.workspace(id: id), record.kind == .privateTask,
              let relative = record.internalRelativePath, !relative.isEmpty else {
            throw FloeError.notFound("App-owned workspace \(id.uuidString)")
        }
        guard generation == openGeneration else { throw CancellationError() }
        try await openPrivateWorkspace(record, relative: relative, generation: generation)
    }

    private func isOpen(_ record: WorkspaceRecord) -> Bool {
        guard let currentWorkspace, currentRootURL != nil, fileService != nil else { return false }
        return currentWorkspace.id == record.id && currentWorkspace.kind == record.kind
            && currentWorkspace.internalRelativePath == record.internalRelativePath
            && currentWorkspace.rootBookmark == record.rootBookmark
    }

    private func openPrivateWorkspace(_ record: WorkspaceRecord, relative: String, generation: UInt64) async throws {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                 appropriateFor: nil, create: true)
        let root = support.appendingPathComponent("FloeAgent", isDirectory: true)
            .appendingPathComponent(relative, isDirectory: true)
        if isOpen(record), currentRootURL?.standardizedFileURL == root.standardizedFileURL { return }
        await flushStudioSessions()
        guard generation == openGeneration else { throw CancellationError() }
        closeCurrentWorkspace(invalidatePendingOpen: false)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        currentRootURL = root
        let mounts = try activateMounts(for: record, rootURL: root)
        await activateNetworkMounts(for: record, rootURL: root)
        guard generation == openGeneration else { throw CancellationError() }
        fileService = makeFileService(rootURL: root, mounts: mounts)
        currentWorkspace = record
        WorkspaceMoveBridge.shared.register(self, id: moveHandlerID, rootURL: root)
        if publishesSharedState { Self.sharedRootOverride = root }
        await reloadRecentFiles()
        guard generation == openGeneration else { throw CancellationError() }
        await loadInstructions()
        actionError = nil
    }

    /// Root-only configuration for background Studio delivery. The caller
    /// already holds `lease` and owns its security scope; this isolated center
    /// never registers mounts/move handlers, touches `lastOpenedAt` or writes
    /// shared tool-root state. External mounts stay absent, while cloud link
    /// markers are loaded so Studio writes refuse cloud paths.
    func configureStudioRoot(_ workspace: WorkspaceRecord, lease: TaskRootLease) throws {
        guard !publishesSharedState, currentWorkspace == nil, currentRootURL == nil, fileService == nil else {
            throw FloeError.validationFailed("Background studio root requires a fresh isolated workspace center")
        }
        let root = lease.url.standardizedFileURL.resolvingSymlinksInPath()
        guard root.isFileURL, root.path.hasPrefix("/"), root.path != "/" else {
            throw FloeError.validationFailed("Invalid studio workspace root")
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw FloeError.notFound("Workspace root")
        }
        if workspace.kind == .privateTask, let relative = workspace.internalRelativePath {
            let support = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            let expected = support.appendingPathComponent("FloeAgent", isDirectory: true)
                .appendingPathComponent(relative, isDirectory: true).standardizedFileURL.resolvingSymlinksInPath()
            guard expected == root else { throw FloeError.unauthorized }
        }
        openGeneration &+= 1
        currentRootUsesSecurityScope = false
        currentRootURL = root
        currentWorkspace = workspace
        cloudWorkspaceLinks = loadCloudWorkspaceLinks(rootURL: root)
        fileService = makeFileService(rootURL: root, mounts: [:])
    }

    private func makeFileService(rootURL: URL, mounts: [String: URL]) -> WorkspaceFileService {
        WorkspaceFileService(
            guard: WorkspacePathGuard(rootURL: rootURL, mounts: mounts),
            mutationGuard: { [studioWriteGate] url in try studioWriteGate.assertWritable(url) }
        )
    }

    /// Resolves which persisted workspace owns an already-canonical root so an
    /// assistant move in a background task still migrates Studio bindings.
    nonisolated private static func workspaceID(forRoot root: URL, store: SQLiteWorkspaceStore) async -> UUID? {
        let canonical = canonicalWorkspacePath(root)
        guard let records = try? await store.workspaces() else { return nil }
        for record in records {
            if record.kind == .privateTask {
                guard let relative = record.internalRelativePath,
                      let support = try? FileManager.default.url(
                          for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
                else { continue }
                let candidate = support.appendingPathComponent("FloeAgent", isDirectory: true)
                    .appendingPathComponent(relative, isDirectory: true)
                if canonicalWorkspacePath(candidate) == canonical { return record.id }
            } else {
                var stale = false
                guard let url = try? URL(
                    resolvingBookmarkData: record.rootBookmark, options: [], relativeTo: nil,
                    bookmarkDataIsStale: &stale
                ) else { continue }
                if canonicalWorkspacePath(url) == canonical { return record.id }
            }
        }
        return nil
    }

    // MARK: - Inspector state

    /// Persists inspector expansion / selection for the current workspace.
    func updateInspectorState(_ state: InspectorState) async {
        guard var record = currentWorkspace else { return }
        record.inspectorState = state
        record.updatedAt = Date()
        currentWorkspace = record
        do {
            try await store.saveWorkspace(record)
        } catch {
            actionError = error.localizedDescription
        }
    }

    // MARK: - Recent files

    /// Records a file open in the current workspace (metadata only).
    func recordRecentFile(relativePath: String, displayName: String) async {
        guard let workspaceID = currentWorkspace?.id else { return }
        do {
            try await store.recordRecentFile(RecentFile(
                workspaceID: workspaceID,
                relativePath: relativePath,
                displayName: displayName,
                lastOpenedAt: Date()
            ))
            await reloadRecentFiles()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func reloadRecentFiles() async {
        guard let workspaceID = currentWorkspace?.id else {
            recentFiles = []
            return
        }
        let files = (try? await store.recentFiles(workspaceID: workspaceID)) ?? []
        if currentWorkspace?.id == workspaceID { recentFiles = files }
    }

    // MARK: - FLOE.md instructions

    /// Reads the agent instruction file through the guard (≤16 KiB). The
    /// body never enters the database.
    func loadInstructions() async {
        instructionsBody = nil
        guard let record = currentWorkspace, let service = fileService else { return }
        let relative = record.instructionsRelativePath ?? Self.instructionsFileName
        guard let content = try? service.readFile(relative, byteOffset: 0) else { return }
        let bytes = Data(content.text.utf8)
        guard bytes.count <= Self.instructionsMaxBytes else { return }
        instructionsBody = content.text
    }

    // MARK: - Saving (editor conflict surface)

    /// Saves editor text with mtime+sha256 conflict detection. On conflict
    /// nothing is overwritten; `conflict` is set for the UI to resolve
    /// explicitly (same UX contract as FilesCenter).
    func saveFile(
        relativePath: String,
        content: String,
        expectedMtime: Double?,
        expectedSHA256: String?
    ) async throws -> WriteOutcome {
        guard let service = fileService else {
            throw FloeError.validationFailed("No workspace is open")
        }
        do {
            return try service.writeFile(
                relativePath,
                content: content,
                expectedMtime: expectedMtime,
                expectedSHA256: expectedSHA256
            )
        } catch let error as WorkspaceToolError {
            if case .conflict(let expected, let actual) = error {
                conflict = WorkspaceFileConflict(
                    relativePath: relativePath,
                    detail: "\(expected) → \(actual)"
                )
            }
            throw error
        }
    }

    /// Generates a unified diff between two versions of a file (used to
    /// show agent edits before/after).
    func diff(original: String, modified: String, label: String) -> String {
        fileService?.diff(original: original, modified: modified, label: label) ?? ""
    }

    /// Creates a directory in the open workspace.
    func createDirectory(relativePath: String) throws {
        guard let service = fileService else {
            throw FloeError.validationFailed("No workspace is open")
        }
        try service.createDirectory(relativePath)
    }

    /// Deletes a file or directory (recursive when requested).
    func delete(relativePath: String, recursive: Bool = false, expectedMetadata: WorkspaceFileMetadata? = nil, expectedResolvedURL: URL? = nil) throws {
        guard let service = fileService else {
            throw FloeError.validationFailed("No workspace is open")
        }
        let relativePath = WorkspaceFileService.normalizedRelativePath(relativePath)
        let scope = try WorkspaceFileActionScope(center: self)
        let targets = studioSessions.filter { $0.key == relativePath || $0.key.hasPrefix(relativePath + "/") }
        guard targets.values.allSatisfy({ !$0.busy && !$0.presenting && $0.state == .saved }) else {
            throw WorkspaceFileDeletionError.closeFirst
        }
        try service.delete(relativePath, recursive: recursive, expectedMetadata: expectedMetadata, expectedResolvedURL: expectedResolvedURL)
        if let id = currentWorkspace?.id, UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey) {
            environment.proactiveAssistant.pathsChanged(in: id, from: relativePath, to: nil)
        }
        for (path, session) in targets {
            session.retire()
            studioSessions.removeValue(forKey: path)
        }
        WorkspaceProfessionalProject.forget(relativePath, scope: scope)
        do { try ChatImportHistory.move(root: service.guardResolver.rootURL, from: relativePath, to: nil) }
        catch {
            actionError = IDELanguageRunText.t("文件操作已完成，聊天中的文件位置未能同步。", "File updated, but the location in chat could not be updated.")
        }
    }

    /// Moves (or renames) a file or directory. Shared by the IDE file tree and
    /// the assistant's `workspace.moveFile` bridge so durable Studio bindings
    /// and every live session for this root relocate atomically on the MainActor.
    func move(from: String, to: String) throws {
        guard let service = fileService else {
            throw FloeError.validationFailed("No workspace is open")
        }
        let from = WorkspaceFileService.normalizedRelativePath(from)
        let to = WorkspaceFileService.normalizedRelativePath(to)
        try WorkspaceFileService.validateStudioProjectMove(source: from, destination: to)
        guard !isCloudWorkspacePath(from), !isCloudWorkspacePath(to),
              !isNetworkWorkspacePath(from), !isNetworkWorkspacePath(to) else {
            throw CocoaError(.featureUnsupported)
        }
        let scope = try WorkspaceFileActionScope(center: self)
        let root = service.guardResolver.rootURL
        try WorkspaceMoveBridge.shared.ensureMoveAllowed(rootURL: root, from: from, to: to)
        let affected = studioSessions.filter { $0.key == from || $0.key.hasPrefix(from + "/") }
        guard !affected.values.contains(where: { $0.busy }), !studioSessions.keys.contains(where: { $0 == to || $0.hasPrefix(to + "/") }) else {
            throw PersonalFileActionError.busy
        }
        try service.move(from, to: to)
        completeWorkspaceMove(from: from, to: to, scope: scope)
    }

    func completeWorkspaceMove(from: String, to: String, scope: WorkspaceFileActionScope) {
        let root = scope.root
        if let id = currentWorkspace?.id, UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey) {
            environment.proactiveAssistant.pathsChanged(in: id, from: from, to: to)
        }
        WorkspaceProfessionalProject.moved(from: from, to: to, scope: scope)
        relocateStudioSessionsAfterMove(from: from, to: to)
        WorkspaceMoveBridge.shared.notifyDidMove(rootURL: root, from: from, to: to, source: self)
        do { try ChatImportHistory.move(root: root, from: from, to: to) }
        catch {
            actionError = IDELanguageRunText.t("文件操作已完成，聊天中的文件位置未能同步。", "File updated, but the location in chat could not be updated.")
        }
    }

    /// Copies a file or directory.
    func copy(from: String, to: String) throws {
        guard let service = fileService else {
            throw FloeError.validationFailed("No workspace is open")
        }
        let scope = try WorkspaceFileActionScope(center: self)
        try service.copy(from, to: to)
        WorkspaceProfessionalProject.forget(to, scope: scope)
    }

    // MARK: - Imported, mounted, and cloud folders

    /// Lists either a local directory or a linked cloud directory. Cloud
    /// links stay live: the UI asks the remote helper through the verified
    /// SSH tunnel instead of displaying stale local marker contents.
    func listDirectory(relativePath: String, pageToken: String? = nil) async throws -> DirectoryPage {
        let normalized = normalizedInspectorPath(relativePath)
        if normalized == "Network" {
            return DirectoryPage(
                entries: networkWorkspaceMounts.map {
                    FileNode(name: $0.name, relativePath: "Network/\($0.name)", isDirectory: true, size: 0)
                },
                nextPageToken: nil
            )
        }
        if let root = currentRootURL,
           let route = try await networkRegistry.route(rootURL: root, virtualPath: normalized) {
            let entries = try await route.adapter.list(path: route.relativePath).prefix(200).map {
                FileNode(
                    name: $0.name,
                    relativePath: "Network/\(route.mount.name)/\($0.path)",
                    isDirectory: $0.isDirectory,
                    size: $0.byteCount
                )
            }
            return DirectoryPage(entries: entries, nextPageToken: nil)
        }
        if let route = cloudRoute(for: relativePath) {
            let data = try await environment.cloudWorkspaceService.request(
                hostID: route.link.hostID,
                port: route.link.daemonPort,
                method: "GET",
                endpoint: "v1/files/list",
                queryPath: route.remotePath
            )
            let response = try JSONDecoder().decode(RemoteDirectoryResponse.self, from: data)
            let base = normalizedInspectorPath(relativePath)
            let entries = response.entries.prefix(200).map { entry in
                FileNode(
                    name: entry.name,
                    relativePath: base.isEmpty ? entry.name : "\(base)/\(entry.name)",
                    isDirectory: entry.directory,
                    size: entry.bytes
                )
            }.sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return DirectoryPage(entries: entries, nextPageToken: nil)
        }
        guard let service = fileService else {
            throw FloeError.validationFailed("No workspace is open")
        }
        var page = try service.listDirectory(relativePath, pageToken: pageToken)
        if pageToken == nil, normalized.isEmpty || normalized == ".", !networkWorkspaceMounts.isEmpty,
           !page.entries.contains(where: { $0.name == "Network" }) {
            page.entries.insert(
                FileNode(name: "Network", relativePath: "Network", isDirectory: true, size: 0),
                at: 0
            )
        }
        return page
    }

    /// Reads a bounded UTF-8 file from local storage or a linked cloud
    /// workspace. Remote data is decoded in memory and is not mirrored into
    /// the task directory.
    func readFile(relativePath: String) async throws -> FileContent {
        if let root = currentRootURL,
           let route = try await networkRegistry.route(rootURL: root, virtualPath: normalizedInspectorPath(relativePath)) {
            let bytes = try await route.adapter.read(path: route.relativePath, offset: 0, limit: WorkspaceFileService.readChunkBytes + 1)
            let truncated = bytes.count > WorkspaceFileService.readChunkBytes
            let visible = truncated ? bytes.prefix(WorkspaceFileService.readChunkBytes) : bytes[...]
            let text = String(decoding: visible, as: UTF8.self)
            return FileContent(
                text: text,
                truncated: truncated,
                totalLines: text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count,
                byteOffset: 0
            )
        }
        if let route = cloudRoute(for: relativePath) {
            let data = try await environment.cloudWorkspaceService.request(
                hostID: route.link.hostID,
                port: route.link.daemonPort,
                method: "GET",
                endpoint: "v1/files/read",
                queryPath: route.remotePath
            )
            let response = try JSONDecoder().decode(RemoteFileResponse.self, from: data)
            guard let bytes = Data(base64Encoded: response.dataBase64),
                  let text = String(data: bytes, encoding: .utf8) else {
                throw FloeError.validationFailed("Remote file is not valid UTF-8 text")
            }
            return FileContent(
                text: text,
                truncated: false,
                totalLines: text.isEmpty ? 0 : text.split(separator: "\n", omittingEmptySubsequences: false).count,
                byteOffset: 0
            )
        }
        guard let service = fileService else {
            throw FloeError.validationFailed("No workspace is open")
        }
        return try service.readFile(relativePath, byteOffset: 0)
    }

    /// Reads remote binary previews without decoding PDF/Office bytes as text.
    /// The caller owns the short-lived local preview copy.
    func readRemotePreview(relativePath: String) async throws -> Data {
        let limit = 32 * 1024 * 1024
        let owner = currentWorkspace?.id
        let bytes: Data
        if let root = currentRootURL,
           let route = try await networkRegistry.route(rootURL: root, virtualPath: normalizedInspectorPath(relativePath)) {
            let metadata = try await route.adapter.metadata(path: route.relativePath)
            guard !metadata.isDirectory, metadata.byteCount <= limit else { throw CocoaError(.fileReadTooLarge) }
            bytes = try await route.adapter.read(path: route.relativePath, offset: 0, limit: limit + 1)
            guard bytes.count == metadata.byteCount else { throw CocoaError(.fileReadCorruptFile) }
        } else if let route = cloudRoute(for: relativePath) {
            let response = try await environment.cloudWorkspaceService.request(
                hostID: route.link.hostID, port: route.link.daemonPort,
                method: "GET", endpoint: "v1/files/read", queryPath: route.remotePath
            )
            guard response.count <= (limit * 4 / 3 + 4096),
                  let decoded = Data(base64Encoded: try JSONDecoder().decode(RemoteFileResponse.self, from: response).dataBase64) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            bytes = decoded
        } else { throw CocoaError(.fileReadNoPermission) }
        try Task.checkCancellation()
        guard owner == currentWorkspace?.id else { throw CancellationError() }
        guard bytes.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        return bytes
    }

    func isCloudWorkspacePath(_ relativePath: String) -> Bool {
        cloudRoute(for: relativePath) != nil
    }

    func isNetworkWorkspacePath(_ relativePath: String) -> Bool {
        normalizedInspectorPath(relativePath).hasPrefix("Network/")
    }

    /// The SMB/WebDAV mount backing a `Network/<name>/…` workspace path, or
    /// nil for local paths. Editors use this to name a read-only mount in the
    /// reason they cannot write the file back.
    func networkWorkspaceMount(for relativePath: String) -> NetworkWorkspaceMount? {
        let normalized = normalizedInspectorPath(relativePath)
        let prefix = "Network/"
        guard normalized.hasPrefix(prefix) else { return nil }
        let remainder = normalized.dropFirst(prefix.count)
        guard let name = remainder.split(separator: "/", omittingEmptySubsequences: true).first else {
            return nil
        }
        return networkWorkspaceMounts.first { $0.name == String(name) }
    }

    @discardableResult
    func addNetworkMount(
        name: String,
        transport: NetworkWorkspaceProtocol,
        endpoint: URL,
        rootPath: String,
        username: String,
        password: String,
        readOnly: Bool
    ) async throws -> NetworkWorkspaceMount {
        guard let workspace = currentWorkspace,
              workspace.kind == .privateTask || workspace.kind == .project,
              let root = currentRootURL else {
            throw FloeError.validationFailed("Network mounts require a private or project workspace")
        }
        let safeName = uniqueMountName(
            preferred: name.isEmpty ? (endpoint.host ?? "Network") : name,
            existing: networkWorkspaceMounts.map(\.name)
        )
        let credentialRef: UUID?
        if password.isEmpty {
            credentialRef = nil
        } else {
            let handle = try await environment.credentialVault.capture(
                Data(password.utf8),
                kind: .genericToken,
                owner: .workspace(workspace.id),
                label: "\(safeName) \(transport == .smb ? "SMB" : "WebDAV") password",
                origin: "network-workspace-mount"
            )
            credentialRef = handle.id
        }
        let mount = NetworkWorkspaceMount(
            workspaceID: workspace.id,
            name: safeName,
            transport: transport,
            endpoint: endpoint,
            rootPath: rootPath,
            username: username,
            credentialRef: credentialRef,
            readOnly: readOnly
        )
        var mounts = try loadPersistedNetworkMounts(workspaceID: workspace.id)
        mounts.append(mount)
        do {
            try savePersistedNetworkMounts(mounts, workspaceID: workspace.id)
            await activateNetworkMounts(for: workspace, rootURL: root)
            guard let route = try await networkRegistry.route(rootURL: root, virtualPath: mount.virtualRoot) else {
                throw FloeError.validationFailed("Network mount registration failed")
            }
            _ = try await route.adapter.list(path: "")
            return mount
        } catch {
            mounts.removeAll { $0.id == mount.id }
            try? savePersistedNetworkMounts(mounts, workspaceID: workspace.id)
            if let credentialRef { try? await environment.credentialVault.delete(CredentialHandle(id: credentialRef)) }
            await activateNetworkMounts(for: workspace, rootURL: root)
            throw error
        }
    }

    func removeNetworkMount(id: UUID) async throws {
        guard let workspace = currentWorkspace, let root = currentRootURL else {
            throw FloeError.validationFailed("No workspace is open")
        }
        var mounts = try loadPersistedNetworkMounts(workspaceID: workspace.id)
        guard let removed = mounts.first(where: { $0.id == id }) else { return }
        mounts.removeAll { $0.id == id }
        try savePersistedNetworkMounts(mounts, workspaceID: workspace.id)
        await activateNetworkMounts(for: workspace, rootURL: root)
        if let ref = removed.credentialRef {
            try? await environment.credentialVault.delete(CredentialHandle(id: ref))
        }
    }

    private func cloudRoute(for relativePath: String) -> (link: CloudWorkspaceLink, remotePath: String)? {
        let normalized = normalizedInspectorPath(relativePath)
        for link in cloudWorkspaceLinks {
            let prefix = "Cloud/\(link.name)"
            guard normalized == prefix || normalized.hasPrefix(prefix + "/") else { continue }
            let suffix = normalized == prefix
                ? ""
                : String(normalized.dropFirst(prefix.count + 1))
            let remoteBase = normalizedInspectorPath(link.remotePath)
            let remotePath = suffix.isEmpty ? remoteBase : "\(remoteBase)/\(suffix)"
            return (link, remotePath)
        }
        return nil
    }

    private func normalizedInspectorPath(_ path: String) -> String {
        path.split(separator: "/").filter { $0 != "." }.joined(separator: "/")
    }

    /// Live-links a Files/iCloud directory beneath `Mounts/<name>`. The
    /// directory stays in place and is never copied or deleted by Floe.
    func mountExternalFolder(_ url: URL) async throws {
        guard let workspace = currentWorkspace, workspace.kind == .privateTask,
              let root = currentRootURL else {
            throw FloeError.validationFailed("External folders can be mounted only inside a private task workspace")
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let bookmark = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
        var records = try loadPersistedMounts(workspaceID: workspace.id)
        let name = uniqueMountName(preferred: url.lastPathComponent, existing: records.map(\.name))
        records.append(WorkspaceMount(name: name, bookmark: bookmark, addedAt: Date()))
        try savePersistedMounts(records, workspaceID: workspace.id)

        // Rebuild the active map without invalidating the workspace itself.
        WorkspaceMountRegistry.shared.unregister(rootURL: root)
        currentMountScopeURLs.forEach { $0.stopAccessingSecurityScopedResource() }
        currentMountScopeURLs = []
        let mounts = try activateMounts(for: workspace, rootURL: root)
        fileService = makeFileService(rootURL: root, mounts: mounts)
    }

    /// Copies an entire selected folder into app-owned storage. This is the
    /// durable/offline alternative to a live security-scoped mount.
    func importFolder(_ url: URL) async throws {
        guard let workspace = currentWorkspace, workspace.kind == .privateTask,
              let root = currentRootURL else {
            throw FloeError.validationFailed("Folders can be imported only into a private task workspace")
        }
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        let importsRoot = root.appendingPathComponent("Imports", isDirectory: true)
        try FileManager.default.createDirectory(at: importsRoot, withIntermediateDirectories: true)
        let destinationName = uniqueFilesystemName(preferred: url.lastPathComponent, parent: importsRoot)
        let destination = importsRoot.appendingPathComponent(destinationName, isDirectory: true)
        try FileManager.default.copyItem(at: url, to: destination)
    }

    /// Creates a local, explicit marker for a remote daemon-backed workspace.
    /// Network access still happens through the verified SSH tunnel; this
    /// folder tells the model and UI that its contents are remote, not local.
    @discardableResult
    func linkCloudWorkspace(
        name: String,
        hostID: UUID,
        remotePath: String,
        daemonPort: Int = RemoteAgentPayload.defaultPort,
        cleanupOnConversationDelete: Bool = false
    ) throws -> CloudWorkspaceLink {
        guard currentWorkspace?.kind == .privateTask, let root = currentRootURL else {
            throw FloeError.validationFailed("Cloud workspaces can be linked only inside a private task workspace")
        }
        guard daemonPort > 0, daemonPort <= 65_535 else {
            throw FloeError.validationFailed("Invalid daemon port")
        }
        let safeName = sanitizedFolderName(name.isEmpty ? "Cloud Workspace" : name)
        let cloudRoot = root.appendingPathComponent("Cloud", isDirectory: true)
        let markerRoot = cloudRoot.appendingPathComponent(safeName, isDirectory: true)
        try FileManager.default.createDirectory(at: markerRoot, withIntermediateDirectories: true)
        let link = CloudWorkspaceLink(
            id: UUID(), name: safeName, hostID: hostID,
            remotePath: remotePath, daemonPort: daemonPort, createdAt: Date(),
            cleanupOnConversationDelete: cleanupOnConversationDelete
        )
        var links = loadCloudWorkspaceLinks(rootURL: root)
        links.removeAll { $0.name == safeName }
        links.append(link)
        let data = try JSONEncoder().encode(links)
        try data.write(to: root.appendingPathComponent(Self.cloudLinksFileName), options: .atomic)
        let readme = """
        # Cloud workspace: \(safeName)

        This folder is linked to remote host \(hostID.uuidString), path `\(remotePath)`.
        Use the Floe remote workspace service through its verified SSH tunnel. Do not treat this marker as a local copy.
        """
        try Data(readme.utf8).write(to: markerRoot.appendingPathComponent("README.md"), options: .atomic)
        cloudWorkspaceLinks = links.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return link
    }

    /// Captures remote deletion intents before local workspace metadata is
    /// removed. Only explicitly app-owned, single-root daemon workspaces are
    /// eligible; arbitrary linked server paths are never recursively deleted.
    func cloudCleanupTombstones(workspaceID: UUID) async -> [CloudWorkspaceCleanupTombstone] {
        guard let record = try? await store.workspace(id: workspaceID),
              record.kind == .privateTask,
              let relative = record.internalRelativePath,
              let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return [] }
        let root = support.appendingPathComponent("FloeAgent", isDirectory: true)
            .appendingPathComponent(relative, isDirectory: true)
        return loadCloudWorkspaceLinks(rootURL: root).compactMap { link in
            guard link.cleanupOnConversationDelete == true,
                  link.remotePath.range(of: #"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"#, options: .regularExpression) != nil
            else { return nil }
            return CloudWorkspaceCleanupTombstone(hostID: link.hostID, workspaceID: link.remotePath, daemonPort: link.daemonPort)
        }
    }

    /// Produces a disposable folder copy suitable for the system share sheet.
    /// Live mount targets are represented by their local placeholders and are
    /// never silently copied out of the user's selected external directory.
    func prepareWorkspaceExport() throws -> URL {
        guard let workspace = currentWorkspace, let root = currentRootURL else {
            throw FloeError.validationFailed("No workspace is open")
        }
        let exportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("FloeWorkspaceExports", isDirectory: true)
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true)
        let destination = exportRoot.appendingPathComponent(
            "\(sanitizedFolderName(workspace.name))-\(UUID().uuidString.prefix(8))",
            isDirectory: true
        )
        try FileManager.default.copyItem(at: root, to: destination)
        return destination
    }

    /// Builds bounded, non-secret prompt notes for the active run. The real
    /// security-scoped URLs and remote credentials never enter model context.
    func runtimeWorkspaceNotes(rootURL: URL?) -> [String] {
        guard let rootURL else { return [] }
        let mountedNames = WorkspaceMountRegistry.shared.mounts(for: rootURL).keys.sorted()
        var notes = mountedNames.map {
            "External folder is live-mounted at Mounts/\($0). Changes there affect the user-selected Files folder."
        }
        notes += loadCloudWorkspaceLinks(rootURL: rootURL).map {
            "Cloud workspace '\($0.name)' is linked at Cloud/\($0.name) to host \($0.hostID.uuidString), remote path \($0.remotePath), daemon port \($0.daemonPort). Use cloudWorkspace.* tools rather than reading the local marker."
        }
        notes += networkWorkspaceMounts.map {
            "Network \($0.transport.rawValue) mount '\($0.name)' is available at Network/\($0.name) (\($0.readOnly ? "read-only" : "read-write")). Credentials remain in Keychain."
        }
        return Array(notes.prefix(16))
    }

    private func mountsStoreURL(workspaceID: UUID) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        let directory = support.appendingPathComponent("FloeAgent", isDirectory: true)
            .appendingPathComponent(Self.mountsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func networkMountsStoreURL(workspaceID: UUID) throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        let directory = support.appendingPathComponent("FloeAgent", isDirectory: true)
            .appendingPathComponent(Self.networkMountsDirectoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(workspaceID.uuidString).json")
    }

    private func loadPersistedNetworkMounts(workspaceID: UUID) throws -> [NetworkWorkspaceMount] {
        let url = try networkMountsStoreURL(workspaceID: workspaceID)
        guard let data = try? Data(contentsOf: url) else { return [] }
        return try JSONDecoder().decode([NetworkWorkspaceMount].self, from: data)
    }

    private func savePersistedNetworkMounts(_ mounts: [NetworkWorkspaceMount], workspaceID: UUID) throws {
        try JSONEncoder().encode(mounts).write(
            to: networkMountsStoreURL(workspaceID: workspaceID),
            options: .atomic
        )
    }

    private func activateNetworkMounts(
        for record: WorkspaceRecord,
        rootURL: URL,
        publishToInspector: Bool = true
    ) async {
        let mounts = (try? loadPersistedNetworkMounts(workspaceID: record.id)) ?? []
        if publishToInspector {
            networkWorkspaceMounts = mounts.sorted {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        await networkRegistry.register(
            rootURL: rootURL,
            mounts: mounts,
            credentialResolver: { [vault = environment.credentialVault] id in
                try await vault.resolveForApprovedUse(CredentialHandle(id: id))
            }
        )
    }

    private func loadPersistedMounts(workspaceID: UUID) throws -> [WorkspaceMount] {
        let url = try mountsStoreURL(workspaceID: workspaceID)
        guard let data = try? Data(contentsOf: url) else { return [] }
        return try JSONDecoder().decode([WorkspaceMount].self, from: data)
    }

    private func savePersistedMounts(_ mounts: [WorkspaceMount], workspaceID: UUID) throws {
        let data = try JSONEncoder().encode(mounts)
        try data.write(to: mountsStoreURL(workspaceID: workspaceID), options: .atomic)
    }

    private func activateMounts(for record: WorkspaceRecord, rootURL: URL) throws -> [String: URL] {
        let activation = try activateMountsForLease(for: record, rootURL: rootURL)
        currentMountScopeURLs = activation.scopeURLs
        activeMountNames = activation.mounts.keys.sorted()
        cloudWorkspaceLinks = loadCloudWorkspaceLinks(rootURL: rootURL)
        return activation.mounts
    }

    private func activateMountsForLease(
        for record: WorkspaceRecord,
        rootURL: URL
    ) throws -> (mounts: [String: URL], scopeURLs: [URL]) {
        let records = try loadPersistedMounts(workspaceID: record.id)
        var mounts: [String: URL] = [:]
        var scopes: [URL] = []
        let placeholders = rootURL.appendingPathComponent("Mounts", isDirectory: true)
        if !records.isEmpty { try FileManager.default.createDirectory(at: placeholders, withIntermediateDirectories: true) }
        for record in records {
            var stale = false
            guard let url = try? URL(
                resolvingBookmarkData: record.bookmark,
                options: [], relativeTo: nil, bookmarkDataIsStale: &stale
            ), url.startAccessingSecurityScopedResource() else { continue }
            mounts[record.name] = url
            scopes.append(url)
            try? FileManager.default.createDirectory(
                at: placeholders.appendingPathComponent(record.name, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        if publishesSharedState { WorkspaceMountRegistry.shared.register(rootURL: rootURL, mounts: mounts) }
        return (mounts, scopes)
    }

    private func loadCloudWorkspaceLinks(rootURL: URL) -> [CloudWorkspaceLink] {
        let url = rootURL.appendingPathComponent(Self.cloudLinksFileName)
        guard let data = try? Data(contentsOf: url),
              let links = try? JSONDecoder().decode([CloudWorkspaceLink].self, from: data) else { return [] }
        return links.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private func uniqueMountName(preferred: String, existing: [String]) -> String {
        let base = sanitizedFolderName(preferred.isEmpty ? "Folder" : preferred)
        var candidate = base
        var suffix = 2
        while existing.contains(candidate) {
            candidate = "\(base) \(suffix)"
            suffix += 1
        }
        return candidate
    }

    private func uniqueFilesystemName(preferred: String, parent: URL) -> String {
        let base = sanitizedFolderName(preferred.isEmpty ? "Imported Folder" : preferred)
        var candidate = base
        var suffix = 2
        while FileManager.default.fileExists(atPath: parent.appendingPathComponent(candidate).path) {
            candidate = "\(base) \(suffix)"
            suffix += 1
        }
        return candidate
    }

    private func sanitizedFolderName(_ value: String) -> String {
        let invalid = CharacterSet(charactersIn: "/:\\")
        let clean = value.components(separatedBy: invalid).joined(separator: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.isEmpty ? "Workspace" : clean
    }

    // MARK: - Conversation context

    /// Attaches a workspace file to a conversation's context. The attachment
    /// reference is durable, but this is not a user utterance and must never
    /// be appended to the chat transcript as a synthetic message.
    @discardableResult
    func addFileToConversationContext(
        relativePath: String,
        conversationID: UUID?
    ) async -> Bool {
        guard let service = fileService, let workspace = currentWorkspace else {
            actionError = String(localized: "inspector.no_workspace")
            return false
        }
        guard let conversationID else {
            actionError = String(localized: "inspector.context.no_conversation")
            return false
        }
        do {
            let metadata = try service.metadata(relativePath)
            guard workspaceID(for: conversationID) == workspace.id else {
                throw FloeError.validationFailed("File is outside this task's fixed workspace")
            }
            let attachmentKey = [
                conversationID.uuidString.lowercased(),
                relativePath,
                metadata.sha256.lowercased()
            ].joined(separator: "|")
            guard !contextAttachmentKeysInFlight.contains(attachmentKey) else {
                actionError = nil
                return true
            }
            contextAttachmentKeysInFlight.insert(attachmentKey)
            defer { contextAttachmentKeysInFlight.remove(attachmentKey) }

            let existing = try await environment.conversationStore.attachments(
                conversationID: conversationID
            )
            guard !existing.contains(where: {
                $0.relativePath == relativePath
                    && $0.sha256.caseInsensitiveCompare(metadata.sha256) == .orderedSame
            }) else {
                actionError = nil
                return true
            }
            let attachment = AttachmentRef(
                conversationID: conversationID,
                kind: .document,
                displayName: (relativePath as NSString).lastPathComponent,
                uti: metadata.uti,
                byteCount: Int(metadata.size),
                sha256: metadata.sha256,
                storage: .none,
                urlBookmark: nil,
                relativePath: relativePath
            )
            try await environment.conversationStore.saveAttachment(attachment)
            actionError = nil
            return true
        } catch {
            actionError = error.localizedDescription
            return false
        }
    }

    // MARK: - Agent tool root provider (T04 wiring)

    /// Process-wide override for the current workspace root. Read by the
    /// root provider registered via `registerWorkspaceTools` in
    /// AppEnvironment. Written only on the main actor; read from tool
    /// execution closures. NSLock-free: a class reference read is atomic,
    /// and a stale read degrades to a structured "no workspace" failure or
    /// the previous root — never a crash.
    nonisolated(unsafe) private static var sharedRootOverride: URL?

    /// The root provider handed to `registerWorkspaceTools`.
    static var toolRootProvider: @Sendable () -> URL? {
        { sharedRootOverride }
    }

    // MARK: - Durable workspace access for guests

    /// Resolves durable, security-scoped access to an external workspace root
    /// by its canonical path, for callers that only carry the environment
    /// registry's plain path (the TinyEMU workspace 9P share). The caller
    /// injects the app's `WorkspaceStore` — the guest backend receives it at
    /// assembly time, so a cold-start guest start never depends on the
    /// lazily created UI center.
    ///
    /// Returns nil when the root is app-owned (inside the sandbox or app
    /// group): those paths are always reachable and need no lease. Throws
    /// `ExternalWorkspaceAccessError` when a *remembered external* workspace
    /// cannot re-establish its scope, or when an external path has no durable
    /// record at all — the guest must fail closed instead of exporting a
    /// folder the host cannot read.
    nonisolated static func acquireExternalWorkspaceAccess(
        forCanonicalPath path: String,
        store: any WorkspaceStore,
        appOwnedRoots: [URL]? = nil,
        startScope: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopScope: @escaping @Sendable (URL) -> Void = { $0.stopAccessingSecurityScopedResource() }
    ) async throws -> LinuxGuestShareAccessLease? {
        let canonical = canonicalWorkspacePath(URL(fileURLWithPath: path))
        // A project record can refer to an app-owned task folder (for
        // example after choosing that folder for a template environment).
        // Such bookmarks do not grant external security scope: a false
        // startAccessing result is normal, not a revoked Files permission.
        // Classify the resolved path before considering project bookmarks.
        if isAppOwnedWorkspacePath(canonical, roots: appOwnedRoots) { return nil }
        for existing in (try? await store.workspaces()) ?? [] {
            guard existing.kind == .project else { continue }
            var isStale = false
            guard let resolved = try? URL(
                resolvingBookmarkData: existing.rootBookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) else { continue }
            guard canonicalWorkspacePath(resolved) == canonical else { continue }
            if isStale, let refreshed = try? resolved.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) {
                var updated = existing
                updated.rootBookmark = refreshed
                updated.updatedAt = Date()
                try? await store.saveWorkspace(updated)
            }
            // A matching project record is a known external workspace: the
            // scope must actually start. A refusal is a typed failure, never
            // a silent scope-free boot.
            guard startScope(resolved) else {
                throw ExternalWorkspaceAccessError(path: canonical)
            }
            return LinuxGuestShareAccessLease {
                stopScope(resolved)
            }
        }
        // An external folder without a durable grant must fail closed.
        throw ExternalWorkspaceAccessError(path: canonical)
    }

    /// True when the root lives inside an app-owned container (the sandbox
    /// home or the shared app group): those paths need no security-scoped
    /// lease. An external Files folder never lives here.
    nonisolated static func isAppOwnedWorkspacePath(_ path: String, roots suppliedRoots: [URL]? = nil) -> Bool {
        let canonical = canonicalWorkspacePath(URL(fileURLWithPath: path))
        // Explicit roots are a focused-test seam; production always uses its
        // actual container identities, never a caller/model-supplied label.
        var roots = suppliedRoots ?? [URL(fileURLWithPath: NSHomeDirectory())]
        if suppliedRoots == nil, let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) {
            roots.append(group)
        }
        return roots.contains { root in
            let canonicalRoot = canonicalWorkspacePath(root)
            return canonical == canonicalRoot || canonical.hasPrefix(canonicalRoot + "/")
        }
    }

    /// Shared app group (same value as the widget/Shortcuts suites). Only used
    /// to classify an already-resolved path as app-owned.
    nonisolated private static let appGroupIdentifier = "group.org.floeagent.ios"

    /// One canonical comparison form for workspace root identity: both the
    /// picker URL and the bookmark-resolved URL go through it.
    nonisolated static func canonicalWorkspacePath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path
    }
}

/// A remembered external workspace root exists but its durable grant can no
/// longer be re-established (the security-scoped bookmark no longer opens).
/// Guest starts fail closed on this: a scope-free 9P export of an unreadable
/// folder would only surface as silent I/O errors inside the guest.
struct ExternalWorkspaceAccessError: Error, LocalizedError, Sendable {
    let path: String

    var errorDescription: String? {FloeL10n.l("workspace.workspace_center.cannot_re_open_the_external_workspace", path, path)
    }
}
#endif

#if canImport(SwiftUI) && canImport(UIKit)
/// An opaque server revision, scoped to one specific mount or host link.
/// Never use a local marker file, a weak ETag or an SMB timestamp as write authority.
struct StudioRemoteFile: Sendable {
    let mountID: UUID
    let data: Data
    let digest: String
    let version: String?
    static func strongVersion(_ tag: String?) -> String? {
        guard let tag, tag.first == "\"", tag.last == "\"", tag.utf8.count > 2,
              tag.utf8.dropFirst().dropLast().allSatisfy({ $0 == 33 || (35...126).contains($0) }) else { return nil }
        return tag
    }
}
enum StudioSyncError: Error, LocalizedError {
    case copyRequired, conflict, offline
    var errorDescription: String? {
        switch self {
        case .copyRequired: IDELanguageRunText.t("此位置无法安全写回。可导入空间副本，原件保持不变。", "This location doesn’t support verified updates. Import a copy into Space to keep the original intact.")
        case .conflict: IDELanguageRunText.t("原文件已更改。你的修改已保留在空间，可比较版本或另存副本。", "The original changed. Your edits are kept in Space; compare versions or save a copy.")
        case .offline: IDELanguageRunText.t("尚未确认远端保存，修改已保留在空间。请检查网络连接后重试。", "Remote save isn’t confirmed yet. Your edits are kept in Space. Check your connection and retry.")
        }
    }
}

extension WorkspaceCenter: WorkspaceMoveHandling {
    var workspaceMoveRoot: URL? { currentRootURL }
    var prefersSharedWorkspaceMoves: Bool { publishesSharedState }

    func hasStudioSessions(under from: String) -> Bool {
        studioSessions.keys.contains { $0 == from || $0.hasPrefix(from + "/") }
    }

    func ensureStudioMoveAllowed(from: String, to: String) throws {
        let affected = studioSessions.filter { $0.key == from || $0.key.hasPrefix(from + "/") }
        guard !affected.values.contains(where: { $0.busy }),
              !studioSessions.keys.contains(where: { $0 == to || $0.hasPrefix(to + "/") }) else {
            throw PersonalFileActionError.busy
        }
    }

    func performWorkspaceMove(from: String, to: String) throws {
        try move(from: from, to: to)
    }

    func relocateStudioSessionsAfterMove(from: String, to: String) {
        let affected = studioSessions.filter { $0.key == from || $0.key.hasPrefix(from + "/") }
        for (old, session) in affected {
            let new = to + old.dropFirst(from.count)
            guard studioSessions[new]?.project.record.id == session.project.record.id || studioSessions[new] == nil else { continue }
            studioSessions.removeValue(forKey: old)
            session.project.relocate(to: new)
            studioSessions[new] = session
        }
    }
}

extension WorkspaceCenter {
    func studioRead(_ path: String, scope: WorkspaceFileActionScope) async throws -> StudioRemoteFile {
        try scope.validate(self)
        guard !path.contains("\\"), path.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else { throw WorkspaceFileDeletionError.external }
        if let link = cloudRoute(for: path) {
            struct Response: Decodable { let data_base64: String; let sha256: String; let supports_replace: Bool? }
            let result = try await environment.cloudWorkspaceService.request(hostID: link.link.hostID, port: link.link.daemonPort, method: "GET", endpoint: "v1/files/read", queryPath: link.remotePath)
            try scope.validate(self)
            guard cloudRoute(for: path)?.link == link.link, result.count < 15 << 20,
                  let response = try? JSONDecoder().decode(Response.self, from: result),
                  let data = Data(base64Encoded: response.data_base64), data.count <= 10 << 20,
                  previewHash(data) == response.sha256 else { throw StudioSyncError.conflict }
            return StudioRemoteFile(mountID: link.link.id, data: data, digest: response.sha256,
                                    version: response.supports_replace == true ? response.sha256 : nil)
        }
        guard let route = try await networkRegistry.route(rootURL: scope.root, virtualPath: path) else { throw WorkspaceFileDeletionError.external }
        let before = try await route.adapter.metadataForCopy(path: route.relativePath)
        guard !before.isDirectory, before.byteCount > 0, before.byteCount <= 32 << 20 else { throw CocoaError(.fileReadTooLarge) }
        let data = try await route.adapter.read(path: route.relativePath, offset: 0, limit: Int(before.byteCount) + 1)
        let after = try await route.adapter.metadataForCopy(path: route.relativePath)
        try scope.validate(self)
        guard networkWorkspaceMount(for: path) == route.mount, data.count == before.byteCount,
              after.entityTag == before.entityTag, after.byteCount == before.byteCount,
              after.modifiedAt == before.modifiedAt else { throw StudioSyncError.conflict }
        let tag = !route.mount.readOnly && route.mount.transport == .webDAV ? StudioRemoteFile.strongVersion(before.entityTag) : nil
        return StudioRemoteFile(mountID: route.mount.id, data: data, digest: previewHash(data), version: tag)
    }

    func studioReplace(_ path: String, scope: WorkspaceFileActionScope, previous: StudioRemoteFile, data: Data) async throws -> StudioRemoteFile {
        try scope.validate(self)
        guard let version = previous.version else { throw StudioSyncError.copyRequired }
        let digest = previewHash(data)
        let fresh = try await studioRead(path, scope: scope)
        try scope.validate(self)
        guard fresh.mountID == previous.mountID else { throw StudioSyncError.conflict }
        if fresh.digest == digest { return fresh }
        guard fresh.version == version, fresh.digest == previous.digest else { throw StudioSyncError.conflict }
        if let link = cloudRoute(for: path), link.link.id == previous.mountID {
            guard data.count <= 10 << 20 else { throw CocoaError(.fileWriteOutOfSpace) }
            do {
                _ = try await environment.cloudWorkspaceService.request(hostID: link.link.hostID, port: link.link.daemonPort,
                    method: "POST", endpoint: "v1/files/replace", body: ["path":link.remotePath,"expected_sha256":version,"data_base64":data.base64EncodedString()])
            } catch {
                try Task.checkCancellation()
                if Task.isCancelled { throw CancellationError() }
                if StudioSaveDiagnostics.isConflict(error) { throw StudioSyncError.conflict }
                do {
                    let latest = try await studioRead(path, scope: scope)
                    guard latest.mountID == previous.mountID else { throw StudioSyncError.conflict }
                    if latest.digest == digest { return latest }
                    guard latest.version == version, latest.digest == previous.digest else { throw StudioSyncError.conflict }
                } catch let conflict as StudioSyncError {
                    throw conflict
                } catch {
                    if StudioSaveDiagnostics.isTransientRemote(error) { throw StudioSyncError.offline }
                    throw error
                }
                throw error
            }
        } else {
            guard let route = try await networkRegistry.route(rootURL: scope.root, virtualPath: path),
                  route.mount.id == previous.mountID, !route.mount.readOnly, route.mount.transport == .webDAV,
                  StudioRemoteFile.strongVersion(version) != nil else { throw StudioSyncError.copyRequired }
            try scope.validate(self)
            guard data.count <= 32 << 20 else { throw CocoaError(.fileWriteOutOfSpace) }
            do {
                _ = try await route.adapter.write(path: route.relativePath, data: data, expectedEntityTag: version)
            } catch let error as NetworkWorkspaceError where error.code == .conflict {
                throw StudioSyncError.conflict
            } catch {
                try Task.checkCancellation()
                if Task.isCancelled { throw CancellationError() }
                guard StudioSaveDiagnostics.isTransientRemote(error) else { throw error }
                // A lost reply does not prove the PUT failed. Reconcile once
                // by digest; if the server is still unreachable, surface
                // offline so the pending upload reconciles on retry instead
                // of unconditionally overwriting.
                do {
                    let latest = try await studioRead(path, scope: scope)
                    guard latest.mountID == previous.mountID else { throw StudioSyncError.conflict }
                    if latest.digest == digest { return latest }
                    guard latest.version == version, latest.digest == previous.digest else { throw StudioSyncError.conflict }
                } catch let conflict as StudioSyncError {
                    throw conflict
                } catch {
                    throw StudioSyncError.offline
                }
                throw StudioSyncError.offline
            }
        }
        do {
            let verified = try await studioRead(path, scope: scope)
            guard verified.mountID == previous.mountID, verified.digest == digest else { throw StudioSyncError.conflict }
            return verified
        } catch let error as StudioSyncError {
            throw error
        } catch {
            try Task.checkCancellation()
            if Task.isCancelled { throw CancellationError() }
            if StudioSaveDiagnostics.isTransientRemote(error) { throw StudioSyncError.offline }
            throw error
        }
    }
}
#endif
