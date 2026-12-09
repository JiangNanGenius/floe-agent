// FloeExecution — Generic remote shell command execution over SSH.
//
// Unlike RemotePythonService (which wraps scripts in `python3 -c`), this
// runs an arbitrary command line and returns the raw bounded result so the
// agent can drive the remote host directly (ls, grep, git, npm, …).

import Foundation
import FloeCore
import FloeTools
import FloeSSH

/// Bridge tool cancellation into NIO connection setup. The operation owns
/// its result even if cancellation races with a successful connection.
func withSSHOperationCancellation<Value: Sendable>(
    _ cancellation: CancellationToken?, operation: @escaping @Sendable () async throws -> Value
) async throws -> Value {
    guard let cancellation else { return try await operation() }
    try cancellation.throwIfCancelled()
    try Task.checkCancellation()
    let running = Task { try await operation() }
    let watcher = Task {
        do {
            while !cancellation.isCancelled { try await Task.sleep(for: .milliseconds(50)) }
            running.cancel()
        } catch { return }
    }
    defer { watcher.cancel() }
    return try await withTaskCancellationHandler {
        try await running.value
    } onCancel: {
        running.cancel()
    }
}

/// Executes arbitrary commands on a paired SSH host. Reuses the same
/// session/host closures as RemotePythonService so production wires them
/// from the shared host store; tests inject fakes.
public struct SSHCommandService: Sendable {
    public typealias SessionFactory = RemotePythonService.SessionFactory
    public typealias HostResolver = RemotePythonService.HostResolver
    public typealias DefaultHostProvider = RemotePythonService.DefaultHostProvider

    private let sessionFactory: SessionFactory
    private let hostResolver: HostResolver
    private let defaultHostProvider: DefaultHostProvider

    public init(
        sessionFactory: @escaping SessionFactory,
        hostResolver: @escaping HostResolver,
        defaultHostProvider: @escaping DefaultHostProvider
    ) {
        self.sessionFactory = sessionFactory
        self.hostResolver = hostResolver
        self.defaultHostProvider = defaultHostProvider
    }

    /// Runs `command` on the resolved host and returns the bounded result
    /// (non-zero exit is a value, not a throw — the agent reads exitCode).
    /// The production factory creates one owned connection per call; this
    /// helper closes it after the command on success and error/timeout paths.
    public func run(
        command: String,
        hostID: UUID?,
        timeout: TimeInterval = 30,
        maxOutputBytes: Int = 64 * 1024,
        cancellation: CancellationToken? = nil
    ) async throws -> SSHExecResult {
        if cancellation?.isCancelled == true { throw SSHExecError.cancelled }

        let resolvedID = try await resolveHostID(hostID)
        let session = try await makeSession(hostID: resolvedID, cancellation: cancellation)
        do {
            let result = try await session.execute(
                command,
                timeout: timeout,
                maxOutputBytes: maxOutputBytes,
                cancellation: cancellation
            )
            await closeOwnedSession(session)
            return result
        } catch {
            await closeOwnedSession(session)
            throw error
        }
    }

    /// Performs read-only, vendor-neutral probes before the model chooses an
    /// execution strategy. Network appliances are probed with `show version`
    /// first so we never assume a POSIX shell merely because SSH connected.
    /// The owned connection is closed before returning, including on error.
    public func inspectTarget(
        hostID: UUID?,
        cancellation: CancellationToken? = nil
    ) async throws -> RemoteTargetInspection {
        let resolvedID = try await resolveHostID(hostID)
        let session = try await makeSession(hostID: resolvedID, cancellation: cancellation)
        do {
            let inspection = try await inspectTarget(
                using: session,
                hostID: resolvedID,
                cancellation: cancellation
            )
            await closeOwnedSession(session)
            return inspection
        } catch {
            await closeOwnedSession(session)
            throw error
        }
    }

    /// Probes one owned session. The caller closes the session after this
    /// helper returns or throws; it never opens or reuses a shared connection.
    private func inspectTarget(
        using session: any RemotePythonSession,
        hostID: UUID,
        cancellation: CancellationToken?
    ) async throws -> RemoteTargetInspection {
        let showVersion = try await boundedProbe("show version", session: session, cancellation: cancellation)
        if let appliance = RemoteTargetClassifier.classifyNetworkAppliance(showVersion.combined) {
            return Self.persist(RemoteTargetInspection(
                hostID: hostID,
                kind: .networkDevice,
                vendor: appliance.vendor,
                operatingSystem: appliance.operatingSystem,
                containerRuntime: nil,
                confidence: appliance.confidence,
                evidence: showVersion.combined
            ))
        }

        let unix = try await boundedProbe(
            "uname -s 2>/dev/null; uname -m 2>/dev/null; " +
            "(cat /etc/os-release 2>/dev/null || true); " +
            "(command -v docker 2>/dev/null || command -v podman 2>/dev/null || true)",
            session: session,
            cancellation: cancellation
        )
        if let inspection = RemoteTargetClassifier.classifyUnix(
            unix.combined,
            hostID: hostID
        ) { return Self.persist(inspection) }

        let windows = try await boundedProbe("cmd /c ver", session: session, cancellation: cancellation)
        if windows.combined.localizedCaseInsensitiveContains("Windows") {
            return Self.persist(RemoteTargetInspection(
                hostID: hostID,
                kind: .windows,
                vendor: "Microsoft",
                operatingSystem: windows.combined,
                containerRuntime: nil,
                confidence: 0.94,
                evidence: windows.combined
            ))
        }
        return Self.persist(RemoteTargetInspection(
            hostID: hostID,
            kind: .unknown,
            vendor: nil,
            operatingSystem: nil,
            containerRuntime: nil,
            confidence: 0.2,
            evidence: [showVersion.combined, unix.combined, windows.combined]
                .filter { !$0.isEmpty }.joined(separator: "\n---\n")
        ))
    }

    /// Runs a command using the target-aware policy. Linux uses an ephemeral,
    /// non-privileged task container by default. Host execution must be
    /// explicitly selected for host administration. Appliances always receive
    /// their native CLI command verbatim.
    public func runRouted(
        command: String,
        hostID: UUID?,
        mode: RemoteExecutionMode,
        containerNetwork: Bool,
        taskID: UUID,
        networkChangePlan: String?,
        networkRollbackCommand: String?,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        cancellation: CancellationToken? = nil
    ) async throws -> RoutedSSHResult {
        try cancellation?.throwIfCancelled()
        let resolvedID = try await resolveHostID(hostID)
        let session = try await makeSession(hostID: resolvedID, cancellation: cancellation)
        do {
            let inspection = try await inspectTarget(using: session, hostID: resolvedID, cancellation: cancellation)
            let result = try await routeCommand(command, using: session, inspection: inspection, mode: mode,
                containerNetwork: containerNetwork, taskID: taskID, networkChangePlan: networkChangePlan,
                networkRollbackCommand: networkRollbackCommand, timeout: timeout,
                maxOutputBytes: maxOutputBytes, cancellation: cancellation)
            await closeOwnedSession(session)
            return result
        } catch {
            await closeOwnedSession(session)
            throw error
        }
    }

    private func routeCommand(
        _ command: String, using session: any RemotePythonSession, inspection: RemoteTargetInspection,
        mode: RemoteExecutionMode, containerNetwork: Bool, taskID: UUID, networkChangePlan: String?,
        networkRollbackCommand: String?, timeout: TimeInterval, maxOutputBytes: Int, cancellation: CancellationToken?
    ) async throws -> RoutedSSHResult {
        try cancellation?.throwIfCancelled()
        try Task.checkCancellation()
        let effectiveMode: RemoteExecutionMode
        switch mode {
        case .automatic:
            switch inspection.kind {
            case .linux, .nas, .openWrt:
                guard inspection.containerRuntime != nil else {
                    return RoutedSSHResult(
                        inspection: inspection,
                        mode: .automatic,
                        result: SSHExecResult(
                            stdout: "",
                            stderr: "status=requiresBootstrap reason=no_container_runtime; use ssh.bootstrapExecutionHost or explicitly choose host mode for an authorized host-administration task",
                            exitCode: 78,
                            truncated: false
                        )
                    )
                }
                effectiveMode = .container
            case .networkDevice:
                effectiveMode = .networkDevice
            case .macOS, .windows:
                effectiveMode = .host
            case .unknown:
                return RoutedSSHResult(
                    inspection: inspection,
                    mode: .automatic,
                    result: SSHExecResult(
                        stdout: "",
                        stderr: "status=targetUnclassified; inspect the target and explicitly choose host or networkDevice mode",
                        exitCode: 65,
                        truncated: false
                    )
                )
            }
        default:
            effectiveMode = mode
        }

        if effectiveMode == .networkDevice,
           Self.looksLikeNetworkMutation(command),
           (networkChangePlan?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false ||
            networkRollbackCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false) {
            return RoutedSSHResult(
                inspection: inspection,
                mode: effectiveMode,
                result: SSHExecResult(
                    stdout: "",
                    stderr: "status=networkChangePlanRequired; read current configuration, provide a bounded diff and rollback command, then request approval before mutation",
                    exitCode: 77,
                    truncated: false
                )
            )
        }

        if effectiveMode == .networkDevice,
           inspection.kind != .networkDevice,
           inspection.kind != .unknown {
            return RoutedSSHResult(
                inspection: inspection,
                mode: effectiveMode,
                result: SSHExecResult(stdout: "", stderr: "status=modeMismatch target is not classified as a network device", exitCode: 64, truncated: false)
            )
        }
        if effectiveMode == .container {
            guard [.linux, .nas, .openWrt].contains(inspection.kind),
                  let runtime = inspection.containerRuntime else {
                return RoutedSSHResult(
                    inspection: inspection,
                    mode: effectiveMode,
                    result: SSHExecResult(stdout: "", stderr: "status=containerUnavailable", exitCode: 69, truncated: false)
                )
            }
            let wrapped = Self.containerCommand(
                command,
                runtime: runtime,
                networkEnabled: containerNetwork,
                taskID: taskID
            )
            let result = try await session.execute(
                wrapped,
                timeout: timeout,
                maxOutputBytes: maxOutputBytes,
                cancellation: cancellation
            )
            return RoutedSSHResult(inspection: inspection, mode: effectiveMode, result: result)
        }
        let result = try await session.execute(
            command,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
        return RoutedSSHResult(inspection: inspection, mode: effectiveMode, result: result)
    }

    private func resolveHostID(_ requested: UUID?) async throws -> UUID {
        if let requested { return requested }
        if let fallback = try await defaultHostProvider() { return fallback }
        throw RemotePythonError.noHostConfigured
    }

    private func makeSession(hostID: UUID, cancellation: CancellationToken? = nil) async throws -> any RemotePythonSession {
        guard try await hostResolver(hostID) != nil else {
            throw RemotePythonError.hostNotFound(hostID)
        }
        do {
            let session = try await withSSHOperationCancellation(cancellation) { try await sessionFactory(hostID) }
            do {
                try cancellation?.throwIfCancelled()
                try Task.checkCancellation()
                return session
            } catch {
                await closeOwnedSession(session)
                throw error
            }
        }
        catch is CancellationError { throw FloeError.cancelled }
        catch FloeError.cancelled { throw FloeError.cancelled }
        catch let error as RemotePythonError { throw error }
        catch let error as SSHConnectionError { throw RemotePythonError.sshConnection(error) }
        catch {
            throw RemotePythonError.connectionFailed(SecretRedactor.redact(error.localizedDescription))
        }
    }

    /// Opens the concrete verified SSH session required by tunnel-backed
    /// services. Test doubles intentionally fail this capability instead of
    /// silently falling back to shell transport.
    public func openTunnelSession(hostID: UUID?) async throws -> (UUID, SSHSessionHandle) {
        let resolvedID = try await resolveHostID(hostID)
        let session = try await makeSession(hostID: resolvedID)
        guard let handle = session as? SSHSessionHandle else {
            throw RemotePythonError.connectionFailed("SSH tunnel transport is unavailable")
        }
        return (resolvedID, handle)
    }

    /// Opens the real verified SSH connection for a pinned remote environment.
    /// The host is explicit: this never consults `defaultHostProvider`, so a
    /// selected SSH environment cannot silently execute on another host.
    public func openShellConnection(hostID: UUID) async throws -> any SSHRemoteShellConnection {
        let (_, session) = try await openTunnelSession(hostID: hostID)
        return session
    }

    /// Streams one command over the existing SSH connection path. Unlike the
    /// historical `run` helper this does not apply a 30 s default and does not
    /// buffer the full output: the caller's sink receives every byte and the
    /// returned preview stays bounded. `.unlimited` arms no watchdog.
    public func runStreaming(
        command: String,
        hostID: UUID,
        deadline: SSHStreamExecDeadline,
        maxPreviewBytes: Int = 64 * 1024,
        cancellation: CancellationToken? = nil,
        onOutput: @escaping @Sendable (SSHStreamChannel, Data) async throws -> Void
    ) async throws -> SSHStreamExecResult {
        let connection = try await openShellConnection(hostID: hostID)
        do {
            let result = try await connection.executeStreaming(
                command,
                deadline: deadline,
                cancellation: cancellation,
                maxPreviewBytes: maxPreviewBytes,
                onOutput: onOutput
            )
            await connection.close()
            return result
        } catch {
            await connection.close()
            throw error
        }
    }

    /// The production session factory creates one owned `SSHSessionHandle`
    /// per call, so short-lived helpers close it after use. A factory that
    /// returns a shared handle must not be used with `run`/`inspectTarget`;
    /// test fakes (not `SSHSessionHandle`) are intentionally left alone.
    private func closeOwnedSession(_ session: any RemotePythonSession) async {
        guard let handle = session as? SSHSessionHandle else { return }
        await handle.close()
    }

    private func boundedProbe(
        _ command: String,
        session: any RemotePythonSession,
        cancellation: CancellationToken?
    ) async throws -> SSHExecResult {
        do {
            return try await session.execute(command, timeout: 12, maxOutputBytes: 16 * 1024, cancellation: cancellation)
        } catch SSHExecError.timedOut {
            return SSHExecResult(stdout: "", stderr: "probe timed out", exitCode: 124, truncated: false)
        }
    }

    /// Builds the host-side launch line for one disposable task container.
    /// The host shared Skill root is mounted READ-ONLY into NEW containers
    /// only when it already exists; existing containers are never recreated,
    /// interrupted or hot-mounted here. The trailing floeSharedSkillsMount
    /// status tells the model the truthful mount state for this launch.
    static func containerCommand(
        _ command: String,
        runtime: RemoteContainerRuntime,
        networkEnabled: Bool,
        taskID: UUID
    ) -> String {
        let payload = Data(command.utf8).base64EncodedString()
        let network = networkEnabled ? "bridge" : "none"
        let taskDirectory = "$HOME/.floe/tasks/\(taskID.uuidString)"
        let skillsRoot = "$HOME/.floe/shared/skills"
        let launch = "\(runtime.rawValue) run --rm --pull=never --network \(network) --cpus 1 --memory 512m --pids-limit 128 --security-opt no-new-privileges -v \"\(taskDirectory):/workspace\""
        let script = "sh -lc \"echo \(payload) | base64 -d | sh\""
        return "_floe_mount=missing; if [ -d \"\(skillsRoot)\" ]; then _floe_mount=present; fi; mkdir -p \"\(taskDirectory)\" && if [ \"$_floe_mount\" = present ]; then \(launch) -v \"\(skillsRoot):/opt/floe/skills:ro\" -w /workspace ubuntu:24.04 \(script); else \(launch) -w /workspace ubuntu:24.04 \(script); fi; _floe_status=$?; printf '\\nfloeTaskDirectory=\(taskDirectory)\\nfloeSharedSkillsMount=%s\\n' \"$_floe_mount\"; exit $_floe_status"
    }

    private static func looksLikeNetworkMutation(_ command: String) -> Bool {
        let normalized = command.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let readOnlyPrefixes = ["show ", "display ", "get ", "ping ", "traceroute ", "tracert "]
        if readOnlyPrefixes.contains(where: normalized.hasPrefix) { return false }
        let mutationMarkers = [
            "configure", "conf t", "system-view", "interface ", "vlan ",
            "set ", "delete ", "undo ", "commit", "write memory", "copy run"
        ]
        return mutationMarkers.contains(where: normalized.contains)
    }

    /// UserDefaults key for the cached inspection of a host. The network
    /// diagnostic tools read the same cache to pick the remote ping dialect
    /// (BSD vs iputils `-W` semantics), so keep the format stable.
    static func inspectionCacheKey(hostID: UUID) -> String {
        "floe.remoteTargetInspection.\(hostID.uuidString)"
    }

    private static func persist(_ inspection: RemoteTargetInspection) -> RemoteTargetInspection {
        if let data = try? JSONEncoder().encode(inspection) {
            UserDefaults.standard.set(data, forKey: inspectionCacheKey(hostID: inspection.hostID))
        }
        return inspection
    }
}

public enum RemoteExecutionMode: String, Codable, Sendable, CaseIterable {
    case automatic, container, host, networkDevice
}

public enum RemoteTargetKind: String, Codable, Sendable, CaseIterable {
    case linux, macOS, windows, networkDevice, nas, openWrt, unknown
}

public enum RemoteContainerRuntime: String, Codable, Sendable {
    case docker, podman
}

public struct RemoteTargetInspection: Codable, Sendable, Equatable {
    public var hostID: UUID
    public var kind: RemoteTargetKind
    public var vendor: String?
    public var operatingSystem: String?
    public var containerRuntime: RemoteContainerRuntime?
    public var confidence: Double
    public var evidence: String
}

public struct RoutedSSHResult: Sendable {
    public var inspection: RemoteTargetInspection
    public var mode: RemoteExecutionMode
    public var result: SSHExecResult
}

enum RemoteTargetClassifier {
    struct ApplianceMatch {
        var vendor: String
        var operatingSystem: String
        var confidence: Double
    }

    static func classifyNetworkAppliance(_ evidence: String) -> ApplianceMatch? {
        let lower = evidence.lowercased()
        let signatures: [(String, String, String)] = [
            ("cisco ios", "Cisco", "IOS"), ("cisco nx-os", "Cisco", "NX-OS"),
            ("vrp (r)", "Huawei", "VRP"), ("huawei versatile routing platform", "Huawei", "VRP"),
            ("comware", "H3C", "Comware"), ("junos", "Juniper", "Junos"),
            ("routeros", "MikroTik", "RouterOS"), ("fortios", "Fortinet", "FortiOS"),
            ("pan-os", "Palo Alto Networks", "PAN-OS"), ("arubaos", "Aruba", "ArubaOS")
        ]
        guard let match = signatures.first(where: { lower.contains($0.0) }) else { return nil }
        return ApplianceMatch(vendor: match.1, operatingSystem: match.2, confidence: 0.98)
    }

    static func classifyUnix(_ evidence: String, hostID: UUID) -> RemoteTargetInspection? {
        let lower = evidence.lowercased()
        let kind: RemoteTargetKind
        let vendor: String?
        if lower.contains("darwin") {
            kind = .macOS; vendor = "Apple"
        } else if lower.contains("openwrt") || lower.contains("lede") {
            kind = .openWrt; vendor = "OpenWrt"
        } else if lower.contains("synology") || lower.contains("diskstation") || lower.contains("qnap") {
            kind = .nas; vendor = lower.contains("synology") ? "Synology" : "QNAP"
        } else if lower.contains("linux") || lower.contains("id=") {
            kind = .linux; vendor = nil
        } else { return nil }
        let runtime: RemoteContainerRuntime? = lower.contains("/podman") ? .podman : (lower.contains("/docker") ? .docker : nil)
        return RemoteTargetInspection(
            hostID: hostID,
            kind: kind,
            vendor: vendor,
            operatingSystem: String(evidence.prefix(2048)),
            containerRuntime: runtime,
            confidence: 0.95,
            evidence: String(evidence.prefix(8192))
        )
    }
}

private extension SSHExecResult {
    var combined: String {
        [stdout, stderr].filter { !$0.isEmpty }.joined(separator: "\n")
    }
}
