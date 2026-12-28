// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import XCTest
import FloeCAD
import FloeInteriorCore
@testable import FloeBuildingCAD

@MainActor final class CabinetRoomFrameTests: XCTestCase {
    func testLocalOriginLegacyAndPanelIdentityOnRotationFailureAndDrawing() async throws {
        let (cad, root) = try await FloeBuildingCADTestSupport.makeSession("room-frame")
        defer { cad.close(); try? FileManager.default.removeItem(at: root) }
        let recipe = InteriorResearchSamples.cabinet()
        let legacy = try await cad.createCabinet(recipe)
        let data = try JSONEncoder().encode(legacy)
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(row["placement"])
        let decoded = try JSONDecoder().decode(FloeBuildingCADCabinetBinding.self, from: data)
        XCTAssertEqual(decoded.schemaVersion, 1)
        try cad.validateCabinetBinding(decoded)
        let pose = FloeBuildingCADCabinetPlacement(storeyID: UUID(), roomID: UUID(), floorMM: 3000,
            xMM: 2000, yMM: 1500, liftMM: 50, yawDegrees: 90)
        let placed = try await cad.updateCabinet(recipe: recipe, binding: decoded, placement: pose).cabinet
        XCTAssertEqual(placed.panelBindings, legacy.panelBindings)
        XCTAssertEqual(placed.placement, pose)
        XCTAssertEqual(placed.schemaVersion, 2)
        XCTAssertThrowsError(try cad.validateCabinetBinding(legacy))
        let all = try placed.roomCorners().flatMap { $0 }
        XCTAssertEqual(try XCTUnwrap(all.map { $0[0] }.min()), 1700, accuracy: 0.01)
        // Doors project 20 mm beyond the carcass towards positive plan X.
        XCTAssertEqual(try XCTUnwrap(all.map { $0[0] }.max()), 2320, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(all.map { $0[1] }.min()), 3050, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(all.map { $0[1] }.max()), 5450, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(all.map { -$0[2] }.min()), 300, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(all.map { -$0[2] }.max()), 2700, accuracy: 0.01)
        let sheet = try await cad.makeCombinationSheet(cabinet: placed)
        XCTAssertEqual(sheet.documentScope, "verified-snapshot")
        let local = try XCTUnwrap(sheet.snapshotCabinetBinding)
        XCTAssertNil(local.placement)
        XCTAssertEqual(local.panelBindings, placed.panelBindings)
        let drawing = try await cad.openSheetSnapshot(sheet)
        defer { drawing.close() }
        let payload = FloeBuildingCADTestSupport.pageGeometry(drawing, pageID: sheet.pageID)
        XCTAssertEqual(payload["projectionComplete"] as? Bool, true)
        XCTAssertEqual(payload["outputBlocked"] as? Bool, false)
        XCTAssertEqual(FloeBuildingCADTestSupport.fingerprintInstanceIDs(payload), Set(placed.panelBindings.map(\.instanceID)))
        XCTAssertTrue(FloeBuildingCADTestSupport.hasValue(FloeBuildingCADTestSupport.autoValues(payload), 620))
        try cad.validateCabinetBinding(placed)
        #if DEBUG
        let before = cad.manifest
        FloeBuildingCADSession.testMutationFailure = { name in
            if name == "cabinet.update.afterPanels" { throw FloeBuildingCADError.invalidInput("after frame") }
        }
        defer { FloeBuildingCADSession.testMutationFailure = nil }
        var bigger = recipe
        bigger.widthMM += 40
        do {
            _ = try await cad.updateCabinet(recipe: bigger, binding: placed)
            XCTFail("Partial panel resize accepted")
        } catch FloeBuildingCADError.invalidInput(let reason) { XCTAssertEqual(reason, "after frame") }
        XCTAssertEqual(cad.manifest, before)
        try cad.validateCabinetBinding(placed)
        #endif
    }
}
#endif
