// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import FloeProviders
import FloeCore

/// A text turn uses the same provider wire types and SSE parser as the app.
/// Only explicit messages are sent. No workspace reads or tool dispatch.
public struct FloeLinuxChatWorkload: FloeLinuxWorkload {
    public enum API: String, Codable, Sendable { case openai, anthropic }
    public struct Turn: Codable, Sendable {
        public let prompt: String
        public let reply: String
    }
    public struct Transcript: FloeLinuxWorkloadResult {
        public let api: API
        public let endpointDigest: String
        public let model: String
        public let parentRunID: UUID?
        public let turns: [Turn]
    }

    public let identifier = "chat"
    let continuingTaskID: UUID?
    private let request: URLRequest
    private let api: API
    private let prompt: String
    private let model: String
    private let endpointDigest: String
    private let history: [Turn]
    private let parentRunID: UUID?
    private let delta: @Sendable (String) -> Void

    public init(api: API, endpoint: String, model: String, key: String?, prompt: String,
                layout: FloeLinuxStateLayout, previous: FloeLinuxResultsReport? = nil,
                delta: @escaping @Sendable (String) -> Void = { _ in }) throws {
        guard let url = URL(string: endpoint), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
              url.scheme == "https" || (url.scheme == "http" && ["127.0.0.1", "[::1]", "::1"].contains(host))
        else { throw FloeLinuxHostError.usage("use an HTTPS endpoint or loopback HTTP without credentials or query") }
        guard !model.isEmpty, model.utf8.count <= 512, !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= 256 * 1024,
              key?.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw FloeLinuxHostError.usage("invalid model, prompt or credential")
        }
        let digest = FloeDigest.sha256Hex(Data(url.absoluteString.utf8))
        var turns: [Turn] = []
        if let previous {
            guard previous.runRef.workload == "chat", previous.runRef.owner == layout.owner,
                  previous.runRef.workspace == layout.workspace, previous.envelope.conclusion == .completed,
                  let body = previous.envelope.workloadResultJSON,
                  let saved = try? JSONDecoder().decode(Transcript.self, from: Data(body.utf8)),
                  saved.api == api, saved.endpointDigest == digest, saved.model == model else {
                throw FloeLinuxHostError.usage("resume requires a completed chat with the same owner, workspace, endpoint and model")
            }
            turns = saved.turns
        }
        guard turns.count < 64 else { throw FloeLinuxHostError.usage("start a new chat after 64 turns") }
        self.api = api
        self.model = model
        self.prompt = prompt
        self.endpointDigest = digest
        self.delta = delta
        history = turns
        parentRunID = previous?.runRef.runID
        continuingTaskID = previous?.runRef.taskID
        var messages = turns.flatMap { [("user", $0.prompt), ("assistant", $0.reply)] }
        messages.append(("user", prompt))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        switch api {
        case .openai:
            if let key, !key.isEmpty { request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            request.httpBody = try JSONEncoder().encode(ChatRequest(model: model,
                messages: messages.map { .init(role: $0.0, content: $0.1) }, streamOptions: nil))
        case .anthropic:
            if let key, !key.isEmpty { request.setValue(key, forHTTPHeaderField: "x-api-key") }
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            request.httpBody = try JSONEncoder().encode(AnthropicRequest(model: model, maxTokens: 4096,
                messages: messages.map { .init(role: $0.0, content: [.text($0.1)]) }))
        }
        guard (request.httpBody?.count ?? 0) <= 2 * 1024 * 1024 else {
            throw FloeLinuxHostError.usage("chat exceeds 2 MiB, start a new chat")
        }
        self.request = request
    }

    public func run(_ context: FloeLinuxWorkloadContext) async -> FloeLinuxWorkloadOutcome {
        if context.isCancelled() || context.timedOut { return .cancelled(reason: "cancelled before sending") }
        context.reportProgress("requesting reply", [:])
        let receiver = ChatReceiver(api: api, delta: delta)
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = max(1, context.deadline?.timeIntervalSinceNow ?? 300)
        let session = URLSession(configuration: config, delegate: receiver, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        if context.isCancelled() { return .cancelled(reason: "cancelled before sending") }
        task.resume()
        while !receiver.finished {
            if context.isCancelled() || context.timedOut || Task.isCancelled {
                task.cancel()
                await receiver.waitForCompletion()
                return .cancelled(reason: context.timedOut ? "deadline expired" : "cancelled by request")
            }
            try? await Task.sleep(for: .milliseconds(50))
        }
        if context.isCancelled() || context.timedOut {
            return .cancelled(reason: context.timedOut ? "deadline expired" : "cancelled by request")
        }
        if let failure = receiver.failure { return .failed(detail: failure) }
        let result = Transcript(api: api, endpointDigest: endpointDigest, model: model, parentRunID: parentRunID,
                                turns: history + [Turn(prompt: prompt, reply: receiver.text)])
        return .completed(result: result)
    }
}

/// The session's serial delegate queue owns all mutations. The host reads
/// result fields only after the completion barrier, including on cancellation.
private final class ChatReceiver: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let api: FloeLinuxChatWorkload.API
    private let delta: @Sendable (String) -> Void
    private let completion = DispatchGroup()
    private var parser = SSEParser()
    private var bytes = 0
    private var stopped = false
    private var ended = false
    private(set) var failure: String?
    private(set) var text = ""
    var finished: Bool { completion.wait(timeout: .now()) == .success }

    init(api: FloeLinuxChatWorkload.API, delta: @escaping @Sendable (String) -> Void) {
        self.api = api
        self.delta = delta
        completion.enter()
    }

    func waitForCompletion() async {
        await withCheckedContinuation { continuation in
            completion.notify(queue: .global()) { continuation.resume() }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            failure = "provider HTTP \(status)"
            completionHandler(.cancel)
            return
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard failure == nil else { return }
        bytes += data.count
        guard bytes <= 8 * 1024 * 1024 else {
            failure = "provider stream exceeds 8 MiB"
            dataTask.cancel()
            return
        }
        do { try consume(parser.feed(data)) }
        catch {
            failure = "invalid or unsupported provider stream"
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        defer { completion.leave() }
        guard failure == nil else { return }
        guard error == nil else { failure = "provider connection failed"; return }
        do { try consume(parser.finish()) }
        catch { failure = "invalid provider stream"; return }
        if !ended || !stopped || text.isEmpty { failure = "incomplete provider reply" }
    }

    private func consume(_ events: [SSEEvent]) throws {
        let invalid = FloeLinuxHostError.workloadFailed("unexpected response")
        for event in events {
            guard !ended, event.event != "error" else { throw invalid }
            let data = Data(event.data.utf8)
            switch api {
            case .openai:
                if event.data == "[DONE]" { ended = true; continue }
                let chunk = try JSONDecoder().decode(ChatChunk.self, from: data)
                for choice in chunk.choices where choice.index == 0 {
                    guard !stopped, choice.delta.toolCalls?.isEmpty != false else { throw invalid }
                    if let value = choice.delta.content { try append(value) }
                    if let reason = choice.finishReason {
                        guard reason == "stop" else { throw invalid }
                        stopped = true
                    }
                }
            case .anthropic:
                // message_delta often contains output_tokens only. The shared
                // usage DTO requires both counters, so read just its stop field.
                struct Header: Decodable {
                    struct Delta: Decodable { let stop_reason: String? }
                    let type: String
                    let delta: Delta?
                }
                let header = try JSONDecoder().decode(Header.self, from: data)
                if header.type == "message_delta" {
                    guard let reason = header.delta?.stop_reason, ["end_turn", "stop_sequence"].contains(reason) else { throw invalid }
                    stopped = true
                    continue
                }
                switch try JSONDecoder().decode(AnthropicStreamEvent.self, from: data) {
                case .textDelta(_, let value):
                    guard !stopped else { throw invalid }
                    try append(value)
                case .contentBlockStart(_, let type, _, _) where type == "tool_use": throw invalid
                case .error, .inputJSONDelta: throw invalid
                case .messageStop: ended = true
                default: break
                }
            }
        }
    }

    private func append(_ value: String) throws {
        guard text.utf8.count + value.utf8.count <= 1024 * 1024 else {
            throw FloeLinuxHostError.workloadFailed("reply exceeds 1 MiB")
        }
        text += value
        if !value.isEmpty { delta(value) }
    }
}
