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

    // Keep the shared destructive-action gate first. The native Windows
    // shells also have disk, volume and recursive deletion commands.
    private static func stopped(_ command: String) throws -> Bool {
        let shared = try CatastrophicActionGate.withBundledPatterns()
        if shared.evaluate(command: command).stopped { return true }
        let rules = #"""
        [
            {"id": "windows-disk", "regex": "\\b(?:clear-disk|format-volume|remove-partition|remove-virtualdisk|reset-physicaldisk|diskpart(?:\\.exe)?)\\b|\\bformat(?:\\.com)?\\s+(?:/\\S+\\s+)*[a-z]:", "reason": "Disk or volume changes"},
            {"id": "windows-root", "regex": "\\b(?:remove-item|ri|rm|del|erase|rd|rmdir)(?:\\.exe)?\\s+(?:[-/]\\S+\\s+)*(?:-path:|-literalpath:)?(?:[a-z]:|%systemdrive%|%userprofile%|%windir%|%systemroot%|\\$env:(?:systemdrive|userprofile|windir|systemroot)|\\$home|~)(?:[\\\\/](?:windows(?:[\\\\/]system32)?|users|program files(?: \\(x86\\))?|programdata))?[\\\\/]?(?:\\*|\\*\\.\\*)?(?=\\s|[;&|,)]|$)", "reason": "Deletion of a protected directory"}
        ]
        """#
        let patterns = try JSONDecoder().decode([CatastrophicActionGate.Pattern].self, from: Data(rules.utf8))
        let native = try CatastrophicActionGate(patterns: patterns)
        let plain = command.replacingOccurrences(of:"^", with:"").replacingOccurrences(of:"`", with:"")
        return native.evaluate(command: plain).stopped
    }

    // This one-shot pipe has no tool channel or persistent conversation. The
    // Windows host has already verified the canonical target and operation.
    public static func approval(_ data: Data) async -> String {
        guard data.count <= 131072 else { return "ask" }
        do {
            if let command = try? JSONDecoder().decode(String.self, from: data) {
                return try stopped(command) ? "stopped" : "clear"
            }
            let request = try JSONDecoder().decode(Review.self, from: data)
            guard request.mode == .automatic else { return "ask" }
            let call = try ToolCall(id: UUID().uuidString, toolName: request.tool,
                                    argumentsJSON: Data(request.arguments.utf8), scope: .local)
            let risks: Set<String>
            if request.tool == "exec.shell" {
                guard let args = try JSONSerialization.jsonObject(with: call.argumentsJSON) as? [String: Any],
                      let command = args["command"] as? String, !command.isEmpty else { return "ask" }
                if try stopped(command) { return "stopped" }
                risks = ["executesCode", "writesFiles"]
            } else {
                risks = ["writesFiles"]
                guard ["workspace.createFile","workspace.writeFile","workspace.applyPatch"].contains(request.tool),
                      TaskFileApproval.canRemember(call, risks: risks) else { return "ask" }
                switch RepositoryBoundaryDetector.classify(path: request.target) {
                case .outsideWorktree:
                    // Only the host-validated reversible document subset is eligible.
                    return "routine"
                case .undetermined: return "ask"
                case .insideWorktree: break
                }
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
            // Commands and repository writes need a concrete reviewer verdict.
            let decision = try await ModelApprovalPolicy(backend: backend).decide(action)
            return decision.logLabel
        } catch { return "ask" }
    }
}
