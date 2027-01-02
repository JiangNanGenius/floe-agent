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

    static func credentials(_ key: String) -> ProviderCredentials {
        // The desktop store sends an empty string for a keyless profile. The shared
        // adapters omit authentication only for nil (as on the Mac host).
        ProviderCredentials(apiKey: key.isEmpty ? nil : key)
    }

    static func profiles(
        endpoint: WireProvider, baseURL: URL, name: String,
        hasImages: Bool = false, hasTools: Bool = false
    ) -> (ProviderProfile, ModelProfile) {
        let wireProtocol: ModelProtocol
        switch endpoint {
        case .chat: wireProtocol = .openAIChatCompletions
        case .responses: wireProtocol = .openAIResponses
        case .anthropic: wireProtocol = .anthropicMessages
        }
        // Plain HTTP is admitted only for loopback endpoints (the offline
        // mock endpoint and local gateways); everything else must be HTTPS.
        let isLoopback = Set(["127.0.0.1", "localhost", "::1"]).contains(baseURL.host ?? "")
        let allowsPlainHTTP = baseURL.scheme?.lowercased() == "http" && isLoopback

        // AnthropicMessagesAdapter appends the entire "v1/messages" route.
        // Accept an explicit final /v1 too, without decoding a gateway prefix,
        // changing the stored address or retrying a request at another URL.
        var adapterBase = baseURL
        if endpoint == .anthropic, var parts = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) {
            var path = parts.percentEncodedPath
            while path.hasSuffix("/") { path.removeLast() }
            if path.hasSuffix("/v1") {
                parts.percentEncodedPath = String(path.dropLast(3))
                adapterBase = parts.url ?? baseURL
            }
        }
        let provider = ProviderProfile(
            kind: .custom,
            wireProtocol: wireProtocol,
            baseURL: adapterBase,
            displayName: "Windows Core (\(endpoint.rawValue))",
            allowsPlainHTTP: allowsPlainHTTP
        )
        let capabilities = ModelCapabilities.defaultTextModel(for: wireProtocol)
            .union(hasImages ? [.vision] : [])
            .union(hasTools ? [.tools] : [])
        let model = ModelProfile(
            providerID: provider.id,
            remoteModelID: name,
            displayName: name,
            // Keep the legacy window for clients which send no model settings.
            limits: ModelLimits(contextTokens: 1_000_000, maxOutputTokens: 0),
            capabilities: capabilities
        )
        return (provider, model)
    }

    // Resolve locally through the same adapter mappings used by the run. No
    // discovery request, credentials, transcript, or auxiliary model call.
    private static func choices(_ provider: ProviderProfile, _ model: ModelProfile) -> [String] {
        var options: [String] = []
        if AutomaticReasoningEffortSupport.supportsVariableEffort(provider: provider, model: model) {
            var seen = Set<String>()
            for level in ModelReasoningEffort.allCases where level != .automatic {
                guard AutomaticReasoningEffortSupport.clamped(level, provider: provider, model: model) == level
                    else { continue }
                var probe = model
                probe.reasoningEffort = level
                if let wire = AutomaticReasoningEffortSupport.wireEffort(provider: provider, model: probe),
                   seen.insert(wire).inserted {
                    options.append(level.rawValue)
                }
            }
        }
        let fast = ChatReasoningSupport.resolve(.fast, provider: provider, model: model)
        if fast.policy == .disabled || fast.level.map({ options.contains($0.rawValue) }) == true {
            options.insert("fast", at: 0)
        }
        return options
    }

    /// One offline query on stdin, deliberately not a start operation.
    public static func reasoningOptions(_ data: Data) -> [String] {
        guard data.count <= 8192,
              let fields = try? JSONDecoder().decode([String: String].self, from: data),
              fields.count == 3,
              let endpoint = fields["provider"].flatMap(WireProvider.init(rawValue:)),
              let name = fields["model"], !name.isEmpty,
              let address = fields["baseUrl"], let url = URL(string: address),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              url.host != nil, url.user == nil, url.password == nil else { return [] }
        let (provider, model) = profiles(endpoint: endpoint, baseURL: url, name: name)
        return choices(provider, model)
    }

    static func resolveEffort(
        _ value: String, mode: WireMode, provider: ProviderProfile, model: inout ModelProfile
    ) -> ProviderReasoningPolicy? {
        guard choices(provider, model).contains(value) else { return nil }
        if value == "fast" {
            guard mode == .chat else { return nil }
            let result = ChatReasoningSupport.resolve(.fast, provider: provider, model: model)
            model.reasoningEffort = result.level
            return result.policy
        }
        guard let level = ModelReasoningEffort(rawValue: value) else { return nil }
        model.reasoningEffort = level
        return .modelDefault
    }

    private func startRun(_ start: WireStartOperation, sink: @escaping EventSink) async -> Result<Void, WireError> {
        guard activeID == nil else { return .failure(.runAlreadyActive) }
        guard let baseURL = URL(string: start.baseUrl), baseURL.scheme != nil else {
            return .failure(.invalidConfiguration("baseUrl is not a valid URL"))
        }
        let (provider, initialModel) = Self.profiles(
            endpoint: start.provider, baseURL: baseURL, name: start.model,
            hasImages: start.messages.contains { $0.images?.isEmpty == false },
            hasTools: !start.tools.isEmpty)
        var model = initialModel
        var policy: ProviderReasoningPolicy = .modelDefault
        let window = start.contextTokens ?? model.limits.contextTokens
        let output = start.maxOutputTokens ?? 0
        guard (1...Int(Int32.max)).contains(window), (0...window).contains(output) else {
            return .failure(.invalidConfiguration("Invalid model token limits"))
        }
        model.limits = ModelLimits(contextTokens: window, maxOutputTokens: output)
        model.omitReasoningParameters = start.omitReasoningParameters == true
        // Per-run selections are admitted by the composer. A stored model
        // preference is provider-neutral and uses the same mappings as iOS.
        if !model.effectiveOmitReasoningParameters, let choice = start.reasoningEffort {
            guard let resolved = Self.resolveEffort(choice, mode: start.mode, provider: provider, model: &model)
                else { return .failure(.invalidConfiguration("Unsupported reasoning effort")) }
            policy = resolved
        } else if !model.effectiveOmitReasoningParameters, let value = start.modelEffort,
                  let level = ModelReasoningEffort(rawValue: value), level != .automatic {
            model.reasoningEffort = level
        }
        // The key stays in this in-memory value for the run's lifetime and is
        // never persisted, logged or re-transmitted beyond the provider
        // Authorization header built per request.
        let credentials = Self.credentials(start.key)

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
        configuration.reasoningPolicy = policy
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
        let waiters = idleWaiters.values
        idleWaiters.removeAll()
        for waiter in waiters {
            waiter.timer.cancel()
            waiter.continuation.resume()
        }
    }

    // MARK: - idle wait (stdin EOF shutdown)

    private var idleWaiters: [UUID: (continuation: CheckedContinuation<Void, Never>, timer: Task<Void, Never>)] = [:]

    /// Suspend until no run is active or the caller's grace period expires.
    /// Cancelling a task group cannot wake a checked continuation. Instead,
    /// finish and timeout take the same waiter off this actor exactly once.
    public func waitForIdle(timeoutNanoseconds: UInt64) async {
        guard activeID != nil else { return }
        await withCheckedContinuation { continuation in
            let id = UUID()
            let timer = Task {
                do { try await Task.sleep(nanoseconds: timeoutNanoseconds) }
                catch { return }
                idleWaiters.removeValue(forKey: id)?.continuation.resume()
            }
            idleWaiters[id] = (continuation, timer)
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
