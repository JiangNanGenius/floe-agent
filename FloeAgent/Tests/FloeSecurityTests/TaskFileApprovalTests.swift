// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeModels
@testable import FloeSecurity

@Suite struct TaskFileApprovalTests {
    private func action(_ name: String, _ args: [String: Any], root: URL,
                        request: String = "", guest: Bool = false) throws -> ProposedAction {
        let call = try ToolCall(id: "approval", toolName: name,
                                argumentsJSON: JSONSerialization.data(withJSONObject: args), scope: .local)
        var trusted = TrustedExecutionContext(environmentClass: guest ? .localLinuxVM : .localNative,
                                              workspaceRootPath: root.resolvingSymlinksInPath().path)
        trusted.taskAutomation = true
        trusted.removalDigests = TaskFileApproval.removalProof(for: call, rootURL: root,
            allowedPaths: [], request: request, created: [:])
        return ProposedAction(toolCall: call, riskLabels: ["writesFiles"], userGoal: request,
                              userRequests: [request], hostAndPathScope: .local, trustedContext: trusted)
    }

    @Test func bulkOrganizationRequiresNoInteractiveDecisions() async throws {
        let root = FileManager.default.temporaryDirectory
        let reviewer = DeterministicLocalApprovalPolicyTests.RecordingBackend()
        let automatic = AutomaticApprovalPolicy(backend: reviewer)
        for index in 0..<500 {
            let call = try action("workspace.moveFile", ["from": "图纸/图\(index)", "to": "归档/图\(index)"], root: root)
            #expect(try await HumanApprovalPolicy().decide(call).permitsExecution)
            #expect(try await automatic.decide(call).permitsExecution)
            #expect(!automatic.requiresModelReview(call))
        }
        #expect(reviewer.actions.isEmpty)
    }

    @Test func deletionRequiresExactUserRequest() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("report".utf8).write(to: root.appendingPathComponent("报告.txt"))
        let call = try action("workspace.deleteFile", ["path":"报告.txt"], root: root, request: "删除 报告.txt")
        #expect(try await HumanApprovalPolicy().decide(call).permitsExecution)
        #expect(!TaskFileApproval.canRemember(call.toolCall, risks: []))
        let reviewer = DeterministicLocalApprovalPolicyTests.RecordingBackend()
        let automatic = AutomaticApprovalPolicy(backend: reviewer)
        for other in [
            try action("workspace.deleteFile", ["path":"报告.txt"], root: root, request: "不要删除 报告.txt"),
            try action("workspace.deleteFile", ["path":"报告.txt", "recursive":true], root: root, request: "删除 报告.txt"),
            try action("workspace.deleteFile", ["paths":["a","b"]], root: root, request: "删除 a 和 b"),
            try action("workspace.moveFile", ["from":"a","to":"../outside"], root: root),
            try action("workspace.moveFile", ["from":"a","to":"Network/n/b"], root: root),
            try action("workspace.writeFile", ["path":".git/config"], root: root)
        ] {
            #expect(!(try await HumanApprovalPolicy().decide(other).permitsExecution))
            #expect(!(try await automatic.decide(other).permitsExecution))
        }
        #expect(reviewer.actions.isEmpty)
    }

    @Test func remoteWriteNeedsBothProjectMountAndVersion() throws {
        let root = FileManager.default.temporaryDirectory
        let mount = "Network/authorized"
        let digest = String(repeating: "a", count: 64)
        func identity(_ path: String, allowed: [String], version: String = digest) throws -> String? {
            let call = try action("workspace.writeFile", ["path": path, "content": "new", "expectedSHA256": version], root: root)
            return TaskFileApproval.remoteWriteIdentity(for: call.toolCall, mounts: [mount: "pinned"], allowedPaths: allowed)
        }
        let target = mount + "/docs/output"
        #expect(try identity(target, allowed: [mount + "/docs"]) == "pinned")
        #expect(try identity(target, allowed: [mount], version: "") == nil)
        #expect(try identity(target, allowed: ["."]) == nil)
        #expect(try identity(target, allowed: []) == nil)
        #expect(try identity(target, allowed: [mount + "/doc"]) == nil)
        #expect(try identity(mount + "/docs/../secret", allowed: [mount]) == nil)
        #expect(try identity("Network/other/output", allowed: [mount]) == nil)
    }

    @Test func guestAndNestedJobHaveSameBoundary() async throws {
        let root = FileManager.default.temporaryDirectory
        for (command, allowed) in [("pwd",true),("python3 report.py",true),("node chart.js",true),
                                   ("python3 ../report.py",false),("rm -rf out",false),
                                   ("sudo make",false),("python3 report.py && rm results",false)] {
            let direct = try action("exec.shell", ["command":command], root: root, guest: true)
            let nested = try action("jobs.submit", ["tool":"exec.shell",
                "arguments":String(decoding:direct.toolCall.argumentsJSON, as:UTF8.self)], root: root, guest: true)
            #expect(DeterministicLocalApprovalPolicy.isExempt(direct) == allowed)
            #expect(DeterministicLocalApprovalPolicy.isExempt(nested) == allowed)
            let host = try action("exec.shell", ["command":command], root: root)
            #expect(!DeterministicLocalApprovalPolicy.isExempt(host))
        }
    }
}
