// FloeWindowsCore — routes wire operations to the active run engine and
// streams engine events back through a sink as they happen. One active run
// per process; unknown ids and duplicate starts fail closed.

import Foundation
import FloeCore
import FloeModels
import FloeProviders

public actor HostRunService {
    public typealias EventSink = @Sendable (WireOutboundEvent) -> Void

    private var activeID: String?
    private var activeEngine: ProviderRunEngine?

    public init() {}

    public var hasActiveRun: Bool { activeID != nil }

    /// Handle one inbound operation. `start` validates and launches; run
    /// events stream through `sink` from a detached task until the run
    /// terminates (done/error/cancelled), after which the process is ready
    /// for the next `start`.
    public func handle(
        _ operation: WireInbound,
        sink: @escaping EventSink
    ) async -> Result<Void, WireError> {
        switch operation {
        case .start(let start):
            return await startRun(start, sink: sink)
        case .result(let result):
            guard let engine = activeEngine, activeID == result.id else {
                return .failure(.runNotFound(result.id))
            }
            await engine.submitToolResult(
                callID: result.callId, text: result.text, isError: result.error)
            return .success(())
        case .steer(let steer):
            guard let engine = activeEngine, activeID == steer.id else {
                return .failure(.runNotFound(steer.id))
            }
            await engine.steer(text: steer.text)
            return .success(())
        case .cancel(let cancel):
            guard let engine = activeEngine, activeID == cancel.id else {
                return .failure(.runNotFound(cancel.id))
            }
            await engine.cancel()
            return .success(())
        }
    }

    private func startRun(_ start: WireStartOperation, sink: @escaping EventSink) async -> Result<Void, WireError> {
        guard activeID == nil else { return .failure(.runAlreadyActive) }
        guard let baseURL = URL(string: start.baseUrl), baseURL.scheme != nil else {
            return .failure(.invalidConfiguration("baseUrl is not a valid URL"))
        }
        let wireProtocol: ModelProtocol
        switch start.provider {
        case .chat: wireProtocol = .openAIChatCompletions
        case .responses: wireProtocol = .openAIResponses
        case .anthropic: wireProtocol = .anthropicMessages
        }
        // Plain HTTP is admitted only for loopback endpoints (the offline
        // mock endpoint and local gateways); everything else must be HTTPS.
        let isLoopback = Set(["127.0.0.1", "localhost", "::1"]).contains(baseURL.host ?? "")
        let allowsPlainHTTP = baseURL.scheme?.lowercased() == "http" && isLoopback

        let provider = ProviderProfile(
            kind: .custom,
            wireProtocol: wireProtocol,
            baseURL: baseURL,
            displayName: "Windows Core (\(start.provider.rawValue))",
            allowsPlainHTTP: allowsPlainHTTP
        )
        let capabilities = ModelCapabilities.defaultTextModel(for: wireProtocol)
            .union(start.messages.contains { $0.images?.isEmpty == false } ? [.vision] : [])
            .union(start.tools.isEmpty ? [] : [.tools])
        let model = ModelProfile(
            providerID: provider.id,
            remoteModelID: start.model,
            displayName: start.model,
            limits: ModelLimits(contextTokens: 1_000_000, maxOutputTokens: 16_384),
            capabilities: capabilities
        )
        // The key stays in this in-memory value for the run's lifetime and is
        // never persisted, logged or re-transmitted beyond the provider
        // Authorization header built per request.
        let credentials = ProviderCredentials(apiKey: start.key)

        let baseMessages = start.messages.map { message -> ProviderMessage in
            var parts: [ProviderContentPart] = [.text(message.content)]
            for dataURL in message.images ?? [] {
                if let parsed = Self.parseDataURL(dataURL) {
                    parts.append(.imageData(mimeType: parsed.mimeType, base64: parsed.base64))
                }
            }
            return ProviderMessage(role: message.role, content: parts)
        }
        let schemas = start.tools.map {
            ToolSchemaDescriptor(
                name: $0.name,
                description: $0.description,
                parametersJSON: $0.parameters.canonicalJSONString)
        }

        let engine = ProviderRunEngine()
        var configuration = ProviderRunEngine.Configuration(
            runID: start.id,
            provider: provider,
            model: model,
            credentials: credentials,
            messages: baseMessages,
            toolSchemas: schemas,
            allToolNames: schemas.map(\.name),
            mode: start.mode,
            conversationID: start.conversationId,
            databasePath: URL(fileURLWithPath: start.db)
        )
        configuration.answerRecovery = start.answerRecovery
        activeID = start.id
        activeEngine = engine

        let stream = await engine.run(configuration)
        let runID = start.id
        Task { [weak self] in
            do {
                for try await event in stream {
                    switch event {
                    case .delta(let text):
                        sink(.delta(id: runID, text: text))
                    case .tool(let callID, let name, let arguments):
                        sink(.tool(id: runID, callId: callID, name: name, arguments: arguments))
                    case .done(let lengthLimited):
                        sink(.done(id: runID, lengthLimited: lengthLimited))
                    case .error(let text):
                        sink(.error(id: runID, text: text))
                    case .cancelled:
                        sink(.cancelled(id: runID))
                    }
                }
            } catch {
                sink(.error(id: runID, text: ProviderRunEngine.describe(error)))
            }
            if let self {
                await self.clearFinishedRun(id: runID)
            }
        }
        return .success(())
    }

    private func clearFinishedRun(id: String) {
        guard activeID == id else { return }
        activeID = nil
        activeEngine = nil
        let waiters = idleWaiters
        idleWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    // MARK: - idle wait (stdin EOF shutdown)

    private var idleWaiters: [CheckedContinuation<Void, Never>] = []

    /// Suspend until no run is active (or `timeout` elapses). Used at
    /// process shutdown so an in-flight run can emit its terminal event.
    public func waitForIdle(timeoutNanoseconds: UInt64) async {
        if activeID == nil { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask {
                await withCheckedContinuation { continuation in
                    Task { await self.registerIdleWaiter(continuation) }
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: timeoutNanoseconds)
            }
            await group.next()
            group.cancelAll()
        }
    }

    private func registerIdleWaiter(_ continuation: CheckedContinuation<Void, Never>) async {
        if activeID == nil {
            continuation.resume()
        } else {
            idleWaiters.append(continuation)
        }
    }

    static func parseDataURL(_ value: String) -> (mimeType: String, base64: String)? {
        guard value.hasPrefix("data:") else { return nil }
        let rest = value.dropFirst("data:".count)
        guard let comma = rest.firstIndex(of: ",") else { return nil }
        let header = String(rest[..<comma])
        let payload = String(rest[rest.index(after: comma)...])
        let mimeType = header.split(separator: ";").first.map(String.init) ?? "application/octet-stream"
        return (mimeType, payload)
    }
}
