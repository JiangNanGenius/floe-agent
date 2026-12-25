// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import FloeCore
import FloeModels
import FloeTransport

// In the provider module to call the same internal request builders as the
// app, without running diagnostic logging, retries or early completion.
package enum TemporaryFailure: String, Error {
    case invalidRequest, providerFailure, unauthorized, rateLimited, tooLarge, timeout, disconnected
}

extension ProviderStreamRequest {
    func temporaryRequest(_ credentials: ProviderCredentials) throws -> URLRequest {
        guard ephemeralTransport else { throw TemporaryFailure.invalidRequest }
        var req: URLRequest
        let body: Data
        switch provider.wireProtocol {
        case .openAIChatCompletions:
            let adapter = OpenAIChatCompletionsAdapter()
            req = try adapter.buildURLRequest(request: self, credentials: credentials)
            body = try adapter.prepareBody(from: self).data
        case .openAIResponses:
            let adapter = OpenAIResponsesAdapter()
            req = try adapter.buildURLRequest(request: self, credentials: credentials)
            body = try ProviderWireEncoder.encode(adapter.buildBody(from: self))
        case .anthropicMessages:
            let adapter = AnthropicMessagesAdapter()
            req = try adapter.buildURLRequest(request: self, credentials: credentials)
            body = try ProviderWireEncoder.encode(adapter.buildBody(from: self))
        }
        // Keep the intentionally small text-only envelope. No ordinary
        // conversation options, cache hints, metadata or reasoning history.
        guard let encoded = try JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            throw TemporaryFailure.invalidRequest
        }
        let input = provider.wireProtocol == .openAIResponses ? "input" : "messages"
        var fields = encoded.filter { ["model", "stream", input, "tools"].contains($0.key) }
        if toolSchemas.isEmpty { fields.removeValue(forKey: "tools") }
        if replayedToolPairs.isEmpty {
            fields[input] = messages.map { ["role": $0.role, "content": $0.content] }
        }
        if provider.wireProtocol == .anthropicMessages { fields["max_tokens"] = 4096 }
        else { fields["store"] = false }
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        req.httpBody = try JSONSerialization.data(withJSONObject: fields, options: [.withoutEscapingSlashes])
        guard (req.httpBody?.count ?? 0) <= 4 << 20 else { throw TemporaryFailure.tooLarge }
        return req
    }

    // One transfer. The owner alone may start another round after admitting
    // every native tool call and supplying its matching result.
    package func temporaryTurn(credentials: ProviderCredentials, textOnly: Bool,
                               emit: @Sendable (String) -> Void) async throws -> [ToolCall] {
        var request = try temporaryRequest(credentials)
        let config = ProviderTransport.ephemeralSession.configuration
        request.timeoutInterval = textOnly ? 45 : 180
        config.timeoutIntervalForResource = textOnly ? 115 : 180
        let session = StreamingTransport.makeSession(configuration: config, refuseAllRedirects: true)
        defer { session.invalidateAndCancel() }
        let stream = try StreamingTransport.stream(request, via: session, maxBufferedBytes: (textOnly ? 8 : 4) << 20,
                                                   coalesceFragments: true)
        defer { stream.cancelOwned() }
        let response = try await stream.httpResponse()
        switch response.statusCode {
        case 401, 403: throw TemporaryFailure.unauthorized
        case 429: throw TemporaryFailure.rateLimited
        case 200 where response.mimeType?.lowercased() == "text/event-stream": break
        default: throw TemporaryFailure.providerFailure
        }
        var parser = SSEParser()
        var boundary = TemporaryBoundary(chat: ChatCompletionStreamBoundary(request: self))
        var calls: [ToolCall] = []
        var useful = false
        var line = Data()
        var received = 0, eventSize = 0, reply = 0
        for try await part in stream {
            try Task.checkCancellation()
            var rest = part[...]
            while !rest.isEmpty {
                let end = rest.firstIndex(of: 10).map { rest.index(after: $0) } ?? rest.endIndex
                let next = rest[..<end]
                received += next.count
                eventSize += next.count
                line.append(next)
                rest = rest[end...]
                guard received <= (textOnly ? 8 : 4) << 20, eventSize <= 512 << 10, line.count <= 256 << 10 else {
                    throw TemporaryFailure.tooLarge
                }
                guard line.last == 10 else { continue }
                let content = line.dropLast(line.dropLast().last == 13 ? 2 : 1)
                guard !content.contains(13), String(data: content, encoding: .utf8) != nil else {
                    throw TemporaryFailure.providerFailure
                }
                if content.isEmpty { eventSize = 0 }
                let frames = parser.feed(line)
                line.removeAll(keepingCapacity: true)
                for frame in frames {
                    for event in try boundary.consume(frame, request: self) {
                        switch event {
                        case .error: throw TemporaryFailure.providerFailure
                        case .textDelta(let delta):
                            let text = delta.text
                            reply += textOnly ? text.utf8.count : text.utf16.count
                            guard !text.contains("\0"), reply <= (textOnly ? 128 : 256) << 10 else {
                                throw TemporaryFailure.tooLarge
                            }
                            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { useful = true }
                            if !text.isEmpty { emit(text) }
                        case .toolRequest(var call):
                            call.toolName = CompatToolNames.canonicalName(call.toolName, request: self)
                            guard !textOnly, calls.count < 6, allToolNames.contains(call.toolName),
                                  call.argumentsJSON.count <= 8192 else { throw TemporaryFailure.providerFailure }
                            calls.append(call)
                        case .completed, .toolResult, .usage, .reasoningSummary: break
                        }
                    }
                    if boundary.done {
                        guard useful || !calls.isEmpty else { throw TemporaryFailure.providerFailure }
                        return calls
                    }
                }
            }
        }
        throw TemporaryFailure.disconnected
    }
}

// Only a real transport terminator finishes the turn. AgentEvent.completed
// may be emitted earlier for a stop reason or an incomplete response.
private struct TemporaryBoundary {
    var chat: ChatCompletionStreamBoundary
    var anthropic = WireTranslator.AnthropicAggregator()
    var blocks = [Int: String]()
    var stopped = false
    var done = false

    mutating func consume(_ frame: SSEEvent, request: ProviderStreamRequest) throws -> [AgentEvent] {
        let bad = TemporaryFailure.providerFailure
        guard frame.event != "error" else { throw bad }
        if request.provider.wireProtocol == .openAIChatCompletions,
           frame.data.trimmingCharacters(in: .whitespacesAndNewlines) == "[DONE]" {
            done = true
            return chat.finish()
        }
        let bytes = Data(frame.data.utf8)
        guard let raw = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
              raw["error"] == nil || raw["error"] is NSNull else { throw bad }
        let type = raw["type"] as? String ?? frame.event
        guard frame.event.isEmpty || frame.event == "message" || frame.event == type else { throw bad }
        let tools = !request.toolSchemas.isEmpty
        let decoder = JSONDecoder()
        switch request.provider.wireProtocol {
        case .openAIChatCompletions:
            guard let choices = raw["choices"] as? [[String: Any]], choices.count <= 1 else { throw bad }
            guard let choice = choices.first else { return [] }
            let delta = choice["delta"] as? [String: Any]
            guard !stopped, delta?["function_call"] == nil, delta?["refusal"] == nil || delta?["refusal"] is NSNull else { throw bad }
            // A single unindexed choice and a final usage-only frame
            // are valid on text gateways. Never merge multiple choices.
            var canonical = choice
            if canonical["index"] == nil { canonical["index"] = 0 }
            if canonical["delta"] == nil { canonical["delta"] = [:] as [String: Any] }
            let chunk = try decoder.decode(ChatChunk.self, from:
                JSONSerialization.data(withJSONObject: ["choices": [canonical]]))
            guard let item = chunk.choices.first, item.index == 0,
                  item.delta.role == nil || item.delta.role == "assistant",
                  tools || (item.delta.toolCalls ?? []).isEmpty else { throw bad }
            if let reason = item.finishReason {
                guard reason == "stop" || (tools && reason == "tool_calls") else { throw bad }
                stopped = true
            }
            return chat.consume(chunk)
        case .openAIResponses:
            guard type.hasPrefix("response."), !type.hasPrefix("response.refusal."),
                  !["response.incomplete", "response.failed", "response.cancelled"].contains(type),
                  tools || !type.contains("_call") else { throw bad }
            func allowed(_ item: [String: Any]) -> Bool {
                guard let kind = item["type"] as? String else { return false }
                return kind == "message" || kind == "reasoning" || (tools && kind == "function_call")
            }
            if type == "response.completed" {
                if let value = raw["response"] {
                    guard let response = value as? [String: Any],
                          response["status"] == nil || response["status"] as? String == "completed",
                          response["error"] == nil || response["error"] is NSNull,
                          let output = (response["output"] ?? []) as? [[String: Any]],
                          output.allSatisfy(allowed) else { throw bad }
                }
                done = true
                return []
            }
            if type == "response.output_item.added" || type == "response.output_item.done" {
                guard let item = raw["item"] as? [String: Any], allowed(item) else { throw bad }
                if item["type"] as? String != "function_call" { return [] }
            }
            let event = try decoder.decode(ResponsesStreamEvent.self, from: bytes)
            if case .unknown = event { return [] } // avoid the ordinary diagnostics logger
            return WireTranslator.translate(event)
        case .anthropicMessages:
            let event = try decoder.decode(AnthropicStreamEvent.self, from: bytes)
            switch event {
            case .unknown: return []
            case .error: throw bad
            case .messageStop:
                guard blocks.isEmpty else { throw TemporaryFailure.disconnected }
                done = true
            case let .messageDelta(reason, _):
                if let reason {
                    guard ["end_turn", "stop_sequence"].contains(reason) || (tools && reason == "tool_use") else { throw bad }
                    stopped = true
                }
            case let .contentBlockStart(index, kind, _, _):
                guard !stopped, blocks.count < 64, blocks[index] == nil,
                      ["text", "thinking", "redacted_thinking"].contains(kind) || (tools && kind == "tool_use")
                else { throw bad }
                blocks[index] = kind
                if kind == "text", let block = raw["content_block"] as? [String: Any],
                   let initial = block["text"] as? String, !initial.isEmpty {
                    return [.textDelta(.init(text: initial))]
                }
            case let .textDelta(index, _): guard !stopped, blocks[index] == "text" else { throw bad }
            case let .inputJSONDelta(index, _): guard tools, !stopped, blocks[index] == "tool_use" else { throw bad }
            case let .contentBlockStop(index): guard blocks.removeValue(forKey: index) != nil else { throw bad }
            default: break
            }
            return WireTranslator.translate(event, aggregator: &anthropic)
        }
    }
}
