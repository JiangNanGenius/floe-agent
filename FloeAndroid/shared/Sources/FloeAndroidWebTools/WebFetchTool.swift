import Foundation
import FloeCore
import FloeTools

public struct WebFetchTool: AgentTool {
    public struct Arguments: Decodable, Sendable {
        public var url: String
        public var maxCharacters: Int?
        public var timeout: Double?
        public var localNetwork: Bool?
    }

    public static let name = "web.fetch"
    public static let toolDescription =
        "Fetch readable HTML, JSON or text without opening the browser. Prefer this over network.http when the goal is reading page content as text rather than issuing a raw request with custom method/headers/body. Public targets require HTTPS; for user-requested LAN diagnostics, set localNetwork=true to allow local HTTP URLs. Every redirect is revalidated; credential URLs and metadata endpoints are blocked. Returns source metadata and a browserFallback reason for binary, interactive or insufficient content."
    public static let parametersJSON = #"""
    {"type":"object","properties":{
      "url":{"type":"string","description":"HTTPS URL, or local HTTP URL for user-requested diagnostics"},
      "localNetwork":{"type":"boolean","description":"Enable only for a local-network target requested by the user"},
      "maxCharacters":{"type":"integer","minimum":1000,"maximum":200000,"description":"Preview limit, also subject to context budget."},
      "timeout":{"type":"number","minimum":1,"maximum":120}
    },"required":["url"],"additionalProperties":false}
    """#
    public static let riskLabels: Set<RiskLabel> = [.networkAccess]
    public static let isSideEffecting = false
    public static let toolEffect: ToolEffect = .readOnly

    private let service: HTTPRequestService
    public init(service: HTTPRequestService = HTTPRequestService()) { self.service = service }

    public func validate(_ args: Arguments) throws {
        guard let url = URL(string: args.url) else {
            throw FloeError.validationFailed("url must be a valid HTTP or HTTPS URL")
        }
        if args.localNetwork == true { try DiagnosticNetworkTargetPolicy.validate(url) }
        else { try PublicNetworkTargetPolicy.validate(url) }
    }

    public func execute(_ args: Arguments, context: ToolContext) async throws -> ToolExecutionOutput {
        try context.cancellation.throwIfCancelled()
        guard let url = URL(string: args.url) else { throw FloeError.validationFailed("invalid URL") }
        // Per-run boundary (temporary chat is public-web-only): refuse the
        // LAN opt-in and every non-public target here even when ordinary
        // policy would allow them. The public transport revalidates every
        // redirect through the same policy, so DNS/redirect rebinding cannot
        // widen the boundary mid-request. Ordinary authorized LAN fetches
        // (publicWebOnly=false) keep the diagnostic path unchanged.
        if context.publicWebOnly {
            guard args.localNetwork != true else {
                throw FloeError.validationFailed("Temporary chats can only fetch public web targets")
            }
            try PublicNetworkTargetPolicy.validate(url)
        } else if args.localNetwork == true {
            try DiagnosticNetworkTargetPolicy.validate(url)
        } else {
            try PublicNetworkTargetPolicy.validate(url)
        }
        let startedAt = Date()
        let traceID = UUID().uuidString
        let maxCharacters = max(1_000, min(args.maxCharacters ?? 80_000, 200_000))
        FloeLogger(category: .tools).info(
            "webFetchStarted trace=\(traceID) host=\(url.host ?? "none") maxCharacters=\(maxCharacters) timeoutSeconds=\(Int(args.timeout ?? 30))"
        )
        let response: HTTPResponse
        do {
            let transport = args.localNetwork == true ? HTTPRequestService(allowsPrivateNetwork: true) : service
            response = try await transport.fetchText(url: url, timeout: args.timeout ?? 30)
        } catch {
            let nsError = error as NSError
            FloeLogger(category: .tools).warning(
                "webFetchFailed trace=\(traceID) host=\(url.host ?? "none") domain=\(nsError.domain) code=\(nsError.code) durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))"
            )
            throw error
        }
        try context.cancellation.throwIfCancelled()
        let output = try Self.output(response, url: url, maxCharacters: maxCharacters)
        FloeLogger(category: .tools).info(
            "webFetchFinished trace=\(traceID) status=\(response.statusCode) truncated=\(output.capturedOutputTruncated) durationMs=\(Int(Date().timeIntervalSince(startedAt) * 1_000))"
        )
        return output
    }

    static func output(_ response: HTTPResponse, url: URL, maxCharacters: Int) throws -> ToolExecutionOutput {
        var result = try WebFetchPage.output(
            body: response.body, statusCode: response.statusCode,
            contentType: response.contentType, url: response.finalURL ?? url.absoluteString,
            truncated: response.truncated, format: .text, startCharacter: 0,
            maxCharacters: min(maxCharacters, 2_000)
        )
        // Keep Android's existing binary fallback vocabulary. Do not rewrite
        // user text or expose binary bytes, even if they resemble HTML.
        if result.summary.contains("\"binary_use_browser_download\""),
           var metadata = try JSONSerialization.jsonObject(with: Data(result.summary.utf8)) as? [String: Any],
           metadata["browserFallback"] as? String == "binary_use_browser_download" {
            metadata["browserFallback"] = "binary_use_network_download"
            metadata["title"] = ""
            let data = try JSONSerialization.data(withJSONObject: metadata, options: [.sortedKeys])
            return ToolExecutionOutput(summary: String(decoding: data, as: UTF8.self),
                                       fullOutputSHA256: FloeDigest.sha256Hex(data),
                                       exitStatus: result.exitStatus, capturedOutputTruncated: true)
        }
        // Preserve the whole admitted capture before the runtime's 4K summary.
        if result.capturedOutput == nil, result.summary.count > 4096 {
            result.capturedOutput = result.summary
        }
        return result
    }
}
