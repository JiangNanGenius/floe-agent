import Crypto
import Foundation
import FloeCore
import FloeTools

/// Parsed provider output. URL citations and a provider-generated answer stay
/// separate so model text is never relabeled as per-URL evidence.
struct WebSearchProviderOutput: Sendable {
    var results: [WebSearchResult]
    var generatedAnswer: WebSearchProviderGeneratedAnswer?
}

public actor WebSearchService {
    /// Internal for privacy-audit tests: the transport configuration must
    /// stay ephemeral (no shared on-disk cache/cookie/credential state).
    let session: URLSession
    private let configurations: WebSearchConfigurationResolver
    private let validateDestination: @Sendable (URL, Bool) throws -> Void

    public init(
        configuration: URLSessionConfiguration = .ephemeral,
        configurations: @escaping WebSearchConfigurationResolver = { [] }
    ) {
        let validator: @Sendable (URL, Bool) throws -> Void = { url, allowTransient in
            try PublicNetworkTargetPolicy.validate(
                url,
                allowTransientTunnelAddresses: allowTransient
            )
        }
        // Redirects from provider endpoints are revalidated against the strict
        // public policy and cross-origin credentials are stripped.
        self.session = URLSession(
            configuration: configuration,
            delegate: SearchProviderRedirectDelegate(validateDestination: { url in
                try validator(url, false)
            }),
            delegateQueue: nil
        )
        self.configurations = configurations
        self.validateDestination = validator
    }

    /// Internal seam for integration tests to supply repeatable DNS answers.
    /// The public initializer above always uses system DNS and the same policy.
    init(
        configuration: URLSessionConfiguration,
        configurations: @escaping WebSearchConfigurationResolver,
        validateDestination: @escaping @Sendable (URL, Bool) throws -> Void
    ) {
        self.session = URLSession(
            configuration: configuration,
            delegate: SearchProviderRedirectDelegate(validateDestination: { url in
                try validateDestination(url, false)
            }),
            delegateQueue: nil
        )
        self.configurations = configurations
        self.validateDestination = validateDestination
    }

    deinit { session.invalidateAndCancel() }

    /// Search returns JSON metadata and optional excerpts. Bound the decoded
    /// body before parsing, including responses without a Content-Length.
    static let maximumResponseBytes = 8 * 1_048_576

    private func response(for request: URLRequest) async throws -> (Data, URLResponse) {
        let (stream, response) = try await session.bytes(for: request)
        let limit = Self.maximumResponseBytes
        guard response.expectedContentLength <= Int64(limit) else {
            stream.task.cancel()
            throw WebRetrievalError.invalidResponse("Search response exceeded the download limit.")
        }
        var bytes = [UInt8]()
        bytes.reserveCapacity(Int(max(0, min(response.expectedContentLength, 65_536))))
        for try await byte in stream {
            guard bytes.count < limit else {
                stream.task.cancel()
                throw WebRetrievalError.invalidResponse("Search response exceeded the download limit.")
            }
            bytes.append(byte)
        }
        return (Data(bytes), response)
    }

    /// Includes URL-escaped values as some providers put the API key in the query string.
    static func redact(_ message: String, credential: WebSearchCredential) -> String {
        var text = message
        for (key, value) in credential.values where key != "moonshotChannel" && !value.isEmpty {
            text = text.replacingOccurrences(of: value, with: "<redacted>")
            if let escaped = value.addingPercentEncoding(withAllowedCharacters: .alphanumerics), escaped != value {
                text = text.replacingOccurrences(of: escaped, with: "<redacted>", options: .caseInsensitive)
            }
        }
        return String(text.prefix(1_024))
    }

    /// Local readiness only: no network probe, no credential value in diagnostics.
    public nonisolated static func isConfigured(_ configuration: WebSearchProviderConfiguration, credential: WebSearchCredential) -> Bool {
        guard configuration.enabled else { return false }
        let cleaned = WebSearchCredential(values: credential.values.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) })
        guard let request = try? makeRequest(configuration, credential: cleaned, query: .init(text: "configuration-check")),
              let url = request.url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              url.host?.isEmpty == false, url.user == nil, url.password == nil else { return false }
        return true
    }

    public func search(_ query: WebSearchQuery) async throws -> WebSearchResponse {
        let traceID = UUID().uuidString
        let startedAt = Date()
        // Single bounded effective limit for the whole call. Request
        // construction already clamps to 1...50; decode, aggregation and
        // dedup honor the SAME bound so a server-overreturning gateway or a
        // pathological caller can never widen the returned set beyond what
        // the request asked for.
        let resultLimit = max(1, min(query.maxResults, 50))
        let available = await configurations()
            .filter { Self.isConfigured($0.0, credential: $0.1) }
            .sorted { $0.0.priority < $1.0.priority }
        guard !available.isEmpty else {
            FloeLogger(category: .tools).warning("webSearchUnavailable trace=\(traceID) reason=noProviderConfigured")
            throw WebRetrievalError.noProviderConfigured
        }

        let selected: [(WebSearchProviderConfiguration, WebSearchCredential)]
        if let requested = query.requestedProvider?.lowercased() {
            selected = available.filter {
                $0.0.id.uuidString.lowercased() == requested
                    || $0.0.kind.rawValue.lowercased() == requested
                    || $0.0.displayName.lowercased() == requested
            }
            guard !selected.isEmpty else { throw WebRetrievalError.providerNotFound(requested) }
        } else {
            let count = query.mode == .deep ? min(3, available.count) : 1
            selected = Array(available.prefix(count))
        }
        let moonshotChannels = Set(selected.filter { $0.0.kind == .moonshot }.compactMap {
            try? MoonshotSearchOptions(options: $0.0.options).channel
        })
        guard moonshotChannels.count <= 1 else {
            throw WebRetrievalError.invalidResponse("Select one Moonshot account by name or UUID; billing channels are never combined or used as fallback.")
        }
        FloeLogger(category: .tools).info(
            "webSearchStarted trace=\(traceID) mode=\(query.mode.rawValue) configured=\(available.count) selected=\(selected.map { $0.0.kind.rawValue }.joined(separator: ",")) maxResults=\(resultLimit) recencyDays=\(query.recencyDays ?? 0) domainFilters=\(query.domains.count) excludedDomains=\(query.excludedDomains.count)"
        )

        var combined: [WebSearchResult] = []
        var used: [WebSearchProviderKind] = []
        var failures: [String] = []
        var generatedAnswers: [WebSearchProviderGeneratedAnswer] = []

        if query.mode == .deep, selected.count > 1 {
            await withTaskGroup(of: ProviderOutcome.self) { group in
            for item in selected {
                group.addTask { [self] in
                    await run(item.0, credential: item.1, query: query, traceID: traceID, limit: resultLimit)
                }
            }
                for await outcome in group {
                    switch outcome {
                    case .success(let kind, let results, let answer):
                        used.append(kind)
                        combined.append(contentsOf: results)
                        if let answer { generatedAnswers.append(answer) }
                    case .failure(let value): failures.append(value)
                    }
                }
            }
        } else {
            // Fast/balanced use ordered failover. An empty result is
            // insufficient evidence and advances to the next provider. A
            // provider-generated answer without URL citations is real output,
            // not an empty result, so it stops the failover and travels to
            // the tool unchanged.
            let candidates = query.requestedProvider == nil ? available : selected
            let firstMoonshotChannel = candidates.first(where: { $0.0.kind == .moonshot })
                .flatMap { try? MoonshotSearchOptions(options: $0.0.options).channel }
            let failoverCandidates = candidates.filter { item in
                item.0.kind != .moonshot
                    || (try? MoonshotSearchOptions(options: item.0.options).channel) == firstMoonshotChannel
            }
            for item in failoverCandidates {
                let outcome = await run(item.0, credential: item.1, query: query, traceID: traceID, limit: resultLimit)
                var succeeded = false
                switch outcome {
                case .success(let kind, let results, let answer)
                    where !results.isEmpty || answer != nil:
                    used.append(kind)
                    combined = results
                    if let answer { generatedAnswers.append(answer) }
                    succeeded = true
                case .success(let kind, _, _):
                    failures.append("\(kind.rawValue): empty result")
                case .failure(let value):
                    failures.append(value)
                }
                if succeeded { break }
                if query.requestedProvider != nil { break }
            }
        }

        let normalized = Self.deduplicate(combined, limit: resultLimit)
        guard !normalized.isEmpty || !generatedAnswers.isEmpty else {
            FloeLogger(category: .tools).warning(
                "webSearchFailed trace=\(traceID) attempts=\(selected.count) failures=\(failures.count) durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))"
            )
            throw WebRetrievalError.allProvidersFailed(failures)
        }
        FloeLogger(category: .tools).info(
            "webSearchFinished trace=\(traceID) providers=\(used.map(\.rawValue).joined(separator: ",")) rawResults=\(combined.count) results=\(normalized.count) answers=\(generatedAnswers.count) failures=\(failures.count) durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))"
        )
        return WebSearchResponse(
            query: query.text,
            results: normalized,
            providersUsed: used,
            failures: failures,
            generatedAnswers: generatedAnswers
        )
    }

    private enum ProviderOutcome: Sendable {
        case success(
            WebSearchProviderKind,
            [WebSearchResult],
            WebSearchProviderGeneratedAnswer?
        )
        case failure(String)
    }

    /// Canonical public endpoints of the fixed commercial providers. The
    /// fake-IP tunnel relaxation is bound to the (provider kind, endpoint)
    /// pair, not to a host name alone: a `.custom` provider pointing at one
    /// of these hosts gets no relaxation, and neither does a provider whose
    /// endpoint was overridden (even to another canonical-looking host).
    static let canonicalEndpoints: [WebSearchProviderKind: URL] = [
        .bochaWeb: URL(string: "https://api.bochaai.com/v1/web-search")!,
        .bochaAI: URL(string: "https://api.bochaai.com/v1/web-search")!,
        .tencentWSA: URL(string: "https://wsa.tencentcloudapi.com")!,
        .deepseek: URL(string: "https://api.deepseek.com/v1/tools/search")!,
        .brave: URL(string: "https://api.search.brave.com/res/v1/web/search")!,
        .tavily: URL(string: "https://api.tavily.com/search")!,
        .exa: URL(string: "https://api.exa.ai/search")!,
        .jina: URL(string: "https://s.jina.ai/search")!,
        .googleProgrammable: URL(string: "https://customsearch.googleapis.com/customsearch/v1")!
    ]

    static let deepSeekResponsesEndpoint = URL(string: "https://api.deepseek.com/responses")!

    static let volcengineFeedcoopEndpoint = URL(
        string: "https://open.feedcoopapi.com/search_api/web_search"
    )!
    static let volcengineArkResponsesEndpoint = URL(
        string: "https://ark.cn-beijing.volces.com/api/v3/responses"
    )!

    /// The exact canonical endpoint for a configuration. Volcengine has two
    /// separate origins selected by its stored interface; a legacy custom
    /// endpoint or an absent interface has no canonical origin and therefore
    /// no fake-IP tunnel relaxation. Other kinds keep their single entry.
    static func canonicalEndpoint(for configuration: WebSearchProviderConfiguration) -> URL? {
        guard configuration.endpoint == nil else { return nil }
        if configuration.kind == .deepseek {
            guard let options = try? DeepSeekSearchOptions(options: configuration.options) else { return nil }
            return options.searchWhileThinking ? deepSeekResponsesEndpoint : canonicalEndpoints[.deepseek]
        }
        if configuration.kind == .moonshot {
            return try? MoonshotSearchOptions(options: configuration.options).endpoint
        }
        if configuration.kind == .googleVertexAISearch {
            return try? GoogleVertexSearchOptions(options: configuration.options).endpoint
        }
        guard configuration.kind == .volcengine else {
            return canonicalEndpoints[configuration.kind]
        }
        guard let options = try? VolcengineSearchOptions(options: configuration.options),
              let interface = options.interface else { return nil }
        switch interface {
        case .agentPlan, .doubaoSearch:
            return volcengineFeedcoopEndpoint
        case .arkResponses:
            return volcengineArkResponsesEndpoint
        }
    }

    /// Whether the effective request URL produced by `makeRequest` matches the
    /// canonical contract for its kind on scheme, host, port and path. Query
    /// and fragment are deliberately ignored: some canonical requests (Brave,
    /// Google) carry generated query parameters, and fragments are not sent.
    static func requestURLIsCanonical(_ url: URL?, kind: WebSearchProviderKind) -> Bool {
        guard let url, let canonical = canonicalEndpoints[kind] else { return false }
        guard let actual = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let expected = URLComponents(url: canonical, resolvingAgainstBaseURL: false) else {
            return false
        }
        return actual.scheme?.lowercased() == expected.scheme?.lowercased()
            && actual.host?.lowercased() == expected.host?.lowercased()
            && (actual.port ?? 443) == (expected.port ?? 443)
            && actual.path == expected.path
    }

    static func requestURLIsCanonical(
        _ url: URL?,
        configuration: WebSearchProviderConfiguration
    ) -> Bool {
        guard let url, let canonical = canonicalEndpoint(for: configuration) else {
            return false
        }
        guard let actual = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let expected = URLComponents(url: canonical, resolvingAgainstBaseURL: false) else {
            return false
        }
        return actual.scheme?.lowercased() == expected.scheme?.lowercased()
            && actual.host?.lowercased() == expected.host?.lowercased()
            && (actual.port ?? 443) == (expected.port ?? 443)
            && actual.path == expected.path
    }

    /// Decide whether this provider configuration may accept addresses in
    /// the 198.18.0.0/15 fake-IP tunnel range. Requirements:
    /// 1. the provider kind is one of the fixed built-in commercial kinds;
    /// 2. the effective endpoint is the configuration's canonical endpoint —
    ///    an explicit endpoint override forfeits the relaxation;
    /// 3. the scheme is HTTPS and the port is absent or 443.
    static func allowsTransientTunnel(for configuration: WebSearchProviderConfiguration) -> Bool {
        guard let canonical = canonicalEndpoint(for: configuration) else { return false }
        // An override always forfeits; makeRequest would use it verbatim.
        guard configuration.endpoint == nil else { return false }
        guard let components = URLComponents(url: canonical, resolvingAgainstBaseURL: false) else {
            return false
        }
        guard components.scheme?.lowercased() == "https" else { return false }
        guard let host = components.host?.lowercased(), !host.isEmpty else { return false }
        if let port = components.port { return port == 443 }
        return true
    }

    private func run(
        _ configuration: WebSearchProviderConfiguration,
        credential: WebSearchCredential,
        query: WebSearchQuery,
        traceID: String,
        limit: Int
    ) async -> ProviderOutcome {
        let startedAt = Date()
        do {
            let request = try Self.makeRequest(configuration, credential: credential, query: query)
            FloeLogger(category: .tools).debug(
                "webSearchProviderStarted trace=\(traceID) provider=\(configuration.kind.rawValue) host=\(request.url?.host ?? "none") method=\(request.httpMethod ?? "GET")"
            )
            // Only a fixed built-in provider endpoint (provider kind + canonical
            // HTTPS host/path + default port) tolerates fake-IP tunnel answers
            // in 198.18.0.0/15; custom endpoints and endpoint overrides stay
            // strict. The request URL's generated query is ignored in the match
            // (Brave/Google encode parameters in the query), but scheme, host,
            // port and path must equal the canonical contract.
            let allowsTransient = Self.allowsTransientTunnel(for: configuration)
                && Self.requestURLIsCanonical(request.url, configuration: configuration)
            try validateDestination(request.url!, allowsTransient)
            let (data, response) = try await response(for: request)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                FloeLogger(category: .tools).warning(
                    "webSearchProviderFailed trace=\(traceID) provider=\(configuration.kind.rawValue) status=\(status) responseBytes=\(data.count) durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))"
                )
                if configuration.kind == .deepseek {
                    return .failure(Self.redact(Self.deepSeekFailure(status: status, data: data), credential: credential))
                }
                return .failure("\(configuration.kind.rawValue): HTTP \(status)")
            }
            var output = try Self.parseOutput(
                data,
                provider: configuration.kind,
                limit: limit,
                deepSeekThinking: try configuration.kind == .deepseek && DeepSeekSearchOptions(options: configuration.options).searchWhileThinking
            )
            if configuration.kind == .moonshot {
                let channel = try MoonshotSearchOptions(options: configuration.options).channel.rawValue
                for index in output.results.indices {
                    output.results[index].providerInstanceID = configuration.id
                    output.results[index].billingChannel = channel
                }
            }
            FloeLogger(category: .tools).info(
                "webSearchProviderFinished trace=\(traceID) provider=\(configuration.kind.rawValue) status=\(http.statusCode) responseBytes=\(data.count) results=\(output.results.count) answerChars=\(output.generatedAnswer?.text.count ?? 0) durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))"
            )
            return .success(configuration.kind, output.results, output.generatedAnswer)
        } catch {
            let nsError = error as NSError
            FloeLogger(category: .tools).warning(
                "webSearchProviderError trace=\(traceID) provider=\(configuration.kind.rawValue) domain=\(nsError.domain) code=\(nsError.code) durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))"
            )
            return .failure("\(configuration.kind.rawValue): " + Self.redact(error.localizedDescription, credential: credential))
        }
    }

    static func makeRequest(
        _ configuration: WebSearchProviderConfiguration,
        credential: WebSearchCredential,
        query: WebSearchQuery,
        now: Date = Date()
    ) throws -> URLRequest {
        let count = max(1, min(query.maxResults, 50))
        let apiKey = credential["apiKey"] ?? ""
        var request: URLRequest
        var timeout: TimeInterval = configuration.kind == .moonshot ? 120 : 30
        switch configuration.kind {
        case .bochaWeb, .bochaAI:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            // Bocha's currently documented public API is Web Search. The old
            // separate /ai-search preset returned HTTP 406 for valid keys.
            // Summary enrichment is an option on the same provider/key.
            request = try post(configuration.endpoint ?? URL(string: "https://api.bochaai.com/v1/web-search")!, json: [
                "query": query.text,
                "summary": query.summaryEnabled
                    ?? (configuration.options["summaryEnabled"] != "false"),
                "freshness": Self.bochaFreshness(days: query.recencyDays),
                "count": count
            ])
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")

        case .tencentWSA:
            guard let secretID = credential["secretId"], !secretID.isEmpty else {
                throw WebRetrievalError.missingCredential("secretId")
            }
            guard let secretKey = credential["secretKey"], !secretKey.isEmpty else {
                throw WebRetrievalError.missingCredential("secretKey")
            }
            let endpoint = configuration.endpoint ?? URL(string: "https://wsa.tencentcloudapi.com")!
            var body: [String: Any] = ["Query": query.text, "Cnt": Self.tencentCount(count)]
            if let days = query.recencyDays { body["Freshness"] = "d\(max(1, min(days, 30)))" }
            if let domain = query.domains.first { body["Site"] = domain }
            request = try post(endpoint, json: body)
            Self.signTencent(
                request: &request,
                body: request.httpBody ?? Data(),
                secretID: secretID,
                secretKey: secretKey,
                now: now
            )

        case .brave:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            let endpoint = configuration.endpoint ?? URL(string: "https://api.search.brave.com/res/v1/web/search")!
            var items: [URLQueryItem] = [
                URLQueryItem(name: "q", value: query.text),
                URLQueryItem(name: "count", value: String(min(count, 20))),
                // Documented optional parameters on the SAME endpoint:
                // additional excerpts plus fetch metadata (page_fetched).
                URLQueryItem(name: "extra_snippets", value: "true"),
                URLQueryItem(name: "include_fetch_metadata", value: "true")
            ]
            if let freshness = Self.braveFreshness(days: query.recencyDays, now: now) {
                items.append(URLQueryItem(name: "freshness", value: freshness))
            }
            request = try get(endpoint, query: items)
            request.setValue(apiKey, forHTTPHeaderField: "X-Subscription-Token")

        case .tavily:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            request = try post(configuration.endpoint ?? URL(string: "https://api.tavily.com/search")!, json: [
                "api_key": apiKey, "query": query.text, "max_results": count,
                "search_depth": query.mode == .fast ? "basic" : "advanced",
                "include_domains": query.domains, "exclude_domains": query.excludedDomains
            ])

        case .exa:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            request = try post(configuration.endpoint ?? URL(string: "https://api.exa.ai/search")!, json: [
                "query": query.text, "numResults": count, "useAutoprompt": true
            ])
            request.setValue(apiKey, forHTTPHeaderField: "x-api-key")

        case .jina:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            var body: [String: Any] = ["q": query.text, "count": min(count, 20)]
            if !query.domains.isEmpty { body["site"] = query.domains }
            request = try post(configuration.endpoint ?? canonicalEndpoints[.jina]!, json: body)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            request.setValue("no-content", forHTTPHeaderField: "X-Respond-With")

        case .googleProgrammable:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            guard let engineID = credential["engineId"], !engineID.isEmpty else {
                throw WebRetrievalError.missingCredential("engineId")
            }
            request = try get(
                configuration.endpoint ?? URL(string: "https://customsearch.googleapis.com/customsearch/v1")!,
                query: [URLQueryItem(name: "key", value: apiKey), URLQueryItem(name: "cx", value: engineID),
                        URLQueryItem(name: "q", value: query.text), URLQueryItem(name: "num", value: String(min(count, 10)))]
            )

        case .googleVertexAISearch:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            let options = try GoogleVertexSearchOptions(options: configuration.options)
            request = try post(configuration.endpoint ?? options.endpoint, json: [
                "query": query.text, "pageSize": count,
                "contentSearchSpec": ["snippetSpec": ["returnSnippet": true]]
            ])
            request.setValue(apiKey, forHTTPHeaderField: "X-Goog-Api-Key")

        case .searxng:
            guard let endpoint = configuration.endpoint else {
                throw WebRetrievalError.invalidResponse("SearXNG endpoint is required")
            }
            request = try get(endpoint, query: [URLQueryItem(name: "q", value: query.text),
                                                URLQueryItem(name: "format", value: "json")])

        case .volcengine:
            request = try volcengineRequest(
                configuration,
                credential: credential,
                query: query,
                count: count,
                now: now
            )

        case .moonshot:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            let options = try MoonshotSearchOptions(options: configuration.options)
            try options.validate(configuration)
            guard credential["moonshotChannel"] == options.channel.rawValue else {
                throw WebRetrievalError.missingCredential("API key for the selected Moonshot channel")
            }
            guard query.domains.isEmpty, query.excludedDomains.isEmpty, query.recencyDays == nil else {
                throw WebRetrievalError.invalidResponse("This Moonshot search interface accepts the exact query without site or time filters.")
            }
            var body: [String: Any] = ["text_query": query.text]
            if options.channel == .payg {
                body["limit"] = min(count, 20)
                body["timeout_seconds"] = 60
                body["include_content"] = options.includeContent
            }
            request = try post(options.endpoint, json: body)
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            MoonshotSearchOptions.addClientIdentity(to: &request)

        case .deepseek:
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            let options = try DeepSeekSearchOptions(options: configuration.options)
            if options.searchWhileThinking {
                let input = try deepSeekQueryText(query, now: now, standalone: false)
                request = try post(deepSeekThinkingEndpoint(override: configuration.endpoint), json: [
                    "model": "deepseek-flash",
                    "reasoning": ["effort": "high"],
                    "tools": [["type": "deepseek_web_search"]],
                    "input": input,
                    "stream": false
                ])
                request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                timeout = 300
            } else {
                request = try deepSeekSearchRequest(configuration, apiKey: apiKey, query: query,
                                                    count: count, needContent: options.needContent, now: now)
            }

        case .custom:
            guard let endpoint = configuration.endpoint else {
                throw WebRetrievalError.invalidResponse("A provider endpoint is required")
            }
            guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
            request = try post(endpoint, json: ["query": query.text, "count": count])
            request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        }
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }

    /// Volcengine has three real account/interface products plus the original
    /// generic custom-endpoint configuration. The latter is selected only by
    /// the ABSENCE of an interface (or by an explicit endpoint override), so
    /// old stored records keep their exact request, endpoint and credential.
    private static func volcengineRequest(
        _ configuration: WebSearchProviderConfiguration,
        credential: WebSearchCredential,
        query: WebSearchQuery,
        count: Int,
        now: Date
    ) throws -> URLRequest {
        let apiKey = credential["apiKey"] ?? ""
        let rawInterface = configuration.options[VolcengineSearchOptions.Key.interface]?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if rawInterface.isEmpty {
            return try legacyVolcengineRequest(
                configuration,
                apiKey: apiKey,
                query: query,
                count: count
            )
        }
        guard let interface = VolcengineSearchInterface(rawValue: rawInterface) else {
            throw WebRetrievalError.invalidResponse(
                "Unknown Volcengine interface selection"
            )
        }
        if configuration.endpoint != nil {
            // A custom endpoint belongs to the legacy contract. Keeping it
            // alongside a new interface would silently send the selected
            // credential to a different destination.
            throw WebRetrievalError.invalidResponse(
                "Volcengine interface settings cannot be combined with a custom endpoint"
            )
        }
        guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
        let options = try VolcengineSearchOptions(options: configuration.options)

        switch interface {
        case .arkResponses:
            return try arkResponsesRequest(
                options: options,
                apiKey: apiKey,
                query: query,
                count: count
            )
        case .agentPlan, .doubaoSearch:
            return try doubaoSearchRequest(
                options: options,
                apiKey: apiKey,
                query: query,
                count: count,
                now: now
            )
        }
    }

    /// The original pre-integration contract: POST {query,count} to the
    /// user-supplied endpoint with the same Bearer credential account.
    private static func legacyVolcengineRequest(
        _ configuration: WebSearchProviderConfiguration,
        apiKey: String,
        query: WebSearchQuery,
        count: Int
    ) throws -> URLRequest {
        guard let endpoint = configuration.endpoint else {
            // Pre-integration behavior required an endpoint; a stored legacy
            // record must not be silently promoted to a different product.
            throw WebRetrievalError.invalidResponse(
                "Select a Volcengine account/interface or configure a custom endpoint"
            )
        }
        guard !apiKey.isEmpty else { throw WebRetrievalError.missingCredential("apiKey") }
        var request = try post(endpoint, json: ["query": query.text, "count": count])
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Standalone Ark Responses request. It is intentionally independent of
    /// the parent Agent request: the visible model adapter and function/MCP
    /// tool list are never changed, and the same Office tools stay available.
    private static func arkResponsesRequest(
        options: VolcengineSearchOptions,
        apiKey: String,
        query: WebSearchQuery,
        count: Int
    ) throws -> URLRequest {
        // Ark web_search citations do not support provider-side domain or
        // recency filters. Reject them with an actionable error instead of
        // pretending they were applied.
        guard query.domains.isEmpty, query.excludedDomains.isEmpty, query.recencyDays == nil else {
            throw WebRetrievalError.invalidResponse(
                "Ark Responses search does not support domain or recency filters; use the Agent Plan interface"
            )
        }
        var tool: [String: Any] = ["type": "web_search"]
        switch options.arkEngine {
        case .doubaoCustom:
            // Doubao Search Custom is an exclusive engine: it must never be
            // mixed with the online-content sources.
            tool["sources"] = ["doubao"]
        case .onlineContent:
            // Latest explicit product decision: one switch for the plugin
            // interface, with all three content sources enabled together.
            tool["sources"] = ["toutiao", "douyin", "moji"]
            // `limit` is supported by the online-content plugin only; its
            // effective per-search ceiling is 20.
            tool["limit"] = min(max(1, count), 20)
        }
        let body: [String: Any] = [
            "model": options.arkModel,
            "stream": false,
            "input": query.text,
            "tools": [tool],
            // Verified official range is 1...10. A web.search call answers
            // one request, so one tool round bounds cost and latency.
            "max_tool_calls": 1
        ]
        var request = try post(volcengineArkResponsesEndpoint, json: body)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Direct Doubao Search Custom HTTP API, shared by the Agent Plan and
    /// separate Doubao Search product credentials. Only the Keychain account
    /// differs; the request contract is identical.
    private static func doubaoSearchRequest(
        options: VolcengineSearchOptions,
        apiKey: String,
        query: WebSearchQuery,
        count: Int,
        now: Date
    ) throws -> URLRequest {
        let trimmedQuery = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            throw WebRetrievalError.invalidResponse("Volcengine search query is empty")
        }
        // The vendor's documented limit is 1...100 characters. A longer query
        // is rejected rather than silently truncated (which would change the
        // user's search).
        guard trimmedQuery.count <= 100 else {
            throw WebRetrievalError.invalidResponse(
                "Volcengine Doubao Search accepts queries up to 100 characters; shorten the query"
            )
        }

        var filter: [String: Any] = [
            "AuthInfoLevel": options.authoritativeOnly ? 1 : 0,
            "NeedContent": false,
            "NeedUrl": true
        ]
        if !query.domains.isEmpty {
            filter["Sites"] = try volcengineDomainList(
                query.domains,
                maximum: 20,
                field: "sites"
            )
        }
        if !query.excludedDomains.isEmpty {
            filter["BlockHosts"] = try volcengineDomainList(
                query.excludedDomains,
                maximum: 5,
                field: "blocked hosts"
            )
        }

        var body: [String: Any] = [
            "Query": trimmedQuery,
            "SearchType": "web",
            "Count": min(max(1, count), 50),
            "Filter": filter,
            "QueryControl": ["QueryRewrite": options.queryRewrite]
        ]
        if let timeRange = volcengineTimeRange(days: query.recencyDays, now: now) {
            body["TimeRange"] = timeRange
        }
        var request = try post(volcengineFeedcoopEndpoint, json: body)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// Vendor filter values are pipe-separated and the source API caps the
    /// lists. Exceeding a cap is an explicit error, never a silent prefix.
    private static func volcengineDomainList(
        _ values: [String],
        maximum: Int,
        field: String
    ) throws -> String {
        guard values.count <= maximum else {
            throw WebRetrievalError.invalidResponse(
                "Volcengine \(field) accepts at most \(maximum) entries"
            )
        }
        let cleaned = try values.map { value -> String in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  !trimmed.contains("|"),
                  trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
                throw WebRetrievalError.invalidResponse(
                    "Volcengine \(field) contains an invalid domain"
                )
            }
            return trimmed
        }
        return cleaned.joined(separator: "|")
    }

    /// Official enum values, or an explicit UTC date range beyond one year.
    static func volcengineTimeRange(days: Int?, now: Date) -> String? {
        guard let days, days > 0 else { return nil }
        switch days {
        case ...1: return "OneDay"
        case ...7: return "OneWeek"
        case ...31: return "OneMonth"
        case ...365: return "OneYear"
        default:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            let start = now.addingTimeInterval(-Double(days - 1) * 86_400)
            return "\(formatter.string(from: start))..\(formatter.string(from: now))"
        }
    }

    /// Official DeepSeek Search request. The endpoint is pinned by
    /// `canonicalEndpoints`; the body contains ONLY query, count and
    /// `need_content` — never `ori_question`, `localization` or any chat
    /// content. Domain exclusions and recency are translated into the
    /// documented `site:` / `-site:` / `after:` search syntax, then the FINAL
    /// query is validated as 1...128 Unicode scalars. A filter that would
    /// exceed the vendor bound is an explicit error; the query is never
    /// silently truncated, split or re-requested.
    private static func deepSeekSearchRequest(
        _ configuration: WebSearchProviderConfiguration,
        apiKey: String,
        query: WebSearchQuery,
        count: Int,
        needContent: Bool,
        now: Date
    ) throws -> URLRequest {
        let endpoint = configuration.endpoint
            ?? canonicalEndpoints[.deepseek]
            ?? URL(string: "https://api.deepseek.com/v1/tools/search")!
        let body: [String: Any] = [
            "query": try deepSeekQueryText(query, now: now),
            "count": min(max(1, count), 50),
            "need_content": needContent
        ]
        var request = try post(endpoint, json: body)
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        return request
    }

    /// A user-supplied gateway keeps its origin, port and path prefix when switching protocols.
    private static func deepSeekThinkingEndpoint(override: URL?) -> URL {
        guard let override, override != canonicalEndpoints[.deepseek] else { return deepSeekResponsesEndpoint }
        guard var components = URLComponents(url: override, resolvingAgainstBaseURL: false),
              components.path.hasSuffix("/tools/search") else { return override }
        components.path = String(components.path.dropLast("/tools/search".count)) + "/responses"
        return components.url ?? override
    }

    /// Applies the officially documented search syntax to the frozen query
    /// arguments, then enforces the final scalar bound. Multiple preferred
    /// domains use the documented OR form; excluded hosts are space-separated
    /// `-site:` terms. Recency becomes an exact UTC `after:` date (inclusive
    /// window semantics match the other adapters: N days means the last N
    /// calendar days, so the start is N-1 days before `now`).
    static func deepSeekQueryText(_ query: WebSearchQuery, now: Date, standalone: Bool = true) throws -> String {
        let trimmed = query.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw WebRetrievalError.invalidResponse("DeepSeek search query is empty")
        }
        var parts = [trimmed]
        let sites = try deepSeekDomains(query.domains, field: "domains")
        if !sites.isEmpty {
            parts.append(sites.map { "site:\($0)" }.joined(separator: " OR "))
        }
        let excluded = try deepSeekDomains(query.excludedDomains, field: "excluded domains")
        if !excluded.isEmpty {
            parts.append(excluded.map { "-site:\($0)" }.joined(separator: " "))
        }
        if let days = query.recencyDays, days > 0 {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            let start = now.addingTimeInterval(-Double(days - 1) * 86_400)
            parts.append("after:\(formatter.string(from: start))")
        }
        let final = parts.joined(separator: " ")
        let scalarCount = final.unicodeScalars.count
        guard !standalone || scalarCount <= DeepSeekSearchOptions.maximumQueryScalars else {
            throw WebRetrievalError.invalidResponse(
                "DeepSeek Search accepts queries up to \(DeepSeekSearchOptions.maximumQueryScalars) Unicode characters including site and date filters; shorten the query or filters"
            )
        }
        return final
    }

    /// Domain values become search operators, so they are validated rather
    /// than passed through: whitespace/quotes/slashes could inject extra
    /// operators, and a silent drop would change the user's filters.
    private static func deepSeekDomains(_ values: [String], field: String) throws -> [String] {
        var seen: Set<String> = []
        var output: [String] = []
        for value in values {
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  trimmed.unicodeScalars.allSatisfy({
                      !CharacterSet.whitespacesAndNewlines.contains($0)
                          && !CharacterSet.controlCharacters.contains($0)
                          && !"\"'()/:".unicodeScalars.contains($0)
                  }),
                  seen.insert(trimmed.lowercased()).inserted else {
                throw WebRetrievalError.invalidResponse(
                    "DeepSeek \(field) contains an invalid domain"
                )
            }
            output.append(trimmed.lowercased())
        }
        return output
    }

    /// Stable, secret-free classification of a DeepSeek non-2xx response.
    /// The provider's OpenAI-compatible error text is optional, bounded and
    /// never includes request headers.
    static func deepSeekFailure(status: Int, data: Data) -> String {
        let classification: String
        switch status {
        case 400: classification = "invalid request"
        case 401: classification = "authentication failed"
        case 402: classification = "insufficient balance"
        case 403: classification = "access denied"
        case 404: classification = "endpoint not found"
        case 408: classification = "request timed out"
        case 413: classification = "request too large"
        case 429: classification = "rate limit exceeded"
        case 500...599: classification = "service unavailable"
        default: classification = "HTTP \(status)"
        }
        let head = classification == "HTTP \(status)"
            ? "deepseek: HTTP \(status)"
            : "deepseek: \(classification) (HTTP \(status))"
        guard let detail = deepSeekErrorDetail(data) else { return head }
        return "\(head): \(detail)"
    }

    private static func deepSeekErrorDetail(_ data: Data) -> String? {
        guard !data.isEmpty,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let error = root["error"], !(error is NSNull) else { return nil }
        return String(providerErrorMessage(error).prefix(512))
    }

    private static func post(_ url: URL, json: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
        return request
    }

    private static func get(_ url: URL, query: [URLQueryItem]) throws -> URLRequest {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw WebRetrievalError.invalidResponse("invalid endpoint")
        }
        components.queryItems = (components.queryItems ?? []) + query.filter { $0.value != nil }
        guard let result = components.url else { throw WebRetrievalError.invalidResponse("invalid query") }
        return URLRequest(url: result)
    }

    private static func tencentCount(_ count: Int) -> Int {
        [10, 20, 30, 40, 50].first(where: { $0 >= count }) ?? 50
    }

    private static func bochaFreshness(days: Int?) -> String {
        guard let days else { return "noLimit" }
        switch days {
        case ...1: return "oneDay"
        case ...7: return "oneWeek"
        case ...31: return "oneMonth"
        default: return "oneYear"
        }
    }

    /// Brave's documented freshness values: `pd` (<=24h), `pw` (<=7d), `pm`
    /// (<=31d), `py` (<=365d) or a custom `YYYY-MM-DDtoYYYY-MM-DD` range.
    /// The previous `pd<days>d` form is not part of the API and was ignored.
    /// The custom range is deterministic for a given `now`.
    static func braveFreshness(days: Int?, now: Date) -> String? {
        guard let days, days > 0 else { return nil }
        switch days {
        case ...1: return "pd"
        case ...7: return "pw"
        case ...31: return "pm"
        case ...365: return "py"
        default:
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = "yyyy-MM-dd"
            let start = now.addingTimeInterval(-Double(days - 1) * 86_400)
            return "\(formatter.string(from: start))to\(formatter.string(from: now))"
        }
    }

    private static func signTencent(
        request: inout URLRequest,
        body: Data,
        secretID: String,
        secretKey: String,
        now: Date
    ) {
        let timestamp = Int(now.timeIntervalSince1970)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        let date = formatter.string(from: now)
        let host = request.url!.host!
        let contentType = "application/json; charset=utf-8"
        let canonicalHeaders = "content-type:\(contentType)\nhost:\(host)\n"
        let signedHeaders = "content-type;host"
        let payloadHash = sha256Hex(body)
        let canonicalRequest = "POST\n/\n\n\(canonicalHeaders)\n\(signedHeaders)\n\(payloadHash)"
        let scope = "\(date)/wsa/tc3_request"
        let stringToSign = "TC3-HMAC-SHA256\n\(timestamp)\n\(scope)\n\(sha256Hex(Data(canonicalRequest.utf8)))"
        let secretDate = hmac(key: Data("TC3\(secretKey)".utf8), value: Data(date.utf8))
        let secretService = hmac(key: secretDate, value: Data("wsa".utf8))
        let secretSigning = hmac(key: secretService, value: Data("tc3_request".utf8))
        let signature = hmac(key: secretSigning, value: Data(stringToSign.utf8)).map { String(format: "%02x", $0) }.joined()
        let authorization = "TC3-HMAC-SHA256 Credential=\(secretID)/\(scope), SignedHeaders=\(signedHeaders), Signature=\(signature)"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("SearchPro", forHTTPHeaderField: "X-TC-Action")
        request.setValue("2025-05-08", forHTTPHeaderField: "X-TC-Version")
        request.setValue(String(timestamp), forHTTPHeaderField: "X-TC-Timestamp")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
    }

    private static func sha256Hex(_ data: Data) -> String {
        FloeDigest.sha256Hex(data)
    }

    private static func hmac(key: Data, value: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: value, using: SymmetricKey(data: key)))
    }

    static func parse(_ data: Data, provider: WebSearchProviderKind, limit: Int) throws -> [WebSearchResult] {
        try parseOutput(data, provider: provider, limit: limit).results
    }

    /// A synthesized answer stays separate from its URL sources.
    static func parseOutput(
        _ data: Data,
        provider: WebSearchProviderKind,
        limit: Int,
        deepSeekThinking: Bool = false
    ) throws -> WebSearchProviderOutput {
        let root: Any
        do {
            root = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw WebRetrievalError.invalidResponse("response is not valid JSON")
        }
        guard let object = root as? [String: Any] else {
            if [.volcengine, .deepseek, .moonshot, .jina, .googleVertexAISearch].contains(provider) {
                throw WebRetrievalError.invalidResponse("response root is not a JSON object")
            }
            // Preserve the existing tolerant behavior for providers whose
            // parser historically treated a non-object root as no results.
            return WebSearchProviderOutput(results: [], generatedAnswer: nil)
        }
        if provider == .moonshot { return try parseMoonshotResponse(object, limit: limit) }
        if provider == .deepseek {
            if deepSeekThinking { return try parseDeepSeekThinkingResponse(object, limit: limit) }
            return try parseDeepSeekResponse(object, limit: limit)
        }
        if provider == .volcengine, isArkResponse(object) {
            return try parseArkResponse(object, limit: limit)
        }
        // The direct Doubao/Agent Plan gateway answers HTTP 2xx with a
        // PascalCase Error object — at the root or nested inside
        // ResponseMetadata — and a null Result when the request is rejected
        // (documented gateway contract). Surfacing it is required: falling
        // through to generic extraction would relabel a rejected request as
        // a successful empty search ("empty result"), the exact error
        // masking seen on-device for valid saved Agent Plan keys.
        if provider == .volcengine {
            let metadata = object["ResponseMetadata"] as? [String: Any]
            for error in [object["error"], object["Error"], metadata?["Error"]] {
                if let error, !(error is NSNull) {
                    throw WebRetrievalError.invalidResponse(providerErrorMessage(error))
                }
            }
        }
        return WebSearchProviderOutput(
            results: try parseGenericResults(object, provider: provider, limit: limit),
            generatedAnswer: nil
        )
    }

    /// Both Moonshot REST channels return search_results. Provider text is
    /// retained separately and never promoted to a locally fetched page.
    private static func parseMoonshotResponse(_ object: [String: Any], limit: Int) throws -> WebSearchProviderOutput {
        if let error = object["error"], !(error is NSNull) {
            throw WebRetrievalError.invalidResponse(providerErrorMessage(error))
        }
        guard let rows = object["search_results"] as? [[String: Any]] else {
            throw WebRetrievalError.invalidResponse("Moonshot response is missing search_results.")
        }
        var results: [WebSearchResult] = []
        for row in rows {
            guard results.count < max(1, limit) else { break }
            guard let title = row["title"] as? String, !title.isEmpty,
                  let rawURL = row["url"] as? String, let url = URL(string: rawURL),
                  ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil else { continue }
            let content = (row["content"] as? String) ?? (row["text"] as? String)
            let seed = "moonshot|" + url.absoluteString
            results.append(WebSearchResult(title: title, url: url,
                snippet: String(((row["snippet"] as? String) ?? "").prefix(4_000)),
                sourceName: row["site_name"] as? String, publishedAt: row["date"] as? String,
                provider: .moonshot, citationID: String(sha256Hex(Data(seed.utf8)).prefix(12)),
                faviconURL: row["icon"] as? String, contentState: .searchMetadataOnly,
                content: content, authorityLabel: row["authority"] as? String))
        }
        return WebSearchProviderOutput(results: results, generatedAnswer: nil)
    }

    /// Official DeepSeek Search envelope `{ "results": [ … ] }`. The array is
    /// required (an absent/wrong-typed field is a malformed response, not a
    /// successful empty search), while an empty array is a real no-match
    /// answer. Long `summary` and provider-supplied `content` are preserved
    /// as typed optional fields; they stay `searchMetadataOnly` because Floe
    /// did not fetch or verify the page itself.
    private static func parseDeepSeekResponse(
        _ object: [String: Any],
        limit: Int
    ) throws -> WebSearchProviderOutput {
        if let error = object["error"], !(error is NSNull) {
            throw WebRetrievalError.invalidResponse(providerErrorMessage(error))
        }
        guard let rawResults = object["results"] else {
            throw WebRetrievalError.invalidResponse(
                "DeepSeek response is missing the results array"
            )
        }
        guard let items = rawResults as? [[String: Any]] else {
            throw WebRetrievalError.invalidResponse(
                "DeepSeek results is not an array"
            )
        }
        var output: [WebSearchResult] = []
        for item in items {
            guard output.count < max(1, limit) else { break }
            guard let title = optionalString(item, keys: ["title"])?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !title.isEmpty,
                let rawURL = optionalString(item, keys: ["url"]),
                let url = URL(string: rawURL),
                ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                url.host?.isEmpty == false, url.user == nil, url.password == nil else {
                continue
            }
            let snippet = optionalString(item, keys: ["snippet"]) ?? ""
            let seed = "deepseek|\(url.absoluteString)"
            output.append(WebSearchResult(
                title: title,
                url: url,
                // The short snippet is the front-end excerpt. It keeps the
                // existing parser ceiling; the long summary/content remain
                // separate fields instead of being concatenated into it.
                snippet: String(snippet.prefix(4_000)),
                sourceName: optionalString(item, keys: ["site_name"]),
                publishedAt: optionalString(item, keys: ["date"]),
                score: number(item["rerank_score"]),
                provider: .deepseek,
                citationID: String(sha256Hex(Data(seed.utf8)).prefix(12)),
                faviconURL: optionalString(item, keys: ["site_icon"]),
                contentState: .searchMetadataOnly,
                summary: optionalString(item, keys: ["summary"]),
                content: optionalString(item, keys: ["content"]),
                authority: integer(item["authority"])
            ))
        }
        return WebSearchProviderOutput(results: output, generatedAnswer: nil)
    }

    /// DeepSeek puts the evidence in completed server calls and cites it in the final answer.
    /// Reasoning items and encrypted payloads never enter the search output.
    private static func parseDeepSeekThinkingResponse(_ object: [String: Any], limit: Int) throws -> WebSearchProviderOutput {
        if let error = object["error"], !(error is NSNull) {
            throw WebRetrievalError.invalidResponse(providerErrorMessage(error))
        }
        guard object["status"] as? String == "completed",
              let output = object["output"] as? [[String: Any]] else {
            throw WebRetrievalError.invalidResponse("DeepSeek did not complete the search")
        }
        var sources: [String: [String: Any]] = [:]
        var sourceOrder: [String] = []
        var citations: [[String: Any]] = []
        var answer: [String] = []
        var completedCalls = 0
        var failedCalls = 0

        func record(_ row: [String: Any]) {
            guard let url = row["url"] as? String else { return }
            if sources[url] == nil { sourceOrder.append(url) }
            sources[url, default: [:]].merge(row) { existing, _ in existing }
        }
        for item in output {
            switch item["type"] as? String {
            case "web_search_call":
                guard item["status"] as? String == "completed" else { failedCalls += 1; continue }
                completedCalls += 1
                let action = item["action"] as? [String: Any]
                for row in action?["sources"] as? [[String: Any]] ?? [] { record(row) }
                if let page = item["page"] as? [String: Any] { record(page) }
            case "message":
                guard item["role"] as? String == "assistant" else { continue }
                for part in item["content"] as? [[String: Any]] ?? [] where part["type"] as? String == "output_text" {
                    if let text = part["text"] as? String { answer.append(text) }
                    citations += (part["annotations"] as? [[String: Any]] ?? []).filter { $0["type"] as? String == "url_citation" }
                }
            default: continue
            }
        }
        guard failedCalls == 0 || completedCalls > 0 else {
            throw WebRetrievalError.invalidResponse("DeepSeek could not retrieve search results")
        }
        var seen = Set<String>()
        var rows: [[String: Any]] = []
        for entry in citations + sourceOrder.compactMap({ sources[$0] }) {
            guard let url = entry["url"] as? String, seen.insert(url).inserted else { continue }
            var row = sources[url] ?? [:]
            if (row["title"] as? String)?.isEmpty != false {
                let title = entry["title"] as? String
                row["title"] = title?.isEmpty == false ? title : url
            }
            row["url"] = url
            row["date"] = row["published_at"]
            rows.append(row)
        }
        let results = try parseDeepSeekResponse(["results": rows], limit: limit).results
        return WebSearchProviderOutput(results: results,
            generatedAnswer: .bounded(provider: .deepseek, text: answer.joined(separator: "\n")))
    }

    /// Ark Responses objects are distinguishable from the direct search API
    /// and the original custom-endpoint envelopes by their response shape.
    private static func isArkResponse(_ object: [String: Any]) -> Bool {
        if object["object"] as? String == "response" { return true }
        if let output = object["output"] as? [[String: Any]], !output.isEmpty { return true }
        if let identifier = object["id"] as? String, identifier.hasPrefix("resp_") { return true }
        return false
    }

    private static func parseGenericResults(
        _ object: [String: Any],
        provider: WebSearchProviderKind,
        limit: Int
    ) throws -> [WebSearchResult] {
        let dictionaries = try resultDictionaries(object, provider: provider)
        return dictionaries.prefix(max(1, limit)).compactMap { item in
            let title = string(item, keys: ["title", "name", "Title"])
            let rawURL = string(item, keys: ["url", "link", "Url"])
            guard !title.isEmpty, let url = URL(string: rawURL), url.scheme == "https" || url.scheme == "http" else { return nil }
            // Excerpt priority preserves existing providers and adds Brave's
            // documented `description`. `extra_snippets` stays a SEPARATE,
            // bounded list and is never concatenated into the main excerpt.
            // Volcengine's direct API uses PascalCase Snippet/Summary; the
            // legacy custom endpoint keeps lower-case keys.
            let snippet = string(item, keys: [
                "snippet", "summary", "passage", "content", "text", "description",
                "Snippet", "Summary"
            ])
            let seed = "\(provider.rawValue)|\(url.absoluteString)"
            return WebSearchResult(
                title: title,
                url: url,
                snippet: String(snippet.prefix(4_000)),
                sourceName: sourceName(item),
                // Only explicit provider publication fields feed publishedAt.
                // Brave's `page_age` (published OR modified) and `age`
                // (relative) are surfaced separately and never relabeled.
                publishedAt: optionalString(item, keys: [
                    "date", "published_date", "publishedAt", "PublishTime", "publishedTime"
                ]),
                score: (item["score"] as? Double) ?? (item["RankScore"] as? Double),
                provider: provider,
                citationID: String(sha256Hex(Data(seed.utf8)).prefix(12)),
                extraSnippets: boundedStrings(item["extra_snippets"], maxCount: 5, maxCharacters: 1_000),
                pageAge: optionalString(item, keys: ["page_age"]),
                relativeAge: optionalString(item, keys: ["age"]),
                pageFetched: optionalString(item, keys: ["page_fetched"]),
                sourceProfileName: nestedString(item, parent: "profile", keys: ["long_name", "name"]),
                sourceProfileURL: nestedString(item, parent: "profile", keys: ["url"]),
                faviconURL: optionalString(item, keys: ["LogoUrl"])
                    ?? nestedString(item, parent: "meta_url", keys: ["favicon"]),
                displayPath: nestedString(item, parent: "meta_url", keys: ["path"]),
                contentState: .searchMetadataOnly
            )
        }
    }

    /// Ark Responses: citations live in `output[].content[].annotations[]`;
    /// the visible assistant text is a separate provider-generated answer and
    /// is never copied into citation snippets.
    private static func parseArkResponse(
        _ object: [String: Any],
        limit: Int
    ) throws -> WebSearchProviderOutput {
        if let error = object["error"], !(error is NSNull) {
            throw WebRetrievalError.invalidResponse(providerErrorMessage(error))
        }
        let status = (object["status"] as? String)?.lowercased()
        switch status {
        case nil, .some("completed"):
            break
        case .some("failed"):
            throw WebRetrievalError.invalidResponse("Ark Responses search failed")
        case .some("incomplete"):
            let reason = ((object["incomplete_details"] as? [String: Any])?["reason"] as? String)
                .map { " (\($0))" } ?? ""
            throw WebRetrievalError.invalidResponse(
                "Ark Responses search was incomplete\(reason)"
            )
        case .some(let value):
            throw WebRetrievalError.invalidResponse(
                "Ark Responses search returned status \(value)"
            )
        }

        var citations: [WebSearchResult] = []
        var answerParts: [String] = []
        var seenURLs = Set<String>()
        if let output = object["output"] as? [[String: Any]] {
            for item in output {
                guard item["type"] as? String == "message" else { continue }
                guard let content = item["content"] as? [[String: Any]] else { continue }
                for part in content {
                    guard part["type"] as? String == "output_text" else { continue }
                    if let text = part["text"] as? String, !text.isEmpty {
                        answerParts.append(text)
                    }
                    guard let annotations = part["annotations"] as? [[String: Any]] else {
                        continue
                    }
                    for annotation in annotations {
                        guard annotation["type"] as? String == "url_citation" else { continue }
                        guard let rawURL = annotation["url"] as? String,
                              let url = URL(string: rawURL),
                              ["http", "https"].contains(url.scheme?.lowercased() ?? "") else {
                            continue
                        }
                        guard let title = (annotation["title"] as? String)?
                            .trimmingCharacters(in: .whitespacesAndNewlines),
                            !title.isEmpty else {
                            // A citation without a title is not fabricated from
                            // its URL or from the answer text.
                            continue
                        }
                        let key = url.absoluteString.lowercased()
                        guard seenURLs.insert(key).inserted else { continue }
                        let snippet = (annotation["summary"] as? String) ?? ""
                        let seed = "volcengine|\(url.absoluteString)"
                        citations.append(WebSearchResult(
                            title: title,
                            url: url,
                            snippet: String(snippet.prefix(4_000)),
                            sourceName: annotation["site_name"] as? String,
                            publishedAt: annotation["publish_time"] as? String,
                            provider: .volcengine,
                            citationID: String(sha256Hex(Data(seed.utf8)).prefix(12)),
                            contentState: .searchMetadataOnly
                        ))
                    }
                }
            }
        }
        if answerParts.isEmpty, let text = object["output_text"] as? String {
            answerParts.append(text)
        }
        let answer = WebSearchProviderGeneratedAnswer.bounded(
            provider: .volcengine,
            text: answerParts.joined(separator: "\n\n")
        )
        return WebSearchProviderOutput(
            results: Array(citations.prefix(max(1, limit))),
            generatedAnswer: answer
        )
    }

    private static func providerErrorMessage(_ error: Any) -> String {
        if let dictionary = error as? [String: Any] {
            // Volcengine's gateway errors are PascalCase (Code/Message/CodeN);
            // existing providers keep their lowercase message first.
            let message = (dictionary["message"] as? String)
                ?? (dictionary["Message"] as? String)
            let code = (dictionary["code"] as? String)
                ?? (dictionary["Code"] as? String)
                ?? (dictionary["CodeN"] as? Int).map(String.init)
                ?? (dictionary["code"] as? Int).map(String.init)
                ?? (dictionary["CodeN"] as? Int64).map(String.init)
            if let message, !message.isEmpty {
                if let code, !code.isEmpty {
                    return "Provider error: \(code): \(String(message.prefix(512)))"
                }
                return "Provider error: \(String(message.prefix(512)))"
            }
            if let code, !code.isEmpty {
                return "Provider error: \(String(code.prefix(512)))"
            }
        }
        if let message = error as? String, !message.isEmpty {
            return "Provider error: \(String(message.prefix(512)))"
        }
        return "Provider returned an error response"
    }

    /// Source display name: existing flat keys keep priority; Brave's
    /// `profile`/`meta_url` objects are the documented fallback. Volcengine's
    /// direct API uses PascalCase SiteName.
    private static func sourceName(_ item: [String: Any]) -> String? {
        if let flat = optionalString(item, keys: ["siteName", "site", "source", "SiteName"]) {
            return flat
        }
        return nestedString(item, parent: "profile", keys: ["long_name", "name"])
            ?? nestedString(item, parent: "meta_url", keys: ["hostname"])
    }

    private static func nestedString(_ item: [String: Any], parent: String, keys: [String]) -> String? {
        guard let dictionary = item[parent] as? [String: Any] else { return nil }
        return optionalString(dictionary, keys: keys)
    }

    /// Bounded string list: count and per-entry characters are capped and
    /// empty entries dropped; an empty/invalid value yields nil (absent), not
    /// a fabricated placeholder.
    private static func boundedStrings(_ value: Any?, maxCount: Int, maxCharacters: Int) -> [String]? {
        guard let values = value as? [String] else { return nil }
        let bounded = values.prefix(maxCount).map { String($0.prefix(maxCharacters)) }.filter { !$0.isEmpty }
        return bounded.isEmpty ? nil : bounded
    }

    private static func resultDictionaries(
        _ object: [String: Any], provider: WebSearchProviderKind
    ) throws -> [[String: Any]] {
        if provider == .googleVertexAISearch {
            return try vertexWebsiteResults(object)
        }
        if provider == .jina {
            guard let results = object["data"] as? [[String: Any]] else {
                throw WebRetrievalError.invalidResponse("Jina Search response is missing the data array.")
            }
            return results
        }
        if provider == .tencentWSA,
           let response = object["Response"] as? [String: Any],
           let pages = response["Pages"] as? [String] {
            return pages.compactMap { value in
                guard let data = value.data(using: .utf8) else { return nil }
                return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            }
        }
        // Volcengine's direct search gateway (Agent Plan / Doubao Search and
        // any legacy custom endpoint mirroring it) returns the documented
        // PascalCase envelope `{ "ResponseMetadata": …, "Result": {
        // "ResultCount": …, "WebResults": [ WebItem ] } }`. None of the
        // generic paths below matches it, so real 200 responses decoded to
        // zero results and surfaced as "volcengine: empty result". Item
        // fields (Title/Url/Snippet/Summary/SiteName/PublishTime/LogoUrl)
        // already normalize through the shared PascalCase keys.
        let volcenginePaths: [[String]] = provider == .volcengine ? [["Result", "WebResults"]] : []
        let paths: [[String]] = volcenginePaths + [
            ["data", "webPages", "value"], ["webPages", "value"], ["web", "results"],
            ["data", "results"], ["results"], ["items"]
        ]
        for path in paths {
            var cursor: Any = object
            var valid = true
            for component in path {
                guard let dictionary = cursor as? [String: Any], let next = dictionary[component] else {
                    valid = false; break
                }
                cursor = next
            }
            if valid, let values = cursor as? [[String: Any]] { return values }
        }
        return []
    }

    private static func vertexWebsiteResults(_ object: [String: Any]) throws -> [[String: Any]] {
        // Google omits the repeated field for a successful search with no hits.
        guard let value = object["results"] else { return [] }
        guard let results = value as? [[String: Any]] else {
            throw WebRetrievalError.invalidResponse("Vertex AI Search returned an invalid results list.")
        }
        return results.compactMap { result in
            guard let document = result["document"] as? [String: Any],
                  let metadata = document["derivedStructData"] as? [String: Any],
                  let link = optionalString(metadata, keys: ["link", "url"]),
                  let url = URL(string: link), let host = url.host, !host.isEmpty,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  url.user == nil, url.password == nil else { return nil }
            let snippets = metadata["snippets"] as? [[String: Any]] ?? []
            let availableSnippet = snippets.first {
                optionalString($0, keys: ["snippet"]) != nil
                    && (optionalString($0, keys: ["snippet_status", "snippetStatus"]) ?? "SUCCESS") == "SUCCESS"
            }
            let snippet = availableSnippet.flatMap { optionalString($0, keys: ["snippet"]) }
                ?? optionalString(metadata, keys: ["description"]) ?? ""
            return [
                "title": optionalString(metadata, keys: ["title"]) ?? host,
                "url": link,
                "snippet": snippet.replacingOccurrences(of: "<b>", with: "").replacingOccurrences(of: "</b>", with: "")
            ]
        }
    }

    private static func string(_ dictionary: [String: Any], keys: [String]) -> String {
        optionalString(dictionary, keys: keys) ?? ""
    }

    private static func optionalString(_ dictionary: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = dictionary[key] as? String, !value.isEmpty { return value }
        }
        return nil
    }

    /// JSON numbers arrive as NSNumber; Bool is also an NSNumber and is
    /// explicitly excluded so a malformed `true` never becomes score 1.
    private static func number(_ value: Any?) -> Double? {
        guard let value, !(value is Bool),
              let number = value as? NSNumber else { return nil }
        return number.doubleValue
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let value, !(value is Bool),
              let number = value as? NSNumber else { return nil }
        return number.intValue
    }

    /// Ephemeral single-instance test transport. The frozen draft
    /// configuration and the in-memory supplied credential are captured only
    /// for this call: nothing is persisted, the credential never enters the
    /// Keychain or a log, and because exactly one resolver pair exists the
    /// service's ordered-failover loop can never reach another provider.
    /// Request construction, signing, SSRF policy and parsing are the real
    /// production paths, including the provider-specific Volcengine
    /// interface guards.
    public static func searchTest(
        configuration: WebSearchProviderConfiguration,
        credential: WebSearchCredential,
        text: String,
        maxResults: Int = 5
    ) async -> WebSearchTestOutcome {
        let service = WebSearchService(configurations: { [(configuration, credential)] })
        return await service.testSearch(
            configuration: configuration,
            credential: credential,
            text: text,
            maxResults: maxResults
        )
    }

    /// Test Search on this service for exactly one frozen draft. The query
    /// names the draft's provider id, so even a service that resolves other
    /// providers can never fall back to a different one: `search` filters to
    /// the requested provider and stops after the first attempt. Nothing is
    /// persisted; the supplied credential lives only for this call.
    func testSearch(
        configuration: WebSearchProviderConfiguration,
        credential: WebSearchCredential,
        text: String,
        maxResults: Int = 5
    ) async -> WebSearchTestOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return WebSearchTestOutcome(results: [], error: "empty query")
        }
        guard WebSearchService.isConfigured(configuration, credential: credential) else {
            return WebSearchTestOutcome(
                results: [],
                error: WebSearchTestOutcome.notConfiguredReason
            )
        }
        let query = WebSearchQuery(
            text: trimmed,
            maxResults: max(1, min(maxResults, 10)),
            requestedProvider: configuration.id.uuidString.lowercased()
        )
        do {
            let response = try await search(query)
            return WebSearchTestOutcome(results: Array(response.results.prefix(maxResults)), error: nil)
        } catch let WebRetrievalError.allProvidersFailed(failures) {
            if Self.isEmptyResultOnly(failures) {
                // The single attempted provider answered HTTP 2xx with zero
                // matches. That is "no results", not a provider failure: the
                // UI's no_results copy is accurate, and "All web search
                // providers failed" would hide a working credential behind
                // failure wording.
                return WebSearchTestOutcome(results: [], error: nil)
            }
            return WebSearchTestOutcome(results: [], error: WebRetrievalError
                .allProvidersFailed(failures).localizedDescription)
        } catch {
            return WebSearchTestOutcome(results: [], error: error.localizedDescription)
        }
    }

    /// True when the only recorded failure is the service's own
    /// "<kind>: empty result" tag: an HTTP-success envelope with zero
    /// results and no generated answer. Hard transport/HTTP errors are
    /// formatted differently ("<kind>: HTTP <status>" / localized error)
    /// and never match.
    static func isEmptyResultOnly(_ failures: [String]) -> Bool {
        failures.count == 1 && failures[0].hasSuffix(": empty result")
    }

    private static func deduplicate(_ results: [WebSearchResult], limit: Int) -> [WebSearchResult] {
        var seen = Set<String>()
        var output: [WebSearchResult] = []
        for result in results {
            var components = URLComponents(url: result.url, resolvingAgainstBaseURL: false)
            components?.fragment = nil
            let filteredQueryItems = components?.queryItems?.filter {
                !$0.name.lowercased().hasPrefix("utm_")
            }
            components?.queryItems = filteredQueryItems
            let key = (components?.url?.absoluteString ?? result.url.absoluteString).lowercased()
            guard seen.insert(key).inserted else { continue }
            output.append(result)
            if output.count >= max(1, limit) { break }
        }
        return output
    }
}

/// Provider requests start at fixed pinned hosts. There is no demonstrated
/// need for a search provider API to redirect anywhere, so every redirect is
/// revalidated with the strict public policy (fake-IP answers not honored)
/// and any cross-origin redirect — including same-host-different-port — is
/// rejected outright instead of being followed with API keys stripped.
/// Provider credentials (Authorization bearer, X-Subscription-Token,
/// X-api-key, X-TC-* signing headers) therefore never leave the origin.
private final class SearchProviderRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let validateDestination: @Sendable (URL) throws -> Void

    init(validateDestination: @escaping @Sendable (URL) throws -> Void) {
        self.validateDestination = validateDestination
        super.init()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let url = request.url,
              (try? validateDestination(url)) != nil,
              Self.origin(task.currentRequest?.url) == Self.origin(url) else {
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    private static func origin(_ url: URL?) -> String? {
        guard let url, let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else {
            return nil
        }
        return "\(scheme)://\(host):\(url.port ?? 443)"
    }
}

// MARK: - Professional dataset source (unified web.search selector)

/// Execution seam for web.search with source=professional. Production uses
/// the exact owned MCP client registered for the selected account; tests may
/// inject deterministic fakes. No generic HTTP API, remote-method argument or
/// cross-source fallback exists at this boundary.
public protocol WebSearchProfessionalExecuting: Sendable {
    /// Accounts frozen for THIS run, not a live lookup that could widen it.
    func instances(context: ToolContext) -> [WebSearchProfessionalInstance]

    /// Executes only the validated query string against the selected frozen
    /// account+generation. Arbitrary model JSON never crosses this seam.
    func execute(
        instance: WebSearchProfessionalInstance,
        query: String,
        context: ToolContext
    ) async throws -> ToolExecutionOutput

    func execute(
        instance: WebSearchProfessionalInstance,
        query: String,
        dataset: ProfessionalDatasetRequest?,
        context: ToolContext
    ) async throws -> ToolExecutionOutput
}

public extension WebSearchProfessionalExecuting {
    func execute(instance: WebSearchProfessionalInstance, query: String,
                 dataset: ProfessionalDatasetRequest?, context: ToolContext) async throws -> ToolExecutionOutput {
        guard dataset == nil else {
            throw FloeError.validationFailed("This professional account does not support dataset actions.")
        }
        return try await execute(instance: instance, query: query, context: context)
    }
}

/// Default executor over the SAME injected registry as MCP registration. The
/// private authority store owns the client closure, exact generation checks
/// and late-result suppression; no credential is copied or migrated.
public struct MCPRegistryProfessionalSearchExecutor: WebSearchProfessionalExecuting {
    private let registry: ToolRunnerRegistry

    public init(registry: ToolRunnerRegistry = .shared) {
        self.registry = registry
    }

    public func instances(context: ToolContext) -> [WebSearchProfessionalInstance] {
        guard let authority = context.professionalSearchAuthority,
              authority.isBound(to: registry),
              authority.allowsProfessionalSource else { return [] }
        return authority.accounts
    }

    public func execute(
        instance: WebSearchProfessionalInstance,
        query: String,
        context: ToolContext
    ) async throws -> ToolExecutionOutput {
        return try await execute(instance: instance, query: query, dataset: nil, context: context)
    }

    public func execute(instance: WebSearchProfessionalInstance, query: String,
                        dataset: ProfessionalDatasetRequest?, context: ToolContext) async throws -> ToolExecutionOutput {
        guard let authority = context.professionalSearchAuthority else {
            throw WebSearchProfessionalError.authorityUnavailable
        }
        return try await ProfessionalSearchAuthority.execute(
            registry: registry, authority: authority, account: instance,
            query: query, dataset: dataset, context: context
        )
    }
}

/// Deterministic account selection for the professional source. An explicit
/// selector must match exactly one registered account; several accounts
/// without a selector are an explicit choice the model has to make. There is
/// never an implicit first-match, cross-account or cross-channel fallback.
public enum WebSearchProfessionalRouting {
    public static func selectInstance(
        _ instances: [WebSearchProfessionalInstance],
        requestedProvider: String?
    ) throws -> WebSearchProfessionalInstance {
        guard !instances.isEmpty else {
            throw WebSearchProfessionalError.notConfigured
        }
        guard let requested = requestedProvider?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !requested.isEmpty else {
            guard instances.count == 1 else {
                throw WebSearchProfessionalError.ambiguousSelection(
                    instances.map(\.displayName)
                )
            }
            return instances[0]
        }
        let needle = requested.lowercased()
        // Only public account identity is selectable. A retired internal alias
        // is neither a provider selector nor an authorization route.
        let matches = instances.filter {
            $0.serverID.uuidString.lowercased() == needle
                || $0.displayName.lowercased() == needle
        }
        guard !matches.isEmpty else {
            throw WebSearchProfessionalError.providerNotFound(requested)
        }
        guard matches.count == 1 else {
            throw WebSearchProfessionalError.ambiguousSelection(
                matches.map(\.displayName)
            )
        }
        return matches[0]
    }
}
