// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import XCTest
import FloeCore
import FloeCanvasCore
@testable import FloeApp

@MainActor final class Studio19CanvasNavigationTests: XCTestCase {
    func testCrossPageSearchFitAndNoFallbackToDeletedSelection() throws {
        let near = FloeCore.CanvasNode(kind: .stickyNote, title: "任务", position: .init(x: 0, y: 0),
                                       size: .init(width: 200, height: 150))
        let far = FloeCore.CanvasNode(kind: .card, text: "交付复核 #ABC", position: .init(x: 6300, y: -1850),
                                      size: .init(width: 500, height: 160), rotation: 90)
        let a = FloeCore.CanvasDocument(name: "草稿", nodes: [near])
        let b = FloeCore.CanvasDocument(name: "复核清单", nodes: [far])
        let project = FloeCore.CanvasProject(id: UUID(), name: "发布看板", documents: [a,b], selectedDocumentID: a.id)
        let found = BoardSearch.matches(project, term: "复核", limit: 4)
        XCTAssertEqual(found.map(\.pageID), [b.id, b.id])
        XCTAssertEqual(found.last?.nodes, [far.id])
        XCTAssertEqual(BoardSearch.matches(project, term: "abc", limit: 1).first?.pageID, b.id)
        XCTAssertEqual(BoardSearch.matches(project, term: "复核", limit: 1).count, 1)
        let size = CGSize(width: 390, height: 750)
        XCTAssertNil(BoardDestination.fit(a, ids: [far.id], size: size))
        let target = try XCTUnwrap(BoardDestination.fit(b, ids: [far.id, near.id], size: size))
        XCTAssertEqual(target.selection, [far.id])
        XCTAssertEqual(target.center.x, 6300, accuracy: 0.01)
        XCTAssertEqual(target.scale, (750.0 - 188) / 500, accuracy: 0.001)
    }

    func testMediaIndexDeduplicatesAcrossPagesAndExposesConflicts() throws {
        let id = UUID()
        var card = FloeCore.CanvasNode(kind: .card, title: "参考图", position: .init(x: 0, y: 0),
                                       size: .init(width: 200, height: 150))
        card.asset = .init(id: id, contentHash: "first")
        let first = FloeCore.CanvasDocument(name: "封面", nodes: [card])
        card.id = UUID()
        card.asset?.contentHash = "second"
        let last = FloeCore.CanvasDocument(name: "附录", nodes: [card])
        let project = FloeCore.CanvasProject(id: UUID(), name: "产品", documents: [first, last], selectedDocumentID: first.id)
        let rows = BoardMedia.index(project: project, usages: [])
        XCTAssertEqual(rows.count, 1)
        XCTAssertTrue(try XCTUnwrap(rows.first).conflicting)
        XCTAssertEqual(rows.first?.sites.map(\.page), [first.id, last.id])
    }

    func testSceneOrderPreservesIdentityAndRejectsStaleAndBoundaryMoves() throws {
        let a = CanvasSceneRecord(name: "背景", focusedNodeIDs: [UUID()], order: 6)
        let b = CanvasSceneRecord(name: "方案", focusedRegionIDs: [UUID()], order: 6)
        let moved = try XCTUnwrap(BoardSceneStop.reordered([a, b], scene: b, offset: -1))
        XCTAssertEqual(moved.map(\.order), [0, 1])
        XCTAssertEqual(moved.map(\.id), [b.id, a.id])
        XCTAssertEqual(moved[0].focusedRegionIDs, b.focusedRegionIDs)
        XCTAssertEqual(moved[1].focusedNodeIDs, a.focusedNodeIDs)
        XCTAssertNil(BoardSceneStop.reordered(moved, scene: a, offset: -1))
        XCTAssertNil(BoardSceneStop.reordered(moved, scene: moved[1], offset: 1))
    }

    func testSavedSceneRestoresWorldCenterAcrossRotationAndWindowResize() throws {
        let id = UUID()
        let target = BoardDestination(pageID: id, size: CGSize(width: 1000, height: 740),
                                      pan: CGSize(width: -425, height: 350), scale: 1.25, selection: [])
        let bookmark = CanvasSceneRecord(name: "交付", viewportCenter: .init(x: target.center.x, y: target.center.y),
                                         viewportScale: target.scale)
        let decoded = try JSONDecoder().decode(CanvasSceneRecord.self, from: JSONEncoder().encode(bookmark))
        let stop = BoardSceneStop(decoded, pageID: id)
        XCTAssertEqual(stop.destination, target)
        for size in [CGSize(width: 740, height: 1000), CGSize(width: 375, height: 800)] {
            let fitted = try XCTUnwrap(stop.destination.transform(in: size))
            let recovered = BoardDestination(pageID: id, size: size, pan: fitted.pan, scale: fitted.scale, selection: [])
            XCTAssertEqual(recovered.center.x, 740, accuracy: 0.001)
            XCTAssertEqual(recovered.center.y, 16, accuracy: 0.001)
        }
        XCTAssertNil(stop.destination.transform(in: .zero))
    }
}
#endif
