// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCanvasCore
import FloeCanvasExchange
import FloeCanvasIntegration
@testable import FloeApp

@MainActor @Suite("Studio 434 text and canvas export protection", .serialized)
struct Studio434EditorTests {
    private func hash(_ text: String) -> String { StudioToolOutput.hash(Data(text.utf8)) }

    private func withTextDocument(_ initial: String,
                                  _ body: @MainActor (UUID, URL, PersonalTextDocument) async throws -> Void) async throws {
        let library = try await PersonalContentService.shared.library()
        let record = try await PersonalContentService.shared.create(kind: .document, title: "434 \(UUID().uuidString.prefix(8))")
        let url = try await PersonalContentService.shared.originalFile(record.id)
        func cleanup() async {
            if let current = try? await library.resolve(record.id) {
                try? await PersonalLibraryFileActions.delete(current.record, environment: FloeAgentApp.liveEnvironment)
            }
        }
        do {
            try Data(initial.utf8).write(to: url, options: .atomic)
            let document = try PersonalTextDocument.open(url: url, projectID: record.id)
            try await body(record.id, url, document)
            _ = await document.close()
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test func manualEditBeforeAutosaveSurvivesAssistantAppendUndoAndRedo() async throws {
        try await withTextDocument("A") { id, url, document in
            document.setText("B")
            #expect(document.text == "B")
            #expect(try String(contentsOf: url, encoding: .utf8) == "A")

            _ = try await PersonalTextDocument.applyAssistantEdit(
                url: url, projectID: id, expectedRevision: hash("B"),
                text: "C", append: true, checkCancellation: {})
            #expect(document.text == "BC")
            #expect(try String(contentsOf: url, encoding: .utf8) == "BC")
            #expect(document.canUndoAssistantEdit)
            #expect(!document.canRedoAssistantEdit)

            let undone = try await document.undoAssistantEdit(expectedRevision: hash("BC"))
            #expect(document.text == "B")
            #expect(try String(contentsOf: url, encoding: .utf8) == "B")
            #expect(!document.canUndoAssistantEdit)
            #expect(document.canRedoAssistantEdit)

            _ = try await document.redoAssistantEdit(expectedRevision: undone.revision)
            #expect(document.text == "BC")
            #expect(try String(contentsOf: url, encoding: .utf8) == "BC")
            #expect(document.canUndoAssistantEdit)
            #expect(!document.canRedoAssistantEdit)

            document.setText("BCD")
            #expect(!document.canUndoAssistantEdit)
            #expect(!document.canRedoAssistantEdit)
            try await Task.sleep(for: .milliseconds(950))
            #expect(document.text == "BCD")
            #expect(try String(contentsOf: url, encoding: .utf8) == "BCD")

            await #expect(throws: (any Error).self) {
                _ = try await document.undoAssistantEdit(expectedRevision: hash("BC"))
            }
            await #expect(throws: (any Error).self) {
                _ = try await document.redoAssistantEdit(expectedRevision: hash("B"))
            }
            #expect(document.text == "BCD")
            #expect(try String(contentsOf: url, encoding: .utf8) == "BCD")
        }
    }

    @Test func toolUndoImmediatelyAfterAssistantAppendRestoresLiveManualDraft() async throws {
        try await withTextDocument("A") { id, url, document in
            document.setText("B")
            _ = try await PersonalTextDocument.applyAssistantEdit(
                url: url, projectID: id, expectedRevision: hash("B"),
                text: "C", append: true, checkCancellation: {})
            #expect(try String(contentsOf: url, encoding: .utf8) == "BC")

            let receipt = try await PersonalTextDocument.restoreLatestHistory(
                url: url, projectID: id, entryID: nil,
                expectedRevision: hash("BC"), checkCancellation: {})
            #expect(receipt.action == "undoAssistantEdit")
            #expect(receipt.revision == hash("B"))
            #expect(document.text == "B")
            #expect(try String(contentsOf: url, encoding: .utf8) == "B")
        }
    }

    @Test func typingDuringAssistantSaveNeverInstallsStaleUndoOrOverwritesInput() async throws {
        try await withTextDocument("A") { id, url, document in
            document.setText("B")
            let edit = Task { @MainActor in
                try await PersonalTextDocument.applyAssistantEdit(
                    url: url, projectID: id, expectedRevision: hash("B"),
                    text: "C", append: true, checkCancellation: {})
            }
            for _ in 0..<200 where !document.saving {
                await Task.yield()
            }
            document.setText("BCD")
            do { _ = try await edit.value }
            catch PersonalContentError.changedDocument {}
            #expect(document.text == "BCD")
            #expect(document.lastEditReceipt == nil)
            #expect(!document.canUndoAssistantEdit)
            #expect(!document.canRedoAssistantEdit)
            try await Task.sleep(for: .milliseconds(950))
            #expect(document.text == "BCD")
            #expect(try String(contentsOf: url, encoding: .utf8) == "BCD")
        }
    }

    @Test func typingAfterUndoInvalidatesRedoAndManualEditStartsNewBranch() async throws {
        try await withTextDocument("A") { id, url, document in
            document.setText("B")
            _ = try await PersonalTextDocument.applyAssistantEdit(
                url: url, projectID: id, expectedRevision: hash("B"),
                text: "C", append: true, checkCancellation: {})
            let undone = try await document.undoAssistantEdit(expectedRevision: hash("BC"))
            #expect(document.text == "B")
            #expect(document.canRedoAssistantEdit)

            document.setText("B!")
            #expect(!document.canRedoAssistantEdit)
            await #expect(throws: (any Error).self) {
                _ = try await document.redoAssistantEdit(expectedRevision: undone.revision)
            }
            try await Task.sleep(for: .milliseconds(950))
            #expect(document.text == "B!")
            #expect(try String(contentsOf: url, encoding: .utf8) == "B!")
        }
    }

    @Test func externalDiskChangeBlocksAssistantUndoWithoutOverwritingEitherSide() async throws {
        try await withTextDocument("A") { id, url, document in
            _ = try await PersonalTextDocument.applyAssistantEdit(
                url: url, projectID: id, expectedRevision: hash("A"),
                text: "C", append: true, checkCancellation: {})
            #expect(document.text == "AC")
            try Data("External".utf8).write(to: url, options: .atomic)

            await #expect(throws: (any Error).self) {
                _ = try await document.undoAssistantEdit(expectedRevision: hash("AC"))
            }
            #expect(document.text == "AC")
            #expect(try String(contentsOf: url, encoding: .utf8) == "External")

            try Data("AC".utf8).write(to: url, options: .atomic)
        }
    }

    private func canvasFixture() -> (CanvasSnapshot, CanvasNodeSnapshot, CanvasNodeSnapshot, CanvasNodeSnapshot) {
        func node(_ title: String, _ x: Double) -> CanvasNodeSnapshot {
            .init(title: title, content: .text(title),
                  frame: .init(center: .init(x: x, y: 0), size: .init(width: 140, height: 80)))
        }
        let a = node("SelectedA", -120), b = node("SelectedB", 120), secret = node("PrivateOutside", 6000)
        let page = CanvasPageSnapshot(name: "Board", nodes: [a, b, secret])
        let snapshot = CanvasSnapshot(name: "Export", pages: [page], selectedPageID: page.id, revision: 7)
        return (snapshot, a, b, secret)
    }

    @Test func canvasSVGSelectionNeverWidensToWholePageOrPartialSubset() async throws {
        let (snapshot, a, b, secret) = canvasFixture()
        let pageID = snapshot.selectedPageID

        let scoped = try await CanvasExchange.export(snapshot, format: .svg,
            options: .init(pageID: pageID, scope: .selection([a.id])))
        let svg = try #require(String(data: scoped.primary.data, encoding: .utf8))
        #expect(svg.contains("SelectedA"))
        #expect(!svg.contains("SelectedB"))
        #expect(!svg.contains("PrivateOutside"))

        let invalidScopes: [CanvasExportScope] = [
            .selection([]),
            .selection([a.id, UUID()]),
            .region(UUID()),
            .scene(UUID())
        ]
        for scope in invalidScopes {
            await #expect(throws: CanvasExchangeError.self) {
                _ = try await CanvasExchange.export(snapshot, format: .svg,
                    options: .init(pageID: pageID, scope: scope))
            }
        }
        await #expect(throws: CanvasExchangeError.self) {
            _ = try await CanvasExchange.export(snapshot, format: .svg, options: .init(scope: .selection([a.id])))
        }
        await #expect(throws: CanvasExchangeError.self) {
            _ = try await CanvasExchange.export(snapshot, format: .svg, options: .init(pageID: UUID(), scope: .wholePage))
        }

        for format in [CanvasExchangeFormat.jsonCanvas, .excalidraw, .drawio, .floecanvaslab] {
            await #expect(throws: CanvasExchangeError.self) {
                _ = try await CanvasExchange.export(snapshot, format: format,
                    options: .init(pageID: pageID, scope: .selection([a.id, b.id])))
            }
        }
        _ = secret
    }

    @Test func canvasExportFenceRejectsAssistantDeletionDuringShareAndKeepsWholePage() async throws {
        let (snapshot, a, b, _) = canvasFixture()
        let pageID = snapshot.selectedPageID
        let selection: Set<UUID> = [a.id, b.id]

        #expect(try CanvasModuleTools.exportScope(for: .svg, selection: selection, on: snapshot, pageID: pageID) == .selection(selection))
        #expect(try CanvasModuleTools.exportScope(for: .svg, selection: [], on: snapshot, pageID: pageID) == .wholePage)
        #expect(try CanvasModuleTools.exportScope(for: .drawio, selection: selection, on: snapshot, pageID: pageID) == .wholePage)

        var deletedOne = snapshot
        deletedOne.revision += 1
        deletedOne.pages[0].nodes.removeAll { $0.id == a.id }
        await #expect(throws: CanvasSectionExport.Failure.changed) {
            _ = try CanvasModuleTools.exportScope(for: .svg, selection: selection, on: deletedOne, pageID: pageID)
        }
        await #expect(throws: CanvasSectionExport.Failure.changed) {
            try CanvasModuleTools.validateExportSnapshot(deletedOne, canvasID: snapshot.id,
                expectedRevision: deletedOne.revision, pageID: pageID, selection: selection)
        }

        var deletedAll = snapshot
        deletedAll.revision += 1
        deletedAll.pages[0].nodes = []
        #expect(CanvasModuleTools.prunedSelection(selection, on: deletedAll.pages[0]).isEmpty)
        await #expect(throws: CanvasSectionExport.Failure.changed) {
            _ = try CanvasModuleTools.exportScope(for: .svg, selection: selection, on: deletedAll, pageID: pageID)
        }
        await #expect(throws: CanvasSectionExport.Failure.changed) {
            try CanvasModuleTools.validateExportSnapshot(deletedAll, canvasID: snapshot.id,
                expectedRevision: deletedAll.revision, pageID: pageID, selection: selection)
        }

        var unrelatedEdit = snapshot
        unrelatedEdit.revision += 1
        try CanvasModuleTools.validateExportSnapshot(snapshot, canvasID: snapshot.id,
            expectedRevision: snapshot.revision, pageID: pageID, selection: selection)
        await #expect(throws: CanvasSectionExport.Failure.changed) {
            try CanvasModuleTools.validateExportSnapshot(unrelatedEdit, canvasID: snapshot.id,
                expectedRevision: snapshot.revision, pageID: pageID, selection: selection)
        }
    }

    @Test func realCanvasAssistantDeletionInvalidatesCapturedSelectionBeforeShare() async throws {
        let library = try await PersonalContentService.shared.library()
        let record = try await PersonalContentService.shared.createCanvas(template: nil, chinese: false)
        func cleanup() async {
            if let current = try? await library.resolve(record.id) {
                try? await PersonalLibraryFileActions.delete(current.record, environment: FloeAgentApp.liveEnvironment)
            }
        }
        do {
            let location = try await library.resolve(record.id)
            let repository = try FileCanvasRepository(root: location.url.appendingPathComponent("Canvas"))
            let initial = try await repository.load(canvasID: record.id)
            let pageID = initial.selectedPageID
            let a = CanvasNodeSnapshot(title: "KeepOut", content: .text("Selected card"),
                frame: .init(center: .zero, size: .init(width: 160, height: 90)))
            let b = CanvasNodeSnapshot(title: "Private", content: .text("Unselected card"),
                frame: .init(center: .init(x: 500, y: 0), size: .init(width: 160, height: 90)))
            _ = try await repository.commit(.init(pageID: pageID, operations: [.insertNode(a), .insertNode(b)]),
                canvasID: record.id, expectedRevision: initial.revision, requestID: UUID())
            let captured = try await repository.load(canvasID: record.id)

            _ = try await CanvasHostServices.edit(record: record, directory: location.url,
                batch: .init(pageID: pageID, scope: .selectedNodes([a.id]), operations: [.removeNode(nodeID: a.id)]),
                expectedRevision: captured.revision, requestID: UUID())
            let latest = try await repository.load(canvasID: record.id)
            #expect(latest.revision > captured.revision)

            await #expect(throws: CanvasSectionExport.Failure.changed) {
                try CanvasModuleTools.validateExportSnapshot(latest, canvasID: record.id,
                    expectedRevision: captured.revision, pageID: pageID, selection: [a.id])
            }
            await #expect(throws: CanvasSectionExport.Failure.changed) {
                _ = try CanvasModuleTools.exportScope(for: .svg, selection: [a.id], on: latest, pageID: pageID)
            }

            let wholeScope = try CanvasModuleTools.exportScope(for: .svg, selection: [], on: latest, pageID: pageID)
            #expect(wholeScope == .wholePage)
            let whole = try await CanvasExchange.export(latest, format: .svg,
                options: .init(pageID: pageID, scope: wholeScope))
            let svg = try #require(String(data: whole.primary.data, encoding: .utf8))
            #expect(svg.contains("Unselected card"))
            #expect(!svg.contains("Selected card"))
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }
}
#endif
