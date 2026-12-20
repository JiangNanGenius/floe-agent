// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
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
}
