import Foundation
import Testing
import FloeCore
import FloeTools
import FloeSSH
@testable import FloeExecution

@Suite("FloeExecution.SSHExec & HTTPRequest")
struct SSHAndHTTPToolTests {

    // MARK: - ssh.execute

    @Test("ssh.execute descriptor is side-effecting and remote")
    func sshDescriptor() {
        #expect(SSHExecTool.name == "ssh.execute")
        #expect(SSHExecTool.isSideEffecting)
        #expect(SSHExecTool.riskLabels.contains(.executesRemoteCommand))
    }

    @Test("ssh.taskStatus is a read-only guardian continuation tool")
    func sshTaskStatusDescriptor() {
        #expect(SSHRemoteTaskStatusTool.name == "ssh.taskStatus")
        #expect(!SSHRemoteTaskStatusTool.isSideEffecting)
        #expect(SSHRemoteTaskStatusTool.toolEffect == .readOnly)
        #expect(SSHRemoteTaskStatusTool.riskLabels == [.networkAccess])
        #expect(RemoteAgentTaskService.isValidTaskID("run-123.task_456"))
        #expect(!RemoteAgentTaskService.isValidTaskID("../bad/task"))
    }

    @Test("A guardian polling window does not report a remote command exit")
    func guardianPollingWindowIsNotAnExit() {
        let hostID = UUID()
        let pending = SSHExecTool.guardianOutput(.init(taskID: "backup-fixture", state: "running",
            output: "Working", exitCode: 124, duration: nil, hostID: hostID))
        #expect(pending.exitStatus == nil)
        #expect(pending.remoteGuardianTask?.state == .running)
        #expect(pending.remoteGuardianTask?.hostID == hostID)
        #expect(!pending.summary.contains("exitCode="))

        let failed = SSHExecTool.guardianOutput(.init(taskID: "backup-fixture", state: "failed",
            output: "Fixture failure", exitCode: 124, duration: 2, hostID: hostID))
        #expect(failed.exitStatus == 124)
        #expect(failed.remoteGuardianTask?.state == .failed)
    }

    @Test("ssh.execute maps a successful command result")
    func sshSuccess() async throws {
        let hostID = UUID()
        let service = SSHCommandService(
            sessionFactory: { _ in FakeSession(result: SSHExecResult(stdout: "hello", stderr: "", exitCode: 0, truncated: false)) },
            hostResolver: { _ in RemotePythonService.RemotePythonHost(id: UUID(), displayName: "h") },
            defaultHostProvider: { UUID() }
        )
        let tool = SSHExecTool(service: service)
        let output = try await tool.execute(
            .init(command: "ls", hostID: hostID.uuidString, executionMode: .host),
            context: ToolContext(runID: UUID(), cancellation: CancellationToken())
        )
        #expect(output.exitStatus == 0)
        #expect(output.summary.contains("hello"))
    }

    @Test("ssh.execute uses the default paired host when hostID is omitted")
    func sshDefaultHost() async throws {
        let defaultHostID = UUID()
        let service = SSHCommandService(
            sessionFactory: { _ in FakeSession(result: SSHExecResult(stdout: "default", stderr: "", exitCode: 0, truncated: false)) },
            hostResolver: { hostID in
                #expect(hostID == defaultHostID)
                return RemotePythonService.RemotePythonHost(id: hostID, displayName: "default")
            },
            defaultHostProvider: { defaultHostID }
        )
        let tool = SSHExecTool(service: service)
        try tool.validate(.init(command: "uname -a", executionMode: .host))
        let output = try await tool.execute(
            .init(command: "uname -a", executionMode: .host),
            context: ToolContext(runID: UUID(), cancellation: CancellationToken())
        )
        #expect(output.exitStatus == 0)
        #expect(output.summary.contains("default"))
    }

    @Test("ssh.execute maps timeout to exit 124")
    func sshTimeout() async throws {
        let hostID = UUID()
        let service = SSHCommandService(
            sessionFactory: { _ in FakeSession(error: SSHExecError.timedOut) },
            hostResolver: { _ in RemotePythonService.RemotePythonHost(id: UUID(), displayName: "h") },
            defaultHostProvider: { UUID() }
        )
        let tool = SSHExecTool(service: service)
        let output = try await tool.execute(
            .init(command: "sleep 100", hostID: hostID.uuidString, executionMode: .host),
            context: ToolContext(runID: UUID(), cancellation: CancellationToken())
        )
        #expect(output.exitStatus == 124)
    }

    @Test("target classifier distinguishes common network appliance vendors")
    func targetClassifierNetworkDevices() {
        let cisco = RemoteTargetClassifier.classifyNetworkAppliance("Cisco IOS XE Software, Version 17.9")
        #expect(cisco?.vendor == "Cisco")
        let huawei = RemoteTargetClassifier.classifyNetworkAppliance("Huawei Versatile Routing Platform Software VRP (R)")
        #expect(huawei?.vendor == "Huawei")
        #expect(RemoteTargetClassifier.classifyNetworkAppliance("Linux host") == nil)
    }

    @Test("unix classifier selects Linux containers and OpenWrt policy")
    func targetClassifierUnix() {
        let hostID = UUID()
        let linux = RemoteTargetClassifier.classifyUnix("Linux\nID=ubuntu\n/usr/bin/docker", hostID: hostID)
        #expect(linux?.kind == .linux)
        #expect(linux?.containerRuntime == .docker)
        let router = RemoteTargetClassifier.classifyUnix("Linux\nID=openwrt", hostID: hostID)
        #expect(router?.kind == .openWrt)
    }

    @Test("ssh.execute rejects an invalid hostID")
    func sshValidation() async throws {
        let tool = SSHExecTool(service: SSHCommandService(
            sessionFactory: { _ in FakeSession(result: .init(stdout: "", stderr: "", exitCode: 0, truncated: false)) },
            hostResolver: { _ in RemotePythonService.RemotePythonHost(id: UUID(), displayName: "h") },
            defaultHostProvider: { UUID() }
        ))
        #expect(throws: FloeError.self) {
            try tool.validate(.init(command: "ls", hostID: "not-a-uuid"))
        }
        try tool.validate(.init(command: "ls"))
    }

    // MARK: - network.http

    @Test("LAN diagnostic policy allows local HTTP, not public HTTP, metadata or credentials")
    func localHTTPPolicy() throws {
        for value in ["http://192.168.1.1/status", "http://10.0.0.1", "http://127.0.0.1:8080"] {
            try HTTPRequestTool().validate(.init(url: value, localNetwork: true))
        }
        for value in ["http://8.8.8.8", "http://169.254.169.254/latest/meta-data", "http://user:password@192.168.1.1", "https://169.254.169.254"] {
            #expect(throws: FloeError.self) {
                try HTTPRequestTool().validate(.init(url: value, localNetwork: true))
            }
        }
    }

    @Test("Device diagnostics are registered without an SSH service and run device-local")
    func deviceDiagnostics() async throws {
        let registry = ToolRunnerRegistry()
        registerExecutionTools(registry: registry)
        for name in ["network.ping", "network.traceroute", "network.dnsLookup", "network.tcpProbe"] {
            #expect(registry.runner(named: name) != nil)
        }
        let context = ToolContext(runID: UUID(), cancellation: CancellationToken())
        let dns = try #require(registry.runner(named: "network.dnsLookup"))
        let result = try await dns.execute(argumentsJSON: Data(#"{"target":"localhost"}"#.utf8), context: context)
        #expect(result.summary.contains("executionTarget=device"))
        #expect(result.summary.contains("127.0.0.1") || result.summary.contains("::1"))
        // Device ping and traceroute are real ICMP paths (covered with an
        // injected backend in NetworkDiagnosticToolsTests); the descriptors
        // must never require an SSH host.
        #expect(!NetworkPingTool.requiresHostScope)
        #expect(!NetworkTracerouteTool.requiresHostScope)
    }

    @Test("network.http descriptor is network-flagged")
    func httpDescriptor() {
        #expect(HTTPRequestTool.name == "network.http")
        #expect(HTTPRequestTool.isSideEffecting)
        #expect(HTTPRequestTool.riskLabels.contains(.networkAccess))
    }

    @Test("network.http rejects a non-http scheme")
    func httpValidation() async {
        let tool = HTTPRequestTool()
        #expect(throws: FloeError.self) {
            try tool.validate(.init(url: "file:///etc/passwd"))
        }
        #expect(throws: FloeError.self) {
            try tool.validate(.init(url: "not a url"))
        }
        #expect(throws: FloeError.self) {
            try tool.validate(.init(url: "http://example.com"))
        }
    }

    @Test("network.http rejects loopback and private literal targets")
    func httpRejectsPrivateTargets() async {
        let tool = HTTPRequestTool()
        for value in [
            "https://localhost/status",
            "https://127.0.0.1/status",
            "https://10.0.0.1/status",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]/status"
        ] {
            #expect(throws: FloeError.self) {
                try tool.validate(.init(url: value))
            }
        }
    }

    @Test("network.http blocks request-routing headers")
    func httpRejectsRoutingHeaders() async {
        #expect(!PublicNetworkTargetPolicy.isAllowedHeader("Host"))
        #expect(!PublicNetworkTargetPolicy.isAllowedHeader("Content-Length"))
        #expect(PublicNetworkTargetPolicy.isAllowedHeader("Authorization"))
    }

    @Test("network.http maps an invalid URL to an error result")
    func httpInvalidURL() async throws {
        let tool = HTTPRequestTool()
        let output = try await tool.execute(
            .init(url: "::bad::"),
            context: ToolContext(runID: UUID(), cancellation: CancellationToken())
        )
        #expect(output.exitStatus == 2)
        #expect(output.summary.contains("status=error"))
    }

    @Test("structured network diagnostics reject command injection and stay read-only")
    func networkDiagnosticContracts() throws {
        let ping = NetworkPingTool()
        try ping.validate(.init(target: "example.com", count: 2, timeoutSeconds: 2))
        #expect(throws: FloeError.self) {
            try ping.validate(.init(target: "example.com; reboot", count: 2, timeoutSeconds: 2))
        }
        #expect(NetworkPingTool.toolEffect == .readOnly)
        #expect(NetworkTracerouteTool.toolEffect == .readOnly)
        #expect(NetworkDNSLookupTool.toolEffect == .readOnly)
        #expect(NetworkTCPProbeTool.toolEffect == .readOnly)
    }
}

private struct FakeSession: RemotePythonSession {
    var result: SSHExecResult?
    var error: (any Error)?
    func execute(
        _ command: String, timeout: TimeInterval, maxOutputBytes: Int, cancellation: CancellationToken?
    ) async throws -> SSHExecResult {
        if let error { throw error }
        return result ?? SSHExecResult(stdout: "", stderr: "", exitCode: 0, truncated: false)
    }
}
