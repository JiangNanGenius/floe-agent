// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(PencilKit)
import Foundation
import PDFKit
import PencilKit
import SwiftUI
import Testing
import UIKit
import FloeCore
import FloeDiagramCore
import FloeDiagramExchange
import FloeDiagramIntegration
@testable import FloeDiagramUI

@Suite("Diagram PencilKit physical drawing input")
@MainActor struct DiagramDrawingInputTests {
    @Test func sourceFilterKeepsRealInkAndNativeRecognizerWhileToggling() {
        let canvas = PKCanvasView()
        let points = [CGPoint(x: 10, y: 12), CGPoint(x: 30, y: 40)].enumerated().map { offset, point in
            PKStrokePoint(location: point, timeOffset: Double(offset) / 60, size: CGSize(width: 4, height: 4), opacity: 1, force: 0.5, azimuth: 0, altitude: .pi / 2)
        }
        canvas.drawing = PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .red), path: PKStrokePath(controlPoints: points, creationDate: Date(timeIntervalSince1970: 1)))])
        let savedInk = canvas.drawing.dataRepresentation(), recognizer = canvas.drawingGestureRecognizer
        let precision = Set([UITouch.TouchType.pencil, .indirect, .indirectPointer].map { NSNumber(value: $0.rawValue) })
        DiagramDrawingInputPolicy.apply(to: canvas, fingerDrawing: false)
        #expect(canvas.drawingPolicy == .anyInput)
        #expect(Set(recognizer.allowedTouchTypes) == precision)
        DiagramDrawingInputPolicy.apply(to: canvas, fingerDrawing: true)
        #expect(Set(recognizer.allowedTouchTypes) == precision.union([NSNumber(value: UITouch.TouchType.direct.rawValue)]))
        DiagramDrawingInputPolicy.apply(to: canvas, fingerDrawing: false)
        #expect(Set(recognizer.allowedTouchTypes) == precision)
        #expect(canvas.drawingGestureRecognizer === recognizer)
        #expect(canvas.drawing.dataRepresentation() == savedInk)
        #expect(canvas.drawing.strokes.count == 1)
    }
    @Test func persistentFingerChoiceStartsOffAndDoesNotBecomeDocumentContent() throws {
        let name = "DiagramDrawingInputTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        var choice = AppStorage(wrappedValue: false, DiagramDrawingInputPolicy.preferenceKey, store: defaults)
        #expect(!choice.wrappedValue)
        choice.wrappedValue = true
        #expect(AppStorage(wrappedValue: false, DiagramDrawingInputPolicy.preferenceKey, store: defaults).wrappedValue)
    }

    @Test func inFlightInkCommitNeverRewindsCanvasOrDropsSecondStroke() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagram-ink-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileDiagramRepository(directory: root.appendingPathComponent("Diagram"))
        let assets = try FileDiagramAssets(directory: root.appendingPathComponent("Assets"))
        let document = DiagramDocument(title: "Ink race")
        try await repository.create(document)
        let model = DiagramEditorModel(document: document, repository: repository, assets: assets)
        await model.waitForIdle()
        let view = DiagramCanvasView(model: model)
        defer { view.toolPicker.removeObserver(view.inkView) }
        view.frame = CGRect(x: 0, y: 0, width: 1024, height: 768)
        model.tool = .pencil
        view.layoutIfNeeded()
        view.synchronize()
        #expect(!view.inkView.isHidden)

        view.inkView.drawing = strokeDrawing([(20, 40), (160, 40)])
        view.canvasViewDrawingDidChange(view.inkView)
        view.canvasViewDidEndUsingTool(view.inkView)
        // SwiftUI re-renders (e.g. isSaving) before the repository commit lands.
        view.synchronize()
        #expect(view.inkView.drawing.strokes.count == 1)

        let combined = PKDrawing(strokes: view.inkView.drawing.strokes + strokeDrawing([(40, 120), (220, 120)]).strokes)
        view.inkView.drawing = combined
        view.canvasViewDrawingDidChange(view.inkView)
        view.canvasViewDidEndUsingTool(view.inkView)
        view.synchronize()
        #expect(view.inkView.drawing.strokes.count == 2)

        await model.waitForIdle()
        view.synchronize()
        #expect(view.inkView.drawing.strokes.count == 2)
        let reopened = try await FileDiagramRepository(directory: root.appendingPathComponent("Diagram")).load(document.id)
        let savedInk = try #require(reopened.pages[0].ink)
        #expect(try PKDrawing(data: savedInk).strokes.count == 2)
        await model.close()
    }

    @Test func assistantConflictAtCloseKeepsInkUntilMergeAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagram-close-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("Diagram")
        let repository = try FileDiagramRepository(directory: directory)
        let assets = try FileDiagramAssets(directory: root.appendingPathComponent("Assets"))
        let original = DiagramDocument(title: "Plan")
        try await repository.create(original)
        let model = DiagramEditorModel(document: original, repository: repository, assets: assets)
        let ink = strokeDrawing([(10, 10), (40, 60)]).dataRepresentation()
        model.scheduleInk(ink, pageID: original.pages[0].id)
        let assistant = try FileDiagramRepository(directory: directory)
        _ = try await assistant.commit(.init(documentID: original.id, expectedRevision: original.revision,
            title: "Assistant", edits: [.rename("Reviewed")]))
        #expect(await model.closeIfSaved() == false)
        #expect(!model.isClosed)
        let draft = try #require(model.failedBatch)
        model.discardDraft(requestID: UUID())
        await model.waitForIdle()
        #expect(model.failedBatch?.requestID == draft.requestID)
        model.prepareConflictRecovery()
        await model.waitForHostOperations()
        try #require(model.preparedMerge != nil)
        model.applyPreparedMerge()
        #expect(await model.closeIfSaved())
        let reopened = try await FileDiagramRepository(directory: directory).load(original.id)
        #expect(reopened.title == "Reviewed")
        #expect(reopened.pages[0].ink == ink)
    }

    @Test func undoRedoAndCloseFlushDebouncedInkBeforeReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagram-ink-flush-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileDiagramRepository(directory: root.appendingPathComponent("Diagram"))
        let assets = try FileDiagramAssets(directory: root.appendingPathComponent("Assets"))
        let document = DiagramDocument(title: "Flush")
        try await repository.create(document)
        let model = DiagramEditorModel(document: document, repository: repository, assets: assets)
        await model.waitForIdle()

        let firstInk = strokeDrawing([(10, 10), (90, 10)]).dataRepresentation()
        model.scheduleInk(firstInk, pageID: model.pageID)
        model.undo()
        await model.waitForIdle()
        #expect(try await repository.load(document.id).pages[0].ink == nil)
        #expect(model.history.canRedo)

        model.undo(redo: true)
        await model.waitForIdle()
        #expect(model.document.pages[0].ink == firstInk)

        let secondInk = strokeDrawing([(10, 50), (120, 50), (180, 90)]).dataRepresentation()
        model.scheduleInk(secondInk, pageID: model.pageID)
        await model.close()
        let reopened = try await FileDiagramRepository(directory: root.appendingPathComponent("Diagram")).load(document.id)
        #expect(reopened.pages[0].ink == secondInk)
    }

    @Test func scopedAssistantEditProtectsLockedContentAndExportsReopenablePDF() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("diagram-assistant-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileDiagramRepository(directory: root.appendingPathComponent("Diagram"))
        let assets = try FileDiagramAssets(directory: root.appendingPathComponent("Assets"))
        var document = DiagramDocument(title: "Launch plan")
        let start = DiagramElement(kind: .rectangle, title: "Draft", frame: .init(x: 0, y: 0, width: 160, height: 64))
        let locked = DiagramElement(kind: .rectangle, title: "Approved", frame: .init(x: 0, y: 200, width: 160, height: 64), isLocked: true)
        document.pages[0].elements = [start, locked]
        try await repository.create(document)

        let startID = start.id
        let callbacks = DiagramHostCallbacks(askAssistant: { request in
            #expect(request.selectedElements.map(\.id) == [startID])
            #expect(request.lockedElementIDs.isEmpty)
            let review = DiagramElement(kind: .rectangle, title: "Review", frame: .init(x: 280, y: 0, width: 160, height: 64))
            return DiagramEditBatch(documentID: request.documentID, expectedRevision: request.revision, title: "Assistant", edits: [
                .upsertElement(pageID: request.pageID, element: review),
                .upsertConnection(pageID: request.pageID, connection: .init(from: startID, to: review.id, kind: .flow, route: .orthogonal, endArrow: true)),
            ])
        })
        let model = DiagramEditorModel(document: try await repository.load(document.id), repository: repository, assets: assets, callbacks: callbacks)
        await model.waitForIdle()
        model.select(start.id)
        model.askAssistant("Add a review step after Draft")
        // The asynchronous host callback enqueues its commit after it returns.
        await model.waitForHostOperations()
        #expect(model.notice == nil)
        #expect(model.document.pages[0].elements.contains { $0.title == "Review" })
        #expect(model.document.pages[0].connections.count == 1)

        // A batch reaching a locked element outside the trusted scope is refused.
        let session = DiagramSession(documentID: document.id, repository: repository)
        var trespass = locked; trespass.title = "Overwritten"
        let bad = DiagramEditBatch(documentID: document.id, expectedRevision: model.document.revision,
            title: "Out of scope", edits: [.upsertElement(pageID: model.pageID, element: trespass)])
        await #expect(throws: DiagramError.self) {
            _ = try await DiagramAssistantBridge.apply(bad, to: session, trustedScope: .init(pageID: model.pageID, elementIDs: [start.id]))
        }
        await session.close()

        let reopened = try await FileDiagramRepository(directory: root.appendingPathComponent("Diagram")).load(document.id)
        #expect(reopened.pages[0].elements.contains { $0.id == locked.id && $0.title == "Approved" && $0.isLocked })
        #expect(reopened.pages[0].elements.contains { $0.title == "Review" })
        #expect(reopened.pages[0].connections.count == 1)
        let savedStep = try #require(reopened.pages[0].elements.first { $0.title == "Review" })
        #expect(reopened.pages[0].connections.first?.from == startID)
        #expect(reopened.pages[0].connections.first?.to == savedStep.id)

        let exported = try await model.exportData(format: .pdf)
        let pdf = try PDFKitGate.run { PDFDocument(data: exported.data) }
        let reopenedPDF = try #require(pdf)
        #expect(reopenedPDF.pageCount == 1)
        let text = reopenedPDF.page(at: 0)?.string ?? ""
        #expect(text.contains("Draft") && text.contains("Review") && text.contains("Approved"))
        await model.close()
    }

    private func strokeDrawing(_ points: [(CGFloat, CGFloat)]) -> PKDrawing {
        let control = points.enumerated().map { index, point in
            PKStrokePoint(location: CGPoint(x: point.0, y: point.1), timeOffset: Double(index) / 60,
                          size: CGSize(width: 4, height: 4), opacity: 1, force: 0.5, azimuth: 0, altitude: .pi / 2)
        }
        return PKDrawing(strokes: [PKStroke(ink: PKInk(.pen, color: .red), path: PKStrokePath(controlPoints: control, creationDate: Date(timeIntervalSince1970: 1)))])
    }
}
#endif
