// FloeAgentRuntimeTests — Harness execution optimization & anomaly guards (Android).
//
// Port of iOS 437 HarnessExecutionOptimizationTests onto Android's own
// FloeAgentRuntime. Covers unique-request parent/child usage (including child
// wrap-up, split frames and relaunch dedup), FIFO child-concurrency balancing,
// exact in-flight-only delegation coalescing, narrowed idempotent-write
// protection, unknown-outcome write suppression, and bounded no-progress
// pauses that preserve a resumable recovery point.
//
// Registered in the shared package's FloeAgentRuntimeTests target; it does
// not build or drive the Android App.

import Foundation
import XCTest
@testable import FloeAgentRuntime
import FloeCore
import FloeModels
import FloeProviders
import FloeTools
import FloeSecurity
import FloePersistence
import FloeAndroidToolResults

final class HarnessExecutionOptimizationTests: XCTestCase {
    // MARK: - Helpers

    private func makeProviderAndModel() -> (ProviderProfile, ModelProfile) {
        let provider = ProviderProfile(
            kind: .openAI,
            wireProtocol: .openAIResponses,
            baseURL: URL(string: "http://127.0.0.1")!,
            displayName: "Harness fixture",
            isEnabled: true,
            allowsPlainHTTP: true
        )
        let model = ModelProfile(
            providerID: provider.id,
            remoteModelID: "harness-fixture",
            displayName: "Harness fixture",
            limits: ModelLimits(contextTokens: 128_000, maxOutputTokens: 8_192),
            capabilities: [.text, .tools]
        )
        return (provider, model)
    }

    private func makeCall(
        id: String,
        toolName: String,
        arguments: String = #"{"value":"ok"}"#
    ) throws -> ToolCall {
        try ToolCall(
            id: id,
            toolName: toolName,
            argumentsJSON: Data(arguments.utf8),
            scope: .local
        )
    }

    private func usage(
        _ input: Int,
        _ output: Int,
        cacheRead: Int? = nil,
        reasoning: Int? = nil
    ) -> AgentEvent {
        .usage(AgentEvent.UsageReport(
            inputTokens: input,
            outputTokens: output,
            cacheReadTokens: cacheRead,
            reasoningTokens: reasoning
        ))
    }

    private func done(_ text: String = "done") -> [AgentEvent] {
        [.textDelta(.init(text: text)), .completed(.init(stopReason: .endTurn))]
    }

    private func fullControlPolicy() -> FullControlPolicy {
        FullControlPolicy(grant: .init(hostID: UUID(), expiresAt: nil))
    }

    private func childContext(
        parentRunID: UUID,
        childID: UUID,
        callID: String = "delegate-1",
        ceiling: Set<String>? = nil,
        descriptors: [ToolCatalog.Descriptor] = [],
        dispatcher: (@Sendable (ToolCall, ToolContext) async -> ToolResult)? = nil
    ) -> ToolContext {
        let identity = ChildExecutionIdentity(
            childID: childID,
            parentRunID: parentRunID,
            rootTaskID: parentRunID,
            delegateCallID: callID
        )
        let byName = Dictionary(uniqueKeysWithValues: descriptors.map { ($0.name, $0) })
        let dispatch = dispatcher ?? { call, _ in
            ToolResult(callID: call.id, status: .ok, outputSummary: "ok", outputDigest: "d")
        }
        let handoff = ChildExecutionHandoff(
            identity: identity,
            dispatcher: ChildToolDispatcher(
                descriptorProvider: { byName[$0] },
                allDescriptors: { descriptors },
                dispatch: dispatch
            ),
            peers: SubagentPeerBus().handle(for: identity)
        )
        return ToolContext(
            runID: parentRunID,
            toolCallID: callID,
            allowedToolNames: ceiling,
            cancellation: CancellationToken(),
            childBudget: ChildBudgetContext(maximumIterations: 6, reserve: { true }, finish: {}),
            conversationID: parentRunID,
            childExecution: handoff
        )
    }

    // MARK: - Subagent usage (normal + wrap-up + idempotent frames)

    func testSubagentCapturesNormalAndWrapUpUsage() async throws {
        let parentRunID = UUID()
        let childID = UUID()
        let (provider, model) = makeProviderAndModel()
        let echo = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [], isSideEffecting: false)
        let executor = HarnessMockExecutor(descriptors: [echo])
        let adapter = HarnessMockAdapter()
        let script: [[AgentEvent]] = [
            [.toolRequest(try makeCall(id: "c1", toolName: "test.echo")),
             usage(100, 10), .completed(.init(stopReason: .toolUse))],
            [.toolRequest(try makeCall(id: "c2", toolName: "test.echo")),
             usage(150, 20, cacheRead: 30), .completed(.init(stopReason: .toolUse))],
            // Reserved wrap-up pass (maxIterations = 3 -> 2 tool turns + 1 wrap-up).
            [.textDelta(.init(text: "partial handoff")), usage(180, 25, reasoning: 7),
             .completed(.init(stopReason: .endTurn))]
        ]
        adapter.script.withLock { $0 = script }
        let liveIDs = Locked<[String]>([])
        let runner = SubagentRunner(
            provider: provider, model: model, adapter: adapter,
            credentials: ProviderCredentials(), executor: executor,
            onUsage: { record in liveIDs.withLock { $0.append(record.requestID) } }
        )
        let outcome = try await runner.runStructured(
            SubagentRequest(task: "inspect twice", maxIterations: 3, runID: parentRunID),
            context: childContext(parentRunID: parentRunID, childID: childID, descriptors: [echo])
        )

        XCTAssertEqual(outcome.status, .partial)
        XCTAssertEqual(outcome.iterationsUsed, 3)
        XCTAssertEqual(outcome.usageRecords.count, 3)
        XCTAssertEqual(outcome.usageRecords.map(\.requestID), [
            HarnessRequestUsage.childTurnRequestID(childID: childID, turn: 1),
            HarnessRequestUsage.childTurnRequestID(childID: childID, turn: 2),
            HarnessRequestUsage.childWrapUpRequestID(childID: childID)
        ])
        XCTAssertEqual(outcome.usageRecords.last?.isWrapUp, true)
        XCTAssertTrue(outcome.usageRecords.dropLast().allSatisfy { !$0.isWrapUp })
        XCTAssertEqual(outcome.usageRecords.reduce(0) { $0 + $1.report.inputTokens }, 430)
        XCTAssertEqual(outcome.usageRecords.reduce(0) { $0 + $1.report.outputTokens }, 55)
        XCTAssertEqual(Set(liveIDs.withLock { $0 }).count, 3)
    }

    func testSplitUsageFramesMergeIdempotently() async throws {
        let parentRunID = UUID()
        let childID = UUID()
        let (provider, model) = makeProviderAndModel()
        let adapter = HarnessMockAdapter()
        adapter.script.withLock {
            $0 = [
                [usage(120, 0, cacheRead: 10), usage(120, 14, cacheRead: 10, reasoning: 3),
                 .textDelta(.init(text: "ok")), .completed(.init(stopReason: .endTurn))]
            ]
        }
        let runner = SubagentRunner(
            provider: provider, model: model,
            adapter: adapter, credentials: ProviderCredentials(), executor: HarnessMockExecutor()
        )
        let outcome = try await runner.runStructured(
            SubagentRequest(task: "simple", runID: parentRunID),
            context: childContext(parentRunID: parentRunID, childID: childID)
        )
        let record = try XCTUnwrap(outcome.usageRecords.first)
        XCTAssertEqual(outcome.usageRecords.count, 1)
        XCTAssertEqual(record.report.inputTokens, 120)
        XCTAssertEqual(record.report.outputTokens, 14)
        XCTAssertEqual(record.report.cacheReadTokens, 10)
        XCTAssertEqual(record.report.reasoningTokens, 3)
        XCTAssertEqual(record.persistenceID, HarnessRequestUsage.persistenceID(for: record.requestID))

        let decoded = try XCTUnwrap(HarnessRequestUsage.fromCompactPayload(
            record.compactPayload(), runID: parentRunID,
            providerID: provider.id, modelID: record.modelID, remoteModelID: record.remoteModelID
        ))
        XCTAssertEqual(decoded.requestID, record.requestID)
        XCTAssertEqual(decoded.report, record.report)
        XCTAssertEqual(decoded.persistenceID, record.persistenceID)
    }

    // MARK: - ConversationRunService end-to-end unique-request accounting

    func testRunServiceAggregatesParentAndChildUsageExactlyOnce() async throws {
        let db = try DatabaseManager.inMemory()
        try await db.migrate()
        let conversations = SQLiteConversationStore(database: db)
        let runs = SQLiteRunStore(database: db)
        let childStore = SQLiteChildRunStore(database: db)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Usage", createdAt: Date(), updatedAt: Date()))
        let (provider, model) = makeProviderAndModel()
        let runners = SubagentRunnerRegistry()
        let tools = ToolRunnerRegistry()
        registerDelegateTool(registry: tools, runners: runners)

        let echo = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [], isSideEffecting: false)
        tools.register(AnyAgentTool(descriptor: echo) { _, _ in
            .init(summary: "echoed", fullOutputSHA256: "")
        })
        let childAdapter = HarnessMockAdapter()
        let childScript: [[AgentEvent]] = [
            [.toolRequest(try makeCall(id: "child-echo", toolName: "test.echo")),
             usage(120, 15), .completed(.init(stopReason: .toolUse))],
            [.textDelta(.init(text: "child findings")), usage(140, 20),
             .completed(.init(stopReason: .endTurn))]
        ]
        childAdapter.script.withLock { $0 = childScript }

        let parentAdapter = HarnessMockAdapter()
        let delegateArgs = #"{"task":"inspect workspace","type":"explore"}"#
        let parentScript: [[AgentEvent]] = [
            [.toolRequest(try makeCall(id: "d1", toolName: "delegate", arguments: delegateArgs)),
             usage(500, 30), .completed(.init(stopReason: .toolUse))],
            [.textDelta(.init(text: "parent final")), usage(600, 40),
             .completed(.init(stopReason: .endTurn))]
        ]
        parentAdapter.script.withLock { $0 = parentScript }
        let runner = SubagentRunner(
            provider: provider, model: model, adapter: childAdapter,
            credentials: ProviderCredentials(), executor: CatalogToolExecutor(runners: tools),
            childRunStore: childStore
        )
        await runners.register(runner, for: runID)

        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID, provider: provider, model: model
            ),
            adapter: parentAdapter,
            policy: fullControlPolicy(),
            executor: CatalogToolExecutor(runners: tools),
            conversationStore: conversations,
            runStore: runs,
            runID: runID
        )
        let stream = service.events()
        let collector = Task { () -> [UsageSnapshot] in
            var snapshots: [UsageSnapshot] = []
            for await event in stream {
                if case .usageChanged(let snapshot) = event { snapshots.append(snapshot) }
                if case .terminal = event { break }
            }
            return snapshots
        }

        try await service.start(goal: "delegate then answer")
        let liveSnapshots = await collector.value
        let records = try await runs.usage(runID: runID)

        // 2 parent turns + 2 child turns; no duplicate rows from the legacy
        // `.usage` event, the live hub publication, and settlement replay.
        XCTAssertEqual(records.count, 4)
        XCTAssertEqual(Set(records.map(\.id)).count, 4)
        XCTAssertEqual(records.reduce(0) { $0 + $1.inputTokens }, 1_360)
        XCTAssertEqual(records.reduce(0) { $0 + $1.outputTokens }, 105)
        XCTAssertEqual(liveSnapshots.count, 4)

        // Replaying persisted child usage after relaunch must not insert a
        // second billing row for any already-durable request identity.
        let replayed = await runners.republishPersistedChildUsage(runID: runID)
        XCTAssertEqual(replayed, 2)
        let reloaded = try await runs.usage(runID: runID)
        XCTAssertEqual(reloaded.count, 4)
    }

    // MARK: - Concurrency balancing & exact in-flight coalescing

    /// Bounded wait until `HarnessBudgetLedger` really holds `expected` in
    /// its FIFO slot queue. Never assumes Task creation order == enqueue order.
    private func waitForQueuedChildSlots(
        _ ledger: HarnessBudgetLedger,
        expected: [UUID],
        timeout: TimeInterval = 2
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while await ledger.queuedChildSlotIDs != expected {
            if Date() >= deadline {
                let actual = await ledger.queuedChildSlotIDs
                XCTFail("Timed out waiting for queued child slots \(expected.map(\.uuidString)); got \(actual.map(\.uuidString))")
                throw FloeError.validationFailed("Timed out waiting for FIFO child-slot enqueue")
            }
            try await Task.sleep(for: .milliseconds(1))
        }
    }

    func testDelegationKeyPreservesExactBytes() {
        let runID = UUID()
        let base = SubagentRequest(task: "Check /A path", context: "x", kind: .explore, runID: runID)
        let lowercased = SubagentRequest(task: "check /a path", context: "x", kind: .explore, runID: runID)
        let spaced = SubagentRequest(task: "Check  /A path", context: "x", kind: .explore, runID: runID)
        let nilContext = SubagentRequest(task: "Check /A path", context: nil, kind: .explore, runID: runID)
        let emptyContext = SubagentRequest(task: "Check /A path", context: "", kind: .explore, runID: runID)
        let executeKind = SubagentRequest(task: "Check /A path", context: "x", kind: .execute, runID: runID)
        let exact = SubagentRequest(task: "Check /A path", context: "x", kind: .explore, runID: runID)

        let key = SubagentRunnerRegistry.delegationKey(for: base)
        XCTAssertEqual(SubagentRunnerRegistry.delegationKey(for: exact), key)
        XCTAssertNotEqual(SubagentRunnerRegistry.delegationKey(for: lowercased), key)
        XCTAssertNotEqual(SubagentRunnerRegistry.delegationKey(for: spaced), key)
        XCTAssertNotEqual(SubagentRunnerRegistry.delegationKey(for: nilContext), key)
        XCTAssertNotEqual(SubagentRunnerRegistry.delegationKey(for: emptyContext), key)
        XCTAssertNotEqual(SubagentRunnerRegistry.delegationKey(for: executeKind), key)
    }

    func testBudgetLedgerQueuesExcessChildrenFIFOAndSupportsCancellation() async throws {
        let root = UUID()
        let ledger = HarnessBudgetLedger(rootRunID: root, budgets: HarnessBudgets(maxConcurrentChildren: 2))
        let first = UUID(), second = UUID(), third = UUID(), fourth = UUID()
        try await ledger.acquireChildSlot(id: first, requestedByRunID: root)
        try await ledger.acquireChildSlot(id: second, requestedByRunID: root)

        let thirdAcquired = Locked(false)
        let thirdTask = Task {
            try await ledger.acquireChildSlot(id: third, requestedByRunID: root)
            thirdAcquired.withLock { $0 = true }
        }
        let fourthAcquired = Locked(false)
        var fourthTask: Task<Void, Error>?
        defer {
            thirdTask.cancel()
            fourthTask?.cancel()
        }
        // Task creation order is not actor enqueue order: wait (bounded)
        // until the third child is really queued before starting the fourth.
        try await waitForQueuedChildSlots(ledger, expected: [third])
        let startedFourth = Task {
            try await ledger.acquireChildSlot(id: fourth, requestedByRunID: root)
            fourthAcquired.withLock { $0 = true }
        }
        fourthTask = startedFourth
        try await waitForQueuedChildSlots(ledger, expected: [third, fourth])

        XCTAssertFalse(thirdAcquired.withLock { $0 })
        XCTAssertFalse(fourthAcquired.withLock { $0 })
        let queuedSnapshot = await ledger.snapshot()
        XCTAssertEqual(queuedSnapshot.activeChildren, 2)

        await ledger.finishChild(id: first)
        try await thirdTask.value
        XCTAssertTrue(thirdAcquired.withLock { $0 })
        XCTAssertFalse(fourthAcquired.withLock { $0 })
        try await waitForQueuedChildSlots(ledger, expected: [fourth])
        let promotedSnapshot = await ledger.snapshot()
        XCTAssertEqual(promotedSnapshot.activeChildren, 2)

        startedFourth.cancel()
        do {
            try await startedFourth.value
            XCTFail("Expected cancelled queued waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected: cancellation removes the waiter without consuming a slot.
        }
        try await waitForQueuedChildSlots(ledger, expected: [])
        let cancelledSnapshot = await ledger.snapshot()
        XCTAssertEqual(cancelledSnapshot.activeChildren, 2)
        await ledger.finishChild(id: second)
        await ledger.finishChild(id: third)
        let drainedSnapshot = await ledger.snapshot()
        XCTAssertEqual(drainedSnapshot.activeChildren, 0)
    }

    func testConcurrentBatchDelegationsBalanceAndCoalesce() async throws {
        let (provider, model) = makeProviderAndModel()
        let runID = UUID()
        let tools = ToolRunnerRegistry()
        let runners = SubagentRunnerRegistry()
        registerDelegateTool(registry: tools, runners: runners)
        tools.register(AnyAgentTool(descriptor: .init(name: "test.echo", riskLabels: [], isSideEffecting: false)) { _, _ in
            .init(summary: "ok", fullOutputSHA256: "")
        })
        let childAdapter = GatedChildAdapter()
        await runners.register(SubagentRunner(
            provider: provider, model: model, adapter: childAdapter,
            credentials: ProviderCredentials(), executor: CatalogToolExecutor(runners: tools)
        ), for: runID)

        let parentAdapter = HarnessMockAdapter()
        let parentScript: [[AgentEvent]] = [
            [
                .toolRequest(try makeCall(id: "d1", toolName: "delegate", arguments: #"{"task":"inspect /A","type":"explore"}"#)),
                // Same subtask with a different turn bound: not a same-batch
                // route duplicate, so it exercises registry in-flight sharing.
                .toolRequest(try makeCall(id: "d2", toolName: "delegate", arguments: #"{"task":"inspect /A","type":"explore","maxIterations":5}"#)),
                .toolRequest(try makeCall(id: "d3", toolName: "delegate", arguments: #"{"task":"inspect /a","type":"explore"}"#)),
                .toolRequest(try makeCall(id: "d4", toolName: "delegate", arguments: #"{"task":"inspect /B","context":"extra","type":"explore"}"#)),
                .completed(.init(stopReason: .toolUse))
            ],
            [.toolRequest(try makeCall(id: "d5", toolName: "delegate", arguments: #"{"task":"inspect /A","type":"explore"}"#)),
             .completed(.init(stopReason: .toolUse))],
            done("all done")
        ]
        parentAdapter.script.withLock { $0 = parentScript }
        let runtime = FloeAgentRuntime(
            configuration: .init(
                conversationID: UUID(), provider: provider, model: model,
                allowedToolNames: ["delegate", "test.echo"],
                goalBudgets: GoalBudgets(maxConcurrentChildren: 2)
            ),
            adapter: parentAdapter,
            policy: fullControlPolicy(),
            executor: CatalogToolExecutor(runners: tools),
            checkpointStore: HarnessMockCheckpointStore(),
            runID: runID
        )
        try await runtime.start(goal: "run independent inspections")
        let observed = childAdapter.state.withLock { $0 }
        XCTAssertEqual(observed.peak, 2)
        // Batch: d1+d2 share one child, d3 and d4 are distinct (3 children).
        // Next turn d5 runs fresh after completion (+1 child).
        XCTAssertEqual(observed.requests, 4)
        let parentState = await runtime.state
        guard case .completed = parentState else {
            XCTFail("Expected parent run to complete, got \(parentState.name)")
            return
        }
        let requests = parentAdapter.requests.withLock { $0 }
        let batchResults = try XCTUnwrap(requests.dropFirst().first).toolResults
        XCTAssertEqual(batchResults.count, 4)
        XCTAssertTrue(batchResults.allSatisfy { $0.output.contains("status=ok") })
        XCTAssertTrue(batchResults.allSatisfy { !$0.output.contains("unavailable") && !$0.output.contains("concurrency") })
        let d1 = try XCTUnwrap(batchResults.first { $0.callID == "d1" })
        let d2 = try XCTUnwrap(batchResults.first { $0.callID == "d2" })
        // Capture references belong to each call. Compare the delegated result only.
        func delegatedBody(_ text: String) -> String {
            text.components(separatedBy: "\n[full post-redaction output ref=")[0]
                .split(separator: "\n", maxSplits: 1).dropFirst().joined()
        }
        XCTAssertEqual(delegatedBody(d1.output), "status=ok iterationsUsed=1\nchild-ok")
        XCTAssertEqual(delegatedBody(d1.output), delegatedBody(d2.output))
    }

    // MARK: - Narrowed write protection & unknown-outcome guard

    func testFreshRunDoesNotSkipOrdinarySideEffects() throws {
        var ledger = HarnessExecutionLedger()
        let shell = try makeCall(id: "sh1", toolName: "exec.shell", arguments: #"{"command":"pytest"}"#)
        ledger.record(call: shell, result: .init(callID: shell.id, status: .ok, outputSummary: "2 passed", outputDigest: "d1"),
                      isSideEffecting: true, wasDispatched: true)
        XCTAssertNil(ledger.completedMutationResult(for: shell, isSideEffecting: true, descriptorEffect: .mutating))

        let keys = try makeCall(id: "key1", toolName: "vnc.type", arguments: #"{"text":"Enter"}"#)
        ledger.record(call: keys, result: .init(callID: keys.id, status: .ok, outputSummary: "sent", outputDigest: "d2"),
                      isSideEffecting: true, wasDispatched: true)
        XCTAssertNil(ledger.completedMutationResult(for: keys, isSideEffecting: true, descriptorEffect: .mutating))

        // Even with an idempotency key, an in-place mutating write without a
        // trusted operation identity (e.g. after a user edit) is NOT skipped.
        var keyedWrite = try makeCall(id: "w1", toolName: "workspace.writeFile",
            arguments: #"{"path":"a.txt","content":"same","expectedSHA256":"abc"}"#)
        keyedWrite.idempotencyKey = "write-1"
        ledger.record(call: keyedWrite, result: .init(callID: keyedWrite.id, status: .ok, outputSummary: "wrote", outputDigest: "d3"),
                      isSideEffecting: true, wasDispatched: true, operationIdentity: nil,
                      idempotencyKey: "write-1", baseRevision: "abc")
        XCTAssertNil(ledger.completedMutationResult(
            for: keyedWrite, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "write-1", baseRevision: "abc"
        ))
    }

    func testNarrowedIdempotentWriteAndUnknownOutcomeProtection() throws {
        var ledger = HarnessExecutionLedger()
        let args = #"{"path":"out.docx","title":"T","expectedSHA256":"rev-1"}"#
        var first = try makeCall(id: "doc1", toolName: "document.createWord", arguments: args)
        first.idempotencyKey = "op-1"
        let identity = "tool=document.createWord|path=out.docx"
        ledger.record(
            call: first,
            result: .init(callID: first.id, status: .ok, outputSummary: "created", outputDigest: "d1"),
            isSideEffecting: true, wasDispatched: true, operationIdentity: identity,
            idempotencyKey: "op-1", baseRevision: "rev-1"
        )

        var duplicate = first
        duplicate.id = "doc2"
        let skipped = try XCTUnwrap(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-1", baseRevision: "rev-1"
        ))
        XCTAssertEqual(skipped.status, .ok)
        XCTAssertTrue(skipped.outputSummary.contains("Skipped duplicate idempotent write"))

        // Different idempotency key or base revision is a distinct operation.
        XCTAssertNil(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-2", baseRevision: "rev-1"
        ))
        XCTAssertNil(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-1", baseRevision: "rev-2"
        ))

        // An intervening write to the same target invalidates dedup.
        var intervening = first
        intervening.id = "doc3"
        ledger.record(
            call: intervening,
            result: .init(callID: intervening.id, status: .ok, outputSummary: "rewrote", outputDigest: "d2"),
            isSideEffecting: true, wasDispatched: true, operationIdentity: identity,
            idempotencyKey: "op-2", baseRevision: "rev-2"
        )
        XCTAssertNil(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-1", baseRevision: "rev-1"
        ))

        // Unknown-outcome receipt is never replayed even with a fresh key.
        var unknown = try makeCall(id: "u1", toolName: "exec.shell", arguments: #"{"command":"deploy"}"#)
        ledger.record(
            call: unknown,
            result: .init(callID: unknown.id, status: .failed, outputSummary: "interrupted", outputDigest: "d3"),
            isSideEffecting: true, outcomeUnknown: true, outcomeUnknownReason: .interruptedDispatch,
            wasDispatched: true
        )
        unknown.id = "u2"
        unknown.idempotencyKey = "fresh-key"
        let suppressed = try XCTUnwrap(ledger.completedMutationResult(
            for: unknown, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "fresh-key", baseRevision: "v9"
        ))
        XCTAssertEqual(suppressed.status, .failed)
        XCTAssertTrue(suppressed.outputSummary.contains("unknown"))
    }

    func testReaderIsOptionalAndUsesTheOriginalCaptureOnly() async throws {
        let (provider, model) = makeProviderAndModel()
        for mode in ["head", "query", "range", "restricted", "notRegistered", "local", "temporary"] {
            let needsRead = mode == "query" || mode == "range"
            let shouldOffer = mode != "restricted" && mode != "notRegistered"
            var provider = provider
            if mode == "local" { provider.kind = .local }
            let registry = ToolRunnerRegistry()
            let count = Locked(0)
            let source = ToolCatalog.Descriptor(name: "web.fetch", riskLabels: [], isSideEffecting: false)
            let text = "头部足够\n" + String(repeating: "甲乙🌊\n", count: 30_000) + "中段唯一\n"
                + String(repeating: "丙丁\n", count: 50_000) + "末尾唯一"
            registry.register(AnyAgentTool(descriptor: source) { _, _ in
                count.withLock { $0 += 1 }
                return try WebFetchPage.output(body: text, statusCode: 200, contentType: "text/plain",
                    url: "https://example.invalid", truncated: false, format: .text, startCharacter: 0, maxCharacters: 1_000)
            })
            // The registry does not own this run's RAM store. Only the
            // authorized dispatch binding can resolve the settled evidence.
            if mode != "notRegistered" {
                registry.register(ToolResultPagingTool(store: .init(durableRoot: nil)))
            }
            let adapter = HarnessMockAdapter()
            var script: [[AgentEvent]] = [
                [.toolRequest(try makeCall(id: "original", toolName: source.name)),
                 .completed(.init(stopReason: .toolUse))]
            ]
            if needsRead {
                let args = mode == "query" ? #"{"query":"中段唯一"}"#
                    : #"{"callID":"original","offset":680026,"length":12}"#
                script.append([.toolRequest(try makeCall(id: "read", toolName: "tools.readResult", arguments: args)),
                               .completed(.init(stopReason: .toolUse))])
            }
            script.append(done())
            adapter.script.withLock { $0 = script }
            let runtime = FloeAgentRuntime(
                configuration: .init(conversationID: UUID(), provider: provider, model: model,
                                     allowedToolNames: mode == "restricted" ? [source.name] : nil,
                                     temporaryReadOnly: mode == "temporary"),
                adapter: adapter, policy: fullControlPolicy(),
                executor: CatalogToolExecutor(runners: registry), checkpointStore: HarnessMockCheckpointStore()
            )
            try await runtime.start(goal: "Use web.fetch once and answer using only the necessary evidence")
            let requests = adapter.requests.withLock { $0 }
            XCTAssertEqual(count.withLock { $0 }, 1)
            XCTAssertEqual(requests.count, needsRead ? 3 : 2, mode)
            let first = try XCTUnwrap(requests.dropFirst().first)
            XCTAssertEqual(first.toolSchemas.contains { $0.name == "tools.readResult" }, shouldOffer, mode)
            let preview = try XCTUnwrap(first.toolResults.first { $0.callID == "original" }?.output)
            XCTAssertTrue(preview.contains("头部足够"))
            XCTAssertFalse(preview.contains("中段唯一"))
            XCTAssertEqual(preview.contains("ref=tr_"), shouldOffer, mode)
            XCTAssertEqual(preview.contains("tools.readResult"), shouldOffer, mode)
            XCTAssertEqual(preview.contains("range=0..<680038"), shouldOffer, mode)
            let reads = requests.flatMap(\.toolResults).filter { $0.callID == "read" }
            XCTAssertEqual(reads.count, needsRead ? 1 : 0, mode)
            if mode == "query" {
                XCTAssertTrue(reads.first?.output.contains("matchOffset=330013") == true)
            } else if mode == "range" {
                XCTAssertTrue(reads.first?.output.hasSuffix("末尾唯一") == true)
            }
        }
    }

    func testChildReaderNeedsLiveEvidenceAndThisRequestsSchema() async throws {
        for mode in ["offered", "hidden", "evicted"] {
            let id = UUID(), childID = UUID()
            let (provider, model) = makeProviderAndModel()
            let source = ToolCatalog.Descriptor(name: "test.inspect", riskLabels: [], isSideEffecting: false)
            let descriptors = [source, ToolResultPagingTool.descriptor]
            let adapter = HarnessMockAdapter()
            let store = ToolResultCaptureStore(durableRoot: nil)
            var script = [[AgentEvent]]()
            if mode != "hidden" {
                script.append([.toolRequest(try makeCall(id: "find", toolName: "tools.search",
                    arguments: #"{"query":"tools.readResult"}"#)), .completed(.init(stopReason: .toolUse))])
            }
            script.append([.toolRequest(try makeCall(id: "src", toolName: source.name)),
                           .completed(.init(stopReason: .toolUse))])
            script.append([.toolRequest(try makeCall(id: "finish", toolName: source.name)),
                           .completed(.init(stopReason: .toolUse))])
            script.append(done())
            let iterations = script.count
            adapter.script.withLock { $0 = script }
            let context = childContext(parentRunID: id, childID: childID, descriptors: descriptors) { call, _ in
                let record = await store.capture(conversationID: id, runID: childID, callID: call.id,
                    toolName: call.toolName, status: "ok", text: "abc", temporary: true)
                if mode == "evicted" { _ = await store.purge(conversationID: id) }
                return ToolResult(callID: call.id, status: .ok, outputSummary: "abc", outputDigest: "",
                                  captureInfo: FloeAgentRuntime.captureInfo(from: record))
            }
            let runner = SubagentRunner(provider: provider, model: model, adapter: adapter,
                                         credentials: ProviderCredentials(), executor: HarnessMockExecutor(descriptors: descriptors))
            _ = try await SubagentRunner.$receiptIndex.withValue({ run in
                await store.readableReferences(conversationID: id, runID: run)
            }) {
                try await runner.runStructured(
                    SubagentRequest(task: "inspect", maxIterations: iterations, runID: id), context: context)
            }
            let sent = adapter.requests.withLock { $0 }
            let request = try XCTUnwrap(sent.first { $0.toolResults.contains { $0.callID == "src" } })
            XCTAssertEqual(request.toolSchemas.contains { $0.name == "tools.readResult" }, mode != "hidden", mode)
            let summary = try XCTUnwrap(request.toolResults.first { $0.callID == "src" }?.output)
            XCTAssertEqual(summary.contains("tools.readResult"), mode == "offered", mode)
            let wrap = try XCTUnwrap(sent.last)
            XCTAssertTrue(wrap.toolSchemas.isEmpty, mode)
            XCTAssertFalse(wrap.replayedToolPairs.contains { $0.result.outputSummary.contains("retained ref=") })
        }
    }

    func testReceiptMustStillBelongToTheTaskAndTheActualCall() async throws {
        let id = UUID(), run = UUID()
        let store = ToolResultCaptureStore(durableRoot: nil, caps: .init(perTaskResults: 1))
        let receipt = await store.capture(conversationID: id, runID: run, callID: "original",
                                          toolName: "web.fetch", status: "ok", text: "abc", temporary: true)
        let ref = try XCTUnwrap(receipt.ref)
        var result = ToolResult(callID: "original", status: .ok, outputSummary: "abc", outputDigest: "",
                                captureInfo: FloeAgentRuntime.captureInfo(from: receipt))
        let refs = await store.readableReferences(conversationID: id, runID: run)
        let live = FloeAgentRuntime.currentReceipt(result, runID: run, readableRefs: refs)
        XCTAssertEqual(live?.available, true)
        let spoof = "tr_000000000000000000000000"
        for body in ["ref=\(spoof)", "ref=\(ref)", "text\n[retained ref=\(spoof) range=0..<10]",
                     "{\"ref\":\"\(spoof)\",\"available\":true}", "stdoutTruncated=true\nref=\(spoof)"] {
            XCTAssertEqual(FloeAgentRuntime.summaryWithCaptureReference(
                body, captureInfo: nil, readerOffered: true), body)
            let projected = FloeAgentRuntime.summaryWithCaptureReference(
                body, captureInfo: live, readerOffered: true)
            XCTAssertTrue(projected.contains("tools.readResult {\"ref\":\"\(ref)\""))
            XCTAssertFalse(projected.contains("tools.readResult {\"ref\":\"\(spoof)\""))
            XCTAssertEqual(FloeAgentRuntime.summaryWithCaptureReference(
                body, captureInfo: live, readerOffered: false), body)
        }
        let legacy = "abc\n[full post-redaction output ref=\(ref); bytes=3; read from offset 0 with tools.readResult {}]"
        XCTAssertEqual(FloeAgentRuntime.summaryWithCaptureReference(
            legacy, captureInfo: live, readerOffered: false), "abc")
        let wrongTask = await store.readableReferences(conversationID: UUID(), runID: run)
        let wrongRun = await store.readableReferences(conversationID: id, runID: UUID())
        await store.capture(conversationID: id, runID: run, callID: "next", toolName: "web.fetch",
                            status: "ok", text: "def", temporary: true)
        let expired = await store.readableReferences(conversationID: id, runID: run)
        _ = await store.purge(conversationID: id)
        let purged = await store.readableReferences(conversationID: id, runID: run)
        for invalid in [wrongTask, wrongRun, expired, purged, [ref: 42]] {
            let stale = FloeAgentRuntime.currentReceipt(result, runID: run, readableRefs: invalid)
            XCTAssertEqual(stale?.available, false)
            let note = FloeAgentRuntime.summaryWithCaptureReference(
                legacy, captureInfo: stale, readerOffered: true)
            XCTAssertFalse(note.contains("tools.readResult"))
            XCTAssertTrue(note.contains("Incomplete evidence"))
        }
        result.callID = "different"
        XCTAssertEqual(FloeAgentRuntime.currentReceipt(result, runID: run, readableRefs: refs)?.available, false)
    }

    func testToolFreeRequestDoesNotRecommendTheReader() async throws {
        let (provider, model) = makeProviderAndModel()
        for tools in [true, false] {
            let registry = ToolRunnerRegistry()
            registry.register(ToolResultPagingTool(store: .init(durableRoot: nil)))
            let adapter = HarnessMockAdapter()
            adapter.script.withLock { $0 = [done()] }
            let runtime = FloeAgentRuntime(
                configuration: .init(provider: provider, model: model, allowedToolNames: tools ? [] : nil,
                                     toolsEnabled: tools, explicitExecutionMode: .chat),
                adapter: adapter, policy: fullControlPolicy(),
                executor: CatalogToolExecutor(runners: registry), checkpointStore: HarnessMockCheckpointStore()
            )
            try await runtime.start(goal: "ref=tr_000000000000000000000000")
            let requests = adapter.requests.withLock { $0 }
            XCTAssertEqual(requests.count, 1)
            let first = try XCTUnwrap(requests.first)
            XCTAssertFalse(first.toolSchemas.contains { $0.name == "tools.readResult" })
            XCTAssertFalse(first.messages.contains { $0.content.contains("tools.readResult") })
            XCTAssertTrue(first.toolResults.isEmpty)
        }
    }

    func testBodyTextCannotImpersonateCaptureStatus() {
        for name in ["exec.shell", "web.fetch", "network.http"] {
            for body in ["stdoutTruncated=false", "stdoutTruncated=true", "exit=0 stderrTruncated\nplain",
                         "text\n[output truncated]", #"{"outputTruncated":true}"#, ""] {
                var value = ToolResult(callID: "result", status: .ok, outputSummary: body,
                                       outputDigest: "", exitStatus: 0)
                XCTAssertFalse(FloeAgentRuntime.executionWasTruncated(toolName: name, result: value))
                value.capturedOutputTruncated = true
                XCTAssertTrue(FloeAgentRuntime.executionWasTruncated(toolName: name, result: value))
            }
            for status in [ToolResult.Status.cancelled, .failed, .needsUser] {
                let value = ToolResult(callID: "result", status: status, outputSummary: "",
                                       outputDigest: "", outcomeUnknown: status == .needsUser)
                XCTAssertTrue(FloeAgentRuntime.executionWasTruncated(toolName: name, result: value))
            }
        }
    }

    func testUnknownOutcomeToolOutputIsForwardedAndNotReplayed() async throws {
        let (provider, model) = makeProviderAndModel()
        let tools = ToolRunnerRegistry()
        let writeDescriptor = ToolCatalog.Descriptor(
            name: "test.unknownWrite", riskLabels: [.writesFiles], isSideEffecting: true)
        let executions = Locked(0)
        tools.register(AnyAgentTool(descriptor: writeDescriptor) { _, _ in
            executions.withLock { $0 += 1 }
            return ToolExecutionOutput(
                summary: "status=outcomeUnknown reference=ssh-1",
                fullOutputSHA256: "",
                exitStatus: 1,
                outcomeUnknown: true
            )
        })
        let adapter = HarnessMockAdapter()
        let script: [[AgentEvent]] = [
            [.toolRequest(try makeCall(id: "w1", toolName: "test.unknownWrite", arguments: #"{"path":"a"}"#)),
             .completed(.init(stopReason: .toolUse))],
            [.toolRequest(try makeCall(id: "w2", toolName: "test.unknownWrite", arguments: #"{"path":"a"}"#)),
             .completed(.init(stopReason: .toolUse))],
            done("inspected")
        ]
        adapter.script.withLock { $0 = script }
        let store = HarnessMockCheckpointStore()
        let runtime = FloeAgentRuntime(
            configuration: .init(conversationID: UUID(), provider: provider, model: model),
            adapter: adapter,
            policy: fullControlPolicy(),
            executor: CatalogToolExecutor(runners: tools), checkpointStore: store
        )
        try await runtime.start(goal: "write once, do not replay unknown outcome")
        XCTAssertEqual(executions.withLock { $0 }, 1)
        guard case .checkpointed(let pause) = await runtime.state else {
            return XCTFail("A lost write receipt must pause for confirmation")
        }
        XCTAssertTrue(pause.reason?.contains("outcomeUnknown") == true)
        XCTAssertEqual(adapter.requests.withLock { $0.count }, 1)
        let saved = try await store.load(runID: runtime.runID)
        try await runtime.resume(from: XCTUnwrap(saved))
        XCTAssertEqual(executions.withLock { $0 }, 1)
        let requests = adapter.requests.withLock { $0 }
        let finishedState = await runtime.state
        let replayResult = try XCTUnwrap(requests.flatMap(\.toolResults).first { $0.callID == "w2" },
                                         "state=\(finishedState.name), requests=\(requests.count)")
        XCTAssertTrue(replayResult.output.contains("unknown"))
    }

    // MARK: - Bounded no-progress pause & long-running progress

    func testGoalNoProgressPausesAndResumes() async throws {
        let (provider, model) = makeProviderAndModel()
        let adapter = HarnessMockAdapter()
        let script: [[AgentEvent]] = [
            [.toolRequest(try makeCall(id: "r1", toolName: "test.echo"))],
            [.toolRequest(try makeCall(id: "r2", toolName: "test.echo"))],
            done("resumed answer")
        ]
        adapter.script.withLock { $0 = script }
        let echo = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [], isSideEffecting: false)
        let executor = HarnessMockExecutor(descriptors: [echo])
        let store = HarnessMockCheckpointStore()
        let runtime = FloeAgentRuntime(
            configuration: .init(
                conversationID: UUID(), provider: provider, model: model,
                conversationMode: .goal, unchangedToolOutcomeLimit: 2
            ),
            adapter: adapter, policy: fullControlPolicy(), executor: executor,
            checkpointStore: store
        )
        try await runtime.start(goal: "check once, do not loop")

        let pausedState = await runtime.state
        guard case .checkpointed(let reference) = pausedState else {
            XCTFail("Expected bounded checkpointed pause, got \(pausedState.name)")
            return
        }
        XCTAssertTrue(
            reference.reason?.contains("没有新进展") == true
                || reference.reason?.contains("no new progress") == true
        )
        XCTAssertEqual(adapter.requests.withLock { $0.count }, 2)
        let runtimeID = await runtime.runID
        let storedCheckpoint = try await store.load(runID: runtimeID)
        let saved = try XCTUnwrap(storedCheckpoint)
        XCTAssertTrue(HarnessInvariantRegistry.validateCheckpoint(saved).isEmpty)

        // Resume from the preserved recovery point: the run completes normally.
        try await runtime.resume(from: saved)
        let resumedState = await runtime.state
        guard case .completed(let completion) = resumedState else {
            XCTFail("Expected completion after resume")
            return
        }
        XCTAssertEqual(completion.stopReason, .endTurn)
    }

    func testOrdinaryModeNoProgressBoundsFinalizationWithoutExecutingMoreTools() async throws {
        let (provider, model) = makeProviderAndModel()
        let adapter = HarnessMockAdapter()
        let script: [[AgentEvent]] = [
            [.toolRequest(try makeCall(id: "r1", toolName: "test.echo"))],
            [.toolRequest(try makeCall(id: "r2", toolName: "test.echo"))],
            // Ordinary mode earns one bounded tool-free finalization turn;
            // a further tool request there is never dispatched.
            [.toolRequest(try makeCall(id: "r3", toolName: "test.echo"))],
        ]
        adapter.script.withLock { $0 = script }
        let echo = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [], isSideEffecting: false)
        let executor = HarnessMockExecutor(descriptors: [echo])
        let runtime = FloeAgentRuntime(
            configuration: .init(
                conversationID: UUID(), provider: provider, model: model,
                conversationMode: .chat, unchangedToolOutcomeLimit: 2
            ),
            adapter: adapter, policy: fullControlPolicy(), executor: executor,
            checkpointStore: HarnessMockCheckpointStore()
        )
        try await runtime.start(goal: "inspect without looping")
        XCTAssertEqual(executor.executedCalls.withLock { $0.map(\.id) }, ["r1", "r2"])
        let finalState = await runtime.state
        guard case .completed = finalState else {
            XCTFail("Expected bounded completion, got \(finalState.name)")
            return
        }
    }

    func testLongRunningProgressIsNotAnomaly() async throws {
        let (provider, model) = makeProviderAndModel()
        let adapter = HarnessMockAdapter()
        var turns: [[AgentEvent]] = []
        for index in 0..<6 {
            turns.append([
                .toolRequest(try makeCall(id: "step-\(index)", toolName: "test.step",
                    arguments: #"{"index":\#(index)}"#)),
                .completed(.init(stopReason: .toolUse))
            ])
        }
        turns.append(done("all steps finished"))
        adapter.script.withLock { $0 = turns }
        let step = ToolCatalog.Descriptor(name: "test.step", riskLabels: [], isSideEffecting: true)
        let executor = HarnessMockExecutor(descriptors: [step])
        executor.executionGate = { try? await Task.sleep(for: .milliseconds(15)) }
        let runtime = FloeAgentRuntime(
            configuration: .init(
                conversationID: UUID(), provider: provider, model: model,
                conversationMode: .goal, unchangedToolOutcomeLimit: 2
            ),
            adapter: adapter, policy: fullControlPolicy(), executor: executor
        )
        try await runtime.start(goal: "run six progressive steps")
        XCTAssertEqual(executor.executedCalls.withLock { $0.count }, 6)
        let finalState = await runtime.state
        guard case .completed(let completion) = finalState else {
            XCTFail("Expected progressive run to complete")
            return
        }
        XCTAssertEqual(completion.stopReason, .endTurn)
    }

    // MARK: - Child-local no-progress & unknown-outcome guards

    func testChildNoProgressPausesWithoutExtraWrapUp() async throws {
        let parentRunID = UUID()
        let childID = UUID()
        let (provider, model) = makeProviderAndModel()
        let echo = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [], isSideEffecting: false)
        let executor = HarnessMockExecutor(descriptors: [echo])
        let adapter = HarnessMockAdapter()
        let loopTurns: [[AgentEvent]] = try (1...6).map { index in
            [.toolRequest(try makeCall(id: "loop-\(index)", toolName: "test.echo")),
             usage(50, 5), .completed(.init(stopReason: .toolUse))]
        }
        adapter.script.withLock { $0 = loopTurns }
        let runner = SubagentRunner(
            provider: provider, model: model, adapter: adapter,
            credentials: ProviderCredentials(), executor: executor
        )
        let outcome = try await runner.runStructured(
            SubagentRequest(task: "loop forever", maxIterations: 6, runID: parentRunID),
            context: childContext(parentRunID: parentRunID, childID: childID, descriptors: [echo])
        )
        XCTAssertEqual(outcome.status, .partial)
        XCTAssertEqual(outcome.iterationsUsed, 3)
        XCTAssertEqual(adapter.requests.withLock { $0.count }, 3)
        XCTAssertTrue(outcome.unfinished.contains { $0.contains("without intervening progress") })
        XCTAssertTrue(outcome.findings.contains("no-progress loop"))
        XCTAssertEqual(outcome.usageRecords.count, 3)
    }

    func testChildUnknownOutcomeWriteIsNeverReplayed() async throws {
        let parentRunID = UUID()
        let childID = UUID()
        let (provider, model) = makeProviderAndModel()
        let write = ToolCatalog.Descriptor(name: "test.write", riskLabels: [.writesFiles], isSideEffecting: true)
        let executor = HarnessMockExecutor(descriptors: [write])
        let writes = Locked(0)
        let adapter = HarnessMockAdapter()
        let script: [[AgentEvent]] = [
            [.toolRequest(try makeCall(id: "w1", toolName: "test.write", arguments: #"{"path":"a"}"#)),
             .completed(.init(stopReason: .toolUse))],
            [.toolRequest(try makeCall(id: "w2", toolName: "test.write", arguments: #"{"path":"a"}"#)),
             .completed(.init(stopReason: .toolUse))],
            done("stopped after unknown write")
        ]
        adapter.script.withLock { $0 = script }
        let runner = SubagentRunner(
            provider: provider, model: model, adapter: adapter,
            credentials: ProviderCredentials(), executor: executor
        )
        let outcome = try await runner.runStructured(
            SubagentRequest(task: "write once", maxIterations: 4, runID: parentRunID),
            context: childContext(
                parentRunID: parentRunID, childID: childID, descriptors: [write],
                dispatcher: { call, _ in
                    writes.withLock { $0 += 1 }
                    return ToolResult(
                        callID: call.id, status: .failed,
                        outputSummary: "connection lost after dispatch",
                        outputDigest: "", outcomeUnknown: true
                    )
                }
            )
        )
        XCTAssertEqual(writes.withLock { $0 }, 1)
        XCTAssertEqual(outcome.status, .completed)
        XCTAssertTrue(outcome.evidence.contains { $0.contains("test.write") && $0.contains("[failed]") })
    }
}

// MARK: - Test doubles

/// Lock-guarded box; `NSLock` is `Sendable`, so the box needs no actor hop
/// for the tiny critical sections these fixtures use.
private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func withLock<T>(_ body: (inout Value) throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body(&value)
    }
}

private final class HarnessMockAdapter: ProviderAdapter, @unchecked Sendable {
    let protocolKind: ModelProtocol = .openAIResponses
    let requests = Locked<[ProviderStreamRequest]>([])
    let script = Locked<[[AgentEvent]]>([])

    func stream(
        request: ProviderStreamRequest,
        credentials: ProviderCredentials
    ) -> AsyncThrowingStream<AgentEvent, Error> {
        requests.withLock { $0.append(request) }
        let events = script.withLock { pending -> [AgentEvent] in
            pending.isEmpty ? [] : pending.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            for event in events {
                continuation.yield(event)
            }
            continuation.finish()
        }
    }

    func listModels(
        provider: ProviderProfile,
        credentials: ProviderCredentials
    ) async throws -> [ModelProfile] { [] }
}

private final class GatedChildAdapter: ProviderAdapter, @unchecked Sendable {
    let protocolKind: ModelProtocol = .openAIResponses
    let state = Locked((active: 0, peak: 0, requests: 0))

    func stream(
        request: ProviderStreamRequest,
        credentials: ProviderCredentials
    ) -> AsyncThrowingStream<AgentEvent, Error> {
        state.withLock { value in
            value.active += 1
            value.peak = max(value.peak, value.active)
            value.requests += 1
        }
        return AsyncThrowingStream { continuation in
            let worker = Task {
                try? await Task.sleep(for: .milliseconds(40))
                continuation.yield(.textDelta(.init(text: "child-ok")))
                continuation.yield(.usage(.init(inputTokens: 50, outputTokens: 5)))
                continuation.yield(.completed(.init(stopReason: .endTurn)))
                continuation.finish()
                self.state.withLock { $0.active -= 1 }
            }
            continuation.onTermination = { _ in worker.cancel() }
        }
    }

    func listModels(
        provider: ProviderProfile,
        credentials: ProviderCredentials
    ) async throws -> [ModelProfile] { [] }
}

private final class HarnessMockExecutor: ToolExecutor, @unchecked Sendable {
    let descriptors: Locked<[String: ToolCatalog.Descriptor]>
    let executedCalls = Locked<[ToolCall]>([])
    var executionGate: (@Sendable () async -> Void)?

    init(descriptors: [ToolCatalog.Descriptor] = []) {
        self.descriptors = Locked(Dictionary(uniqueKeysWithValues: descriptors.map { ($0.name, $0) }))
    }

    func execute(_ call: ToolCall, context: ToolContext) async throws -> ToolResult {
        executedCalls.withLock { $0.append(call) }
        if let executionGate { await executionGate() }
        return ToolResult(
            callID: call.id,
            status: .ok,
            outputSummary: "ok",
            outputDigest: "digest"
        )
    }

    func execute(
        _ call: ToolCall,
        expectedAuthorizationIdentity: String?,
        context: ToolContext
    ) async throws -> ToolResult {
        try await execute(call, context: context)
    }

    func descriptor(named name: String) -> ToolCatalog.Descriptor? {
        descriptors.withLock { $0[name] }
    }

    var allDescriptors: [ToolCatalog.Descriptor] {
        descriptors.withLock { Array($0.values) }
    }
}

private final class HarnessMockCheckpointStore: CheckpointStore, @unchecked Sendable {
    private let saved = Locked<[AgentCheckpoint]>([])

    func save(_ checkpoint: AgentCheckpoint) async throws {
        saved.withLock { $0.append(checkpoint) }
    }

    func load(runID: UUID) async throws -> AgentCheckpoint? {
        saved.withLock { $0.last(where: { $0.runID == runID }) }
    }
}
