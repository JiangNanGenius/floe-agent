// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import XCTest
import FloeCore
import FloeCanvasCore
import FloeCanvasIntegration
import FloeCanvasUI
@testable import FloeApp

private actor CanvasReferenceProbe: CanvasEditorGateway, CanvasSourceOpening {
    var opened: [CanvasEditorReference] = []
    var sources: [UUID] = []
    func openEditor(_ reference: CanvasEditorReference, context: CanvasRuntimeContext) async throws { opened.append(reference) }
    func applyEditorResult(_ reference: CanvasEditorReference, context: CanvasRuntimeContext) async throws -> CanvasEditorReference {
        var result = reference; result.appliedRevision += 1; return result
    }
    func openSource(sourceID: UUID, fragment: String?) async throws { sources.append(sourceID) }
    func counts() -> (Int, Int) { (opened.count, sources.count) }
}

/// Hold the UI's first post-commit read after capturing the actual original.
/// A second writer can then publish a new revision before that read returns.
private actor CanvasDelayedRead: CanvasDocumentStore {
    let repository: FileCanvasRepository
    private var held: CheckedContinuation<Void, Never>?
    private var paused = false
    init(_ repository: FileCanvasRepository) { self.repository = repository }
    var waiting: Bool { held != nil }
    func resume() { held?.resume(); held = nil; paused = true }
    func load(canvasID: UUID) async throws -> CanvasSnapshot {
        let snapshot = try await repository.load(canvasID: canvasID)
        if snapshot.revision == 1, !paused {
            paused = true
            await withCheckedContinuation { held = $0 }
        }
        return snapshot
    }
    func commit(_ batch: CanvasEditBatch, canvasID: UUID, expectedRevision: Int64, requestID: UUID) async throws -> CanvasCommitReceipt {
        try await repository.commit(batch, canvasID: canvasID, expectedRevision: expectedRevision, requestID: requestID)
    }
    func commitDocument(_ batch: CanvasDocumentBatch, canvasID: UUID, expectedRevision: Int64, requestID: UUID) async throws -> CanvasCommitReceipt {
        try await repository.commitDocument(batch, canvasID: canvasID, expectedRevision: expectedRevision, requestID: requestID)
    }
    func undo(canvasID: UUID, expectedRevision: Int64, requestID: UUID) async throws -> CanvasCommitReceipt {
        try await repository.undo(canvasID: canvasID, expectedRevision: expectedRevision, requestID: requestID)
    }
    func redo(canvasID: UUID, expectedRevision: Int64, requestID: UUID) async throws -> CanvasCommitReceipt {
        try await repository.redo(canvasID: canvasID, expectedRevision: expectedRevision, requestID: requestID)
    }
    func undoHistory(canvasID: UUID) async throws -> [CanvasUndoEntry] {
        try await repository.undoHistory(canvasID: canvasID)
    }
    func historyAvailability(canvasID: UUID) async throws -> CanvasHistoryAvailability {
        try await repository.historyAvailability(canvasID: canvasID)
    }
}

@MainActor final class CanvasFrameworkClosureAppTests: XCTestCase {
    func testLegacyMetadataAndGroupRoundTripPreservesConnectionsAndUndo() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-fields-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = FloeCore.CanvasNode(kind: .shape, text: "First", position: .init(x: 0, y: 0), size: .init(width: 200, height: 100), shape: .rectangle)
        let second = FloeCore.CanvasNode(kind: .text, text: "Second", position: .init(x: 300, y: 0), size: .init(width: 200, height: 100))
        let connection = FloeCore.CanvasConnection(sourceNodeID: first.id, destinationNodeID: second.id)
        let page = FloeCore.CanvasDocument(name: "Page", nodes: [first, second], connections: [connection])
        let original = FloeCore.CanvasProject(id: UUID(), name: "Canvas", documents: [page], selectedDocumentID: page.id)
        let url = root.appendingPathComponent("Canvas.json")
        _ = try CanvasProjectFileWriter.shared.compareAndSwap(original, at: url, expectedRevision: 0,
            requireRevisionAdvance: false, allowCreateIfMissing: true)
        let groupID = UUID(), runID = UUID(), jobID = UUID()
        var changed = original
        changed.revision = original.revision + 1
        changed.documents[0].nodes[0].groupID = groupID
        changed.documents[0].nodes[0].createdByRunID = runID
        changed.documents[0].nodes[0].generationJobID = jobID
        changed.documents[0].nodes[0].sourceURLs = [URL(string: "https://example.org/source")!]
        changed.documents[0].nodes[0].shape = .ellipse
        _ = try CanvasFrameworkWriteAuthority.commit(changed, at: url, expectedRevision: 0)
        let record = PersonalContentRecord(id: original.id, kind: .canvas, title: original.name,
            createdAt: original.createdAt, modifiedAt: original.updatedAt, folders: [], relativePath: "Canvas.floeproject")
        let reopened = CanvasFrameworkLegacyRepository(record: record, originalURL: url, root: root)
        let snapshot = try reopened.loadSynchronously(canvasID: original.id)
        let projected = try CanvasFrameworkProjection.project(snapshot, record: record)
        XCTAssertEqual(projected.documents[0].nodes.first(where: { $0.id == first.id }), changed.documents[0].nodes[0])
        XCTAssertEqual(projected.documents[0].connections, [connection])
        XCTAssertEqual(snapshot.pages[0].groups.first(where: { $0.id == groupID })?.memberNodeIDs, [first.id])
        _ = try reopened.undoSynchronously(canvasID: original.id, expectedRevision: 1, requestID: UUID())
        let undone = try CanvasFrameworkProjection.project(reopened.loadSynchronously(canvasID: original.id), record: record)
        XCTAssertEqual(Set(undone.documents[0].nodes), Set(original.documents[0].nodes))
        XCTAssertEqual(undone.documents[0].connections, [connection])
    }

    func testNativeShapeAndMetadataEditsKeepContentAndRelationships() throws {
        let node = CanvasNodeSnapshot(content: .shape(kind: .rectangle, text: "Before"),
            frame: .init(center: .zero, size: .init(width: 200, height: 100)))
        let other = CanvasNodeSnapshot(content: .text("Other"),
            frame: .init(center: .init(x: 300, y: 0), size: .init(width: 200, height: 100)))
        let link = CanvasConnectionSnapshot(sourceNodeID: node.id, destinationNodeID: other.id)
        let page = CanvasPageSnapshot(nodes: [node, other], connections: [link])
        let snapshot = CanvasSnapshot(name: "Native", pages: [page])
        let record = PersonalContentRecord(id: snapshot.id, kind: .canvas, title: snapshot.name,
            createdAt: snapshot.createdAt, modifiedAt: snapshot.updatedAt, folders: [], relativePath: "Native.floeproject")
        var candidate = try CanvasFrameworkProjection.project(snapshot, record: record)
        candidate.documents[0].nodes[0].shape = .ellipse
        candidate.documents[0].nodes[0].text = "After"
        candidate.documents[0].nodes[0].generationJobID = UUID()
        candidate.documents[0].nodes[0].sourceURLs = [URL(string: "https://example.org")!]
        let batch = try CanvasFrameworkProjection.batch(project: candidate, original: snapshot, record: record)
        let result = try CanvasDocumentEditEngine.apply(batch, to: snapshot).snapshot
        let savedNode = try XCTUnwrap(result.pages[0].nodes.first(where: { $0.id == node.id }))
        guard case .shape(let kind, let text) = savedNode.content else { return XCTFail("Native shape was flattened") }
        XCTAssertEqual(kind, .ellipse)
        XCTAssertEqual(text, "After")
        XCTAssertEqual(result.pages[0].connections, [link])
        let projected = try CanvasFrameworkProjection.project(result, record: record)
        XCTAssertEqual(projected.documents[0].nodes.first(where: { $0.id == node.id }), candidate.documents[0].nodes[0])
    }

    func testBackingReturnsAtomicCommitUndoRedoAndFailedPreparationDoesNotWrite() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-atomic-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let node = CanvasNodeSnapshot(content: .text("Before"),
            frame: .init(center: .zero, size: .init(width: 200, height: 100)))
        let page = CanvasPageSnapshot(nodes: [node])
        let snapshot = CanvasSnapshot(name: "Atomic", pages: [page])
        let record = PersonalContentRecord(id: snapshot.id, kind: .canvas, title: snapshot.name,
            createdAt: snapshot.createdAt, modifiedAt: snapshot.updatedAt, folders: [], relativePath: "Atomic.floeproject")
        let repo = try FileCanvasRepository(root: root)
        try await repo.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        let batch = CanvasDocumentBatch(operations: [.editPage(.init(pageID: page.id, operations: [.updateContent(nodeID: node.id, content: .text("Rejected"))]))])
        XCTAssertThrowsError(try repo.commitDocumentAndReturnSnapshotSynchronously(batch, canvasID: snapshot.id,
            expectedRevision: 0, requestID: UUID(), prepare: { _ in throw PersonalContentError.invalidProject }))
        XCTAssertEqual(try repo.loadSynchronously(canvasID: snapshot.id).revision, 0)
        let backing = try CanvasFrameworkBacking(record: record, directory: root, repository: repo)
        var project = try backing.load()
        project.documents[0].nodes[0].text = "After"
        let committed = try backing.commit(project, expectedRevision: 0)
        XCTAssertEqual(committed.revision, 1)
        XCTAssertEqual(committed.documents[0].nodes[0].text, "After")
        XCTAssertEqual(backing.snapshot.revision, 1)
        let undone = try backing.undo(expectedRevision: 1)
        XCTAssertEqual(undone.revision, 2)
        XCTAssertEqual(undone.documents[0].nodes[0].text, "Before")
        let redone = try backing.redo(expectedRevision: 2)
        XCTAssertEqual(redone.revision, 3)
        XCTAssertEqual(redone.documents[0].nodes[0].text, "After")
    }

    func testOldRequestReplayNeverPairsReceiptWithNewerSnapshot() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-replay-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let node = CanvasNodeSnapshot(content: .text("Before"),
            frame: .init(center: .zero, size: .init(width: 200, height: 100)))
        let page = CanvasPageSnapshot(nodes: [node])
        let snapshot = CanvasSnapshot(name: "Replay", pages: [page])
        let repo = try FileCanvasRepository(root: root)
        try await repo.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        let first = CanvasDocumentBatch(operations: [.editPage(.init(pageID: page.id, operations: [.updateContent(nodeID: node.id, content: .text("First"))]))])
        let second = CanvasDocumentBatch(operations: [.editPage(.init(pageID: page.id, operations: [.updateContent(nodeID: node.id, content: .text("Second"))]))])
        let requestID = UUID()
        let (receipt, _, _) = try repo.commitDocumentAndReturnSnapshotSynchronously(first, canvasID: snapshot.id, expectedRevision: 0, requestID: requestID)
        _ = try repo.commitDocumentSynchronously(second, canvasID: snapshot.id, expectedRevision: 1, requestID: UUID())
        XCTAssertThrowsError(try repo.commitDocumentAndReturnSnapshotSynchronously(first, canvasID: snapshot.id, expectedRevision: 0, requestID: requestID))
        XCTAssertEqual(try repo.commitDocumentSynchronously(first, canvasID: snapshot.id, expectedRevision: 0, requestID: requestID), receipt)
        let current = try repo.loadSynchronously(canvasID: snapshot.id)
        XCTAssertEqual(current.revision, 2)
        XCTAssertEqual(current.pages[0].nodes[0].content, .text("Second"))

        let record = PersonalContentRecord(id: snapshot.id, kind: .canvas, title: snapshot.name,
            createdAt: snapshot.createdAt, modifiedAt: snapshot.updatedAt, folders: [], relativePath: "Legacy.floeproject")
        let legacyURL = root.appendingPathComponent("Legacy.json")
        let project = try CanvasFrameworkProjection.project(snapshot, record: record)
        _ = try CanvasProjectFileWriter.shared.compareAndSwap(project, at: legacyURL, expectedRevision: 0,
            requireRevisionAdvance: false, allowCreateIfMissing: true)
        let legacy = CanvasFrameworkLegacyRepository(record: record, originalURL: legacyURL, root: root)
        let legacyRequestID = UUID()
        let (legacyReceipt, _, _, _) = try legacy.commitDocumentAndReturnSnapshotSynchronously(first, canvasID: snapshot.id, expectedRevision: 0, requestID: legacyRequestID)
        _ = try legacy.commitDocumentSynchronously(second, canvasID: snapshot.id, expectedRevision: 1, requestID: UUID())
        XCTAssertThrowsError(try legacy.commitDocumentAndReturnSnapshotSynchronously(first, canvasID: snapshot.id, expectedRevision: 0, requestID: legacyRequestID))
        XCTAssertEqual(try legacy.commitDocumentSynchronously(first, canvasID: snapshot.id, expectedRevision: 0, requestID: legacyRequestID), legacyReceipt)
        let legacyCurrent = try legacy.loadSynchronously(canvasID: snapshot.id)
        XCTAssertEqual(legacyCurrent.revision, 2)
        XCTAssertEqual(try CanvasFrameworkProjection.project(legacyCurrent, record: record).documents[0].nodes[0].text, "Second")
    }

    func testLegacyShapedWriteUsesNativeRepositoryHistoryAndRejectsStaleRevision() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-native-write-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let node = FloeCore.CanvasNode(kind: .stickyNote, text: "Before", position: .init(x: 0, y: 0), size: .init(width: 300, height: 200))
        let page = FloeCore.CanvasDocument(name: "Page", nodes: [node])
        let original = FloeCore.CanvasProject(id: UUID(), name: "Canvas", documents: [page], selectedDocumentID: page.id)
        let url = root.appendingPathComponent("Canvas.json")
        _ = try CanvasProjectFileWriter.shared.compareAndSwap(original, at: url, expectedRevision: 0,
            requireRevisionAdvance: false, allowCreateIfMissing: true)

        var candidate = original
        candidate.documents[0].nodes[0].text = "After"
        candidate.revision = original.revision + 1
        try CanvasFrameworkWriteAuthority.commit(candidate, at: url, expectedRevision: original.revision)
        let committed = try CanvasProjectFileWriter.shared.project(canvasID: original.id, at: url)
        XCTAssertEqual(committed.documents[0].nodes[0].text, "After")
        XCTAssertEqual(committed.revision, 1)
        XCTAssertNotNil(committed.canvasKitState)

        XCTAssertThrowsError(try CanvasFrameworkWriteAuthority.commit(candidate, at: url, expectedRevision: original.revision)) {
            XCTAssertTrue(CanvasProjectFileWriter.isRevisionConflict($0))
        }
        let record = PersonalContentRecord(id: original.id, kind: .canvas, title: original.name,
            createdAt: original.createdAt, modifiedAt: original.updatedAt, folders: [], relativePath: "Canvas.floeproject")
        let repo = CanvasFrameworkLegacyRepository(record: record, originalURL: url, root: root)
        XCTAssertEqual(try repo.historyAvailabilitySynchronously(canvasID: original.id).undoCount, 1)
        _ = try repo.undoSynchronously(canvasID: original.id, expectedRevision: 1, requestID: UUID())
        let undone = try CanvasProjectFileWriter.shared.project(canvasID: original.id, at: url)
        XCTAssertEqual(undone.documents[0].nodes[0].text, "Before")
        XCTAssertEqual(undone.revision, 2)
    }

    func testPrimaryReferenceActionsOpenExactServicesAndPersistChildReturnWithLockFence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-reference-actions-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let editor = CanvasEditorReference(projectID: UUID(), appliedRevision: 4, editorKind: "cad3D")
        let node = CanvasNodeSnapshot(content: .editor(editor), frame: .init(center: .zero, size: .init(width: 300, height: 200)))
        let sourceID = UUID()
        let source = CanvasNodeSnapshot(content: .text("Quoted original"), frame: .init(center: .init(x: 400, y: 0), size: .init(width: 300, height: 200)),
            isLocked: true, source: .init(sourceID: sourceID, fragment: "page:2", usedRevision: 8))
        let page = CanvasPageSnapshot(nodes: [node, source])
        let snapshot = CanvasSnapshot(name: "References", pages: [page])
        let repo = try FileCanvasRepository(root: root)
        try await repo.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        let probe = CanvasReferenceProbe()
        let store = CanvasEditorStore(canvasID: snapshot.id, services: .init(documentStore: repo, sourceOpening: probe, editorGateway: probe))
        await store.load()
        _ = try await CanvasFrameworkReferenceActions.perform(.openEditor, store: store,
            canvasID: snapshot.id, pageID: page.id, nodeID: node.id, revision: 0, isCurrent: { true })
        _ = try await CanvasFrameworkReferenceActions.perform(.openSource, store: store,
            canvasID: snapshot.id, pageID: page.id, nodeID: source.id, revision: 0, isCurrent: { true })
        let counts = await probe.counts()
        XCTAssertEqual(counts.0, 1); XCTAssertEqual(counts.1, 1)
        let receipt = try await CanvasFrameworkReferenceActions.perform(.applyEditor, store: store,
            canvasID: snapshot.id, pageID: page.id, nodeID: node.id, revision: 0, isCurrent: { true })
        XCTAssertEqual(receipt?.revision, 1)
        let reopened = try FileCanvasRepository(root: root)
        let saved = try await reopened.load(canvasID: snapshot.id)
        guard case .editor(let applied) = saved.pages[0].nodes.first(where: { $0.id == node.id })?.content else { return XCTFail("Missing editor reference") }
        XCTAssertEqual(applied.projectID, editor.projectID); XCTAssertEqual(applied.appliedRevision, 5)
        _ = try await repo.commit(.init(pageID: page.id, operations: [.setLocked(nodeID: node.id, isLocked: true)]),
            canvasID: snapshot.id, expectedRevision: 1, requestID: UUID())
        do {
            _ = try await CanvasFrameworkReferenceActions.perform(.openEditor, store: store,
                canvasID: snapshot.id, pageID: page.id, nodeID: node.id, revision: 2, isCurrent: { true })
            XCTFail("Locked node opened for editing")
        } catch {}
        let afterLock = await probe.counts(); XCTAssertEqual(afterLock.0, 1)
        do {
            _ = try await CanvasFrameworkReferenceActions.perform(.openSource, store: store,
                canvasID: snapshot.id, pageID: page.id, nodeID: source.id, revision: 2, isCurrent: { false })
            XCTFail("Cancelled owner opened a source")
        } catch is CancellationError {} catch { XCTFail("Expected owner cancellation: \(error)") }
    }

    func testFlowPortsFollowOldCardGeometryAndConnectionsPersistUndo() async throws {
        let output = FlowPort(name: "out", dataType: .string, direction: .output)
        let input = FlowPort(name: "in", dataType: .string, direction: .input)
        let source = FlowNode(kind: .source, name: "Input", ports: [output], position: .zero)
        let sink = FlowNode(kind: .output, name: "Output", ports: [input], position: .init(x: 600, y: 0))
        let graph = FlowGraph(nodes: [source, sink])
        var metadata: [String: String] = [:]
        CanvasFlowCardBinding(graphID: graph.id, nodeID: source.id).applied(to: &metadata)
        let card = CanvasNodeSnapshot(content: .text("Input"), frame: .init(center: .zero, size: .init(width: 200, height: 100)), metadata: metadata)
        let page = CanvasPageSnapshot(nodes: [card], flowGraphs: [graph])
        let snapshot = CanvasSnapshot(name: "Ports", pages: [page])
        let record = PersonalContentRecord(id: snapshot.id, kind: .canvas, title: snapshot.name,
            createdAt: snapshot.createdAt, modifiedAt: snapshot.updatedAt, folders: [], relativePath: "Ports.floeproject")
        var visible = try CanvasFrameworkProjection.project(snapshot, record: record).documents[0]
        visible.nodes[0].position = .init(x: 80, y: 30)
        let scene = CanvasFrameworkFlowPresentation.make(snapshot: snapshot, document: visible)
        let port = try XCTUnwrap(scene.ports.first { $0.value.id == output.id })
        XCTAssertEqual(port.point.x, 180); XCTAssertEqual(port.point.y, 30)
        XCTAssertEqual(port.canvasNodeID, card.id)
        XCTAssertEqual(scene.unboundNodes.count, 1)
        let batch = try CanvasFlowGraphEditing.connectPortsBatch(snapshot: snapshot, pageID: page.id,
            sourceNodeID: source.id, sourcePortID: output.id, destinationNodeID: sink.id, destinationPortID: input.id)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-flow-links-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repo = try FileCanvasRepository(root: root)
        try await repo.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        let receipt = try await repo.commitDocument(batch, canvasID: snapshot.id, expectedRevision: 0, requestID: UUID())
        let reopened = try FileCanvasRepository(root: root)
        let saved = try await reopened.load(canvasID: snapshot.id)
        XCTAssertEqual(saved.pages[0].flowGraphs[0].edges.count, 1)
        let rendered = CanvasFrameworkFlowPresentation.make(snapshot: saved, document: visible)
        XCTAssertEqual(rendered.edges.count, 1)
        XCTAssertEqual(rendered.edges.first?.value.sourcePortID, output.id)
        _ = try reopened.undoSynchronously(canvasID: snapshot.id, expectedRevision: receipt.revision, requestID: UUID())
        let undone = try await repo.load(canvasID: snapshot.id)
        XCTAssertTrue(undone.pages[0].flowGraphs[0].edges.isEmpty)
    }

    func testCopyForksCompletePayloadAndNeverAdoptsOriginalReceiptsOrMutableChild() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-native-copy-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let page = FloeCore.CanvasDocument(name: "Original", nodes: [.init(kind: .stickyNote, text: "Kept body", position: .init(x: 0, y: 0), size: .init(width: 300, height: 200))])
        let project = FloeCore.CanvasProject(id: UUID(), name: "Original", documents: [page], selectedDocumentID: page.id)
        let url = root.appendingPathComponent("Original.json")
        _ = try CanvasProjectFileWriter.shared.compareAndSwap(project, at: url, expectedRevision: 0,
            requireRevisionAdvance: false, allowCreateIfMissing: true)
        let record = PersonalContentRecord(id: project.id, kind: .canvas, title: project.name,
            createdAt: project.createdAt, modifiedAt: project.updatedAt, folders: [], relativePath: "Original.floeproject")
        let repo = CanvasFrameworkLegacyRepository(record: record, originalURL: url, root: root)
        let graph = FlowGraph(nodes: [.init(kind: .source, name: "Input")])
        let child = CanvasNodeSnapshot(content: .editor(.init(projectID: UUID(), appliedRevision: 3, editorKind: "cad3D")),
            frame: .init(center: .init(x: 400, y: 0), size: .init(width: 300, height: 200)))
        _ = try await repo.commitDocument(.init(operations: [.insertFlowGraph(pageID: page.id, graph: graph),
            .editPage(.init(pageID: page.id, operations: [.insertNode(child)]))]), canvasID: project.id, expectedRevision: 0, requestID: UUID())
        let original = try CanvasProjectFileWriter.shared.project(canvasID: project.id, at: url)
        let copyID = UUID()
        let copied = try CanvasFrameworkLegacyRepository.forkProject(original, newID: copyID, workspaceID: nil, name: "Copy")
        let copyURL = root.appendingPathComponent("Copy.json")
        _ = try CanvasProjectFileWriter.shared.compareAndSwap(copied, at: copyURL, expectedRevision: 0, requireRevisionAdvance: false, allowCreateIfMissing: true)
        var copyRecord = record; copyRecord.id = copyID
        let copyRepo = CanvasFrameworkLegacyRepository(record: copyRecord, originalURL: copyURL, root: root)
        let snapshot = try await copyRepo.load(canvasID: copyID)
        XCTAssertEqual(snapshot.id, copyID); XCTAssertEqual(snapshot.revision, 0)
        XCTAssertNotEqual(snapshot.pages[0].id, page.id)
        XCTAssertNotEqual(snapshot.pages[0].flowGraphs[0].id, graph.id)
        let copiedChild = try XCTUnwrap(snapshot.pages[0].nodes.first { if case .editor = $0.content { return true }; return false })
        XCTAssertEqual(copiedChild.metadata[CanvasFrameworkLegacyRepository.pendingEditorForkKey], "true")
        XCTAssertEqual(try copyRepo.historyAvailabilitySynchronously(canvasID: copyID), .init(undoCount: 0, redoCount: 0))
        let originalAfter = try CanvasProjectFileWriter.shared.project(canvasID: project.id, at: url)
        XCTAssertEqual(originalAfter, original)
        XCTAssertNotNil(copied.canvasKitState)
        let probe = CanvasReferenceProbe()
        let store = CanvasEditorStore(canvasID: copyID, services: .init(documentStore: copyRepo, editorGateway: probe))
        await store.load()
        do {
            _ = try await CanvasFrameworkReferenceActions.perform(.openEditor, store: store, canvasID: copyID,
                pageID: snapshot.pages[0].id, nodeID: copiedChild.id, revision: 0, isCurrent: { true })
            XCTFail("A copy opened the original mutable child")
        } catch {}
        let counts = await probe.counts(); XCTAssertEqual(counts.0, 0)
    }

    func testAssistantMarkdownCaptionEditKeepsFrameworkMediaSceneAndShapeAndReplays() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-md-envelope-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let size = FloeCore.CanvasSize(width: 300, height: 200)
        let media = FloeCore.CanvasNode(kind: .image, text: "Caption", position: .init(x: 0, y: 0), size: size,
            asset: .init(contentHash: "sha-original", localRelativePath: "Materials/photo.png", mimeType: "image/png", byteCount: 321),
            metadata: ["origin": "import"])
        let scene = FloeCore.CanvasNode(kind: .scene3D, text: "Scene", position: .init(x: 360, y: 0), size: size,
            scene3D: .init(objects: []), sourceURLs: [URL(string: "https://example.org/ref")!])
        let shape = FloeCore.CanvasNode(kind: .shape, text: "Shape", position: .init(x: 720, y: 0), size: size, shape: .diamond)
        let page = FloeCore.CanvasDocument(name: "Envelope", nodes: [media, scene, shape])
        let project = FloeCore.CanvasProject(id: UUID(), name: "Envelope", documents: [page], selectedDocumentID: page.id)
        let snapshot = try CanvasFrameworkProjection.snapshot(project)
        let record = PersonalContentRecord(id: project.id, kind: .canvas, title: project.name,
            createdAt: project.createdAt, modifiedAt: project.updatedAt, folders: [], relativePath: "Envelope.floeproject")
        let repository = try FileCanvasRepository(root: root.appendingPathComponent("Canvas"))
        try await repository.create(canvasID: project.id, snapshot: snapshot, requestID: UUID())

        let batch = CanvasEditBatch(pageID: page.id, scope: .wholeDocument, operations: page.nodes.map {
            .updateContent(nodeID: $0.id, content: .markdown(document: "Markdown " + $0.text, previewText: nil))
        })
        let requestID = UUID()
        let receipt = try await CanvasHostServices.edit(record: record, directory: root, batch: batch, expectedRevision: 0, requestID: requestID)
        XCTAssertEqual(receipt.revision, 1)
        let replay = try await CanvasHostServices.edit(record: record, directory: root, batch: batch, expectedRevision: 0, requestID: requestID)
        XCTAssertEqual(replay, receipt)

        let reopened = try FileCanvasRepository(root: root.appendingPathComponent("Canvas"))
        let saved = try await reopened.load(canvasID: project.id)
        XCTAssertEqual(saved.revision, 1)
        let projected = try CanvasFrameworkProjection.project(saved, record: record)
        for old in page.nodes {
            let updated = try XCTUnwrap(projected.documents[0].nodes.first { $0.id == old.id })
            XCTAssertEqual(updated.kind, old.kind)
            XCTAssertEqual(updated.asset, old.asset)
            XCTAssertEqual(updated.scene3D, old.scene3D)
            XCTAssertEqual(updated.shape, old.shape)
            XCTAssertEqual(updated.sourceURLs, old.sourceURLs)
            XCTAssertEqual(updated.metadata, old.metadata)
            XCTAssertEqual(updated.text, "Markdown " + old.text)
        }

        // Locking is a user ownership gesture, and replacing a native envelope
        // with media/child content is refused rather than flattened.
        XCTAssertThrowsError(try CanvasHostServices.assistantSafeBatch(
            .init(pageID: page.id, operations: [.setLocked(nodeID: media.id, isLocked: true)]), in: saved))
        XCTAssertThrowsError(try CanvasHostServices.assistantSafeBatch(
            .init(pageID: page.id, operations: [.updateContent(nodeID: media.id, content: .media(.init(id: UUID(), mimeType: "image/png")))]), in: saved))
        let finalRevision = try await reopened.load(canvasID: project.id).revision
        XCTAssertEqual(finalRevision, 1)
    }

    func testAssistantCommitDuringEditorReloadCannotBeLostOrRewound() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-race-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let node = CanvasNodeSnapshot(content: .text("Brief"), frame: .init(center: .zero, size: .init(width: 200, height: 100)))
        let page = CanvasPageSnapshot(nodes: [node])
        let snapshot = CanvasSnapshot(name: "Plan", pages: [page])
        let repository = try FileCanvasRepository(root: root)
        try await repository.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        let delayed = CanvasDelayedRead(repository)
        let store = CanvasEditorStore(canvasID: snapshot.id, services: .init(documentStore: delayed))
        await store.load()
        store.select(node.id)
        let edit = Task { @MainActor in
            await store.commit(CanvasEditBatch(pageID: page.id, operations: [.updateTitle(nodeID: node.id, title: "Mine")]), undoLabel: "Title")
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(5))
        while !(await delayed.waiting), ContinuousClock.now < deadline { await Task.yield() }
        guard await delayed.waiting else {
            await delayed.resume()
            await edit.value
            return XCTFail("The real commit failed to reach the read barrier")
        }
        XCTAssertTrue(store.isMutating)
        do {
            let assistant = try FileCanvasRepository(root: root)
            _ = try await assistant.commit(.init(pageID: page.id, operations: [.updateTitle(nodeID: node.id, title: "Reviewed")]),
                canvasID: snapshot.id, expectedRevision: 1, requestID: UUID())
            await store.refreshFromHost()
            XCTAssertEqual(store.revision, 2)
        } catch {
            await delayed.resume()
            await edit.value
            throw error
        }
        await delayed.resume()
        await edit.value
        XCTAssertFalse(store.isMutating)
        XCTAssertEqual(store.revision, 2)
        XCTAssertEqual(store.singleSelectedNode?.title, "Reviewed")
        XCTAssertTrue(store.canUndo)
        let saved = try await repository.load(canvasID: snapshot.id)
        XCTAssertEqual(saved.revision, store.revision)
        XCTAssertEqual(saved.pages[0].nodes[0].title, "Reviewed")
    }

    func testApplyEditorResultRebindsToFreshHostRevisionAfterAssistantCommit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("canvas-ref-rebind-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let editor = CanvasEditorReference(projectID: UUID(), appliedRevision: 4, editorKind: "cad3D")
        let node = CanvasNodeSnapshot(content: .editor(editor), frame: .init(center: .zero, size: .init(width: 300, height: 200)))
        let page = CanvasPageSnapshot(nodes: [node])
        let snapshot = CanvasSnapshot(name: "Rebind", pages: [page])
        let repo = try FileCanvasRepository(root: root)
        try await repo.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        let probe = CanvasReferenceProbe()
        let store = CanvasEditorStore(canvasID: snapshot.id, services: .init(documentStore: repo, editorGateway: probe))
        await store.load()
        XCTAssertEqual(store.revision, 0)

        // An assistant commit lands before the board's cached revision catches up.
        _ = try await repo.commit(.init(pageID: page.id, operations: [.updateTitle(nodeID: node.id, title: "Assistant rename")]),
            canvasID: snapshot.id, expectedRevision: 0, requestID: UUID())
        let receipt = try await CanvasFrameworkReferenceActions.perform(.applyEditor, store: store,
            canvasID: snapshot.id, pageID: page.id, nodeID: node.id, revision: 0, isCurrent: { true })
        XCTAssertEqual(receipt?.revision, 2)
        let saved = try await FileCanvasRepository(root: root).load(canvasID: snapshot.id)
        guard case .editor(let applied) = saved.pages[0].nodes[0].content else { return XCTFail("Missing editor content") }
        XCTAssertEqual(applied.appliedRevision, 5)
        XCTAssertEqual(saved.pages[0].nodes[0].title, "Assistant rename")
    }

    func testPrunedSelectionDropsDeletedNodesSoExportFallsBackToWholePage() {
        let kept = CanvasNodeSnapshot(content: .text("Kept"), frame: .init(center: .zero, size: .init(width: 200, height: 100)))
        let removedID = UUID()
        let page = CanvasPageSnapshot(nodes: [kept])
        XCTAssertEqual(CanvasModuleTools.prunedSelection([kept.id, removedID], on: page), [kept.id])
        XCTAssertTrue(CanvasModuleTools.prunedSelection([removedID], on: page).isEmpty)
    }
}
#endif
