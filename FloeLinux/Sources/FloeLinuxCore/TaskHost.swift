// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeCore
import FloeModels

/// Persist the existing shared conclusion without adding a retroactive
/// Codable conformance to the upstream model.
@propertyWrapper
public struct FloeLinuxConclusionCoding: Codable, Sendable {
    public var wrappedValue: TaskRunConclusion

    public init(wrappedValue: TaskRunConclusion) { self.wrappedValue = wrappedValue }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        guard let value = TaskRunConclusion(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unknown task conclusion")
        }
        wrappedValue = value
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(wrappedValue.rawValue)
    }
}

/// What the caller asks the host to execute. `workspaceOutputRelativePath`
/// requests an additional atomic commit of the workload result into the
/// workspace (only on success); `timeoutSeconds` bounds the whole run.
public struct FloeLinuxTaskDescriptor: Sendable {
    public var taskName: String
    public var workload: any FloeLinuxWorkload
    public var timeoutSeconds: Int?
    public var workspaceOutputRelativePath: String?
    public var schedule: FloeLinuxSchedule?
    public var stopRequested: @Sendable () -> Bool = { false }

    public init(
        taskName: String,
        workload: any FloeLinuxWorkload,
        timeoutSeconds: Int? = nil,
        workspaceOutputRelativePath: String? = nil
    ) {
        self.taskName = taskName
        self.workload = workload
        self.timeoutSeconds = timeoutSeconds
        self.workspaceOutputRelativePath = workspaceOutputRelativePath
    }
}

/// Durable outcome of one run, mirroring the shared `TaskRunConclusion`.
public struct FloeLinuxRunReceipt: Sendable, Codable {
    public var run: FloeLinuxRunRef
    @FloeLinuxConclusionCoding public var conclusion: TaskRunConclusion
    public var startedAt: Date
    public var finishedAt: Date
    public var journalRecords: Int
    public var resultPath: String
    public var committedOutputs: [FloeLinuxCommittedOutput]
    public var errorDetail: String?
    /// An output may exist at this requested path; inspect before retrying.
    public var uncertainOutputRelativePath: String?
    /// Recovery cannot exclude other effects. Absence in older records is
    /// not evidence that no effects occurred.
    public var recoveryEffectsUnknown: Bool?

    public init(
        run: FloeLinuxRunRef,
        conclusion: TaskRunConclusion,
        startedAt: Date,
        finishedAt: Date,
        journalRecords: Int,
        resultPath: String,
        committedOutputs: [FloeLinuxCommittedOutput],
        errorDetail: String?,
        uncertainOutputRelativePath: String? = nil,
        recoveryEffectsUnknown: Bool? = nil
    ) {
        self.run = run
        self.conclusion = conclusion
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.journalRecords = journalRecords
        self.resultPath = resultPath
        self.committedOutputs = committedOutputs
        self.errorDetail = errorDetail
        self.uncertainOutputRelativePath = uncertainOutputRelativePath
        self.recoveryEffectsUnknown = recoveryEffectsUnknown
    }
}

public enum FloeLinuxRunState: String, Sendable, Codable {
    case idle
    case running
    case cancelRequested
    case stale
    case completed
    case failed
    case cancelled
}

public struct FloeLinuxStatusReport: Sendable, Codable {
    public var state: FloeLinuxRunState
    public var stateRoot: String
    public var journalRecords: Int
    public var tail: FloeLinuxJournalEntry?
    public var leaseHeld: Bool
    public var cancelRequested: Bool

    public init(
        state: FloeLinuxRunState,
        stateRoot: String,
        journalRecords: Int,
        tail: FloeLinuxJournalEntry?,
        leaseHeld: Bool,
        cancelRequested: Bool
    ) {
        self.state = state
        self.stateRoot = stateRoot
        self.journalRecords = journalRecords
        self.tail = tail
        self.leaseHeld = leaseHeld
        self.cancelRequested = cancelRequested
    }
}

public struct FloeLinuxRunListItem: Sendable, Codable {
    public var runRef: FloeLinuxRunRef
    public var requestedAt: Date
    public var terminalPhase: FloeLinuxJournalPhase?
    public var terminalAt: Date?
    public var recordCount: Int
    public var lastNote: String
}

/// Durable run result envelope, stored as `result.json` inside the run's
/// artifacts directory (state root, never the workspace).
public struct FloeLinuxRunResultEnvelope: Sendable, Codable {
    public static let currentSchema = 1

    public var schema: Int
    public var run: FloeLinuxRunRef
    @FloeLinuxConclusionCoding public var conclusion: TaskRunConclusion
    public var startedAt: Date
    public var finishedAt: Date
    public var durationMs: Int64
    /// JSON-encoded concrete workload result; shape depends on `run.workload`.
    public var workloadResultJSON: String?
    public var outputs: [FloeLinuxCommittedOutput]
    public var errorDetail: String?
    public var uncertainOutputRelativePath: String?
    public var recoveryEffectsUnknown: Bool?

    public init(
        schema: Int = Self.currentSchema,
        run: FloeLinuxRunRef,
        conclusion: TaskRunConclusion,
        startedAt: Date,
        finishedAt: Date,
        durationMs: Int64,
        workloadResultJSON: String?,
        outputs: [FloeLinuxCommittedOutput],
        errorDetail: String?,
        uncertainOutputRelativePath: String? = nil,
        recoveryEffectsUnknown: Bool? = nil
    ) {
        self.schema = schema
        self.run = run
        self.conclusion = conclusion
        self.startedAt = startedAt
        self.finishedAt = finishedAt
        self.durationMs = durationMs
        self.workloadResultJSON = workloadResultJSON
        self.outputs = outputs
        self.errorDetail = errorDetail
        self.uncertainOutputRelativePath = uncertainOutputRelativePath
        self.recoveryEffectsUnknown = recoveryEffectsUnknown
    }
}

public struct FloeLinuxResultsReport: Sendable, Codable {
    public var runRef: FloeLinuxRunRef
    public var envelope: FloeLinuxRunResultEnvelope
    public var envelopeSHA256: String
    public var artifactPaths: [String]
}

/// The headless execution engine. One actor instance per state root; every
/// mutating path is serialized by the lease, and only the lease-holding flow
/// ever appends to the journal.
public actor FloeLinuxTaskHost {
    private let layout: FloeLinuxStateLayout
    private let commitWorkspaceOutput: @Sendable (Data, String, String) throws -> FloeLinuxCommittedOutput

    public init(layout: FloeLinuxStateLayout) {
        self.layout = layout
        self.commitWorkspaceOutput = { data, relative, workspace in
            let workspaceFD = try FloeLinuxOutputCommit.pinWorkspace(workspace)
            defer { _ = close(workspaceFD) }
            return try FloeLinuxOutputCommit.commit(data: data, pinnedDirectoryFD: workspaceFD,
                relativePath: relative, workspaceAbsolutePath: workspace)
        }
    }

    // Internal injection permits deterministic post-publication failure tests.
    init(layout: FloeLinuxStateLayout,
         commitWorkspaceOutput: @escaping @Sendable (Data, String, String) throws -> FloeLinuxCommittedOutput) {
        self.layout = layout
        self.commitWorkspaceOutput = commitWorkspaceOutput
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    // MARK: - run

    public func run(descriptor: FloeLinuxTaskDescriptor) async throws -> FloeLinuxRunReceipt {
        guard !layout.owner.isEmpty, !layout.workspace.isEmpty else {
            throw FloeLinuxHostError.invalidStateLayout("running requires a workspace and owner")
        }
        let lease = FloeLinuxLeaseLock(path: layout.leasePath)
        switch lease.acquire() {
        case .acquired:
            break
        case .heldByOther:
            throw FloeLinuxHostError.leaseConflict("state root '\(layout.stateRoot)' is already leased")
        case .error(let code):
            throw FloeLinuxHostError.invalidStateLayout(
                "cannot acquire lease: \(FloePOSIX.errorText(code))"
            )
        }
        defer { lease.release() }

        let sink = FloeLinuxJournalSink(path: layout.journalPath)
        // Fail closed on any prior chain damage before starting anything.
        let journal = try FloeLinuxJournal.load(path: layout.journalPath)
        if let tail = journal.last, !tail.phase.isTerminal {
            throw FloeLinuxHostError.staleRun(runID: tail.run.runID, epoch: tail.run.epoch)
        }
        guard journal.last?.run.epoch != UInt64.max else {
            throw FloeLinuxHostError.journalCorrupt("epoch exhausted")
        }
        let continuing = (descriptor.workload as? FloeLinuxChatWorkload)?.continuingTaskID
        if let schedule = descriptor.schedule {
            guard let id = schedule.occurrenceID, continuing == nil else {
                throw FloeLinuxHostError.usage("schedule is not due or conflicts with resume")
            }
            if let entry = journal.first(where: { $0.run.taskID == schedule.scheduleID }) {
                guard entry.run.owner == layout.owner, entry.run.workspace == layout.workspace,
                      entry.run.workload == descriptor.workload.identifier,
                      entry.payload["scheduled"] == "true" else {
                    throw FloeLinuxHostError.usage("schedule conflicts with an existing task")
                }
            }
            if journal.contains(where: { $0.run.runID == id }) {
                throw FloeLinuxAlreadyClaimed(runID: id)
            }
        }
        let epoch = (journal.last?.run.epoch ?? 0) + 1
        if mkdir(layout.runsDirectoryPath, 0o700) != 0 && errno != EEXIST {
            throw FloeLinuxHostError.invalidStateLayout("cannot create runs directory")
        }
        _ = try FloeLinuxStateLayout.validateStateRootOnly(layout.runsDirectoryPath)
        let run = FloeLinuxRunRef(
            taskID: descriptor.schedule?.scheduleID ?? continuing ?? UUID(),
            runID: descriptor.schedule?.occurrenceID ?? UUID(),
            leaseID: UUID(),
            epoch: epoch,
            owner: layout.owner,
            workspace: layout.workspace,
            workload: descriptor.workload.identifier
        )
        try sink.append(.runRequested, run: run, note: descriptor.taskName,
                        payload: descriptor.schedule == nil ? [:] : ["scheduled": "true"])
        try sink.append(.runStarted, run: run, note: "epoch \(epoch) owner \(layout.owner)")

        let artifacts = layout.runArtifactsPath(runID: run.runID)
        try FileManager.default.createDirectory(
            atPath: artifacts,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )

        let deadline = descriptor.timeoutSeconds.map { Date().addingTimeInterval(TimeInterval($0)) }
        let workspace = layout.workspace
        let cancelPath = layout.cancelRequestPath
        let progress = FloeLinuxProgressGate { note, payload in
            try sink.append(.workProgress, run: run, note: note, payload: payload)
        }
        let context = FloeLinuxWorkloadContext(
            run: run,
            workspace: workspace,
            artifactsDirectory: artifacts,
            deadline: deadline,
            isCancelled: {
                if progress.hasFailed || descriptor.stopRequested() { return true }
                switch FloeLinuxCancelRequestStore.poll(path: cancelPath, run: run) {
                case .matches, .damaged:
                    return true
                case .mismatched, .none:
                    return false
                }
            },
            reportProgress: { note, payload in
                progress.report(note, payload)
            }
        )

        let startedAt = Date()
        let outcome = await descriptor.workload.run(context)
        // No output publication or terminal record is allowed after a
        // progress append failed, even if the workload returned success.
        // Seal first so escaped or concurrent callbacks cannot write after
        // result publication or the state-root lease is released.
        try progress.sealAndCheck()
        let finishedAt = Date()

        var conclusion: TaskRunConclusion
        var errorDetail: String?
        var workloadResultJSON: String?
        var committed: [FloeLinuxCommittedOutput] = []
        var uncertainOutput: String?
        var terminalPhase: FloeLinuxJournalPhase
        var terminalNote: String
        var terminalPayload: [String: String] = [:]

        switch outcome {
        case .completed(let result):
            conclusion = .completed
            let encoder = makeEncoder()
            let data = try encoder.encode(result)
            workloadResultJSON = String(data: data, encoding: .utf8)
            if let relative = descriptor.workspaceOutputRelativePath {
                var normalizedRelative = relative
                do {
                    normalizedRelative = try FloeLinuxOutputCommit.validateRelativePath(relative)
                    // Persist the intended destination before any publication;
                    // a crash can then report the path as potentially written.
                    try sink.append(.outputRequested, run: run, note: normalizedRelative,
                                    payload: ["sha256": FloeDigest.sha256Hex(data), "bytes": "\(data.count)"])
                    let output = try commitWorkspaceOutput(data, normalizedRelative, workspace)
                    committed.append(output)
                    try sink.append(
                        .outputCommitted,
                        run: run,
                        note: normalizedRelative,
                        payload: ["sha256": output.sha256, "bytes": "\(output.bytes)"]
                    )
                } catch let commitError {
                    if case FloeLinuxHostError.outputCommitUncertain = commitError {
                        uncertainOutput = normalizedRelative
                    }
                    conclusion = .failed
                    errorDetail = "output commit failed: \(commitError)"
                    workloadResultJSON = nil
                    terminalPhase = .runFailed
                    terminalNote = errorDetail!
                    break
                }
            }
            terminalPhase = .runCompleted
            terminalNote = descriptor.taskName
            terminalPayload = ["resultBytes": "\(data.count)"]
        case .failed(let detail):
            conclusion = .failed
            errorDetail = detail
            terminalPhase = .runFailed
            terminalNote = detail
        case .cancelled(let reason):
            let cancelEvidence = FloeLinuxCancelRequestStore.poll(path: cancelPath, run: run)
            if case .damaged = cancelEvidence {
                conclusion = .failed
                errorDetail = "damaged cancel request observed; run failed closed"
                terminalPhase = .runFailed
                terminalNote = errorDetail!
            } else {
                conclusion = .cancelled
                errorDetail = reason
                if case .matches = cancelEvidence {
                    try FloeLinuxCancelRequestStore.consume(path: cancelPath, artifactsDirectory: artifacts)
                }
                terminalPhase = .runCancelled
                terminalNote = reason
            }
        }

        let envelope = FloeLinuxRunResultEnvelope(
            run: run,
            conclusion: conclusion,
            startedAt: startedAt,
            finishedAt: finishedAt,
            durationMs: Int64(finishedAt.timeIntervalSince(startedAt) * 1000),
            workloadResultJSON: workloadResultJSON,
            outputs: committed,
            errorDetail: errorDetail,
            uncertainOutputRelativePath: uncertainOutput
        )
        let envelopeData = try makeEncoder().encode(envelope)
        let artifactsFD = try FloeLinuxOutputCommit.pinDirectoryFD(artifacts)
        defer { _ = close(artifactsFD) }
        _ = try FloeLinuxOutputCommit.commit(
            data: envelopeData,
            pinnedDirectoryFD: artifactsFD,
            relativePath: "result.json",
            workspaceAbsolutePath: artifacts
        )
        terminalPayload["resultSHA256"] = FloeDigest.sha256Hex(envelopeData)

        // A terminal journal entry may be observed by another process. Only
        // publish it after the corresponding result has been committed; a
        // failure leaves a stale, explicitly recoverable run instead.
        try sink.append(terminalPhase, run: run, note: terminalNote, payload: terminalPayload)

        let finalJournal = try FloeLinuxJournal.load(path: layout.journalPath)
        return FloeLinuxRunReceipt(
            run: run,
            conclusion: conclusion,
            startedAt: startedAt,
            finishedAt: finishedAt,
            journalRecords: finalJournal.count,
            resultPath: "\(artifacts)/result.json",
            committedOutputs: committed,
            errorDetail: errorDetail,
            uncertainOutputRelativePath: uncertainOutput
        )
    }

    // MARK: - status

    public func status() async throws -> FloeLinuxStatusReport {
        let journal = try FloeLinuxJournal.load(path: layout.journalPath)
        let tail = journal.last
        let leaseHeld = FloeLinuxLeaseLock.isHeld(path: layout.leasePath)
        var cancelRequested = false
        var state: FloeLinuxRunState
        if let tail {
            if tail.phase.isTerminal {
                switch tail.phase {
                case .runCompleted: state = .completed
                case .runFailed: state = .failed
                case .runCancelled: state = .cancelled
                default: state = .failed
                }
            } else if leaseHeld {
                state = .running
                if case .matches = FloeLinuxCancelRequestStore.poll(path: layout.cancelRequestPath, run: tail.run) {
                    state = .cancelRequested
                    cancelRequested = true
                }
            } else {
                state = .stale
            }
        } else {
            state = .idle
        }
        return FloeLinuxStatusReport(
            state: state,
            stateRoot: layout.stateRoot,
            journalRecords: journal.count,
            tail: tail,
            leaseHeld: leaseHeld,
            cancelRequested: cancelRequested
        )
    }

    // MARK: - list

    public func list() async throws -> [FloeLinuxRunListItem] {
        let journal = try FloeLinuxJournal.load(path: layout.journalPath)
        var items: [FloeLinuxRunListItem] = []
        var indexByRun: [UUID: Int] = [:]
        for entry in journal {
            if let existing = indexByRun[entry.run.runID] {
                items[existing].recordCount += 1
                items[existing].lastNote = entry.note
                if entry.phase.isTerminal {
                    items[existing].terminalPhase = entry.phase
                    items[existing].terminalAt = entry.recordedAt
                }
            } else {
                indexByRun[entry.run.runID] = items.count
                items.append(
                    FloeLinuxRunListItem(
                        runRef: entry.run,
                        requestedAt: entry.recordedAt,
                        terminalPhase: entry.phase.isTerminal ? entry.phase : nil,
                        terminalAt: entry.phase.isTerminal ? entry.recordedAt : nil,
                        recordCount: 1,
                        lastNote: entry.note
                    )
                )
            }
        }
        return items
    }

    // MARK: - cancel

    public func cancel(
        runID: UUID,
        leaseID: UUID,
        reason: String,
        requestedBy: String
    ) async throws {
        let journal = try FloeLinuxJournal.load(path: layout.journalPath)
        guard let tail = journal.last else {
            throw FloeLinuxHostError.runNotFound("no runs in state root")
        }
        guard tail.run.runID == runID else {
            throw FloeLinuxHostError.cancelRejected("run \(runID.uuidString) is not the current run")
        }
        guard !tail.phase.isTerminal else {
            throw FloeLinuxHostError.cancelRejected("run \(runID.uuidString) already settled (\(tail.phase.rawValue))")
        }
        guard tail.run.leaseID == leaseID else {
            throw FloeLinuxHostError.cancelRejected("lease mismatch for run \(runID.uuidString)")
        }
        let request = FloeLinuxCancelRequest(
            runID: runID,
            leaseID: leaseID,
            epoch: tail.run.epoch,
            requestedBy: requestedBy,
            reason: reason
        )
        try FloeLinuxCancelRequestStore.write(request, to: layout.cancelRequestPath)
    }

    // MARK: - recover

    public func recover(
        runID: UUID,
        leaseID: UUID,
        epoch: UInt64,
        reason: String
    ) async throws -> FloeLinuxRunReceipt {
        let journal = try FloeLinuxJournal.load(path: layout.journalPath)
        guard let tail = journal.last, tail.run.runID == runID else {
            throw FloeLinuxHostError.runNotFound("run \(runID.uuidString) is not the latest run")
        }
        guard !tail.phase.isTerminal else {
            throw FloeLinuxHostError.cancelRejected("run \(runID.uuidString) already settled; nothing to recover")
        }
        guard tail.run.leaseID == leaseID, tail.run.epoch == epoch else {
            throw FloeLinuxHostError.cancelRejected("recover identity mismatch for run \(runID.uuidString)")
        }
        let lease = FloeLinuxLeaseLock(path: layout.leasePath)
        switch lease.acquire() {
        case .acquired:
            break
        case .heldByOther:
            throw FloeLinuxHostError.leaseConflict("run \(runID.uuidString) still has a live owner; refusing to recover")
        case .error(let code):
            throw FloeLinuxHostError.invalidStateLayout("cannot acquire lease: \(FloePOSIX.errorText(code))")
        }
        defer { lease.release() }
        // The earlier status read happened before acquiring the lease. The
        // previous owner may have settled or changed the journal meanwhile.
        let currentJournal = try FloeLinuxJournal.load(path: layout.journalPath)
        guard let currentTail = currentJournal.last,
              currentTail.run.runID == runID,
              currentTail.run.leaseID == leaseID,
              currentTail.run.epoch == epoch,
              !currentTail.phase.isTerminal else {
            throw FloeLinuxHostError.cancelRejected("run changed or settled before recovery acquired the lease")
        }
        var possibleOutputs: Set<String> = []
        for entry in currentJournal where entry.run.runID == runID
            && (entry.phase == .outputRequested || entry.phase == .outputCommitted) {
            guard let relative = try? FloeLinuxOutputCommit.validateRelativePath(entry.note) else {
                throw FloeLinuxHostError.journalCorrupt("invalid recorded output path for stale run")
            }
            possibleOutputs.insert(relative)
        }
        // This host permits one requested workspace output per run. Unknown
        // historical shapes require explicit inspection, not silent loss.
        guard possibleOutputs.count <= 1 else {
            throw FloeLinuxHostError.journalCorrupt("multiple output paths require manual reconciliation")
        }
        let uncertainOutput = possibleOutputs.first
        let sink = FloeLinuxJournalSink(path: layout.journalPath)
        let note = "recovered-stale: \(reason)"
        let started = currentJournal.first { $0.run.runID == runID && $0.phase == .runStarted }?.recordedAt ?? currentTail.recordedAt
        let finished = Date()
        let artifacts = layout.runArtifactsPath(runID: runID)
        try FileManager.default.createDirectory(atPath: artifacts, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let envelope = FloeLinuxRunResultEnvelope(
            run: currentTail.run, conclusion: .failed, startedAt: started, finishedAt: finished,
            durationMs: max(0, Int64(finished.timeIntervalSince(started) * 1000)),
            workloadResultJSON: nil, outputs: [], errorDetail: note,
            uncertainOutputRelativePath: uncertainOutput,
            recoveryEffectsUnknown: true
        )
        let artifactsFD = try FloeLinuxOutputCommit.pinDirectoryFD(artifacts)
        defer { _ = close(artifactsFD) }
        // Never overwrite an earlier result. An existing file may represent
        // a crash between its commit and the terminal journal append.
        let envelopeData = try makeEncoder().encode(envelope)
        _ = try FloeLinuxOutputCommit.commit(data: envelopeData,
                                            pinnedDirectoryFD: artifactsFD,
                                            relativePath: "result.json",
                                            workspaceAbsolutePath: artifacts)
        try sink.append(.runFailed, run: currentTail.run, note: note,
                        payload: ["resultSHA256": FloeDigest.sha256Hex(envelopeData)])
        let finalJournal = try FloeLinuxJournal.load(path: layout.journalPath)
        return FloeLinuxRunReceipt(
            run: currentTail.run,
            conclusion: .failed,
            startedAt: started,
            finishedAt: finished,
            journalRecords: finalJournal.count,
            resultPath: layout.runArtifactsPath(runID: runID) + "/result.json",
            committedOutputs: [],
            errorDetail: note,
            uncertainOutputRelativePath: uncertainOutput,
            recoveryEffectsUnknown: true
        )
    }

    // MARK: - results

    public func results(runID: UUID) async throws -> FloeLinuxResultsReport {
        let journal = try FloeLinuxJournal.load(path: layout.journalPath)
        var runRef: FloeLinuxRunRef?
        var terminal: FloeLinuxJournalEntry?
        for entry in journal where entry.run.runID == runID {
            runRef = entry.run
            if entry.phase.isTerminal { terminal = entry }
        }
        guard let runRef else {
            throw FloeLinuxHostError.runNotFound("run \(runID.uuidString)")
        }
        guard let terminal else {
            throw FloeLinuxHostError.runNotFound("run \(runID.uuidString) has not settled")
        }
        let artifacts = layout.runArtifactsPath(runID: runID)
        let resultPath = "\(artifacts)/result.json"
        guard let data = FileManager.default.contents(atPath: resultPath) else {
            throw FloeLinuxHostError.runNotFound("result.json missing for run \(runID.uuidString)")
        }
        let digest = FloeDigest.sha256Hex(data)
        guard terminal.payload["resultSHA256"] == digest else {
            throw FloeLinuxHostError.journalCorrupt("result digest missing or mismatched for run \(runID.uuidString)")
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let envelope = try decoder.decode(FloeLinuxRunResultEnvelope.self, from: data)
        let phaseMatches: Bool
        switch (terminal.phase, envelope.conclusion) {
        case (.runCompleted, .completed), (.runFailed, .failed), (.runCancelled, .cancelled):
            phaseMatches = true
        default:
            phaseMatches = false
        }
        guard envelope.schema == FloeLinuxRunResultEnvelope.currentSchema,
              envelope.run == runRef, phaseMatches else {
            throw FloeLinuxHostError.journalCorrupt("result identity, schema or outcome mismatched for run \(runID.uuidString)")
        }
        var artifactPaths: [String] = []
        if let names = try? FileManager.default.contentsOfDirectory(atPath: artifacts) {
            artifactPaths = names.sorted().map { "\(artifacts)/\($0)" }
        }
        return FloeLinuxResultsReport(
            runRef: runRef,
            envelope: envelope,
            envelopeSHA256: digest,
            artifactPaths: artifactPaths
        )
    }
}

extension FloeLinuxTaskHost {
    /// Only the two fixed capture files of a settled shell run. Successful
    /// commands bind these bytes to the digest in the verified result.
    public func commandOutput(runID: UUID, stderr: Bool) async throws -> Data {
        let report = try await results(runID: runID)
        guard report.runRef.workload == "exec" else { throw FloeLinuxHostError.usage("expected a command run") }
        let parent = try FloeLinuxOutputCommit.pinDirectoryFD(layout.runsDirectoryPath)
        defer { close(parent) }
        let dir = openat(parent, runID.uuidString, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dir >= 0 else { throw FloeLinuxHostError.runNotFound("missing run directory") }
        defer { close(dir) }
        let fd = openat(dir, stderr ? "stderr" : "stdout", O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else { throw FloeLinuxHostError.runNotFound("missing command output") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard let info = FloePOSIX.fstatFD(fd), info.isRegularFile, info.nlink == 1,
              info.uid == FloePOSIX.effectiveUID, info.size <= 16 * 1024 * 1024 else {
            throw FloeLinuxHostError.invalidStateLayout("invalid command capture")
        }
        let data = try file.read(upToCount: Int(info.size) + 1) ?? Data()
        guard data.count == info.size else { throw FloeLinuxHostError.journalCorrupt("capture changed") }
        if report.envelope.conclusion == .completed {
            let body = Data((report.envelope.workloadResultJSON ?? "").utf8)
            let capture = try JSONDecoder().decode(FloeLinuxShellWorkloadResult.self, from: body)
            guard FloeDigest.sha256Hex(data) == (stderr ? capture.stderrSHA256 : capture.stdoutSHA256) else {
                throw FloeLinuxHostError.journalCorrupt("capture digest mismatch")
            }
        }
        return data
    }
}
