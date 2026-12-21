// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import FloeCore
@testable import FloeAndroidCore
import FloeWorkspace

final class G04ImportOutputTests: XCTestCase {
    func testToolDoesNotAcceptAnOverrideOrSourcePath() throws {
        let fields = ["runID": UUID().uuidString, "outputID": String(repeating: "0", count: 64), "path": "test.csv"]
        let decoder = JSONDecoder()
        let data = try JSONEncoder().encode(fields)
        XCTAssertEqual(try decoder.decode(G04ImportOutput.Arguments.self, from: data).path, fields["path"])
        for key in ["overwrite", "sourcePath", "workspaceID"] {
            var extra = fields
            extra[key] = "override"
            XCTAssertThrowsError(try decoder.decode(G04ImportOutput.Arguments.self, from: JSONEncoder().encode(extra)))
        }
    }

    func testRelativeLocalFilesOnly() throws {
        let id = String(repeating: "a", count: 64)
        func check(_ path: String, output: String) throws {
            try G04ImportOutput.Arguments(runID: UUID(), outputID: output, path: path).check()
        }
        try check("清单/报告.csv", output: id)
        for path in ["", "../x", "/x", "x//a", "A\\B", "Network/q", ".git/index", "a/.floe-import-x", "test\n"] {
            XCTAssertThrowsError(try check(path, output: id))
        }
        XCTAssertThrowsError(try check("project", output: "bad"))
    }

    func testNoClobberOrPartialOnRevocation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let original = dir.appendingPathComponent("report")
        let bytes = Data("first".utf8)
        try bytes.write(to: original)
        let store = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))
        XCTAssertThrowsError(try store.importUserFile(from: original, to: "result", expectedSHA256: nil,
            validateBeforeCommit: { throw CancellationError() }))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        XCTAssertThrowsError(try store.importUserFile(from: original, to: "result", expectedSHA256: "bad"))
        let written = try store.importUserFile(from: original, to: "result", expectedSHA256: nil)
        XCTAssertEqual(written.bytesWritten, bytes.count)
        try Data("second".utf8).write(to: original)
        XCTAssertThrowsError(try store.importUserFile(from: original, to: "result", expectedSHA256: nil))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("result")), bytes)
        let link = root.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
        XCTAssertThrowsError(try store.importUserFile(from: original, to: "linked/copy", expectedSHA256: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("copy").path))
    }

    func testRecordStagedFileRunsBeforeCommitAndFailureLeavesNothingBehind() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("workspace")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = dir.appendingPathComponent("output.md")
        let bytes = Data("deliverable\n".utf8)
        try bytes.write(to: source)
        let store = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))

        struct JournalFull: Error {}
        final class IdentityBox: @unchecked Sendable {
            private let lock = NSLock()
            private var stored: String?
            func set(_ value: String) { lock.withLock { stored = value } }
            func get() -> String? { lock.withLock { stored } }
        }
        let stagedIdentity = IdentityBox()
        XCTAssertThrowsError(try store.importUserFile(
            from: source, to: "report.md", expectedSHA256: FloeDigest.sha256Hex(bytes),
            recordStagedFile: { _ in throw JournalFull() }))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

        _ = try store.importUserFile(
            from: source, to: "report.md", expectedSHA256: FloeDigest.sha256Hex(bytes),
            recordStagedFile: { staged in
                stagedIdentity.set(try ProjectOutputJournal.identity(staged))
                XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("report.md").path))
            })
        XCTAssertNotNil(stagedIdentity.get())
        XCTAssertEqual(try ProjectOutputJournal.identity(root.appendingPathComponent("report.md")), stagedIdentity.get())
    }

    /// Acceptance: import -> edit -> process restart -> retry recovers the
    /// ONE edited file; explicit Save a Copy creates an independent second
    /// file; cross-task and replaced files are refused without clobbering.
    func testRetryAfterEditRecoversSingleEditedFileAndExplicitCopyIsIndependent() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("Workspace/Projects/\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let journalURL = dir.appendingPathComponent("FloeAgent/project-imports.sqlite")
        let taskID = UUID()
        let workspaceID = UUID()
        let outputID = String(repeating: "d", count: 64)
        let source = dir.appendingPathComponent("snapshot.md")
        let originalBytes = Data("# Draft\nOriginal\n".utf8)
        try originalBytes.write(to: source)
        let digest = FloeDigest.sha256Hex(originalBytes)
        let service = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))

        func importOrRecover(_ path: String, task: UUID = taskID, output: String = outputID) throws -> (String, Bool) {
            let ledger = try ProjectOutputImportLedger(journalURL: journalURL, workspaceID: workspaceID,
                                                       taskID: task, rootURL: root)
            if let prior = try ledger.lookup(path: path, outputID: output, digest: digest,
                                             service: service, isCancelled: { false }) {
                return (try ledger.currentDigest(of: prior, path: path, service: service, isCancelled: { false }), true)
            }
            _ = try service.importUserFile(
                from: source, to: path, expectedSHA256: digest,
                recordStagedFile: {
                    try ledger.stage(outputID: output, digest: digest, path: path, stagedFile: $0)
                })
            let binding = try XCTUnwrap(try ledger.journal.binding(
                task: task, root: ledger.rootID, output: output, digest: digest, path: path))
            let current = try ledger.confirm(binding, path: path, service: service, isCancelled: { false })
            return (current, false)
        }

        let first = try importOrRecover("report.md")
        XCTAssertFalse(first.1)
        XCTAssertEqual(first.0, digest)

        // User continues editing in the workspace editor (atomic save).
        let meta = try service.metadata("report.md")
        let edited = "# Draft\nOriginal\nUser revision kept.\n"
        _ = try service.writeFile("report.md", content: edited, expectedMtime: meta.mtime, expectedSHA256: meta.sha256)
        let editedDigest = FloeDigest.sha256Hex(Data(edited.utf8))

        // Process restart + retry of the SAME import recovers the edited file.
        let retry = try importOrRecover("report.md")
        XCTAssertTrue(retry.1)
        XCTAssertEqual(retry.0, editedDigest)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("report.md"), encoding: .utf8), edited)
        let visibleFiles = try FileManager.default.contentsOfDirectory(atPath: root.path).sorted()
        XCTAssertEqual(visibleFiles, ["report.md"], "Retry must not create a duplicate file")

        // Explicit Save a Copy to a new name writes an independent file.
        let copyPath = "report (2).md"
        let copy = try importOrRecover(copyPath)
        XCTAssertFalse(copy.1)
        XCTAssertEqual(copy.0, digest)
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent(copyPath), encoding: .utf8), "# Draft\nOriginal\n")
        XCTAssertNotEqual(try ProjectOutputJournal.identity(root.appendingPathComponent("report.md")),
                          try ProjectOutputJournal.identity(root.appendingPathComponent(copyPath)))

        // Editing the copy never touches the recovered original, and vice versa.
        _ = try service.writeFile(copyPath, content: "Copy edit\n")
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("report.md"), encoding: .utf8), edited)
        XCTAssertEqual(try importOrRecover("report.md").0, editedDigest)
        XCTAssertEqual(try importOrRecover(copyPath).0, FloeDigest.sha256Hex(Data("Copy edit\n".utf8)))

        // Foreign task retry at a fresh path cannot reuse this task's binding,
        // and an untracked replacement at the original path is refused.
        XCTAssertThrowsError(try importOrRecover("report.md", task: UUID()))
        try Data("replaced\n".utf8).write(to: root.appendingPathComponent("report.md"), options: .atomic)
        XCTAssertThrowsError(try importOrRecover("report.md")) {
            XCTAssertEqual($0 as? ProjectOutputImportError, .replaced)
        }
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("report.md"), encoding: .utf8), "replaced\n")
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertFalse(names.contains(where: { $0.hasPrefix(".floe-import-") }))
    }
}
