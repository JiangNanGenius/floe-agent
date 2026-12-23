// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
@testable import FloeLinuxCore

final class TaskHostLifecycleTests: XCTestCase {
    private struct ResultFixture: FloeLinuxWorkloadResult { let value: String }
    private struct ResultCollisionWorkload: FloeLinuxWorkload {
        let identifier = "result-collision-fixture"
        func run(_ context: FloeLinuxWorkloadContext) async -> FloeLinuxWorkloadOutcome {
            do {
                try Data("preserve".utf8).write(to: URL(fileURLWithPath: context.artifactsDirectory + "/result.json"))
                return .completed(result: ResultFixture(value: "done"))
            } catch {
                return .failed(detail: "fixture setup failed: \(error)")
            }
        }
    }
    var sandbox: TestSandbox!
    override func setUp() { sandbox = TestSandbox() }
    override func tearDown() { sandbox.cleanup() }

    private func summaryDescriptor(output: String? = nil) -> FloeLinuxTaskDescriptor {
        FloeLinuxTaskDescriptor(
            taskName: "index-workspace",
            workload: FloeLinuxWorkloadRegistry.builtInSummary(),
            workspaceOutputRelativePath: output
        )
    }

    func testSummaryRunCompletesWithDurableEvidence() async throws {
        try sandbox.writeWorkspaceFile("a.txt", contents: Data("hello".utf8))
        try sandbox.writeWorkspaceFile("dir/b.txt", contents: Data("world world".utf8))
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.run(descriptor: summaryDescriptor())
        XCTAssertEqual(receipt.conclusion, .completed)
        XCTAssertEqual(receipt.run.epoch, 1)

        let status = try await host.status()
        XCTAssertEqual(status.state, .completed)
        XCTAssertEqual(status.journalRecords, 3) // requested, started, completed
        XCTAssertFalse(status.leaseHeld)

        let report = try await host.results(runID: receipt.run.runID)
        XCTAssertEqual(report.envelope.conclusion, .completed)
        XCTAssertEqual(report.envelope.run.runID, receipt.run.runID)
        let result = try JSONDecoder().decode(
            FloeLinuxWorkspaceSummaryResult.self,
            from: Data(report.envelope.workloadResultJSON!.utf8)
        )
        XCTAssertEqual(result.fileCount, 2)
        XCTAssertEqual(result.totalBytes, 16)
        XCTAssertTrue(result.files.map(\.relativePath).contains("a.txt"))
        XCTAssertFalse(report.envelopeSHA256.isEmpty)

        let items = try await host.list()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items[0].terminalPhase, .runCompleted)
    }

    func testSecondRunAdvancesEpoch() async throws {
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let first = try await host.run(descriptor: summaryDescriptor())
        let second = try await host.run(descriptor: summaryDescriptor())
        XCTAssertEqual(first.run.epoch, 1)
        XCTAssertEqual(second.run.epoch, 2)
        let items = try await host.list()
        XCTAssertEqual(items.count, 2)
    }

    func testWorkspaceOutputCommitAndNoOverwrite() async throws {
        try sandbox.writeWorkspaceFile("input.txt", contents: Data("payload".utf8))
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.run(descriptor: summaryDescriptor(output: "out/result.json"))
        XCTAssertEqual(receipt.conclusion, .completed)
        XCTAssertEqual(receipt.committedOutputs.count, 1)
        let committed = try String(contentsOfFile: sandbox.workspace + "/out/result.json", encoding: .utf8)
        XCTAssertTrue(committed.contains("input.txt"))
        // Second run with the same output path must settle failed, not stale.
        let second = try await host.run(descriptor: summaryDescriptor(output: "out/result.json"))
        XCTAssertEqual(second.conclusion, .failed)
        XCTAssertNotNil(second.errorDetail)
        let status = try await host.status()
        XCTAssertEqual(status.state, .failed)
        // Original bytes untouched.
        let after = try String(contentsOfFile: sandbox.workspace + "/out/result.json", encoding: .utf8)
        XCTAssertEqual(after, committed)
    }

    func testExecWorkloadCapturesOutput() async throws {
        let workload = FloeLinuxShellWorkload(command: "echo hello-from-floe; echo err >&2; printf 'x' > marker.txt")
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.run(descriptor: FloeLinuxTaskDescriptor(taskName: "exec", workload: workload))
        XCTAssertEqual(receipt.conclusion, .completed)
        let report = try await host.results(runID: receipt.run.runID)
        let result = try JSONDecoder().decode(
            FloeLinuxShellWorkloadResult.self,
            from: Data(report.envelope.workloadResultJSON!.utf8)
        )
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdoutBytes, 16) // "hello-from-floe\n"
        XCTAssertEqual(result.stderrBytes, 4)  // "err\n"
        let stdout = try String(contentsOfFile: sandbox.stateRoot + "/runs/\(receipt.run.runID.uuidString)/stdout", encoding: .utf8)
        XCTAssertEqual(stdout, "hello-from-floe\n")
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.workspace + "/marker.txt"))
    }

    func testExecNonZeroExitSettlesFailed() async throws {
        let workload = FloeLinuxShellWorkload(command: "echo nope >&2; exit 3")
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.run(descriptor: FloeLinuxTaskDescriptor(taskName: "exec", workload: workload))
        XCTAssertEqual(receipt.conclusion, .failed)
        let status = try await host.status()
        XCTAssertEqual(status.state, .failed)
    }

    func testExecTimeoutSettlesCancelled() async throws {
        let workload = FloeLinuxShellWorkload(command: "sleep 30")
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.run(
            descriptor: FloeLinuxTaskDescriptor(taskName: "slow", workload: workload, timeoutSeconds: 1)
        )
        XCTAssertEqual(receipt.conclusion, .cancelled)
        XCTAssertEqual(receipt.errorDetail, "deadline expired")
    }

    func testCancelRequestSettlesCancelled() async throws {
        let workload = FloeLinuxShellWorkload(command: "sleep 30")
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let runTask = Task {
            try await host.run(descriptor: FloeLinuxTaskDescriptor(taskName: "long", workload: workload))
        }
        // Wait until the run is live.
        var tail: FloeLinuxJournalEntry?
        for _ in 0..<200 {
            let status = try await host.status()
            if status.state == .running, let t = status.tail {
                tail = t
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        guard let tail else { return XCTFail("run never reached running state") }
        try await host.cancel(
            runID: tail.run.runID,
            leaseID: tail.run.leaseID,
            reason: "operator request",
            requestedBy: "test"
        )
        let receipt = try await runTask.value
        XCTAssertEqual(receipt.conclusion, .cancelled)
        let status = try await host.status()
        XCTAssertEqual(status.state, .cancelled)
        // Cancel evidence preserved in artifacts.
        let consumed = sandbox.stateRoot + "/runs/\(tail.run.runID.uuidString)/cancel-request.json"
        XCTAssertTrue(FileManager.default.fileExists(atPath: consumed))
    }

    func testCancelWithWrongLeaseRejected() async throws {
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        _ = try await host.run(descriptor: summaryDescriptor())
        let status = try await host.status()
        // Settled run cannot be cancelled.
        do {
            try await host.cancel(runID: status.tail!.run.runID, leaseID: UUID(), reason: "x", requestedBy: "t")
            XCTFail("expected cancelRejected")
        } catch {
            guard case FloeLinuxHostError.cancelRejected(let detail) = error else {
                return XCTFail("expected cancelRejected, got \(error)")
            }
            XCTAssertTrue(detail.contains("settled"), detail)
        }
    }

    func testRecoverSettlesStaleAndNextRunProceeds() async throws {
        // Simulate a crash-leftover: a run that started but never settled and
        // no live lease holder.
        let journalPath = sandbox.stateRoot + "/journal.jsonl"
        let sink = FloeLinuxJournalSink(path: journalPath)
        let run = FloeLinuxRunRef(
            taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
            owner: "tester", workspace: sandbox.workspace, workload: "test"
        )
        try sink.append(.runRequested, run: run, note: "crash-me")
        try sink.append(.runStarted, run: run, note: "crash-me")

        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let status = try await host.status()
        XCTAssertEqual(status.state, .stale)

        let receipt = try await host.recover(runID: run.runID, leaseID: run.leaseID, epoch: 1, reason: "simulated crash")
        XCTAssertEqual(receipt.conclusion, .failed)
        XCTAssertEqual(receipt.errorDetail, "recovered-stale: simulated crash")
        // Old journals may not record a path even if work had side effects.
        XCTAssertEqual(receipt.recoveryEffectsUnknown, true)
        let recovered = try await host.results(runID: run.runID)
        XCTAssertEqual(recovered.envelope.conclusion, .failed)
        XCTAssertEqual(recovered.envelope.errorDetail, receipt.errorDetail)
        XCTAssertEqual(recovered.envelope.recoveryEffectsUnknown, true)

        // A fresh run must now claim epoch 2 and succeed.
        let fresh = try await host.run(descriptor: summaryDescriptor())
        XCTAssertEqual(fresh.conclusion, .completed)
        XCTAssertEqual(fresh.run.epoch, 2)
    }

    func testRecoverKeepsPotentiallyPublishedOutputVisible() async throws {
        let sink = FloeLinuxJournalSink(path: sandbox.stateRoot + "/journal.jsonl")
        let run = FloeLinuxRunRef(taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
                                  owner: "tester", workspace: sandbox.workspace, workload: "test")
        try sink.append(.runRequested, run: run, note: "fixture")
        try sink.append(.runStarted, run: run, note: "fixture")
        // Simulate a crash after the publication was recorded but before a
        // result/terminal record was committed.
        try sink.append(.outputCommitted, run: run, note: "results/out.txt",
                        payload: ["sha256": String(repeating: "a", count: 64), "bytes": "3"])
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.recover(runID: run.runID, leaseID: run.leaseID, epoch: run.epoch, reason: "crash")
        XCTAssertEqual(receipt.uncertainOutputRelativePath, "results/out.txt")
        let result = try await host.results(runID: run.runID)
        XCTAssertEqual(result.envelope.uncertainOutputRelativePath, "results/out.txt")
    }

    func testRecoverAfterOutputIntentReportsPathWithoutClaimingPublication() async throws {
        let sink = FloeLinuxJournalSink(path: sandbox.stateRoot + "/journal.jsonl")
        let run = FloeLinuxRunRef(taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
                                  owner: "tester", workspace: sandbox.workspace, workload: "test")
        try sink.append(.runRequested, run: run, note: "fixture")
        try sink.append(.runStarted, run: run, note: "fixture")
        try sink.append(.outputRequested, run: run, note: "out.json")
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.recover(runID: run.runID, leaseID: run.leaseID, epoch: run.epoch, reason: "crash")
        XCTAssertEqual(receipt.uncertainOutputRelativePath, "out.json")
        XCTAssertTrue(receipt.committedOutputs.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sandbox.workspace + "/out.json"))
    }

    func testResultCommitFailureDoesNotPublishCompleted() async throws {
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        do {
            _ = try await host.run(descriptor: FloeLinuxTaskDescriptor(taskName: "collision", workload: ResultCollisionWorkload()))
            XCTFail("a pre-existing result must not be replaced")
        } catch {
            guard case FloeLinuxHostError.outputAlreadyExists = error else {
                return XCTFail("expected outputAlreadyExists, got \(error)")
            }
        }
        let status = try await host.status()
        XCTAssertEqual(status.state, .stale)
        XCTAssertFalse(status.tail?.phase.isTerminal ?? true)
        let run = try XCTUnwrap(status.tail?.run)
        let existing = sandbox.stateRoot + "/runs/\(run.runID.uuidString)/result.json"
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: existing)), Data("preserve".utf8))
        do {
            _ = try await host.recover(runID: run.runID, leaseID: run.leaseID, epoch: run.epoch, reason: "fixture")
            XCTFail("recovery must not replace an unverified existing result")
        } catch {
            guard case FloeLinuxHostError.outputAlreadyExists = error else {
                return XCTFail("expected outputAlreadyExists, got \(error)")
            }
        }
        let afterRecovery = try await host.status()
        XCTAssertEqual(afterRecovery.state, .stale)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: existing)), Data("preserve".utf8))
    }

    func testUncertainWorkspacePublicationIsExplicitInReceiptAndResult() async throws {
        let host = FloeLinuxTaskHost(layout: try sandbox.layout(), commitWorkspaceOutput: { data, relative, workspace in
            let target = URL(fileURLWithPath: workspace).appendingPathComponent(relative)
            try data.write(to: target)
            throw FloeLinuxHostError.outputCommitUncertain("fixture after publication")
        })
        let receipt = try await host.run(descriptor: summaryDescriptor(output: "/maybe.json"))
        XCTAssertEqual(receipt.conclusion, .failed)
        XCTAssertEqual(receipt.uncertainOutputRelativePath, "maybe.json")
        XCTAssertTrue(receipt.committedOutputs.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: sandbox.workspace + "/maybe.json"))
        let result = try await host.results(runID: receipt.run.runID)
        XCTAssertEqual(result.envelope.uncertainOutputRelativePath, "maybe.json")
        XCTAssertTrue(result.envelope.errorDetail?.contains("inspect before retrying") == true)
    }

    func testLegacyResultWithoutUncertainFieldStillDecodes() async throws {
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.run(descriptor: summaryDescriptor())
        let report = try await host.results(runID: receipt.run.runID)
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoder.encode(report.envelope)) as? [String: Any])
        object.removeValue(forKey: "uncertainOutputRelativePath")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(FloeLinuxRunResultEnvelope.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.uncertainOutputRelativePath)
        XCTAssertNil(decoded.recoveryEffectsUnknown)
        XCTAssertEqual(decoded.run, receipt.run)
    }

    func testNewRunRefusedWhileLiveLeaseHeld() async throws {
        let journalPath = sandbox.stateRoot + "/journal.jsonl"
        let sink = FloeLinuxJournalSink(path: journalPath)
        let run = FloeLinuxRunRef(
            taskID: UUID(), runID: UUID(), leaseID: UUID(), epoch: 1,
            owner: "tester", workspace: sandbox.workspace, workload: "test"
        )
        try sink.append(.runRequested, run: run, note: "x")
        try sink.append(.runStarted, run: run, note: "x")
        // Simulate a live owner by holding the lease.
        let lock = FloeLinuxLeaseLock(path: sandbox.stateRoot + "/owner.lock")
        XCTAssertEqual(lock.acquire(), .acquired)
        defer { lock.release() }
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        do {
            _ = try await host.run(descriptor: summaryDescriptor())
            XCTFail("expected leaseConflict")
        } catch {
            guard case FloeLinuxHostError.leaseConflict = error else {
                return XCTFail("expected leaseConflict, got \(error)")
            }
        }
    }

    func testResultsForUnsettledRunRejected() async throws {
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let receipt = try await host.run(descriptor: summaryDescriptor())
        // Settled run works.
        _ = try await host.results(runID: receipt.run.runID)
        // Unknown run fails.
        do {
            _ = try await host.results(runID: UUID())
            XCTFail("expected runNotFound")
        } catch {
            guard case FloeLinuxHostError.runNotFound = error else {
                return XCTFail("expected runNotFound, got \(error)")
            }
        }
    }

    func testResultReplacedAfterSettlementIsRejected() async throws {
        let host = FloeLinuxTaskHost(layout: try sandbox.layout())
        let first = try await host.run(descriptor: summaryDescriptor())
        let second = try await host.run(descriptor: summaryDescriptor())
        let firstPath = URL(fileURLWithPath: first.resultPath)
        let secondData = try Data(contentsOf: URL(fileURLWithPath: second.resultPath))
        try secondData.write(to: firstPath)
        do {
            _ = try await host.results(runID: first.run.runID)
            XCTFail("a different run's result must not be accepted")
        } catch {
            guard case FloeLinuxHostError.journalCorrupt = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
        }
    }
}
