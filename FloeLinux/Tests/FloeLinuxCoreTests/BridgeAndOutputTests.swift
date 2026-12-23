// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import XCTest
@testable import FloeLinuxCore
@testable import FloeModels

final class BridgeTests: XCTestCase {
    var sandbox: TestSandbox!
    override func setUp() { sandbox = TestSandbox() }
    override func tearDown() { sandbox.cleanup() }

    func testProbeModesAreSeparate() {
        let bridge = FloeLinuxBridgeCore.probe(mode: .bridge)
        let execution = FloeLinuxBridgeCore.probe(mode: .execution)
        XCTAssertEqual(bridge.mode, .bridge)
        XCTAssertTrue(bridge.capabilities.contains("bridge.digest"))
        XCTAssertFalse(bridge.capabilities.contains("task.run"))
        XCTAssertEqual(execution.mode, .execution)
        XCTAssertTrue(execution.capabilities.contains("task.run"))
        XCTAssertTrue(execution.capabilities.contains("task.workload.workspace-summary"))
        XCTAssertFalse(execution.capabilities.contains("bridge.digest"))
    }

    func testBridgeDigestFileMatchesSharedDigest() throws {
        try sandbox.writeWorkspaceFile("blob.bin", contents: Data("abc".utf8))
        let report = try FloeLinuxBridgeCore.digest(path: sandbox.workspace + "/blob.bin")
        XCTAssertFalse(report.isDirectoryTree)
        XCTAssertEqual(report.entries, 1)
        XCTAssertEqual(report.totalBytes, 3)
        XCTAssertEqual(report.sha256, FloeDigest.sha256Hex(Data("abc".utf8)))
    }

    func testBridgeDigestTreeIsDeterministic() throws {
        try sandbox.writeWorkspaceFile("one.txt", contents: Data("1".utf8))
        try sandbox.writeWorkspaceFile("sub/two.txt", contents: Data("22".utf8))
        let first = try FloeLinuxBridgeCore.digest(path: sandbox.workspace)
        let second = try FloeLinuxBridgeCore.digest(path: sandbox.workspace)
        XCTAssertTrue(first.isDirectoryTree)
        XCTAssertEqual(first.entries, 2)
        XCTAssertEqual(first.sha256, second.sha256)
    }

    func testBridgeDigestDistinguishesEmptyDirectories() throws {
        let before = try FloeLinuxBridgeCore.digest(path: sandbox.workspace)
        try FileManager.default.createDirectory(atPath: sandbox.workspace + "/empty", withIntermediateDirectories: false)
        let after = try FloeLinuxBridgeCore.digest(path: sandbox.workspace)
        XCTAssertNotEqual(before.sha256, after.sha256)
        XCTAssertEqual(after.manifestVersion, 2)
    }

    func testBridgeDigestFilenameNewlineCannotForgeManifestRecords() throws {
        let first = sandbox.workspace + "/first", second = sandbox.workspace + "/second"
        try FileManager.default.createDirectory(atPath: first, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: second, withIntermediateDirectories: false)
        let b = Data("synthetic-b".utf8), bHash = FloeDigest.sha256Hex(b)
        try Data("synthetic-a".utf8).write(to: URL(fileURLWithPath: first + "/a\n" + bHash + "  b"))
        try Data("synthetic-a".utf8).write(to: URL(fileURLWithPath: second + "/a"))
        try b.write(to: URL(fileURLWithPath: second + "/b"))
        let left = try FloeLinuxBridgeCore.digest(path: first)
        let right = try FloeLinuxBridgeCore.digest(path: second)
        XCTAssertNotEqual(left.sha256, right.sha256)
        XCTAssertEqual(left.manifestVersion, 2)
        XCTAssertEqual(right.manifestVersion, 2)
    }

    func testSafeWalkerRejectsFileSwappedForSymlinkBeforeOpen() throws {
        try sandbox.writeWorkspaceFile("victim", contents: Data("inside".utf8))
        let outside = sandbox.stateRoot + "/outside"
        try Data("outside".utf8).write(to: URL(fileURLWithPath: outside))
        XCTAssertThrowsError(try FloeLinuxSafeTreeWalker.scan(sandbox.workspace, beforeEntryOpen: { relative in
            guard relative == "victim" else { return }
            try! FileManager.default.removeItem(atPath: self.sandbox.workspace + "/victim")
            try! FileManager.default.createSymbolicLink(atPath: self.sandbox.workspace + "/victim", withDestinationPath: outside)
        }))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: outside)), Data("outside".utf8))
    }

    func testSafeWalkerRejectsDirectoryChangedDuringEnumeration() throws {
        try sandbox.writeWorkspaceFile("first", contents: Data("one".utf8))
        XCTAssertThrowsError(try FloeLinuxSafeTreeWalker.scan(sandbox.workspace, beforeEntryOpen: { relative in
            if relative == "first" { try! Data("two".utf8).write(to: URL(fileURLWithPath: self.sandbox.workspace + "/late")) }
        }))
    }

    func testSafeWalkerRejectsSpecialFileRoot() throws {
        let fifo = sandbox.workspace + "/synthetic-fifo"
        XCTAssertEqual(mkfifo(fifo, 0o600), 0)
        XCTAssertThrowsError(try FloeLinuxSafeTreeWalker.scan(fifo))
    }

    func testBridgeDigestRejectsSymlinkSubject() throws {
        let target = sandbox.workspace + "/t.txt"
        try Data("x".utf8).write(to: URL(fileURLWithPath: target))
        let link = sandbox.workspace + "/link.txt"
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertThrowsError(try FloeLinuxBridgeCore.digest(path: link)) { error in
            guard case FloeLinuxHostError.usage = error else {
                return XCTFail("expected usage, got \(error)")
            }
        }
    }

    func testBridgeDigestTreeDoesNotSilentlyOmitSymlinks() throws {
        try sandbox.writeWorkspaceFile("target.txt", contents: Data("content".utf8))
        try FileManager.default.createSymbolicLink(atPath: sandbox.workspace + "/link.txt", withDestinationPath: "target.txt")
        XCTAssertThrowsError(try FloeLinuxBridgeCore.digest(path: sandbox.workspace)) { error in
            guard case FloeLinuxHostError.usage = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testModeGateRejectsBridgeCommandInExecutionMode() {
        XCTAssertThrowsError(
            try FloeLinuxModeGate.requireBridge(.execution, command: "bridge digest")
        ) { error in
            guard case FloeLinuxHostError.modeViolation = error else {
                return XCTFail("expected modeViolation, got \(error)")
            }
        }
        XCTAssertThrowsError(
            try FloeLinuxModeGate.requireExecution(.bridge, command: "task run")
        ) { error in
            guard case FloeLinuxHostError.modeViolation = error else {
                return XCTFail("expected modeViolation, got \(error)")
            }
        }
    }
}

final class OutputCommitTests: XCTestCase {
    var sandbox: TestSandbox!
    override func setUp() { sandbox = TestSandbox() }
    override func tearDown() { sandbox.cleanup() }

    func testCommitCreatesAndVerifies() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        let payload = Data("committed-bytes".utf8)
        let output = try FloeLinuxOutputCommit.commit(
            data: payload,
            pinnedDirectoryFD: fd,
            relativePath: "results/out.txt",
            workspaceAbsolutePath: sandbox.workspace
        )
        XCTAssertEqual(output.bytes, Int64(payload.count))
        XCTAssertEqual(output.sha256, FloeDigest.sha256Hex(payload))
        let content = try String(contentsOfFile: sandbox.workspace + "/results/out.txt", encoding: .utf8)
        XCTAssertEqual(content, "committed-bytes")
    }

    func testCommitCreatesNestedParentsInCorrectDirectory() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        _ = try FloeLinuxOutputCommit.commit(data: Data("nested".utf8), pinnedDirectoryFD: fd,
            relativePath: "a/b/result.txt", workspaceAbsolutePath: sandbox.workspace)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sandbox.workspace + "/a/b/result.txt")), Data("nested".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.workspace + "/b"))
    }

    func testIntermediateSymlinkCannotRedirectOutput() throws {
        let outside = sandbox.stateRoot + "/outside"
        try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(atPath: outside + "/child", withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(atPath: sandbox.workspace + "/alias", withDestinationPath: outside)
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        XCTAssertThrowsError(try FloeLinuxOutputCommit.commit(data: Data("no".utf8), pinnedDirectoryFD: fd,
            relativePath: "alias/child/out.txt", workspaceAbsolutePath: sandbox.workspace))
        XCTAssertFalse(FileManager.default.fileExists(atPath: outside + "/child/out.txt"))
    }

    func testStagingSyncFailureDoesNotPublishOutput() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        let hooks = FloeLinuxOutputCommit.TestHooks(sync: { _ in EIO })
        XCTAssertThrowsError(try FloeLinuxOutputCommit.commitImpl(data: Data("x".utf8), pinnedDirectoryFD: fd,
            relativePath: "out.txt", workspaceAbsolutePath: sandbox.workspace, hooks: hooks))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.workspace + "/out.txt"))
    }

    func testNewParentSyncFailureDoesNotPublishOutput() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        let hooks = FloeLinuxOutputCommit.TestHooks(sync: { _ in EIO })
        XCTAssertThrowsError(try FloeLinuxOutputCommit.commitImpl(data: Data("x".utf8), pinnedDirectoryFD: fd,
            relativePath: "a/b/out.txt", workspaceAbsolutePath: sandbox.workspace, hooks: hooks))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.workspace + "/a/b/out.txt"))
    }

    func testRetrySyncsParentLeftByPriorFailure() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        let failed = FloeLinuxOutputCommit.TestHooks(sync: { _ in EIO })
        XCTAssertThrowsError(try FloeLinuxOutputCommit.commitImpl(data: Data("x".utf8), pinnedDirectoryFD: fd,
            relativePath: "a/out.txt", workspaceAbsolutePath: sandbox.workspace, hooks: failed))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.workspace + "/a"))
        var syncCount = 0
        let retry = FloeLinuxOutputCommit.TestHooks(sync: { descriptor in
            syncCount += 1
            return FloePOSIX.fsyncFD(descriptor)
        })
        _ = try FloeLinuxOutputCommit.commitImpl(data: Data("ok".utf8), pinnedDirectoryFD: fd,
            relativePath: "a/out.txt", workspaceAbsolutePath: sandbox.workspace, hooks: retry)
        XCTAssertGreaterThanOrEqual(syncCount, 3) // ancestor, staged file, final parent
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sandbox.workspace + "/a/out.txt")), Data("ok".utf8))
    }

    func testDirectorySyncFailureReportsUncertainAndPreservesOutput() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        var calls = 0
        let hooks = FloeLinuxOutputCommit.TestHooks(sync: { descriptor in
            calls += 1
            return calls == 2 ? EIO : FloePOSIX.fsyncFD(descriptor)
        })
        XCTAssertThrowsError(try FloeLinuxOutputCommit.commitImpl(data: Data("saved".utf8), pinnedDirectoryFD: fd,
            relativePath: "out.txt", workspaceAbsolutePath: sandbox.workspace, hooks: hooks)) { error in
            guard case FloeLinuxHostError.outputCommitUncertain = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: sandbox.workspace + "/out.txt")), Data("saved".utf8))
    }

    func testMovedParentAfterLinkReportsUncertainAndPreservesOutput() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        let moved = sandbox.stateRoot + "/moved"
        let hooks = FloeLinuxOutputCommit.TestHooks(afterLink: {
            try! FileManager.default.moveItem(atPath: self.sandbox.workspace + "/a", toPath: moved)
        })
        XCTAssertThrowsError(try FloeLinuxOutputCommit.commitImpl(data: Data("kept".utf8), pinnedDirectoryFD: fd,
            relativePath: "a/out.txt", workspaceAbsolutePath: sandbox.workspace, hooks: hooks)) { error in
            guard case FloeLinuxHostError.outputCommitUncertain = error else { return XCTFail("unexpected \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: moved + "/out.txt")), Data("kept".utf8))
    }

    func testCommitRefusesExistingDestination() throws {
        let fd = try FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace)
        defer { _ = close(fd) }
        _ = try FloeLinuxOutputCommit.commit(
            data: Data("one".utf8),
            pinnedDirectoryFD: fd,
            relativePath: "out.txt",
            workspaceAbsolutePath: sandbox.workspace
        )
        XCTAssertThrowsError(
            try FloeLinuxOutputCommit.commit(
                data: Data("two".utf8),
                pinnedDirectoryFD: fd,
                relativePath: "out.txt",
                workspaceAbsolutePath: sandbox.workspace
            )
        ) { error in
            guard case FloeLinuxHostError.outputAlreadyExists = error else {
                return XCTFail("expected outputAlreadyExists, got \(error)")
            }
        }
        let content = try String(contentsOfFile: sandbox.workspace + "/out.txt", encoding: .utf8)
        XCTAssertEqual(content, "one")
    }

    func testCommitRejectsTraversal() {
        guard let fd = try? FloeLinuxOutputCommit.pinWorkspace(sandbox.workspace) else {
            return XCTFail("pin failed")
        }
        defer { _ = close(fd) }
        XCTAssertThrowsError(
            try FloeLinuxOutputCommit.commit(
                data: Data("x".utf8),
                pinnedDirectoryFD: fd,
                relativePath: "../escape.txt",
                workspaceAbsolutePath: sandbox.workspace
            )
        ) { error in
            guard case FloeLinuxHostError.usage = error else {
                return XCTFail("expected usage, got \(error)")
            }
        }
    }
}
