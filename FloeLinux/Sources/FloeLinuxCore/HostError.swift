// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Fail-closed host errors. Every case maps to a stable process exit code so
/// scripts and the future controlled-access service can react deterministically.
public enum FloeLinuxHostError: Error, Sendable, Equatable, CustomStringConvertible {
    case usage(String)
    case modeViolation(String)
    case invalidStateLayout(String)
    case journalCorrupt(String)
    case staleRun(runID: UUID, epoch: UInt64)
    case leaseConflict(String)
    case workloadFailed(String)
    case runNotFound(String)
    case outputAlreadyExists(String)
    /// Publication may have happened; callers must inspect rather than retry.
    case outputCommitUncertain(String)
    case cancelRejected(String)
    case internalError(String)

    /// Stable exit codes shared by the CLI and documented in the README.
    public var exitCode: Int32 {
        switch self {
        case .usage: return 2
        case .modeViolation: return 3
        case .invalidStateLayout: return 4
        case .journalCorrupt: return 5
        case .staleRun: return 6
        case .leaseConflict: return 7
        case .workloadFailed: return 8
        case .runNotFound: return 9
        case .outputAlreadyExists: return 10
        case .outputCommitUncertain: return 13
        case .cancelRejected: return 11
        case .internalError: return 12
        }
    }

    public var description: String {
        switch self {
        case .usage(let detail): "usage: \(detail)"
        case .modeViolation(let detail): "mode violation: \(detail)"
        case .invalidStateLayout(let detail): "invalid state layout: \(detail)"
        case .journalCorrupt(let detail): "journal corrupt: \(detail)"
        case .staleRun(let runID, let epoch): "stale run \(runID.uuidString) at epoch \(epoch); explicit recover required"
        case .leaseConflict(let detail): "lease conflict: \(detail)"
        case .workloadFailed(let detail): "workload failed: \(detail)"
        case .runNotFound(let detail): "run not found: \(detail)"
        case .outputAlreadyExists(let detail): "output already exists: \(detail)"
        case .outputCommitUncertain(let detail): "output may have been saved; inspect before retrying: \(detail)"
        case .cancelRejected(let detail): "cancel rejected: \(detail)"
        case .internalError(let detail): "internal error: \(detail)"
        }
    }
}

extension FloeLinuxHostError: LocalizedError {
    public var errorDescription: String? { description }
}
