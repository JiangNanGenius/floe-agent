// SPDX-License-Identifier: MPL-2.0
import XCTest
import ImageIO
@testable import FloeBuildingEditor

final class BuildingPlanUnderlayTests: XCTestCase {
    func raster() throws -> Data {
        let bitmap = try XCTUnwrap(CGContext(data: nil, width: 200, height: 100, bitsPerComponent: 8,
            bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 200, height: 100))
        let data = NSMutableData()
        let writer = try XCTUnwrap(CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(writer, try XCTUnwrap(bitmap.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(writer))
        return data as Data
    }

    func testKnownSpanAndAnchor() throws {
        var p = try BuildingPlanUnderlay.decode(raster(), page: 2).0
        p.distanceMM = 6000
        p.origin = CGPoint(x: 100, y: -500)
        XCTAssertTrue(p.isValid)
        XCTAssertEqual(p.width, 10000, accuracy: 0.001)
        XCTAssertEqual(p.corners[0][0], -1900, accuracy: 0.001)
        XCTAssertEqual(p.corners[0][1], 2000, accuracy: 0.001)
        XCTAssertEqual(p.corners[1][1], -3000, accuracy: 0.001)
        p.b = CGPoint(x: 0.2, y: 1)
        p.distanceMM = 2500
        XCTAssertEqual(p.width, 10000, accuracy: 0.001)
        p.b = CGPoint(x: 0.5, y: 0.9)
        XCTAssertEqual(p.width, 2500 / hypot(0.3, 0.2), accuracy: 0.001)
        XCTAssertEqual(try JSONDecoder().decode(BuildingPlanUnderlay.self, from: JSONEncoder().encode(p)), p)
    }

    func testInvalidCalibration() throws {
        var p = try BuildingPlanUnderlay.decode(raster(), page: 1).0
        XCTAssertFalse(p.isValid)
        p.distanceMM = 2500
        p.b = p.a
        XCTAssertFalse(p.isValid)
        p.b = CGPoint(x: 1.1, y: 0.7)
        XCTAssertFalse(p.isValid)
        p.b = CGPoint(x: 1, y: 0.7)
        p.origin.x = .infinity
        XCTAssertFalse(p.isValid)
        p.origin = .zero
        p.opacity = .nan
        XCTAssertFalse(p.isValid)
        XCTAssertThrowsError(try BuildingPlanUnderlay.decode(Data("wrong".utf8), page: 1))
        XCTAssertThrowsError(try BuildingPlanUnderlay.decode(raster(), page: 0))
    }

    func testIndependentPageAndTamper() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bytes = try raster()
        var p = try BuildingPlanUnderlay.decode(bytes, page: 3).0
        p.distanceMM = 3000
        XCTAssertEqual(try p.load(at: dir, inserting: bytes).width, 200)
        XCTAssertEqual(try p.load(at: dir).height, 100)
        let file = dir.appendingPathComponent(p.file)
        XCTAssertThrowsError(try BuildingPlanUnderlay.read(file, limit: bytes.count - 1))
        try (bytes + Data([1])).write(to: file)
        XCTAssertThrowsError(try p.load(at: dir, inserting: bytes))
        XCTAssertEqual(try Data(contentsOf: file), bytes + Data([1]))
        let other = dir.appendingPathComponent("other")
        try bytes.write(to: other)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: other)
        XCTAssertThrowsError(try p.load(at: dir))
    }

    #if os(iOS)
    @MainActor func testFloorSaveReopenAndRemove() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let dir = root.appendingPathComponent("Project"), library = root.appendingPathComponent("Library")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let one = try await BuildingEditorProjectSession.create(at: dir, name: "Trace", assetLibraryDirectory: library)
        let snapshot = try one.wallSnapshot(), floor = try XCTUnwrap(snapshot.storeys.first?.id)
        let data = try raster()
        var p = try BuildingPlanUnderlay.decode(data, page: 2).0
        p.distanceMM = 3000
        try await one.setPlanUnderlay(p, bytes: data, for: floor, mount: one.mountID, snapshot: snapshot, previous: nil)
        do {
            try await one.setPlanUnderlay(nil, bytes: nil, for: floor, mount: one.mountID, snapshot: snapshot, previous: nil)
            XCTFail("A stale sheet must not remove the new page")
        } catch BuildingEditorProjectError.staleBuilding {}
        try await one.checkpoint()
        try await one.close()
        let two = try await BuildingEditorProjectSession.open(at: dir, assetLibraryDirectory: library)
        let saved = try two.wallSnapshot()
        XCTAssertEqual(saved.storeys.first?.id, floor)
        XCTAssertEqual(two.state.planUnderlays?[floor.uuidString], p)
        XCTAssertEqual(try p.load(at: two.workingCopy.assetResourcesDirectoryURL).width, 200)
        try await two.setPlanUnderlay(nil, bytes: nil, for: floor, mount: two.mountID, snapshot: saved, previous: p)
        try await two.checkpoint()
        let generation = try XCTUnwrap(two.published)
        XCTAssertFalse(FileManager.default.fileExists(atPath: generation.assetResourcesDirectoryURL.appendingPathComponent(p.file).path))
        try await two.close()
        try FileManager.default.removeItem(at: root)
    }
    #endif
}
