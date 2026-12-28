// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeCore
import FloeModels
import FloeProviders
import FloeSecurity
import FloeTools
import FloeTestSupport
@testable import FloeAgentRuntime

@Suite("Parent wire: locate and verify a final field")
struct TailLookupWireTests {
    /// The script knows the record format, never the generated reference,
    /// the variable position of the record, or the answer it contains.
    private final class Inspector: ProviderAdapter, Sendable {
        let protocolKind: ModelProtocol = .openAIResponses
        private let history = AsyncLock<[ProviderStreamRequest]>([])
        var requests: [ProviderStreamRequest] { history.withLock { $0 } }

        func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }

        func stream(request: ProviderStreamRequest, credentials: ProviderCredentials) -> AsyncThrowingStream<AgentEvent, Error> {
            let index = history.withLock { requests in
                requests.append(request)
                return requests.count - 1
            }
            let events: [AgentEvent]
            do {
                let call: ToolCall
                switch index {
                case 0:
                    call = try TestFixtures.toolCall(id: "source", toolName: "test.echo", arguments: "{}")
                case 1:
                    let evidence = try #require(request.toolResults.first { $0.callID == "source" }?.output)
                    try #require(evidence.contains("tools.readResult"))
                    try #require(!evidence.contains("尾账定位"))
                    try #require(request.toolSchemas.contains { $0.name == ToolResultPagingTool.name })
                    call = try TestFixtures.toolCall(id: "lookup", toolName: ToolResultPagingTool.name,
                                                    arguments: #"{"query":"尾账定位"}"#)
                case 2:
                    let search = try #require(request.toolResults.first { $0.callID == "lookup" }?.output)
                    try #require(search.contains("mode=search") && search.contains(" hits=1 "))
                    let hits = search.split(separator: "\n").filter { $0.hasPrefix("ref=") }
                    try #require(hits.count == 1)
                    let hit = try #require(hits.first)
                    let fields = hit.split(separator: " ")
                    try #require(fields.contains("callID=source") && fields.contains("capture=complete"))
                    let reference = try #require(fields.first { $0.hasPrefix("ref=") })
                    let ref = String(reference.dropFirst(4))
                    try #require(ToolResultCaptureStore.isGeneratedReference(ref))
                    let position = try #require(fields.first { $0.hasPrefix("matchOffset=") })
                    let match = try #require(Int(position.dropFirst("matchOffset=".count)))
                    try #require((0...2_097_152).contains(match))
                    try #require(request.toolSchemas.contains { $0.name == ToolResultPagingTool.name })
                    let args = try JSONSerialization.data(withJSONObject: [
                        "ref": ref, "offset": match + 300_012, "length": 12
                    ] as [String: Any], options: [.sortedKeys])
                    call = try ToolCall(id: "trailer", toolName: ToolResultPagingTool.name,
                                        argumentsJSON: args, scope: .local)
                case 3:
                    let page = try #require(request.toolResults.first { $0.callID == "trailer" }?.output)
                    let marker = try #require(page.range(of: "\n--- output ---\n"))
                    return Self.response([.textDelta(.init(text: String(page[marker.upperBound...]))),
                                          .completed(.init(stopReason: .endTurn))])
                default:
                    Issue.record("Unexpected extra inference")
                    return Self.response([.completed(.init(stopReason: .endTurn))])
                }
                events = [.toolRequest(call), .completed(.init(stopReason: .toolUse))]
            } catch {
                Issue.record("Invalid synthetic tool exchange")
                return Self.response([.completed(.init(stopReason: .endTurn))])
            }
            return Self.response(events)
        }

        private static func response(_ events: [AgentEvent]) -> AsyncThrowingStream<AgentEvent, Error> {
            AsyncThrowingStream { continuation in
                for event in events { continuation.yield(event) }
                continuation.finish()
            }
        }
    }

    @Test("One source call, one actual search hit, one exact UTF-8 tail read", arguments: [0, 113])
    func tailBySearch(_ variation: Int) async throws {
        let provider = TestFixtures.localhostProvider()
        let adapter = Inspector(), executor = MockExecutor(), sink = MockSink()
        executor.descriptors["test.echo"] = ToolCatalog.Descriptor(name: "test.echo", riskLabels: [],
                                                                  isSideEffecting: false, effect: .readOnly)
        let lead = "起始\n" + String(repeating: "甲乙🌊", count: 81_500 + variation)
        let record = "尾账定位" + String(repeating: "数", count: 100_000)
        let answer = variation == 0 ? "款项已结" : "待人复核"
        let text = lead + record + answer // No trailing newline.
        executor.results = [.init(callID: "source", status: .ok, outputSummary: "起始",
                                  outputDigest: FloeDigest.sha256Hex(Data(text.utf8)), capturedOutput: text)]
        let runtime = FloeAgentRuntime(
            configuration: .init(conversationID: UUID(), provider: provider,
                                 model: TestFixtures.testModel(providerID: provider.id)),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: executor,
            auditSink: MockAuditSink(), checkpointStore: MockCheckpointStore(), sink: sink)
        try await runtime.start(goal: "核对尾账定位起始后 300012 字节处的 12 字节字段，并确认该字段刚好结束于文件尾。")
        #expect(await runtime.state.name == "completed")
        #expect(executor.executedCalls.map(\.id) == ["source"])
        let requests = adapter.requests
        try #require(requests.count == 4)
        #expect(requests.map { $0.toolResults.map(\.callID) } == [[], ["source"], ["lookup"], ["trailer"]])
        let lookup = try #require(requests[2].toolResults.first?.output)
        #expect(lookup.contains(" matchOffset=\(lead.utf8.count) "))
        #expect(!lookup.contains(answer))
        let page = try #require(requests[3].toolResults.first?.output)
        let header = try #require(page.split(separator: "\n").first { $0.hasPrefix("status=ok ref=") })
        let ref = try #require(header.split(separator: " ").first { $0.hasPrefix("ref=") })
        #expect(lookup.contains("\n\(ref) "))
        #expect(header.contains(" offset=\((lead + record).utf8.count) returnedBytes=12 "))
        #expect(header.contains(" endOffset=\(text.utf8.count) totalBytes=\(text.utf8.count) nextOffset=none "))
        #expect(page.hasSuffix("\n--- output ---\n" + answer))
        let final = sink.events.compactMap { event -> String? in
            if case .textDelta(let delta) = event { return delta.text }
            return nil
        }
        #expect(final.last == answer)
    }
}
