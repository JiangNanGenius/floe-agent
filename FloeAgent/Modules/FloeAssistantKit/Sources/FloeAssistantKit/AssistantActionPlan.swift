// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Parse a proposed plan as data. No model-supplied step can execute a tool
/// or mark a task complete. Only a checked, ordered Markdown copy is saved.
public struct AssistantActionPlan: Decodable, Sendable {
    struct Step: Decodable, Sendable {
        let action: String
        let dependsOn: [Int]
        let check: String
    }
    let title: String
    let steps: [Step]

    public static let instructions = """
        Prepare an actionable plan in the input language. Return only JSON with this shape:
        {"title":"...","steps":[{"action":"...","dependsOn":[],"check":"..."}]}.
        Use 1 to 32 distinct ordered actions. Give each an observable acceptance check.
        Dependencies must be unique one-based indices of earlier steps. Use [] for independent steps.
        Include missing prerequisites as actions to confirm, never claim completion. Use plain text only.
        """

    public static func markdown(from response: String, chinese: Bool) throws -> String {
        var text = response.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```"), text.hasSuffix("```"), let start = text.firstIndex(of: "\n"),
           ["```", "```json"].contains(text[..<start].lowercased()) {
            text = String(text[start...].dropLast(3))
        }
        guard text.utf8.count <= 128 * 1024,
              let plan = try? JSONDecoder().decode(Self.self, from: Data(text.utf8)),
              (1...32).contains(plan.steps.count) else { throw AssistantError.invalidDraft }
        func plain(_ value: String) throws -> String {
            let value = value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !value.isEmpty, value.count <= 500 else { throw AssistantError.invalidDraft }
            return value.replacingOccurrences(of: "\\", with: "\\\\")
                .replacingOccurrences(of: "[", with: "\\[")
                .replacingOccurrences(of: "<", with: "&lt;")
        }
        var rows = ["# " + (try plain(plan.title))]
        var seen = Set<String>()
        for (index, step) in plan.steps.enumerated() {
            let action = try plain(step.action)
            let check = try plain(step.check)
            guard seen.insert(action.lowercased()).inserted,
                  Set(step.dependsOn).count == step.dependsOn.count,
                  step.dependsOn.allSatisfy({ $0 > 0 && $0 <= index }) else { throw AssistantError.invalidDraft }
            var row = "- [ ] \(index + 1). " + action
            if !step.dependsOn.isEmpty {
                row += "\n  - " + (chinese ? "先完成第 " : "After step ") +
                    step.dependsOn.map(String.init).joined(separator: ", ") + (chinese ? " 步" : "")
            }
            row += "\n  - " + (chinese ? "验收 · " : "Check · ") + check
            rows.append(row)
        }
        return rows.joined(separator: "\n\n") + "\n"
    }
}
