// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && canImport(AppIntents)
import AppIntents
import Foundation
import Testing
import FloeCore
import FloeNotes
import FloeTools
import UIKit
@testable import FloeApp

@Suite("System Notes actions", .serialized)
@MainActor
struct FloeNoteIntentsIntegrationTests {
    @Test func textCreationCommitsToTheNotesAuthorityAndSurvivesReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("siri-note-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesStore(root: root)
        let saved = try await FloeNoteIntentService.create(
            text: "今天的会议：保留原始笔记。\nNext: review the plan.",
            title: "System note", notebook: nil, store: store)
        #expect(saved.revision == 1)
        let reopened = try NotesStore(root: root)
        let read = try await reopened.document(saved.id)
        #expect(read.title == "System note")
        #expect(read.searchableText.contains("保留原始笔记"))
        #expect(read.searchableText.contains("review the plan"))
        let again = try await FloeNoteIntentService.create(
            text: "同样的文字仍然是一份独立手记", title: "System note", notebook: nil, store: store)
        #expect(saved.id != again.id)
    }

    /// Use the App's registered runners and the qualification store seam.
    /// Never redirect a test to the installed user's documents on failure.
    @Test func registeredNoteAndPDFEditsSurviveReopenAndRespectAssistantScope() async throws {
        try await FloeAgentApp.liveEnvironment.ensureDurableAutomationReady()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("note-assistant-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesStore(root: root)
        let note = try await FloeNoteIntentService.create(text: "Review the Friday schedule.",
            title: "Team meeting", notebook: nil, store: store)
        let source = root.appendingPathComponent("Schedule.pdf")
        let bytes = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 612, height: 792)).pdfData { renderer in
            for heading in ["Agenda", "BirchHarbor"] {
                renderer.beginPage()
                (heading as NSString).draw(at: CGPoint(x: 50, y: 48), withAttributes: [
                    .font: UIFont.monospacedSystemFont(ofSize: 22, weight: .regular)
                ])
            }
        }
        try bytes.write(to: source)
        // The real importer owns PDFKitGate and the extracted text index.
        let imported = try await NoteFileImporter.importFile(source, notebookID: nil, store: store)
        let pdf = try await store.create(imported)
        try #require(pdf.pages.count == 2)
        let originalID = try #require(pdf.pages[1].backgroundResourceID)
        let previous = try await NotesRepository.shared.store()
        await NotesRepository.shared.setStoreOverride(store)
        do {
            let noteOwner = UUID(), pdfOwner = UUID()
            try await store.bindAssistant(conversationID: noteOwner, documentID: note.id, canEdit: true)
            try await store.bindAssistant(conversationID: pdfOwner, documentID: pdf.id, canEdit: true)
            let query = ["documentID": pdf.id.uuidString, "query": "BirchHarbor"]
            do {
                _ = try await noteTool("notes.search", query, owner: noteOwner)
                Issue.record("A different assistant must not read the PDF")
            } catch NoteError.notFound {}
            let found = try await noteTool("notes.search", query, owner: pdfOwner)
            let hits = try #require(found["hits"] as? [[String: Any]])
            try #require(hits.count == 1)
            #expect(hits[0]["pageID"] as? String == pdf.pages[1].id.uuidString)
            try await checkAssistantEdit(note, page: 0, owner: noteOwner, text: "请确认会议时间。", root: root)
            try await checkAssistantEdit(pdf, page: 1, owner: pdfOwner, text: "Confirm ferry times.", root: root)
            let read = try await noteTool("notes.read", ["documentID": pdf.id.uuidString,
                "pageID": pdf.pages[1].id.uuidString], owner: pdfOwner)
            let extracted = try #require(read["extractedText"] as? [String: Any])
            #expect((extracted["text"] as? String)?.contains("BirchHarbor") == true)
            let original = try await store.resourceURL(originalID)
            #expect(try Data(contentsOf: original) == bytes)
        } catch {
            await NotesRepository.shared.setStoreOverride(previous)
            throw error
        }
        await NotesRepository.shared.setStoreOverride(previous)
    }

    private func noteTool(_ name: String, _ input: [String: Any], owner: UUID) async throws -> [String: Any] {
        let allowed: Set<String> = ["notes.search", "notes.read", "notes.edit"]
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        var context = ToolContext(runID: UUID(), toolCallID: UUID().uuidString, allowedToolNames: allowed,
            cancellation: CancellationToken(), conversationID: owner, frozenEffectiveCatalogNames: allowed)
        context.executionToolName = name
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: input), context: context)
        let bytes = Data((output.capturedOutput ?? output.summary).utf8)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private func checkAssistantEdit(_ original: NoteDocument, page: Int, owner: UUID,
                                    text: String, root: URL) async throws {
        let pageID = original.pages[page].id
        let address = ["documentID": original.id.uuidString, "pageID": pageID.uuidString]
        let before = try await noteTool("notes.read", address, owner: owner)
        let revision = try #require(before["revision"] as? Int)
        let action: [String: Any]
        if original.pages[page].pdfPageIndex != nil {
            // Leave the original PDF heading visible.
            action = ["action": "addText", "pageID": pageID.uuidString, "text": text,
                      "frame": ["x": 50, "y": 160, "width": 500, "height": 80]]
        } else {
            // A system text note has a full-page text block. Edit it by
            // the identity returned to this assistant, not by coordinates.
            let blocks = try #require(before["elements"] as? [[String: Any]])
            let id = try #require(blocks.first?["elementID"] as? String)
            action = ["action": "updateText", "pageID": pageID.uuidString, "elementID": id, "text": text]
        }
        let result = try await noteTool("notes.edit", ["documentID": original.id.uuidString,
            "expectedRevision": revision, "operations": [action]], owner: owner)
        #expect(result["status"] as? String == "saved")
        let after = try await noteTool("notes.read", address, owner: owner)
        #expect(after["revision"] as? Int == revision + 1)
        let elements = try #require(after["elements"] as? [[String: Any]])
        let item = try #require(elements.first { $0["text"] as? String == text })
        #expect(item["isAIGenerated"] as? Bool == true)
        let reopened = try await NotesStore(root: root).document(original.id)
        #expect(reopened.revision == revision + 1)
        let pageAfter = try #require(reopened.pages.first { $0.id == pageID })
        #expect(pageAfter.backgroundResourceID == original.pages[page].backgroundResourceID)
        let itemID = try #require(item["elementID"] as? String)
        #expect(pageAfter.elements.contains { $0.isAIGenerated && $0.text == text && $0.id.uuidString == itemID })
        #expect(reopened.pages.filter { $0.id != pageID } == original.pages.filter { $0.id != pageID })
    }

    @Test func datePredicateIsAppliedBeforeTheSearchLimit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("note-date-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesStore(root: root)
        let first = try await store.create(NoteDocument(title: "共同检索 first"))
        let second = try await store.create(NoteDocument(title: "共同检索 second"))
        #expect(first.updatedAt < second.updatedAt)
        let found = try await store.search("共同检索", limit: 1, modifiedBefore: first.updatedAt)
        #expect(found.map(\.id) == [first.id])
        let latest = try await store.search("共同检索", limit: 1, modifiedAfter: second.updatedAt)
        #expect(latest.map(\.id) == [second.id])
        await #expect(throws: NoteError.self) {
            try await store.search("共同检索", modifiedAfter: second.updatedAt, modifiedBefore: first.updatedAt)
        }
    }

    @Test func explicitEntityRestorationDoesNotReadOrEnumeratePrivateTitles() async throws {
        let id = UUID()
        let entities = try await FloeNoteEntityQuery().entities(for: [id.uuidString, "not-an-id"])
        #expect(entities.count == 1)
        #expect(entities[0].id == id.uuidString)
        #expect(entities[0].modifiedAt == nil)
        #expect(try await FloeNoteEntityQuery().suggestedEntities().isEmpty)
        #expect(CreateFloeNoteIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)
        #expect(FindFloeNotesIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)
        #expect(OpenFloeNoteIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)
        #expect(FindFloeRunsIntent.authenticationPolicy == .requiresLocalDeviceAuthentication)
    }

    @Test func systemOpeningUsesOneSceneAndDoesNotInventAnImportReceipt() throws {
        let center = DocumentIntakeCenter(root: nil)
        center.presentSystemNote(documentID: UUID(), title: "Existing note", sceneID: "scene-system")
        let request = try #require(center.noteOpenRequest)
        #expect(request.source == .systemAction)
        #expect(request.sceneID == "scene-system")
        #expect(center.claimNoteOpen(request))
        #expect(!center.claimNoteOpen(request))
        center.completeNoteOpen(request, opened: false)
        #expect(center.notice?.eventID == nil)
        #expect(center.lastReceipt == nil)
        #expect(try FloeAppEntryRoute.parse(FloeAppEntryRoute.note(request.documentID).url) == .note(request.documentID))
    }
}
#endif
