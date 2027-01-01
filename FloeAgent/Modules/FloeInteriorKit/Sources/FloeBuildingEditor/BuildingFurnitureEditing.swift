// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeCAD
import FloeBuildingCAD
import FloeBuildingAssets
import FloeInteriorCore

/// Select the oriented footprint, measure outermost parts along the wall. Plan
/// coordinates are (native X, -native Z). Never measure the rotated world AABB.
struct BuildingFurnitureFootprint {
    typealias Point = SIMD2<Double>
    let corners: [Point]
    let center: Point
    let halfWidth: Double
    let halfDepth: Double
    let right: Point
    var up: Point { Point(-right.y, right.x) }

    init?(_ binding: FloeBuildingCADFurnitureBinding) {
        guard let points = binding.planCorners, !points.isEmpty else { return nil }
        let size = binding.actualDimensionsMM
        let angle = binding.placementInput.pose.yawDegrees.truncatingRemainder(dividingBy: 360) * .pi / 180
        guard angle.isFinite,
              [size.widthMM, size.depthMM].allSatisfy({ $0.isFinite }),
              size.widthMM > 0, size.depthMM > 0 else { return nil }
        corners = points
        let u = Point(cos(angle), sin(angle)), v = Point(-u.y, u.x)
        func midpoint(_ axis: Point) -> Double {
            let values = points.map { $0.x * axis.x + $0.y * axis.y }
            return ((values.min() ?? 0) + (values.max() ?? 0)) / 2
        }
        center = u * midpoint(u) + v * midpoint(v)
        halfWidth = size.widthMM / 2
        halfDepth = size.depthMM / 2
        right = u
    }

    func contains(_ point: [Double]) -> Bool {
        guard point.count == 2 else { return false }
        let delta = Point(point[0], point[1]) - center
        return abs(dot(delta, right)) <= halfWidth && abs(dot(delta, up)) <= halfDepth
    }

    func dot(_ a: Point, _ b: Point) -> Double { a.x * b.x + a.y * b.y }

    struct Measure {
        let tangent: Point
        let normal: Point
        let along: Double
        let gap: Double
        let maximumAlong: Double
    }

    func measure(_ wall: BuildingWallSnapshot.Wall, side: InteriorWallSide) throws -> Measure {
        guard wall.a.count == 2, wall.b.count == 2, wall.thicknessMM.isFinite,
              wall.thicknessMM > 0 else { throw BuildingFurnitureMove.Problem.wall }
        let a = Point(wall.a[0], wall.a[1]), delta = Point(wall.b[0], wall.b[1]) - a
        let length = hypot(delta.x, delta.y)
        guard length.isFinite, length >= 1 else { throw BuildingFurnitureMove.Problem.wall }
        let t = delta / length
        let n = side == .left ? Point(-t.y, t.x) : Point(t.y, -t.x)
        var start = Double.infinity, end = -Double.infinity, clearance = Double.infinity
        for point in corners {
            let along = dot(point - a, t)
            start = min(start, along)
            end = max(end, along)
            clearance = min(clearance, dot(point - a, n))
        }
        return Measure(tangent: t, normal: n, along: start,
                       gap: clearance - wall.thicknessMM / 2, maximumAlong: length - (end - start))
    }
}

extension FloeBuildingCADFurnitureBinding {
    func onFloor(_ id: UUID, in building: CADBuildingDocument?, snapshot: BuildingWallSnapshot) -> Bool {
        resolvedStorey(in: building, snapshot: snapshot) == id
    }

    func roomItem(on floor: UUID, in building: CADBuildingDocument?, snapshot: BuildingWallSnapshot) -> CADRoomItem {
        let level = resolvedStorey(in: building, snapshot: snapshot)
        return CADRoomItem(id: instanceID, sources: bodyIDs, occurrences: assemblyInstanceIDs,
                           selectable: level == floor, storeyID: level)
    }

    func resolvedStorey(in building: CADBuildingDocument?, snapshot: BuildingWallSnapshot) -> UUID? {
        if let room = placementInput.roomID {
            return building?.elements.first { $0.kind == .space && $0.id == room }?.storeyID
        }
        let floors = snapshot.storeys.filter { $0.elevationMM == placementInput.pose.floorElevationMM }
        return floors.count == 1 ? floors.first?.id : nil
    }
}

/// A sheet or confirmation expires independently of the persistent instance.
struct BuildingFurniturePrompt: Identifiable {
    let id = UUID()
    let selection: BuildingFurnitureSelection

    @MainActor
    func permits(_ current: Self?, in project: BuildingEditorProjectSession, on floor: UUID?) -> Bool {
        current?.id == id && selection.isCurrent(in: project, on: floor)
    }
}

struct BuildingFurnitureSelection: Identifiable {
    let item: FloeBuildingCADFurnitureBinding
    let number: Int
    let floor: UUID
    let snapshot: BuildingWallSnapshot
    let mount: UUID
    let preferredWall: UUID?
    var id: UUID { item.instanceID }
    var walls: [BuildingWallSnapshot.Wall] { snapshot.walls.filter { $0.storeyID == floor } }

    /// Convert the visible footprint centre back to the instance's original anchor.
    func planMove(center: [Double], yaw: Double) -> BuildingFurnitureMove? {
        let pose = item.placementInput.pose
        guard center.count == 2, center.allSatisfy({ $0.isFinite }), yaw.isFinite,
              let rotated = try? item.repositioned(x: pose.planXMM, y: pose.planYMM, yaw: yaw),
              let frame = BuildingFurnitureFootprint(rotated) else { return nil }
        return .absolute(x: pose.planXMM + (center[0] - frame.center.x),
                         y: pose.planYMM + (center[1] - frame.center.y), yaw: yaw)
    }

    func adjusted(x: Double, y: Double, turn: Double) throws -> BuildingFurnitureMove {
        let angle = (item.placementInput.pose.yawDegrees + turn).truncatingRemainder(dividingBy: 360)
        guard let frame = BuildingFurnitureFootprint(item),
              let move = planMove(center: [frame.center.x + x, frame.center.y + y],
                                  yaw: angle < 0 ? angle + 360 : angle) else {
            throw BuildingFurnitureMove.Problem.unsupported
        }
        return move
    }

    /// Keep the floor's menu order and instance numbers, even for identical assets.
    static func hits(at point: [Double], on floor: UUID?, in placements: [Self]) -> [Self] {
        placements.filter { $0.floor == floor && BuildingFurnitureFootprint($0.item)?.contains(point) == true }
    }

    @MainActor
    func isCurrent(in project: BuildingEditorProjectSession, on currentFloor: UUID?) -> Bool {
        guard floor == currentFloor, mount == project.mountID, !project.closed,
              !project.busy, project.furniture?.busy != true,
              project.cad.manifest.furniture.contains(item) else { return false }
        do {
            return try project.wallSnapshot() == snapshot
                && item.onFloor(floor, in: project.cad.building(), snapshot: snapshot)
        } catch {
            return false
        }
    }
}

enum BuildingFurnitureMove {
    case absolute(x: Double, y: Double, yaw: Double)
    case against(UUID, side: InteriorWallSide, along: Double, gap: Double, yaw: Double)

    enum Problem: Error {
        case number, wall, negative, tooLong, unsupported
        func message(_ zh: Bool) -> String {
            switch self {
            case .number: zh ? "请输入有效的坐标和角度。" : "Enter valid coordinates and an angle."
            case .wall: zh ? "请重新选择本层的墙。" : "Select a wall on this floor."
            case .negative: zh ? "A 端边距和墙面净距不能为负。" : "Offset from A and clearance must be nonnegative."
            case .tooLong: zh ? "旋转后的家具超出 B 端，请减小 A 端边距或换一面墙。" : "The rotated furniture extends past B. Reduce the offset from A or choose a longer wall."
            case .unsupported: zh ? "这个角度无法保持原有尺寸，请调整角度。" : "This angle cannot preserve the imported fit. Try a different angle."
            }
        }
    }

    func resolve(_ selection: BuildingFurnitureSelection) throws -> FurniturePose {
        var pose = selection.item.placementInput.pose
        switch self {
        case let .absolute(x, y, yaw):
            pose.planXMM = x
            pose.planYMM = y
            pose.yawDegrees = yaw
        case let .against(id, side, along, gap, yaw):
            guard let wall = selection.walls.first(where: { $0.id == id }) else { throw Problem.wall }
            guard along.isFinite, gap.isFinite, yaw.isFinite else { throw Problem.number }
            guard along >= 0, gap >= 0 else { throw Problem.negative }
            guard let rotated = try? selection.item.repositioned(x: pose.planXMM, y: pose.planYMM, yaw: yaw),
                  let frame = BuildingFurnitureFootprint(rotated) else { throw Problem.unsupported }
            let m = try frame.measure(wall, side: side)
            guard along <= m.maximumAlong + 1e-7 else { throw Problem.tooLong }
            let offset = m.tangent * (along - m.along) + m.normal * (gap - m.gap)
            pose.planXMM += offset.x
            pose.planYMM += offset.y
            pose.yawDegrees = yaw
        }
        guard [pose.planXMM, pose.planYMM, pose.yawDegrees].allSatisfy({ $0.isFinite && abs($0) <= 1e9 }) else {
            throw Problem.number
        }
        return pose
    }
}

enum BuildingFurnitureHistory: Equatable {
    case move(before: FloeBuildingCADFurnitureBinding, after: FloeBuildingCADFurnitureBinding)
    case placement(FloeBuildingCADFurnitureBinding, FurnitureAssetPin, addedPin: Bool)

    case removal(FloeBuildingCADFurnitureBinding, token: UUID, priorOrder: [UUID])

    // The native step key. For removal this must not collide with the earlier insertion.
    var placementID: UUID? {
        if case let .removal(_, token, _) = self { return token }
        if case let .placement(item, _, _) = self { return item.instanceID }
        return nil
    }
}

@MainActor extension BuildingEditorProjectSession {
    func applyFurnitureMove(_ edit: BuildingFurnitureMove, selection: BuildingFurnitureSelection) throws {
        guard !closed else { throw BuildingEditorProjectError.closed }
        guard !busy, furniture?.busy != true else { throw BuildingEditorProjectError.busy }
        guard !cad.document.isReadOnly else { throw FloeBuildingCADError.readOnly }
        let building = try cad.building()
        guard mountID == selection.mount, try wallSnapshot() == selection.snapshot, state.wallRevision < Int.max,
              selection.item.onFloor(selection.floor, in: building, snapshot: selection.snapshot),
              cad.manifest.furniture.contains(selection.item) else { throw BuildingEditorProjectError.staleBuilding }
        let pose = try edit.resolve(selection)
        let old = selection.item.placementInput.pose
        if abs(old.planXMM - pose.planXMM) < 1e-7, abs(old.planYMM - pose.planYMM) < 1e-7,
           abs((old.yawDegrees - pose.yawDegrees).truncatingRemainder(dividingBy: 360)) < 1e-9 { return }
        let policy = try roomPolicy(floor: selection.floor, snapshot: selection.snapshot, building: building)
        _ = try policy.resolve(edit, for: selection)
        busy = true
        defer { busy = false }
        let before = cad.manifest, oldState = state, changed = stateChanged
        let checkpoint = cad.document.captureEditCheckpoint()
        do {
            let moved = try cad.moveFurniture(selection.item, x: pose.planXMM, y: pose.planYMM,
                                              yaw: pose.yawDegrees, expectedChange: selection.snapshot.changeCount)
            state.wallRevision += 1
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            try retainNativeReferences()
            let rooms = before.building?.rooms ?? []
            wallUndoRecords.append(.init(beforeFinishes: state.wallFinishes, afterFinishes: state.wallFinishes,
                beforeBuilding: building, afterBuilding: building, beforeRooms: rooms, afterRooms: rooms,
                geometryChanged: true, furniture: .move(before: selection.item, after: moved)))
            movedFurnitureIDs.insert(moved.instanceID)
            if wallUndoRecords.count > 256 { wallUndoRecords.removeFirst(wallUndoRecords.count - 256) }
            wallRedoRecords.removeAll()
        } catch {
            if cad.manifest != before {
                cad.document.restoreEditCheckpoint(checkpoint)
                try cad.installManifest(before)
            }
            state = oldState
            stateChanged = changed
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            throw error
        }
    }

    func removeFurniture(selection: BuildingFurnitureSelection) throws {
        guard !closed else { throw BuildingEditorProjectError.closed }
        guard !busy, furniture?.busy != true else { throw BuildingEditorProjectError.busy }
        guard !cad.document.isReadOnly else { throw FloeBuildingCADError.readOnly }
        let item = selection.item
        guard mountID == selection.mount, try wallSnapshot() == selection.snapshot,
              state.wallRevision < Int.max else { throw BuildingEditorProjectError.staleBuilding }
        let building = try cad.building(), before = cad.manifest
        guard item.onFloor(selection.floor, in: building, snapshot: selection.snapshot),
              before.furniture.contains(item), state.native.furniture == before.furniture,
              state.assetPins.contains(where: { $0.assetID == item.assetID && $0.version == item.assetVersion &&
                  $0.sourceSHA256 == item.sourceSHA256 && $0.dependencySHA256 == item.dependencySHA256 }),
              cad.document.buildingPlacementHistoryMatches(instances: Set(before.furniture.map(\.instanceID)))
        else { throw BuildingEditorProjectError.staleBuilding }

        busy = true
        defer { busy = false }
        let token = UUID(), checkpoint = cad.document.captureEditCheckpoint()
        let oldState = state, changed = stateChanged
        do {
            try cad.removeFurniture(item, token: token, expectedChange: selection.snapshot.changeCount)
            state.wallRevision += 1
            try retainNativeReferences()
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            let rooms = before.building?.rooms ?? []
            wallUndoRecords.append(.init(beforeFinishes: state.wallFinishes, afterFinishes: state.wallFinishes,
                beforeBuilding: building, afterBuilding: building, beforeRooms: rooms, afterRooms: rooms,
                geometryChanged: true, furniture: .removal(item, token: token, priorOrder: before.furniture.map(\.instanceID))))
            if wallUndoRecords.count > 256 { wallUndoRecords.removeFirst(wallUndoRecords.count - 256) }
            wallRedoRecords.removeAll()
            if furniture?.completedPlacementID == item.instanceID { furniture?.completedPlacementID = nil }
        } catch {
            if cad.manifest != before {
                cad.document.restoreEditCheckpoint(checkpoint)
                try cad.installManifest(before)
            }
            state = oldState
            stateChanged = changed
            lastObservedWallChangeCount = cad.document.buildingChangeCount
            throw error
        }
    }

    func restoreFurniture(_ change: BuildingFurnitureHistory, undo: Bool) throws {
        var manifest = cad.manifest
        var pins = state.assetPins
        switch change {
        case let .move(before, after):
            let source = undo ? after : before, target = undo ? before : after
            guard let index = manifest.furniture.firstIndex(of: source) else { throw BuildingEditorProjectError.staleBuilding }
            try cad.validateFurnitureBinding(target)
            manifest.furniture[index] = target
        case let .removal(item, token, order):
            guard cad.document.buildingPlacementStep(redo: undo) == token,
                  let index = order.firstIndex(of: item.instanceID),
                  pins.contains(where: { $0.assetID == item.assetID && $0.version == item.assetVersion &&
                      $0.sourceSHA256 == item.sourceSHA256 && $0.dependencySHA256 == item.dependencySHA256 })
            else { throw BuildingEditorProjectError.staleBuilding }
            if undo {
                guard manifest.furniture.map(\.instanceID) == order.filter({ $0 != item.instanceID }),
                      item.placementInput.roomID.map({ id in manifest.building?.rooms.contains { $0.roomID == id } == true }) ?? true
                else { throw BuildingEditorProjectError.staleBuilding }
                try cad.validateFurnitureBinding(item)
                manifest.furniture.insert(item, at: index)
            } else {
                guard manifest.furniture.map(\.instanceID) == order, manifest.furniture[index] == item,
                      try cad.document.buildingPlacementIsAbsent(bodies: item.bodyIDs, instances: item.assemblyInstanceIDs)
                else { throw BuildingEditorProjectError.staleBuilding }
                manifest.furniture.remove(at: index)
            }
        case let .placement(item, pin, addedPin):
            // After a native undo the exact step must be at the top of redo, and vice versa.
            guard cad.document.buildingPlacementStep(redo: undo) == item.instanceID else {
                throw BuildingEditorProjectError.staleBuilding
            }
            if undo {
                guard manifest.furniture.last == item, pins.contains(pin),
                      try cad.document.buildingPlacementIsAbsent(bodies: item.bodyIDs,
                                                                 instances: item.assemblyInstanceIDs) else {
                    throw BuildingEditorProjectError.staleBuilding
                }
                manifest.furniture.removeLast()
                if addedPin && !manifest.furniture.contains(where: {
                    $0.assetID == pin.assetID && $0.assetVersion == pin.version
                }) {
                    pins.removeAll { $0 == pin }
                }
            } else {
                guard !manifest.furniture.contains(where: { $0.instanceID == item.instanceID }),
                      item.placementInput.roomID.map({ id in manifest.building?.rooms.contains { $0.roomID == id } == true }) ?? true
                else { throw BuildingEditorProjectError.staleBuilding }
                try cad.validateFurnitureBinding(item)
                let url = workingCopy.assetResourcesDirectoryURL.appendingPathComponent(pin.manifestSHA256, isDirectory: true)
                let offline = try FurnitureAssetOfflineCopy(rootURL: url)
                guard offline.pin == pin else { throw BuildingEditorProjectError.missingResource }
                _ = try offline.verify()
                if !pins.contains(pin) {
                    guard addedPin, !pins.contains(where: { $0.assetID == pin.assetID && $0.version == pin.version })
                    else { throw BuildingEditorProjectError.staleBuilding }
                    pins.append(pin)
                }
                manifest.furniture.append(item)
            }
        }
        try cad.installManifest(manifest)
        state.assetPins = pins
    }

    func clearPlacementNotice(_ record: BuildingWallHistoryEntry) {
        guard case let .placement(item, pin, addedPin)? = record.furniture else { return }
        if addedPin { furniture?.clearRetiredProjectSelection(pin) }
        if furniture?.completedPlacementID == item.instanceID {
            furniture?.completedPlacementID = nil
        }
    }

    // A direct 3D action does not run through the plan toolbar. Accept only the
    // matching command or an exact known move, never infer removal from a name.
    func reconcileFurnitureHistory() throws {
        guard let last = lastObservedWallChangeCount, last != cad.document.buildingChangeCount else { return }
        if last < Int.max, last + 1 == cad.document.buildingChangeCount, state.wallRevision < Int.max {
            for undo in [true, false] {
                guard let entry = undo ? wallUndoRecords.last : wallRedoRecords.last,
                      let change = entry.furniture, try cad.building() == entry.beforeBuilding else { continue }
                switch change {
                case let .move(before, after):
                    guard cad.manifest.furniture.contains(undo ? after : before),
                          (try? cad.validateFurnitureBinding(undo ? before : after)) != nil else { continue }
                case let .removal(_, token, _):
                    guard cad.document.buildingPlacementStep(redo: undo) == token else { continue }
                case let .placement(item, _, _):
                    guard cad.document.buildingPlacementStep(redo: undo) == item.instanceID else { continue }
                }
                try restoreFurniture(change, undo: undo)
                if !undo, case let .removal(item, _, _) = change, furniture?.completedPlacementID == item.instanceID {
                    furniture?.completedPlacementID = nil
                }
                if undo {
                    clearPlacementNotice(entry)
                    wallRedoRecords.append(wallUndoRecords.removeLast())
                } else { wallUndoRecords.append(wallRedoRecords.removeLast()) }
                state.wallRevision += 1
                state.native = cad.manifest
                stateChanged = true
                lastObservedWallChangeCount = cad.document.buildingChangeCount
                return
            }
        }
        // An unrelated native edit or a burst of undos cannot authorize dropping
        // bindings. Fence a mismatched generation instead of publishing stale IDs.
        let current = cad.manifest.furniture
        guard cad.document.buildingPlacementHistoryMatches(instances: Set(current.map(\.instanceID)))
        else { throw BuildingEditorProjectError.staleBuilding }
        var checked = Set<UUID>()
        for entry in wallUndoRecords + wallRedoRecords {
            let item: FloeBuildingCADFurnitureBinding
            switch entry.furniture {
            case let .placement(value, _, _)?, let .removal(value, _, _)?:
                item = value
            default: continue
            }
            guard checked.insert(item.instanceID).inserted else { continue }
            if let placed = current.first(where: { $0.instanceID == item.instanceID }) {
                try cad.validateFurnitureBinding(placed)
            } else if try !cad.document.buildingPlacementIsAbsent(bodies: item.bodyIDs, instances: item.assemblyInstanceIDs) {
                throw BuildingEditorProjectError.staleBuilding
            }
        }
    }
}
#endif
