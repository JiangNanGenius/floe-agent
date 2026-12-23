// SPDX-License-Identifier: MPL-2.0
import Foundation

/// The host runs in exactly one of two separately enabled roles. Bridge is a
/// lightweight capability/digest surface that never opens task state; execution
/// owns the task lifecycle. There is no combined mode and no implicit default.
public enum FloeLinuxHostMode: String, Sendable, Codable, CaseIterable {
    case bridge
    case execution

    public var displayName: String { rawValue }
}

/// Validates that a command's mode matches the role that owns its options.
/// Bridge commands must not touch state roots; execution commands require the
/// full explicit ownership tuple (state root, workspace, owner).
public enum FloeLinuxModeGate: Sendable {
    public static func parseMode(_ raw: String?) throws -> FloeLinuxHostMode {
        guard let raw else {
            throw FloeLinuxHostError.usage("--mode is required (bridge or execution)")
        }
        guard let mode = FloeLinuxHostMode(rawValue: raw) else {
            throw FloeLinuxHostError.usage("unknown --mode '\(raw)' (expected bridge or execution)")
        }
        return mode
    }

    /// Rejects state-bearing options on bridge commands.
    public static func requireBridge(_ mode: FloeLinuxHostMode, command: String) throws {
        guard mode == .bridge else {
            throw FloeLinuxHostError.modeViolation(
                "\(command) is a bridge command; use --mode bridge (execution-mode task state must not be touched)"
            )
        }
    }

    /// Rejects bridge-only invocations of execution commands.
    public static func requireExecution(_ mode: FloeLinuxHostMode, command: String) throws {
        guard mode == .execution else {
            throw FloeLinuxHostError.modeViolation(
                "\(command) requires --mode execution"
            )
        }
    }
}
