// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import XCTest
import simd
import FloeBuildingAssets
import FloeBuildingResources
@testable import FloeCAD
@testable import FloeBuildingEditor
@testable import FloeBuildingCAD

@MainActor
final class BuildingDraftingProjectIntegrationTests: XCTestCase {
    func testOpenAssetSearchAndOfflineCacheRejectsSubstitution() async throws {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: temp) }
        let store = BuildingOpenAssetStore(directory: temp)
        XCTAssertEqual(BuildingOpenAsset.allCases.filter { $0.matches("木桌") }, [.table])
        XCTAssertEqual(BuildingOpenAsset.allCases.filter { $0.matches("BRICK") }, [.brick])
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
