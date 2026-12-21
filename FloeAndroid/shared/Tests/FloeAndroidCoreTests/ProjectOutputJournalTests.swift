// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import FloeCore
import FloeModels
import FloePersistence
import FloeTools
import FloeWorkspace
import FloeAgentRuntime
@testable import FloeAndroidCore

final class ProjectOutputJournalTests: XCTestCase {
    private struct WorkspaceFixture {
        let container: URL
        let root: URL
        let journalURL: URL
        let workspaceID: UUID
        let taskID: UUID
        let outputID: String
        let bytes: Data
        let digest: String
        let source: URL
        let service: WorkspaceFileService

        func ledger() throws -> ProjectOutputImportLedger {
            try ProjectOutputImportLedger(journalURL: journalURL, workspaceID: workspaceID,
                                          taskID: taskID, rootURL: root)
        }
    }

    private func makeWorkspace(fileName: String = "quote.md",
                               text: String = "报价单\n") throws -> WorkspaceFixture {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("output-journal-\(UUID().uuidString)", isDirectory: true)
        let root = container.appendingPathComponent("workspace", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let bytes = Data(text.utf8)
        let source = container.appendingPathComponent("snapshot-\(fileName)")
        try bytes.write(to: source)
        return WorkspaceFixture(
            container: container, root: root,
            journalURL: container.appendingPathComponent("FloeAgent/project-imports.sqlite"),
            workspaceID: UUID(), taskID: UUID(), outputID: String(repeating: "a", count: 64),
            bytes: bytes, digest: FloeDigest.sha256Hex(bytes), source: source,
            service: WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root)))
    }

    private func importAndConfirm(_ fixture: WorkspaceFixture, path: String,
                                  ledger: ProjectOutputImportLedger? = nil) throws -> ProjectOutputJournal.Binding {
        let active = try ledger ?? fixture.ledger()
        _ = try fixture.service.importUserFile(
            from: fixture.source, to: path, expectedSHA256: fixture.digest,
            recordStagedFile: {
                try active.stage(outputID: fixture.outputID, digest: fixture.digest, path: path, stagedFile: $0)
            })
        let binding = try XCTUnwrap(try active.journal.binding(
            task: fixture.taskID, root: active.rootID, output: fixture.outputID, digest: fixture.digest, path: path))
        let digest = try active.confirm(binding, path: path, service: fixture.service, isCancelled: { false })
        XCTAssertEqual(digest, fixture.digest)
        let confirmed = try XCTUnwrap(try active.journal.binding(
            task: fixture.taskID, root: active.rootID, output: fixture.outputID, digest: fixture.digest, path: path))
        XCTAssertTrue(confirmed.completed)
        return confirmed
    }

    private func assertNoStagingLeftovers(in root: URL, file: StaticString = #filePath, line: UInt = #line) {
        let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)
        let leftovers = (enumerator?.allObjects as? [URL] ?? []).filter { $0.lastPathComponent.hasPrefix(".floe-import-") }
        XCTAssertTrue(leftovers.isEmpty, "Staging files must be cleaned up", file: file, line: line)
    }

    func testSameContentCopyCannotImpersonateCommittedImport() throws {
        let fixture = try makeWorkspace()
        defer { try? FileManager.default.removeItem(at: fixture.container) }
        let binding = try importAndConfirm(fixture, path: "quote.md")
        let copy = fixture.root.appendingPathComponent("copy.md")
        try FileManager.default.copyItem(at: fixture.root.appendingPathComponent("quote.md"), to: copy)

        let journal = try ProjectOutputJournal(url: fixture.journalURL)
        XCTAssertThrowsError(try journal.confirm(binding, at: copy) {
            try FloeDigest.sha256Hex(ofFileAt: $0)
        }) { XCTAssertEqual($0 as? ProjectOutputJournalError, .idConflict) }
        XCTAssertEqual(try journal.bindings(task: fixture.taskID, root: ProjectOutputJournal.rootID(fixture.root),
                                            output: fixture.outputID, digest: fixture.digest), [binding])
    }

    func testCommitBeforeIndexInterruptionRetriesIntoSameFileAndRepairsOrigin() async throws {
        let fixture = try makeWorkspace(fileName: "report.md", text: "v1\n")
        defer { try? FileManager.default.removeItem(at: fixture.container) }
        let first = try fixture.ledger()
        // Crash window: recordStagedFile committed the binding, moveItem
        // landed the file, but neither confirm nor ProjectOutputOrigin ran.
        _ = try fixture.service.importUserFile(
            from: fixture.source, to: "report.md", expectedSHA256: fixture.digest,
            recordStagedFile: {
                try first.stage(outputID: fixture.outputID, digest: fixture.digest, path: "report.md", stagedFile: $0)
            })
        let stagedBinding = try XCTUnwrap(try first.journal.binding(
            task: fixture.taskID, root: first.rootID, output: fixture.outputID,
            digest: fixture.digest, path: "report.md"))
        XCTAssertFalse(stagedBinding.completed)

        // User edits in place before the retry (same inode, new bytes).
        let destination = fixture.root.appendingPathComponent("report.md")
        let handle = try FileHandle(forWritingTo: destination)
        _ = try handle.seekToEnd()
        try handle.write(contentsOf: Data("v2-user\n".utf8))
        try handle.close()

        // Process restart: a fresh ledger over the same SQLite journal.
        let reopened = try fixture.ledger()
        let recovered = try XCTUnwrap(try reopened.lookup(
            path: "report.md", outputID: fixture.outputID, digest: fixture.digest,
            service: fixture.service, isCancelled: { false }))
        XCTAssertTrue(recovered.completed)
        XCTAssertEqual(recovered.identity, stagedBinding.identity)
        XCTAssertEqual(try Data(contentsOf: destination), Data("v1\nv2-user\n".utf8))

        // Source index repair against the real GRDB DatabaseManager.
        let storage = try makeStorageRoot()
        defer { try? FileManager.default.removeItem(at: storage.rootURL) }
        let database = try DatabaseManager(path: storage.databaseURL)
        try await database.migrate()
        try await seedProject(database: database, projectID: fixture.workspaceID, taskID: fixture.taskID)
        try await reopened.repairOrigin(database: database, runID: UUID(),
                                        path: "report.md", isProject: true)
        let count = try await database.reader { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM android_project_output_origins WHERE relative_path = 'report.md'")
        }
        XCTAssertEqual(count, 1)
        assertNoStagingLeftovers(in: fixture.root)
    }

    func testProjectOriginRepairIsIdempotentAndRefusesRevokedOwnership() async throws {
        let storage = try makeStorageRoot()
        defer { try? FileManager.default.removeItem(at: storage.rootURL) }
        let database = try DatabaseManager(path: storage.databaseURL)
        try await database.migrate()
        let projectID = UUID()
        let otherProjectID = UUID()
        let taskID = UUID()
        try await seedProject(database: database, projectID: projectID, taskID: taskID)
        try await seedProject(database: database, projectID: otherProjectID, taskID: nil)
        let runID = UUID()

        let initial = try await ProjectOutputOrigin.record(database: database, workspaceID: projectID,
                                                           taskID: taskID, runID: runID, path: "a.md")
        XCTAssertTrue(initial)
        // Simulate the interrupted-index retry: deleting the navigation row
        // and recording again restores exactly one row.
        try await database.writer { db in
            try db.execute(sql: "DELETE FROM android_project_output_origins WHERE workspace_id = ?", arguments: [projectID.uuidString])
        }
        let repaired = try await ProjectOutputOrigin.record(database: database, workspaceID: projectID,
                                                            taskID: taskID, runID: runID, path: "a.md")
        XCTAssertTrue(repaired)

        // Rebinding the task away from the project revokes the origin write.
        try await database.writer { db in
            try db.execute(sql: "UPDATE conversation_workspace_ownership SET workspace_id = ? WHERE conversation_id = ?",
                           arguments: [otherProjectID.uuidString, taskID.uuidString])
        }
        let revoked = try await ProjectOutputOrigin.record(database: database, workspaceID: projectID,
                                                           taskID: taskID, runID: runID, path: "a.md")
        XCTAssertFalse(revoked)
        let rows = try await database.reader { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM android_project_output_origins WHERE workspace_id = ?",
                             arguments: [projectID.uuidString])
        }
        XCTAssertEqual(rows, 0, "Detach trigger and revoked repair must leave no stale origin")
    }

    func testEditorSaveMoveCopyAndDeleteKeepOrDisplaceLineage() throws {
        let fixture = try makeWorkspace(fileName: "notes.md", text: "draft\n")
        defer { try? FileManager.default.removeItem(at: fixture.container) }
        let original = try importAndConfirm(fixture, path: "notes.md")

        // Cold restart, then an atomic editor save (new inode) through the
        // real WorkspaceFileService mutation hub.
        let reopened = try fixture.ledger()
        let before = try fixture.service.metadata("notes.md")
        _ = try fixture.service.writeFile("notes.md", content: "edited in IDE\n",
                                          expectedMtime: before.mtime, expectedSHA256: before.sha256)
        let recovered = try XCTUnwrap(try reopened.lookup(
            path: "notes.md", outputID: fixture.outputID, digest: fixture.digest,
            service: fixture.service, isCancelled: { false }))
        XCTAssertNotEqual(recovered.identity, original.identity)
        XCTAssertEqual(try String(contentsOf: fixture.root.appendingPathComponent("notes.md"), encoding: .utf8),
                       "edited in IDE\n")
        XCTAssertEqual(recovered.currentDigest, FloeDigest.sha256Hex(Data("edited in IDE\n".utf8)))

        // Move relocates the binding; the old path no longer resolves to it.
        try fixture.service.move("notes.md", to: "archive/notes.md")
        XCTAssertNil(try reopened.lookup(path: "notes.md", outputID: fixture.outputID, digest: fixture.digest,
                                         service: fixture.service, isCancelled: { false }))
        XCTAssertNotNil(try reopened.lookup(path: "archive/notes.md", outputID: fixture.outputID, digest: fixture.digest,
                                            service: fixture.service, isCancelled: { false }))

        // Copy does not inherit the import binding.
        try fixture.service.copy("archive/notes.md", to: "copy.md")
        XCTAssertNil(try reopened.lookup(path: "copy.md", outputID: fixture.outputID, digest: fixture.digest,
                                         service: fixture.service, isCancelled: { false }))

        // Delete removes the binding; a later identical-byte file at the old
        // path is unbound and can neither be adopted nor overwritten.
        try fixture.service.delete("archive/notes.md")
        try fixture.bytes.write(to: fixture.root.appendingPathComponent("archive/notes.md"))
        XCTAssertNil(try reopened.lookup(path: "archive/notes.md", outputID: fixture.outputID, digest: fixture.digest,
                                         service: fixture.service, isCancelled: { false }))
        XCTAssertThrowsError(try fixture.service.importUserFile(
            from: fixture.source, to: "archive/notes.md", expectedSHA256: fixture.digest))
        assertNoStagingLeftovers(in: fixture.root)
    }

    func testCrossTaskCrossOutputAndUntrackedReplacementAreRefused() throws {
        let fixture = try makeWorkspace(fileName: "report.txt", text: "original\n")
        defer { try? FileManager.default.removeItem(at: fixture.container) }
        try importAndConfirm(fixture, path: "report.txt")
        let destination = fixture.root.appendingPathComponent("report.txt")

        // Another task sharing the same project cannot adopt or overwrite it.
        let foreign = try ProjectOutputImportLedger(journalURL: fixture.journalURL, workspaceID: fixture.workspaceID,
                                                    taskID: UUID(), rootURL: fixture.root)
        XCTAssertNil(try foreign.lookup(path: "report.txt", outputID: fixture.outputID, digest: fixture.digest,
                                        service: fixture.service, isCancelled: { false }))
        XCTAssertThrowsError(try fixture.service.importUserFile(from: fixture.source, to: "report.txt",
                                                                expectedSHA256: fixture.digest)) {
            XCTAssertEqual($0 as? WorkspaceToolError, .alreadyExists("report.txt"))
        }

        // Same task importing a different output to the same path is refused.
        let otherOutput = String(repeating: "b", count: 64)
        XCTAssertNil(try fixture.ledger().lookup(path: "report.txt", outputID: otherOutput, digest: fixture.digest,
                                                 service: fixture.service, isCancelled: { false }))
        XCTAssertThrowsError(try fixture.service.importUserFile(from: fixture.source, to: "report.txt",
                                                                expectedSHA256: fixture.digest))

        // Out-of-band replacement (new inode, bypassing WorkspaceFileService)
        // is rejected as replaced, never silently adopted or reset.
        try Data("unrelated replacement\n".utf8).write(to: destination, options: .atomic)
        XCTAssertThrowsError(try fixture.ledger().lookup(
            path: "report.txt", outputID: fixture.outputID, digest: fixture.digest,
            service: fixture.service, isCancelled: { false })) {
            XCTAssertEqual($0 as? ProjectOutputImportError, .replaced)
        }
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "unrelated replacement\n")
        assertNoStagingLeftovers(in: fixture.root)
    }

    func testColdStartMoveUsesManagedJournalWithoutPriorRegistration() throws {
        let container = FileManager.default.temporaryDirectory
            .appendingPathComponent("cold-journal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: container) }
        let projectID = UUID()
        let root = container.appendingPathComponent("Workspace/Projects/\(projectID.uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let journalURL = container.appendingPathComponent("FloeAgent/project-imports.sqlite")
        let taskID = UUID()
        let outputID = String(repeating: "c", count: 64)
        let bytes = Data("cold\n".utf8)
        let digest = FloeDigest.sha256Hex(bytes)
        let source = container.appendingPathComponent("source.txt")
        try bytes.write(to: source)
        let service = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))

        let journal = try ProjectOutputJournal(url: journalURL)
        _ = try service.importUserFile(from: source, to: "old.txt", expectedSHA256: digest,
            recordStagedFile: {
                try journal.stage(task: taskID, workspace: projectID,
                                  root: ProjectOutputJournal.rootID(root), output: outputID,
                                  digest: digest, path: "old.txt", file: $0)
            })
        let binding = try XCTUnwrap(try journal.binding(task: taskID, root: ProjectOutputJournal.rootID(root),
                                                        output: outputID, digest: digest, path: "old.txt"))
        try journal.confirm(binding, at: root.appendingPathComponent("old.txt")) {
            try FloeDigest.sha256Hex(ofFileAt: $0)
        }

        // No ProjectOutputImportLedger was initialized for this root in the
        // current router; the managed layout fallback still finds the DB.
        try service.move("old.txt", to: "new.txt")
        let moved = try journal.bindings(task: taskID, root: ProjectOutputJournal.rootID(root),
                                         output: outputID, digest: digest)
        XCTAssertEqual(moved.map(\.path), ["new.txt"])
    }

    private func makeStorageRoot() throws -> (rootURL: URL, databaseURL: URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("output-origin-db-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = try XCTUnwrap(RuntimeStorageRoot(validatingAbsoluteDirectory: root.path))
        return (root, storage.databaseURL)
    }

    private func seedProject(database: DatabaseManager, projectID: UUID, taskID: UUID?) async throws {
        let now = Date()
        try await SQLiteWorkspaceStore(database: database).saveWorkspace(WorkspaceRecord(
            id: projectID, name: "Project", rootBookmark: Data(), activeTarget: .local,
            kind: .project, internalRelativePath: C01ProjectRootLayout.internalRelativePath(projectID: projectID),
            createdAt: now, updatedAt: now))
        if let taskID {
            try await SQLiteConversationStore(database: database).saveConversation(
                ConversationRecord(id: taskID, title: "Task", createdAt: now, updatedAt: now, purpose: .ordinary))
            try await database.writer { db in
                try db.execute(sql: """
                    INSERT INTO conversation_workspace_ownership (conversation_id, workspace_id, assigned_at)
                    VALUES (?, ?, ?)
                    """, arguments: [taskID.uuidString, projectID.uuidString, RunWireDate.encode(now)])
            }
        }
    }
}
