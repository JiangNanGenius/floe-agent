// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD
import FloeBuildingCAD
import FloeBuildingWorkspace
import FloeBuildingUI
import FloeInteriorCore

enum CabinetPositionError: LocalizedError {
    case previousVersion, missingDesign, drawingChanged
    var errorDescription: String? {
        let zh = Locale.current.language.languageCode?.identifier == "zh"
        switch self {
        case .previousVersion:
            return zh ? "旧版无法保留柜体位置，请另存当前版本。" :
                "Save a current-version copy to retain cabinet positions."
        case .drawingChanged:
            return zh ? "历史图纸缺失或已变更。已保留当前位置和图纸。" :
                "A previous drawing is missing or changed. The current position and drawings were kept."
        case .missingDesign:
            return zh ? "请先在柜体设计中保存入室方案。" : "Save a cabinet design for placement first."
        }
    }
}

// Only the second, explicit room transfer action can omit a travel path.
struct CabinetReinstallation: Identifiable {
    let id = UUID()
    let source: FloeBuildingCADCabinetPlacement
    let destination: FloeBuildingCADCabinetPlacement
    let request: BuildingWorkbenchCheckpoint
    let roomName: String
}

// A resize may contain many sketch and feature commands. Swap a single native
// checkpoint on undo/redo, including any newer redo steps, never replay panels.
struct BuildingCabinetHistory: Equatable {
    let id = UUID()
    let target: CADEditCheckpoint
    let previous: FloeBuildingCADManifest
    let expected: FloeBuildingCADManifest
    var needsDrawingRead: Bool { previous.sheets.contains { !expected.sheets.contains($0) } }
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
}

@MainActor extension BuildingEditorProjectSession {
    func verifyCabinetRooms(_ model: CADBuildingDocument?) throws {
        let placed = cad.manifest.cabinets.filter { $0.placement != nil }
        guard !placed.isEmpty else { return }
        guard let model else { throw BuildingEditorProjectError.staleBuilding }
        let joints = try nativeDocument.authoredBuildingJoints(model)
        for item in placed {
            guard let pose = item.placement else { continue }
            try cad.validateCabinetBinding(item)
            let boards = try BuildingRoomPolicy.containedPanels(pose, corners: item.roomCorners(), in: model)
            // A short wall can cross the interior without changing any room
            // boundary. Never rely on the outer space rectangle alone.
            guard let level = model.storeys.first(where: { $0.id == pose.storeyID }) else {
                throw BuildingEditorProjectError.staleBuilding
            }
            for wall in model.elements where wall.storeyID == level.id && wall.kind == .wall {
                let run = joints.runs[wall.id]
                let a = run?.a ?? wall.a, b = run?.b ?? wall.b
                guard a.count == 2, b.count == 2 else { throw BuildingRoomClearance.Conflict.geometry }
                let bottom = level.elevationMM + wall.baseOffsetMM
                let barrier = BuildingRoomClearance.Wall(a: .init(a[0],a[1]), b: .init(b[0],b[1]),
                    width: wall.thicknessMM, low: bottom, high: bottom + wall.heightMM, doors: [])
                try barrier.check(boards, old: [], from: .zero)
            }
        }
    }

    func cabinetInput() async throws -> BuildingWorkbenchCheckpoint {
        let token = mountID
        let initial = try await workspace.snapshot()
        let design: BuildingCabinetDesign
        if let payload = try await workspace.component(.cabinet, projectID: projectID) {
            design = try JSONDecoder().decode(BuildingCabinetDesign.self, from: payload)
        } else if cad.manifest.cabinets.count == 1, let existing = cad.manifest.cabinets.first {
            design = .init(recipe: existing.recipe, manualNotes: cad.manifest.sheet(cabinetID: existing.cabinetID)?.manualNotes ?? [])
        } else { throw CabinetPositionError.missingDesign }
        let final = try await workspace.snapshot()
        guard !closed, token == mountID, initial.project.id == projectID, final.project.id == projectID,
              initial.project.revision == final.project.revision else { throw BuildingWorkspaceError.concurrentSnapshot }
        return .init(projectID: projectID, recordsRevision: final.project.revision,
                     cabinetRecipe: design.recipe, cabinetNotes: design.manualNotes,
                     cabinetDimensionPresentation: design.dimensionPresentation)
    }

    // Only the target's changed drawings need package reads. Assembly and
    // exploded pages normally share a package. Validate its bytes once.
    private func checkTargetDrawings(_ step: BuildingCabinetHistory) async throws {
        var files = [URL: FloeBuildingCADNativeIdentity]()
        func record(_ scope: String, _ path: String?, _ identity: FloeBuildingCADNativeIdentity?) throws {
            if scope == "project", path == nil { return }
            guard scope == "verified-snapshot", let path, let identity else {
                throw CabinetPositionError.drawingChanged
            }
            let url = try cad.snapshotURL(for: path)
            if let prior = files[url], prior != identity { throw CabinetPositionError.drawingChanged }
            files[url] = identity
        }
        for sheet in step.previous.sheets where !step.expected.sheets.contains(sheet) {
            guard let cabinet = step.previous.cabinet(id: sheet.cabinetID) else {
                throw CabinetPositionError.drawingChanged
            }
            func validate(_ binding: FloeBuildingCADCabinetBinding?, _ source: FloeBuildingCADNativeIdentity?) throws {
                guard cabinet.placement != nil else { return }
                guard let binding, binding.placement == nil, binding.recipe == cabinet.recipe,
                      binding.panelBindings == cabinet.panelBindings, source == cabinet.updatedAtIdentity
                else { throw CabinetPositionError.drawingChanged }
            }
            try validate(sheet.snapshotCabinetBinding, sheet.sourceCabinetUpdatedAtIdentity)
            try record(sheet.documentScope, sheet.snapshotRelativePath, sheet.snapshotIdentity)
            for page in sheet.detailSheets ?? [] {
                guard page.cabinetID == cabinet.cabinetID else { throw CabinetPositionError.drawingChanged }
                try validate(page.snapshotCabinetBinding, page.sourceCabinetUpdatedAtIdentity)
                try record(page.documentScope, page.snapshotRelativePath, page.snapshotIdentity)
            }
        }
        for (url, expected) in files {
            try Task.checkCancellation()
            guard let stored = await FloeCADDocument.storedIdentity(at: url),
                  stored.revision == expected.revision, stored.contentSHA256 == expected.contentSHA256,
                  stored.modelSHA256 == expected.modelSHA256 else { throw CabinetPositionError.drawingChanged }
        }
    }

    @discardableResult
    func checkedPlanHistory(undo: Bool, expectedChangeCount: Int, expectedWallRevision: Int,
                            active: () -> Bool = { true }) async throws -> BuildingWallEditResult {
        guard !busy, !closed, furniture?.busy != true, active(),
              nativeDocument.buildingChangeCount == expectedChangeCount, state.wallRevision == expectedWallRevision,
              let entry = undo ? wallUndoRecords.last : wallRedoRecords.last else {
            throw BuildingEditorProjectError.staleBuilding
        }
        let mount = mountID
        if let step = entry.cabinet, step.needsDrawingRead {
            busy = true
            defer { busy = false }
            try await checkTargetDrawings(step)
        }
        try Task.checkCancellation()
        guard !closed, mountID == mount, !busy, furniture?.busy != true, active(),
              (undo ? wallUndoRecords.last : wallRedoRecords.last) == entry,
              nativeDocument.buildingChangeCount == expectedChangeCount, state.wallRevision == expectedWallRevision
        else { throw BuildingEditorProjectError.staleBuilding }
        checkedCabinetStep = entry.cabinet?.id
        defer { checkedCabinetStep = nil }
        if undo {
            return try undoWallChange(expectedChangeCount: expectedChangeCount, expectedWallRevision: expectedWallRevision)
        }
        return try redoWallChange(expectedChangeCount: expectedChangeCount, expectedWallRevision: expectedWallRevision)
    }

    func restoreCabinet(_ step: BuildingCabinetHistory) throws -> BuildingCabinetHistory {
        guard !step.needsDrawingRead || checkedCabinetStep == step.id else {
            throw CabinetPositionError.drawingChanged
        }
        let current = cad.manifest
        let model = try cad.building()
        guard !nativeDocument.hasUnfinishedBuildingDraftingInput,
              model?.id == step.previous.building?.buildingID,
              step.previous.building?.rooms == current.building?.rooms,
              current.cabinets == step.expected.cabinets, current.sheets == step.expected.sheets,
              current.furniture == step.expected.furniture,
              current.building?.rooms == step.expected.building?.rooms else {
            throw BuildingEditorProjectError.staleBuilding
        }
        let inverse = BuildingCabinetHistory(target: nativeDocument.captureEditCheckpoint(),
                                             previous: current, expected: step.previous)
        let count = nativeDocument.buildingChangeCount
        nativeDocument.restoreEditCheckpoint(step.target)
        guard nativeDocument.buildingChangeCount != count, try cad.building() == model else {
            throw BuildingEditorProjectError.staleBuilding
        }
        var next = current
        next.cabinets = step.previous.cabinets
        next.sheets = step.previous.sheets
        try cad.installManifest(next)
        try verifyCabinetRooms(cad.building())
        for item in next.cabinets where item.placement == nil && item != current.cabinet(id: item.cabinetID) {
            try cad.validateCabinetBinding(item)
        }
        return inverse
    }

    // Called under the editor's original busy gate after checking Records.
    func commitPositionedCabinet(_ request: BuildingWorkbenchCheckpoint,
                                 pose: FloeBuildingCADCabinetPlacement,
                                 expected: BuildingWallSnapshot?, mount: UUID,
                                 reinstall: CabinetReinstallation? = nil) async throws {
        let snapshot = try wallSnapshot()
        guard !closed, mountID == mount, expected == nil || expected == snapshot,
              state.wallRevision < Int.max, !nativeDocument.hasUnfinishedBuildingDraftingInput,
              let model = try cad.building() else { throw BuildingEditorProjectError.staleBuilding }
        let recipe = request.cabinetRecipe
        let assembly = try CabinetBuilder.build(recipe)
        let before = cad.manifest
        let old = before.cabinet(id: recipe.id)
        if let old { try cad.validateCabinetBinding(old) }
        try verifyCabinetRooms(model)
        let policy = try roomPolicy(floor: pose.storeyID, snapshot: snapshot,
                                    building: model, excludingCabinet: recipe.id)
        var start = old
        if let reinstall {
            guard expected != nil, reinstall.source == start?.placement, reinstall.destination == pose,
                  reinstall.source.roomID != pose.roomID,
                  reinstall.request.cabinetRecipe == recipe, reinstall.request.projectID == projectID,
                  reinstall.request.recordsRevision == request.recordsRevision else {
                throw BuildingEditorProjectError.staleBuilding
            }
            start = nil
        } else if old?.recipe != recipe, let prior = start?.placement {
            guard prior.roomID == pose.roomID, prior.storeyID == pose.storeyID else {
                throw BuildingRoomClearance.Conflict.crossing
            }
        }
        try policy.validateCabinet(pose, corners: pose.panelCorners(assembly), in: model, from: start)
        let changed = old?.recipe != recipe || old?.placement != pose
        let sheet = before.sheet(cabinetID: recipe.id)
        guard changed || (sheet != nil && sheet?.manualNotes != request.cabinetNotes) else { return }
        try Task.checkCancellation()
        let checkpoint = nativeDocument.captureEditCheckpoint()
        let prior = state
        let dirty = stateChanged
        applyingCabinet = true
        defer { applyingCabinet = false }
        var owned: Int?
        do {
            let result: FloeBuildingCADCabinetBinding
            if let old {
                if changed {
                    let updated = try await cad.updateCabinet(recipe: recipe, binding: old, placement: pose,
                                                              refreshSheet: false)
                    result = updated.cabinet
                } else { result = old }
            } else { result = try await cad.createCabinet(recipe, placement: pose) }
            let generation = nativeDocument.buildingChangeCount
            owned = generation
            try policy.validateCabinet(pose, corners: result.roomCorners(), in: model, from: start)
            if let sheet {
                _ = try await cad.refreshCombinationSheet(cabinet: result, sheet: sheet,
                                                          manualNotes: request.cabinetNotes)
            }
            try Task.checkCancellation()
            let metadata = try await workspace.snapshot()
            guard !closed, mountID == mount, nativeDocument.buildingChangeCount == generation,
                  metadata.project.id == projectID, metadata.project.revision == request.recordsRevision,
                  state.wallRevision == snapshot.wallRevision, try cad.building() == model else {
                throw BuildingEditorProjectError.staleBuilding
            }
            try cad.validateCabinetBinding(result)
            state.wallRevision += 1
            try retainNativeReferences()
            _ = try state.encoded()
            let rooms = before.building?.rooms ?? []
            let step = BuildingCabinetHistory(target: checkpoint, previous: before, expected: cad.manifest)
            wallUndoRecords.append(.init(beforeFinishes: state.wallFinishes, afterFinishes: state.wallFinishes,
                                         beforeBuilding: model, afterBuilding: model,
                                         beforeRooms: rooms, afterRooms: rooms, geometryChanged: true, cabinet: step))
            let checkpoints = wallUndoRecords.indices.filter { wallUndoRecords[$0].cabinet != nil }
            if checkpoints.count > 4 { wallUndoRecords.removeFirst(checkpoints[0] + 1) }
            if wallUndoRecords.count > 256 { wallUndoRecords.removeFirst(wallUndoRecords.count - 256) }
            if generation == snapshot.changeCount, wallRedoRecords.contains(where: { $0.furniture?.placementID != nil }) {
                nativeDocument.discardBuildingPlacementRedo()
            }
            wallRedoRecords.removeAll()
            lastObservedWallChangeCount = generation
        } catch {
            // Before return the adapter owns rollback. After return only
            // snapshot sheets may be written. Never overwrite a later CAD edit.
            if let owned {
                guard !closed, mountID == mount, !nativeDocument.isReadOnly,
                      nativeDocument.buildingChangeCount == owned else {
                    clearWallHistory()
                    throw BuildingEditorProjectError.staleBuilding
                }
                nativeDocument.restoreEditCheckpoint(checkpoint)
                try cad.installManifest(before)
                state = prior
                stateChanged = dirty
                try verifyCabinetRooms(model)
            } else if let failure = error as? FloeBuildingCADError, case .rollbackFailed = failure {
                clearWallHistory()
                throw error
            }
            lastObservedWallChangeCount = nativeDocument.buildingChangeCount
            throw error
        }
    }
}
#endif
