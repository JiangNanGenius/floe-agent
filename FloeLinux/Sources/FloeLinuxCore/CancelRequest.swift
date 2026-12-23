// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Cross-process cancellation intent. `task cancel` (any process) writes this
/// record atomically into the state root; the lease-holding runner polls it
/// between work chunks and settles the run `cancelled` only when every
/// identity field matches the live lease exactly. A mismatched or damaged
/// request fails closed: it is never guessed, and the run keeps going.
public struct FloeLinuxCancelRequest: Sendable, Codable, Equatable {
    public var schema: Int
    public var runID: UUID
    public var leaseID: UUID
    public var epoch: UInt64
    public var requestedBy: String
    public var requestedAt: Date
    public var reason: String

    public static let currentSchema = 1

    public init(
        runID: UUID,
        leaseID: UUID,
        epoch: UInt64,
        requestedBy: String,
        reason: String,
        requestedAt: Date = Date()
    ) {
        self.schema = Self.currentSchema
        self.runID = runID
        self.leaseID = leaseID
        self.epoch = epoch
        self.requestedBy = requestedBy
        self.requestedAt = requestedAt
        self.reason = reason
    }

    /// Matches only the exact live run; anything else is ignored, and a
    /// structurally invalid file on disk is reported as an error state.
    public func matches(_ run: FloeLinuxRunRef) -> Bool {
        runID == run.runID && leaseID == run.leaseID && epoch == run.epoch
    }
}

public enum FloeLinuxCancelRequestStore {
    /// Atomically publishes a cancel request (temp file + rename, 0600).
    public static func write(_ request: FloeLinuxCancelRequest, to path: String) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(request)
        let temp = "\(path).tmp.\(UUID().uuidString)"
        guard FileManager.default.createFile(atPath: temp, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw FloeLinuxHostError.internalError("cannot create cancel request at '\(temp)'")
        }
        // Re-check ownership/permissions of the temp file before publishing.
        guard let bits = FloePOSIX.permissionBits(temp), bits == 0o600 else {
            try? FileManager.default.removeItem(atPath: temp)
            throw FloeLinuxHostError.internalError("cancel request temp file has unexpected permissions")
        }
        guard rename(temp, path) == 0 else {
            let code = errno
            try? FileManager.default.removeItem(atPath: temp)
            throw FloeLinuxHostError.internalError("cannot publish cancel request: \(FloePOSIX.errorText(code))")
        }
        _ = FloePOSIX.fsyncDirectory(of: path)
    }

    public enum PollResult: Sendable, Equatable {
        case none
        case matches(FloeLinuxCancelRequest)
        case mismatched(FloeLinuxCancelRequest)
        case damaged
    }

    /// Polls the request file. A damaged file is surfaced as such so the
    /// runner can fail the run instead of silently ignoring tampering.
    public static func poll(path: String, run: FloeLinuxRunRef) -> PollResult {
        guard let data = FileManager.default.contents(atPath: path) else { return .none }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let request = try? decoder.decode(FloeLinuxCancelRequest.self, from: data) else {
            return .damaged
        }
        guard request.schema == FloeLinuxCancelRequest.currentSchema else { return .damaged }
        return request.matches(run) ? .matches(request) : .mismatched(request)
    }

    /// Moves a consumed request into the run artifacts directory as evidence.
    public static func consume(path: String, artifactsDirectory: String) throws {
        let target = "\(artifactsDirectory)/cancel-request.json"
        try FileManager.default.createDirectory(atPath: artifactsDirectory, withIntermediateDirectories: true)
        // Do not overwrite an existing receipt if the operation is retried.
        try FileManager.default.moveItem(atPath: path, toPath: target)
        let syncError = FloePOSIX.fsyncDirectory(of: target)
        guard syncError == 0 else {
            throw FloeLinuxHostError.internalError("cannot sync cancel evidence: \(FloePOSIX.errorText(syncError))")
        }
    }

    public static func remove(path: String) {
        try? FileManager.default.removeItem(atPath: path)
    }
}
