// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels
import FloePersistence
import FloeSecurity

/// A decision authorizes the same request, never another operation of a
/// multi-action tool. Raw arguments and file contents are not stored.
public struct TaskApprovalMemory: Sendable {
    let store: SQLiteWorkspaceStore
    let workspaceID: UUID?
    let project: Bool

    let writableMounts: [String: String]

    public init(store: SQLiteWorkspaceStore, workspaceID: UUID?, project: Bool,
                writableMounts: [String: String] = [:]) {
        self.writableMounts = project && workspaceID != nil ? writableMounts : [:]
        self.store = store
        self.workspaceID = workspaceID
        self.project = project && workspaceID != nil
    }

    struct Request: Sendable {
        let task: String
        let project: String?
        let taskPolicy: String
        let conversation: UUID
        let tool: String
        let descriptor: String
        let paths: [String]
    }

    func request(call: ToolCall, descriptor: String, risks: Set<String>, runID: UUID,
                 configuration: FloeAgentRuntime.Configuration, generation: Int64?) -> Request? {
        guard TaskFileApproval.canRemember(call, risks: risks),
              let arguments = try? JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any],
              let canonical = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys]) else { return nil }
        let root = configuration.workspaceRootURL?.resolvingSymlinksInPath().standardizedFileURL.path ?? ""
        let fields = ["ios.approval.v1", call.toolName, descriptor, workspaceID?.uuidString ?? "", root,
                      configuration.environmentID ?? "", generation.map(String.init) ?? "",
                      FloeDigest.sha256Hex(canonical)] + configuration.allowedWorkspacePaths.sorted()
        func key(_ more: [String]) -> String {
            FloeDigest.sha256Hex(Data((fields + more).map { "\($0.utf8.count):\($0)" }.joined().utf8))
        }
        let conversation = configuration.conversationID
        return Request(task: key(["task", conversation.uuidString, runID.uuidString]),
                       project: project && !root.isEmpty ? key(["project"]) : nil,
                       taskPolicy: "ios.task." + runID.uuidString, conversation: conversation,
                       tool: call.toolName, descriptor: descriptor,
                       paths: ["path", "from", "to"].compactMap { arguments[$0] as? String })
    }

    func lookup(_ request: Request) async -> ApprovalGrant? {
        for (key, policy) in [(request.task, request.taskPolicy), (request.project, "ios.project")] {
            guard let key, let row = try? await store.taskGrant(identity: key, policy: policy),
                  row.toolName == request.tool, row.workspaceID == workspaceID,
                  row.conversationID == (policy == "ios.project" ? nil : request.conversation) else { continue }
            var scope = ApprovalScope(toolName: request.tool, paths: request.paths, singleUse: false,
                                      toolAuthorizationIdentity: request.descriptor)
            scope.consentIdentity = key
            scope.rememberForProject = policy == "ios.project"
            return ApprovalGrant(id: row.id, scope: scope, expiresAt: row.expiresAt, decidedAt: row.decidedAt,
                                 policyName: "human")
        }
        return nil
    }

    func record(_ grant: ApprovalGrant, for request: Request) async -> ApprovalGrant {
        let project = grant.scope.rememberForProject == true && request.project != nil
        let identity = (project ? request.project : nil) ?? request.task
        var bound = grant
        bound.scope.paths = request.paths
        bound.scope.rememberForProject = project
        do {
            try await store.saveGrant(StoredGrant(id: grant.id, workspaceID: workspaceID,
                toolName: request.tool, paths: request.paths, singleUse: false,
                policyName: project ? "ios.project" : request.taskPolicy, expiresAt: grant.expiresAt,
                conversationID: project ? nil : request.conversation, authorizationIdentity: identity))
            bound.scope.consentIdentity = identity
        } catch {
            bound.scope.singleUse = true
        }
        return bound
    }
}
