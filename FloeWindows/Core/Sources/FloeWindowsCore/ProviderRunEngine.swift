// FloeWindowsCore — streaming provider run engine with the wire tool loop.
//
// Drives the REAL FloeProviders adapters (OpenAI Chat Completions, OpenAI
// Responses, Anthropic Messages) through ProviderStreamRequest/AgentEvent —
// the same contract the iOS/Android runtime uses. Nothing is buffered and
// replayed as streaming: text deltas are forwarded as they arrive; tool
// rounds close only after the model's `completed` event.
//
// Cancellation and steering are first-class: `cancel` tears down the
// in-flight provider request and any pending tool wait; `steer` re-issues
// the current request with the steered user text appended.

import Foundation
import FloeCore
import FloeModels
import FloeProviders
import FloeDesktopResults

public actor ProviderRunEngine {

    public struct Configuration: Sendable {
        public var runID: String
        public var provider: ProviderProfile
        public var model: ModelProfile
        public var credentials: ProviderCredentials
        /// Base conversation (system + user/assistant turns), wire order.
        public var messages: [ProviderMessage]
        public var toolSchemas: [ToolSchemaDescriptor]
        public var allToolNames: [String]
        public var mode: WireMode
        public var conversationID: UUID
        /// Absolute path of the isolated engine database.
        public var databasePath: URL
        /// Diagnostic sink for non-protocol failures (never the API key).
        public var diagnostics: (@Sendable (String) -> Void)?
        /// Test seam: when set, used instead of the factory adapter resolved
        /// from `provider.wireProtocol`. Production always leaves this nil.
        public var adapterOverride: (any ProviderAdapter)?
        public var answerRecovery: WireAnswerRecovery?
        public var reasoningPolicy: ProviderReasoningPolicy = .modelDefault

        public init(runID: String, provider: ProviderProfile, model: ModelProfile,
                    credentials: ProviderCredentials, messages: [ProviderMessage],
                    toolSchemas: [ToolSchemaDescriptor], allToolNames: [String],
                    mode: WireMode, conversationID: UUID, databasePath: URL,
                    diagnostics: (@Sendable (String) -> Void)? = nil,
                    adapterOverride: (any ProviderAdapter)? = nil) {
            self.runID = runID
            self.provider = provider
            self.model = model
            self.credentials = credentials
            self.messages = messages
            self.toolSchemas = toolSchemas
            self.allToolNames = allToolNames
            self.mode = mode
            self.conversationID = conversationID
            self.databasePath = databasePath
            self.diagnostics = diagnostics
            self.adapterOverride = adapterOverride
        }
    }

    public enum Event: Sendable {
        case delta(String)
        case tool(callID: String, name: String, arguments: AnyJSON)
        case done(lengthLimited: Bool)
        case error(String)
        case cancelled
    }

    // MARK: - externally-driven operations

    private var cancelRequested = false
    private var steerQueue: [String] = []
    private var resultWaiters: [String: CheckedContinuation<ToolResult, Never>] = [:]
    private var history: EngineHistory?

    /// Cancel the active run: terminates any in-flight provider request and
    /// fails every pending tool wait. Idempotent.
    public func cancel() {
        cancelRequested = true
        let waiters = resultWaiters
        resultWaiters.removeAll()
        for (_, waiter) in waiters {
            waiter.resume(returning: Self.cancelledToolResult())
        }
    }

    /// Queue user text to be injected into the run. If a provider request is
    /// streaming, it is abandoned (its connection is cancelled by stream
    /// termination) and re-issued with the text appended.
    public func steer(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        steerQueue.append(trimmed)
    }

    /// Answer one `tool` event. Unknown call IDs are dropped (a late result
    /// for an already-cancelled call must not resurrect the run).
    public func submitToolResult(callID: String, text: String, isError: Bool) {
        guard let waiter = resultWaiters.removeValue(forKey: callID) else { return }
        let status: ToolResult.Status = isError ? .failed : .ok
        waiter.resume(returning: ToolResult(
            callID: callID,
            status: status,
            outputSummary: text,
            outputDigest: FloeDigest.sha256Hex(Data(text.utf8)),
            capturedOutput: text
        ))
    }

    // MARK: - run loop

    /// Execute one run, yielding events until done/error/cancelled.
    public func run(_ config: Configuration) -> AsyncThrowingStream<Event, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    try await self.executeRun(config: config) { event in
                        continuation.yield(event)
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.yield(.cancelled)
                    continuation.finish()
                } catch {
                    continuation.yield(.error(Self.describe(error)))
                    continuation.finish()
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    private func executeRun(
        config: Configuration,
        emit: @Sendable (Event) -> Void
    ) async throws {
        let adapter: any ProviderAdapter = config.adapterOverride
            ?? ProviderAdapterFactory.adapter(for: config.provider.wireProtocol)
        var baseMessages = config.messages
        var replayedPairs: [ReplayedToolPair] = []
        var emittedTerminal = false
        let results = DesktopToolResults(conversationID: config.conversationID)
        var receipts: [String: DesktopToolResults.Receipt] = [:]
        var seen = Set<String>()
        var progress = DesktopToolProgress()
        let paging = DesktopToolResults.schema
        guard !config.allToolNames.contains(paging.name),
              !config.toolSchemas.contains(where: { $0.name == paging.name }) else {
            emit(.error("reserved tool name"))
            return
        }

        if let action = config.answerRecovery {
            guard config.toolSchemas.isEmpty, config.allToolNames.isEmpty,
                  baseMessages.last?.role == (action == .resume ? "assistant" : "user") else {
                emit(.error("invalid answer recovery"))
                return
            }
        }
        history = try? await EngineHistory.open(path: config.databasePath)
        try? await history?.saveConversationIfNeeded(
            id: config.conversationID,
            title: "Windows Core Run \(config.runID)")
        for message in baseMessages {
            try? await history?.appendMessage(
                conversationID: config.conversationID,
                role: message.role,
                text: Self.plainText(of: message))
        }

        // The continuation belongs to the provider context, never to user history.
        if config.answerRecovery == .resume {
            baseMessages.append(ProviderMessage(role: "user", text:
                "Harness control: your previous reply was cut off. Continue that exact reply directly from the cut-off point without repeating earlier text, greetings or recaps. Finish in visible text only. Do not call tools."))
        }

        var started = false
        var trimmed = false
        while !cancelRequested {
            // A manual recovery authorizes one text request, never a second round.
            if config.answerRecovery != nil && (started || !steerQueue.isEmpty) {
                emit(.error("incomplete answer"))
                return
            }
            // Steered text becomes ordinary user turns at the next boundary.
            if !steerQueue.isEmpty {
                progress = DesktopToolProgress()
                for text in steerQueue {
                    baseMessages.append(ProviderMessage(role: "user", text: text))
                    try? await history?.appendMessage(
                        conversationID: config.conversationID, role: "user", text: text)
                }
                steerQueue.removeAll()
            }

            started = true
            let finishOnly = progress.stalled
            var replay = await results.replay(replayedPairs, receipts: receipts, config: config)
            guard !cancelRequested, !Task.isCancelled else { throw CancellationError() }
            var canRead = !finishOnly && !replay.references.isEmpty
            var schemas = finishOnly ? [] : config.toolSchemas + (canRead ? [paging] : [])
            var messages = baseMessages
            if let guidance = progress.guidance {
                messages.append(ProviderMessage(role: "system", text: guidance))
            }
            let window = config.model.limits.contextTokens
            let reserve = config.model.limits.configuredMaxOutputTokens ?? min(16_384, window / 4)
            func remaining(_ messages: [ProviderMessage], _ pairs: [ReplayedToolPair],
                           _ schemas: [ToolSchemaDescriptor]) -> Int {
                ProviderRequestSizer.measure(
                    messages: messages, schemas: schemas, replayedToolPairs: pairs,
                    contextWindowTokens: window, reservedOutputTokens: reserve,
                    safetyMarginTokens: min(256, window / 16)).availableToolResultTokens
            }
            // Keep the original conversation and newest whole tool pairs. The
            // model window bounds replay, never the number of actions in a run.
            if trimmed || (replay.pairs.count > 1 && remaining(messages, replay.pairs, schemas) == 0) {
                messages.append(ProviderMessage(role: "system", text:
                    "Older tool exchanges were omitted to fit context. Preserve completed work. Verify current state before repeating any action."))
                trimmed = true
                if remaining(messages, replay.pairs, schemas) == 0 {
                    var budget = remaining(messages, [], schemas)
                    var keep = 0
                    for pair in replay.pairs.reversed() {
                        let cost = ProviderRequestSizer.measure(messages: [], schemas: [], replayedToolPairs: [pair],
                            contextWindowTokens: window, reservedOutputTokens: 0).replayTokens
                        guard cost < budget else { break }
                        budget -= cost
                        keep += 1
                    }
                    let drop = replay.pairs.count - max(1, keep)
                    for pair in replay.pairs.prefix(drop) {
                        receipts.removeValue(forKey: pair.call.id)
                        replay.references.removeValue(forKey: pair.call.id)
                    }
                    replay.pairs.removeFirst(drop)
                    replayedPairs.removeFirst(drop)
                    if canRead && replay.references.isEmpty {
                        canRead = false
                        schemas = config.toolSchemas
                    }
                }
            }
            guard remaining(messages, replay.pairs, schemas) > 0 else {
                emit(.error(FloeL10n.isChinese ? "上下文已满，请缩短输入或调整模型的上下文和最大输出。" :
                    "Context full. Shorten the input or adjust the model’s context and output limits."))
                return
            }
            var request = ProviderStreamRequest(
                provider: config.provider,
                model: config.model,
                messages: messages.map { ($0.role, Self.plainText(of: $0)) },
                contentMessages: messages,
                replayedToolPairs: replay.pairs,
                toolSchemas: schemas,
                allToolNames: finishOnly ? [] : config.allToolNames + (canRead ? [paging.name] : []),
                reasoningPolicy: config.reasoningPolicy,
                ephemeralTransport: false,
                diagnosticRunID: config.runID
            ).refreshingRuntimeClock()

            if canRead && config.provider.kind == .local {
                for (id, ref) in replay.references {
                    request.bindLocalPagingReference(ref, callID: id, replay: true)
                }
            }
            let stream = adapter.stream(request: request, credentials: config.credentials)
            var roundCalls: [ToolCall] = []
            var roundText = ""
            var roundReasoning = ""
            var providerError: String?
            var sawCompleted = false
            var lengthLimited = false

            do {
                for try await event in stream {
                    if cancelRequested {
                        emit(.cancelled)
                        emittedTerminal = true
                        return
                    }
                    switch event {
                    case .textDelta(let delta):
                        roundText += delta.text
                        emit(.delta(delta.text))
                    case .reasoningSummary(let summary):
                        roundReasoning += summary.text
                        // Provider reasoning may be required for replay, never for visible answer text.
                    case .toolRequest(var call):
                        if finishOnly {
                            emit(.error(FloeL10n.isChinese ? "重复操作没有新进展，请查看结果后继续。" :
                                "Repeated actions made no progress. Check results before continuing."))
                            return
                        }
                        guard config.answerRecovery == nil else {
                            emit(.error("unexpected tool request"))
                            return
                        }
                        // Providers emit wire-safe names; the wire protocol
                        // and runtime history use canonical dotted names.
                        call.toolName = CompatToolNames.canonicalName(call.toolName, request: request)
                        // Validate the entire batch before any dispatch. Only a
                        // previous round can have offered the runtime-owned tool.
                        guard !call.id.isEmpty, call.id == call.id.trimmingCharacters(in: .whitespacesAndNewlines),
                              !seen.contains(call.id),
                              schemas.contains(where: { $0.name == call.toolName }),
                              call.toolName != paging.name || canRead else {
                            emit(.error("unexpected or duplicate tool request"))
                            return
                        }
                        seen.insert(call.id)
                        roundCalls.append(call)
                    case .error(let normalized):
                        providerError = normalized.providerMessage.isEmpty
                            ? normalized.kind.rawValue
                            : normalized.providerMessage
                    case .completed(let completion):
                        lengthLimited = !sawCompleted && completion.stopReason == .maxTokens
                        sawCompleted = true
                    case .usage, .toolResult:
                        break
                    }
                    // Steering mid-request: abandon this request; the
                    // abandoned AsyncThrowingStream terminates the SSE pump
                    // (cancelling the provider connection) and the loop
                    // re-issues with the steered text appended.
                    if !steerQueue.isEmpty { break }
                }
            } catch is CancellationError {
                if !cancelRequested && !Task.isCancelled && !steerQueue.isEmpty { continue }
                throw CancellationError()
            } catch {
                emit(.error(Self.describe(error)))
                emittedTerminal = true
                return
            }

            if let providerError {
                // A provider-reported error ends the run; partial assistant
                // text already streamed stays on the wire above.
                try? await history?.appendMessage(
                    conversationID: config.conversationID, role: "assistant", text: roundText)
                emit(.error(providerError))
                emittedTerminal = true
                return
            }

            try? await history?.appendMessage(
                conversationID: config.conversationID, role: "assistant", text: roundText)

            // As in AgentRuntime, an already assembled tool batch can hand
            // off to the host. A bare EOF never authorizes another request.
            if cancelRequested || Task.isCancelled { throw CancellationError() }
            guard !roundCalls.isEmpty else {
                if !steerQueue.isEmpty { continue }
                guard sawCompleted else {
                    emit(.error(FloeL10n.isChinese ? "回复中断，请重试。" : "The reply was interrupted. Please try again."))
                    return
                }
                // endTurn (or a completed event with no calls): the run is done.
                guard !roundText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                    (!finishOnly && roundReasoning.isEmpty) else {
                    emit(.error(FloeL10n.isChinese ? "模型未返回正文，请查看任务进度后继续。" :
                        "No visible reply. Check progress before continuing."))
                    return
                }
                emit(.done(lengthLimited: lengthLimited && !roundText.isEmpty))
                emittedTerminal = true
                return
            }

            progress.beginBatch()
            for call in roundCalls {
                guard !cancelRequested, !Task.isCancelled else { throw CancellationError() }
                let result: ToolResult
                let localRead = call.toolName == paging.name
                if let blocked = progress.suppressed(call) {
                    replayedPairs.append(ReplayedToolPair(call: call, result: blocked,
                        assistantReasoning: roundReasoning.isEmpty ? nil : roundReasoning))
                    continue
                }
                if localRead {
                    result = try await results.read(call)
                    progress.observe(call, result, raw: result)
                } else {
                    let arguments = (try? JSONDecoder().decode(AnyJSON.self, from: call.argumentsJSON)) ?? .object([:])
                    let raw: ToolResult = await withCheckedContinuation { waiter in
                        resultWaiters[call.id] = waiter
                        emit(.tool(callID: call.id, name: call.toolName, arguments: arguments))
                    }
                    guard !cancelRequested, !Task.isCancelled else { throw CancellationError() }
                    let settled = await results.settle(raw, call: call, config: config)
                    progress.observe(call, settled.result, raw: raw)
                    result = settled.result
                    if let receipt = settled.receipt { receipts[call.id] = receipt }
                }
                guard !cancelRequested, !Task.isCancelled else { throw CancellationError() }
                replayedPairs.append(ReplayedToolPair(
                    call: call,
                    result: result,
                    assistantReasoning: roundReasoning.isEmpty ? nil : roundReasoning
                ))
                // No page bodies or model search terms in durable history.
                if localRead { continue }
                try? await history?.appendToolExchange(
                    conversationID: config.conversationID,
                    callID: call.id,
                    name: call.toolName,
                    argumentsJSON: SecretRedactor.redact(String(decoding: call.argumentsJSON, as: UTF8.self),
                                                         secret: config.credentials.apiKey),
                    output: String(result.outputSummary.prefix(4096)))
            }
            progress.endBatch()
        }

        if cancelRequested && !emittedTerminal {
            emit(.cancelled)
        }
    }

    private static func cancelledToolResult() -> ToolResult {
        ToolResult(
            callID: "",
            status: .failed,
            outputSummary: "[cancelled by user]",
            outputDigest: FloeDigest.sha256Hex(Data("[cancelled by user]".utf8))
        )
    }

    static func plainText(of message: ProviderMessage) -> String {
        message.content.compactMap { part in
            if case .text(let text) = part { return text }
            return nil
        }.joined(separator: "\n")
    }

    static func describe(_ error: Error) -> String {
        if let floe = error as? FloeError { return String(describing: floe) }
        return error.localizedDescription
    }
}
