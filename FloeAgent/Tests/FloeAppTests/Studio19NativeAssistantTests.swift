// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) && DEBUG
import Foundation
import XCTest
import FloeCore
import FloeModels
import FloeAgentRuntime
import FloePersistence
import FloeSecurity
import FloeTools
import FloeTestSupport
import FloeHeavyEditorSupport
import FloeNotes
@testable import FloeApp

/// Exercises the native libraries, not the portable Studio project registry.
/// Only provider responses are scripted. No live account or installed font is used.
@MainActor final class Studio19NativeAssistantTests: XCTestCase {
    func testFontPairAdjustmentSurvivesNewAssistantRunsAndReopens() async throws {
        let app = FloeAgentApp.liveEnvironment
        try await app.ensureDurableAutomationReady()
        let library = FontDesignLibrary.shared
        var created: [UUID] = []
        func cleanup() async {
            for id in created.reversed() {
                do {
                    let latest = try await library.project(id)
                    try await app.fontDesignAIHost.removeDesign(latest)
                } catch { XCTFail("Failed to remove synthetic typeface: \(error)") }
            }
        }

        do {
            let first = try await library.create()
            created.append(first.id)
            let second = try await library.create()
            created.append(second.id)
            let owner = try await app.fontDesignAIHost.assistant(for: first.id)
            let other = try await app.fontDesignAIHost.assistant(for: second.id)
            XCTAssertNotEqual(owner, other)
            let access = try StudioDocumentAccess(root: await library.taskAuthorityDirectory())
            let foreignEdit = try await access.canAccess(conversationID: owner, projectID: second.id, editing: true)
            let foreignRead = try await access.canAccess(conversationID: other, projectID: first.id, editing: false)
            XCTAssertFalse(foreignEdit)
            XCTAssertFalse(foreignRead)
            let originalOther = try await readFont(second.id)
            let stores = try await app.fontDesignAIHost.typedServiceStorePaths()
            let project = EditorJSON.string(first.id.uuidString)
            func command(_ id: String, _ revision: Int, _ command: String,
                         _ args: [String: EditorJSON] = [:], query: Bool = false) throws -> ToolCall {
                let input = EditorJSON.object(["projectID": project, "baseRevision": .number(Double(revision)),
                                               "command": .string(command), "arguments": .object(args)])
                return try ToolCall(id: id, toolName: query ? "font.query" : "font.invoke",
                                    argumentsJSON: input.data(), scope: .local)
            }
            let records: [String: EditorJSON] = ["section": .string("kerning"), "master": .string("default"),
                                                 "offset": .number(0), "limit": .number(8)]
            try await runFont(owner: owner, stores: stores, calls: [
                command("load", 0, "project.sample"),
                command("inspect", 1, "font.records", records, query: true),
                command("tighten", 1, "kerning.pair", ["left": .string("A"), "right": .string("V"),
                                                      "value": .number(-112), "remove": .bool(false)])
            ])
            let edited = try await readFont(first.id)
            XCTAssertEqual(edited.revision, 2)
            XCTAssertEqual(edited.content.fontDesignData["kerning"]["A"]["V"].number, -112)
            XCTAssertEqual(edited.content.fontDesignData["kerning"]["V"]["A"].number, -60)

            let rebound = try await app.fontDesignAIHost.assistant(for: first.id)
            XCTAssertEqual(rebound, owner)
            try await runFont(owner: rebound, stores: stores, calls: [
                command("undo", 2, "history.undo")
            ])
            let restored = try await readFont(first.id)
            XCTAssertEqual(restored.revision, 3)
            XCTAssertEqual(restored.content.fontDesignData["kerning"]["A"]["V"].number, -80)
            try await runFont(owner: rebound, stores: stores, calls: [
                command("redo", 3, "history.redo"),
                command("verify", 4, "font.records", records, query: true)
            ])
            let redone = try await readFont(first.id)
            XCTAssertEqual(redone.revision, 4)
            XCTAssertEqual(redone.content.fontDesignData, edited.content.fontDesignData)
            let untouched = try await readFont(second.id)
            XCTAssertEqual(untouched, originalOther)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    private func readFont(_ id: UUID) async throws -> HeavyEditorDocument {
        let directory = try await FontDesignLibrary.shared.directory(for: id)
        let fresh = try HeavyEditorProjectStore(directory: directory, documentID: id, kind: .font)
        return try await fresh.read()
    }

    /// Runtime creates authority and routes through the app's registered bridge.
    private func runFont(owner: UUID, stores: [String: String], calls: [ToolCall]) async throws {
        let app = FloeAgentApp.liveEnvironment
        let provider = TestFixtures.localhostProvider()
        let adapter = MockAdapter()
        adapter.script = calls.map { [.toolRequest($0), .completed(.init(stopReason: .toolUse))] }
            + [[.textDelta(.init(text: "Typeface checked.")), .completed(.init(stopReason: .endTurn))]]
        let run = UUID()
        let metadata = ToolContext(runID: run, allowedToolNames: FontDesignAIHost.names,
            serviceStorePaths: stores, cancellation: CancellationToken(), conversationID: owner)
        let service = ConversationRunService(configuration: .init(conversationID: owner, provider: provider,
            model: TestFixtures.testModel(providerID: provider.id), allowedToolNames: FontDesignAIHost.names,
            pauseTimeout: 0.5, verifyFinalAnswer: false, maxProviderRetries: 0, serviceStorePaths: stores,
            currentToolAvailability: { [weak app] in
                guard let app else { return [] }
                do { return Set(try await app.heavyEditorAppTools.descriptors(for: metadata).map(\.name)) }
                catch { return [] }
            }), adapter: adapter, policy: AutomaticApprovalPolicy(), executor: CatalogToolExecutor(),
            conversationStore: app.conversationStore, runStore: app.runStore, runID: run)
        try await service.start(goal: "Review kerning on this synthetic typeface only.")
        let saved = try await app.runStore.run(id: run)
        XCTAssertEqual(saved?.state, "completed")
        let events = try await app.runStore.events(runID: run)
        let results = try events.filter { $0.kind == .toolResult }.map {
            try JSONDecoder().decode([String: String].self, from: Data($0.payloadJSON.utf8))
        }
        for call in calls {
            let result = try XCTUnwrap(results.first { $0["id"] == call.id })
            XCTAssertEqual(result["tool"], call.toolName)
            XCTAssertEqual(result["status"], "ok", result["summary"] ?? call.toolName)
        }
    }

    private typealias Object = [String: Any]

    func testNotebookBatchAndRetryAreScopedAndRecoverableFromDisk() async throws {
        try await FloeAgentApp.liveEnvironment.ensureDurableAutomationReady()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio-notes-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = root.appendingPathComponent("Library")
        let store = try NotesStore(root: library)
        var draft = NoteDocument(title: "Field visit")
        let arrival = NoteElement(text: "Station A")
        let next = NoteElement(text: "Route pending")
        draft.pages = [NotePage(elements: [arrival]), NotePage(elements: [next])]
        let note = try await store.create(draft)
        let other = try await store.create(NoteDocument(title: "Separate notebook"))
        let owner = UUID(), stranger = UUID(), run = UUID()
        try await store.bindAssistant(conversationID: owner, documentID: note.id, canEdit: true)
        try await store.bindAssistant(conversationID: stranger, documentID: other.id, canEdit: true)
        let names: Set<String> = ["notes.read", "notes.edit"]
        func call(_ name: String, _ args: Object, _ conversationID: UUID, _ callID: String) async throws -> Object {
            let runner = try XCTUnwrap(ToolRunnerRegistry.shared.runner(named: name))
            let request = try JSONSerialization.data(withJSONObject: args)
            try runner.validateArguments(request)
            let context = ToolContext(runID: run, toolCallID: callID, allowedToolNames: names,
                workspaceRootURL: root, cancellation: CancellationToken(), conversationID: conversationID,
                frozenEffectiveCatalogNames: names)
            let output = try await runner.execute(argumentsJSON: request, context: context)
            let body = Data((output.capturedOutput ?? output.summary).utf8)
            return try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? Object)
        }
        let previous = try await NotesRepository.shared.existingStore()
        NotesProposalCenter.setStorageRootOverride(root.appendingPathComponent("Proposals"))
        defer { NotesProposalCenter.setStorageRootOverride(nil) }
        await NotesRepository.shared.setStoreOverride(store)
        do {
            let page: Object = ["documentID": note.id.uuidString, "pageID": note.pages[1].id.uuidString]
            let read = try await call("notes.read", page, owner, "read")
            let revision = try XCTUnwrap(read["revision"] as? Int)
            let items = try XCTUnwrap(read["elements"] as? [Object])
            let element = try XCTUnwrap(items.first)
            XCTAssertEqual(element["text"] as? String, next.text)
            let textID = try XCTUnwrap(element["elementID"] as? String)
            XCTAssertEqual(UUID(uuidString: textID), next.id)
            let operations: [Object] = [
                ["action": "updateText", "pageID": note.pages[1].id.uuidString,
                 "elementID": textID, "text": "Walk to Station B"],
                ["action": "addText", "pageID": note.pages[0].id.uuidString, "text": "See page 2"]
            ]
            let edit: Object = ["documentID": note.id.uuidString, "expectedRevision": revision,
                                "title": "Complete route", "operations": operations]
            let saved = try await call("notes.edit", edit, owner, "apply")
            XCTAssertEqual(saved["status"] as? String, "saved")
            let replay = try await call("notes.edit", edit, owner, "apply")
            XCTAssertEqual(replay["revision"] as? String, String(revision + 1))
            do {
                _ = try await call("notes.edit", edit, owner, "stale")
                XCTFail("The old revision was accepted under a new request ID")
            } catch NoteError.conflict {}
            do {
                _ = try await call("notes.read", page, stranger, "foreign-read")
                XCTFail("An unrelated assistant read this notebook")
            } catch NoteError.invalidOperation(_) {}
            // Authorization must precede lookup of an existing receipt.
            do {
                _ = try await call("notes.edit", edit, stranger, "apply")
                XCTFail("An unrelated assistant obtained a saved edit receipt")
            } catch NoteError.invalidOperation(_) {}
            let reopened = try NotesStore(root: library)
            let persisted = try await reopened.document(note.id)
            XCTAssertEqual(persisted.revision, revision + 1)
            XCTAssertEqual(persisted.pages[0].elements.map(\.text), [arrival.text, "See page 2"])
            XCTAssertEqual(persisted.pages[1].elements.first?.text, "Walk to Station B")
            XCTAssertEqual(persisted.pages[1].elements.first?.isAIGenerated, true)
            let binding = try await reopened.assistantConversation(documentID: note.id)
            XCTAssertEqual(binding, owner)
            let restored = try await reopened.undo(note.id, expectedRevision: persisted.revision)
            XCTAssertEqual(restored.pages, note.pages)
            let redone = try await reopened.undo(note.id, expectedRevision: restored.revision, redo: true)
            XCTAssertEqual(redone.pages, persisted.pages)
            let verified = try await call("notes.read", page, owner, "verify")
            XCTAssertEqual(verified["revision"] as? Int, redone.revision)
            let untouched = try await reopened.document(other.id)
            XCTAssertEqual(untouched.revision, other.revision)
            XCTAssertEqual(untouched.pages, other.pages)
        } catch {
            await NotesRepository.shared.setStoreOverride(previous)
            throw error
        }
        await NotesRepository.shared.setStoreOverride(previous)
    }
}
#endif
