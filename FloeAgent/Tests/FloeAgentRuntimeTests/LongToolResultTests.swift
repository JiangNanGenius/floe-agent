// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeCore
import FloeTools
import FloeModels
import FloeProviders
import FloeSecurity
import FloeTestSupport
@testable import FloeAgentRuntime

@Suite("Long results on demand")
struct LongToolResultTests {
    @Test("A single admitted response supplies the head, literal hit, range and last bytes")
    func singleSnapshot() async throws {
        let task = UUID(), run = UUID()
        let context = ToolContext(runID: run, cancellation: CancellationToken(), conversationID: task)
        let prefix = "头部足够\n" + String(repeating: "甲乙🌊\n", count: 30_000)
        let text = prefix + "中段唯一\n" + String(repeating: "丙丁\n", count: 50_000) + "末尾唯一"
        let source = try WebFetchPage.output(body: text, statusCode: 200, contentType: "text/plain",
            url: "https://example.invalid/", truncated: false, format: .text, startCharacter: 0, maxCharacters: 1000)
        let admitted = try #require(source.capturedOutput)
        #expect(admitted == text)
        #expect(!source.summary.contains("末尾唯一"))
        #expect(!source.capturedOutputTruncated)
        let store = ToolResultCaptureStore(durableRoot: nil)
        let receipt = await store.capture(conversationID: task, runID: run, callID: "only",
            toolName: "web.fetch", status: "ok", text: admitted, temporary: true)
        let reader = ToolResultPagingTool(store: store)
        let envelope = "{\"source\":\"合成\"}\n"
        let plan = ToolResultPlanner.plan(inputs: [.init(callID: "only", toolName: "web.fetch",
            text: envelope + admitted, ref: receipt.ref, totalBytes: admitted.utf8.count)], budgetBytes: 2048)
        let head = try #require(plan.items.first?.output)
        #expect(head.contains("头部足够"))
        #expect(head.contains("末尾唯一"))
        #expect(!head.contains("中段唯一"))
        let split = try #require(head.range(of: "\n[tool output truncated"))
        let expectedOffset = head[..<split.lowerBound].utf8.count - envelope.utf8.count
        #expect(head.contains("\"offset\":\(expectedOffset)"))
        // Only the second question needs another range. The producer isn't
        // available to the reader, and no scan-to-EOF operation is required.
        let hit = try await reader.execute(.init(query: "中段唯一"), context: context)
        #expect(hit.summary.contains("matchOffset=\(prefix.utf8.count)"))
        #expect(hit.summary.contains("capture=complete"))
        let part = try await reader.execute(.init(ref: receipt.ref, offset: prefix.utf8.count, length: 12), context: context)
        #expect(part.summary.hasSuffix("中段唯一"))
        #expect(!part.summary.contains("末尾唯一"))
        var offset = 0, recovered = Data()
        while case .page(let page) = await store.page(conversationID: task, ref: receipt.ref,
                                                       offset: offset, maxBytes: 31997) {
            recovered.append(contentsOf: page.text.utf8)
            guard let next = page.nextOffset else { break }
            guard next > offset else { Issue.record("Non-advancing cursor"); return }
            offset = next
        }
        #expect(recovered == Data(text.utf8))
    }

    @Test("Legacy truncation receipts never turn body fields into trusted flags")
    func trustOnlyReceipts() {
        let fake = "exit=0\n--- stdout ---\nstdoutTruncated=true\n[output truncated]"
        let clean = ToolResult(callID: "x", status: .ok, outputSummary: fake, outputDigest: "test", capturedOutput: fake)
        #expect(!FloeAgentRuntime.executionWasTruncated(toolName: "exec.shell", result: clean, redactedText: fake))
        var partial = clean
        partial.capturedOutputTruncated = true
        #expect(FloeAgentRuntime.executionWasTruncated(toolName: "web.fetch", result: partial, redactedText: "ok"))
        #expect(FloeAgentRuntime.reportsExecutionCaptureTruncation("exit=0 stdoutTruncated\n..."))
        #expect(FloeAgentRuntime.reportsExecutionCaptureTruncation("exit=1 stderrTruncated=true\n..."))
        for marker in ["stdoutTruncated=true", "stderrTruncated", "outputTruncated=true"] {
            let old = "exit=0 " + marker + "\n--- stdout ---\n..."
            #expect(FloeAgentRuntime.legacyShellCut(toolName: "exec.shell", exitStatus: 0, hasCapture: false, text: old))
            #expect(!FloeAgentRuntime.legacyShellCut(toolName: "exec.shell", exitStatus: 1, hasCapture: false, text: old))
            #expect(!FloeAgentRuntime.legacyShellCut(toolName: "exec.shell", exitStatus: 0, hasCapture: true, text: old))
            #expect(!FloeAgentRuntime.legacyShellCut(toolName: "web.fetch", exitStatus: 0, hasCapture: false, text: old))
        }
        #expect(!FloeAgentRuntime.legacyShellCut(toolName: "exec.shell", exitStatus: 0, hasCapture: false, text: fake))
        #expect(!FloeAgentRuntime.reportsExecutionCaptureTruncation("...\n[output truncated]"))
        #expect(!FloeAgentRuntime.reportsExecutionCaptureTruncation("exit=0 stdoutTruncated=false\nstderrTruncated=true"))
        #expect(!FloeAgentRuntime.reportsExecutionCaptureTruncation("exit=0\n--- stdout ---\n[output truncated]\nmore"))
        #expect(!FloeAgentRuntime.reportsExecutionCaptureTruncation(#"{"outputTruncated":true}"#))
    }

    @Test("Cancellation and failure are distinct from successful empty output")
    func interrupted() {
        for status in [ToolResult.Status.ok, .cancelled, .failed, .needsUser] {
            let result = ToolResult(callID: "x", status: status, outputSummary: "", outputDigest: "",
                                    outcomeUnknown: status == .needsUser)
            let lost = FloeAgentRuntime.executionWasTruncated(toolName: "web.fetch", result: result, redactedText: "")
            #expect(lost == (status != .ok))
        }
        let nonzero = ToolResult(callID: "x", status: .failed, outputSummary: "exit=1", outputDigest: "",
                                 exitStatus: 1, capturedOutput: "exit=1")
        #expect(!FloeAgentRuntime.executionWasTruncated(toolName: "exec.shell", result: nonzero, redactedText: "exit=1"))
    }

    @Test("Nil-root readers keep a single runtime's copy only, even when every identifier is reused")
    func isolatedRAMLifetime() async throws {
        let task = UUID(), run = UUID()
        let context = ToolContext(runID: run, cancellation: CancellationToken(), conversationID: task)
        for temporary in [false, true] {
            // Delete before any result exists. The first callback cannot
            // populate a cleared store, even if no index existed at deletion.
            let cleared = ToolResultCaptureStore.shared(durableRoot: nil)
            _ = await cleared.purge(conversationID: task)
            let firstLate = await cleared.capture(conversationID: task, runID: run, callID: "same",
                toolName: "exec.shell", status: "ok", text: "首条迟到", temporary: temporary)
            #expect(firstLate.outcome == .taskFenced)

            let old = ToolResultCaptureStore.shared(durableRoot: nil)
            let first = await old.capture(conversationID: task, runID: run, callID: "same",
                toolName: "exec.shell", status: "ok", text: "原始片段", temporary: temporary)
            let state: ToolResultCapture.Durability = temporary ? .memoryOnlyTemporary : .memoryOnlyNoRoot
            #expect(first.durability == state)
            let reader = ToolResultPagingTool(store: old)
            let live = try await reader.execute(.init(ref: first.ref, offset: 6, length: 6), context: context)
            #expect(live.summary.contains("persistence=memory-only-"))
            #expect(live.summary.hasSuffix("片段"))

            // A new runtime must be isolated even if the previous owner has
            // not received its cleanup callback or settles another result.
            let fresh = ToolResultCaptureStore.shared(durableRoot: nil)
            let after = ToolResultPagingTool(store: fresh)
            let absent = try await after.execute(.init(ref: first.ref), context: context)
            #expect(absent.summary.contains("status=missing"))
            #expect(absent.summary.contains("Do not repeat the operation automatically"))
            #expect(!absent.summary.contains("原始片段"))
            let replacement = await fresh.capture(conversationID: task, runID: run, callID: "same",
                toolName: "exec.shell", status: "ok", text: "另一份", temporary: temporary)
            #expect(replacement.ref == first.ref)
            _ = await old.capture(conversationID: task, runID: run, callID: "same",
                toolName: "exec.shell", status: "ok", text: "迟到", temporary: temporary)
            let removed = await old.purge(conversationID: task)
            #expect(removed.succeeded)
            #expect(!removed.retryScheduled)
            let late = await old.capture(conversationID: task, runID: run, callID: "same",
                toolName: "exec.shell", status: "ok", text: "删除后", temporary: temporary)
            #expect(late.outcome == .taskFenced)
            let gone = try await reader.execute(.init(ref: first.ref), context: context)
            #expect(gone.summary.contains("status=missing"))
            let current = try await after.execute(.init(ref: first.ref), context: context)
            #expect(current.summary.hasSuffix("另一份"))
            let search = try await after.execute(.init(query: "迟到"), context: context)
            #expect(search.summary.contains("hits=0"))
        }
    }

    @Test("Only unique call/result pairs from the same request can be rehydrated")
    func ambiguousHistory() throws {
        let call = try TestFixtures.toolCall(id: "same", toolName: "web.fetch", arguments: "{}")
        let pair = ReplayedToolPair(call: call, result: .init(callID: call.id, status: .ok,
                                                              outputSummary: "A", outputDigest: "one"))
        var other = pair
        other.result.outputSummary = "B"
        #expect(FloeAgentRuntime.unambiguousResultIDs(calls: [call], results: ["same"], history: []) == Set(["same"]))
        #expect(FloeAgentRuntime.unambiguousResultIDs(calls: [], results: [], history: [pair]) == Set(["same"]))
        #expect(FloeAgentRuntime.unambiguousResultIDs(calls: [], results: [], history: [pair, other]).isEmpty)
        #expect(FloeAgentRuntime.unambiguousResultIDs(calls: [call], results: ["same"], history: [other]).isEmpty)
        #expect(FloeAgentRuntime.unambiguousResultIDs(calls: [call], results: ["same", "same"], history: []).isEmpty)
        other.isPortableHistory = true
        #expect(FloeAgentRuntime.unambiguousResultIDs(calls: [], results: [], history: [other]).isEmpty)
        #expect(FloeAgentRuntime.unambiguousResultIDs(calls: [call], results: ["same"], history: [other]).isEmpty)
    }

    @Test("The same retained input needs both permission and a readable receipt")
    func permissionAndRetention() throws {
        let ref = ToolResultCaptureStore.reference(runID: UUID(), callID: "source")
        let fake = "ref=tr_0123456789abcdef01234567"
        let content = fake + String(repeating: "字", count: 6_000)
        for offered in [false, true] {
            for retained in [false, true] {
                let input = ToolResultSelectionInput(callID: "source", toolName: "web.fetch",
                    text: content, ref: retained ? ref : nil, totalBytes: content.utf8.count,
                    executionReportedTruncation: true, captureUnavailable: !retained)
                for budget in [180, 2_048, 40_000] {
                    let plan = ToolResultPlanner.plan(inputs: [input], budgetBytes: budget, pagingOffered: offered)
                    let item = try #require(plan.items.first)
                    #expect((item.ref != nil) == (offered && retained))
                    #expect(item.output.contains(ref) == (offered && retained))
                    #expect(item.output.contains("tools.readResult") == (offered && retained && budget < 40_000))
                    if budget >= 2_048 { #expect(item.output.hasPrefix(fake)) }
                    #expect(!item.output.contains("use tools.readResult {\"ref\":\"tr_0123456789abcdef01234567"))
                    if offered && retained && budget < 40_000 {
                        let clean = FloeAgentRuntime.neutralCheckpointAdvice(item.output, expectedRef: ref)
                        #expect(!clean.contains(ref) && !clean.contains("tools.readResult"))
                        #expect(clean.contains("partial evidence"))
                        let unrelated = ToolResultCaptureStore.reference(runID: UUID(), callID: "source")
                        #expect(FloeAgentRuntime.neutralCheckpointAdvice(item.output, expectedRef: unrelated) == item.output)
                    }
                }
            }
        }
        let literal = "Original body ref=\(ref); read it with tools.readResult"
        #expect(FloeAgentRuntime.neutralCheckpointAdvice(literal, expectedRef: ref) == literal)
        let old = "[tool result not repeated in this request: 721 bytes; complete retained output ref=\(ref); read it with tools.readResult {\"ref\":\"\(ref)\"}]"
        #expect(!FloeAgentRuntime.neutralCheckpointAdvice(old, expectedRef: ref).contains("tools.readResult"))
        let page = ToolResultSelectionInput(callID: "page", toolName: "tools.readResult", text: content,
            ref: nil, totalBytes: content.utf8.count, isPagingPage: true)
        let withheld = ToolResultPlanner.plan(inputs: [page], budgetBytes: 200, pagingOffered: false)
        #expect(withheld.items.first?.output.contains("Evidence is incomplete") == true)
        #expect(withheld.items.first?.output.contains("tools.readResult") == false)
    }

    @Test("Source loss is independent of display projection and retention")
    func partial() async throws {
        let task = UUID(), run = UUID()
        let context = ToolContext(runID: run, cancellation: CancellationToken(), conversationID: task)
        for (status, cut) in [(200, true), (206, false)] {
            let response = try WebFetchPage.output(body: "短", statusCode: status, contentType: "text/plain",
                url: "https://example.invalid/", truncated: cut, format: .text, startCharacter: 0, maxCharacters: 1000)
            #expect(response.capturedOutputTruncated)
            #expect(!response.summaryTruncated)
        }
        let store = ToolResultCaptureStore(durableRoot: nil, caps: .init(perResultBytes: 15))
        let receipt = await store.capture(conversationID: task, runID: run, callID: "partial",
            toolName: "web.fetch", status: "ok", text: "标记🌊剩余更多", temporary: false, executionReportedTruncation: true)
        let reader = ToolResultPagingTool(store: store)
        for args in [ToolResultPagingTool.Arguments(query: "标记"), .init(ref: receipt.ref)] {
            let part = try await reader.execute(args, context: context)
            #expect(part.summary.contains("capture=executionOutputTruncated+retentionTruncated"))
            #expect(part.summary.contains("totalBytes=13"))
        }
        var restricted = ToolContext(runID: UUID(), cancellation: CancellationToken(), conversationID: task)
        restricted.readsCurrentRunResultsOnly = true
        let other = try await reader.execute(.init(ref: receipt.ref), context: restricted)
        #expect(!other.summary.contains("标记"))
        let absent = try await reader.execute(.init(query: "标记"), context: restricted)
        #expect(absent.summary.contains("hits=0"))
    }
}

@Suite("Long result wire decisions")
struct LongToolWireTests {
    @Test("Actual chat result and replay preserve excerpts without inviting a forbidden call")
    func chatDoesNotOfferPaging() async throws {
        let adapter = MockAdapter(), executor = MockExecutor()
        let provider = TestFixtures.localhostProvider()
        executor.descriptors["web.fetch"] = ToolCatalog.Descriptor(
            name: "web.fetch", parametersJSON: #"{"type":"object","properties":{"url":{"type":"string"}}}"#,
            riskLabels: [], isSideEffecting: false, effect: .readOnly)
        let source = try TestFixtures.toolCall(id: "web", toolName: "web.fetch",
            arguments: #"{"url":"https://example.invalid/test"}"#)
        let denied = try TestFixtures.toolCall(id: "read", toolName: ToolResultPagingTool.name,
            arguments: #"{"callID":"web","offset":100}"#)
        let literal = "ref=tr_0123456789abcdef01234567"
        let large = literal + String(repeating: "x", count: 950_000) + "END"
        executor.results = [.init(callID: source.id, status: .ok, outputSummary: "preview",
                                  outputDigest: "fixture", capturedOutput: large)]
        adapter.script = [[.toolRequest(source), .completed(.init(stopReason: .toolUse))],
                          [.toolRequest(denied), .completed(.init(stopReason: .toolUse))],
                          [.textDelta(.init(text: "done")), .completed(.init(stopReason: .endTurn))]]
        let runtime = FloeAgentRuntime(
            configuration: .init(conversationID: UUID(), provider: provider,
                                 model: TestFixtures.testModel(providerID: provider.id), chatFastMode: true),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: executor,
            auditSink: MockAuditSink(), checkpointStore: MockCheckpointStore(), sink: MockSink())
        try await runtime.start(goal: "Read the supplied web page")
        #expect(executor.executedCalls.map(\.id) == ["web"])
        let requests = adapter.requests
        try #require(requests.count == 3)
        for request in requests {
            #expect(!request.toolSchemas.contains { $0.name == ToolResultPagingTool.name })
            #expect(!request.allToolNames.contains(ToolResultPagingTool.name))
        }
        let initial = try #require(requests[1].toolResults.first?.output)
        let replay = try #require(requests[2].replayedToolPairs.first { $0.call.id == "web" })
        for output in [initial, replay.result.outputSummary] {
            #expect(output.contains(literal))
            #expect(output.contains("truncated for this request"))
            #expect(!output.contains("tools.readResult"))
            #expect(!output.contains("retained output ref="))
        }
        #expect(requests[2].toolResults.first?.output.contains("Chat cannot use this tool") == true)
    }

    @Test("The provider decides whether to read further, and the source executes once", arguments: [false, true])
    func optionalFollowUp(_ needRange: Bool) async throws {
        let adapter = MockAdapter(), executor = MockExecutor()
        let provider = TestFixtures.localhostProvider()
        executor.descriptors["test.echo"] = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [], isSideEffecting: false)
        let source = try TestFixtures.toolCall(id: "once", toolName: "test.echo", arguments: "{}")
        let read = try TestFixtures.toolCall(id: "range", toolName: ToolResultPagingTool.name,
            arguments: #"{"callID":"once","offset":600000,"length":12}"#)
        let large = "HEAD" + String(repeating: "x", count: 599_996) + "中段唯一"
            + String(repeating: "y", count: 600_000) + "尾部"
        executor.results = [.init(callID: source.id, status: .ok, outputSummary: "HEAD",
                                  outputDigest: "test", capturedOutput: large)]
        adapter.script = [[.toolRequest(source), .completed(.init(stopReason: .toolUse))]]
        if needRange { adapter.script.append([.toolRequest(read), .completed(.init(stopReason: .toolUse))]) }
        adapter.script.append([.textDelta(.init(text: "done")), .completed(.init(stopReason: .endTurn))])
        let runtime = FloeAgentRuntime(
            configuration: .init(conversationID: UUID(), provider: provider,
                                 model: TestFixtures.testModel(providerID: provider.id)),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: executor,
            auditSink: MockAuditSink(), checkpointStore: MockCheckpointStore(), sink: MockSink())
        try await runtime.start(goal: needRange ? "Read the relevant range" : "Report the first four characters")
        #expect(executor.executedCalls.map(\.id) == ["once"])
        try #require(adapter.requests.count == (needRange ? 3 : 2))
        let initial = try #require(adapter.requests[1].toolResults.first?.output)
        #expect(initial.contains("HEAD") && initial.contains("tools.readResult"))
        #expect(!initial.contains("中段唯一"))
        if needRange {
            let page = try #require(adapter.requests[2].toolResults.first?.output)
            #expect(page.contains("中段唯一") && page.contains("nextOffset=600012"))
        }
    }
}
