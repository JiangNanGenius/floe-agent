// FloeExecution — Model-facing Linux guest lifecycle tools' service layer.
//
// Explicit, truthful start/status/stop/soft-restart/hard-restart control for
// the ARM64 Linux guest owned by one Floe environment. The agent tools in
// Tools/LinuxLifecycleTools.swift call `LinuxGuestLifecycleManager`; the
// manager owns the safe ordering around an injected `LinuxGuestControlling`
// backend and never lets a request claim a shape the runtime did not grant.
//
// Honesty invariants encoded here:
//
//  * A parameterless start restores the last successful shape, or uses
//    one vCPU and 256 MiB for a new environment.
//    Explicit vcpus/memory are resolved through the typed ladder UNDER THE
//    RELEASE GATE; a count outside the qualified ladder throws
//    `capabilityUnsupported` with the real reason — it is never clamped onto
//    one hart and reported as what the caller chose. A second hart is still
//    granted only when the verified image proves SMP (the registry/pool image
//    gate), so an explicit 2-core request on an UP image is refused, not
//    silently single.
//  * An already-running guest is REUSED. An explicit shape that contradicts
//    the running guest's granted core count is refused (or asks for a restart);
//    the running VM is never silently reset.
//  * Hard restart stops the ACTUAL guest instance and verifies it left before
//    a new guest is started; it never deletes the environment and never
//    pretends a guest-shell command rebooted the host. The whole stop → start
//    transaction holds the shared service's existing per-environment
//    lifecycle ownership, so a direct start/execute/terminal/shape change is
//    refused instead of slipping into the window between the old instance
//    leaving and the replacement booting.
//  * Soft restart exists only when the guest supplies a real ordered
//    flush+durable restart performer. Without one it answers an explicit
//    capability error, never a false success.
//  * Every receipt distinguishes requested vs actual vCPU/RAM and says whether
//    the guest was reused.
//
// This layer does not own approval policy: the tool's risk labels feed the
// existing approval/risk system. It does own the safe lifecycle ordering,
// including the refusal to disrupt an open interactive terminal.

import Foundation
import FloeCore
import FloeTools

/// Typed start/restart configuration. Absent fields mean "no explicit choice":
/// reuse the running or last successful shape; new environments use one vCPU/256 MiB.
public struct LinuxGuestLifecycleConfig: Sendable, Equatable, Codable {
    /// Explicit online vCPU count (1...4). nil preserves the shared selection.
    public var vcpus: Int?
    /// Explicit guest RAM in MiB. nil preserves the environment selection.
    public var memoryMB: Int?
    /// Optional for backward-compatible saved preferences; nil means 1 GiB.
    public var gpuMemoryMB: Int?
    /// Optional video backend preference: true allows proven native software
    /// formats when hardware is not proven; nil keeps the resident auto policy.
    public var videoNativeSoftware: Bool?
    public var resolvedGPUMemoryMB: Int { gpuMemoryMB ?? 1024 }
    public var resolvedVideoNativeSoftware: Bool { videoNativeSoftware ?? true }

    public init(vcpus: Int? = nil, memoryMB: Int? = nil, gpuMemoryMB: Int? = nil,
                videoNativeSoftware: Bool? = nil) {
        self.vcpus = vcpus
        self.memoryMB = memoryMB
        self.gpuMemoryMB = gpuMemoryMB
        self.videoNativeSoftware = videoNativeSoftware
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        // Video native-software policy is a live preference, not a machine
        // shape: it changes a running machine through the engine policy API
        // and never requires a restart. Do not make a project open fail just
        // because the saved preference differs from the current shape.
        lhs.vcpus == rhs.vcpus && lhs.memoryMB == rhs.memoryMB
            && lhs.resolvedGPUMemoryMB == rhs.resolvedGPUMemoryMB
    }

    func updating(vcpus: Int? = nil, memoryMB: Int? = nil, gpuMemoryMB: Int? = nil,
                  videoNativeSoftware: Bool? = nil) -> Self {
        .init(vcpus: vcpus ?? self.vcpus, memoryMB: memoryMB ?? self.memoryMB,
              gpuMemoryMB: gpuMemoryMB ?? self.gpuMemoryMB,
              videoNativeSoftware: videoNativeSoftware ?? self.videoNativeSoftware)
    }

    /// Stored with the environment, outside the App bundle and writable guest
    /// disk. Only a successfully booted shape is recorded.
    static func load(from directory: URL?) -> Self? {
        guard let directory,
              let data = try? Data(contentsOf: directory.appendingPathComponent("guest-launch-shape.json")),
              let value = try? JSONDecoder().decode(Self.self, from: data),
              let cores = value.vcpus, (1...4).contains(cores),
              let memory = value.memoryMB, [256, 512, 768, 1024, 1536, 2048].contains(memory),
              [256, 512, 768, 1024, 1536, 2048].contains(value.resolvedGPUMemoryMB)
        else { return nil }
        return value
    }

    func save(to directory: URL) throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: directory.appendingPathComponent("guest-launch-shape.json"), options: .atomic)
    }
}

public enum LinuxGuestLifecyclePhase: String, Sendable, Codable, Equatable {
    case running
    case stopped
}

/// Read-only reconciliation facts for one environment, used by the
/// unknown-outcome bridge: an interrupted start-class dispatch may only be
/// retried automatically when the environment is provably quiet (stopped, no
/// registered instance, engine not running, not quarantined, no lifecycle
/// operation in flight, and the probe reads were a single consistent
/// generation) and the saved shape matches the retried request.
public struct LinuxGuestStoppedReconciliation: Sendable, Equatable {
    public var phase: LinuxGuestLifecyclePhase
    /// The persisted last-successful shape, when one exists.
    public var savedConfig: LinuxGuestLifecycleConfig?
    /// Generation of the currently registered instance, if any.
    public var launchGeneration: UInt64?
    public var quarantined: Bool
    public var instanceRegistered: Bool
    public var engineRunning: Bool
    /// A serialized lifecycle operation (start, stop, restart, repair) owned
    /// this environment at any point during the probe. A starting/restarting/
    /// stopping guest can transiently report NO instance and NO engine signal,
    /// so such a window can never be read as "quietly stopped".
    public var operationActive: Bool
    /// False when the environment changed generations while the probe was
    /// reading (a lifecycle operation began and/or finished between the pre-
    /// and post-read gates, or the registered instance generation rotated).
    /// The individual facts then belong to different generations and the
    /// snapshot must not be used as evidence of a settled stop.
    public var probeConsistent: Bool

    /// True only when every activity signal says the earlier attempt settled.
    /// Missing probes (no instance, engine signal absent) are never treated
    /// as stop evidence while an operation is active or the reads straddled a
    /// generation change.
    public var isQuietlyStopped: Bool {
        phase == .stopped
            && !instanceRegistered
            && !engineRunning
            && !quarantined
            && !operationActive
            && probeConsistent
    }

    public init(
        phase: LinuxGuestLifecyclePhase,
        savedConfig: LinuxGuestLifecycleConfig?,
        launchGeneration: UInt64?,
        quarantined: Bool,
        instanceRegistered: Bool,
        engineRunning: Bool,
        operationActive: Bool = false,
        probeConsistent: Bool = true
    ) {
        self.phase = phase
        self.savedConfig = savedConfig
        self.launchGeneration = launchGeneration
        self.quarantined = quarantined
        self.instanceRegistered = instanceRegistered
        self.engineRunning = engineRunning
        self.operationActive = operationActive
        self.probeConsistent = probeConsistent
    }
}

/// Truthful result of one lifecycle operation. Requested fields echo the
/// caller's typed choice (nil when none); actual fields are read back from the
/// runtime's own session table after the operation, never assumed from the
/// request.
public struct LinuxGuestLifecycleReceipt: Sendable, Equatable, Codable {
    public var phase: LinuxGuestLifecyclePhase
    public var environmentID: String
    public var requestedVCPUs: Int?
    public var requestedMemoryMB: Int?
    /// Cores the runtime actually granted (0 when stopped).
    public var actualVCPUs: Int
    public var actualMemoryMB: Int
    /// True when an already-running guest was reused untouched.
    public var reused: Bool
    public var imageID: String?
    /// Per-launch generation of the instance that served the call, when the
    /// runtime reports one; a hard restart rotates it.
    public var launchGeneration: Int?
    /// Managed services stopped as part of this operation.
    public var servicesStopped: Int
    /// Stable id of the soft-restart operation that produced this receipt,
    /// when the receipt came from the ordered soft-restart path (the durable
    /// operation record carries the full stage evidence).
    public var operationID: String?
    /// Image/kernel capability summary (dual-core qualified for testing on a
    /// verified SMP image; no speedup claimed).
    public var capability: String
    public var detail: String
    public var startupFailure: LinuxGuestStartupFailure?

    public init(
        phase: LinuxGuestLifecyclePhase,
        environmentID: String,
        requestedVCPUs: Int? = nil,
        requestedMemoryMB: Int? = nil,
        actualVCPUs: Int,
        actualMemoryMB: Int,
        reused: Bool,
        imageID: String? = nil,
        launchGeneration: Int? = nil,
        servicesStopped: Int = 0,
        operationID: String? = nil,
        capability: String,
        detail: String,
        startupFailure: LinuxGuestStartupFailure? = nil
    ) {
        self.phase = phase
        self.environmentID = environmentID
        self.requestedVCPUs = requestedVCPUs
        self.requestedMemoryMB = requestedMemoryMB
        self.actualVCPUs = actualVCPUs
        self.actualMemoryMB = actualMemoryMB
        self.reused = reused
        self.imageID = imageID
        self.launchGeneration = launchGeneration
        self.servicesStopped = servicesStopped
        self.operationID = operationID
        self.capability = capability
        self.detail = detail
        self.startupFailure = startupFailure
    }
}

/// Typed failures for the lifecycle manager. Every case refuses the operation
/// WITHOUT deleting or resetting the environment.
public enum LinuxGuestLifecycleError: Error, LocalizedError, Sendable, Equatable {
    /// Another lifecycle operation on this environment is in flight. The
    /// manager serializes per environment; the late caller is refused.
    case busy(environmentID: String)
    /// The backend does not own this id as a Linux guest.
    case notOwned(environmentID: String)
    /// The requested shape cannot be delivered by THIS release/image with the
    /// real reason (e.g. dual harts stay unqualified), or the guest has no
    /// soft-restart agent. Nothing boots at another shape.
    case capabilityUnsupported(environmentID: String, requestedVCPUs: Int, reason: String)
    /// A lifecycle configuration value is not expressible on the guest ladder
    /// (e.g. vcpus 0/3, or a memory size between ladder steps). Rejected
    /// SERVER-SIDE — schema enums are convenience, not the authority — and
    /// never silently rounded onto another shape.
    case invalidConfiguration(environmentID: String, detail: String)
    /// A guest is already running at a different granted core count. A running
    /// VM is fixed at create time; stop it (or hard-restart it) to change it.
    case runningShapeMismatch(environmentID: String, requestedVCPUs: Int, runningVCPUs: Int)
    /// A guest is already running at a different granted RAM tier. Like the
    /// core count, guest RAM is allocated once at create time and is never
    /// silently reshaped; stop or hard-restart it to change the tier.
    case runningMemoryMismatch(environmentID: String, requestedMB: Int, runningMB: Int)
    /// A guest is known to be running but its granted count could not be read,
    /// so the explicit request cannot be compared. Fails closed.
    case runningShapeUnknown(environmentID: String, requestedVCPUs: Int)
    /// An interactive terminal is open on the guest, so a stop/restart that
    /// would kill a human session is refused; close the terminal first.
    case activeInteractiveTerminal(environmentID: String, terminalCount: Int)
    /// The actual guest instance did not stop inside the budget. The guest is
    /// treated as quarantined (its disk is not reused by a new start) until a
    /// later stop succeeds.
    case stopFailedQuarantined(environmentID: String, detail: String)
    /// A soft restart requires a running guest (the ordered flush+poweroff
    /// executes inside it). Nothing was started or stopped.
    case guestNotRunning(environmentID: String)
    /// One ordered soft-restart stage failed with a KNOWN outcome: the
    /// environment is left recoverable (the guest is running or captured) and
    /// the durable record is settled failed. Never reported for the
    /// post-submission unknown boundary (see `softRestartOutcomeUnknown`).
    case softRestartStageFailed(environmentID: String, stage: String, detail: String)
    /// The poweroff request was submitted but its effect could not be
    /// confirmed: the outcome is UNKNOWN, the durable record stays pending
    /// and a blind repeat is blocked until a query against current state
    /// converges it. No force reset was attempted.
    case softRestartOutcomeUnknown(environmentID: String, operationID: String, detail: String)
    /// A committed soft restart exists for the same durable operation key,
    /// but the trusted owner or the canonical payload does not match this
    /// call: refused instead of returning a receipt that belongs to a
    /// different caller or request. Nothing was rebooted.
    case softRestartIdempotencyConflict(environmentID: String, operationKey: String, detail: String)
    /// The durable operation record or a committed idempotency receipt could
    /// not be read or written. Fails closed: no state is inferred from the
    /// failure and no retry is claimed safe; the outcome stays unresolved
    /// until the record is readable again.
    case softRestartPersistenceFailed(environmentID: String, detail: String)

    public var errorDescription: String? {
        switch self {
        case .busy(let id):
            return "another Linux lifecycle operation is in progress for environment \(id); retry once it finishes"
        case .notOwned(let id):
            return "environment \(id) is not owned as a Linux guest by this backend"
        case .capabilityUnsupported(let id, let requested, let reason):
            return "environment \(id): the requested \(requested)-core shape is not available: \(reason)"
        case .invalidConfiguration(let id, let detail):
            return "environment \(id): invalid lifecycle configuration: \(detail)"
        case .runningShapeMismatch(let id, let requested, let running):
            return "environment \(id) already runs a \(running)-core guest; the requested \(requested) core(s) were refused and the guest was not reset (stop or hard-restart it to change shape)"
        case .runningMemoryMismatch(let id, let requested, let running):
            return "environment \(id) already runs a guest with \(running) MiB RAM; the requested \(requested) MiB were refused and the guest was not reshaped (guest RAM is fixed at create time; stop or hard-restart it to change the tier)"
        case .runningShapeUnknown(let id, let requested):
            return "environment \(id) has a running guest whose granted core count could not be read; the explicit \(requested)-core request was refused instead of assuming a match"
        case .activeInteractiveTerminal(let id, let count):
            return "environment \(id) has \(count) interactive terminal(s) open; close them before stopping or restarting the guest"
        case .stopFailedQuarantined(let id, let detail):
            return "the guest for environment \(id) did not stop: \(detail); the disk stays quarantined until a later stop succeeds"
        case .guestNotRunning(let id):
            return "environment \(id) has no running guest; a soft restart executes an ordered flush+poweroff inside the running guest, so start it first"
        case .softRestartStageFailed(let id, let stage, let detail):
            return "environment \(id): the ordered soft-restart stage '\(stage)' failed with a known outcome: \(detail)"
        case .softRestartOutcomeUnknown(let id, let operationID, let detail):
            return "environment \(id): the soft-restart outcome is unknown (operation \(operationID)): \(detail)"
        case .softRestartIdempotencyConflict(let id, let operationKey, let detail):
            return "environment \(id): a committed soft restart already exists for operation key \(operationKey) and this call does not match it: \(detail); nothing was rebooted"
        case .softRestartPersistenceFailed(let id, let detail):
            return "environment \(id): the durable soft-restart record failed and no state was inferred: \(detail)"
        }
    }
}

/// Real guest soft-restart seam: an ordered in-guest flush + durable restart
/// with a verified new-boot reconnect, executed under the caller's shared
/// lifecycle transaction with the caller's cancellation token. The request
/// carries the trusted environment/task/run/call identity and the runtime
/// truth captured before any guest action; see
/// `LinuxGuestSoftRestartOrchestrator` for the default implementation. The
/// manager reports soft restart unsupported only when no performer is
/// injected; a performer itself refuses honestly per stage.
public typealias LinuxGuestSoftRestartPerformer = @Sendable (
    _ request: LinuxGuestSoftRestartRequest
) async throws -> LinuxGuestLifecycleReceipt

/// Outcome of a VERIFIED environment-disk repair: the preserved bytes were
/// proven (provenance + content) and captured into the environment delta, and
/// the durable repair exclusion lifted. Nothing was deleted.
public struct LinuxGuestRepairReceipt: Sendable, Equatable {
    public var environmentID: String
    public var resolution: String
    public var preservedPath: String?
    public var restoredGeneration: UInt64?
    public var diskDigestSHA512: String?
    public var detail: String

    public init(
        environmentID: String,
        resolution: String,
        preservedPath: String? = nil,
        restoredGeneration: UInt64? = nil,
        diskDigestSHA512: String? = nil,
        detail: String
    ) {
        self.environmentID = environmentID
        self.resolution = resolution
        self.preservedPath = preservedPath
        self.restoredGeneration = restoredGeneration
        self.diskDigestSHA512 = diskDigestSHA512
        self.detail = detail
    }
}

/// The service consumed by the lifecycle tools.
public protocol LinuxGuestLifecycleControlling: Sendable {
    func status(environmentID: String) async throws -> LinuxGuestLifecycleReceipt
    func start(
        environmentID: String,
        config: LinuxGuestLifecycleConfig,
        ownerTaskID: String?,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLifecycleReceipt
    func stop(
        environmentID: String,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLifecycleReceipt
    func softRestart(
        environmentID: String,
        config: LinuxGuestLifecycleConfig?,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLifecycleReceipt
    /// Soft restart with the trusted task/run/call identity the ordered path
    /// persists into the durable operation record. Conformers that predate
    /// the identity get the forwarding default; the production manager
    /// implements the full ordered transaction path.
    func softRestart(
        environmentID: String,
        config: LinuxGuestLifecycleConfig?,
        ownerTaskID: String?,
        operationKey: String?,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLifecycleReceipt
    func hardRestart(
        environmentID: String,
        config: LinuxGuestLifecycleConfig?,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLifecycleReceipt
    /// VERIFIED repair of this environment's durable guest disk after a stop
    /// whose delta capture failed: the preserved bytes are proven and captured
    /// into the environment delta, the repair exclusion lifts, and nothing is
    /// deleted. Refused while a guest instance or lifecycle operation owns the
    /// environment. A backend without a repair substrate refuses honestly.
    func repair(
        environmentID: String,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestRepairReceipt
}

public extension LinuxGuestLifecycleControlling {
    /// Default: a controller without a verified repair substrate refuses
    /// honestly instead of pretending. The production lifecycle manager
    /// overrides this with the serialized, verified repair path.
    func repair(
        environmentID: String,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestRepairReceipt {
        throw LinuxGuestLifecycleError.capabilityUnsupported(
            environmentID: environmentID,
            requestedVCPUs: 1,
            reason: "this build does not support verified environment disk repair"
        )
    }

    /// Default: a soft restart with task/run/call identity forwards to the
    /// identity-less requirement for pre-existing conformers. The production
    /// lifecycle manager overrides this with the full ordered transaction
    /// path.
    func softRestart(
        environmentID: String,
        config: LinuxGuestLifecycleConfig?,
        ownerTaskID: String?,
        operationKey: String?,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLifecycleReceipt {
        try await softRestart(
            environmentID: environmentID,
            config: config,
            cancellation: cancellation
        )
    }
}

/// Serializes safe lifecycle operations around one injected guest controller.
public actor LinuxGuestLifecycleManager: LinuxGuestLifecycleControlling {
    private struct Snapshot: Equatable {
        var running: Bool
        var vcpus: Int
        var ramMB: Int
        var launchGeneration: UInt64?
    }

    /// Capability summary carried by every receipt of this release.
    public static let capabilitySummary =
        "shared ARM64 Linux supports 1–4 online CPUs when the verified image provides CPU hotplug; omitted resources preserve the shared configuration; CPU-only changes do not restart Linux; RAM changes require a stopped runtime; project ownership and stop guards remain enforced; no workload speedup is promised"

    /// The engine's worker default for a start that requests no RAM
    /// (`LinuxGuestLimits.defaultRAMMB`, 256 MiB). Kept in parity so a
    /// parameterless lifecycle cold start boots exactly what a parameterless
    /// `exec.shell` boots.
    public static let defaultMemoryMB = GuestMemoryMiB.m256.mb

    private let controller: any LinuxGuestControlling
    private let releasePolicy: GuestReleaseShapePolicy
    private let softRestartPerformer: LinuxGuestSoftRestartPerformer?
    private let softRestartReplay: (@Sendable (LinuxGuestSoftRestartRequest) async throws -> LinuxGuestLifecycleReceipt?)?

    /// Optional image preparation, matching the shell's prepare-and-retry
    /// path: when a start hits an unqualified/missing image, this prepares
    /// (downloads/verifies) the pinned image once and the start is retried.
    /// nil leaves the engine's honest imageNotQualified failure surfaced.
    private let prepareImage: (@Sendable (String, CancellationToken?) async throws -> Void)?
    /// How long a stop/restart waits for the runtime to report the guest gone
    /// before treating it as quarantined. Tests shorten it; production keeps
    /// the default.
    private let stopVerificationTimeout: TimeInterval
    /// Environment ids with an operation in flight; guards even across actor
    /// reentrancy at awaited boundaries.
    private var busyEnvironments = Set<String>()
    private var sharedStarts: [String: (id: UUID, config: LinuxGuestLifecycleConfig, task: Task<LinuxGuestLifecycleReceipt, Error>)] = [:]
    /// Monotonic per-environment operation epoch. Every serialized lifecycle
    /// operation bumps it on begin AND on end. A read-only reconciliation
    /// probe stamps it before its awaited controller reads and re-checks it
    /// afterwards: an operation that began OR finished while the probe was
    /// reading changes the epoch, which invalidates the snapshot even when
    /// the instance was absent both before and after (a start/restart/stop
    /// that fully elapsed during the probe must not be read as "quiet").
    private var operationEpoch: [String: UInt64] = [:]
    /// Internal deterministic interleaving point (never set by the app): a
    /// reconciliation probe awaits it BETWEEN its pre- and post-read gates, so
    /// cross-concurrency tests can land a start/restart/stop exactly inside
    /// the probe window and prove the epoch/generation guard rejects the
    /// resulting mixed-generation snapshot.
    private var reconciliationProbeBarrier: (@Sendable () async -> Void)?

    /// Installs (or clears, with nil) the internal reconciliation-probe
    /// barrier used by the cross-concurrency tests. Never called by app code.
    func setReconciliationProbeBarrier(_ barrier: (@Sendable () async -> Void)?) {
        reconciliationProbeBarrier = barrier
    }
    /// Internal deterministic interleaving point (never set by the app): a
    /// hard restart awaits it after the old instance is confirmed stopped and
    /// before the replacement start, so cross-concurrency tests can land a
    /// direct start/execute/terminal exactly inside the exposed window.
    private var restartWindowBarrier: (@Sendable () async -> Void)?

    /// Installs (or clears, with nil) the internal restart-window barrier used
    /// by the cross-concurrency tests. Never called by app code.
    func setRestartWindowBarrier(_ barrier: (@Sendable () async -> Void)?) {
        restartWindowBarrier = barrier
    }

    public init(
        controller: any LinuxGuestControlling,
        releasePolicy: GuestReleaseShapePolicy = .production,
        softRestartPerformer: LinuxGuestSoftRestartPerformer? = nil,
        softRestartReplay: (@Sendable (LinuxGuestSoftRestartRequest) async throws -> LinuxGuestLifecycleReceipt?)? = nil,
        prepareImage: (@Sendable (String, CancellationToken?) async throws -> Void)? = nil,
        stopVerificationTimeout: TimeInterval = 10
    ) {
        self.controller = controller
        self.releasePolicy = releasePolicy
        self.softRestartPerformer = softRestartPerformer
        self.softRestartReplay = softRestartReplay
        self.prepareImage = prepareImage
        self.stopVerificationTimeout = max(0.05, stopVerificationTimeout)
    }

    // MARK: serialization

    private func beginOperation(_ environmentID: String) throws {
        guard !busyEnvironments.contains(environmentID) else {
            throw LinuxGuestLifecycleError.busy(environmentID: environmentID)
        }
        busyEnvironments.insert(environmentID)
        operationEpoch[environmentID] = (operationEpoch[environmentID] ?? 0) &+ 1
    }

    private func endOperation(_ environmentID: String) {
        busyEnvironments.remove(environmentID)
        operationEpoch[environmentID] = (operationEpoch[environmentID] ?? 0) &+ 1
    }

    private static func throwIfCancelled(_ token: CancellationToken?) throws {
        if let token, token.isCancelled { throw FloeError.cancelled }
    }

    // MARK: probes

    /// The runtime's own session truth for one environment, or nil when no
    /// guest instance is registered (stopped or unknown).
    private func snapshot(_ environmentID: String) async -> Snapshot? {
        let states = await controller.runtimeStates()
        guard let state = states.first(where: { $0.environmentID == environmentID }) else {
            return nil
        }
        return Snapshot(
            running: state.running,
            vcpus: state.vcpus,
            ramMB: state.ramMB,
            launchGeneration: state.identity.launchGeneration
        )
    }

    /// Ownership/activity facts for one environment from the controller.
    private func activity(_ environmentID: String) async -> LinuxGuestActivityDetail? {
        await controller.guestActivityDetails()
            .first(where: { $0.environmentID == environmentID })
    }

    /// Bounded, state-driven wait for the runtime to drop the instance. The
    /// deadline is only a safety bound; the runtime truth decides.
    private func waitUntilStopped(_ environmentID: String) async -> Bool {
        let deadline = Date().addingTimeInterval(stopVerificationTimeout)
        while Date() < deadline {
            let state = await snapshot(environmentID)
            if state == nil || state?.running == false {
                let running = await controller.guestIsRunning(environmentID: environmentID)
                if !running { return true }
            }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        return await controller.guestIsRunning(environmentID: environmentID) == false
    }

    /// Validates a lifecycle config SERVER-SIDE against the expressible guest
    /// ladder. The tool schema's enums are convenience only: an out-of-ladder
    /// value is rejected here instead of being silently rounded onto another
    /// shape (e.g. 600 MiB must not become 768 MiB).
    private func validate(
        _ config: LinuxGuestLifecycleConfig,
        environmentID: String
    ) throws {
        if let vcpus = config.vcpus {
            let expressible = GuestVCPUCount.allCases.map(\.rawValue)
            guard expressible.contains(vcpus) else {
                throw LinuxGuestLifecycleError.invalidConfiguration(
                    environmentID: environmentID,
                    detail: "vcpus must be one of \(expressible.map(String.init).joined(separator: "/")); got \(vcpus), which is not a guest shape"
                )
            }
        }
        if let memoryMB = config.memoryMB {
            guard GuestMemoryMiB(exactMB: memoryMB) != nil else {
                throw LinuxGuestLifecycleError.invalidConfiguration(
                    environmentID: environmentID,
                    detail: "memoryMB must be exactly one of the guest RAM ladder steps \(GuestMemoryMiB.allCases.sorted().map { String($0.mb) }.joined(separator: "/")); got \(memoryMB) — sizes are never rounded"
                )
            }
        }
    }

    /// Resolves a lifecycle config into the typed request UNDER THE RELEASE
    /// GATE: never clamped, never silently downgraded.
    private func resolvedRequest(
        _ config: LinuxGuestLifecycleConfig,
        environmentID: String
    ) throws -> GuestResourceRequest {
        try validate(config, environmentID: environmentID)
        do {
            return try GuestResourceRequest.resolved(
                requestedVCPUs: config.vcpus,
                // Match the engine worker default rather than the ladder's
                // 512 MiB fallback, so a parameterless lifecycle cold start
                // and a parameterless exec.shell boot the same shape.
                requestedMB: config.memoryMB ?? Self.defaultMemoryMB,
                origin: .userSpecified,
                releasePolicy: releasePolicy
            )
        } catch let error as GuestReleaseShapeError {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: config.vcpus ?? 1,
                reason: error.localizedDescription
            )
        }
    }

    /// Merges an optional restart config with the RUNNING guest's granted
    /// shape: an unspecified dimension is PRESERVED from the running guest
    /// (a restart must not silently reset an explicitly configured VM), and
    /// only a restart with nothing running falls back to the cold-start
    /// default. An explicit dimension is kept as the caller asked.
    static func mergedConfig(
        _ config: LinuxGuestLifecycleConfig?,
        current: (vcpus: Int, ramMB: Int)?
    ) -> LinuxGuestLifecycleConfig {
        guard let config else {
            guard let current else { return LinuxGuestLifecycleConfig() }
            return LinuxGuestLifecycleConfig(vcpus: current.vcpus, memoryMB: current.ramMB)
        }
        var merged = config
        if merged.vcpus == nil { merged.vcpus = current?.vcpus }
        if merged.memoryMB == nil { merged.memoryMB = current?.ramMB }
        return merged
    }

    /// Starts the guest, applying the same image preparation + single retry
    /// the shell path uses when the only failure is a missing/unqualified
    /// image. Every other error propagates unchanged. When a shared lifecycle
    /// transaction is supplied, the replacement start runs under it (the
    /// transaction owns the environment's lifecycle lock, so a direct start
    /// cannot slip in).
    private func startWithPreparation(
        environmentID: String,
        ownerTaskID: String?,
        shape: GuestResourceRequest,
        cancellation: CancellationToken?,
        transaction: LinuxGuestLifecycleTransaction? = nil
    ) async throws -> Bool {
        do {
            return try await startGuest(
                environmentID: environmentID,
                ownerTaskID: ownerTaskID,
                shape: shape,
                transaction: transaction
            )
        } catch let error as LinuxGuestError {
            guard case .imageNotQualified = error, let prepareImage else { throw error }
            try await prepareImage(environmentID, cancellation)
            return try await startGuest(
                environmentID: environmentID,
                ownerTaskID: ownerTaskID,
                shape: shape,
                transaction: transaction
            )
        }
    }

    /// One explicit-shape start through the transaction-aware controller seam.
    private func startGuest(
        environmentID: String,
        ownerTaskID: String?,
        shape: GuestResourceRequest,
        transaction: LinuxGuestLifecycleTransaction?
    ) async throws -> Bool {
        if let transaction {
            return try await controller.startForLifecycleTransaction(
                transaction, taskID: ownerTaskID, shape: shape
            )
        }
        return try await controller.startGuest(
            environmentID: environmentID, taskID: ownerTaskID, shape: shape
        )
    }

    /// Refuses to call a start/restart successful when the runtime granted a
    /// different vCPU/RAM than the resolved request: an external request that
    /// preempted the restart (or a downgrade the manager did not authorize)
    /// must surface as an honest failure instead of a receipt whose requested
    /// and actual fields disagree.
    private func verifyGrantedShape(
        _ actual: Snapshot,
        request: GuestResourceRequest,
        environmentID: String
    ) throws {
        let requestedVCPUs = request.vcpus.count
        if actual.vcpus != requestedVCPUs {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: requestedVCPUs,
                reason: "the guest runs with \(actual.vcpus) vCPU(s), not the requested \(requestedVCPUs); the replacement was not granted the requested shape"
            )
        }
        let requestedMB = request.memory.mb
        if actual.ramMB != requestedMB {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: requestedVCPUs,
                reason: "the guest has \(actual.ramMB) MiB RAM, not the requested \(requestedMB) MiB; the replacement was not granted the requested shape"
            )
        }
    }

    /// Begins the shared service's exclusive stop → start transaction for a
    /// hard restart. nil means the controller cannot hold the environment
    /// across the window (focused in-memory controllers): the manager then
    /// keeps its per-call ordering and still verifies the granted shape.
    private func beginSharedTransaction(
        _ environmentID: String
    ) async throws -> LinuxGuestLifecycleTransaction? {
        do {
            return try await controller.beginLifecycleTransaction(environmentID: environmentID)
        } catch let error as LinuxGuestError {
            switch error {
            case .notOwned:
                throw LinuxGuestLifecycleError.notOwned(environmentID: environmentID)
            case .guestBusy:
                throw LinuxGuestLifecycleError.busy(environmentID: environmentID)
            default:
                throw LinuxGuestLifecycleError.capabilityUnsupported(
                    environmentID: environmentID,
                    requestedVCPUs: 1,
                    reason: error.localizedDescription
                )
            }
        }
    }

    private func receipt(
        phase: LinuxGuestLifecyclePhase,
        environmentID: String,
        config: LinuxGuestLifecycleConfig?,
        snapshot: Snapshot?,
        reused: Bool,
        imageID: String?,
        servicesStopped: Int = 0,
        detail: String
    ) -> LinuxGuestLifecycleReceipt {
        LinuxGuestLifecycleReceipt(
            phase: phase,
            environmentID: environmentID,
            requestedVCPUs: config?.vcpus,
            requestedMemoryMB: config?.memoryMB,
            actualVCPUs: phase == .running ? (snapshot?.vcpus ?? 0) : 0,
            actualMemoryMB: snapshot?.ramMB ?? 0,
            reused: reused,
            imageID: imageID,
            launchGeneration: snapshot?.launchGeneration.flatMap { Int(exactly: $0) },
            servicesStopped: servicesStopped,
            capability: Self.capabilitySummary,
            detail: detail
        )
    }

    // MARK: status

    /// Read-only snapshot used to reconcile an interrupted lifecycle dispatch
    /// with authoritative current state: the environment is quiet (no
    /// registered instance, engine not running, not quarantined, no lifecycle
    /// operation in flight, and the reads are a single consistent generation)
    /// and the saved startup shape is known. Never starts, stops or mutates
    /// anything.
    ///
    /// The reads straddle several `await` boundaries. A start/restart/stop
    /// that begins AND finishes while those awaits are in flight can leave
    /// the environment transiently with no registered instance and no engine
    /// signal, which the raw probes would misread as "quietly stopped". The
    /// epoch gate stamps the operation epoch before the reads and re-checks
    /// it after; any begin/end in the window marks the snapshot
    /// `probeConsistent == false`, and the registered-instance generation is
    /// compared before/after as a second, controller-level guard. Missing
    /// probes are therefore never treated as stop evidence.
    public func reconciliationSnapshot(
        environmentID: String
    ) async -> LinuxGuestStoppedReconciliation {
        // Pre-read gate, synchronous within the actor: no hop (and therefore
        // no interleaving manager operation) between the busy flag and the
        // stamp. The registered generation here is the BEFORE authority that
        // the terminal read is compared against.
        let busyBefore = busyEnvironments.contains(environmentID)
            || sharedStarts[environmentID] != nil
        let epochBefore = operationEpoch[environmentID] ?? 0
        let generationBefore = await snapshot(environmentID)?.launchGeneration

        // Deterministic cross-concurrency interleave point (tests only).
        if let barrier = reconciliationProbeBarrier { await barrier() }

        // Mid-read facts that cannot settle the quiet question on their own.
        let activity = await activity(environmentID)
        let quarantined = activity?.quarantined ?? false
        // Controller's own activity view may also report a guest that is
        // starting but has no running vCPU yet.
        let starting = activity?.starting ?? false
        let saved = await controller.preferredGuestConfiguration(environmentID: environmentID)

        // TERMINAL authoritative facts, read AFTER every other await (the
        // saved-config read above can itself suspend while the controller
        // changes state). A start/stop that elapses during the earlier reads
        // is visible here as a generation/registration change relative to the
        // BEFORE read, and the reported facts use this terminal view.
        let terminalInstance = await snapshot(environmentID)
        let terminalEngineRunning = await controller.guestIsRunning(environmentID: environmentID)

        // Post-read gate: evaluated inside the actor before constructing the
        // snapshot. An epoch delta means a SERIALIZED operation began or ended
        // during the reads; a generation delta (nil↔value or rotated) means
        // the controller booted or removed an instance directly, even outside
        // the manager's busy set. Either invalidates the mixed-generation
        // snapshot.
        let busyAfter = busyEnvironments.contains(environmentID)
            || sharedStarts[environmentID] != nil
        let epochAfter = operationEpoch[environmentID] ?? 0
        let generationAfter = terminalInstance?.launchGeneration
        let probeConsistent =
            epochBefore == epochAfter
            && generationBefore == generationAfter
        let operationActive = busyBefore || busyAfter || starting

        let running = (terminalInstance?.running ?? false) || terminalEngineRunning
        return LinuxGuestStoppedReconciliation(
            phase: running ? .running : .stopped,
            savedConfig: saved,
            launchGeneration: terminalInstance?.launchGeneration,
            quarantined: quarantined,
            instanceRegistered: terminalInstance != nil,
            engineRunning: terminalEngineRunning,
            operationActive: operationActive,
            probeConsistent: probeConsistent
        )
    }

    public func status(environmentID: String) async throws -> LinuxGuestLifecycleReceipt {
        let current = await snapshot(environmentID)
        let status = await controller.guestStatus(environmentID: environmentID)
        if current?.running == true {
            return receipt(
                phase: .running,
                environmentID: environmentID,
                config: nil,
                snapshot: current,
                reused: true,
                imageID: status.imageID,
                detail: "guest is running; diskRecoveryRequired=\(status.diskRepairRequired.map(String.init) ?? "unknown")"
            )
        }
        // A controller without a runtime-state snapshot can still prove the
        // guest is up through its liveness probe; report running honestly and
        // say the granted shape is unavailable instead of claiming "stopped".
        if await controller.guestIsRunning(environmentID: environmentID) {
            return LinuxGuestLifecycleReceipt(
                phase: .running,
                environmentID: environmentID,
                actualVCPUs: 0,
                actualMemoryMB: status.ramMB ?? 0,
                reused: true,
                imageID: status.imageID,
                capability: Self.capabilitySummary,
                detail: "guest is running, but the runtime did not report a granted-shape snapshot"
            )
        }
        let saved = await controller.preferredGuestConfiguration(environmentID: environmentID)
        var detail = "guest is stopped; diskRecoveryRequired=\(status.diskRepairRequired.map(String.init) ?? "unknown")"
        if let cores = saved?.vcpus, let memory = saved?.memoryMB {
            detail += "; saved startup configuration: \(cores) vCPU, \(memory) MiB"
        }
        if let error = status.lastError { detail += "; last error: \(error)" }
        return LinuxGuestLifecycleReceipt(
            phase: .stopped,
            environmentID: environmentID,
            actualVCPUs: 0,
            actualMemoryMB: status.ramMB ?? 0,
            reused: false,
            imageID: status.imageID,
            capability: Self.capabilitySummary,
            detail: detail,
            startupFailure: status.startupFailure
        )
    }

    // MARK: start

    public func start(
        environmentID: String,
        config: LinuxGuestLifecycleConfig = .init(),
        ownerTaskID: String? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxGuestLifecycleReceipt {
        try Self.throwIfCancelled(cancellation)
        if let pending = sharedStarts[environmentID] {
            guard config == .init() || config == pending.config else {
                throw LinuxGuestLifecycleError.busy(environmentID: environmentID)
            }
            let result: LinuxGuestLifecycleReceipt
            if let service = controller as? LinuxGuestCommandService {
                result = try await service.joinStartup(pending.task, ownerTaskID: ownerTaskID)
            } else {
                result = try await pending.task.value
            }
            try Self.throwIfCancelled(cancellation)
            return result
        }
        try beginOperation(environmentID)
        defer { endOperation(environmentID) }
        let id = UUID()
        let task = Task { try await self.startOwned(environmentID: environmentID, config: config, ownerTaskID: ownerTaskID, cancellation: cancellation) }
        sharedStarts[environmentID] = (id, config, task)
        defer { if sharedStarts[environmentID]?.id == id { sharedStarts.removeValue(forKey: environmentID) } }
        return try await task.value
    }

    private func startOwned(environmentID: String, config: LinuxGuestLifecycleConfig,
                            ownerTaskID: String?, cancellation: CancellationToken?) async throws -> LinuxGuestLifecycleReceipt {
        try Self.throwIfCancelled(cancellation)
        // Server-side authority: an out-of-ladder configuration is refused
        // before anything is read or started, never silently rounded.
        try validate(config, environmentID: environmentID)

        if let shared = await controller.sharedGuestConfiguration() {
            let requested = LinuxGuestLifecycleConfig(vcpus: config.vcpus ?? shared.vcpus,
                memoryMB: config.memoryMB ?? shared.memoryMB)
            if requested != shared {
                _ = try resolvedRequest(requested, environmentID: environmentID)
                try await controller.configureSharedGuest(requested)
            }
        }

        let running = await snapshot(environmentID)
        let engineRunning = await controller.guestIsRunning(environmentID: environmentID)
        if running?.running == true || engineRunning {
            // An already-running guest is reused, never reset. Any explicit
            // dimension must match what the runtime actually granted — both
            // cores and RAM are fixed at create time — or the call is refused.
            if config.vcpus != nil || config.memoryMB != nil {
                guard let current = running else {
                    throw LinuxGuestLifecycleError.runningShapeUnknown(
                        environmentID: environmentID, requestedVCPUs: config.vcpus ?? 1
                    )
                }
                if let requestedVCPUs = config.vcpus, current.vcpus != requestedVCPUs {
                    throw LinuxGuestLifecycleError.runningShapeMismatch(
                        environmentID: environmentID,
                        requestedVCPUs: requestedVCPUs,
                        runningVCPUs: current.vcpus
                    )
                }
                if let requestedMB = config.memoryMB, current.ramMB != requestedMB {
                    throw LinuxGuestLifecycleError.runningMemoryMismatch(
                        environmentID: environmentID,
                        requestedMB: requestedMB,
                        runningMB: current.ramMB
                    )
                }
            }
            return receipt(
                phase: .running,
                environmentID: environmentID,
                config: config,
                snapshot: running,
                reused: true,
                imageID: await controller.guestStatus(environmentID: environmentID).imageID,
                detail: "reused the already-running guest without resetting it"
            )
        }

        let saved = await controller.preferredGuestConfiguration(environmentID: environmentID)
        let effective = Self.mergedConfig(config, current: saved.flatMap {
            guard let cores = $0.vcpus, let memory = $0.memoryMB else { return nil }
            return (cores, memory)
        })
        let request = try resolvedRequest(effective, environmentID: environmentID)
        let started: Bool
        do {
            started = try await startWithPreparation(
                environmentID: environmentID,
                ownerTaskID: ownerTaskID,
                shape: request,
                cancellation: cancellation
            )
        } catch let error as LinuxGuestError {
            // Surface the engine's honest reason as a capability/start failure.
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: config.vcpus ?? 1,
                reason: error.localizedDescription
            )
        }
        guard started else {
            throw LinuxGuestLifecycleError.notOwned(environmentID: environmentID)
        }
        guard let actual = await snapshot(environmentID), actual.running else {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: config.vcpus ?? 1,
                reason: "start returned but no running guest was observed"
            )
        }
        // The receipt must describe the guest that really booted: a start that
        // was preempted by another request must fail honestly instead of
        // reporting requested and actual values that disagree.
        try verifyGrantedShape(actual, request: request, environmentID: environmentID)
        return receipt(
            phase: .running,
            environmentID: environmentID,
            config: config,
            snapshot: actual,
            reused: false,
            imageID: await controller.guestStatus(environmentID: environmentID).imageID,
            detail: "cold-started the guest at the requested shape"
        )
    }

    // MARK: stop

    public func stop(
        environmentID: String,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxGuestLifecycleReceipt {
        try beginOperation(environmentID)
        defer { endOperation(environmentID) }
        try Self.throwIfCancelled(cancellation)

        // Nothing to stop when no instance is registered. Ownership still has
        // to exist: a guest the backend never owns is an honest notOwned.
        let before = await snapshot(environmentID)
        if before == nil,
           await controller.guestIsRunning(environmentID: environmentID) == false {
            let owns = await controller.guestStatus(environmentID: environmentID)
            if owns.imageID == nil {
                throw LinuxGuestLifecycleError.notOwned(environmentID: environmentID)
            }
            return receipt(
                phase: .stopped,
                environmentID: environmentID,
                config: nil,
                snapshot: nil,
                reused: false,
                imageID: owns.imageID,
                detail: "guest was already stopped"
            )
        }

        // An open interactive terminal is a human session: refuse instead of
        // killing it silently.
        if let detail = await activity(environmentID), detail.activeTerminalCount > 0 {
            throw LinuxGuestLifecycleError.activeInteractiveTerminal(
                environmentID: environmentID,
                terminalCount: detail.activeTerminalCount
            )
        }
        let serviceCount = (await activity(environmentID))?.activeServiceCount ?? 0

        await controller.stopGuest(environmentID: environmentID)
        guard await waitUntilStopped(environmentID) else {
            throw LinuxGuestLifecycleError.stopFailedQuarantined(
                environmentID: environmentID,
                detail: "the runtime still reports the guest running after stop; its disk is not reused"
            )
        }
        let status = await controller.guestStatus(environmentID: environmentID)
        return receipt(
            phase: .stopped,
            environmentID: environmentID,
            config: nil,
            snapshot: nil,
            reused: false,
            imageID: status.imageID,
            servicesStopped: serviceCount,
            detail: "stopped the actual guest instance; services terminated: \(serviceCount)"
        )
    }

    // MARK: soft restart

    /// Ordered soft restart: the guest flushes its filesystems and powers
    /// ITSELF off after the request, the exited disk is captured and a
    /// replacement reconnects — all under the SAME shared lifecycle
    /// transaction as a hard restart (external starts/commands/terminals are
    /// refused for the whole window) and with the caller's cancellation
    /// token propagated through every stage. The manager owns the safe
    /// ordering and re-verifies every claim the performer returns against
    /// the runtime's own session table.
    public func softRestart(
        environmentID: String,
        config: LinuxGuestLifecycleConfig? = nil,
        ownerTaskID: String? = nil,
        operationKey: String? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxGuestLifecycleReceipt {
        try beginOperation(environmentID)
        defer { endOperation(environmentID) }
        try Self.throwIfCancelled(cancellation)
        // A read-only retry lookup precedes present-day guest admission.
        // Current liveness, shape or terminals cannot erase an old committed
        // result or cause this same call to perform another reboot.
        if let softRestartReplay, let operationKey, !operationKey.isEmpty,
           let receipt = try await softRestartReplay(LinuxGuestSoftRestartRequest(
                environmentID: environmentID, ownerTaskID: ownerTaskID,
                operationKey: operationKey, config: config, cancellation: cancellation)) {
            return receipt
        }
        guard let performer = softRestartPerformer else {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: config?.vcpus ?? 1,
                reason: """
                soft restart is not implemented in the guest image (no ordered flush + durable \
                restart agent), so a false success was refused; use environment.hardRestartLinux \
                (which stops the actual Linux runtime instance) when the disruption is acceptable
                """
            )
        }
        // Server-side authority: reject an out-of-ladder configuration before
        // any disruption, exactly like a hard restart.
        if let config { try validate(config, environmentID: environmentID) }

        // A soft restart reboots the guest: an open interactive terminal is a
        // human session and is refused, exactly like the other disruptive
        // paths.
        if let detail = await activity(environmentID), detail.activeTerminalCount > 0 {
            throw LinuxGuestLifecycleError.activeInteractiveTerminal(
                environmentID: environmentID,
                terminalCount: detail.activeTerminalCount
            )
        }
        let serviceCount = (await activity(environmentID))?.activeServiceCount ?? 0

        // Resolve the replacement shape BEFORE any disruption: unspecified
        // dimensions preserve the running guest's granted shape, a restart
        // with nothing running restores the saved configuration, and an
        // unqualified shape refuses here without killing anything.
        let before = await snapshot(environmentID)
        let runningShape: (vcpus: Int, ramMB: Int)? = {
            guard let before, before.running else { return nil }
            return (before.vcpus, before.ramMB)
        }()
        let saved = await controller.preferredGuestConfiguration(environmentID: environmentID)
        let fallback = saved.flatMap { value -> (vcpus: Int, ramMB: Int)? in
            guard let cores = value.vcpus, let memory = value.memoryMB else { return nil }
            return (cores, memory)
        }
        let lifecycleConfig = Self.mergedConfig(config, current: runningShape ?? fallback)
        let shape = try resolvedRequest(lifecycleConfig, environmentID: environmentID)

        // Hold the shared service's exclusive transaction across the WHOLE
        // ordered window, exactly like a hard restart: the performer's stage
        // commands run on the transaction-owned channel (the token is the
        // authority; the lifecycle lock is never re-acquired, so the ordered
        // sequence cannot deadlock on the lease it holds).
        let transaction = try await beginSharedTransaction(environmentID)
        do {
            try Self.throwIfCancelled(cancellation)
            let preSnapshot = await snapshot(environmentID)
            let status = await controller.guestStatus(environmentID: environmentID)
            // The lifecycle transaction fences new registry consumers. Re-read
            // actual activity here: a persistent service or foreign task must
            // never be stopped merely to make an orderly restart succeed.
            if let ownedActivity = await activity(environmentID) {
                guard ownedActivity.activeTerminalCount == 0,
                      ownedActivity.activeServiceCount == 0,
                      ownedActivity.activeCommandCount == 0 else {
                    throw LinuxGuestLifecycleError.busy(environmentID: environmentID)
                }
                if let ownerTaskID, let currentOwner = ownedActivity.ownerRunID,
                   currentOwner != ownerTaskID {
                    throw LinuxGuestLifecycleError.notOwned(environmentID: environmentID)
                }
            }
            let preBoot: LinuxGuestSoftRestartPreBoot? = preSnapshot.flatMap { state in
                guard state.running else { return nil }
                return LinuxGuestSoftRestartPreBoot(
                    vcpus: state.vcpus,
                    ramMB: state.ramMB,
                    launchGeneration: state.launchGeneration,
                    imageID: status.imageID
                )
            }
            let receipt = try await performer(LinuxGuestSoftRestartRequest(
                environmentID: environmentID,
                ownerTaskID: ownerTaskID,
                operationKey: operationKey,
                config: config,
                shape: shape,
                transaction: transaction,
                preBoot: preBoot,
                servicesActive: serviceCount,
                cancellation: cancellation
            ))
            // The performer is a seam: re-verify anything that claims a
            // running replacement against the runtime's own truth.
            if receipt.phase == .running {
                guard let actual = await snapshot(environmentID), actual.running else {
                    throw LinuxGuestLifecycleError.capabilityUnsupported(
                        environmentID: environmentID,
                        requestedVCPUs: lifecycleConfig.vcpus ?? 1,
                        reason: "soft restart reported success but no running guest was observed"
                    )
                }
                try verifyGrantedShape(actual, request: shape, environmentID: environmentID)
            }
            if let transaction { await controller.endLifecycleTransaction(transaction) }
            return receipt
        } catch let error as LinuxGuestLifecycleError {
            if let transaction { await controller.endLifecycleTransaction(transaction) }
            throw error
        } catch let error as LinuxGuestError {
            // Surface the engine's honest reason as the matching lifecycle
            // refusal; the shared ownership is still released below.
            if let transaction { await controller.endLifecycleTransaction(transaction) }
            switch error {
            case .notOwned:
                throw LinuxGuestLifecycleError.notOwned(environmentID: environmentID)
            case .guestBusy:
                throw LinuxGuestLifecycleError.busy(environmentID: environmentID)
            default:
                throw LinuxGuestLifecycleError.capabilityUnsupported(
                    environmentID: environmentID,
                    requestedVCPUs: lifecycleConfig.vcpus ?? 1,
                    reason: error.localizedDescription
                )
            }
        } catch {
            if let transaction { await controller.endLifecycleTransaction(transaction) }
            throw error
        }
    }

    /// Identity-less convenience: forwards to the ordered path without a
    /// task/run/call identity (UI and legacy callers).
    public func softRestart(
        environmentID: String,
        config: LinuxGuestLifecycleConfig? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxGuestLifecycleReceipt {
        try await softRestart(
            environmentID: environmentID,
            config: config,
            ownerTaskID: nil,
            operationKey: nil,
            cancellation: cancellation
        )
    }

    // MARK: hard restart

    public func hardRestart(
        environmentID: String,
        config: LinuxGuestLifecycleConfig? = nil,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxGuestLifecycleReceipt {
        try beginOperation(environmentID)
        defer { endOperation(environmentID) }
        try Self.throwIfCancelled(cancellation)
        // Server-side authority: reject an out-of-ladder configuration before
        // any disruption (never rounded onto another shape).
        if let config { try validate(config, environmentID: environmentID) }

        if let detail = await activity(environmentID), detail.activeTerminalCount > 0 {
            throw LinuxGuestLifecycleError.activeInteractiveTerminal(
                environmentID: environmentID,
                terminalCount: detail.activeTerminalCount
            )
        }
        let serviceCount = (await activity(environmentID))?.activeServiceCount ?? 0

        // Hold the shared service's exclusive transaction across the WHOLE
        // stop → verify → start sequence: a direct start (exec.shell), guest
        // command, terminal or shape change must not slip into the window
        // between the old instance leaving and the replacement booting. The
        // transaction reuses the registry's existing per-environment
        // lifecycle lock; the transaction's own stop/start run under that
        // ownership instead of re-acquiring it. Backends without the seam
        // answer nil and keep the per-call ordering.
        let transaction = try await beginSharedTransaction(environmentID)
        do {
            // The transaction may have waited behind another operation: a
            // token cancelled meanwhile must abort before any disruption, and
            // the catch below still releases the shared ownership.
            try Self.throwIfCancelled(cancellation)
            let receipt = try await performHardRestart(
                environmentID: environmentID,
                transaction: transaction,
                config: config,
                serviceCount: serviceCount,
                cancellation: cancellation
            )
            if let transaction { await controller.endLifecycleTransaction(transaction) }
            return receipt
        } catch {
            // Release the shared ownership on EVERY failure path (cancellation,
            // unconfirmed stop, start refusal) so the environment is not left
            // locked; a quarantine stays registered in the registry.
            if let transaction { await controller.endLifecycleTransaction(transaction) }
            throw error
        }
    }

    /// The stop → verify → start body of a hard restart, run under the
    /// transaction when the backend supports one. The running guest's shape is
    /// read HERE, under the transaction: a direct start that completed
    /// between the manager's activity probes and the transaction acquisition
    /// is still seen and restarted, never mistaken for the replacement.
    private func performHardRestart(
        environmentID: String,
        transaction: LinuxGuestLifecycleTransaction?,
        config: LinuxGuestLifecycleConfig?,
        serviceCount: Int,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLifecycleReceipt {
        // Preserve the RUNNING guest's configured shape for every dimension the
        // caller left unspecified: a restart must not silently reset an
        // explicitly configured VM to the cold-start default. Only a restart
        // with no running guest restores the saved shape before using defaults.
        let before = await snapshot(environmentID)
        let runningShape: (vcpus: Int, ramMB: Int)? = {
            guard let before, before.running else { return nil }
            return (before.vcpus, before.ramMB)
        }()
        let saved = await controller.preferredGuestConfiguration(environmentID: environmentID)
        let fallback = saved.flatMap { value -> (vcpus: Int, ramMB: Int)? in
            guard let cores = value.vcpus, let memory = value.memoryMB else { return nil }
            return (cores, memory)
        }
        let lifecycleConfig = Self.mergedConfig(config, current: runningShape ?? fallback)
        // Resolve the requested shape BEFORE any disruption: an unqualified
        // request (dual harts in this release) refuses here without first
        // killing the running guest.
        let request = try resolvedRequest(lifecycleConfig, environmentID: environmentID)

        // Stop the ACTUAL instance and verify it left before restarting.
        let oldEngineRunning = await controller.guestIsRunning(environmentID: environmentID)
        if before != nil || oldEngineRunning {
            if let transaction {
                await controller.stopForLifecycleTransaction(transaction)
            } else {
                await controller.stopGuest(environmentID: environmentID)
            }
            guard await waitUntilStopped(environmentID) else {
                throw LinuxGuestLifecycleError.stopFailedQuarantined(
                    environmentID: environmentID,
                    detail: "hard restart aborted after stop: the old guest did not leave; no new guest was started"
                )
            }
        }
        // Deterministic test interleaving: the old instance is fully gone and
        // the replacement has not started. The shared transaction (when
        // supported) is held across this point.
        if let barrier = restartWindowBarrier { await barrier() }

        let started: Bool
        do {
            started = try await startWithPreparation(
                environmentID: environmentID,
                ownerTaskID: nil,
                shape: request,
                cancellation: cancellation,
                transaction: transaction
            )
        } catch let error as LinuxGuestError {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: lifecycleConfig.vcpus ?? 1,
                reason: error.localizedDescription
            )
        }
        guard started else {
            throw LinuxGuestLifecycleError.notOwned(environmentID: environmentID)
        }
        guard let actual = await snapshot(environmentID), actual.running else {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: lifecycleConfig.vcpus ?? 1,
                reason: "restart returned but no running guest was observed"
            )
        }
        // The replacement must run at the resolved request: if anything else
        // (an external request that preempted, or a silent downgrade) booted
        // a different shape, the restart fails instead of reporting success.
        try verifyGrantedShape(actual, request: request, environmentID: environmentID)
        if let oldGeneration = before?.launchGeneration,
           let newGeneration = actual.launchGeneration,
           oldGeneration == newGeneration {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: lifecycleConfig.vcpus ?? 1,
                reason: "hard restart did not rotate the launch generation; the old instance may still be running"
            )
        }
        let status = await controller.guestStatus(environmentID: environmentID)
        return receipt(
            phase: .running,
            environmentID: environmentID,
            config: lifecycleConfig,
            snapshot: actual,
            reused: false,
            imageID: status.imageID,
            servicesStopped: serviceCount,
            detail: "hard-restarted: the old Linux runtime instance was stopped and verified, then a fresh instance booted"
        )
    }

    // MARK: verified disk repair

    /// VERIFIED repair of an environment whose last stop could not save its
    /// delta (repairRequired). Serializes with every other lifecycle operation
    /// on the environment and refuses while ANY guest instance or lifecycle
    /// operation owns it, so the provenance + content verification runs
    /// against a quiet, stopped disk. The controller's repair is the existing
    /// Runtime v2 verified restore: preserved bytes are proven, captured into
    /// the environment delta, and the durable exclusion lifts — the
    /// quarantine is never deleted and no lease is bypassed.
    public func repair(
        environmentID: String,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxGuestRepairReceipt {
        try beginOperation(environmentID)
        defer { endOperation(environmentID) }
        try Self.throwIfCancelled(cancellation)
        // A repairRequired environment owns NO guest capacity, so a missing
        // activity fact is the normal case; only a live or starting guest
        // (or a quarantined survivor of a stop that never confirmed) refuses.
        let status = await controller.guestStatus(environmentID: environmentID)
        try Self.throwIfCancelled(cancellation)
        if status.diskRepairRequired == false {
            let imageNote: String
            if let failure = status.imageVerificationFailure {
                imageNote = " The installed image needs verification/preparation: \(failure)."
            } else if status.imageInstalled == false {
                imageNote = " The base image has not been installed; prepare it before starting Linux."
            } else {
                imageNote = status.running ? " Linux is running." : " Linux is stopped; being stopped is not disk damage."
            }
            return LinuxGuestRepairReceipt(environmentID: environmentID,
                resolution: "notRequired",
                detail: "No recorded environment-disk recovery is required. No files, dependencies or power state were changed." + imageNote)
        }
        let detail = await activity(environmentID)
        if detail?.running == true || detail?.starting == true {
            throw LinuxGuestLifecycleError.capabilityUnsupported(
                environmentID: environmentID,
                requestedVCPUs: 1,
                reason: "a guest instance is running or starting; stop it and let it settle before repairing the disk"
            )
        }
        if detail?.quarantined == true {
            throw LinuxGuestLifecycleError.stopFailedQuarantined(
                environmentID: environmentID,
                detail: "the guest is quarantined after a stop that never confirmed; retry stopLinux first so the repair can verify a quiet disk"
            )
        }
        let report = try await controller.restoreRepair(environmentID: environmentID)
        FloeLogger(category: .tools).info(
            "Linux guest repair completed environment=\(environmentID) resolution=\(report.resolution)"
        )
        return LinuxGuestRepairReceipt(
            environmentID: environmentID,
            resolution: report.resolution,
            preservedPath: report.preservedPath,
            restoredGeneration: report.restoredGeneration,
            diskDigestSHA512: report.diskDigestSHA512,
            detail: "preserved bytes were proven (provenance + content) and captured into the environment delta; the repair exclusion lifted; nothing was deleted"
        )
    }
}
