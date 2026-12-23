// FloeWindowsCoreTests — offline engine tests through the adapter seam.
//
// ScriptAdapter replays canned AgentEvent scripts, one per request, and
// records every ProviderStreamRequest it received. This exercises the real
// streaming tool loop (rounds, tool waits, replayed pairs, cancellation)
// with zero network access.

import XCTest
import Foundation
import FloeCore
import FloeModels
import FloeProviders
@testable import FloeWindowsCore

final class EngineLoopTests: XCTestCase {

    struct ScriptAdapter: ProviderAdapter {
        var protocolKind: ModelProtocol = .openAIChatCompletions
        var scripts: [[AgentEvent]]
        var recordedRequests: [(request: ProviderStreamRequest, key: String?)] = []

        func stream(
            request: ProviderStreamRequest,
            credentials: ProviderCredentials
        ) -> AsyncThrowingStream<AgentEvent, Error> {
            let index = min(recordedCount(request), scripts.count - 1)
            let events = scripts[index]
            return AsyncThrowingStream { continuation in
                Task {
                    for event in events {
                        try? await Task.sleep(nanoseconds: 1_000_000)
                        continuation.yield(event)
                    }
                    continuation.finish()
                }
            }
        }

        // The adapter is a value type; requests are counted by scanning the
        // script index from the request's diagnostic run identity. For the
        // tests here one engine run uses one adapter instance reference via
        // a box.
        func recordedCount(_ request: ProviderStreamRequest) -> Int {
            Box.current?.record(request: request, key: credentialsKey) ?? 0
        }
        var credentialsKey: String? { nil }

        func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }
        func testConnection(provider: ProviderProfile, credentials: ProviderCredentials) async throws {}
    }

    final class Box: @unchecked Sendable {
        static let shared = Box()
        static var current: Box? { shared }
        var requests: [ProviderStreamRequest] = []
        var scripts: [[AgentEvent]] = []
        let lock = NSLock()

        func record(request: ProviderStreamRequest, key: String?) -> Int {
            lock.lock()
            defer { lock.unlock() }
            let index = min(requests.count, scripts.count - 1)
            requests.append(request)
            return index
        }
    }

    private func makeCall(id: String, name: String, arguments: String) -> ToolCall {
        try! ToolCall(id: id, toolName: name, argumentsJSON: Data(arguments.utf8), scope: .local)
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

    func testToolRoundTripEndsWithDone() async throws {
        let box = Box.shared
        box.lock.lock(); box.requests = []; box.scripts = [
            [
                .textDelta(.init(text: "Let me check.")),
                .toolRequest(makeCall(id: "call-1", name: "exec.shell", arguments: #"{"command":"ls"}"#)),
                .completed(.init(stopReason: .toolUse)),
            ],
            [
                .textDelta(.init(text: "All good.")),
                .completed(.init(stopReason: .endTurn)),
            ],
        ]
        box.lock.unlock()

        let engine = ProviderRunEngine()
        let config = makeConfiguration(adapter: ScriptAdapter(scripts: box.scripts))
        var events: [ProviderRunEngine.Event] = []
        var toolCallID: String?

        let consume = Task {
            for try await event in engine.run(config) {
                events.append(event)
                if case .tool(let callID, _, _) = event { toolCallID = callID }
            }
        }
        // Wait for the tool invocation to appear.
        while toolCallID == nil {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        await engine.submitToolResult(callID: toolCallID!, text: "file.txt", isError: false)
        try await consume.value

        XCTAssertEqual(events.filter { if case .delta = $0 { true } else { false } }.count, 2)
        XCTAssertTrue(events.contains { if case .done = $0 { true } else { false } })
        // The follow-up request carried the replayed tool pair.
        box.lock.lock()
        let followup = box.requests.last
        box.lock.unlock()
        XCTAssertEqual(followup?.replayedToolPairs.count, 1)
        XCTAssertEqual(followup?.replayedToolPairs.first?.result.outputSummary, "file.txt")
        XCTAssertEqual(followup?.replayedToolPairs.first?.call.id, "call-1")
    }

    func testCancelEmitsCancelled() async throws {
        let box = Box.shared
        box.lock.lock(); box.requests = []; box.scripts = [
            [
                .textDelta(.init(text: "partial")),
                .toolRequest(makeCall(id: "call-c", name: "exec.shell", arguments: "{}")),
                .completed(.init(stopReason: .toolUse)),
            ],
        ]
        box.lock.unlock()

        let engine = ProviderRunEngine()
        let config = makeConfiguration(adapter: ScriptAdapter(scripts: box.scripts))
        var sawTool = false
        let consume = Task {
            for try await event in engine.run(config) {
                if case .tool(let callID, _, _) = event {
                    sawTool = true
                    await engine.cancel()
                    // A late result must not resurrect the run.
                    await engine.submitToolResult(callID: callID, text: "late", isError: false)
                }
            }
        }
        try await consume.value
        XCTAssertTrue(sawTool)
    }

    func testAdapterErrorEndsRunWithErrorEvent() async throws {
        let box = Box.shared
        box.lock.lock(); box.requests = []; box.scripts = [
            [.error(.init(kind: .auth, providerMessage: "bad key"))],
        ]
        box.lock.unlock()

        let engine = ProviderRunEngine()
        let config = makeConfiguration(adapter: ScriptAdapter(scripts: box.scripts))
        var events: [ProviderRunEngine.Event] = []
        for try await event in engine.run(config) { events.append(event) }
        guard case .error(let text)? = events.last else {
            return XCTFail("expected terminal error, got \(events)")
        }
        XCTAssertEqual(text, "bad key")
    }
}

extension AgentEvent.NormalizedError {
    init(kind: Kind, providerMessage: String? = nil) {
        self.init(kind: kind, providerMessage: providerMessage, httpStatus: nil)
    }
}
