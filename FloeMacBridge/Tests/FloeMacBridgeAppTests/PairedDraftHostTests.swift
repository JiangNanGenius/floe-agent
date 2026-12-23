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
    let reviews = try await restarted.projects(peer: "client", grant: grant)
    #expect(reviews.count == 1)
    #expect(reviews.first?.id == project)
    #expect(reviews.first?.tasks.map(\.id) == [taskID])
    let stranger = try await restarted.projects(peer: "other", grant: grant)
    #expect(stranger.isEmpty)
    let rotated = try await restarted.projects(peer: "client", grant: UUID())
    #expect(rotated.isEmpty)
    let closed = PairedDraftHost(directory: directory, authorization: { _ in nil })
    await #expect(throws: BridgeFailure.self) {
        try await closed.projects(peer: "client", grant: grant)
    }
    await #expect(throws: BridgeFailure.self) {
        try await closed.handle(peer: "client", grant: grant, request: message)
    }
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
    // A completed journal entry alone is insufficient if its local receipt
    // is missing confirmation or has been replaced.
    let root = try await restarted.workspace(for: grant).appendingPathComponent(project)
    let file = root.appendingPathComponent(BridgeProjectFollowUp.receiptPath(taskID: taskID))
    let original = try Data(contentsOf: file)
    var missing = try BridgeWire.decode(BridgeProjectFollowUp.QuoteDraftReceipt.self, from: original)
    missing.confirmedAt = nil
    try BridgeWire.encode(missing).write(to: file, options: .atomic)
    await #expect(throws: BridgeFailure.self) {
        try await restarted.handle(peer: "client", grant: grant, request: receipt)
    }
    try original.write(to: file, options: .atomic)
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

@Test
func pairedDraftHostBlocksPendingReceiptsForLegacyClients() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let grant = UUID(), project = UUID().uuidString, id = UUID().uuidString
    let host = PairedDraftHost(directory: directory)
    func call(_ action: String, _ input: [String: BridgeValue]) async throws -> Data {
        let envelope = try BridgeWire.encode(["version": BridgeValue.integer(1), "projectID": .string(project),
                                              "action": .string(action), "input": .object(input)])
        return try await host.handle(peer: "legacy", grant: grant, request: envelope)
    }
    let task = ["taskID": BridgeValue.string(id)]
    let submit = try BridgeProjectFollowUp.submitRequest(taskID: id, projectID: project, workspaceID: project,
        sourcePath: "notes/test.md", notes: Data("- Design 2 hours x 21 CNY".utf8), title: "Review", requireConfirmation: true)
    _ = try await call("followup.submit", submit)
    await #expect(throws: BridgeFailure.self) { try await call("followup.receipt", task) }
    await #expect(throws: BridgeFailure.self) {
        try await call("followup.receipt", ["taskID": .string(id), "localReview": .bool(true), "preview": .bool(true)])
    }
    let (pending, markdown) = try await host.localPreview(peer: "legacy", grant: grant, project: project, taskID: id)
    #expect(pending.requiresConfirmation && pending.confirmedAt == nil && markdown.contains("Design"))
    _ = try await call("followup.confirm", task)
    let data = try await call("followup.receipt", task)
    let (final, result) = try BridgeProjectFollowUp.parseReceipt(BridgeWire.decode([String: BridgeValue].self, from: data))
    #expect(!final.requiresConfirmation && final.confirmedAt != nil && markdown == result)
}
#endif
