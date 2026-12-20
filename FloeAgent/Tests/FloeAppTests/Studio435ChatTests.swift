// SPDX-License-Identifier: MPL-2.0
// FloeAppTests — Build 435 C02/E03 queued-message edit durability & terminal
// assistant input receipts.
//
// Covers the real UI → view model → ConversationCenter → RunningInputStore
// path and the real LocalTerminalOwner / SSHSessionOwner / ToolboxTerminalSession
// → ToolboxNativeTool path:
// * queued edits never dismiss before the durable write commits; consumed,
//   removed, concurrently edited or failed writes keep the draft for copy,
//   restore-to-composer or explicit same-row retry; re-entrant saves and late
//   completions cannot double-submit or dismiss a replacement editor
// * the local 64 KiB pending-input cap and dead-shell boundaries return an
//   explicit rejection and retain undelivered bytes without leaking or
//   replaying them into a new output generation
// * SSH sends/resizes without a live PTY throw instead of silently succeeding;
//   a detach/reattach during a write reports unconfirmed (`outcomeUnknown`)
//   and never replays bytes onto the replacement channel
//
// Target membership (Main-owned): add
//   - path: Tests/FloeAppTests/Studio435ChatTests.swift
// to the explicit FloeAppTests sources in `FloeAgent/project.yml`, then run
// `bash FloeAgent/scripts/gen_project.sh`.

#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeModels
import FloePersistence
import FloeExecution
import FloeTools
import FloeToolboxCore
import FloeToolboxHost
@testable import FloeApp

// MARK: - Deterministic fixtures

private actor Studio435Gate {
    private var isOpen = false
    private var entered = false
    private var openWaiters: [CheckedContinuation<Void, Never>] = []

    func signalEntered() {
        entered = true
    }

    func waitUntilEntered() async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(10))
        while !entered {
            guard clock.now < deadline else {
                open()
                throw FloeError.internalError("Expected input operation never entered the test gate")
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { openWaiters.append($0) }
    }

    func open() {
        isOpen = true
        let waiters = openWaiters
        openWaiters.removeAll()
        waiters.forEach { $0.resume() }
    }
}

private final class Studio435ScriptedShellBackend: LocalShellBackend, @unchecked Sendable {
    struct Write: Equatable, Sendable {
        let sessionID: String
        let input: String
    }

    private let lock = NSLock()
    private var writes: [Write] = []
    private var exchangeGate: Studio435Gate?
    private var failNextExchange = false
    private var exitOnNextExchange = false

    func blockNextExchange(on gate: Studio435Gate) {
        lock.lock(); exchangeGate = gate; lock.unlock()
    }

    func failOnce() {
        lock.lock(); failNextExchange = true; lock.unlock()
    }

    func exitOnce() {
        lock.lock(); exitOnNextExchange = true; lock.unlock()
    }

    func recordedWrites() -> [Write] {
        lock.lock(); defer { lock.unlock() }; return writes
    }

    func run(_ request: ShellRunRequest, cancellation: CancellationToken?) async -> ShellRunOutcome {
        .exited(code: 0, stdout: "", stderr: "", truncated: false, stderrTruncated: false, durationMs: 0)
    }

    func openSession(_ request: ShellOpenRequest, cancellation: CancellationToken?) async throws -> ShellOpenResult {
        ShellOpenResult(sessionID: request.sessionID, initialOutput: "", alive: true)
    }

    func exchangeSession(_ request: ShellExchangeRequest, cancellation: CancellationToken?) async throws -> ShellExchangeResult {
        let (gate, shouldFail, shouldExit) = lock.withLock {
            let gate = exchangeGate
            exchangeGate = nil
            let shouldFail = failNextExchange
            failNextExchange = false
            let shouldExit = exitOnNextExchange
            exitOnNextExchange = false
            // `shouldExit` models a shell that exited BEFORE accepting stdin
            // (bytesWritten == 0), so no bytes reached the backend's input stream.
            if !shouldExit, let input = request.input, !input.isEmpty {
                writes.append(Write(sessionID: request.sessionID, input: input))
            }
            return (gate, shouldFail, shouldExit)
        }
        if let gate {
            await gate.signalEntered()
            await gate.wait()
        }
        if shouldFail {
            throw FloeError.internalError("scripted shell transport failure")
        }
        let inputBytes = request.input?.utf8.count ?? 0
        return ShellExchangeResult(
            output: "",
            alive: !shouldExit,
            exitCode: shouldExit ? 0 : nil,
            bytesRead: 0,
            bytesWritten: shouldExit ? 0 : inputBytes
        )
    }

    func closeSession(sessionID: String) async {}
    func signalSession(sessionID: String, signal: ShellSignal) async {}
    func resizeSession(sessionID: String, columns: Int, rows: Int) async {}
}

/// PTY stand-in whose write can pause across a detach/reattach boundary.
private final class Studio435PTYChannel: TerminalPTYChannel, @unchecked Sendable {
    let output: AsyncThrowingStream<Data, Error>
    private let continuation: AsyncThrowingStream<Data, Error>.Continuation
    private let lock = NSLock()
    private var writes: [Data] = []
    private var resizes: [Int] = []
    private var writeGate: Studio435Gate?
    private var closed = false

    init() {
        let stream = AsyncThrowingStream<Data, Error>.makeStream()
        self.output = stream.stream
        self.continuation = stream.continuation
    }

    func blockWrites(on gate: Studio435Gate) {
        lock.lock(); writeGate = gate; lock.unlock()
    }

    func recordedWrites() -> [Data] {
        lock.lock(); defer { lock.unlock() }; return writes
    }

    func recordedResizes() -> [Int] {
        lock.lock(); defer { lock.unlock() }; return resizes
    }

    func isClosed() -> Bool {
        lock.lock(); defer { lock.unlock() }; return closed
    }

    func finishOutput() {
        continuation.finish()
    }

    func write(_ data: Data) async throws {
        let gate = try lock.withLock {
            guard !closed else { throw TerminalInputError.notConnected }
            writes.append(data)
            return writeGate
        }
        if let gate {
            await gate.signalEntered()
            await gate.wait()
        }
    }

    func resize(columns: Int, rows: Int) async throws {
        try lock.withLock {
            guard !closed else { throw TerminalInputError.notConnected }
            resizes.append(columns)
        }
    }

    func close() async {
        lock.withLock { closed = true }
        continuation.finish()
    }
}

private actor Studio435MemorySessionRegistry: RemoteSessionRegistry {
    private var records: [UUID: RemoteSessionRecord] = [:]

    func upsert(_ session: RemoteSessionRecord) async throws {
        records[session.id] = session
    }

    func session(id: UUID) async throws -> RemoteSessionRecord? {
        records[id]
    }

    func sessions(hostID: UUID) async throws -> [RemoteSessionRecord] {
        records.values.filter { $0.hostID == hostID }
    }

    func activeSessions() async throws -> [RemoteSessionRecord] {
        Array(records.values)
    }

    func updateState(id: UUID, state: RemoteSessionRecord.State, lastHeartbeatAt: Date?) async throws {
        guard var record = records[id] else { return }
        record.state = state
        record.lastHeartbeatAt = lastHeartbeatAt
        records[id] = record
    }

    func removeSession(id: UUID) async throws {
        records[id] = nil
    }
}

/// Forwards to the real SQLite store and injects a controllable write fault
/// or suspension at `updateContent(id:content:)`.
private actor Studio435FaultyInputStore: RunningInputStore {
    private let upstream: any RunningInputStore
    private var hook: (@Sendable () async throws -> Void)?

    init(upstream: any RunningInputStore) {
        self.upstream = upstream
    }

    func setHook(_ hook: (@Sendable () async throws -> Void)?) {
        self.hook = hook
    }

    func enqueue(_ input: PendingUserInput) async throws -> PendingUserInput {
        try await upstream.enqueue(input)
    }

    func upsert(_ input: PendingUserInput) async throws {
        try await upstream.upsert(input)
    }

    func pending(conversationID: UUID) async throws -> [PendingUserInput] {
        try await upstream.pending(conversationID: conversationID)
    }

    func input(id: UUID) async throws -> PendingUserInput? {
        try await upstream.input(id: id)
    }

    func updateContent(id: UUID, content: String) async throws {
        if let hook { try await hook() }
        try await upstream.updateContent(id: id, content: content)
    }

    func cancel(id: UUID) async throws {
        try await upstream.cancel(id: id)
    }

    func cancelPendingSteer(id: UUID, owner: UUID, runID: UUID) async throws {
        try await upstream.cancelPendingSteer(id: id, owner: owner, runID: runID)
    }

    func reorder(conversationID: UUID, orderedIDs: [UUID]) async throws {
        try await upstream.reorder(conversationID: conversationID, orderedIDs: orderedIDs)
    }

    func claimNextQueued(conversationID: UUID) async throws -> PendingUserInput? {
        try await upstream.claimNextQueued(conversationID: conversationID)
    }

    func beginSteerPromotion(id: UUID, expectedRunID: UUID) async throws -> PendingUserInput? {
        try await upstream.beginSteerPromotion(id: id, expectedRunID: expectedRunID)
    }

    func markSteerAccepted(id: UUID, runID: UUID) async throws {
        try await upstream.markSteerAccepted(id: id, runID: runID)
    }

    func markConsumed(id: UUID, runID: UUID) async throws {
        try await upstream.markConsumed(id: id, runID: runID)
    }

    func restoreQueued(id: UUID) async throws {
        try await upstream.restoreQueued(id: id)
    }

    func recoverTransientInputs() async throws {
        try await upstream.recoverTransientInputs()
    }
}

private final class Studio435Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func set(_ newValue: Bool) { lock.lock(); value = newValue; lock.unlock() }
    func get() -> Bool { lock.lock(); defer { lock.unlock() }; return value }
}

// MARK: - Suite

@Suite("FloeApp.Studio435Chat")
@MainActor
struct Studio435ChatTests {
    private struct ChatFixture {
        let environment: AppEnvironment
        let center: ConversationCenter
        let conversationID: UUID
        let store: SQLiteRunningInputStore
    }

    private func makeChatFixture() async throws -> ChatFixture {
        let environment = AppEnvironment.preview()
        try await environment.database.migrate()
        let center = ConversationCenter(environment: environment)
        let conversation = try await center.createConversation(title: "Studio435 queue")
        return ChatFixture(
            environment: environment,
            center: center,
            conversationID: conversation.id,
            store: SQLiteRunningInputStore(database: environment.database)
        )
    }

    private func tempRoot(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio435-\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeLocalOwner(
        backend: Studio435ScriptedShellBackend,
        root: URL
    ) -> LocalTerminalOwner {
        LocalTerminalOwner(root: root, sessions: ShellSessionCenter(backend: backend))
    }

    // MARK: - 1. Queued message store & center boundaries

    @Test("Revision-checked store edit rejects stale concurrent writes and stays monotonic")
    func storeRevisionCheckedEditRejectsStaleWrites() async throws {
        let f = try await makeChatFixture()
        let enqueued = try await f.store.enqueue(.init(conversationID: f.conversationID, content: "original"))
        let baseline = try #require(try await f.store.input(id: enqueued.id))

        try await f.store.updateContent(id: baseline.id, content: "winner", expectedUpdatedAt: baseline.updatedAt)
        let afterFirst = try #require(try await f.store.input(id: baseline.id))
        #expect(afterFirst.content == "winner")
        #expect(afterFirst.updatedAt > baseline.updatedAt)

        // A stale editor holding the original revision must not overwrite.
        await #expect(throws: (any Error).self) {
            try await f.store.updateContent(id: baseline.id, content: "stale", expectedUpdatedAt: baseline.updatedAt)
        }
        #expect(try await f.store.input(id: baseline.id)?.content == "winner")

        // Rapid back-to-back edits in the same clock tick still advance revision.
        try await f.store.updateContent(id: baseline.id, content: "winner-2", expectedUpdatedAt: afterFirst.updatedAt)
        let afterSecond = try #require(try await f.store.input(id: baseline.id))
        #expect(afterSecond.updatedAt > afterFirst.updatedAt)
        #expect(afterSecond.content == "winner-2")

        // Blank edit never mutates bytes or revision.
        await #expect(throws: (any Error).self) {
            try await f.store.updateContent(id: baseline.id, content: "  \n ", expectedUpdatedAt: afterSecond.updatedAt)
        }
        let unchanged = try #require(try await f.store.input(id: baseline.id))
        #expect(unchanged.content == "winner-2")
        #expect(unchanged.updatedAt == afterSecond.updatedAt)
    }

    @Test("Center classifies consumed, removed, conflict and transient storage failures honestly")
    func centerClassifiesEditFailuresAndRetries() async throws {
        let f = try await makeChatFixture()
        let store = f.environment.runningInputStore
        let input = try await store.enqueue(.init(conversationID: f.conversationID, content: "draft"))

        // Missing row → unavailable (not retryable).
        await #expect(throws: PendingInputEditError.unavailable) {
            try await f.center.editPendingInput(id: UUID(), content: "x", expectedUpdatedAt: Date())
        }

        // Transient persistence failure → retryable, original bytes preserved.
        let faulty = Studio435FaultyInputStore(upstream: store)
        let failWrites = Studio435Flag()
        failWrites.set(true)
        await faulty.setHook {
            if failWrites.get() { throw FloeError.internalError("disk full fixture") }
        }
        f.center.runningInputStoreOverrideForTesting = faulty
        defer { f.center.runningInputStoreOverrideForTesting = nil }

        do {
            try await f.center.editPendingInput(id: input.id, content: "edited", expectedUpdatedAt: input.updatedAt)
            Issue.record("faulty write unexpectedly succeeded")
        } catch let error as PendingInputEditError {
            guard case .storageFailure = error else {
                Issue.record("expected storageFailure, got \(error)")
                return
            }
            #expect(error.allowsRetry)
        }
        #expect(try await store.input(id: input.id)?.content == "draft")
        #expect(try await store.input(id: input.id)?.updatedAt == input.updatedAt)

        // Clearing the transient fault lets the exact same edit retry succeed.
        failWrites.set(false)
        try await f.center.editPendingInput(id: input.id, content: "edited", expectedUpdatedAt: input.updatedAt)
        let edited = try #require(try await store.input(id: input.id))
        #expect(edited.content == "edited")
        #expect(edited.updatedAt > input.updatedAt)

        // Concurrent edit → conflict (retryable), never silently overwritten.
        await #expect(throws: PendingInputEditError.conflict) {
            try await f.center.editPendingInput(id: input.id, content: "stale", expectedUpdatedAt: input.updatedAt)
        }
        #expect(try await store.input(id: input.id)?.content == "edited")

        // Cancelled row → unavailable (not retryable).
        let cancelled = try await store.enqueue(.init(conversationID: f.conversationID, content: "cancel-me"))
        try await store.cancel(id: cancelled.id)
        await #expect(throws: PendingInputEditError.unavailable) {
            try await f.center.editPendingInput(id: cancelled.id, content: "nope", expectedUpdatedAt: cancelled.updatedAt)
        }

        // Consumed row → consumed (not retryable).
        let consumed = try await store.enqueue(.init(conversationID: f.conversationID, content: "send-me"))
        let runID = UUID()
        try await f.environment.runStore.saveRun(.init(
            id: runID, conversationID: f.conversationID, state: "streamingModel", goal: "g", startedAt: Date()))
        _ = try await store.beginSteerPromotion(id: consumed.id, expectedRunID: runID)
        try await store.markSteerAccepted(id: consumed.id, runID: runID)
        try await store.markConsumed(id: consumed.id, runID: runID)
        await #expect(throws: PendingInputEditError.consumed) {
            try await f.center.editPendingInput(id: consumed.id, content: "nope", expectedUpdatedAt: consumed.updatedAt)
        }
    }

    @Test("Editing an unconsumed steer withdraws it first, then applies the revision-checked write")
    func centerEditsPendingSteerAfterWithdrawal() async throws {
        let f = try await makeChatFixture()
        let store = f.environment.runningInputStore
        let input = try await store.enqueue(.init(conversationID: f.conversationID, content: "steer-original"))
        let runID = UUID()
        try await f.environment.runStore.saveRun(.init(
            id: runID, conversationID: f.conversationID, state: "streamingModel", goal: "g", startedAt: Date()))
        _ = try await store.beginSteerPromotion(id: input.id, expectedRunID: runID)
        try await store.markSteerAccepted(id: input.id, runID: runID)
        let steerPending = try #require(try await store.input(id: input.id))
        #expect(steerPending.status == .steerPending)

        try await f.center.editPendingInput(id: input.id, content: "steer-edited", expectedUpdatedAt: steerPending.updatedAt)
        let edited = try #require(try await store.input(id: input.id))
        #expect(edited.status == .queued)
        #expect(edited.mode == .queue)
        #expect(edited.content == "steer-edited")
        #expect(edited.updatedAt > steerPending.updatedAt)
    }

    // MARK: - 2. ThreadDetailViewModel edit session lifecycle

    @Test("View model blocks duplicate in-flight saves and retries the same draft after failure")
    func viewModelPreventsDuplicateSubmitAndRetries() async throws {
        let f = try await makeChatFixture()
        let store = f.environment.runningInputStore
        let input = try await store.enqueue(.init(conversationID: f.conversationID, content: "original"))
        let faulty = Studio435FaultyInputStore(upstream: store)
        let gate = Studio435Gate()
        let failAfterGate = Studio435Flag()
        failAfterGate.set(true)
        await faulty.setHook {
            await gate.signalEntered()
            await gate.wait()
            if failAfterGate.get() { throw FloeError.internalError("transient disk error") }
        }
        f.center.runningInputStoreOverrideForTesting = faulty
        defer { f.center.runningInputStoreOverrideForTesting = nil }

        let view = ThreadDetailViewModel(conversationID: f.conversationID, center: f.center)
        view.beginEditingPendingInput(input)
        let edit = try #require(view.pendingInputEdit)

        let firstTask = Task { @MainActor in
            await view.savePendingInputEdit(edit, text: "draft-v1")
        }
        try await gate.waitUntilEntered()

        // Second tap while the write is suspended is ignored, not submitted twice.
        let duplicate = await view.savePendingInputEdit(edit, text: "draft-v1")
        #expect(duplicate == .ignored)
        #expect(view.pendingInputEdit?.id == edit.id)

        // Release with a persistence failure: the sheet and its draft survive.
        await gate.open()
        let failedOutcome = await firstTask.value
        guard case .failed(_, let canRetry) = failedOutcome else {
            Issue.record("expected failed outcome, got \(failedOutcome)")
            return
        }
        #expect(canRetry)
        #expect(view.pendingInputEdit?.id == edit.id)
        #expect(try await store.input(id: input.id)?.content == "original")

        // Explicit retry with the SAME edit session commits once and closes.
        await faulty.setHook(nil)
        let retried = await view.savePendingInputEdit(edit, text: "draft-v1")
        #expect(retried == .saved)
        #expect(view.pendingInputEdit == nil)
        #expect(try await store.input(id: input.id)?.content == "draft-v1")
        #expect(try await store.pending(conversationID: f.conversationID).count == 1)
    }

    @Test("Consumed or deleted row keeps the failed draft and restores it into a non-empty composer")
    func viewModelRestoresConsumedEditToComposerWithoutResurrectingRow() async throws {
        let f = try await makeChatFixture()
        let store = f.environment.runningInputStore
        let input = try await store.enqueue(.init(conversationID: f.conversationID, content: "original"))
        let view = ThreadDetailViewModel(conversationID: f.conversationID, center: f.center)
        view.draft = "existing composer draft"

        // Consume the row underneath the open editor.
        let runID = UUID()
        try await f.environment.runStore.saveRun(.init(
            id: runID, conversationID: f.conversationID, state: "streamingModel", goal: "g", startedAt: Date()))
        _ = try await store.beginSteerPromotion(id: input.id, expectedRunID: runID)
        try await store.markConsumed(id: input.id, runID: runID)

        view.beginEditingPendingInput(input)
        let edit = try #require(view.pendingInputEdit)
        let outcome = await view.savePendingInputEdit(edit, text: "unsaved edit")
        #expect(outcome == .failed(
            message: PendingInputEditError.consumed.localizedDescription,
            canRetry: false
        ))
        #expect(view.pendingInputEdit?.id == edit.id)

        view.restorePendingInputEditToComposer(edit, text: "unsaved edit")
        #expect(view.draft == "existing composer draft\n\nunsaved edit")
        #expect(view.pendingInputEdit == nil)
        #expect(try await store.input(id: input.id)?.status == .consumed)
        #expect(try await store.input(id: input.id)?.content == "original")
        #expect(try await store.pending(conversationID: f.conversationID).isEmpty)
    }

    @Test("A late completion from a replaced editor never dismisses the newer editor")
    func viewModelLateCompletionDoesNotDismissReplacementEditor() async throws {
        let f = try await makeChatFixture()
        let store = f.environment.runningInputStore
        let firstRow = try await store.enqueue(.init(conversationID: f.conversationID, content: "first"))
        let secondRow = try await store.enqueue(.init(conversationID: f.conversationID, content: "second"))
        let faulty = Studio435FaultyInputStore(upstream: store)
        let gate = Studio435Gate()
        await faulty.setHook { await gate.signalEntered(); await gate.wait() }
        f.center.runningInputStoreOverrideForTesting = faulty
        defer { f.center.runningInputStoreOverrideForTesting = nil }

        let view = ThreadDetailViewModel(conversationID: f.conversationID, center: f.center)
        view.beginEditingPendingInput(firstRow)
        let firstEdit = try #require(view.pendingInputEdit)
        let staleSave = Task { @MainActor in
            await view.savePendingInputEdit(firstEdit, text: "first-edited")
        }
        try await gate.waitUntilEntered()

        view.dismissPendingInputEdit()
        view.beginEditingPendingInput(secondRow)
        let secondEdit = try #require(view.pendingInputEdit)
        #expect(secondEdit.id != firstEdit.id)

        await gate.open()
        _ = await staleSave.value
        #expect(view.pendingInputEdit?.id == secondEdit.id)
        #expect(try await store.input(id: firstRow.id)?.content == "first-edited")
        #expect(try await store.input(id: secondRow.id)?.content == "second")
    }

    @Test("PendingInputEditor keeps both the legacy synchronous and async initializers")
    func pendingInputEditorInitializersRemainCompatible() {
        let input = PendingUserInput(conversationID: UUID(), content: "hello")
        let legacy = PendingInputEditor(input: input) { _ in }
        let modern = PendingInputEditor(
            input: input,
            isActive: { true },
            onSaveAsync: { _ in .failed(message: "kept", canRetry: true) }
        )
        _ = legacy
        _ = modern
        #expect(PendingInputSaveOutcome.saved != .failed(message: "kept", canRetry: true))
    }

    // MARK: - 3. Local terminal 64 KiB queue & generation fencing

    @Test("Local terminal full 64 KiB queue rejects explicitly, retains input and retries once drained")
    func localTerminalQueueFullRejectsAndRetains() async throws {
        let root = try tempRoot("local-full")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = Studio435ScriptedShellBackend()
        let owner = makeLocalOwner(backend: backend, root: root)
        await owner.open()
        let sessionID = try #require(owner.sessionID)

        // Fill the queue directly while no exchange is draining input.
        let full = Data(repeating: 0x61, count: LocalTerminalOwner.maximumPendingInputBytes)
        let first = owner.enqueue(full)
        guard case .enqueued(let count, _) = first else {
            Issue.record("expected initial 64 KiB enqueue, got \(first)")
            return
        }
        #expect(count == 65_536)
        #expect(owner.pendingInputByteCount == 65_536)

        let overflow = Data("overflow-command\n".utf8)
        let rejected = owner.enqueue(overflow)
        #expect(rejected == .rejected(.queueFull(limit: 65_536)))
        #expect(owner.pendingInputByteCount == 65_536)
        #expect(owner.inputError != nil)
        #expect(owner.failedInput?.data == overflow)
        #expect(owner.failedInput?.canRetry == true)
        #expect(backend.recordedWrites().isEmpty)

        // Drain the full buffer, then explicitly retry the retained input.
        await owner.pollOnceForTesting()
        #expect(owner.pendingInputByteCount == 0)
        await owner.retryFailedInput()
        await owner.pollOnceForTesting()
        #expect(backend.recordedWrites() == [
            .init(sessionID: sessionID, input: String(repeating: "a", count: 65_536)),
            .init(sessionID: sessionID, input: "overflow-command\n"),
        ])
        await owner.close()
    }

    @Test("Local terminal oversized or disconnected input is rejected, never silently accepted")
    func localTerminalOversizedAndDisconnectedRejected() async throws {
        let root = try tempRoot("local-reject")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = Studio435ScriptedShellBackend()
        let owner = makeLocalOwner(backend: backend, root: root)

        let deadReceipt = owner.enqueue(Data("early\n".utf8))
        #expect(deadReceipt == .rejected(.notConnected))
        #expect(owner.failedInput?.data == Data("early\n".utf8))
        #expect(owner.failedInput?.canRetry == false)

        await owner.open()
        let oversized = Data(repeating: 0x62, count: LocalTerminalOwner.maximumPendingInputBytes + 1)
        let receipt = owner.enqueue(oversized)
        #expect(receipt == .rejected(.tooLarge(limit: 65_536)))
        #expect(owner.pendingInputByteCount == 0)
        #expect(owner.failedInput?.data == oversized)
        await owner.close()
    }

    @Test("Local terminal dead-session input is retained for copy only and never replayed into a new generation")
    func localTerminalDeadSessionNeverReplaysIntoNewGeneration() async throws {
        let root = try tempRoot("local-dead")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = Studio435ScriptedShellBackend()
        let owner = makeLocalOwner(backend: backend, root: root)
        await owner.open()
        let firstSession = try #require(owner.sessionID)

        // Shell exits before accepting the queued command (bytesWritten == 0).
        backend.exitOnce()
        owner.enqueue(Data("doomed-command\n".utf8))
        await owner.pollOnceForTesting()
        #expect(!owner.alive)
        #expect(owner.sessionID == nil)
        #expect(owner.pendingInputByteCount == 0)
        #expect(owner.failedInput?.data == Data("doomed-command\n".utf8))
        #expect(owner.failedInput?.canRetry == false)

        // Explicit retry on a dead shell is a no-op.
        await owner.retryFailedInput()
        await owner.open()
        let secondSession = try #require(owner.sessionID)
        #expect(secondSession != firstSession)
        await owner.retryFailedInput()
        await owner.pollOnceForTesting()
        #expect(backend.recordedWrites().isEmpty)
        // Retained text is still available to copy until dismissed.
        #expect(owner.failedInput?.data == Data("doomed-command\n".utf8))
        owner.dismissInputError()
        #expect(owner.inputError == nil)
        #expect(owner.failedInput == nil)
        await owner.close()
    }

    @Test("Local terminal store resolves the exact registered owner by workspace root")
    func localTerminalStoreFindsOwnerByRoot() throws {
        let environment = AppEnvironment.preview()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio435-root-\(UUID().uuidString)")
        let other = FileManager.default.temporaryDirectory.appendingPathComponent("studio435-other-\(UUID().uuidString)")
        let owner = environment.localTerminals.owner(workspaceID: UUID(), root: root)
        #expect(environment.localTerminals.owner(forRoot: root) === owner)
        #expect(environment.localTerminals.owner(forRoot: other) == nil)
    }

    // MARK: - 4. SSHSessionOwner honest send & generation fence

    @Test("SSH owner without a live PTY throws on send and resize instead of silently succeeding")
    func sshOwnerRejectsMissingChannel() async throws {
        let registry = Studio435MemorySessionRegistry()
        let sessionID = UUID()
        let hostID = UUID()
        try await registry.upsert(.init(id: sessionID, hostID: hostID, kind: .sshTerminal, state: .disconnected))
        let owner = SSHSessionOwner(sessionID: sessionID, hostID: hostID, registry: registry)

        await #expect(throws: TerminalInputError.notConnected) {
            try await owner.send(Data("echo hi\n".utf8))
        }
        await #expect(throws: TerminalInputError.notConnected) {
            try await owner.resize(columns: 80, rows: 24)
        }
        await #expect(throws: TerminalInputError.tooLarge(limit: 65_536)) {
            try await owner.send(Data(repeating: 0x63, count: 65_537))
        }
    }

    @Test("SSH PTY stream end invalidates the channel and marks the session unknown")
    func sshOwnerPumpEndInvalidatesChannel() async throws {
        let registry = Studio435MemorySessionRegistry()
        let sessionID = UUID()
        let hostID = UUID()
        try await registry.upsert(.init(id: sessionID, hostID: hostID, kind: .sshTerminal, state: .connected))
        let owner = SSHSessionOwner(sessionID: sessionID, hostID: hostID, registry: registry)
        let channel = Studio435PTYChannel()
        owner.attachChannel(channel)

        try await owner.send(Data("pwd\n".utf8))
        #expect(channel.recordedWrites() == [Data("pwd\n".utf8)])
        channel.finishOutput()
        let deadline = ContinuousClock.now.advanced(by: .seconds(2))
        while owner.isChannelOpen, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!owner.isChannelOpen)
        #expect(owner.pty == nil)
        #expect(try await registry.session(id: sessionID)?.state == .unknown)
        await #expect(throws: TerminalInputError.notConnected) {
            try await owner.send(Data("late\n".utf8))
        }
        #expect(channel.recordedWrites() == [Data("pwd\n".utf8)])
    }

    @Test("SSH write interrupted by detach/reattach reports unconfirmed and never replays on the new channel")
    func sshOwnerGenerationSwitchNeverReplays() async throws {
        let registry = Studio435MemorySessionRegistry()
        let sessionID = UUID()
        let hostID = UUID()
        try await registry.upsert(.init(id: sessionID, hostID: hostID, kind: .sshTerminal, state: .connected))
        let owner = SSHSessionOwner(sessionID: sessionID, hostID: hostID, registry: registry)

        let first = Studio435PTYChannel()
        let gate = Studio435Gate()
        first.blockWrites(on: gate)
        owner.attachChannel(first)

        let staleWrite = Task { @MainActor in
            try await owner.send(Data("rm -rf /tmp/example\n".utf8))
        }
        try await gate.waitUntilEntered()

        let second = Studio435PTYChannel()
        owner.attachChannel(second)
        await gate.open()

        await #expect(throws: TerminalInputError.generationChanged) {
            _ = try await staleWrite.value
        }
        #expect(first.recordedWrites() == [Data("rm -rf /tmp/example\n".utf8)])
        #expect(second.recordedWrites().isEmpty)
        await owner.disconnect()
        #expect(try await registry.session(id: sessionID)?.state == .disconnected)
    }

    // MARK: - 5. Toolbox terminal assistant receipts (real ToolboxNativeTool boundary)

    @Test("Toolbox assistant on a full local 64 KiB queue fails deterministically without false sent or duplicate bytes")
    func toolboxAssistantLocalQueueFullIsDefiniteFailure() async throws {
        let environment = AppEnvironment.preview()
        try await environment.database.migrate()
        let root = try tempRoot("toolbox-local")
        defer { try? FileManager.default.removeItem(at: root) }
        let backend = Studio435ScriptedShellBackend()
        let owner = makeLocalOwner(backend: backend, root: root)
        await owner.open()

        // Fill the exact 64 KiB queue before the assistant attempts a write.
        let full = Data(repeating: 0x61, count: LocalTerminalOwner.maximumPendingInputBytes)
        #expect(owner.enqueue(full) == .enqueued(byteCount: 65_536, generation: owner.outputGeneration))

        let capture = try await ToolboxTerminalSession.open(
            environment: environment,
            machine: .builtIn(environmentID: "shared"),
            title: "Built-in Linux",
            workingRoot: root,
            output: { [weak owner] in
                .init(bytes: owner?.output ?? Data(), byteEnd: owner?.outputEnd ?? 0, generation: owner?.outputGeneration ?? UUID())
            },
            input: { [weak owner] data in
                guard let owner, owner.alive else { throw ToolboxError.staleSession }
                owner.enqueue(data)
            },
            localOwner: owner
        )

        let runID = UUID()
        let host = try capture.frozenHost(runID: runID)
        let terminal = try #require(host.terminal)
        do {
            try await terminal.run(command: "echo blocked", expected: host.lease)
            Issue.record("full local queue unexpectedly reported sent")
        } catch let error as ToolboxError {
            guard case .invalid(let message) = error else {
                Issue.record("expected ToolboxError.invalid, got \(error)")
                return
            }
            #expect(message == capture.inputFailure?.message)
        }
        #expect(capture.inputFailure?.text == "echo blocked")
        #expect(capture.inputFailure?.unconfirmed == false)
        #expect(capture.inputNotice == nil)
        #expect(owner.pendingInputByteCount == 65_536)
        #expect(backend.recordedWrites().isEmpty)

        // Through the real ToolboxNativeTool.execute boundary: a pre-dispatch
        // rejection is `.invalid` (definite failure), NEVER outcomeUnknown and
        // NEVER {"state":"sent"}.
        let tool = ToolboxNativeTool<ToolboxTerminalRunAction> { _ in host }
        var context = ToolContext(
            runID: runID,
            allowedToolNames: host.availableToolNames,
            cancellation: CancellationToken(),
            conversationID: UUID()
        )
        context.frozenEffectiveCatalogNames = host.availableToolNames
        context.executionToolName = ToolboxTerminalRunAction.name
        context.approvalGrantID = UUID()
        do {
            let output = try await tool.execute(.init(command: "echo blocked-again"), context: context)
            Issue.record("unexpected false success: \(output.summary)")
        } catch let error as ToolboxError {
            guard case .invalid = error else {
                Issue.record("expected ToolboxError.invalid, got \(error)")
                return
            }
        } catch {
            Issue.record("unexpected error wrapper: \(error)")
        }
        #expect(owner.pendingInputByteCount == 65_536)

        // Once the queue drains, an explicit new run succeeds exactly once and
        // clears the retained failure.
        await owner.pollOnceForTesting()
        #expect(owner.pendingInputByteCount == 0)
        let output = try await tool.execute(.init(command: "echo accepted"), context: context)
        #expect(output.summary.contains("\"state\":\"sent\""))
        #expect(output.summary.contains("\"outputState\":\"awaitingReadback\""))
        #expect(!output.summary.contains("outputVisibleInTerminal"))
        #expect(capture.inputFailure == nil)
        #expect(capture.inputNotice != nil)
        // "sent" acknowledges queue acceptance. Poll the terminal to flush
        // the queued input before asserting the actual backend write.
        await owner.pollOnceForTesting()
        #expect(backend.recordedWrites().count == 2)
        #expect(backend.recordedWrites().last?.input == "echo accepted\n")
        await capture.close()
        await owner.close()
    }

    @Test("Toolbox assistant SSH disconnect fails before write; mid-write generation change is outcomeUnknown")
    func toolboxAssistantSSHBoundaryAndGenerationChange() async throws {
        let environment = AppEnvironment.preview()
        try await environment.database.migrate()
        let root = try tempRoot("toolbox-ssh")
        defer { try? FileManager.default.removeItem(at: root) }
        let registry = Studio435MemorySessionRegistry()
        let sessionID = UUID()
        let hostID = UUID()
        try await registry.upsert(.init(id: sessionID, hostID: hostID, kind: .sshTerminal, state: .connected))

        // Case A: saved SSH session whose live handle is gone → definite not-sent.
        let disconnected = try await ToolboxTerminalSession.open(
            environment: environment,
            machine: .toolboxMachine(hostID: hostID),
            title: "SSH",
            workingRoot: root,
            savedHostID: hostID,
            output: { .init(bytes: Data(), byteEnd: 0, generation: sessionID) },
            input: { _ in Issue.record("input closure must not run when disconnected") },
            sshHandle: { nil }
        )
        let disconnectedHost = try disconnected.frozenHost(runID: UUID())
        let disconnectedTerminal = try #require(disconnectedHost.terminal)
        await #expect(throws: (any Error).self) {
            try await disconnectedTerminal.run(command: "echo offline", expected: disconnectedHost.lease)
        }
        #expect(disconnected.inputFailure?.text == "echo offline")
        #expect(disconnected.inputFailure?.unconfirmed == false)
        await disconnected.close()

        // Case B: write starts on channel 1; channel 2 attaches before write
        // completes → ToolboxNativeTool maps to ToolExecutionOutcomeUnknownError.
        let owner = SSHSessionOwner(sessionID: sessionID, hostID: hostID, registry: registry)
        let first = Studio435PTYChannel()
        let gate = Studio435Gate()
        first.blockWrites(on: gate)
        owner.attachChannel(first)

        // Mirrors ToolboxRemoteWorkspace.temporary(..., kind: .terminal):
        // savedHostID is nil and input calls `owner.send(data)` directly.
        let connected = try await ToolboxTerminalSession.open(
            environment: environment,
            machine: .temporary(connectionID: sessionID),
            title: "Temporary SSH",
            workingRoot: root,
            output: { .init(bytes: Data(), byteEnd: 0, generation: sessionID) },
            input: { [weak owner] data in
                guard let owner else { throw ToolboxError.staleSession }
                try await owner.send(data)
            },
            sshHandle: { nil }
        )
        let runID = UUID()
        let host = try connected.frozenHost(runID: runID)
        let terminal = try #require(host.terminal)
        let attempt = Task {
            try await terminal.run(command: "echo once", expected: host.lease)
        }
        try await gate.waitUntilEntered()

        let second = Studio435PTYChannel()
        owner.attachChannel(second)
        await gate.open()

        await #expect(throws: ToolboxError.limit("terminal input outcome unconfirmed")) {
            try await attempt.value
        }
        #expect(connected.inputFailure?.text == "echo once")
        #expect(connected.inputFailure?.unconfirmed == true)
        #expect(first.recordedWrites() == [Data("echo once\n".utf8)])
        #expect(second.recordedWrites().isEmpty)

        let tool = ToolboxNativeTool<ToolboxTerminalRunAction> { _ in host }
        var context = ToolContext(
            runID: runID,
            allowedToolNames: host.availableToolNames,
            cancellation: CancellationToken(),
            conversationID: UUID()
        )
        context.frozenEffectiveCatalogNames = host.availableToolNames
        context.executionToolName = ToolboxTerminalRunAction.name
        context.approvalGrantID = UUID()
        // Invalidate so the next run hits the pre-write ownership fence and
        // proves no replay occurs after invalidation either.
        connected.invalidate()
        await #expect(throws: ToolboxError.staleSession) {
            _ = try await tool.execute(.init(command: "echo once"), context: context)
        }
        #expect(second.recordedWrites().isEmpty)
        await connected.close()
        await owner.disconnect()
    }

    @Test("TerminalViewModel rejects disconnected and oversized SSH input and retains it for recovery")
    func terminalViewModelRetainsRejectedInput() async throws {
        let environment = AppEnvironment.preview()
        try await environment.database.migrate()
        let center = RemoteSessionCenter(environment: environment)
        let viewModel = TerminalViewModel(sessionID: UUID(), center: center)
        #expect(!viewModel.isInteractive)

        let disconnected = await viewModel.send(Data("echo hi\n".utf8))
        #expect(disconnected == .rejected(.notConnected))
        #expect(viewModel.failedInput?.data == Data("echo hi\n".utf8))
        #expect(viewModel.failedInput?.canRetry == false)
        #expect(viewModel.error != nil)

        let oversized = await viewModel.send(Data(repeating: 0x64, count: TerminalViewModel.maximumInputBytes + 1))
        #expect(oversized == .rejected(.tooLarge(limit: 65_536)))
        #expect(viewModel.failedInput?.canRetry == false)
        viewModel.dismissError()
        #expect(viewModel.error == nil)
        #expect(viewModel.failedInput == nil)
    }
}
#endif
