// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import XCTest
import FloeCore
import FloePersistence
import FloeTools
import FloeCanvasCore
import FloeCanvasIntegration
@testable import FloeApp

/// Real registry, run-to-project bindings and original files. No model or network.
@MainActor final class Studio19CanvasAssistantTests: XCTestCase {
    private typealias Object = [String: Any]

    private func call(_ name: String, _ arguments: Object, run: UUID, conversation: UUID) async throws -> Data {
        let runner = try XCTUnwrap(ToolRunnerRegistry.shared.runner(named: name))
        XCTAssertTrue(runner.isAvailable())
        let names: Set<String> = name.hasPrefix("studio.") ? ["studio.read", "studio.edit"] : ["canvas.getState", "canvas.applyOperations"]
        var context = ToolContext(runID: run, toolCallID: UUID().uuidString, allowedToolNames: names,
                                  cancellation: CancellationToken(), conversationID: conversation)
        context.frozenEffectiveCatalogNames = names
        context.executionToolName = name
        if name == "studio.edit" { context.approvalGrantID = UUID() }
        let request = try JSONSerialization.data(withJSONObject: arguments)
        try runner.validateArguments(request)
        let output = try await runner.execute(argumentsJSON: request, context: context)
        return Data((output.capturedOutput ?? output.summary).utf8)
    }

    func testPersonalAssistantTargetsSurviveReopenAndUseNativeHistory() async throws {
        let app = FloeAgentApp.liveEnvironment
        try await app.ensureDurableAutomationReady()
        let service = PersonalContentService.shared
        let library = try await service.library()
        let record = try await service.createCanvas(template: nil, chinese: true)
        let run = UUID()
        var conversation: UUID?
        let key = CanvasAssistantChange.Key(canvasID: record.id, personal: true)
        func cleanup() async {
            if let hint = CanvasAssistantChanges.latest(key) { CanvasAssistantChanges.dismiss(hint) }
            if let conversation {
                do {
                    try await app.conversationStore.deleteConversation(id: conversation)
                    try RunOutputCleanupQueue.removeOwnedSnapshots(for: .init(conversationID: conversation, runIDs: [run]))
                } catch { XCTFail("Could not remove the synthetic canvas conversation") }
            }
            do { _ = try await library.softDelete(library.resolve(record.id).record) }
            catch { XCTFail("Could not close the synthetic canvas project") }
        }
        do {
            let assistant = try await app.studioCoordinator.assistant(for: record)
            conversation = assistant
            try await app.runStore.saveRun(.init(id: run, conversationID: assistant, state: "executing",
                                                 goal: "Organize storyboard", startedAt: Date()))
            let directory = try await library.resolve(record.id).url
            let before = try await CanvasHostServices.snapshot(record: record, directory: directory)
            let read = try await call("studio.read", ["projectID": record.id.uuidString], run: run, conversation: assistant)
            let data = try XCTUnwrap(JSONSerialization.jsonObject(with: read) as? Object)
            let revision = try XCTUnwrap(data["revision"] as? String)
            XCTAssertEqual(revision, String(before.revision))
            let left = CanvasNodeSnapshot(content: .text("Scene 1 · Station"),
                frame: .init(center: .zero, size: .init(width: 300, height: 160)))
            let right = CanvasNodeSnapshot(content: .text("Scene 2 · Platform"),
                frame: .init(center: .init(x: 420, y: 0), size: .init(width: 300, height: 160)))
            let link = CanvasConnectionSnapshot(sourceNodeID: left.id, destinationNodeID: right.id)
            let batch = CanvasEditBatch(pageID: before.selectedPageID, operations: [
                .insertNode(left), .insertNode(right), .insertConnection(link)
            ])
            let edit: Object = ["projectID": record.id.uuidString, "expectedRevision": revision,
                                "operationsJSON": String(decoding: try JSONEncoder().encode(batch), as: UTF8.self)]
            _ = try await call("studio.edit", edit, run: run, conversation: assistant)
            let change = try XCTUnwrap(CanvasAssistantChanges.latest(key))
            XCTAssertEqual(change.origin?.runID, run)
            XCTAssertEqual(change.origin?.toolName, "studio.edit")
            XCTAssertEqual(change.pageID, before.selectedPageID)
            XCTAssertNil(CanvasAssistantChanges.latest(.init(canvasID: record.id, personal: false)))
            let backing = try CanvasFrameworkBacking(record: record, directory: directory,
                repository: CanvasHostServices.repository(record: record, directory: directory))
            let project = try backing.load()
            XCTAssertEqual(change.targets(in: project, personal: true), [left.id, right.id])
            XCTAssertTrue(change.targets(in: project, personal: false).isEmpty)
            XCTAssertTrue(change.permitsUndo(in: project, personal: true))
            XCTAssertTrue(backing.canUndo)
            let saved = try await CanvasHostServices.snapshot(record: record, directory: directory)
            XCTAssertEqual(saved.pages.first { $0.id == change.pageID }?.connections.first { $0.id == link.id }, link)
            let undone = try backing.undo(expectedRevision: project.revision)
            XCTAssertFalse(change.permitsUndo(in: undone, personal: true))
            XCTAssertTrue(change.targets(in: undone, personal: true).isEmpty)
            XCTAssertTrue(backing.canRedo)
            XCTAssertFalse(undone.documents.flatMap(\.nodes).contains { $0.id == right.id })
            let redone = try backing.redo(expectedRevision: undone.revision)
            XCTAssertFalse(change.permitsUndo(in: redone, personal: true))
            XCTAssertThrowsError(try backing.undo(expectedRevision: change.revision))
            let reopened = try await CanvasHostServices.snapshot(record: record, directory: directory)
            XCTAssertEqual(reopened.revision, redone.revision)
            XCTAssertEqual(reopened.pages.flatMap(\.nodes).first { $0.id == left.id }?.content, left.content)

            let removal = CanvasEditBatch(pageID: change.pageID, operations: [.removeNode(nodeID: right.id)])
            _ = try await call("studio.edit", [
                "projectID": record.id.uuidString, "expectedRevision": String(reopened.revision),
                "operationsJSON": String(decoding: try JSONEncoder().encode(removal), as: UTF8.self)
            ], run: run, conversation: assistant)
            let deletion = try XCTUnwrap(CanvasAssistantChanges.latest(key))
            CanvasAssistantChanges.publish(change) // Simulate an older callback arriving late.
            XCTAssertEqual(CanvasAssistantChanges.latest(key), deletion)
            let remaining = try backing.load()
            XCTAssertEqual(deletion.removedNodeIDs, [right.id])
            XCTAssertTrue(deletion.targets(in: remaining, personal: true).isEmpty)
            XCTAssertTrue(deletion.permitsUndo(in: remaining, personal: true))
            let restored = try backing.undo(expectedRevision: deletion.revision)
            XCTAssertTrue(restored.documents.flatMap(\.nodes).contains { $0.id == right.id })
            XCTAssertTrue(restored.documents.flatMap(\.connections).contains { $0.id == link.id })
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    func testWorkspaceAssistantRefusesStalePatchAndUndoIsBoundToExactCommit() async throws {
        let app = FloeAgentApp.liveEnvironment
        try await app.ensureDurableAutomationReady()
        let run = UUID(), owner = UUID(), id = UUID()
        let key = CanvasAssistantChange.Key(canvasID: id, personal: false)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-assistant-" + id.uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try WorkspaceCanvasRegistry.createIfNeeded(canvasID: id, name: "Storyboard QA", workspaceID: nil)
        defer { try? WorkspaceCanvasRegistry.delete(canvasID: id) }
        let source = try WorkspaceCanvasRegistry.projectURL(canvasID: id, createDirectory: false)
        let original = try WorkspaceCanvasRegistry.project(canvasID: id)
        let now = Date()
        try await app.conversationStore.saveConversation(.init(id: owner, title: "Canvas QA", createdAt: now, updatedAt: now))
        func cleanup() async {
            if let hint = CanvasAssistantChanges.latest(key) { CanvasAssistantChanges.dismiss(hint) }
            do { try await app.conversationStore.deleteConversation(id: owner) }
            catch { XCTFail("Could not remove the synthetic workspace conversation") }
        }
        do {
            try await app.runStore.saveRun(.init(id: run, conversationID: owner, state: "executing",
                                                 goal: "Plan shoot", startedAt: now))
            try await CanvasRunContextStore(database: app.database).save(.init(
                runID: run, conversationID: owner, canvasID: id, documentID: original.selectedDocumentID,
                selectedNodeIDs: [], projectRevision: original.revision))
            let state = try await call("canvas.getState", [:], run: run, conversation: owner)
            let data = try XCTUnwrap(JSONSerialization.jsonObject(with: state) as? Object)
            XCTAssertEqual((data["revision"] as? NSNumber)?.int64Value, original.revision)
            let patch = CanvasPatch(canvasID: id, documentID: original.selectedDocumentID,
                expectedRevision: original.revision, operations: [
                    .init(kind: .create, nodeKind: .stickyNote, text: "Check lighting", position: .init(x: 300, y: 100))
                ])
            let edit: Object = ["patch": try JSONSerialization.jsonObject(with: JSONEncoder().encode(patch))]
            let bytes = try await call("canvas.applyOperations", edit, run: run, conversation: owner)
            let result = try JSONDecoder().decode(CanvasOperationResult.self, from: bytes)
            let snapshot = source.deletingLastPathComponent().appendingPathComponent("Undo")
                .appendingPathComponent(result.undoToken.uuidString + ".json")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let change = try XCTUnwrap(CanvasAssistantChanges.latest(key))
            XCTAssertEqual(change.origin?.runID, run)
            XCTAssertEqual(change.origin?.toolName, "canvas.applyOperations")
            XCTAssertEqual(change.revision, result.revision)
            let saved = try WorkspaceCanvasRegistry.project(canvasID: id)
            let note = try XCTUnwrap(saved.documents.flatMap(\.nodes).first { $0.text == "Check lighting" })
            XCTAssertEqual(change.targets(in: saved, personal: false), [note.id])
            var copy = saved
            copy.id = UUID()
            XCTAssertFalse(change.permitsUndo(in: copy, personal: false))
            XCTAssertTrue(change.targets(in: copy, personal: false).isEmpty)
            do {
                _ = try await call("canvas.applyOperations", edit, run: run, conversation: owner)
                XCTFail("Stale canvas patch succeeded")
            } catch {
                XCTAssertTrue(CanvasProjectFileWriter.isRevisionConflict(error))
            }
            XCTAssertEqual(CanvasAssistantChanges.latest(key), change)
            XCTAssertEqual(try WorkspaceCanvasRegistry.project(canvasID: id).revision, saved.revision)
            let record = PersonalContentRecord(id: id, kind: .canvas, title: saved.name, createdAt: saved.createdAt,
                modifiedAt: saved.updatedAt, folders: [], relativePath: "Canvas.floeproject")
            let repo = CanvasFrameworkLegacyRepository(record: record, originalURL: source, root: root)
            let backing = try CanvasFrameworkBacking(record: record, directory: root, repository: repo)
            XCTAssertTrue(change.permitsUndo(in: try backing.load(), personal: false))
            XCTAssertTrue(backing.canUndo)
            let undone = try backing.undo(expectedRevision: change.revision)
            XCTAssertFalse(change.permitsUndo(in: undone, personal: false))
            XCTAssertTrue(try WorkspaceCanvasRegistry.project(canvasID: id).documents.flatMap(\.nodes).isEmpty)
            _ = try backing.redo(expectedRevision: undone.revision)
            XCTAssertEqual(try WorkspaceCanvasRegistry.project(canvasID: id).documents.flatMap(\.nodes).first?.id, note.id)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}
#endif
