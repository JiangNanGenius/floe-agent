// SPDX-License-Identifier: MPL-2.0
import XCTest
@testable import FloeLinuxCore

private func makeRunRef(epoch: UInt64) -> FloeLinuxRunRef {
    FloeLinuxRunRef(
        taskID: UUID(),
        runID: UUID(),
        leaseID: UUID(),
        epoch: epoch,
        owner: "tester",
        workspace: "/tmp/w",
        workload: "test"
    )
}

private final class JournalReadResult: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<[FloeLinuxJournalEntry], Error>?
    func set(_ value: Result<[FloeLinuxJournalEntry], Error>) { lock.lock(); stored = value; lock.unlock() }
    func get() -> Result<[FloeLinuxJournalEntry], Error>? { lock.lock(); defer { lock.unlock() }; return stored }
}

final class JournalTests: XCTestCase {
    var sandbox: TestSandbox!
    var journalPath: String!
    var sink: FloeLinuxJournalSink!

    override func setUp() {
        sandbox = TestSandbox()
        journalPath = sandbox.stateRoot + "/journal.jsonl"
        sink = FloeLinuxJournalSink(path: journalPath)
    }
    override func tearDown() { sandbox.cleanup() }

    func testHappyPathChainVerifies() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "t")
        try sink.append(.runStarted, run: run, note: "s")
        try sink.append(.runCompleted, run: run, note: "done")
        let entries = try FloeLinuxJournal.load(path: journalPath)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.first?.sequence, 1)
        XCTAssertEqual(entries.last?.phase, .runCompleted)
        XCTAssertNotEqual(entries[0].digest, entries[1].digest)
    }

    func testNonRegularJournalIsRejectedInsteadOfTreatedAsEmpty() throws {
        try FileManager.default.createDirectory(atPath: journalPath, withIntermediateDirectories: false)
        XCTAssertThrowsError(try FloeLinuxJournal.load(path: journalPath)) { error in
            guard case FloeLinuxHostError.journalCorrupt = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
        }
    }

    func testJournalSymlinkIsRejectedWithoutTouchingTarget() throws {
        let target = sandbox.stateRoot + "/journal-target"
        let content = Data()
        try content.write(to: URL(fileURLWithPath: target))
        try FileManager.default.createSymbolicLink(atPath: journalPath, withDestinationPath: target)
        XCTAssertThrowsError(try FloeLinuxJournal.load(path: journalPath))
        XCTAssertThrowsError(try sink.append(.runRequested, run: makeRunRef(epoch: 1), note: "x"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), content)
    }

    func testFirstRecordMustBeRequestedWithEpochOne() throws {
        let run = makeRunRef(epoch: 2)
        XCTAssertThrowsError(try sink.append(.runRequested, run: run, note: "x")) { error in
            guard case FloeLinuxHostError.journalCorrupt(let detail) = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
            XCTAssertTrue(detail.contains("epoch"), detail)
        }
    }

    func testAppendAfterTerminalRequiresNextEpoch() throws {
        let run1 = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run1, note: "t")
        try sink.append(.runCancelled, run: run1, note: "c")
        // Same epoch again must be rejected.
        XCTAssertThrowsError(try sink.append(.runRequested, run: run1, note: "again")) { error in
            guard case FloeLinuxHostError.journalCorrupt = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
        }
        let run2 = makeRunRef(epoch: 2)
        try sink.append(.runRequested, run: run2, note: "second")
        let entries = try FloeLinuxJournal.load(path: journalPath)
        XCTAssertEqual(entries.count, 3)
    }

    func testNonTerminalRunBlocksNewRun() throws {
        let run1 = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run1, note: "t")
        try sink.append(.runStarted, run: run1, note: "s")
        let run2 = makeRunRef(epoch: 2)
        XCTAssertThrowsError(try sink.append(.runRequested, run: run2, note: "intruder")) { error in
            guard case FloeLinuxHostError.journalCorrupt(let detail) = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
            XCTAssertTrue(detail.contains("still open"), detail)
        }
    }

    func testActiveRunCannotChangeOwnerOrWorkspace() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "requested")
        var altered = run
        altered.workspace = "/tmp/other"
        altered.owner = "other-owner"
        XCTAssertThrowsError(try sink.append(.runStarted, run: altered, note: "changed identity")) { error in
            guard case FloeLinuxHostError.journalCorrupt = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
        }
        XCTAssertEqual(try FloeLinuxJournal.load(path: journalPath).count, 1)
    }

    func testCompleteRecordWithoutNewlineIsRejectedBeforeAppend() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "requested")
        let original = try Data(contentsOf: URL(fileURLWithPath: journalPath))
        XCTAssertEqual(original.last, 10)
        try Data(original.dropLast()).write(to: URL(fileURLWithPath: journalPath))
        XCTAssertThrowsError(try FloeLinuxJournal.load(path: journalPath))
        XCTAssertThrowsError(try sink.append(.runStarted, run: run, note: "started"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: journalPath)), Data(original.dropLast()))
    }

    func testPreviouslyUsedRunIDCannotStartAnotherEpoch() throws {
        let first = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: first, note: "one")
        try sink.append(.runCompleted, run: first, note: "done")
        let second = makeRunRef(epoch: 2)
        try sink.append(.runRequested, run: second, note: "two")
        try sink.append(.runCompleted, run: second, note: "done")
        var reused = makeRunRef(epoch: 3)
        reused.runID = first.runID
        XCTAssertThrowsError(try sink.append(.runRequested, run: reused, note: "reused"))
        XCTAssertEqual(try FloeLinuxJournal.load(path: journalPath).count, 4)
    }

    func testReplacedJournalPathCannotAppendToOldInode() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "requested")
        let oldPath = sandbox.stateRoot + "/old-journal"
        try FileManager.default.moveItem(atPath: journalPath, toPath: oldPath)
        try FileManager.default.copyItem(atPath: oldPath, toPath: journalPath)
        let beforeOld = try Data(contentsOf: URL(fileURLWithPath: oldPath))
        let beforeNew = try Data(contentsOf: URL(fileURLWithPath: journalPath))
        XCTAssertThrowsError(try sink.append(.runStarted, run: run, note: "started"))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: oldPath)), beforeOld)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: journalPath)), beforeNew)
    }

    func testReaderWaitsForCooperatingWriterToFinishRecord() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "requested")
        let completePath = sandbox.stateRoot + "/complete-journal"
        try FileManager.default.copyItem(atPath: journalPath, toPath: completePath)
        let completeSink = FloeLinuxJournalSink(path: completePath)
        try completeSink.append(.runStarted, run: run, note: "started")
        let original = try Data(contentsOf: URL(fileURLWithPath: journalPath))
        let complete = try Data(contentsOf: URL(fileURLWithPath: completePath))
        let next = Data(complete.dropFirst(original.count))
        XCTAssertGreaterThan(next.count, 2)
        let fd = FloePOSIX.openFile(journalPath, flags: O_WRONLY | O_APPEND).fd
        XCTAssertGreaterThanOrEqual(fd, 0)
        guard fd >= 0 else { return }
        defer { _ = close(fd) }
        XCTAssertEqual(FloePOSIX.flockFD(fd, operation: LOCK_EX), 0)
        var locked = true
        defer { if locked { _ = FloePOSIX.flockFD(fd, operation: LOCK_UN) } }
        let split = next.count / 2
        let first = next.prefix(split), second = next.suffix(next.count - split)
        let firstWritten = first.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        XCTAssertEqual(firstWritten, first.count)
        let started = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
        let result = JournalReadResult(), path = journalPath!
        DispatchQueue.global().async {
            started.signal()
            result.set(Result { try FloeLinuxJournal.load(path: path) })
            done.signal()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2), .success)
        XCTAssertEqual(done.wait(timeout: .now() + .milliseconds(150)), .timedOut)
        let secondWritten = second.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        XCTAssertEqual(secondWritten, second.count)
        XCTAssertEqual(FloePOSIX.flockFD(fd, operation: LOCK_UN), 0)
        locked = false
        XCTAssertEqual(done.wait(timeout: .now() + 2), .success)
        let entries = try XCTUnwrap(result.get()).get()
        XCTAssertEqual(entries.map(\.phase), [.runRequested, .runStarted])
    }

    func testReaderRejectsNonAdjacentDuplicateRunIDWithValidHashes() throws {
        let first = makeRunRef(epoch: 1), second = makeRunRef(epoch: 2), third = makeRunRef(epoch: 3)
        try sink.append(.runRequested, run: first, note: "one")
        try sink.append(.runCompleted, run: first, note: "done")
        try sink.append(.runRequested, run: second, note: "two")
        try sink.append(.runCompleted, run: second, note: "done")
        try sink.append(.runRequested, run: third, note: "three")
        var entries = try FloeLinuxJournal.load(path: journalPath)
        entries[4].run.runID = first.runID
        entries[4].digest = try FloeLinuxJournalEntry.computeDigest(entries[4].digestEnvelope())
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]; encoder.dateEncodingStrategy = .iso8601
        var data = Data()
        for entry in entries { data.append(try encoder.encode(entry)); data.append(10) }
        try data.write(to: URL(fileURLWithPath: journalPath))
        XCTAssertThrowsError(try FloeLinuxJournal.load(path: journalPath)) { error in
            guard case FloeLinuxHostError.journalCorrupt = error else { return XCTFail("unexpected \(error)") }
        }
    }

    func testCorruptMiddleLineDetected() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "t")
        try sink.append(.runCompleted, run: run, note: "done")
        var text = try String(contentsOfFile: journalPath, encoding: .utf8)
        text = text.replacingOccurrences(of: "\"note\":\"t\"", with: "\"note\":\"tampered\"")
        try text.write(toFile: journalPath, atomically: true, encoding: .utf8)
        XCTAssertThrowsError(try FloeLinuxJournal.load(path: journalPath)) { error in
            guard case FloeLinuxHostError.journalCorrupt(let detail) = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
            XCTAssertTrue(detail.contains("digest mismatch"), detail)
        }
    }

    func testTruncatedTailLineDetected() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "t")
        try sink.append(.runStarted, run: run, note: "s")
        let data = try Data(contentsOf: URL(fileURLWithPath: journalPath))
        let truncated = data.prefix(data.count - 10)
        try truncated.write(to: URL(fileURLWithPath: journalPath))
        XCTAssertThrowsError(try FloeLinuxJournal.load(path: journalPath)) { error in
            guard case FloeLinuxHostError.journalCorrupt = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
        }
    }

    func testTerminalRecordRejectsLaterAppendForSameRun() throws {
        let run = makeRunRef(epoch: 1)
        try sink.append(.runRequested, run: run, note: "t")
        try sink.append(.runFailed, run: run, note: "boom")
        XCTAssertThrowsError(try sink.append(.workProgress, run: run, note: "late")) { error in
            guard case FloeLinuxHostError.journalCorrupt = error else {
                return XCTFail("expected journalCorrupt, got \(error)")
            }
        }
    }
}

final class LeaseTests: XCTestCase {
    var sandbox: TestSandbox!
    override func setUp() { sandbox = TestSandbox() }
    override func tearDown() { sandbox.cleanup() }

    func testLeaseRefusesSymlinkWithoutTouchingTarget() throws {
        let target = sandbox.stateRoot + "/existing"
        let path = sandbox.stateRoot + "/owner.lock"
        let content = Data("preserve".utf8)
        try content.write(to: URL(fileURLWithPath: target))
        try FileManager.default.createSymbolicLink(atPath: path, withDestinationPath: target)
        let lease = FloeLinuxLeaseLock(path: path)
        XCTAssertEqual(lease.acquire(), .error(ELOOP))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: target)), content)
    }

    func testSingleAcquisitionAndRelease() {
        let path = sandbox.stateRoot + "/owner.lock"
        let lock = FloeLinuxLeaseLock(path: path)
        XCTAssertEqual(lock.acquire(), .acquired)
        XCTAssertTrue(lock.isHeldByMe)
        lock.release()
        XCTAssertFalse(lock.isHeldByMe)
    }

    func testSecondHolderRefusedWhileHeld() {
        let path = sandbox.stateRoot + "/owner.lock"
        let first = FloeLinuxLeaseLock(path: path)
        let second = FloeLinuxLeaseLock(path: path)
        XCTAssertEqual(first.acquire(), .acquired)
        XCTAssertEqual(second.acquire(), .heldByOther)
        XCTAssertTrue(FloeLinuxLeaseLock.isHeld(path: path))
        first.release()
        XCTAssertEqual(second.acquire(), .acquired)
        second.release()
        XCTAssertFalse(FloeLinuxLeaseLock.isHeld(path: path))
    }
}
