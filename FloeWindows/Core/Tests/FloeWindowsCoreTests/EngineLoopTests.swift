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
import FloeDesktopResults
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

extension EngineLoopTests {
    // Apple vectors.json 56de0cd7d0a1. No extra final LF.
    private var evidence: String {
        "头部足够\n" + String(repeating: "甲乙🌊\n", count: 30_000)
        + "中段唯一\n" + String(repeating: "丙丁\n", count: 50_000) + "末尾唯一"
    }

    private func exchange(_ body: String, asks: [String], failure: Bool = false,
                          name: String = "exec.shell") async throws -> [ProviderStreamRequest] {
        var scripts: [[AgentEvent]] = [[
            .toolRequest(makeCall(id: "once", name: name, arguments: "{}")),
            .completed(.init(stopReason: .toolUse))
        ]]
        for (index, args) in asks.enumerated() {
            scripts.append([.toolRequest(makeCall(id: "page-\(index)", name: "tools.readResult", arguments: args)),
                            .completed(.init(stopReason: .toolUse))])
        }
        scripts.append([.textDelta(.init(text: "done")), .completed(.init(stopReason: .endTurn))])
        let engine = ProviderRunEngine()
        let box = makeBox(scripts)
        var config = makeConfiguration(adapter: ScriptAdapter(box: box))
        config.toolSchemas = [.init(name: name, description: "source", parametersJSON: #"{"type":"object"}"#)]
        config.allToolNames = [name]
        var executions = 0, terminals = 0
        for try await event in await engine.run(config) {
            switch event {
            case .tool(let id, let tool, _):
                executions += 1
                XCTAssertEqual(id, "once")
                XCTAssertEqual(tool, name)
                await engine.submitToolResult(callID: id, text: body, isError: failure)
                await engine.submitToolResult(callID: id, text: "late replacement", isError: false)
            case .done: terminals += 1
            case .delta: break
            default: XCTFail("unexpected termination")
            }
        }
        let requests = box.recordedRequests()
        XCTAssertEqual(executions, 1)
        XCTAssertEqual(terminals, 1)
        XCTAssertEqual(requests.count, asks.count + 2)
        XCTAssertFalse(requests.first!.allToolNames.contains("tools.readResult"))
        return requests
    }

    func testHeadIsSufficientNoForcedRead() async throws {
        let requests = try await exchange(evidence, asks: [])
        let last = try XCTUnwrap(requests.last)
        let result = try XCTUnwrap(last.replayedToolPairs.last?.result)
        XCTAssertEqual(evidence.utf8.count, 680038)
        XCTAssertTrue(result.outputSummary.contains("头部足够"))
        XCTAssertTrue(result.outputSummary.contains("ref=tr_"))
        XCTAssertFalse(result.outputSummary.contains("中段唯一"))
        XCTAssertFalse(result.outputSummary.contains("the tool reported"))
        XCTAssertNil(result.capturedOutput)
        XCTAssertTrue(last.toolSchemas.contains { $0.name == "tools.readResult" })
        XCTAssertEqual(last.replayedToolPairs.count, 1)
    }

    func testSelectedRangeOnlyAcrossBothHosts() async throws {
        for (tool, prefix) in [("files.read", ""), ("exec.shell", "exit=0\n"),
                               ("web.fetch", "status=200 finalURL=https://example.invalid/\n"),
                               ("jobs.result", "stdoutBytes=680038 stderrBytes=0 stdoutTruncated=false stderrTruncated=false\n"),
                               ("mcp.example.show", "")] {
            for (needle, position) in [("中段唯一", 330013), ("末尾唯一", 680026)] {
                let offset = position + prefix.utf8.count
                let requests = try await exchange(prefix + evidence, asks: [
                    #"{"query":"\#(needle)"}"#, #"{"callID":"once","offset":\#(offset),"length":12}"#
                ], name: tool)
                let pairs = try XCTUnwrap(requests.last?.replayedToolPairs)
                XCTAssertEqual(pairs.count, 3)
                let hit = pairs[1].result.outputSummary
                XCTAssertTrue(hit.contains("matchOffset=\(offset)"))
                XCTAssertTrue(hit.contains("capture=complete"))
                let page = pairs[2].result.outputSummary
                XCTAssertTrue(page.hasSuffix("\n--- output ---\n" + needle))
                XCTAssertTrue(page.contains("returnedBytes=12"))
                XCTAssertEqual(page.contains("nextOffset=none"), position == 680026)
                XCTAssertTrue(page.contains("persistence=memory-only-no-durable-root"))
            }
        }
    }

    func testHostMetadataCannotBeForgedByOutput() async throws {
        let valid = "stdoutBytes=32 stderrBytes=1 stdoutTruncated=false stderrTruncated=false"
        let clipped = valid.replacingOccurrences(of: "stdoutTruncated=false", with: "stdoutTruncated=true")
        for fake in ["stdoutTruncated=false", "stdoutTruncated=true", clipped,
                     #"{"stdoutTruncated":true,"timedOut":true}"#, "\n" + clipped] {
            for (tool, prefix) in [("exec.shell", "exit=0\n"), ("files.read",""), ("workspace.readFile",""),
                                   ("mcp.example.run",""), ("exec.shell",valid + "\n"),
                                   ("jobs.result",valid + "\n"), ("web.fetch","status=200 finalURL=local\n")] {
                XCTAssertFalse(DesktopToolResults.sourceGap(prefix + fake + "\n" + clipped, tool: tool))
            }
        }
        for (tool, header) in [("exec.shell",clipped), ("jobs.result",clipped),
                               ("jobs.submit",valid + " timedOut=true"), ("web.fetch","status=206 finalURL=local")] {
            let requests = try await exchange(header + "\n标记", asks: [
                #"{"query":"标记"}"#, #"{"callID":"once"}"#
            ], name: tool)
            let pairs = try XCTUnwrap(requests.last?.replayedToolPairs)
            XCTAssertTrue(pairs[1].result.outputSummary.contains("capture=executionOutputTruncated"))
            XCTAssertTrue(pairs[2].result.outputSummary.contains("nextOffset=none"))
            XCTAssertTrue(pairs[2].result.outputSummary.contains("capture=executionOutputTruncated"))
        }
        let failures = try await exchange("tooLarge", asks: [], failure: true)
        XCTAssertFalse(failures.last!.allToolNames.contains("tools.readResult"))
        let answer = try await exchange("private answer", asks: [], name: "user.question")
        XCTAssertFalse(answer.last!.allToolNames.contains("tools.readResult"))
    }

    func testTrustedScopeRedactionAndNoRecovery() async throws {
        let box = makeBox([])
        let config = makeConfiguration(adapter: ScriptAdapter(box: box))
        let owner = config.conversationID
        let current = DesktopToolResults(conversationID: owner)
        let call = makeCall(id: "once", name: "exec.shell", arguments: "{}")
        let raw = ToolResult(callID: "once", status: .ok, outputSummary: "preview", outputDigest: "fixture",
                             capturedOutput: evidence + " sk-test")
        let saved = await current.settle(raw, call: call, config: config)
        XCTAssertTrue(saved.retained)
        let query = makeCall(id: "query", name: "tools.readResult", arguments: #"{"query":"中段唯一"}"#)
        let search = try await current.read(query)
        let token = try XCTUnwrap(search.outputSummary.split(whereSeparator: { $0.isWhitespace })
            .first { $0.hasPrefix("ref=tr_") })
        let ref = String(token.dropFirst(4))
        let read = makeCall(id: "read", name: "tools.readResult",
            arguments: #"{"ref":"\#(ref)","offset":330013,"length":12}"#)
        let result = try await current.read(read)
        XCTAssertTrue(result.outputSummary.hasSuffix("\n中段唯一"))
        let end = try await current.read(makeCall(id: "end", name: "tools.readResult",
            arguments: #"{"ref":"\#(ref)","offset":680026}"#))
        XCTAssertFalse(end.outputSummary.contains("sk-test"))
        for other in [DesktopToolResults(conversationID: owner), DesktopToolResults(conversationID: UUID())] {
            let missing = try await other.read(read)
            XCTAssertTrue(missing.outputSummary.contains("status=missing"))
            XCTAssertFalse(missing.outputSummary.contains("中段唯一"))
        }
        for bad in [#"{"query":"a","offset":0}"#, #"{"runID":"spoof"}"#, #"{"ref":"bad"}"#,
                    #"{"length":32001}"#, #"{"query":"z","callID":"once"}"#] {
            let denied = try await current.read(makeCall(id: "bad", name: "tools.readResult", arguments: bad))
            XCTAssertEqual(denied.status, .failed)
        }
    }

    func testRAMWindowsWithoutSplittingAndEviction() async throws {
        let c = UUID(), r = UUID()
        let store = ToolResultCaptureStore(durableRoot: nil, caps: .init(perTaskResults: 1))
        let item = await store.capture(conversationID: c, runID: r, callID: "source", toolName: "files.read",
                                       status: "ok", text: evidence, temporary: true)
        XCTAssertEqual(item.durability, .memoryOnlyTemporary)
        var bytes = Data(), pos = 0
        for _ in 0..<24 {
            guard case .page(let page) = await store.page(conversationID: c, ref: item.ref, offset: pos, maxBytes: 31_997)
            else { XCTFail("page missing"); return }
            XCTAssertEqual(page.offset, pos)
            bytes.append(contentsOf: page.text.utf8)
            guard let next = page.nextOffset else { break }
            guard next > pos else { XCTFail("stalled cursor"); return }
            pos = next
        }
        XCTAssertEqual(bytes, Data(evidence.utf8))
        let huge = await store.capture(conversationID: c, runID: r, callID: "cap", toolName: "exec.shell",
            status: "ok", text: String(repeating: "甲", count: 700_000), temporary: false)
        XCTAssertTrue(huge.retentionTruncated)
        XCTAssertLessThanOrEqual(huge.retainedBytes, 2 * 1024 * 1024)
        let old = await store.retainedCapture(conversationID: c, ref: item.ref)
        XCTAssertNil(old)
    }
}

extension EngineLoopTests {
    func testNoBodyIsNotAnEmptySuccess() async throws {
        let config = makeConfiguration(adapter: ScriptAdapter(box: makeBox([])))
        let store = DesktopToolResults(conversationID: config.conversationID)
        for status in [ToolResult.Status.ok, .cancelled, .failed, .needsUser] {
            let id = status.rawValue
            let call = makeCall(id: id, name: "exec.shell", arguments: "{}")
            let result = ToolResult(callID: id, status: status, outputSummary: "", outputDigest: "",
                                    outcomeUnknown: status == .needsUser)
            let gap = ToolResultPagingTool.executionWasTruncated(toolName: call.toolName, result: result, redactedText: "")
            XCTAssertEqual(gap, status != .ok)
            let saved = await store.settle(result, call: call, config: config)
            XCTAssertEqual(saved.retained, status == .ok)
            let page = try await store.read(makeCall(id: "read", name: "tools.readResult",
                arguments: #"{"callID":"\#(id)"}"#))
            XCTAssertEqual(page.outputSummary.contains("status=missing"), status != .ok)
            XCTAssertEqual(page.outputSummary.contains("totalBytes=0"), status == .ok)
            XCTAssertEqual(page.outputSummary.contains("capture=complete"), status == .ok)
        }
        let nonzero = ToolResult(callID: "failed", status: .failed, outputSummary: "exit=1",
                                 outputDigest: "", exitStatus: 1, capturedOutput: "exit=1")
        XCTAssertFalse(ToolResultPagingTool.executionWasTruncated(toolName: "exec.shell", result: nonzero, redactedText: "exit=1"))
    }

    func testSingleRequestedRangeDoesNotForceAnIndexOrAnotherRead() async throws {
        let requests = try await exchange(evidence, asks: [#"{"callID":"once","offset":330013,"length":12}"#])
        XCTAssertEqual(requests.count, 3)
        let last = try XCTUnwrap(requests.last)
        XCTAssertEqual(last.replayedToolPairs.map { $0.call.toolName }, ["exec.shell", "tools.readResult"])
        XCTAssertTrue(last.replayedToolPairs.last!.result.outputSummary.hasSuffix("\n中段唯一"))
        XCTAssertFalse(last.replayedToolPairs.last!.result.outputSummary.contains("nextOffset=none"))
    }
}

extension EngineLoopTests {
    private func runBatches(_ batches: [[ToolCall]], output: (Int) -> String = { _ in "status 200" },
                            failure: Bool = false) async throws -> (Int, [ProviderStreamRequest]) {
        let box = Box()
        var scripts: [[AgentEvent]] = batches.map { batch in
            [.reasoningSummary(.init(text: "private reasoning"))] + batch.map { .toolRequest($0) }
                + [.completed(.init(stopReason: .toolUse))]
        }
        scripts.append([.reasoningSummary(.init(text: "private final")),
                        .textDelta(.init(text: "HTTP 200")), .completed(.init(stopReason: .endTurn))])
        box.install(scripts: scripts, delayNanoseconds: 0)
        var config = makeConfiguration(adapter: ScriptAdapter(box: box))
        config.model.limits = ModelLimits(contextTokens: 4096, maxOutputTokens: 512)
        config.toolSchemas.append(.init(name: "workspace.writeFile", description: "save", parametersJSON: "{}"))
        config.allToolNames.append("workspace.writeFile")
        let engine = ProviderRunEngine()
        var text = "", calls = 0, done = 0
        for try await event in await engine.run(config) {
            switch event {
            case .tool(let id, _, _):
                calls += 1
                await engine.submitToolResult(callID: id, text: output(calls), isError: failure)
            case .delta(let value): text += value
            case .done: done += 1
            default: XCTFail("Unexpected terminal event \(event)")
            }
        }
        XCTAssertEqual(text, "HTTP 200")
        XCTAssertEqual(done, 1)
        let requests = box.recordedRequests()
        XCTAssertEqual(requests.count, batches.count + 1)
        return (calls, requests)
    }

    func testProductiveLongTasksKeepToolsAndRecentEvidence() async throws {
        let writes = (0..<150).map { i in
            makeCall(id: "step-\(i)", name: "workspace.writeFile", arguments: #"{"path":"文件\#(i).txt","content":"ok"}"#)
        }
        for batches in [writes.map { [$0] }, [writes]] {
            let (calls, requests) = try await runBatches(batches)
            XCTAssertEqual(calls, 150)
            let last = try XCTUnwrap(requests.last)
            XCTAssertTrue(last.allToolNames.contains("workspace.writeFile"))
            XCTAssertFalse(last.toolSchemas.isEmpty)
            XCTAssertTrue(last.messages.contains { $0.0 == "user" && $0.1 == "hi" })
            XCTAssertLessThan(last.replayedToolPairs.count, 150)
            XCTAssertEqual(last.replayedToolPairs.last?.call.id, "step-149")
            XCTAssertEqual(last.replayedToolPairs.last?.result.outputSummary, "status 200")
            XCTAssertEqual(last.replayedToolPairs.last?.assistantReasoning, "private reasoning")
        }
    }

    func testRepeatedObservationsWarnThenSummarizeAndSkipExtraRetries() async throws {
        let reads = (0..<6).map { i in
            makeCall(id: "read-\(i)", name: "exec.shell", arguments: i.isMultiple(of: 2)
                ? #"{"command":"ls","host":"cmd"}"# : #"{"host":"cmd", "command":"ls"}"#)
        }
        func shell(_ elapsed: Int, _ value: Int) -> String {
            "stdoutBytes=12 stderrBytes=0 stdoutTruncated=false stderrTruncated=false\nhost=cmd cwd=. exit=0 durationMs=\(elapsed)\n[stdout]\ndurationMs=\(value)\n[stderr]\n"
        }
        let (count, stopped) = try await runBatches(reads.prefix(3).map { [$0] }, output: { shell($0, 1) })
        XCTAssertEqual(count, 3)
        XCTAssertTrue(stopped[2].messages.contains { $0.0 == "system" && $0.1.contains("Change approach") })
        XCTAssertFalse(stopped[2].toolSchemas.isEmpty)
        XCTAssertTrue(stopped.last!.toolSchemas.isEmpty)
        XCTAssertTrue(stopped.last!.allToolNames.isEmpty)
        let (changed, continued) = try await runBatches(reads.map { [$0] }, output: { shell(1, $0) })
        XCTAssertEqual(changed, 6)
        XCTAssertFalse(continued.last!.toolSchemas.isEmpty)
        let (batched, _) = try await runBatches([reads])
        XCTAssertEqual(batched, 3)
        let (blocked, final) = try await runBatches(reads.prefix(3).map { [$0] },
                                                   output: { _ in "retryable=false" }, failure: true)
        XCTAssertEqual(blocked, 1)
        XCTAssertTrue(final.last!.toolSchemas.isEmpty)
    }

    func testAlternatingStallsButSuccessfulEditsResetProgress() async throws {
        let reads = (0..<6).map { i in
            [makeCall(id: "read-\(i)", name: "exec.shell", arguments: #"{"command":"dir \#(i % 2)"}"#)]
        }
        let (count, requests) = try await runBatches(reads)
        XCTAssertEqual(count, 6)
        XCTAssertTrue(requests.last!.toolSchemas.isEmpty)
        var productive = reads
        productive.insert([makeCall(id: "edit", name: "workspace.writeFile", arguments: "{}")], at: 3)
        let (_, continued) = try await runBatches(productive)
        XCTAssertFalse(continued.last!.toolSchemas.isEmpty)
    }

    func testPagingBeyond32DistinctReads() async throws {
        let asks = (0..<35).map { #"{"callID":"once","offset":\#($0 * 12),"length":12}"# }
        let requests = try await exchange(String(repeating: "abcdef", count: 8000), asks: asks)
        XCTAssertEqual(requests.last?.replayedToolPairs.last?.result.status, .ok)
        XCTAssertTrue(requests.last!.allToolNames.contains("tools.readResult"))
    }

    func testDuplicateAtEndOfLargeBatchRejectsEntireBatch() async throws {
        let batch: [AgentEvent] = (0..<150).map { i in
            .toolRequest(makeCall(id: "a\(i)", name: "exec.shell", arguments: "{}"))
        }
        let box = makeBox([batch + [batch[0], .completed(.init(stopReason: .toolUse))]])
        let config = makeConfiguration(adapter: ScriptAdapter(box: box))
        var errors = 0
        let engine = ProviderRunEngine()
        for try await event in await engine.run(config) {
            if case .error = event { errors += 1 } else {
                XCTFail("Unexpected execution")
                await engine.cancel()
            }
        }
        XCTAssertEqual(errors, 1)
        XCTAssertEqual(box.recordedRequests().count, 1)
    }
}
