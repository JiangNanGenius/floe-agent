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

public actor ProviderRunEngine {

    /// Hard ceiling on provider rounds per run (each round = one streaming
    /// request). The runtime's own tool budget for one user turn.
    public static let maximumToolRounds = 32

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
            outputDigest: FloeDigest.sha256Hex(Data(text.utf8))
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
                "Harness control: your previous reply reached the output length limit and was cut off. Continue that exact reply directly from the cut-off point without repeating earlier text, greetings or recaps. Finish in visible text only. Do not call tools."))
        }

        var rounds = 0
        while !cancelRequested {
            // A manual recovery authorizes one text request, never a second round.
            if config.answerRecovery != nil && (rounds != 0 || !steerQueue.isEmpty) {
                emit(.error("incomplete answer"))
                return
            }
            // Steered text becomes ordinary user turns at the next boundary.
            if !steerQueue.isEmpty {
                for text in steerQueue {
                    baseMessages.append(ProviderMessage(role: "user", text: text))
                    try? await history?.appendMessage(
                        conversationID: config.conversationID, role: "user", text: text)
                }
                steerQueue.removeAll()
            }

            rounds += 1
            guard rounds <= Self.maximumToolRounds else {
                emit(.error("maximum tool rounds (\(Self.maximumToolRounds)) exceeded"))
                emittedTerminal = true
                return
            }

            let request = ProviderStreamRequest(
                provider: config.provider,
                model: config.model,
                messages: baseMessages.map { ($0.role, Self.plainText(of: $0)) },
                contentMessages: baseMessages,
                replayedToolPairs: replayedPairs,
                toolSchemas: config.toolSchemas,
                allToolNames: config.allToolNames,
                reasoningPolicy: config.reasoningPolicy,
                ephemeralTransport: false,
                diagnosticRunID: config.runID
            ).refreshingRuntimeClock()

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
                        emit(.delta(summary.text))
                    case .toolRequest(var call):
                        guard config.answerRecovery == nil else {
                            emit(.error("unexpected tool request"))
                            return
                        }
                        // Providers emit wire-safe names; the wire protocol
                        // and runtime history use canonical dotted names.
                        call.toolName = CompatToolNames.canonicalName(call.toolName, request: request)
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
                guard !cancelRequested else {
                    emit(.cancelled)
                    emittedTerminal = true
                    return
                }
                continue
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

            // Steering abandoned this request mid-stream OR arrived at its
            // boundary: re-issue with the steered text at the loop top
            // instead of treating the run as finished. Without a pending
            // steer, a call-less completion is the normal end of the run.
            if roundCalls.isEmpty, providerError == nil,
               !sawCompleted || !steerQueue.isEmpty {
                continue
            }

            guard !roundCalls.isEmpty else {
                // endTurn (or a completed event with no calls): the run is done.
                emit(.done(lengthLimited: lengthLimited && !roundText.isEmpty && roundReasoning.isEmpty))
                emittedTerminal = true
                return
            }

            // Tool round: every call is offered to the host UI in order; the
            // follow-up request replays the whole exchange for the model.
            for call in roundCalls {
                let arguments: AnyJSON
                if let decoded = try? JSONDecoder().decode(AnyJSON.self, from: call.argumentsJSON) {
                    arguments = decoded
                } else {
                    arguments = .object([:])
                }
                emit(.tool(callID: call.id, name: call.toolName, arguments: arguments))
                let result = await waitForToolResult(callID: call.id)
                if cancelRequested {
                    emit(.cancelled)
                    emittedTerminal = true
                    return
                }
                replayedPairs.append(ReplayedToolPair(
                    call: call,
                    result: result,
                    assistantReasoning: roundReasoning.isEmpty ? nil : roundReasoning
                ))
                try? await history?.appendToolExchange(
                    conversationID: config.conversationID,
                    callID: call.id,
                    name: call.toolName,
                    argumentsJSON: String(decoding: call.argumentsJSON, as: UTF8.self),
                    output: result.outputSummary)
            }
        }

        if cancelRequested && !emittedTerminal {
            emit(.cancelled)
        }
    }

    private func waitForToolResult(callID: String) async -> ToolResult {
        await withCheckedContinuation { continuation in
            resultWaiters[callID] = continuation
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
