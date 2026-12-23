// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels

public struct FloeLinuxWorkspaceSummaryResult: FloeLinuxWorkloadResult {
    public struct FileEntry: Sendable, Codable, Equatable {
        public var relativePath: String
        public var bytes: Int64
        public var sha256: String
    }

    public var fileCount: Int
    public var totalBytes: Int64
    public var files: [FileEntry]
    public var omittedCount: Int
    public var omittedReason: String?
    public var directoriesVisited: Int
    /// False indicates a partial listing; nil means a legacy record with
    /// unknown completeness, never a proof of completeness.
    public var isComplete: Bool?
    /// True means omittedCount counts observed omissions, not all descendants.
    /// Nil is an older result whose count semantics are not established.
    public var omittedCountIsLowerBound: Bool?
}

/// Descriptor-anchored workspace observation. Static symlinks and unsupported
/// entries are reported as omissions; incomplete traversal is never complete.
/// SHA-256 is streamed from each opened file. This is not an atomic snapshot,
/// an authorization mechanism or an OS sandbox: an uncooperative same-user
/// directory move or replacement by a device between checks remains outside
/// the guarantee.
public struct FloeLinuxWorkspaceSummaryWorkload: FloeLinuxWorkload {
    public let identifier = FloeLinuxWorkloadRegistry.workspaceSummaryIdentifier
    public let maxEntries: Int
    public let maxDepth: Int

    public init(maxEntries: Int = 100_000, maxDepth: Int = 64) {
        self.maxEntries = maxEntries
        self.maxDepth = maxDepth
    }

    public func run(_ context: FloeLinuxWorkloadContext) async -> FloeLinuxWorkloadOutcome {
        do {
            let options = FloeLinuxSafeTreeWalker.SummaryOptions(
                maxEntries: maxEntries, maxDepth: maxDepth,
                isCancelled: { Task.isCancelled || context.isCancelled() || context.timedOut },
                progress: { count, bytes in
                    context.reportProgress("hashed \(count) files", ["entries": "\(count)", "bytes": "\(bytes)"])
                })
            let snapshot = try FloeLinuxSafeTreeWalker.scan(context.workspace, summary: options)
            if Task.isCancelled || context.isCancelled() || context.timedOut { throw CancellationError() }
            let files = snapshot.items.filter { !$0.isDirectory }.map {
                FloeLinuxWorkspaceSummaryResult.FileEntry(relativePath: $0.relative, bytes: $0.bytes,
                    sha256: $0.digest.map { String(format: "%02x", $0) }.joined())
            }
            if Task.isCancelled || context.isCancelled() || context.timedOut { throw CancellationError() }
            return .completed(result: FloeLinuxWorkspaceSummaryResult(
                fileCount: snapshot.fileCount, totalBytes: snapshot.totalBytes, files: files,
                omittedCount: snapshot.omittedCount, omittedReason: snapshot.omittedReason,
                directoriesVisited: snapshot.directoriesVisited, isComplete: snapshot.omittedCount == 0,
                omittedCountIsLowerBound: snapshot.omittedCountIsLowerBound))
        } catch is CancellationError {
            return .cancelled(reason: context.timedOut ? "deadline expired" : "cancelled by request")
        } catch {
            // A changed path, unreadable root or invalid traversal never becomes
            // an apparently complete empty workspace.
            return .failed(detail: "workspace summary unavailable: \(error)")
        }
    }
}
