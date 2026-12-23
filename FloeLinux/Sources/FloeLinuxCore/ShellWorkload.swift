// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels
import CFloeProcess

public struct FloeLinuxShellWorkloadResult: FloeLinuxWorkloadResult {
    public var command: String
    public var exitCode: Int32
    public var stdoutBytes: Int64
    public var stderrBytes: Int64
    public var stdoutSHA256: String
    public var stderrSHA256: String
    public var durationMs: Int64
    public var terminatedBySignal: Bool
}

/// Only operator-supplied commands. The working directory is not a sandbox.
/// Drain both streams on a single driver thread, without blocking on children
/// that inherit a pipe, and stop the owned process group before reaping.
public struct FloeLinuxShellWorkload: FloeLinuxWorkload {
    public let identifier = "exec"
    public let command: String
    public let terminationGraceMilliseconds: Int

    public init(command: String, terminationGraceMilliseconds: Int = 2_000) {
        self.command = command
        self.terminationGraceMilliseconds = terminationGraceMilliseconds
    }

    public func run(_ context: FloeLinuxWorkloadContext) async -> FloeLinuxWorkloadOutcome {
        // The driver waits on OS processes and pipes. Suspending the calling
        // actor keeps the host available for status and cancellation requests.
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                continuation.resume(returning: runBlocking(context))
            }
        }
    }

    private func runBlocking(_ context: FloeLinuxWorkloadContext) -> FloeLinuxWorkloadOutcome {
        let driver = ShellDriver(
            command: command,
            workspace: context.workspace,
            artifactsDirectory: context.artifactsDirectory,
            graceMilliseconds: terminationGraceMilliseconds,
            taskID: context.run.taskID.uuidString,
            runID: context.run.runID.uuidString
        )
        do {
            let result = try driver.run {
                if context.isCancelled() { return "cancelled by request" }
                if context.timedOut { return "deadline expired" }
                return nil
            }
            if result.exitCode == 0 {
                return .completed(result: result)
            }
            return .failed(detail: "command exited with code \(result.exitCode)")
        } catch let error as FloeLinuxWorkloadCancelled {
            return .cancelled(reason: error.reason)
        } catch {
            return .failed(detail: "command failed: \(error)")
        }
    }
}

private struct ShellDriver {
    let command: String
    let workspace: String
    let artifactsDirectory: String
    let graceMilliseconds: Int
    let taskID: String
    let runID: String

    func run(stopReason: @Sendable () -> String?) throws -> FloeLinuxShellWorkloadResult {
        let started = ContinuousClock.now
        let out = try Capture(path: artifactsDirectory + "/stdout")
        let err = try Capture(path: artifactsDirectory + "/stderr")
        if let reason = stopReason() { throw FloeLinuxWorkloadCancelled(reason) }
        var pid: pid_t = 0, stdoutFD: Int32 = -1, stderrFD: Int32 = -1
        let rc = floe_spawn(workspace, command, taskID, runID, &pid, &stdoutFD, &stderrFD)
        guard rc == 0 else { throw FloeLinuxHostError.workloadFailed(FloePOSIX.errorText(rc)) }
        var reaped = false
        var signalled: Int32 = 0
        defer {
            if !reaped {
                _ = kill(-pid, SIGKILL)
                _ = floe_reap(pid, &signalled)
            }
            close(stdoutFD)
            close(stderrFD)
        }
        var stop: String?
        var escalation: ContinuousClock.Instant?
        var draining: ContinuousClock.Instant?
        while true {
            let now = ContinuousClock.now
            if stop == nil, let reason = stopReason() {
                stop = reason
                _ = kill(-pid, SIGTERM)
                escalation = now.advanced(by: .milliseconds(graceMilliseconds))
            }
            if let escalation, now >= escalation { break }
            if draining == nil {
                switch floe_exited(pid) {
                case 1:
                    // Clean up ordinary background children too. Never wait
                    // for a detached writer outside our process group.
                    _ = kill(-pid, SIGKILL)
                    draining = now.advanced(by: .seconds(1))
                case -1:
                    reaped = true
                    throw FloeLinuxHostError.internalError("lost child process")
                default: break
                }
            }
            if let draining, now >= draining {
                if stop != nil { break }
                throw FloeLinuxHostError.workloadFailed("output pipe did not close")
            }
            let gotOutput = try out.drain(stdoutFD)
            let gotError = try err.drain(stderrFD)
            if draining != nil && out.eof && err.eof { break }
            if !gotOutput && !gotError { Thread.sleep(forTimeInterval: 0.01) }
        }
        _ = kill(-pid, SIGKILL)
        let code = floe_reap(pid, &signalled)
        reaped = true
        let stdoutHash = try out.finish()
        let stderrHash = try err.finish()
        if let reason = stop ?? stopReason() { throw FloeLinuxWorkloadCancelled(reason) }
        let elapsed = started.duration(to: .now).components
        return FloeLinuxShellWorkloadResult(
            command: "[operator command]", exitCode: code,
            stdoutBytes: out.count, stderrBytes: err.count,
            stdoutSHA256: stdoutHash, stderrSHA256: stderrHash,
            durationMs: elapsed.seconds * 1000 + elapsed.attoseconds / 1_000_000_000_000_000,
            terminatedBySignal: signalled != 0
        )
    }
}

private final class Capture {
    private let path: String
    private let fd: Int32
    private var buffer = [UInt8](repeating: 0, count: 65536)
    private(set) var count: Int64 = 0
    private(set) var eof = false

    init(path: String) throws {
        self.path = path
        fd = FloePOSIX.openFile(path, flags: O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode: 0o600).fd
        guard fd >= 0 else { throw FloeLinuxHostError.internalError("cannot create capture") }
    }
    deinit { close(fd) }

    func drain(_ input: Int32) throws -> Bool {
        if eof { return false }
        let n = buffer.withUnsafeMutableBytes { read(input, $0.baseAddress, $0.count) }
        if n == 0 { eof = true; return false }
        if n < 0 {
            if errno == EINTR || errno == EAGAIN { return false }
            throw FloeLinuxHostError.internalError("cannot read command output")
        }
        guard count + Int64(n) <= 16 * 1024 * 1024 else {
            throw FloeLinuxHostError.workloadFailed("command output exceeds 16 MiB per stream")
        }
        try buffer.withUnsafeBytes { bytes in
            var written = 0
            while written < n {
                let result = write(fd, bytes.baseAddress!.advanced(by: written), n - written)
                if result < 0 && errno == EINTR { continue }
                guard result > 0 else { throw FloeLinuxHostError.internalError("cannot save command output") }
                written += result
            }
        }
        count += Int64(n)
        return true
    }

    func finish() throws -> String {
        guard fsync(fd) == 0 else { throw FloeLinuxHostError.internalError("cannot sync command output") }
        return try FloeDigest.sha256Hex(ofFileAt: URL(fileURLWithPath: path))
    }
}
