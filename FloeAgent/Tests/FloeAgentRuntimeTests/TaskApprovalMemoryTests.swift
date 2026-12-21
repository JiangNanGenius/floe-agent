// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeAgentRuntime
import FloeModels
import FloePersistence
import FloeSecurity
import FloeTestSupport

@Suite struct TaskApprovalMemoryTests {
    @Test func scopedRevocableGrant() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let store = SQLiteWorkspaceStore(database: database)
        let workspace = WorkspaceRecord(id: UUID(), name: "work", rootBookmark: Data([1]),
            activeTarget: .local, inspectorState: InspectorState(isExpanded: true, selectedRelativePath: nil),
            instructionsRelativePath: "FLOE.md")
        try await store.saveWorkspace(workspace)
        let run = UUID(), conversation = UUID()
        try await SQLiteConversationStore(database: database).saveConversation(
            .init(id: conversation, title: "approval", createdAt: Date(), updatedAt: Date()))
        let provider = TestFixtures.localhostProvider()
        let memory = TaskApprovalMemory(store: store, workspaceID: workspace.id, project: true)
        func request(_ path: String, runID: UUID, environment: String = "guest") throws -> TaskApprovalMemory.Request {
            let configuration = FloeAgentRuntime.Configuration(
                conversationID: conversation, provider: provider, model: TestFixtures.testModel(providerID: provider.id),
                workspaceRootURL: FileManager.default.temporaryDirectory, environmentID: environment)
            let call = try ToolCall(id: UUID().uuidString, toolName: "file.process",
                                    argumentsJSON: JSONEncoder().encode(["path":path]), scope: .local)
            return try #require(memory.request(call: call, descriptor: "v1", risks: ["writesFiles"],
                                               runID: runID, configuration: configuration, generation: 1))
        }
        let a = try request("a", runID: run), b = try request("b", runID: run)
        let next = try request("a", runID: UUID())
        let other = try request("a", runID: run, environment: "other")
        var scope = ApprovalScope(toolName: "file.process", singleUse: false, toolAuthorizationIdentity: "v1")
        let grant = await memory.record(ApprovalGrant(scope: scope, expiresAt: nil, policyName: "human"), for: a)
        #expect(await memory.lookup(a)?.id == grant.id)
        #expect(await memory.lookup(b) == nil)
        #expect(await memory.lookup(next) == nil)
        #expect(await memory.lookup(other) == nil)
        try await store.retireTaskGrants(runID: run)
        #expect(await memory.lookup(a) == nil)
        scope.rememberForProject = true
        let project = await memory.record(ApprovalGrant(scope: scope, expiresAt: nil, policyName: "human"), for: a)
        #expect(await memory.lookup(next)?.id == project.id)
        try await store.deleteGrant(id: project.id)
        #expect(await memory.lookup(a) == nil)
    }
}
