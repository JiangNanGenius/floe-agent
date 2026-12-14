#if canImport(UIKit)
import UIKit
import PencilKit
import PDFKit
import Testing
import FloeCore
import FloeNotes
import FloeTools
@testable import FloeApp

@Suite("Notes live ink refresh", .serialized)
@MainActor struct NotesInkRefreshTests {
    private func coordinator(onDrawing: @escaping (Data) -> Void = { _ in }) -> NotePencilView.Coordinator {
        NotePencilView(page: NotePage(), drawing: nil, background: nil, fingerDrawing: false,
                       tool: PKInkingTool(.marker, color: .yellow, width: 20), onDrawing: onDrawing).makeCoordinator()
    }
    private func nextTurn() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async { continuation.resume() }
        }
    }
    private func markerDrawing() -> PKDrawing {
        let points = [CGPoint(x: 40, y: 50), CGPoint(x: 200, y: 50)].enumerated().map { index, location in
            PKStrokePoint(location: location, timeOffset: Double(index) * 0.1,
                          size: CGSize(width: 20, height: 20), opacity: 1, force: 1,
                          azimuth: 0, altitude: .pi / 2)
        }
        let stroke = PKStroke(ink: PKInk(.marker, color: UIColor.yellow.withAlphaComponent(0.45)),
                              path: PKStrokePath(controlPoints: points, creationDate: Date()))
        return PKDrawing(strokes: [stroke])
    }

    @Test("Equivalent marker, eraser and lasso updates do not reset PencilKit tools")
    func unchangedTools() {
        let canvas = PKCanvasView(), coordinator = coordinator()
        #expect(coordinator.applyToolIfChanged(PKInkingTool(.marker, color: .yellow, width: 20), to: canvas))
        for _ in 0..<10 {
            #expect(!coordinator.applyToolIfChanged(PKInkingTool(.marker, color: .yellow, width: 20), to: canvas))
        }
        #expect(coordinator.applyToolIfChanged(PKInkingTool(.marker, color: .red, width: 20), to: canvas))
        #expect(coordinator.applyToolIfChanged(PKEraserTool(.vector), to: canvas))
        #expect(!coordinator.applyToolIfChanged(PKEraserTool(.vector), to: canvas))
        #expect(coordinator.applyToolIfChanged(PKLassoTool(), to: canvas))
        #expect(!coordinator.applyToolIfChanged(PKLassoTool(), to: canvas))
    }

    @Test("Many drawing changes coalesce into one post-stroke display request without rewriting ink")
    func coalescedStrokeRefresh() async {
        let canvas = PKCanvasView()
        var saves = 0
        let coordinator = coordinator { _ in saves += 1 }
        coordinator.canvasViewDidBeginUsingTool(canvas)
        canvas.drawing = markerDrawing()
        coordinator.canvasViewDrawingDidChange(canvas)
        for _ in 0..<20 { coordinator.noteInkRevision() }
        #expect(saves == 0)
        #expect(coordinator.displayRefreshCount == 0)
        let original = canvas.drawing.dataRepresentation()
        coordinator.canvasViewDidEndUsingTool(canvas)
        coordinator.scheduleInkDisplayRefresh(canvas)
        coordinator.canvasViewDidEndUsingTool(canvas)
        await nextTurn()
        #expect(coordinator.displayRefreshCount == 1)
        #expect(saves == 1)
        #expect(canvas.drawing.dataRepresentation() == original)
        coordinator.canvasViewDidEndUsingTool(canvas)
        await nextTurn()
        #expect(coordinator.displayRefreshCount == 1)
        coordinator.noteInkRevision()
        coordinator.canvasViewDidEndUsingTool(canvas)
        await nextTurn()
        #expect(coordinator.displayRefreshCount == 2)
    }

    @Test("A render-complete callback cancels a queued invalidation")
    func renderArrivalCancelsRefresh() async {
        let canvas = PKCanvasView(), coordinator = coordinator()
        coordinator.noteInkRevision()
        coordinator.canvasViewDidEndUsingTool(canvas)
        coordinator.canvasViewDidFinishRendering(canvas)
        await nextTurn()
        #expect(coordinator.displayRefreshCount == 0)
    }

    @Test("A resumed stroke postpones the queued refresh until its end")
    func refreshDoesNotInterruptStroke() async {
        let canvas = PKCanvasView(), coordinator = coordinator()
        coordinator.noteInkRevision(); coordinator.canvasViewDidEndUsingTool(canvas)
        coordinator.canvasViewDidBeginUsingTool(canvas)
        await nextTurn()
        #expect(coordinator.displayRefreshCount == 0)
        coordinator.canvasViewDidEndUsingTool(canvas)
        await nextTurn()
        #expect(coordinator.displayRefreshCount == 1)
    }

    @Test("Late rendering views cannot cover ink with paper and repeated layouts do not republish viewport")
    func paperOrderingAndViewport() {
        let canvas = NotesPKCanvasView(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        canvas.pageSize = CGSize(width: 768, height: 1024)
        let paper = UIImageView(), lateInk = UIView()
        canvas.addSubview(paper); canvas.pageBackdrop = paper
        canvas.insertSubview(lateInk, at: 0)
        var viewportReports = 0
        canvas.onViewportChanged = { _ in viewportReports += 1 }
        for _ in 0..<10 { canvas.setNeedsLayout(); canvas.layoutIfNeeded() }
        #expect(canvas.subviews.first === paper)
        #expect(canvas.subviews.firstIndex(of: lateInk)! > canvas.subviews.firstIndex(of: paper)!)
        #expect(viewportReports == 1)
        canvas.contentOffset.y += 30; canvas.rememberPagePosition()
        #expect(viewportReports == 2)
    }

    @Test("Teardown, backgrounding and assistant fences flush in-flight strokes once to their frozen baseline")
    func inFlightStrokeFlushPaths() async throws {
        let base = NoteDocument(title: "Stroke closure")
        let pageID = base.pages[0].id
        var reports: [(Data, NoteDocument?, UInt64, UInt64)] = []
        var view = NotePencilView(page: base.pages[0], drawing: nil, background: nil, fingerDrawing: false,
            tool: PKInkingTool(.marker, color: .yellow, width: 20), onDrawing: { _ in }, drawingBaseline: base)
        view.onVersionedDrawingProvenance = { data, baseline, generation, sequence in
            reports.append((data, baseline, generation, sequence))
        }
        let canvas = NotesPKCanvasView(), coordinator = view.makeCoordinator()
        coordinator.loadedBaseline = base
        coordinator.adoptedGeneration = 4
        NotePencilView.Coordinator.register(canvas, pageID: pageID, coordinator: coordinator)
        defer { NotePencilView.Coordinator.unregister(canvas) }

        coordinator.canvasViewDidBeginUsingTool(canvas)
        canvas.drawing = markerDrawing()
        coordinator.canvasViewDrawingDidChange(canvas)
        #expect(reports.isEmpty)
        NotePencilView.Coordinator.flushPendingStrokes(pageIDs: [pageID])
        #expect(reports.count == 1)
        #expect(reports.first?.1?.id == base.id)
        #expect(reports.first?.2 == 4)
        coordinator.canvasViewDidEndUsingTool(canvas)
        #expect(reports.count == 1)

        // Backgrounding mid-gesture flushes without waiting for pencil lift.
        coordinator.canvasViewDidBeginUsingTool(canvas)
        canvas.drawing = PKDrawing()
        coordinator.canvasViewDrawingDidChange(canvas)
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        await nextTurn()
        #expect(reports.count == 2)
        coordinator.canvasViewDidEndUsingTool(canvas)
        #expect(reports.count == 2)

        // A stroke still under the pencil when the view is torn down must save.
        var second = markerDrawing()
        second = PKDrawing(strokes: second.strokes + markerDrawing().strokes)
        coordinator.canvasViewDidBeginUsingTool(canvas)
        canvas.drawing = second
        coordinator.canvasViewDrawingDidChange(canvas)
        NotePencilView.dismantleUIView(canvas, coordinator: coordinator)
        #expect(reports.count == 3)
        #expect(reports.last?.0 == second.dataRepresentation())
        #expect(reports.last?.1?.id == base.id)
    }

    @Test("Selection assistant prompt follows the in-app language while keeping machine identity lines")
    func selectionPromptIsBilingual() {
        let documentID = UUID(), pageID = UUID()
        let bounds = CGRect(x: 12, y: 24, width: 120, height: 80)
        let english = NotesSelectionPrompt.make(documentTitle: "Harbor", documentID: documentID, pageID: pageID,
            pageIndex: 2, revision: 7, bounds: bounds, text: "Ferry at nine", chinese: false)
        #expect(english.hasPrefix("Explain the content of this selection."))
        #expect(!english.contains("请解释"))
        #expect(english.contains("documentID=\(documentID.uuidString), pageID=\(pageID.uuidString), revision=7."))
        #expect(english.contains("Ferry at nine"))
        let chinese = NotesSelectionPrompt.make(documentTitle: "Harbor", documentID: documentID, pageID: pageID,
            pageIndex: 2, revision: 7, bounds: bounds, text: nil, chinese: true)
        #expect(chinese.hasPrefix("请解释这块选区的内容。"))
        #expect(chinese.contains("documentID=\(documentID.uuidString)，pageID=\(pageID.uuidString)，revision=7。"))
    }

    @Test("Real notes.export and notes.edit flush live session ink or refuse a failed save instead of using stale bytes")
    func assistantExportAndEditRespectLiveInk() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("notes-live-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesStore(root: root.appendingPathComponent("Store"))
        var draft = NoteDocument(title: "Ink closure")
        draft.pages = [NotePage(width: 400, height: 600)]
        let created = try await store.create(draft)
        let workspace = root.appendingPathComponent("Workspace")
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
        let previous = try await NotesRepository.shared.store()
        await NotesRepository.shared.setStoreOverride(store)
        do {
            let owner = UUID()
            try await store.bindAssistant(conversationID: owner, documentID: created.id, canEdit: true)
            let session = NotesSession(tabDefaults: nil)
            await session.open(using: store)
            let pageID = created.pages[0].id
            session.saveDrawing(markerDrawing().dataRepresentation(), pageID: pageID, base: created)
            #expect(session.hasPendingInk(documentID: created.id, pageID: pageID))

            // A stale pre-stroke expectedRevision must fail closed after the flush commits revision 2.
            await #expect(throws: NoteError.self) {
                _ = try await Self.runNotesTool("notes.export", [
                    "documentID": created.id.uuidString, "format": "pdf", "expectedRevision": 1,
                ], owner: owner, workspace: workspace)
            }
            let flushed = try await store.document(created.id)
            #expect(flushed.revision == 2)
            let resourceID = try #require(flushed.pages[0].drawingResourceID)

            let exported = try await Self.runNotesTool("notes.export", [
                "documentID": created.id.uuidString, "format": "pdf", "expectedRevision": 2,
            ], owner: owner, workspace: workspace)
            #expect(exported["revision"] as? Int == 2)
            #expect(exported["status"] as? String == "exported")
            let relativePath = try #require(exported["path"] as? String)
            let pdfURL = workspace.appendingPathComponent(relativePath)
            let pdf = try #require(try PDFKitGate.run { PDFDocument(url: pdfURL) })
            #expect(pdf.pageCount == 1)
            #expect(try Self.exportedPDFHasMarkerInk(pdfURL))

            // Reopening from disk retains the exact committed PencilKit bytes.
            let reopened = try NotesStore(root: root.appendingPathComponent("Store"))
            let saved = try await reopened.document(created.id)
            #expect(saved.pages[0].drawingResourceID == resourceID)
            let inkURL = try await reopened.resourceURL(resourceID)
            #expect(try PKDrawing(data: Data(contentsOf: inkURL)).strokes.count == 1)

            // A save that cannot reach disk stays pending and blocks stale export with a clear reason.
            let failingRoot = root.appendingPathComponent("FailingStore")
            let failingStore = try NotesStore(root: failingRoot)
            let failingDoc = try await failingStore.create(NoteDocument(title: "Unsaved ink"))
            let failingOwner = UUID()
            try await failingStore.bindAssistant(conversationID: failingOwner, documentID: failingDoc.id, canEdit: true)
            let failingSession = NotesSession(tabDefaults: nil)
            await failingSession.open(using: failingStore)
            try FileManager.default.removeItem(at: failingRoot)
            failingSession.saveDrawing(markerDrawing().dataRepresentation(), pageID: failingDoc.pages[0].id, base: failingDoc)
            await NotesRepository.shared.setStoreOverride(failingStore)
            do {
                try await NotesLiveSessionBinding.flushForExternalAccess(documentID: failingDoc.id, store: failingStore)
                Issue.record("An unsaved stroke must refuse assistant export/edit")
            } catch let error as NoteError {
                #expect(error.localizedDescription.contains("Retry saving") || error.localizedDescription.contains("重试保存"))
            }
            #expect(failingSession.unsavedDocumentIDs.contains(failingDoc.id))
            await NotesRepository.shared.setStoreOverride(store)
            NotesLiveSessionBinding.unregister(session)
            NotesLiveSessionBinding.unregister(failingSession)
        } catch {
            await NotesRepository.shared.setStoreOverride(previous)
            throw error
        }
        await NotesRepository.shared.setStoreOverride(previous)
    }

    private static func runNotesTool(_ name: String, _ input: [String: Any], owner: UUID, workspace: URL) async throws -> [String: Any] {
        let allowed: Set<String> = ["notes.read", "notes.edit", "notes.export"]
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        var context = ToolContext(runID: UUID(), toolCallID: UUID().uuidString, allowedToolNames: allowed,
            workspaceRootURL: workspace, cancellation: CancellationToken(), conversationID: owner,
            frozenEffectiveCatalogNames: allowed)
        context.executionToolName = name
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: input), context: context)
        return try #require(JSONSerialization.jsonObject(with: Data((output.capturedOutput ?? output.summary).utf8)) as? [String: Any])
    }

    private static func exportedPDFHasMarkerInk(_ url: URL) throws -> Bool {
        try PDFKitGate.run {
            try withPDFExceptionGuard {
                guard let document = PDFDocument(url: url), let page = document.page(at: 0) else { return false }
                let bounds = page.bounds(for: .cropBox)
                let width = 200, height = 300
                var pixels = [UInt8](repeating: 255, count: width * height * 4)
                let rendered = pixels.withUnsafeMutableBytes { raw -> Bool in
                    guard let context = CGContext(data: raw.baseAddress, width: width, height: height,
                        bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
                    context.scaleBy(x: CGFloat(width) / bounds.width, y: CGFloat(height) / bounds.height)
                    page.draw(with: .cropBox, to: context)
                    return true
                }
                guard rendered else { return false }
                for offset in stride(from: 0, to: pixels.count, by: 4) {
                    // Yellow marker at 45% opacity over white keeps R high, B well below 245.
                    if pixels[offset] > 220, pixels[offset + 2] < 220 { return true }
                }
                return false
            }
        }
    }
}
#endif
