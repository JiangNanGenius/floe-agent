import Foundation
import FloeCore
import FloeModels
import FloeDesktopResults

/// One per user turn. Delegate retry and cycle detection to the shared harness.
struct DesktopToolProgress {
    private var guardrail = ToolLoopGuard()
    private var stoppedRoutes = Set<String>()
    private var warned = false
    private(set) var stalled = false

    // Keep diagnostic excerpts from untrusted tool output out of system messages.
    var guidance: String? {
        if stalled {
            return "Repeated tool calls made no progress. No further actions are available. Respond in the user's language. Report verified results, the blocker and what remains. Do not call tools."
        }
        return warned ? "An operation repeated without progress or failed several times. Review the results and arguments. Change approach or report the blocker. Do not repeat the same attempt." : nil
    }

    mutating func beginBatch() {
        warned = false
        stoppedRoutes.removeAll(keepingCapacity: true)
        guardrail.beginSettleBatch()
    }

    mutating func suppressed(_ call: ToolCall) -> ToolResult? {
        if let decision = guardrail.blockDecision(for: call) {
            warned = true
            stalled = stalled || decision.shouldStop
        } else if stoppedRoutes.isEmpty || !stoppedRoutes.contains(ToolLoopGuard.canonicalRoute(for: call)) {
            return nil
        }
        let note = "Unchanged retry skipped. This call did not execute. Refer to the earlier result."
        return ToolResult(callID: call.id, status: .failed, outputSummary: note,
                          outputDigest: FloeDigest.sha256Hex(Data(note.utf8)))
    }

    mutating func observe(_ call: ToolCall, _ result: ToolResult, raw: ToolResult) {
        // A successful opaque shell command can still be the same empty read.
        let mutation = Self.mutations.contains(call.toolName)
        var evidence = result
        if call.toolName == "exec.shell", let body = raw.capturedOutput {
            evidence.nativeShellOutcomeDigest = Self.shellDigest(body)
        }
        if let decision = guardrail.record(call: call, result: evidence, isSideEffecting: mutation) {
            warned = true
            if decision.shouldStop {
                stoppedRoutes.insert(ToolLoopGuard.canonicalRoute(for: call))
                stalled = true
            }
        } else if result.status == .ok && (mutation || call.toolName.hasSuffix(".wait")) {
            warned = false
            stalled = false
            stoppedRoutes.removeAll(keepingCapacity: true)
        }
    }

    mutating func endBatch() {
        if let decision = guardrail.endSettleBatch() {
            warned = true
            stalled = stalled || decision.shouldStop
        }
    }

    private static let mutations: Set<String> = [
        "workspace.createFile", "workspace.writeFile", "workspace.applyPatch", "workspace.undo",
        "network.download", "jobs.submit", "jobs.cancel", "plan.submit", "checklist.updatePlan", "user.ask"
    ]

    // Only ignore the elapsed time in ShellTools' native envelope. Keep all
    // stdout/stderr bytes (including user data named durationMs) and exit status.
    private static func shellDigest(_ body: String) -> String? {
        guard body.hasPrefix("stdoutBytes="), let first = body.firstIndex(of: "\n") else { return nil }
        let rest = body[body.index(after: first)...]
        guard let end = rest.firstIndex(of: "\n"), rest[end...].hasPrefix("\n[stdout]\n") else { return nil }
        let header = String(rest[..<end])
        guard header.hasPrefix("host="),
              let duration = header.range(of: #" durationMs=[0-9]+(?=( timeoutAdvisory=[0-9]+)?$)"#,
                                          options: .regularExpression),
              header[..<duration.lowerBound].contains(" exit=") else { return nil }
        var stable = Data(body[...first].utf8)
        stable.append(contentsOf: header[..<duration.lowerBound].utf8)
        stable.append(contentsOf: header[duration.upperBound...].utf8)
        stable.append(contentsOf: rest[end...].utf8)
        return FloeDigest.sha256Hex(stable)
    }
}
