// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import XCTest
import CryptoKit
import UIKit
import simd
import FloeBuildingAssets
import FloeBuildingProject
import FloeInteriorCore
import FloeBuildingResources
@testable import FloeCAD
@testable import FloeBuildingEditor
@testable import FloeBuildingCAD

@MainActor
final class BuildingDraftingProjectIntegrationTests: XCTestCase {
    func testPartialFurnitureContactRejectsDraftMoveCopyAndRotationWithoutHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("Room")
        let p = try await BuildingEditorProjectSession.create(at: url, name: "Room",
            assetLibraryDirectory: root.appendingPathComponent("Library"))
        let token = try p.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
        try await p.createPresetRoom(.init(), floor: floor, name: "Room", finish: "wood-oak",
                                     chinese: false, mount: p.mountID, snapshot: token)
        let w = try XCTUnwrap(p.furniture)
        @MainActor func place(_ item: BuildingPlanItem, _ x: Double, _ y: Double, _ yaw: Double) async -> UUID {
            let id = UUID()
            w.confirmPlan(item, id: id, pose: .init(planXMM: x, planYMM: y, floorElevationMM: 0,
                elevationAboveFloorMM: 0, yawDegrees: yaw, anchor: .bottomCenter), room: nil,
                chinese: false, validate: {})
            await w.waitForIdle()
            return id
        }
        let bed = await place(.basic(.bed), 2950, 1500, 270)
        XCTAssertEqual(w.completedPlacementID, bed)
        let item = BuildingPlanItem.fixture(try XCTUnwrap(BuildingLocalModel.all.first { $0.id == "nightstand_450" }))
        let before = try p.wallSnapshot(), pins = p.state.assetPins
        let preview = try p.roomPolicy(floor: floor, snapshot: before, building: p.nativeDocument.building())
        try preview.preview(item, center: [3800,475], yaw: 270, bottom: 0)
        XCTAssertThrowsError(try preview.preview(item, center: [3800,476], yaw: 270, bottom: 0)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        let bad = await place(item, 3800, 500, 270)
        XCTAssertNotEqual(w.completedPlacementID, bad)
        XCTAssertEqual(w.roomConflict, .occupied)
        XCTAssertEqual(p.cad.manifest.furniture.map(\.instanceID), [bed])
        XCTAssertEqual(p.state.assetPins, pins)
        XCTAssertEqual(try p.wallSnapshot(), before)
        let cabinet = await place(item, 3800, 2575, 270)
        let source = try XCTUnwrap(p.cad.manifest.furniture.last)
        XCTAssertEqual(cabinet, source.instanceID)
        let snapshot = try p.wallSnapshot(), stored = p.cad.manifest.furniture
        let back = p.wallUndoRecords, forward = p.wallRedoRecords
        let pick = BuildingFurnitureSelection(item: source, number: 2, floor: floor, snapshot: snapshot,
                                              mount: p.mountID, preferredWall: nil)
        XCTAssertThrowsError(try p.applyFurnitureMove(.absolute(x: 3800, y: 500, yaw: 270), selection: pick))
        let copy = BuildingPlanItem.duplicate(source.placementInput, source.actualDimensionsMM)
        let failed = await place(copy, 3800, 500, 270)
        XCTAssertNotEqual(w.completedPlacementID, failed)
        XCTAssertEqual(w.roomConflict, .occupied)
        XCTAssertEqual(try p.wallSnapshot(), snapshot)
        XCTAssertEqual(p.cad.manifest.furniture, stored)
        XCTAssertEqual(p.wallUndoRecords, back)
        XCTAssertEqual(p.wallRedoRecords, forward)
        let table = await place(.basic(.table), 1000, 1100, 0)
        XCTAssertEqual(w.completedPlacementID, table)
        let chair = await place(.basic(.chair), 250, 1100, 90)
        XCTAssertEqual(w.completedPlacementID, chair)
        let seated = try XCTUnwrap(p.cad.manifest.furniture.last)
        let last = try p.wallSnapshot()
        let seat = BuildingFurnitureSelection(item: seated, number: 4, floor: floor, snapshot: last,
                                              mount: p.mountID, preferredWall: nil)
        XCTAssertThrowsError(try p.applyFurnitureMove(.absolute(x: 250, y: 1100, yaw: 0), selection: seat)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        XCTAssertEqual(try p.wallSnapshot(), last)
        try await p.checkpoint()
        try await p.close()
        let again = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: root.appendingPathComponent("Empty"))
        XCTAssertEqual(again.cad.manifest.furniture.map(\.instanceID), [bed,cabinet,table,chair])
        XCTAssertEqual(again.cad.manifest.furniture.last, seated)
        // Keep the actual imported bodies and native transforms. Vary only
        // the catalog version in memory. Never write a substituted pin.
        typealias Contact = BuildingFurnitureContact
        func legacy(_ item: FloeBuildingCADFurnitureBinding) throws -> FloeBuildingCADFurnitureBinding {
            var old = item
            old.assetVersion = "0.9.0"
            old.placementInput.assetVersion = old.assetVersion
            old.placementPlan = try FurniturePlacementPlanner.make(old.placementInput)
            XCTAssertTrue(try Contact.placed(old.placementInput, plan: old.placementPlan).isEmpty)
            return old
        }
        let legacyTable = try legacy(XCTUnwrap(again.cad.manifest.furniture.first { $0.instanceID == table }))
        let legacySeat = try legacy(seated)
        let legacyBed = try legacy(XCTUnwrap(again.cad.manifest.furniture.first { $0.instanceID == bed }))
        let originals = again.cad.manifest
        let restored = try again.wallSnapshot()
        let model = try XCTUnwrap(again.nativeDocument.building())
        let join = try again.nativeDocument.authoredBuildingJoints(model)
        let old = [legacyBed,legacyTable,legacySeat]
        let panels = Contact.panels(old, in: again.nativeDocument)
        for (binding, count) in [(legacyBed,10),(legacyTable,5),(legacySeat,8)] {
            XCTAssertEqual(try Contact.solids(binding, panels: panels).count, count)
            XCTAssertTrue(try Contact.solids(binding, panels: [:]).isEmpty)
        }
        @MainActor func obstacles(_ items: [FloeBuildingCADFurnitureBinding]) throws -> BuildingRoomPolicy {
            try BuildingRoomPolicy(floor: floor, snapshot: restored, building: model,
                furniture: items, rooms: originals.building?.rooms ?? [], joint: join, panels: panels)
        }
        let fixedBed = try obstacles([legacyBed])
        try fixedBed.preview(item, center: [3800,475], yaw: 270, bottom: 0)
        XCTAssertThrowsError(try fixedBed.preview(item, center: [3800,476], yaw: 270, bottom: 0)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        try fixedBed.preview(item, center: [3800,476], yaw: 270, bottom: 1000)
        let fixedTable = try obstacles([legacyTable])
        let contact = try legacySeat.repositioned(x: 250, y: 1187, yaw: 90)
        let collision = try legacySeat.repositioned(x: 250, y: 1188, yaw: 90)
        try fixedTable.validate(legacySeat)
        try fixedTable.validate(contact)
        XCTAssertThrowsError(try fixedTable.validate(collision)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        let beforeImport = try BuildingRoomPolicy(floor: floor, snapshot: restored, building: model,
            furniture: [legacyTable], rooms: originals.building?.rooms ?? [], joint: join,
            panels: Contact.panels([legacyTable], in: again.nativeDocument))
        let afterImport = beforeImport.including(collision, in: again.nativeDocument)
        XCTAssertThrowsError(try afterImport.validate(collision)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        let moving = try obstacles([legacyTable, legacySeat])
        XCTAssertThrowsError(try moving.validate(collision, moving: legacySeat)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        XCTAssertThrowsError(try moving.validate(legacySeat.repositioned(x: 250, y: 1100, yaw: 0), moving: legacySeat)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        let trapped = try obstacles([legacyTable, collision])
        try trapped.validate(legacySeat, moving: collision)
        let copyFrom = try legacySeat.repositioned(x: 1200, y: 2400, yaw: 90)
        let copying = try obstacles([legacyTable,copyFrom])
        XCTAssertThrowsError(try copying.validateCopy(collision, from: copyFrom)) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
        }
        try copying.validateCopy(contact, from: copyFrom)
        // Matching outer corners alone cannot certify this panel.
        let corners: [SIMD3<Float>] = [[0,0,0],[1,0,0],[1,1,0],[0,1,0],[0,0,1],[1,0,1],[1,1,1],[0,1,1]]
        var mesh = RenderMesh(positions: corners, normals: Array(repeating: .zero, count: 8), indices: [
            0,3,2,0,2,1,4,5,6,4,6,7,0,1,5,0,5,4,3,7,6,3,6,2,0,4,7,0,7,3,1,2,6,1,6,5])
        XCTAssertEqual(CADRoomPanel.panels(mesh).count, 1)
        mesh.indices[3] = 3
        XCTAssertTrue(CADRoomPanel.panels(mesh).isEmpty)
        mesh.indices.removeLast(3)
        XCTAssertTrue(CADRoomPanel.panels(mesh).isEmpty)
        XCTAssertEqual(again.cad.manifest, originals)
        XCTAssertEqual(try again.wallSnapshot(), restored)
        try await again.close()
        try FileManager.default.removeItem(at: root)
    }

    func testBedCannotJumpSolidDividerOrInvalidateRedo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let p = try await BuildingEditorProjectSession.create(at: root.appendingPathComponent("House"),
            name: "House", assetLibraryDirectory: root.appendingPathComponent("Library"))
        let floor = try XCTUnwrap(p.wallSnapshot().storeys.first?.id)
        for (a,b) in [([-100.0,-100.0],[8300.0,-100.0]), ([8300, -100],[8300,4100]),
                      ([8300,4100],[-100,4100]), ([-100,4100],[-100,-100]), ([4100,-100],[4100,4100])] {
            try await p.drawWall(.addWall(storeyID: floor, a: a, b: b, thicknessMM: 200,
                heightMM: 3000, name: nil), snapshot: p.wallSnapshot(), chinese: false)
        }
        let rooms = try XCTUnwrap(p.cad.manifest.building?.rooms)
        guard rooms.count == 2, rooms.allSatisfy({ $0.wallIDs.count == 4 && $0.openingIDs.isEmpty })
        else { return XCTFail("Expected two closed rooms and no doors") }
        XCTAssertEqual(rooms[0].wallIDs[1], rooms[1].wallIDs[3])
        try await p.adjustRoomHeight(rooms[1].roomID, height: 2600, drop: 0,
                                     mount: p.mountID, snapshot: p.wallSnapshot())
        let w = try XCTUnwrap(p.furniture)
        @MainActor func place(_ item: BuildingPlanItem, x: Double, y: Double) async -> UUID {
            let id = UUID()
            w.confirmPlan(item, id: id, pose: .init(planXMM: x, planYMM: y, floorElevationMM: 0,
                elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter), room: nil,
                chinese: false, validate: {})
            await w.waitForIdle()
            return id
        }
        @MainActor func undo() throws {
            let s = try p.wallSnapshot()
            _ = try p.undoWallChange(expectedChangeCount: s.changeCount, expectedWallRevision: s.wallRevision)
        }
        let right = await place(.basic(.bed), x: 6200, y: 2000)
        XCTAssertEqual(w.completedPlacementID, right)
        try undo()
        XCTAssertTrue(p.cad.manifest.furniture.isEmpty)
        let left = await place(.basic(.bed), x: 2000, y: 2000)
        let first = try XCTUnwrap(p.cad.manifest.furniture.first)
        XCTAssertEqual(first.instanceID, left)
        @MainActor func selection() throws -> BuildingFurnitureSelection {
            .init(item: first, number: 1, floor: floor, snapshot: try p.wallSnapshot(),
                  mount: p.mountID, preferredWall: nil)
        }
        try p.applyFurnitureMove(.absolute(x: 1600, y: 1800, yaw: 0), selection: selection())
        let moved = p.cad.manifest.furniture
        XCTAssertNotEqual(moved, [first])
        try undo()
        let token = try p.wallSnapshot()
        let back = p.wallUndoRecords, forward = p.wallRedoRecords
        XCTAssertFalse(forward.isEmpty)
        let rules = try p.roomPolicy(floor: floor, snapshot: token, building: p.nativeDocument.building())
        let jump = BuildingFurnitureMove.absolute(x: 6200, y: 2000, yaw: 0)
        let pick = try selection()
        XCTAssertNoThrow(try rules.validate(first.repositioned(x: 6200, y: 2000, yaw: 0)))
        for copying in [false, true] {
            XCTAssertThrowsError(try rules.resolve(jump, for: pick, copying: copying)) {
                XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .crossing)
            }
        }
        // Project an off-centre surface point with the actual oblique camera.
        // Preserve that initial hit through a blocked preview and a reversal.
        let scene = CADBuildingRoomViewport(document: p.nativeDocument, generation: token.changeCount,
            revision: token.wallRevision, palette: p.viewportFinishes,
            items: [.init(id: left, sources: first.bodyIDs, occurrences: first.assemblyInstanceIDs,
                          selectable: true, storeyID: floor)], selected: left, reset: 0,
            wallMode: .hidden, ceilingMode: .hidden, acceptsTouches: true,
            copyFloor: nil, copyTarget: nil) { _ in nil }.layer()
        var camera = TurntableCamera()
        camera.target = .init(4100, 500, -2000)
        camera.distance = 10000
        camera.elevation = 0.98
        camera.azimuth = 0.32
        let size = CGSize(width: 1200, height: 850)
        let offset = SIMD2<Float>(0.03, -0.04)
        let vp = camera.viewProjection(aspect: Float(size.width / size.height), centerOffset: offset)
        func projected(_ point: SIMD3<Float>) -> Ray {
            let clip = vp * SIMD4<Float>(point, 1)
            let screen = CGPoint(x: CGFloat(1 + clip.x / clip.w) * size.width / 2,
                                 y: CGFloat(1 - clip.y / clip.w) * size.height / 2)
            XCTAssertTrue(CGRect(origin: .zero, size: size).contains(screen))
            return camera.ray(through: screen, viewportSize: size, centerOffset: offset)
        }
        var cutaway = CADRoomCutaway(try XCTUnwrap(p.nativeDocument.building()))
        let visible = scene.presenting(cutaway.project(scene.scene, eye: SIMD3<Double>(camera.position),
                                                      walls: .hidden, ceilings: .hidden))
        for surface in [SIMD3<Float>(2600,615,-2700), SIMD3<Float>(2600,585,-1100)] {
            let held = try XCTUnwrap(visible.hit(projected(surface)))
            XCTAssertEqual(held.id, left)
            XCTAssertLessThan(simd_distance(held.point, surface), 1)
            func dragBy(_ mm: Float) throws -> SIMD2<Double> {
                let ray = projected(held.point + SIMD3<Float>(mm, 0, 0))
                let d = try XCTUnwrap(CADRoomLayer.offset(ray: ray, grab: held.point))
                XCTAssertEqual(d.x, Double(mm), accuracy: 1)
                XCTAssertEqual(d.y, 0, accuracy: 1)
                return d
            }
            for dx: Float in [500, 1600, 200, 4200] {
                let delta = try dragBy(dx)
                if dx == 1600 || dx == 4200 {
                    XCTAssertThrowsError(try rules.drag(pick, delta: delta)) {
                        XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, dx == 1600 ? .wall : .crossing)
                    }
                } else {
                    let (_, edit, _) = try rules.drag(pick, delta: delta)
                    let pose = try edit.resolve(pick)
                    XCTAssertEqual(pose.planXMM, 2000 + Double(dx), accuracy: 1)
                    XCTAssertEqual(pose.planYMM, 2000, accuracy: 1)
                    XCTAssertEqual(pose.floorElevationMM, 0)
                }
            }
        }
        XCTAssertThrowsError(try rules.drag(pick, delta: .init(4200,0)))
        XCTAssertThrowsError(try p.applyFurnitureMove(jump, selection: pick))
        @MainActor func unchanged() throws {
            XCTAssertEqual(try p.wallSnapshot(), token)
            XCTAssertEqual(p.cad.manifest.furniture, [first])
            XCTAssertEqual(p.wallUndoRecords, back)
            XCTAssertEqual(p.wallRedoRecords, forward)
        }
        try unchanged()
        let copy = BuildingPlanItem.duplicate(first.placementInput, first.actualDimensionsMM)
        let failed = await place(copy, x: 6200, y: 2000)
        XCTAssertNotEqual(w.completedPlacementID, failed)
        XCTAssertEqual(w.roomConflict, .crossing)
        try unchanged()
        _ = try p.redoWallChange(expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
        XCTAssertEqual(p.cad.manifest.furniture, moved)
        try undo()
        try p.applyFurnitureMove(.absolute(x: 950, y: 2000, yaw: 0), selection: selection())
        let source = try XCTUnwrap(p.cad.manifest.furniture.first)
        let placed = await place(.duplicate(source.placementInput, source.actualDimensionsMM), x: 3050, y: 2000)
        XCTAssertEqual(p.cad.manifest.furniture.map(\.instanceID), [left, placed])
        try undo()
        XCTAssertEqual(p.cad.manifest.furniture, [source])
        try await p.close()
        try FileManager.default.removeItem(at: root)
    }

    func testWindowFrameBlocksRoomPickButClearGlassDoesNot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let p = try await BuildingEditorProjectSession.create(at: root.appendingPathComponent("Studio"),
            name: "Studio", assetLibraryDirectory: root.appendingPathComponent("Library"))
        let token = try p.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
        try await p.createPresetRoom(.init(), floor: floor, name: "Studio", finish: "wood-oak",
                                     chinese: false, mount: p.mountID, snapshot: token)
        let w = try XCTUnwrap(p.furniture), id = UUID()
        w.confirmPlan(.basic(.bed), id: id, pose: .init(planXMM: 2450, planYMM: 1850,
            floorElevationMM: 0, elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter),
            room: nil, chinese: false, validate: {})
        await w.waitForIdle()
        let bed = try XCTUnwrap(p.cad.manifest.furniture.first)
        let s = try p.wallSnapshot()
        let layer = CADBuildingRoomViewport(document: p.nativeDocument, generation: s.changeCount,
            revision: s.wallRevision, palette: p.viewportFinishes, items: [.init(id: id, sources: bed.bodyIDs,
                occurrences: bed.assemblyInstanceIDs, selectable: true)], selected: id, reset: 0,
            wallMode: .solid, ceilingMode: .solid, acceptsTouches: true, copyFloor: nil, copyTarget: nil) { _ in nil }.layer()
        let model = try XCTUnwrap(p.nativeDocument.building())
        var cut = CADRoomCutaway(model)
        func through(_ x: Float) -> Ray {
            .init(origin: .init(x,1800,-3500), direction: simd_normalize(SIMD3<Float>(0,-1000,1500)))
        }
        let pane = try XCTUnwrap(model.elements.first { $0.kind == .window })
        XCTAssertEqual(HitTester.pickBody(ray: through(2450), in: layer.scene)?.bodyID.raw, pane.bodyID)
        XCTAssertEqual(layer.hit(through(2450))?.id, id)
        XCTAssertNil(layer.hit(through(2000)))
        XCTAssertNil(layer.visibleFloor(through(2000), elevation: 0))
        let blocked = Ray(origin: .init(2450,1200,500), direction: simd_normalize(SIMD3<Float>(0,-800,-2500)))
        XCTAssertNil(layer.hit(blocked))
        for mode in [CADRoomVisibility.hidden, .translucent] {
            let view = layer.presenting(cut.project(layer.scene, eye: .init(2450,1200,500),
                                                    walls: mode, ceilings: .hidden))
            XCTAssertEqual(view.hit(blocked)?.id, id)
            XCTAssertNil(view.visibleFloor(blocked, elevation: 0))
        }
        // A low oblique view must be able to see past the near exterior,
        // without making the window on the far wall disappear.
        for style in [CADRoomNearWall.Style.hide, .fade] {
            let view = layer.presenting(cut.project(layer.scene, eye: .init(2450,1200,500),
                walls: .solid, ceilings: .hidden, near: .init(storeyID: floor, style: style),
                target: .init(2450,800,-1850)))
            XCTAssertEqual(view.hit(blocked)?.id, id)
            XCTAssertTrue(view.scene.bodies.contains { $0.id.raw == pane.bodyID })
            XCTAssertNil(view.visibleFloor(blocked, elevation: 0))
        }
        XCTAssertNotNil(layer.visibleFloor(.init(origin: .init(600,1500,-800), direction: .init(0,-1,0)), elevation: 0))
        XCTAssertEqual(try p.wallSnapshot(), s)
        XCTAssertEqual(p.cad.manifest.furniture, [bed])
        try await p.close()
        try FileManager.default.removeItem(at: root)
    }

    func testSplitOneShellAndAdjustOnlySecondRoom() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("Room")
        let p = try await BuildingEditorProjectSession.create(at: url, name: "Room",
            assetLibraryDirectory: root.appendingPathComponent("Assets"))
        let token = try p.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
        @MainActor func draw(_ a: [Double], _ b: [Double], thickness: Double = 200) async throws {
            try await p.drawWall(.addWall(storeyID: floor, a: a, b: b, thicknessMM: thickness,
                heightMM: 3000, name: nil), snapshot: p.wallSnapshot(), chinese: false)
        }
        try await draw([-100,-100],[4100,-100])
        try await draw([4100,-100],[4100,3100])
        try await draw([4100,3100],[-100,3100])
        XCTAssertEqual(p.cad.manifest.building?.rooms.count,0)
        try await draw([-100,3100],[-100,-100])
        let parent = try XCTUnwrap(p.cad.manifest.building?.rooms.first)
        let before = try XCTUnwrap(p.nativeDocument.building())
        XCTAssertEqual(before.elements.first { $0.id == parent.roomID }?.areaM2,12)
        XCTAssertFalse(BuildingRoomTopology.hasHeightOptions(before.elements))
        let bottom = parent.wallIDs[0], top = parent.wallIDs[2]
        try await p.applyPlanEdit(.opening(bottom, id:nil, kind:.door, offset:250, width:900,
                                          height:2100, sill:0), snapshot:p.wallSnapshot())
        try await p.applyPlanEdit(.opening(top, id:nil, kind:.window, offset:300, width:1200,
                                          height:1450, sill:900), snapshot:p.wallSnapshot())
        let original = try p.nativeDocument.building()
        do { try await draw([2000,-800],[2000,3400]); XCTFail("cross") }
        catch BuildingPartitionGate.Issue.cross {}
        do { try await draw([400,-100],[400,3100]); XCTFail("door") }
        catch BuildingPartitionGate.Issue.reveal {}
        XCTAssertEqual(try p.nativeDocument.building(),original)
        try await draw([2000,3100],[2000,-100],thickness:120)
        let rooms = try XCTUnwrap(p.cad.manifest.building?.rooms)
        XCTAssertEqual(rooms.count,2)
        guard let second = rooms.last, second.roomID != parent.roomID else { return XCTFail("split") }
        XCTAssertEqual(rooms[0].wallIDs[1],second.wallIDs[3])
        XCTAssertEqual(rooms.map { $0.openingIDs.count },[1,1])
        let beforeSave = try p.wallSnapshot(), sameMount = p.mountID
        let edits = p.wallUndoRecords.count
        try await p.checkpoint()
        let old = try p.wallSnapshot()
        XCTAssertEqual(p.mountID, sameMount)
        XCTAssertEqual(old.changeCount, beforeSave.changeCount)
        XCTAssertEqual(old.wallRevision, beforeSave.wallRevision)
        XCTAssertNotEqual(old.generationID, beforeSave.generationID)
        XCTAssertEqual(BuildingWallPlanEditor.publicationToRead(in: p, since: beforeSave), old.generationID)
        XCTAssertNil(BuildingWallPlanEditor.publicationToRead(in: p, since: old))
        do {
            try await p.adjustRoomHeight(second.roomID, height:2600, drop:100, mount:sameMount,
                                         snapshot:beforeSave, confirmUpgrade:true)
            XCTFail("Pre-save callback accepted")
        } catch BuildingEditorProjectError.staleBuilding {}
        XCTAssertEqual(p.wallUndoRecords.count, edits)
        XCTAssertTrue(try p.listProjectCopies().isEmpty)
        do {
            try await p.adjustRoomHeight(second.roomID, height:2400, drop:100, mount:p.mountID, snapshot:old)
            XCTFail("low ceiling")
        } catch BuildingRoomTopology.Issue.opening {}
        XCTAssertEqual(try p.wallSnapshot(),old)
        XCTAssertFalse(BuildingRoomTopology.hasHeightOptions(try XCTUnwrap(p.nativeDocument.building()).elements))
        XCTAssertTrue(try p.listProjectCopies().isEmpty)
        try await p.adjustRoomHeight(second.roomID, height:2600, drop:0, mount:sameMount, snapshot:old)
        let fixed = try XCTUnwrap(p.nativeDocument.building())
        let stage = try p.wallSnapshot()
        XCTAssertEqual(stage.generationID, old.generationID)
        XCTAssertEqual(fixed.elements.first { $0.id == parent.roomID }?.heightMM, 3000)
        XCTAssertEqual(fixed.elements.first { $0.id == second.roomID }?.heightMM, 2600)
        XCTAssertFalse(BuildingRoomTopology.hasHeightOptions(fixed.elements))
        XCTAssertTrue(try p.listProjectCopies().isEmpty)
        do {
            try await p.adjustRoomHeight(second.roomID, height:2600, drop:100, mount:sameMount, snapshot:stage)
            XCTFail("Missing upgrade confirmation")
        } catch BuildingRoomTopology.UpgradeIssue.confirmation {}
        XCTAssertEqual(try p.wallSnapshot(), stage)
        XCTAssertTrue(try p.listProjectCopies().isEmpty)
        try await p.adjustRoomHeight(second.roomID, height:2600, drop:100, mount:sameMount,
                                     snapshot:stage, confirmUpgrade:true)
        XCTAssertEqual(p.wallUndoRecords.count, edits + 2)
        XCTAssertEqual(try p.listProjectCopies().count, 1)
        let firstBackup = try XCTUnwrap(p.listProjectCopies().first)
        XCTAssertEqual(firstBackup.sourceGenerationID, old.generationID)
        XCTAssertFalse(try p.verifiedPortableCopyURL(firstBackup).path.hasPrefix(url.path + "/"))
        let changed = try XCTUnwrap(p.nativeDocument.building())
        XCTAssertEqual(changed.elements.filter { $0.kind == .wall }.count,5)
        XCTAssertEqual(changed.elements.first { $0.id == parent.roomID }?.heightMM,3000)
        XCTAssertEqual(changed.elements.first { $0.id == second.roomID }?.clearHeight(on: changed.storeys[0]),2500)
        let after = try p.wallSnapshot()
        let layer = CADBuildingRoomViewport(document: p.nativeDocument, generation: after.changeCount,
            revision: after.wallRevision, palette: p.viewportFinishes, items: [], selected: nil, reset: 0,
            wallMode: .solid, ceilingMode: .solid, acceptsTouches: true, copyFloor: nil, copyTarget: nil) { _ in nil }.layer()
        var cut = CADRoomCutaway(changed)
        let wallIDs = Set(changed.elements.filter { $0.kind == .wall }.map(\.bodyID))
        let ceilingIDs = Set(rooms.map { CADBuildingIdentity.uuid($0.roomID, "display-ceiling") })
        let all = Set(layer.scene.bodies.map { $0.id.raw })
        XCTAssertEqual(wallIDs.count,5)
        XCTAssertTrue(wallIDs.union(ceilingIDs).isSubset(of:all))
        let aim = SIMD3<Double>(2000,1200,-1500)
        for (wallID, eye) in [(bottom, SIMD3<Double>(700,1200,900)), (top, SIMD3<Double>(3200,1200,-3900))] {
            let wall = try XCTUnwrap(changed.elements.first { $0.id == wallID })
            let opening = try XCTUnwrap(changed.elements.first { $0.hostID == wallID })
            let rails = ["left","right","head","sill","mullion"].map {
                CADBuildingIdentity.uuid(opening.id, "display-" + $0)
            }
            let family = Set([wall.bodyID,opening.bodyID] + Array(rails.prefix(opening.kind == .window ? 5 : 3)))
            XCTAssertTrue(family.isSubset(of:all))
            let low = cut.project(layer.scene, eye: eye, walls: .automatic, ceilings: .solid)
            XCTAssertFalse(low.bodies.contains { $0.id.raw == wall.bodyID && $0.isTranslucent })
            let hidden = cut.project(layer.scene, eye: eye, walls: .solid, ceilings: .solid,
                near: .init(storeyID:floor,style:.hide), target:aim)
            XCTAssertEqual(Set(hidden.bodies.map { $0.id.raw }), all.subtracting(family))
            let faded = cut.project(layer.scene, eye: eye, walls: .solid, ceilings: .hidden,
                near: .init(storeyID:floor,style:.fade), target:aim)
            XCTAssertEqual(Set(faded.bodies.map { $0.id.raw }), all.subtracting(ceilingIDs))
            XCTAssertTrue(family.isSubset(of:Set(faded.bodies.filter { $0.isTranslucent }.map { $0.id.raw })))
            XCTAssertFalse(faded.bodies.contains { wallIDs.contains($0.id.raw) && $0.id.raw != wall.bodyID && $0.isTranslucent })
        }
        let away = cut.project(layer.scene, eye: .init(700,1200,900), walls: .solid, ceilings: .solid,
            near: .init(storeyID:floor,style:.hide), target:.init(700,1200,1800))
        XCTAssertEqual(Set(away.bodies.map { $0.id.raw }),all)
        let otherFloor = cut.project(layer.scene, eye: .init(700,1200,900), walls: .solid, ceilings: .solid,
            near: .init(storeyID:UUID(),style:.hide), target:aim)
        XCTAssertEqual(Set(otherFloor.bodies.map { $0.id.raw }),all)
        let inside = cut.project(layer.scene, eye: .init(700,1200,-1500), walls: .solid, ceilings: .solid,
            near: .init(storeyID:floor,style:.hide), target:.init(3700,1200,-1500))
        XCTAssertEqual(Set(inside.bodies.map { $0.id.raw }),all)
        let restored = cut.project(layer.scene, eye: aim, walls: .solid, ceilings: .solid)
        XCTAssertEqual(Set(restored.bodies.map { $0.id.raw }),all)
        XCTAssertEqual(try p.wallSnapshot(),after)
        XCTAssertEqual(try p.nativeDocument.building(),changed)
        _ = try p.undoWallChange(expectedChangeCount:after.changeCount, expectedWallRevision:after.wallRevision)
        XCTAssertEqual(try p.nativeDocument.building(), fixed)
        let undoHeight = try p.wallSnapshot()
        _ = try p.undoWallChange(expectedChangeCount: undoHeight.changeCount, expectedWallRevision: undoHeight.wallRevision)
        XCTAssertEqual(try p.nativeDocument.building()?.elements.first { $0.id == second.roomID }?.heightMM,3000)
        let back = try p.wallSnapshot()
        _ = try p.redoWallChange(expectedChangeCount:back.changeCount, expectedWallRevision:back.wallRevision)
        XCTAssertEqual(try p.nativeDocument.building(), fixed)
        let redoDrop = try p.wallSnapshot()
        _ = try p.redoWallChange(expectedChangeCount: redoDrop.changeCount, expectedWallRevision: redoDrop.wallRevision)
        XCTAssertEqual(try p.nativeDocument.building(),changed)
        XCTAssertEqual(try p.listProjectCopies().count, 1)
        let finishes = p.state.floorFinishes
        try await p.checkpoint()
        try await p.close()
        let opened = try await BuildingEditorProjectSession.open(at:url, assetLibraryDirectory:root.appendingPathComponent("Empty"))
        XCTAssertEqual(try opened.nativeDocument.building(),changed)
        XCTAssertEqual(opened.cad.manifest.building?.rooms,rooms)
        XCTAssertEqual(opened.state.floorFinishes,finishes)
        try await checkSharedCeiling(opened, wall: second.wallIDs[3], left: parent.roomID,
                                     right: second.roomID, floor: floor)
        let finalModel = try opened.nativeDocument.building()
        let finalLinks = opened.cad.manifest.building?.rooms
        let finalItems = opened.cad.manifest.furniture, finalPins = opened.state.assetPins
        try await opened.checkpoint()
        try await opened.close()
        let again = try await BuildingEditorProjectSession.open(at: url,
            assetLibraryDirectory: root.appendingPathComponent("AnotherEmptyLibrary"))
        XCTAssertEqual(try again.nativeDocument.building(), finalModel)
        XCTAssertEqual(again.cad.manifest.building?.rooms, finalLinks)
        XCTAssertEqual(again.state.floorFinishes, finishes)
        XCTAssertEqual(again.cad.manifest.furniture, finalItems)
        XCTAssertEqual(again.state.assetPins, finalPins)
        try await again.close()
        try FileManager.default.removeItem(at:root)
    }

    // Continue the original split-room fixture after its first verified reopen.
    private func checkSharedCeiling(_ p: BuildingEditorProjectSession, wall: UUID, left: UUID,
                                    right: UUID, floor: UUID) async throws {
        typealias Issue = BuildingRoomTopology.Issue
        let initial = try XCTUnwrap(p.nativeDocument.building())
        let level = try XCTUnwrap(initial.storeys.first { $0.id == floor })
        let divider = try XCTUnwrap(initial.elements.first { $0.id == wall })
        let other = try XCTUnwrap(initial.elements.first { $0.id == left })
        let room = try XCTUnwrap(initial.elements.first { $0.id == right })
        let outer = initial.elements.filter { $0.kind == .door || $0.kind == .window }
        XCTAssertEqual(other.clearHeight(on: level), 3000)
        XCTAssertEqual(divider.heightMM, 3000)
        XCTAssertEqual(room.a, [2060, 0])
        XCTAssertEqual(room.b, [4000, 3000])
        XCTAssertEqual(room.clearHeight(on: level), 2500)
        XCTAssertEqual(outer.count, 2)
        XCTAssertTrue(outer.contains { $0.kind == .window && $0.baseOffsetMM + $0.heightMM == 2350 })

        @MainActor func set(_ height: Double, _ drop: Double) async throws {
            try await p.adjustRoomHeight(right, height: height, drop: drop, mount: p.mountID,
                                         snapshot: p.wallSnapshot(), confirmUpgrade: true)
        }
        @MainActor func hole(_ kind: CADBuildingElement.Kind, top: Double, id: UUID? = nil,
                             selection: BuildingWallSnapshot? = nil) async throws {
            let token = try selection ?? p.wallSnapshot()
            let sill = kind == .window ? 900.0 : 0.0
            try await p.applyPlanEdit(.opening(wall, id: id, kind: kind, offset: kind == .door ? 300 : 1750,
                width: 900, height: top - sill, sill: sill), snapshot: token)
        }
        @MainActor func rejected(_ issue: Issue?, _ action: @MainActor () async throws -> Void) async throws {
            let token = try p.wallSnapshot(), model = try p.nativeDocument.building()
            let links = p.cad.manifest.building?.rooms, items = p.cad.manifest.furniture
            let state = p.state, back = p.wallUndoRecords, forward = p.wallRedoRecords
            do {
                try await action()
                if issue != nil { XCTFail("Rejected edit was accepted") }
            } catch let reason as Issue {
                XCTAssertEqual(issue, reason)
                if case .openingClearance = reason {
                    let zh = BuildingPlanInspector.submissionMessage(reason, chinese: true)
                    let en = BuildingPlanInspector.submissionMessage(reason, chinese: false)
                    XCTAssertTrue(zh.contains("底距与洞口高度之和") && zh.contains("净高（2500 mm）"))
                    XCTAssertTrue(en.contains("sill plus opening height") && en.contains("clear height (2500 mm)"))
                }
            }
            let after = try p.wallSnapshot()
            // A verified import rollback can advance the native change counter.
            if issue != nil { XCTAssertEqual(after, token) }
            XCTAssertEqual(after.walls, token.walls)
            XCTAssertEqual(after.storeys, token.storeys)
            XCTAssertEqual(after.wallRevision, token.wallRevision)
            XCTAssertEqual(after.recordsRevision, token.recordsRevision)
            XCTAssertEqual(after.generationID, token.generationID)
            XCTAssertEqual(try p.nativeDocument.building(), model)
            XCTAssertEqual(p.cad.manifest.building?.rooms, links)
            XCTAssertEqual(p.cad.manifest.furniture, items)
            XCTAssertEqual(p.state, state)
            XCTAssertEqual(p.wallUndoRecords, back)
            XCTAssertEqual(p.wallRedoRecords, forward)
        }

        // The wall is 3000 high. Only its right-hand room has a 2500 ceiling.
        for kind in [CADBuildingElement.Kind.door, .window] {
            let selection = try p.wallSnapshot()
            try await rejected(.openingClearance(2500)) { try await hole(kind, top: 2501, selection: selection) }
            try await hole(kind, top: 2500, selection: selection)
        }
        let shared = try XCTUnwrap(p.nativeDocument.building()).elements.filter { $0.hostID == wall }
        let door = try XCTUnwrap(shared.first { $0.kind == .door })
        let window = try XCTUnwrap(shared.first { $0.kind == .window })
        XCTAssertEqual(shared.count, 2)
        XCTAssertEqual(door.offsetMM, 300)
        XCTAssertEqual(window.offsetMM, 1750)
        XCTAssertEqual(door.widthMM, 900)
        XCTAssertEqual(window.widthMM, 900)
        XCTAssertEqual(door.baseOffsetMM, 0)
        XCTAssertEqual(door.heightMM, 2500)
        XCTAssertEqual(window.baseOffsetMM, 900)
        XCTAssertEqual(window.heightMM, 1600)
        // Same divider, unrelated rejections. Neither the room limit nor a system error should appear.
        let stable = try p.wallSnapshot()
        let controls: [(Double, Double, (Bool) -> String)] = [
            (0, 2100, { BuildingPartitionGate.Issue.reveal.message($0) }),
            (350, 2100, { BuildingPlanEdit.Problem.overlap.message(chinese: $0) }),
            (1300, 3001, { BuildingPlanEdit.Problem.height.message(chinese: $0) })
        ]
        for (offset, height, expected) in controls {
            do {
                try await p.applyPlanEdit(.opening(wall, id: nil, kind: .door, offset: offset,
                    width: 200, height: height, sill: 0), snapshot: stable)
                XCTFail("Invalid opening was accepted")
            } catch {
                for zh in [true, false] {
                    XCTAssertEqual(BuildingPlanInspector.submissionMessage(error, chinese: zh), expected(zh))
                }
            }
            XCTAssertEqual(try p.wallSnapshot(), stable)
        }
        for zh in [true, false] {
            let ceiling = BuildingPlanInspector.submissionMessage(Issue.openingClearance(2500), chinese: zh)
            XCTAssertEqual(BuildingPlanInspector.submissionMessage(BuildingPlanEdit.Problem.range, chinese: zh),
                           BuildingPlanEdit.Problem.range.message(chinese: zh))
            XCTAssertEqual(BuildingPlanInspector.submissionMessage(BuildingEditorProjectError.staleBuilding, chinese: zh),
                           BuildingPlanEdit.Problem.stale.message(chinese: zh))
            for reason in [Issue.opening, .boundary] {
                let message = BuildingPlanInspector.submissionMessage(reason, chinese: zh)
                XCTAssertTrue(message.contains(zh ? "边界" : "boundary"))
                XCTAssertNotEqual(message, ceiling)
            }
        }
        try await set(3000, 0)
        try await hole(.door, top: 2601, id: door.id)
        try await hole(.window, top: 2501, id: window.id)
        try await rejected(.opening) { try await set(2600, 0) }
        try await hole(.door, top: 2100, id: door.id)
        try await set(2600, 0)
        try await rejected(.opening) { try await set(2600, 100) }
        try await hole(.window, top: 2500, id: window.id)
        try await set(2600, 100) // exact contact
        try await rejected(.openingClearance(2500)) { try await hole(.window, top: 2501, id: window.id) }
        try await hole(.window, top: 2350, id: window.id)
        let links = try XCTUnwrap(p.cad.manifest.building?.rooms)
        XCTAssertEqual(links.count, 2)
        for link in links {
            XCTAssertTrue(link.wallIDs.contains(wall))
            XCTAssertEqual(link.openingIDs.filter { $0 == door.id }.count, 1)
            XCTAssertEqual(link.openingIDs.filter { $0 == window.id }.count, 1)
        }
        let roomWithHoles = try XCTUnwrap(p.nativeDocument.building())
        let accepted = roomWithHoles.elements.filter { $0.hostID == wall }
        XCTAssertEqual(accepted.count, 2)
        XCTAssertTrue(accepted.contains { $0.id == door.id && $0.heightMM == 2100 })
        XCTAssertTrue(accepted.contains { $0.id == window.id && $0.baseOffsetMM + $0.heightMM == 2350 })

        let model = try XCTUnwrap(BuildingLocalModel.all.first { $0.id == "wardrobe_1200" })
        let item = BuildingPlanItem.fixture(model)
        XCTAssertEqual(item.dimensions, SIMD3<Double>(1200, 600, 2200))
        let w = try XCTUnwrap(p.furniture)
        @MainActor func preview() throws {
            let policy = try p.roomPolicy(floor: floor, snapshot: p.wallSnapshot(), building: p.nativeDocument.building())
            try policy.preview(item, center: [3030, 1500], yaw: 0, bottom: 300)
        }
        @MainActor func place(_ allowed: Bool) async {
            let id = UUID()
            w.confirmPlan(item, id: id, pose: .init(planXMM: 3030, planYMM: 1500, floorElevationMM: 0,
                elevationAboveFloorMM: 300, yawDegrees: 0, anchor: .bottomCenter), room: nil,
                chinese: false, validate: {})
            await w.waitForIdle()
            if allowed {
                XCTAssertEqual(w.completedPlacementID, id, w.errorDetails ?? "")
                XCTAssertEqual(p.cad.manifest.furniture.map(\.instanceID), [id])
            } else {
                XCTAssertNil(w.completedPlacementID)
                XCTAssertNotNil(w.errorDetails)
            }
        }
        try preview()
        try await set(2600, 101)
        XCTAssertThrowsError(try preview()) { XCTAssertEqual($0 as? Issue, .contents) }
        let below = try p.roomPolicy(floor: floor, snapshot: p.wallSnapshot(), building: p.nativeDocument.building())
        try await rejected(nil) { await place(false) }
        try await set(2600, 100)
        try preview()
        let flush = try p.roomPolicy(floor: floor, snapshot: p.wallSnapshot(), building: p.nativeDocument.building())
        await place(true)
        let items = p.cad.manifest.furniture
        let placed = try XCTUnwrap(items.first)
        XCTAssertEqual(placed.sourceSHA256, model.digest)
        XCTAssertEqual(placed.placementInput.pose.elevationAboveFloorMM, 300)
        XCTAssertEqual(placed.placementInput.pose.yawDegrees, 0)
        XCTAssertEqual(placed.placementInput.pose.planXMM, 3030)
        XCTAssertEqual(placed.placementInput.pose.planYMM, 1500)
        XCTAssertEqual(placed.placementInput.pose.floorElevationMM, 0)
        XCTAssertEqual(placed.actualDimensionsMM.heightMM + 300, 2500, accuracy: 0.0001)
        // Use both pre-import scenes to isolate clearance from self-contact.
        XCTAssertThrowsError(try below.validate(placed)) { XCTAssertEqual($0 as? Issue, .contents) }
        try flush.validate(placed)
        try await set(2600, 0)
        let high = try XCTUnwrap(p.nativeDocument.building())
        XCTAssertEqual(high.elements.first { $0.id == right }?.clearHeight(on: level), 2600)
        XCTAssertEqual(p.cad.manifest.furniture, items)
        try await set(2600, 100)
        let exact = try XCTUnwrap(p.nativeDocument.building())
        let adjusted = try XCTUnwrap(exact.elements.first { $0.id == right })
        XCTAssertEqual(adjusted.heightMM, 2600)
        XCTAssertEqual(adjusted.ceilingDropMM, 100)
        XCTAssertEqual(adjusted.clearHeight(on: level), 2500)
        XCTAssertEqual(exact.storeys, initial.storeys)
        XCTAssertEqual(exact.elements.filter { $0.kind == .wall }.count, 5)
        XCTAssertEqual(exact.elements.filter { $0.id == wall }, [divider])
        XCTAssertEqual(exact.elements.first { $0.id == left }, other)
        XCTAssertEqual(exact.elements.filter { $0.hostID == wall }, accepted)
        XCTAssertTrue(outer.allSatisfy { exact.elements.contains($0) })
        XCTAssertEqual(p.cad.manifest.furniture, items)
        try await rejected(.reducedClearance) { try await set(2600, 101) }
        let now = try p.wallSnapshot()
        _ = try p.undoWallChange(expectedChangeCount: now.changeCount, expectedWallRevision: now.wallRevision)
        let restored = try XCTUnwrap(p.nativeDocument.building())
        XCTAssertEqual(restored, high)
        XCTAssertEqual(p.cad.manifest.furniture, items)
        XCTAssertFalse(p.wallRedoRecords.isEmpty)
        try await rejected(.reducedClearance) { try await set(2600, 101) }
        let back = try p.wallSnapshot()
        _ = try p.redoWallChange(expectedChangeCount: back.changeCount, expectedWallRevision: back.wallRevision)
        XCTAssertEqual(try p.nativeDocument.building(), exact)
        XCTAssertEqual(p.cad.manifest.furniture, items)
        XCTAssertEqual(p.cad.manifest.building?.rooms, links)
    }

    func testPartitionHistoryRechecksLateLinksWithAndWithoutAFloorFinish() async throws {
        for useFinish in [false,true] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            let projectURL = root.appendingPathComponent("Rooms")
            let assets = root.appendingPathComponent("Library")
            let session = try await BuildingEditorProjectSession.create(
                at: projectURL, name: "Rooms", assetLibraryDirectory: assets)
            let floor = try XCTUnwrap(session.wallSnapshot().storeys.first?.id)
            @MainActor func draw(_ a: [Double], _ b: [Double], _ width: Double = 200) async throws {
                try await session.drawWall(.addWall(storeyID: floor, a: a, b: b, thicknessMM: width,
                    heightMM: 3000, name: nil), snapshot: session.wallSnapshot(), chinese: false)
            }
            @MainActor func history(redo: Bool) throws {
                let token = try session.wallSnapshot()
                if redo {
                    _ = try session.redoWallChange(expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
                } else {
                    _ = try session.undoWallChange(expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
                }
            }
            @MainActor func assertBlocked(redo: Bool) throws {
                let state = session.state, document = try session.nativeDocument.building()
                let undo = session.wallUndoRecords, future = session.wallRedoRecords
                let count = session.nativeDocument.buildingChangeCount
                do { try history(redo: redo); XCTFail("A late room link must not move with history") }
                catch BuildingPlanEdit.Problem.linkedRoom {}
                XCTAssertEqual(session.state,state)
                XCTAssertEqual(try session.nativeDocument.building(),document)
                XCTAssertEqual(session.nativeDocument.buildingChangeCount,count)
                XCTAssertEqual(session.wallUndoRecords,undo)
                XCTAssertEqual(session.wallRedoRecords,future)
            }
            try await draw([-100,-100],[4100,-100])
            try await draw([4100,-100],[4100,3100])
            try await draw([4100,3100],[-100,3100])
            try await draw([-100,3100],[-100,-100])
            let parent = try XCTUnwrap(session.cad.manifest.building?.rooms.first)
            try await session.applyPlanEdit(.opening(parent.wallIDs[0],id:nil,kind:.door,offset:300,width:900,
                height:2100,sill:0), snapshot:session.wallSnapshot())
            try await session.applyPlanEdit(.opening(parent.wallIDs[2],id:nil,kind:.window,offset:400,width:900,
                height:1400,sill:900), snapshot:session.wallSnapshot())
            let original = try XCTUnwrap(session.nativeDocument.building()?.elements.first { $0.id == parent.roomID })
            try await session.applyFloorFinish(useFinish ? "wood-walnut" : nil, to: original,
                                                mount:session.mountID, snapshot:session.wallSnapshot())
            try await draw([2000,3100],[2000,-100],120)
            let pair = try XCTUnwrap(session.cad.manifest.building?.rooms)
            let child = try XCTUnwrap(pair.first { $0.roomID != parent.roomID })
            XCTAssertEqual(pair.map(\.openingIDs.count),[1,1])
            XCTAssertEqual(session.state.floorFinishes?[child.roomID.uuidString],useFinish ? "wood-walnut" : nil)
            let records = try await session.recordsSnapshot()
            let record = try await session.createRoomRecord(name:child.name,expectedRevision:records.project.revision)
            try await session.linkRoom(recordsRoomID:record,nativeRoomID:child.roomID)
            try assertBlocked(redo:false)
            try session.unlinkRoom(record)
            try history(redo:false)
            try await session.linkRoom(recordsRoomID:record,nativeRoomID:parent.roomID)
            try assertBlocked(redo:true)
            try session.unlinkRoom(record)
            try history(redo:true)
            XCTAssertEqual(session.cad.manifest.building?.rooms,pair)
            try await session.linkRoom(recordsRoomID:record,nativeRoomID:child.roomID)
            // Reject the unlink atomically if the original state writer fails.
            let valid = session.state
            session.state.wallRevision = -1
            XCTAssertThrowsError(try session.unlinkRoom(record))
            XCTAssertEqual(session.state.roomLinks,valid.roomLinks)
            session.state = valid
            try assertBlocked(redo:false)
            try await session.checkpoint()
            try await session.close()
            let back = try await BuildingEditorProjectSession.open(at:projectURL,assetLibraryDirectory:assets)
            XCTAssertEqual(back.state.roomLinks,valid.roomLinks)
            XCTAssertEqual(back.state.roomLinks.first?.nativeRoomID,child.roomID)
            XCTAssertEqual(back.cad.manifest.building?.rooms,pair)
            XCTAssertEqual(back.state.floorFinishes,valid.floorFinishes)
            let restored = try await back.recordsSnapshot()
            XCTAssertEqual(restored.rooms.filter { $0.id == record }.count,1)
            try await back.close()
            try FileManager.default.removeItem(at:root)
        }
    }

    func testPreviousVersionCopyThenRepairOnlyThatCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let folder = root.appendingPathComponent("Project.floebuilding")
        let assets = root.appendingPathComponent("Assets")
        let p = try await BuildingEditorProjectSession.create(at: folder, name: "Room", assetLibraryDirectory: assets)
        let floor = try XCTUnwrap(p.wallSnapshot().storeys.first?.id)
        let corners: [[Double]] = [[-100,-100],[4100,-100],[4100,3100],[-100,3100],[-100,-100]]
        for (a,b) in zip(corners, corners.dropFirst()) {
            try await p.drawWall(.addWall(storeyID: floor, a: a, b: b, thicknessMM: 200,
                heightMM: 3000, name: nil), snapshot: p.wallSnapshot(), chinese: false)
        }
        let room = try XCTUnwrap(p.cad.manifest.building?.rooms.first)
        try await p.applyPlanEdit(.opening(room.wallIDs[0], id:nil, kind:.door, offset:250, width:900,
            height:2100, sill:0), snapshot:p.wallSnapshot())
        try await p.adjustRoomHeight(room.roomID, height:2900, drop:0, mount:p.mountID, snapshot:p.wallSnapshot())
        try await p.checkpoint()
        let fixedOriginal = try XCTUnwrap(p.nativeDocument.building())
        let fixedBytes = try fixedOriginal.encoded()
        for key in ["ceilingDropMM","followsStoreyHeight"] { XCTAssertNil(fixedBytes.range(of: Data(key.utf8))) }
        let token = try p.wallSnapshot(), prior = p.state, history = p.wallUndoRecords
        do {
            try await p.adjustRoomHeight(room.roomID, height:nil, drop:120, mount:p.mountID, snapshot:token)
            XCTFail("Expected explicit upgrade confirmation")
        } catch BuildingRoomTopology.UpgradeIssue.confirmation {}
        XCTAssertEqual(try p.wallSnapshot(),token)
        XCTAssertEqual(p.state,prior)
        XCTAssertEqual(p.wallUndoRecords,history)
        XCTAssertEqual(try p.nativeDocument.building(),fixedOriginal)
        XCTAssertTrue(try p.listProjectCopies().isEmpty)
        let copies = URL(fileURLWithPath: BuildingProjectCopyStore.copiesRoot(projectDirectory:folder).path, isDirectory:false)
        try Data([0x61]).write(to:copies,options:.withoutOverwriting)
        do {
            try await p.adjustRoomHeight(room.roomID, height:nil, drop:120, mount:p.mountID,
                snapshot:token,confirmUpgrade:true)
            XCTFail("Editing without a recovery copy")
        } catch BuildingRoomTopology.UpgradeIssue.backup {}
        XCTAssertEqual(try Data(contentsOf:copies),Data([0x61]))
        try FileManager.default.removeItem(at:copies)
        XCTAssertEqual(try p.wallSnapshot(),token)
        XCTAssertEqual(p.state,prior)
        XCTAssertEqual(p.wallUndoRecords,history)
        try await p.adjustRoomHeight(room.roomID, height:nil, drop:100, mount:p.mountID,
            snapshot:token,confirmUpgrade:true)
        let backup = try XCTUnwrap(p.listProjectCopies().first)
        XCTAssertEqual(backup.sourceGenerationID,token.generationID)
        let protectedURL = root.appendingPathComponent("Protected")
        _ = try BuildingProjectRepository.importPortableCopy(from:p.verifiedPortableCopyURL(backup),to:protectedURL)
        let saved = try await BuildingEditorProjectSession.open(at:protectedURL,assetLibraryDirectory:assets)
        XCTAssertEqual(try saved.nativeDocument.building(),fixedOriginal)
        try await saved.close()
        try await p.adjustRoomHeight(room.roomID, height:nil, drop:120, mount:p.mountID, snapshot:p.wallSnapshot())
        let beforeRestore = try p.wallSnapshot(), stateBeforeRestore = p.state
        let undoBeforeRestore = p.wallUndoRecords, redoBeforeRestore = p.wallRedoRecords
        let backups = try p.recoveryCopies(mount:p.mountID)
        let selected = try XCTUnwrap(backups.first { $0.id == backup.id })
        XCTAssertEqual(selected.sourceGenerationID,token.generationID)
        do {
            _ = try await p.recoverIntoSpace(selected,mount:p.mountID,title:"No host")
            XCTFail("A missing Space host must not be reported as success")
        } catch BuildingProjectCopyError.unavailable {}
        var requests: [UUID] = []
        p.publishIndependentCopy = { fresh, url in
            XCTAssertNotEqual(fresh.id,selected.id)
            XCTAssertEqual(fresh.contentSHA256,selected.contentSHA256)
            XCTAssertEqual(fresh.sourceGenerationID,selected.sourceGenerationID)
            XCTAssertEqual(url,try p.verifiedPortableCopyURL(selected))
            requests.append(fresh.id)
            let target = root.appendingPathComponent(fresh.id.uuidString)
            _ = try BuildingProjectRepository.importPortableCopy(from:url,to:target)
        }
        do {
            _ = try await p.recoverIntoSpace(selected,mount:UUID(),title:"Stale")
            XCTFail("Stale mount")
        } catch BuildingEditorProjectError.staleBuilding {}
        let missingURL = try p.verifiedPortableCopyURL(selected)
        let movedURL = root.appendingPathComponent("Moved.floebuilding")
        try FileManager.default.moveItem(at:missingURL,to:movedURL)
        do {
            _ = try await p.recoverIntoSpace(selected,mount:p.mountID,title:"Missing")
            XCTFail("Missing original")
        } catch {}
        // A valid portable package at the right path with another project
        // identity must be rejected before the host receives anything.
        let unrelated = try await BuildingEditorProjectSession.create(
            at:root.appendingPathComponent("Unrelated"),name:"Other",assetLibraryDirectory:assets)
        let replacement = try unrelated.repository.exportPortableCopy(to:missingURL)
        XCTAssertNotEqual(replacement.projectID,selected.projectID)
        try await unrelated.close()
        do {
            _ = try await p.recoverIntoSpace(selected,mount:p.mountID,title:"Wrong source")
            XCTFail("Mismatched project")
        } catch BuildingEditorProjectError.staleBuilding {}
        XCTAssertEqual(try BuildingProjectRepository.verifyPortableCopy(at:missingURL).contentDigest,replacement.contentDigest)
        try FileManager.default.removeItem(at:missingURL)
        try FileManager.default.moveItem(at:movedURL,to:missingURL)
        XCTAssertTrue(requests.isEmpty)
        for _ in 0..<2 {
            _ = try await p.recoverIntoSpace(selected,mount:p.mountID,title:"Recovered")
        }
        p.publishIndependentCopy = nil
        XCTAssertEqual(Set(requests).count,2)
        for id in requests {
            let recovered = try await BuildingEditorProjectSession.open(
                at:root.appendingPathComponent(id.uuidString),assetLibraryDirectory:assets)
            XCTAssertEqual(try recovered.nativeDocument.building(),fixedOriginal)
            try await recovered.close()
        }
        XCTAssertEqual(try p.recoveryCopies(mount:p.mountID),backups)
        XCTAssertEqual(try p.wallSnapshot(),beforeRestore)
        XCTAssertEqual(p.state,stateBeforeRestore)
        XCTAssertEqual(p.wallUndoRecords,undoBeforeRestore)
        XCTAssertEqual(p.wallRedoRecords,redoBeforeRestore)
        let draft = try XCTUnwrap(p.cornerPreview(.previousVersion))
        do { _ = try await p.saveCornerCopy(draft, title:"Dirty"); XCTFail("Unexpected publication") }
        catch BuildingEditorProjectError.busy {} catch BuildingEditorProjectError.staleBuilding {}
        try await p.checkpoint()
        let original = try XCTUnwrap(p.nativeDocument.building())
        let source = p.published?.generationID
        let preview = try XCTUnwrap(p.cornerPreview(.previousVersion))
        XCTAssertEqual(preview.plan.changedWalls.count, 4)
        XCTAssertEqual(try p.listProjectCopies().map(\.id),[backup.id])
        var authored = try CADBuildingGeometry.recipe(original)
        authored[0].suppressed = true
        XCTAssertFalse(try CADBuildingCornerCopy.matches(CADBuildingGeometry.recipe(original), in: FeatureGraph(nodes: authored)))
        let previous = try await p.saveCornerCopy(preview, title:"Old")
        XCTAssertEqual(try p.nativeDocument.building(), original)
        XCTAssertEqual(p.published?.generationID, source)
        let url = try p.verifiedPortableCopyURL(previous)
        let previousURL = root.appendingPathComponent("Previous")
        _ = try BuildingProjectRepository.importPortableCopy(from: url, to: previousURL)
        let old = try await BuildingEditorProjectSession.open(at: previousURL, assetLibraryDirectory: assets)
        let fixed = try XCTUnwrap(old.nativeDocument.building())
        let bytes = try fixed.encoded()
        for key in ["ceilingDropMM","followsStoreyHeight"] { XCTAssertNil(bytes.range(of: Data(key.utf8))) }
        XCTAssertEqual(fixed.elements.first { $0.id == room.roomID }?.heightMM,2880)
        let repair = try XCTUnwrap(old.cornerPreview(.join))
        let oldGeneration = old.published?.generationID
        let copy = try await old.saveCornerCopy(repair,title:"Joined")
        XCTAssertEqual(old.published?.generationID, oldGeneration)
        XCTAssertNotNil(try old.cornerPreview(.join))
        let joined = try old.verifiedPortableCopyURL(copy)
        let joinedURL = root.appendingPathComponent("Joined")
        _ = try BuildingProjectRepository.importPortableCopy(from: joined, to: joinedURL)
        let reopened = try await BuildingEditorProjectSession.open(at: joinedURL, assetLibraryDirectory: assets)
        XCTAssertNil(try reopened.cornerPreview(.join))
        XCTAssertEqual(try reopened.nativeDocument.building(), fixed)
        XCTAssertEqual(reopened.cad.manifest.building?.rooms, old.cad.manifest.building?.rooms)
        XCTAssertEqual(reopened.state.wallFinishes, old.state.wallFinishes)
        XCTAssertEqual(reopened.state.floorFinishes, old.state.floorFinishes)
        try await reopened.close()
        try await old.close()
        try await p.close()
        try FileManager.default.removeItem(at:root)
    }

    func testStoreyScopeKeepsPickingAndAssemblyInStep() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("Stack")
        let p = try await BuildingEditorProjectSession.create(at: url, name: "Stack",
            assetLibraryDirectory: root.appendingPathComponent("Library"))
        let low = CADBuildingStorey(name: "Ground", elevationMM: 0)
        let high = CADBuildingStorey(name: "Upper", elevationMM: 3000)
        var building = CADBuildingDocument(name: "Stack")
        building.storeys = [low, high]
        _ = try await p.cad.applyBuilding(building, expectedChangeCount: p.nativeDocument.buildingChangeCount)
        let workspace = try XCTUnwrap(p.furniture)
        for level in building.storeys {
            let id = UUID()
            workspace.confirmPlan(.basic(.bed), id: id, pose: .init(planXMM: 2000, planYMM: 2000,
                floorElevationMM: level.elevationMM, elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter),
                room: nil, chinese: false, validate: {})
            await workspace.waitForIdle()
            XCTAssertEqual(workspace.completedPlacementID, id, workspace.errorDetails ?? "")
        }
        let pair = p.cad.manifest.furniture
        let a = try XCTUnwrap(pair.first), b = try XCTUnwrap(pair.last)
        XCTAssertEqual(pair.count, 2)
        XCTAssertNotEqual(a.instanceID, b.instanceID)
        let ray = Ray(origin: .init(2000, 5000, -2000), direction: .init(0, -1, 0))
        @MainActor func layer(_ session: BuildingEditorProjectSession, _ scope: CADBuildingRoomViewport.Scope,
                              _ floor: UUID) throws -> CADRoomLayer {
            let s = try session.wallSnapshot(), model = try session.cad.building()
            let items = session.cad.manifest.furniture.map { $0.roomItem(on: floor, in: model, snapshot: s) }
            XCTAssertEqual(items.filter { $0.selectable }.count, 1)
            let v = CADBuildingRoomViewport(document: session.nativeDocument, generation: s.changeCount,
                revision: s.wallRevision, palette: session.viewportFinishes, items: items, selected: a.instanceID,
                reset: 0, wallMode: .solid, ceilingMode: .hidden, acceptsTouches: true,
                copyFloor: nil, copyTarget: nil, scope: scope) { _ in nil }
            let result = v.layer()
            if scope == .overview {
                XCTAssertTrue(result.owners.isEmpty)
                let frame = try XCTUnwrap(v.frame(from: result, grabbedID: nil, delta: .zero))
                XCTAssertTrue(frame.bodies.allSatisfy { $0.selectionState == 0 })
            }
            return result
        }
        let old = try layer(p, .document, low.id)
        let upperHit = try XCTUnwrap(HitTester.pickBody(ray: ray, in: old.scene))
        XCTAssertTrue(b.assemblyInstanceIDs.contains(upperHit.bodyID.raw))
        XCTAssertNil(old.hit(ray))
        let full = try layer(p, .overview, low.id)
        XCTAssertNil(full.hit(ray))
        let all = Set(full.scene.bodies.map { $0.id.raw })
        XCTAssertTrue(Set(a.assemblyInstanceIDs + b.assemblyInstanceIDs).isSubset(of: all))
        for (level, here, away) in [(low, a, b), (high, b, a)] {
            let current = try layer(p, .editing(level.id), level.id)
            XCTAssertEqual(current.hit(ray)?.id, here.instanceID)
            XCTAssertTrue(Set(current.scene.bodies.map { $0.id.raw }).isDisjoint(with: away.assemblyInstanceIDs))
        }
        let unknown = CADRoomItem(id: b.instanceID, sources: b.bodyIDs,
                                  occurrences: b.assemblyInstanceIDs, selectable: false)
        let links = Dictionary(uniqueKeysWithValues: zip(b.assemblyInstanceIDs, b.bodyIDs))
        let legacy = CADRoomLayer(full.scene, liveSources: links, items: [unknown], editingStorey: low.id)
        XCTAssertTrue(Set(b.assemblyInstanceIDs).isSubset(of: Set(legacy.scene.bodies.map { $0.id.raw })))
        XCTAssertTrue(legacy.owners.isEmpty)
        let space = CADBuildingElement(storeyID: high.id, kind: .space, name: "Upper", a: [0,0], b: [4000,4000])
        let wall = CADBuildingElement(storeyID: low.id, kind: .wall, name: "Lower", a: [0,0], b: [4000,0])
        var projection = building
        projection.elements = [space, wall]
        let omitted = CADBuildingRoomViewport.outsideStorey(low.id, in: projection)
        XCTAssertFalse(omitted.contains(wall.bodyID))
        for key in ["display-floor", "display-ceiling"] {
            XCTAssertTrue(omitted.contains(CADBuildingIdentity.uuid(space.id, key)))
        }
        let s = try p.wallSnapshot()
        let pick = BuildingFurnitureSelection(item: a, number: 1, floor: low.id, snapshot: s,
                                             mount: p.mountID, preferredWall: nil)
        let pending = BuildingFurniturePrompt(selection: pick)
        XCTAssertTrue(pending.permits(pending, in: p, on: low.id))
        XCTAssertFalse(pending.permits(pending, in: p, on: high.id))
        XCTAssertFalse(pending.permits(nil, in: p, on: low.id))
        XCTAssertFalse(pending.permits(.init(selection: pick), in: p, on: low.id))
        let policy = try p.roomPolicy(floor: low.id, snapshot: s, building: p.cad.building())
        let (_, edit, _) = try policy.drag(pick, delta: [500, 0])
        try p.applyFurnitureMove(edit, selection: pick)
        let moved = p.cad.manifest.furniture
        XCTAssertFalse(pending.permits(pending, in: p, on: low.id))
        XCTAssertEqual(moved.map { $0.instanceID }, pair.map { $0.instanceID })
        XCTAssertEqual(moved.first?.placementInput.pose.planXMM, 2500)
        XCTAssertEqual(moved.last, b)
        let now = try p.wallSnapshot()
        _ = try p.undoWallChange(expectedChangeCount: now.changeCount, expectedWallRevision: now.wallRevision)
        XCTAssertEqual(p.cad.manifest.furniture, pair)
        try await p.checkpoint()
        try await p.close()
        let reopened = try await BuildingEditorProjectSession.open(at: url,
            assetLibraryDirectory: root.appendingPathComponent("Empty"))
        XCTAssertEqual(reopened.cad.manifest.furniture, pair)
        XCTAssertEqual(try layer(reopened, .editing(low.id), low.id).hit(ray)?.id, a.instanceID)
        XCTAssertEqual(try layer(reopened, .editing(high.id), high.id).hit(ray)?.id, b.instanceID)
        try await reopened.close()
    }

    // Uses the plan's actual first-sample transition. The offset is in plan
    // millimetres, after projection. No simulated screen or synthetic mesh.
    private func checkBedStrokes(_ p: BuildingEditorProjectSession, on floor: UUID) throws {
        typealias Stroke = BuildingPlanStroke<SIMD2<Double>>
        typealias Preview = BuildingPlanDragPolicy
        var state: Stroke?
        var builds = 0
        let original = p.cad.manifest.furniture
        @MainActor func pick() throws -> BuildingFurnitureSelection {
            let item = try XCTUnwrap(p.cad.manifest.furniture.first)
            return .init(item: item, number: 1, floor: floor, snapshot: try p.wallSnapshot(),
                         mount: p.mountID, preferredWall: nil)
        }
        @MainActor func sample(_ delta: SIMD2<Double>, _ item: BuildingFurnitureSelection,
                               _ target: Preview.Target, fail: Bool = false) throws -> Preview {
            Stroke.update(&state, sample: delta) {
                Preview(target, mount: item.mount, floor: floor, snapshot: item.snapshot) {
                    builds += 1
                    if fail { throw BuildingRoomClearance.Conflict.geometry }
                    return try p.roomPolicy(floor: floor, snapshot: item.snapshot, building: p.nativeDocument.building())
                }
            }
            XCTAssertEqual(state?.value, delta)
            return try XCTUnwrap(state?.preview)
        }
        @MainActor func check(_ x: Double, _ y: Double) throws {
            let item = try pick()
            XCTAssertEqual(item.id, original.first?.instanceID)
            XCTAssertEqual(p.cad.manifest.furniture.count, 1)
            let pose = item.item.placementInput.pose
            XCTAssertEqual(pose.planXMM, x, accuracy: 0.001)
            XCTAssertEqual(pose.planYMM, y, accuracy: 0.001)
            XCTAssertEqual(pose.yawDegrees, 0)
        }

        try check(3200, 1950)
        let start = try pick(), target = Preview.Target.move(start.id)
        let view = WallViewport(centre: [0, 0], mmPerPoint: 10)
        let size = CGSize(width: 800, height: 600)
        let locked = PlanDragOrigin.move(start.id, start.mount, floor, start.snapshot, true, view, size)
        XCTAssertTrue(locked.permits(locked))
        XCTAssertFalse(locked.permits(.move(UUID(), start.mount, floor, start.snapshot, true, view, size)))
        XCTAssertFalse(locked.permits(.move(start.id, UUID(), floor, start.snapshot, true, view, size)))
        XCTAssertFalse(locked.permits(.move(start.id, start.mount, UUID(), start.snapshot, true, view, size)))
        XCTAssertFalse(locked.permits(.move(start.id, start.mount, floor, start.snapshot, false, view, size)))
        XCTAssertFalse(locked.permits(.pan))
        XCTAssertFalse(PlanDragOrigin.cancelled.permits(.cancelled))
        let first = try sample([0, -10], start, target)
        for step in 1...20 {
            let d = SIMD2<Double>(0, -450 * Double(step) / 20)
            let preview = try sample(d, start, target)
            let rules = try preview.value(for: target, in: p, on: floor, snapshot: start.snapshot)
            let (travel, edit, snapped) = try rules.drag(start, delta: d)
            XCTAssertFalse(snapped)
            XCTAssertEqual(travel, d)
            // Second consumer on each redraw checks the proposed pose.
            _ = try preview.value(for: target, in: p, on: floor, snapshot: start.snapshot).resolve(edit, for: start)
        }
        XCTAssertEqual(builds, 1)
        XCTAssertThrowsError(try first.value(for: .drop(UUID()), in: p, on: floor, snapshot: start.snapshot))
        XCTAssertThrowsError(try first.value(for: target, in: p, on: UUID(), snapshot: start.snapshot))
        let oldMount = BuildingPlanDragPolicy(target, mount: UUID(), floor: floor, snapshot: start.snapshot) {
            try first.value(for: target, in: p, on: floor, snapshot: start.snapshot)
        }
        XCTAssertThrowsError(try oldMount.value(for: target, in: p, on: floor, snapshot: start.snapshot)) {
            guard case BuildingEditorProjectError.staleBuilding = $0 else { return XCTFail("Expected a stale mount") }
        }
        state = nil
        try p.applyFurnitureMove(.absolute(x: 3200, y: 1500, yaw: 0), selection: start)
        try check(3200, 1500)
        XCTAssertThrowsError(try first.value(for: target, in: p, on: floor, snapshot: start.snapshot))

        let second = try pick()
        let left = try sample([-200, 0], second, target)
        let away = try left.value(for: target, in: p, on: floor, snapshot: second.snapshot)
            .drag(second, delta: [-200, 0])
        XCTAssertFalse(away.2)
        XCTAssertEqual(builds, 2)
        state = nil
        try p.applyFurnitureMove(away.1, selection: second)
        try check(3000, 1500)

        let third = try pick(), pending = Preview.Target.drop(UUID())
        for _ in 0..<3 {
            let failed = try sample(.zero, third, pending, fail: true)
            XCTAssertThrowsError(try failed.value(for: pending, in: p, on: floor, snapshot: third.snapshot)) {
                XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .geometry)
            }
        }
        XCTAssertEqual(builds, 3)
        state = nil // cancellation must also discard a failed construction
        let draft = try sample(.zero, third, pending)
        let pose = third.item.placementInput.pose
        let shifted = try third.adjusted(x: 10, y: -1, turn: 0).resolve(third)
        XCTAssertEqual(shifted.planXMM, pose.planXMM + 10, accuracy: 0.001)
        XCTAssertEqual(shifted.planYMM, pose.planYMM - 1, accuracy: 0.001)
        let turned = try third.adjusted(x: 0, y: 0, turn: -15).resolve(third)
        XCTAssertEqual(turned.yawDegrees, 345, accuracy: 0.001)
        let rotated = try third.item.repositioned(x: turned.planXMM, y: turned.planYMM, yaw: turned.yawDegrees)
        let beforeCentre = try XCTUnwrap(BuildingFurnitureFootprint(third.item)).center
        let afterCentre = try XCTUnwrap(BuildingFurnitureFootprint(rotated)).center
        XCTAssertEqual(beforeCentre.x, afterCentre.x, accuracy: 0.001)
        XCTAssertEqual(beforeCentre.y, afterCentre.y, accuracy: 0.001)
        XCTAssertThrowsError(try third.adjusted(x: .infinity, y: 0, turn: 0))
        let raw = try XCTUnwrap(third.planMove(center: [3165, 1500], yaw: 0))
        let precise = try draft.value(for: pending, in: p, on: floor, snapshot: third.snapshot).resolve(raw, for: third)
        XCTAssertEqual(precise.placementInput.pose.planXMM, 3165, accuracy: 0.001)
        XCTAssertThrowsError(try draft.value(for: .drop(UUID()), in: p, on: floor, snapshot: third.snapshot))
        XCTAssertEqual(builds, 4)
        state = nil

        // Shared 2D selection / 3D drag policy. Pending plan drops above use the exact point.
        let right = try sample([164, 0], third, target)
        let free = try right.value(for: target, in: p, on: floor, snapshot: third.snapshot)
            .drag(third, delta: [164, 0])
        XCTAssertFalse(free.2)
        XCTAssertEqual(try free.1.resolve(third).planXMM, 3164, accuracy: 0.001)
        let closer = try sample([165, 0], third, target)
        let snap = try closer.value(for: target, in: p, on: floor, snapshot: third.snapshot)
            .drag(third, delta: [165, 0])
        XCTAssertTrue(snap.2)
        XCTAssertEqual(try snap.1.resolve(third).planXMM, 3200, accuracy: 0.001)
        XCTAssertEqual(builds, 5)
        state = nil
        try p.applyFurnitureMove(snap.1, selection: third)
        try check(3200, 1500)

        let last = try pick()
        let past = try sample([100, 0], last, target)
        let rules = try past.value(for: target, in: p, on: floor, snapshot: last.snapshot)
        XCTAssertThrowsError(try rules.drag(last, delta: [100, 0])) {
            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .outside)
        }
        XCTAssertEqual(builds, 6)
        state = nil
        XCTAssertThrowsError(try p.applyFurnitureMove(.absolute(x: 3300, y: 1500, yaw: 0), selection: last))
        XCTAssertEqual(try p.wallSnapshot(), last.snapshot)
        try check(3200, 1500)
        for _ in 0..<3 {
            let now = try p.wallSnapshot()
            _ = try p.undoWallChange(expectedChangeCount: now.changeCount, expectedWallRevision: now.wallRevision)
        }
        XCTAssertEqual(p.cad.manifest.furniture, original)
        XCTAssertThrowsError(try first.value(for: target, in: p, on: floor, snapshot: start.snapshot))
    }

    func testBedOccurrencePickCopyAndOneMoveHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("Studio")
        let p = try await BuildingEditorProjectSession.create(at:url, name:"Studio",
            assetLibraryDirectory:root.appendingPathComponent("Library"))
        let token = try p.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
        try await p.createPresetRoom(.init(),floor:floor,name:"Studio",finish:"wood-oak",chinese:false,
                                     mount:p.mountID,snapshot:token)
        let workspace = try XCTUnwrap(p.furniture)
        @MainActor func place(_ item: BuildingPlanItem, x: Double, cancel: Bool = false) async {
            let id = UUID()
            workspace.confirmPlan(item, id:id, pose:.init(planXMM:x,planYMM:1950,floorElevationMM:0,
                elevationAboveFloorMM:0,yawDegrees:0,anchor:.bottomCenter), room:nil,chinese:false,
                validate:{ if cancel { throw CancellationError() } })
            await workspace.waitForIdle()
            XCTAssertEqual(workspace.completedPlacementID == id,!cancel,workspace.errorDetails ?? "")
        }
        try Task.checkCancellation()
        await place(.basic(.bed),x:3200)
        let first = try XCTUnwrap(p.cad.manifest.furniture.first)
        let preSave = try p.wallSnapshot()
        let priorPick = BuildingFurnitureSelection(item: first, number: 1, floor: floor, snapshot: preSave,
            mount: p.mountID, preferredWall: nil)
        let level = try XCTUnwrap(preSave.storeys.first { $0.id == floor })
        let moveDraft = PlanDrop(item: .duplicate(first.placementInput, first.actualDimensionsMM), mount: p.mountID,
            snapshot: preSave, floor: level, room: nil, moving: priorPick, point: [3000,1500], yaw: 0, height: 0)
        let insertDraft = PlanDrop(item: .basic(.chair), mount: p.mountID, snapshot: preSave,
            floor: level, room: nil, point: [700,1500], yaw: 90, height: 35)
        let oldStroke = BuildingPlanDragPolicy(.move(first.instanceID), mount: p.mountID, floor: floor,
            snapshot: preSave) { try p.roomPolicy(floor: floor, snapshot: preSave, building: p.nativeDocument.building()) }
        let depth = p.wallUndoRecords.count
        try await p.checkpoint()
        let live = try p.wallSnapshot()
        XCTAssertEqual(BuildingWallPlanEditor.publicationToRead(in: p, since: preSave), live.generationID)
        XCTAssertFalse(priorPick.isCurrent(in: p, on: floor))
        XCTAssertThrowsError(try p.applyFurnitureMove(.absolute(x: 3000, y: 1500, yaw: 0), selection: priorPick)) {
            guard case BuildingEditorProjectError.staleBuilding = $0 else { return XCTFail("Wrong refusal") }
        }
        XCTAssertThrowsError(try oldStroke.value(for: .move(first.instanceID), in: p, on: floor, snapshot: preSave))
        XCTAssertNil(moveDraft.afterSave(live, in: p, on: UUID()))
        let movedDraft = try XCTUnwrap(moveDraft.afterSave(live, in: p, on: floor))
        let currentPick = try XCTUnwrap(movedDraft.moving)
        XCTAssertNotEqual(movedDraft.id, moveDraft.id)
        XCTAssertEqual(movedDraft.point, moveDraft.point)
        XCTAssertEqual(currentPick.id, first.instanceID)
        XCTAssertTrue(currentPick.isCurrent(in: p, on: floor))
        let pending = try XCTUnwrap(insertDraft.afterSave(live, in: p, on: floor))
        XCTAssertNotEqual(pending.id, insertDraft.id)
        XCTAssertEqual(pending.point, insertDraft.point)
        XCTAssertEqual(pending.yaw, 90)
        XCTAssertEqual(pending.height, 35)
        XCTAssertEqual(pending.snapshot, live)
        XCTAssertEqual(p.wallUndoRecords.count, depth)
        XCTAssertEqual(p.cad.manifest.furniture, [first])
        try checkBedStrokes(p, on: floor)
        // Even restoring the same pose via undo changes the revision.
        XCTAssertNil(moveDraft.afterSave(try p.wallSnapshot(), in: p, on: floor))
        @MainActor @discardableResult func checkView(_ owner: BuildingEditorProjectSession) throws -> (CADBuildingRoomViewport, CADRoomLayer) {
            let s = try owner.wallSnapshot()
            let bindings = owner.cad.manifest.furniture
            let pins = owner.state.assetPins
            for bed in bindings {
                XCTAssertTrue(BuildingWallPlanEditor.showsBasicBed(bed, pins: pins))
                XCTAssertEqual(BuildingWallPlanEditor.placementLabel(bed, pins: pins, rows: [], chinese: false), "Double bed")
            }
            let items = bindings.map { CADRoomItem(id:$0.instanceID,sources:$0.bodyIDs,
                                                    occurrences:$0.assemblyInstanceIDs,selectable:true) }
            let view = CADBuildingRoomViewport(document:owner.nativeDocument,generation:s.changeCount,
                revision:s.wallRevision,palette:owner.viewportFinishes,items:items,selected:first.instanceID,
                reset:0,wallMode:.automatic,ceilingMode:.automatic,acceptsTouches:true,
                copyFloor:nil,copyTarget:nil) { _ in nil }
            let layer = view.layer()
            let visible = layer.scene.bodies.map { $0.id.raw }
            for item in bindings {
                XCTAssertTrue(Set(visible).isDisjoint(with:item.bodyIDs))
                XCTAssertEqual(visible.filter { item.assemblyInstanceIDs.contains($0) }.count,item.assemblyInstanceIDs.count)
                let frame = try XCTUnwrap(BuildingFurnitureFootprint(item))
                let ray = Ray(origin:.init(Float(frame.center.x),1500,-Float(frame.center.y)),direction:.init(0,-1,0))
                XCTAssertEqual(layer.hit(ray)?.id,item.instanceID)
            }
            return (view, layer)
        }
        try checkView(p)
        let item = BuildingPlanItem.duplicate(first.placementInput,first.actualDimensionsMM)
        let bedTitle = BuildingWallPlanEditor.pickedSummary(first, number: 1, pins: p.state.assetPins, chinese: false)
        XCTAssertTrue(bedTitle.text.contains("Double bed"))
        XCTAssertTrue(bedTitle.spoken.contains("Double bed"))
        let bedPin = try XCTUnwrap(p.state.assetPins.first)
        var wrongPin = bedPin
        wrongPin.sourceSHA256 = String(repeating: "0", count: 64)
        let conflicting: [[FurnitureAssetPin]] = [[], [bedPin, bedPin], [wrongPin]]
        for pins in conflicting {
            XCTAssertFalse(BuildingWallPlanEditor.showsBasicBed(first, pins: pins))
            XCTAssertEqual(BuildingWallPlanEditor.placementLabel(first, pins: pins, rows: [], chinese: true),
                           "家具 · 1600×2100×1000 mm")
        }
        var changed = first
        changed.placementInput.sourceSHA256 = wrongPin.sourceSHA256
        XCTAssertFalse(BuildingWallPlanEditor.showsBasicBed(changed, pins: [bedPin]))
        changed = first
        changed.assetVersion = "2"
        changed.placementInput.assetVersion = changed.assetVersion
        var otherVersion = bedPin
        otherVersion.version = changed.assetVersion
        XCTAssertFalse(BuildingWallPlanEditor.showsBasicBed(changed, pins: [otherVersion]))
        let prior = UUID()
        let copyFailure = BuildingWallPlanEditor.placementFailure(item, id: prior,
            download: (id: prior, code: .notConnectedToInternet), chinese: true)
        XCTAssertTrue(copyFailure.contains("复制"))
        XCTAssertFalse(copyFailure.contains("网络"))
        await place(item,x:800,cancel:true)
        XCTAssertEqual(p.cad.manifest.furniture,[first])
        await place(item,x:800)
        let pair = p.cad.manifest.furniture
        XCTAssertEqual(pair.count,2)
        let (oldView, oldLayer) = try checkView(p)
        // Coincidence is a presentation fixture, not a placement exception.
        // Both instances come from the actual duplicated bed.
        var coincident = oldLayer.scene
        let other = pair[1]
        XCTAssertEqual(first.assemblyInstanceIDs.count,other.assemblyInstanceIDs.count)
        for (a,b) in zip(first.assemblyInstanceIDs,other.assemblyInstanceIDs) {
            let i = try XCTUnwrap(coincident.bodies.firstIndex { $0.id.raw == a })
            let j = try XCTUnwrap(coincident.bodies.firstIndex { $0.id.raw == b })
            let same = coincident.bodies[i].modelMatrix
            coincident.bodies[j].modelMatrix = same
        }
        let links = Dictionary(uniqueKeysWithValues: pair.flatMap { Array(zip($0.assemblyInstanceIDs,$0.bodyIDs)) })
        let tied = CADRoomLayer(coincident,liveSources:links,items:oldView.items)
        XCTAssertEqual(tied.owners,oldLayer.owners)
        let dragging = try XCTUnwrap(oldView.frame(from:tied, grabbedID:other.instanceID, delta:[25,0]))
        XCTAssertEqual(dragging.bodies.map { $0.id.raw },coincident.bodies.map { $0.id.raw })
        for (before,after) in zip(coincident.bodies,dragging.bodies) {
            let moving = other.assemblyInstanceIDs.contains(before.id.raw)
            XCTAssertEqual(after.selectionState != 0,moving)
            XCTAssertEqual(after.modelMatrix.columns.3.x,before.modelMatrix.columns.3.x + (moving ? 25 : 0))
        }
        let cancelled = try XCTUnwrap(oldView.frame(from:tied, grabbedID:nil, delta:.zero))
        for (before,after) in zip(coincident.bodies,cancelled.bodies) {
            XCTAssertEqual(after.modelMatrix.columns.3,before.modelMatrix.columns.3)
            XCTAssertEqual(after.selectionState != 0,first.assemblyInstanceIDs.contains(before.id.raw))
        }
        let s = try p.wallSnapshot()
        let pick = BuildingFurnitureSelection(item:first,number:1,floor:floor,snapshot:s,mount:p.mountID,preferredWall:nil)
        XCTAssertThrowsError(try p.applyFurnitureMove(.absolute(x:3200,y:-1200,yaw:0),selection:pick))
        XCTAssertEqual(try p.wallSnapshot(),s)
        XCTAssertNotNil(oldView.frame(from:oldLayer, grabbedID:nil, delta:.zero))
        try p.applyFurnitureMove(.absolute(x:3100,y:1450,yaw:0),selection:pick)
        XCTAssertNil(oldView.frame(from:oldLayer, grabbedID:nil, delta:.zero))
        let (movedView, movedLayer) = try checkView(p)
        let moved = p.cad.manifest.furniture
        XCTAssertEqual(moved.last,pair.last)
        XCTAssertNotEqual(moved.first,pair.first)
        XCTAssertThrowsError(try p.applyFurnitureMove(.absolute(x:3100,y:1500,yaw:0),selection:pick))
        let now = try p.wallSnapshot()
        _ = try p.undoWallChange(expectedChangeCount:now.changeCount,expectedWallRevision:now.wallRevision)
        XCTAssertEqual(p.cad.manifest.furniture,pair)
        XCTAssertNil(movedView.frame(from:movedLayer, grabbedID:first.instanceID, delta:[40,0]))
        try checkView(p)
        let back = try p.wallSnapshot()
        _ = try p.redoWallChange(expectedChangeCount:back.changeCount,expectedWallRevision:back.wallRevision)
        XCTAssertEqual(p.cad.manifest.furniture,moved)
        try await p.checkpoint()
        try await p.close()
        let opened = try await BuildingEditorProjectSession.open(at:url,assetLibraryDirectory:root.appendingPathComponent("Empty"))
        XCTAssertEqual(opened.cad.manifest.furniture,moved)
        try checkView(opened)
        try await opened.close()
        try FileManager.default.removeItem(at:root)
    }

    func testRectangleCornersAndOpeningDistances() throws {
        let drawn = try XCTUnwrap(BuildingRoomRectangle([4410, 4005], [191, 399]))
        XCTAssertEqual(drawn.minimum, [200, 400])
        XCTAssertEqual(drawn.width, 4200)
        XCTAssertEqual(drawn.depth, 3600)
        XCTAssertEqual(BuildingRoomRectangle([191, 399], [4410, 4005]), drawn)
        XCTAssertNil(BuildingRoomRectangle([0, 1], [4200, 1]))
        XCTAssertNil(BuildingRoomRectangle([0, .nan], [4200, 3600]))
        let limits = BuildingOpeningLimits(start: 100, length: 4200)
        for end in [true, false] {
            let offset = limits.offset(distance: 350, width: 900, fromB: end)
            XCTAssertEqual(offset, end ? 3050 : 450)
            XCTAssertTrue(limits.accepts(offset: offset, width: 900))
            XCTAssertEqual(limits.distance(offset: offset, width: 900, fromB: !end), 2950)
            XCTAssertFalse(limits.accepts(offset: limits.offset(distance: -1, width: 900, fromB: end), width: 900))
        }
    }

    func testDiningRoomFromTwoCornersToIndependentCopy() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let session = try await BuildingEditorProjectSession.create(at: root.appendingPathComponent("Plan"),
            name: "Plan", assetLibraryDirectory: root.appendingPathComponent("Models"))
        let rect = try XCTUnwrap(BuildingRoomRectangle([4400, 4000], [200, 400]))
        let snapshot = try session.wallSnapshot()
        let floor = try XCTUnwrap(snapshot.storeys.first?.id)
        let preset = BuildingRoomPreset(width: rect.width, depth: rect.depth, openings: false, origin: rect.minimum)
        try await session.createPresetRoom(preset, floor: floor, name: "Dining", finish: "wood-oak",
                                           chinese: false, mount: session.mountID, snapshot: snapshot)
        let links = try XCTUnwrap(session.cad.manifest.building?.rooms)
        @MainActor func bottom() throws -> BuildingInsideSpan {
            let model = try XCTUnwrap(session.nativeDocument.building())
            let wall = try XCTUnwrap(model.elements.first { $0.kind == .wall && $0.a[1] == 300 && $0.b[1] == 300 })
            return try XCTUnwrap(BuildingInsideSpan(wall, in: model, rooms: links))
        }
        let before = try bottom()
        XCTAssertEqual(before.millimetres, 4200)
        XCTAssertEqual(before.outline.maximum[1] - before.outline.minimum[1], 3600)
        try await session.applyPlanEdit(.insideLength(before, 4400, fixed: .end), snapshot: session.wallSnapshot())
        let changed = try bottom()
        XCTAssertEqual(changed.wall.b, before.wall.b)
        XCTAssertEqual(changed.millimetres, 4400)
        try await session.applyPlanEdit(.insideLength(changed, 4200, fixed: .end), snapshot: session.wallSnapshot())
        let span = try bottom(), wallID = span.wall.id
        let limits = span.openingLimits
        for isDoor in [true, false] {
            let width = isDoor ? 900.0 : 1200.0
            let kind: CADBuildingElement.Kind = isDoor ? .door : .window
            let model = try XCTUnwrap(session.nativeDocument.building())
            let existing = model.elements.filter { $0.hostID == wallID }
            let offset = limits.proposedOffset(width: width, openings: existing)
            try await session.applyPlanEdit(.opening(wallID, id: nil, kind: kind, offset: offset, width: width,
                height: isDoor ? 2100 : 1200, sill: isDoor ? 0 : 900), snapshot: session.wallSnapshot())
            let inserted = try XCTUnwrap(session.nativeDocument.building()?.elements.first { $0.kind == kind })
            let target = limits.offset(distance: 350, width: width, fromB: !isDoor)
            try await session.applyPlanEdit(.opening(wallID, id: inserted.id, kind: kind, offset: target, width: width,
                height: isDoor ? 2100 : 1200, sill: isDoor ? 0 : 900), snapshot: session.wallSnapshot())
            XCTAssertEqual(try session.nativeDocument.building()?.elements.first { $0.id == inserted.id }?.offsetMM, target)
        }
        let token = try session.wallSnapshot()
        _ = try await session.applyWallCommand(.setFinish(wallID: wallID, side: .left, finishID: "wood-oak"),
            expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
        let workspace = try XCTUnwrap(session.furniture)
        let points = [(2300,2200,0), (2300,1300,0), (2300,3100,180), (1150,2200,270), (3450,2200,90)]
        for (i, point) in points.enumerated() {
            let id = UUID()
            workspace.confirmPlan(i == 0 ? .basic(.table) : .basic(.chair), id: id,
                pose: .init(planXMM: Double(point.0), planYMM: Double(point.1), floorElevationMM: 0,
                    elevationAboveFloorMM: 0, yawDegrees: Double(point.2), anchor: .bottomCenter),
                room: nil, chinese: false, validate: {})
            await workspace.waitForIdle()
            XCTAssertEqual(workspace.completedPlacementID, id, workspace.errorDetails ?? "")
            if i == 2 {
                let token = try session.wallSnapshot()
                _ = try session.undoWallChange(expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
                XCTAssertEqual(session.cad.manifest.furniture.count, 2)
                let undone = try session.wallSnapshot()
                _ = try session.redoWallChange(expectedChangeCount: undone.changeCount, expectedWallRevision: undone.wallRevision)
            }
        }
        let items = session.cad.manifest.furniture
        XCTAssertEqual(Set(items.map(\.instanceID)).count, 5)
        XCTAssertEqual(Set(items.dropFirst().map(\.assetID)).count, 1)
        let selection = BuildingFurnitureSelection(item: items[1], number: 2, floor: floor,
            snapshot: try session.wallSnapshot(), mount: session.mountID, preferredWall: nil)
        try session.applyFurnitureMove(try XCTUnwrap(selection.planMove(center: [2400,1300], yaw: 90)), selection: selection)
        let moved = session.cad.manifest.furniture
        XCTAssertEqual(moved.filter { $0.instanceID != selection.id }, items.filter { $0.instanceID != selection.id })
        XCTAssertEqual(try XCTUnwrap(BuildingFurnitureFootprint(moved[1])).center.x, 2400, accuracy: 0.01)
        let model = try session.nativeDocument.building()
        let receipt = try await session.saveBuildingCopy(title: "Dining")
        let package = try session.verifiedPortableCopyURL(receipt)
        let finishes = session.state.wallFinishes
        try await session.close()
        let copy = try await BuildingEditorProjectSession.open(at: package,
            assetLibraryDirectory: root.appendingPathComponent("Empty"))
        XCTAssertEqual(copy.cad.manifest.furniture, moved)
        XCTAssertEqual(copy.cad.manifest.building?.rooms, links)
        XCTAssertEqual(try copy.nativeDocument.building(), model)
        XCTAssertEqual(copy.state.wallFinishes, finishes)
        XCTAssertEqual(copy.state.wallFinishes.first { $0.wallID == wallID }?.left, "wood-oak")
        try await copy.close()
        try FileManager.default.removeItem(at: root)
    }

    private func checkOriginalFixture(_ local: BuildingLocalModel, _ input: FurniturePlacementInput,
                                      _ parts: [BuildingRoomClearance.Part]) throws {
        typealias Part = BuildingRoomClearance.Part
        let pose = input.pose
        XCTAssertEqual(pose.yawDegrees, 90)
        let origin = SIMD2<Double>(pose.planXMM, pose.planYMM)
        // A 2 mm cube, in the original OBJ axes. At 90 degrees plan XY = (Z, X).
        func check(_ x: Double, _ z: Double, _ y: Double, _ expected: Bool) {
            let c = origin + SIMD2<Double>(z, x)
            let corners = [c + SIMD2<Double>(-1,-1), c + SIMD2<Double>(1,-1),
                           c + SIMD2<Double>(1,1), c + SIMD2<Double>(-1,1)]
            let h = pose.floorElevationMM + pose.elevationAboveFloorMM + y
            let probe = Part(corners, h-1, h+1)
            XCTAssertEqual(parts.contains { $0.overlaps(probe) }, expected, "\(local.id) at \(x),\(z),\(y)")
        }
        switch local.id {
        case "toilet_380":
            XCTAssertEqual(parts.count, 14, local.id)
            check(148, 98, 410, true) // seat
            check(0, 98, 410, false) // seat
            check(154, 90, 374, true) // bowl
            check(0, 90, 374, false) // bowl
            check(0, -250, 570, true) // cistern
            check(0, 0, 570, false) // cistern
        case "vanity_800":
            XCTAssertEqual(parts.count, 14, local.id)
            check(343, 0, 832, true) // basin
            check(0, 0, 832, false) // basin
            check(0, -183, 909, true) // mixer stem
            check(0, -121, 909, false) // mixer stem
            check(0, 120, 45, true) // plinth
            check(0, 185, 45, false) // plinth
        case "bathtub_1700":
            XCTAssertEqual(parts.count, 23, local.id)
            check(0, 317, 400, true) // tub shell
            check(0, 0, 400, false) // tub shell
            check(810, 0, 520, true) // tub shell
            check(710, 0, 520, false) // tub shell
            check(0, 0, 70, true) // tub shell
            check(0, 0, 170, false) // tub shell
        case "wardrobe_1200":
            XCTAssertEqual(parts.count, 6, local.id)
            check(599, 0, 1000, true) // carcass
            check(599, 0, 50, false) // carcass
            check(49, 294, 1090, true) // handle 1
            check(0, 294, 1090, false) // handle 1
            check(-206, 260, 560, true) // door 0
            check(0, 260, 560, false) // door 0
        case "base_cabinet_800":
            XCTAssertEqual(parts.count, 9, local.id)
            check(390, 0, 400, true) // carcass
            check(390, 0, 50, false) // carcass
            check(0, 295, 880, true) // countertop
            check(0, 295, 500, false) // countertop
            check(160, 246, 250, true) // door 1
            check(0, 246, 250, false) // door 1
        default: return
        }
        // Two identical items: touching at full width, then penetrating by 1 mm.
        for gap in [0.0, -1.0] {
            let center = origin + SIMD2<Double>(0, local.dimensions.x + gap)
            let other = BuildingFurnitureContact.preview(asset: local.assetID, center: center, yaw: 90,
                bottom: pose.floorElevationMM + pose.elevationAboveFloorMM)
            let hits = parts.contains { a in other.contains { b in a.overlaps(b) } }
            XCTAssertEqual(hits, gap < 0, local.id)
        }
        if local.id == "toilet_380" {
            // The same actual fixture fits under the top or inside the lowest bay.
            let shelf = try XCTUnwrap(BuildingLocalModel.all.first { $0.id == "bookcase_800" })
            let pairs: [(String, Double, Double, Double, Double)] = [
                (BuildingEssential.table.assetID, 2500, 0, 2000, 1500),
                (shelf.assetID, 1555, 180, 2100, 1880)
            ]
            for (asset, y, yaw, clearX, blockedX) in pairs {
                let fixed = BuildingFurnitureContact.preview(asset: asset, center: [2000,2000], yaw: 0, bottom: 0)
                XCTAssertFalse(fixed.isEmpty)
                for x in [clearX, blockedX] {
                    var moved = input
                    moved.pose.planXMM = x
                    moved.pose.planYMM = y
                    moved.pose.yawDegrees = yaw
                    let placed = try BuildingFurnitureContact.placed(moved, plan: FurniturePlacementPlanner.make(moved))
                    let hits = fixed.contains { a in placed.contains { b in a.overlaps(b) } }
                    XCTAssertEqual(hits, x == blockedX, asset)
                }
            }
        }
        var changed = input
        changed.assetVersion = "1.0.1"
        XCTAssertTrue(try BuildingFurnitureContact.placed(changed, plan: FurniturePlacementPlanner.make(changed)).isEmpty)
        changed = input
        changed.sourceSHA256 = String(repeating: "0", count: 64)
        XCTAssertTrue(try BuildingFurnitureContact.placed(changed, plan: FurniturePlacementPlanner.make(changed)).isEmpty)
    }

    func testBuiltInPanelStartsOfflineWithoutSelectingAnImportedNamesake() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        let library = root.appendingPathComponent("Library")
        let downloads = root.appendingPathComponent("NoDownloads")
        let session = try await BuildingEditorProjectSession.create(at: root.appendingPathComponent("Home"),
            name: "Home", assetLibraryDirectory: library)
        let w = try XCTUnwrap(session.furniture)
        w.openAssets = BuildingOpenAssetStore(directory: downloads)
        w.reload()
        await w.waitForIdle()
        XCTAssertTrue(w.rows.isEmpty)
        XCTAssertNil(w.errorDetails)
        let before = try session.wallSnapshot()
        let known = BuildingEssential.allCases.map(BuildingPlanItem.basic) + BuildingLocalModel.all.map(BuildingPlanItem.fixture)
        let choices = BuildingBuiltInChoice.matching("", category: "")
        XCTAssertEqual(choices.map(\.id), known.map { $0.key.assetID })
        XCTAssertEqual(choices.count, 14)
        XCTAssertEqual(Set(BuildingBuiltInChoice.categories), Set(["bed", "seating", "storage", "table", "bathroom", "kitchen"]))
        XCTAssertTrue(Set(choices.map(\.id)).isDisjoint(with: BuildingOpenAsset.allCases.map(\.assetID)))
        XCTAssertTrue(BuildingBuiltInChoice.matching("", category: "lighting").isEmpty)
        for row in choices {
            for term in [row.item.name(true), row.item.name(false)] {
                XCTAssertTrue(BuildingBuiltInChoice.matching(term, category: row.category).contains { $0.id == row.id })
                let wrong = row.category == "table" ? "storage" : "table"
                XCTAssertFalse(BuildingBuiltInChoice.matching(term, category: wrong).contains { $0.id == row.id })
            }
        }
        let desk = try XCTUnwrap(BuildingBuiltInChoice.matching(" 三抽书桌 ", category: "table").first)
        let id = UUID()
        w.placeBuiltIn(desk, id: id, chinese: true)
        w.cancelPlan(id) // Before the main actor can start the placement.
        await w.waitForIdle()
        XCTAssertEqual(try session.wallSnapshot(), before)
        XCTAssertTrue(session.state.assetPins.isEmpty)
        XCTAssertTrue(session.cad.manifest.furniture.isEmpty)
        XCTAssertFalse(fm.fileExists(atPath: library.path))
        XCTAssertFalse(fm.fileExists(atPath: downloads.path))

        let first = UUID()
        w.placeBuiltIn(desk, id: first, chinese: true)
        await w.waitForIdle()
        XCTAssertEqual(w.completedPlacementID, first, w.errorDetails ?? "")
        let placed = try XCTUnwrap(session.cad.manifest.furniture.first)
        XCTAssertEqual(placed.assetID, desk.id)
        XCTAssertEqual(placed.assetVersion, desk.item.key.version)
        XCTAssertEqual(placed.actualDimensionsMM.heightMM, desk.item.dimensions.z, accuracy: 0.1)
        XCTAssertEqual(session.state.assetPins.first?.sourceSHA256, placed.sourceSHA256)

        let folder = root.appendingPathComponent("Input")
        try fm.createDirectory(at: folder, withIntermediateDirectories: false)
        let bed = try XCTUnwrap(BuildingBuiltInChoice.matching("双人床", category: "bed").first)
        try BuildingEssential.chair.geometry.write(to: folder.appendingPathComponent("other.obj"))
        w.importOBJ(folder: folder, relativePath: "other.obj", name: bed.item.name(true),
                    unit: .millimetre, orientation: .cadYUp)
        await w.waitForIdle()
        let imported = try XCTUnwrap(w.selectedBundle)
        XCTAssertTrue(imported.manifest.assetID.hasPrefix("user."))
        XCTAssertEqual(imported.manifest.name, bed.item.name(true))
        w.xText = "3500"
        let second = UUID()
        w.placeBuiltIn(bed, id: second, chinese: false)
        await w.waitForIdle()
        XCTAssertEqual(w.completedPlacementID, second, w.errorDetails ?? "")
        let bound = try XCTUnwrap(session.cad.manifest.furniture.last)
        XCTAssertEqual(bound.assetID, bed.id)
        XCTAssertNotEqual(bound.sourceSHA256, imported.manifest.mainFile.sha256)
        XCTAssertEqual(w.selectedBundle?.manifestSHA256, imported.manifestSHA256)
        XCTAssertFalse(fm.fileExists(atPath: downloads.path))
        try await session.close()
        try fm.removeItem(at: root)
    }

    func testFourteenBuiltInModelsSurviveLibraryRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let libraryRoot = root.appendingPathComponent("Library")
        let library = FurnitureAssetLibrary(rootURL: libraryRoot)
        let items = BuildingEssential.allCases.map(BuildingPlanItem.basic)
            + BuildingLocalModel.all.map(BuildingPlanItem.fixture)
        XCTAssertEqual(items.count, 14)
        XCTAssertEqual(Set(items.map { $0.key.assetID }).count, 14)
        for item in items {
            let bundle: FurnitureAssetBundle
            switch item {
            case .basic(let entry): bundle = try await entry.open(in: library)
            case .fixture(let entry):
                XCTAssertNotNil(BuildingResourceCatalog.fixturePreview(entry.id))
                bundle = try await entry.open(in: library)
            default: return XCTFail("Unexpected external model")
            }
            try item.validate(bundle)
            let pin = try bundle.pin()
            let copy = try await library.makeOfflineCopy(pin: pin, to: root.appendingPathComponent(pin.assetID))
            XCTAssertEqual(copy.pin, pin)
        }
        try FileManager.default.removeItem(at: libraryRoot)
        for item in items {
            let copy = try FurnitureAssetOfflineCopy(rootURL: root.appendingPathComponent(item.key.assetID))
            try item.validate(copy.bundle)
            let input = try copy.placementInput(instanceID: UUID(), roomID: nil, pose: .init(planXMM: 900,
                planYMM: 1100, floorElevationMM: 0, elevationAboveFloorMM: 0, yawDegrees: 90,
                anchor: .bottomCenter), sizing: item.sizing)
            let plan = try FurniturePlacementPlanner.make(input)
            let parts = try BuildingFurnitureContact.placed(input, plan: plan)
            switch item {
            case .basic(let basic):
                XCTAssertEqual(parts.count, basic.boxes.count, basic.assetID)
            case .fixture(let local):
                XCTAssertFalse(parts.isEmpty, input.assetID)
                try checkOriginalFixture(local, input, parts)
            default: return XCTFail("Unexpected external model")
            }
            let size = plan.dimensionsMM
            // Exercise the copy contract on the same fourteen verified bundles after library removal.
            let duplicate = BuildingPlanItem.duplicate(input, size)
            try duplicate.validate(copy.bundle)
            let recognised = try XCTUnwrap(BuildingWallPlanEditor.builtInItem(input), input.assetID)
            XCTAssertEqual(recognised.key.assetID, copy.pin.assetID)
            XCTAssertEqual(recognised.key.version, copy.pin.version)
            XCTAssertEqual(recognised.name(true), item.name(true))
            XCTAssertEqual(recognised.name(false), item.name(false))
            XCTAssertEqual(duplicate.key.assetID, copy.pin.assetID)
            XCTAssertEqual(duplicate.key.version, copy.pin.version)
            XCTAssertEqual(input.sourceSHA256, copy.pin.sourceSHA256)
            XCTAssertEqual(input.dependencySHA256, copy.pin.dependencySHA256)
            XCTAssertEqual(duplicate.sizing, input.sizing)
            XCTAssertEqual(duplicate.dimensions, SIMD3(size.widthMM, size.depthMM, size.heightMM))
            XCTAssertEqual(size.widthMM, item.dimensions.x, accuracy: 0.1)
            XCTAssertEqual(size.depthMM, item.dimensions.y, accuracy: 0.1)
            XCTAssertEqual(size.heightMM, item.dimensions.z, accuracy: 0.1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryRoot.path))
        try FileManager.default.removeItem(at: root)
    }

    func testPlanThenRoomCopyKeepsPinnedGeometryAcrossNamesakesAndVersions() async throws {
        let fm = FileManager.default, root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let home = root.appendingPathComponent("Home"), assets = root.appendingPathComponent("Seed")
        let library = root.appendingPathComponent("Library"), input = root.appendingPathComponent("Input")
        try fm.createDirectory(at: input, withIntermediateDirectories: true)
        let bed = BuildingEssential.bed, chair = BuildingEssential.chair
        let desk = try XCTUnwrap(BuildingLocalModel.all.first { $0.id == "writing_desk_1200" })
        let wardrobe = try XCTUnwrap(BuildingLocalModel.all.first { $0.id == "wardrobe_1200" })
        let wardrobeURL = try BuildingResourceCatalog.fixture(wardrobe.id)
        try chair.geometry.write(to: input.appendingPathComponent("chair.obj"))

        // Synthetic prior project, using real imports, pins and a checkpoint. The normal picker
        // generates user.* IDs and cannot request these two keys.
        let seed = try await BuildingEditorProjectSession.create(at: home, name: "Home", assetLibraryDirectory: assets)
        let sw = try XCTUnwrap(seed.furniture)
        _ = try await seed.assetLibrary.importOBJ(sourceRootURL: input, relativePath: "chair.obj",
            assetID: bed.assetID, version: bed.version, name: bed.name(chinese: true), provenance: chair.provenance,
            sourceBoundsUnit: .millimetre, sourceOrientation: .cadYUp)
        _ = try await seed.assetLibrary.importOBJ(sourceRootURL: wardrobeURL.deletingLastPathComponent(),
            relativePath: wardrobeURL.lastPathComponent, assetID: desk.assetID, version: "0.9.0", name: desk.zh,
            provenance: wardrobe.provenance, declaredDimensions: wardrobe.declared,
            sourceBoundsUnit: .millimetre, sourceOrientation: .cadYUp)
        sw.reload()
        await sw.waitForIdle()
        @MainActor func seedPlacement(_ key: String, y: String) async throws -> FloeBuildingCADFurnitureBinding {
            let row = try XCTUnwrap(sw.rows.first { $0.assetID == key })
            sw.select(row)
            await sw.waitForIdle()
            XCTAssertEqual(sw.selectedBundle?.manifest.assetID, key)
            if key == bed.assetID {
                sw.fitWidth = true
                sw.widthText = "690"
            }
            sw.xText = "2000"
            sw.yText = y
            sw.place()
            await sw.waitForIdle()
            let id = try XCTUnwrap(sw.completedPlacementID, sw.errorDetails ?? "")
            return try XCTUnwrap(seed.cad.manifest.furniture.first { $0.instanceID == id })
        }
        let oldBed = try await seedPlacement(bed.assetID, y: "2000")
        let alternate = try XCTUnwrap(sw.selectedBundle)
        XCTAssertThrowsError(try BuildingPlanItem.basic(bed).validate(alternate))
        try BuildingPlanItem.duplicate(oldBed.placementInput, oldBed.actualDimensionsMM).validate(alternate)
        let oldDesk = try await seedPlacement(desk.assetID, y: "6000")
        XCTAssertEqual(oldBed.actualDimensionsMM.widthMM, 690, accuracy: 0.1)
        XCTAssertEqual(oldBed.actualDimensionsMM.depthMM, 750, accuracy: 0.1)
        XCTAssertEqual(oldBed.actualDimensionsMM.heightMM, 1282.5, accuracy: 0.1)
        XCTAssertEqual(oldDesk.sourceSHA256, wardrobe.digest)
        XCTAssertEqual(oldDesk.actualDimensionsMM.heightMM, 2200, accuracy: 0.1)
        let oldPins = seed.state.assetPins
        XCTAssertEqual(oldPins.count, 2)
        try await seed.checkpoint()
        try await seed.close()
        try fm.removeItem(at: assets)

        let p = try await BuildingEditorProjectSession.open(at: home, assetLibraryDirectory: library)
        let w = try XCTUnwrap(p.furniture)
        XCTAssertEqual(p.state.assetPins, oldPins)
        XCTAssertEqual(p.cad.manifest.furniture, [oldBed, oldDesk])
        let genuine = try await bed.open(in: p.assetLibrary)
        XCTAssertNotEqual(genuine.manifest.mainFile.sha256, oldBed.sourceSHA256)
        w.importOBJ(folder: input, relativePath: "chair.obj", name: desk.zh, unit: .millimetre, orientation: .cadYUp)
        await w.waitForIdle()
        let namesake = try XCTUnwrap(w.selectedBundle)
        XCTAssertTrue(namesake.manifest.assetID.hasPrefix("user."))
        XCTAssertEqual(namesake.manifest.name, desk.zh)
        XCTAssertEqual(namesake.manifest.mainFile.sha256, oldBed.sourceSHA256)
        let localBed = try XCTUnwrap(w.rows.first { $0.assetID == oldBed.assetID && $0.version == oldBed.assetVersion })
        XCTAssertNotEqual(localBed.mainFileSHA256, oldBed.sourceSHA256)
        // Even a row matching the alternate bytes cannot supply the built-in bed name.
        let oldRow = FurnitureAssetSummary(manifest: alternate.manifest)
        for rows in [[oldRow], [localBed], w.rows] {
            let title = BuildingWallPlanEditor.placementLabel(oldBed, pins: oldPins, rows: rows, chinese: true)
            XCTAssertEqual(title, "家具 · 690×750×\(BuildingRoomOutline.mm(1282.5)) mm")
        }
        XCTAssertFalse(BuildingWallPlanEditor.showsBasicBed(oldBed, pins: oldPins))
        XCTAssertEqual(BuildingWallPlanEditor.placementLabel(oldDesk, pins: oldPins, rows: w.rows, chinese: false),
                       "Furniture · 1200×600×2200 mm")

        // A normal single-file import can keep its own name. Only use local value copies.
        var imported = oldBed
        let userPin = try namesake.pin()
        imported.assetID = userPin.assetID
        imported.placementInput.assetID = userPin.assetID
        let userRow = FurnitureAssetSummary(manifest: namesake.manifest)
        XCTAssertEqual(BuildingWallPlanEditor.placementLabel(imported, pins: [userPin], rows: [userRow], chinese: true), desk.zh)
        XCTAssertFalse(BuildingWallPlanEditor.showsBasicBed(imported, pins: [userPin]))
        var staleRow = userRow
        staleRow.mainFileSHA256 = genuine.manifest.mainFile.sha256
        var unverifiedRow = userRow
        unverifiedRow.dependencyCount = 1
        for rows in [[staleRow], [userRow, userRow], [unverifiedRow]] {
            XCTAssertNotEqual(BuildingWallPlanEditor.placementLabel(imported, pins: [userPin], rows: rows, chinese: true), desk.zh)
        }
        let before = try p.wallSnapshot()
        let floor = try XCTUnwrap(before.storeys.first?.id)
        let pose = FurniturePose(planXMM: 2000, planYMM: 10000, floorElevationMM: 0,
                                 elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter)
        // Neither the genuine bed in the new library nor the selected row may override a project pin.
        // The second request deliberately supplies another instance's measured dimensions.
        for invalid in [BuildingPlanItem.basic(bed), .duplicate(oldBed.placementInput, oldDesk.actualDimensionsMM)] {
            w.confirmPlan(invalid, id: UUID(), pose: pose, room: nil, chinese: false, validate: {})
            await w.waitForIdle()
            XCTAssertNil(w.completedPlacementID)
            XCTAssertNotNil(w.errorDetails)
            XCTAssertNil(w.roomConflict)
            XCTAssertNil(w.planDownloadFailure)
            XCTAssertEqual(try p.wallSnapshot(), before)
            XCTAssertEqual(p.state.assetPins, oldPins)
            XCTAssertEqual(p.cad.manifest.furniture, [oldBed, oldDesk])
        }

        let id = UUID()
        w.confirmPlan(.fixture(desk), id: id, pose: pose, room: nil, chinese: false) {
            guard try p.wallSnapshot() == before else { throw BuildingEditorProjectError.staleBuilding }
        }
        await w.waitForIdle()
        XCTAssertEqual(w.completedPlacementID, id, w.errorDetails ?? "")
        let current = try XCTUnwrap(p.cad.manifest.furniture.first { $0.instanceID == id })
        XCTAssertEqual(current.assetID, oldDesk.assetID)
        XCTAssertEqual(current.assetVersion, desk.version)
        XCTAssertNotEqual(current.assetVersion, oldDesk.assetVersion)
        XCTAssertEqual(current.sourceSHA256, desk.digest)
        XCTAssertEqual(current.actualDimensionsMM.widthMM, oldDesk.actualDimensionsMM.widthMM, accuracy: 0.1)
        XCTAssertEqual(current.actualDimensionsMM.depthMM, oldDesk.actualDimensionsMM.depthMM, accuracy: 0.1)
        XCTAssertEqual(current.actualDimensionsMM.heightMM, 750, accuracy: 0.1)
        let pins = p.state.assetPins
        XCTAssertEqual(pins.count, 3)
        XCTAssertTrue(oldPins.allSatisfy { pins.contains($0) })
        XCTAssertFalse(pins.contains { $0.assetID == namesake.manifest.assetID })

        // Use the same instance selection, centre-to-anchor conversion, policy and request as confirmCopy.
        for (index, binding) in [oldBed, oldDesk, current].enumerated() {
            let snapshot = try p.wallSnapshot(), source = binding.placementInput
            let selection = BuildingFurnitureSelection(item: binding, number: index + 1, floor: floor,
                snapshot: snapshot, mount: p.mountID, preferredWall: nil)
            XCTAssertTrue(selection.isCurrent(in: p, on: floor))
            let edit = try XCTUnwrap(selection.planMove(center: [6000, source.pose.planYMM], yaw: source.pose.yawDegrees))
            let policy = try p.roomPolicy(floor: floor, snapshot: snapshot, building: p.cad.building())
            if binding.instanceID == current.instanceID {
                let oldFrame = try XCTUnwrap(BuildingFurnitureFootprint(oldDesk))
                XCTAssertEqual(oldFrame.center.x, 2000, accuracy: 0.01)
                XCTAssertEqual(oldFrame.center.y, 6000, accuracy: 0.01)
                let read = BuildingFurnitureContact.panels([oldDesk], in: p.nativeDocument)
                XCTAssertEqual(read.count, 1)
                XCTAssertEqual(read.values.first?.verifiedDigest, wardrobe.digest)
                for x in [2000.0, 3190.0, 3200.0, 3201.0] {
                    let slide = try XCTUnwrap(selection.planMove(center: [x,6000], yaw: 0))
                    for copy in [false,true] {
                        if x < 3200 {
                            XCTAssertThrowsError(try policy.resolve(slide, for: selection, copying: copy)) {
                                XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
                            }
                        } else {
                            XCTAssertNoThrow(try policy.resolve(slide, for: selection, copying: copy))
                        }
                    }
                }
                XCTAssertEqual(try p.wallSnapshot(), snapshot)
                XCTAssertEqual(p.state.assetPins, pins)
            }
            if binding.instanceID == oldBed.instanceID {
                // This real reopened pin is the 690 mm chair, not the namesake bed.
                let frame = try XCTUnwrap(BuildingFurnitureFootprint(binding))
                for dx in [689.0, 690.0] {
                    let slide = try XCTUnwrap(selection.planMove(center: [frame.center.x + dx, frame.center.y],
                                                                 yaw: source.pose.yawDegrees))
                    if dx < 690 {
                        XCTAssertThrowsError(try policy.resolve(slide, for: selection, copying: true)) {
                            XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied)
                        }
                    } else {
                        XCTAssertNoThrow(try policy.resolve(slide, for: selection, copying: true))
                    }
                }
                XCTAssertEqual(try p.wallSnapshot(), snapshot)
                XCTAssertEqual(p.state.assetPins, pins)
            }
            let target = try policy.resolve(edit, for: selection, copying: true)
            let next = UUID()
            w.confirmPlan(.duplicate(source, binding.actualDimensionsMM), id: next, pose: target.placementInput.pose,
                          room: source.roomID, chinese: false) {
                guard p.mountID == selection.mount, p.cad.manifest.furniture.contains(binding),
                      try p.wallSnapshot() == snapshot else { throw BuildingEditorProjectError.staleBuilding }
            }
            await w.waitForIdle()
            XCTAssertEqual(w.completedPlacementID, next, w.errorDetails ?? "")
            let copied = try XCTUnwrap(p.cad.manifest.furniture.first { $0.instanceID == next })
            var expected = source
            expected.instanceID = next
            expected.pose = target.placementInput.pose
            XCTAssertEqual(copied.placementInput, expected)
            XCTAssertEqual(copied.assetID, binding.assetID)
            XCTAssertEqual(copied.assetVersion, binding.assetVersion)
            XCTAssertEqual(copied.sourceSHA256, binding.sourceSHA256)
            XCTAssertEqual(copied.dependencySHA256, binding.dependencySHA256)
            XCTAssertEqual(copied.actualDimensionsMM.widthMM, binding.actualDimensionsMM.widthMM, accuracy: 0.1)
            XCTAssertEqual(copied.actualDimensionsMM.depthMM, binding.actualDimensionsMM.depthMM, accuracy: 0.1)
            XCTAssertEqual(copied.actualDimensionsMM.heightMM, binding.actualDimensionsMM.heightMM, accuracy: 0.1)
            XCTAssertTrue(Set(copied.assemblyInstanceIDs).isDisjoint(with: binding.assemblyInstanceIDs))
            XCTAssertEqual(p.state.assetPins, pins)
            XCTAssertEqual(w.selectedBundle?.manifestSHA256, namesake.manifestSHA256)
        }
        let saved = p.cad.manifest.furniture
        XCTAssertEqual(saved.count, 6)
        try await p.checkpoint()
        try await p.close()
        try fm.removeItem(at: library)
        try fm.removeItem(at: input)
        let reopened = try await BuildingEditorProjectSession.open(at: home, assetLibraryDirectory: root.appendingPathComponent("Empty"))
        XCTAssertEqual(reopened.state.assetPins, pins)
        XCTAssertEqual(reopened.cad.manifest.furniture, saved)
        for item in reopened.cad.manifest.furniture {
            try reopened.cad.validateFurnitureBinding(item)
            let parts = try BuildingFurnitureContact.placed(item.placementInput, plan: item.placementPlan)
            let summary = BuildingWallPlanEditor.pickedSummary(item, number: 1, pins: pins, chinese: true)
            let matchesCurrent = item.assetID == desk.assetID && item.assetVersion == desk.version
            XCTAssertEqual(!parts.isEmpty, matchesCurrent)
            let title = BuildingWallPlanEditor.placementLabel(item, pins: pins, rows: [], chinese: true)
            if matchesCurrent { XCTAssertEqual(title, desk.zh) }
            else {
                XCTAssertTrue(title.hasPrefix("家具 · "))
                XCTAssertTrue(title.hasSuffix(BuildingRoomOutline.mm(item.actualDimensionsMM.heightMM) + " mm"))
            }
            XCTAssertFalse(BuildingWallPlanEditor.showsBasicBed(item, pins: pins))
            XCTAssertTrue(summary.text.contains(matchesCurrent ? desk.zh : "家具"))
            XCTAssertTrue(summary.text.contains(BuildingRoomOutline.mm(item.actualDimensionsMM.heightMM)))
        }
        try await reopened.close()
        if testRun?.failureCount == 0 { try fm.removeItem(at: root) }
    }

    func testOfflineRoomKitPreservesExistingProjectPinsAndDeskOrientation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("Studio"), library = root.appendingPathComponent("Library")
        let session = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        let token = try session.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
        try await session.createPresetRoom(.init(), floor: floor, name: "Studio", finish: "wood-oak",
                                           chinese: false, mount: session.mountID, snapshot: token)
        @MainActor func add(_ owner: BuildingEditorProjectSession, _ key: String,
                            _ x: Double, _ y: Double, _ angle: Double = 0) async throws -> UUID {
            let item = try XCTUnwrap(BuildingLocalModel.all.first { $0.id == key })
            let id = UUID(), w = try XCTUnwrap(owner.furniture)
            w.confirmPlan(.fixture(item), id: id, pose: .init(planXMM: x, planYMM: y, floorElevationMM: 0,
                elevationAboveFloorMM: 0, yawDegrees: angle, anchor: .bottomCenter), room: nil,
                chinese: false, validate: {})
            await w.waitForIdle()
            XCTAssertEqual(w.completedPlacementID, id, w.errorDetails ?? "")
            let placed = try XCTUnwrap(owner.cad.manifest.furniture.first { $0.instanceID == id })
            XCTAssertEqual(placed.assetID, item.assetID)
            XCTAssertEqual(placed.assetVersion, item.version)
            XCTAssertEqual(placed.sourceSHA256, item.digest)
            return id
        }
        let cabinet = try await add(session, "wardrobe_1200", 3200, 2650)
        let original = try XCTUnwrap(session.state.assetPins.first)
        try await session.checkpoint()
        try await session.close()
        try FileManager.default.removeItem(at: library)
        let second = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
        XCTAssertEqual(second.state.assetPins, [original])
        XCTAssertEqual(second.cad.manifest.furniture.map(\.instanceID), [cabinet])
        let desk = try await add(second, "writing_desk_1200", 900, 1100)
        let table = try await add(second, "coffee_table_900", 3000, 1450)
        let shelf = try await add(second, "bookcase_800", 900, 2750)
        let side = try await add(second, "nightstand_450", 2000, 2400)
        let saved = second.cad.manifest.furniture, pins = second.state.assetPins
        XCTAssertEqual(Set(saved.map(\.instanceID)), Set([cabinet, desk, table, shelf, side]))
        XCTAssertEqual(pins.count, 5)
        XCTAssertTrue(pins.contains(original))
        let placed = try XCTUnwrap(saved.first { $0.instanceID == desk })
        XCTAssertEqual(placed.nativeEnvelopeMinimum[0], 300, accuracy: 0.1)
        XCTAssertEqual(placed.nativeEnvelopeMaximum[0], 1500, accuracy: 0.1)
        XCTAssertEqual(placed.nativeEnvelopeMinimum[2], -1400, accuracy: 0.1)
        XCTAssertEqual(placed.nativeEnvelopeMaximum[2], -800, accuracy: 0.1)
        try await second.checkpoint()
        try await second.close()
        try FileManager.default.removeItem(at: library)
        let third = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
        XCTAssertEqual(third.cad.manifest.furniture, saved)
        XCTAssertEqual(third.state.assetPins, pins)
        // Reuse the actual offline reopen. Only local value copies below are varied.
        let wardrobe = try XCTUnwrap(third.cad.manifest.furniture.first { $0.instanceID == cabinet })
        let reopenedDesk = try XCTUnwrap(third.cad.manifest.furniture.first { $0.instanceID == desk })
        let wardrobeLabel = BuildingWallPlanEditor.pickedSummary(wardrobe, number: 1, pins: pins, chinese: true)
        let deskLabel = BuildingWallPlanEditor.pickedSummary(reopenedDesk, number: 2, pins: pins, chinese: true)
        XCTAssertTrue(wardrobeLabel.text.contains("双门衣柜"))
        XCTAssertTrue(deskLabel.text.contains("三抽书桌"))
        XCTAssertTrue(wardrobeLabel.spoken.contains("双门衣柜"))
        XCTAssertTrue(deskLabel.spoken.contains("三抽书桌"))
        XCTAssertTrue(wardrobeLabel.text.contains(BuildingRoomOutline.mm(wardrobe.actualDimensionsMM.heightMM)))
        XCTAssertTrue(deskLabel.text.contains(BuildingRoomOutline.mm(reopenedDesk.actualDimensionsMM.heightMM)))
        let deskPin = try XCTUnwrap(pins.first { $0.assetID == reopenedDesk.assetID })
        var resized = reopenedDesk
        resized.actualDimensionsMM.heightMM = 612.5
        let resizedLabel = BuildingWallPlanEditor.pickedSummary(resized, number: 2, pins: pins, chinese: false)
        XCTAssertTrue(resizedLabel.text.contains("Three-drawer writing desk"))
        XCTAssertTrue(resizedLabel.text.contains(BuildingRoomOutline.mm(612.5)))
        XCTAssertTrue(resizedLabel.spoken.contains(BuildingRoomOutline.mm(612.5) + " millimeters"))
        @MainActor func expectGeneric(_ item: FloeBuildingCADFurnitureBinding, _ records: [FurnitureAssetPin]) {
            let label = BuildingWallPlanEditor.pickedSummary(item, number: 2, pins: records, chinese: true)
            XCTAssertEqual(label.text, "#2 · 家具 · 高 " + BuildingRoomOutline.mm(item.actualDimensionsMM.heightMM) + " mm")
            XCTAssertFalse(label.spoken.contains("三抽书桌"))
            let name = BuildingWallPlanEditor.placementLabel(item, pins: records, rows: [], chinese: false)
            XCTAssertEqual(name, "Furniture · 1200×600×" + BuildingRoomOutline.mm(item.actualDimensionsMM.heightMM) + " mm")
        }
        expectGeneric(resized, [])
        expectGeneric(resized, pins + [deskPin])
        var wrongPin = deskPin
        wrongPin.sourceSHA256 = wardrobe.sourceSHA256
        expectGeneric(resized, [wrongPin])
        var legacy = resized
        legacy.assetVersion = "old"
        legacy.placementInput.assetVersion = legacy.assetVersion
        var oldPin = deskPin
        oldPin.version = legacy.assetVersion
        expectGeneric(legacy, [oldPin])
        legacy = resized
        legacy.placementInput.sourceSHA256 = wardrobe.sourceSHA256
        expectGeneric(legacy, pins)
        legacy.sourceSHA256 = wardrobe.sourceSHA256
        expectGeneric(legacy, [wrongPin])
        legacy = resized
        legacy.placementInput.dependencySHA256 = ["unrelated.mtl": wardrobe.sourceSHA256]
        expectGeneric(legacy, pins)
        legacy = resized
        legacy.nativeImportVerified = false
        expectGeneric(legacy, pins)
        legacy.actualDimensionsMM.heightMM = .nan
        XCTAssertEqual(BuildingWallPlanEditor.placementLabel(legacy, pins: pins, rows: [], chinese: false), "Furniture")
        XCTAssertEqual(BuildingWallPlanEditor.pickedSummary(legacy, number: 2, pins: pins, chinese: false).text, "#2 · Furniture")
        // Frozen v1.0.0 OBJ/PNG pairs. The OBJ comes from the project, the preview from the app.
        let expected: [(UUID, String, Int, String, String)] = [
            (desk, "writing_desk_1200", 13,
             "76afdf4b5cb0f9e9ea1ac44b746ba3ed043e95b9f0b27810fd833feae7dfa00d",
             "365c2ba021795ccf30fa137e653b1272c5008c367b2c2a420602e2a2e1dde0a8"),
            (table, "coffee_table_900", 44,
             "eddf5c505e37d1d5785e9154e578a0f57f25affa30c6ccaf6b2a4e07b5e66b0c",
             "7968e6a2fd4f5c8b5006254fe99996abf99ad2bba9e9c17250622876e304a9c8"),
            (shelf, "bookcase_800", 13,
             "9753143939c90eddb4f8a579b194090cc70102bfc8d4ba4b0d58a7fa0293d0b2",
             "351638f1e8c158229c5cb331d3b2431ac5813b3496ac8a2ce0fa544eaf0d61e0"),
            (side, "nightstand_450", 20,
             "b6ec34c0060debbfc7ddc1e5f6c4b708efc8cca466ec1f5d6c38081b81ed44f9",
             "d36bf5159b49b8ceef26d643af53a36c03d5e5625be7de75f10d5e55062d35b6"),
        ]
        let policy = try third.roomPolicy(floor: floor, snapshot: third.wallSnapshot(), building: third.nativeDocument.building())
        for (id, key, count, objHash, pngHash) in expected {
            let local = try XCTUnwrap(BuildingLocalModel.all.first { $0.id == key })
            let binding = try XCTUnwrap(third.cad.manifest.furniture.first { $0.instanceID == id })
            let input = binding.placementInput
            XCTAssertEqual(binding.assetID, local.assetID, key)
            XCTAssertEqual(binding.assetVersion, "1.0.0", key)
            XCTAssertEqual(local.version, binding.assetVersion, key)
            let pin = try XCTUnwrap(third.state.assetPins.first {
                $0.assetID == binding.assetID && $0.version == binding.assetVersion
            })
            let copy = try FurnitureAssetOfflineCopy(rootURL: third.workingCopy.assetResourcesDirectoryURL
                .appendingPathComponent(pin.manifestSHA256, isDirectory: true))
            XCTAssertEqual(copy.pin, pin, key)
            try local.validate(copy.bundle)
            let obj = try Data(contentsOf: copy.mainFileURL())
            XCTAssertEqual(SHA256.hash(data: obj).map { String(format: "%02x", $0) }.joined(), objHash, key)
            XCTAssertEqual(input.sourceSHA256, objHash, key)
            XCTAssertEqual(binding.sourceSHA256, objHash, key)
            try third.cad.validateFurnitureBinding(binding)
            let parts = try BuildingFurnitureContact.placed(input, plan: binding.placementPlan)
            XCTAssertEqual(parts.count, count, key)
            // Offset avoids an exact-stack rejection. Only matched parts can reject this preview.
            let center = [input.pose.planXMM + 1, input.pose.planYMM]
            XCTAssertThrowsError(try policy.preview(.fixture(local), center: center, yaw: input.pose.yawDegrees,
                                                   bottom: input.pose.floorElevationMM + input.pose.elevationAboveFloorMM), key) {
                XCTAssertEqual($0 as? BuildingRoomClearance.Conflict, .occupied, key)
            }
            let png = try BuildingResourceCatalog.fixture(key).deletingPathExtension().appendingPathExtension("png")
            let bytes = try Data(contentsOf: png)
            XCTAssertEqual(SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), pngHash, key)
            let preview = try XCTUnwrap(BuildingResourceCatalog.fixturePreview(key), key)
            XCTAssertEqual(try XCTUnwrap(preview.pngData()), try XCTUnwrap(UIImage(data: bytes)?.pngData()), key)
        }
        let pick = BuildingFurnitureSelection(item: placed, number: 2, floor: floor, snapshot: try third.wallSnapshot(),
                                             mount: third.mountID, preferredWall: nil)
        try third.applyFurnitureMove(.absolute(x: 900, y: 1100, yaw: 90), selection: pick)
        let turned = try XCTUnwrap(third.cad.manifest.furniture.first { $0.instanceID == desk })
        XCTAssertEqual(turned.nativeEnvelopeMinimum[0], 600, accuracy: 0.1)
        XCTAssertEqual(turned.nativeEnvelopeMaximum[0], 1200, accuracy: 0.1)
        XCTAssertEqual(turned.nativeEnvelopeMinimum[2], -1700, accuracy: 0.1)
        XCTAssertEqual(turned.nativeEnvelopeMaximum[2], -500, accuracy: 0.1)
        let next = try await add(third, "nightstand_450", 2000, 1600)
        XCTAssertNotEqual(next, side)
        XCTAssertEqual(third.state.assetPins, pins)
        XCTAssertEqual(third.cad.manifest.furniture.first { $0.instanceID == side },
                       saved.first { $0.instanceID == side })
        try await third.checkpoint()
        try await third.close()
        let final = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: root.appendingPathComponent("Fresh"))
        XCTAssertEqual(final.state.assetPins, pins)
        XCTAssertEqual(final.cad.manifest.furniture.count, 6)
        XCTAssertEqual(final.cad.manifest.furniture.first { $0.instanceID == desk }, turned)
        XCTAssertEqual(final.cad.manifest.furniture.filter { $0.assetID == "floe.starter.original.nightstand-450" }.count, 2)
        try await final.close()
        try FileManager.default.removeItem(at: root)
    }

    func testPresetResizePlanCopyUndoAndOfflineReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let url = root.appendingPathComponent("Studio"), library = root.appendingPathComponent("Library")
        let session = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        let token = try session.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
        try await session.createPresetRoom(.init(), floor: floor, name: "Studio", finish: "wood-oak",
                                           chinese: true, mount: session.mountID, snapshot: token)
        let start = try XCTUnwrap(session.nativeDocument.building())
        XCTAssertEqual(start.elements.filter { $0.kind == .wall }.count, 4)
        let wall = try XCTUnwrap(start.elements.first { $0.kind == .wall && $0.a == [-100, -100] && $0.b == [4100, -100] })
        let links = try XCTUnwrap(session.cad.manifest.building?.rooms)
        let span = try XCTUnwrap(BuildingInsideSpan(wall, in: start, rooms: links))
        XCTAssertEqual(span.millimetres, 4000, accuracy: 0.01)
        try await session.applyPlanEdit(.insideLength(span, 4200, fixed: .start), snapshot: session.wallSnapshot())
        let resized = try XCTUnwrap(session.nativeDocument.building())
        let changed = try XCTUnwrap(resized.elements.first { $0.id == wall.id })
        let newSpan = try XCTUnwrap(BuildingInsideSpan(changed, in: resized, rooms: links))
        XCTAssertEqual(newSpan.millimetres, 4200, accuracy: 0.01)
        XCTAssertEqual(resized.elements.filter { $0.kind == .door || $0.kind == .window }.count, 2)
        @MainActor func place(_ item: BuildingPlanItem, in owner: BuildingEditorProjectSession, x: Double,
                   cancel: Bool = false) async throws {
            let workspace = try XCTUnwrap(owner.furniture)
            let id = UUID()
            workspace.confirmPlan(item, id: id, pose: .init(planXMM: x, planYMM: 1500,
                floorElevationMM: 0, elevationAboveFloorMM: 0, yawDegrees: 90, anchor: .bottomCenter),
                room: nil, chinese: true, validate: { if cancel { throw CancellationError() } })
            await workspace.waitForIdle()
            if cancel { XCTAssertNotEqual(workspace.completedPlacementID, id) }
            else { XCTAssertEqual(workspace.completedPlacementID, id, workspace.errorDetails ?? "") }
        }
        try await place(.basic(.chair), in: session, x: 700, cancel: true)
        XCTAssertTrue(session.cad.manifest.furniture.isEmpty)
        try await place(.basic(.chair), in: session, x: 700)
        let first = try XCTUnwrap(session.cad.manifest.furniture.first)
        try await place(.duplicate(first.placementInput, first.actualDimensionsMM), in: session, x: 1850)
        let pair = session.cad.manifest.furniture
        XCTAssertEqual(pair.count, 2)
        XCTAssertEqual(pair.first, first)
        XCTAssertNotEqual(pair.last?.instanceID, first.instanceID)
        XCTAssertEqual(pair.last?.assetID, first.assetID)
        let placed = try session.wallSnapshot()
        _ = try session.undoWallChange(expectedChangeCount: placed.changeCount, expectedWallRevision: placed.wallRevision)
        XCTAssertEqual(session.cad.manifest.furniture, [first])
        let undone = try session.wallSnapshot()
        _ = try session.redoWallChange(expectedChangeCount: undone.changeCount, expectedWallRevision: undone.wallRevision)
        XCTAssertEqual(session.cad.manifest.furniture, pair)
        try await session.checkpoint()
        try await session.close()
        try FileManager.default.removeItem(at: library)
        let reopened = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
        XCTAssertEqual(reopened.cad.manifest.furniture, pair)
        XCTAssertEqual(try reopened.nativeDocument.building(), resized)
        XCTAssertEqual(reopened.cad.manifest.building?.rooms, links)
        try await place(.basic(.chair), in: reopened, x: 2900)
        XCTAssertEqual(reopened.cad.manifest.furniture.count, 3)
        XCTAssertEqual(reopened.state.assetPins.count, 1)
        try await reopened.checkpoint()
        try await reopened.close()
        try FileManager.default.removeItem(at: root)
    }

    func testPlanPlacementFailureUsesOnlyMatchingDownloadEvidence() throws {
        let request = UUID()
        let desk = try XCTUnwrap(BuildingLocalModel.all.first { $0.id == "writing_desk_1200" })
        @MainActor func message(_ item: BuildingPlanItem, _ code: URLError.Code?, id: UUID, zh: Bool = true) -> String {
            BuildingWallPlanEditor.placementFailure(item, id: request,
                download: code.map { (id: id, code: $0) }, chinese: zh)
        }
        for item in [BuildingPlanItem.basic(.bed), .fixture(desk)] {
            XCTAssertTrue(message(item, nil, id: request).contains("内置"))
            XCTAssertFalse(message(item, .notConnectedToInternet, id: request).contains("网络"))
            XCTAssertFalse(message(item, .timedOut, id: request, zh: false).contains("connection"))
        }
        let remote = BuildingPlanItem.catalog(.table)
        XCTAssertTrue(message(remote, .notConnectedToInternet, id: request).contains("网络"))
        XCTAssertTrue(message(remote, .timedOut, id: request, zh: false).contains("connection"))
        XCTAssertTrue(message(remote, .badServerResponse, id: request).contains("下载失败"))
        XCTAssertFalse(message(remote, .badServerResponse, id: request).contains("网络"))
        XCTAssertFalse(message(remote, .notConnectedToInternet, id: UUID()).contains("下载"))
        XCTAssertFalse(message(remote, .cancelled, id: request).contains("下载"))
        XCTAssertFalse(message(remote, .cannotOpenFile, id: request).contains("下载"))
        XCTAssertFalse(message(remote, nil, id: request).contains("网络"))
    }

    func testOpenAssetSearchAndOfflineCacheRejectsSubstitution() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = BuildingOpenAssetStore(directory: temp)
        XCTAssertEqual(BuildingOpenAsset.allCases.filter { $0.matches("木桌") }, [.table])
        XCTAssertEqual(BuildingOpenAsset.allCases.filter { $0.matches("BRICK") }, [.brick])
        XCTAssertEqual(BuildingOpenAsset.allCases.filter(\.isModel).count, 20)
        XCTAssertEqual(BuildingOpenAsset.allCases.filter { !$0.isModel }.count, 12)
        XCTAssertEqual(Set(BuildingOpenAsset.allCases.map(\.assetID)).count, 32)
        XCTAssertEqual(Set(BuildingOpenAsset.allCases.map { $0.pin.hash }).count, 32)
        XCTAssertEqual(Set(BuildingOpenAsset.allCases.filter { $0.matches("沙发") }), [.sofa, .chineseSofa])
        for asset in BuildingOpenAsset.allCases {
            XCTAssertEqual(asset.source.host, "dl.polyhaven.org")
            XCTAssertEqual(asset.source.scheme, "https")
            XCTAssertNotNil(BuildingResourceCatalog.openAssetPreview(asset.id))
            let file = temp.appendingPathComponent(asset.pin.hash)
            let bad = Data(repeating: 0, count: asset.pin.size)
            try bad.write(to: file)
            XCTAssertFalse(asset.accepts(bad))
            do {
                _ = try await store.load(asset, offline: true)
                XCTFail("A wrong digest must not admit the cached file")
            } catch let error as CocoaError {
                XCTAssertEqual(error.code, .fileNoSuchFile)
            }
            XCTAssertEqual(try Data(contentsOf: file), bad)
        }
    }

    func testFloorDraftingAndRoomRecordsPublishAndReopenInOneProjectGeneration() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DraftingProject-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let project = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        let session = try await BuildingEditorProjectSession.create(at: project, name: "Drafting joint", assetLibraryDirectory: library)
        do {
            let initial = try await session.recordsSnapshot()
            let room = try await session.createRoomRecord(name: "Living", expectedRevision: initial.project.revision)
            try await session.createInitialRoom(recordsRoomID: room, widthMM: 4000, depthMM: 3200, heightMM: 2700, wallThicknessMM: 200)
            let document = session.nativeDocument
            let currentBuilding = try document.building()
            let building = try XCTUnwrap(currentBuilding), floor = try XCTUnwrap(building.storeys.first?.id)
            let drafting = try CADBuildingDraftingSession(document: document, storeyID: floor)
            let sketch = drafting.sketchID, entity = UUID()
            document.session.perform(AddSketchEntityCommand(sketchID: sketch,
                entity: .line(id: entity, a: SIMD2(500, 600), b: SIMD2(2100, 600))))
            XCTAssertTrue(session.hasUnpublishedChanges)
            try await session.checkpoint()
            let generation = try XCTUnwrap(session.published?.generationID)
            XCTAssertFalse(session.hasUnpublishedChanges)
            XCTAssertTrue(document.viewModel().buildingDraftingOwner === drafting)
            drafting.end()
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: project, assetLibraryDirectory: library)
            do {
                XCTAssertEqual(reopened.published?.generationID, generation)
                let records = try await reopened.recordsSnapshot()
                XCTAssertEqual(records.rooms.map(\.id), [room])
                let resumed = try CADBuildingDraftingSession(document: reopened.nativeDocument, storeyID: floor)
                XCTAssertEqual(resumed.sketchID, sketch)
                XCTAssertEqual(reopened.nativeDocument.viewModel().activeSketch?.entities.map(\.id), [entity])
                XCTAssertEqual(try reopened.nativeDocument.building()?.storeys.first?.id, floor)
                resumed.end(); try await reopened.close()
                if testRun?.failureCount == 0 { try FileManager.default.removeItem(at: root) }
            } catch { try? await reopened.close(discardWorkingCopy: false); throw error }
        } catch { if !session.closed { try? await session.close(discardWorkingCopy: false) }; throw error }
    }
}
#endif

#if os(iOS)
extension BuildingDraftingProjectIntegrationTests {
    func testApartmentOpeningsFurnitureAndDimensionRoundTrip() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Apartment-" + UUID().uuidString)
        let url = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let first = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        let records = try await first.recordsSnapshot()
        let room = try await first.createRoomRecord(name: "Studio", expectedRevision: records.project.revision)
        try await first.createInitialRoom(recordsRoomID: room, widthMM: 4000, depthMM: 3200, heightMM: 2700, wallThicknessMM: 200)
        try await first.checkpoint()
        try await first.close()
        let session = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
        do {
            func model() throws -> CADBuildingDocument { try XCTUnwrap(session.nativeDocument.building()) }
            let original = try model()
            let wall = try XCTUnwrap(original.elements.first { $0.kind == .wall && $0.a == [-100, -100] && $0.b == [4100, -100] })
            let space = try XCTUnwrap(original.elements.first { $0.kind == .space })
            let other = try XCTUnwrap(original.elements.first { $0.kind == .wall && $0.id != wall.id })
            func edit(_ change: BuildingPlanEdit) async throws {
                try await session.applyPlanEdit(change, snapshot: session.wallSnapshot())
            }
            func undo() throws {
                let state = try session.wallSnapshot()
                _ = try session.undoWallChange(expectedChangeCount: state.changeCount, expectedWallRevision: state.wallRevision)
            }
            func redo() throws {
                let state = try session.wallSnapshot()
                _ = try session.redoWallChange(expectedChangeCount: state.changeCount, expectedWallRevision: state.wallRevision)
            }
            let old = try session.wallSnapshot()
            try await edit(.opening(wall.id, id: nil, kind: .door, offset: 300, width: 900, height: 2100, sill: 0))
            let door = try XCTUnwrap(model().elements.first { $0.kind == .door })
            XCTAssertEqual(door.a, [200, -100])
            do {
                try await session.applyPlanEdit(.remove(wall.id, id: door.id), snapshot: old)
                XCTFail("A stale inspector must never overwrite a newer edit")
            } catch BuildingEditorProjectError.staleBuilding {}
            try await edit(.opening(wall.id, id: nil, kind: .window, offset: 1900, width: 1200, height: 1200, sill: 900))
            let window = try XCTUnwrap(model().elements.first { $0.kind == .window })
            try await edit(.opening(wall.id, id: window.id, kind: .window, offset: 2100, width: 1350, height: 1100, sill: 950))
            let geometry = try model()
            XCTAssertFalse(try session.nativeDocument.hasBuildingAssemblyPlacementsForExport())
            let originalScene = session.nativeDocument.viewModel().scene
            let defaults = session.viewportFinishes.decorate(originalScene, model: geometry)
            let doorBody = try XCTUnwrap(defaults.bodies.first { $0.id.raw == door.bodyID }?.material)
            let pane = try XCTUnwrap(defaults.bodies.first { $0.id.raw == window.bodyID }?.material)
            let paint = try XCTUnwrap(defaults.bodies.first { $0.id.raw == wall.bodyID }?.material)
            XCTAssertEqual(pane.opacity, 0.34, accuracy: 0.01)
            XCTAssertGreaterThan(pane.baseColor.z, pane.baseColor.x)
            XCTAssertEqual(paint.roughness, 0.84, accuracy: 0.01)
            XCTAssertTrue(paint.hasAnyMap)
            let coated = try XCTUnwrap(defaults.bodies.first { $0.id.raw == wall.bodyID })
            let plain = try XCTUnwrap(originalScene.bodies.first { $0.id.raw == wall.bodyID })
            XCTAssertEqual(coated.renderMesh.positions, plain.renderMesh.positions)
            XCTAssertEqual(coated.renderMesh.indices, plain.renderMesh.indices)
            let uv = try XCTUnwrap(coated.renderMesh.texcoords)
            XCTAssertEqual(uv.count, coated.renderMesh.positions.count)
            // Side faces, returns and head on a real wall cut twice. Every
            // triangle edge retains physical scale even across a repeat.
            for i in stride(from: 0, to: coated.renderMesh.indices.count, by: 3) {
                for j in 0..<3 {
                    let a = Int(coated.renderMesh.indices[i + j])
                    let b = Int(coated.renderMesh.indices[i + (j + 1) % 3])
                    let edge = coated.renderMesh.positions[b] - coated.renderMesh.positions[a]
                    let texels = uv[b] - uv[a]
                    XCTAssertEqual(sqrt(texels.x * texels.x + texels.y * texels.y) * 1000,
                                   sqrt(edge.x * edge.x + edge.y * edge.y + edge.z * edge.z), accuracy: 0.01)
                }
            }
            // Rotating the scene and the authored centreline together must
            // leave the anchored mapping unchanged on all opening reveals.
            for degrees in [30.0, 90.0, 180.0] {
                let angle = degrees * Double.pi / 180
                var oblique = wall
                func turn(_ point: [Double]) -> [Double] {
                    [cos(angle) * point[0] - sin(angle) * point[1],
                     sin(angle) * point[0] + cos(angle) * point[1]]
                }
                oblique.a = turn(wall.a)
                oblique.b = turn(wall.b)
                var transformed = plain
                let q = simd_quatf(angle: Float(angle), axis: SIMD3<Float>(0,1,0))
                transformed.modelMatrix = simd_float4x4(q) * plain.modelMatrix
                let rotated = try XCTUnwrap(CADBuildingPalette.wallCoordinates(
                    transformed, wall: oblique, repeatMM: .init(repeating: 1000)))
                XCTAssertEqual(rotated.count, uv.count)
                XCTAssertLessThan(zip(rotated, uv).map { simd_distance($0.0, $0.1) }.max() ?? .infinity, 0.00001)
            }
            var missing = session.viewportFinishes
            missing.whiteWallTile = nil
            let fallback = try XCTUnwrap(missing.decorate(originalScene, model: geometry)
                .bodies.first { $0.id.raw == wall.bodyID })
            XCTAssertFalse(try XCTUnwrap(fallback.material).hasAnyMap)
            XCTAssertEqual(fallback.renderMesh, plain.renderMesh)
            XCTAssertGreaterThan(doorBody.baseColor.x, doorBody.baseColor.z)
            XCTAssertEqual(defaults.bodies.count, originalScene.bodies.count + 8)
            let beforeCount = session.nativeDocument.buildingChangeCount
            let sameWindow = BuildingPlanEdit.opening(wall.id, id: window.id, kind: .window,
                                                      offset: 2100, width: 1350, height: 1100, sill: 950)
            try await session.applyPlanEdit(sameWindow, snapshot: session.wallSnapshot(), openingFinish: "graphite")
            XCTAssertEqual(session.nativeDocument.buildingChangeCount, beforeCount)
            XCTAssertEqual(session.viewportFinishes.openings[window.id], .graphite)
            try undo()
            XCTAssertNil(session.viewportFinishes.openings[window.id])
            try redo()
            XCTAssertEqual(session.viewportFinishes.openings[window.id], .graphite)
            try await session.applyPlanEdit(.opening(wall.id, id: door.id, kind: .door,
                offset: 300, width: 900, height: 2100, sill: 0), snapshot: session.wallSnapshot(), openingFinish: "walnut")
            let faceToken = try session.wallSnapshot()
            _ = try await session.applyWallCommand(.setFinish(wallID: wall.id, side: .left, finishID: "wood-oak"),
                expectedChangeCount: faceToken.changeCount, expectedWallRevision: faceToken.wallRevision)
            let finished = session.viewportFinishes.decorate(originalScene, model: geometry)
            let customWall = try XCTUnwrap(finished.bodies.first { $0.id.raw == wall.bodyID })
            XCTAssertTrue(try XCTUnwrap(customWall.material).hasAnyMap)
            XCTAssertFalse(try XCTUnwrap(customWall.faceMaterials.first).material.hasAnyMap)
            var textured = session.viewportFinishes
            textured.leftTiles[wall.id] = try XCTUnwrap(BuildingResourceCatalog.whiteWallTile)
            let side = try XCTUnwrap(textured.decorate(originalScene, model: geometry)
                .bodies.first { $0.id.raw == wall.bodyID }?.faceMaterials.first)
            XCTAssertTrue(side.material.hasAnyMap)
            XCTAssertEqual(side.triangles, try XCTUnwrap(customWall.faceMaterials.first).triangles)
            XCTAssertFalse(try XCTUnwrap(finished.bodies.first { $0.id.raw == wall.bodyID }).faceMaterials.isEmpty)
            let walnut = try XCTUnwrap(finished.bodies.first { $0.id.raw == door.bodyID }?.material)
            XCTAssertLessThan(walnut.baseColor.x, doorBody.baseColor.x)
            var manual = originalScene
            let index = try XCTUnwrap(manual.bodies.firstIndex { $0.id.raw == door.bodyID })
            manual.bodies[index].material = paint
            XCTAssertEqual(session.viewportFinishes.decorate(manual, model: geometry).bodies[index].material, paint)
            XCTAssertEqual(try model(), geometry)
            XCTAssertEqual(session.nativeDocument.viewModel().scene.bodies.count, originalScene.bodies.count)
            let untouched = try session.state.encoded()
            let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: untouched) as? [String:Any])
            XCTAssertNil(payload["floorFinishes"])
            let historic = try BuildingEditorProjectState.decode(untouched, projectID: session.projectID)
            XCTAssertNil(historic.floorFinishes)
            let firstFloorToken = try session.wallSnapshot()
            let countBeforeFloor = session.wallUndoRecords.count
            func setFloor(_ key: String?, element: CADBuildingElement) async throws {
                try await session.applyFloorFinish(key, to: element, mount: session.mountID,
                                                   snapshot: session.wallSnapshot())
            }
            try await setFloor("wood-oak", element: space)
            XCTAssertEqual(session.viewportFinishes.floors[space.id], 0xB58B5A)
            let decorated = session.viewportFinishes.decorate(originalScene, model: geometry)
            XCTAssertEqual(decorated.bodies.count, finished.bodies.count + 1)
            let floor = try XCTUnwrap(decorated.bodies.last)
            XCTAssertEqual(floor.renderMesh.triangleCount, 2)
            XCTAssertEqual(floor.modelMatrix.columns.0.x, 4000, accuracy: 0.01)
            XCTAssertEqual(floor.modelMatrix.columns.2.z, 3200, accuracy: 0.01)
            XCTAssertEqual(floor.modelMatrix.columns.3.z, -1600, accuracy: 0.01)
            XCTAssertEqual(try model(), geometry)
            XCTAssertEqual(session.nativeDocument.buildingChangeCount, beforeCount)
            XCTAssertEqual(session.nativeDocument.viewModel().scene.bodies.count, originalScene.bodies.count)
            try await setFloor("wood-oak", element: space)
            XCTAssertEqual(session.wallUndoRecords.count, countBeforeFloor + 1)
            do {
                try await session.applyFloorFinish(nil, to: space, mount: session.mountID, snapshot: firstFloorToken)
                XCTFail("Stale selection must not remove a newer finish")
            } catch BuildingEditorProjectError.staleBuilding {}
            for (target, key) in [(wall, "wood-oak"), (door, "wood-oak"), (space, "paint-white")] {
                do { try await setFloor(key, element: target); XCTFail("Invalid floor assignment") }
                catch BuildingEditorProjectError.staleBuilding {}
            }
            XCTAssertEqual(session.wallUndoRecords.count, countBeforeFloor + 1)
            try undo()
            XCTAssertTrue(session.viewportFinishes.floors.isEmpty)
            XCTAssertEqual(session.viewportFinishes.openings[door.id], .walnut)
            try redo()
            XCTAssertEqual(session.viewportFinishes.floors[space.id], 0xB58B5A)
            try await setFloor(nil, element: space)
            XCTAssertNil(session.state.floorFinishes)
            try undo()
            XCTAssertEqual(session.viewportFinishes.floors[space.id], 0xB58B5A)
            let before = try model(), token = try session.wallSnapshot()
            let invalid: [BuildingPlanEdit] = [
                .opening(wall.id, id: window.id, kind: .window, offset: 1100, width: 900, height: 1100, sill: 900),
                .opening(wall.id, id: door.id, kind: .door, offset: 0, width: 850, height: 2800, sill: 0),
                .opening(wall.id, id: nil, kind: .door, offset: .nan, width: 850, height: 2000, sill: 0),
                .length(wall.id, 3400), .length(wall.id, .infinity), .remove(other.id, id: window.id)
            ]
            for change in invalid {
                do { try await edit(change); XCTFail("Expected rejection") }
                catch is BuildingPlanEdit.Problem {}
                XCTAssertEqual(try model(), before)
                XCTAssertEqual(try session.wallSnapshot(), token)
            }
            try await edit(.length(wall.id, 4700))
            let after = try model()
            XCTAssertEqual(after.elements.first { $0.id == space.id }?.b, [4500, 3200])
            XCTAssertEqual(after.elements.first { $0.id == door.id }, door)
            XCTAssertEqual(after.elements.first { $0.id == window.id }?.a, [2000, -100])
            let walls = after.elements.filter { $0.kind == .wall }
            XCTAssertEqual(walls.count, 4)
            for point in walls.flatMap({ [$0.a, $0.b] }) {
                XCTAssertEqual(walls.filter { $0.a == point || $0.b == point }.count, 2)
            }
            try undo()
            XCTAssertEqual(try model(), before)
            try redo()
            XCTAssertEqual(try model(), after)
            try await edit(.remove(wall.id, id: window.id))
            XCTAssertFalse(try model().elements.contains { $0.id == window.id })
            XCTAssertNil(session.viewportFinishes.openings[window.id])
            try undo()
            XCTAssertEqual(try model(), after)
            XCTAssertEqual(session.viewportFinishes.openings[window.id], .graphite)
            XCTAssertEqual(Set(session.cad.manifest.building?.rooms.first?.openingIDs ?? []), [door.id, window.id])
            let furniture = try XCTUnwrap(session.furniture)
            session.selectFurnitureRoom(room)
            furniture.importStarter()
            await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
            furniture.fitWidth = true
            furniture.widthText = "0"
            XCTAssertNil(furniture.proposedSize)
            furniture.widthText = "720"
            furniture.xText = "1200"
            furniture.yText = "1500"
            furniture.yawText = "90"
            furniture.anchor = .bottomFrontLeft
            let preview = try XCTUnwrap(furniture.proposedSize)
            furniture.place()
            await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
            let placed = try XCTUnwrap(session.cad.manifest.furniture.first)
            XCTAssertEqual(placed.actualDimensionsMM.widthMM, 720, accuracy: 0.05)
            XCTAssertEqual(placed.actualDimensionsMM.depthMM, preview.depthMM, accuracy: 0.05)
            XCTAssertEqual(placed.placementInput.roomID, space.id)
            XCTAssertEqual(placed.placementInput.pose.yawDegrees, 90)
            XCTAssertEqual(placed.nativeEnvelopeMaximum[0], 1200, accuracy: 0.05)
            XCTAssertEqual(placed.nativeEnvelopeMinimum[2], -2220, accuracy: 0.05)
            try await session.checkpoint()
            let generation = try XCTUnwrap(session.published?.generationID)
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
            do {
                XCTAssertEqual(reopened.published?.generationID, generation)
                XCTAssertEqual(try reopened.nativeDocument.building(), after)
                XCTAssertEqual(reopened.cad.manifest.furniture, [placed])
                XCTAssertEqual(reopened.viewportFinishes.openings[window.id], .graphite)
                XCTAssertEqual(reopened.viewportFinishes.openings[door.id], .walnut)
                XCTAssertEqual(reopened.viewportFinishes.left[wall.id], 0xB58B5A)
                XCTAssertEqual(reopened.viewportFinishes.floors[space.id], 0xB58B5A)
                let resumedScene = reopened.viewportFinishes.decorate(reopened.nativeDocument.viewModel().scene, model: after)
                let resizedFloor = try XCTUnwrap(resumedScene.bodies.first(where: { $0.id == floor.id }))
                XCTAssertEqual(resizedFloor.modelMatrix.columns.0.x, 4500, accuracy: 0.01)
                XCTAssertEqual(resizedFloor.modelMatrix.columns.2.z, 3200, accuracy: 0.01)
                let (pages, report) = try await reopened.exportFloorPlan(storeyID: wall.storeyID, format: .pdf, title: "Studio")
                XCTAssertTrue(report.files.contains { $0.relativePath == "Studio.pdf" && $0.verified })
                let pdf = try Data(contentsOf: pages.appendingPathComponent("Studio.pdf"))
                XCTAssertTrue(pdf.starts(with: Data("%PDF-".utf8)))
                XCTAssertEqual(try reopened.nativeDocument.building(), after)
                XCTAssertEqual(Set(reopened.cad.manifest.building?.rooms.first?.openingIDs ?? []), [door.id, window.id])
                let (dir, receipt) = try await reopened.exportFloorPlan(storeyID: wall.storeyID, format: .dxf, title: "Studio")
                XCTAssertTrue(receipt.files.allSatisfy { $0.verified })
                let schedule = try String(contentsOf: dir.appendingPathComponent("WallFinishes.csv"), encoding: .utf8)
                XCTAssertTrue(schedule.contains(wall.id.uuidString))
                XCTAssertTrue(schedule.contains(",4700,"))
                let dxf = try String(contentsOf: dir.appendingPathComponent("Studio.dxf"), encoding: .utf8)
                XCTAssertTrue(dxf.contains("ENTITIES"))
                XCTAssertTrue(dxf.contains("EOF"))
                try await reopened.close()
                if testRun?.failureCount == 0 { try FileManager.default.removeItem(at: root) }
            } catch { try? await reopened.close(discardWorkingCopy: false); throw error }
        } catch { if !session.closed { try? await session.close(discardWorkingCopy: false) }; throw error }
    }

    func testOnlyAnExplicitFloorCanReceiveAFinish() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Floor-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = try await BuildingEditorProjectSession.create(at: root.appendingPathComponent("Project"),
            name: "Studio", assetLibraryDirectory: root.appendingPathComponent("Library"))
        do {
            var model = CADBuildingDocument(name: "Studio")
            let storey = try XCTUnwrap(model.storeys.first?.id)
            let points = [[0.0,0.0],[4000,0],[4000,3200],[0,3200]]
            for i in points.indices {
                model.elements.append(.init(storeyID: storey, kind: .wall, name: "W\(i)",
                    a: points[i], b: points[(i+1) % points.count]))
            }
            let doc = session.nativeDocument
            _ = try doc.setBuilding(model)
            XCTAssertTrue(CADBuildingPalette.floorSurfaces(in: model).isEmpty)
            let wallsOnly = doc.viewModel().scene
            XCTAssertEqual(session.viewportFinishes.decorate(wallsOnly, model: model).bodies.count, wallsOnly.bodies.count)
            let slab = CADBuildingElement(storeyID: storey, kind: .slab, name: "Deck", a: [3900,3100], b: [100,100],
                                           thicknessMM: 200, baseOffsetMM: -200)
            model.elements.append(slab)
            var mixed = model
            let room = CADBuildingElement(storeyID: storey, kind: .space, name: "Deck", a: [100,100], b: [3900,3100])
            mixed.elements.append(room)
            XCTAssertEqual(CADBuildingPalette.floorSurfaces(in: mixed), [slab])
            let separate = CADBuildingElement(storeyID: storey, kind: .space, name: "Deck",
                                                a: [3900,100], b: [4500,3100])
            mixed.elements.append(separate)
            try mixed.validate()
            XCTAssertEqual(CADBuildingPalette.floorSurfaces(in: mixed), [slab, separate])
            var partial = mixed
            partial.elements[partial.elements.count - 1].a = [3899,100]
            XCTAssertEqual(CADBuildingPalette.floorSurfaces(in: partial), [slab])
            let upstairs = CADBuildingStorey(name: "Upper", elevationMM: 3000)
            mixed.storeys.append(upstairs)
            let upperRoom = CADBuildingElement(storeyID: upstairs.id, kind: .space, name: "Deck",
                                               a: room.a, b: room.b)
            mixed.elements.append(upperRoom)
            try mixed.validate()
            XCTAssertEqual(CADBuildingPalette.floorSurfaces(in: mixed), [slab, separate, upperRoom])
            _ = try doc.setBuilding(model)
            let count = doc.buildingChangeCount
            try await session.applyFloorFinish("tile-porcelain", to: slab, mount: session.mountID,
                                               snapshot: session.wallSnapshot())
            let original = doc.viewModel().scene
            let display = session.viewportFinishes.decorate(original, model: model)
            XCTAssertEqual(display.bodies.count, original.bodies.count)
            let index = try XCTUnwrap(display.bodies.firstIndex { $0.id.raw == slab.bodyID })
            let top = try XCTUnwrap(display.bodies[index].faceMaterials.first)
            XCTAssertFalse(top.triangles.isEmpty)
            XCTAssertLessThan(top.triangles.count, display.bodies[index].renderMesh.triangleCount)
            var manual = original
            manual.bodies[index].material = top.material
            let kept = session.viewportFinishes.decorate(manual, model: model)
            XCTAssertTrue(kept.bodies[index].faceMaterials.isEmpty)
            XCTAssertEqual(doc.buildingChangeCount, count)
            XCTAssertEqual(try doc.building(), model)
            try await session.close(discardWorkingCopy: true)
            if testRun?.failureCount == 0 { try FileManager.default.removeItem(at: root) }
        } catch { try? await session.close(discardWorkingCopy: false); throw error }
    }

    func testPlanFinishFollowsJoinedRunsAndOriginalOpeningOffsets() throws {
        let floor = UUID()
        @MainActor func wall(_ a: [Double], _ b: [Double]) -> CADBuildingElement {
            CADBuildingElement(storeyID: floor, kind: .wall, name: "Wall", a: a, b: b, thicknessMM: 200)
        }
        @MainActor func opening(_ host: CADBuildingElement, _ kind: CADBuildingElement.Kind,
                     _ offset: Double, _ width: Double) throws -> CADBuildingElement {
            let span = try BuildingPlanEdit.span(host, offset: offset, width: width)
            return CADBuildingElement(storeyID: floor, kind: kind, name: "Cut", a: span.0, b: span.1,
                                      heightMM: 1500, hostID: host.id, offsetMM: offset, widthMM: width)
        }
        @MainActor func spans(_ host: CADBuildingElement, _ joints: CADWallJoints,
                              _ cuts: [CADBuildingElement] = [], finished: Bool = true,
                              highlighted: Bool = false) -> [InteriorWallPlanSegment] {
            let row = BuildingWallSnapshot.Wall(id: host.id, name: host.name, storeyID: floor,
                a: host.a, b: host.b, thicknessMM: host.thicknessMM, heightMM: host.heightMM,
                baseOffsetMM: 0, leftFinishID: finished ? "wood-oak" : nil, rightFinishID: nil,
                leftFinishName: nil, rightFinishName: nil, leftFinishColorHex: finished ? "996633" : nil,
                rightFinishColorHex: nil)
            return BuildingWallPlanEditor.finishSpans(row, run: joints.runs[host.id],
                                                       openings: cuts, highlighted: highlighted)
        }
        @MainActor func segment(_ a: [Double], _ b: [Double]) -> InteriorWallPlanSegment {
            .init(a: a, b: b, thicknessMM: 200)
        }
        // Equal height, 200 mm thick. Interior is 4000 by 3000 mm.
        let south = wall([0,0], [4200,0]), east = wall([4200,0], [4200,3200])
        let north = wall([4200,3200], [0,3200]), west = wall([0,3200], [0,0])
        let rectangle = [south, east, north, west]
        let door = try opening(east, .door, 500, 800)
        let window = try opening(east, .window, 1700, 700)
        let reverse = try opening(west, .door, 500, 800)
        let along = try opening(south, .window, 600, 1200)
        let joints = CADWallJoints(rectangle + [window, door, reverse, along])
        let eastSpans = spans(east, joints, [window, door])
        XCTAssertEqual(eastSpans, [segment([4200,100],[4200,500]), segment([4200,1300],[4200,1700]),
                                    segment([4200,2400],[4200,3100])])
        XCTAssertEqual(spans(south, joints, [along]), [segment([-100,0],[600,0]), segment([1800,0],[4300,0])])
        XCTAssertEqual(spans(north, joints), [segment([4300,3200],[-100,3200])])
        let westSpans = spans(west, joints, [reverse])
        XCTAssertEqual(westSpans, [segment([0,3100],[0,2700]), segment([0,1900],[0,100])])
        let first = try XCTUnwrap(westSpans.first)
        XCTAssertEqual(InteriorWallPlanGeometry.offsetSegment(first, by: 135)?.a, [135,3100])
        XCTAssertEqual(InteriorWallPlanGeometry.offsetSegment(first, by: -135)?.a, [-135,3100])
        XCTAssertEqual(reverse.hostID, west.id)
        XCTAssertEqual(reverse.offsetMM, 500)
        XCTAssertTrue(spans(east, joints, [door, window], finished: false).isEmpty)
        XCTAssertEqual(spans(east, joints, [door, window], finished: false, highlighted: true), eastSpans)

        // Touching cuts leave no zero-length dash. An opening
        // spanning the visible run leaves no material on either face.
        let adjacent = try opening(east, .window, 1300, 400)
        XCTAssertEqual(spans(east, CADWallJoints(rectangle + [window,adjacent,door]), [window,adjacent,door]),
                       [segment([4200,100],[4200,500]),segment([4200,2400],[4200,3100])])
        let all = try opening(east, .door, 100, 3000)
        XCTAssertTrue(spans(east, CADWallJoints(rectangle + [all]), [all]).isEmpty)

        let branch = wall([2100,0], [2100,2000])
        let tee = CADWallJoints([south, branch])
        XCTAssertEqual(spans(south, tee), [segment([0,0],[4200,0])])
        XCTAssertEqual(spans(branch, tee), [segment([2100,100],[2100,2000])])
        let back = wall([2100,2000], [2100,0])
        XCTAssertEqual(spans(back, CADWallJoints([south,back])), [segment([2100,2000],[2100,100])])

        // Legacy authored runs and openings that preclude a shortened wall.
        XCTAssertEqual(spans(east, CADWallJoints([]), [door]),
                       [segment([4200,0],[4200,500]),segment([4200,1300],[4200,3200])])
        let near = try opening(east, .door, 20, 500)
        let skipped = CADWallJoints(rectangle + [near])
        XCTAssertNil(skipped.runs[east.id])
        XCTAssertEqual(spans(east, skipped, [near]),
                       [segment([4200,0],[4200,20]),segment([4200,520],[4200,3200])])
        let diagonal = wall([0,0],[2400,1800])
        let cut = try opening(diagonal, .window, 500, 1000)
        XCTAssertEqual(spans(diagonal, CADWallJoints([diagonal,cut]), [cut]),
                       [segment([0,0],[400,300]),segment([1200,900],[2400,1800])])
    }

    func testTeeFinishOcclusionUsesOnlyTheConnectedFace() throws {
        typealias Editor = BuildingWallPlanEditor
        typealias Segment = InteriorWallPlanSegment
        let level = UUID()
        @MainActor func wall(_ a: [Double], _ b: [Double], _ thickness: Double = 200,
                             floor: UUID? = nil, base: Double = 0) -> CADBuildingElement {
            CADBuildingElement(storeyID: floor ?? level, kind: .wall, name: "Wall", a: a, b: b,
                               thicknessMM: thickness, baseOffsetMM: base)
        }
        @MainActor func row(_ w: CADBuildingElement, finished: Bool = true) -> BuildingWallSnapshot.Wall {
            .init(id: w.id, name: w.name, storeyID: w.storeyID, a: w.a, b: w.b,
                  thicknessMM: w.thicknessMM, heightMM: w.heightMM, baseOffsetMM: w.baseOffsetMM,
                  leftFinishID: finished ? "wood-oak" : nil, rightFinishID: finished ? "stone-marble" : nil,
                  leftFinishName: nil, rightFinishName: nil, leftFinishColorHex: finished ? "996633" : nil,
                  rightFinishColorHex: finished ? "DDDDDD" : nil)
        }
        @MainActor func opening(_ w: CADBuildingElement, _ kind: CADBuildingElement.Kind,
                                _ start: Double, _ width: Double) throws -> CADBuildingElement {
            let span = try BuildingPlanEdit.span(w, offset: start, width: width)
            return CADBuildingElement(storeyID: w.storeyID, kind: kind, name: "Cut", a: span.0, b: span.1,
                                      heightMM: 1500, hostID: w.id, offsetMM: start, widthMM: width)
        }
        @MainActor func resolved(_ items: [CADBuildingElement]) -> Editor.TeeFaces {
            let rows = items.filter { $0.kind == .wall }.map { row($0) }
            return Editor.resolvedTeeFaces(rows, joined: CADWallJoints(items), elements: items)
        }
        @MainActor func x(_ start: Double, _ end: Double, _ thickness: Double = 200) -> Segment {
            .init(a: [start,0], b: [end,0], thicknessMM: thickness)
        }

        let host = wall([0,0], [4200,0]), branch = wall([2100,0], [2100,2000])
        let items = [host, branch], visible = [x(0,2000), x(2200,4200)], full = [x(0,4200)]
        let clipped = resolved(items)
        XCTAssertEqual(clipped, resolved([branch, host]))
        XCTAssertNil(clipped[branch.id])
        XCTAssertEqual(clipped[host.id]?[.left], visible)
        XCTAssertNil(clipped[host.id]?[.right])
        XCTAssertEqual(resolved([host, wall(branch.b, branch.a)]), clipped)
        let run = CADWallJoints(items).runs[host.id]
        let selections: [InteriorWallSide?] = [nil, .left, .right]
        for side in selections {
            let spans = Editor.finishSpans(row(host), run: run, openings: [], highlighted: side != nil)
            let faces = Editor.stripeFaces(row(host), spans: spans, clipped: clipped[host.id], active: side)
            XCTAssertEqual(faces.left, visible)
            XCTAssertEqual(faces.right, full)
            XCTAssertEqual(faces.highlight, side == nil ? [] : (side == .left ? visible : full))
            let bare = row(host, finished: false)
            let plain = Editor.stripeFaces(bare, spans: Editor.finishSpans(bare, run: run, openings: [],
                                          highlighted: side != nil), clipped: clipped[host.id], active: side)
            XCTAssertTrue(plain.left.isEmpty && plain.right.isEmpty)
            XCTAssertEqual(plain.highlight, faces.highlight)
        }
        let front = try XCTUnwrap(clipped[host.id]?[.left]?.first)
        XCTAssertEqual(InteriorWallPlanGeometry.offsetSegment(front, by: 135)?.b, [2000,135])
        let back = wall(host.b, host.a)
        let reversed = resolved([branch, back])
        XCTAssertNil(reversed[back.id]?[.left])
        XCTAssertEqual(reversed[back.id]?[.right], [x(4200,2200), x(2000,0)])
        let thick = wall([0,0], [4200,0], 300)
        let thin = wall([1100,0], [1100,2000], 120)
        XCTAssertEqual(resolved([thick, thin])[thick.id]?[.left], [x(0,1040,300), x(1160,4200,300)])
        XCTAssertTrue(resolved([thick, wall(thin.a, [1100,180], 120)]).isEmpty)
        let vertical = wall([0,0], [0,4200]), east = wall([0,1100], [2300,1100], 120)
        XCTAssertEqual(resolved([vertical, east])[vertical.id]?[.right], [
            Segment(a: [0,0], b: [0,1040], thicknessMM: 200), Segment(a: [0,1160], b: [0,4200], thicknessMM: 200)
        ])
        let opposite = wall([3000,0], [3000,-1000])
        let both = resolved([host, opposite, branch])
        XCTAssertEqual(both[host.id]?[.left], visible)
        XCTAssertEqual(both[host.id]?[.right], [x(0,2900), x(3100,4200)])

        let door = try opening(host, .door, 500, 800), window = try opening(host, .window, 2150, 550)
        let cutItems = [window, branch, door, host]
        let common = Editor.finishSpans(row(host), run: CADWallJoints(cutItems).runs[host.id],
                                        openings: [window, door], highlighted: true)
        let cutFaces = Editor.stripeFaces(row(host), spans: common, clipped: resolved(cutItems)[host.id], active: .left)
        XCTAssertEqual(cutFaces.left, [x(0,500), x(1300,2000), x(2700,4200)])
        XCTAssertEqual(cutFaces.right, [x(0,500), x(1300,2150), x(2700,4200)])
        XCTAssertEqual(cutFaces.highlight, cutFaces.left)
        let gap = try opening(branch, .window, 110, 500)
        XCTAssertTrue(resolved(items + [gap]).isEmpty)
        let covered = wall([0,0], [180,0])
        let coveredFace = resolved([covered, wall([90,0], [90,2000])])[covered.id]
        let empty = Editor.stripeFaces(row(covered), spans: [x(0,180)], clipped: coveredFace, active: .left)
        XCTAssertTrue(empty.left.isEmpty && empty.highlight.isEmpty)
        XCTAssertEqual(empty.right, [x(0,180)])

        for other in [wall([2100,110], branch.b), wall(branch.a, [2100,120]),
                      wall(branch.a, branch.b, floor: UUID()), wall(branch.a, branch.b, base: 10),
                      wall(host.b, [4200,2000]), wall(branch.a, [2500,2000])] {
            XCTAssertTrue(resolved([host, other]).isEmpty)
        }
        let legacy = Editor.resolvedTeeFaces([row(host), row(branch)], joined: CADWallJoints([]), elements: items)
        XCTAssertTrue(legacy.isEmpty)
    }

    func testInsideSizeLabelStaysInViewAndAvoidsOccupiedSpace() throws {
        let full = CGRect(x: 0, y: 0, width: 340, height: 225)
        let tag = CGSize(width: 153, height: 24)
        func locate(_ room: CGRect, blocked: [CGRect] = []) -> CGRect? {
            BuildingRoomLabel.frame(size: tag, inside: room, viewport: full.size, avoiding: blocked)
        }
        let room = CGRect(x: 24, y: 24, width: 290, height: 140)
        let center = try XCTUnwrap(locate(room))
        XCTAssertEqual(center.midX, room.midX)
        XCTAssertEqual(center.midY, room.midY)
        let moved = try XCTUnwrap(locate(room, blocked: [center]))
        XCTAssertFalse(moved.intersects(center))
        XCTAssertTrue(room.contains(moved))
        XCTAssertNil(locate(room, blocked: [room]))

        // The same fitted plan as the two-armchair fixture, in screen points.
        let fitted = CGRect(x: 150, y: 94, width: 520, height: 250)
        let walls = [
            CGRect(x: 144, y: 88, width: 532, height: 12),
            CGRect(x: 144, y: 338, width: 532, height: 12),
            CGRect(x: 144, y: 88, width: 12, height: 262),
            CGRect(x: 664, y: 88, width: 12, height: 262)
        ]
        let chairs = [CGRect(x: 389, y: 197, width: 42, height: 44),
                      CGRect(x: 469, y: 197, width: 42, height: 44)]
        let obstacles = walls + chairs
        let placed = try XCTUnwrap(BuildingRoomLabel.frame(size: tag, inside: fitted,
            viewport: CGSize(width: 813, height: 440), avoiding: obstacles))
        XCTAssertTrue(fitted.contains(placed))
        XCTAssertFalse(obstacles.contains { placed.intersects($0) })
        let crowded = CGRect(x: 40, y: 42, width: 212, height: 64)
        XCTAssertNil(locate(crowded, blocked: [CGRect(x: 124, y: 64, width: 44, height: 24)]))
        XCTAssertNil(locate(room.offsetBy(dx: -500, dy: 0)))
        XCTAssertNil(locate(CGRect(x: 100, y: 60, width: 120, height: 50)))
        let panned = try XCTUnwrap(locate(CGRect(x: -400, y: 145, width: 680, height: 310)))
        XCTAssertGreaterThanOrEqual(panned.minX, 8)
        XCTAssertLessThanOrEqual(panned.maxY, full.maxY - 42)
    }

    func testCreateRoomInsideDrawnWallsDoesNotDuplicateShell() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Walls-" + UUID().uuidString)
        let url = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        do {
            func model() throws -> CADBuildingDocument { try XCTUnwrap(session.nativeDocument.building()) }
            func undo() throws {
                let token = try session.wallSnapshot()
                try session.undoWallChange(expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
            }
            let floor = try XCTUnwrap(session.wallSnapshot().storeys.first?.id)
            let points = [[0.0,0.0], [4200,0], [4200,3400], [0,3400]]
            for (i, j) in [(0,1), (3,2), (1,2), (3,0)] {
                let token = try session.wallSnapshot()
                _ = try await session.applyWallCommand(.addWall(storeyID: floor, a: points[i], b: points[j],
                    thicknessMM: 200, heightMM: 2700, name: nil), expectedChangeCount: token.changeCount,
                    expectedWallRevision: token.wallRevision)
            }
            let shell = try model(), wall = try XCTUnwrap(shell.elements.first)
            XCTAssertEqual(shell.elements.count, 4)
            let original = try XCTUnwrap(BuildingRoomOutline(shell, storeyID: floor))
            XCTAssertEqual(original.minimum, [100, 100])
            XCTAssertEqual(original.maximum, [4100, 3300])
            var open = shell
            open.elements[0].b[0] -= 1
            XCTAssertNil(BuildingRoomOutline(open, storeyID: floor))
            open = shell
            open.elements[0].b[1] += 100
            XCTAssertNil(BuildingRoomOutline(open, storeyID: floor))
            open = shell
            open.elements[2].thicknessMM = 100
            XCTAssertNil(BuildingRoomOutline(open, storeyID: floor))
            let upper = CADBuildingStorey(name: shell.storeys[0].name, elevationMM: 3000)
            for kind in [CADBuildingElement.Kind.slab, .space, .wall] {
                var blocked = shell
                blocked.storeys.append(upper)
                var item = CADBuildingElement(storeyID: upper.id, kind: kind, name: "Other", a: [0,0], b: [900,900])
                blocked.elements.append(item)
                XCTAssertEqual(BuildingRoomOutline(blocked, storeyID: floor), original)
                item.storeyID = floor
                blocked.elements[4] = item
                XCTAssertNil(BuildingRoomOutline(blocked, storeyID: floor))
            }
            let stale = try session.wallSnapshot()
            try await session.applyPlanEdit(.opening(wall.id, id: nil, kind: .door, offset: 300, width: 900,
                height: 2100, sill: 0), snapshot: stale)
            let before = try model(), snapshot = try session.wallSnapshot()
            let outline = try XCTUnwrap(BuildingRoomOutline(before, storeyID: floor))
            let door = try XCTUnwrap(before.elements.first { $0.kind == .door })
            XCTAssertEqual(outline.openingIDs, [door.id])
            let count = session.wallUndoRecords.count
            let mount = session.mountID
            for (shape, finish, id, token) in [(original, "wood-oak", mount, stale),
                (original, "wood-oak", mount, snapshot), (outline, "unknown", mount, snapshot),
                (outline, "wood-oak", UUID(), snapshot)] {
                do {
                    try await session.createRoomFromWalls(shape, name: "Studio", finish: finish, mount: id, snapshot: token)
                    XCTFail("Invalid or obsolete previews must not mutate the building")
                } catch BuildingEditorProjectError.staleBuilding {}
                XCTAssertEqual(try model(), before)
                XCTAssertEqual(session.wallUndoRecords.count, count)
            }
            try await session.createRoomFromWalls(outline, name: "Studio", finish: "wood-oak", mount: mount, snapshot: snapshot)
            let after = try model(), room = try XCTUnwrap(after.elements.first { $0.kind == .space })
            XCTAssertEqual(after.elements.filter { $0.kind != .space }, before.elements)
            XCTAssertEqual(after.elements.count, before.elements.count + 1)
            XCTAssertEqual(room.a, outline.minimum)
            XCTAssertEqual(room.b, outline.maximum)
            XCTAssertNil(BuildingRoomOutline(after, storeyID: floor))
            let binding = try XCTUnwrap(session.cad.manifest.building?.rooms.first)
            func sizes(_ building: CADBuildingDocument, _ links: [FloeBuildingCADRoomBinding]) -> [String] {
                BuildingRoomOutline.measured(in: building, rooms: links).map(\.sizeText)
            }
            XCTAssertEqual(sizes(after, [binding, binding]), ["4000 × 3200 mm"])
            XCTAssertEqual(sizes(after, []), [])
            var invalid = binding
            invalid.wallIDs.removeLast()
            XCTAssertEqual(sizes(after, [invalid]), [])
            invalid = binding
            invalid.storeyID = upper.id
            XCTAssertEqual(sizes(after, [invalid]), [])
            var altered = after
            altered.elements[0].b[0] -= 1
            XCTAssertEqual(sizes(altered, [binding]), [])
            altered = after
            let position = try XCTUnwrap(after.elements.firstIndex { $0.id == room.id })
            altered.elements[position].kind = .slab
            XCTAssertEqual(sizes(altered, [binding]), [])
            altered = after
            altered.elements[position].b[1] += 20
            XCTAssertEqual(sizes(altered, [binding]), [])
            XCTAssertEqual(session.wallUndoRecords.count, count + 1)
            XCTAssertEqual(session.state.floorFinishes?[room.id.uuidString], "wood-oak")
            XCTAssertEqual(session.cad.manifest.building?.rooms.first?.wallIDs, outline.wallIDs)
            try undo()
            XCTAssertEqual(try model(), before)
            XCTAssertNil(session.state.floorFinishes?[room.id.uuidString])
            XCTAssertEqual(sizes(try model(), [binding]), [])
            let undone = try session.wallSnapshot()
            try session.redoWallChange(expectedChangeCount: undone.changeCount, expectedWallRevision: undone.wallRevision)
            XCTAssertEqual(try model(), after)
            XCTAssertEqual(session.state.floorFinishes?[room.id.uuidString], "wood-oak")
            let records = try await session.recordsSnapshot()
            let record = try await session.createRoomRecord(name: "Studio", expectedRevision: records.project.revision)
            try await session.linkRoom(recordsRoomID: record, nativeRoomID: room.id)
            do {
                try undo()
                XCTFail("A linked room must remain available to its record")
            } catch BuildingPlanEdit.Problem.linkedRoom {}
            XCTAssertEqual(try model(), after)
            try await session.applyPlanEdit(.length(wall.id, 4700), snapshot: session.wallSnapshot())
            let updated = try model()
            XCTAssertEqual(updated.elements.first { $0.id == room.id }?.b, [4600, 3300])
            XCTAssertEqual(sizes(updated, [binding]), ["4500 × 3200 mm"])
            try undo()
            XCTAssertEqual(sizes(try model(), [binding]), ["4000 × 3200 mm"])
            let resized = try session.wallSnapshot()
            try session.redoWallChange(expectedChangeCount: resized.changeCount, expectedWallRevision: resized.wallRevision)
            XCTAssertEqual(try model(), updated)
            XCTAssertEqual(sizes(try model(), [binding]), ["4500 × 3200 mm"])
            XCTAssertEqual(updated.elements.first { $0.id == door.id }, door)
            try await session.checkpoint()
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
            do {
                XCTAssertEqual(try reopened.nativeDocument.building(), updated)
                XCTAssertEqual(sizes(try XCTUnwrap(reopened.nativeDocument.building()),
                                     reopened.cad.manifest.building?.rooms ?? []), ["4500 × 3200 mm"])
                XCTAssertEqual(reopened.state.floorFinishes?[room.id.uuidString], "wood-oak")
                XCTAssertEqual(reopened.cad.manifest.building?.rooms.first?.openingIDs, [door.id])
                XCTAssertEqual(reopened.state.roomLinks.first?.nativeRoomID, room.id)
                try await reopened.close()
                try FileManager.default.removeItem(at: root)
            } catch { try? await reopened.close(discardWorkingCopy: false); throw error }
        } catch { if !session.closed { try? await session.close(discardWorkingCopy: false) }; throw error }
    }

    func testInsideLengthKeepsRoomFinishesAndOpeningsThroughUndoAndReopen() async throws {
        try await verifyInsideResize(fixB: false)
    }

    func testInsideLengthFixedBThroughUndoAndReopen() async throws {
        try await verifyInsideResize(fixB: true)
    }

    private func verifyInsideResize(fixB: Bool) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Inside-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        let session = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        do {
            @MainActor func model() throws -> CADBuildingDocument { try XCTUnwrap(session.nativeDocument.building()) }
            @MainActor func command(_ change: BuildingWallCommand) async throws {
                let s = try session.wallSnapshot()
                _ = try await session.applyWallCommand(change, expectedChangeCount: s.changeCount,
                                                        expectedWallRevision: s.wallRevision)
            }
            let floor = try XCTUnwrap(session.wallSnapshot().storeys.first?.id)
            let p = [[0.0, 0.0], [4200, 0], [4200, 3400], [0, 3400]]
            for (i, j) in [(0, 1), (1, 2), (2, 3), (3, 0)] {
                try await command(.addWall(storeyID: floor, a: p[i], b: p[j], thicknessMM: 200, heightMM: 2700, name: nil))
            }
            let shell = try model(), wall = try XCTUnwrap(shell.elements.first)
            let end = try XCTUnwrap(shell.elements.first { $0.a == p[1] })
            try await session.applyPlanEdit(.opening(wall.id, id: nil, kind: .door, offset: 300,
                width: 900, height: 2100, sill: 0), snapshot: session.wallSnapshot(), openingFinish: "walnut")
            try await session.applyPlanEdit(.opening(end.id, id: nil, kind: .window, offset: 800,
                width: 1200, height: 1200, sill: 900), snapshot: session.wallSnapshot(), openingFinish: "graphite")
            let loop = try XCTUnwrap(BuildingRoomOutline(try model(), storeyID: floor))
            try await session.createRoomFromWalls(loop, name: "书房", finish: "wood-oak",
                                                   mount: session.mountID, snapshot: session.wallSnapshot())
            try await command(.setFinish(wallID: wall.id, side: .left, finishID: "wallpaper-linen"))
            try await command(.setFinish(wallID: wall.id, side: .right, finishID: "stone-marble"))
            let before = try model(), links = try XCTUnwrap(session.cad.manifest.building?.rooms)
            let room = try XCTUnwrap(links.first)
            let door = try XCTUnwrap(before.elements.first { $0.kind == .door })
            let window = try XCTUnwrap(before.elements.first { $0.kind == .window })
            let span = try XCTUnwrap(BuildingInsideSpan(wall, in: before, rooms: links))
            let count = session.wallUndoRecords.count, token = try session.wallSnapshot()
            @MainActor func check(_ owner: BuildingEditorProjectSession) throws {
                XCTAssertEqual(owner.cad.manifest.building?.rooms, links)
                XCTAssertEqual(owner.state.floorFinishes?[room.roomID.uuidString], "wood-oak")
                XCTAssertEqual(owner.state.openingFinishes[door.id.uuidString], "walnut")
                XCTAssertEqual(owner.state.openingFinishes[window.id.uuidString], "graphite")
                let row = try XCTUnwrap(owner.state.wallFinishes.first { $0.wallID == wall.id })
                XCTAssertEqual(row.left, "wallpaper-linen")
                XCTAssertEqual(row.right, "stone-marble")
                XCTAssertEqual(try owner.nativeDocument.building()?.elements.first { $0.id == room.roomID }?.name, "书房")
            }
            var draft = BuildingPlanLength(wall: wall, span: span)
            XCTAssertTrue(draft.inside)
            XCTAssertEqual(draft.text, "4000")
            XCTAssertEqual(draft.fixedEnd, .start)
            draft.text = "4500"
            if fixB { draft.fixedEnd = .end }
            XCTAssertTrue(draft.select(inside: false))
            XCTAssertEqual(draft.text, "4700")
            XCTAssertTrue(draft.select(inside: true))
            XCTAssertEqual(draft.text, "4500")
            XCTAssertEqual(try model(), before)
            // Leave the opening 50 mm from the centreline end but inside the 100 mm return.
            let invalid = BuildingPlanEdit.insideLength(span, fixB ? 3750 : 1050, fixed: draft.fixedEnd)
            do {
                try await session.applyPlanEdit(invalid, snapshot: token)
                XCTFail("An opening must not disappear into the return wall")
            } catch BuildingPlanEdit.Problem.corner {}
            XCTAssertEqual(session.wallUndoRecords.count, count)
            XCTAssertEqual(try model(), before)
            let panel = BuildingPlanSelection(wall: wall, openings: [door], snapshot: token, selected: nil,
                                              insideSpan: span, mountID: session.mountID, model: before, rooms: links)
            XCTAssertTrue(panel.isCurrent(in: session))
            // Abandon one preview without a submit. Dismissing the sheet itself needs UI coverage.
            let unchangedRedo = session.wallRedoRecords.count
            do {
                var abandoned = draft
                abandoned.text = "4250"
                let alternate = try BuildingWallMotion(abandoned, in: panel.model, rooms: panel.rooms)
                XCTAssertEqual(alternate.distance, 250)
                XCTAssertEqual(alternate.fixedEnd, draft.fixedEnd)
            }
            XCTAssertEqual(draft.text, "4500")
            XCTAssertEqual(try session.wallSnapshot(), token)
            XCTAssertEqual(session.wallUndoRecords.count, count)
            XCTAssertEqual(session.wallRedoRecords.count, unchangedRedo)
            XCTAssertTrue(panel.isCurrent(in: session))
            try check(session)
            let motion = try BuildingWallMotion(draft, in: panel.model, rooms: panel.rooms)
            XCTAssertEqual(motion.distance, 500)
            XCTAssertEqual(motion.side, fixB ? .left : .right)
            XCTAssertEqual(try model(), before)
            XCTAssertEqual(session.wallUndoRecords.count, count)
            let edit = motion.edit
            try await session.applyPlanEdit(edit, snapshot: token)
            let changed = try model()
            XCTAssertFalse(panel.isCurrent(in: session))
            XCTAssertEqual(motion.after, changed.elements.filter { $0.kind == .wall })
            XCTAssertEqual(session.wallUndoRecords.count, count + 1)
            XCTAssertEqual(BuildingRoomOutline.measured(in: changed, rooms: links).map(\.sizeText), ["4500 × 3200 mm"])
            let resized = try XCTUnwrap(changed.elements.first { $0.id == wall.id })
            XCTAssertEqual(resized.a, fixB ? [-500, 0] : [0, 0])
            XCTAssertEqual(resized.b, fixB ? [4200, 0] : [4700, 0])
            var expectedDoor = door
            if fixB { expectedDoor.offsetMM = 800 }
            XCTAssertEqual(changed.elements.first { $0.id == door.id }, expectedDoor)
            let shifted = try XCTUnwrap(changed.elements.first { $0.id == window.id })
            XCTAssertEqual(shifted.hostID, window.hostID)
            XCTAssertEqual(shifted.offsetMM, window.offsetMM)
            XCTAssertEqual(shifted.a, fixB ? [4200, 800] : [4700, 800])
            XCTAssertEqual(shifted.b, fixB ? [4200, 2000] : [4700, 2000])
            try check(session)
            do {
                try await session.applyPlanEdit(edit, snapshot: token)
                XCTFail("A previous selection cannot change the current room")
            } catch BuildingEditorProjectError.staleBuilding {}
            let applied = try session.wallSnapshot()
            try session.undoWallChange(expectedChangeCount: applied.changeCount, expectedWallRevision: applied.wallRevision)
            XCTAssertEqual(try model(), before)
            try check(session)
            let undone = try session.wallSnapshot()
            XCTAssertFalse(panel.isCurrent(in: session))
            XCTAssertNotEqual(token.wallRevision, undone.wallRevision)
            XCTAssertEqual(session.wallRedoRecords.count, 1)
            do {
                try await session.applyPlanEdit(edit, snapshot: token)
                XCTFail("Returning to the same geometry must not revive a stale selection")
            } catch BuildingEditorProjectError.staleBuilding {}
            XCTAssertEqual(try session.wallSnapshot(), undone)
            XCTAssertEqual(try model(), before)
            XCTAssertEqual(session.wallUndoRecords.count, count)
            XCTAssertEqual(session.wallRedoRecords.count, 1)
            try check(session)
            try session.redoWallChange(expectedChangeCount: undone.changeCount, expectedWallRevision: undone.wallRevision)
            XCTAssertEqual(try model(), changed)
            try check(session)
            XCTAssertTrue(session.wallRedoRecords.isEmpty)
            try await session.checkpoint()
            let committed = try session.wallSnapshot()
            let generation = try XCTUnwrap(committed.generationID)
            XCTAssertFalse(generation.isEmpty)
            XCTAssertEqual(committed.recordsProjectID, token.recordsProjectID)
            XCTAssertEqual(try model(), changed)
            try check(session)
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
            do {
                try check(reopened)
                XCTAssertFalse(panel.isCurrent(in: reopened))
                let restored = try reopened.wallSnapshot()
                XCTAssertEqual(restored.recordsProjectID, committed.recordsProjectID)
                XCTAssertEqual(restored.generationID, generation)
                XCTAssertNotEqual(reopened.mountID, panel.mountID)
                let saved = try XCTUnwrap(reopened.nativeDocument.building())
                XCTAssertEqual(saved, changed)
                XCTAssertEqual(motion.after, saved.elements.filter { $0.kind == .wall })
                let restoredWall = try XCTUnwrap(saved.elements.first { $0.id == wall.id })
                let restoredRooms = try XCTUnwrap(reopened.cad.manifest.building?.rooms)
                let restoredSpan = try XCTUnwrap(BuildingInsideSpan(restoredWall, in: saved, rooms: restoredRooms))
                XCTAssertEqual(restoredSpan.roomID, room.roomID)
                XCTAssertEqual(restoredSpan.millimetres, 4500)
                XCTAssertEqual(BuildingPlanLength(wall: restoredWall, span: restoredSpan).text, "4500")
                XCTAssertEqual(BuildingRoomOutline.measured(in: saved, rooms: restoredRooms).map(\.sizeText), ["4500 × 3200 mm"])
                XCTAssertEqual(saved.elements.first { $0.id == door.id }, expectedDoor)
                XCTAssertEqual(saved.elements.first { $0.id == window.id }, shifted)
                try await reopened.close()
                try FileManager.default.removeItem(at: root)
            } catch { try? await reopened.close(discardWorkingCopy: false); throw error }
        } catch { if !session.closed { try? await session.close(discardWorkingCopy: false) }; throw error }
    }

    func testWallClearanceUsesEachFurnitureBodyElevation() throws {
        func check(_ passed: Bool, _ scenario: String, line: UInt = #line) {
            XCTAssertTrue(passed, scenario, line: line)
        }
        var model = CADBuildingDocument(name: "Wall clearance")
        let floor = model.storeys[0].id
        let p = [[0.0, 0], [4200, 0], [4200, 3400], [0, 3400]]
        for (i,j) in [(0,1), (1,2), (2,3), (3,0)] {
            model.elements.append(CADBuildingElement(storeyID: floor, kind: .wall, name: "W\(i)",
                a: p[i], b: p[j], thicknessMM: 200, heightMM: 2700))
        }
        try model.validate()
        let before = model
        func sweep(_ index: Int, _ inside: Double, fixEnd: Bool = false) throws -> BuildingWallSweep {
            let wall = model.elements[index]
            guard let span = BuildingInsideSpan(wall, in: model, rooms: []) else {
                throw BuildingPlanEdit.Problem.stale
            }
            let edit = BuildingPlanEdit.insideLength(span, inside, fixed: fixEnd ? .end : .start)
            let target = try edit.evaluated(in: model, rooms: [])
            guard let result = try BuildingWallSweep(edit, in: model, after: target.elements, rooms: []) else {
                throw BuildingPlanEdit.Problem.stale
            }
            return result
        }
        func box(_ x0: Double, _ x1: Double, _ bottom: Double, _ top: Double) -> [[Double]] {
            var points: [[Double]] = []
            for x in [x0, x1] {
                for y in [bottom, top] {
                    for z in [-2200.0, -1000.0] { points.append([x, y, z]) }
                }
            }
            return points
        }
        let shrink = try sweep(0, 3900), expand = try sweep(0, 4500)
        let support = box(1000, 1800, 0, 720)
        let flush = box(3300, 4100, 2700, 2950)
        let intrusion = box(3300, 4100, 2699, 2950)
        let outside = box(4300, 4800, 0, 720)
        let projected = flush.map { SIMD2($0[0], -$0[2]) }
        // Reproduce the two false positives from using the combined height.
        try check(shrink.effect(of: projected[...], bottom: 0, top: 2950) == .crosses, "combined contact")
        try check(expand.effect(of: projected[...], bottom: 0, top: 2950) == .separates, "combined gap")
        try check(shrink.furniture(support + flush, bodies: 2) == .clear, "touches top")
        try check(expand.furniture(flush + support, bodies: 2) == .clear, "no false gap")
        try check(sweep(2, 3900, fixEnd: true).furniture(flush + support, bodies: 2) == .clear, "reverse")
        try check(shrink.furniture(support + box(3300, 4100, -720, 0), bodies: 2) == .clear, "below")
        let noise = box(3300, 4100, 2700 - 0.0000002, 2950)
        try check(shrink.furniture(noise + support, bodies: 2) == .clear, "height tolerance")
        try check(shrink.furniture(support + intrusion, bodies: 2) == .crosses, "one millimetre")
        try check(expand.furniture(intrusion + support, bodies: 2) == .separates, "real gap")
        try check(shrink.furniture(outside + intrusion, bodies: 2) == .crosses, "crossing after gap")
        try check(expand.furniture(intrusion + outside, bodies: 2) == .crosses, "outside obstruction")
        func rejects(_ corners: [[Double]], _ bodies: Int) throws -> Bool {
            do {
                _ = try shrink.furniture(corners, bodies: bodies)
                return false
            } catch BuildingPlanEdit.Problem.unknownClearance { return true }
        }
        try check(rejects([], 0), "empty")
        try check(rejects(flush, 2), "missing body")
        try check(rejects(Array(flush.dropLast()), 1), "partial body")
        var bad = flush
        bad[7] = [0, 1]
        try check(rejects(support + bad, 2), "invalid point")
        bad[7] = [3300, .nan, -1000]
        try check(rejects(bad, 1), "invalid elevation")
        try check(model == before, "unchanged")
    }

    func testResizingBesideRotatedFurnitureKeepsPoseAndRejectsCrossings() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Clearance-" + UUID().uuidString)
        let url = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let session = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        do {
            let floor = try XCTUnwrap(session.wallSnapshot().storeys.first?.id)
            let p = [[0.0, 0.0], [4200, 0], [4200, 3400], [0, 3400]]
            // Author the bottom wall right-to-left. Fixing B moves the right return.
            for (i, j) in [(1, 0), (1, 2), (2, 3), (3, 0)] {
                let s = try session.wallSnapshot()
                _ = try await session.applyWallCommand(.addWall(storeyID: floor, a: p[i], b: p[j],
                    thicknessMM: 200, heightMM: 2700, name: nil), expectedChangeCount: s.changeCount,
                    expectedWallRevision: s.wallRevision)
            }
            let shell = try XCTUnwrap(session.nativeDocument.building())
            let outline = try XCTUnwrap(BuildingRoomOutline(shell, storeyID: floor))
            try await session.createRoomFromWalls(outline, name: "书房", finish: "wood-oak",
                                                   mount: session.mountID, snapshot: session.wallSnapshot())
            let furniture = try XCTUnwrap(session.furniture)
            furniture.importStarter()
            await furniture.waitForIdle()
            furniture.fitWidth = true
            furniture.widthText = "720"
            furniture.anchor = .bottomFrontLeft
            furniture.xText = "1500"
            furniture.yText = "1000"
            furniture.yawText = "0"
            furniture.place()
            await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
            let item = try XCTUnwrap(session.cad.manifest.furniture.first)
            let right = try XCTUnwrap(shell.elements.first { $0.a == p[1] && $0.b == p[2] })
            let selection = BuildingFurnitureSelection(item: item, number: 1, floor: floor,
                snapshot: try session.wallSnapshot(), mount: session.mountID, preferredWall: right.id)
            try session.applyFurnitureMove(.against(right.id, side: .left, along: 1000, gap: 0, yaw: 30),
                                           selection: selection)
            let manifest = session.cad.manifest
            let chair = try XCTUnwrap(manifest.furniture.first)
            XCTAssertEqual(chair.instanceID, item.instanceID)
            XCTAssertEqual(chair.nativeEnvelopeMaximum[0], 4100, accuracy: 0.05)
            let before = try XCTUnwrap(session.nativeDocument.building())
            let wall = try XCTUnwrap(before.elements.first { $0.a == p[1] && $0.b == p[0] })
            let links = try XCTUnwrap(manifest.building?.rooms)
            let span = try XCTUnwrap(BuildingInsideSpan(wall, in: before, rooms: links))
            let token = try session.wallSnapshot()
            let panel = BuildingPlanSelection(wall: wall, openings: [], snapshot: token, selected: nil,
                                              insideSpan: span, mountID: session.mountID, model: before, rooms: links)
            let undo = session.wallUndoRecords.count, redo = session.wallRedoRecords.count
            var draft = BuildingPlanLength(wall: wall, span: span)
            draft.fixedEnd = .end
            for input in ["3900", "2500"] {
                draft.text = input
                do {
                    _ = try panel.preview(draft, in: session)
                    XCTFail("Preview must reject an intrusion or a complete crossing")
                } catch BuildingPlanEdit.Problem.furnitureClearance {}
                do {
                    try await session.applyPlanEdit(try XCTUnwrap(draft.edit(wallID: wall.id)), snapshot: token)
                    XCTFail("A direct command cannot bypass the preview guard")
                } catch BuildingPlanEdit.Problem.furnitureClearance {}
                XCTAssertEqual(draft.text, input)
                XCTAssertEqual(draft.fixedEnd, .end)
            }
            draft.fixedEnd = .start
            XCTAssertFalse(try panel.preview(draft, in: session).separates)
            draft.fixedEnd = .end
            draft.text = "4500"
            let preview = try panel.preview(draft, in: session)
            XCTAssertTrue(preview.separates)
            XCTAssertEqual(preview.motion.movingWall.id, right.id)
            XCTAssertEqual(preview.motion.distance, 500)
            // Cancelling here discards only the draft. No mutation until Apply.
            XCTAssertEqual(try session.wallSnapshot(), token)
            XCTAssertEqual(session.cad.manifest, manifest)
            XCTAssertEqual(session.wallUndoRecords.count, undo)
            XCTAssertEqual(session.wallRedoRecords.count, redo)
            try await session.applyPlanEdit(preview.motion.edit, snapshot: token)
            XCTAssertEqual(session.wallUndoRecords.count, undo + 1)
            XCTAssertThrowsError(try panel.preview(draft, in: session))
            func check(_ owner: BuildingEditorProjectSession, width: String) throws {
                XCTAssertEqual(owner.cad.manifest.furniture, [chair])
                XCTAssertEqual(owner.cad.manifest.building?.rooms, links)
                XCTAssertEqual(owner.cad.manifest.sheets, manifest.sheets)
                XCTAssertEqual(owner.cad.manifest.cabinets, manifest.cabinets)
                try owner.cad.validateFurnitureBinding(chair)
                let model = try XCTUnwrap(owner.nativeDocument.building())
                XCTAssertEqual(BuildingRoomOutline.measured(in: model, rooms: links).first?.sizeText,
                               width + " × 3200 mm")
            }
            try check(session, width: "4500")
            let applied = try session.wallSnapshot()
            try session.undoWallChange(expectedChangeCount: applied.changeCount, expectedWallRevision: applied.wallRevision)
            try check(session, width: "4000")
            let undone = try session.wallSnapshot()
            try session.redoWallChange(expectedChangeCount: undone.changeCount, expectedWallRevision: undone.wallRevision)
            try check(session, width: "4500")
            try await session.checkpoint()
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
            do {
                try check(reopened, width: "4500")
                try await reopened.close()
                try FileManager.default.removeItem(at: root)
            } catch { try? await reopened.close(discardWorkingCopy: false); throw error }
        } catch { if !session.closed { try? await session.close(discardWorkingCopy: false) }; throw error }
    }

    func testRemoveOnlySecondMultiPartChairWithAuthoredWalls() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Remove-" + UUID().uuidString)
        let url = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        let records = try await first.recordsSnapshot()
        let room = try await first.createRoomRecord(name: "Studio", expectedRevision: records.project.revision)
        try await first.createInitialRoom(recordsRoomID: room, widthMM: 4000, depthMM: 3200, heightMM: 2700, wallThicknessMM: 200)
        let furniture = try XCTUnwrap(first.furniture)
        first.selectFurnitureRoom(room)
        furniture.importStarter()
        await furniture.waitForIdle()
        furniture.fitWidth = true
        furniture.widthText = "720"
        furniture.anchor = .bottomFrontLeft
        furniture.yText = "1500"
        furniture.yawText = "0"
        for x in ["500", "2100"] {
            furniture.xText = x
            furniture.place()
            await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
        }
        let pins = first.state.assetPins, original = first.cad.manifest.furniture
        XCTAssertEqual(pins.count, 1)
        XCTAssertEqual(original.count, 2)
        let one = try XCTUnwrap(original.first), two = try XCTUnwrap(original.last)
        XCTAssertNotEqual(one.instanceID, two.instanceID)
        XCTAssertEqual(one.assetID, two.assetID)
        let initial = try first.wallSnapshot()
        let wall = try XCTUnwrap(initial.walls.first)
        _ = try await first.applyWallCommand(.setFinish(wallID: wall.id, side: .left, finishID: "wood-oak"),
            expectedChangeCount: initial.changeCount, expectedWallRevision: initial.wallRevision)
        let finishes = first.state.wallFinishes
        XCTAssertFalse(finishes.isEmpty)
        let model = try XCTUnwrap(first.cad.building())
        let wallBody = try XCTUnwrap(model.elements.first { $0.id == wall.id }?.bodyID)
        let pin = try XCTUnwrap(pins.first)
        @MainActor func offline(_ owner: BuildingEditorProjectSession) throws -> FurnitureAssetManifest {
            let copy = try FurnitureAssetOfflineCopy(rootURL: owner.workingCopy.assetResourcesDirectoryURL
                .appendingPathComponent(pin.manifestSHA256, isDirectory: true))
            _ = try copy.verify()
            XCTAssertEqual(copy.pin, pin)
            return copy.manifest
        }
        let manifest = try offline(first)
        XCTAssertEqual(manifest.assetID, "floe.starter.absfrm.armchair")
        XCTAssertEqual(manifest.version, "1.9.3")
        XCTAssertEqual(manifest.provenance.license.identifier, "CC0-1.0")
        XCTAssertNotNil(manifest.licenseFile)
        let stale = BuildingFurnitureSelection(item: two, number: 2, floor: wall.storeyID,
            snapshot: try first.wallSnapshot(), mount: first.mountID, preferredWall: wall.id)
        let occupied = Set(one.bodyIDs + one.assemblyInstanceIDs)
        XCTAssertTrue(occupied.isDisjoint(with: two.bodyIDs + two.assemblyInstanceIDs))
        XCTAssertEqual(one.bodyIDs.count, two.bodyIDs.count)
        XCTAssertEqual(two.bodyIDs.count, 4)
        for chair in [one, two] {
            XCTAssertEqual(Set(chair.bodyIDs).count, 4)
            XCTAssertEqual(Set(chair.assemblyInstanceIDs).count, 4)
            XCTAssertEqual(chair.assemblyInstanceIDs.count, 4)
        }
        XCTAssertEqual(two.bodyIDs.count, two.assemblyInstanceIDs.count)
        try await first.checkpoint()

        // Inject an actual reference to the selected mesh in this disposable
        // session only. Never persist this deliberately inconsistent graph.
        let native = first.nativeDocument
        let graph = native.session.document.features
        let node = try XCTUnwrap(graph.nodes.first)
        let part = try XCTUnwrap(two.bodyIDs.last)
        let output = try XCTUnwrap(node.outputBodyIDs.first)
        let saved = native.captureEditCheckpoint()
        do {
            defer { native.restoreEditCheckpoint(saved) }
            var linked = graph
            linked.nodes[0].kind = .boolean(kind: .subtract, target: BodyRef(producer: node.id, bodyID: output),
                tools: [BodyRef(producer: FeatureID(), bodyID: BodyID(raw: part))])
            native.session.perform(SetBuildingFeaturesCommand(before: graph, after: linked))
            let count = native.buildingChangeCount
            XCTAssertTrue(native.session.document.features.nodes[0].consumedBodyIDs.contains(BodyID(raw: part)))
            XCTAssertThrowsError(try first.cad.removeFurniture(two, token: UUID(), expectedChange: count)) { error in
                XCTAssertEqual((error as? CADBuildingError)?.errorDescription,
                               "Cannot isolate this placement from building features.")
            }
            XCTAssertEqual(native.buildingChangeCount, count)
            XCTAssertEqual(first.cad.manifest.furniture, original)
            try first.cad.validateFurnitureBinding(one)
            try first.cad.validateFurnitureBinding(two)
        }
        try await first.close()
        try FileManager.default.removeItem(at: library)
        let p = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
        @MainActor func check(_ owner: BuildingEditorProjectSession, removed: Bool) throws {
            let expected = removed ? [one] : original
            XCTAssertEqual(owner.cad.manifest.furniture, expected)
            XCTAssertEqual(owner.state.native.furniture, expected)
            XCTAssertEqual(owner.state.assetPins, pins)
            XCTAssertEqual(owner.state.wallFinishes, finishes)
            XCTAssertEqual(try owner.cad.building(), model)
            XCTAssertEqual(try offline(owner), manifest)
            try owner.cad.validateFurnitureBinding(one)
            if !removed { try owner.cad.validateFurnitureBinding(two) }
            let doc = owner.nativeDocument.session.document
            XCTAssertEqual(doc.features.nodes.map { $0.id }, graph.nodes.map { $0.id })
            let bodies = Set(doc.bodies.map { $0.id.raw })
            let assembly = try CADAssembly.decode(from: doc.assemblyData)
            let instances = Set(assembly.instances.map { $0.id })
            for chair in expected {
                for (partID, occurrenceID) in zip(chair.bodyIDs, chair.assemblyInstanceIDs) {
                    let occurrence = try XCTUnwrap(assembly.instances.first { $0.id == occurrenceID })
                    XCTAssertEqual(occurrence.bodyID, partID)
                    XCTAssertNil(occurrence.copiedBodyID)
                }
            }
            XCTAssertTrue(Set(one.bodyIDs).isSubset(of: bodies))
            XCTAssertTrue(Set(one.assemblyInstanceIDs).isSubset(of: instances))
            for id in two.bodyIDs { XCTAssertEqual(bodies.contains(id), !removed) }
            for id in two.assemblyInstanceIDs { XCTAssertEqual(instances.contains(id), !removed) }
            XCTAssertTrue(bodies.contains(wallBody))
        }
        // A named view referencing only the last occurrence suffices to veto
        // removal. No body, wall feature, pose or binding changes in this pair.
        let editor = p.nativeDocument
        let pristine = editor.captureEditCheckpoint()
        let originalAssembly = editor.session.document.assemblyData
        let encodedGraph = JSONEncoder()
        encodedGraph.outputFormatting = [.sortedKeys]
        let graphBytes = try encodedGraph.encode(editor.session.document.features)
        do {
            defer { editor.restoreEditCheckpoint(pristine) }
            var assembly = try CADAssembly.decode(from: originalAssembly)
            let occurrence = try XCTUnwrap(two.assemblyInstanceIDs.last)
            assembly.explodedViews.append(CADExplodedView(name: "Referenced", entries: [.init(instanceID: occurrence)]))
            let bytes = try assembly.encoded()
            editor.session.perform(SetAssemblyDataCommand(before: originalAssembly, after: bytes))
            XCTAssertEqual(editor.session.document.assemblyData, bytes)
            let linked = try p.wallSnapshot()
            let protected = BuildingFurnitureSelection(item: two, number: 2, floor: wall.storeyID,
                snapshot: linked, mount: p.mountID, preferredWall: wall.id)
            XCTAssertThrowsError(try p.removeFurniture(selection: protected)) { error in
                XCTAssertEqual((error as? CADBuildingError)?.errorDescription,
                               "This furniture has other assembly references.")
            }
            XCTAssertEqual(try p.wallSnapshot(), linked)
            XCTAssertEqual(editor.session.document.assemblyData, bytes)
            XCTAssertEqual(try encodedGraph.encode(editor.session.document.features), graphBytes)
            try check(p, removed: false)
        }
        XCTAssertEqual(editor.session.document.assemblyData, originalAssembly)
        XCTAssertEqual(try encodedGraph.encode(editor.session.document.features), graphBytes)
        let start = try p.wallSnapshot()
        XCTAssertThrowsError(try p.removeFurniture(selection: stale))
        XCTAssertEqual(try p.wallSnapshot(), start)
        try check(p, removed: false)
        let pick = BuildingFurnitureSelection(item: two, number: 2, floor: wall.storeyID,
            snapshot: start, mount: p.mountID, preferredWall: wall.id)
        try p.removeFurniture(selection: pick)
        try check(p, removed: true)
        let gone = try p.wallSnapshot()
        _ = try p.undoWallChange(expectedChangeCount: gone.changeCount, expectedWallRevision: gone.wallRevision)
        try check(p, removed: false)
        let back = try p.wallSnapshot()
        XCTAssertThrowsError(try p.removeFurniture(selection: pick))
        XCTAssertEqual(try p.wallSnapshot(), back)
        _ = try p.redoWallChange(expectedChangeCount: back.changeCount, expectedWallRevision: back.wallRevision)
        try check(p, removed: true)
        try await p.checkpoint()
        try await p.close()
        let reopened = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
        try check(reopened, removed: true)
        try await reopened.close()
    }

    func testTwoChairsMoveOnceByWallFaceUndoAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Move-" + UUID().uuidString)
        let url = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let first = try await BuildingEditorProjectSession.create(at: url, name: "Studio", assetLibraryDirectory: library)
        let records = try await first.recordsSnapshot()
        let room = try await first.createRoomRecord(name: "Studio", expectedRevision: records.project.revision)
        try await first.createInitialRoom(recordsRoomID: room, widthMM: 4000, depthMM: 3200, heightMM: 2700, wallThicknessMM: 200)
        let furniture = try XCTUnwrap(first.furniture)
        first.selectFurnitureRoom(room)
        furniture.importStarter()
        await furniture.waitForIdle()
        furniture.fitWidth = true
        furniture.widthText = "720"
        furniture.anchor = .bottomFrontLeft
        furniture.yText = "1500"
        furniture.yawText = "0"
        for x in ["500", "2100"] {
            furniture.xText = x
            furniture.place()
            await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
        }
        let pins = first.state.assetPins, original = first.cad.manifest.furniture
        XCTAssertEqual(pins.count, 1)
        XCTAssertEqual(original.count, 2)
        let one = try XCTUnwrap(original.first), two = try XCTUnwrap(original.last)
        XCTAssertNotEqual(one.instanceID, two.instanceID)
        XCTAssertEqual(one.assetID, two.assetID)
        try await first.checkpoint()
        try await first.close()
        try FileManager.default.removeItem(at: library)
        let session = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
        do {
            let initial = try session.wallSnapshot()
            let wall = try XCTUnwrap(initial.walls.first { $0.a == [-100, -100] && $0.b == [4100, -100] })
            let model = try XCTUnwrap(session.nativeDocument.building())
            func item() throws -> BuildingFurnitureSelection {
                let placed = try XCTUnwrap(session.cad.manifest.furniture.last)
                return .init(item: placed, number: 2, floor: wall.storeyID, snapshot: try session.wallSnapshot(),
                             mount: session.mountID, preferredWall: wall.id)
            }
            func assertBound(_ second: FloeBuildingCADFurnitureBinding) throws {
                XCTAssertEqual(session.cad.manifest.furniture, [one, second])
                XCTAssertEqual(session.state.native.furniture, [one, second])
                XCTAssertEqual(session.state.assetPins, pins)
                XCTAssertEqual(second.instanceID, two.instanceID)
                XCTAssertEqual(second.assemblyInstanceIDs, two.assemblyInstanceIDs)
                XCTAssertEqual(second.bodyIDs, two.bodyIDs)
                XCTAssertEqual(second.assetVersion, two.assetVersion)
                XCTAssertEqual(second.sourceSHA256, two.sourceSHA256)
                XCTAssertEqual(second.placementInput.roomID, two.placementInput.roomID)
                XCTAssertNotNil(second.placementInput.roomID)
                XCTAssertEqual(second.placementInput.pose.anchor, .bottomFrontLeft)
                XCTAssertEqual(second.actualDimensionsMM, two.actualDimensionsMM)
                try session.cad.validateFurnitureBinding(one)
                try session.cad.validateFurnitureBinding(second)
                try second.placementPlan.validateDerivedSnapshot(for: second.placementInput)
            }
            try assertBound(two)
            let selected = try item()
            let rect = try XCTUnwrap(BuildingFurnitureFootprint(two))
            let hit = original.filter { BuildingFurnitureFootprint($0)?.contains([rect.center.x, rect.center.y]) == true }
            XCTAssertEqual(hit, [two])
            let invalid: [BuildingFurnitureMove] = [
                .absolute(x: .nan, y: 0, yaw: 0),
                .against(UUID(), side: .left, along: 0, gap: 0, yaw: 0),
                .against(wall.id, side: .left, along: 50, gap: -1, yaw: 0),
                .against(wall.id, side: .left, along: 3400, gap: 0, yaw: 45)
            ]
            for edit in invalid {
                do { try session.applyFurnitureMove(edit, selection: selected); XCTFail("Invalid pose accepted") }
                catch is BuildingFurnitureMove.Problem {}
                try assertBound(two)
                XCTAssertEqual(try session.wallSnapshot(), initial)
                XCTAssertFalse(session.canUndoWallChange)
            }
            do {
                var draft = BuildingFurnitureDraft(selected)
                let saved = try draft.move().resolve(selected)
                try draft.changeReference(to: wall.id, in: selected)
                let oldOffset = draft.along
                try draft.changeReference(to: nil, in: selected)
                draft.x = "2600.25"
                draft.y = "1300.5"
                draft.yaw = "-"
                XCTAssertThrowsError(try draft.changeReference(to: wall.id, in: selected))
                XCTAssertFalse(draft.relative)
                XCTAssertEqual(draft.yaw, "-")
                draft.yaw = "-15"
                let pending = try draft.move().resolve(selected)
                XCTAssertNotEqual(saved, pending)
                try draft.changeReference(to: wall.id, in: selected)
                XCTAssertNotEqual(draft.along, oldOffset)
                let projected = try draft.move().resolve(selected)
                XCTAssertEqual(pending.planXMM, projected.planXMM, accuracy: 1e-7)
                XCTAssertEqual(pending.planYMM, projected.planYMM, accuracy: 1e-7)
                XCTAssertEqual(projected.yawDegrees, -15)
                try draft.changeReference(to: nil, in: selected)
                XCTAssertEqual(try draft.move().resolve(selected), pending)
                try draft.changeReference(to: wall.id, in: selected)
                draft.gap = ""
                XCTAssertThrowsError(try draft.changeReference(to: nil, in: selected))
                XCTAssertTrue(draft.relative)
                XCTAssertEqual(draft.gap, "")
                draft.along = "1800"
                draft.gap = "75"
                draft.yaw = "30"
                let against = try draft.move().resolve(selected)
                let another = try XCTUnwrap(selected.walls.first { $0.id != wall.id })
                try draft.changeReference(to: another.id, in: selected)
                XCTAssertEqual(draft.wallID, another.id)
                try draft.changeReference(to: nil, in: selected)
                XCTAssertEqual(try draft.move().resolve(selected), against)
                try draft.changeReference(to: wall.id, in: selected)
                XCTAssertEqual(try XCTUnwrap(Double(draft.along)), 1800, accuracy: 1e-7)
                XCTAssertEqual(try XCTUnwrap(Double(draft.gap)), 75, accuracy: 1e-7)
                try draft.changeReference(to: nil, in: selected)
                draft.x = "-5000"
                try draft.changeReference(to: wall.id, in: selected)
                XCTAssertThrowsError(try draft.move().resolve(selected))
                try draft.changeReference(to: nil, in: selected)
                XCTAssertEqual(draft.x, "-5000")
                try assertBound(two)
                XCTAssertEqual(try session.wallSnapshot(), initial)
                XCTAssertFalse(session.canUndoWallChange)
            }
            let free = BuildingFurnitureMove.absolute(x: 2600.25, y: 1300.5, yaw: -15)
            #if DEBUG
            do {
                enum Injected: Error { case afterWrite }
                let prior = FloeBuildingCADSession.testMutationFailure
                defer { FloeBuildingCADSession.testMutationFailure = prior }
                FloeBuildingCADSession.testMutationFailure = { if $0 == "furniture.afterReposition" { throw Injected.afterWrite } }
                do { try session.applyFurnitureMove(free, selection: selected); XCTFail("Failed native edit retained") }
                catch Injected.afterWrite {}
                try assertBound(two)
                XCTAssertFalse(session.canUndoWallChange)
            }
            #endif
            let stale = try item()
            let beforeApplying = session.wallUndoRecords.count
            try session.applyFurnitureMove(free, selection: stale)
            XCTAssertEqual(session.wallUndoRecords.count, beforeApplying + 1)
            let positioned = try item().item
            XCTAssertEqual(positioned.placementInput.pose.planXMM, 2600.25)
            XCTAssertEqual(positioned.placementInput.pose.planYMM, 1300.5)
            XCTAssertEqual(positioned.placementInput.pose.yawDegrees, -15)
            try assertBound(positioned)
            do { try session.applyFurnitureMove(free, selection: stale); XCTFail("Stale write") }
            catch BuildingEditorProjectError.staleBuilding {}
            let count = session.wallUndoRecords.count
            try session.applyFurnitureMove(free, selection: item())
            XCTAssertEqual(session.wallUndoRecords.count, count)
            let against = BuildingFurnitureMove.against(wall.id, side: .left, along: 1800, gap: 75, yaw: 30)
            try session.applyFurnitureMove(against, selection: item())
            XCTAssertEqual(session.wallUndoRecords.count, count + 1)
            let moved = try item().item
            XCTAssertEqual(moved.nativeEnvelopeMinimum[0], 1700, accuracy: 0.05)
            XCTAssertEqual(-moved.nativeEnvelopeMaximum[2], 75, accuracy: 0.05)
            XCTAssertEqual(moved.placementInput.pose.yawDegrees, 30)
            try assertBound(moved)
            let footprint = try XCTUnwrap(BuildingFurnitureFootprint(moved))
            let corner = footprint.center + footprint.right * (footprint.halfWidth - 2) + footprint.up * (footprint.halfDepth - 2)
            XCTAssertTrue(footprint.contains([corner.x, corner.y]))
            XCTAssertFalse(footprint.contains([1700, 75]))
            let right = try BuildingFurnitureMove.against(wall.id, side: .right, along: 0, gap: 10, yaw: 90).resolve(item())
            let other = try moved.repositioned(x: right.planXMM, y: right.planYMM, yaw: right.yawDegrees)
            XCTAssertEqual(-other.nativeEnvelopeMinimum[2], -210, accuracy: 0.05)
            let token = try session.wallSnapshot()
            _ = try session.undoWallChange(expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
            try assertBound(positioned)
            let restored = try session.wallSnapshot()
            _ = try session.redoWallChange(expectedChangeCount: restored.changeCount, expectedWallRevision: restored.wallRevision)
            try assertBound(moved)
            session.nativeDocument.undo()
            _ = try session.wallSnapshot()
            try assertBound(positioned)
            session.nativeDocument.redo()
            _ = try session.wallSnapshot()
            try assertBound(moved)
            try await session.applyPlanEdit(.length(wall.id, 4700), snapshot: session.wallSnapshot())
            try assertBound(moved)
            let length = try session.wallSnapshot()
            _ = try session.undoWallChange(expectedChangeCount: length.changeCount, expectedWallRevision: length.wallRevision)
            XCTAssertEqual(try session.nativeDocument.building(), model)
            try assertBound(moved)
            try await session.checkpoint()
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: library)
            do {
                XCTAssertEqual(reopened.cad.manifest.furniture, [one, moved])
                XCTAssertEqual(reopened.state.assetPins, pins)
                try reopened.cad.validateFurnitureBinding(one)
                try reopened.cad.validateFurnitureBinding(moved)
                let generation = reopened.published?.generationID
                XCTAssertTrue(try reopened.nativeDocument.hasBuildingAssemblyPlacementsForExport())
                for format in [BuildingInterchangeFormat.dxf, .pdf] {
                    do {
                        _ = try await reopened.exportFloorPlan(storeyID: nil, format: format, title: "All")
                        XCTFail("Whole-project export must refuse separate assembly placements")
                    } catch CADBuildingError.invalid(let reason) {
                        XCTAssertTrue(reason.contains("separate assembly placements"))
                    }
                    XCTAssertEqual(reopened.published?.generationID, generation)
                }
                let (pages, report) = try await reopened.exportFloorPlan(storeyID: wall.storeyID, format: .pdf, title: "Room")
                XCTAssertTrue(report.files.contains { $0.relativePath == "Room.pdf" && $0.verified })
                let pdf = try Data(contentsOf: pages.appendingPathComponent("Room.pdf"))
                XCTAssertTrue(pdf.starts(with: Data("%PDF-".utf8)))
                let (dir, receipt) = try await reopened.exportFloorPlan(storeyID: wall.storeyID, format: .dxf, title: "Studio")
                XCTAssertFalse(receipt.files.isEmpty)
                XCTAssertTrue(receipt.files.allSatisfy { $0.verified })
                let dxf = try String(contentsOf: dir.appendingPathComponent("Studio.dxf"), encoding: .utf8)
                XCTAssertTrue(dxf.contains("ENTITIES") && dxf.contains("EOF"))
                XCTAssertEqual(reopened.cad.manifest.furniture, [one, moved])
                try await reopened.close()
                if testRun?.failureCount == 0 { try FileManager.default.removeItem(at: root) }
            } catch { try? await reopened.close(discardWorkingCopy: false); throw error }
        } catch { if !session.closed { try? await session.close(discardWorkingCopy: false) }; throw error }
    }
}
#endif
