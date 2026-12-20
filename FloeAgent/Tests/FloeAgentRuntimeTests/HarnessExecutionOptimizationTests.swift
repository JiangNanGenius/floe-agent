// FloeAgentRuntimeTests — Harness execution optimization & anomaly guards.
//
// Covers unique-request parent/child usage (including child wrap-up and
// relaunch dedup), dynamic child-concurrency balancing, exact in-flight-only
// delegation coalescing, narrowed idempotent-write protection, and bounded
// no-progress pauses that preserve a resumable recovery point.

import Foundation
import Testing
import FloeCore
import FloeModels
import FloeProviders
import FloeSecurity
import FloeTools
import FloePersistence
import FloeTestSupport
@testable import FloeAgentRuntime

@Suite("FloeAgentRuntime.HarnessExecutionOptimization")
struct HarnessExecutionOptimizationTests {
    // MARK: - Helpers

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

    private func makeStores() async throws -> (SQLiteConversationStore, SQLiteRunStore, DatabaseManager) {
        let db = try DatabaseManager.inMemory()
        try await db.migrate()
        return (SQLiteConversationStore(database: db), SQLiteRunStore(database: db), db)
    }

    private func childContext(
        parentRunID: UUID,
        childID: UUID,
        callID: String = "delegate-1",
        ceiling: Set<String>? = nil,
        dispatcher: (@Sendable (ToolCall, ToolContext) async -> ToolResult)? = nil
    ) -> ToolContext {
        let identity = ChildExecutionIdentity(
            childID: childID,
            parentRunID: parentRunID,
            rootTaskID: parentRunID,
            delegateCallID: callID
        )
        let dispatch = dispatcher ?? { call, _ in
            ToolResult(callID: call.id, status: .ok, outputSummary: "ok", outputDigest: "d")
        }
        let handoff = ChildExecutionHandoff(
            identity: identity,
            dispatcher: ChildToolDispatcher(
                descriptorProvider: { _ in nil },
                allDescriptors: { [] },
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

    @Test("Subagent captures normal turns and wrap-up usage under unique request IDs")
    func subagentCapturesNormalAndWrapUpUsage() async throws {
        let parentRunID = UUID()
        let childID = UUID()
        let provider = TestFixtures.localhostProvider()
        let model = TestFixtures.testModel(providerID: provider.id)
        let executor = MockExecutor()
        executor.descriptors["test.echo"] = .init(name: "test.echo", riskLabels: [], isSideEffecting: false)
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(try TestFixtures.toolCall(id: "c1", toolName: "test.echo")),
             usage(100, 10), .completed(.init(stopReason: .toolUse))],
            [.toolRequest(try TestFixtures.toolCall(id: "c2", toolName: "test.echo")),
             usage(150, 20, cacheRead: 30), .completed(.init(stopReason: .toolUse))],
            // Reserved wrap-up pass (maxIterations = 3 -> 2 tool turns + 1 wrap-up).
            [.textDelta(.init(text: "partial handoff")), usage(180, 25, reasoning: 7),
             .completed(.init(stopReason: .endTurn))]
        ]
        let liveIDs = AsyncLock<[String]>([])
        let runner = SubagentRunner(
            provider: provider, model: model, adapter: adapter,
            credentials: ProviderCredentials(), executor: executor,
            onUsage: { record in liveIDs.withLock { $0.append(record.requestID) } }
        )
        let outcome = try await runner.runStructured(
            SubagentRequest(task: "inspect twice", maxIterations: 3, runID: parentRunID),
            context: childContext(parentRunID: parentRunID, childID: childID)
        )

        #expect(outcome.status == .partial)
        #expect(outcome.iterationsUsed == 3)
        #expect(outcome.usageRecords.count == 3)
        #expect(outcome.usageRecords.map(\.requestID) == [
            HarnessRequestUsage.childTurnRequestID(childID: childID, turn: 1),
            HarnessRequestUsage.childTurnRequestID(childID: childID, turn: 2),
            HarnessRequestUsage.childWrapUpRequestID(childID: childID)
        ])
        #expect(outcome.usageRecords.last?.isWrapUp == true)
        #expect(outcome.usageRecords.dropLast().allSatisfy { !$0.isWrapUp })
        #expect(outcome.usageRecords.reduce(0) { $0 + $1.report.inputTokens } == 430)
        #expect(outcome.usageRecords.reduce(0) { $0 + $1.report.outputTokens } == 55)
        #expect(Set(liveIDs.withLock { $0 }).count == 3)
    }

    @Test("Split usage frames for one child request merge idempotently instead of double counting")
    func splitUsageFramesMergeIdempotently() async throws {
        let parentRunID = UUID()
        let childID = UUID()
        let provider = TestFixtures.localhostProvider()
        let adapter = MockAdapter()
        adapter.script = [
            [usage(120, 0, cacheRead: 10), usage(120, 14, cacheRead: 10, reasoning: 3),
             .textDelta(.init(text: "ok")), .completed(.init(stopReason: .endTurn))]
        ]
        let runner = SubagentRunner(
            provider: provider, model: TestFixtures.testModel(providerID: provider.id),
            adapter: adapter, credentials: ProviderCredentials(), executor: MockExecutor()
        )
        let outcome = try await runner.runStructured(
            SubagentRequest(task: "simple", runID: parentRunID),
            context: childContext(parentRunID: parentRunID, childID: childID)
        )
        let record = try #require(outcome.usageRecords.first)
        #expect(outcome.usageRecords.count == 1)
        #expect(record.report.inputTokens == 120)
        #expect(record.report.outputTokens == 14)
        #expect(record.report.cacheReadTokens == 10)
        #expect(record.report.reasoningTokens == 3)
        #expect(record.persistenceID == HarnessRequestUsage.persistenceID(for: record.requestID))

        let decoded = try #require(HarnessRequestUsage.fromCompactPayload(
            record.compactPayload(), runID: parentRunID,
            providerID: provider.id, modelID: record.modelID, remoteModelID: record.remoteModelID
        ))
        #expect(decoded.requestID == record.requestID)
        #expect(decoded.report == record.report)
        #expect(decoded.persistenceID == record.persistenceID)
    }

    // MARK: - ConversationRunService end-to-end unique-request accounting

    @Test("ConversationRunService records parent and delegated child usage once per unique request")
    func runServiceAggregatesParentAndChildUsageExactlyOnce() async throws {
        let (conversations, runs, db) = try await makeStores()
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Usage", createdAt: Date(), updatedAt: Date()))
        let provider = TestFixtures.localhostProvider()
        let model = TestFixtures.testModel(providerID: provider.id)
        let runners = SubagentRunnerRegistry()
        let tools = ToolRunnerRegistry()
        registerDelegateTool(registry: tools, runners: runners)

        let echo = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [], isSideEffecting: false)
        tools.register(AnyAgentTool(descriptor: echo) { _, _ in
            .init(summary: "echoed", fullOutputSHA256: "")
        })
        let childAdapter = MockAdapter()
        childAdapter.script = [
            [.toolRequest(try TestFixtures.toolCall(id: "child-echo", toolName: "test.echo")),
             usage(120, 15), .completed(.init(stopReason: .toolUse))],
            [.textDelta(.init(text: "child findings")), usage(140, 20),
             .completed(.init(stopReason: .endTurn))]
        ]

        let parentAdapter = MockAdapter()
        let delegateArgs = #"{"task":"inspect workspace","type":"explore"}"#
        parentAdapter.script = [
            [.toolRequest(try TestFixtures.toolCall(id: "d1", toolName: "delegate", arguments: delegateArgs)),
             usage(500, 30), .completed(.init(stopReason: .toolUse))],
            [.textDelta(.init(text: "parent final")), usage(600, 40),
             .completed(.init(stopReason: .endTurn))]
        ]
        let runner = SubagentRunner(
            provider: provider, model: model, adapter: childAdapter,
            credentials: ProviderCredentials(), executor: CatalogToolExecutor(runners: tools),
            childRunStore: SQLiteChildRunStore(database: db),
            checkpointStore: SQLiteChildRunStore(database: db)
        )
        await runners.register(runner, for: runID)

        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID, provider: provider, model: model,
                chatFastMode: false
            ),
            adapter: parentAdapter,
            policy: FullControlPolicy(grant: .init(hostID: UUID(), expiresAt: nil)),
            executor: CatalogToolExecutor(runners: tools),
            conversationStore: conversations,
            runStore: runs,
            runID: runID
        )
        // Observe live usage events before starting.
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
        #expect(records.count == 4)
        #expect(Set(records.map(\.id)).count == 4)
        #expect(records.reduce(0) { $0 + $1.inputTokens } == 1_360)
        #expect(records.reduce(0) { $0 + $1.outputTokens } == 105)
        #expect(liveSnapshots.count == 4)

        // Relaying the exact same child usage after settlement (as happens on
        // a resumed/relaunched parent) must not insert a second row.
        let children = try await runners.settleBackground(runID: runID, conversationID: conversationID)
        #expect(children.isEmpty)
        let reloaded = try await runs.usage(runID: runID)
        #expect(reloaded.count == 4)
    }

    // MARK: - Concurrency balancing & exact in-flight coalescing

    @Test("Delegation key preserves exact task, context and kind bytes")
    func delegationKeyPreservesExactBytes() {
        let runID = UUID()
        let base = SubagentRequest(task: "Check /A path", context: "x", kind: .explore, runID: runID)
        let lowercased = SubagentRequest(task: "check /a path", context: "x", kind: .explore, runID: runID)
        let spaced = SubagentRequest(task: "Check  /A path", context: "x", kind: .explore, runID: runID)
        let nilContext = SubagentRequest(task: "Check /A path", context: nil, kind: .explore, runID: runID)
        let emptyContext = SubagentRequest(task: "Check /A path", context: "", kind: .explore, runID: runID)
        let executeKind = SubagentRequest(task: "Check /A path", context: "x", kind: .execute, runID: runID)
        let exact = SubagentRequest(task: "Check /A path", context: "x", kind: .explore, runID: runID)

        let key = SubagentRunnerRegistry.delegationKey(for: base)
        #expect(SubagentRunnerRegistry.delegationKey(for: exact) == key)
        #expect(SubagentRunnerRegistry.delegationKey(for: lowercased) != key)
        #expect(SubagentRunnerRegistry.delegationKey(for: spaced) != key)
        #expect(SubagentRunnerRegistry.delegationKey(for: nilContext) != key)
        #expect(SubagentRunnerRegistry.delegationKey(for: emptyContext) != key)
        #expect(SubagentRunnerRegistry.delegationKey(for: executeKind) != key)
    }

    @Test("HarnessBudgetLedger queues excess children FIFO, respects cap and supports cancellation")
    func budgetLedgerBalancesConcurrentChildren() async throws {
        let root = UUID()
        let ledger = HarnessBudgetLedger(rootRunID: root, budgets: HarnessBudgets(maxConcurrentChildren: 2))
        let first = UUID(), second = UUID(), third = UUID(), fourth = UUID()
        try await ledger.acquireChildSlot(id: first, requestedByRunID: root)
        try await ledger.acquireChildSlot(id: second, requestedByRunID: root)

        let thirdAcquired = AsyncLock(false)
        let thirdTask = Task {
            try await ledger.acquireChildSlot(id: third, requestedByRunID: root)
            thirdAcquired.withLock { $0 = true }
        }
        let fourthAcquired = AsyncLock(false)
        let fourthTask = Task {
            try await ledger.acquireChildSlot(id: fourth, requestedByRunID: root)
            fourthAcquired.withLock { $0 = true }
        }
        try await Task.sleep(for: .milliseconds(30))
        #expect(thirdAcquired.withLock { $0 } == false)
        #expect(fourthAcquired.withLock { $0 } == false)
        #expect(await ledger.snapshot().activeChildren == 2)

        await ledger.finishChild(id: first)
        try await thirdTask.value
        #expect(thirdAcquired.withLock { $0 } == true)
        #expect(fourthAcquired.withLock { $0 } == false)
        #expect(await ledger.snapshot().activeChildren == 2)

        fourthTask.cancel()
        await #expect(throws: CancellationError.self) { try await fourthTask.value }
        #expect(await ledger.snapshot().activeChildren == 2)
        await ledger.finishChild(id: second)
        await ledger.finishChild(id: third)
        #expect(await ledger.snapshot().activeChildren == 0)
    }

    @Test("Batch delegations balance at the concurrency cap, coalesce only in-flight exact duplicates, and rerun later")
    func concurrentBatchDelegationsBalanceAndCoalesce() async throws {
        final class GatedChildAdapter: ProviderAdapter, @unchecked Sendable {
            let protocolKind: ModelProtocol = .openAIResponses
            let state = AsyncLock((active: 0, peak: 0, requests: 0))
            func stream(request: ProviderStreamRequest, credentials: ProviderCredentials) -> AsyncThrowingStream<AgentEvent, Error> {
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
            func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }
        }

        let provider = TestFixtures.localhostProvider()
        let model = TestFixtures.testModel(providerID: provider.id)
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

        let parentAdapter = MockAdapter()
        parentAdapter.script = [
            [
                .toolRequest(try TestFixtures.toolCall(id: "d1", toolName: "delegate", arguments: #"{"task":"inspect /A","type":"explore"}"#)),
                // Same subtask with a different turn bound: not a same-batch
                // route duplicate, so it exercises registry in-flight sharing.
                .toolRequest(try TestFixtures.toolCall(id: "d2", toolName: "delegate", arguments: #"{"task":"inspect /A","type":"explore","maxIterations":5}"#)),
                .toolRequest(try TestFixtures.toolCall(id: "d3", toolName: "delegate", arguments: #"{"task":"inspect /a","type":"explore"}"#)),
                .toolRequest(try TestFixtures.toolCall(id: "d4", toolName: "delegate", arguments: #"{"task":"inspect /B","context":"extra","type":"explore"}"#)),
                .completed(.init(stopReason: .toolUse))
            ],
            [.toolRequest(try TestFixtures.toolCall(id: "d5", toolName: "delegate", arguments: #"{"task":"inspect /A","type":"explore"}"#)),
             .completed(.init(stopReason: .toolUse))],
            done("all done")
        ]
        let runtime = FloeAgentRuntime(
            configuration: .init(
                conversationID: UUID(), provider: provider, model: model,
                allowedToolNames: ["delegate", "test.echo"],
                goalBudgets: GoalBudgets(maxConcurrentChildren: 2)
            ),
            adapter: parentAdapter,
            policy: FullControlPolicy(grant: .init(hostID: UUID(), expiresAt: nil)),
            executor: CatalogToolExecutor(runners: tools),
            checkpointStore: MockCheckpointStore(),
            runID: runID
        )
        try await runtime.start(goal: "run independent inspections")
        let observed = childAdapter.state.withLock { $0 }
        #expect(observed.peak == 2)
        // Batch: d1+d2 share one child, d3 and d4 are distinct (3 children).
        // Next turn d5 runs fresh after completion (+1 child).
        #expect(observed.requests == 4)
        guard case .completed = await runtime.state else {
            Issue.record("Expected parent run to complete")
            return
        }
        let requests = parentAdapter.requests
        let batchResults = requests[1].toolResults
        #expect(batchResults.count == 4)
        #expect(batchResults.allSatisfy { $0.output.contains("status=ok") })
        #expect(batchResults.allSatisfy { !$0.output.contains("unavailable") && !$0.output.contains("concurrency") })
        let d1 = try #require(batchResults.first { $0.callID == "d1" })
        let d2 = try #require(batchResults.first { $0.callID == "d2" })
        // Provenance headers differ by callID; the delegated outcome body is shared.
        #expect(d1.output.split(separator: "\n", maxSplits: 1).dropFirst().joined() ==
                d2.output.split(separator: "\n", maxSplits: 1).dropFirst().joined())
    }

    // MARK: - Narrowed write protection & unknown-outcome guard

    @Test("Fresh runs never skip shell, repeated input or ordinary writes by args alone")
    func freshRunDoesNotSkipOrdinarySideEffects() throws {
        var ledger = HarnessExecutionLedger()
        let shell = try TestFixtures.toolCall(id: "sh1", toolName: "exec.shell", arguments: #"{"command":"pytest"}"#)
        ledger.record(call: shell, result: .init(callID: shell.id, status: .ok, outputSummary: "2 passed", outputDigest: "d1"),
                      isSideEffecting: true, wasDispatched: true)
        #expect(ledger.completedMutationResult(for: shell, isSideEffecting: true, descriptorEffect: .mutating) == nil)

        let keys = try TestFixtures.toolCall(id: "key1", toolName: "vnc.type", arguments: #"{"text":"Enter"}"#)
        ledger.record(call: keys, result: .init(callID: keys.id, status: .ok, outputSummary: "sent", outputDigest: "d2"),
                      isSideEffecting: true, wasDispatched: true)
        #expect(ledger.completedMutationResult(for: keys, isSideEffecting: true, descriptorEffect: .mutating) == nil)

        // Even with an idempotency key, an in-place mutating write without a
        // trusted operation identity (e.g. after a user edit) is NOT skipped.
        var keyedWrite = try TestFixtures.toolCall(id: "w1", toolName: "workspace.writeFile",
            arguments: #"{"path":"a.txt","content":"same","expectedSHA256":"abc"}"#)
        keyedWrite.idempotencyKey = "write-1"
        ledger.record(call: keyedWrite, result: .init(callID: keyedWrite.id, status: .ok, outputSummary: "wrote", outputDigest: "d3"),
                      isSideEffecting: true, wasDispatched: true, operationIdentity: nil,
                      idempotencyKey: "write-1", baseRevision: "abc")
        #expect(ledger.completedMutationResult(
            for: keyedWrite, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "write-1", baseRevision: "abc"
        ) == nil)
    }

    @Test("Only proven idempotent versioned writes dedup in fresh runs; unknown-outcome writes never replay")
    func narrowedIdempotentWriteAndUnknownOutcomeProtection() throws {
        var ledger = HarnessExecutionLedger()
        let args = #"{"path":"out.docx","title":"T","expectedSHA256":"rev-1"}"#
        var first = try TestFixtures.toolCall(id: "doc1", toolName: "document.createWord", arguments: args)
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
        let skipped = try #require(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-1", baseRevision: "rev-1"
        ))
        #expect(skipped.status == .ok)
        #expect(skipped.outputSummary.contains("Skipped duplicate idempotent write"))

        // Different idempotency key or base revision is a distinct operation.
        #expect(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-2", baseRevision: "rev-1"
        ) == nil)
        #expect(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-1", baseRevision: "rev-2"
        ) == nil)

        // An intervening write to the same target invalidates dedup.
        var intervening = first
        intervening.id = "doc3"
        ledger.record(
            call: intervening,
            result: .init(callID: intervening.id, status: .ok, outputSummary: "rewrote", outputDigest: "d2"),
            isSideEffecting: true, wasDispatched: true, operationIdentity: identity,
            idempotencyKey: "op-2", baseRevision: "rev-2"
        )
        #expect(ledger.completedMutationResult(
            for: duplicate, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "op-1", baseRevision: "rev-1"
        ) == nil)

        // Unknown-outcome receipt is never replayed even with a fresh key.
        var unknown = try TestFixtures.toolCall(id: "u1", toolName: "exec.shell", arguments: #"{"command":"deploy"}"#)
        ledger.record(
            call: unknown,
            result: .init(callID: unknown.id, status: .failed, outputSummary: "interrupted", outputDigest: "d3"),
            isSideEffecting: true, outcomeUnknown: true, outcomeUnknownReason: .interruptedDispatch,
            wasDispatched: true
        )
        unknown.id = "u2"
        unknown.idempotencyKey = "fresh-key"
        let suppressed = try #require(ledger.completedMutationResult(
            for: unknown, isSideEffecting: true, descriptorEffect: .mutating,
            idempotencyKey: "fresh-key", baseRevision: "v9"
        ))
        #expect(suppressed.status == .failed)
        #expect(suppressed.outputSummary.contains("unknown"))
    }

    // MARK: - Bounded no-progress pause & long-running progress

    @Test("Goal-mode unchanged repetition pauses at a valid recovery point and resumes cleanly")
    func goalNoProgressPausesAndResumes() async throws {
        let provider = TestFixtures.localhostProvider()
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(try TestFixtures.toolCall(id: "r1", toolName: "test.echo"))],
            [.toolRequest(try TestFixtures.toolCall(id: "r2", toolName: "test.echo"))],
            done("resumed answer")
        ]
        let executor = MockExecutor()
        executor.descriptors["test.echo"] = .init(name: "test.echo", riskLabels: [], isSideEffecting: false)
        let store = MockCheckpointStore()
        let runtime = FloeAgentRuntime(
            configuration: .init(
                conversationID: UUID(), provider: provider,
                model: TestFixtures.testModel(providerID: provider.id),
                conversationMode: .goal, unchangedToolOutcomeLimit: 2
            ),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: executor,
            checkpointStore: store
        )
        try await runtime.start(goal: "check once, do not loop")

        guard case .checkpointed(let reference) = await runtime.state else {
            Issue.record("Expected bounded checkpointed pause, got \(await runtime.state.name)")
            return
        }
        #expect(reference.reason?.contains("没有新进展") == true || reference.reason?.contains("no new progress") == true)
        #expect(adapter.requests.count == 2)
        let saved = try #require(await store.load(runID: runtime.runID))
        #expect(HarnessInvariantRegistry.validateCheckpoint(saved).isEmpty)

        // Resume from the preserved recovery point: the run completes normally.
        // MockAdapter indexes by cumulative callCount (2 turns already ran).
        adapter.script = [[], [], done("resumed answer")]
        try await runtime.resume(from: saved)
        guard case .completed(let completion) = await runtime.state else {
            Issue.record("Expected completion after resume")
            return
        }
        #expect(completion.stopReason == .endTurn)
    }

    @Test("Long-running progressive tool work is never paused as no-progress")
    func longRunningProgressIsNotAnomaly() async throws {
        let provider = TestFixtures.localhostProvider()
        let adapter = MockAdapter()
        var turns: [[AgentEvent]] = []
        for index in 0..<6 {
            turns.append([
                .toolRequest(try TestFixtures.toolCall(id: "step-\(index)", toolName: "test.step",
                    arguments: #"{"index":\#(index)}"#)),
                .completed(.init(stopReason: .toolUse))
            ])
        }
        turns.append(done("all steps finished"))
        adapter.script = turns
        let executor = MockExecutor()
        executor.descriptors["test.step"] = .init(name: "test.step", riskLabels: [], isSideEffecting: true)
        executor.executionGate = { try? await Task.sleep(for: .milliseconds(15)) }
        let runtime = FloeAgentRuntime(
            configuration: .init(
                conversationID: UUID(), provider: provider,
                model: TestFixtures.testModel(providerID: provider.id),
                conversationMode: .goal, unchangedToolOutcomeLimit: 2
            ),
            adapter: adapter, policy: FullControlPolicy(grant: .init(hostID: UUID(), expiresAt: nil)),
            executor: executor
        )
        try await runtime.start(goal: "run six progressive steps")
        #expect(executor.executedCalls.count == 6)
        guard case .completed(let completion) = await runtime.state else {
            Issue.record("Expected progressive run to complete")
            return
        }
        #expect(completion.stopReason == .endTurn)
    }
}
