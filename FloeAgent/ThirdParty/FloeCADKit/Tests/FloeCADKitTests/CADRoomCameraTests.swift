// SPDX-License-Identifier: MPL-2.0
import XCTest
import simd
@testable import FloeCAD

final class CADRoomCameraTests: XCTestCase {
    typealias Pose = CADRoomCameraPose

    func testTrueTopFramesPortraitAndLandscapeAndPicksFromAbove() throws {
        let room = try XCTUnwrap(Pose.Box([0, 0, -3000], [8200, 3000, 0]))
        for size in [CGSize(width: 320, height: 640), CGSize(width: 1024, height: 560)] {
            let aspect = Float(size.width / size.height)
            var pose = Pose.plan(room, aspect: aspect)
            XCTAssertEqual(pose.camera.projection, .orthographic)
            let transform = pose.camera.viewProjection(aspect: aspect)
            for corner in [room.low, room.high] {
                let clip = transform * SIMD4(corner, 1)
                XCTAssertLessThan(abs(clip.x), clip.w)
                XCTAssertLessThan(abs(clip.y), clip.w)
                XCTAssertTrue((0...clip.w).contains(clip.z))
            }
            let ray = pose.camera.ray(through: CGPoint(x: size.width / 2, y: size.height / 2), viewportSize: size)
            XCTAssertEqual(ray.direction.y, -1, accuracy: 0.0001)
            let distance = try XCTUnwrap(ray.intersect(planePoint: .zero, planeNormal: [0,1,0]))
            XCTAssertLessThan(simd_distance(ray.point(at: distance), [4100,0,-1500]), 0.1)
            pose.drag(CGSize(width: 20, height: 5), viewport: size)
            XCTAssertEqual(pose.camera.upVector, [0,1,0])
            XCTAssertNotEqual(pose.camera.projection, .orthographic)
            XCTAssertTrue(pose.camera.viewMatrix.determinant.isFinite)
        }
    }

    func testIndoorViewUsesSelectedRoomAndKeepsEyeFixedWhenTurning() throws {
        let left = try XCTUnwrap(Pose.Box([0,3000,-4000], [4000,6000,0]))
        let right = try XCTUnwrap(Pose.Box([4200,3000,-4000], [8200,5500,0]))
        let furniture = try XCTUnwrap(Pose.Box([5400,3000,-3050], [7000,3900,-950]))
        var pose = try XCTUnwrap(Pose.interior(rooms: [left,right], aim: left.center, subject: furniture, obstacles: [furniture]))
        XCTAssertTrue(pose.lookingAround)
        let eye = pose.camera.position
        XCTAssertEqual(eye.y, 4500, accuracy: 0.01)
        XCTAssertTrue(right.includes(eye))
        XCTAssertEqual(pose.camera.target, furniture.center)
        pose.drag(CGSize(width: 100, height: -60), viewport: CGSize(width: 600, height: 480))
        XCTAssertLessThan(simd_distance(pose.camera.position, eye), 0.005)
        XCTAssertNotEqual(pose.camera.target, furniture.center)
        let other = try XCTUnwrap(Pose.interior(rooms: [right], aim: right.center, subject: furniture,
                                               obstacles: [try XCTUnwrap(Pose.Box(eye, eye))]))
        XCTAssertGreaterThan(simd_distance(eye, other.camera.position), 100)
    }

    func testLowCeilingAndNoSafeObservationPoint() throws {
        let low = try XCTUnwrap(Pose.Box([0,3000,-4000], [4000,4300,0]))
        let pose = try XCTUnwrap(Pose.interior(rooms: [low], aim: .zero, subject: nil, obstacles: []))
        XCTAssertEqual(pose.camera.position.y, 3988, accuracy: 0.01)
        XCTAssertNil(Pose.interior(rooms: [], aim: .zero, subject: nil, obstacles: []))
        XCTAssertNil(Pose.interior(rooms: [low], aim: .zero, subject: nil, obstacles: [low]))
        XCTAssertNil(Pose.Box([0,0,.nan], [1,1,1]))
        XCTAssertNil(Pose.Box([1,0,0], .zero))
    }

    func testFitPreservesOriginalPanoramaAndInterruptedDragCannotFinish() throws {
        let room = try XCTUnwrap(Pose.Box([0,0,-4000], [4000,3000,0]))
        var original = TurntableCamera()
        original.elevation = .pi * 0.38
        original.fit(boundsMin: room.low, boundsMax: room.high, aspect: 0.5)
        XCTAssertEqual(Pose.framed(room, aspect: 0.5).camera, original)
        XCTAssertNotEqual(Pose.framed(room, aspect: 0.5, elevation: .pi/4).camera, original)
        var contact = CADRoomContact()
        contact.begin(generation: 7, revision: 9)
        XCTAssertEqual(contact.update(generation: 7, revision: 9, distance: 50, ending: false), .preview)
        contact.cancel()
        XCTAssertEqual(contact.update(generation: 7, revision: 9, distance: 60, ending: true), .none)
    }

    #if os(iOS)
    @MainActor func testCameraOnlyKeepsSelectionButRevokesCopyPlacementAndOverviewSelection() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let doc = try await FloeCADDocument.create(at: folder.appendingPathComponent("Room.floecad"), name: "Room")
        defer { doc.close() }
        let selection = UUID(), floor = UUID(), controls = CADRoomCameraControls()
        let count = doc.buildingChangeCount
        func view(locked: Bool, overview: Bool) -> CADBuildingRoomViewport {
            CADBuildingRoomViewport(document: doc, generation: count, revision: 0, palette: .init(),
                                    items: [], selected: selection, reset: 0, wallMode: .hidden, ceilingMode: .hidden,
                                    acceptsTouches: true, copyFloor: 3000, copyTarget: [800,900],
                                    scope: overview ? .overview : .editing(floor), camera: controls,
                                    cameraOnly: locked) { _ in XCTFail("Unexpected edit"); return nil }
        }
        let locked = view(locked: true, overview: false)
        XCTAssertTrue(locked.cameraOnly)
        XCTAssertEqual(locked.selected, selection)
        XCTAssertNil(locked.copyTarget)
        XCTAssertNil(locked.copyFloor)
        let overview = view(locked: false, overview: true)
        XCTAssertTrue(overview.cameraOnly)
        XCTAssertNil(overview.selected)
        XCTAssertNil(overview.copyFloor)
        let editing = view(locked: false, overview: false)
        XCTAssertFalse(editing.cameraOnly)
        XCTAssertEqual(editing.copyFloor, 3000)
        XCTAssertEqual(editing.copyTarget, [800,900])
        XCTAssertNil(controls.change(.top, in: .editing(floor), generation: count, revision: 0))
        XCTAssertEqual(doc.buildingChangeCount, count)
    }

    @MainActor func testFrameUsesEveryOwnedOccurrenceAndSkipsTemplateCopyAndOtherFloor() throws {
        let floor = UUID(), selected = UUID(), duplicate = UUID(), upper = UUID()
        let source = (0..<4).map { _ in UUID() }, instance = (0..<4).map { _ in UUID() }
        let links = Dictionary(uniqueKeysWithValues: zip(instance, source))
        func item(_ id: UUID, _ range: Range<Int>, _ storey: UUID) -> CADRoomItem {
            CADRoomItem(id: id, sources: Array(source[range]), occurrences: Array(instance[range]),
                        selectable: true, storeyID: storey)
        }
        func part(_ id: UUID, _ x: Float, template: Bool = false) -> BodyDrawable {
            var matrix = matrix_identity_float4x4
            matrix.columns.3 = [x, 0, -500, 1]
            return BodyDrawable(id: BodyID(raw: id), renderMesh: CADBuildingPalette.block, edges: nil,
                                meshRevision: 1, modelMatrix: matrix, baseColor: [1,1,1,1],
                                assemblyInstanceID: template ? nil : id)
        }
        var raw = ViewportScene()
        raw.bodies = [part(instance[0], 1000), part(instance[1], 1800), part(instance[2], 5000),
                      part(instance[3], 9000), part(source[0], 0, template: true)]
        let items = [item(selected, 0..<2, floor), item(duplicate, 2..<3, floor), item(upper, 3..<4, UUID())]
        let layer = CADRoomLayer(raw, liveSources: links, items: items, editingStorey: floor)
        let bounds = try XCTUnwrap(layer.bounds(of: selected))
        XCTAssertLessThan(bounds.low.x, 1010)
        XCTAssertGreaterThan(bounds.low.x, 990)
        XCTAssertGreaterThan(bounds.high.x, 1790)
        XCTAssertLessThan(bounds.high.x, 1810)
        XCTAssertNil(layer.bounds(of: upper))
        XCTAssertNil(layer.bounds(of: source[0]))
        XCTAssertLessThan(try XCTUnwrap(layer.bounds()).high.x, 5010)
        XCTAssertGreaterThan(try XCTUnwrap(layer.bounds(of: duplicate)).low.x, 4990)
        XCTAssertEqual(layer.indoorObstacles().count, 3)
        XCTAssertEqual(raw.bodies.count, 5)
    }
    #endif
}
