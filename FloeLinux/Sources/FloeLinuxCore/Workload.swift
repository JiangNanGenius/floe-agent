// SPDX-License-Identifier: MPL-2.0
@preconcurrency import Foundation
import FloeModels

/// Thrown by workloads when the run was cancelled precisely (matching lease)
/// or the deadline expired. The host maps this to a `cancelled` terminal.
public struct FloeLinuxWorkloadCancelled: Error, Sendable {
    public let reason: String
    public init(_ reason: String) { self.reason = reason }
}

/// Execution context handed to a workload. Everything the workload needs is
/// provided explicitly; there are no global paths and no ambient state.
public struct FloeLinuxWorkloadContext: Sendable {
    public let run: FloeLinuxRunRef
    public let workspace: String
    public let artifactsDirectory: String
    public let deadline: Date?
    public let isCancelled: @Sendable () -> Bool
    public let reportProgress: @Sendable (_ note: String, _ payload: [String: String]) -> Void

    public init(
        run: FloeLinuxRunRef,
        workspace: String,
        artifactsDirectory: String,
        deadline: Date?,
        isCancelled: @escaping @Sendable () -> Bool,
        reportProgress: @escaping @Sendable (_ note: String, _ payload: [String: String]) -> Void
    ) {
        self.run = run
        self.workspace = workspace
        self.artifactsDirectory = artifactsDirectory
        self.deadline = deadline
        self.isCancelled = isCancelled
        self.reportProgress = reportProgress
    }

    public var timedOut: Bool {
        guard let deadline else { return false }
        return Date() >= deadline
    }
}

/// Workload-specific result body. Encoded under `workloadResult` in the run's
/// durable result.json.
public protocol FloeLinuxWorkloadResult: Sendable, Codable {}

public enum FloeLinuxWorkloadOutcome: Sendable {
    case completed(result: any FloeLinuxWorkloadResult)
    case failed(detail: String)
    case cancelled(reason: String)
}

/// A real, bounded task the headless host can execute. Workloads never open
/// the journal, the lease, or the cancel file directly; ownership stays with
/// the host engine.
public protocol FloeLinuxWorkload: Sendable {
    var identifier: String { get }
    func run(_ context: FloeLinuxWorkloadContext) async -> FloeLinuxWorkloadOutcome
}

/// Built-in workload registry. `exec` is intentionally not registered by
/// default; the CLI constructs it only when `--command` is given.
public enum FloeLinuxWorkloadRegistry {
    public static let workspaceSummaryIdentifier = "workspace-summary"

    public static func builtInSummary(maxEntries: Int = 100_000) -> FloeLinuxWorkload {
        FloeLinuxWorkspaceSummaryWorkload(maxEntries: maxEntries)
    }
}
