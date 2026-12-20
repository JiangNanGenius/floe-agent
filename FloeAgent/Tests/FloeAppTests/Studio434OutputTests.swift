// FloeAppTests — A05 run-output card "Add to Current Project" regressions.
//
// Drives the real SQLite stores, runtime output seal, ChatInlineContentResolver,
// RunOutputSnapshotStore verifier and WorkspaceFileService streaming importer.
// Target membership: add `Tests/FloeAppTests/Studio434OutputTests.swift` to the
// explicit FloeAppTests source list in `FloeAgent/project.yml` (Main-owned).

#if canImport(UIKit)
import Foundation
import XCTest
import FloeCore
import FloeModels
import FloePersistence
import FloeTools
import FloeWorkspace
@testable import FloeApp

private final class Studio434LeaseProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var released: Int { lock.withLock { count } }
    func recordRelease() { lock.withLock { count += 1 } }
}

@MainActor
private final class Studio434ProjectFixture {
    let taskID = UUID()
    let callerRunID = UUID()
    let database: DatabaseManager
    let conversations: SQLiteConversationStore
    let runs: SQLiteRunStore
    let workspaces: SQLiteWorkspaceStore
    let base: URL
    let artifacts: URL
    let projectRoot: URL
    let probe = Studio434LeaseProbe()
    private(set) var projectRecord: WorkspaceRecord?

    init() async throws {
        database = try DatabaseManager.inMemory()
        conversations = SQLiteConversationStore(database: database)
        runs = SQLiteRunStore(database: database)
        workspaces = SQLiteWorkspaceStore(database: database)
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("Studio434Output-" + UUID().uuidString, isDirectory: true)
        artifacts = base.appendingPathComponent("artifacts", isDirectory: true)
        projectRoot = base.appendingPathComponent("LocalProject", isDirectory: true)
        try FileManager.default.createDirectory(at: artifacts, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: projectRoot, withIntermediateDirectories: true)
        try await database.migrate()
        try await conversations.saveConversation(.init(
            id: taskID, title: "Synthetic project chat", createdAt: Date(), updatedAt: Date()))
        try await runs.saveRun(.init(
            id: callerRunID, conversationID: taskID, state: "completed",
            goal: "Deliver", startedAt: Date(), endedAt: Date()))
        try await bindProject()
    }

    func close() {
        try? FileManager.default.removeItem(at: base)
    }

    @discardableResult
    func bindProject(target: WorkspaceTarget = .local, inspector: InspectorState = InspectorState()) async throws -> WorkspaceRecord {
        let bookmark = try projectRoot.bookmarkData(
            options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let record = WorkspaceRecord(
            id: UUID(), name: "LocalProject", rootBookmark: bookmark, activeTarget: target,
            inspectorState: inspector, kind: .project)
        try await workspaces.saveWorkspace(record)
        try await workspaces.assignConversation(workspaceID: record.id, conversationID: taskID)
        projectRecord = record
        return record
    }

    func makeImporter(
        conversations overrideConversations: (any ConversationStore)? = nil,
        runs overrideRuns: (any RunStore)? = nil
    ) -> WorkspaceProjectOutputImporter {
        WorkspaceProjectOutputImporter(
            conversations: overrideConversations ?? conversations,
            runs: overrideRuns ?? runs,
            workspaces: workspaces,
            acquireRoot: { [probe] record, _ in
                guard record.kind == .project, !record.rootBookmark.isEmpty else {
                    throw WorkspaceProjectImportError.noLocalProject
                }
                var stale = false
                let url = try URL(resolvingBookmarkData: record.rootBookmark, options: [],
                                  relativeTo: nil, bookmarkDataIsStale: &stale)
                guard url.startAccessingSecurityScopedResource() else {
                    throw WorkspaceProjectImportError.noLocalProject
                }
                return WorkspaceProjectRootLease(url: url, release: {
                    url.stopAccessingSecurityScopedResource()
                    probe.recordRelease()
                })
            },
            artifactRoot: artifacts
        )
    }

    func context(for receipt: RunOutputFile, conversationID: UUID? = nil) -> RunOutputReceiptContext {
        RunOutputReceiptContext(
            runID: receipt.runID, conversationID: conversationID ?? receipt.taskID,
            callID: receipt.producerCallID, toolName: receipt.producerTool)
    }

    @discardableResult
    func publish(runID: UUID? = nil, ownerID: UUID? = nil, status: String = "ok", unknown: Bool = false,
                 name: String = "notes.txt", mimeType: String = "text/plain",
                 bytes: Data = Data("你好 Floe🙂\n".utf8)) async throws -> RunOutputFile {
        let run = runID ?? callerRunID
        let task = ownerID ?? taskID
        if task != taskID {
            try await conversations.saveConversation(.init(
                id: task, title: "Foreign chat", createdAt: Date(), updatedAt: Date()))
        }
        if run != callerRunID || task != taskID {
            try await runs.saveRun(.init(
                id: run, conversationID: task, state: "completed", goal: "Foreign source",
                startedAt: Date(), endedAt: Date()))
        }
        let source = base.appendingPathComponent("source-" + UUID().uuidString + "-" + name)
        try bytes.write(to: source)
        let call = "producer-" + UUID().uuidString
        let context = ToolContext(runID: run, toolCallID: call, cancellation: CancellationToken(), conversationID: task)
        let draft = try RunOutputSnapshotStore.publish(.init(
            producerTool: "studio.run", slot: "deliverable",
            commit: .init(sourceURL: source, sha256: FloeDigest.sha256Hex(ofFileAt: source),
                          byteCount: bytes.count, displayName: name, mimeType: mimeType)),
            using: context, artifactRoot: artifacts)
        guard case .sealed(let sealed) = RunOutputSnapshotStore.seal(
            drafts: [draft], runID: run, taskID: task, environmentID: nil,
            callID: call, toolName: "studio.run"), let receipt = sealed.first else {
            throw FloeError.internalError("Fixture output did not seal")
        }
        let payload = [
            "tool": "studio.run", "id": call, "status": status,
            "outcomeUnknown": unknown ? "true" : "false",
            "outputFilesJSON": String(decoding: try JSONEncoder().encode([receipt]), as: UTF8.self)
        ]
        _ = try await runs.appendEvent(
            runID: run, kind: .toolResult,
            payloadJSON: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
        return receipt
    }

    func assertNoStagingLeftovers() {
        let enumerator = FileManager.default.enumerator(at: projectRoot, includingPropertiesForKeys: nil)
        let names = (enumerator?.allObjects as? [URL] ?? []).map(\.lastPathComponent)
        XCTAssertFalse(names.contains(where: { $0.hasPrefix(".floe-import-") }), "Staging files must be cleaned up")
    }
}

@MainActor
final class Studio434OutputTests: XCTestCase {
    private func assertProjectFailure(
        _ expected: WorkspaceProjectImportError,
        file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("Expected \(expected)", file: file, line: line)
        } catch let error as WorkspaceProjectImportError {
            XCTAssertEqual(error, expected, file: file, line: line)
        } catch {
            XCTFail("Expected \(expected), got \(error)", file: file, line: line)
        }
    }

    // MARK: - Real import, selected subdirectory, location and later reference

    func testImportsVerifiedOutputIntoProjectRootAndKeepsSourceReferenceable() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let text = "项目交付说明🙂\nSecond line\n"
        let bytes = Data(text.utf8)
        let receipt = try await fixture.publish(bytes: bytes)
        let importer = fixture.makeImporter()
        let target = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)
        XCTAssertEqual(target.workspaceID, fixture.projectRecord?.id)
        XCTAssertEqual(target.projectName, "LocalProject")
        XCTAssertNil(target.selectedSubdirectory)
        XCTAssertEqual(fixture.probe.released, 1, "Preflight releases the resolved root")

        let outcome = try await importer.importOutput(
            receipt: receipt, context: fixture.context(for: receipt),
            fileName: "notes.txt", subdirectory: "",
            target: target, activeConversationID: fixture.taskID)
        XCTAssertEqual(outcome.importedPath, "notes.txt")
        XCTAssertEqual(outcome.bytesWritten, bytes.count)
        XCTAssertEqual(outcome.sha256, receipt.sha256)

        let destination = fixture.projectRoot.appendingPathComponent("notes.txt")
        XCTAssertEqual(try Data(contentsOf: destination), bytes)
        guard case .verified(let snapshot) = RunOutputSnapshotStore.verify(receipt, artifactRoot: fixture.artifacts) else {
            return XCTFail("Immutable source snapshot must remain intact")
        }
        XCTAssertEqual(try Data(contentsOf: snapshot), bytes)
        XCTAssertEqual(fixture.probe.released, 2, "The import reacquires and releases a distinct lease")

        // Subsequent workspace-relative reference resolves through the real guard.
        let service = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: fixture.projectRoot))
        XCTAssertEqual(try service.readFile("notes.txt").text, text)
        fixture.assertNoStagingLeftovers()
    }

    func testImportReplayReusesOriginalAndPreservesSubsequentEditorChanges() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let receipt = try await fixture.publish(bytes: Data("Draft".utf8))
        let importer = fixture.makeImporter()
        let target = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)
        let context = fixture.context(for: receipt)
        func save() async throws -> WorkspaceOutputImportOutcome {
            try await importer.importOutput(receipt: receipt, context: context,
                fileName: "quote.md", subdirectory: "", target: target, activeConversationID: fixture.taskID)
        }
        let original = try await save()
        let replay = try await save()
        XCTAssertEqual(original, replay)
        let url = fixture.projectRoot.appendingPathComponent("quote.md")
        try Data("Manual revision".utf8).write(to: url, options: .atomic)
        let prior = try await fixture.makeImporter().previousImport(receipt: receipt, context: context,
            target: target, activeConversationID: fixture.taskID)
        XCTAssertEqual(prior, "quote.md")
        do { _ = try await save(); XCTFail("Cannot overwrite manual revision") } catch {}
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "Manual revision")
        fixture.assertNoStagingLeftovers()
    }

    func testSelectedSubdirectoryAndCollisionSuggestionNeverOverwriteExistingFile() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let docs = fixture.projectRoot.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        let existing = docs.appendingPathComponent("report.pdf")
        try Data("user-original".utf8).write(to: existing)
        try await fixture.bindProject(inspector: InspectorState(isExpanded: true, selectedRelativePath: "docs/report.pdf"))

        let receipt = try await fixture.publish(
            name: "report.pdf", mimeType: "application/pdf", bytes: Data("%PDF-1.7\nnew".utf8))
        let importer = fixture.makeImporter()
        let target = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)
        XCTAssertEqual(target.selectedSubdirectory, "docs")
        XCTAssertTrue(importer.destinationExists(fileName: "report.pdf", subdirectory: "docs", target: target))
        XCTAssertEqual(importer.suggestedFileName(for: receipt, subdirectory: "docs", target: target), "report-2.pdf")
        XCTAssertEqual(importer.suggestedFileName(for: receipt, subdirectory: "", target: target), "report.pdf")

        await assertProjectFailure(.destinationExists) {
            _ = try await importer.importOutput(
                receipt: receipt, context: fixture.context(for: receipt),
                fileName: "report.pdf", subdirectory: "docs",
                target: target, activeConversationID: fixture.taskID)
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("user-original".utf8))
        XCTAssertEqual(fixture.probe.released, 2, "Both preflight and failed commit release their leases")

        let outcome = try await importer.importOutput(
            receipt: receipt, context: fixture.context(for: receipt),
            fileName: "report-2.pdf", subdirectory: "docs",
            target: target, activeConversationID: fixture.taskID)
        XCTAssertEqual(outcome.importedPath, "docs/report-2.pdf")
        XCTAssertEqual(try Data(contentsOf: docs.appendingPathComponent("report-2.pdf")), Data("%PDF-1.7\nnew".utf8))
        XCTAssertEqual(try Data(contentsOf: existing), Data("user-original".utf8))
        fixture.assertNoStagingLeftovers()
    }

    // MARK: - Cross-task, forgery, stale task selection and uncertain results

    func testForeignRunForgedReceiptAndSwitchedActiveTaskAreRejected() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let foreign = try await fixture.publish(runID: UUID(), ownerID: UUID())
        let importer = fixture.makeImporter()
        let target = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)

        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: foreign, context: fixture.context(for: foreign, conversationID: fixture.taskID),
                fileName: "foreign.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }

        let own = try await fixture.publish()
        var renamed = own
        renamed.displayName = "renamed.txt"
        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: renamed, context: fixture.context(for: own),
                fileName: "renamed.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }

        var wrongDigest = own
        wrongDigest.sha256 = String(repeating: "b", count: 64)
        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: wrongDigest, context: fixture.context(for: own),
                fileName: "digest.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }

        var forgedID = own
        forgedID.outputID = String(repeating: "a", count: 64)
        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: forgedID, context: fixture.context(for: own),
                fileName: "forged.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }

        // A background card from task A cannot write while the user is in task B.
        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: own, context: fixture.context(for: own),
                fileName: "late.txt", subdirectory: "",
                target: target, activeConversationID: UUID())
        }
        await assertProjectFailure(.unauthorized) {
            _ = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: UUID())
        }

        let failed = try await fixture.publish(status: "failed")
        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: failed, context: fixture.context(for: failed),
                fileName: "failed.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }
        let unknown = try await fixture.publish(unknown: true)
        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: unknown, context: fixture.context(for: unknown),
                fileName: "unknown.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.projectRoot.appendingPathComponent("late.txt").path))
        fixture.assertNoStagingLeftovers()
    }

    // MARK: - Temporary sessions, private task dirs, unbound and host workspaces

    func testTemporaryPrivateUnboundAndHostWorkspacesAreDisabled() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let receipt = try await fixture.publish()
        let importer = fixture.makeImporter()

        // Real RAM-only temporary conversation store.
        let temporaryID = UUID()
        let ephemeral = EphemeralConversationStore(record: .init(
            id: temporaryID, title: "Temp", createdAt: Date(), updatedAt: Date(), purpose: .temporary))
        let temporaryImporter = fixture.makeImporter(conversations: ephemeral)
        await assertProjectFailure(.temporaryUnavailable) {
            _ = try await temporaryImporter.resolveTarget(taskID: temporaryID, activeConversationID: temporaryID)
        }

        // App-owned private chat directory is not a local project.
        let privateID = UUID()
        try await fixture.conversations.saveConversation(.init(
            id: privateID, title: "Private chat", createdAt: Date(), updatedAt: Date()))
        let privateRecord = try await fixture.workspaces.ensureWorkspace(
            conversationID: privateID, title: "Private chat")
        XCTAssertEqual(privateRecord.kind, .privateTask)
        await assertProjectFailure(.noLocalProject) {
            _ = try await importer.resolveTarget(taskID: privateID, activeConversationID: privateID)
        }

        // Legacy unbound conversation must never silently create or pick a workspace.
        let unboundID = UUID()
        try await fixture.conversations.saveConversation(.init(
            id: unboundID, title: "Unbound", createdAt: Date(), updatedAt: Date()))
        await assertProjectFailure(.noLocalProject) {
            _ = try await importer.resolveTarget(taskID: unboundID, activeConversationID: unboundID)
        }
        let unboundWorkspaceID = try await fixture.workspaces.workspaceID(conversationID: unboundID)
        XCTAssertNil(unboundWorkspaceID)

        // Host-targeted project is not a writable local project.
        let remote = UUID()
        try await RemoteHostStore(database: fixture.database).saveHost(
            id: remote, displayName: "Remote", address: "test.invalid", port: 22,
            user: "fixture", authJSON: "{}", jumpChainJSON: "[]", hostKeyPolicy: "strict",
            allowsLegacyAlgorithms: false, vncEndpointJSON: nil)
        try await fixture.bindProject(target: .host(remote))
        await assertProjectFailure(.noLocalProject) {
            _ = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.projectRoot.appendingPathComponent("notes.txt").path))
    }

    // MARK: - Directory escape, virtual mounts, secrets, symlinks and names

    func testDestinationEscapeVirtualRootsSecretsSymlinksAndInvalidNamesAreRejected() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let receipt = try await fixture.publish()
        let importer = fixture.makeImporter()
        let target = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)

        let badDirectories = [
            "../escape", "/abs", "~/x", "docs/../../escape", "Network/share",
            "Mounts/external", "Cloud/remote", "a\\b", "docs\nx", ".ssh", ".git"
        ]
        for directory in badDirectories {
            await assertProjectFailure(.invalidSubdirectory) {
                _ = try await importer.importOutput(
                    receipt: receipt, context: fixture.context(for: receipt),
                    fileName: "escape.txt", subdirectory: directory,
                    target: target, activeConversationID: fixture.taskID)
            }
        }
        let badNames = ["", ".", "..", ".hidden", "a/b.txt", "a\\b.txt", "bad\nname.txt", "id_rsa", "server.pem", String(repeating: "a", count: 256)]
        for name in badNames {
            await assertProjectFailure(.invalidFileName) {
                _ = try await importer.importOutput(
                    receipt: receipt, context: fixture.context(for: receipt),
                    fileName: name, subdirectory: "",
                    target: target, activeConversationID: fixture.taskID)
            }
        }

        // A symlink component is refused even when its target stays inside the project.
        let realDir = fixture.projectRoot.appendingPathComponent("real", isDirectory: true)
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let link = fixture.projectRoot.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: realDir)
        await assertProjectFailure(.invalidSubdirectory) {
            _ = try await importer.importOutput(
                receipt: receipt, context: fixture.context(for: receipt),
                fileName: "via-link.txt", subdirectory: "alias",
                target: target, activeConversationID: fixture.taskID)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: realDir.appendingPathComponent("via-link.txt").path))

        // A symlinked inspector selection is never offered as a target subdirectory.
        try await fixture.bindProject(inspector: InspectorState(isExpanded: true, selectedRelativePath: "alias"))
        let symlinkTarget = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)
        XCTAssertNil(symlinkTarget.selectedSubdirectory)

        // Escape outside the root through a symlinked inspector selection is also ignored.
        let outside = fixture.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let outsideLink = fixture.projectRoot.appendingPathComponent("outside-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: outsideLink, withDestinationURL: outside)
        try await fixture.bindProject(inspector: InspectorState(isExpanded: true, selectedRelativePath: "outside-link"))
        let escapedTarget = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)
        XCTAssertNil(escapedTarget.selectedSubdirectory)
        fixture.assertNoStagingLeftovers()
    }

    // MARK: - Tampered, missing and empty snapshots

    func testTamperedMissingAndEmptySnapshotsNeverBecomeProjectFiles() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let importer = fixture.makeImporter()
        let target = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)

        let receipt = try await fixture.publish()
        let snapshot = fixture.artifacts.appendingPathComponent(receipt.relativePath)
        try Data(repeating: 88, count: receipt.byteCount).write(to: snapshot)
        await assertProjectFailure(.snapshotUnavailable) {
            _ = try await importer.importOutput(
                receipt: receipt, context: fixture.context(for: receipt),
                fileName: "tampered.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }
        try FileManager.default.removeItem(at: snapshot)
        await assertProjectFailure(.snapshotUnavailable) {
            _ = try await importer.importOutput(
                receipt: receipt, context: fixture.context(for: receipt),
                fileName: "missing.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }

        let empty = try await fixture.publish(bytes: Data())
        await assertProjectFailure(.emptyOrOversized) {
            _ = try await importer.importOutput(
                receipt: empty, context: fixture.context(for: empty),
                fileName: "empty.txt", subdirectory: "",
                target: target, activeConversationID: fixture.taskID)
        }
        fixture.assertNoStagingLeftovers()
    }

    // MARK: - Rebinding during sheet presentation and shared tool parity

    func testRebindingProjectAfterTargetResolutionPreventsCommitToStaleRoot() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let receipt = try await fixture.publish()
        let importer = fixture.makeImporter()
        let staleTarget = try await importer.resolveTarget(taskID: fixture.taskID, activeConversationID: fixture.taskID)

        let otherRoot = fixture.base.appendingPathComponent("OtherProject", isDirectory: true)
        try FileManager.default.createDirectory(at: otherRoot, withIntermediateDirectories: true)
        let bookmark = try otherRoot.bookmarkData(options: .minimalBookmark)
        let other = WorkspaceRecord(id: UUID(), name: "OtherProject", rootBookmark: bookmark, kind: .project)
        try await fixture.workspaces.saveWorkspace(other)
        try await fixture.workspaces.assignConversation(workspaceID: other.id, conversationID: fixture.taskID)

        await assertProjectFailure(.unauthorized) {
            _ = try await importer.importOutput(
                receipt: receipt, context: fixture.context(for: receipt),
                fileName: "stale.txt", subdirectory: "",
                target: staleTarget, activeConversationID: fixture.taskID)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.projectRoot.appendingPathComponent("stale.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherRoot.appendingPathComponent("stale.txt").path))
    }

    func testAgentToolKeepsExistingAuthorityChecksWhileSharingImportCore() async throws {
        let fixture = try await Studio434ProjectFixture()
        defer { fixture.close() }
        let previousRunID = UUID()
        let receipt = try await fixture.publish(runID: previousRunID)
        let tool = WorkspaceImportOutputTool(conversations: fixture.conversations, runs: fixture.runs, artifactRoot: fixture.artifacts)
        let args = try JSONSerialization.data(withJSONObject: [
            "runID": previousRunID.uuidString, "outputID": receipt.outputID, "path": "Imported/notes.txt"
        ])
        var context = ToolContext(
            runID: fixture.callerRunID, toolCallID: "import-ui-parity", approvalGrantID: UUID(),
            allowedToolNames: [WorkspaceImportOutputTool.name], workspaceRootURL: fixture.projectRoot,
            cancellation: CancellationToken(), conversationID: fixture.taskID,
            frozenEffectiveCatalogNames: [WorkspaceImportOutputTool.name])
        context.executionToolName = WorkspaceImportOutputTool.name
        let output = try await AnyAgentTool(tool).run(args, context)
        let response = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.summary.utf8)) as? [String: Any])
        XCTAssertEqual(response["importedPath"] as? String, "Imported/notes.txt")
        XCTAssertEqual(response["sourcePreserved"] as? Bool, true)
        XCTAssertEqual(
            try Data(contentsOf: fixture.projectRoot.appendingPathComponent("Imported/notes.txt")),
            try Data(contentsOf: fixture.artifacts.appendingPathComponent(receipt.relativePath)))

        // Missing approval grant and extra model-supplied source authority still fail.
        var unapproved = context
        unapproved.approvalGrantID = nil
        unapproved.toolCallID = "import-ui-parity-2"
        do {
            _ = try await AnyAgentTool(tool).run(args, unapproved)
            XCTFail("Unapproved context must fail")
        } catch {}
        let extra = try JSONSerialization.data(withJSONObject: [
            "runID": previousRunID.uuidString, "outputID": receipt.outputID,
            "path": "forged.txt", "sourcePath": "/etc/passwd"
        ])
        do {
            _ = try await AnyAgentTool(tool).run(extra, context)
            XCTFail("Extra source authority must fail")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.projectRoot.appendingPathComponent("forged.txt").path))
    }

    func testCardAvailabilityPolicyHonorsTaskSourceTemporaryAndOutcomeCertainty() {
        let task = UUID()
        XCTAssertTrue(RunOutputProjectImportPolicy.isAvailable(
            allowsProjectImport: true, isTemporary: false, taskID: task))
        XCTAssertFalse(RunOutputProjectImportPolicy.isAvailable(
            allowsProjectImport: false, isTemporary: false, taskID: task))
        XCTAssertFalse(RunOutputProjectImportPolicy.isAvailable(
            allowsProjectImport: true, isTemporary: true, taskID: task))
        XCTAssertFalse(RunOutputProjectImportPolicy.isAvailable(
            allowsProjectImport: true, isTemporary: false, taskID: nil))

        for status in ["ok", "completed", "succeeded"] {
            XCTAssertTrue(ToolCallCardView(name: "studio.run", status: status, outcomeUnknown: false).allowsOutputProjectImport)
            XCTAssertFalse(ToolCallCardView(name: "studio.run", status: status, outcomeUnknown: true).allowsOutputProjectImport)
        }
        for status in ["pending", "running", "failed", "error", "needsUser"] {
            XCTAssertFalse(ToolCallCardView(name: "studio.run", status: status).allowsOutputProjectImport, status)
        }
    }
}
#endif
