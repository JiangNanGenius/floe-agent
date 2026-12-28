// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import XCTest
import FloeBuildingRecords
import FloeInteriorCore
import FloeBuildingAssets
@testable import FloeCAD
@testable import FloeBuildingEditor

@MainActor
final class BuildingCeilingPlacementTests: XCTestCase {
    typealias Item = BuildingFurnitureCollection.Item

    private func model(_ id: String) throws -> Item {
        try XCTUnwrap(BuildingFurnitureCollection.bundled?.items.first { $0.id == id })
    }

    // Same 4000 x 3000 split as the editor's checkSharedCeiling fixture.
    // Keep the numeric test independent of model downloads or CAD imports.
    private func rooms(_ drop: Double, elevation: Double = 0) -> CADBuildingDocument {
        var document = CADBuildingDocument(name: "Split")
        let floor = CADBuildingStorey(name: "Floor", elevationMM: elevation, heightMM: 3000)
        var left = CADBuildingElement(storeyID: floor.id, kind: .space, name: "Left",
            a: [0,0], b: [1940,3000], heightMM: 2800)
        left.followsStoreyHeight = true
        var right = CADBuildingElement(storeyID: floor.id, kind: .space, name: "Right",
            a: [2060,0], b: [4000,3000], heightMM: 2600)
        right.ceilingDropMM = drop == 0 ? nil : drop
        document.storeys = [floor]
        document.elements = [left,right]
        return document
    }

    private func draft(_ item: Item, in document: CADBuildingDocument) -> PlanDrop {
        let level = document.storeys[0]
        let floor = BuildingWallSnapshot.Storey(id: level.id, name: level.name,
            elevationMM: level.elevationMM, heightMM: level.heightMM)
        let snapshot = BuildingWallSnapshot(recordsProjectID: ProjectID(), generationID: nil,
            recordsRevision: 0, changeCount: 0, wallRevision: 0, storeys: [floor], walls: [], finishCatalog: [])
        return PlanDrop(item: .collection(item), mount: UUID(), snapshot: snapshot, floor: floor,
                        room: nil, yaw: 0, height: item.elevation, followsCeiling: item.mountsOnCeiling)
    }

    func testOnlyReviewedCeilingModelsFollowTheRoom() throws {
        let all = try XCTUnwrap(BuildingFurnitureCollection.bundled).items
        XCTAssertEqual(Set(all.filter(\.mountsOnCeiling).map(\.id)), ["s213", "b92"])
        let document = rooms(100)
        for id in ["b121", "b155", "b137", "s8", "s48", "s166"] {
            let item = try model(id)
            let initial = draft(item, in: document)
            XCTAssertFalse(initial.followsCeiling)
            XCTAssertEqual(initial.resolved(at: [950,1500], in: BuildingCeilingPlacement(document)).height, item.elevation)
        }
    }

    func testBothLiftsUseNetCeilingAndExistingCollisionBoundary() throws {
        for (id, at2500, at2600, at3000) in [("s213",2446.0,2546.0,2946.0), ("b92",2108.0,2208.0,2608.0)] {
            let item = try model(id)
            for (down, x, expected) in [(100.0,3000.0,at2500), (0.0,3000.0,at2600), (100.0,950.0,at3000)] {
                let document = rooms(down, elevation: 3200)
                let original = draft(item, in: document)
                let xy = [x,1500]
                let resolved = original.resolved(at: xy, in: BuildingCeilingPlacement(document))
                XCTAssertEqual(resolved.height, expected)
                XCTAssertTrue(resolved.fits)
                XCTAssertEqual(original.height, item.elevation)
                let policy = try BuildingRoomPolicy(floor: original.floor.id, snapshot: original.snapshot,
                    building: document, furniture: [], rooms: [], joint: CADWallJoints([]))
                let bottom = original.floor.elevationMM + resolved.height
                XCTAssertNoThrow(try policy.preview(original.item, center: xy, yaw: 0, bottom: bottom))
                XCTAssertThrowsError(try policy.preview(original.item, center: xy, yaw: 0, bottom: bottom + 1)) {
                    XCTAssertEqual($0 as? BuildingRoomTopology.Issue, .contents)
                }
            }
        }
    }

    func testManualLiftBeatsRoomChangeEvenWhenEqualToTheOriginalDefault() throws {
        let document = rooms(100), layout = BuildingCeilingPlacement(document)
        var fan = draft(try model("b92"), in: document)
        let left = [950.0,1500], right = [3000.0,1500]
        XCTAssertEqual(fan.resolved(at: left, in: layout).height, 2608)
        XCTAssertEqual(fan.resolved(at: right, in: layout).height, 2108)
        XCTAssertEqual(fan.resolved(at: [2000,1500], in: layout).height, fan.height)
        XCTAssertEqual(fan.resolved(at: [950,1500], in: nil).height, fan.height)
        fan.editLift("2108")
        fan.yaw = 90
        XCTAssertFalse(fan.followsCeiling)
        XCTAssertEqual(fan.resolved(at: left, in: layout).height, 2108)
        fan.editLift("2000,125")
        XCTAssertEqual(fan.resolved(at: right, in: layout).height, 2000.125)
        fan.editLift("")
        XCTAssertFalse(fan.resolved(at: right, in: layout).fits)
    }

    func testPanelAnchorsAndRoomIdentityUseActualSizeOnTheSpecifiedLevel() throws {
        var document = rooms(100, elevation: 3200)
        let floor = document.storeys[0], right = document.elements[1].id
        let size = SIMD3<Double>(600,500,200)
        var pose = FurniturePose(planXMM: 3000, planYMM: 1500, floorElevationMM: 3200,
                                 elevationAboveFloorMM: 0, yawDegrees: 90, anchor: .geometricCenter)
        let layout = BuildingCeilingPlacement(document)
        XCTAssertEqual(layout.lift(floorID: nil, roomID: right, pose: pose, size: size), 2400)
        pose.anchor = .bottomCenter
        XCTAssertEqual(layout.lift(floorID: nil, roomID: nil, pose: pose, size: size), 2300)
        XCTAssertNil(layout.lift(floorID: nil, roomID: document.elements[0].id, pose: pose, size: size))
        pose.anchor = .bottomFrontLeft
        pose.planXMM = 2500 // At 90° the full depth points left to x = 2000.
        XCTAssertNil(layout.lift(floorID: floor.id, roomID: right, pose: pose, size: size))
        pose.planXMM = 2800
        XCTAssertEqual(layout.lift(floorID: floor.id, roomID: right, pose: pose, size: size), 2300)
        document.storeys.append(CADBuildingStorey(name: "Other", elevationMM: 3200))
        let ambiguous = BuildingCeilingPlacement(document)
        XCTAssertNil(ambiguous.lift(floorID: nil, roomID: nil, pose: pose, size: size))
        XCTAssertEqual(ambiguous.lift(floorID: nil, roomID: right, pose: pose, size: size), 2300)
        pose.floorElevationMM = 0
        XCTAssertNil(layout.lift(floorID: floor.id, roomID: right, pose: pose, size: size))
    }
}
#endif
