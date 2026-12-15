#if canImport(UIKit)
import Foundation
import XCTest
import FloeCore
import FloeModels
import FloePersistence
import FloeTools
@testable import FloeWorkspace
@testable import FloeApp

@MainActor final class NextRoundFileChangeEvidenceTests: XCTestCase {
    private struct Fixture {
        let root: URL
        let run = UUID()
        let token = CancellationToken()
        var environment: WorkspaceToolEnvironment { .init(rootProvider: { [root] in root }) }
        var context: ToolContext { .init(runID: run, cancellation: token) }
        init() throws {
            root = FileManager.default.temporaryDirectory.appendingPathComponent("NativeDiff-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        }
        func close() {
            try? FileManager.default.removeItem(at: root)
            if let support = try? FloeArtifactStore.root() {
                try? FileManager.default.removeItem(at: support.appendingPathComponent("ChangeArtifacts/" + run.uuidString))
            }
        }
        func data(_ artifact: ToolArtifactReference) throws -> Data {
            let bytes = try Data(contentsOf: FloeArtifactStore.root().appendingPathComponent(artifact.relativePath))
            XCTAssertEqual(bytes.count, artifact.byteCount)
            XCTAssertEqual(FloeDigest.sha256Hex(bytes), artifact.sha256)
            return bytes
        }
    }

    func testFreshCreateHasNoPhantomRemovedOrTrailingBlankLine() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let output = try await WorkspaceCreateFileTool(environment: fixture.environment)
            .execute(.init(path: "new.txt", content: "one\ntwo\n"), context: fixture.context)
        let artifact = try XCTUnwrap(output.artifacts.first)
        XCTAssertEqual(artifact.mimeType, "text/x-diff")
        let diff = try NativeFileDiff(unifiedDiff: String(decoding: fixture.data(artifact), as: UTF8.self))
        XCTAssertEqual(diff.added, 2); XCTAssertEqual(diff.removed, 0)
        XCTAssertEqual(diff.changedLines.map(\.newNumber), [1, 2])
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("new.txt"), encoding: .utf8), "one\ntwo\n")
    }
    func testOverwriteReadsCompleteBaselineBeyondNormalReadPage() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let original = String(repeating: "a", count: 70_000) + "\n"
        let modified = String(repeating: "b", count: 70_000) + "\n"
        try Data(original.utf8).write(to: fixture.root.appendingPathComponent("long.txt"))
        let output = try await WorkspaceCreateFileTool(environment: fixture.environment)
            .execute(.init(path: "long.txt", content: modified, overwrite: true), context: fixture.context)
        let artifact = try XCTUnwrap(output.artifacts.first)
        XCTAssertEqual(artifact.mimeType, "text/x-diff")
        let diff = try NativeFileDiff(unifiedDiff: String(decoding: fixture.data(artifact), as: UTF8.self))
        XCTAssertEqual(diff.removed, 1); XCTAssertEqual(diff.added, 1)
        XCTAssertEqual(diff.changedLines.first?.content, String(repeating: "a", count: 70_000))
    }
    func testUnknownBinaryBaselineGivesSavedPreviewWithoutFakeAddedTotals() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let file = fixture.root.appendingPathComponent("old.txt")
        try Data([0, 1, 2, 3]).write(to: file)
        let output = try await WorkspaceCreateFileTool(environment: fixture.environment)
            .execute(.init(path: "old.txt", content: "saved", overwrite: true), context: fixture.context)
        let artifact = try XCTUnwrap(output.artifacts.first)
        XCTAssertEqual(artifact.mimeType, "application/vnd.floe.file-preview+json")
        let preview = try JSONDecoder().decode(WorkspaceFileChangePreview.self, from: fixture.data(artifact))
        XCTAssertEqual(preview.comparison, .baselineUnavailable); XCTAssertEqual(preview.text, "saved")
        XCTAssertEqual(preview.byteCount, 5); XCTAssertEqual(preview.sha256, FloeDigest.sha256Hex(Data("saved".utf8)))
        XCTAssertEqual(try Data(contentsOf: file), Data("saved".utf8))
    }
    func testBoundedComparisonPreservesCompleteFileAndExplicitPartialPreview() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let original = String(repeating: "old line abcdef\n", count: 2100)
        let modified = String(repeating: "new line abcdef\n", count: 2100)
        let file = fixture.root.appendingPathComponent("large.txt")
        try Data(original.utf8).write(to: file)
        let output = try await WorkspaceWriteFileTool(environment: fixture.environment)
            .execute(.init(path: "large.txt", content: modified, expectedSHA256: FloeDigest.sha256Hex(Data(original.utf8))), context: fixture.context)
        let artifact = try XCTUnwrap(output.artifacts.first)
        let preview = try JSONDecoder().decode(WorkspaceFileChangePreview.self, from: fixture.data(artifact))
        XCTAssertEqual(preview.comparison, .comparisonTooLarge); XCTAssertTrue(preview.truncated)
        XCTAssertEqual(preview.text, String(modified.prefix(24_000)))
        XCTAssertEqual(try Data(contentsOf: file), Data(modified.utf8))
        XCTAssertEqual(preview.byteCount, modified.utf8.count)
    }
    func testRealConflictLeavesFileAndEvidenceStoreUntouched() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let file = fixture.root.appendingPathComponent("kept.txt")
        try Data("kept".utf8).write(to: file)
        do {
            _ = try await WorkspaceWriteFileTool(environment: fixture.environment)
                .execute(.init(path: "kept.txt", content: "wrong", expectedSHA256: String(repeating: "0", count: 64)), context: fixture.context)
            XCTFail("A real revision conflict must fail before producing a Saved diff")
        } catch let error as WorkspaceToolError {
            guard case .conflict = error else { return XCTFail("Expected the existing real conflict error") }
        }
        XCTAssertEqual(try Data(contentsOf: file), Data("kept".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: try FloeArtifactStore.root().appendingPathComponent("ChangeArtifacts/" + fixture.run.uuidString).path))
    }
    func testCancelledWriteCannotBecomeComparisonUnavailableSuccess() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        fixture.token.cancel()
        do {
            _ = try await WorkspaceCreateFileTool(environment: fixture.environment)
                .execute(.init(path: "absent.txt", content: "wrong"), context: fixture.context)
            XCTFail("Cancellation must propagate")
        } catch { XCTAssertTrue(fixture.token.isCancelled) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent("absent.txt").path))
    }
    func testRemoteBaselineRequiresCompleteSameRevisionUTF8Bytes() {
        let bytes = Data("old".utf8)
        let first = NetworkWorkspaceFileMetadata(path: "remote", isDirectory: false, byteCount: 3, modifiedAt: nil, entityTag: "r1")
        var changed = first; changed.entityTag = "r2"
        var noToken = first; noToken.entityTag = nil
        XCTAssertEqual(WorkspaceFileChangeEvidence.remoteBaseline(bytes: bytes, before: first, after: first), "old")
        XCTAssertNil(WorkspaceFileChangeEvidence.remoteBaseline(bytes: bytes, before: first, after: changed))
        XCTAssertNil(WorkspaceFileChangeEvidence.remoteBaseline(bytes: bytes, before: noToken, after: noToken))
        XCTAssertNil(WorkspaceFileChangeEvidence.remoteBaseline(bytes: Data("ol".utf8), before: first, after: first))
        XCTAssertNil(WorkspaceFileChangeEvidence.remoteBaseline(bytes: Data([0, 1, 2]), before: first, after: first))
    }
    func testEOFAndNoOpEvidenceAreAccurate() throws {
        let text = try XCTUnwrap(WorkspaceFileChangeEvidence.diff(original: "one", modified: "one\n", label: "eof"))
        let diff = try NativeFileDiff(unifiedDiff: text)
        XCTAssertEqual(diff.added, 1); XCTAssertEqual(diff.removed, 1)
        XCTAssertEqual(diff.lines.filter { $0.kind == .noNewline }.count, 1)
        XCTAssertEqual(WorkspaceFileChangeEvidence.diff(original: "same", modified: "same", label: "same"), "")
        let fixture = try Fixture(); defer { fixture.close() }
        let refs = try WorkspaceFileChangeEvidence.artifacts(original: "same", modified: "same", path: "same.txt", runID: fixture.run)
        let preview = try JSONDecoder().decode(WorkspaceFileChangePreview.self, from: fixture.data(try XCTUnwrap(refs.first)))
        XCTAssertEqual(preview.comparison, .unchanged)
    }
    func testInlineDiffAdmissionRequiresActualNativeWriterRunAndDigestPath() {
        let run = UUID(), digest = String(repeating: "a", count: 64)
        var artifact = ToolArtifactReference(id: UUID(), relativePath: "ChangeArtifacts/\(run.uuidString)/\(digest).diff", mimeType: "text/x-diff", byteCount: 60, sha256: digest)
        XCTAssertTrue(ChatInlineContentCatalog.accepts(artifact, runID: run, tool: "workspace.writeFile"))
        XCTAssertFalse(ChatInlineContentCatalog.accepts(artifact, runID: UUID(), tool: "workspace.writeFile"))
        XCTAssertFalse(ChatInlineContentCatalog.accepts(artifact, runID: run, tool: "mcp.fake.writeFile"))
        artifact.relativePath = "ChangeArtifacts/\(run.uuidString)/wrong.diff"
        XCTAssertFalse(ChatInlineContentCatalog.accepts(artifact, runID: run, tool: "workspace.writeFile"))
    }
    func testSavedPreviewUsesExistingNoFollowAndHashVerifier() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        try Data([0, 1]).write(to: fixture.root.appendingPathComponent("old.txt"))
        let output = try await WorkspaceCreateFileTool(environment: fixture.environment)
            .execute(.init(path: "old.txt", content: "actual", overwrite: true), context: fixture.context)
        let artifact = try XCTUnwrap(output.artifacts.first), root = try FloeArtifactStore.root()
        let verified = try VerifiedChatInlineArtifact.load(artifact, runID: fixture.run, tool: "workspace.createFile", root: root)
        XCTAssertEqual(verified.data, try fixture.data(artifact))
        try Data("tampered".utf8).write(to: root.appendingPathComponent(artifact.relativePath))
        XCTAssertThrowsError(try VerifiedChatInlineArtifact.load(artifact, runID: fixture.run, tool: "workspace.createFile", root: root))
    }

    private func event(_ run: UUID, _ tool: String, _ output: ToolExecutionOutput, status: String = "ok",
                       workspaceID: UUID? = nil, outcomeUnknown: Bool = false) throws -> RunEventRecord {
        var fields = [
            "tool": tool, "id": UUID().uuidString, "status": status, "summary": output.summary,
            "artifactRefsJSON": String(decoding: try JSONEncoder().encode(output.artifacts), as: UTF8.self)
        ]
        fields["workspaceID"] = workspaceID?.uuidString
        if outcomeUnknown { fields["outcomeUnknown"] = "true" }
        return .init(runID: run, sequence: 1, kind: .toolResult,
                     payloadJSON: String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
    }

    func testReplyChangeListUsesActualSavedPathAndOrderedEvidence() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let path = #"note paths={"path":"other"} change=created saved=true.txt"#
        let create = try await WorkspaceCreateFileTool(environment: fixture.environment)
            .execute(.init(path: path, content: ""), context: fixture.context)
        let fill = try await WorkspaceWriteFileTool(environment: fixture.environment)
            .execute(.init(path: path, content: "actual", expectedSHA256: FloeDigest.sha256Hex(Data())), context: fixture.context)
        let unchanged = try await WorkspaceWriteFileTool(environment: fixture.environment)
            .execute(.init(path: path, content: "actual", expectedSHA256: FloeDigest.sha256Hex(Data("actual".utf8))), context: fixture.context)
        let root = try FloeArtifactStore.root()
        var changes = RunFileChangeList(runID: fixture.run, conversationID: UUID())
        changes.consume(try event(UUID(), "workspace.createFile", create), artifactRoot: root)
        changes.consume(try event(fixture.run, "workspace.createFile", create, status: "failed"), artifactRoot: root)
        changes.consume(try event(fixture.run, "workspace.readFile", create), artifactRoot: root)
        XCTAssertTrue(changes.changes.isEmpty)
        changes.consume(try event(fixture.run, "workspace.createFile", create), artifactRoot: root)
        changes.consume(try event(fixture.run, "workspace.writeFile", fill), artifactRoot: root)
        let stored = changes.changes
        XCTAssertEqual(stored.map(\.path), [path])
        XCTAssertEqual(stored.first?.action, .added)
        XCTAssertEqual(stored.first?.evidence.count, create.artifacts.count + fill.artifacts.count)
        changes.consume(try event(fixture.run, "workspace.writeFile", unchanged), artifactRoot: root)
        XCTAssertEqual(changes.changes, stored)
        let delete = try await WorkspaceDeleteFileTool(environment: fixture.environment)
            .execute(.init(path: path, recursive: false), context: fixture.context)
        changes.consume(try event(fixture.run, "workspace.deleteFile", delete), artifactRoot: root)
        XCTAssertTrue(changes.changes.isEmpty)
    }

    func testReplyChangeListHidesUnknownPathsAndDirectoriesAndDistinguishesRemoteCopies() throws {
        let run = UUID()
        var changes = RunFileChangeList(runID: run, conversationID: UUID())
        func receipt(_ summary: String) -> ToolExecutionOutput {
            .init(summary: summary, fullOutputSHA256: FloeDigest.sha256Hex(Data(summary.utf8)))
        }
        let digest = FloeDigest.sha256Hex(Data())
        changes.consume(try event(run, "workspace.writeFile", receipt("written=fallback bytes=0 sha256=\(digest) paths={} change=saved saved=true preview=unavailable")), artifactRoot: nil)
        changes.consume(try event(run, "workspace.deleteFile", receipt(#"deleted=folder recursive=true paths={"kind":"directory","path":"folder"}"#)), artifactRoot: nil)
        changes.consume(try event(run, "workspace.deleteFile", receipt("deleted=unconfirmed recursive=false network=true paths={}")), artifactRoot: nil)
        XCTAssertTrue(changes.changes.isEmpty)
        changes.consume(try event(run, "workspace.copyFile", receipt(#"copied=a -> b network=true paths={"change":"saved","from":"mount/a","kind":"file","path":"mount/b"}"#)), artifactRoot: nil)
        XCTAssertEqual(changes.changes.map(\.path), ["mount/b"])
        XCTAssertEqual(changes.changes.first?.action, .saved)
    }

    func testSamePathInTwoWorkspacesAndLegacyReceiptsKeepsEachHistory() async throws {
        let first = try Fixture(), second = try Fixture()
        defer { first.close(); second.close() }
        let ownerA = UUID(), ownerB = UUID()
        let path = "draft.txt"
        var a = first.context
        a.workspaceRootURL = first.root
        var b = a
        b.workspaceRootURL = second.root
        let create = WorkspaceCreateFileTool(environment: .init(rootProvider: { nil }))
        let localA = try await create.execute(.init(path: path, content: "first"), context: a)
        let localB = try await create.execute(.init(path: path, content: "second"), context: b)
        let root = try FloeArtifactStore.root()
        var changes = RunFileChangeList(runID: first.run, conversationID: UUID())
        changes.consume(try event(first.run, WorkspaceCreateFileTool.name, localA, workspaceID: ownerA), artifactRoot: root)
        changes.consume(try event(first.run, WorkspaceCreateFileTool.name, localB, workspaceID: ownerB), artifactRoot: root)
        changes.consume(try event(first.run, WorkspaceCreateFileTool.name, localA), artifactRoot: root)
        let ids = changes.changes.map(\.id)
        XCTAssertEqual(ids, [.path(path, workspaceID: ownerA), .path(path, workspaceID: ownerB), .path(path, workspaceID: nil)])
        let aEvidence = try XCTUnwrap(changes.changes.first { $0.id == .path(path, workspaceID: ownerA) })
        let bEvidence = try XCTUnwrap(changes.changes.first { $0.id == .path(path, workspaceID: ownerB) })
        XCTAssertNotEqual(aEvidence.evidence, bEvidence.evidence)

        let delete = WorkspaceDeleteFileTool(environment: .init(rootProvider: { nil }))
        let deleted = try await delete.execute(.init(path: path), context: b)
        changes.consume(try event(first.run, WorkspaceDeleteFileTool.name, deleted, workspaceID: ownerA, outcomeUnknown: true), artifactRoot: root)
        changes.consume(try event(first.run, WorkspaceDeleteFileTool.name, deleted, status: "failed", workspaceID: ownerA), artifactRoot: root)
        XCTAssertEqual(changes.changes.map(\.id), ids)
        changes.consume(try event(first.run, WorkspaceDeleteFileTool.name, deleted, workspaceID: ownerB), artifactRoot: root)
        XCTAssertEqual(changes.changes.map(\.id), [.path(path, workspaceID: ownerA), .path(path, workspaceID: nil)])
        XCTAssertEqual(try String(contentsOf: first.root.appendingPathComponent(path), encoding: .utf8), "first")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.root.appendingPathComponent(path).path))
    }

    func testEachReplyOwnsOnlyItsPrecedingSavedChangesAcrossPages() async throws {
        let conversation = UUID(), runID = UUID()
        let store = EphemeralRunStore(hostedConversationID: conversation)
        try await store.saveRun(RunRecord(id: runID, conversationID: conversation, state: "running", goal: "", startedAt: Date()))
        func saved(_ path: String) throws -> String {
            let digest = FloeDigest.sha256Hex(Data("x".utf8))
            let fields = ["id": UUID().uuidString, "tool": "workspace.writeFile", "status": "ok",
                          "summary": "written=\(path) bytes=1 sha256=\(digest) change=saved saved=true"]
            return String(decoding: try JSONEncoder().encode(fields), as: UTF8.self)
        }
        try await store.appendEvent(runID: runID, kind: .toolResult, payloadJSON: saved("first.txt"))
        let first = try await store.appendEvent(runID: runID, kind: .assistantText, payloadJSON: #"{"text":"first reply"}"#)
        for _ in 0..<105 { try await store.appendEvent(runID: runID, kind: .reasoning, payloadJSON: "{}") }
        try await store.appendEvent(runID: runID, kind: .toolResult, payloadJSON: saved("second.txt"))
        let second = try await store.appendEvent(runID: runID, kind: .assistantText, payloadJSON: #"{"text":"second reply"}"#)
        try await store.appendEvent(runID: runID, kind: .toolResult, payloadJSON: saved("later.txt"))
        let firstChanges = try await RunFileChangeList.load(runID: runID, conversationID: conversation, answerEventID: first.id, store: store)
        let secondChanges = try await RunFileChangeList.load(runID: runID, conversationID: conversation, answerEventID: second.id, store: store)
        let missing = try await RunFileChangeList.load(runID: runID, conversationID: conversation, answerEventID: UUID(), store: store)
        let wrongOwner = try await RunFileChangeList.load(runID: runID, conversationID: UUID(), answerEventID: second.id, store: store)
        XCTAssertEqual(firstChanges.map(\.path), ["first.txt"])
        XCTAssertEqual(secondChanges.map(\.path), ["second.txt"])
        XCTAssertTrue(missing.isEmpty)
        XCTAssertTrue(wrongOwner.isEmpty)
    }

    func testFileReversalRequiresOwnedReceiptAndRestoresOnlySelectedBytes() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let service = try fixture.environment.makeService()
        let before = "\u{FEFF}说明\r\nold\r\nlast"
        let after = "\u{FEFF}说明\r\nnew\r\nlast"
        let path = "报告.txt"
        try service.createFile(path, content: before)
        let result = try await WorkspaceWriteFileTool(environment: fixture.environment)
            .execute(.init(path: path, content: after, expectedSHA256: FloeDigest.sha256Hex(Data(before.utf8))),
                     context: fixture.context)
        let root = try FloeArtifactStore.root()
        var list = RunFileChangeList(runID: fixture.run, conversationID: UUID())
        list.consume(try event(fixture.run, "workspace.writeFile", result), artifactRoot: root)
        XCTAssertNil(list.changes.first?.reversal)
        let workspaceID = UUID()
        list.consume(try event(fixture.run, "workspace.writeFile", result, workspaceID: workspaceID), artifactRoot: root)
        let receipt = try XCTUnwrap(list.changes.last?.reversal)
        let diff = String(decoding: try fixture.data(receipt.ref), as: UTF8.self)
        try service.createFile("other.txt", content: after)
        XCTAssertThrowsError(try service.prepareReversal(path: "other.txt", diff: diff, receipt: receipt.revision))
        XCTAssertThrowsError(try service.prepareReversal(path: path, diff: diff.replacingOccurrences(of: "old", with: "fake"),
                                                        receipt: receipt.revision))
        let revision = try service.prepareReversal(path: path, diff: diff, receipt: receipt.revision)
        try service.restore(revision)
        XCTAssertEqual(Data(try service.readFileForEditing(path).text.utf8), Data(before.utf8))
        XCTAssertEqual(try service.readFileForEditing("other.txt").text, after)
        XCTAssertThrowsError(try service.restore(revision))
    }

    func testPatchReversalRejectsOpenDraftAndReplacementAfterPreview() async throws {
        let fixture = try Fixture(); defer { fixture.close() }
        let service = try fixture.environment.makeService()
        let path = "notes.md"
        try service.createFile(path, content: "one\n")
        let result = try await WorkspaceApplyPatchTool(environment: fixture.environment)
            .execute(.init(path: path, patch: "@@ -1 +1 @@\n-one\n+two\n"), context: fixture.context)
        var list = RunFileChangeList(runID: fixture.run, conversationID: UUID())
        list.consume(try event(fixture.run, "workspace.applyPatch", result, workspaceID: UUID()),
                     artifactRoot: try FloeArtifactStore.root())
        let receipt = try XCTUnwrap(list.changes.first?.reversal)
        let diff = String(decoding: try fixture.data(receipt.ref), as: UTF8.self)
        let revision = try service.prepareReversal(path: path, diff: diff, receipt: receipt.revision)
        let editor = IDENativeTextWorkspace(files: service)
        let opened = await editor.open(path)
        let buffer = try XCTUnwrap(opened)
        buffer.text = "my draft"
        XCTAssertThrowsError(try service.restore(revision))
        XCTAssertEqual(buffer.text, "my draft")
        XCTAssertEqual(try service.readFileForEditing(path).text, "two\n")
        XCTAssertTrue(editor.close(path, force: true))
        try service.writeFile(path, content: "two\n")
        XCTAssertThrowsError(try service.restore(revision), "A recreated file with identical bytes is a different revision")
        try service.writeFile(path, content: "human edit\n")
        XCTAssertThrowsError(try service.restore(revision))
        XCTAssertEqual(try service.readFileForEditing(path).text, "human edit\n")
    }
}
#endif
