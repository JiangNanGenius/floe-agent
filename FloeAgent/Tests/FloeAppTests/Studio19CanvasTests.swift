// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import XCTest
import CoreGraphics
import ImageIO
import FloeDiagramCore
import FloeDiagramLayout
import FloeDiagramIntegration
import FloeCanvasCore
import FloeCanvasIntegration
import FloeCanvasExchange
import FloeLaTeXCore
import FloeLaTeXEngine

/// Behavioral closure for diagram arrangement/attachment checks, Canvas
/// cross-page locator/region export, and LaTeX preflight/source jumps/build
/// freshness. Every suite edits a non-empty on-disk project and reopens it.
@MainActor final class Studio19CanvasTests: XCTestCase {
    private func temporaryRoot(_ label: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(label)-\(UUID().uuidString)")
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testDiagramNonemptyArrangementAttachmentRepairAndReopen() async throws {
        let root = temporaryRoot("Studio19Diagram")
        let repository = try FileDiagramRepository(directory: root.appendingPathComponent("Docs"))
        let assets = try FileDiagramAssets(directory: root.appendingPathComponent("Assets"))
        let image = try await assets.store(Data("png-bytes".utf8), fileName: "plot.png", mediaType: "image/png")
        let a = DiagramElement(kind: .rectangle, title: "甲", frame: .init(x: 0, y: 0, width: 80, height: 50))
        var b = DiagramElement(kind: .rectangle, title: "乙", frame: .init(x: 300, y: 90, width: 200, height: 90))
        b.links = [.init(pageID: UUID(), title: "已删除页面")]
        b.content = [.image(assetID: image.id, caption: "图"), .note("保留")]
        let c = DiagramElement(kind: .rectangle, title: "丙", frame: .init(x: 700, y: -40, width: 120, height: 60))
        let edge = DiagramConnection(from: a.id, to: b.id, waypoints: [.init(x: 90_000, y: 90_000)])
        let page1 = DiagramPage(title: "主图", structure: .free, elements: [a, b, c], connections: [edge])
        let page2 = DiagramPage(title: "附页", structure: .free, elements: [.init(title: "附页主题")])
        let document = DiagramDocument(title: "设计评审", pages: [page1, page2], assets: [image])
        try await repository.create(document)

        let selection: Set<UUID> = [a.id, b.id, c.id]
        let distributed = try DiagramSelectionArranger.distribute(.horizontal, page: page1, selection: selection)
        let fa = distributed.frames[a.id] ?? a.frame!
        let fb = distributed.frames[b.id] ?? b.frame!
        let fc = distributed.frames[c.id] ?? c.frame!
        XCTAssertEqual(fb.x - fa.maxX, fc.x - fb.maxX, accuracy: 0.001)
        let arranged = try DiagramSelectionArranger.align(.top, page: page1, selection: selection).edits(on: page1)
        let arrangedDoc = try await repository.commit(.init(documentID: document.id, expectedRevision: 0,
                                                            title: "Arrange", edits: arranged), context: .init())
        XCTAssertEqual(arrangedDoc.revision, 1)
        let arrangedPage = arrangedDoc.pages[0]
        let issues = DiagramAttachmentChecker.check(document: arrangedDoc, availableAssetIDs: [image.id],
            frames: Dictionary(uniqueKeysWithValues: arrangedPage.elements.compactMap { e in e.frame.map { (e.id, $0) } }))
        XCTAssertTrue(issues.contains { $0.kind == .brokenLink })
        XCTAssertTrue(issues.contains { $0.kind == .staleWaypoints })
        let final = try await repository.commit(.init(documentID: document.id, expectedRevision: arrangedDoc.revision,
            title: "Repair", edits: DiagramAttachmentChecker.repairEdits(for: issues, in: arrangedDoc)), context: .init())
        XCTAssertEqual(final.revision, 2)

        let reopened = try await FileDiagramRepository(directory: root.appendingPathComponent("Docs")).load(document.id)
        let fixed = try XCTUnwrap(reopened.pages[0].elements.first { $0.id == b.id })
        XCTAssertEqual(fixed.links, [])
        XCTAssertEqual(fixed.content, [.image(assetID: image.id, caption: "图"), .note("保留")])
        XCTAssertEqual(try XCTUnwrap(reopened.pages[0].elements[0].frame).y, try XCTUnwrap(reopened.pages[0].elements[2].frame).y, accuracy: 0.001)
        XCTAssertTrue(reopened.pages[0].connections[0].waypoints.isEmpty)
        let history = try await repository.history(document.id)
        XCTAssertTrue(history.canUndo)
    }

    func testCanvasNonemptyLocatorRegionExportAndReopen() async throws {
        let root = temporaryRoot("Studio19Canvas")
        let shared = UUID()
        let asset = CanvasAssetLocator(id: shared, relativePath: "Assets/plot.png", mimeType: "image/png")
        let inside = CanvasNodeSnapshot(title: "图一", content: .media(asset),
            frame: .init(center: .zero, size: .init(width: 120, height: 80)))
        let outside = CanvasNodeSnapshot(title: "远处草稿", content: .text("私密草稿"),
            frame: .init(center: .init(x: 8000, y: 8000), size: .init(width: 300, height: 200)))
        let region = CanvasRegionRecord(name: "展示区域", frame: .init(center: .zero, size: .init(width: 400, height: 240)))
        let page1 = CanvasPageSnapshot(name: "第一页", nodes: [inside, outside],
            strokes: [.init(points: [.init(x: 7900, y: 7900), .init(x: 8100, y: 8100)])], regions: [region])
        let page2 = CanvasPageSnapshot(name: "第二页", nodes: [CanvasNodeSnapshot(title: "引用图一", content: .media(asset),
            frame: .init(center: .init(x: 500, y: 0), size: .init(width: 100, height: 80)))])
        let snapshot = CanvasSnapshot(name: "看板", pages: [page1, page2], selectedPageID: page1.id)
        let repository = try FileCanvasRepository(root: root.appendingPathComponent("Canvas"))
        try await repository.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        _ = try await repository.commit(.init(pageID: page2.id, scope: .wholeDocument, operations: [
            .updateTitle(nodeID: page2.nodes[0].id, title: "已复核引用")
        ]), canvasID: snapshot.id, expectedRevision: 0, requestID: UUID())

        let reopened = try await FileCanvasRepository(root: root.appendingPathComponent("Canvas")).load(canvasID: snapshot.id)
        XCTAssertEqual(reopened.revision, 1)
        XCTAssertEqual(CanvasObjectLocator.locate(nodeID: inside.id, in: reopened)?.pageIndex, 0)
        XCTAssertEqual(CanvasObjectLocator.search("已复核", in: reopened).first?.pageID, page2.id)
        let usage = try XCTUnwrap(CanvasAssetIndex.usages(in: reopened).first { $0.assetID == shared })
        XCTAssertEqual(usage.pageIDs.count, 2)
        XCTAssertFalse(usage.hasConflictingLocators)

        let plan = CanvasRegionExport.region(canvasID: reopened.id, revision: reopened.revision, pageID: page1.id,
                                             regionID: region.id, format: .pdf)
        let output = try await plan.render(snapshot: reopened)
        try CanvasRegionExport.verify(output.primary.data, format: .pdf)
        let provider = try XCTUnwrap(CGDataProvider(data: output.primary.data as CFData))
        let pdf = try XCTUnwrap(CGPDFDocument(provider))
        let box = try XCTUnwrap(pdf.page(at: 1)).getBoxRect(.mediaBox)
        XCTAssertLessThan(box.width, 600)
        XCTAssertLessThan(box.height, 500)
    }

    func testLaTeXNonemptyPreflightSourceJumpAndRevisionFreshness() async throws {
        let root = temporaryRoot("Studio19LaTeX")
        let store = try LaTeXProjectStore.create(root: root.appendingPathComponent("Project"),
            owner: .init(kind: .space, id: UUID()), title: "论文", files: [
                "main.tex": Data("\\documentclass{article}\n\\usepackage{amsmath}\n\\begin{document}\n\\input{chapters/body}\n\\end{document}\n".utf8),
                "chapters/body.tex": Data("\\section{方法}\n中文🙂正文\n\\includegraphics{Assets/fig.png}\n".utf8),
                "Assets/fig.png": Data([0x89, 0x50, 0x4E, 0x47])
            ])
        let caps = [LaTeXEngineCapability(engine: .xeLaTeX, version: "test", bibliography: ["BibTeX"], isLocal: true)]
        let initial = try await store.textFiles()
        let ok = LaTeXDependencyPreflight.evaluate(manifest: initial.manifest, textFiles: initial.files, capabilities: caps, offline: false)
        XCTAssertTrue(ok.canCompileNow)

        let broken = "\\section{方法}\n中文🙂正文\n\\includegraphics{Assets/missing.png}\n"
        _ = try await store.apply([.put(path: "chapters/body.tex", data: Data(broken.utf8))], expectedRevision: 0)
        let reopened = try LaTeXProjectStore(root: store.root)
        let inputs = try await reopened.textFiles()
        let offline = LaTeXDependencyPreflight.evaluate(manifest: inputs.manifest, textFiles: inputs.files, capabilities: caps, offline: true)
        let missing = try XCTUnwrap(offline.blockingItems.first { $0.status == .missingLocal })
        XCTAssertEqual(missing.path, "chapters/body.tex")
        XCTAssertEqual(missing.line, 3)

        let diagnostics = LaTeXLogParser.diagnostics("(./main.tex\n(./chapters/body.tex\n! Undefined control sequence.\nl.3 \\bad\n)\n)", defaultPath: "main.tex")
        let error = try XCTUnwrap(diagnostics.first)
        XCTAssertEqual(LaTeXDiagnosticLocator.resolvePath(error.path, in: inputs.manifest), "chapters/body.tex")
        // 中文🙂 takes four UTF-16 code units. The first column is one.
        let end = try XCTUnwrap(LaTeXDiagnosticLocator.utf16Range(in: broken, line: 2, column: 7))
        XCTAssertEqual((broken as NSString).substring(from: end.location).first, "\n")
        XCTAssertEqual(LaTeXDiagnosticLocator.utf16Range(in: broken, line: 2, column: .max), end)
        let emoji = try XCTUnwrap(LaTeXDiagnosticLocator.utf16Range(in: broken, line: 2, column: 4))
        XCTAssertEqual((broken as NSString).substring(from: emoji.location).first, "🙂")
        let jump = try XCTUnwrap(LaTeXDiagnosticLocator.utf16Range(in: broken, line: 2, column: 5))
        XCTAssertEqual((broken as NSString).substring(from: jump.location).first, "正")

        struct StubEngine: LaTeXEngineRunning {
            func capabilities() async -> [LaTeXEngineCapability] { [] }
            func run(_ request: LaTeXEngineRequest, progress: @escaping @Sendable (String) -> Void) async throws -> LaTeXEngineOutput {
                try FileManager.default.createDirectory(at: request.outputRoot, withIntermediateDirectories: true)
                let pdf = request.outputRoot.appendingPathComponent("main.pdf")
                var bounds = CGRect(x: 0, y: 0, width: 360, height: 240)
                guard let context = CGContext(pdf as CFURL, mediaBox: &bounds, nil) else { throw CocoaError(.fileWriteUnknown) }
                context.beginPDFPage(nil)
                context.fill(CGRect(x: 40, y: 60, width: 100, height: 50))
                context.endPDFPage()
                context.closePDF()
                return .init(pdf: pdf, version: "stub")
            }
        }
        let builds = try LaTeXBuildService(cacheRoot: root.appendingPathComponent("Cache"), engine: StubEngine())
        let record = try await builds.wait(builds.start(store: reopened, expectedRevision: 1).id)
        let builtManifest = try await reopened.manifest()
        XCTAssertEqual(LaTeXBuildFreshness.evaluate(record: record, manifest: builtManifest, dirty: false), .current)
        _ = try await reopened.apply([.put(path: "chapters/body.tex", data: Data((broken + "% edited").utf8))], expectedRevision: 1)
        let editedManifest = try await reopened.manifest()
        XCTAssertFalse(LaTeXBuildFreshness.evaluate(record: record, manifest: editedManifest, dirty: false).isCurrent)
        do {
            _ = try await builds.verifiedPDFURL(for: record, store: reopened)
            XCTFail("Stale PDF must not verify after edit")
        } catch LaTeXError.revisionConflict {}
    }
}
#endif
