// SPDX-License-Identifier: MPL-2.0
import Foundation
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#endif
import FloeCore
import FloeModels

/// Stable identity of one task run. Field names mirror the shared run/event
/// domain (`RunEventRecord.runID`, per-run monotonic sequence) so this host's
/// durable records line up with the canonical Floe run model instead of
/// inventing a parallel one.
public struct FloeLinuxRunRef: Sendable, Codable, Equatable {
    public var taskID: UUID
    public var runID: UUID
    public var leaseID: UUID
    /// State-root level monotonic epoch. A new run must claim exactly the
    /// previous terminal epoch + 1; skips, rewinds and reuse are rejected.
    public var epoch: UInt64
    public var owner: String
    public var workspace: String
    public var workload: String

    public init(
        taskID: UUID,
        runID: UUID,
        leaseID: UUID,
        epoch: UInt64,
        owner: String,
        workspace: String,
        workload: String
    ) {
        self.taskID = taskID
        self.runID = runID
        self.leaseID = leaseID
        self.epoch = epoch
        self.owner = owner
        self.workspace = workspace
        self.workload = workload
    }
}

public enum FloeLinuxJournalPhase: String, Sendable, Codable, CaseIterable {
    case runRequested = "run.requested"
    case runStarted = "run.started"
    case workProgress = "work.progress"
    case outputRequested = "output.requested"
    case outputCommitted = "output.committed"
    case runCompleted = "run.completed"
    case runFailed = "run.failed"
    case runCancelled = "run.cancelled"

    /// Terminal phases settle the run; the chain rejects any later append for
    /// the same run and the next run must claim the next epoch.
    public var isTerminal: Bool {
        switch self {
        case .runCompleted, .runFailed, .runCancelled: true
        default: false
        }
    }
}

/// One append-only, hash-chained journal record. The digest covers every
/// other field; verification checks the records that remain. Without an
/// independent durable head, a removed suffix or restored older valid chain
/// cannot be detected by the chain alone.
public struct FloeLinuxJournalEntry: Sendable, Codable, Equatable {
    public static let currentSchema = 1

    public var schema: Int
    public var sequence: Int
    public var previousDigest: String
    public var digest: String
    public var recordedAt: Date
    public var phase: FloeLinuxJournalPhase
    public var run: FloeLinuxRunRef
    public var note: String
    /// Small stringly metadata only (counts, byte totals, digests, paths
    /// relative to the workspace). Never credentials or event payloads.
    public var payload: [String: String]

    public init(
        schema: Int = Self.currentSchema,
        sequence: Int,
        previousDigest: String,
        digest: String,
        recordedAt: Date,
        phase: FloeLinuxJournalPhase,
        run: FloeLinuxRunRef,
        note: String,
        payload: [String: String]
    ) {
        self.schema = schema
        self.sequence = sequence
        self.previousDigest = previousDigest
        self.digest = digest
        self.recordedAt = recordedAt
        self.phase = phase
        self.run = run
        self.note = note
        self.payload = payload
    }

    /// Digest envelope: the entry minus its own digest, with sorted keys so
    /// the hash input is byte-stable across processes and platforms.
    struct DigestEnvelope: Codable {
        var schema: Int
        var sequence: Int
        var previousDigest: String
        var recordedAt: Date
        var phase: FloeLinuxJournalPhase
        var run: FloeLinuxRunRef
        var note: String
        var payload: [String: String]
    }

    func digestEnvelope() -> DigestEnvelope {
        DigestEnvelope(
            schema: schema,
            sequence: sequence,
            previousDigest: previousDigest,
            recordedAt: recordedAt,
            phase: phase,
            run: run,
            note: note,
            payload: payload
        )
    }

    static func computeDigest(_ envelope: DigestEnvelope) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(envelope)
        return FloeDigest.sha256Hex(data)
    }
}

// Cooperation protects complete records between this reader and writer. It
// does not prevent an uncooperative process from renaming/replacing the path.
private enum JournalFileAccess {
    static func lock(_ fd: Int32, mode: Int32) throws {
        while true {
            let error = FloePOSIX.flockFD(fd, operation: mode)
            if error == 0 { return }
            if error == EINTR { continue }
            throw FloeLinuxHostError.journalCorrupt("journal lock failed: \(FloePOSIX.errorText(error))")
        }
    }
    static func validateIdentity(fd: Int32, path: String) throws {
        var opened = stat(), current = stat()
        guard fstat(fd, &opened) == 0, lstat(path, &current) == 0,
              (opened.st_mode & S_IFMT) == S_IFREG,
              (current.st_mode & S_IFMT) == S_IFREG,
              opened.st_dev == current.st_dev, opened.st_ino == current.st_ino else {
            throw FloeLinuxHostError.journalCorrupt("journal path no longer identifies the opened file")
        }
    }
    static func read(fd: Int32) throws -> Data {
        // pread does not change the append descriptor's file position.
        var bytes = [UInt8](repeating: 0, count: 16_384)
        var result = Data()
        var offset: off_t = 0
        while true {
            let count = bytes.withUnsafeMutableBytes { buffer in
                pread(fd, buffer.baseAddress, buffer.count, offset)
            }
            if count < 0 {
                if errno == EINTR { continue }
                throw FloeLinuxHostError.journalCorrupt("journal read failed")
            }
            if count == 0 { return result }
            result.append(contentsOf: bytes.prefix(count))
            offset += off_t(count)
        }
    }
}

/// Journal file reader/verifier. Purely read-only; the only writer is the
/// lease-holding process (see FloeLinuxJournalSink).
public enum FloeLinuxJournal {
    public static let genesisDigest = String(repeating: "0", count: 64)

    /// Verifies the records present for malformed data, schema drift and gaps.
    /// A valid older prefix cannot be distinguished without an external head.
    public static func load(path: String) throws -> [FloeLinuxJournalEntry] {
        // Missing is the only read failure that means a fresh state. Opening
        // nonblocking prevents a substituted FIFO from hanging status calls;
        // the file type check occurs on the opened descriptor, not the path.
        let opened = FloePOSIX.openFile(path, flags: O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if opened.fd < 0 {
            if opened.errno == ENOENT { return [] }
            throw FloeLinuxHostError.journalCorrupt("cannot open journal: \(FloePOSIX.errorText(opened.errno))")
        }
        defer { _ = close(opened.fd) }
        try JournalFileAccess.lock(opened.fd, mode: LOCK_SH)
        defer { _ = FloePOSIX.flockFD(opened.fd, operation: LOCK_UN) }
        try JournalFileAccess.validateIdentity(fd: opened.fd, path: path)
        let entries = try loadLocked(fd: opened.fd)
        try JournalFileAccess.validateIdentity(fd: opened.fd, path: path)
        return entries
    }

    /// Caller owns an acquired shared or exclusive lock on this exact inode.
    fileprivate static func loadLocked(fd: Int32) throws -> [FloeLinuxJournalEntry] {
        let data = try JournalFileAccess.read(fd: fd)
        if data.isEmpty { return [] }
        guard data.last == UInt8(ascii: "\n") else {
            throw FloeLinuxHostError.journalCorrupt("journal ends without a record delimiter")
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw FloeLinuxHostError.journalCorrupt("journal is not valid UTF-8")
        }
        var entries: [FloeLinuxJournalEntry] = []
        var seenRunIDs: Set<UUID> = []
        var lineNumber = 0
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            lineNumber += 1
            let line = String(rawLine)
            if line.isEmpty { continue }
            guard let lineData = line.data(using: .utf8) else {
                throw FloeLinuxHostError.journalCorrupt("line \(lineNumber) is not UTF-8")
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let entry = try? decoder.decode(FloeLinuxJournalEntry.self, from: lineData) else {
                throw FloeLinuxHostError.journalCorrupt("line \(lineNumber) is not a decodable journal record")
            }
            guard entry.schema == FloeLinuxJournalEntry.currentSchema else {
                throw FloeLinuxHostError.journalCorrupt("line \(lineNumber) has unsupported schema \(entry.schema)")
            }
            if entry.sequence != entries.count + 1 {
                throw FloeLinuxHostError.journalCorrupt(
                    "line \(lineNumber) sequence \(entry.sequence) breaks contiguity at \(entries.count + 1)"
                )
            }
            let expectedPrevious = entries.last?.digest ?? genesisDigest
            guard entry.previousDigest == expectedPrevious else {
                throw FloeLinuxHostError.journalCorrupt("line \(lineNumber) previous digest mismatch")
            }
            let recomputed = try FloeLinuxJournalEntry.computeDigest(entry.digestEnvelope())
            guard recomputed == entry.digest else {
                throw FloeLinuxHostError.journalCorrupt("line \(lineNumber) digest mismatch (content edited)")
            }
            if let previous = entries.last {
                if previous.phase.isTerminal {
                    guard entry.phase == .runRequested,
                          !seenRunIDs.contains(entry.run.runID),
                          previous.run.epoch < UInt64.max,
                          entry.run.epoch == previous.run.epoch + 1 else {
                        throw FloeLinuxHostError.journalCorrupt(
                            "line \(lineNumber) must start a new run at the next epoch"
                        )
                    }
                    seenRunIDs.insert(entry.run.runID)
                } else {
                    guard entry.run == previous.run, entry.phase != .runRequested else {
                        throw FloeLinuxHostError.journalCorrupt(
                            "line \(lineNumber) changes the identity of an active run"
                        )
                    }
                }
            } else {
                guard entry.phase == .runRequested, entry.run.epoch == 1 else {
                    throw FloeLinuxHostError.journalCorrupt(
                        "line \(lineNumber) must start the first run at epoch 1"
                    )
                }
                seenRunIDs.insert(entry.run.runID)
            }
            entries.append(entry)
        }
        return entries
    }

    /// The last verified entry, if any.
    public static func tail(path: String) throws -> FloeLinuxJournalEntry? {
        try load(path: path).last
    }
}

/// Serialized journal writer. Used only by the lease-holding run orchestration
/// (or by recover after it acquired the lease), so cross-process appends are
/// excluded by the lease invariant; the internal lock only serializes
/// in-process writers such as the shell pipe pump.
// Calls to ensureOpen and all descriptor writes are serialized by `lock`.
public final class FloeLinuxJournalSink: @unchecked Sendable {
    private let path: String
    private let lock = NSLock()
    private var fd: Int32 = -1

    public init(path: String) {
        self.path = path
    }

    deinit {
        if fd >= 0 { _ = close(fd) }
    }

    private func ensureOpen() throws {
        if fd >= 0 { return }
        let result = FloePOSIX.openFile(path, flags: O_RDWR | O_CREAT | O_APPEND | O_NOFOLLOW | O_NONBLOCK, mode: 0o600)
        guard result.fd >= 0 else {
            throw FloeLinuxHostError.internalError(
                "cannot open journal '\(path)': \(FloePOSIX.errorText(result.errno))"
            )
        }
        guard let info = FloePOSIX.fstatFD(result.fd), info.isRegularFile else {
            _ = close(result.fd)
            throw FloeLinuxHostError.journalCorrupt("journal is not a regular file")
        }
        fd = result.fd
    }

    /// Appends one record after re-verifying the whole chain. Enforces
    /// terminal sealing and epoch continuity; a stale or corrupt journal
    /// fails the append instead of papering over it.
    @discardableResult
    public func append(
        _ phase: FloeLinuxJournalPhase,
        run: FloeLinuxRunRef,
        note: String,
        payload: [String: String] = [:]
    ) throws -> FloeLinuxJournalEntry {
        lock.lock()
        defer { lock.unlock() }
        try ensureOpen()

        try JournalFileAccess.lock(fd, mode: LOCK_EX)
        defer { _ = FloePOSIX.flockFD(fd, operation: LOCK_UN) }
        try JournalFileAccess.validateIdentity(fd: fd, path: path)
        let existing = try FloeLinuxJournal.loadLocked(fd: fd)
        if let tail = existing.last {
            if tail.phase.isTerminal {
                guard phase == .runRequested else {
                    throw FloeLinuxHostError.journalCorrupt(
                        "run \(tail.run.runID.uuidString) is settled (\(tail.phase.rawValue)); only a new run.requested may follow"
                    )
                }
                guard !existing.contains(where: { $0.run.runID == run.runID }) else {
                    throw FloeLinuxHostError.journalCorrupt("run ID was already used")
                }
                guard tail.run.epoch < UInt64.max, run.epoch == tail.run.epoch + 1 else {
                    throw FloeLinuxHostError.journalCorrupt(
                        "epoch \(run.epoch) must equal previous terminal epoch \(tail.run.epoch) + 1"
                    )
                }
            } else {
                guard run == tail.run else {
                    throw FloeLinuxHostError.journalCorrupt(
                        "non-terminal run \(tail.run.runID.uuidString) is still open; new runs are rejected"
                    )
                }
                if phase == .runRequested {
                    throw FloeLinuxHostError.journalCorrupt(
                        "run \(run.runID.uuidString) already requested at sequence \(tail.sequence)"
                    )
                }
            }
        } else {
            guard phase == .runRequested else {
                throw FloeLinuxHostError.journalCorrupt("first journal record must be run.requested")
            }
            guard run.epoch == 1 else {
                throw FloeLinuxHostError.journalCorrupt("first run epoch must be 1, got \(run.epoch)")
            }
        }

        let entry = FloeLinuxJournalEntry(
            sequence: existing.count + 1,
            previousDigest: existing.last?.digest ?? FloeLinuxJournal.genesisDigest,
            digest: "",
            recordedAt: Date(),
            phase: phase,
            run: run,
            note: note,
            payload: payload
        )
        let digest = try FloeLinuxJournalEntry.computeDigest(entry.digestEnvelope())
        var sealed = entry
        sealed.digest = digest
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(sealed)
        // Recheck the path immediately before and after the append. These
        // checks detect, but cannot prevent, uncooperative path replacement.
        try JournalFileAccess.validateIdentity(fd: fd, path: path)
        var written = 0
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            while written < data.count {
                let count = write(fd, base.advanced(by: written), data.count - written)
                if count < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    throw FloeLinuxHostError.internalError("journal write failed: \(FloePOSIX.errorText(code))")
                }
                guard count > 0 else {
                    throw FloeLinuxHostError.internalError("journal write made no progress")
                }
                written += count
            }
        }
        var newline = UInt8(ascii: "\n")
        while true {
            let count = withUnsafePointer(to: &newline) { write(fd, $0, 1) }
            if count == 1 { break }
            if count < 0 && errno == EINTR { continue }
            throw FloeLinuxHostError.internalError("journal newline write failed")
        }
        let syncError = FloePOSIX.fsyncFD(fd)
        guard syncError == 0 else {
            throw FloeLinuxHostError.internalError("journal sync failed: \(FloePOSIX.errorText(syncError))")
        }
        try JournalFileAccess.validateIdentity(fd: fd, path: path)
        return sealed
    }
}
