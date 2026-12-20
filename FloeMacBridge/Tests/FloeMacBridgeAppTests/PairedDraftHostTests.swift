// SPDX-License-Identifier: MPL-2.0
#if os(macOS)
import FloeMacBridgeProtocol
@testable import FloeMacBridgeApp
import Foundation
import Testing

@Test
func pairedDraftHostRecoversReceiptWithoutReplayingAndKeepsGrantsSeparate() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let host = PairedDraftHost(directory: directory)
    let grant = UUID(), taskID = UUID().uuidString
    let project = UUID().uuidString, other = UUID().uuidString
    let notes = Data("# Brief\n- Design 2 days x 100 CNY\n".utf8)
    func request(_ action: String, _ input: [String: BridgeValue], scope: String? = nil) throws -> Data {
        try BridgeWire.encode(["version": BridgeValue.integer(1), "projectID": .string(scope ?? project), "action": .string(action), "input": .object(input)])
    }
    let payload = try BridgeProjectFollowUp.submitRequest(taskID: taskID, projectID: project,
        workspaceID: project, sourcePath: "notes/project.md", notes: notes, title: "New revision")
    let message = try request("followup.submit", payload)
    _ = try await host.handle(peer: "client", grant: grant, request: message)
    let restarted = PairedDraftHost(directory: directory)
    let receipt = try request("followup.receipt", ["taskID": .string(taskID)])
    for operation in ["followup.cancel", "followup.receipt", "followup.confirm"] {
        let foreign = try request(operation, ["taskID": .string(taskID)], scope: other)
        await #expect(throws: BridgeFailure.self) {
            try await restarted.handle(peer: "client", grant: grant, request: foreign)
        }
    }
    let mismatched = try request("followup.submit", payload, scope: other)
    await #expect(throws: BridgeFailure.self) {
        try await restarted.handle(peer: "client", grant: grant, request: mismatched)
    }
    let data = try await restarted.handle(peer: "client", grant: grant, request: receipt)
    let (info, text) = try BridgeProjectFollowUp.parseReceipt(BridgeWire.decode([String: BridgeValue].self, from: data))
    #expect(info.taskID == taskID && info.sourceSHA256 == BridgeWire.digest(notes))
    #expect(info.draftSHA256 == BridgeWire.digest(Data(text.utf8)) && text.contains("Design"))
    #expect(!info.sentExternally && !info.executedCommand)
    _ = try await restarted.handle(peer: "client", grant: grant, request: message)
    let jobs = try await restarted.handle(peer: "client", grant: grant, request: request("followup.query", [:]))
    #expect(try BridgeWire.decode([String: BridgeValue].self, from: jobs)["tasks"]?.array?.count == 1)
    await #expect(throws: BridgeFailure.self) {
        try await restarted.handle(peer: "client", grant: UUID(), request: receipt)
    }
    await #expect(throws: BridgeFailure.self) {
        try await restarted.handle(peer: "client", grant: grant, request: request("exec", [:]))
    }
}
#endif
