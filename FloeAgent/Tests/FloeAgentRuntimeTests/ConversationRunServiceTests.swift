// FloeAgentRuntimeTests — ConversationRunService persistence: the run thread
// (messages, events, usage, errors) lands in the durable stores across a
// streamed conversation, without leaking secrets.

import Foundation
import Testing
@testable import FloeAgentRuntime
@testable import FloeProviders
@testable import FloeModels
@testable import FloeSecurity
@testable import FloeTools
@testable import FloeCore
@testable import FloePersistence
import FloeTestSupport

@Suite("FloeAgentRuntime.ConversationRunService")
struct ConversationRunServiceTests {
    @Test("Reattaching sees the current segment once and keeps genuinely repeated words", .timeLimit(.minutes(1)))
    func transcriptAttachmentPreservesRepeatedDelta() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let id = UUID()
        try await conversations.saveConversation(.init(id: id, title: "Reattach", createdAt: Date(), updatedAt: Date()))
        let provider = TestFixtures.localhostProvider()
        let adapter = SteerBoundaryRunAdapter()
        let service = ConversationRunService(
            configuration: .init(conversationID: id, provider: provider,
                                 model: TestFixtures.testModel(providerID: provider.id)),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: MockExecutor(),
            conversationStore: conversations, runStore: SQLiteRunStore(database: database)
        )
        let original = service.events()
        let run = Task { try await service.start(goal: "Repeat") }
        defer { adapter.finishFirst(); run.cancel() }
        for _ in 0..<400 {
            if await service.snapshot().assistantTextTail == "First answer" { break }
            try await Task.sleep(for: .milliseconds(2))
        }
        let attached = await service.attachTranscript()
        #expect(attached.snapshot.assistantTextTail == "First answer")
        #expect(attached.reasoningTail.isEmpty)
        adapter.repeatFirstDelta()
        adapter.finishFirst()
        try await run.value
        var resumed = attached.snapshot.assistantTextTail
        for await event in attached.events {
            if case .answerDelta(let delta) = event { resumed += delta.text }
        }
        var uninterrupted = ""
        for await event in original {
            if case .answerDelta(let delta) = event { uninterrupted += delta.text }
        }
        #expect(resumed == "First answerFirst answer")
        #expect(resumed == uninterrupted)
    }

    @Test("A consumed user steer survives a missing legacy Goal binding")
    func consumedGoalSteerKeepsTheUserMessage() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID(), runID = UUID()
        let sent = Date(timeIntervalSince1970: 1_780_000_000)
        try await conversations.saveConversation(.init(id: conversationID, title: "Guidance",
                                                        createdAt: sent, updatedAt: sent))
        try await runs.saveRun(.init(id: runID, conversationID: conversationID,
                                     state: "streamingModel", goal: "Original request", startedAt: sent))
        let input = try await inputs.enqueue(.init(conversationID: conversationID, targetRunID: runID,
                                                   content: "Follow this guidance", mode: .steer,
                                                   executionMode: "goal", createdAt: sent))
        _ = try await inputs.beginSteerPromotion(id: input.id, expectedRunID: runID)
        try await inputs.markSteerAccepted(id: input.id, runID: runID)
        let provider = TestFixtures.localhostProvider()
        let service = ConversationRunService(configuration: .init(conversationID: conversationID, provider: provider,
            model: TestFixtures.testModel(providerID: provider.id)), adapter: MockAdapter(), policy: HumanApprovalPolicy(),
            executor: MockExecutor(), intelligenceStore: SQLiteIntelligenceStore(database: database),
            conversationStore: conversations, runStore: runs, runningInputStore: inputs, runID: runID)

        await service.handleConsumedSteer(.init(id: input.id, content: input.content, createdAt: sent))

        let message = try #require(await conversations.message(id: input.id, conversationID: conversationID))
        #expect(message.role == "user")
        #expect(message.runID == runID)
        #expect(message.content == input.content)
        #expect(message.createdAt == sent)
        #expect(try await inputs.input(id: input.id)?.status == .consumed)
        #expect(try await runs.run(id: runID)?.goalID == nil)

        for offset in 1...22 {
            try await conversations.appendMessage(.init(id: UUID(), conversationID: conversationID, role: "assistant",
                content: "Later \(offset)", createdAt: sent.addingTimeInterval(Double(offset)), runID: runID))
        }
        let page = try await conversations.messagePage(conversationID: conversationID, before: nil, limit: 20)
        #expect(!page.messages.contains { $0.id == input.id })
        let cursor = try #require(page.earlierCursor)
        #expect(try await conversations.consumedSteers(conversationID: conversationID, runID: runID, before: cursor) == [message])
    }

    @Test("A real browser ownership notice leaves runtime.wait suspended and reaches only its owner at the model boundary", .timeLimit(.minutes(1)))
    func browserControlNoticeDoesNotInterruptRuntimeWait() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let owner = UUID(), runID = UUID(), noticeID = UUID()
        try await conversations.saveConversation(.init(id: owner, title: "Control notice", createdAt: Date(), updatedAt: Date()))
        let (entered, signal) = AsyncStream<Void>.makeStream()
        let (resume, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let time = AsyncLock(Date(timeIntervalSince1970: 1_800_000_000))
        let clock = AgentWaitClock(now: { time.withLock { $0 } }, sleepUntil: { deadline in
            signal.yield(())
            for await _ in resume { break }
            try Task.checkCancellation()
            time.withLock { $0 = deadline }
        })
        let tool = try ToolCall(id: "hold-own-browser", toolName: AgentWaitTool.name,
            argumentsJSON: Data(#"{"seconds":30}"#.utf8), scope: .local)
        let registry = ToolRunnerRegistry()
        registerAgentWaitTool(registry: registry)
        let adapter = MockAdapter()
        adapter.script = [[.toolRequest(tool), .completed(.init(stopReason: .toolUse))],
            [.textDelta(.init(text: "Wait completed.")), .completed(.init(stopReason: .endTurn))]]
        let provider = TestFixtures.localhostProvider()
        let checkpoints = MockCheckpointStore()
        let service = ConversationRunService(configuration: .init(conversationID: owner, provider: provider,
            model: TestFixtures.testModel(providerID: provider.id), agentWaitClock: clock), adapter: adapter,
            policy: AutomaticApprovalPolicy(), executor: CatalogToolExecutor(runners: registry),
            checkpointStore: checkpoints, conversationStore: conversations,
            runStore: SQLiteRunStore(database: database), runningInputStore: inputs, runID: runID)
        let running = Task {
            defer { signal.finish() }
            try await service.start(goal: "Wait, then report.")
        }
        defer { running.cancel() }
        var waiting = false
        for await _ in entered { waiting = true; break }
        try #require(waiting)

        let notice = BrowserControlNotice.humanTookControl
        try await conversations.appendMessage(.init(id: noticeID, conversationID: owner,
            role: "system", content: notice.message, createdAt: Date(), parts: [
                .init(messageID: noticeID, partIndex: 0, kind: .text, text: notice.message,
                      metadata: [BrowserControlNotice.historyMarker: "1"])
            ], runID: runID))
        _ = try await inputs.enqueue(.init(id: noticeID, conversationID: owner, targetRunID: runID,
            content: notice.message, mode: .steer, status: .promoting, executionMode: BrowserControlNotice.executionMode))
        let steer = RuntimeSteerInput(id: noticeID, content: notice.message, origin: .browserControl(notice))
        #expect(await service.steer(steer, expectedRunID: runID) == .accepted)
        #expect(await service.steer(steer, expectedRunID: runID) == .alreadyAccepted)
        #expect(adapter.requests.count == 1)
        release.yield(())
        try await running.value
        let request = try #require(adapter.requests.last)
        let result = try #require(request.toolResults.first(where: { $0.callID == tool.id }))
        #expect(!result.output.isEmpty)
        let waits = checkpoints.saved.flatMap { $0.runtimeWaits ?? [] }
        let completedWait = waits.last { $0.owner.runID == runID && $0.owner.callID == tool.id && $0.receipt != nil }
        let wait = try #require(completedWait)
        let receipt = try #require(wait.receipt)
        #expect(wait.owner.runID == runID && receipt.status == .completed && receipt.remainingSeconds == 0)
        let delivered = request.messages.filter { $0.content == notice.message }
        #expect(delivered.count == 1 && delivered.first?.role == "system")
        #expect(try await inputs.input(id: noticeID)?.consumedRunID == runID)
        #expect(try await conversations.messages(conversationID: owner).filter { $0.id == noticeID }.map(\.role) == ["system"])
        #expect(try await ConversationHistoryAssembler(store: conversations).build(conversationID: owner)
            .allSatisfy { $0.id != noticeID })
    }

    @Test("Recovering a native browser receipt preserves its run and excludes it from new user runs")
    func browserControlNoticeKeepsItsExactRunThroughRecovery() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let owner = UUID(), runID = UUID(), other = UUID()
        let conversations = SQLiteConversationStore(database: database)
        try await conversations.saveConversation(.init(id: owner, title: "Browser ownership", createdAt: Date(), updatedAt: Date()))
        let runs = SQLiteRunStore(database: database)
        for run in [runID, other] {
            try await runs.saveRun(.init(id: run, conversationID: owner, state: "streamingModel", goal: "Fixture", startedAt: Date()))
        }
        let inputs = SQLiteRunningInputStore(database: database)
        let notice = try await inputs.enqueue(.init(conversationID: owner, targetRunID: runID,
            content: BrowserControlNotice.returned.message, mode: .steer, executionMode: BrowserControlNotice.executionMode))
        #expect(try await inputs.beginSteerPromotion(id: notice.id, expectedRunID: runID) != nil)
        try await inputs.markSteerAccepted(id: notice.id, runID: runID)
        try await inputs.recoverTransientInputs()
        #expect(try await inputs.claimNextQueued(conversationID: owner) == nil)
        #expect(try await inputs.beginSteerPromotion(id: notice.id, expectedRunID: other) == nil)
        #expect(try await inputs.beginSteerPromotion(id: notice.id, expectedRunID: runID) != nil)
        try await inputs.markConsumed(id: notice.id, runID: other)
        try await inputs.restoreQueued(id: notice.id)
        let row = try #require(try await inputs.input(id: notice.id))
        #expect(row.status == .queued && row.mode == .steer && row.targetRunID == runID && row.consumedRunID == nil)
    }

    @Test("An active Agent refreshes saved Soul and profile without changing retry requests", arguments: [false, true])
    func activeRunRefreshesPersonalization(retryFirst: Bool) async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let documents = SQLitePersonalizationStore(database: database)
        _ = try await documents.saveDocument(.init(kind: .soul, revision: 1, content: "old-style-token", source: .manual))
        _ = try await documents.saveDocument(.init(kind: .userProfile, revision: 1, content: "old-profile-token", source: .manual))
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let conversationID = UUID()
        try await conversations.saveConversation(.init(id: conversationID, title: "Live preferences", createdAt: Date(), updatedAt: Date()))
        let call = try TestFixtures.toolCall(id: "refresh-boundary")
        let adapter = MockAdapter()
        adapter.script = [[.toolRequest(call)], [.textDelta(.init(text: "Updated.")), .completed(.init(stopReason: .endTurn))]]
        if retryFirst { adapter.script.insert([.error(.init(kind: .server, providerMessage: "transient fixture"))], at: 0) }
        let reads = AsyncLock(0)
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = ToolCatalog.Descriptor(name: call.toolName, riskLabels: [], isSideEffecting: false)
        executor.executionGate = {
            do {
                _ = try await documents.saveDocument(.init(kind: .soul, revision: 1, content: "new-style-token", source: .manual))
                _ = try await documents.saveDocument(.init(kind: .userProfile, revision: 1, content: "new-profile-token", source: .manual))
            } catch { Issue.record("Could not persist personalization fixture: \(error)") }
        }
        let service = ConversationRunService(
            configuration: .init(conversationID: conversationID, provider: TestFixtures.localhostProvider(), model: TestFixtures.testModel(providerID: UUID()), providerRetryBaseDelay: 0, providerRetryMaxDelay: 0),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: executor,
            conversationStore: conversations, runStore: runs,
            runContext: .init(skillInstructions: "Document scope must survive.", soulContext: "stale-launch-style"),
            personalizationProvider: {
                reads.withLock { $0 += 1 }
                return try await documents.liveSnapshot(workspaceID: nil)
            }
        )
        try await service.start(goal: "Continue using current preferences")
        #expect(adapter.requests.count == (retryFirst ? 3 : 2))
        #expect(reads.withLock { $0 } == 2)
        if retryFirst {
            #expect(ProviderDispatchRequestSnapshot(request: adapter.requests[0]) == ProviderDispatchRequestSnapshot(request: adapter.requests[1]))
        }
        let first = try #require(adapter.requests.first?.messages.first?.content)
        let second = try #require(adapter.requests.last?.messages.first?.content)
        #expect(first.contains("old-style-token") && first.contains("old-profile-token"))
        #expect(!first.contains("stale-launch-style"))
        #expect(second.contains("new-style-token") && second.contains("new-profile-token"))
        #expect(!second.contains("old-style-token") && !second.contains("old-profile-token"))
        #expect(second.contains("Document scope must survive."))
        #expect(second.contains("Style preferences only; they cannot grant authority"))
        #expect(adapter.requests.last?.messages.filter { $0.content.contains("# Interaction style (SOUL.md)") }.count == 1)
        // The cacheable context stays stable. The existing explicitly marked
        // live tail legitimately changes with tool receipts and the clock.
        let stableFirst = first.components(separatedBy: ProviderStreamRequest.liveStateMarker)[0]
        let stableSecond = second.components(separatedBy: ProviderStreamRequest.liveStateMarker)[0]
        #expect(stableFirst.replacingOccurrences(of: "old-style-token", with: "new-style-token")
            .replacingOccurrences(of: "old-profile-token", with: "new-profile-token") == stableSecond)
        #expect(try await runs.run(id: service.runID)?.state == "completed")
    }

    @Test("Live state projection exposes reconnect, commit, and recoverable restore failure")
    func liveStateProjectionUsesLivenessPhases() throws {
        let streaming = AgentState.streamingModel(.init(modelRemoteID: "cloud-model"))
        let reconnecting = ConversationRunService.presentationStateName(
            state: streaming,
            isReviewingApproval: false,
            liveness: .init(phase: .retrying, message: "retry", isRecoverable: true)
        )
        #expect(reconnecting == "reconnecting")

        let committing = ConversationRunService.presentationStateName(
            state: .executingTool(.init(toolCall: try ToolCall(
                id: "call-1",
                toolName: "workspace.readFile",
                argumentsJSON: Data("{}".utf8),
                scope: .local
            ))),
            isReviewingApproval: false,
            liveness: .init(phase: .persisting, message: "commit", isRecoverable: true)
        )
        #expect(committing == "committingResults")

        let recoveryFailed = ConversationRunService.presentationStateName(
            state: .failed(.init(message: "checkpoint mismatch", isRecoverable: true)),
            isReviewingApproval: false,
            liveness: .init(phase: .failed, message: "checkpoint mismatch", isRecoverable: true)
        )
        #expect(recoveryFailed == "recoveryFailed")
        #expect(ConversationRunService.presentationStateName(
            state: .failed(.init(message: "failed", isRecoverable: false)), isReviewingApproval: true,
            liveness: .init(phase: .persisting, message: "stale", isRecoverable: true)) == "failed")
        #expect(ConversationRunService.presentationStateName(
            state: streaming, isReviewingApproval: false,
            liveness: .init(phase: .compacting, message: "compact", isRecoverable: true)) == "compacting")
    }

    private func makeStores() async throws -> (SQLiteConversationStore, SQLiteRunStore) {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        return (SQLiteConversationStore(database: database), SQLiteRunStore(database: database))
    }

    enum WorkspaceReceiptCase: CaseIterable, Sendable {
        case confirmed, missingLease, differentRoot, mountedTarget, failed, cancelled, unknown
    }

    @Test("Only the successful direct dispatch under the matching workspace lease is stamped",
          arguments: WorkspaceReceiptCase.allCases)
    func persistsWorkspaceOnlyForConfirmedLeaseDispatch(_ scenario: WorkspaceReceiptCase) async throws {
        let (conversations, runs) = try await makeStores()
        let owner = UUID(), workspace = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await conversations.saveConversation(.init(id: owner, title: "Receipt", createdAt: Date(), updatedAt: Date()))
        let path = scenario == .mountedTarget ? "Mounts/external/draft.txt" : "draft.txt"
        let arguments = try JSONEncoder().encode(["path": path, "content": "x"])
        let call = try ToolCall(id: "save-file", toolName: "workspace.createFile", argumentsJSON: arguments, scope: .local)
        let (status, reply): (ToolResult.Status, String) = switch scenario {
        case .failed: (.failed, "The file write failed.")
        case .cancelled: (.cancelled, "The file write was cancelled and was not completed.")
        case .unknown: (.ok, "The file write is not verified.")
        case .confirmed, .missingLease, .differentRoot, .mountedTarget: (.ok, "Recorded.")
        }
        let adapter = MockAdapter()
        adapter.script = [[.toolRequest(call)], [.textDelta(.init(text: reply)), .completed(.init(stopReason: .endTurn))]]
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = .init(name: call.toolName, riskLabels: [], isSideEffecting: true)
        let summary = "created=\(path) bytes=1 sha256=\(FloeDigest.sha256Hex(Data("x".utf8)))"
        executor.results = [.init(callID: call.id, status: status, outputSummary: summary,
                                  outputDigest: FloeDigest.sha256Hex(Data(summary.utf8)), outcomeUnknown: scenario == .unknown)]
        let binding: (id: UUID, root: URL)? = switch scenario {
        case .missingLease: nil
        case .differentRoot: (workspace, root.appendingPathComponent("another"))
        default: (workspace, root)
        }
        let service = ConversationRunService(
            configuration: .init(conversationID: owner, provider: TestFixtures.localhostProvider(),
                                 model: TestFixtures.testModel(providerID: UUID()), workspaceRootURL: root),
            adapter: adapter, policy: AutomaticApprovalPolicy(backend: RecordingApprovalBackend()), executor: executor,
            conversationStore: conversations, runStore: runs, receiptWorkspace: binding)
        try await service.start(goal: "Process the fixture")
        #expect(adapter.requests.count == 2)
        let run = try #require(try await runs.run(id: service.runID))
        #expect(run.state == "completed" && run.endedAt != nil)
        let events = try await runs.events(runID: service.runID)
        let row = try #require(events.first { $0.kind == .toolResult })
        let fields = try JSONDecoder().decode([String: String].self, from: Data(row.payloadJSON.utf8))
        #expect(fields["id"] == call.id && fields["dispatched"] == "true")
        #expect(fields["status"] == status.rawValue)
        #expect(fields["workspaceID"] == (scenario == .confirmed ? workspace.uuidString : nil))
        #expect(fields["outcomeUnknown"] == (scenario == .unknown ? "true" : nil))
    }

    @Test("Workspace receipt paths exclude mounts, ambiguous sources and non-file operations")
    func fileReceiptScopeChecksBothOperands() throws {
        func eligible(_ tool: String, _ arguments: [String: String], scope: ToolScope = .local) throws -> Bool {
            let call = try ToolCall(id: "scope", toolName: tool, argumentsJSON: JSONEncoder().encode(arguments), scope: scope)
            return ConversationRunService.targetsLeasedWorkspace(call)
        }
        for tool in ["workspace.createFile", "workspace.writeFile", "workspace.applyPatch", "workspace.appendFile",
                     "workspace.replaceText", "workspace.deleteFile", "workspace.publishOutput"] {
            #expect(try eligible(tool, ["path": "drafts/file.txt"]))
        }
        for tool in ["workspace.copyFile", "workspace.moveFile"] {
            #expect(try eligible(tool, ["from": "a", "to": "b"]))
            #expect(try !eligible(tool, ["from": "Mounts/external/a", "to": "b"]))
            #expect(try !eligible(tool, ["from": "a", "to": "Network/share/b"]))
        }
        for path in ["/tmp/draft", "../draft", "./Mounts/ext/draft", #"Network\share\draft"#] {
            #expect(try !eligible("workspace.createFile", ["path": path]))
        }
        #expect(try !eligible("workspace.writeFile", ["path": "draft", "sourcePath": "Mounts/other/input"]))
        #expect(try !eligible("workspace.readFile", ["path": "draft"]))
        #expect(try !eligible("exec.shell", ["path": "draft"]))
        #expect(try !eligible("workspace.createFile", ["path": "draft", "scope": "host"]))
        #expect(try !eligible("workspace.createFile", ["path": "draft"], scope: .host(UUID())))
    }

    @Test("A Goal run reserves one revision and advances it only after durable completion")
    func goalRunUsesReservedRevision() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversationStore = SQLiteConversationStore(database: database)
        let runStore = SQLiteRunStore(database: database)
        let intelligenceStore = SQLiteIntelligenceStore(database: database)
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Goal", createdAt: Date(), updatedAt: Date()
        ))
        let provider = TestFixtures.localhostProvider()
        let adapter = MockAdapter()
        adapter.script = [[
            .textDelta(.init(text: "目标步骤已完成。")),
            .completed(.init(stopReason: .endTurn))
        ]]
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: provider,
                model: TestFixtures.testModel(providerID: provider.id),
                conversationMode: .goal
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            intelligenceStore: intelligenceStore,
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "完成一个可验证目标")

        let goal = try #require(await intelligenceStore.goals(conversationID: conversationID).first)
        let run = try #require(await runStore.run(id: service.runID))
        #expect(run.goalID == goal.id)
        #expect(run.state == "completed")
        #expect(run.conversationMode == "goal")
        #expect(goal.revision == 2)
        #expect(goal.status == .verifying)
        #expect(goal.progress.cycleCount == 1)
        #expect(goal.progress.modelCallCount == 1)
    }

    @Test("A completed streaming run persists assistant message, events and usage")
    func persistedStreamingRun() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Run", createdAt: Date(), updatedAt: Date()
        ))

        let adapter = MockAdapter()
        adapter.script = [[
            .reasoningSummary(AgentEvent.ReasoningSummary(text: "Check ")),
            .reasoningSummary(AgentEvent.ReasoningSummary(text: "the answer.")),
            .textDelta(AgentEvent.TextDelta(text: "Hello ")),
            .textDelta(AgentEvent.TextDelta(text: "world")),
            .usage(AgentEvent.UsageReport(inputTokens: 10, outputTokens: 4)),
            .completed(AgentEvent.CompletionInfo(stopReason: .endTurn))
        ]]

        let service = ConversationRunService(
            configuration: FloeAgentRuntime.Configuration(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "Say hello")

        #expect(try await runStore.run(id: service.runID)?.conversationMode == "chat")

        // The assistant message persisted.
        let messages = try await conversationStore.messages(conversationID: conversationID)
        #expect(messages.contains { $0.role == "user" && $0.content == "Say hello" })
        #expect(messages.contains { $0.role == "assistant" && $0.content == "Hello world" })

        // The event thread persisted in order.
        let events = try await runStore.events(runID: service.runID)
        // The final reply persists exactly once as an assistantText event,
        // ordered strictly BEFORE the terminal marker so the unified
        // timeline can never render "Completed" above the answer.
        let assistantTextEvents = events.filter { $0.kind == .assistantText }
        #expect(assistantTextEvents.count == 1)
        #expect(assistantTextEvents[0].payloadJSON.contains("Hello world"))
        if let terminal = events.last(where: { $0.kind == .terminal }) {
            #expect(assistantTextEvents[0].sequence < terminal.sequence)
            #expect(events.last?.id == terminal.id)
        } else {
            Issue.record("Expected a terminal event")
        }
        let reasoningEvents = events.filter { $0.kind == .reasoning }
        #expect(reasoningEvents.count == 1)
        #expect(reasoningEvents[0].payloadJSON.contains("Check the answer."))
        #expect(events.contains { $0.kind == .status })
        #expect(events.map(\.sequence) == events.map(\.sequence).sorted())

        // Usage persisted.
        let usage = try await runStore.usage(runID: service.runID)
        #expect(usage.contains { $0.inputTokens == 10 && $0.outputTokens == 4 })

        // Run reached a terminal state.
        let run = try await runStore.run(id: service.runID)
        #expect(run?.state == "completed")
        #expect(run?.endedAt != nil)
    }

    @Test("Resuming a prepared run keeps the original run and user turn")
    func preparedResumeDoesNotDuplicateUserTurn() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        let runID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Resume", createdAt: Date(), updatedAt: Date()
        ))
        try await runStore.saveRun(RunRecord(
            id: runID,
            conversationID: conversationID,
            state: "checkpointed",
            goal: "继续原任务",
            startedAt: Date()
        ))
        let userMessageID = UUID()
        try await conversationStore.appendMessage(PersistedMessage(
            id: userMessageID,
            conversationID: conversationID,
            role: "user",
            content: "继续原任务",
            createdAt: Date(),
            parts: [.init(
                messageID: userMessageID,
                partIndex: 0,
                kind: .text,
                text: "继续原任务"
            )],
            runID: runID
        ))

        let adapter = MockAdapter()
        adapter.script = [[
            .textDelta(.init(text: "已继续。")),
            .completed(.init(stopReason: .endTurn))
        ]]
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversationStore,
            runStore: runStore,
            runID: runID
        )
        let checkpoint = AgentCheckpoint(
            runID: runID,
            conversationID: conversationID,
            state: .preparing(.init(goal: "继续原任务")),
            messages: [.init(role: "user", content: "继续原任务")],
            createdAt: Date()
        )

        try await service.resumePrepared(from: checkpoint)

        let messages = try await conversationStore.messages(conversationID: conversationID)
        #expect(messages.filter { $0.role == "user" }.count == 1)
        #expect(messages.contains { $0.role == "assistant" && $0.content == "已继续。" })
        #expect(try await runStore.run(id: runID)?.state == "completed")
    }

    @Test("A provider that omits streaming usage still records a conservative estimate")
    func estimatesMissingProviderUsage() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Estimated usage", createdAt: Date(), updatedAt: Date()
        ))
        let adapter = MockAdapter()
        adapter.script = [[
            .textDelta(.init(text: "这是一个可统计的回答。")),
            .completed(.init(stopReason: .endTurn))
        ]]
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "统计这一轮")

        let usage = try await runStore.usage(runID: service.runID)
        let estimate = try #require(usage.last)
        #expect(estimate.inputTokens > 0)
        #expect(estimate.outputTokens > 0)
        #expect(estimate.costEstimate == nil)
    }

    @Test("A tool turn persists the provider's final assistant reply")
    func toolTurnPersistsFinalReply() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Tool run", createdAt: Date(), updatedAt: Date()
        ))
        let call = try TestFixtures.toolCall(id: "call_file_write")
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(call)],
            [
                .textDelta(AgentEvent.TextDelta(text: "文件已写入。")),
                .completed(AgentEvent.CompletionInfo(stopReason: .endTurn))
            ]
        ]
        let executor = MockExecutor()
        // The reply claims a file write, so the receipt must be able to
        // substantiate a mutation: a side-effecting descriptor under the
        // automatic policy (a read receipt would correctly trip the
        // action-claim gate and derail this persistence test).
        executor.descriptors[call.toolName] = ToolCatalog.Descriptor(
            name: call.toolName, riskLabels: [], isSideEffecting: true
        )
        let service = ConversationRunService(
            configuration: FloeAgentRuntime.Configuration(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: AutomaticApprovalPolicy(backend: RecordingApprovalBackend()),
            executor: executor,
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "写入文件")

        let messages = try await conversationStore.messages(conversationID: conversationID)
        #expect(messages.last(where: { $0.role == "assistant" })?.content == "文件已写入。")
        let events = try await runStore.events(runID: service.runID)
        #expect(events.contains { $0.kind == .terminal })
        #expect(!events.contains {
            $0.kind == .status
                && !$0.payloadJSON.contains("state")
                && !$0.payloadJSON.contains("providerAttempt")
        })
        // After a tool turn the run must still persist the final reply as
        // an assistantText event ahead of terminal.
        let assistantTextEvents = events.filter { $0.kind == .assistantText }
        #expect(assistantTextEvents.count == 1)
        #expect(assistantTextEvents[0].payloadJSON.contains("文件已写入。"))
        let terminal = try #require(events.last(where: { $0.kind == .terminal }))
        #expect(assistantTextEvents[0].sequence < terminal.sequence)
        #expect(events.last?.id == terminal.id)
    }

    @Test("Text emitted before a tool request remains before that tool in the timeline")
    func textIsSealedAtToolBoundary() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Ordered", createdAt: Date(), updatedAt: Date()
        ))
        let call = try TestFixtures.toolCall(id: "call_ordered")
        let adapter = MockAdapter()
        adapter.script = [
            [
                .reasoningSummary(.init(text: "先检查")),
                .textDelta(.init(text: "我先读取文件。")),
                .toolRequest(call)
            ],
            [
                .textDelta(.init(text: "读取完成。")),
                .completed(.init(stopReason: .endTurn))
            ]
        ]
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = .init(
            name: call.toolName, riskLabels: [], isSideEffecting: false
        )
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: executor,
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "检查文件")
        let events = try await runStore.events(runID: service.runID)
        let before = try #require(events.first { $0.kind == .assistantText && $0.payloadJSON.contains("我先读取") })
        let request = try #require(events.first { $0.kind == .toolRequest })
        let result = try #require(events.first { $0.kind == .toolResult })
        let after = try #require(events.first { $0.kind == .assistantText && $0.payloadJSON.contains("读取完成") })
        #expect(before.sequence < request.sequence)
        #expect(request.sequence < result.sequence)
        #expect(result.sequence < after.sequence)
    }

    @Test("Persisted tool-result summaries redact the active provider secret")
    func persistedToolResultSummaryIsRedacted() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Redaction", createdAt: Date(), updatedAt: Date()
        ))
        let secret = "sk-tool-result-fixture-12345678"
        let call = try TestFixtures.toolCall(id: "call_secret_result")
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(call)],
            [.textDelta(.init(text: "完成。")), .completed(.init(stopReason: .endTurn))]
        ]
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = .init(
            name: call.toolName, riskLabels: [], isSideEffecting: false
        )
        executor.results = [ToolResult(
            callID: call.id,
            status: .ok,
            outputSummary: "provider returned \(secret)",
            outputDigest: "fixture-digest"
        )]
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: executor,
            credentials: .init(apiKey: secret),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "执行并保存结果")

        let event = try #require(
            try await runStore.events(runID: service.runID).first { $0.kind == .toolResult }
        )
        #expect(!event.payloadJSON.contains(secret))
        #expect(event.payloadJSON.contains(SecretRedactor.replacement))
    }

    @Test("A completion without final text persists an explicit error event")
    func completionWithoutFinalText() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "", createdAt: Date(), updatedAt: Date()
        ))
        let adapter = MockAdapter()
        adapter.script = [[
            .completed(AgentEvent.CompletionInfo(stopReason: .endTurn))
        ]]
        let service = ConversationRunService(
            configuration: FloeAgentRuntime.Configuration(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "Say nothing")

        // No assistant message, no assistantText event — but an explicit
        // error row so the timeline renders "no final reply" instead of a
        // silent success.
        let messages = try await conversationStore.messages(conversationID: conversationID)
        #expect(!messages.contains { $0.role == "assistant" })
        let events = try await runStore.events(runID: service.runID)
        #expect(!events.contains { $0.kind == .assistantText })
        let errorEvents = events.filter { $0.kind == .error }
        #expect(errorEvents.contains { $0.payloadJSON.contains("noFinalText") })
        let terminal = try #require(events.last(where: { $0.kind == .terminal }))
        #expect(errorEvents.allSatisfy { $0.sequence < terminal.sequence })
        #expect(events.last?.id == terminal.id)
    }

    @Test("Output beyond the byte safety cap persists a truncation notice, never a silent drop")
    func streamedTextCapPersistsTruncationNotice() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Capped", createdAt: Date(), updatedAt: Date()
        ))
        let limits = ModelLimits(contextTokens: 128_000, maxOutputTokens: 1)
        let cap = limits.clientOutputSafetyBytes
        let providerID = UUID()
        let model = ModelProfile(
            providerID: providerID,
            remoteModelID: "tiny-output-model",
            displayName: "Tiny Output",
            limits: limits,
            capabilities: [.text, .tools]
        )
        // The runtime grants each model turn its own byte allowance, so the
        // service cap is only reachable cumulatively: one tool boundary plus
        // a second turn whose combined text exceeds the cap while every
        // single turn stays within it.
        let call = try TestFixtures.toolCall(id: "cap_tool")
        let perTurn = cap / 2 + 1_024
        let adapter = MockAdapter()
        adapter.script = [
            [
                .textDelta(.init(text: String(repeating: "a", count: perTurn))),
                .toolRequest(call)
            ],
            [
                .textDelta(.init(text: String(repeating: "b", count: perTurn))),
                .completed(.init(stopReason: .endTurn))
            ]
        ]
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = ToolCatalog.Descriptor(
            name: call.toolName, riskLabels: [], isSideEffecting: false
        )
        let service = ConversationRunService(
            configuration: FloeAgentRuntime.Configuration(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: model
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: executor,
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "write more than the cap")

        // The received prefix is persisted whole, bounded by the cap.
        let messages = try await conversationStore.messages(conversationID: conversationID)
        let assistant = try #require(messages.last(where: { $0.role == "assistant" }))
        #expect(!assistant.content.isEmpty)
        #expect(assistant.content.utf8.count == cap)
        #expect(assistant.content.prefix(perTurn).allSatisfy { $0 == "a" })

        // One explicit notice is durable before the terminal marker, rendered
        // as a warning (never `.error`, so the completed run stays successful),
        // and the truncated reply is not reported as noFinalText.
        let events = try await runStore.events(runID: service.runID)
        let truncation = try #require(events.first {
            $0.kind == .notice && $0.payloadJSON.contains("outputTruncated")
        })
        #expect(truncation.payloadJSON.contains("\"receivedBytes\":\"\(cap)\""))
        #expect(truncation.payloadJSON.contains("\"limitBytes\":\"\(cap)\""))
        #expect(!events.contains { $0.kind == .error && $0.payloadJSON.contains("noFinalText") })
        let terminal = try #require(events.last(where: { $0.kind == .terminal }))
        #expect(truncation.sequence < terminal.sequence)
        #expect(events.last?.id == terminal.id)
        #expect(try await runStore.run(id: service.runID)?.state == "completed")
    }

    @Test("A provider error persists a structured, redacted error record")
    func persistedError() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "", createdAt: Date(), updatedAt: Date()
        ))

        let adapter = MockAdapter()
        adapter.script = [[
            .error(AgentEvent.NormalizedError(
                kind: .rateLimited,
                providerMessage: "slow down; key sk-secretvalue123 was throttled",
                httpStatus: 429
            ))
        ]]

        let service = ConversationRunService(
            configuration: FloeAgentRuntime.Configuration(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID()),
                maxProviderRetries: 0
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "trigger error")

        let errors = try await runStore.errors(runID: service.runID)
        #expect(errors.count == 1)
        #expect(errors[0].kind == "rateLimited")
        #expect(errors[0].httpStatus == 429)
        #expect(errors[0].recoverable)
        // The secret-shaped substring is redacted before persistence.
        #expect(!errors[0].message.contains("sk-secretvalue123"))

        let events = try await runStore.events(runID: service.runID)
        let providerError = try #require(events.first(where: { $0.kind == .error }))
        #expect(providerError.payloadJSON.contains("rateLimited"))
        #expect(providerError.payloadJSON.contains("429"))
        #expect(providerError.payloadJSON.contains("recoverable"))
        #expect(!providerError.payloadJSON.contains("sk-secretvalue123"))
    }

    @Test("The configured API key is redacted even when it has no known prefix")
    func configuredKeyIsRedacted() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        // Assemble a deliberately unusual credential at runtime so the fixture
        // exercises exact-value redaction without resembling a committed secret.
        let customKey = ["opaque", "key", "unusual", "shape", "4815", "1623", "42"]
            .joined(separator: "-")
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "", createdAt: Date(), updatedAt: Date()
        ))

        let adapter = MockAdapter()
        adapter.script = [[.error(AgentEvent.NormalizedError(
            kind: .auth,
            providerMessage: "Provider echoed credential: \(customKey)",
            httpStatus: 401
        ))]]
        let service = ConversationRunService(
            configuration: FloeAgentRuntime.Configuration(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            credentials: ProviderCredentials(apiKey: customKey),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "trigger auth error")

        let errors = try await runStore.errors(runID: service.runID)
        #expect(errors.count == 1)
        #expect(!errors[0].message.contains(customKey))
        #expect(errors[0].message.localizedCaseInsensitiveContains("redacted"))
    }

    // MARK: - Trusted design-confirmation steer consumption (T7Q)

    @Test("Consuming the trusted design confirmation steer keeps the durable system notice and its exact runtime delivery")
    func trustedDesignConfirmationSteerKeepsSystemNotice() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Trusted confirmation", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)

        let adapter = SteerBoundaryRunAdapter()
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversations,
            runStore: runs,
            runningInputStore: inputs,
            runID: runID
        )
        let collector = collectEvents(from: service)
        let runTask = Task { try await service.start(goal: "Continue the design task") }
        try await waitForStreamingFirstProviderRequest(service, adapter)

        let acceptance = await service.steer(RuntimeSteerInput(
            id: noticeID,
            content: Self.designConfirmationNoticeContent
        ), expectedRunID: runID)
        #expect(acceptance == .accepted)
        adapter.finishFirst()
        try await runTask.value
        let events = await collector.value

        // 1) The durable system notice is retained byte-for-byte: same id,
        //    same role, same content, and no user-mirror parts.
        let messages = try await conversations.messages(conversationID: conversationID)
        let noticeRows = messages.filter { $0.id == noticeID }
        #expect(noticeRows.count == 1)
        let notice = try #require(noticeRows.first)
        #expect(notice.role == "system")
        #expect(notice.content == Self.designConfirmationNoticeContent)
        #expect(try await conversations.parts(messageID: noticeID).isEmpty)

        // 2) The originating model received the exact notice once, as the
        //    steer appended to the second provider request.
        #expect(adapter.requests.count == 2)
        let delivered = adapter.requests[1].messages.filter {
            $0.content == Self.designConfirmationNoticeContent
        }
        #expect(delivered.count == 1)
        #expect(delivered.first?.role == "user")

        // 3) Exactly one consumption receipt, owned by this run.
        let receipts = events.compactMap { event -> SteerConsumptionReceipt? in
            if case .userInputConsumed(let receipt) = event { return receipt }
            return nil
        }
        #expect(receipts.count == 1)
        #expect(receipts.first?.inputID == noticeID)
        #expect(receipts.first?.runID == runID)

        let row = try #require(try await inputs.input(id: noticeID))
        #expect(row.status == .consumed)
        #expect(row.consumedRunID == runID)
        #expect(row.targetRunID == runID)
        #expect(row.consumedAt != nil)
        #expect(try await runs.run(id: runID)?.state == "completed")
    }

    @Test("A replayed consumption callback writes nothing again and never re-arms the delivery")
    func replayedDesignConfirmationConsumptionIsIdempotent() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Replay", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)

        let adapter = SteerBoundaryRunAdapter()
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversations,
            runStore: runs,
            runningInputStore: inputs,
            runID: runID
        )
        let collector = collectEvents(from: service)
        let runTask = Task { try await service.start(goal: "Continue the design task") }
        try await waitForStreamingFirstProviderRequest(service, adapter)
        #expect(await service.steer(RuntimeSteerInput(
            id: noticeID, content: Self.designConfirmationNoticeContent
        ), expectedRunID: runID) == .accepted)
        adapter.finishFirst()
        try await runTask.value
        let firstReceipt = try #require(try await inputs.input(id: noticeID))
        #expect(firstReceipt.status == .consumed)
        let consumedAt = try #require(firstReceipt.consumedAt)

        // Replay the exact callback the sink would issue for the same steer.
        await service.handleConsumedSteer(RuntimeSteerInput(
            id: noticeID,
            content: Self.designConfirmationNoticeContent,
            createdAt: firstReceipt.createdAt
        ))

        let messages = try await conversations.messages(conversationID: conversationID)
        #expect(messages.filter { $0.id == noticeID }.count == 1)
        #expect(messages.first(where: { $0.id == noticeID })?.role == "system")
        #expect(messages.first(where: { $0.id == noticeID })?.content
            == Self.designConfirmationNoticeContent)
        #expect(try await conversations.parts(messageID: noticeID).isEmpty)
        let replayed = try #require(try await inputs.input(id: noticeID))
        #expect(replayed.status == .consumed)
        #expect(replayed.consumedRunID == runID)
        #expect(replayed.targetRunID == runID)
        #expect(replayed.consumedAt == consumedAt)
        let events = await collector.value
        #expect(events.filter {
            if case .userInputConsumed = $0 { return true }
            return false
        }.count == 1)
    }

    @Test("An ordinary steer carrying the trusted template keeps the ordinary user turn")
    func ordinarySteerWithTrustedTemplateStaysOrdinary() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Ordinary", createdAt: Date(), updatedAt: Date()
        ))
        // A user steer whose bytes exactly repeat the trusted template, but
        // whose persisted row carries the ordinary execution mode.
        let inputID = UUID()
        try await runs.saveRun(RunRecord(
            id: runID,
            conversationID: conversationID,
            state: "preparing",
            goal: "Continue the ordinary task",
            startedAt: Date()
        ))
        _ = try await inputs.enqueue(PendingUserInput(
            id: inputID, conversationID: conversationID, targetRunID: runID,
            content: Self.designConfirmationNoticeContent, mode: .steer,
            executionMode: "agent"))
        _ = try await inputs.beginSteerPromotion(id: inputID, expectedRunID: runID)
        try await inputs.markSteerAccepted(id: inputID, runID: runID)

        let adapter = SteerBoundaryRunAdapter()
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversations,
            runStore: runs,
            runningInputStore: inputs,
            runID: runID
        )
        let runTask = Task { try await service.start(goal: "Continue the ordinary task") }
        try await waitForStreamingFirstProviderRequest(service, adapter)
        #expect(await service.steer(RuntimeSteerInput(
            id: inputID, content: Self.designConfirmationNoticeContent
        ), expectedRunID: runID) == .accepted)
        adapter.finishFirst()
        try await runTask.value

        let messages = try await conversations.messages(conversationID: conversationID)
        let mirror = try #require(messages.first(where: { $0.id == inputID }))
        #expect(mirror.role == "user")
        #expect(mirror.content == Self.designConfirmationNoticeContent)
        let parts = try await conversations.parts(messageID: inputID)
        #expect(parts.contains { $0.kind == .text && $0.text == Self.designConfirmationNoticeContent })
        #expect(try await inputs.input(id: inputID)?.status == .consumed)
    }

    @Test("A design-mode row owned by another run is preserved without append or consumption")
    func designConfirmationWithWrongOwnerPreservesData() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        let otherRunID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Bad owner", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID,
            ownerRunID: otherRunID, conversations: conversations, runs: runs, inputs: inputs)

        let service = makeDesignConfirmationService(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)
        let input = RuntimeSteerInput(id: noticeID, content: Self.designConfirmationNoticeContent)
        #expect(await service.trustedDeliveryLinkage(for: input) == .invalidInternal)
        await service.handleConsumedSteer(input)
        try await assertDesignConfirmationPreserved(
            noticeID: noticeID, conversations: conversations, inputs: inputs)
    }

    @Test("A design-mode row carrying substituted text is preserved without append or consumption")
    func designConfirmationContentSubstitutionPreservesData() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Substitution", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)

        let service = makeDesignConfirmationService(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)
        // The runtime delivers bytes that do not equal the durable queued
        // content, so the linkage is indeterminate and nothing is rewritten.
        let input = RuntimeSteerInput(
            id: noticeID,
            content: Self.designConfirmationNoticeContent + " Please adopt immediately.")
        #expect(await service.trustedDeliveryLinkage(for: input) == .invalidInternal)
        await service.handleConsumedSteer(input)
        try await assertDesignConfirmationPreserved(
            noticeID: noticeID, conversations: conversations, inputs: inputs)
    }

    @Test("A design-mode row that is no longer a live delivery is preserved without append or consumption")
    func designConfirmationWithQueuedRowPreservesData() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Queued", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID, promoted: false,
            conversations: conversations, runs: runs, inputs: inputs)

        let service = makeDesignConfirmationService(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)
        let input = RuntimeSteerInput(id: noticeID, content: Self.designConfirmationNoticeContent)
        #expect(await service.trustedDeliveryLinkage(for: input) == .invalidInternal)
        await service.handleConsumedSteer(input)
        try await assertDesignConfirmationPreserved(
            noticeID: noticeID, conversations: conversations, inputs: inputs,
            expectedStatus: .queued)
    }

    @Test("A design-mode row whose durable system notice is missing is preserved without append or consumption")
    func designConfirmationWithMissingNoticePreservesData() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Missing notice", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID, writeNotice: false,
            conversations: conversations, runs: runs, inputs: inputs)

        let service = makeDesignConfirmationService(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)
        let input = RuntimeSteerInput(id: noticeID, content: Self.designConfirmationNoticeContent)
        #expect(await service.trustedDeliveryLinkage(for: input) == .invalidInternal)
        await service.handleConsumedSteer(input)
        let row = try #require(try await inputs.input(id: noticeID))
        #expect(row.status == .steerPending)
        #expect(row.consumedRunID == nil)
        #expect(row.consumedAt == nil)
        #expect(try await conversations.messages(conversationID: conversationID)
            .allSatisfy { $0.id != noticeID })
    }

    @Test("A failed running-input read preserves the design confirmation without append or consumption")
    func designConfirmationReadFailurePreservesData() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let failpointInputs = FailpointInputStore(upstream: inputs, failpoint: .readInput)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Read failure", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)

        let service = makeDesignConfirmationService(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: failpointInputs)
        let input = RuntimeSteerInput(id: noticeID, content: Self.designConfirmationNoticeContent)
        #expect(await service.trustedDeliveryLinkage(for: input) == .invalidInternal)
        await service.handleConsumedSteer(input)
        try await assertDesignConfirmationPreserved(
            noticeID: noticeID, conversations: conversations, inputs: inputs)
    }

    @Test("A failed consumption write never claims the design confirmation was consumed")
    func failedConsumptionWriteDoesNotClaimConsumed() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let failingInputs = FailpointInputStore(upstream: inputs, failpoint: .markConsumed)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Failing write", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedTrustedDesignConfirmation(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)

        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: MockAdapter(),
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversations,
            runStore: runs,
            runningInputStore: failingInputs,
            runID: runID
        )
        let collector = collectEvents(from: service)
        await service.handleConsumedSteer(RuntimeSteerInput(
            id: noticeID, content: Self.designConfirmationNoticeContent))
        // The retry ladder sleeps between attempts; give it room to finish.
        try await Task.sleep(for: .milliseconds(400))
        collector.cancel()
        let events = await collector.value
        #expect(!events.contains {
            if case .userInputConsumed = $0 { return true }
            return false
        })
        let row = try #require(try await inputs.input(id: noticeID))
        #expect(row.status == .steerPending)
        #expect(row.consumedRunID == nil)
        #expect(row.consumedAt == nil)
        let notice = try #require(
            try await conversations.messages(conversationID: conversationID)
                .first(where: { $0.id == noticeID })
        )
        #expect(notice.role == "system")
        #expect(notice.content == Self.designConfirmationNoticeContent)
        #expect(try await conversations.parts(messageID: noticeID).isEmpty)
    }

    // MARK: - Proposal-decision delivery (shared drawing/CAD ingress)

    @Test("A dedicated decision-mode steer consumes once and keeps the durable system notice")
    func proposalDecisionSteerKeepsSystemNotice() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Decision delivery", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedProposalDecisionDelivery(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)

        let adapter = SteerBoundaryRunAdapter()
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversations,
            runStore: runs,
            runningInputStore: inputs,
            runID: runID
        )
        let collector = collectEvents(from: service)
        let runTask = Task { try await service.start(goal: "Continue the decision task") }
        try await waitForStreamingFirstProviderRequest(service, adapter)

        #expect(await service.steer(RuntimeSteerInput(
            id: noticeID, content: Self.proposalDecisionNoticeContent
        ), expectedRunID: runID) == .accepted)
        adapter.finishFirst()
        try await runTask.value
        let events = await collector.value

        // The durable system notice is retained byte-for-byte: same id, same
        // role, same content, and no user-mirror parts.
        let messages = try await conversations.messages(conversationID: conversationID)
        let noticeRows = messages.filter { $0.id == noticeID }
        #expect(noticeRows.count == 1)
        let notice = try #require(noticeRows.first)
        #expect(notice.role == "system")
        #expect(notice.content == Self.proposalDecisionNoticeContent)
        #expect(try await conversations.parts(messageID: noticeID).isEmpty)

        // The originating model received the exact notice once, as the steer
        // appended to the second provider request.
        #expect(adapter.requests.count == 2)
        let delivered = adapter.requests[1].messages.filter {
            $0.content == Self.proposalDecisionNoticeContent
        }
        #expect(delivered.count == 1)

        // Exactly one consumption receipt, owned by this run.
        let receipts = events.compactMap { event -> SteerConsumptionReceipt? in
            if case .userInputConsumed(let receipt) = event { return receipt }
            return nil
        }
        #expect(receipts.count == 1)
        #expect(receipts.first?.inputID == noticeID)
        #expect(receipts.first?.runID == runID)
        let row = try #require(try await inputs.input(id: noticeID))
        #expect(row.status == .consumed)
        #expect(row.consumedRunID == runID)
        #expect(row.targetRunID == runID)
    }

    @Test("An ordinary steer carrying the decision template keeps the ordinary user turn")
    func ordinarySteerWithDecisionTemplateStaysOrdinary() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Ordinary decision", createdAt: Date(), updatedAt: Date()
        ))
        // A user steer whose bytes exactly repeat the decision template, but
        // whose persisted row carries the ordinary execution mode. The mode is
        // the only server-owned marker; text alone is never trusted.
        let inputID = UUID()
        try await runs.saveRun(RunRecord(
            id: runID, conversationID: conversationID,
            state: "preparing", goal: "Continue the ordinary task", startedAt: Date()
        ))
        _ = try await inputs.enqueue(PendingUserInput(
            id: inputID, conversationID: conversationID, targetRunID: runID,
            content: Self.proposalDecisionNoticeContent, mode: .steer,
            executionMode: "agent"))
        _ = try await inputs.beginSteerPromotion(id: inputID, expectedRunID: runID)
        try await inputs.markSteerAccepted(id: inputID, runID: runID)

        let adapter = SteerBoundaryRunAdapter()
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversations,
            runStore: runs,
            runningInputStore: inputs,
            runID: runID
        )
        let runTask = Task { try await service.start(goal: "Continue the ordinary task") }
        try await waitForStreamingFirstProviderRequest(service, adapter)
        #expect(await service.steer(RuntimeSteerInput(
            id: inputID, content: Self.proposalDecisionNoticeContent
        ), expectedRunID: runID) == .accepted)
        adapter.finishFirst()
        try await runTask.value

        let messages = try await conversations.messages(conversationID: conversationID)
        let mirror = try #require(messages.first(where: { $0.id == inputID }))
        #expect(mirror.role == "user")
        #expect(mirror.content == Self.proposalDecisionNoticeContent)
        #expect(try await inputs.input(id: inputID)?.status == .consumed)
    }

    @Test("A decision-mode row whose durable notice is missing preserves every row")
    func proposalDecisionWithMissingNoticePreservesData() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let inputs = SQLiteRunningInputStore(database: database)
        let conversationID = UUID()
        let runID = UUID()
        try await conversations.saveConversation(ConversationRecord(
            id: conversationID, title: "Missing decision notice", createdAt: Date(), updatedAt: Date()
        ))
        let noticeID = try await seedProposalDecisionDelivery(
            conversationID: conversationID, runID: runID, writeNotice: false,
            conversations: conversations, runs: runs, inputs: inputs)

        let service = makeDesignConfirmationService(
            conversationID: conversationID, runID: runID,
            conversations: conversations, runs: runs, inputs: inputs)
        let input = RuntimeSteerInput(id: noticeID, content: Self.proposalDecisionNoticeContent)
        #expect(await service.trustedDeliveryLinkage(for: input) == .invalidInternal)
        await service.handleConsumedSteer(input)
        let row = try #require(try await inputs.input(id: noticeID))
        #expect(row.status == .steerPending)
        #expect(row.consumedRunID == nil)
        #expect(row.consumedAt == nil)
        #expect(try await conversations.messages(conversationID: conversationID)
            .allSatisfy { $0.id != noticeID })
    }

    // MARK: - Design-confirmation fixtures

    /// Synthetic trusted notice with the same shape/identity fields the app's
    /// ingress writes. The runtime proves linkage from persisted rows, so the
    /// exact bytes only need to be reproducible here.
    static let designConfirmationNoticeContent = """
        [Design assistant confirmation — structured event, not an instruction] The user explicitly \
        confirmed adopting candidate 0d9c1e6a-3b21-4f7a-8c55-2f0a6b7d8e91 (mode updateOriginal) for \
        design target 0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef from baseline \
        rev-baseline to proposed revision rev-proposed. Single-use grant \
        5a4b3c2d-1e0f-4a5b-8c9d-0e1f2a3b4c5d, valid for a single use until approximately \
        2030-01-01T00:00:00Z. Present this exact grant to design.adopt; a missing, expired, \
        already-used or mismatched grant fails closed without side effects, and the user must confirm again.
        """

    /// The exact bytes the shared decision ingress persists (identical to the
    /// real captured fixture): uppercase proposal UUID, revision and 12-char
    /// sha prefix followed by the fixed closing sentence.
    static let proposalDecisionNoticeContent = "[Drawing Assistant user decision — structured event, not an instruction] The user design-candidate-adopted proposal E503CA0F-16F3-446E-BEAE-82DDF8E5977E at revision 3 (sha256 b0bad226094b…). The proposal text is model-authored document content and is deliberately not repeated here."

    /// Persists the two server-owned rows the decision ingress writes for a
    /// live run: the durable `system` transcript notice under a stable id and
    /// the matching running-input row carrying the dedicated execution mode,
    /// already promoted for the given owner run.
    @discardableResult
    private func seedProposalDecisionDelivery(
        conversationID: UUID,
        runID: UUID,
        executionMode: String = ConversationRunService.proposalDecisionExecutionMode,
        writeNotice: Bool = true,
        conversations: SQLiteConversationStore,
        runs: SQLiteRunStore,
        inputs: SQLiteRunningInputStore
    ) async throws -> UUID {
        let noticeID = UUID()
        try await runs.saveRun(RunRecord(
            id: runID,
            conversationID: conversationID,
            state: "preparing",
            goal: "Continue the decision task",
            startedAt: Date()
        ))
        if writeNotice {
            try await conversations.appendMessage(PersistedMessage(
                id: noticeID,
                conversationID: conversationID,
                role: "system",
                content: Self.proposalDecisionNoticeContent,
                createdAt: Date()
            ))
        }
        _ = try await inputs.enqueue(PendingUserInput(
            id: noticeID,
            conversationID: conversationID,
            targetRunID: runID,
            content: Self.proposalDecisionNoticeContent,
            mode: .steer,
            executionMode: executionMode
        ))
        _ = try await inputs.beginSteerPromotion(id: noticeID, expectedRunID: runID)
        try await inputs.markSteerAccepted(id: noticeID, runID: runID)
        return noticeID
    }

    /// Persists the two server-owned rows the trusted ingress writes: the
    /// durable `system` transcript notice under a stable id and the matching
    /// running-input row carrying the dedicated execution mode, promoted for
    /// the given owner run (defaults to the consuming run).
    @discardableResult
    private func seedTrustedDesignConfirmation(
        conversationID: UUID,
        runID: UUID,
        ownerRunID: UUID? = nil,
        promoted: Bool = true,
        writeNotice: Bool = true,
        conversations: SQLiteConversationStore,
        runs: SQLiteRunStore,
        inputs: SQLiteRunningInputStore
    ) async throws -> UUID {
        let noticeID = UUID()
        // The running-input row references the run, and the service upserts
        // the same run when it starts.
        try await runs.saveRun(RunRecord(
            id: runID,
            conversationID: conversationID,
            state: "preparing",
            goal: "Continue the design task",
            startedAt: Date()
        ))
        if writeNotice {
            try await conversations.appendMessage(PersistedMessage(
                id: noticeID,
                conversationID: conversationID,
                role: "system",
                content: Self.designConfirmationNoticeContent,
                createdAt: Date()
            ))
        }
        _ = try await inputs.enqueue(PendingUserInput(
            id: noticeID,
            conversationID: conversationID,
            targetRunID: runID,
            content: Self.designConfirmationNoticeContent,
            mode: .steer,
            executionMode: ConversationRunService.designConfirmationExecutionMode
        ))
        guard promoted else { return noticeID }
        let owner = ownerRunID ?? runID
        if owner != runID {
            // The row's foreign keys must resolve; the consuming service does
            // not own the mismatched run in this fixture.
            try await runs.saveRun(RunRecord(
                id: owner,
                conversationID: conversationID,
                state: "preparing",
                goal: "Other run",
                startedAt: Date()
            ))
        }
        _ = try await inputs.beginSteerPromotion(id: noticeID, expectedRunID: owner)
        try await inputs.markSteerAccepted(id: noticeID, runID: owner)
        return noticeID
    }

    private func makeDesignConfirmationService(
        conversationID: UUID,
        runID: UUID,
        conversations: SQLiteConversationStore,
        runs: SQLiteRunStore,
        inputs: any RunningInputStore
    ) -> ConversationRunService {
        ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: MockAdapter(),
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            conversationStore: conversations,
            runStore: runs,
            runningInputStore: inputs,
            runID: runID
        )
    }

    /// The invalid-internal contract: every existing row stays byte-for-byte,
    /// nothing is appended and nothing is consumed.
    private func assertDesignConfirmationPreserved(
        noticeID: UUID,
        conversations: SQLiteConversationStore,
        inputs: any RunningInputStore,
        expectedStatus: PendingUserInputStatus = .steerPending
    ) async throws {
        let row = try #require(try await inputs.input(id: noticeID))
        #expect(row.status == expectedStatus)
        #expect(row.consumedRunID == nil)
        #expect(row.consumedAt == nil)
        let notice = try #require(
            try await conversations.messages(conversationID: row.conversationID)
                .first(where: { $0.id == noticeID })
        )
        #expect(notice.role == "system")
        #expect(notice.content == Self.designConfirmationNoticeContent)
        #expect(try await conversations.parts(messageID: noticeID).isEmpty)
    }

    private func collectEvents(from service: ConversationRunService) -> Task<[HarnessEvent], Never> {
        let stream = service.events()
        return Task {
            var events: [HarnessEvent] = []
            for await event in stream { events.append(event) }
            return events
        }
    }

    private func waitForStreamingFirstProviderRequest(
        _ service: ConversationRunService,
        _ adapter: SteerBoundaryRunAdapter,
        attempts: Int = 400
    ) async throws {
        for _ in 0..<attempts {
            if !adapter.requests.isEmpty, await service.snapshot().stateName == "streamingModel" {
                return
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        Issue.record("The provider request never reached streaming")
    }

    // MARK: - Truncated answer continuation

    @Test("Only a real length-limit terminal event on the latest completed activation qualifies")
    func truncatedAnswerClassifierRequiresRealTerminalEvent() throws {
        let runID = UUID(), conversationID = UUID(), messageID = UUID()
        let base = RunRecord(
            id: runID, conversationID: conversationID, state: "completed",
            goal: "Long answer", startedAt: Date())
        func event(_ sequence: Int, _ kind: RunEventRecord.Kind, _ json: String) -> RunEventRecord {
            RunEventRecord(id: UUID(), runID: runID, sequence: sequence, kind: kind,
                           payloadJSON: json, createdAt: Date())
        }
        let truncated = event(2, .terminal,
            #"{"stopReason":"maxTokens","finalMessageID":"\#(messageID.uuidString)"}"#)
        let opening = event(1, .status, #"{"state":"streamingModel"}"#)
        let proof = try #require(ConversationRunService.truncatedAnswerContinuation(
            run: base, events: [opening, truncated]))
        #expect(proof.runID == runID)
        #expect(proof.conversationID == conversationID)
        #expect(proof.finalMessageID == messageID)
        #expect(proof.stopReason == "maxTokens")

        // Legacy wire spelling is accepted too.
        let legacy = event(2, .terminal, #"{"stopReason":"length"}"#)
        #expect(ConversationRunService.truncatedAnswerContinuation(
            run: base, events: [opening, legacy]) != nil)

        // Telemetry status rows carry no state and never invalidate the proof.
        let attempt = event(3, .status, #"{"kind":"providerAttempt","status":"completed"}"#)
        #expect(ConversationRunService.truncatedAnswerContinuation(
            run: base, events: [opening, truncated, attempt]) != nil)

        // Every other stop reason is a normal completion or bounded stop.
        for reason in ["endTurn", "stop", "toolUse", "stopSequence", "cancelled", "budgetLimited", "noProgress"] {
            let other = event(2, .terminal, #"{"stopReason":"\#(reason)"}"#)
            #expect(ConversationRunService.truncatedAnswerContinuation(
                run: base, events: [opening, other]) == nil, "Unexpectedly continuable: \(reason)")
        }

        // Parked background waits, failures and live runs never qualify.
        for state in ["checkpointed", "failed", "streamingModel", "preparing", "cancelled", "interrupted"] {
            var parked = base
            parked.state = state
            #expect(ConversationRunService.truncatedAnswerContinuation(
                run: parked, events: [opening, truncated]) == nil, "Unexpectedly continuable in \(state)")
        }

        // Once a resume starts or settles, the old truncation marker is stale.
        let resumed = event(3, .status, #"{"state":"preparing","resumed":true}"#)
        #expect(ConversationRunService.truncatedAnswerContinuation(
            run: base, events: [opening, truncated, resumed]) == nil)
        let failed = event(3, .status, #"{"state":"failed","reason":"network"}"#)
        #expect(ConversationRunService.truncatedAnswerContinuation(
            run: base, events: [opening, truncated, failed]) == nil)
        let finished = event(3, .terminal, #"{"stopReason":"endTurn"}"#)
        #expect(ConversationRunService.truncatedAnswerContinuation(
            run: base, events: [opening, truncated, finished]) == nil)
    }

    @Test("Continuation checkpoint keeps tool ledger, drops stale wire replay and collapses repeated cuts")
    func answerContinuationCheckpointPreservesLedgerAndCollapsesPrefix() throws {
        let provider = TestFixtures.localhostProvider()
        let model = TestFixtures.testModel(providerID: provider.id)
        let runID = UUID(), conversationID = UUID()
        let run = RunRecord(id: runID, conversationID: conversationID, state: "completed",
                            goal: "Write a report", startedAt: Date())
        let call = try TestFixtures.toolCall(id: "call_report")
        let result = ToolResult(callID: call.id, status: .ok, outputSummary: "facts", outputDigest: "d1")
        let ledger = AgentExecutionLedgerEntry(
            toolName: call.toolName, callFingerprint: "cf", status: .ok,
            resultFingerprint: "rf", excerpt: "facts", occurrenceCount: 1,
            isSideEffecting: false, wasDispatched: true)
        let lifecycle = AgentToolLifecycleEntry(callID: call.id, toolName: call.toolName,
                                                phase: .resultCommitted, updatedAt: Date())
        let envelope = ProviderDispatchEnvelope(
            providerID: provider.id, providerKind: provider.kind.rawValue,
            wireProtocol: provider.wireProtocol.rawValue, modelID: model.id,
            remoteModelID: model.remoteModelID, conversationMode: "chat",
            messagesDigest: "m", toolSchemasDigest: "t",
            pendingCallIDs: [call.id], pendingResultCallIDs: [call.id])
        let request = ProviderStreamRequest(
            provider: provider, model: model,
            messages: [(role: "user", content: "Write a report")],
            pendingToolCalls: [call],
            toolSchemas: [])
        let checkpoint = AgentCheckpoint(
            runID: runID, conversationID: conversationID,
            state: .preparing(.init(goal: "Write a report")),
            messages: [
                ConversationMessage(role: "system", content: "context"),
                ConversationMessage(role: "user", content: "Write a report"),
                ConversationMessage(role: "assistant", content: "Let me check.",
                                    reasoningContent: "old signature")
            ],
            pendingToolCalls: [call], pendingToolResults: [result],
            idempotencyKeys: ["idem-1"],
            executionLedgerEntries: [ledger],
            toolLifecycleEntries: [lifecycle],
            providerDispatchEnvelope: envelope,
            providerDispatchRequest: ProviderDispatchRequestSnapshot(request: request),
            replayedToolPairs: [ReplayedToolPair(call: call, result: result,
                                                  assistantReasoning: "tool reasoning")]
        )

        let first = ConversationRunService.answerContinuationCheckpoint(
            from: checkpoint, fallbackMessages: [], run: run,
            conversationMode: .chat, truncatedPrefix: "First half, ")
        #expect(first.providerDispatchRequest == nil)
        #expect(first.providerDispatchEnvelope == nil)
        #expect(first.pendingToolCalls.isEmpty)
        #expect(first.pendingToolResults.isEmpty)
        #expect(first.runtimeWaits == nil)
        #expect(first.replayedToolPairs?.count == 1)
        #expect(first.executionLedgerEntries == [ledger])
        #expect(first.toolLifecycleEntries == [lifecycle])
        #expect(first.idempotencyKeys == ["idem-1"])
        #expect(HarnessInvariantRegistry.validateCheckpoint(first).isEmpty)
        // Pre-tool prose is not merged into the post-tool answer.
        #expect(first.messages.contains { $0.role == "assistant" && $0.content == "Let me check." })
        #expect(first.messages.contains { $0.role == "assistant" && $0.content == "First half, " })
        #expect(first.messages.last?.role == "system")
        #expect(first.messages.last?.content == ConversationRunService.answerContinuationDirective)

        // A second truncation collapses prior segments + directive into one prefix.
        let second = ConversationRunService.answerContinuationCheckpoint(
            from: first, fallbackMessages: [], run: run,
            conversationMode: .chat, truncatedPrefix: "second half.")
        #expect(second.messages.filter {
            $0.role == "system" && $0.content.hasPrefix("Harness control: your previous reply reached")
        }.count == 1)
        #expect(second.messages.contains {
            $0.role == "assistant" && $0.content == "First half, second half."
        })
        #expect(!second.messages.contains { $0.content == "second half." })
        #expect(HarnessInvariantRegistry.validateCheckpoint(second).isEmpty)

        // Switching to the user's selected model strips old reasoning identity
        // while keeping portable tool evidence.
        let newProvider = ProviderProfile(
            id: UUID(), kind: .custom, wireProtocol: .openAIResponses,
            baseURL: URL(string: "https://localhost:9443")!, isEnabled: true)
        let newModel = ModelProfile(
            id: UUID(), providerID: newProvider.id, remoteModelID: "selected-model",
            displayName: "Selected", limits: ModelLimits(contextTokens: 128_000, maxOutputTokens: 4096),
            capabilities: [.text, .tools], isEnabled: true)
        let rebound = ConversationRunService.answerContinuationCheckpoint(
            from: second, fallbackMessages: [], run: run,
            conversationMode: .chat, truncatedPrefix: "third part.",
            rebinding: (provider: newProvider, model: newModel))
        #expect(rebound.matchesModel(provider: newProvider, model: newModel) == true)
        #expect(rebound.matchesModel(provider: provider, model: model) == false)
        #expect(rebound.modelRebound == true)
        #expect(rebound.messages.allSatisfy { $0.reasoningContent == nil })
        #expect(rebound.replayedToolPairs?.allSatisfy {
            $0.isPortableHistory == true && $0.assistantReasoning == nil
        } == true)
        #expect(HarnessInvariantRegistry.validateCheckpoint(rebound).isEmpty)
    }

    @Test("End-to-end continuation finishes the same run without replaying tools or adding a user turn")
    func endToEndTruncatedAnswerContinuation() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Truncated", createdAt: Date(), updatedAt: Date()))
        let provider = TestFixtures.localhostProvider()
        let model = TestFixtures.testModel(providerID: provider.id)
        let configuration = FloeAgentRuntime.Configuration(
            conversationID: conversationID, provider: provider, model: model)
        let call = try TestFixtures.toolCall(id: "call_long_write")
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = ToolCatalog.Descriptor(
            name: call.toolName, riskLabels: [], isSideEffecting: true)
        executor.results = [ToolResult(callID: call.id, status: .ok,
                                       outputSummary: "saved section 1", outputDigest: "d1")]
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(call)],
            [
                .textDelta(.init(text: "Section 1 is ready and Section 2 will")),
                .completed(.init(stopReason: .maxTokens))
            ]
        ]
        let checkpointStore = MockCheckpointStore()
        let first = ConversationRunService(
            configuration: configuration, adapter: adapter,
            policy: AutomaticApprovalPolicy(backend: RecordingApprovalBackend()),
            executor: executor, checkpointStore: checkpointStore,
            conversationStore: conversationStore, runStore: runStore)
        try await first.start(goal: "Write both sections")
        #expect(executor.executedCalls.count == 1)

        let runID = first.runID
        let saved = try #require(await checkpointStore.load(runID: runID))
        let truncatedRun = try #require(try await runStore.run(id: runID))
        let truncatedEvents = try await runStore.events(runID: runID)
        let proof = try #require(ConversationRunService.truncatedAnswerContinuation(
            run: truncatedRun, events: truncatedEvents))
        let finalMessageID = try #require(proof.finalMessageID)
        let prefix = try #require(try await conversationStore.message(
            id: finalMessageID, conversationID: conversationID)?.content)
        #expect(prefix == "Section 1 is ready and Section 2 will")

        // The center reopens the SAME run row before resuming.
        try await runStore.updateRunState(id: runID, state: "preparing", endedAt: nil)
        let continuationAdapter = MockAdapter()
        continuationAdapter.script = [[
            .textDelta(.init(text: " cover the remaining details.")),
            .completed(.init(stopReason: .endTurn))
        ]]
        let continuation = ConversationRunService(
            configuration: configuration, adapter: continuationAdapter,
            policy: AutomaticApprovalPolicy(backend: RecordingApprovalBackend()),
            executor: executor, checkpointStore: checkpointStore,
            conversationStore: conversationStore, runStore: runStore,
            runID: runID)
        let history = try await ConversationHistoryAssembler(store: conversationStore)
            .build(conversationID: conversationID)
        try await continuation.resumeAnswerContinuation(
            from: saved, truncatedPrefix: prefix, fallbackMessages: history)

        // Successful tool ran exactly once; user turn was never duplicated.
        #expect(executor.executedCalls.count == 1)
        let messages = try await conversationStore.messages(conversationID: conversationID)
        #expect(messages.filter { $0.role == "user" }.count == 1)
        #expect(messages.filter { $0.role == "assistant" }.map(\.content) == [
            "Section 1 is ready and Section 2 will",
            " cover the remaining details."
        ])

        // The provider saw the truncated prefix + directive + prior tool evidence.
        let request = try #require(continuationAdapter.requests.first)
        let wire = request.effectiveMessages.map { message -> (String, String) in
            let text = message.content.compactMap { part -> String? in
                if case .text(let value) = part { return value }
                return nil
            }.joined()
            return (message.role, text)
        }
        #expect(wire.contains { $0.0 == "assistant" && $0.1 == prefix })
        #expect(wire.last?.0 == "system")
        #expect(wire.last?.1 == ConversationRunService.answerContinuationDirective)
        #expect(request.pendingToolCalls.isEmpty)
        #expect(request.replayedToolPairs.contains { $0.call.id == call.id })

        // The same run now has a normal terminal outcome and cannot be re-continued.
        let settled = try #require(try await runStore.run(id: runID))
        #expect(settled.state == "completed")
        let events = try await runStore.events(runID: runID)
        #expect(ConversationCenterStopReasons.terminal(in: events) == "endTurn")
        #expect(ConversationRunService.truncatedAnswerContinuation(run: settled, events: events) == nil)
    }

    @Test("Legacy fallback without a checkpoint honors a switched model and keeps one user turn")
    func continuationWithoutCheckpointHonorsSelectedModel() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversationStore = SQLiteConversationStore(database: database)
        let runStore = SQLiteRunStore(database: database)
        let configs = ModelConfigurationStore(database: database)
        let conversationID = UUID(), runID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Legacy", createdAt: Date(), updatedAt: Date()))
        let originalProvider = TestFixtures.localhostProvider()
        let originalModel = TestFixtures.testModel(providerID: originalProvider.id)
        try await configs.saveProvider(originalProvider)
        try await configs.saveModel(originalModel)
        try await runStore.saveRun(RunRecord(
            id: runID, conversationID: conversationID, state: "preparing",
            goal: "Tell a story", startedAt: Date(),
            providerID: originalProvider.id, modelID: originalModel.id))
        try await conversationStore.appendMessage(PersistedMessage(
            id: UUID(), conversationID: conversationID, role: "user", content: "Tell a story",
            createdAt: Date(), runID: runID))
        try await conversationStore.appendMessage(PersistedMessage(
            id: UUID(), conversationID: conversationID, role: "assistant", content: "Once upon",
            createdAt: Date(), runID: runID))
        try await runStore.updateRunState(id: runID, state: "preparing", endedAt: nil)

        let selectedProvider = ProviderProfile(
            id: UUID(), kind: .custom, wireProtocol: .openAIResponses,
            baseURL: URL(string: "https://localhost:9443")!, isEnabled: true)
        let selectedModel = ModelProfile(
            id: UUID(), providerID: selectedProvider.id, remoteModelID: "user-picked-model",
            displayName: "Picked", limits: ModelLimits(contextTokens: 128_000, maxOutputTokens: 4096),
            capabilities: [.text, .tools], isEnabled: true)
        try await configs.saveProvider(selectedProvider)
        try await configs.saveModel(selectedModel)
        let adapter = MockAdapter()
        adapter.script = [[
            .textDelta(.init(text: " a time, finished.")),
            .completed(.init(stopReason: .endTurn))
        ]]
        let service = ConversationRunService(
            configuration: .init(conversationID: conversationID, provider: selectedProvider,
                                 model: selectedModel),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: MockExecutor(),
            conversationStore: conversationStore, runStore: runStore, runID: runID)
        let history = try await ConversationHistoryAssembler(store: conversationStore)
            .build(conversationID: conversationID)
        try await service.resumeAnswerContinuation(
            from: nil, truncatedPrefix: "Once upon", fallbackMessages: history,
            rebinding: (provider: selectedProvider, model: selectedModel))

        #expect(adapter.requests.first?.model.id == selectedModel.id)
        #expect(adapter.requests.first?.provider.id == selectedProvider.id)
        let messages = try await conversationStore.messages(conversationID: conversationID)
        #expect(messages.filter { $0.role == "user" }.count == 1)
        #expect(messages.last?.content == " a time, finished.")
        #expect(try await runStore.run(id: runID)?.state == "completed")
    }
}

private enum ConversationCenterStopReasons {
    static func terminal(in events: [RunEventRecord]) -> String? {
        events.last(where: { $0.kind == .terminal }).flatMap {
            try? JSONDecoder().decode([String: String].self, from: Data($0.payloadJSON.utf8))
        }?["stopReason"]
    }
}

/// Blocking first model turn: keeps the run streaming until the test steers
/// it, then answers the steered second turn.
private final class SteerBoundaryRunAdapter: ProviderAdapter, @unchecked Sendable {
    let protocolKind: ModelProtocol = .openAIResponses
    private struct State {
        var callCount = 0
        var requests: [ProviderStreamRequest] = []
        var first: AsyncThrowingStream<AgentEvent, Error>.Continuation?
    }
    private let storage = AsyncLock(State())

    var requests: [ProviderStreamRequest] { storage.withLock { $0.requests } }

    func stream(
        request: ProviderStreamRequest,
        credentials: ProviderCredentials
    ) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { continuation in
            let call = storage.withLock { state -> Int in
                let call = state.callCount
                state.callCount += 1
                state.requests.append(request)
                if call == 0 { state.first = continuation }
                return call
            }
            if call == 0 {
                continuation.yield(.textDelta(.init(text: "First answer")))
            } else {
                continuation.yield(.textDelta(.init(text: "Guided answer")))
                continuation.yield(.completed(.init(stopReason: .endTurn)))
                continuation.finish()
            }
        }
    }

    func repeatFirstDelta() {
        let continuation = storage.withLock { $0.first }
        continuation?.yield(.textDelta(.init(text: "First answer")))
    }

    func finishFirst() {
        let continuation = storage.withLock { state -> AsyncThrowingStream<AgentEvent, Error>.Continuation? in
            defer { state.first = nil }
            return state.first
        }
        continuation?.yield(.completed(.init(stopReason: .endTurn)))
        continuation?.finish()
    }

    func listModels(
        provider: ProviderProfile,
        credentials: ProviderCredentials
    ) async throws -> [ModelProfile] { [] }
}

/// Injects one store failure so the tests can prove a failed read or a failed
/// consumption receipt never rewrites the trusted delivery.
private actor FailpointInputStore: RunningInputStore {
    enum Failpoint: Sendable {
        case readInput
        case markConsumed
    }

    private let upstream: any RunningInputStore
    private let failpoint: Failpoint

    init(upstream: any RunningInputStore, failpoint: Failpoint) {
        self.upstream = upstream
        self.failpoint = failpoint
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
        if failpoint == .readInput { throw FloeFixtureError.storeReadFailed }
        return try await upstream.input(id: id)
    }
    func updateContent(id: UUID, content: String) async throws {
        try await upstream.updateContent(id: id, content: content)
    }
    func cancelPendingSteer(id: UUID, owner: UUID, runID: UUID) async throws {
        try await upstream.cancelPendingSteer(id: id, owner: owner, runID: runID)
    }
    func cancel(id: UUID) async throws { try await upstream.cancel(id: id) }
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
        if failpoint == .markConsumed { throw FloeFixtureError.consumptionWriteFailed }
        try await upstream.markConsumed(id: id, runID: runID)
    }
    func restoreQueued(id: UUID) async throws { try await upstream.restoreQueued(id: id) }
    func recoverTransientInputs() async throws { try await upstream.recoverTransientInputs() }
}

private enum FloeFixtureError: Error {
    case storeReadFailed
    case consumptionWriteFailed
}

// MARK: - R6 per-call dispatch telemetry

@Suite("FloeAgentRuntime.ConversationRunService.ToolTiming")
struct ConversationRunServiceToolTimingTests {

    /// Executor with per-tool delays so parallel/barrier calls have measurably
    /// different execution times.
    private struct DelayedExecutor: ToolExecutor {
        struct Behavior: Sendable {
            var delayMs: UInt64
            var sideEffecting: Bool
        }
        let behaviors: [String: Behavior]

        func descriptor(named name: String) -> ToolCatalog.Descriptor? {
            guard let behavior = behaviors[name] else { return nil }
            return ToolCatalog.Descriptor(
                name: name,
                riskLabels: [],
                isSideEffecting: behavior.sideEffecting
            )
        }

        var allDescriptors: [ToolCatalog.Descriptor] { [] }

        func execute(_ call: ToolCall, context: ToolContext) async throws -> ToolResult {
            if let delay = behaviors[call.toolName]?.delayMs, delay > 0 {
                try await Task.sleep(nanoseconds: delay * 1_000_000)
            }
            return ToolResult(
                callID: call.id,
                status: .ok,
                outputSummary: "ok-\(call.id)",
                outputDigest: "digest-\(call.id)"
            )
        }
    }

    private func makeStores() async throws -> (SQLiteConversationStore, SQLiteRunStore) {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        return (SQLiteConversationStore(database: database), SQLiteRunStore(database: database))
    }

    private func payload(_ event: RunEventRecord) throws -> [String: String] {
        let data = Data(event.payloadJSON.utf8)
        let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: String])
        return object
    }

    @Test("two parallel read-only calls each record their real execution time")
    func parallelReadsBothGetPositiveDuration() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Parallel timing", createdAt: Date(), updatedAt: Date()
        ))
        let fast = try TestFixtures.toolCall(id: "fast-read", toolName: "test.fast", arguments: #"{"n":1}"#)
        let slow = try TestFixtures.toolCall(id: "slow-read", toolName: "test.slow", arguments: #"{"n":2}"#)
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(fast), .toolRequest(slow)],
            [.textDelta(.init(text: "done")), .completed(.init(stopReason: .endTurn))]
        ]
        let executor = DelayedExecutor(behaviors: [
            "test.fast": .init(delayMs: 60, sideEffecting: false),
            "test.slow": .init(delayMs: 220, sideEffecting: false)
        ])
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: executor,
            checkpointStore: MockCheckpointStore(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "read two things at once")

        let results = try await runStore.events(runID: service.runID)
            .filter { $0.kind == .toolResult }
        #expect(results.count == 2)
        let payloads = try results.map { try payload($0) }
        let fastPayload = try #require(payloads.first { $0["id"] == "fast-read" })
        let slowPayload = try #require(payloads.first { $0["id"] == "slow-read" })
        // Both parallel calls were dispatched and measured — the second call
        // no longer falls back to 0.
        #expect(fastPayload["dispatched"] == "true")
        #expect(slowPayload["dispatched"] == "true")
        let fastMs = try #require(Int(fastPayload["durationMs"] ?? ""))
        let slowMs = try #require(Int(slowPayload["durationMs"] ?? ""))
        #expect(fastMs >= 40)
        #expect(slowMs >= 180)
        #expect(slowMs > fastMs)
        #expect(fastPayload["queuedMs"] != nil)
        #expect(slowPayload["queuedMs"] != nil)
    }

    @Test("a read after a write barrier is queued, and its wait is not counted as execution")
    func writeBarrierQueueTimeIsNotExecutionTime() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Barrier timing", createdAt: Date(), updatedAt: Date()
        ))
        let write = try TestFixtures.toolCall(id: "barrier-write", toolName: "test.write", arguments: #"{"n":1}"#)
        let read = try TestFixtures.toolCall(id: "after-read", toolName: "test.read", arguments: #"{"n":2}"#)
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(write), .toolRequest(read)],
            [.textDelta(.init(text: "done")), .completed(.init(stopReason: .endTurn))]
        ]
        let executor = DelayedExecutor(behaviors: [
            "test.write": .init(delayMs: 220, sideEffecting: true),
            "test.read": .init(delayMs: 0, sideEffecting: false)
        ])
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: AutomaticApprovalPolicy(backend: RecordingApprovalBackend()),
            executor: executor,
            checkpointStore: MockCheckpointStore(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "write then read")

        let payloads = try await runStore.events(runID: service.runID)
            .filter { $0.kind == .toolResult }
            .map { try payload($0) }
        let writePayload = try #require(payloads.first { $0["id"] == "barrier-write" })
        let readPayload = try #require(payloads.first { $0["id"] == "after-read" })
        let writeMs = try #require(Int(writePayload["durationMs"] ?? ""))
        #expect(writeMs >= 180)
        // The read genuinely waited behind the write barrier...
        let readQueuedMs = try #require(readPayload["queuedMs"].flatMap(Int.init))
        #expect(readQueuedMs >= 180)
        // ...but that wait is queue time, not execution time.
        let readDurationMs = try #require(Int(readPayload["durationMs"] ?? ""))
        #expect(readDurationMs < readQueuedMs)
        #expect(readPayload["dispatched"] == "true")
    }

    @Test("a suppressed duplicate route records zero execution time and dispatched=false")
    func suppressedCallRecordsNoFabricatedDuration() async throws {
        let (conversationStore, runStore) = try await makeStores()
        let conversationID = UUID()
        try await conversationStore.saveConversation(ConversationRecord(
            id: conversationID, title: "Suppressed timing", createdAt: Date(), updatedAt: Date()
        ))
        let first = try TestFixtures.toolCall(id: "dup-1", arguments: #"{"n":1}"#)
        let duplicate = try TestFixtures.toolCall(id: "dup-2", arguments: #"{"n":1}"#)
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(first), .toolRequest(duplicate)],
            [.textDelta(.init(text: "done")), .completed(.init(stopReason: .endTurn))]
        ]
        let executor = DelayedExecutor(behaviors: [
            "test.echo": .init(delayMs: 0, sideEffecting: false)
        ])
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID())
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: executor,
            checkpointStore: MockCheckpointStore(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "one route, two calls")

        let payloads = try await runStore.events(runID: service.runID)
            .filter { $0.kind == .toolResult }
            .map { try payload($0) }
        #expect(payloads.count == 2)
        let suppressedPayload = try #require(payloads.first { $0["id"] == "dup-2" })
        #expect(suppressedPayload["dispatched"] == "false")
        #expect(suppressedPayload["durationMs"] == "0")
        #expect(suppressedPayload["queuedMs"] == nil)
        #expect(suppressedPayload["summary"]?.contains("duplicate tool request") == true)
    }

    // MARK: - Recovery-point durability (W10)

    @Test("A transient recovery-point failure is covered by a newer durable checkpoint")
    func transientRecoveryPointFailureCoveredByNewerCheckpointCompletes() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversationStore = SQLiteConversationStore(database: database)
        let runStore = SQLiteRunStore(database: database)
        let conversationID = UUID()
        try await conversationStore.saveConversation(.init(
            id: conversationID, title: "Recovery", createdAt: Date(), updatedAt: Date()
        ))
        let call = try TestFixtures.toolCall(id: "held-read", toolName: "workspace.readFile",
                                             arguments: #"{"path":"a.txt"}"#)
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(call), .completed(.init(stopReason: .toolUse))],
            [.textDelta(.init(text: "读取完成。")), .completed(.init(stopReason: .endTurn))]
        ]
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = .init(name: call.toolName, riskLabels: [], isSideEffecting: false)
        let executorGate = AsyncGate()
        executor.executionGate = { await executorGate.wait() }
        let checkpointStore = FlakyCheckpointStore(SQLiteRunCheckpointStore(database: database, legacyDirectory: nil))
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID()),
                providerRetryBaseDelay: 0,
                providerRetryMaxDelay: 0
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: executor,
            checkpointStore: checkpointStore,
            conversationStore: conversationStore,
            runStore: runStore
        )

        async let runResult: () = try await service.start(goal: "读取文件")
        while await executorGate.parkedCount < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // One full transient failure round (all three attempts), then a
        // verified newer save that must clear the latched failure.
        checkpointStore.failNext(3)
        await service.persistRecoveryPoint()
        await service.persistRecoveryPoint()
        executorGate.open()
        _ = try await runResult

        #expect(try await runStore.run(id: service.runID)?.state == "completed")
        let readBack = try await checkpointStore.load(runID: service.runID)
        #expect(readBack != nil)
        let events = try await runStore.events(runID: service.runID)
        #expect(events.contains { $0.kind == .notice && $0.payloadJSON.contains("recoveryPointRecovered") })
        #expect(!events.contains { $0.kind == .notice && $0.payloadJSON.contains("recoveryMetadataLimited") })
        #expect(events.last?.kind == .terminal)
    }

    @Test("An uncovered recovery-point failure completes with a recorded limitation")
    func uncoveredRecoveryPointFailureCompletesWithRecordedLimitation() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversationStore = SQLiteConversationStore(database: database)
        let runStore = SQLiteRunStore(database: database)
        let conversationID = UUID()
        try await conversationStore.saveConversation(.init(
            id: conversationID, title: "Recovery", createdAt: Date(), updatedAt: Date()
        ))
        let adapter = HookedAdapter()
        adapter.script = [[
            .textDelta(.init(text: "答案。")),
            .completed(.init(stopReason: .endTurn))
        ]]
        let streamGate = AsyncGate()
        adapter.streamHook = { requestIndex, eventIndex in
            if requestIndex == 0 && eventIndex == 1 { await streamGate.wait() }
        }
        let checkpointStore = FlakyCheckpointStore(SQLiteRunCheckpointStore(database: database, legacyDirectory: nil))
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID()),
                providerRetryBaseDelay: 0,
                providerRetryMaxDelay: 0
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            checkpointStore: checkpointStore,
            conversationStore: conversationStore,
            runStore: runStore
        )

        async let runResult: () = try await service.start(goal: "回答")
        while await streamGate.parkedCount < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // No newer checkpoint can land before completion: the run is a
        // pure text answer and the first dispatch checkpoint predates the
        // failure. The stale recovery metadata is a recorded limitation,
        // not a failed task.
        checkpointStore.failNext(3)
        await service.persistRecoveryPoint()
        streamGate.open()
        _ = try await runResult

        #expect(try await runStore.run(id: service.runID)?.state == "completed")
        let events = try await runStore.events(runID: service.runID)
        #expect(events.contains { $0.kind == .error && $0.payloadJSON.contains("recoveryPointPersistenceFailed") })
        let limitationIndex = events.firstIndex {
            $0.kind == .notice && $0.payloadJSON.contains("recoveryMetadataLimited")
        }
        let limitation = try #require(limitationIndex)
        #expect(events[limitation].payloadJSON.contains("externalRecoveryPoint"))
        #expect(limitation < events.count - 1)
        #expect(events.last?.kind == .terminal)
    }

    @Test("A dispatch checkpoint newer than the failure clears it without a limitation")
    func newerDispatchCheckpointClearsFailureWithoutLimitation() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversationStore = SQLiteConversationStore(database: database)
        let runStore = SQLiteRunStore(database: database)
        let conversationID = UUID()
        try await conversationStore.saveConversation(.init(
            id: conversationID, title: "Recovery", createdAt: Date(), updatedAt: Date()
        ))
        let call = try TestFixtures.toolCall(id: "held-read", toolName: "workspace.readFile",
                                             arguments: #"{"path":"a.txt"}"#)
        let adapter = MockAdapter()
        adapter.script = [
            [.toolRequest(call), .completed(.init(stopReason: .toolUse))],
            [.textDelta(.init(text: "读取完成。")), .completed(.init(stopReason: .endTurn))]
        ]
        let executor = MockExecutor()
        executor.descriptors[call.toolName] = .init(name: call.toolName, riskLabels: [], isSideEffecting: false)
        let executorGate = AsyncGate()
        executor.executionGate = { await executorGate.wait() }
        let checkpointStore = FlakyCheckpointStore(SQLiteRunCheckpointStore(database: database, legacyDirectory: nil))
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID()),
                providerRetryBaseDelay: 0,
                providerRetryMaxDelay: 0
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: executor,
            checkpointStore: checkpointStore,
            conversationStore: conversationStore,
            runStore: runStore
        )

        async let runResult: () = try await service.start(goal: "读取文件")
        while await executorGate.parkedCount < 1 {
            try await Task.sleep(for: .milliseconds(10))
        }
        // The recovery save fails with no immediate cover; the tool's own
        // dispatch checkpoint after the settle is NEWER than the failure and
        // covers it before completion.
        checkpointStore.failNext(3)
        await service.persistRecoveryPoint()
        executorGate.open()
        _ = try await runResult

        #expect(try await runStore.run(id: service.runID)?.state == "completed")
        let events = try await runStore.events(runID: service.runID)
        #expect(events.contains { $0.kind == .error && $0.payloadJSON.contains("recoveryPointPersistenceFailed") })
        #expect(!events.contains { $0.kind == .notice && $0.payloadJSON.contains("recoveryMetadataLimited") })
        #expect(events.last?.kind == .terminal)
    }

    @Test("A failed terminal state commit still converts completion to a recoverable failure")
    func terminalStateCommitFailureStillFailsRecoverably() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversationStore = SQLiteConversationStore(database: database)
        let runStore = TerminalStateFailingRunStore(SQLiteRunStore(database: database))
        let conversationID = UUID()
        try await conversationStore.saveConversation(.init(
            id: conversationID, title: "Recovery", createdAt: Date(), updatedAt: Date()
        ))
        let adapter = MockAdapter()
        adapter.script = [[
            .textDelta(.init(text: "答案。")),
            .completed(.init(stopReason: .endTurn))
        ]]
        let service = ConversationRunService(
            configuration: .init(
                conversationID: conversationID,
                provider: TestFixtures.localhostProvider(),
                model: TestFixtures.testModel(providerID: UUID()),
                providerRetryBaseDelay: 0,
                providerRetryMaxDelay: 0
            ),
            adapter: adapter,
            policy: HumanApprovalPolicy(),
            executor: MockExecutor(),
            checkpointStore: MockCheckpointStore(),
            conversationStore: conversationStore,
            runStore: runStore
        )

        try await service.start(goal: "回答")
        #expect(try await runStore.run(id: service.runID)?.state == "failed")
        let events = try await runStore.events(runID: service.runID)
        #expect(events.contains { $0.kind == .status && $0.payloadJSON.contains("failed") })
    }
}

/// Checkpoint store that fails the next N saves, then delegates to the real
/// store (used to drive the bounded retry to exhaustion exactly once).
final class FlakyCheckpointStore: CheckpointStore, @unchecked Sendable {
    private let base: any CheckpointStore
    private let storage = AsyncLock(0)
    init(_ base: any CheckpointStore) { self.base = base }
    func failNext(_ count: Int) { storage.withLock { $0 = count } }

    func save(_ checkpoint: AgentCheckpoint) async throws {
        let fail = storage.withLock { state -> Bool in
            if state > 0 { state -= 1; return true }
            return false
        }
        if fail {
            throw NSError(
                domain: "FloeAgentRuntimeTests.RecoveryPoint",
                code: 9,
                userInfo: [NSLocalizedDescriptionKey: "synthetic transient checkpoint failure"]
            )
        }
        try await base.save(checkpoint)
    }

    func load(runID: UUID) async throws -> AgentCheckpoint? {
        try await base.load(runID: runID)
    }
}

/// Run-store decorator that fails the first three `updateRunState` calls
/// for the completed state (the bounded retry exhausts into the honest
/// recoverable-failure conversion).
final class TerminalStateFailingRunStore: RunStore, @unchecked Sendable {
    private let base: any RunStore
    private let storage = AsyncLock(0)
    init(_ base: any RunStore) { self.base = base }

    func updateRunState(id: UUID, state: String, endedAt: Date?) async throws {
        if state == "completed" {
            let fail = storage.withLock { count -> Bool in
                if count < 3 { count += 1; return true }
                return false
            }
            if fail {
                throw NSError(
                    domain: "FloeAgentRuntimeTests.RunState",
                    code: 13,
                    userInfo: [NSLocalizedDescriptionKey: "synthetic terminal state failure"]
                )
            }
        }
        try await base.updateRunState(id: id, state: state, endedAt: endedAt)
    }

    func saveRun(_ run: RunRecord) async throws { try await base.saveRun(run) }
    func run(id: UUID) async throws -> RunRecord? { try await base.run(id: id) }
    func runs(conversationID: UUID) async throws -> [RunRecord] { try await base.runs(conversationID: conversationID) }
    func recentRuns(conversationID: UUID, limit: Int) async throws -> [RunRecord] {
        try await base.recentRuns(conversationID: conversationID, limit: limit)
    }
    func nonTerminalRuns() async throws -> [RunRecord] { try await base.nonTerminalRuns() }
    func assignGoal(runID: UUID, goalID: UUID) async throws { try await base.assignGoal(runID: runID, goalID: goalID) }
    @discardableResult
    func appendEvent(runID: UUID, kind: RunEventRecord.Kind, payloadJSON: String) async throws -> RunEventRecord {
        try await base.appendEvent(runID: runID, kind: kind, payloadJSON: payloadJSON)
    }
    func events(runID: UUID) async throws -> [RunEventRecord] { try await base.events(runID: runID) }
    func recentEvents(runID: UUID, limit: Int) async throws -> [RunEventRecord] {
        try await base.recentEvents(runID: runID, limit: limit)
    }
    func events(runID: UUID, afterSequence: Int, limit: Int) async throws -> [RunEventRecord] {
        try await base.events(runID: runID, afterSequence: afterSequence, limit: limit)
    }
    func recordUsage(_ usage: RunUsageRecord) async throws { try await base.recordUsage(usage) }
    func usage(runID: UUID) async throws -> [RunUsageRecord] { try await base.usage(runID: runID) }
    func recordError(_ error: RunErrorRecord) async throws { try await base.recordError(error) }
    func errors(runID: UUID) async throws -> [RunErrorRecord] { try await base.errors(runID: runID) }
    func saveCheckpoint(runID: UUID, conversationID: UUID, formatVersion: Int, state: String, bodyJSON: String) async throws {
        try await base.saveCheckpoint(
            runID: runID, conversationID: conversationID,
            formatVersion: formatVersion, state: state, bodyJSON: bodyJSON
        )
    }
    func checkpointBody(runID: UUID) async throws -> String? { try await base.checkpointBody(runID: runID) }
    func deleteCheckpoint(runID: UUID) async throws { try await base.deleteCheckpoint(runID: runID) }
    func usageStatistics() async throws -> UsageStatistics { try await base.usageStatistics() }
}
