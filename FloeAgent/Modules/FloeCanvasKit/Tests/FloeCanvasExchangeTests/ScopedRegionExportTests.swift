// SPDX-License-Identifier: MPL-2.0
import XCTest
import CoreGraphics
import ImageIO
import PencilKit
import FloeCanvasCore
@testable import FloeCanvasExchange

@MainActor final class ScopedRegionExportTests: XCTestCase {
    private func fixture() -> (CanvasSnapshot, CanvasRegionRecord) {
        let inside = CanvasNodeSnapshot(title: "内部", content: .text("内部卡片"),
            frame: .init(center: .zero, size: .init(width: 120, height: 60)))
        let boundary = CanvasNodeSnapshot(title: "边界", content: .text("边界卡片"),
            frame: .init(center: .init(x: 200, y: 100), size: .init(width: 80, height: 40)))
        let outside = CanvasNodeSnapshot(title: "远处私密", content: .text("不应导出"),
            frame: .init(center: .init(x: 9000, y: 9000), size: .init(width: 300, height: 200)))
        let region = CanvasRegionRecord(name: "局部", frame: .init(center: .zero, size: .init(width: 400, height: 200)))
        func stroke(_ x: CGFloat) -> PKStroke {
            let points = (0..<3).map { i in
                PKStrokePoint(location: CGPoint(x: x + CGFloat(i) * 10, y: 20), timeOffset: Double(i) / 60,
                              size: CGSize(width: 2, height: 2), opacity: 1, force: 0.5, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))
        }
        let ink = PKDrawing(strokes: [stroke(0), stroke(8000)])
        let page = CanvasPageSnapshot(name: "页一", nodes: [inside, boundary, outside],
            connections: [.init(sourceNodeID: inside.id, destinationNodeID: outside.id)],
            strokes: [
                .init(points: [.init(x: 10, y: 10), .init(x: 60, y: 10)]),
                .init(points: [.init(x: 8000, y: 8000), .init(x: 8100, y: 8100)])
            ],
            regions: [region], pencilDrawingData: ink.dataRepresentation())
        let other = CanvasPageSnapshot(name: "页二", nodes: [CanvasNodeSnapshot(content: .text("第二页"),
            frame: .init(center: .zero, size: .init(width: 100, height: 50)))])
        return (CanvasSnapshot(name: "区域导出", pages: [page, other], selectedPageID: page.id, revision: 4), region)
    }

    func testRegionExportClipsOutsideInkAndKeepsBoundaryNodes() async throws {
        let (source, region) = fixture()
        let page = source.pages[0]
        let layout = try CanvasPageRenderer.layout(page: page, snapshot: source, scope: .region(region.id), regionPresentation: .expandedContents)
        XCTAssertEqual(layout.placements.map(\.node.id), [page.nodes[0].id, page.nodes[1].id])
        XCTAssertTrue(layout.connections.isEmpty)
        XCTAssertLessThan(layout.bounds.maxX, 500)
        XCTAssertLessThan(layout.bounds.maxY, 500)
        XCTAssertGreaterThan(layout.bounds.minX, -500)
        XCTAssertGreaterThan(layout.bounds.minY, -500)
        XCTAssertEqual(CanvasScopedInk.strokes(page.strokes, intersecting: layout.inkClip).count, 1)
        if let filtered = CanvasScopedInk.pencilData(page.pencilDrawingData, intersecting: layout.inkClip) {
            XCTAssertEqual(try PKDrawing(data: filtered).strokes.count, 1)
        }
        for format in [CanvasRegionExport.Format.pdf, .png, .svg] {
            let plan = CanvasRegionExport.region(canvasID: source.id, revision: source.revision, pageID: page.id,
                                                 regionID: region.id, format: format)
            let output = try await plan.render(snapshot: source)
            try CanvasRegionExport.verify(output.primary.data, format: format)
            if format == .png, let imageSource = CGImageSourceCreateWithData(output.primary.data as CFData, nil),
               let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) {
                XCTAssertLessThan(image.width, 1200)
                XCTAssertLessThan(image.height, 800)
            }
        }
    }

    func testScopedExportRejectsStaleRevisionMissingPageAndMissingSelection() async throws {
        let (source, region) = fixture()
        var newer = source
        newer.revision += 1
        let stale = CanvasRegionExport.region(canvasID: source.id, revision: source.revision, pageID: source.pages[0].id,
                                              regionID: region.id, format: .pdf)
        await XCTAssertThrowsErrorAsync(try await stale.render(snapshot: newer)) { error in
            XCTAssertEqual(error as? CanvasRegionExport.Failure, .changed)
        }
        let noPage = CanvasRegionExport(canvasID: source.id, revision: source.revision, pageID: UUID(),
                                        scope: .region(region.id), format: .pdf)
        await XCTAssertThrowsErrorAsync(try await noPage.render(snapshot: source))
        let staleNodes = CanvasRegionExport(canvasID: source.id, revision: source.revision, pageID: source.pages[0].id,
                                            scope: .selection([UUID()]), format: .svg)
        await XCTAssertThrowsErrorAsync(try await staleNodes.render(snapshot: source))
        await XCTAssertThrowsErrorAsync(try await CanvasExchange.export(source, format: .pdf, options: .init(scope: .region(region.id))))
    }

    private func XCTAssertThrowsErrorAsync<T>(_ expression: @autoclosure () async throws -> T,
                                              _ handler: (Error) -> Void = { _ in },
                                              file: StaticString = #filePath, line: UInt = #line) async {
        do {
            _ = try await expression()
            XCTFail("Expected error", file: file, line: line)
        } catch {
            handler(error)
        }
    }
}
