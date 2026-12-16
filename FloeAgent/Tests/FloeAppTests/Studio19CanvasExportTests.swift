// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreGraphics
import ImageIO
import Testing
import PencilKit
import FloeCanvasCore
@testable import FloeApp

@MainActor @Suite("Canvas scoped file delivery", .serialized)
struct Studio19CanvasExportTests {
    private func fixture() -> CanvasSnapshot {
        func node(_ title: String, _ x: Double, _ width: Double) -> CanvasNodeSnapshot {
            .init(content: .text(title), frame: .init(center: .init(x: x, y: 0), size: .init(width: width, height: 80)))
        }
        let a = node("Welcome", -90, 100), b = node("Guide", 90, 100), c = node("Private", 5500, 180)
        let region = CanvasRegionRecord(name: "Lobby", frame: .init(center: .zero, size: .init(width: 400, height: 240)), isCollapsed: true)
        let map = CanvasPageSnapshot(name: "Lobby overview", nodes: [a, b, c], connections: [
            .init(sourceNodeID: a.id, destinationNodeID: b.id),
            .init(sourceNodeID: b.id, destinationNodeID: c.id)
        ], strokes: [
            .init(points: [.init(x: -70, y: 60), .init(x: 70, y: 60)]),
            .init(points: [.zero, .init(x: 9000, y: 9000)])
        ], regions: [region])
        let intro = CanvasPageSnapshot(name: "Start", nodes: [node("Overview", 0, 180)])
        let end = CanvasPageSnapshot(name: "End", nodes: [node("Contact", 0, 320)])
        return CanvasSnapshot(name: "Visitor guide", pages: [intro, map, end], selectedPageID: map.id, revision: 17)
    }

    private func folder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    @Test func multipagePDFUsesDocumentOrderAndCanBeReopened() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = fixture()
        let plan = CanvasSectionExport(id: source.id, revision: source.revision, format: .pdf,
                                       scope: .pages([source.pages[2].id, source.pages[0].id]))
        let result = try await plan.deliver(source, root: root) {}
        #expect(result.pageCount == 2)
        let file = try Data(contentsOf: result.file)
        #expect(file.count == result.bytes)
        let provider = try #require(CGDataProvider(data: file as CFData))
        let pdf = try #require(CGPDFDocument(provider))
        #expect(pdf.numberOfPages == 2)
        let first = try #require(pdf.page(at: 1))
        let last = try #require(pdf.page(at: 2))
        #expect(first.getBoxRect(.mediaBox).width == CGFloat(180 + 64))
        #expect(last.getBoxRect(.mediaBox).width == CGFloat(320 + 64))
    }

    @Test func selectedObjectPNGDoesNotIncludeWholePageInkOrOtherLabels() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = fixture(), page = source.pages[1]
        let plan = CanvasSectionExport(id: source.id, revision: source.revision, format: .png,
                                       scope: .selection(page: page.id, nodes: [page.nodes[0].id]))
        let exported = try #require(try plan.projection(source).selectedPage)
        #expect(exported.nodes == [page.nodes[0]])
        #expect(exported.regions.isEmpty && exported.connections.isEmpty && exported.strokes.isEmpty)
        let receipt = try await plan.deliver(source, root: root) {}
        let image = try #require(CGImageSourceCreateWithURL(receipt.file as CFURL, nil))
        let bitmap = try #require(CGImageSourceCreateImageAtIndex(image, 0, nil))
        #expect(bitmap.width == 2 * (100 + 64))
        #expect(bitmap.height == 2 * (80 + 64))
    }

    @Test func regionIncludesOnlyInternalConnectionsAndContainedInk() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = fixture(), page = source.pages[1]
        let plan = CanvasSectionExport(id: source.id, revision: source.revision, format: .pdf,
                                       scope: .region(page: page.id, id: page.regions[0].id))
        let projected = try #require(try plan.projection(source).selectedPage)
        #expect(projected.nodes == Array(page.nodes.prefix(2)))
        #expect(projected.connections == [page.connections[0]])
        #expect(projected.strokes == [page.strokes[0]])
        let result = try await plan.deliver(source, root: root) {}
        let bytes = try Data(contentsOf: result.file)
        try CanvasSectionExport.verify(bytes, format: .pdf, count: 1)
        #expect(throws: CanvasSectionExport.Failure.unreadable) {
            try CanvasSectionExport.verify(bytes, format: .pdf, count: 2)
        }
        #expect(throws: CanvasSectionExport.Failure.unreadable) {
            try CanvasSectionExport.verify(bytes, format: .png, count: 1)
        }
    }

    @Test func staleOrInvalidRangeNeverFallsBackToAllPages() throws {
        let source = fixture(), page = source.pages[1]
        let invalid: [CanvasSectionExport.Scope] = [
            .selection(page: page.id, nodes: [page.nodes[0].id, UUID()]),
            .region(page: page.id, id: UUID()), .pages([page.id, UUID()])
        ]
        for scope in invalid {
            let plan = CanvasSectionExport(id: source.id, revision: source.revision, format: .pdf, scope: scope)
            #expect(throws: CanvasSectionExport.Failure.changed) { try plan.projection(source) }
        }
        let png = CanvasSectionExport(id: source.id, revision: source.revision, format: .png,
                                      scope: .pages(Set(source.pages.map(\.id))))
        #expect(throws: CanvasSectionExport.Failure.singlePage) { try png.projection(source) }
        var newer = source
        newer.revision += 1
        let changed = newer
        #expect(throws: CanvasSectionExport.Failure.changed) { try png.projection(changed) }
    }

    @Test func regionFiltersPencilInkWithoutChangingTheOriginal() throws {
        func stroke(_ offset: CGFloat) -> PKStroke {
            let points = (0..<4).map { index in
                PKStrokePoint(location: CGPoint(x: offset + CGFloat(index) * 5, y: 50),
                              timeOffset: Double(index) / 60, size: CGSize(width: 3, height: 3),
                              opacity: 1, force: 0.5, azimuth: 0, altitude: .pi / 2)
            }
            return PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date()))
        }
        var source = fixture()
        let ink = PKDrawing(strokes: [stroke(0), stroke(800)])
        source.pages[1].pencilDrawingData = ink.dataRepresentation()
        let page = source.pages[1]
        let plan = CanvasSectionExport(id: source.id, revision: source.revision, format: .pdf,
                                       scope: .region(page: page.id, id: page.regions[0].id))
        let projected = try plan.projection(source)
        let bytes = try #require(projected.selectedPage?.pencilDrawingData)
        let drawing = try PKDrawing(data: bytes)
        #expect(drawing.strokes.count == 1)
        #expect(drawing.bounds.maxX < 100)
        #expect(source.pages[1].pencilDrawingData == page.pencilDrawingData)
    }

    @Test func editDuringDeliveryRemovesOnlyRejectedExport() async throws {
        let root = try folder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = fixture()
        let plan = CanvasSectionExport(id: source.id, revision: source.revision, format: .pdf,
                                       scope: .pages([source.pages[0].id]))
        let first = try await plan.deliver(source, root: root) {}
        let saved = try Data(contentsOf: first.file)
        var checks = 0
        do {
            _ = try await plan.deliver(source, root: root) {
                checks += 1
                if checks == 2 { throw CanvasSectionExport.Failure.changed }
            }
            Issue.record("An out-of-date export was accepted")
        } catch CanvasSectionExport.Failure.changed {}
        #expect(checks == 2)
        #expect(try Data(contentsOf: first.file) == saved)
        let folders = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Exports").path)
        #expect(folders == [first.file.deletingLastPathComponent().lastPathComponent])
    }
}
#endif
