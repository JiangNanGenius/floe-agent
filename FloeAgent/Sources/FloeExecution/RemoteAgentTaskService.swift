import Foundation
import Crypto
import FloeCore
import FloeModels
import FloeTools

/// Runs host commands through the installed Floe guardian. The remote job is
/// detached from the SSH tunnel, so polling can reconnect after Wi-Fi/VPN
/// changes without replaying the command.
public struct RemoteAgentTaskService: Sendable {
    public struct Result: Sendable {
        public var taskID: String
        public var state: String
        public var output: String
        public var exitCode: Int32
        public var duration: TimeInterval?
        public var hostID: UUID?

        public init(
            taskID: String,
            state: String,
            output: String,
            exitCode: Int32,
            duration: TimeInterval?,
            hostID: UUID? = nil
        ) {
            self.taskID = taskID
            self.state = state
            self.output = output
            self.exitCode = exitCode
            self.duration = duration
            self.hostID = hostID
        }

        var taskReceipt: RemoteGuardianTaskReceipt? {
            guard let hostID else { return nil }
            let outcome: RemoteGuardianTaskReceipt.State
            switch state {
            case "running", "awaitingStatus": outcome = .running
            case "succeeded" where exitCode == 0: outcome = .succeeded
            default: outcome = .failed
            }
            return RemoteGuardianTaskReceipt(hostID: hostID, taskID: taskID, state: outcome)
        }
    }

    private let client: CloudWorkspaceService

    public init(client: CloudWorkspaceService) {
        self.client = client
    }

    public func runHost(
        command: String,
        hostID: UUID?,
        runID: UUID,
        toolCallID: String,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        cancellation: CancellationToken
    ) async throws -> Result {
        let hostID = try await client.resolveHostID(hostID)
        let taskID = Self.taskID(runID: runID, toolCallID: toolCallID)
        let body = try JSONSerialization.data(withJSONObject: [
            "task_id": taskID,
            "command": command,
            "target": ["kind": "host"],
            "explicit_host_authority": true
        ])
        let accepted = try await retryingRequest(
            hostID: hostID, method: "POST", endpoint: "v1/tasks", body: body,
            cancellation: cancellation
        )
        guard try Self.object(accepted)["id"] as? String == taskID else {
            throw FloeError.validationFailed("Remote guardian returned a different task id")
        }

        do {
            return try await status(
                taskID: taskID,
                hostID: hostID,
                wait: timeout,
                maxOutputBytes: maxOutputBytes,
                cancellation: cancellation
            )
        } catch let error as FloeError where error == .cancelled {
            // Stopping the original ssh.execute owns cancellation of the
            // remote child. A later read-only ssh.taskStatus cancellation
            // deliberately does not mutate the durable task.
            _ = try? await client.requestJSON(
                hostID: hostID,
                method: "POST",
                endpoint: "v1/tasks/\(taskID)/cancel",
                body: Data("{}".utf8)
            )
            throw error
        } catch {
            try cancellation.throwIfCancelled()
            try Task.checkCancellation()
            return Result(taskID: taskID, state: "awaitingStatus",
                          output: "The guardian accepted the task. Its current status is unavailable. Check this task ID with ssh.taskStatus.",
                          exitCode: 124, duration: nil, hostID: hostID)
        }
    }

    /// Reconnects to an existing durable guardian task without dispatching
    /// its command again. This is the continuation path returned by
    /// `ssh.execute` when a command outlives one model/tool turn.
    public func status(
        taskID: String,
        hostID: UUID?,
        wait: TimeInterval,
        maxOutputBytes: Int,
        cancellation: CancellationToken
    ) async throws -> Result {
        guard Self.isValidTaskID(taskID) else {
            throw FloeError.validationFailed("Invalid remote guardian task id")
        }
        let hostID = try await client.resolveHostID(hostID)
        let deadline = Date().addingTimeInterval(max(0, wait))
        var lastTransportError: Error?
        repeat {
            if cancellation.isCancelled {
                throw FloeError.cancelled
            }
            do {
                let data = try await retryingRequest(
                    hostID: hostID,
                    method: "GET",
                    endpoint: "v1/tasks/\(taskID)",
                    body: nil,
                    cancellation: cancellation
                )
                let record = try Self.object(data)
                guard record["id"] as? String == taskID else {
                    throw FloeError.validationFailed("Remote guardian returned a different task id")
                }
                let state = record["state"] as? String ?? "unknown"
                guard ["running", "queued", "cancelRequested", "succeeded", "failed", "cancelled", "interrupted"].contains(state) else {
                    throw FloeError.validationFailed("Remote guardian returned an invalid task state")
                }
                if ["succeeded", "failed", "cancelled", "interrupted"].contains(state) {
                    let exitCode = (record["exit_code"] as? Int).flatMap { Int32(exactly: $0) } ?? 1
                    let log: String
                    do {
                        log = try await readOutput(hostID: hostID, taskID: taskID,
                            maxOutputBytes: maxOutputBytes, cancellation: cancellation)
                    } catch {
                        try cancellation.throwIfCancelled()
                        try Task.checkCancellation()
                        log = "The guardian confirmed the task ended. Its output is unavailable; check the same task ID to retrieve it."
                    }
                    return Result(
                        taskID: taskID,
                        state: state,
                        output: log,
                        exitCode: exitCode,
                        duration: record["duration"] as? Double,
                        hostID: hostID
                    )
                }
                lastTransportError = nil
            } catch {
                if cancellation.isCancelled { throw FloeError.cancelled }
                lastTransportError = error
            }
            guard Date() < deadline else { break }
            try? await Task.sleep(for: .milliseconds(lastTransportError == nil ? 400 : 900))
        } while Date() < deadline
        if let lastTransportError {
            throw lastTransportError
        }
        let partial = (try? await readOutput(
            hostID: hostID,
            taskID: taskID,
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )) ?? ""
        return Result(
            taskID: taskID,
            state: "running",
            output: partial.isEmpty
                ? "Remote guardian task is still running. Use ssh.taskStatus with this taskID; do not dispatch the command again."
                : partial,
            exitCode: 124,
            duration: nil,
            hostID: hostID
        )
    }

    private func retryingRequest(
        hostID: UUID?,
        method: String,
        endpoint: String,
        body: Data?,
        cancellation: CancellationToken
    ) async throws -> Data {
        var lastError: Error?
        for attempt in 0..<3 {
            if cancellation.isCancelled { throw FloeError.cancelled }
            do {
                return try await client.requestJSON(
                    hostID: hostID, method: method, endpoint: endpoint, body: body
                )
            } catch {
                lastError = error
                if attempt < 2 { try? await Task.sleep(for: .milliseconds(300 * (attempt + 1))) }
            }
        }
        throw lastError ?? FloeError.internalError("Remote guardian request failed")
    }

    public func cancel(taskID: String, hostID: UUID?, cancellation: CancellationToken) async throws -> String {
        guard Self.isValidTaskID(taskID) else {
            throw FloeError.validationFailed("Invalid remote guardian task id")
        }
        let data = try await retryingRequest(
            hostID: hostID, method: "POST", endpoint: "v1/tasks/\(taskID)/cancel",
            body: Data("{}".utf8), cancellation: cancellation
        )
        let record = try Self.object(data)
        guard let state = record["state"] as? String,
              ["cancelRequested", "cancelled", "succeeded", "failed", "interrupted"].contains(state) else {
            throw FloeError.validationFailed("Guardian did not return a confirmed cancellation state")
        }
        return state
    }

    // MARK: - Interactive shell (/v1/shell, guardian 1.4.4+)

    public struct ShellExchange: Sendable {
        public var shellID: String
        public var alive: Bool
        public var output: Data

        public init(shellID: String, alive: Bool, output: Data) {
            self.shellID = shellID
            self.alive = alive
            self.output = output
        }
    }

    public func shellOpen(
        hostID: UUID?,
        term: String,
        columns: Int,
        rows: Int,
        cancellation: CancellationToken
    ) async throws -> ShellExchange {
        let body = try JSONSerialization.data(withJSONObject: [
            "term": term, "cols": columns, "rows": rows
        ])
        let data = try await retryingRequest(
            hostID: hostID, method: "POST", endpoint: "v1/shell", body: body,
            cancellation: cancellation
        )
        let object = try Self.object(data)
        guard let shellID = object["shell_id"] as? String else {
            throw FloeError.validationFailed("Remote guardian returned no shell id")
        }
        return ShellExchange(
            shellID: shellID,
            alive: object["alive"] as? Bool ?? true,
            output: Self.decodeBase64(object["data_base64"])
        )
    }

    public func shellIO(
        hostID: UUID?,
        shellID: String,
        input: Data?,
        waitMs: Int,
        maxBytes: Int,
        cancellation: CancellationToken
    ) async throws -> ShellExchange {
        var payload: [String: Any] = ["wait_ms": waitMs, "max_bytes": maxBytes]
        if let input, !input.isEmpty { payload["input_base64"] = input.base64EncodedString() }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let data = try await retryingRequest(
            hostID: hostID, method: "POST", endpoint: "v1/shell/\(shellID)/io", body: body,
            cancellation: cancellation
        )
        let object = try Self.object(data)
        return ShellExchange(
            shellID: shellID,
            alive: object["alive"] as? Bool ?? false,
            output: Self.decodeBase64(object["data_base64"])
        )
    }

    public func shellClose(
        hostID: UUID?,
        shellID: String,
        cancellation: CancellationToken
    ) async throws {
        _ = try await retryingRequest(
            hostID: hostID, method: "POST", endpoint: "v1/shell/\(shellID)/close",
            body: Data("{}".utf8),
            cancellation: cancellation
        )
    }

    private static func decodeBase64(_ value: Any?) -> Data {
        guard let encoded = value as? String, let decoded = Data(base64Encoded: encoded) else { return Data() }
        return decoded
    }

    private func readOutput(
        hostID: UUID?,
        taskID: String,
        maxOutputBytes: Int,
        cancellation: CancellationToken
    ) async throws -> String {
        let data = try await retryingRequest(
            hostID: hostID,
            method: "GET",
            endpoint: "v1/tasks/\(taskID)/events",
            body: nil,
            cancellation: cancellation
        )
        let object = try Self.object(data)
        guard let encoded = object["data_base64"] as? String,
              let decoded = Data(base64Encoded: encoded) else { return "" }
        return String(decoding: decoded.prefix(max(0, maxOutputBytes)), as: UTF8.self)
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FloeError.validationFailed("Remote guardian returned invalid JSON")
        }
        return value
    }

    static func taskID(runID: UUID, toolCallID: String) -> String {
        let digest = SHA256.hash(data: Data(toolCallID.utf8))
            .map { String(format: "%02x", $0) }.joined()
        return "\(runID.uuidString.lowercased())-\(digest.prefix(24))"
    }

    static func isValidTaskID(_ value: String) -> Bool {
        value.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$", options: .regularExpression) != nil
    }
}
