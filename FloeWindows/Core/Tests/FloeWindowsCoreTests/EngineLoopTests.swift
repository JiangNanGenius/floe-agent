// FloeWindowsCoreTests — offline engine tests through the adapter seam.
//
// ScriptAdapter replays one canned AgentEvent script per request and records
// every ProviderStreamRequest. This exercises the real streaming tool loop
// (rounds, tool waits, replayed pairs, cancellation) with zero network.

import XCTest
import Foundation
import FloeCore
import FloeModels
import FloeProviders
@testable import FloeWindowsCore

final class EngineLoopTests: XCTestCase {

    /// Reference box so the value-typed adapter can share scripts/recording.
    /// All mutation happens in synchronous locked helpers (callable from
    /// both the sync adapter entry point and async test code).
    final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var scripts: [[AgentEvent]] = []
        private var requests: [ProviderStreamRequest] = []
        private var delayNanoseconds: UInt64 = 1_000_000

        func install(scripts: [[AgentEvent]], delayNanoseconds: UInt64 = 1_000_000) {
            lock.lock()
            self.scripts = scripts
            self.requests = []
            self.delayNanoseconds = delayNanoseconds
            lock.unlock()
        }

        func nextScript(for request: ProviderStreamRequest) -> [AgentEvent] {
            lock.lock()
            defer { lock.unlock() }
            let index = min(requests.count, max(scripts.count - 1, 0))
            requests.append(request)
            return scripts.isEmpty ? [] : scripts[index]
        }

        func currentDelay() -> UInt64 {
            lock.lock()
            defer { lock.unlock() }
            return delayNanoseconds
        }

        func recordedRequests() -> [ProviderStreamRequest] {
            lock.lock()
            defer { lock.unlock() }
            return requests
        }
    }

    struct ScriptAdapter: ProviderAdapter {
        var protocolKind: ModelProtocol = .openAIChatCompletions
        let box: Box
        var cancelAtEnd = false

        func stream(
            request: ProviderStreamRequest,
            credentials: ProviderCredentials
        ) -> AsyncThrowingStream<AgentEvent, Error> {
            let events = box.nextScript(for: request)
            let delay = box.currentDelay()
            return AsyncThrowingStream { continuation in
                Task {
                    for event in events {
                        try? await Task.sleep(nanoseconds: delay)
                        continuation.yield(event)
                    }
                    if cancelAtEnd { continuation.finish(throwing: CancellationError()) }
                    else { continuation.finish() }
                }
            }
        }

        func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }
        func testConnection(provider: ProviderProfile, credentials: ProviderCredentials) async throws {}
    }

    /// Mutable capture target for the strict-concurrency consumer tasks.
    final class Collector: @unchecked Sendable {
        var events: [ProviderRunEngine.Event] = []
        var toolCallID: String?
        var sawFirstDelta = false
        var texts: [String] = []
    }

    private func makeCall(id: String, name: String, arguments: String) -> ToolCall {
        try! ToolCall(id: id, toolName: name, argumentsJSON: Data(arguments.utf8), scope: .local)
    }

    private func makeBox(_ scripts: [[AgentEvent]]) -> Box {
        let box = Box()
        box.install(scripts: scripts)
        return box
    }

    private func makeConfiguration(adapter: any ProviderAdapter) -> ProviderRunEngine.Configuration {
        let provider = ProviderProfile(
            kind: .custom,
            wireProtocol: .openAIChatCompletions,
            baseURL: URL(string: "https://api.example.com/v1")!,
            allowsPlainHTTP: false
        )
        let model = ModelProfile(
            providerID: provider.id,
            remoteModelID: "test-model",
            displayName: "test-model",
            limits: ModelLimits(contextTokens: 100_000, maxOutputTokens: 4_096),
            capabilities: [.text, .tools]
        )
        return ProviderRunEngine.Configuration(
            runID: "run-test",
            provider: provider,
            model: model,
            credentials: ProviderCredentials(apiKey: "sk-test"),
            messages: [ProviderMessage(role: "user", text: "hi")],
            toolSchemas: [ToolSchemaDescriptor(
                name: "exec.shell", description: "run",
                parametersJSON: #"{"type":"object"}"#)],
            allToolNames: ["exec.shell"],
            mode: .agent,
            conversationID: UUID(),
            databasePath: FileManager.default.temporaryDirectory
                .appendingPathComponent("floe-engine-test-\(UUID().uuidString).db"),
            adapterOverride: adapter
        )
    }

    func testLengthEvidenceAndTextOnlyContinuation() async throws {
        for reason in [AgentEvent.StopReason.maxTokens, .endTurn, .stopSequence] {
            let box = makeBox([[.textDelta(.init(text: "partial")), .completed(.init(stopReason: reason))]])
            var config = makeConfiguration(adapter: ScriptAdapter(box: box))
            config.messages.append(ProviderMessage(role: "assistant", text: "prefix"))
            config.answerRecovery = .resume
            config.toolSchemas = []
            config.allToolNames = []
            let engine = ProviderRunEngine()
            var terminal: [Bool] = []
            for try await event in await engine.run(config) {
                if case .done(let limited) = event { terminal.append(limited) }
            }
            XCTAssertEqual(terminal, [reason == .maxTokens])
            let wire = try WireOutboundEvent.done(id: "r", lengthLimited: terminal.first == true).encodedString()
            XCTAssertEqual(wire.contains("maxTokens"), reason == .maxTokens)
            XCTAssertEqual(wire.contains("stopReason"), reason == .maxTokens)
            let request = try XCTUnwrap(box.recordedRequests().first)
            XCTAssertEqual(request.messages.map(\.role), ["system", "user", "assistant", "user"])
            XCTAssertEqual(request.messages.dropFirst().prefix(2).map(\.content), ["hi", "prefix"])
            XCTAssertTrue(request.messages.last?.content.hasPrefix("Harness control:") == true)
            XCTAssertTrue(request.toolSchemas.isEmpty)
        }
    }

    func testRecoveryRejectsToolsAndDoesNotLoopOnMissingCompletion() async throws {
        for script: [AgentEvent] in [[], [.toolRequest(makeCall(id: "c", name: "exec.shell", arguments: "{}"))]] {
            let box = makeBox([script])
            var config = makeConfiguration(adapter: ScriptAdapter(box: box))
            config.answerRecovery = .retry
            config.toolSchemas = []
            config.allToolNames = []
            var errors = 0
            for try await event in await ProviderRunEngine().run(config) {
                if case .error = event { errors += 1 }
                else { XCTFail("unexpected event") }
            }
            XCTAssertEqual(errors, 1)
            XCTAssertEqual(box.recordedRequests().count, 1)
        }
    }

    func testOrdinaryStreamWithoutCompletionDoesNotResend() async throws {
        for partial in [false, true] {
            for cancelled in [false, true] {
                let first: [AgentEvent] = partial ? [.textDelta(.init(text: "partial"))] : []
                let box = makeBox([first, [.completed(.init(stopReason: .endTurn))]])
                let adapter = ScriptAdapter(box: box, cancelAtEnd: cancelled)
                let config = makeConfiguration(adapter: adapter)
                var text = ""
                var terminals: [String] = []
                for try await event in await ProviderRunEngine().run(config) {
                    switch event {
                    case .delta(let delta): text += delta
                    case .error: terminals.append("error")
                    case .cancelled: terminals.append("cancelled")
                    case .tool, .done: XCTFail("An unfinished reply cannot request a tool or finish successfully")
                    }
                }
                XCTAssertEqual(box.recordedRequests().count, 1)
                XCTAssertEqual(text, partial ? "partial" : "")
                XCTAssertEqual(terminals, [cancelled ? "cancelled" : "error"])
            }
        }
    }

    func testMissingCompletionAfterToolResultDoesNotReplay() async throws {
        for explicitStop in [true, false] {
            let name = "workspace.readFile"
            var first: [AgentEvent] = [.toolRequest(makeCall(id: "read-once", name: name, arguments: "{}"))]
            if explicitStop { first.append(.completed(.init(stopReason: .toolUse))) }
            let box = makeBox([first, [.textDelta(.init(text: "partial"))], [.completed(.init(stopReason: .endTurn))]])
            var config = makeConfiguration(adapter: ScriptAdapter(box: box))
            config.toolSchemas = [ToolSchemaDescriptor(name: name, description: "read", parametersJSON: #"{"type":"object"}"#)]
            config.allToolNames = [name]
            let engine = ProviderRunEngine()
            var calls: [String] = []
            var errors = 0
            var text = ""
            for try await event in await engine.run(config) {
                switch event {
                case .tool(let id, let tool, _):
                    XCTAssertEqual(tool, name)
                    calls.append(id)
                    await engine.submitToolResult(callID: id, text: "once", isError: false)
                case .delta(let delta): text += delta
                case .error: errors += 1
                case .cancelled, .done: XCTFail("The follow-up ended without a completion")
                }
            }
            XCTAssertEqual(errors, 1)
            XCTAssertEqual(text, "partial")
            XCTAssertEqual(calls, ["read-once"])
            let requests = box.recordedRequests()
            XCTAssertEqual(requests.count, 2)
            XCTAssertEqual(requests.last?.replayedToolPairs.count, 1)
            XCTAssertEqual(requests.last?.replayedToolPairs.first?.call.id, "read-once")
            XCTAssertEqual(requests.last?.replayedToolPairs.first?.result.outputSummary, "once")
        }
    }

    func testToolRoundTripEndsWithDone() async throws {
        let box = makeBox([
            [
                .textDelta(.init(text: "Let me check.")),
                .toolRequest(makeCall(id: "call-1", name: "exec.shell", arguments: #"{"command":"ls"}"#)),
                .completed(.init(stopReason: .toolUse)),
            ],
            [
                .textDelta(.init(text: "All good.")),
                .completed(.init(stopReason: .endTurn)),
            ],
        ])
        let engine = ProviderRunEngine()
        let config = makeConfiguration(adapter: ScriptAdapter(box: box))

        let collector = Collector()
        let consume = Task {
            for try await event in await engine.run(config) {
                collector.events.append(event)
                if case .tool(let callID, _, _) = event { collector.toolCallID = callID }
            }
        }
        while collector.toolCallID == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await engine.submitToolResult(callID: collector.toolCallID!, text: "file.txt", isError: false)
        try await consume.value
        let events = collector.events

        let deltas = events.compactMap { event -> String? in
            if case .delta(let text) = event { return text }
            return nil
        }
        XCTAssertEqual(deltas, ["Let me check.", "All good."])
        XCTAssertTrue(events.contains { if case .done = $0 { true } else { false } })

        let requests = box.recordedRequests()
        let followup = requests.last
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(followup?.replayedToolPairs.count, 1)
        XCTAssertEqual(followup?.replayedToolPairs.first?.result.outputSummary, "file.txt")
        XCTAssertEqual(followup?.replayedToolPairs.first?.call.id, "call-1")
    }

    func testCancelEmitsCancelledAndLateResultIsDropped() async throws {
        let box = makeBox([
            [
                .textDelta(.init(text: "partial")),
                .toolRequest(makeCall(id: "call-c", name: "exec.shell", arguments: "{}")),
                .completed(.init(stopReason: .toolUse)),
            ],
        ])
        let engine = ProviderRunEngine()
        let config = makeConfiguration(adapter: ScriptAdapter(box: box))

        let collector = Collector()
        let consume = Task {
            for try await event in await engine.run(config) {
                if case .tool(let callID, _, _) = event {
                    await engine.cancel()
                    await engine.submitToolResult(callID: callID, text: "late", isError: false)
                }
                collector.events.append(event)
            }
        }
        try await consume.value
        guard case .cancelled? = collector.events.last else {
            return XCTFail("expected cancelled terminal event, got \(collector.events)")
        }
    }

    func testAdapterErrorEndsRunWithErrorEvent() async throws {
        let box = makeBox([
            [.error(.init(kind: .auth, providerMessage: "bad key"))],
        ])
        let engine = ProviderRunEngine()
        let config = makeConfiguration(adapter: ScriptAdapter(box: box))

        var events: [ProviderRunEngine.Event] = []
        for try await event in await engine.run(config) { events.append(event) }
        guard case .error(let text)? = events.last else {
            return XCTFail("expected terminal error, got \(events)")
        }
        XCTAssertEqual(text, "bad key")
    }

    func testSteerMidStreamReissuesRequestWithSteeredText() async throws {
        // First script simulates a long generation: one delta, then waits —
        // the steer cancels the request and the loop re-issues.
        let box = makeBox([
            [
                .textDelta(.init(text: "partial-1")),
                .completed(.init(stopReason: .endTurn)),
            ],
            [
                .textDelta(.init(text: "after-steer")),
                .completed(.init(stopReason: .endTurn)),
            ],
        ])
        // Model a real long generation: the first request stays open long
        // enough for the consumer's steer to land mid-stream.
        box.install(scripts: [
            [
                .textDelta(.init(text: "partial-1")),
                .completed(.init(stopReason: .endTurn)),
            ],
            [
                .textDelta(.init(text: "after-steer")),
                .completed(.init(stopReason: .endTurn)),
            ],
        ], delayNanoseconds: 200_000_000)
        let engine = ProviderRunEngine()
        let config = makeConfiguration(adapter: ScriptAdapter(box: box))

        let collector = Collector()
        let consume = Task {
            for try await event in await engine.run(config) {
                if case .delta(let text) = event {
                    collector.texts.append(text)
                    if !collector.sawFirstDelta {
                        collector.sawFirstDelta = true
                        await engine.steer(text: "please also check B")
                    }
                }
            }
        }
        try await consume.value

        XCTAssertEqual(collector.texts, ["partial-1", "after-steer"])
        let requests = box.recordedRequests()
        XCTAssertEqual(requests.count, 2, "requests: \(requests.count)")
        guard requests.count == 2 else { return }
        let steered = requests[1].effectiveMessages
        XCTAssertTrue(steered.contains {
            $0.role == "user" && ProviderRunEngine.plainText(of: $0).contains("please also check B")
        }, "follow-up request must carry the steered user text: \(steered)")
    }
}

extension AgentEvent.NormalizedError {
    init(kind: Kind, providerMessage: String? = nil) {
        self.init(kind: kind, providerMessage: providerMessage ?? "", httpStatus: nil)
    }
}
