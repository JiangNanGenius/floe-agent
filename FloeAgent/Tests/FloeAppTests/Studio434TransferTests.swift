// SPDX-License-Identifier: MPL-2.0
// FloeAppTests — Build 434 terminal input & persistent transfer queue lifecycle.
//
// E01: LocalTerminalOwner must drop input queued against a shell that exits
// naturally (including a delayed exit observed by an in-flight exchange) so it
// never leaks into the next session, while a full-screen presentation handoff
// keeps the SAME live session and its pending input.
// E02: RemoteTransferQueue at its 128-entry durable cap must atomically evict
// the oldest completed/cancelled history to admit a new request while keeping
// queued/running/cancelling, failed, needsReview and conflict entries intact
// across save/load and a real SQLite reopen (ToolboxTransferRepository).
//
//   membership: project.yml FloeAppTests sources +=
//     - path: Tests/FloeAppTests/Studio434TransferTests.swift
//   then `bash FloeAgent/scripts/gen_project.sh`.
#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeExecution
import FloePersistence
import FloeTools
import FloeToolboxCore
import FloeToolboxRemoteFiles
@testable import FloeToolboxFileTransports
@testable import FloeApp

private actor Studio434TransferGate {
    private var released = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func waitForRelease() async {
        if released { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func release() {
        released = true
        let pending = waiters
        waiters.removeAll()
        pending.forEach { $0.resume() }
    }
}

/// In-memory durable repository that round-trips every save through JSON and
/// enforces the same optimistic revision check as the SQLite repository.
private actor Studio434QueueRepository: TransferQueueRepository {
    private let ownerID: UUID
    private var stored: Data?
    private(set) var revision: UInt64 = 0
    private(set) var saveCount = 0

    init(ownerID: UUID) { self.ownerID = ownerID }

    func load(ownerID: UUID) async throws -> TransferQueueState? {
        guard ownerID == self.ownerID, let stored else { return nil }
        let state = try JSONDecoder().decode(TransferQueueState.self, from: stored)
        guard state.ownerID == ownerID, state.revision == revision, state.entries.count <= 128 else {
            throw ToolboxError.corruptStore
        }
        return state
    }

    func save(_ state: TransferQueueState, expectedRevision: UInt64) async throws {
        guard state.ownerID == ownerID, expectedRevision == revision,
              state.revision == expectedRevision + 1, state.entries.count <= 128 else {
            throw ToolboxError.revisionConflict
        }
        stored = try JSONEncoder().encode(state)
        revision = state.revision
        saveCount += 1
    }
}

/// In-process shell stand-in whose blocking exchange can report a delayed
/// natural exit (`alive: false`) after the caller has already queued more keys.
private final class Studio434DelayedExitShellBackend: LocalShellBackend, @unchecked Sendable {
    struct ExchangeRecord: Sendable, Equatable {
        let sessionID: String
        let input: String?
    }
    actor State {
        var openCount = 0
        var exchanges: [ExchangeRecord] = []
        var delayedExit: (sessionID: String, nanoseconds: UInt64)?
        var exchangeEntered = false

        func open() { openCount += 1 }
        func scheduleExit(sessionID: String, nanoseconds: UInt64) {
            delayedExit = (sessionID, nanoseconds)
        }
        func record(_ exchange: ExchangeRecord) {
            exchanges.append(exchange)
            exchangeEntered = true
        }
        func hasEnteredExchange() -> Bool { exchangeEntered }
        func exitDelay(for sessionID: String) -> UInt64? {
            guard delayedExit?.sessionID == sessionID else { return nil }
            return delayedExit?.nanoseconds
        }
        func writes(for sessionID: String) -> [String] {
            exchanges.filter { $0.sessionID == sessionID }.compactMap(\.input)
        }
    }
    private let state = State()
    var openedSessionCount: Int { get async { await state.openCount } }
    func writes(for sessionID: String) async -> [String] { await state.writes(for: sessionID) }
    func hasEnteredExchange() async -> Bool { await state.hasEnteredExchange() }
    func scheduleNaturalExit(sessionID: String, after nanoseconds: UInt64) async {
        await state.scheduleExit(sessionID: sessionID, nanoseconds: nanoseconds)
    }

    func run(_ request: ShellRunRequest, cancellation: CancellationToken?) async -> ShellRunOutcome {
        .exited(code: 0, stdout: "", stderr: "", truncated: false, stderrTruncated: false, durationMs: 0)
    }
    func openSession(_ request: ShellOpenRequest, cancellation: CancellationToken?) async throws -> ShellOpenResult {
        await state.open()
        return ShellOpenResult(sessionID: request.sessionID, initialOutput: "", alive: true)
    }
    func exchangeSession(_ request: ShellExchangeRequest, cancellation: CancellationToken?) async throws -> ShellExchangeResult {
        await state.record(.init(sessionID: request.sessionID, input: request.input))
        if let delay = await state.exitDelay(for: request.sessionID) {
            try? await Task.sleep(nanoseconds: delay)
            return ShellExchangeResult(output: "logout\n", alive: false, exitCode: 0,
                terminalOutput: Data("logout\n".utf8), bytesRead: 7, bytesWritten: request.input?.utf8.count ?? 0)
        }
        try? await Task.sleep(nanoseconds: 2_000_000)
        return ShellExchangeResult(output: "", alive: true, terminalOutput: Data(),
            bytesRead: 0, bytesWritten: request.input?.utf8.count ?? 0)
    }
    func closeSession(sessionID: String) async {}
}

@Suite("Build 434 terminal input and transfer queue lifecycle", .serialized)
struct Studio434TransferTests {
    private func makeRequest(_ source: MachineReference, _ destination: MachineReference, _ index: Int) throws -> RemoteTransferRequest {
        RemoteTransferRequest(sourceMachine: source, destinationMachine: destination,
            source: try RemoteFilePath("/src/file-\(index).bin"),
            destination: try RemoteFilePath("/dst/file-\(index).bin"))
    }

    // MARK: - E02: Persistent transfer queue cap & eviction

    @Test("129th and 130th enqueues evict oldest completed/cancelled history, keep active and recoverable entries, and survive reopen")
    func queueEvictsSettledHistoryAtCapAndReopens() async throws {
        let owner = UUID()
        let source = MachineReference.temporary(connectionID: UUID())
        let destination = MachineReference.temporary(connectionID: UUID())
        let protected: [TransferQueuePhase] = [.failed, .conflict, .needsReview]
        var seeded: [TransferQueueEntry] = []
        for index in 0..<126 {
            let phase: TransferQueuePhase = index < protected.count
                ? protected[index]
                : (index.isMultiple(of: 2) ? .completed : .cancelled)
            seeded.append(TransferQueueEntry(id: UUID(), request: try makeRequest(source, destination, index),
                phase: phase, transfer: nil, resumeCheckpoint: nil, attempt: UUID()))
        }
        let repository = Studio434QueueRepository(ownerID: owner)
        try await repository.save(TransferQueueState(ownerID: owner, revision: 1, entries: seeded), expectedRevision: 0)
        let gate = Studio434TransferGate()
        let queue = RemoteTransferQueue(ownerID: owner, repository: repository) { _, _ in
            await gate.waitForRelease()
            throw RemoteFileError.connectionClosed
        }
        try await queue.restore()
        #expect(await queue.snapshot().entries.count == 126)

        // Occupy the single worker so the next entry stays genuinely .queued.
        let runningID = try await queue.enqueue(try makeRequest(source, destination, 126))
        let runningDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < runningDeadline {
            let lastPhase = await queue.snapshot().entries.last?.phase
            if lastPhase == .running { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(await queue.snapshot().entries.last?.id == runningID)
        #expect(await queue.snapshot().entries.last?.phase == .running)
        let queuedID = try await queue.enqueue(try makeRequest(source, destination, 127))
        #expect(await queue.snapshot().entries.count == 128)
        #expect(await queue.snapshot().entries.last?.phase == .queued)

        // 129th: indices 0...2 are failed/conflict/needsReview and must stay;
        // the oldest evictable record is seeded[3] (.cancelled).
        let evictedCancelled = seeded[3].id
        let savesBefore129 = await repository.saveCount
        let newest129 = try await queue.enqueue(try makeRequest(source, destination, 128))
        let after129 = await queue.snapshot()
        #expect(after129.entries.count == 128)
        #expect(await repository.saveCount == savesBefore129 + 1, "eviction and append must commit in one durable save")
        #expect(!after129.entries.contains { $0.id == evictedCancelled })
        #expect(after129.entries.prefix(3).map(\.id) == seeded.prefix(3).map(\.id))
        #expect(after129.entries.prefix(3).map(\.phase) == protected)
        #expect(after129.entries.contains { $0.id == runningID && $0.phase == .running })
        #expect(after129.entries.contains { $0.id == queuedID && $0.phase == .queued })
        #expect(after129.entries.last?.id == newest129)

        // 130th: now evicts the oldest .completed record (seeded[4]).
        let evictedCompleted = seeded[4].id
        let newest130 = try await queue.enqueue(try makeRequest(source, destination, 129))
        let after130 = await queue.snapshot()
        #expect(after130.entries.count == 128)
        #expect(!after130.entries.contains { $0.id == evictedCompleted })
        #expect(after130.entries.last?.id == newest130)

        await gate.release()
        let settledDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < settledDeadline {
            let tail = await queue.snapshot().entries.suffix(4).map(\.phase)
            if tail == [.failed, .failed, .failed, .failed] { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let settled = await queue.snapshot()
        #expect(settled.entries.suffix(4).map(\.phase) == [.failed, .failed, .failed, .failed])
        await queue.close()

        let reopened = RemoteTransferQueue(ownerID: owner, repository: repository) { _, _ in
            throw RemoteFileError.staleSession
        }
        try await reopened.restore()
        let restored = await reopened.snapshot()
        #expect(restored.entries.count == 128)
        #expect(restored.revision == settled.revision)
        #expect(restored.entries.prefix(3).map(\.id) == seeded.prefix(3).map(\.id))
        #expect(restored.entries.prefix(3).map(\.phase) == protected)
        #expect(!restored.entries.contains { $0.id == evictedCancelled || $0.id == evictedCompleted })
        #expect(restored.entries.suffix(4).map(\.id) == [runningID, queuedID, newest129, newest130])
        #expect(restored.entries.suffix(4).allSatisfy { $0.phase == .failed })
        await reopened.close()
    }

    @Test("129th enqueue refuses without saving when all 128 entries are active or recoverable")
    func queueFullOfProtectedEntriesRejectsWithoutSaving() async throws {
        let owner = UUID()
        let source = MachineReference.temporary(connectionID: UUID())
        let destination = MachineReference.temporary(connectionID: UUID())
        let phases: [TransferQueuePhase] = [.queued, .running, .cancelling, .failed, .conflict, .needsReview]
        var entries: [TransferQueueEntry] = []
        for index in 0..<128 {
            entries.append(TransferQueueEntry(id: UUID(), request: try makeRequest(source, destination, index),
                phase: phases[index % phases.count], transfer: nil, resumeCheckpoint: nil, attempt: UUID()))
        }
        let repository = Studio434QueueRepository(ownerID: owner)
        try await repository.save(TransferQueueState(ownerID: owner, revision: 1, entries: entries), expectedRevision: 0)
        let queue = RemoteTransferQueue(ownerID: owner, repository: repository) { _, _ in
            Issue.record("No queued entry may start while the queue is full of protected records")
            throw RemoteFileError.denied
        }
        try await queue.restore()
        let before = await queue.snapshot()
        #expect(before.entries.count == 128)
        let savesBefore = await repository.saveCount
        await #expect(throws: RemoteFileError.busy) {
            _ = try await queue.enqueue(try makeRequest(source, destination, 128))
        }
        let after = await queue.snapshot()
        #expect(after.entries.map(\.id) == entries.map(\.id))
        #expect(after.revision == before.revision)
        #expect(await repository.saveCount == savesBefore)
        await queue.close()
    }

    @Test("Real SQLite repository evicts at cap and preserves protected history across database reopen")
    func sqliteRepositoryEvictionAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio434-transfer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let databaseURL = root.appendingPathComponent("transfer.sqlite")
        let database = try DatabaseManager(path: databaseURL)
        try await database.migrate()
        let owner = UUID()
        let source = MachineReference.temporary(connectionID: UUID())
        let destination = MachineReference.temporary(connectionID: UUID())
        let protected: [TransferQueuePhase] = [.failed, .conflict, .needsReview, .needsReview]
        var seeded: [TransferQueueEntry] = []
        for index in 0..<128 {
            let phase: TransferQueuePhase = index < protected.count
                ? protected[index]
                : (index.isMultiple(of: 2) ? .completed : .cancelled)
            seeded.append(TransferQueueEntry(id: UUID(), request: try makeRequest(source, destination, index),
                phase: phase, transfer: nil, resumeCheckpoint: nil, attempt: UUID()))
        }
        let repository = ToolboxTransferRepository(database: database)
        try await repository.save(TransferQueueState(ownerID: owner, revision: 1, entries: seeded), expectedRevision: 0)

        let gate = Studio434TransferGate()
        let queue = RemoteTransferQueue(ownerID: owner, repository: repository) { _, _ in
            await gate.waitForRelease()
            throw RemoteFileError.cancelled
        }
        try await queue.restore()
        #expect(await queue.snapshot().entries.count == 128)
        let evictedOnFirstFill = seeded[4].id
        let addedAtCap = try await queue.enqueue(try makeRequest(source, destination, 128))
        let afterFirstFill = await queue.snapshot()
        #expect(afterFirstFill.entries.count == 128)
        #expect(!afterFirstFill.entries.contains { $0.id == evictedOnFirstFill })
        await gate.release()
        await queue.close()

        // Reopen from the same SQLite file through a brand-new DatabaseManager.
        let reopenedDatabase = try DatabaseManager(path: databaseURL)
        let reopenedRepository = ToolboxTransferRepository(database: reopenedDatabase)
        let reopened = RemoteTransferQueue(ownerID: owner, repository: reopenedRepository) { _, _ in
            throw RemoteFileError.cancelled
        }
        try await reopened.restore()
        let restored = await reopened.snapshot()
        #expect(restored.entries.count == 128)
        #expect(restored.entries.prefix(4).map(\.id) == seeded.prefix(4).map(\.id))
        #expect(restored.entries.prefix(4).map(\.phase) == protected)
        #expect(!restored.entries.contains { $0.id == evictedOnFirstFill })
        #expect(restored.entries.last?.id == addedAtCap)
        // Unstarted queued writes are fenced to needsReview on load, never replayed or evicted.
        #expect(restored.entries.last?.phase == .needsReview)

        // The reopened queue is not wedged: a further enqueue evicts the next settled record.
        let evictedAfterReopen = seeded[5].id
        let addedAfterReopen = try await reopened.enqueue(try makeRequest(source, destination, 129))
        let finalState = await reopened.snapshot()
        #expect(finalState.entries.count == 128)
        #expect(!finalState.entries.contains { $0.id == evictedAfterReopen })
        #expect(finalState.entries.contains { $0.id == addedAtCap && $0.phase == .needsReview })
        #expect(finalState.entries.last?.id == addedAfterReopen)
        await reopened.close()
    }

    // MARK: - E01: Local terminal input fencing & full-screen handoff

    @Test("Delayed natural exit drops input queued against the dead shell before a new session opens")
    @MainActor func delayedNaturalExitDoesNotLeakQueuedInputIntoNextSession() async throws {
        let backend = Studio434DelayedExitShellBackend()
        let center = ShellSessionCenter(backend: backend)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio434-terminal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = LocalTerminalOwner(root: root, sessions: center)

        await owner.open()
        let firstSession = try #require(owner.sessionID)
        #expect(owner.alive)
        await backend.scheduleNaturalExit(sessionID: firstSession, after: 120_000_000)

        // Start the real visible loop; its read blocks while the shell exits.
        let embeddedLoop = Task { await owner.pollWhileVisible() }
        let enteredDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await backend.hasEnteredExchange()), ContinuousClock.now < enteredDeadline {
            await Task.yield()
        }
        #expect(await backend.hasEnteredExchange())
        // Keystrokes typed before the delayed exit is observed are accepted
        // against the still-marked-live session, then the shell exits.
        owner.enqueue(Data("echo stale-from-dead-session\n".utf8))
        let exitDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while owner.alive, ContinuousClock.now < exitDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        embeddedLoop.cancel()
        await embeddedLoop.value
        #expect(!owner.alive)
        #expect(owner.sessionID == nil)

        // Restart and pump the new session: no byte from the dead session may arrive.
        await owner.open()
        let secondSession = try #require(owner.sessionID)
        #expect(secondSession != firstSession)
        #expect(owner.alive)
        #if DEBUG
        await owner.pollOnceForTesting()
        #else
        let resumed = Task { await owner.pollWhileVisible() }
        try await Task.sleep(for: .milliseconds(30))
        resumed.cancel()
        await resumed.value
        #endif
        let secondWrites = await backend.writes(for: secondSession)
        #expect(secondWrites.isEmpty, "queued input from the exited shell leaked into the new session: \(secondWrites)")
        #expect(owner.alive)
        await owner.close()
    }

    @Test("Late completion of a dead session's exchange never clears input typed for the new session")
    @MainActor func lateDeadSessionCompletionKeepsNewSessionInput() async throws {
        let backend = Studio434DelayedExitShellBackend()
        let center = ShellSessionCenter(backend: backend)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio434-terminal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = LocalTerminalOwner(root: root, sessions: center)

        await owner.open()
        let firstSession = try #require(owner.sessionID)
        await backend.scheduleNaturalExit(sessionID: firstSession, after: 100_000_000)
        let stalePoll = Task { await owner.pollWhileVisible() }
        let enteredDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !(await backend.hasEnteredExchange()), ContinuousClock.now < enteredDeadline {
            await Task.yield()
        }
        #expect(await backend.hasEnteredExchange())

        // Close and reopen while the old backend read is still suspended.
        await owner.close()
        await owner.open()
        let secondSession = try #require(owner.sessionID)
        #expect(secondSession != firstSession)
        owner.enqueue(Data("for-second-session\n".utf8))
        // Let the old session's delayed exit return now.
        try await Task.sleep(for: .milliseconds(150))
        stalePoll.cancel()
        await stalePoll.value
        #expect(owner.alive)
        #expect(owner.sessionID == secondSession)
        #if DEBUG
        await owner.pollOnceForTesting()
        #endif
        let secondWrites = await backend.writes(for: secondSession)
        #expect(secondWrites.contains("for-second-session\n"), "live input for the new session was lost: \(secondWrites)")
        await owner.close()
    }

    @Test("Full-screen handoff keeps the same live session and delivers pending input once")
    @MainActor func fullscreenHandoffPreservesSessionAndPendingInput() async throws {
        let backend = Studio434DelayedExitShellBackend()
        let center = ShellSessionCenter(backend: backend)
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio434-terminal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = LocalTerminalOwner(root: root, sessions: center)

        // Embedded presentation opens the shell and starts polling.
        let embedded = Task {
            await owner.startIfNeeded()
            await owner.pollWhileVisible()
        }
        let openDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while !owner.alive, ContinuousClock.now < openDeadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let sessionID = try #require(owner.sessionID)

        // Full-screen cover replaces embedded content (cancelling its .task)
        // and joins the SAME owner from its own .task.
        owner.enqueue(Data("typed-across-fullscreen\n".utf8))
        embedded.cancel()
        await embedded.value
        let fullscreen = Task {
            await owner.startIfNeeded()
            await owner.pollWhileVisible()
        }
        let writeDeadline = ContinuousClock.now.advanced(by: .seconds(2))
        while ContinuousClock.now < writeDeadline {
            let writes = await backend.writes(for: sessionID)
            if !writes.isEmpty { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        fullscreen.cancel()
        await fullscreen.value

        #expect(await backend.openedSessionCount == 1)
        #expect(owner.sessionID == sessionID)
        #expect(owner.alive)
        #expect(await backend.writes(for: sessionID) == ["typed-across-fullscreen\n"])
        await owner.close()
    }
}
#endif
