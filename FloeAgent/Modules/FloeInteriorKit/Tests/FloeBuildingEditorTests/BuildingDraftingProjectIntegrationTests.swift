// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import XCTest
import simd
import FloeBuildingAssets
import FloeInteriorCore
import FloeBuildingResources
@testable import FloeCAD
@testable import FloeBuildingEditor
@testable import FloeBuildingCAD

@MainActor
final class BuildingDraftingProjectIntegrationTests: XCTestCase {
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

    func testTenBuiltInModelsSurviveLibraryRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let libraryRoot = root.appendingPathComponent("Library")
        let library = FurnitureAssetLibrary(rootURL: libraryRoot)
        let items = BuildingEssential.allCases.map(BuildingPlanItem.basic)
            + BuildingLocalModel.all.map(BuildingPlanItem.fixture)
        XCTAssertEqual(items.count, 10)
        XCTAssertEqual(Set(items.map { $0.key.assetID }).count, 10)
        for item in items {
            let bundle: FurnitureAssetBundle
            switch item {
            case .basic(let entry): bundle = try await entry.open(in: library)
            case .fixture(let entry): bundle = try await entry.open(in: library)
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
            let size = try FurniturePlacementPlanner.make(input).dimensionsMM
            XCTAssertEqual(size.widthMM, item.dimensions.x, accuracy: 0.1)
            XCTAssertEqual(size.depthMM, item.dimensions.y, accuracy: 0.1)
            XCTAssertEqual(size.heightMM, item.dimensions.z, accuracy: 0.1)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: libraryRoot.path))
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
