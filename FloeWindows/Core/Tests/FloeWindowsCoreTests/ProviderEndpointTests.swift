// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import XCTest
@testable import FloeProviders
@testable import FloeWindowsCore

final class ProviderEndpointTests: XCTestCase {
    func testRequestBeforeTransport() throws {
        let origin = "https://gateway.example.invalid:8443"
        let cases: [(WireProvider, String, String)] = [
            (.chat, "/proxy/v1", "/proxy/v1/chat/completions"),
            (.responses, "/proxy/v1/", "/proxy/v1/responses"),
            (.anthropic, "", "/v1/messages"),
            (.anthropic, "/v1", "/v1/messages"),
            (.anthropic, "/team", "/team/v1/messages"),
            (.anthropic, "/team/v1/", "/team/v1/messages"),
            (.anthropic, "/tenant%2Fname/v1", "/tenant%2Fname/v1/messages"),
            (.anthropic, "/v10", "/v10/v1/messages")
        ]
        for (endpoint, base, expected) in cases {
            let (provider, model) = HostRunService.profiles(
                endpoint: endpoint, baseURL: try XCTUnwrap(URL(string: origin + base)), name: "qa-text")
            let input = ProviderStreamRequest(provider: provider, model: model, messages: [("user", "Reply with OK.")])
            switch endpoint {
            case .chat:
                let body = try OpenAIChatCompletionsAdapter().prepareBody(from: input).data
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: Any])
                XCTAssertNil(fields["max_tokens"])
                XCTAssertNil(fields["max_completion_tokens"])
                XCTAssertEqual(fields["stream"] as? Bool, true)
                XCTAssertEqual((fields["stream_options"] as? [String: Bool])?["include_usage"], true)
            case .responses:
                XCTAssertNil(OpenAIResponsesAdapter().buildBody(from: input).maxOutputTokens)
            case .anthropic:
                XCTAssertEqual(AnthropicMessagesAdapter().buildBody(from: input).maxTokens, 8_192)
            }
            for key in ["", "synthetic"] {
                let credentials = HostRunService.credentials(key)
                let request: URLRequest
                switch endpoint {
                case .chat:
                    request = try OpenAIChatCompletionsAdapter().buildURLRequest(request: input, credentials: credentials)
                case .responses:
                    request = try OpenAIResponsesAdapter().buildURLRequest(request: input, credentials: credentials)
                case .anthropic:
                    request = try AnthropicMessagesAdapter().buildURLRequest(request: input, credentials: credentials)
                }
                XCTAssertEqual(request.url?.absoluteString, origin + expected)
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "text/event-stream")
                XCTAssertEqual(request.value(forHTTPHeaderField: "anthropic-version"), endpoint == .anthropic ? "2023-06-01" : nil)
                XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"),
                               endpoint != .anthropic && !key.isEmpty ? "Bearer " + key : nil)
                XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"),
                               endpoint == .anthropic && !key.isEmpty ? key : nil)
            }
        }
    }
}
