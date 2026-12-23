// SPDX-License-Identifier: MPL-2.0
import Foundation
import Synchronization
import XCTest
@testable import FloeLinuxCore

private actor SummaryStartGate {
    private var opened = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiter = $0 }
    }
    func open() { opened = true; waiter?.resume(); waiter = nil }
}

final class WorkloadBehaviorTests: XCTestCase {
    var sandbox: TestSandbox!
    override func setUp() { sandbox = TestSandbox() }
    override func tearDown() { sandbox.cleanup() }

    private func makeContext(run: FloeLinuxRunRef) -> FloeLinuxWorkloadContext {
        FloeLinuxWorkloadContext(
            run: run,
            workspace: sandbox.workspace,
            artifactsDirectory: sandbox.stateRoot + "/runs/\(run.runID.uuidString)",
            deadline: nil,
            isCancelled: { false },
            reportProgress: { _, _ in }
        )
    }

    func testSummarySkipsSymlinksAndCountsOmissions() async throws {
        try sandbox.writeWorkspaceFile("real.txt", contents: Data("data".utf8))
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.workspace + "/link.txt",
            withDestinationPath: sandbox.workspace + "/real.txt"
        )
        let run = FloeLinuxRunRef(
            taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
            owner: "t", workspace: sandbox.workspace,
            workload: FloeLinuxWorkloadRegistry.workspaceSummaryIdentifier
        )
        let workload = FloeLinuxWorkloadRegistry.builtInSummary()
        guard case .completed(let result) = await workload.run(makeContext(run: run)) else {
            return XCTFail("expected completion")
        }
        let summary = result as? FloeLinuxWorkspaceSummaryResult
        XCTAssertNotNil(summary)
        XCTAssertEqual(summary?.fileCount, 1)
        XCTAssertEqual(summary?.omittedCount, 1)
        XCTAssertEqual(summary?.isComplete, false)
        XCTAssertEqual(summary?.omittedCountIsLowerBound, false)
        XCTAssertEqual(summary?.files.first?.relativePath, "real.txt")
        XCTAssertEqual(summary?.files.first?.sha256, "3a6eb0790f39ac87c94f3856b2dd2c5d110e6811602261a9a923d3bb23adc8b7")
    }

    func testSummaryDepthAndEntryLimitsReportPartialLowerBound() async throws {
        try sandbox.writeWorkspaceFile("a.txt", contents: Data("a".utf8))
        try sandbox.writeWorkspaceFile("b.txt", contents: Data("b".utf8))
        try sandbox.writeWorkspaceFile("sub/inside.txt", contents: Data("nested".utf8))
        let run = FloeLinuxRunRef(taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
                                  owner: "t", workspace: sandbox.workspace, workload: "summary")
        guard case .completed(let depthValue) = await FloeLinuxWorkspaceSummaryWorkload(maxDepth: 0).run(makeContext(run: run)),
              let depth = depthValue as? FloeLinuxWorkspaceSummaryResult else { return XCTFail("missing depth result") }
        XCTAssertEqual(depth.fileCount, 2)
        XCTAssertEqual(depth.isComplete, false)
        XCTAssertEqual(depth.omittedCount, 1)
        XCTAssertEqual(depth.omittedCountIsLowerBound, true)
        guard case .completed(let limitValue) = await FloeLinuxWorkspaceSummaryWorkload(maxEntries: 1).run(makeContext(run: run)),
              let limited = limitValue as? FloeLinuxWorkspaceSummaryResult else { return XCTFail("missing limit result") }
        XCTAssertEqual(limited.fileCount, 1)
        XCTAssertEqual(limited.isComplete, false)
        XCTAssertEqual(limited.omittedCountIsLowerBound, true)
    }

    func testSummaryReportsUnreadableSubdirectoryAsPartial() async throws {
        if geteuid() == 0 { throw XCTSkip("root can bypass file permission checks") }
        try sandbox.writeWorkspaceFile("locked/hidden.txt", contents: Data("hidden".utf8))
        let locked = sandbox.workspace + "/locked"
        XCTAssertEqual(chmod(locked, 0), 0)
        defer { _ = chmod(locked, 0o700) }
        let run = FloeLinuxRunRef(taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
                                  owner: "t", workspace: sandbox.workspace, workload: "summary")
        guard case .completed(let value) = await FloeLinuxWorkspaceSummaryWorkload().run(makeContext(run: run)),
              let summary = value as? FloeLinuxWorkspaceSummaryResult else { return XCTFail("expected partial result") }
        XCTAssertEqual(summary.isComplete, false)
        XCTAssertEqual(summary.omittedCount, 1)
        XCTAssertEqual(summary.omittedCountIsLowerBound, true)
    }

    func testSummaryCancelsDuringChunkedRead() throws {
        try sandbox.writeWorkspaceFile("large.bin", contents: Data(repeating: 7, count: 2 * 1024 * 1024))
        let count = Mutex(0)
        let options = FloeLinuxSafeTreeWalker.SummaryOptions(maxEntries: 100, maxDepth: 10,
            isCancelled: { count.withLock { $0 += 1; return $0 >= 12 } }, progress: { _, _ in })
        XCTAssertThrowsError(try FloeLinuxSafeTreeWalker.scan(sandbox.workspace, summary: options)) { error in
            XCTAssertTrue(error is CancellationError, "unexpected \(error)")
        }
        XCTAssertGreaterThanOrEqual(count.withLock { $0 }, 12)
    }

    func testSummaryFailsClosedWhenEntryChangesToSymlink() throws {
        try sandbox.writeWorkspaceFile("victim", contents: Data("inside".utf8))
        let outside = sandbox.stateRoot + "/outside"
        try Data("outside".utf8).write(to: URL(fileURLWithPath: outside))
        let options = FloeLinuxSafeTreeWalker.SummaryOptions(maxEntries: 100, maxDepth: 10,
            isCancelled: { false }, progress: { _, _ in })
        XCTAssertThrowsError(try FloeLinuxSafeTreeWalker.scan(sandbox.workspace, beforeEntryOpen: { relative in
            if relative == "victim" {
                try! FileManager.default.removeItem(atPath: self.sandbox.workspace + "/victim")
                try! FileManager.default.createSymbolicLink(atPath: self.sandbox.workspace + "/victim", withDestinationPath: outside)
            }
        }, summary: options))
    }

    func testSummaryRejectsFileAsWorkspaceRoot() async throws {
        try sandbox.writeWorkspaceFile("not-a-directory", contents: Data("file".utf8))
        let file = sandbox.workspace + "/not-a-directory"
        let run = FloeLinuxRunRef(taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
                                  owner: "t", workspace: file, workload: "summary")
        let context = FloeLinuxWorkloadContext(run: run, workspace: file, artifactsDirectory: sandbox.stateRoot,
            deadline: nil, isCancelled: { false }, reportProgress: { _, _ in })
        guard case .failed = await FloeLinuxWorkspaceSummaryWorkload().run(context) else {
            return XCTFail("file root must not be a complete workspace")
        }
    }

    func testSummaryCancelledSwiftTaskBeforeStart() async throws {
        let start = SummaryStartGate()
        let run = FloeLinuxRunRef(taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
                                  owner: "t", workspace: sandbox.workspace, workload: "summary")
        let context = makeContext(run: run)
        let task = Task.detached {
            await start.wait()
            return await FloeLinuxWorkspaceSummaryWorkload().run(context)
        }
        task.cancel(); await start.open()
        guard case .cancelled = await task.value else { return XCTFail("cancelled Task reported completion") }
    }

    func testSummaryCancelledSwiftTaskDuringFileRead() async throws {
        try sandbox.writeWorkspaceFile("large.bin", contents: Data(repeating: 7, count: 2 * 1024 * 1024))
        let run = FloeLinuxRunRef(taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
                                  owner: "t", workspace: sandbox.workspace, workload: "summary")
        let entered = DispatchSemaphore(value: 0), proceed = DispatchSemaphore(value: 0)
        let polls = Mutex(0)
        let context = FloeLinuxWorkloadContext(run: run, workspace: sandbox.workspace, artifactsDirectory: sandbox.stateRoot,
            deadline: nil, isCancelled: {
                let index = polls.withLock { $0 += 1; return $0 }
                if index == 12 { entered.signal(); proceed.wait() }
                return false
            }, reportProgress: { _, _ in })
        let task = Task.detached { await FloeLinuxWorkspaceSummaryWorkload().run(context) }
        let reached: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.global().async { continuation.resume(returning: entered.wait(timeout: .now() + 5) == .success) }
        }
        guard reached else {
            task.cancel(); proceed.signal(); _ = await task.value
            return XCTFail("file-read gate did not enter")
        }
        task.cancel(); proceed.signal()
        guard case .cancelled = await task.value else { return XCTFail("cancelled read reported completion") }
    }

    func testSummaryRespectsCancellationBetweenFiles() async throws {
        for index in 0..<8 {
            try sandbox.writeWorkspaceFile("f\(index).txt", contents: Data("x".utf8))
        }
        let counter = Mutex(0)
        let run = FloeLinuxRunRef(
            taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
            owner: "t", workspace: sandbox.workspace,
            workload: FloeLinuxWorkloadRegistry.workspaceSummaryIdentifier
        )
        var context = makeContext(run: run)
        context = FloeLinuxWorkloadContext(
            run: run,
            workspace: sandbox.workspace,
            artifactsDirectory: context.artifactsDirectory,
            deadline: nil,
            isCancelled: {
                counter.withLock { $0 += 1; return $0 > 3 }
            },
            reportProgress: { _, _ in }
        )
        let workload = FloeLinuxWorkloadRegistry.builtInSummary()
        let outcome = await workload.run(context)
        guard case .cancelled = outcome else {
            return XCTFail("expected cancellation, got \(outcome)")
        }
    }

    func testExecTimeoutEscalatesFromTermToKill() async throws {
        // exec makes sleep the direct child, retaining the ignored SIGTERM
        // disposition. Completion before sleep's natural exit requires SIGKILL.
        let workload = FloeLinuxShellWorkload(command: "trap '' TERM; exec sleep 30", terminationGraceMilliseconds: 300)
        let run = FloeLinuxRunRef(
            taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
            owner: "t", workspace: sandbox.workspace, workload: "exec"
        )
        var context = makeContext(run: run)
        try FileManager.default.createDirectory(
            atPath: context.artifactsDirectory, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        context = FloeLinuxWorkloadContext(
            run: run,
            workspace: sandbox.workspace,
            artifactsDirectory: context.artifactsDirectory,
            deadline: Date().addingTimeInterval(2),
            isCancelled: { false },
            reportProgress: { _, _ in }
        )
        let clock = ContinuousClock()
        let start = clock.now
        let outcome = await workload.run(context)
        guard case .cancelled(let reason) = outcome else {
            return XCTFail("expected cancellation, got \(outcome)")
        }
        XCTAssertEqual(reason, "deadline expired")
        XCTAssertLessThan(clock.now - start, .seconds(15))
    }
}
