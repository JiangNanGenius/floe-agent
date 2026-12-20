import Foundation
import FloeModels
import FloeTools

public enum HarnessState: String, Sendable, Codable, Hashable {
    case idle
    case preparing
    case streaming
    case waitingApproval
    case waitingUser
    case executingTool
    case compacting
    case paused
    case interrupted
    case verifying
    case completed
    case cancelled
    case failed
}

/// Product-facing progress phase. These phases describe where a run is
/// waiting, rather than merely echoing the last state transition, so a
/// stalled cloud request can explain how it may be recovered.
public enum AgentLivenessPhase: String, Sendable, Codable, Hashable {
    case preparing
    case waitingForFirstEvent
    case streaming
    case preparingToolCall
    case resolvingTool
    case waitingApproval
    case executingTool
    case waitingTool
    case persisting
    case retrying
    case compacting
    case verifying
    case waitingForRecovery
    case completed
    case failed
}

public struct AgentLivenessSnapshot: Sendable, Codable, Hashable {
    public var phase: AgentLivenessPhase
    public var message: String
    public var attempt: Int
    public var retryCount: Int
    public var lastProgressAt: Date
    public var isRecoverable: Bool

    public var isReconnecting: Bool {
        phase == .retrying || (phase == .waitingForFirstEvent && retryCount > 0)
    }

    public init(
        phase: AgentLivenessPhase,
        message: String,
        attempt: Int = 0,
        retryCount: Int = 0,
        lastProgressAt: Date = Date(),
        isRecoverable: Bool = false
    ) {
        self.phase = phase
        self.message = message
        self.attempt = attempt
        self.retryCount = retryCount
        self.lastProgressAt = lastProgressAt
        self.isRecoverable = isRecoverable
    }
}

public enum ProviderAttemptStatus: String, Sendable, Codable, Hashable {
    case started
    case firstEvent
    case streaming
    case retryScheduled
    case completed
    case failed
    case exhausted
}

/// Secret-free diagnostics for one cloud-provider request attempt.
public struct ProviderAttemptSnapshot: Sendable, Codable, Hashable {
    public var attempt: Int
    public var maxAttempts: Int
    public var status: ProviderAttemptStatus
    public var reason: String?
    public var errorKind: String?
    public var httpStatus: Int?
    public var startedAt: Date
    public var lastProgressAt: Date
    public var nextRetryAt: Date?

    public init(
        attempt: Int,
        maxAttempts: Int,
        status: ProviderAttemptStatus,
        reason: String? = nil,
        errorKind: String? = nil,
        httpStatus: Int? = nil,
        startedAt: Date = Date(),
        lastProgressAt: Date = Date(),
        nextRetryAt: Date? = nil
    ) {
        self.attempt = attempt
        self.maxAttempts = max(1, maxAttempts)
        self.status = status
        self.reason = reason
        self.errorKind = errorKind
        self.httpStatus = httpStatus
        self.startedAt = startedAt
        self.lastProgressAt = lastProgressAt
        self.nextRetryAt = nextRetryAt
    }
}

public struct TextDelta: Sendable, Codable, Hashable {
    public var text: String
    public var blockID: String?

    public init(text: String, blockID: String? = nil) {
        self.text = text
        self.blockID = blockID
    }
}

public enum ToolLifecycleEvent: Sendable, Codable, Hashable {
    case requested(ToolCall)
    case started(ToolCall)
    /// The executor returned for this call. This transient, output-free hint
    /// lets the UI stop showing execution while settlement is in progress.
    /// The later finished result remains authoritative and may differ.
    case executionFinished(callID: String, status: ToolResult.Status, emittedUptimeNanoseconds: UInt64? = nil)
    case finished(ToolResult)
}

public struct ApprovalRequestSnapshot: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var toolCall: ToolCall
    public var reason: String
    public var requestedAt: Date

    public init(
        id: UUID = UUID(),
        toolCall: ToolCall,
        reason: String,
        requestedAt: Date = Date()
    ) {
        self.id = id
        self.toolCall = toolCall
        self.reason = reason
        self.requestedAt = requestedAt
    }
}

public struct ApprovalReviewSnapshot: Sendable, Codable, Hashable {
    /// Provider tool-call identity. Optional keeps snapshots produced by an
    /// older checkpoint/runtime decodable while letting the UI attach the
    /// review outcome to the exact tool step instead of a global footer.
    public var callID: String?
    public var toolName: String
    public var isEvaluating: Bool
    /// A short policy outcome suitable for the UI. This is deliberately not
    /// model reasoning and must never contain chain-of-thought text.
    public var outcomeSummary: String?

    public init(
        callID: String? = nil,
        toolName: String,
        isEvaluating: Bool,
        outcomeSummary: String? = nil
    ) {
        self.callID = callID
        self.toolName = toolName
        self.isEvaluating = isEvaluating
        self.outcomeSummary = outcomeSummary
    }
}

public struct UsageSnapshot: Sendable, Codable, Hashable {
    public var inputTokens: Int
    public var outputTokens: Int
    public var modelCalls: Int
    public var cacheReadTokens: Int?
    public var cacheWriteTokens: Int?
    public var reasoningTokens: Int?
    public var totalDurationMs: Int?
    public var timeToFirstTokenMs: Int?
    public var tokensPerSecond: Double?
    public var costEstimate: Decimal?

    public init(
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        modelCalls: Int = 0,
        cacheReadTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        totalDurationMs: Int? = nil,
        timeToFirstTokenMs: Int? = nil,
        tokensPerSecond: Double? = nil,
        costEstimate: Decimal? = nil
    ) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.modelCalls = modelCalls
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.totalDurationMs = totalDurationMs
        self.timeToFirstTokenMs = timeToFirstTokenMs
        self.tokensPerSecond = tokensPerSecond
        self.costEstimate = costEstimate
    }
}

public struct ChildRunSnapshot: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var parentRunID: UUID
    public var taskSummary: String
    public var state: HarnessState
    public var iterationCount: Int

    public init(
        id: UUID,
        parentRunID: UUID,
        taskSummary: String,
        state: HarnessState,
        iterationCount: Int = 0
    ) {
        self.id = id
        self.parentRunID = parentRunID
        self.taskSummary = taskSummary
        self.state = state
        self.iterationCount = iterationCount
    }
}

public struct PlanSnapshot: Sendable, Codable, Hashable {
    public var id: UUID
    public var revision: Int
    public var status: PlanStatus

    public init(id: UUID, revision: Int, status: PlanStatus) {
        self.id = id
        self.revision = revision
        self.status = status
    }
}

public struct GoalSnapshot: Sendable, Codable, Hashable {
    public var id: UUID
    public var status: GoalStatus
    public var completedSteps: Int
    public var totalSteps: Int

    public init(id: UUID, status: GoalStatus, completedSteps: Int, totalSteps: Int) {
        self.id = id
        self.status = status
        self.completedSteps = completedSteps
        self.totalSteps = totalSteps
    }
}

public struct ContextCompactionRecord: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var sourceMessageIDs: [UUID]
    public var sourceDigest: String
    public var beforeEstimatedTokens: Int
    public var afterEstimatedTokens: Int
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        sourceMessageIDs: [UUID],
        sourceDigest: String,
        beforeEstimatedTokens: Int,
        afterEstimatedTokens: Int,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.sourceMessageIDs = sourceMessageIDs
        self.sourceDigest = sourceDigest
        self.beforeEstimatedTokens = beforeEstimatedTokens
        self.afterEstimatedTokens = afterEstimatedTokens
        self.createdAt = createdAt
    }
}

public enum HarnessTerminal: Sendable, Codable, Hashable {
    case completed
    case paused(reason: String)
    case interrupted(reason: String)
    case blocked(reason: String)
    case cancelled
    case failed(message: String, recoverable: Bool)
}

/// Push-only normalized event stream consumed by the UI and persistence
/// projection. It replaces polling snapshots without exposing provider wire
/// events to consumers.
public enum HarnessEvent: Sendable, Codable, Hashable {
    case stateChanged(HarnessState)
    case livenessChanged(AgentLivenessSnapshot)
    case providerAttemptChanged(ProviderAttemptSnapshot)
    case answerDelta(TextDelta)
    case reasoningDelta(TextDelta)
    case toolLifecycle(ToolLifecycleEvent)
    /// Native-only bounded cumulative observations. Not a provider event.
    case nativeToolDiagnostic(callID: String, observations: [TaskDiagnosticProgress])
    case approvalReviewChanged(ApprovalReviewSnapshot)
    case approvalRequested(ApprovalRequestSnapshot)
    case contextCompacted(ContextCompactionRecord)
    case planChanged(PlanSnapshot)
    case goalChanged(GoalSnapshot)
    case childRunChanged(ChildRunSnapshot)
    case userInputConsumed(SteerConsumptionReceipt)
    case usageChanged(UsageSnapshot)
    case terminal(HarnessTerminal)
    /// A human approval decision reached its durable record (checkpoint/grant
    /// for allow, audit/result for deny). UI retires the approval card here.
    case approvalResolved(callID: String)
}

/// Thread-safe multicast AsyncStream channel. Each subscriber gets a bounded
/// newest-value buffer so a background UI cannot grow memory without bound.
public final class HarnessEventChannel: @unchecked Sendable {
    private let lock = NSLock()
    private var continuations: [UUID: AsyncStream<HarnessEvent>.Continuation] = [:]
    private var isFinished = false
    private let bufferLimit: Int

    public init(bufferLimit: Int = 512) {
        self.bufferLimit = max(1, bufferLimit)
    }

    public func stream() -> AsyncStream<HarnessEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingNewest(bufferLimit)) { continuation in
            lock.lock()
            if isFinished {
                lock.unlock()
                continuation.finish()
                return
            }
            continuations[id] = continuation
            lock.unlock()
            continuation.onTermination = { [weak self] _ in
                self?.remove(id)
            }
        }
    }

    public func yield(_ event: HarnessEvent) {
        lock.lock()
        let active = Array(continuations.values)
        let finished = isFinished
        lock.unlock()
        guard !finished else { return }
        active.forEach { $0.yield(event) }
    }

    public func finish() {
        lock.lock()
        guard !isFinished else {
            lock.unlock()
            return
        }
        isFinished = true
        let active = Array(continuations.values)
        continuations.removeAll()
        lock.unlock()
        active.forEach { $0.finish() }
    }

    private func remove(_ id: UUID) {
        lock.lock()
        continuations[id] = nil
        lock.unlock()
    }
}

public struct HarnessBudgets: Sendable, Codable, Hashable {
    public var maxParentIterations: Int
    public var maxChildIterations: Int
    public var maxTotalIterations: Int
    public var maxConcurrentChildren: Int

    public init(
        maxParentIterations: Int = Int.max / 4,
        maxChildIterations: Int = Int.max / 4,
        maxTotalIterations: Int = Int.max / 2,
        maxConcurrentChildren: Int = 4
    ) {
        self.maxParentIterations = max(1, maxParentIterations)
        self.maxChildIterations = max(1, maxChildIterations)
        self.maxTotalIterations = max(1, maxTotalIterations)
        self.maxConcurrentChildren = min(4, max(0, maxConcurrentChildren))
    }
}

public enum HarnessBudgetError: Error, Sendable, Codable, Hashable, LocalizedError {
    case parentIterationLimit
    case childIterationLimit(UUID)
    case totalIterationLimit
    case childConcurrencyLimit
    case unknownParent
    case unknownChild(UUID)
    case grandchildrenNotSupported

    public var errorDescription: String? {
        switch self {
        case .parentIterationLimit: "Parent iteration budget exhausted"
        case .childIterationLimit: "Child iteration budget exhausted"
        case .totalIterationLimit: "Activation iteration budget exhausted"
        case .childConcurrencyLimit: "Concurrent child run limit reached"
        case .unknownParent: "Child runs must be created by the root run"
        case .unknownChild: "Unknown child run"
        case .grandchildrenNotSupported: "Child runs cannot create grandchildren"
        }
    }
}

/// Actor owning the activation-wide budget. Reservation happens before a
/// model/tool iteration, so concurrency cannot oversubscribe the limit.
public actor HarnessBudgetLedger {
    public let rootRunID: UUID
    public let budgets: HarnessBudgets

    private struct ChildSlotWaiter: Sendable {
        var waiterID: UUID
        var childID: UUID
        var continuation: CheckedContinuation<Void, Error>
    }

    private var parentIterations = 0
    private var totalIterations = 0
    private var activeChildren: Set<UUID> = []
    private var childIterations: [UUID: Int] = [:]
    /// FIFO waiters for a momentarily full child-concurrency cap. Dynamic
    /// balancing keeps at most `maxConcurrentChildren` children executing
    /// while letting an independent batch queue for the next free slot
    /// instead of failing spuriously.
    private var slotWaiters: [ChildSlotWaiter] = []

    public init(rootRunID: UUID, budgets: HarnessBudgets = HarnessBudgets()) {
        self.rootRunID = rootRunID
        self.budgets = budgets
    }

    public func reserveParentIteration() throws {
        guard parentIterations < budgets.maxParentIterations else {
            throw HarnessBudgetError.parentIterationLimit
        }
        try reserveTotal()
        parentIterations += 1
    }

    public func startChild(id: UUID, requestedByRunID: UUID) throws {
        guard requestedByRunID == rootRunID else {
            if childIterations[requestedByRunID] != nil {
                throw HarnessBudgetError.grandchildrenNotSupported
            }
            throw HarnessBudgetError.unknownParent
        }
        guard activeChildren.count < budgets.maxConcurrentChildren else {
            throw HarnessBudgetError.childConcurrencyLimit
        }
        activeChildren.insert(id)
        childIterations[id] = 0
    }

    /// Acquires a child slot immediately when one is free, or waits in FIFO
    /// order for a running sibling to finish. The concurrency ceiling is never
    /// exceeded; cancellation removes the waiter without consuming a slot.
    public func acquireChildSlot(id: UUID, requestedByRunID: UUID) async throws {
        guard requestedByRunID == rootRunID else {
            try startChild(id: id, requestedByRunID: requestedByRunID)
            return
        }
        guard budgets.maxConcurrentChildren > 0 else {
            throw HarnessBudgetError.childConcurrencyLimit
        }
        if activeChildren.count < budgets.maxConcurrentChildren {
            try startChild(id: id, requestedByRunID: requestedByRunID)
            return
        }
        try Task.checkCancellation()
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if !Task.isCancelled, activeChildren.count < budgets.maxConcurrentChildren {
                    do {
                        try startChild(id: id, requestedByRunID: requestedByRunID)
                        continuation.resume()
                    } catch {
                        continuation.resume(throwing: error)
                    }
                } else if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    slotWaiters.append(ChildSlotWaiter(
                        waiterID: waiterID,
                        childID: id,
                        continuation: continuation
                    ))
                }
            }
        } onCancel: {
            Task { await self.cancelSlotWaiter(waiterID) }
        }
    }

    private func cancelSlotWaiter(_ waiterID: UUID) {
        guard let index = slotWaiters.firstIndex(where: { $0.waiterID == waiterID }) else { return }
        let waiter = slotWaiters.remove(at: index)
        waiter.continuation.resume(throwing: CancellationError())
    }

    /// Removes any queued slot waiter for `childID` without affecting active
    /// children. Used when a deferred delegation is coalesced or abandoned
    /// before its first iteration.
    public func cancelQueuedChildSlot(id: UUID) {
        let matching = slotWaiters.filter { $0.childID == id }
        slotWaiters.removeAll { $0.childID == id }
        for waiter in matching {
            waiter.continuation.resume(throwing: CancellationError())
        }
    }

    private func drainSlotWaiters() {
        while !slotWaiters.isEmpty, activeChildren.count < budgets.maxConcurrentChildren {
            let next = slotWaiters.removeFirst()
            do {
                try startChild(id: next.childID, requestedByRunID: rootRunID)
                next.continuation.resume()
            } catch {
                next.continuation.resume(throwing: error)
            }
        }
    }

    public func reserveChildIteration(id: UUID) throws {
        guard activeChildren.contains(id), let count = childIterations[id] else {
            throw HarnessBudgetError.unknownChild(id)
        }
        guard count < budgets.maxChildIterations else {
            throw HarnessBudgetError.childIterationLimit(id)
        }
        try reserveTotal()
        childIterations[id] = count + 1
    }

    public func finishChild(id: UUID) {
        activeChildren.remove(id)
        drainSlotWaiters()
    }

    /// Best-effort read of one child's remaining iteration allowance. The
    /// subagent runner uses it to reserve a wrap-up slot; an unknown child
    /// reads 0, never an invented value.
    public func childRemainingIterations(id: UUID) -> Int {
        guard activeChildren.contains(id), let count = childIterations[id] else { return 0 }
        return max(0, budgets.maxChildIterations - count)
    }

    public func snapshot() -> (parent: Int, total: Int, activeChildren: Int) {
        (parentIterations, totalIterations, activeChildren.count)
    }

    /// Restores durable counters before a resumed activation makes another
    /// provider call. Values are clamped so a malformed checkpoint cannot
    /// manufacture additional budget or move counters backwards.
    public func restore(parent: Int, total: Int) {
        parentIterations = min(budgets.maxParentIterations, max(parentIterations, parent))
        totalIterations = min(budgets.maxTotalIterations, max(totalIterations, total))
    }

    private func reserveTotal() throws {
        guard totalIterations < budgets.maxTotalIterations else {
            throw HarnessBudgetError.totalIterationLimit
        }
        totalIterations += 1
    }
}

/// Core harness coordination surface. Provider/tool orchestration can emit
/// into this object while UI and persistence independently subscribe.
public actor FloeHarness {
    public let runID: UUID
    public let conversationID: UUID
    public let mode: ConversationMode
    public let budgetLedger: HarnessBudgetLedger

    private nonisolated let eventChannel: HarnessEventChannel
    public private(set) var state: HarnessState = .idle

    public init(
        runID: UUID = UUID(),
        conversationID: UUID,
        mode: ConversationMode,
        budgets: HarnessBudgets = HarnessBudgets(),
        eventChannel: HarnessEventChannel = HarnessEventChannel()
    ) {
        self.runID = runID
        self.conversationID = conversationID
        self.mode = mode
        self.budgetLedger = HarnessBudgetLedger(rootRunID: runID, budgets: budgets)
        self.eventChannel = eventChannel
    }

    public nonisolated func events() -> AsyncStream<HarnessEvent> {
        eventChannel.stream()
    }

    public func transition(to state: HarnessState) {
        self.state = state
        eventChannel.yield(.stateChanged(state))
    }

    public func emit(_ event: HarnessEvent) {
        eventChannel.yield(event)
    }

    public func terminate(_ terminal: HarnessTerminal) {
        eventChannel.yield(.terminal(terminal))
        eventChannel.finish()
    }
}

/// Adapter allowing the existing single-run runtime to publish the Harness
/// push contract while migration to `FloeHarness` happens incrementally.
public final class AgentRuntimeHarnessBridge: AgentEventSink, @unchecked Sendable {
    private let channel: HarnessEventChannel

    public init(channel: HarnessEventChannel = HarnessEventChannel()) {
        self.channel = channel
    }

    public func events() -> AsyncStream<HarnessEvent> {
        channel.stream()
    }

    public func agentRuntime(_ runtime: FloeAgentRuntime, didTransitionTo state: AgentState) async {
        channel.yield(.stateChanged(Self.harnessState(for: state)))
        switch state {
        case .waitingApproval(let waiting):
            channel.yield(.approvalRequested(ApprovalRequestSnapshot(
                toolCall: waiting.toolCall,
                reason: waiting.reason,
                requestedAt: waiting.requestedAt
            )))
        case .completed:
            channel.yield(.terminal(.completed))
            channel.finish()
        case .failed(let failure):
            channel.yield(.terminal(.failed(
                message: failure.message,
                recoverable: failure.isRecoverable
            )))
            channel.finish()
        case .checkpointed:
            channel.yield(.terminal(.paused(reason: "checkpointed")))
        default:
            break
        }
    }

    public func agentRuntime(_ runtime: FloeAgentRuntime, didEmit event: AgentEvent) async {
        switch event {
        case .textDelta(let delta):
            channel.yield(.answerDelta(TextDelta(text: delta.text, blockID: delta.blockID)))
        case .reasoningSummary(let summary):
            channel.yield(.reasoningDelta(TextDelta(text: summary.text)))
        case .toolRequest(let call):
            channel.yield(.toolLifecycle(.requested(call)))
        case .toolResult(let result):
            channel.yield(.toolLifecycle(.finished(result)))
        case .usage(let usage):
            channel.yield(.usageChanged(UsageSnapshot(
                inputTokens: usage.inputTokens,
                outputTokens: usage.outputTokens,
                modelCalls: 0,
                cacheReadTokens: usage.cacheReadTokens,
                cacheWriteTokens: usage.cacheWriteTokens,
                reasoningTokens: usage.reasoningTokens,
                totalDurationMs: usage.totalDurationMs,
                timeToFirstTokenMs: usage.timeToFirstTokenMs,
                tokensPerSecond: usage.tokensPerSecond,
                costEstimate: usage.costEstimate
            )))
        case .error:
            break
        case .completed:
            break
        }
    }

    public func agentRuntime(_ runtime: FloeAgentRuntime, didChangeLiveness snapshot: AgentLivenessSnapshot) async {
        channel.yield(.livenessChanged(snapshot))
    }

    public func agentRuntime(_ runtime: FloeAgentRuntime, didChangeProviderAttempt snapshot: ProviderAttemptSnapshot) async {
        channel.yield(.providerAttemptChanged(snapshot))
    }

    public func agentRuntime(
        _ runtime: FloeAgentRuntime,
        didChangeApprovalReview snapshot: ApprovalReviewSnapshot
    ) async {
        channel.yield(.approvalReviewChanged(snapshot))
    }

    private static func harnessState(for state: AgentState) -> HarnessState {
        switch state {
        case .idle: .idle
        case .preparing: .preparing
        case .streamingModel: .streaming
        case .waitingApproval: .waitingApproval
        case .waitingUserQuestion: .waitingUser
        case .executingTool: .executingTool
        case .compacting: .compacting
        case .verifying: .verifying
        case .checkpointed: .paused
        case .paused: .paused
        case .cancelling: .cancelled
        case .completed: .completed
        case .failed: .failed
        }
    }
}
