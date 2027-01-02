// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeApproval
import FloeModels
import FloeSecurity

extension HostRunService {
    private struct Review: Decodable {
        let mode: TaskApprovalMode
        let tool, arguments, target, instruction: String
        let provider: WireProvider?
        let baseUrl, model, key: String?
        let thinking: Bool
        let omitReasoningParameters: Bool?
    }

    // This one-shot pipe has no tool channel or persistent conversation. The
    // Windows host has already verified the canonical target and operation.
    public static func approval(_ data: Data) async -> String {
        guard data.count <= 131072 else { return "ask" }
        do {
            if let command = try? JSONDecoder().decode(String.self, from: data) {
                let gate = try CatastrophicActionGate.withBundledPatterns()
                return gate.evaluate(command: command).stopped ? "stopped" : "clear"
            }
            let request = try JSONDecoder().decode(Review.self, from: data)
            guard request.mode == .automatic,
                  ["workspace.createFile","workspace.writeFile","workspace.applyPatch"].contains(request.tool)
            else { return "ask" }
            let call = try ToolCall(id: UUID().uuidString, toolName: request.tool,
                                    argumentsJSON: Data(request.arguments.utf8), scope: .local)
            let risks: Set<String> = ["writesFiles"]
            guard TaskFileApproval.canRemember(call, risks: risks) else { return "ask" }
            switch RepositoryBoundaryDetector.classify(path: request.target) {
            case .outsideWorktree:
                // Only the host-validated reversible document subset is eligible.
                return "routine"
            case .undetermined: return "ask"
            case .insideWorktree: break
            }
            guard let wire = request.provider, let address = request.baseUrl,
                  let url = URL(string: address), url.user == nil, url.password == nil,
                  url.query == nil, url.fragment == nil, let host = url.host,
                  url.scheme == "https" || (url.scheme == "http" && ["localhost","127.0.0.1","::1","[::1]"].contains(host)),
                  let name = request.model, !name.isEmpty, let key = request.key
            else { return "ask" }
            let (provider, base) = profiles(endpoint: wire, baseURL: url, name: name)
            var model = base
            model.omitReasoningParameters = request.omitReasoningParameters == true
            let backend = ApprovalModelBackend(provider: provider, model: model,
                credentials: credentials(key), thinking: request.thinking)
            let action = ProposedAction(toolCall: call, riskLabels: risks, userGoal: request.instruction,
                                        userRequests: [request.instruction], hostAndPathScope: .local)
            // Windows repository writes require an actual verdict, even for
            // tools exempted by AutomaticApprovalPolicy in other environments.
            let decision = try await ModelApprovalPolicy(backend: backend).decide(action)
            return decision.logLabel
        } catch { return "ask" }
    }
}
