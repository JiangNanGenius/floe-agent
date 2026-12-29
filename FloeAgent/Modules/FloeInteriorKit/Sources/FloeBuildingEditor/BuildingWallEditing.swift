// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import CryptoKit
import FloeCAD
import FloeBuildingCAD
import FloeInteriorCore
import FloeBuildingRecords

/// A bounded view of the current native building walls plus the project-level
/// face finishes. Geometry is always the live CAD document; finishes are the
/// editor-state assignment keyed by the same wall IDs.
public struct BuildingWallSnapshot: Codable, Sendable, Equatable {
    public struct Storey: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String
        public let elevationMM: Double
        public let heightMM: Double
    }
    public struct Wall: Codable, Sendable, Equatable, Identifiable {
        public let id: UUID
        public let name: String
        public let storeyID: UUID
        public let a: [Double]
        public let b: [Double]
        public let thicknessMM: Double
        public let heightMM: Double
        public let baseOffsetMM: Double
        public let leftFinishID: String?
        public let rightFinishID: String?
        public let leftFinishName: String?
        public let rightFinishName: String?
        public let leftFinishColorHex: String?
        public let rightFinishColorHex: String?
    }
    public let recordsProjectID: ProjectID
    public let generationID: String?
    public let recordsRevision: Int
    public let changeCount: Int
    /// CAS token covering both geometry and face finishes. Finish-only edits
    /// advance this value even though the native building change count does
    /// not, so two concurrent finish edits cannot both pass the same fence.
    public let wallRevision: Int
    public let storeys: [Storey]
    public let walls: [Wall]
    public let finishCatalog: [InteriorWallFinish]
}

public struct BuildingWallEditResult: Sendable, Equatable {
    public let changeCount: Int
    public let wallRevision: Int
    public let wallID: UUID?
    public let generationID: String?
    public let recordsRevision: Int
}

public enum BuildingWallCommand: Sendable, Equatable {
    case addWall(storeyID: UUID?, a: [Double], b: [Double],
                 thicknessMM: Double?, heightMM: Double?, name: String?)
    case moveEndpoint(wallID: UUID, end: InteriorWallEndpoint, point: [Double])
    case updateWall(wallID: UUID, thicknessMM: Double?, heightMM: Double?, name: String?)
    case deleteWall(wallID: UUID)
    case setFinish(wallID: UUID, side: InteriorWallSide, finishID: String?)
    case swapFinishes(wallID: UUID)
}

/// One accepted wall command. The before/after finish arrays and native
/// Building models let undo restore both the native geometry and the
/// project-level faces. Native `changeCount` is monotonic (undo/redo advance
/// it rather than rewinding), so live generation fences use the change count
/// while the post-undo/redo check compares the actual restored Building model.
struct BuildingWallHistoryEntry: Equatable {
    let beforeFinishes: [InteriorWallFinishAssignment]
    let afterFinishes: [InteriorWallFinishAssignment]
    let beforeBuilding: CADBuildingDocument?
    let afterBuilding: CADBuildingDocument?
    let beforeRooms: [FloeBuildingCADRoomBinding]
    let afterRooms: [FloeBuildingCADRoomBinding]
    let geometryChanged: Bool
    var cabinet: BuildingCabinetHistory? = nil
    var furniture: BuildingFurnitureHistory? = nil
    var floorBefore: [String:String]? = nil
    var floorAfter: [String:String]? = nil
    var openingBefore: [String:String]? = nil
    var openingAfter: [String:String]? = nil
}

struct CADFloorPreview {
    let snapshot: BuildingWallSnapshot
    let mount: UUID
    let storeyID: UUID
    let options: CADFloorImportOptions
    let walls: [CADBuildingElement]
    let bands: [CADFloorWallBand]
    fileprivate let original: CADBuildingDocument?
    fileprivate let sources: [CADSketchTransferEnvelope]
}

public extension BuildingEditorProjectSession {
    /// A new project need not have a native building yet (room creation and
    /// imported CAD both rely on that). Offer one stable floor even across
    /// separate read/edit mounts, without creating geometry during discovery.
    private func initialWallBuilding() -> CADBuildingDocument {
        var model = CADBuildingDocument(name: cad.document.name)
        let key = "floe.building.initial-floor/" + projectID.rawValue.uuidString
        var bytes = SHA256.hash(data: Data(key.utf8)).withUnsafeBytes { $0.loadUnaligned(as: uuid_t.self) }
        bytes.6 = (bytes.6 & 0x0f) | 0x80
        bytes.8 = (bytes.8 & 0x3f) | 0x80
        model.storeys[0].id = UUID(uuid: bytes)
        return model
    }

    /// Current walls and finish catalog, used by the plan editor and by
    /// registered `studio.read` discovery.
    func wallSnapshot() throws -> BuildingWallSnapshot {
        guard !closed else { throw BuildingEditorProjectError.closed }
        // SwiftUI can read the plan while the owned native save is suspended.
        // Do not mistake that generation for an external edit and drop prior history.
        let placing = applyingCabinet || (busy && furniture?.operation == .placing)
        if !placing { try reconcileFurnitureHistory() }
        let currentChange = cad.document.buildingChangeCount
        if !placing {
            if let last = lastObservedWallChangeCount, last != currentChange {
                wallUndoRecords.removeAll()
                wallRedoRecords.removeAll()
            }
            lastObservedWallChangeCount = currentChange
        }
        let building = try cad.building() ?? initialWallBuilding()
        let finishes = Dictionary(uniqueKeysWithValues: state.wallFinishes.map { ($0.wallID, $0) })
        let catalog = InteriorWallFinishCatalog.all
        let walls = building.elements
            .filter { $0.kind == .wall }
            .map { element -> BuildingWallSnapshot.Wall in
                let assignment = finishes[element.id]
                let left = assignment?.left.flatMap(InteriorWallFinishCatalog.finish)
                let right = assignment?.right.flatMap(InteriorWallFinishCatalog.finish)
                return .init(
                    id: element.id,
                    name: element.name,
                    storeyID: element.storeyID,
                    a: element.a,
                    b: element.b,
                    thicknessMM: element.thicknessMM,
                    heightMM: element.heightMM,
                    baseOffsetMM: element.baseOffsetMM,
                    leftFinishID: left?.id,
                    rightFinishID: right?.id,
                    leftFinishName: left?.nameEN,
                    rightFinishName: right?.nameEN,
                    leftFinishColorHex: left?.colorHex,
                    rightFinishColorHex: right?.colorHex
                )
            }
        return BuildingWallSnapshot(
            recordsProjectID: projectID,
            generationID: published?.generationID,
            recordsRevision: recordsRevision,
            changeCount: currentChange,
            wallRevision: state.wallRevision,
            storeys: building.storeys.map {
                .init(id: $0.id, name: $0.name, elevationMM: $0.elevationMM, heightMM: $0.heightMM)
            },
            walls: walls,
            finishCatalog: catalog
        )
    }

    /// Apply one typed wall command against the exact wall revision and
    /// building change count the caller read. Geometry uses the existing
    /// single native Building transaction; finish-only changes advance the
    /// project wall revision and write the same editor state.
    @discardableResult
    func applyWallCommand(_ command: BuildingWallCommand,
                          expectedChangeCount: Int,
                          expectedWallRevision: Int) async throws -> BuildingWallEditResult {
        try await commitWallEdit(.wall(command), expectedChangeCount, expectedWallRevision)
    }

    /// Shared by the inspector and the command path. A true result is
    /// informational only. All poses, sheet references and IDs stay intact.
    internal func separatesPlanContents(_ edit: BuildingPlanEdit, in before: CADBuildingDocument,
                                       after: [CADBuildingElement], verifyNative: Bool) throws -> Bool {
        let manifest = cad.manifest
        guard let sweep = try BuildingWallSweep(edit, in: before, after: after,
                                               rooms: manifest.building?.rooms ?? []) else { return false }
        var separates = false
        for item in manifest.furniture {
            let low = item.nativeEnvelopeMinimum, high = item.nativeEnvelopeMaximum
            guard try sweep.nearby(minimum: low, maximum: high) else { continue }
            if verifyNative {
                do { try cad.validateFurnitureBinding(item) }
                catch { throw BuildingPlanEdit.Problem.unknownClearance }
            }
            guard let corners = item.placedBodyCorners else {
                throw BuildingPlanEdit.Problem.unknownClearance
            }
            switch try sweep.furniture(corners, bodies: item.bodyIDs.count) {
            case .crosses: throw BuildingPlanEdit.Problem.furnitureClearance
            case .separates: separates = true
            case .clear: break
            }
        }
        for cabinet in manifest.cabinets {
            if cabinet.placement != nil {
                if verifyNative { try cad.validateCabinetBinding(cabinet) }
                for corners in try cabinet.roomCorners() {
                    switch try sweep.furniture(corners, bodies: 1) {
                    case .crosses: throw BuildingPlanEdit.Problem.panelClearance
                    case .separates: separates = true
                    case .clear: break
                    }
                }
                continue
            }
            var verified = false
            for panel in cabinet.panelBindings {
                guard try sweep.nearby(minimum: panel.worldBoundsMin, maximum: panel.worldBoundsMax) else { continue }
                if verifyNative && !verified {
                    do { try cad.validateCabinetBinding(cabinet) }
                    catch { throw BuildingPlanEdit.Problem.unknownClearance }
                    verified = true
                }
                switch try sweep.panel(minimum: panel.worldBoundsMin, maximum: panel.worldBoundsMax) {
                case .crosses: throw BuildingPlanEdit.Problem.panelClearance
                case .separates: separates = true
                case .clear: break
                }
            }
        }
        return separates
    }

    internal func applyPlanEdit(_ edit: BuildingPlanEdit, snapshot: BuildingWallSnapshot,
                                openingFinish: String? = nil) async throws {
        guard snapshot.recordsProjectID == projectID else { throw BuildingEditorProjectError.staleBuilding }
        _ = try await commitWallEdit(.plan(edit), snapshot.changeCount, snapshot.wallRevision, openingFinish: openingFinish)
    }

    internal func applyFloorTile(_ tile: BuildingOpenAsset, to element: CADBuildingElement, mount: UUID,
                        snapshot: BuildingWallSnapshot, workspace: BuildingFurnitureWorkspace) async throws {
        try Task.checkCancellation()
        guard !tile.isModel, mount == mountID, snapshot.recordsProjectID == projectID,
              furniture === workspace, workspace.operation == .importing else {
            throw BuildingEditorProjectError.staleBuilding
        }
        _ = try await commitWallEdit(.floor(element, tile.assetID), snapshot.changeCount, snapshot.wallRevision)
    }

    internal func applyFloorFinish(_ finish: String?, to element: CADBuildingElement, mount: UUID,
                                   snapshot: BuildingWallSnapshot) async throws {
        guard mount == mountID, snapshot.recordsProjectID == projectID, furniture?.busy != true,
              finish.map({ BuildingFloorChoices.ids.contains($0) }) ?? true else {
            throw BuildingEditorProjectError.staleBuilding
        }
        _ = try await commitWallEdit(.floor(element, finish), snapshot.changeCount, snapshot.wallRevision)
    }

    internal func createRoomFromWalls(_ outline: BuildingRoomOutline, name: String, finish: String,
                             mount: UUID, snapshot: BuildingWallSnapshot) async throws {
        guard mount == mountID, snapshot.recordsProjectID == projectID, furniture?.busy != true else {
            throw BuildingEditorProjectError.staleBuilding
        }
        _ = try await commitWallEdit(.room(.existing(outline), name, finish), snapshot.changeCount, snapshot.wallRevision)
    }

    internal func createPresetRoom(_ preset: BuildingRoomPreset, floor: UUID, name: String, finish: String,
                          chinese: Bool, mount: UUID, snapshot: BuildingWallSnapshot) async throws {
        try Task.checkCancellation()
        guard mount == mountID, snapshot.recordsProjectID == projectID, furniture?.busy != true else {
            throw BuildingEditorProjectError.staleBuilding
        }
        _ = try await commitWallEdit(.room(.preset(preset, floor, chinese), name, finish),
                                     snapshot.changeCount, snapshot.wallRevision)
    }

    internal func adjustRoomHeight(_ id: UUID, height: Double?, drop: Double, mount: UUID,
                                   snapshot: BuildingWallSnapshot, confirmUpgrade: Bool = false,
                                   chinese: Bool = false) async throws {
        guard mount == mountID, snapshot.recordsProjectID == projectID, furniture?.busy != true,
              snapshot.generationID == published?.generationID else {
            throw BuildingEditorProjectError.staleBuilding
        }
        let title = chinese ? "房间高度更新前" : "Before room height upgrade"
        _ = try await commitWallEdit(.roomHeight(id, height, drop, confirmUpgrade ? title : nil),
                                     snapshot.changeCount, snapshot.wallRevision)
    }

    internal func drawWall(_ command: BuildingWallCommand, snapshot: BuildingWallSnapshot, chinese: Bool) async throws {
        guard case .addWall = command, snapshot.recordsProjectID == projectID, furniture?.busy != true else {
            throw BuildingEditorProjectError.staleBuilding
        }
        _ = try await commitWallEdit(.wall(command), snapshot.changeCount, snapshot.wallRevision,
                                     roomName: chinese ? "房间" : "Room")
    }

    private enum RoomSource {
        case existing(BuildingRoomOutline)
        case preset(BuildingRoomPreset, UUID, Bool)
    }

    // Preview deliberately avoids wallSnapshot(): discovery may reconcile an
    // unrelated CAD edit and clear history. This read must not mutate the mount.
    private func requireFloorImportTarget(_ token: BuildingWallSnapshot, mount: UUID, floor: UUID) throws {
        guard !closed, mount == mountID, !nativeDocument.isClosed, !nativeDocument.isReadOnly,
              !applyingCabinet, furniture?.busy != true, token.recordsProjectID == projectID,
              token.generationID == published?.generationID, token.recordsRevision == recordsRevision,
              token.changeCount == nativeDocument.buildingChangeCount,
              token.wallRevision == state.wallRevision, token.storeys.contains(where: { $0.id == floor })
        else { throw CADFloorImportIssue.target }
    }

    internal func previewCADFloor(_ transfer: CADSketchTransferEnvelope, options: CADFloorImportOptions,
                                  snapshot: BuildingWallSnapshot, mount: UUID, storeyID: UUID) throws -> CADFloorPreview {
        guard !busy else { throw BuildingEditorProjectError.busy }
        try requireFloorImportTarget(snapshot, mount: mount, floor: storeyID)
        let current = try cad.building()
        let base = current ?? initialWallBuilding()
        guard base.exportContext == nil, let level = base.storeys.first(where: { $0.id == storeyID }) else {
            throw CADFloorImportIssue.target
        }
        guard !base.elements.contains(where: { $0.storeyID == storeyID }) else { throw CADFloorImportIssue.occupied }
        if !base.elements.isEmpty, try nativeDocument.previewBuildingCorners(.join) != nil {
            throw CADFloorImportIssue.legacy
        }
        let prepared = try options.prepare(transfer, storeyHeight: level.heightMM)
        let candidate = try nativeDocument.buildingCandidate(from: prepared.source, storeyID: storeyID,
            unitScaleMM: prepared.source.placement?.unitScaleMM, wallThicknessMM: prepared.thickness,
            wallHeightMM: prepared.height, acceptUnsupported: options.acceptSkipped)
        let walls = Array(candidate.elements.dropFirst(base.elements.count))
        guard !walls.isEmpty, walls.allSatisfy({ $0.kind == .wall && $0.storeyID == storeyID }),
              candidate.sources.contains(prepared.source) else { throw CADFloorImportIssue.evidence }
        // CAD exports link sources by handle. Another drawing must not lend
        // the new walls its layers, even if the floor itself is empty.
        let handles = Set(walls.compactMap(\.sourceHandle))
        let prior = Set(base.elements.compactMap(\.sourceHandle))
        for source in base.sources where source != prepared.source {
            if source.snapshot.curves.contains(where: { handles.contains($0.handle) }) {
                throw CADFloorImportIssue.evidence
            }
        }
        if !base.sources.contains(prepared.source),
           prepared.source.snapshot.curves.contains(where: { prior.contains($0.handle) }) {
            throw CADFloorImportIssue.evidence
        }
        let bands = try CADFloorWallBand.checked(walls)
        let preview = CADFloorPreview(snapshot: snapshot, mount: mount, storeyID: storeyID,
            options: options, walls: walls, bands: bands, original: current, sources: candidate.sources)
        try checkFloorImport(preview, in: base)
        // Include the source evidence in the same storage budget as the saved model.
        _ = try candidate.encoded()
        return preview
    }

    private func checkFloorImport(_ preview: CADFloorPreview, in base: CADBuildingDocument) throws {
        guard let floor = base.storeys.first(where: { $0.id == preview.storeyID }),
              let first = preview.walls.first else { throw CADFloorImportIssue.target }
        let bottom = floor.elevationMM, top = bottom + first.heightMM
        let levels = Dictionary(uniqueKeysWithValues: base.storeys.map { ($0.id, $0.elevationMM) })
        for element in base.elements {
            guard let z = levels[element.storeyID] else { throw CADFloorImportIssue.target }
            let baseZ = z + element.baseOffsetMM
            let low = element.kind == .pipe ? baseZ - element.thicknessMM / 2 : baseZ
            let high: Double
            switch element.kind {
            case .slab, .roof: high = baseZ + element.thicknessMM
            case .pipe: high = baseZ + element.thicknessMM / 2
            default: high = baseZ + element.heightMM
            }
            guard element.storeyID != floor.id, low >= top || high <= bottom
            else { throw CADFloorImportIssue.occupied }
        }
        let solids = preview.bands.map { BuildingRoomClearance.Part($0.corners, bottom, top) }
        try checkPanels(againstAny: solids, collision: .partitionPanel)
        for item in cad.manifest.furniture {
            guard let corners = item.placedBodyCorners else { throw BuildingRoomTopology.Issue.unknownBounds }
            for part in try BuildingRoomClearance.parts(corners) where solids.contains(where: { part.overlaps($0) }) {
                throw BuildingRoomTopology.Issue.partitionFurniture
            }
        }
    }

    internal func applyCADFloor(_ preview: CADFloorPreview, storeyID: UUID) async throws {
        try Task.checkCancellation()
        guard storeyID == preview.storeyID else { throw CADFloorImportIssue.target }
        try requireFloorImportTarget(preview.snapshot, mount: preview.mount, floor: storeyID)
        _ = try await commitWallEdit(.cadFloor(preview), preview.snapshot.changeCount, preview.snapshot.wallRevision)
    }

    private func checkPanels(against obstacle: BuildingRoomClearance.Part, collision: BuildingRoomTopology.Issue) throws {
        try checkPanels(againstAny: [obstacle], collision: collision)
    }

    private func checkPanels(againstAny obstacles: [BuildingRoomClearance.Part], collision: BuildingRoomTopology.Issue) throws {
        for panel in cad.manifest.cabinets.filter({ $0.placement == nil }).flatMap(\.panelBindings) {
            let a = panel.worldBoundsMin, b = panel.worldBoundsMax
            guard a.count == 3, b.count == 3 else { throw BuildingRoomTopology.Issue.unknownBounds }
            let part = BuildingRoomClearance.Part([.init(a[0],-a[2]), .init(b[0],-a[2]),
                                                  .init(b[0],-b[2]), .init(a[0],-b[2])],a[1],b[1])
            if obstacles.contains(where: { part.overlaps($0) }) { throw collision }
        }
        for cabinet in cad.manifest.cabinets where cabinet.placement != nil {
            try cad.validateCabinetBinding(cabinet)
            for corners in try cabinet.roomCorners() {
                for part in try BuildingRoomClearance.parts(corners) where obstacles.contains(where: { part.overlaps($0) }) {
                    throw collision
                }
            }
        }
    }

    private enum Edit {
        case room(RoomSource, String, String)
        case roomHeight(UUID, Double?, Double, String?)
        case floor(CADBuildingElement, String?)
        case wall(BuildingWallCommand)
        case plan(BuildingPlanEdit)
        case cadFloor(CADFloorPreview)
    }

    private func commitWallEdit(_ edit: Edit, _ expectedChangeCount: Int,
                                _ expectedWallRevision: Int, openingFinish: String? = nil, roomName: String? = nil) async throws -> BuildingWallEditResult {
        guard !closed else { throw BuildingEditorProjectError.closed }
        guard !busy else { throw BuildingEditorProjectError.busy }
        guard !cad.document.isReadOnly else { throw FloeBuildingCADError.readOnly }
        busy = true
        defer { busy = false }
        let actual = cad.document.buildingChangeCount
        guard actual == expectedChangeCount else { throw BuildingEditorProjectError.staleBuilding }
        guard state.wallRevision == expectedWallRevision else { throw BuildingEditorProjectError.staleBuilding }

        if let observed = lastObservedWallChangeCount, observed != actual {
            try reconcileFurnitureHistory()
            guard state.wallRevision == expectedWallRevision else { throw BuildingEditorProjectError.staleBuilding }
            clearWallHistory()
        }
        let nativeBuilding = try cad.building()
        let beforeBuilding = nativeBuilding ?? initialWallBuilding()
        var model = beforeBuilding
        var finishes = state.wallFinishes
        let beforeFinishes = finishes
        let priorOpenings = state.openingFinishes
        var appearances = priorOpenings
        let priorFloors = state.floorFinishes ?? [:]
        var floors = priorFloors
        var changedGeometry = false
        var resultWallID: UUID?
        var noChange = false

        let beforeRooms = cad.manifest.building?.rooms ?? []
        var rooms = beforeRooms
        switch edit {
        case .cadFloor(let preview):
            try requireFloorImportTarget(preview.snapshot, mount: preview.mount, floor: preview.storeyID)
            guard nativeBuilding == preview.original else { throw CADFloorImportIssue.target }
            try checkFloorImport(preview, in: beforeBuilding)
            model.elements.append(contentsOf: preview.walls)
            model.sources = preview.sources
            changedGeometry = true
            resultWallID = preview.walls.first?.id
        case let .roomHeight(id, height, drop, _):
            guard let space = model.elements.first(where: { $0.id == id && $0.kind == .space }),
                  let level = model.storeys.first(where: { $0.id == space.storeyID }) else {
                throw BuildingRoomTopology.Issue.boundary
            }
            try BuildingRoomTopology.setHeight(id, height: height, drop: drop,
                level: level, elements: &model.elements, rooms: rooms)
            let revised = model.elements.first { $0.id == id }!
            if revised.clearHeight(on: level) < space.clearHeight(on: level) {
                let overhead = BuildingRoomTopology.overhead(revised, floor: level)
                for item in cad.manifest.furniture {
                    guard let body = item.placedBodyCorners else { throw BuildingRoomTopology.Issue.unknownBounds }
                    if try BuildingRoomClearance.parts(body).contains(where: { $0.overlaps(overhead) }) {
                        throw BuildingRoomTopology.Issue.reducedClearance
                    }
                }
                try checkPanels(against: overhead, collision: .reducedClearance)
            }
            changedGeometry = model != beforeBuilding
            noChange = !changedGeometry
        case let .room(source, name, finish):
            let outline: BuildingRoomOutline
            switch source {
            case .existing(let walls): outline = walls
            case let .preset(preset, floor, chinese):
                try Task.checkCancellation()
                guard rooms.isEmpty, cad.manifest.furniture.isEmpty, cad.manifest.cabinets.isEmpty else {
                    throw BuildingEditorProjectError.staleBuilding
                }
                let built = try preset.walls(in: model, floor: floor, chinese: chinese)
                model = built.0
                outline = built.1
            }
            guard BuildingRoomOutline(model, storeyID: outline.storeyID) == outline,
                  let validName = Self.validName(name), BuildingFloorChoices.ids.contains(finish) else {
                throw BuildingEditorProjectError.staleBuilding
            }
            guard let level = model.storeys.first(where: { $0.id == outline.storeyID }),
                  outline.height <= level.heightMM else { throw BuildingRoomTopology.Issue.height }
            let space = CADBuildingElement(storeyID: outline.storeyID, kind: .space, name: validName,
                                           a: outline.minimum, b: outline.maximum,
                                           thicknessMM: outline.thickness, heightMM: outline.height)
            model.elements.append(space)
            rooms.append(.init(roomID: space.id, name: space.name, storeyID: space.storeyID,
                               wallIDs: outline.wallIDs, openingIDs: outline.openingIDs))
            floors[space.id.uuidString] = finish
            changedGeometry = true
        case let .floor(element, finish):
            guard CADBuildingPalette.floorSurfaces(in: model).contains(element),
                  finish.map({ BuildingFloorChoices.supports($0) }) ?? true else {
                throw BuildingEditorProjectError.staleBuilding
            }
            floors[element.id.uuidString] = finish
            noChange = priorFloors == floors
        case .plan(let plan):
            resultWallID = plan.wallID
            model = try plan.evaluated(in: beforeBuilding, rooms: beforeRooms)
            _ = try separatesPlanContents(plan, in: beforeBuilding, after: model.elements, verifyNative: true)
            if case .opening = plan {
                if let host = model.elements.first(where: { $0.id == plan.wallID }) {
                    try BuildingPartitionGate.validate(host, against: model.elements)
                }
                let openings = model.elements.filter { $0.hostID == plan.wallID }
                for index in rooms.indices where rooms[index].wallIDs.contains(plan.wallID) {
                    guard let space = model.elements.first(where: { $0.id == rooms[index].roomID }),
                          let level = model.storeys.first(where: { $0.id == space.storeyID }) else {
                        throw BuildingRoomTopology.Issue.boundary
                    }
                    let linked = try BuildingRoomTopology.link(space, in: model.elements)
                    guard Set(linked.wallIDs) == Set(rooms[index].wallIDs) else {
                        throw BuildingRoomTopology.Issue.boundary
                    }
                    let clearance = space.clearHeight(on: level)
                    for item in openings where linked.openingIDs.contains(item.id) {
                        guard item.baseOffsetMM + item.heightMM <= clearance else {
                            throw BuildingRoomTopology.Issue.openingClearance(clearance)
                        }
                    }
                    rooms[index].openingIDs = linked.openingIDs
                }
            }
            changedGeometry = model != beforeBuilding
            if case let .opening(_, existing, kind, _, _, _, _) = plan,
               let openingFinish, let id = existing ?? model.elements.last?.id {
                let choices = CADBuildingPalette.Opening.options(door: kind == .door)
                guard openingFinish.isEmpty || choices.contains(where: { $0.rawValue == openingFinish }) else {
                    throw BuildingPlanEdit.Problem.stale
                }
                appearances[id.uuidString] = openingFinish.isEmpty ? nil : openingFinish
            }
            noChange = !changedGeometry && priorOpenings == appearances
        case let .wall(.addWall(storeyID, a, b, thicknessMM, heightMM, name)):
            guard Self.validPlanPoint(a), Self.validPlanPoint(b),
                  hypot(b[0] - a[0], b[1] - a[1]) >= 1 else {
                throw FloeBuildingCADError.invalidInput("Use two finite wall points at least 1 mm apart.")
            }
            let storey: CADBuildingStorey
            if let storeyID {
                guard let found = model.storeys.first(where: { $0.id == storeyID }) else {
                    throw FloeBuildingCADError.invalidInput("The selected floor is not in this building.")
                }
                storey = found
            } else {
                storey = model.storeys[0]
            }
            let thickness = thicknessMM ?? 200
            let height = heightMM ?? storey.heightMM
            guard Self.validDimension(thickness), Self.validDimension(height) else {
                throw FloeBuildingCADError.invalidInput("Use a wall thickness and height between 1 and 100000 mm.")
            }
            let element = CADBuildingElement(
                storeyID: storey.id,
                kind: .wall,
                name: Self.validName(name) ?? "Wall \(model.elements.count + 1)",
                a: a,
                b: b,
                thicknessMM: thickness,
                heightMM: height
            )
            model.elements.append(element)
            if let roomName {
                try BuildingPartitionGate.validate(element, against: model.elements)
                let start = SIMD2(a[0],a[1]), finish = SIMD2(b[0],b[1])
                let direction = (finish-start) / element.lengthMM
                let n = SIMD2(-direction.y,direction.x) * (thickness/2)
                let solid = BuildingRoomClearance.Part([start+n,finish+n,finish-n,start-n],
                    storey.elevationMM, storey.elevationMM + height)
                try checkPanels(against: solid, collision: .partitionPanel)
                for item in cad.manifest.furniture {
                    guard let corners = item.placedBodyCorners else { throw BuildingRoomTopology.Issue.unknownBounds }
                    if try BuildingRoomClearance.parts(corners).contains(where: { $0.overlaps(solid) }) {
                        throw BuildingRoomTopology.Issue.partitionFurniture
                    }
                }
                let furnitureRooms = Set(cad.manifest.furniture.compactMap { $0.placementInput.roomID })
                let recordRooms = Set(state.roomLinks.map(\.nativeRoomID))
                let title = roomName + " " + String(rooms.count + 1)
                let newID = try BuildingRoomTopology.split(element, elements: &model.elements, rooms: &rooms,
                    floors: &floors, name: title, furnitureRooms: furnitureRooms, recordRooms: recordRooms)
                if newID == nil, let (space, binding) = try BuildingRoomTopology.enclosure(
                    ending: element, in: model.elements, name: title) {
                    guard space.heightMM <= storey.heightMM else { throw BuildingRoomTopology.Issue.height }
                    model.elements.append(space)
                    rooms.append(binding)
                    floors[space.id.uuidString] = "wood-oak"
                }
            }
            resultWallID = element.id
            changedGeometry = true

        case let .wall(.moveEndpoint(wallID, end, point)):
            guard let index = model.elements.firstIndex(where: { $0.id == wallID && $0.kind == .wall }) else {
                throw FloeBuildingCADError.invalidInput("The wall no longer exists in this building.")
            }
            let element = model.elements[index]
            guard let moved = InteriorWallPlanGeometry.movedEndpoint(
                .init(a: element.a, b: element.b, thicknessMM: element.thicknessMM),
                end: end,
                to: point
            ) else {
                throw FloeBuildingCADError.invalidInput("Use a finite endpoint that keeps the wall at least 1 mm long.")
            }
            model.elements[index].a = moved.0
            model.elements[index].b = moved.1
            resultWallID = wallID
            changedGeometry = true

        case let .wall(.updateWall(wallID, thicknessMM, heightMM, name)):
            guard let index = model.elements.firstIndex(where: { $0.id == wallID && $0.kind == .wall }) else {
                throw FloeBuildingCADError.invalidInput("The wall no longer exists in this building.")
            }
            if let thicknessMM {
                guard Self.validDimension(thicknessMM) else {
                    throw FloeBuildingCADError.invalidInput("Use a wall thickness between 1 and 100000 mm.")
                }
                model.elements[index].thicknessMM = thicknessMM
            }
            if let heightMM {
                guard Self.validDimension(heightMM) else {
                    throw FloeBuildingCADError.invalidInput("Use a wall height between 1 and 100000 mm.")
                }
                model.elements[index].heightMM = heightMM
                for openingIndex in model.elements.indices
                where model.elements[openingIndex].hostID == wallID {
                    guard model.elements[openingIndex].baseOffsetMM + model.elements[openingIndex].heightMM <= heightMM else {
                        throw FloeBuildingCADError.invalidInput(
                            "The new wall height is shorter than one of its hosted openings."
                        )
                    }
                }
            }
            if let name {
                guard let valid = Self.validName(name) else {
                    throw FloeBuildingCADError.invalidInput("Use a non-empty wall name.")
                }
                model.elements[index].name = valid
            }
            resultWallID = wallID
            changedGeometry = true

        case .wall(.deleteWall(let wallID)):
            guard model.elements.contains(where: { $0.id == wallID && $0.kind == .wall }) else {
                throw FloeBuildingCADError.invalidInput("The wall no longer exists in this building.")
            }
            model.elements.removeAll { $0.id == wallID || $0.hostID == wallID }
            finishes.removeAll { $0.wallID == wallID }
            resultWallID = wallID
            changedGeometry = true

        case let .wall(.setFinish(wallID, side, finishID)):
            guard model.elements.contains(where: { $0.id == wallID && $0.kind == .wall }) else {
                throw FloeBuildingCADError.invalidInput("The wall no longer exists in this building.")
            }
            if let finishID, InteriorWallFinishCatalog.finish(id: finishID) == nil {
                throw FloeBuildingCADError.invalidInput("Choose a finish from interiorWallFinishes.")
            }
            var assignment = finishes.first(where: { $0.wallID == wallID })
                ?? InteriorWallFinishAssignment(wallID: wallID)
            guard finishID != assignment.finishID(for: side) else {
                noChange = true
                break
            }
            assignment.set(finishID, for: side)
            finishes.removeAll { $0.wallID == wallID }
            if !assignment.isEmpty { finishes.append(try assignment.validated()) }
            resultWallID = wallID

        case .wall(.swapFinishes(let wallID)):
            guard model.elements.contains(where: { $0.id == wallID && $0.kind == .wall }) else {
                throw FloeBuildingCADError.invalidInput("The wall no longer exists in this building.")
            }
            guard var assignment = finishes.first(where: { $0.wallID == wallID }) else {
                noChange = true
                break
            }
            assignment.swapSides()
            finishes.removeAll { $0.wallID == wallID }
            if !assignment.isEmpty { finishes.append(try assignment.validated()) }
            resultWallID = wallID
        }

        if changedGeometry {
            try Task.checkCancellation()
            // Preserve a valid binding or refuse the operation. A partial wall
            // sketch has no binding and remains editable.
            for link in rooms where beforeRooms.contains(where: { $0.roomID == link.roomID }) {
                guard let old = beforeBuilding.elements.first(where: { $0.id == link.roomID }),
                      let oldLink = try? BuildingRoomTopology.link(old, in: beforeBuilding.elements),
                      Set(oldLink.wallIDs) == Set(link.wallIDs) || roomName != nil else { continue }
                guard let space = model.elements.first(where: { $0.id == link.roomID }),
                      let level = model.storeys.first(where: { $0.id == space.storeyID }),
                      let refreshed = try? BuildingRoomTopology.link(space, in: model.elements),
                      Set(refreshed.wallIDs) == Set(link.wallIDs),
                      model.elements.filter({ refreshed.wallIDs.contains($0.id) }).allSatisfy({
                          $0.heightMM >= space.clearHeight(on: level) ||
                          beforeBuilding.elements.contains($0)
                      }) else { throw BuildingRoomTopology.Issue.boundary }
            }
        }
        if noChange {
            return BuildingWallEditResult(changeCount: actual, wallRevision: state.wallRevision,
                wallID: resultWallID, generationID: published?.generationID,
                recordsRevision: recordsRevision)
        }

        if !BuildingRoomTopology.hasHeightOptions(beforeBuilding.elements),
           BuildingRoomTopology.hasHeightOptions(model.elements) {
            guard case .roomHeight(_, let height, let drop, let title?) = edit,
                  BuildingRoomTopology.needsHeightUpgrade(beforeBuilding.elements, height: height, drop: drop) else {
                throw BuildingRoomTopology.UpgradeIssue.confirmation
            }
            try Task.checkCancellation()
            let originalMount = mountID
            try await protectHeightSource(title: title)
            try Task.checkCancellation()
            guard !closed, mountID == originalMount, !cad.document.isReadOnly, furniture?.busy != true,
                  actual == cad.document.buildingChangeCount, state.wallRevision == expectedWallRevision,
                  try cad.building() == nativeBuilding else { throw BuildingEditorProjectError.staleBuilding }
        }

        // Geometry, manifest projection and editor-state persistence form one
        // synchronous MainActor batch: a failure after setBuilding restores the
        // exact native document + undo/redo histories instead of leaving a
        // mutated wall behind a reported failure.
        let checkpoint = cad.document.captureEditCheckpoint()
        let manifestBefore = cad.manifest
        let stateBefore = state
        let stateChangedBefore = stateChanged
        let afterBuilding: CADBuildingDocument?
        let afterChange: Int
        do {
            if changedGeometry {
                // Establish the empty floor as the native starting point for
                // the first wall. Both writes share this rollback checkpoint.
                // Undo must restore the same floor and leave its ID usable.
                if nativeBuilding == nil {
                    try cad.document.setBuilding(beforeBuilding, expectedChangeCount: actual)
                }
                try cad.document.setBuilding(model, expectedChangeCount: cad.document.buildingChangeCount)
                try verifyCabinetRooms(cad.building())
                try refreshBuildingReferences(rooms: rooms)
                model = try cad.building() ?? model
            }
            afterBuilding = try cad.building()
            let validWalls = Set(model.elements.filter { $0.kind == .wall }.map(\.id))
            var seen: Set<UUID> = []
            var pruned: [InteriorWallFinishAssignment] = []
            for assignment in finishes {
                guard validWalls.contains(assignment.wallID), seen.insert(assignment.wallID).inserted else { continue }
                let validated = try assignment.validated()
                if !validated.isEmpty { pruned.append(validated) }
            }
            let hosts = Set(model.elements.lazy.filter { $0.kind == .door || $0.kind == .window }.map { $0.id.uuidString })
            appearances = appearances.filter { hosts.contains($0.key) }
            if floors != priorFloors { state.floorFinishes = floors.isEmpty ? nil : floors }
            state.openingFinishes = appearances
            state.wallFinishes = pruned
            afterChange = cad.document.buildingChangeCount
            state.wallRevision += 1
            lastObservedWallChangeCount = afterChange
            try retainNativeReferences()
            if beforeFinishes != pruned || actual != afterChange || priorOpenings != appearances || priorFloors != floors {
                wallUndoRecords.append(BuildingWallHistoryEntry(
                    beforeFinishes: beforeFinishes,
                    afterFinishes: pruned,
                    beforeBuilding: beforeBuilding,
                    afterBuilding: afterBuilding,
                    beforeRooms: beforeRooms,
                    afterRooms: cad.manifest.building?.rooms ?? [],
                    geometryChanged: changedGeometry,
                    floorBefore: priorFloors == floors ? nil : priorFloors,
                    floorAfter: priorFloors == floors ? nil : floors,
                    openingBefore: priorOpenings == appearances ? nil : priorOpenings,
                    openingAfter: priorOpenings == appearances ? nil : appearances
                ))
                if wallUndoRecords.count > 256 { wallUndoRecords.removeFirst(wallUndoRecords.count - 256) }
                if !changedGeometry, wallRedoRecords.contains(where: { $0.furniture?.placementID != nil }) {
                    cad.document.discardBuildingPlacementRedo()
                }
                wallRedoRecords.removeAll()
            }
        } catch {
            if cad.document.buildingChangeCount != actual {
                cad.document.restoreEditCheckpoint(checkpoint)
            }
            try? cad.installManifest(manifestBefore)
            state = stateBefore
            stateChanged = stateChangedBefore
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            throw error
        }
        return BuildingWallEditResult(
            changeCount: afterChange,
            wallRevision: state.wallRevision,
            wallID: resultWallID,
            generationID: published?.generationID,
            recordsRevision: recordsRevision
        )
    }

    /// Unified undo for wall geometry and face finishes. It refuses when the
    /// live change count or wall revision moved, so an interleaved edit cannot
    /// be mistaken for the previous wall step.
    @discardableResult
    func undoWallChange(expectedChangeCount: Int, expectedWallRevision: Int) throws -> BuildingWallEditResult {
        guard !closed else { throw BuildingEditorProjectError.closed }
        guard !busy else { throw BuildingEditorProjectError.busy }
        guard !cad.document.isReadOnly else { throw FloeBuildingCADError.readOnly }
        let actual = cad.document.buildingChangeCount
        guard actual == expectedChangeCount, state.wallRevision == expectedWallRevision, state.wallRevision < Int.max else {
            clearWallHistory()
            throw BuildingEditorProjectError.staleBuilding
        }
        // Native undo and redo both advance changeCount. Fence against the
        // last observed live generation and verify both halves of the entry,
        // never against a historical generation that cannot recur.
        guard let record = wallUndoRecords.last, lastObservedWallChangeCount == actual,
              record.floorAfter.map({ $0 == (state.floorFinishes ?? [:]) }) ?? true,
              record.openingAfter.map({ $0 == state.openingFinishes }) ?? true,
              state.wallFinishes == record.afterFinishes,
              try cad.building() == record.afterBuilding else {
            clearWallHistory()
            throw FloeBuildingCADError.invalidInput("This wall history is stale; no earlier wall change was undone.")
        }
        try checkRoomHistory(record, redo: false)
        var inverse = record
        let checkpoint = cad.document.captureEditCheckpoint()
        let manifestBefore = cad.manifest
        let stateBefore = state
        let stateChangedBefore = stateChanged
        do {
            if let history = record.cabinet {
                inverse.cabinet = try restoreCabinet(history)
            } else if record.geometryChanged {
                guard cad.document.buildingPlacementStep(redo: false) == record.furniture?.placementID else {
                    throw BuildingEditorProjectError.staleBuilding
                }
                guard cad.document.canUndo else {
                    throw FloeBuildingCADError.invalidInput("There is no native change to undo.")
                }
                cad.document.undo()
                // Native undo advances the monotonic changeCount; verify the
                // restored Building model itself rather than a rewound counter.
                guard try cad.building() == record.beforeBuilding else {
                    throw BuildingEditorProjectError.staleBuilding
                }
                if let move = record.furniture {
                    try restoreFurniture(move, undo: true)
                } else {
                    try refreshBuildingReferences(rooms: record.beforeRooms)
                }
            }
            if let values = record.floorBefore { state.floorFinishes = values.isEmpty ? nil : values }
            if let values = record.openingBefore { state.openingFinishes = values }
            state.wallFinishes = record.beforeFinishes
            state.wallRevision += 1
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            try retainNativeReferences()
        } catch {
            if cad.document.buildingChangeCount != actual {
                cad.document.restoreEditCheckpoint(checkpoint)
            }
            try? cad.installManifest(manifestBefore)
            state = stateBefore
            stateChanged = stateChangedBefore
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            if let problem = error as? BuildingEditorProjectError, case .staleBuilding = problem { clearWallHistory() }
            throw error
        }
        clearPlacementNotice(record)
        wallUndoRecords.removeLast()
        wallRedoRecords.append(inverse)
        return BuildingWallEditResult(
            changeCount: cad.document.buildingChangeCount,
            wallRevision: state.wallRevision,
            wallID: nil,
            generationID: published?.generationID,
            recordsRevision: recordsRevision
        )
    }

    @discardableResult
    func redoWallChange(expectedChangeCount: Int, expectedWallRevision: Int) throws -> BuildingWallEditResult {
        guard !closed else { throw BuildingEditorProjectError.closed }
        guard !busy else { throw BuildingEditorProjectError.busy }
        guard !cad.document.isReadOnly else { throw FloeBuildingCADError.readOnly }
        let actual = cad.document.buildingChangeCount
        guard actual == expectedChangeCount, state.wallRevision == expectedWallRevision, state.wallRevision < Int.max else {
            clearWallHistory()
            throw BuildingEditorProjectError.staleBuilding
        }
        guard let record = wallRedoRecords.last, lastObservedWallChangeCount == actual,
              record.floorBefore.map({ $0 == (state.floorFinishes ?? [:]) }) ?? true,
              record.openingBefore.map({ $0 == state.openingFinishes }) ?? true,
              state.wallFinishes == record.beforeFinishes,
              try cad.building() == record.beforeBuilding else {
            clearWallHistory()
            throw FloeBuildingCADError.invalidInput("This wall history is stale; no later wall change was redone.")
        }
        try checkRoomHistory(record, redo: true)
        var inverse = record
        let checkpoint = cad.document.captureEditCheckpoint()
        let manifestBefore = cad.manifest
        let stateBefore = state
        let stateChangedBefore = stateChanged
        do {
            if let history = record.cabinet {
                inverse.cabinet = try restoreCabinet(history)
            } else if record.geometryChanged {
                guard cad.document.buildingPlacementStep(redo: true) == record.furniture?.placementID else {
                    throw BuildingEditorProjectError.staleBuilding
                }
                guard cad.document.canRedo else {
                    throw FloeBuildingCADError.invalidInput("There is no native change to redo.")
                }
                cad.document.redo()
                guard try cad.building() == record.afterBuilding else {
                    throw BuildingEditorProjectError.staleBuilding
                }
                if let move = record.furniture {
                    try restoreFurniture(move, undo: false)
                } else {
                    try refreshBuildingReferences(rooms: record.afterRooms)
                }
            }
            if let values = record.floorAfter { state.floorFinishes = values.isEmpty ? nil : values }
            if let values = record.openingAfter { state.openingFinishes = values }
            state.wallFinishes = record.afterFinishes
            state.wallRevision += 1
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            try retainNativeReferences()
        } catch {
            if cad.document.buildingChangeCount != actual {
                cad.document.restoreEditCheckpoint(checkpoint)
            }
            try? cad.installManifest(manifestBefore)
            state = stateBefore
            stateChanged = stateChangedBefore
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            if let problem = error as? BuildingEditorProjectError, case .staleBuilding = problem { clearWallHistory() }
            throw error
        }
        wallRedoRecords.removeLast()
        wallUndoRecords.append(inverse)
        return BuildingWallEditResult(
            changeCount: cad.document.buildingChangeCount,
            wallRevision: state.wallRevision,
            wallID: nil,
            generationID: published?.generationID,
            recordsRevision: recordsRevision
        )
    }

    private func checkRoomHistory(_ record: BuildingWallHistoryEntry, redo: Bool) throws {
        guard record.geometryChanged, record.furniture == nil else { return }
        let current = redo ? record.beforeRooms : record.afterRooms
        let target = redo ? record.afterRooms : record.beforeRooms
        guard (cad.manifest.building?.rooms ?? []) == current else {
            throw BuildingPlanEdit.Problem.stale
        }
        guard BuildingRoomTopology.preservesOwnership(
            from: current, to: target, records: state.roomLinks.map(\.nativeRoomID),
            furniture: cad.manifest.furniture.map(\.placementInput.roomID)
        ) else { throw BuildingPlanEdit.Problem.linkedRoom }
    }

    private static func validPlanPoint(_ point: [Double]) -> Bool {
        point.count == 2 && point.allSatisfy { $0.isFinite && abs($0) <= 10_000_000 }
    }

    private static func validDimension(_ value: Double) -> Bool {
        value.isFinite && (1...100_000).contains(value)
    }

    private static func validName(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty || trimmed.utf8.count > 1024 ? nil : trimmed
    }

    /// Bilingual wall/face-finish schedule accompanying a projected floor plan.
    /// Native PDF/DXF plans carry projected linework only; this UTF-8 CSV keeps
    /// each wall's exact left/right finish assignment readable after export.
    nonisolated static func wallFinishScheduleCSV(walls: [BuildingWallSnapshot.Wall]) -> Data {
        let columns = [
            "wall_id", "name", "storey_id", "start_u_mm", "start_v_mm", "end_u_mm", "end_v_mm",
            "length_mm", "thickness_mm", "height_mm",
            "left_finish_id", "left_finish_zh", "left_finish_en",
            "right_finish_id", "right_finish_zh", "right_finish_en",
        ]
        func cell(_ value: String) -> String {
            if value.contains(",") || value.contains("\"") || value.contains("\n") || value.contains("\r") {
                return "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return value
        }
        func number(_ value: Double) -> String {
            value.formatted(.number.grouping(.never).precision(.fractionLength(0...3)))
        }
        func face(_ id: String?) -> (String, String, String) {
            guard let id, let finish = InteriorWallFinishCatalog.finish(id: id) else { return ("", "", "") }
            return (finish.id, finish.nameZH, finish.nameEN)
        }
        var rows = [columns.map(cell).joined(separator: ",")]
        for wall in walls {
            let left = face(wall.leftFinishID), right = face(wall.rightFinishID)
            let length = hypot(wall.b[0] - wall.a[0], wall.b[1] - wall.a[1])
            rows.append([
                wall.id.uuidString, wall.name, wall.storeyID.uuidString,
                number(wall.a[0]), number(wall.a[1]), number(wall.b[0]), number(wall.b[1]),
                number(length), number(wall.thicknessMM), number(wall.heightMM),
                left.0, left.1, left.2, right.0, right.1, right.2,
            ].map(cell).joined(separator: ","))
        }
        return Data(("\u{FEFF}" + rows.joined(separator: "\r\n") + "\r\n").utf8)
    }
}
#endif
