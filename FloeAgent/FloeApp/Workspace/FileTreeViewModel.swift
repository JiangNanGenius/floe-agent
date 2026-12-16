// FloeApp — Lazy file tree view model.
//
// SPDX-License-Identifier: MPL-2.0
//
// See docs/ARCHITECTURE_AGENT_WORKSPACE.md §4: the directory tree lazily
// loads children through WorkspaceFileService.listDirectory (200-entry
// pages) and filters through WorkspaceFileService.search. Every file
// access goes through WorkspacePathGuard inside the service.

#if canImport(SwiftUI) && canImport(UIKit)
import Foundation
import SwiftUI
import FloeWorkspace
import FloeTools
import FloeCore
import FloeCAD

/// One node in the lazily loaded directory tree.
struct FileTreeNode: Identifiable, Hashable, Sendable {
    /// Workspace-relative path ("" only for the synthetic root).
    let relativePath: String
    let name: String
    let isDirectory: Bool
    let size: Int64
    /// Lazily loaded children; nil = not loaded yet, [] = loaded & empty.
    var children: [FileTreeNode]?
    var isBoundStudioVideo = false

    var id: String { relativePath }

    /// Native CAD is a directory on disk, but one editable document in the
    /// browser. Keep its physical kind for copy/delete/archive operations.
    var isCADDocumentPackage: Bool {
        isDirectory && (name as NSString).pathExtension.lowercased() == "floecad"
    }

    var isWorkspaceVideoPackage: Bool {
        isDirectory && isBoundStudioVideo
    }
    var isBrowsableDirectory: Bool { isDirectory && !isCADDocumentPackage && !isWorkspaceVideoPackage && ProfessionalFormat(path: name) != .building }
}

struct VisibleFileTreeNode: Identifiable, Sendable {
    let node: FileTreeNode
    let depth: Int
    var id: String { node.id }
}

struct FileTreeDeletionBatch: Identifiable, Sendable {
    let id = UUID()
    let scope: WorkspaceFileActionScope
    let requests: [WorkspaceFileDeletionRequest]
}

/// Drives the inspector's directory tree: lazy page loading plus a
/// debounced search that switches the tree into a flat hit list.
@MainActor
final class FileTreeViewModel: ObservableObject {

    /// Root-level nodes (loaded on appear / refresh).
    @Published private(set) var rootNodes: [FileTreeNode] = []
    @Published private(set) var loadedScope: WorkspaceFileActionScope?
    @Published private(set) var unavailableStudioRoot: String?
    @Published private(set) var managedStudioRoot: String?
    @Published private(set) var boundStudioVideos: Set<String> = []
    @Published private(set) var protectedStudioVideos: Set<String> = []
    @Published private(set) var searchScope: WorkspaceFileActionScope?
    /// Search hits while `query` is non-empty (flat list, not a tree).
    @Published private(set) var searchHits: [SearchHit] = []
    @Published private(set) var searchInProgress = false
    /// Current search text. Empty = tree mode.
    @Published var query = "" {
        didSet { scheduleSearch() }
    }
    @Published private(set) var isLoading = false
    @Published private(set) var errorMessage: String?
    @Published private(set) var expandedDirectoryPaths: Set<String> = []

    private let center: WorkspaceCenter
    var deletionCenter: WorkspaceCenter { center }
    private var searchTask: Task<Void, Never>?
    deinit { searchTask?.cancel() }

    init(center: WorkspaceCenter) {
        self.center = center
    }

    var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var visibleNodes: [VisibleFileTreeNode] {
        func append(_ nodes: [FileTreeNode], depth: Int, into result: inout [VisibleFileTreeNode]) {
            for node in nodes {
                result.append(VisibleFileTreeNode(node: node, depth: depth))
                if node.isBrowsableDirectory,
                   expandedDirectoryPaths.contains(node.relativePath), let children = node.children {
                    append(children, depth: depth + 1, into: &result)
                }
            }
        }
        var result: [VisibleFileTreeNode] = []
        append(rootNodes, depth: 0, into: &result)
        return result
    }

    // MARK: - Loading

    /// Loads (or reloads) the first page of the root directory.
    func loadRoot() async {
        guard center.fileService != nil else {
            loadedScope = nil
            unavailableStudioRoot = nil
            managedStudioRoot = nil
            boundStudioVideos = []
            protectedStudioVideos = []
            rootNodes = []
            return
        }
        isLoading = true
        defer { isLoading = false }
        do {
            let scope = try WorkspaceFileActionScope(center: center)
            let page = try await center.listDirectory(relativePath: ".")
            let candidateName = "Floe Studio " + String(scope.workspaceID.uuidString.prefix(8))
            var managed: String?
            var unavailable: String?
            var protected: Set<String> = []
            if page.entries.contains(where: { $0.name == candidateName && $0.isDirectory }) {
                do {
                    managed = try await StudioWorkspaceVideoService.managedRootForNativeUI(
                        center: center, expectedScope: scope, environment: center.environment)
                    if managed != nil {
                        protected = try await StudioWorkspaceVideoService.protectedVideoPathsForNativeUI(
                            center: center, expectedScope: scope, environment: center.environment)
                    }
                } catch PersonalContentError.changedDocument {
                    // Keep the replaced Studio tree inaccessible without hiding its siblings.
                    unavailable = candidateName
                }
            }
            try Task.checkCancellation()
            try scope.validate(center)
            loadedScope = scope
            unavailableStudioRoot = unavailable
            if unavailable != nil { searchHits.removeAll { isUnavailableStudioPath($0.relativePath) } }
            managedStudioRoot = managed
            // This is an index hint only. The target package is verified
            // again before it enters the native editor.
            boundStudioVideos = protected
            protectedStudioVideos = protected
            rootNodes = page.entries.map { Self.node(from: $0, boundStudioVideos: protected) }
            expandedDirectoryPaths = []
            errorMessage = nil
        } catch {
            rootNodes = []
            loadedScope = nil
            unavailableStudioRoot = nil
            managedStudioRoot = nil
            boundStudioVideos = []
            protectedStudioVideos = []
            errorMessage = error.localizedDescription
        }
    }

    /// Lazily loads a directory's children on first disclosure.
    func loadChildren(of node: FileTreeNode) async -> [FileTreeNode] {
        guard node.isBrowsableDirectory, !isUnavailableStudioPath(node.relativePath), center.fileService != nil else { return [] }
        do {
            guard let scope = loadedScope else { throw WorkspaceFileDeletionError.changed }
            try scope.validate(center)
            let page = try await center.listDirectory(relativePath: node.relativePath)
            try scope.validate(center)
            return page.entries.map { Self.node(from: $0, boundStudioVideos: boundStudioVideos) }
        } catch {
            errorMessage = error.localizedDescription
            return []
        }
    }

    func toggleDirectory(_ node: FileTreeNode) async {
        guard node.isBrowsableDirectory else { return }
        if expandedDirectoryPaths.contains(node.relativePath) {
            expandedDirectoryPaths.remove(node.relativePath)
            return
        }
        if node.children == nil {
            let children = await loadChildren(of: node)
            replaceNode(at: node.relativePath) { value in value.children = children }
        }
        expandedDirectoryPaths.insert(node.relativePath)
    }

    private func replaceNode(
        at path: String,
        transform: (inout FileTreeNode) -> Void
    ) {
        func replace(in nodes: inout [FileTreeNode]) -> Bool {
            for index in nodes.indices {
                if nodes[index].relativePath == path {
                    transform(&nodes[index])
                    return true
                }
                if var children = nodes[index].children,
                   replace(in: &children) {
                    nodes[index].children = children
                    return true
                }
            }
            return false
        }
        _ = replace(in: &rootNodes)
    }

    private static func node(from node: FileNode, boundStudioVideos: Set<String>) -> FileTreeNode {
        FileTreeNode(
            relativePath: node.relativePath,
            name: node.name,
            isDirectory: node.isDirectory,
            size: node.size,
            children: nil, isBoundStudioVideo: boundStudioVideos.contains(node.relativePath)
        )
    }

    func isUnavailableStudioPath(_ path: String) -> Bool {
        guard let root = unavailableStudioRoot else { return false }
        return path == root || path.hasPrefix(root + "/")
    }

    func isManagedStudioPath(_ path: String) -> Bool {
        if isUnavailableStudioPath(path) { return true }
        guard let root = managedStudioRoot else { return false }
        return path == root || protectedStudioVideos.contains(where: { path == $0 || path.hasPrefix($0 + "/") })
    }

    // MARK: - Mutations

    /// Creates a directory under `parent` and reloads the tree.
    func createDirectory(parent relativePath: String, name: String) async throws {
        let path = relativePath.isEmpty ? name : "\(relativePath)/\(name)"
        try center.createDirectory(relativePath: path)
        await loadRoot()
    }

    /// Production creation of a native `.floecad` document through the
    /// versioned package store. Both this file-tree flow and the agent
    /// `cad.document` create action share `NativeCADPackageCreation`, so the
    /// sanitized unique name, non-overwriting atomic commit and store
    /// read-back are identical. Refuses cloud/network workspaces (native CAD
    /// commits packages locally); the created relative path is returned so
    /// the caller can select it.
    @discardableResult
    func createNativeCADDocument(parent relativePath: String, name: String) async throws -> String {
        let targetParent = relativePath.isEmpty ? "." : relativePath
        guard !center.isCloudWorkspacePath(targetParent),
              !center.isNetworkWorkspacePath(targetParent),
              let service = center.fileService else {
            throw FloeError.validationFailed(
                FloeL10n.l("workspace.file_tree_view.cad_needs_local_workspace"))
        }
        let stem = name.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
        guard !stem.isEmpty else {
            throw FloeError.validationFailed(
                FloeL10n.l("workspace.file_tree_view.cad_document_name"))
        }
        // The shared factory sanitizes the stem, unique-ifies against the
        // guarded root, commits atomically and reads the package back.
        let desiredRelative: String
        if relativePath.isEmpty {
            desiredRelative = "\(stem).floecad"
        } else {
            desiredRelative = "\(relativePath)/\(stem).floecad"
        }
        let receipt = try await NativeCADPackageCreation.create(
            service: service,
            desiredRelativePath: desiredRelative,
            explicitName: stem)
        await loadRoot()
        return receipt.relativePath
    }

    /// Deletes a node and reloads the tree.
    func deletionRequest(_ node: FileTreeNode, scope: WorkspaceFileActionScope?) async throws -> WorkspaceFileDeletionRequest {
        guard !isManagedStudioPath(node.relativePath) else { throw WorkspaceFileDeletionError.closeFirst }
        guard let scope else { throw WorkspaceFileDeletionError.changed }
        return try await WorkspaceFileDeletion.prepare(path: node.relativePath, scope: scope, center: center)
    }
    func delete(_ request: WorkspaceFileDeletionRequest) async throws {
        try WorkspaceFileDeletion.commit(request, center: center)
        await loadRoot()
        if isSearching { scheduleSearch() }
    }
    func delete(_ node: FileTreeNode, recursive: Bool = false) async throws {
        let request = try await deletionRequest(node, scope: loadedScope)
        try await delete(request)
    }

    /// Renames a node (a move within its parent directory).
    func rename(_ node: FileTreeNode, to newName: String) async throws {
        guard !isManagedStudioPath(node.relativePath) else { throw WorkspaceFileDeletionError.closeFirst }
        let parent = (node.relativePath as NSString).deletingLastPathComponent
        let destination = parent.isEmpty ? newName : "\(parent)/\(newName)"
        try center.move(from: node.relativePath, to: destination)
        await loadRoot()
    }

    func move(_ node: FileTreeNode, to path: String) async throws {
        guard !isManagedStudioPath(node.relativePath), !isManagedStudioPath(path) else { throw WorkspaceFileDeletionError.closeFirst }
        guard !center.isCloudWorkspacePath(node.relativePath), !center.isNetworkWorkspacePath(node.relativePath),
              !center.isCloudWorkspacePath(path), !center.isNetworkWorkspacePath(path) else {
            throw CocoaError(.featureUnsupported)
        }
        try center.move(from: node.relativePath, to: path)
        await loadRoot()
    }

    func exportURL(_ node: FileTreeNode) throws -> URL {
        guard !node.isDirectory, !center.isCloudWorkspacePath(node.relativePath),
              !center.isNetworkWorkspacePath(node.relativePath), let service = center.fileService else {
            throw CocoaError(.featureUnsupported)
        }
        let url = try service.guardResolver.resolve(node.relativePath)
        try service.guardResolver.assertReadableSize(url)
        return url
    }

    // MARK: - Compression (multi-select Compress)

    /// Root of the current task workspace; nil before a workspace is open.
    var workspaceRootURL: URL? {
        center.fileService?.guardResolver.rootURL ?? center.currentRootURL
    }

    /// Host URL for one tree node — files and directories alike — inside the
    /// current task workspace. Cloud/network paths keep refusing, exactly like
    /// every other local tree mutation.
    func workspaceURL(_ node: FileTreeNode) throws -> URL {
        guard !center.isCloudWorkspacePath(node.relativePath),
              !center.isNetworkWorkspacePath(node.relativePath),
              let service = center.fileService else {
            throw CocoaError(.featureUnsupported)
        }
        return try service.guardResolver.resolve(node.relativePath)
    }

    /// Whether a workspace-relative path already exists (archive destination
    /// conflict probe). Cloud/network paths answer true so a local archive can
    /// never overwrite a linked workspace entry.
    func pathExists(_ relativePath: String) -> Bool {
        guard !center.isCloudWorkspacePath(relativePath),
              !center.isNetworkWorkspacePath(relativePath),
              let root = workspaceRootURL else { return true }
        return FileManager.default.fileExists(atPath: root.appendingPathComponent(relativePath).path)
    }

    /// Collapses a selection to its top-most paths: a selected folder already
    /// includes its selected descendants, and the engine would otherwise
    /// refuse the duplicate entry names.
    static func selectionRoots(_ paths: Set<String>) -> [String] {
        paths.filter { path in !paths.contains { other in path.hasPrefix(other + "/") } }.sorted()
    }

    /// Progress of the in-flight Compress action, driven by the engine's own
    /// bounded scan/write callbacks.
    @Published private(set) var compressProgress: ArchiveProgress?

    /// Compresses the selected workspace items into one new archive at the
    /// workspace root through the shared `ArchiveBrowserService` — the same
    /// native engine every other archive operation uses, no second service.
    /// The destination must already be conflict-free (the surface resolves it
    /// with `WorkspaceArchiveCompression.uniqueName`); the tree is reloaded
    /// after a successful create.
    func compress(
        paths: Set<String>,
        destinationName: String,
        format: String,
        cancellation: CancellationToken
    ) async throws -> String {
        let roots = Self.selectionRoots(paths)
        guard !roots.isEmpty else {
            throw ArchiveBrowseError.failed("Select at least one item to compress.")
        }
        guard let root = workspaceRootURL else {
            throw CocoaError(.fileNoSuchFile)
        }
        for path in roots where center.isCloudWorkspacePath(path) || center.isNetworkWorkspacePath(path) {
            throw CocoaError(.featureUnsupported)
        }
        compressProgress = nil
        let service = ArchiveBrowserService(rootProvider: { root })
        do {
            let summary = try await service.createArchive(
                sources: roots,
                destinationFile: destinationName,
                format: format,
                rootURL: root,
                cancellation: cancellation,
                progress: { [weak self] value in
                    Task { @MainActor in
                        self?.compressProgress = value
                    }
                }
            )
            compressProgress = nil
            await loadRoot()
            return summary
        } catch {
            compressProgress = nil
            throw error
        }
    }

    func prepareDeletionBatch(_ paths: Set<String>, scope: WorkspaceFileActionScope?) async throws -> FileTreeDeletionBatch {
        guard let scope, !paths.isEmpty else { throw WorkspaceFileDeletionError.changed }
        guard !paths.contains(where: { isManagedStudioPath($0) }) else { throw WorkspaceFileDeletionError.closeFirst }
        try scope.validate(center)
        let roots = paths.filter { path in !paths.contains { other in path.hasPrefix(other + "/") } }.sorted()
        var requests: [WorkspaceFileDeletionRequest] = []
        for path in roots {
            try Task.checkCancellation()
            requests.append(try await WorkspaceFileDeletion.prepare(path: path, scope: scope, center: center))
        }
        try Task.checkCancellation(); try scope.validate(center)
        return FileTreeDeletionBatch(scope: scope, requests: requests)
    }

    /// Execution accepts only versions frozen BEFORE the confirmation opened.
    /// Neither a new selection nor loadedScope can retarget an approved batch.
    func deleteBatch(_ batch: FileTreeDeletionBatch) async -> [String: String] {
        var failures: [String: String] = [:]
        for request in batch.requests {
            do {
                try batch.scope.validate(center)
                guard request.scope == batch.scope else { throw WorkspaceFileDeletionError.changed }
                try WorkspaceFileDeletion.commit(request, center: center)
            } catch { failures[request.relativePath] = error.localizedDescription }
        }
        await loadRoot()
        if isSearching { scheduleSearch() }
        return failures
    }

    // MARK: - Search

    /// Debounced search: waits 300 ms after the last keystroke.
    private func scheduleSearch() {
        searchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            searchHits = []; searchScope = nil
            searchInProgress = false
            errorMessage = nil
            return
        }
        searchInProgress = true
        searchHits = []
        searchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled, let self else { return }
            defer { if !Task.isCancelled { self.searchInProgress = false } }
            guard let service = self.center.fileService else { return }
            let workspaceID = self.center.currentWorkspace?.id
            let actionScope = try? WorkspaceFileActionScope(center: self.center)
            let cancellation = CancellationToken()
            do {
                let hits = try await withTaskCancellationHandler {
                    try await Task.detached(priority: .userInitiated) {
                        var hits = try service.search(query: trimmed, in: "", cancellation: cancellation)
                        let matched = Set(hits.map(\.relativePath))
                        let names = try service.searchFileNames(query: trimmed, cancellation: cancellation)
                        for name in names where !name.hasSuffix("/") && !matched.contains(name) {
                            hits.append(SearchHit(relativePath: name, lineNumber: 0, context: (name as NSString).lastPathComponent))
                        }
                        return Array(hits.prefix(WorkspaceFileService.maxSearchHits))
                    }.value
                } onCancel: { cancellation.cancel() }
                guard !Task.isCancelled, self.center.currentWorkspace?.id == workspaceID else { return }
                guard let actionScope else { throw WorkspaceFileDeletionError.changed }
                try actionScope.validate(self.center)
                self.searchScope = actionScope
                self.searchHits = hits.filter { !self.isUnavailableStudioPath($0.relativePath) }
                self.errorMessage = nil
            } catch {
                guard !Task.isCancelled, self.center.currentWorkspace?.id == workspaceID else { return }
                self.searchHits = []
                self.errorMessage = error.localizedDescription
            }
        }
    }
}
#endif
