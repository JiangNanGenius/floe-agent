// SPDX-License-Identifier: MPL-2.0
import Foundation
import Crypto
import FloeProviders

extension HostRunService {
    private struct Discovery: Decodable {
        let provider: WireProvider
        let baseUrl, key: String
    }

    // No user data, history or execution tools are accepted by this one-shot operation.
    public static func linuxModels(_ data: Data) async throws -> String {
        let req = try JSONDecoder().decode(Discovery.self, from: data)
        guard let url = URL(string: req.baseUrl), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1","::1","[::1]"].contains(host))
        else { throw URLError(.badURL) }
        let (profile, _) = profiles(endpoint: req.provider, baseURL: url, name: "discovery")
        let adapter: any ProviderAdapter
        switch req.provider {
        case .chat: adapter = OpenAIChatCompletionsAdapter()
        case .responses: adapter = OpenAIResponsesAdapter()
        case .anthropic: adapter = AnthropicMessagesAdapter()
        }
        let rows = try await adapter.listModels(provider: profile, credentials: credentials(req.key))
        let ids = rows.filter { $0.capabilities.contains(.text) }.map(\.remoteModelID)
        return String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
    }

    public static func verifyHub(_ data: Data) throws -> Bool {
        // The first 64 bytes are the detached signature of the remaining bytes.
        guard data.count > 64, let raw = Data(base64Encoded: "qOMhhkiyMpw1tWRgbuNH79PjlL6nynbFGqBxeNX2Hco=")
        else { return false }
        let key = try Curve25519.Signing.PublicKey(rawRepresentation: raw)
        return key.isValidSignature(data.prefix(64), for: data.dropFirst(64))
    }
}
