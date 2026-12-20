// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import CoreGraphics
import Foundation
import Observation
import FloeTools
import FloeWorkbench

public enum MediaComparisonMode: String, CaseIterable, Sendable, Hashable {
    case off, split, holdOriginal, sideBySide
}

/// UI-session bridge between the existing `MediaV2Session` and the pure
/// Studio media planner. It owns only ephemeral view state, staged relink
/// scopes and the before/after baseline; every edit still commits through
/// `MediaV2Session.apply` with per-object and document CAS.
@MainActor @Observable final class MediaV2WorkbenchController {
    let session: MediaV2Session
    private(set) var assetStatuses: [MediaAssetInspection] = []
    private(set) var verifyHashes = false
    private(set) var isWorking = false
    /// User-facing recovery message when a relink is rejected because the
    /// project or same-ID asset changed while the picker/copy was in flight.
    private(set) var relinkNotice: String?
    var comparisonMode: MediaComparisonMode = .off
    private(set) var baselineProject: MediaProject?
    private(set) var beforeImage: CGImage?
    private(set) var isRenderingBefore = false
    private(set) var expandedGroupIDs: Set<UUID> = []
    private var groupChildren: [UUID: [UUID]] = [:]
    private var started = false
    private var beforeRenderToken = UUID()
    @ObservationIgnored private var beforeRenderTask: Task<Void, Never>?
    #if DEBUG
    /// Deterministic test seam invoked after the replacement file is staged
    /// and before the commit fence is re-checked.
    var onDidStageRelinkForTesting: (@MainActor () async throws -> Void)?
    #endif

    init(session: MediaV2Session) {
        self.session = session
    }

    var selectedClipSet: Set<UUID> {
        if !session.selectedClipIDs.isEmpty { return session.selectedClipIDs }
        return session.selectedClipID.map { [$0] } ?? []
    }

    var selectedLayerSet: Set<UUID> { session.selectedLayerSet }

    func start() {
        guard !started else { return }
        started = true
        if baselineProject == nil { baselineProject = session.project }
        let saved = MediaWorkbenchSelectionStore.load(root: session.root, projectID: session.id)
        let restored = MediaWorkbenchSelectionStore.restore(saved, in: session.document)
        session.selectedLayerID = restored.selectedID
        session.selectedLayerIDs = restored.selectedIDs
        session.multipleLayerSelection = restored.multiple
        if session.imageWarpDraft == nil { session.selection = restored.selection }
        expandedGroupIDs = restored.expanded
        groupChildren = restored.groupChildren
        refreshAssets()
    }

    func refreshAssets(verify: Bool? = nil) {
        if let verify { verifyHashes = verify }
        assetStatuses = MediaWorkbenchAssetInspector.inspectAll(in: session.document, root: session.root, verifyHash: verifyHashes)
    }

    func preflight() -> MediaExportPreflightReport {
        MediaWorkbenchExportPreflight.evaluate(project: session.project, root: session.root,
            saving: session.saving, pendingSubmissions: session.pendingSubmissions,
            processingTool: session.processingTool, rendering: session.rendering,
            hasUnappliedWarp: session.hasUnappliedImageWarp, verifyHashes: verifyHashes)
    }

    // MARK: - Selection memory & grouping

    func toggleGroupExpanded(_ id: UUID) {
        if expandedGroupIDs.contains(id) { expandedGroupIDs.remove(id) } else { expandedGroupIDs.insert(id) }
        persistSelection()
    }

    func selectLayer(_ layer: MediaPreparedLayer, extending: Bool = false) {
        if extending || session.multipleLayerSelection {
            session.multipleLayerSelection = true
            if session.selectedLayerIDs.contains(layer.id), session.selectedLayerID != layer.id {
                session.selectedLayerIDs.remove(layer.id)
            } else {
                session.selectedLayerIDs.insert(layer.id)
                session.selectedLayerID = layer.id
            }
        } else {
            session.select(layer)
        }
        persistSelection()
    }

    func groupSelectedLayers() async {
        let ids = selectedLayerSet
        guard !ids.isEmpty, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            var input = MediaV2ToolInput()
            input.objectIDs = Array(ids); input.expectedRevision = session.document.revision
            let primary = session.selectedLayerID
            let before = Set(session.document.layers.map(\.id))
            _ = try await session.performTool("image.group-layer", input: input, actor: .user)
            if let groupID = session.selectedLayerID, !before.contains(groupID) {
                var children = session.document.layers.filter { $0.parentID == groupID }.map(\.id)
                if let primary, let index = children.firstIndex(of: primary) {
                    children.remove(at: index)
                    children.append(primary)
                }
                groupChildren[groupID] = children
                session.selectedLayerIDs = [groupID]
                session.multipleLayerSelection = false
                expandedGroupIDs.insert(groupID)
            }
            persistSelection()
        } catch { session.diagnostic = error.localizedDescription }
    }

    func ungroup(_ group: MediaPreparedLayer) async {
        guard group.contentKind == .group, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let children = session.document.layers.filter { $0.parentID == group.id }.map(\.id)
            groupChildren[group.id] = children
            var input = MediaV2ToolInput()
            input.objectID = group.id; input.flag = false; input.expectedRevision = session.document.revision
            _ = try await session.performTool("image.group-layer", input: input, actor: .user)
            session.multipleLayerSelection = children.count > 1
            session.selectedLayerIDs = Set(children)
            session.selectedLayerID = children.last
            persistSelection()
        } catch { session.diagnostic = error.localizedDescription }
    }

    func undo() async { await restoreHistory(redo: false) }
    func redo() async { await restoreHistory(redo: true) }

    private func restoreHistory(redo: Bool) async {
        guard !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        if let tail = session.submissionTail { await tail.value }
        if session.imageWarpDraft != nil {
            if redo { session.redo() } else { session.undo() }
            return
        }
        let snapshot = captureSelection()
        let entry = redo ? session.project.preparedJournal?.nextRedo : session.project.preparedJournal?.nextUndo
        guard let entry else { return }
        do {
            _ = try await session.restoreManagedHistory(redo: redo, groupID: entry.id,
                expectedRevision: snapshot.revision, cancellation: CancellationToken(), validateOwner: {})
            recoverSelection(snapshot)
            persistSelection()
        } catch { session.diagnostic = error.localizedDescription }
    }

    private func recoverSelection(_ snapshot: MediaSelectionRestoreState) {
        let restored = MediaWorkbenchSelectionStore.restore(snapshot, in: session.document)
        session.selectedLayerID = restored.selectedID
        session.selectedLayerIDs = restored.selectedIDs
        session.multipleLayerSelection = restored.multiple
        session.selection = restored.selection
    }

    // The canvas toolbar also invokes the session's native history directly.
    func documentDidChange() {
        refreshAssets()
        if session.selectedLayerID == nil, session.imageWarpDraft == nil,
           let snapshot = MediaWorkbenchSelectionStore.load(root: session.root, projectID: session.id),
           let id = snapshot.selectedLayerID, groupChildren[id] != nil, session.document.layer(id) == nil {
            recoverSelection(snapshot)
        }
        persistSelection()
    }

    private func captureSelection() -> MediaSelectionRestoreState {
        MediaWorkbenchSelectionStore.capture(projectID: session.id, revision: session.document.revision,
            selectedLayerID: session.selectedLayerID, selectedLayerIDs: session.selectedLayerIDs,
            multipleLayerSelection: session.multipleLayerSelection, selection: session.selection,
            expandedGroupIDs: expandedGroupIDs, groupChildren: groupChildren)
    }

    func persistSelection() {
        try? MediaWorkbenchSelectionStore.save(captureSelection(), root: session.root)
    }

    // MARK: - Non-destructive masks

    func applySelectionAsMask() async {
        guard let layerID = session.selectedLayerID, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let ops = try MediaWorkbenchMaskPlanner.applySelection(session.selection, to: layerID, in: session.document)
            _ = try await session.apply(ops, expectedRevision: session.document.revision, actor: .user)
        } catch { session.diagnostic = error.localizedDescription }
    }

    func setMaskEnabled(_ enabled: Bool, inverted: Bool? = nil, on layerID: UUID) {
        session.submit { session in
            try MediaWorkbenchMaskPlanner.setEnabled(enabled, inverted: inverted, on: layerID, in: session.document).map(\.action)
        }
    }

    func clearMaskStrokes(on layerID: UUID) {
        session.submit { session in
            try MediaWorkbenchMaskPlanner.clearPaintedStrokes(on: layerID, in: session.document).map(\.action)
        }
    }

    func copyMask(from sourceID: UUID, to targetID: UUID) async {
        do {
            let ops = try MediaWorkbenchMaskPlanner.copyMask(from: sourceID, to: targetID, in: session.document)
            _ = try await session.apply(ops, expectedRevision: session.document.revision, actor: .user)
        } catch { session.diagnostic = error.localizedDescription }
    }

    // MARK: - Missing asset relink

    /// Explicitly re-reads the durable project and refreshes asset inspections.
    func reloadAssets() async {
        do {
            try await session.reload()
            refreshAssets()
            session.refreshPreview()
        } catch {
            session.diagnostic = error.localizedDescription
        }
    }

    /// Stages the picked replacement through the existing descriptor-relative
    /// importer, then commits `.replaceAsset` under the ORIGINAL session and
    /// asset CAS captured before staging. If the assistant or a later edit
    /// changed the project or same-ID asset while the picker/copy was in
    /// flight, the commit fails closed, reloads the latest state and asks the
    /// user to re-select instead of overwriting the newer edit. On any failure
    /// before commit, the staged copy is removed by `MediaV2ImportScope`.
    func relink(asset: MediaAssetReference, to url: URL) async throws {
        guard !isWorking, !session.saving, !session.hasPendingSubmissions, !session.processingTool,
              session.compoundScopeID == nil else {
            throw MediaPreparedCoreError.conflict(WorkbenchText.t(
                "请等待当前编辑完成后再重新链接素材。", "Wait for the current edit to finish before relinking an asset."))
        }
        if let reason = session.unappliedImageWarpReason { throw MediaPreparedCoreError.conflict(reason) }
        isWorking = true
        relinkNotice = nil
        defer { isWorking = false }

        do {
            let expectation = try MediaRelinkExpectation(asset: asset, in: session.document)
            let permit = try await session.store.beginOperationPermit(projectID: session.id)
            defer { permit?.release() }
            try permit?.validate()
            try expectation.validate(in: session.document)
            try await verifyDurableRelinkBase(expectation)

            let scope = MediaV2ImportScope(token: nil)
            let (staged, reference) = try await MediaV2ImportIO.stage(url, root: session.root, token: nil)
            scope.add(staged)
            #if DEBUG
            if let onDidStageRelinkForTesting { try await onDidStageRelinkForTesting() }
            #endif
            let replacement = MediaAssetReference(id: asset.id, kind: reference.kind, relativePath: reference.relativePath,
                originalName: reference.originalName, byteCount: reference.byteCount,
                contentHash: reference.contentHash, metadata: reference.metadata)

            try expectation.validate(in: session.document)
            let operations = try MediaWorkbenchAssetInspector.relinkOperations(
                expectation: expectation, replacement: replacement, in: session.document)
            try scope.validate(); try permit?.validate()
            try await verifyDurableRelinkBase(expectation)
            _ = try await session.apply(operations, expectedRevision: expectation.expectedDocumentRevision, actor: .user,
                didCommit: { scope.didCommit() },
                validateOwner: {
                    try expectation.validate(in: self.session.document)
                    try scope.validate(); try permit?.validate()
                    try await self.verifyDurableRelinkBase(expectation)
                })
            refreshAssets()
            session.refreshPreview()
        } catch {
            await handleRelinkFailure(error, assetID: asset.id)
            throw Self.relinkError(error, assetID: asset.id, session: session)
        }
    }

    private func verifyDurableRelinkBase(_ expectation: MediaRelinkExpectation) async throws {
        guard session.id == expectation.projectID,
              let stored = try await session.store.loadProject(id: session.id),
              stored.id == session.id,
              let prepared = stored.prepared else {
            throw MediaPreparedCoreError.documentChanged
        }
        try expectation.validate(in: prepared)
    }

    private static func isRelinkConflict(_ error: any Error, session: MediaV2Session) -> Bool {
        if session.hasUnappliedImageWarp { return false }
        if let engine = error as? MediaWorkbenchEngineError {
            if case .staleAsset = engine { return true }
            return false
        }
        guard let core = error as? MediaPreparedCoreError else { return false }
        switch core {
        case .documentChanged, .staleObject, .busyObject, .unknownObject, .conflict:
            return true
        default:
            return false
        }
    }

    private static func relinkError(_ error: any Error, assetID: UUID, session: MediaV2Session) -> any Error {
        isRelinkConflict(error, session: session) ? MediaWorkbenchEngineError.staleAsset(assetID) : error
    }

    private func handleRelinkFailure(_ error: any Error, assetID: UUID) async {
        guard Self.isRelinkConflict(error, session: session) else { return }
        if !session.saving {
            do { try await session.reload() }
            catch { session.diagnostic = error.localizedDescription }
        }
        refreshAssets()
        relinkNotice = MediaWorkbenchEngineError.staleAsset(assetID).errorDescription
    }

    // MARK: - Batch clips

    func applyBatchClip(_ edit: MediaClipBatchEdit) async {
        let ids = selectedClipSet
        guard !ids.isEmpty, !isWorking else { return }
        isWorking = true
        defer { isWorking = false }
        do {
            let before = Set(session.document.trackGraph.tracks.flatMap(\.clips).map(\.id))
            let operations = try MediaWorkbenchClipBatchPlanner.plan(edit, clipIDs: ids, in: session.document)
            _ = try await session.apply(operations, expectedRevision: session.document.revision, actor: .user)
            let after = Set(session.document.trackGraph.tracks.flatMap(\.clips).map(\.id))
            let surviving = ids.intersection(after)
            let added = after.subtracting(before)
            session.selectedClipIDs = surviving.union(added)
            session.selectedClipID = session.selectedClipIDs.sorted { $0.uuidString < $1.uuidString }.last
            session.multipleClipSelection = session.selectedClipIDs.count > 1
            refreshAssets()
        } catch { session.diagnostic = error.localizedDescription }
    }

    // MARK: - Before / after

    func setComparisonMode(_ mode: MediaComparisonMode) {
        comparisonMode = mode
        if mode != .off, beforeImage == nil { Task { await renderBaseline() } }
        if mode == .off { session.colorShowsOriginal = false }
    }

    func resetBaselineToCurrent() {
        beforeRenderTask?.cancel()
        beforeRenderTask = nil
        beforeRenderToken = UUID()
        isRenderingBefore = false
        baselineProject = session.project
        beforeImage = nil
        if comparisonMode != .off { Task { await renderBaseline() } }
    }

    func renderBaseline() async {
        guard beforeImage == nil else { return }
        if let beforeRenderTask { await beforeRenderTask.value; return }
        let token = UUID()
        beforeRenderToken = token
        let task = Task { await self.renderBaseline(token: token) }
        beforeRenderTask = task
        await task.value
        if beforeRenderToken == token { beforeRenderTask = nil }
    }

    private func renderBaseline(token: UUID) async {
        guard token == beforeRenderToken, !Task.isCancelled else { return }
        guard let baseline = baselineProject, let canvas = baseline.canvas ?? baseline.prepared?.canvas else { return }
        isRenderingBefore = true
        defer { if beforeRenderToken == token { isRenderingBefore = false } }
        let root = session.root
        let liveAssets = session.document.assets
        let renderer = session.imageRenderer
        let size = CGSize(width: canvas.width, height: canvas.height)
        do {
            let baseURLs = Dictionary(uniqueKeysWithValues: baseline.assets.compactMap { asset -> (UUID, URL)? in
                let (url, status) = MediaWorkbenchAssetInspector.resolve(asset, root: root)
                guard status == .available, let url else { return nil }
                return (asset.id, url)
            })
            let liveURLs = Dictionary(uniqueKeysWithValues: liveAssets.compactMap { asset -> (UUID, URL)? in
                let (url, status) = MediaWorkbenchAssetInspector.resolve(asset, root: root)
                guard status == .available, let url else { return nil }
                return (asset.id, url)
            })
            let image = try await renderer.render(project: baseline, canvas: size,
                resolveAsset: { baseURLs[$0] ?? liveURLs[$0] }, previewMaxEdge: 2048)
            try Task.checkCancellation()
            guard beforeRenderToken == token else { return }
            beforeImage = image
        } catch is CancellationError {
        } catch {
            guard beforeRenderToken == token else { return }
            session.diagnostic = error.localizedDescription
        }
    }
}
#endif
