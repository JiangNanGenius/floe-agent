// SPDX-License-Identifier: MPL-2.0
//
// WorkspaceFileRecoveryTests — durable undo/recovery behavior for
// FloeWorkspace file mutations: recoverable delete, overwrite/replace/patch
// recovery points, move/rename undo, 500-file batch restore across reopen,
// conflict/no-overwrite protection, store-failure fail-closed behavior,
// CAD companions, pinned removal proofs and recoverable remote deletion.

import Foundation
import Testing
import FloeCore
import FloeModels
import FloeTools
@testable import FloeWorkspace
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif

@Suite("FloeWorkspace.FileRecovery", .serialized)
struct WorkspaceFileRecoveryTests {
    private final class Fixture: @unchecked Sendable {
        let base: URL
        let root: URL
        let storeBase: URL
        let environment: WorkspaceToolEnvironment
        let context: ToolContext

        init() throws {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("floe-recovery-tests-\(UUID().uuidString)", isDirectory: true)
            root = base.appendingPathComponent("workspace", isDirectory: true)
            storeBase = base.appendingPathComponent("private-recovery", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            environment = WorkspaceToolEnvironment(
                rootProvider: { [root] in root },
                recoveryStoreBaseURL: storeBase
            )
            context = ToolContext(runID: UUID(), cancellation: CancellationToken(), conversationID: UUID())
        }

        deinit { try? FileManager.default.removeItem(at: base) }

        func service() throws -> WorkspaceFileService { try environment.makeService(context: context) }

        func reopenedService() -> WorkspaceFileService {
            WorkspaceFileService(
                guard: WorkspacePathGuard(rootURL: root),
                recoveryContext: WorkspaceRecoveryContext(taskID: context.conversationID, runID: context.runID),
                recoveryStoreBaseURL: storeBase
            )
        }

        func write(_ relative: String, _ content: String) throws {
            try writeData(relative, Data(content.utf8))
        }

        func writeData(_ relative: String, _ data: Data) throws {
            let url = root.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }

        func read(_ relative: String) throws -> String {
            try String(contentsOf: root.appendingPathComponent(relative), encoding: .utf8)
        }

        func readData(_ relative: String) throws -> Data {
            try Data(contentsOf: root.appendingPathComponent(relative))
        }

        func exists(_ relative: String) -> Bool {
            FileManager.default.fileExists(atPath: root.appendingPathComponent(relative).path)
        }
    }

    private func makeFixture() throws -> Fixture { try Fixture() }

    // MARK: Recoverable delete & reopen

    @Test("deleteFile is recoverable by default and restores a single item without polluting the workspace")
    func deleteIsRecoverableByDefault() async throws {
        let fixture = try makeFixture()
        try fixture.write("docs/note.txt", "original note")
        let tool = WorkspaceDeleteFileTool(environment: fixture.environment)

        let output = try await tool.execute(.init(path: "docs/note.txt"), context: fixture.context)
        #expect(!fixture.exists("docs/note.txt"))
        #expect(output.summary.contains("recoverable=true batch="))
        #expect(output.summary.hasSuffix(#" paths={"kind":"file","path":"docs/note.txt"}"#))
        // Workspace itself is never polluted with recovery storage.
        #expect(!fixture.exists(".floe/file-recovery"))
        #expect(!FileManager.default.fileExists(atPath: fixture.root.appendingPathComponent(".floe").path))

        let reopened = fixture.reopenedService()
        let entries = try reopened.recoveryEntries()
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.path == "docs/note.txt")
        #expect(entry.kind == .deleted)
        #expect(entry.kind.description == "deleted")
        #expect(entry.taskID == fixture.context.conversationID)
        #expect(entry.runID == fixture.context.runID)
        #expect(entry.byteCount == Int64("original note".utf8.count))
        #expect(entry.sha256 == WorkspaceFileService.sha256Hex(of: Data("original note".utf8)))

        try reopened.restoreRecovery(entry.id)
        #expect(try fixture.read("docs/note.txt") == "original note")
        #expect(try reopened.recoveryEntries().isEmpty)
        // Idempotent single-item restore.
        try reopened.restoreRecovery(entry.id)
        #expect(try fixture.read("docs/note.txt") == "original note")
    }

    @Test("Deleted directory restores hidden files, executable permissions and a child literally named payload")
    func directoryTreeRoundTrip() throws {
        let fixture = try makeFixture()
        try fixture.write("bundle/.hidden", "secret-free hidden")
        try fixture.write("bundle/payload", "child named payload")
        try fixture.write("bundle/sub/run.sh", "#!/bin/sh\necho ok\n")
        try FileManager.default.createDirectory(at: fixture.root.appendingPathComponent("bundle/empty"), withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o755)],
            ofItemAtPath: fixture.root.appendingPathComponent("bundle/sub/run.sh").path
        )
        let service = try fixture.service()
        try service.delete("bundle", recursive: true)
        #expect(!fixture.exists("bundle"))

        let entry = try #require(try service.recoveryEntries().first)
        try service.restoreRecovery(entry.id)
        #expect(try fixture.read("bundle/.hidden") == "secret-free hidden")
        #expect(try fixture.read("bundle/payload") == "child named payload")
        #expect(try fixture.read("bundle/sub/run.sh") == "#!/bin/sh\necho ok\n")
        #expect(fixture.exists("bundle/empty"))
        let mode = try #require(try FileManager.default.attributesOfItem(atPath: fixture.root.appendingPathComponent("bundle/sub/run.sh").path)[.posixPermissions] as? NSNumber)
        #expect(mode.intValue & 0o111 != 0)
    }

    // MARK: Overwrite / replace / patch

    @Test("writeFile, create-overwrite, replaceText, appendFile and applyPatch persist pre-edit recovery points")
    func overwriteReplaceAndPatchCaptureRecovery() async throws {
        let fixture = try makeFixture()
        let service = try fixture.service()
        try fixture.write("code.swift", "let a = 1\n")
        let originalSHA = try service.metadata("code.swift").sha256

        // 1. workspace.writeFile
        _ = try await WorkspaceWriteFileTool(environment: fixture.environment).execute(
            .init(path: "code.swift", content: "let a = 2\n", expectedSHA256: originalSHA),
            context: fixture.context
        )
        // 2. workspace.replaceText
        _ = try await WorkspaceReplaceTextTool(environment: fixture.environment).execute(
            .init(path: "code.swift", oldText: "a = 2", newText: "a = 3"),
            context: fixture.context
        )
        // 3. workspace.appendFile
        _ = try await WorkspaceAppendFileTool(environment: fixture.environment).execute(
            .init(path: "code.swift", content: "let b = 4\n"),
            context: fixture.context
        )
        // 4. workspace.applyPatch
        let patch = "--- a/code.swift\n+++ b/code.swift\n@@ -1,2 +1,2 @@\n let a = 3\n-let b = 4\n+let b = 5\n"
        _ = try await WorkspaceApplyPatchTool(environment: fixture.environment).execute(
            .init(path: "code.swift", patch: patch),
            context: fixture.context
        )
        // 5. workspace.createFile(overwrite: true)
        _ = try await WorkspaceCreateFileTool(environment: fixture.environment).execute(
            .init(path: "code.swift", content: "let final = true\n", overwrite: true),
            context: fixture.context
        )

        let entries = try service.recoveryEntries()
        #expect(entries.count == 5)
        #expect(entries.filter { $0.kind == .patched }.count == 1)
        #expect(entries.filter { $0.kind == .overwritten }.count == 4)

        // Restoring an older point while a newer edit is live must conflict.
        let oldest = try #require(entries.last)
        #expect(throws: WorkspaceRecoveryError.self) { try service.restoreRecovery(oldest.id) }
        #expect(try fixture.read("code.swift") == "let final = true\n")

        // Unwinding newest-first restores every intermediate state exactly.
        for entry in entries {
            try service.restoreRecovery(entry.id)
        }
        #expect(try fixture.read("code.swift") == "let a = 1\n")
    }

    @Test("Identical writes do not create noisy recovery entries; binary overwrite does")
    func identicalWritesSkippedAndBinaryOverwriteCaptured() throws {
        let fixture = try makeFixture()
        let service = try fixture.service()
        try fixture.write("same.txt", "unchanged")
        _ = try service.writeFile("same.txt", content: "unchanged")
        #expect(try service.recoveryEntries().isEmpty)

        try fixture.writeData("model.dwg", Data([0, 1, 2, 3]))
        _ = try service.createBinaryFile("model.dwg", data: Data([4, 5, 6]), overwrite: true)
        let entry = try #require(try service.recoveryEntries().first)
        #expect(entry.operation == "createBinaryFile")
        try service.restoreRecovery(entry.id)
        #expect(try fixture.readData("model.dwg") == Data([0, 1, 2, 3]))
    }

    // MARK: Move / rename undo

    @Test("move and rename record undoable entries and refuse to clobber recreated originals")
    func moveAndRenameUndo() throws {
        let fixture = try makeFixture()
        let service = try fixture.service()
        try fixture.write("old/inner.txt", "move me")
        try service.move("old", to: "renamed/nested")

        let entry = try #require(try service.recoveryEntries().first)
        #expect(entry.kind == .moved)
        #expect(entry.path == "old")
        #expect(entry.destinationPath == "renamed/nested")
        #expect(!fixture.exists("old"))
        #expect(try fixture.read("renamed/nested/inner.txt") == "move me")

        // Recreating the original path blocks undo without touching either copy.
        try fixture.write("old", "new occupant")
        #expect(throws: WorkspaceRecoveryError.self) { try service.restoreRecovery(entry.id) }
        #expect(try fixture.read("old") == "new occupant")
        #expect(try fixture.read("renamed/nested/inner.txt") == "move me")

        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("old"))
        try service.restoreRecovery(entry.id)
        #expect(try fixture.read("old/inner.txt") == "move me")
        #expect(!fixture.exists("renamed/nested"))
    }

    // MARK: 500-file batch, reopen & expectedIDs

    @Test("500-file batch delete survives reopen and restores as one verified batch")
    func batch500FilesReopenAndRestore() async throws {
        let fixture = try makeFixture()
        let paths = (0..<500).map { String(format: "bulk/group%02d/file%03d.txt", $0 % 10, $0) }
        for (index, path) in paths.enumerated() {
            try fixture.write(path, "payload-\(index)")
        }
        let tool = WorkspaceDeleteFileTool(environment: fixture.environment)
        let output = try await tool.execute(.init(paths: paths), context: fixture.context)
        #expect(output.summary.contains("deleted=500 recursive=false recoverable=true batch="))
        for path in paths { #expect(!fixture.exists(path)) }

        let reopened = fixture.reopenedService()
        let batches = try reopened.recoveryBatches()
        let batch = try #require(batches.first)
        #expect(batches.count == 1)
        #expect(batch.entries.count == 500)
        #expect(batch.taskID == fixture.context.conversationID)
        #expect(batch.runID == fixture.context.runID)
        let ids = Set(batch.entries.map(\.id))

        // A mismatched expectedIDs set refuses the whole batch inside the lock.
        #expect(throws: WorkspaceRecoveryError.self) {
            try reopened.restoreRecoveryBatch(batch.id, expectedIDs: Set(ids.dropFirst()))
        }
        #expect(try reopened.recoveryEntries(inBatch: batch.id).filter { !$0.isRestored }.count == 500)

        try reopened.restoreRecoveryBatch(batch.id, expectedIDs: ids)
        for (index, path) in paths.enumerated() {
            #expect(try fixture.read(path) == "payload-\(index)")
        }
        #expect(try reopened.recoveryBatches().first?.isFullyRestored == true)
    }

    // MARK: Conflicts & batch preflight

    @Test("Single and batch restores never overwrite conflicting or externally changed files")
    func restoreConflictsNeverOverwrite() async throws {
        let fixture = try makeFixture()
        let service = try fixture.service()
        try fixture.write("a.txt", "A")
        try fixture.write("b.txt", "B")
        try fixture.write("c.txt", "C")
        let tool = WorkspaceDeleteFileTool(environment: fixture.environment)
        _ = try await tool.execute(.init(paths: ["a.txt", "b.txt", "c.txt"]), context: fixture.context)

        // External edit at b.txt's path must block the whole batch preflight.
        try fixture.write("b.txt", "external B")
        let batchID = try #require(try service.recoveryBatches().first?.id)
        #expect(throws: WorkspaceRecoveryError.self) { try service.restoreRecoveryBatch(batchID) }
        #expect(!fixture.exists("a.txt"))
        #expect(try fixture.read("b.txt") == "external B")
        #expect(!fixture.exists("c.txt"))

        // After resolving the conflict, batch restore completes all three.
        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("b.txt"))
        try service.restoreRecoveryBatch(batchID)
        #expect(try fixture.read("a.txt") == "A")
        #expect(try fixture.read("b.txt") == "B")
        #expect(try fixture.read("c.txt") == "C")

        // External modification after an overwrite blocks reverting that overwrite.
        try service.writeFile("c.txt", content: "v2")
        try fixture.write("c.txt", "external v3")
        let overwrite = try #require(try service.recoveryEntries().first { $0.kind == .overwritten })
        #expect(throws: WorkspaceRecoveryError.self) { try service.restoreRecovery(overwrite.id) }
        #expect(try fixture.read("c.txt") == "external v3")
    }

    @Test("Swapped symlink ancestor cannot redirect a restore onto an external original")
    func symlinkAncestorSwapRejected() throws {
        let fixture = try makeFixture()
        let outside = fixture.base.appendingPathComponent("outside", isDirectory: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("outside original".utf8).write(to: outside.appendingPathComponent("target.txt"))
        try fixture.write("link/target.txt", "workspace copy")
        let service = try fixture.service()
        try service.delete("link/target.txt")
        let entry = try #require(try service.recoveryEntries().first)

        try FileManager.default.removeItem(at: fixture.root.appendingPathComponent("link"))
        try FileManager.default.createSymbolicLink(
            at: fixture.root.appendingPathComponent("link"), withDestinationURL: outside
        )
        #expect(throws: WorkspaceToolError.self) { try service.restoreRecovery(entry.id) }
        #expect(try Data(contentsOf: outside.appendingPathComponent("target.txt")) == Data("outside original".utf8))
    }

    @Test("Tampered recovery payload fails integrity verification before restore")
    func tamperedPayloadRejected() throws {
        let fixture = try makeFixture()
        try fixture.write("important.txt", "trusted bytes")
        let service = try fixture.service()
        try service.delete("important.txt")
        let entry = try #require(try service.recoveryEntries().first)
        let repository = try service.recoveryStore.repositoryURL()
        let payload = repository
            .appendingPathComponent("entries", isDirectory: true)
            .appendingPathComponent(entry.id.uuidString.lowercased(), isDirectory: true)
            .appendingPathComponent("payload")
        try Data("tampered".utf8).write(to: payload)
        #expect(throws: WorkspaceRecoveryError.self) { try service.restoreRecovery(entry.id) }
        #expect(!fixture.exists("important.txt"))
    }

    // MARK: Fail-closed store & original protection

    @Test("Recovery store failure aborts delete and overwrite instead of degrading to permanent mutation")
    func storeFailureAbortsMutation() throws {
        let fixture = try makeFixture()
        // Occupy the store base path with a regular file so directory creation fails.
        try Data("blocked".utf8).write(to: fixture.storeBase)
        let service = try fixture.service()
        try fixture.write("keep.txt", "v1")

        #expect(throws: WorkspaceRecoveryError.self) { try service.delete("keep.txt") }
        #expect(try fixture.read("keep.txt") == "v1")
        #expect(throws: WorkspaceRecoveryError.self) { try service.writeFile("keep.txt", content: "v2") }
        #expect(try fixture.read("keep.txt") == "v1")
        #expect(throws: WorkspaceRecoveryError.self) { try service.move("keep.txt", to: "moved.txt") }
        #expect(try fixture.read("keep.txt") == "v1")
    }

    @Test("Frozen originals, secrets, root paths, nested batches and in-workspace stores are refused")
    func protectionBoundaries() throws {
        let fixture = try makeFixture()
        let frozenURL = fixture.root.appendingPathComponent("frozen.txt")
        try fixture.write("frozen.txt", "frozen")
        let frozen = WorkspaceFileService(
            guard: WorkspacePathGuard(rootURL: fixture.root),
            mutationGuard: { url in
                if url.lastPathComponent == frozenURL.lastPathComponent { throw WorkspaceToolError.secretFile("frozen.txt") }
            },
            recoveryStoreBaseURL: fixture.storeBase
        )
        #expect(throws: WorkspaceToolError.self) { try frozen.delete("frozen.txt") }
        #expect(throws: WorkspaceToolError.self) { try frozen.writeFile("frozen.txt", content: "x") }
        #expect(throws: WorkspaceToolError.self) { try frozen.move("frozen.txt", to: "other.txt") }
        #expect(try fixture.read("frozen.txt") == "frozen")
        #expect(try frozen.recoveryEntries().isEmpty)

        let service = try fixture.service()
        try fixture.write(".env", "TOKEN=x")
        #expect(throws: WorkspaceToolError.self) { try service.delete(".env") }
        #expect(throws: WorkspaceToolError.self) { try service.delete("../outside.txt") }
        #expect(throws: WorkspaceToolError.self) { try service.delete(".", recursive: true) }
        #expect(throws: WorkspaceToolError.self) { try service.deleteBatch(["a", "a/b"], recursive: true) }
        #expect(throws: WorkspaceToolError.self) { try service.deleteBatch(["a", "a"]) }

        // An injected store inside the workspace is rejected rather than polluting it.
        let polluting = WorkspaceFileService(
            guard: WorkspacePathGuard(rootURL: fixture.root),
            recoveryStoreBaseURL: fixture.root.appendingPathComponent(".floe/recovery")
        )
        try fixture.write("pollute.txt", "keep")
        #expect(throws: WorkspaceRecoveryError.self) { try polluting.delete("pollute.txt") }
        #expect(try fixture.read("pollute.txt") == "keep")
        #expect(!fixture.exists(".floe"))
    }

    // MARK: CAD companion pairing

    @Test("CAD package and its machining companion delete and restore as one verified pair")
    func cadCompanionPairRecovery() throws {
        let fixture = try makeFixture()
        let cad = fixture.root.appendingPathComponent("Part.floecad")
        let sidecar = CADMachiningCompanion.directory(forCADURL: cad)
        try FileManager.default.createDirectory(at: cad, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sidecar.appendingPathComponent("Printing"), withIntermediateDirectories: true)
        try fixture.write("Part.floecad/manifest.json", "{}")
        try fixture.write("Part.floecad/document.json", "{\"v\":1}")
        try Data("print-manifest".utf8).write(to: sidecar.appendingPathComponent("Printing/print.json"))

        let service = try fixture.service()
        try service.delete("Part.floecad", recursive: true)
        #expect(!fixture.exists("Part.floecad"))
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))

        let deleted = try #require(try service.recoveryEntries().first)
        #expect(deleted.hasCompanion)
        try service.restoreRecovery(deleted.id)
        #expect(try fixture.read("Part.floecad/document.json") == "{\"v\":1}")
        #expect(try Data(contentsOf: sidecar.appendingPathComponent("Printing/print.json")) == Data("print-manifest".utf8))

        // Move to a new folder then undo: the companion follows both ways.
        try service.move("Part.floecad", to: "Sub/Part.floecad")
        let movedSidecar = CADMachiningCompanion.directory(forCADURL: fixture.root.appendingPathComponent("Sub/Part.floecad"))
        #expect(!FileManager.default.fileExists(atPath: sidecar.path))
        #expect(FileManager.default.fileExists(atPath: movedSidecar.path))
        let moved = try #require(try service.recoveryEntries().first { $0.kind == .moved })
        try service.restoreRecovery(moved.id)
        #expect(fixture.exists("Part.floecad/document.json"))
        #expect(FileManager.default.fileExists(atPath: sidecar.appendingPathComponent("Printing/print.json").path))
    }

    // MARK: Runtime-pinned removal proofs

    @Test("expectedRemovalDigests authorizes only the exact unchanged non-recursive local regular files")
    func pinnedRemovalProofEnforced() async throws {
        let fixture = try makeFixture()
        try fixture.write("one.txt", "one")
        try fixture.write("two.txt", "two")
        try fixture.write("dir/nested.txt", "nested")
        let service = try fixture.service()
        let oneSHA = try service.deletionMetadata("one.txt").sha256
        let twoSHA = try service.deletionMetadata("two.txt").sha256
        let tool = WorkspaceDeleteFileTool(environment: fixture.environment)

        // Exact match succeeds and passes expectedMetadata into the locked commit.
        var exact = fixture.context
        exact.expectedRemovalDigests = ["one.txt": oneSHA, "two.txt": twoSHA]
        _ = try await tool.execute(.init(paths: ["one.txt", "two.txt"]), context: exact)
        #expect(!fixture.exists("one.txt"))
        #expect(!fixture.exists("two.txt"))

        // Changed digest is refused.
        try fixture.write("one.txt", "changed")
        var stale = fixture.context
        stale.expectedRemovalDigests = ["one.txt": oneSHA]
        await #expect(throws: WorkspaceToolError.self) {
            _ = try await tool.execute(.init(path: "one.txt"), context: stale)
        }
        #expect(try fixture.read("one.txt") == "changed")

        // Directories and recursive deletes are refused even with a digest entry.
        var directoryProof = fixture.context
        directoryProof.expectedRemovalDigests = ["dir": try service.deletionMetadata("dir/nested.txt").sha256]
        await #expect(throws: (any Error).self) {
            _ = try await tool.execute(.init(path: "dir", recursive: true), context: directoryProof)
        }
        #expect(fixture.exists("dir/nested.txt"))

        // Set mismatch (extra approved path not requested, or vice versa) is refused.
        var mismatch = fixture.context
        mismatch.expectedRemovalDigests = ["one.txt": oneSHA, "two.txt": twoSHA]
        await #expect(throws: WorkspaceToolError.self) {
            _ = try await tool.execute(.init(path: "one.txt"), context: mismatch)
        }
        #expect(try fixture.read("one.txt") == "changed")
    }

    // MARK: Remote recoverable deletion

    @Test("Remote recovery payloads are verified locally, fail closed on sync restore and mark restored once")
    func remoteRecoveryPayloadVerification() async throws {
        let fixture = try makeFixture()
        let service = try fixture.service()
        let bytes = Data("remote body".utf8)
        let entry = try service.captureRemoteDeletion(
            path: "Network/Team/notes.txt", bytes: bytes, isDirectory: false,
            recovery: WorkspaceRecoveryContext(taskID: fixture.context.conversationID, runID: fixture.context.runID),
            sequence: service.nextSequence(), cancellation: fixture.context.cancellation
        )
        #expect(throws: WorkspaceRecoveryError.self) { try service.restoreRecovery(entry.id) }
        var restoredBytes: Data?
        try await service.withVerifiedRemoteRecoveryPayload(entry.id) { data in
            restoredBytes = data
        }
        #expect(restoredBytes == bytes)
        #expect(try service.recoveryEntry(entry.id).isRestored)
        await #expect(throws: WorkspaceRecoveryError.self) {
            try await service.withVerifiedRemoteRecoveryPayload(entry.id) { _ in }
        }
    }
}
