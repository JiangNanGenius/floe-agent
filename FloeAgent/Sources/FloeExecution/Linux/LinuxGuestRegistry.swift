// FloeExecution — Linux guest registry and command service.
//
// One registry owns one guest per environment and any number of environments,
// bounded by an explicit admission budget (guest count and reserved guest
// RAM, because every environment's interpreter VM costs memory). The shell,
// localPython and localService paths for an environment share the same
// interpreter and the same 9p views. Sessions are keyed by environment id and
// record the task that started them for ownership teardown. An existing
// environment disk is a mutable clone of a verified base image: a catalog
// image update never rewrites it, and the runner inside it is upgraded in
// place (in-guest, from verified standalone bytes) instead of resetting the
// disk.

import Foundation
#if os(iOS)
import CryptoKit
#endif
import FloeCore
import FloeTools

/// One guest session's lifecycle closures. The registry only needs these
/// seams, which keeps the Linux runtime C bridge out of the scheduling logic.
public struct LinuxGuestSessionHandle: Sendable {
    public var transport: any LinuxGuestConsoleTransport
    public var start: @Sendable () async throws -> Void
    public var stop: @Sendable () async -> Void
    public var close: @Sendable () async -> Void
    public var isRunning: @Sendable () async -> Bool
    public var addForward: @Sendable (LinuxGuestServiceForward) async throws -> Void
    public var removeForward: @Sendable (LinuxGuestServiceForward) async throws -> Void
    /// Latest cumulative emulator-thread CPU sample; nil on scripted/test
    /// sessions that do not model it.
    public var emulatorCPUSample: @Sendable () -> LinuxGuestEmulatorCPUSample?
    /// Sets the RAM the machine will use on its NEXT start (the engine
    /// allocates guest RAM at create time and cannot balloon online, so a
    /// tier change is always a stop → flush → restart). nil on scripted/test
    /// sessions that do not model memory tiers.
    public var setRAMMB: (@Sendable (Int) -> Void)?
    /// Sets the vCPU count the machine will use on its NEXT start, same
    /// stop → flush → restart boundary as `setRAMMB` (the pinned engine has
    /// no online hotplug). Wired by the Linux runtime session factory; nil on
    /// sessions that do not model shape changes. Throwing: the machine's
    /// own release gate (B4) is the last boundary, so an unqualified count
    /// that reached it despite the pool refusal surfaces as an error and
    /// the restart rolls back instead of booting a silently different shape.
    public var setVCPUs: (@Sendable (Int) throws -> Void)?
    /// A real guest kernel can still own dirty pages after a command exits.
    /// Flushing the host disk alone does not commit those pages. Native
    /// Linux runtime handles require a guest sync before an intentional halt;
    /// scripted transports without a guest filesystem leave this false.
    public var requiresGuestSyncBeforeStop: Bool

    public init(
        transport: any LinuxGuestConsoleTransport,
        start: @escaping @Sendable () async throws -> Void,
        stop: @escaping @Sendable () async -> Void,
        close: @escaping @Sendable () async -> Void,
        isRunning: @escaping @Sendable () async -> Bool,
        addForward: @escaping @Sendable (LinuxGuestServiceForward) async throws -> Void,
        removeForward: @escaping @Sendable (LinuxGuestServiceForward) async throws -> Void,
        emulatorCPUSample: @escaping @Sendable () -> LinuxGuestEmulatorCPUSample? = { nil },
        setRAMMB: (@Sendable (Int) -> Void)? = nil,
        setVCPUs: (@Sendable (Int) throws -> Void)? = nil,
        requiresGuestSyncBeforeStop: Bool = false
    ) {
        self.transport = transport
        self.start = start
        self.stop = stop
        self.close = close
        self.isRunning = isRunning
        self.addForward = addForward
        self.removeForward = removeForward
        self.emulatorCPUSample = emulatorCPUSample
        self.setRAMMB = setRAMMB
        self.setVCPUs = setVCPUs
        self.requiresGuestSyncBeforeStop = requiresGuestSyncBeforeStop
    }
}

/// Session creation seam: production = Linux runtime, tests = scripted transports.
public protocol LinuxGuestSessionCreating: Sendable {
    var usesResidentMachine: Bool { get }
    var preferredSharedConfiguration: LinuxGuestLifecycleConfig? { get }
    func configureSharedMachine(_ configuration: LinuxGuestLifecycleConfig) async throws
    func makeSession(
        descriptor: LinuxGuestEnvironmentDescriptor,
        image: LinuxGuestImage,
        limits: LinuxGuestLimits
    ) throws -> LinuxGuestSessionHandle
    func makeSession(descriptor: LinuxGuestEnvironmentDescriptor, image: LinuxGuestImage,
                     imageDirectory: URL?, limits: LinuxGuestLimits) throws -> LinuxGuestSessionHandle
    func shutdown() async
    func sharedMachinePhase() async -> LinuxSharedMachinePhase?
    func sharedStartupStatus() async -> LinuxSharedStartupStatus?
    func sharedStartupLog() async -> String?
    /// Live online-memory truth (desired/effective/plugged) for the settings
    /// surface; nil when the runtime has no shared online-memory device.
    func sharedMemoryStatus() async -> LinuxSharedMemoryStatus?
    func sharedGPUStatus() async -> ARM64GPUBudget?
    /// Live video truth; nil when the shared machine is powered off.
    func sharedVideoStatus() async -> ARM64VideoStatus?
    /// Apply the hardware-only/native-software policy between file sessions.
    func setSharedVideoNativeSoftware(_ enabled: Bool) async throws
    func powerOffSharedMachine() async throws
    func restoreInitialState(image: LinuxGuestImage, imageDirectory: URL) async throws
    func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL) async throws -> LinuxResidentRecoveryReceipt
    func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt
    func residentRecoveryReceipt() async throws -> LinuxResidentRecoveryReceipt?
    func acquireResidentRecoveryGuard() async throws -> LinuxResidentRecoveryGuard
    func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket?
    func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL, repairTicket: LinuxResidentRepairTicket, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt
}

public extension LinuxGuestSessionCreating {
    var usesResidentMachine: Bool { false }
    var preferredSharedConfiguration: LinuxGuestLifecycleConfig? { nil }
    func configureSharedMachine(_ configuration: LinuxGuestLifecycleConfig) async throws {
        throw LinuxGuestError.invalidConfiguration("This runtime does not use shared resource settings")
    }
    func makeSession(descriptor: LinuxGuestEnvironmentDescriptor, image: LinuxGuestImage,
                     imageDirectory: URL?, limits: LinuxGuestLimits) throws -> LinuxGuestSessionHandle {
        try makeSession(descriptor: descriptor, image: image, limits: limits)
    }
    func shutdown() async {}
    func sharedMachinePhase() async -> LinuxSharedMachinePhase? { nil }
    func sharedStartupStatus() async -> LinuxSharedStartupStatus? { nil }
    func sharedStartupLog() async -> String? { nil }
    func sharedMemoryStatus() async -> LinuxSharedMemoryStatus? { nil }
    func sharedGPUStatus() async -> ARM64GPUBudget? { nil }
    func sharedVideoStatus() async -> ARM64VideoStatus? { nil }
    func setSharedVideoNativeSoftware(_ enabled: Bool) async throws {
        throw LinuxGuestError.invalidConfiguration("This runtime does not support video acceleration")
    }
    func powerOffSharedMachine() async throws {
        throw LinuxGuestError.invalidConfiguration("This runtime cannot verify shared-machine power off")
    }
    func restoreInitialState(image: LinuxGuestImage, imageDirectory: URL) async throws {
        throw LinuxGuestError.invalidConfiguration("This runtime does not support restoring its initial state")
    }
    func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL) async throws -> LinuxResidentRecoveryReceipt {
        throw LinuxResidentRecoveryError.unsupported
    }
    func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        try await rebuildPreservingData(image: image, imageDirectory: imageDirectory)
    }
    func residentRecoveryReceipt() async throws -> LinuxResidentRecoveryReceipt? { nil }
    func acquireResidentRecoveryGuard() async throws -> LinuxResidentRecoveryGuard { throw LinuxResidentRecoveryError.unsupported }
    func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket? { nil }
    func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL, repairTicket: LinuxResidentRepairTicket, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt { throw LinuxResidentRecoveryError.unsupported }
}

/// A registry without explicit runtime wiring cannot execute on the host.
public struct UnavailableLinuxGuestSessionFactory: LinuxGuestSessionCreating {
    public init() {}
    public func makeSession(descriptor: LinuxGuestEnvironmentDescriptor, image: LinuxGuestImage,
                            limits: LinuxGuestLimits) throws -> LinuxGuestSessionHandle {
        throw LinuxGuestError.invalidConfiguration("Runtime storage is unavailable")
    }
}

/// App-registered builder for the optional guest → host control bridge
/// (`floe-host`). The app closes over its own bridge implementation and
/// returns the handler, including the HELLO advertisement, for one
/// environment's declared 9p share table. Returning nil leaves the
/// capability unadvertised for that environment; the registry never invents
/// a handler of its own.
public typealias LinuxGuestHostRequestHandlerFactory = @Sendable (
    _ environmentID: String,
    _ pathMap: LinuxGuestPathMap
) -> LinuxGuestHostRequestHandler?

/// Registration cell shared by the command service (writer) and the registry
/// actor (reader at each session start). A lock, not actor state, so the app
/// can install the factory during its synchronous assembly and every existing
/// service copy sees the same value.
final class LinuxGuestHostRequestHandlerRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var factory: LinuxGuestHostRequestHandlerFactory?

    func install(_ factory: LinuxGuestHostRequestHandlerFactory?) {
        lock.lock()
        defer { lock.unlock() }
        self.factory = factory
    }

    func current() -> LinuxGuestHostRequestHandlerFactory? {
        lock.lock()
        defer { lock.unlock() }
        return factory
    }
}

/// Shape admission result for one guest start: the granted RAM tier and vCPU
/// count plus honest downgrade reporting. This is the B2-side seam consumed by
/// `LinuxGuestRegistry.start`; the Runtime v2 integrator overrides
/// `acquireShape(...)` to reach the pool's three-axis (vCPU/RAM/VM) admission.
public struct LinuxGuestShapeAdmission: Sendable, Equatable {
    public var runtimeID: String
    public var ramMB: Int
    public var vcpus: Int
    public var downgraded: Bool
    public var vcpusDowngraded: Bool
    public var downgradeReason: String?

    public init(
        runtimeID: String,
        ramMB: Int,
        vcpus: Int,
        downgraded: Bool,
        vcpusDowngraded: Bool = false,
        downgradeReason: String? = nil
    ) {
        self.runtimeID = runtimeID
        self.ramMB = ramMB
        self.vcpus = vcpus
        self.downgraded = downgraded
        self.vcpusDowngraded = vcpusDowngraded
        self.downgradeReason = downgradeReason
    }
}

/// Authoritative per-session runtime truth for UI/metrics surfaces (H):
/// pairs the environment with the identity type H's sampler consumes
/// (`LinuxGuestRuntimeIdentity`, runtimeID + launchGeneration) plus the
/// granted shape and liveness. `runtimeID` is the Runtime v2 slot identity
/// (nil on the legacy admission path, preserved as unknown); the
/// `launchGeneration` is the registry's own per-session generation, minted
/// for every owned session, so a restart rotates the identity and no
/// consumer has to invent one.
public struct LinuxGuestRuntimeState: Sendable, Equatable {
    public var environmentID: String
    public var identity: LinuxGuestRuntimeIdentity
    public var running: Bool
    public var ramMB: Int
    public var vcpus: Int
    public var startedAt: Date

    public init(
        environmentID: String,
        identity: LinuxGuestRuntimeIdentity,
        running: Bool,
        ramMB: Int,
        vcpus: Int,
        startedAt: Date
    ) {
        self.environmentID = environmentID
        self.identity = identity
        self.running = running
        self.ramMB = ramMB
        self.vcpus = vcpus
        self.startedAt = startedAt
    }
}

public extension LinuxGuestRuntimeV2Integrating {
    /// Three-axis admission seam. The production Runtime v2 integrator
    /// overrides this with the resource pool's shape-aware `acquire` (real
    /// granted vCPU/RAM, release + image SMP gates, strict/authorized
    /// downgrade policy). The default bridges to the legacy MB-only slot:
    /// one vCPU, memory downgrades only — fail closed for any shape THIS
    /// release does not qualify (B4: one hart, independent of the image
    /// manifest), never silently granting a second hart the legacy path
    /// cannot account for. `imageID` (the boot image) is accepted for
    /// signature compatibility; the legacy bridge cannot evaluate image
    /// manifests and never widens past one hart, so it is not consulted.
    func acquireShape(
        environmentID: String,
        runtimeID: String,
        imageID: String,
        request: GuestResourceRequest,
        downgrade: GuestShapeDowngradePolicy
    ) async throws -> LinuxGuestShapeAdmission {
        // The release gate is independent of the caller's SMP claim.
        let vcpuDowngraded: Bool
        switch (request.vcpus, downgrade) {
        case (.one, _):
            vcpuDowngraded = false
        case (_, .strict):
            throw LinuxGuestError.releaseShapeUnsupported(requested: request.vcpus.count, maximum: 1)
        case (_, .authorized(let vcpuFloor, _)):
            guard vcpuFloor == .one else {
                throw LinuxGuestError.releaseShapeUnsupported(requested: request.vcpus.count, maximum: 1)
            }
            vcpuDowngraded = true
        }
        let admission = try await acquireSlot(
            environmentID: environmentID, runtimeID: runtimeID, requestedMB: request.memory.mb
        )
        return LinuxGuestShapeAdmission(
            runtimeID: admission.runtimeID,
            ramMB: admission.ramMB,
            vcpus: 1,
            downgraded: admission.downgraded || vcpuDowngraded,
            vcpusDowngraded: vcpuDowngraded,
            downgradeReason: vcpuDowngraded
                ? "this release qualifies one guest core; the caller authorized a single-hart boot"
                : (admission.downgraded
                    ? "memory tier lowered by the legacy MB-only admission path" : nil)
        )
    }

    /// Validates a requested shape change BEFORE any disruption. Default
    /// bridges to the RAM-only retier plan; a vCPU change requires the
    /// integrator's CPU-aware override (the pool must validate the vCPU
    /// quota), so it throws an actionable error instead of skipping that
    /// validation and drifting the pool accounting. The loose integer goes
    /// through the production release gate, never a clamp: a count outside
    /// the qualified ladder fails before any stop runs, and a second hart
    /// still requires the boot image (`imageID`) to prove SMP — which this
    /// manifest-blind default cannot evaluate, so the vCPU change refuses
    /// honestly here instead of drifting the pool accounting.
    func planReshape(
        environmentID: String,
        ramMB: Int,
        vcpus: Int,
        currentVCPUs: Int,
        imageID: String
    ) async throws {
        let policy = GuestReleaseShapePolicy.production
        let requested: GuestVCPUCount
        do {
            requested = try policy.resolve(requestedVCPUs: vcpus)
        } catch GuestReleaseShapeError.invalidVCPUCount {
            throw LinuxGuestError.invalidConfiguration(
                "invalid guest core count \(vcpus); this release supports 1 or 2"
            )
        } catch {
            throw LinuxGuestError.releaseShapeUnsupported(
                requested: vcpus, maximum: policy.maximumSupportedVCPUs
            )
        }
        let current = (try? policy.resolve(requestedVCPUs: currentVCPUs)) ?? .one
        guard requested == current else {
            throw LinuxGuestError.invalidConfiguration(
                "changing guest vCPUs to \(vcpus) requires the Runtime v2 shape planner, which is not connected yet"
            )
        }
        try await planRetier(environmentID: environmentID, ramMB: ramMB)
    }

    /// Confirms a completed shape change. Default records the RAM tier; the
    /// integrator override records the full shape.
    func confirmReshape(environmentID: String, ramMB: Int, vcpus: Int) async {
        _ = vcpus
        await confirmTier(environmentID: environmentID, ramMB: ramMB)
    }
}

public actor LinuxGuestRegistry {
    /// Logical capacity of each environment raw disk. Test registries can
    /// override via `init(targetDiskCapacityBytes:)`; production grows to
    /// the 8 GiB `LinuxGuestDiskLayout` target.
    private let targetDiskCapacityBytes: Int64
    /// Release gate enforced at the registry's own start/reshape boundaries
    /// (B4), independent of the image manifest and the v2 substrate.
    /// Production assemblies use `.production`; focused lifecycle tests that
    /// exercise the stop → dual-hart restart path pass an explicit
    /// `.internalSyntheticTesting(provenance:)` policy — never an env var or
    /// manifest claim, and never assembled by the app.
    private let releasePolicy: GuestReleaseShapePolicy
    private struct OAuthPrivateProcessBinding {
        let receipt: LinuxGuestOAuthProcessReceipt
        let channel: LinuxGuestCommandChannel
        let handle: LinuxGuestSessionHandle
        let controlGeneration: UInt64
    }
    private var oauthPrivateProcesses: [UUID: OAuthPrivateProcessBinding] = [:]
    private var oauthPrivateClosed: Set<UUID> = []

    private struct OwnedServiceBinding {
        let receipt: LinuxGuestServiceProcessReceipt
        let channel: LinuxGuestCommandChannel
        let handle: LinuxGuestSessionHandle
        let controlGeneration: UInt64
        var terminal: LinuxGuestServiceProcessState?
        var forward: LinuxGuestServiceForward?
        var forwardPending = false
    }
    private var ownedServiceBindings: [UUID: OwnedServiceBinding] = [:]
    private var closedServiceReceipts: [UUID: LinuxGuestServiceProcessReceipt] = [:]

    private struct Session {
        var descriptor: LinuxGuestEnvironmentDescriptor
        var image: LinuxGuestImage
        var handle: LinuxGuestSessionHandle
        var channel: LinuxGuestCommandChannel
        var startedAt: Date
        var taskID: String?
        var forwards: [LinuxGuestServiceForward]
        /// Runtime v2 slot identity (runtime/vm/<runtimeID>); nil on the
        /// legacy admission path.
        var runtimeID: String?
        /// First-boot network result reported by the runner during this
        /// session's capability handshake. nil when the boot path did not
        /// negotiate (unknown, never assumed ready).
        var networkStatus: LinuxGuestNetworkStatus?
        /// Held host-side access for this boot's 9P shares (iOS
        /// security-scoped bookmark lease for an external workspace folder).
        /// Released once the VM is confirmed stopped; a quarantined session
        /// keeps it for the later recovery stop.
        var shareAccessLease: LinuxGuestShareAccessLease?
        /// Identity of this owned session, minted every time a handle becomes
        /// the environment's owned guest (registration, replacement, confirmed
        /// removal, quarantine). A lifecycle operation suspended across an
        /// await revalidates this value before it writes, restarts or rebooks
        /// anything, so a stale operation can never resurrect the old handle or
        /// mutate a replacement session.
        var generation: UInt64
        /// Result of this boot's one-shot loopback provisioning frame
        /// (LinuxGuestLoopbackProvisioning). nil only when the frame never
        /// ran — e.g. a quarantined survivor that predates it. Diagnostics
        /// only: it never gates availability or the reported network status.
        var loopbackProvisioning: LinuxGuestLoopbackProvisioningOutcome? = nil
        /// Shared use of the fixed legacy recovery domain, held from before the
        /// working disk is materialized until the stop capture and every other
        /// disk-owning worker/fd are confirmed closed. A quarantined survivor
        /// keeps this claim (its disk is still owned). nil means the configured
        /// substrate is not that domain (production/resident paths).
        var maintenanceUse: RuntimeV2MaintenanceSharedUse? = nil
    }

    private let environments: any LinuxGuestEnvironmentProviding
    /// Mutable so a recoverable initialization can reconnect the real
    /// resolver after a transient assembly-time failure; only replaced via
    /// `reconnect` while no session is active.
    private var images: any LinuxGuestImageResolving
    private let limits: LinuxGuestLimits
    private let factory: any LinuxGuestSessionCreating
    /// Runtime v2 substrate: pool admission (4 running + queue), durable
    /// leases, working-disk/delta lifecycle. nil keeps the legacy bounded
    /// admission (capacityReached) and per-layer disk preparation — the seam
    /// used by focused registry tests.
    private var runtimeV2: (any LinuxGuestRuntimeV2Integrating)?
    private var sessions: [String: Session] = [:]
    private var restoringInitialState = false
    /// Boot-asset lifecycle latch: start leases vs adoption/rollback
    /// exclusive passes (LinuxGuestBootAssetGate). Shared with the update
    /// service so both sides serialize against the same gate.
    private let bootAssetGate: LinuxGuestBootAssetGate
    /// Immutable construction-time auto-adoption callback (see
    /// `BootAssetAutoAdoptionHook`). Read-only after init, so there is no
    /// post-publication reconfiguration window.
    private let bootAssetAutoAdoption: BootAssetAutoAdoptionHook?
    /// Installs-eligible cold-start image decision seam, injected IMMUTABLY at
    /// construction (nil in focused tests/non-app embeddings). Read-only after
    /// publication, so a start can never observe a half-published hook.
    private let startupImageDecision: LinuxGuestStartupImageDecisionHandler?
    private var lastErrors: [String: String] = [:]
    private var startupFailures: [String: LinuxGuestStartupFailure] = [:]
    private var lastImpacts: [String: String] = [:]
    /// Per-environment failure of the in-guest ext4 resize after the host
    /// grew the raw container. The guest still runs at its previous
    /// capacity; the UI surfaces this as a repair state.
    private var diskResizeFailures: [String: String] = [:]
    /// Loopback provisioning record: the session generation for which the
    /// one per-boot repair frame was evaluated, plus its outcome. A fresh
    /// boot mints a fresh generation (see `Session.generation`), so every
    /// real boot re-evaluates exactly once and a mark from an older
    /// generation is never read as current.
    private var loopbackProvisioning: [String: LinuxGuestLoopbackProvisioningRecord] = [:]
    private var terminalSessions: [String: TerminalSession] = [:]
    /// Environments whose start is in flight. The actor is reentrant across
    /// awaits, so without this a concurrent start of the same environment
    /// would prepare a second disk copy and create a second VM.
    private var startingEnvironments: Set<String> = []
    private struct BootWaiter {
        let runID: UUID
        let origin: ToolProgressOrigin?
    }
    private var sharedBootWaiters: [UUID: BootWaiter] = [:]
    private var sharedStarts: [String: (id: UUID, shape: GuestResourceRequest?, task: Task<Bool, Error>)] = [:]
    /// Environments asked to stop while their start was in flight; the start
    /// tears its own handle down instead of registering a session.
    private var pendingStops: Set<String> = []
    /// Environments whose teardown is in flight. The actor is reentrant across
    /// the close awaits. The session remains registered until writeback and
    /// disk capture finish; this marker fences new work throughout that time.
    private var teardownsInFlight: Set<String> = []
    /// In-flight guest commands per environment (one-shot runs and service
    /// SPAWN/OPEN exchanges). A guest with an active command is never a
    /// transient-release candidate: the release waits for the run's own
    /// command to finish (bounded) instead of interrupting it.
    private var activeCommands: [String: Int] = [:]
    /// Owned SPAWN references not yet terminal and released. PID reuse in
    /// the same boot must not let an older release erase a newer owner.
    /// A guest with a live managed service is persistent work, not a
    /// disposable tool guest.
    private var spawnedServices: [String: Set<UUID>] = [:]
    /// Environments whose VM survived a stop (the engine run loop did not exit
    /// inside its budget). The session and its admission reservation are kept,
    /// no new guest may boot on that environment's disk, and a later stop can
    /// still recover it.
    private var quarantinedEnvironments: Set<String> = []
    /// Shared legacy-recovery-domain use acquired by an in-flight start and
    /// transferred to the registered/quarantined session. Cleared on every
    /// start exit; a leftover object releases itself when last dropped.
    private var pendingMaintenanceUses: [String: RuntimeV2MaintenanceSharedUse] = [:]
    /// Admission reservations: environment id → reserved guest RAM (MB).
    /// Covers starts in flight and running sessions alike, so concurrent
    /// starts cannot oversubscribe the device's guest budget.
    private var guestReservations: [String: Int] = [:]
    /// Per-environment lifecycle linearization. A shape/RAM change holds this
    /// lock for its whole stop → apply → restart → confirm critical section; a
    /// teardown takes it before its destructive phase (channel/handle close,
    /// delta capture, working-disk/lease/slot release). The engine stop/start
    /// paths await, so the actor is reentrant: without this lock a resuming
    /// reshape could restart a handle whose working disk, lease and pool slot a
    /// concurrent stop already released. `teardownsInFlight` remains the
    /// cancellation signal a reshape re-checks after every await; the lock
    /// additionally guarantees the teardown cannot release the disk/lease
    /// while the reshape is still inside its restart, and a reshape waiting
    /// behind a teardown revalidates session identity before touching anything.
    private struct LifecycleWaiter {
        var token: UInt64
        var isShapeChange: Bool
        var continuation: CheckedContinuation<Void, Never>
    }

    private struct LifecycleLock {
        var ownerToken: UInt64
        var ownerIsShapeChange: Bool
        var waiters: [LifecycleWaiter]
    }

    private var lifecycleLocks: [String: LifecycleLock] = [:]
    private var lifecycleOperationTokenCounter: UInt64 = 0
    private var sessionGenerationCounter: UInt64 = 0
    /// Environments whose lifecycle lock is held by an explicit hard-restart
    /// transaction (environment id → owner token). The transaction owns the
    /// environment from before its stop until after its replacement start is
    /// registered, so a direct start, guest command, terminal or shape change
    /// cannot slip into the stop → start window; each is refused with
    /// `guestBusy` instead.
    private var lifecycleTransactions: [String: UInt64] = [:]
    /// App-installed factory for the optional guest → host control bridge.
    /// Read once per session start; see `LinuxGuestHostRequestHandlerRegistry`.
    private let hostRequestHandlerRegistry = LinuxGuestHostRequestHandlerRegistry()

    /// One interactive guest terminal plus its buffered output.
    private struct TerminalSession {
        var environmentID: String
        var handle: LinuxGuestInteractiveSession
    }

    public init(
        environments: any LinuxGuestEnvironmentProviding,
        images: any LinuxGuestImageResolving,
        limits: LinuxGuestLimits = .standard,
        factory: any LinuxGuestSessionCreating = UnavailableLinuxGuestSessionFactory(),
        targetDiskCapacityBytes: Int64 = LinuxGuestDiskLayout.targetLogicalCapacityBytes,
        runtimeV2: (any LinuxGuestRuntimeV2Integrating)? = nil,
        releasePolicy: GuestReleaseShapePolicy = .production,
        bootAssetGate: LinuxGuestBootAssetGate = .default,
        bootAssetAutoAdoption: BootAssetAutoAdoptionHook? = nil,
        startupImageDecision: LinuxGuestStartupImageDecisionHandler? = nil
    ) {
        self.environments = environments
        self.images = images
        self.limits = limits
        self.factory = factory
        self.targetDiskCapacityBytes = targetDiskCapacityBytes
        self.runtimeV2 = runtimeV2
        self.releasePolicy = releasePolicy
        self.bootAssetGate = bootAssetGate
        self.bootAssetAutoAdoption = bootAssetAutoAdoption
        self.startupImageDecision = startupImageDecision
    }

    /// Environments with a registered session (running, starting, stopping
    /// or quarantined). This — not any UI list — is the authoritative set
    /// that can race a boot-asset commit: an environment's first start
    /// registers its session before boot-path resolution, so anything that
    /// could observe a half-committed state appears here.
    public var registeredEnvironmentIDs: [String] {
        sessions.keys.sorted()
    }

    /// Provenance-only "newer catalog default exists" check. Both ids must be
    /// entries of this build's pinned catalog (the same table the resident
    /// resolver trusts) and differ; retired and arbitrary ids never prompt.
    /// A fresh install resolves to the catalog default and never reaches here.
    static func startupImageUpgrade(
        environmentID: String, imageID: String
    ) -> LinuxGuestStartupImageContext? {
        let current = LinuxGuestImageDistributionCatalog.defaultImageID
        guard !imageID.isEmpty, imageID != current,
              !LinuxGuestImageDistributionCatalog.isRetiredImage(id: imageID),
              !LinuxGuestImageDistributionCatalog.isRetiredImage(id: current),
              LinuxGuestImageDistributionCatalog.bundled.contains(where: { $0.id == imageID }),
              LinuxGuestImageDistributionCatalog.bundled.contains(where: { $0.id == current })
        else { return nil }
        return LinuxGuestStartupImageContext(
            environmentID: environmentID,
            installedImageID: imageID,
            currentImageID: current
        )
    }

    /// Asks the app before booting an old guest. Runs BEFORE the boot-asset
    /// lease and before any admission, so an upgrade choice leaves nothing for
    /// the rebuild's own maintenance to drain. An already-running guest is
    /// reused without asking: a resident machine another project booted keeps
    /// its current image and its work, and the upgrade option stays in
    /// Settings. `repairPending` marks a disk whose exact older image is
    /// currently absent (the v1 origin adopted by v2): `.useInstalled` then
    /// keeps the existing exact-image repair/download route instead of booting.
    private func requestStartupImageDecision(
        environmentID: String, imageID: String, repairPending: Bool = false
    ) async throws {
        guard let handler = startupImageDecision,
              let context = Self.startupImageUpgrade(environmentID: environmentID, imageID: imageID)
        else { return }
        if Task.isCancelled { return }
        if let existing = sessions[environmentID], await existing.handle.isRunning() { return }
        if factory.usesResidentMachine, let phase = await factory.sharedMachinePhase(),
           phase == .starting || phase == .running || phase == .stopping {
            return
        }
        let decision = await handler(context)
        if Task.isCancelled { throw CancellationError() }
        switch decision {
        case .useInstalled:
            lastImpacts[environmentID] = repairPending
                ? "kept the installed Linux image and its existing repair route; a newer catalog image is available in Settings"
                : "started the installed Linux image; a newer catalog image is available in Settings"
        case .upgrade:
            // The app owns the preserving rebuild. This start must unwind so
            // the rebuild never waits inside its own start lease or admission.
            lastErrors[environmentID] =
                "Linux is upgrading to the current environment; this start was deferred"
            throw LinuxGuestImageUpgradePending(
                environmentID: environmentID,
                installedImageID: context.installedImageID,
                currentImageID: context.currentImageID
            )
        }
    }

    /// Conservative LinuxGuestStoppedReconciliation translated from this
    /// registry's own facts, for boot-asset gating when the app-wide
    /// lifecycle manager is not in scope of the call site. isRunning true
    /// always reports not-quiet; a merely registered (stopped) session is
    /// quiet. The lifecycle manager's epoch-gated snapshot remains the
    /// authoritative probe where it is available.
    public func bootAssetReconciliation(
        environmentID: String
    ) async -> LinuxGuestStoppedReconciliation {
        let hasSession = sessions[environmentID] != nil
        let running = hasSession ? await (sessions[environmentID]?.handle.isRunning() ?? false) : false
        return LinuxGuestStoppedReconciliation(
            phase: running ? .running : .stopped,
            savedConfig: nil,
            launchGeneration: sessions[environmentID]?.generation,
            quarantined: quarantinedEnvironments.contains(environmentID),
            instanceRegistered: hasSession,
            engineRunning: running,
            operationActive: startingEnvironments.contains(environmentID)
                || teardownsInFlight.contains(environmentID)
                || isLifecycleTransactionInFlight(environmentID: environmentID)
                || isShapeChangeInFlight(environmentID: environmentID),
            probeConsistent: true
        )
    }

    /// Best-effort auto-adoption callback, injected IMMUTABLY at
    /// construction and invoked at the top of every guest start that names
    /// an image, BEFORE this start's boot-asset lease is taken: when the
    /// image's environments are all quietly stopped, a pending verified
    /// boot-pair update is adopted so THIS start boots it. Any refusal (a
    /// running sibling, an older/equal bundle, an explicit rollback record)
    /// silently defers to a later start; a running guest is never stopped to
    /// force an upgrade.
    ///
    /// The callback receives the registry as an argument instead of
    /// capturing it, so the registry → hook → service wiring can never form
    /// a retain cycle and the property is a `let` (no unsynchronized
    /// reconfiguration after publication).
    public typealias BootAssetAutoAdoptionHook =
        @Sendable (_ registry: LinuxGuestRegistry, _ imageID: String) async -> Void

    /// Barrier for a two-phase reconnect. While held the registry already
    /// runs the NEW resolver and every guest-booting entry is refused
    /// (`guestBusy`), giving the caller a gap to publish the matching
    /// global hooks with no start interleaving. `abort` restores the old
    /// resolver captured here.
    private final class ReconnectBarrier: @unchecked Sendable {
        let oldImages: any LinuxGuestImageResolving
        let oldRuntimeV2: (any LinuxGuestRuntimeV2Integrating)?

        init(oldImages: any LinuxGuestImageResolving, oldRuntimeV2: (any LinuxGuestRuntimeV2Integrating)?) {
            self.oldImages = oldImages
            self.oldRuntimeV2 = oldRuntimeV2
        }
    }
    private var reconnectBarrier: ReconnectBarrier?
    /// Monotonic identity of the active wiring (image resolver + Runtime v2
    /// substrate). Every swap and every abort-restore advances it, so an
    /// asynchronous share-map resolution that read the old substrate can
    /// detect the change before publishing a now-stale answer. The value is
    /// not persisted and carries no durability meaning.
    private var wiringGeneration: UInt64 = 0

    /// Phase 1 of a recoverable reconnect. Checks the idle invariants
    /// (running/starting/tearing-down guests and queued admissions), swaps in
    /// the new resolver and holds a barrier that refuses guest starts until
    /// `commitReconnect`. Returns false when not idle: nothing is changed and
    /// the caller must not publish.
    public func beginReconnect(
        images: any LinuxGuestImageResolving,
        runtimeV2: (any LinuxGuestRuntimeV2Integrating)?
    ) async -> Bool {
        // Synchronous pre-screen before any suspension.
        guard sessions.isEmpty,
              startingEnvironments.isEmpty,
              teardownsInFlight.isEmpty,
              reconnectBarrier == nil else {
            return false
        }
        // Querying queued admissions suspends: install the barrier FIRST so
        // actor reentrancy cannot admit a start while we await, and roll it
        // back when the queued check refuses. The captured resolver is the
        // live one, so an abort restores exactly it.
        let barrier = ReconnectBarrier(oldImages: self.images, oldRuntimeV2: self.runtimeV2)
        reconnectBarrier = barrier
        if let queued = await self.runtimeV2?.queuedStarts(), queued > 0 {
            abortReconnect()
            return false
        }
        // No suspension exists between this point and the swap, but re-check
        // every guard anyway: a future added await must not silently break
        // the invariant.
        guard sessions.isEmpty,
              startingEnvironments.isEmpty,
              teardownsInFlight.isEmpty,
              reconnectBarrier === barrier else {
            abortReconnect()
            return false
        }
        self.images = images
        self.runtimeV2 = runtimeV2
        wiringGeneration &+= 1
        return true
    }

    /// Phase 2: releases the barrier after the caller published the matching
    /// hooks. Guest starts are admitted again.
    public func commitReconnect() {
        reconnectBarrier = nil
    }

    /// Rolls a begin back without publishing: the old resolver is restored
    /// before the barrier lifts, so registry state is exactly as before.
    public func abortReconnect() {
        guard let barrier = reconnectBarrier else { return }
        self.images = barrier.oldImages
        self.runtimeV2 = barrier.oldRuntimeV2
        reconnectBarrier = nil
        // The substrate changed again (back to the captured one): a mapping
        // pass suspended across the abort must not publish an answer read
        // from the refused wiring.
        wiringGeneration &+= 1
    }

    /// True when a reconnect barrier blocks guest-booting entries.
    public var isReconnectBarrierActive: Bool { reconnectBarrier != nil }

    /// True when this service owns the environment as a Linux guest, running
    /// or not. Native environments (and unknown ids) answer false.
    public func owns(environmentID: String) async -> Bool {
        await environments.linuxGuestEnvironment(id: environmentID) != nil
    }

    /// Installs (or clears, with nil) the app's builder for the optional
    /// guest → host control bridge. Nonisolated and synchronous by design:
    /// the app assembles its services before any guest can start, and the
    /// builder is only invoked at session start — so nothing is advertised
    /// to a guest before a handler for its own shares exists.
    public nonisolated func installHostRequestHandlerFactory(
        _ factory: LinuxGuestHostRequestHandlerFactory?
    ) {
        hostRequestHandlerRegistry.install(factory)
    }

    /// True only when the owned guest is running and accepts new work.
    public func supports(environmentID: String) async -> Bool {
        guard let descriptor = await environments.linuxGuestEnvironment(id: environmentID) else {
            await stop(environmentID: environmentID)
            return false
        }
        guard descriptor.imageResolutionFailure == nil else { return false }
        return (try? await runningSessionForNewWork(environmentID: environmentID)) != nil
    }

    public func status(environmentID: String) async -> LinuxGuestStatus {
        let descriptor = await environments.linuxGuestEnvironment(id: environmentID)
        var imageInstalled: Bool?
        var imageFailure: String?
        var distributable: Bool?
        if let failure = descriptor?.imageResolutionFailure {
            imageInstalled = false
            imageFailure = failure
            distributable = false
        } else if let imageID = descriptor?.imageID, !imageID.isEmpty {
            imageInstalled = await images.linuxGuestImage(id: imageID) != nil
            imageFailure = await images.linuxGuestImageVerificationFailure(id: imageID)
            distributable = LinuxGuestImageDistributionCatalog.entry(id: imageID) != nil
            if let runtimeV2, await runtimeV2.isImageVerified(imageID: imageID) {
                // Runtime v2 verified truth: an image whose legacy directory
                // was moved aside by migration is still installed — a
                // verified (even running) guest can never report uninstalled.
                let resolverSawInstalled = imageInstalled == true
                imageInstalled = true
                if !resolverSawInstalled { imageFailure = nil }
            }
        }
        let admitted = guestReservations.count
        let reservedRAM = reservedGuestRAMMB
        let queued = await runtimeV2?.queuedStarts()
        let diskRepairRequired: Bool?
        if descriptor == nil {
            diskRepairRequired = nil
        } else if let runtimeV2 {
            diskRepairRequired = await runtimeV2.diskRepairRequired(environmentID: environmentID)
        } else {
            // The resident ARM64 disk is not a per-project delta. An absent
            // old recovery substrate is not evidence of a broken machine.
            diskRepairRequired = factory.usesResidentMachine ? false : nil
        }
        if let session = sessions[environmentID] {
            return LinuxGuestStatus(
                environmentID: environmentID,
                running: await session.handle.isRunning(),
                imageID: session.image.id,
                ramMB: limits.clampedRAMMB(session.descriptor.ramMB),
                startedAt: session.startedAt,
                lastError: descriptor?.imageResolutionFailure ?? lastErrors[environmentID],
                imageInstalled: imageInstalled,
                imageVerificationFailure: imageFailure,
                imageDistributable: distributable,
                lastResetSharedImpact: lastImpacts[environmentID],
                activeGuestCount: admitted,
                reservedGuestRAMMB: reservedRAM,
                networkStatus: session.networkStatus,
                diskResizeFailure: diskResizeFailures[environmentID],
                queuedGuestCount: queued,
                diskRepairRequired: diskRepairRequired
            )
        }
        return LinuxGuestStatus(
            environmentID: environmentID,
            running: false,
            imageID: descriptor.flatMap { $0.imageID.isEmpty ? nil : $0.imageID },
            ramMB: descriptor?.ramMB,
            lastError: descriptor?.imageResolutionFailure ?? lastErrors[environmentID],
            imageInstalled: imageInstalled,
            imageVerificationFailure: imageFailure,
            imageDistributable: distributable,
            lastResetSharedImpact: lastImpacts[environmentID],
            activeGuestCount: admitted,
            reservedGuestRAMMB: reservedRAM,
            diskResizeFailure: diskResizeFailures[environmentID],
            queuedGuestCount: queued,
            diskRepairRequired: diskRepairRequired,
            startupFailure: startupFailures[environmentID]
        )
    }

    /// Latest cumulative emulator-thread CPU sample for one environment; nil
    /// when no session exists or the session factory did not supply a sampler.
    public func emulatorThreadCPUSample(environmentID: String) -> LinuxGuestEmulatorCPUSample? {
        sessions[environmentID]?.handle.emulatorCPUSample()
    }

    /// VERIFIED repair of this environment's durable guest disk after a stop
    /// whose delta capture failed (the environment is repair-excluded and the
    /// complete working disk is preserved in quarantine). The Runtime v2
    /// substrate proves the preserved bytes — provenance (the exact boot base
    /// the capture would bind to) plus a full content digest — before
    /// capturing them into the environment delta and lifting the exclusion.
    ///
    /// Ownership: the repair holds the registry's per-environment lifecycle
    /// ownership AND the `teardownsInFlight` exclusion marker across EVERY
    /// await, exactly like a destructive teardown — the manager's
    /// serialization alone cannot protect a direct registry call, and actor
    /// reentrancy would otherwise admit a second concurrent restore, or a
    /// start the moment the first restore lifts the exclusion while its
    /// capture is still running. A live VM, an in-flight start, a stop, a
    /// shape change or another lifecycle transaction refuses; nothing is
    /// deleted and the quarantine is preserved on every failure path.
    public func restoreRepair(environmentID: String) async throws -> RuntimeV2Store.RepairResolutionReport {
        guard sessions[environmentID] == nil else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard !startingEnvironments.contains(environmentID) else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard teardownsInFlight.insert(environmentID).inserted else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        let lifecycleToken = nextLifecycleOperationToken()
        await acquireLifecycle(
            environmentID: environmentID, token: lifecycleToken, isShapeChange: false
        )
        defer {
            teardownsInFlight.remove(environmentID)
            releaseLifecycle(environmentID: environmentID, token: lifecycleToken)
        }
        // Revalidate after the await: the environment must still be quiet
        // before the verified restore runs (from here the actor interleaves
        // only at the substrate awaits, both under this ownership).
        guard sessions[environmentID] == nil,
              !startingEnvironments.contains(environmentID) else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard let runtimeV2 else {
            throw LinuxGuestError.invalidConfiguration(
                "this build has no Runtime v2 guest substrate; the preserved disk cannot be repaired here"
            )
        }
        let report = try await runtimeV2.restoreRepair(environmentID: environmentID)
        // The environment is repaired and stopped: the recorded failure that
        // blocked every start is resolved; clear it so the next status/start
        // reports truthfully. The quarantine entry itself is consumed by the
        // store's durable resolution record, never deleted here.
        lastErrors[environmentID] = nil
        lastImpacts[environmentID] =
            "repair restored environment \(environmentID): preserved bytes at \(report.preservedPath ?? "unknown") were proven and captured into the delta (generation \(report.restoredGeneration ?? 0))"
        FloeLogger(category: .tools).info(
            "Linux guest repair restored environment=\(environmentID) preservedPath=\(report.preservedPath ?? "-") generation=\(report.restoredGeneration ?? 0)"
        )
        return report
    }

    /// Guests currently holding an admission slot. Running sessions and starts
    /// in flight both count.
    public var activeGuestCount: Int { guestReservations.count }

    /// Environment ids that currently hold guest capacity: running sessions,
    /// starts in flight (the reservation is published before the VM boots)
    /// and quarantined survivors of a failed stop (their slot stays owned so
    /// no new guest ever boots on that disk). This — not `guestIsRunning` —
    /// is the arbiter's activity truth: a starting or stop-quarantined VM
    /// has no running vCPU yet still owns real memory and its disk.
    public var environmentsWithGuestActivity: [String] {
        guestReservations.keys.sorted()
    }

    /// Authoritative runtime identity of one environment's session, for the
    /// metrics sampler's `runtimeIdentityProvider` seam. A fresh `runtimeID`
    /// is minted per Runtime v2 start, and `launchGeneration` is this
    /// session's own minted generation (bumped on every registration,
    /// replacement, confirmed removal or quarantine), so both distinguish a
    /// restart from the previous launch even for the same environment. The
    /// generation is the registry's real per-start identity — never a
    /// locally incremented UI guess and never an invented value; a missing
    /// session answers an all-nil identity.
    public func runtimeIdentity(environmentID: String) async -> LinuxGuestRuntimeIdentity {
        guard let session = sessions[environmentID] else {
            return LinuxGuestRuntimeIdentity()
        }
        return LinuxGuestRuntimeIdentity(
            runtimeID: session.runtimeID,
            launchGeneration: session.generation
        )
    }

    /// Authoritative state of every session this service owns (running, and
    /// quarantined survivors of a failed stop): identity, liveness and the
    /// granted shape. Stopped is not deleted: callers must pair this with
    /// `owns(environmentID:)` (environment existence) rather than treating a
    /// missing entry as a deleted environment.
    public func runtimeStates() async -> [LinuxGuestRuntimeState] {
        var states: [LinuxGuestRuntimeState] = []
        for (environmentID, session) in sessions {
            states.append(
                LinuxGuestRuntimeState(
                    environmentID: environmentID,
                    identity: LinuxGuestRuntimeIdentity(
                        runtimeID: session.runtimeID,
                        launchGeneration: session.generation
                    ),
                    running: await session.handle.isRunning(),
                    ramMB: limits.clampedRAMMB(session.descriptor.ramMB),
                    vcpus: (try? releasePolicy.resolve(
                        requestedVCPUs: session.descriptor.vcpus
                    ))?.count ?? 1,
                    startedAt: session.startedAt
                )
            )
        }
        return states.sorted { $0.environmentID < $1.environmentID }
    }

    /// Owner facts for the fixed legacy-recovery-domain evidence collector.
    /// Complete in-memory snapshot of every start/session/teardown/lifecycle
    /// owner this registry knows. The collector ignores these facts when the
    /// factory owns the resident ARM64 machine (that machine is a different,
    /// composed path and is never stopped by legacy recovery maintenance).
    public func maintenanceOwnerEvidence() -> RuntimeV2MaintenanceRegistryEvidence {
        RuntimeV2MaintenanceRegistryEvidence(
            usesResidentMachine: factory.usesResidentMachine,
            startingEnvironments: startingEnvironments.sorted(),
            activeSessions: sessions.keys.sorted(),
            quarantinedEnvironments: quarantinedEnvironments.sorted(),
            teardownsInFlight: teardownsInFlight.sorted(),
            pendingStops: pendingStops.sorted(),
            sharedStarts: sharedStarts.keys.sorted(),
            lifecycleTransactions: lifecycleTransactions.keys.sorted(),
            lifecycleLocks: lifecycleLocks.keys.sorted(),
            unknownOwnerState: false,
            isComplete: true
        )
    }

    /// Interactive PTY sessions currently open inside one environment's
    /// guest. The registry owns the session table, so a number is a real
    /// measurement (zero included); an environment this service does not own
    /// answers nil, never a fabricated zero.
    public func activeSessionCount(environmentID: String) async -> Int? {
        guard await environments.linuxGuestEnvironment(id: environmentID) != nil else {
            return nil
        }
        return terminalSessions.values.lazy.filter { $0.environmentID == environmentID }.count
    }

    /// Guest RAM (MB) reserved by the guests above.
    public var reservedGuestRAMMB: Int { guestReservations.values.reduce(0, +) }

    /// Bounded admission: refuses a new guest (before any VM or disk copy is
    /// created) when the per-device guest count or RAM budget is used up.
    /// Running guests are never killed to make room and this never waits for
    /// a slot to free up; the caller gets an actionable error instead.
    private func reserveGuestCapacity(environmentID: String, ramMB: Int) throws {
        if guestReservations[environmentID] != nil { return }
        if guestReservations.count >= limits.maxActiveGuests {
            throw LinuxGuestError.capacityReached(
                detail: "this device already runs \(guestReservations.count) Linux guests (limit \(limits.maxActiveGuests), \(reservedGuestRAMMB) MB of \(limits.maxGuestRAMMB) MB reserved); stop a guest before starting another"
            )
        }
        let total = reservedGuestRAMMB + ramMB
        guard total <= limits.maxGuestRAMMB else {
            throw LinuxGuestError.capacityReached(
                detail: "starting a \(ramMB) MB guest would reserve \(total) MB of the \(limits.maxGuestRAMMB) MB device guest RAM budget; \(reservedGuestRAMMB) MB is already reserved by \(guestReservations.count) guest(s). Stop a guest or lower the requested RAM"
            )
        }
        guestReservations[environmentID] = ramMB
        publishReservation(environmentID: environmentID, ramMB: ramMB)
    }

    /// Publishes the admitted guest RAM to the process-wide reservation
    /// registry so the local-model memory preflight subtracts a running
    /// guest's budget instead of admitting a model on top of pages the OS has
    /// not charged yet. FloeExecution owns the reservation; FloeCore only
    /// carries the number.
    private func publishReservation(environmentID: String, ramMB: Int?) {
        let bytes = Int64(max(0, ramMB ?? 0)) * 1_048_576
        ResidentMemoryReservations.set(id: "linux-guest:" + environmentID, bytes: bytes)
    }

    /// Releases the published reservation for one environment.
    private func clearReservation(environmentID: String) {
        ResidentMemoryReservations.clear(id: "linux-guest:" + environmentID)
    }

    /// Mints the identity of the next owned session.
    private func nextSessionGeneration() -> UInt64 {
        sessionGenerationCounter &+= 1
        return sessionGenerationCounter
    }

    /// One evaluated loopback-provisioning frame, keyed by the session
    /// generation it ran for.
    private struct LinuxGuestLoopbackProvisioningRecord: Sendable {
        var generation: UInt64
        var outcome: LinuxGuestLoopbackProvisioningOutcome
    }

    /// Mints the owner token for the next lifecycle operation.
    private func nextLifecycleOperationToken() -> UInt64 {
        lifecycleOperationTokenCounter &+= 1
        return lifecycleOperationTokenCounter
    }

    /// True while a shape/RAM change owns the environment's lifecycle lock.
    private func isShapeChangeInFlight(environmentID: String) -> Bool {
        lifecycleLocks[environmentID]?.ownerIsShapeChange == true
    }

    /// True while an explicit hard-restart transaction owns the environment's
    /// lifecycle lock. Every direct start/command/terminal/shape-change entry
    /// point refuses while this holds.
    private func isLifecycleTransactionInFlight(environmentID: String) -> Bool {
        lifecycleTransactions[environmentID] != nil
    }

    /// Liveness is observable while stopping, but does not admit new work.
    /// Recheck both ownership and the fence after isRunning suspends so a
    /// caller cannot attach to a session that began stopping during the probe.
    private func runningSessionForNewWork(environmentID: String) async throws -> Session {
        try requireGuestWorkAdmission(environmentID: environmentID)
        guard let session = sessions[environmentID], await session.handle.isRunning() else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        try requireGuestWorkAdmission(environmentID: environmentID)
        guard sessions[environmentID]?.generation == session.generation else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        return session
    }

    private func requireGuestWorkAdmission(environmentID: String) throws {
        guard !restoringInitialState, !teardownsInFlight.contains(environmentID),
              !isLifecycleTransactionInFlight(environmentID: environmentID),
              !isShapeChangeInFlight(environmentID: environmentID) else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
    }

    /// FIFO acquire of the environment's lifecycle lock. The token identifies
    /// the owner, so a late release can never free another operation's lock.
    private func acquireLifecycle(
        environmentID: String,
        token: UInt64,
        isShapeChange: Bool
    ) async {
        if var lock = lifecycleLocks[environmentID] {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                lock.waiters.append(
                    LifecycleWaiter(
                        token: token, isShapeChange: isShapeChange, continuation: continuation
                    )
                )
                lifecycleLocks[environmentID] = lock
            }
            return
        }
        lifecycleLocks[environmentID] = LifecycleLock(
            ownerToken: token, ownerIsShapeChange: isShapeChange, waiters: []
        )
    }

    /// Releases the lifecycle lock, handing it to the next waiter in arrival
    /// order. A stale token is ignored: it cannot free another owner's lock.
    private func releaseLifecycle(environmentID: String, token: UInt64) {
        guard var lock = lifecycleLocks[environmentID], lock.ownerToken == token else { return }
        guard !lock.waiters.isEmpty else {
            lifecycleLocks[environmentID] = nil
            return
        }
        let next = lock.waiters.removeFirst()
        lock.ownerToken = next.token
        lock.ownerIsShapeChange = next.isShapeChange
        lifecycleLocks[environmentID] = lock
        next.continuation.resume()
    }

    /// True when the environment's owned session is still the generation a
    /// suspended operation captured: it is false after a stop removed or
    /// re-quarantined that handle and after a replacement start registered a
    /// new one.
    private func isCurrentSession(environmentID: String, generation: UInt64) -> Bool {
        sessions[environmentID]?.generation == generation
    }

    /// Internal lifecycle diagnostics (not public API). The deterministic
    /// interleaving tests use this predicate to drive a stop into a parked
    /// shape change instead of sleeping.
    struct LifecycleDiagnostics: Sendable, Equatable {
        var startInFlight: Bool
        var teardownInFlight: Bool
        var shapeChangeInFlight: Bool
        /// An explicit hard-restart transaction owns the environment's
        /// lifecycle lock.
        var transactionInFlight: Bool
    }

    func lifecycleDiagnostics(environmentID: String) -> LifecycleDiagnostics {
        LifecycleDiagnostics(
            startInFlight: startingEnvironments.contains(environmentID),
            teardownInFlight: teardownsInFlight.contains(environmentID),
            shapeChangeInFlight: isShapeChangeInFlight(environmentID: environmentID),
            transactionInFlight: isLifecycleTransactionInFlight(environmentID: environmentID)
        )
    }

    /// Runs the result-carrying stop through the existential. Since C3,
    /// `completeStopResult` is a REQUIREMENT of
    /// `LinuxGuestRuntimeV2Integrating` (with a compatible default for legacy
    /// conformers), so the concrete integrator's real outcome — including
    /// `retainedForRepair` — is always reached here; the former
    /// `LinuxGuestRuntimeV2StopOutcomeReporting` adapter is folded into the
    /// protocol and deleted. Conformers that only implement the legacy void
    /// `completeStop` keep the truth-conservative `.unknown` default.
    private func runtimeV2StopOutcome(
        _ runtimeV2: any LinuxGuestRuntimeV2Integrating,
        environmentID: String,
        runtimeID: String,
        imageID: String,
        clean: Bool,
        filesystemSynchronized: Bool = true
    ) async -> RuntimeV2StopOutcome {
        if clean {
            return await runtimeV2.completeStoppedGuestResult(
                environmentID: environmentID, runtimeID: runtimeID, imageID: imageID,
                filesystemSynchronized: filesystemSynchronized)
        }
        return await runtimeV2.completeStopResult(
            environmentID: environmentID, runtimeID: runtimeID, imageID: imageID, clean: clean
        )
    }

    /// Consumes Runtime v2's result-carrying stop (C2 `completeStopResult`). A
    /// stop whose delta capture failed is NEVER reported as a clean save: the
    /// environment surfaces repair-required (the store already refuses a fresh
    /// boot over the retained disk) and the caller must not claim "saved",
    /// "destroyed" or a normal restart. Returns true only when the stop may be
    /// reported as a clean, persisted shutdown.
    @discardableResult
    private func recordStopOutcome(
        _ outcome: RuntimeV2StopOutcome,
        environmentID: String,
        action: String,
        runtimeID: String
    ) -> Bool {
        switch outcome {
        case .captured, .noWorkingDisk, .unknown:
            return true
        case .retainedForRepair(let reason):
            lastErrors[environmentID] = "the guest stopped but its state could NOT be saved: \(reason)"
            lastImpacts[environmentID] =
                "\(action): \(environmentID) stopped, but its state was NOT saved cleanly; the working disk is retained for repair and a normal restart is refused until the repair completes"
            FloeLogger(category: .tools).error(
                "Linux guest stop persistence failed environment=\(environmentID) runtime=\(runtimeID): \(reason)"
            )
            return false
        case .notStopped:
            // The VM/threads were not confirmed stopped: the disk, lease and
            // slot stay owned and the existing quarantine message (set by the
            // caller) stays authoritative. Never claimed saved.
            if lastErrors[environmentID] == nil {
                lastErrors[environmentID] =
                    "the guest stop did not confirm; the working disk and lease are retained for recovery"
            }
            return false
        case .deferredForMaintenance(let reason):
            // The VM stopped, but a live exclusive maintenance claim owns the
            // legacy recovery domain. The complete working disk and lease stay
            // owned for a later verified capture; nothing is claimed saved.
            lastErrors[environmentID] =
                "the guest stopped but its disk capture was deferred: \(reason)"
            lastImpacts[environmentID] =
                "\(action): \(environmentID) stopped; its working disk and lease were retained because legacy recovery maintenance is active"
            FloeLogger(category: .tools).warning(
                "Linux guest stop capture deferred environment=\(environmentID) runtime=\(runtimeID)"
            )
            return false
        }
    }

    /// Starts the environment's guest. Returns false when the environment is
    /// not a Linux guest this service owns.
    @discardableResult
    public func start(environmentID: String, taskID: String?) async throws -> Bool {
        try await start(environmentID: environmentID, taskID: taskID, explicitShape: nil)
    }

    /// Starts the guest, optionally at an explicit typed shape supplied by the
    /// lifecycle start/restart path. The explicit shape is merged onto the
    /// resolved descriptor (it never comes from a loose request string) and is
    /// admitted strictly under the release gate; nil keeps the worker default.
    public func start(
        environmentID: String,
        taskID: String?,
        explicitShape: GuestResourceRequest?,
        offerImageUpdate: Bool = true
    ) async throws -> Bool {
        let selected = await environments.linuxGuestEnvironment(id: environmentID)
        if let failure = selected?.imageResolutionFailure {
            // A valid retained disk whose exact older trusted component is
            // currently absent (v1 adopted by v2) is still a KNOWN old
            // environment: ask before re-downloading that old component. An
            // unknown origin keeps the existing repair route with no prompt of
            // its own (its imageID is not a catalog entry).
            if offerImageUpdate {
                try await requestStartupImageDecision(
                    environmentID: environmentID,
                    imageID: selected?.imageID ?? "",
                    repairPending: true
                )
            }
            lastErrors[environmentID] = failure
            throw LinuxGuestError.imageNotQualified(environmentID: environmentID, reason: failure)
        }
        let imageID = selected?.imageID
        // Cold-start consent happens before the boot-asset lease and before
        // any admission, so a chosen upgrade never waits inside this start.
        if offerImageUpdate {
            try await requestStartupImageDecision(environmentID: environmentID, imageID: imageID ?? "")
        }
        return try await bootAssetStart(imageID: imageID, environmentID: environmentID, taskID: taskID) {
            try await self.startGated(
                environmentID: environmentID,
                taskID: taskID,
                explicitShape: explicitShape
            )
        }
    }

    /// The one boot-asset entry every REAL start path funnels through (the
    /// ordinary start and the hard-restart transaction's replacement start):
    /// best-effort boot-pair auto-adoption BEFORE any lease exists (its
    /// exclusive pass serializes against OTHER starts' leases and its quiet
    /// gate sees this environment as not-yet-running), then the start lease
    /// held from before boot-path resolution until the session is registered,
    /// so an adoption/rollback commit can never interleave with this start
    /// (see LinuxGuestBootAssetGate). Descriptor-less environments take no
    /// lease and run no adoption step: they cannot boot this image and never
    /// race its commits.
    private func bootAssetStart<T: Sendable>(
        imageID: String?,
        environmentID: String,
        taskID: String?,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        guard let imageID, !imageID.isEmpty else {
            return try await withBootProgress(taskID: taskID, operation: operation)
        }
        if let hook = bootAssetAutoAdoption {
            await hook(self, imageID)
        }
        return try await bootAssetGate.withStartLease(
            imageID: imageID,
            environmentID: environmentID
        ) {
            try await self.withBootProgress(taskID: taskID, operation: operation)
        }
    }

    /// All physical boot paths, including replacement sessions inside a
    /// lifecycle transaction, report progress without changing their leases.
    fileprivate func withBootProgress<T: Sendable>(
        taskID: String?, operation: @Sendable () async throws -> T
    ) async throws -> T {
        let waiter = UUID()
        // Interactive shell opens deliberately have no transient task owner. They
        // still have a dispatch identity for progress, unlike user-opened terminals.
        let origin = ToolProgressOrigin.current
        let waitingRun = taskID == nil ? origin?.runID : taskID.flatMap(UUID.init(uuidString:))
        guard factory.usesResidentMachine, let runID = waitingRun else {
            return try await operation()
        }
        sharedBootWaiters[waiter] = BootWaiter(runID: runID, origin: origin?.runID == runID ? origin : nil)
        defer { removeBootWaiter(waiter) }
        return try await withTaskCancellationHandler(operation: operation) {
            // A cancelled follower withdraws only its own display subscription.
            Task { await self.removeBootWaiter(waiter) }
        }
    }

    private func startGated(
        environmentID: String,
        taskID: String?,
        explicitShape: GuestResourceRequest?
    ) async throws -> Bool {
        if let pending = sharedStarts[environmentID] {
            // Joining never changes the creator's requested resources.
            if let explicitShape, pending.shape != explicitShape {
                throw LinuxGuestError.guestBusy(environmentID: environmentID)
            }
            let result = try await pending.task.value
            try Task.checkCancellation()
            return result
        }
        let id = UUID()
        let task = Task { try await self.start(environmentID: environmentID,
            taskID: taskID, explicitShape: explicitShape, transactionToken: nil) }
        sharedStarts[environmentID] = (id, explicitShape, task)
        defer { if sharedStarts[environmentID]?.id == id { sharedStarts.removeValue(forKey: environmentID) } }
        let result = try await task.value
        try Task.checkCancellation()
        return result
    }

    private func removeBootWaiter(_ waiter: UUID) {
        sharedBootWaiters.removeValue(forKey: waiter)
    }

    /// The body of `start`. `transactionToken` is set only by a hard
    /// restart's own replacement start: the transaction already owns the
    /// environment's lifecycle lock, so its shape-change refusal is skipped
    /// for exactly that token while every other guard still applies.
    private func start(
        environmentID: String,
        taskID: String?,
        explicitShape: GuestResourceRequest?,
        transactionToken: UInt64?
    ) async throws -> Bool {
        try Task.checkCancellation()
        let inTransaction = transactionToken != nil
            && lifecycleTransactions[environmentID] == transactionToken
        if reconnectBarrier != nil {
            // A reconnect is between resolver swap and hook publication.
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard !restoringInitialState else { throw LinuxGuestError.guestBusy(environmentID: environmentID) }
        guard var descriptor = await environments.linuxGuestEnvironment(id: environmentID) else {
            return false
        }
        if let failure = descriptor.imageResolutionFailure {
            lastErrors[environmentID] = failure
            throw LinuxGuestError.imageNotQualified(environmentID: environmentID, reason: failure)
        }
        if factory.usesResidentMachine, let saved = factory.preferredSharedConfiguration {
            descriptor.vcpus = saved.vcpus
            descriptor.ramMB = saved.memoryMB
            if let explicitShape,
               explicitShape.vcpus.count != saved.vcpus || explicitShape.memory.mb != saved.memoryMB {
                throw LinuxGuestError.invalidConfiguration("Change CPU and memory in the shared runtime settings")
            }
        } else if let saved = factory.preferredSharedConfiguration
            ?? LinuxGuestLifecycleConfig.load(from: descriptor.writableDirectory) {
            if descriptor.vcpus == nil { descriptor.vcpus = saved.vcpus }
            if descriptor.ramMB == nil { descriptor.ramMB = saved.memoryMB }
        }
        if let explicitShape {
            // Carry the explicit lifecycle request onto the descriptor so it
            // reaches typed admission; the environment provider's own values
            // are not consulted for this start.
            descriptor.vcpus = explicitShape.vcpus.count
            descriptor.ramMB = explicitShape.memory.mb
        }
        if teardownsInFlight.contains(environmentID) {
            throw LinuxGuestError.stopFailed(
                environmentID: environmentID,
                detail: "a stop is still in progress; this environment's disk is not reused until it finishes"
            )
        }
        if quarantinedEnvironments.contains(environmentID) {
            // The previous VM never confirmed its stop: booting another VM on
            // the same writable disk would corrupt it. Retry stopGuest.
            throw LinuxGuestError.stopFailed(
                environmentID: environmentID,
                detail: "the previous guest is still running after a failed stop; retry stopGuest and wait for it to succeed, nothing was started"
            )
        }
        if !inTransaction, isShapeChangeInFlight(environmentID: environmentID) {
            // A shape/RAM change — or a hard-restart transaction, which owns
            // the same lock — is between its stop and its restart on this
            // environment: the VM is intentionally down and its handle is
            // owned by that operation. Starting here would either fight the
            // restart or register a handle the operation would then
            // overwrite; the caller is refused.
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        if let existing = sessions[environmentID], await existing.handle.isRunning() {
            return true
        }
        if sessions[environmentID] != nil {
            if inTransaction {
                // The transaction already owns the lifecycle lock: the normal
                // teardown's lock acquisition would deadlock. Tear the dead
                // handle down inline with the same destructive body.
                await performLockedTeardown(environmentID: environmentID, action: "restart")
            } else {
                // A dead handle from an earlier run: release its channel and
                // admission slot before this start replaces it, so a stale VM
                // is never double-counted.
                await teardown(environmentID: environmentID, action: "restart")
            }
        }
        // Re-check under no suspension: a lifecycle transaction/reshape may
        // have acquired the environment while this start was waiting above.
        // With the check performed synchronously before the in-flight marker
        // is inserted, a transaction can neither begin after this check (its
        // `startingEnvironments` drain would then see the marker) nor before
        // it without being observed here.
        if !inTransaction, isShapeChangeInFlight(environmentID: environmentID) {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        // Own the environment's start from BEFORE the heavy-runtime wait so a
        // stop that lands while this start is queued for inference idle (or
        // for an unverified resident model) reaches it: teardown sees the
        // in-flight start, records the stop and cancels the queued admission
        // instead of mistaking it for "nothing to stop" and letting the
        // guest boot later.
        try Task.checkCancellation()
        guard startingEnvironments.insert(environmentID).inserted else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        startupFailures[environmentID] = nil
        pendingStops.remove(environmentID)
        var sessionRegistered = false
        var quarantinedByFailure = false
        var admissionOwned = false
        var shareAccessLease: LinuxGuestShareAccessLease?
        defer {
            startingEnvironments.remove(environmentID)
            pendingStops.remove(environmentID)
            // Only a start that actually published an admission reservation
            // releases one — later failures release exactly this start's
            // slot, while an early refusal (or a quarantined environment
            // checked above) never clears another owner's reservation. A
            // failed start whose VM refused to stop keeps its reservation:
            // the quarantined session still owns the environment's disk.
            if !sessionRegistered, !quarantinedByFailure, admissionOwned {
                guestReservations[environmentID] = nil
                clearReservation(environmentID: environmentID)
            }
            // The lease is a one-shot reference: whoever transferred it to a
            // session must have cleared this local, and releasing here is
            // idempotent even when a race already released it.
            shareAccessLease?.release()
            shareAccessLease = nil
            // A start that did not register or quarantine a session never owns
            // the disk any more; dropping the last reference releases the
            // domain use. A transferred claim is no longer in this map.
            pendingMaintenanceUses[environmentID] = nil
        }

        // Acquire this start's domain use BEFORE any heavy admission/disk
        // await. The defer above already owns the in-flight marker, so a failed
        // acquisition removes it exactly like every later start failure. The
        // local claim transfers to the registered session (or the quarantined
        // survivor) and is dropped on every other exit, so a maintenance
        // acquisition and a pending start cannot both win.
        if let runtimeV2, !factory.usesResidentMachine, pendingMaintenanceUses[environmentID] == nil {
            do {
                pendingMaintenanceUses[environmentID] = try await runtimeV2.beginMaintenanceSharedUse(
                    environmentID: environmentID, purpose: "guest-start"
                )
            } catch {
                lastErrors[environmentID] = error.localizedDescription
                throw LinuxGuestError.guestBusy(environmentID: environmentID)
            }
        }
        // Durable 9P share access: acquired once per boot, before any share is
        // prepared, and owned by the session that registers (or by a
        // quarantined survivor). A known external workspace whose grant can
        // no longer be established throws here — the VM must not boot with a
        // scope-free share of a folder the host cannot read.
        shareAccessLease = try await environments.acquireShareAccess(
            environmentID: environmentID,
            descriptor: descriptor
        )
        // Linux and the on-device MLX runtime share one heavy-memory budget:
        // the arbiter admits this start atomically with its idle check (a
        // racing local-model probe sees the pending start, never an empty
        // snapshot), queues it behind an active session or an unverified
        // resident model, and verifies the model's physical release before
        // the queue is released. The registration release is installed
        // before the await, so even a cancelled wait cannot leak a
        // pending-start registration.
        defer { HeavyRuntimeArbiter.shared.releaseLinuxStart(environmentID: environmentID) }
        try await HeavyRuntimeArbiter.shared.waitForLocalInferenceIdle(registeringStart: environmentID)
        if pendingStops.remove(environmentID) != nil {
            // The stop landed while this start was queued; nothing was
            // booted and the defer above releases the admission.
            throw LinuxGuestError.startFailed("the guest start was stopped before it completed")
        }

        // Admission. Runtime v2 (when configured) admits through the pool on
        // all three axes (vCPU/RAM/VM): at most four VMs run and further
        // starts queue — cancellable, with a bounded wait — instead of
        // failing immediately. The release gate is applied while the loose
        // descriptor values become a typed request: an explicit request for a
        // count outside the qualified ladder fails with an actionable error
        // BEFORE any disk work, while an auto plan that explicitly authorized
        // a single-core floor is admitted at one hart with an honest recorded
        // downgrade. The legacy path keeps the bounded refusal. Either way the
        // budget is bound here, before the image is verified and before any
        // disk work, so a refusal never touches the environment's persistent
        // disk.
        //
        // SMP engine capability is never the release authority: only the
        // pool's GuestReleaseShapePolicy is. A second hart is granted only
        // when the VERIFIED image manifest also proves SMP (its kernel and
        // firmware are the S0–S4-verified CONFIG_SMP pair); an image without
        // that proof is refused (strict) or downgraded (authorized) by the
        // pool's image gate, never silently booted as dual.
        var admission: RuntimeV2Admission?
        var grantedVCPUs: Int?
        do {
            if factory.usesResidentMachine {
                guard guestReservations.count < 8 else {
                    throw LinuxGuestError.capacityReached(detail: "All shared runtime project sessions are in use")
                }
                // Project admission is not a second physical VM/RAM charge.
                // The resident owner publishes the physical allocation once.
                guestReservations[environmentID] = 0
                admissionOwned = true
            } else if let runtimeV2 {
                let runtimeID = Self.makeRuntimeID(environmentID: environmentID)
                let requestedShape = try Self.typedStartShape(
                    descriptor: descriptor,
                    clampedRAMMB: limits.clampedRAMMB(descriptor.ramMB),
                    releasePolicy: releasePolicy,
                    explicitOrigin: explicitShape != nil ? .userSpecified : nil
                )
                // A descriptor start is either an explicit persisted choice
                // (strict: an unqualified second core must fail, never boot
                // one silently) or the nil worker default, which already
                // resolves to one hart. A genuine advisory plan that asked
                // for two harts reaches acquireShape as a typed
                // `.recommendation` request with the caller's OWN
                // `.authorized(vcpuFloor: .one)` policy; the pool records
                // that downgrade. It is never invented here from a loose int.
                let downgrade: GuestShapeDowngradePolicy
                switch requestedShape.origin {
                case .recommendation:
                    downgrade = .authorized(vcpuFloor: .one, memoryFloor: .m256)
                case .environmentPolicy, .userSpecified, .workerDefault:
                    downgrade = .strict
                }
                // The SMP gate inside acquireShape evaluates the manifest of
                // exactly the image this descriptor will boot — the pool must
                // never admit (or refuse) a second hart based on an image the
                // guest is not going to boot.
                let granted = try await runtimeV2.acquireShape(
                    environmentID: environmentID,
                    runtimeID: runtimeID,
                    imageID: descriptor.imageID,
                    request: requestedShape,
                    downgrade: downgrade
                )
                admission = RuntimeV2Admission(
                    runtimeID: granted.runtimeID,
                    ramMB: granted.ramMB,
                    downgraded: granted.downgraded
                )
                grantedVCPUs = granted.vcpus
                guestReservations[environmentID] = granted.ramMB
                admissionOwned = true
                publishReservation(environmentID: environmentID, ramMB: granted.ramMB)
            } else {
                try reserveGuestCapacity(
                    environmentID: environmentID,
                    ramMB: limits.clampedRAMMB(descriptor.ramMB)
                )
                admissionOwned = true
            }
            try await performStart(
                environmentID: environmentID,
                descriptor: descriptor,
                taskID: taskID,
                admission: admission,
                grantedVCPUs: grantedVCPUs,
                shareAccessLease: &shareAccessLease,
                sessionRegistered: &sessionRegistered,
                quarantinedByFailure: &quarantinedByFailure
            )
            if !factory.usesResidentMachine, let directory = descriptor.writableDirectory {
                let configured = LinuxGuestLifecycleConfig(
                    vcpus: grantedVCPUs ?? descriptor.vcpus ?? 1,
                    memoryMB: admission?.ramMB ?? limits.clampedRAMMB(descriptor.ramMB)
                )
                do { try configured.save(to: directory) }
                catch { lastErrors[environmentID] = "Guest started, but its launch configuration could not be saved: \(error.localizedDescription)" }
            }
        } catch {
            if let runtimeV2, let admission {
                if quarantinedByFailure {
                    // The VM survived a failed start/stop: the working disk,
                    // the lease and the pool slot stay owned, exactly like
                    // the legacy quarantine reservation.
                    let outcome = await runtimeV2StopOutcome(
                        runtimeV2, environmentID: environmentID, runtimeID: admission.runtimeID,
                        imageID: descriptor.imageID, clean: false
                    )
                    recordStopOutcome(
                        outcome, environmentID: environmentID, action: "start cleanup",
                        runtimeID: admission.runtimeID
                    )
                } else if !sessionRegistered {
                    let outcome = await runtimeV2StopOutcome(
                        runtimeV2, environmentID: environmentID, runtimeID: admission.runtimeID,
                        imageID: descriptor.imageID, clean: true
                    )
                    recordStopOutcome(
                        outcome, environmentID: environmentID, action: "start cleanup",
                        runtimeID: admission.runtimeID
                    )
                    await runtimeV2.releaseSlot(
                        environmentID: environmentID, runtimeID: admission.runtimeID
                    )
                }
            }
            throw error
        }
        return true
    }

    /// Runtime v2 working-directory identifier (runtime/vm/<runtimeID>).
    private static func makeRuntimeID(environmentID: String) -> String {
        "rt-\(environmentID)-\(UUID().uuidString.lowercased().prefix(8))"
    }

    /// Converts a descriptor's loose shape into the typed request under the
    /// AUTHORITATIVE release gate (B4). The descriptor carries no trustworthy
    /// auto/explicit provenance, so the distinction is structural:
    ///  * `vcpus == nil` is the worker/auto default — one hart (origin
    ///    `.workerDefault`); no downgrade is implied or recorded because no
    ///    larger shape was ever requested.
    ///  * `vcpus != nil` is an EXPLICIT persisted choice (environment policy,
    ///    manifest or user) and is admitted strictly: a count outside the
    ///    release ladder throws `releaseShapeUnsupported`, and a malformed
    ///    count (0, six, …) throws an invalid-configuration error — never
    ///    clamped onto another shape. Whether a second hart is really granted
    ///    still requires the verified image's SMP proof at the pool's image
    ///    gate.
    /// A genuine automatic recommendation (GuestResourceAdvisory) that
    /// planned two harts reaches `acquireShape` as a TYPED
    /// `GuestResourceRequest(origin: .recommendation)` whose caller chooses
    /// the authorized single-core floor; that recorded downgrade is granted
    /// by the pool/integrator, never invented here from a loose integer.
    private static func typedStartShape(
        descriptor: LinuxGuestEnvironmentDescriptor,
        clampedRAMMB: Int,
        releasePolicy: GuestReleaseShapePolicy,
        explicitOrigin: GuestRequestOrigin? = nil
    ) throws -> GuestResourceRequest {
        let memory = GuestMemoryMiB.smallestHolding(max(0, clampedRAMMB)) ?? .m2048
        guard let requestedVCPUs = descriptor.vcpus else {
            return GuestResourceRequest(vcpus: .one, memory: memory, origin: .workerDefault)
        }
        let vcpus: GuestVCPUCount
        do {
            vcpus = try releasePolicy.resolve(requestedVCPUs: requestedVCPUs)
        } catch GuestReleaseShapeError.invalidVCPUCount {
            throw LinuxGuestError.invalidConfiguration(
                "the guest descriptor for \(descriptor.id) carries an invalid core count \(requestedVCPUs); no guest was started"
            )
        } catch GuestReleaseShapeError.unsupportedReleaseVCPUCount {
            throw LinuxGuestError.releaseShapeUnsupported(
                requested: requestedVCPUs,
                maximum: releasePolicy.maximumSupportedVCPUs
            )
        }
        return GuestResourceRequest(
            vcpus: vcpus,
            memory: memory,
            origin: explicitOrigin ?? .environmentPolicy
        )
    }

    /// The body of `start` once admission is granted. Split out so every
    /// failure path funnels through the admission cleanup in `start`.
    private func performStart(
        environmentID: String,
        descriptor: LinuxGuestEnvironmentDescriptor,
        taskID: String?,
        admission: RuntimeV2Admission?,
        grantedVCPUs: Int?,
        shareAccessLease: inout LinuxGuestShareAccessLease?,
        sessionRegistered: inout Bool,
        quarantinedByFailure: inout Bool
    ) async throws {
        guard let image = await images.linuxGuestImage(id: descriptor.imageID) else {
            let reason = "no guest image manifest for id '\(descriptor.imageID)'"
            lastErrors[environmentID] = reason
            throw LinuxGuestError.imageNotQualified(environmentID: environmentID, reason: reason)
        }
        // Digest verification is the gate that makes a manifest's `qualified`
        // flag meaningful: a hand-written flag with no matching artifact bytes
        // is rejected here, before any VM is created.
        if let failure = await images.linuxGuestImageVerificationFailure(id: descriptor.imageID) {
            lastErrors[environmentID] = failure
            startupFailures[environmentID] = .init(reason: .imageVerification, imageID: descriptor.imageID)
            throw LinuxGuestError.imageNotQualified(environmentID: environmentID, reason: failure)
        }

        // Boot artifacts resolve against the Runtime v2 expanded (verified,
        // rebuildable) image directory when the substrate is configured,
        // else against the legacy images root.
        let imageDirectory: URL?
        if let runtimeV2 {
            imageDirectory = try await runtimeV2.expandedImageDirectory(imageID: descriptor.imageID)
        } else {
            imageDirectory = images.imageRoot?.appendingPathComponent(descriptor.imageID, isDirectory: true)
        }
        if let failure = image.qualificationFailure(imageDirectory: imageDirectory) {
            lastErrors[environmentID] = failure
            startupFailures[environmentID] = .init(reason: .imageVerification, imageID: descriptor.imageID)
            throw LinuxGuestError.imageNotQualified(environmentID: environmentID, reason: failure)
        }

        // The verified manifest is not what the C engine can boot: its paths
        // are relative to the image directory (the app has no usable cwd) and
        // its disk is the shared, immutable base. Runtime v2 boots from a
        // working disk materialized under the temporary runtime/vm/<runtimeID>
        // (verified base clone + system delta); the legacy path prepares (or
        // reuses) the environment's own writable disk copy under its layer. A
        // resolver without an image root is the in-memory test seam and
        // cannot verify digests; the app never assembles one.
        var bootDescriptor = descriptor
        if let admission { bootDescriptor.ramMB = admission.ramMB }
        // The granted shape is what the machine is created with (the engine
        // reads vcpus/ramMB at create time): an authorized or image-gated
        // downgrade is reflected in the boot descriptor, never silently.
        if let grantedVCPUs { bootDescriptor.vcpus = grantedVCPUs }
        let runtimeImage: LinuxGuestImage
        var workingDiskCapacity: Int64?
        if factory.usesResidentMachine {
            // The factory prepares one private physical disk from this
            // verified image; never clone/capture one disk per project.
            runtimeImage = image
        } else if let runtimeV2, let admission, let imageDirectory {
            do {
                let work = try await runtimeV2.prepareWorkingDisk(
                    environmentID: environmentID,
                    runtimeID: admission.runtimeID,
                    imageID: descriptor.imageID,
                    legacyWritableDirectory: descriptor.writableDirectory,
                    targetCapacityBytes: targetDiskCapacityBytes
                )
                workingDiskCapacity = work.capacityBytes
                let dataDirectory = try await runtimeV2.environmentDataDirectory(
                    environmentID: environmentID
                )
                bootDescriptor.shares.removeAll { $0.tag == LinuxGuestShare.environmentTag }
                bootDescriptor.shares.insert(
                    LinuxGuestShare(tag: LinuxGuestShare.environmentTag, hostDirectory: dataDirectory),
                    at: 0
                )
                runtimeImage = try Self.v2BootImage(
                    image: image, imageDirectory: imageDirectory, workingDisk: work.diskURL
                )
            } catch {
                lastErrors[environmentID] = error.localizedDescription
                throw error
            }
        } else if let imageDirectory {
            do {
                runtimeImage = try LinuxGuestRuntimeImagePreparer().prepare(
                    image: image,
                    imageDirectory: imageDirectory,
                    environmentID: environmentID,
                    writableDirectory: descriptor.writableDirectory,
                    targetCapacityBytes: targetDiskCapacityBytes
                )
            } catch {
                lastErrors[environmentID] = error.localizedDescription
                throw error
            }
        } else {
            runtimeImage = image
        }

        // Every 9P export must exist before the Linux runtime configuration is
        // validated. This also repairs Build 221 installs whose retained
        // workspace reference points at an app-owned directory not yet made.
        for share in bootDescriptor.shares {
            try FileManager.default.createDirectory(
                at: share.hostDirectory, withIntermediateDirectories: true
            )
        }
        let handle = try factory.makeSession(descriptor: bootDescriptor, image: runtimeImage,
            imageDirectory: imageDirectory, limits: limits)
        do {
            try await handle.start()
        } catch {
            lastErrors[environmentID] = error.localizedDescription
            startupFailures[environmentID] = error as? LinuxGuestStartupFailure
            quarantinedByFailure = await abandonFailedStart(
                environmentID: environmentID,
                descriptor: bootDescriptor,
                image: runtimeImage,
                handle: handle,
                channel: nil,
                taskID: taskID,
                error: error,
                shareAccessLease: &shareAccessLease,
                runtimeID: admission?.runtimeID
            )
            throw error
        }

        let channel = LinuxGuestCommandChannel(transport: handle.transport, limits: limits)
        // Optional guest → host control bridge: install the app's handler for
        // this environment's final share table BEFORE the first HELLO. The
        // channel only advertises the capability while a handler is
        // installed, so the handshake truthfully tells the guest what the
        // host will serve (and an environment without shares upgrades or
        // starts with the capability unadvertised).
        if let factory = hostRequestHandlerRegistry.current() {
            let pathMap = LinuxGuestPathMap(shares: bootDescriptor.shares)
            if !pathMap.isEmpty, let handler = factory(environmentID, pathMap) {
                await channel.installHostRequestHandler(handler)
            }
        }
        // The channel the session will use. A runner upgrade reboots the guest
        // and returns a fresh channel over the renewed console stream; without
        // an upgrade the probed channel itself is the live one.
        var sessionChannel = channel
        var negotiatedCapabilities: String?
        if factory.usesResidentMachine {
            do {
                negotiatedCapabilities = try await channel.probeCapabilities(timeout: limits.runnerProbeTimeout)
            } catch {
                lastErrors[environmentID] = error.localizedDescription
                quarantinedByFailure = await abandonFailedStart(environmentID: environmentID,
                    descriptor: bootDescriptor, image: runtimeImage, handle: handle, channel: channel,
                    taskID: taskID, error: error, shareAccessLease: &shareAccessLease)
                throw error
            }
        } else if descriptor.writableDirectory != nil || admission != nil {
            do {
                // Persistent-disk runner upgrade: the disk is a mutable clone,
                // so a new catalog image does not change the runner inside it.
                // Probe the booted runner; when it predates protocol 3, or it
                // is protocol-current but lacks an additive capability the
                // trusted image manifest explicitly requires, and the image
                // ships a verified runner artifact, replace
                // /usr/local/bin/floe-exec in the guest from those bytes
                // (preserving every installed package and file) and reboot
                // into the new runner. Without an artifact the start fails with
                // an actionable upgrade error — a stale runner is never used
                // silently.
                let current = try await ensureGuestRunnerCurrent(
                    descriptor: bootDescriptor,
                    image: image,
                    imageDirectory: imageDirectory,
                    handle: handle,
                    channel: channel
                )
                sessionChannel = current.channel
                negotiatedCapabilities = current.capabilities
                // Extend the ext4 filesystem to the host-grown container
                // capacity (grow-only). Idempotent; a failure is recorded as
                // a repair state, not a start failure — the guest remains
                // usable at its previous capacity.
                switch await ensureGuestFilesystemCapacity(
                    descriptor: bootDescriptor,
                    channel: sessionChannel,
                    capacityOverride: workingDiskCapacity
                ) {
                case .none:
                    break
                case .ok:
                    diskResizeFailures[environmentID] = nil
                case .failed(let detail):
                    diskResizeFailures[environmentID] = detail
                    lastErrors[environmentID] = detail
                }
            } catch {
                lastErrors[environmentID] = error.localizedDescription
                quarantinedByFailure = await abandonFailedStart(
                    environmentID: environmentID,
                    descriptor: bootDescriptor,
                    image: runtimeImage,
                    handle: handle,
                    channel: channel,
                    taskID: taskID,
                    error: error,
                    shareAccessLease: &shareAccessLease,
                    runtimeID: admission?.runtimeID
                )
                throw error
            }
        }
        if pendingStops.remove(environmentID) != nil {
            let stopError = LinuxGuestError.startFailed("the guest start was stopped before it completed")
            lastErrors[environmentID] = stopError.localizedDescription
            quarantinedByFailure = await abandonFailedStart(
                environmentID: environmentID,
                descriptor: bootDescriptor,
                image: runtimeImage,
                handle: handle,
                channel: sessionChannel,
                taskID: taskID,
                error: stopError,
                shareAccessLease: &shareAccessLease,
                runtimeID: admission?.runtimeID
            )
            throw stopError
        }

        // One-shot guest loopback provisioning for this real boot. The
        // pinned image's PID 1 runner configures eth0 only, so a fresh boot
        // has `lo` down with no 127.0.0.1 and guest-local 127.0.0.1 clients
        // (local-service supervisor checks, webapp self-fetches) leak their
        // SYN out eth0 into slirp. Validate and, when needed, repair this
        // BEFORE the session registers, so no exec/local-service workload
        // can observe the unprovisioned state. Bounded, idempotent and
        // guest-local only; the outcome is recorded and logged, and never
        // fails the start (a poisoned console — the one unrecoverable case —
        // abandons the boot under the existing channel contract below).
        let launchGeneration = nextSessionGeneration()
        let loopbackOutcome = await provisionGuestLoopback(
            environmentID: environmentID,
            channel: sessionChannel,
            generation: launchGeneration
        )
        #if os(iOS)
        if factory.usesResidentMachine, pendingStops.contains(environmentID) == false,
           LinuxGuestImageDistributionCatalog.bundled.contains(where: { $0.id == descriptor.imageID }),
           !(await sessionChannel.isPoisoned) {
            await provisionAccelerationTools(channel: sessionChannel)
        }
        #endif
        if await sessionChannel.isPoisoned {
            // The single console is in an unknown state and the channel
            // contract never reuses it: abandon this boot exactly like a
            // failed runner upgrade so the next start cold-boots a fresh
            // guest, instead of registering a session whose every later
            // command would throw. The loopback attempt is never reported
            // as the start's cause.
            let consoleError = LinuxGuestError.consoleUnavailable(
                "the guest console became unavailable during startup provisioning; a fresh guest is cold-started on the next run"
            )
            lastErrors[environmentID] = consoleError.localizedDescription
            quarantinedByFailure = await abandonFailedStart(
                environmentID: environmentID,
                descriptor: bootDescriptor,
                image: runtimeImage,
                handle: handle,
                channel: sessionChannel,
                taskID: taskID,
                error: consoleError,
                shareAccessLease: &shareAccessLease,
                runtimeID: admission?.runtimeID
            )
            throw consoleError
        }
        if pendingStops.remove(environmentID) != nil {
            // A stop that landed while the provisioning frame ran owns the
            // same contract as a stop during the upgrade window above:
            // abandon this boot instead of registering a guest the caller
            // already asked to stop.
            let stopError = LinuxGuestError.startFailed("the guest start was stopped before it completed")
            lastErrors[environmentID] = stopError.localizedDescription
            quarantinedByFailure = await abandonFailedStart(
                environmentID: environmentID,
                descriptor: bootDescriptor,
                image: runtimeImage,
                handle: handle,
                channel: sessionChannel,
                taskID: taskID,
                error: stopError,
                shareAccessLease: &shareAccessLease,
                runtimeID: admission?.runtimeID
            )
            throw stopError
        }

        var session = Session(
            descriptor: bootDescriptor,
            image: runtimeImage,
            handle: handle,
            channel: sessionChannel,
            startedAt: Date(),
            taskID: taskID,
            forwards: [],
            runtimeID: admission?.runtimeID,
            networkStatus: LinuxGuestNetworkStatus.from(capabilities: negotiatedCapabilities),
            shareAccessLease: shareAccessLease,
            generation: launchGeneration
        )
        session.loopbackProvisioning = loopbackOutcome
        do {
            // Requested forwards are part of the start contract: if the
            // engine cannot honor them, the caller must hear it now.
            guard descriptor.serviceForwards.count <= limits.maxServiceForwards else {
                throw LinuxGuestError.invalidConfiguration(
                    "at most \(limits.maxServiceForwards) host forwards are supported per guest"
                )
            }
            for forward in descriptor.serviceForwards {
                try await handle.addForward(forward)
                session.forwards.append(forward)
            }
        } catch {
            lastErrors[environmentID] = error.localizedDescription
            quarantinedByFailure = await abandonFailedStart(
                environmentID: environmentID,
                descriptor: bootDescriptor,
                image: runtimeImage,
                handle: handle,
                channel: channel,
                taskID: taskID,
                error: error,
                shareAccessLease: &shareAccessLease,
                runtimeID: admission?.runtimeID
            )
            throw error
        }
        session.maintenanceUse = pendingMaintenanceUses.removeValue(forKey: environmentID)
        sessions[environmentID] = session
        sessionRegistered = true
        // Staged command tracing now that the session identity exists:
        // environment, launch generation and lease only — never command
        // bodies.
        await session.channel.setTraceContext(.init(
            environmentID: environmentID,
            launchGeneration: session.generation,
            lease: admission?.runtimeID
        ))
        // The registered session now owns the boot's durable share access.
        shareAccessLease = nil
        lastErrors[environmentID] = nil
        FloeLogger(category: .tools).info(
            "Linux guest started environment=\(environmentID) image=\(image.id) ramMB=\(limits.clampedRAMMB(bootDescriptor.ramMB)) activeGuests=\(guestReservations.count) reservedRAMMB=\(reservedGuestRAMMB) network=\(session.networkStatus?.rawValue ?? "unknown")"
        )
        if let network = session.networkStatus, !network.isReady, let diagnostic = network.diagnostic {
            // The guest still starts: local shell/file work is valid. The
            // degraded network is recorded and surfaced, never smoothed over.
            lastErrors[environmentID] = "Linux guest network \(network.rawValue): \(diagnostic)"
        }
    }

    #if os(iOS)
    /// Bring existing managed disks up to the signed app's offline CLI before
    /// the first shell/terminal opens. Never use apt, SSH, or a host shell.
    private func provisionAccelerationTools(channel: LinuxGuestCommandChannel) async {
        guard let installer = Bundle.main.url(forResource: "floe-install-acceleration", withExtension: "sh"),
              let package = Bundle.main.url(forResource: "floe-acceleration-tools", withExtension: "deb") else { return }
        let log = FloeLogger(category: .tools)
        do {
            let script = try String(contentsOf: installer, encoding: .utf8)
            let command = ["/bin/sh", "-c", script, "floe-install-acceleration"]
            let check = try await channel.run(argv: command + ["--needs-update"], timeout: 15,
                                              maxOutputBytes: 2048, cancellation: nil)
            guard check.exitCode == 20, !Task.isCancelled else { return }
            let bytes = try Data(contentsOf: package, options: .mappedIfSafe)
            guard bytes.count <= 192 * 1024 else { return }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            let result = try await channel.run(argv: command + [digest, "--managed"], standardInput: bytes.base64EncodedString(),
                                               timeout: 150, maxOutputBytes: 8192, cancellation: nil)
            if result.exitCode != 0 { log.error("Guest offline acceleration installation failed") }
        } catch {
            log.error("Guest offline acceleration check unavailable")
        }
    }
    #endif

    /// Runs the one per-boot guest loopback provisioning frame and records
    /// its outcome. Deliberately NOT routed through `self.run`: this seam
    /// sits before the session exists, and re-entering the public command
    /// path would consult session state that is not registered yet. The
    /// channel is driven directly under the same exclusive-start ownership
    /// that serializes the runner upgrade and disk resize above, so exactly
    /// one frame runs per real boot and nothing else can share the console
    /// at this point. Every path resolves to a recorded outcome — this
    /// method never throws, never fails the start, and never writes
    /// `lastErrors` (a degraded loopback degrades localhost workloads only,
    /// exactly like today; the `net=` vocabulary stays the runner's).
    private func provisionGuestLoopback(
        environmentID: String,
        channel: LinuxGuestCommandChannel,
        generation: UInt64
    ) async -> LinuxGuestLoopbackProvisioningOutcome {
        if let record = loopbackProvisioning[environmentID], record.generation == generation {
            // Same-generation re-entry (a future retry seam): the frame ran
            // once for this boot and its answer stands.
            return record.outcome
        }
        let outcome: LinuxGuestLoopbackProvisioningOutcome
        do {
            let result = try await channel.run(
                argv: ["/bin/sh", "-c", LinuxGuestLoopbackProvisioning.shellCommand],
                timeout: LinuxGuestLoopbackProvisioning.commandTimeout,
                maxOutputBytes: LinuxGuestLoopbackProvisioning.maxOutputBytes,
                cancellation: nil
            )
            outcome = LinuxGuestLoopbackProvisioning.outcome(from: result)
        } catch {
            outcome = .failedCommandUnavailable
        }
        loopbackProvisioning[environmentID] = LinuxGuestLoopbackProvisioningRecord(
            generation: generation, outcome: outcome
        )
        switch outcome {
        case .provisioned:
            FloeLogger(category: .tools).info(
                "Linux guest loopback provisioned environment=\(environmentID) generation=\(generation)"
            )
        case .skippedAlreadyHealthy:
            FloeLogger(category: .tools).info(
                "Linux guest loopback already healthy environment=\(environmentID) generation=\(generation)"
            )
        case .failedNoProvisioningTool, .failedRepairRejected, .failedUnrecognized,
             .failedCommandUnavailable:
            FloeLogger(category: .tools).error(
                "Linux guest loopback provisioning unavailable environment=\(environmentID) generation=\(generation) outcome=\(outcome.rawValue); guest-local 127.0.0.1 workloads may time out until loopback is available"
            )
        }
        return outcome
    }

    /// Test and diagnostic readback of this environment's most recent
    /// loopback provisioning outcome (nil before the first evaluated boot).
    func loopbackProvisioningOutcome(
        environmentID: String
    ) async -> LinuxGuestLoopbackProvisioningOutcome? {
        loopbackProvisioning[environmentID]?.outcome
    }

    /// Builds the bootable image for a Runtime v2 start: boot artifacts
    /// resolve to absolute files inside the verified expanded image
    /// directory; the disk is this run's working disk (temporary
    /// runtime/vm/<runtimeID>/disk.img), never the shared immutable base.
    /// Internal (not private) so focused tests can exercise the same
    /// verified boot-pair resolution the legacy preparer uses.
    static func v2BootImage(
        image: LinuxGuestImage,
        imageDirectory: URL,
        workingDisk: URL
    ) throws -> LinuxGuestImage {
        var runtime = image
        // Installed-newer precedence: a verified adopted boot-asset sidecar
        // (see LinuxGuestBootAssetUpdateService) overrides the manifest
        // default pair here too, so Runtime v2 starts boot the same pair
        // as the legacy preparer path. The working-disk and runner-upgrade
        // boundaries below are untouched.
        let bootPaths = LinuxGuestBootAssetUpdateService.resolvedBootPaths(
            manifest: image,
            imageDirectory: imageDirectory
        )
        runtime.biosPath = try LinuxGuestRuntimeImagePreparer.resolveArtifact(
            path: bootPaths.biosPath, role: "bios", imageDirectory: imageDirectory
        ).path
        if let kernelPath = bootPaths.kernelPath {
            runtime.kernelPath = try LinuxGuestRuntimeImagePreparer.resolveArtifact(
                path: kernelPath, role: "kernel", imageDirectory: imageDirectory
            ).path
        }
        if let initrdPath = image.initrdPath {
            runtime.initrdPath = try LinuxGuestRuntimeImagePreparer.resolveArtifact(
                path: initrdPath, role: "initrd", imageDirectory: imageDirectory
            ).path
        }
        if image.diskPath != nil {
            runtime.diskPath = workingDisk.path
            runtime.diskReadWrite = true
        }
        return runtime
    }

    // MARK: persistent-disk runner upgrade

    /// Ensures the runner booted inside this environment's persistent disk
    /// matches the protocol and capability contract this build requires, and
    /// returns the channel the session must use. The disk is a mutable clone
    /// of the verified base, so a catalog image update alone never changes the
    /// runner inside it; this path upgrades the runner in-guest from the
    /// image's verified standalone runner artifact, preserving every installed
    /// package and file, or fails with an actionable error.
    ///
    /// Console ownership: a Linux runtime VM has exactly ONE immutable console
    /// stream and the channel has exactly one router reading it. Cancelling
    /// that reader finishes the stream for good (a replacement iterator then
    /// sees nil), so the upgrade runs on the very channel the session will
    /// use — never a second reader, never a released-then-reused stream:
    ///
    ///  1. Probe the *live* runner with FLOE-HELLO on the production channel.
    ///     The runner-upgrade ledger is a record, never a substitute for this
    ///     probe: a disk upgraded elsewhere still has to answer.
    ///  2. A live answer that satisfies the trusted image contract means the
    ///     disk is current; the session keeps this channel. Protocol 3 alone
    ///     is sufficient for an image with no additive requirement; when the
    ///     image's `runnerCapabilities` explicitly carries `env=1`, the live
    ///     CAPS must carry it too.
    ///  3. Otherwise (legacy runner, or a protocol-current runner missing a
    ///     required additive capability): require the image's verified
    ///     `runnerArtifact` + `runnerCapabilities`, switch the one channel
    ///     into legacy serial mode (`enterLegacySerialMode`: no HELLO, one
    ///     exchange at a time, same reader) and run the upgrade. Every step
    ///     is awaited one at a time and no other caller can reach the channel
    ///     while the start is in flight.
    ///  4. Stage the runner bytes in-guest (through the environment's real 9p
    ///     share when it is mapped, chunked console upload otherwise), verify
    ///     the digest inside the guest, replace /usr/local/bin/floe-exec with
    ///     a same-directory rename, then reboot with a host-side stop + start.
    ///     `stop()` does not finish the console stream and the single router
    ///     keeps reading, so the rebooted output reaches the same reader.
    ///  5. At the reboot boundary `resetRouterState()` drops the old boot's
    ///     routing state and `leaveLegacySerialMode()` restores negotiation;
    ///     only after the rebooted runner answers CAPS that satisfy the
    ///     manifest's requirement (protocol 3 plus every explicitly required
    ///     additive capability) is the channel handed to the session. Any
    ///     failure leaves the persistent disk in place with an honest error
    ///     and the caller closes the VM.
    private func ensureGuestRunnerCurrent(
        descriptor: LinuxGuestEnvironmentDescriptor,
        image: LinuxGuestImage,
        imageDirectory: URL?,
        handle: LinuxGuestSessionHandle,
        channel: LinuxGuestCommandChannel
    ) async throws -> (channel: LinuxGuestCommandChannel, capabilities: String) {
        let environmentID = descriptor.id
        let expected = image.runnerCapabilities?.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Live probe. A legacy runner never answers, so the probe is
        // bounded and returns nil rather than hanging. The compatibility
        // decision reads the LIVE answer, never the ledger.
        let liveCapabilities = try await channel.probeCapabilities(
            timeout: limits.runnerProbeTimeout, requireCurrentProtocol: false
        )
        let decision = LinuxGuestRunnerUpgradePolicy.evaluate(
            required: expected, live: liveCapabilities
        )
        if decision == .current, let capabilities = liveCapabilities {
            try await channel.acceptExternalNegotiation(capabilities: capabilities)
            // Keep the ledger truthful for diagnostics, but it is written
            // only because the live runner answered; it is never read as
            // proof that the runner is current. The host-advertised echo is
            // excluded from the identity comparison (see runnerIdentity).
            if let expected, runnerIdentity(of: expected) == runnerIdentity(of: capabilities) {
                await recordRunnerLedger(
                    capabilities,
                    descriptor: descriptor
                )
            }
            return (channel, capabilities)
        }
        guard case .upgrade(let upgradeReason) = decision else {
            // The policy never reports current for a nil live answer, but an
            // unforeseen change must not silently accept an unproven runner.
            throw LinuxGuestError.runnerUpgradeRequired(
                required: "protocol 3 runner",
                found: "the live runner did not answer capability negotiation"
            )
        }

        // Describe the requirement and the live failure once, so every
        // artifact/verification branch below keeps an actionable, distinct
        // reason (missing artifact vs. missing capability vs. failed install).
        let requiredSummary: String
        let foundSummary: String
        switch upgradeReason {
        case .legacyRunner:
            requiredSummary = "protocol 3 runner"
            foundSummary = "legacy pre-protocol-3 runner inside the environment disk"
        case .requiredCapabilityMissing(let capability):
            requiredSummary =
                "protocol 3 runner with the additive '\(capability)' capability"
            foundSummary =
                "the live runner reports '\(boundedDetail(liveCapabilities ?? "no capability answer"))' without the required '\(capability)' capability"
        }

        // 2. Legacy/stale runner. Without a verified artifact there is no safe
        // upgrade; fail with an actionable error rather than booting a runner
        // that cannot route concurrent tokens or deliver the required
        // capability. The artifact path below is the same for both cases:
        // it replaces only the runner binary inside the persistent disk.
        guard let artifact = image.runnerArtifact else {
            throw LinuxGuestError.runnerUpgradeRequired(
                required: "\(requiredSummary) (image '\(image.id)' ships no verified runner upgrade artifact)",
                found: foundSummary
            )
        }
        guard artifact.role == .runner else {
            throw LinuxGuestError.runnerUpgradeRequired(
                required: "\(requiredSummary) (image '\(image.id)' declares its runner artifact with the 'runner' role, not '\(artifact.role.rawValue)')",
                found: foundSummary
            )
        }
        guard let expected, !expected.isEmpty else {
            throw LinuxGuestError.runnerUpgradeRequired(
                required: "\(requiredSummary) (image '\(image.id)' records no runnerCapabilities payload)",
                found: foundSummary
            )
        }
        guard let imageDirectory else {
            throw LinuxGuestError.runnerUpgradeRequired(
                required: requiredSummary,
                found: "\(foundSummary), and this resolver cannot verify the upgrade artifact bytes"
            )
        }
        // Same containment/symlink/size/digest checks as the boot artifacts;
        // nothing is loaded from an unverified path.
        let runnerData = try LinuxGuestRuntimeImagePreparer.loadVerifiedArtifact(
            artifact,
            imageDirectory: imageDirectory,
            role: "runner upgrade artifact"
        )

        // 3. Switch the one channel into legacy serial mode (no HELLO, one
        // exchange at a time) while keeping its console reader: cancelling a
        // for-await reader would finish the transport's AsyncStream for good,
        // so this is a policy change, not a reader handoff.
        do {
            try await channel.enterLegacySerialMode()
        } catch {
            throw LinuxGuestError.runnerUpgradeRequired(
                required: expected,
                found: "the guest channel is not idle for the runner upgrade"
            )
        }
        try await installRunnerInGuest(
            channel: channel,
            descriptor: descriptor,
            runnerData: runnerData,
            digest: artifact.sha512.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        )

        // 4. Reboot on the same stream: the host stops and starts the VM, and
        // because stop() does not finish the console stream the single router
        // keeps reading the new boot. Router protocol state from the old boot
        // (buffered partial frames, section owner, dead token streams) is
        // dropped at the boundary before the new runner may answer.
        await handle.stop()
        try await handle.start()
        await channel.resetRouterState()
        await channel.leaveLegacySerialMode()

        // 5. The rebooted runner must answer on the same reader with the
        // contract the manifest declared. A nominal protocol version is not
        // enough: an explicitly required additive capability must be present
        // in the ACTUAL post-upgrade CAPS before this channel is accepted.
        let rebootProbeTimeout = max(15, limits.runnerProbeTimeout)
        guard let capabilities = try await channel.probeCapabilities(
            timeout: rebootProbeTimeout, requireCurrentProtocol: false
        ) else {
            throw LinuxGuestError.runnerUpgradeRequired(
                required: expected,
                found: "the guest rebooted but the runner did not answer capability negotiation"
            )
        }
        switch LinuxGuestRunnerUpgradePolicy.evaluate(required: expected, live: capabilities) {
        case .current:
            break
        case .upgrade(.legacyRunner):
            throw LinuxGuestError.runnerUpgradeRequired(
                required: expected,
                found: "the guest rebooted but the runner still does not answer protocol 3"
            )
        case .upgrade(.requiredCapabilityMissing(let capability)):
            throw LinuxGuestError.runnerUpgradeRequired(
                required: expected,
                found: "the guest rebooted but the live runner reports '\(boundedDetail(capabilities))' without the explicitly required '\(capability)' capability; the installed artifact did not provide it"
            )
        }
        guard runnerIdentity(of: capabilities) == runnerIdentity(of: expected) else {
            throw LinuxGuestError.startFailed(
                "runner upgraded but reports '\(capabilities)', manifest expects '\(expected)'"
            )
        }
        try await channel.acceptExternalNegotiation(capabilities: capabilities)
        await recordRunnerLedger(capabilities, descriptor: descriptor, required: true)
        FloeLogger(category: .tools).info(
            "Linux guest runner upgraded in place environment=\(environmentID) caps=\(capabilities)"
        )
        return (channel, capabilities)
    }

    // MARK: persistent-disk ext4 resize

    private enum GuestFilesystemResizeResult: Sendable {
        /// No persistent disk was prepared by this build: nothing to do.
        case none
        /// Resize ran (no-op or successful extension).
        case ok
        /// Resize could not run or failed; the guest keeps its old capacity.
        case failed(String)
    }

    /// Extends the ext4 filesystem to the host-grown raw-container capacity
    /// right after the runner is current. Only runs when the host sidecar
    /// records a prepared logical capacity. A failure is non-fatal: the guest
    /// remains usable at its prior capacity and the UI shows a repair state.
    private func ensureGuestFilesystemCapacity(
        descriptor: LinuxGuestEnvironmentDescriptor,
        channel: LinuxGuestCommandChannel,
        capacityOverride: Int64? = nil
    ) async -> GuestFilesystemResizeResult {
        // The host-grown capacity comes from the Runtime v2 working disk
        // when configured, else from the legacy origin sidecar under the
        // environment layer. No capacity recorded → no resize attempt.
        let capacityBytes: Int64
        if let capacityOverride {
            capacityBytes = capacityOverride
        } else {
            guard let writable = descriptor.writableDirectory,
                  let origin = LinuxGuestRuntimeImagePreparer.diskOrigin(
                      writableDirectory: writable,
                      environmentID: descriptor.id
                  ) else {
                return .none
            }
            capacityBytes = origin.logicalCapacityBytes ?? 0
        }
        guard capacityBytes > 0 else { return .none }
        let result: LinuxCommandResult
        do {
            result = try await channel.run(
                argv: ["/bin/sh", "-c", LinuxGuestFilesystemResize.ensureScript()],
                timeout: 180,
                cancellation: nil
            )
        } catch {
            return .failed("the ext4 filesystem could not be resized to the 8 GiB disk capacity: \(error.localizedDescription)")
        }
        if result.exitCode == 0 { return .ok }
        let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = detail.count > 300 ? String(detail.suffix(300)) : detail
        return .failed("the ext4 filesystem could not be resized to the 8 GiB disk capacity (exit \(result.exitCode)): \(tail)")
    }

    private func recordRunnerLedger(
        _ capabilities: String,
        descriptor: LinuxGuestEnvironmentDescriptor,
        required: Bool = false
    ) async {
        if let runtimeV2 {
            guard await runtimeV2.recordedRunnerCapabilities(environmentID: descriptor.id) != capabilities else {
                return
            }
            await runtimeV2.recordRunnerCapabilities(capabilities, environmentID: descriptor.id)
            return
        }
        guard let writable = descriptor.writableDirectory else { return }
        do {
            guard LinuxGuestRuntimeImagePreparer.recordedRunnerCapabilities(
                writableDirectory: writable, environmentID: descriptor.id
            ) != capabilities else { return }
            try LinuxGuestRuntimeImagePreparer.recordRunnerCapabilities(
                capabilities,
                writableDirectory: writable,
                environmentID: descriptor.id
            )
        } catch {
            if required {
                FloeLogger(category: .tools).error(
                    "Linux guest runner upgraded but the ledger could not be written environment=\(descriptor.id): \(error.localizedDescription)"
                )
            }
        }
    }

    /// Uploads/installs the verified runner inside the guest and returns only
    /// after the guest confirmed the replacement. Bounded by one overall
    /// deadline; the staging bytes are removed from the host share on every
    /// path.
    private func installRunnerInGuest(
        channel: LinuxGuestCommandChannel,
        descriptor: LinuxGuestEnvironmentDescriptor,
        runnerData: Data,
        digest: String
    ) async throws {
        // A guest runner is a small static executable; anything larger is a
        // manifest mistake, not a runner. The bound also caps the number of
        // console round trips the upgrade can make.
        let byteLimit = 8 * 1024 * 1024
        guard runnerData.count <= byteLimit else {
            throw LinuxGuestError.startFailed(
                "runner upgrade artifact is \(runnerData.count) bytes; refusing an upgrade larger than \(byteLimit) bytes"
            )
        }
        let deadline = Date().addingTimeInterval(300)
        let stagingDirectory = "/tmp/.floe-runner-upgrade"
        let stagedBinary = stagingDirectory + "/floe-exec.bin"

        _ = try await serialStep(
            channel,
            argv: ["/bin/sh", "-c", "rm -rf \(stagingDirectory) && mkdir -m 0700 -p \(stagingDirectory)"],
            deadline: deadline,
            stepTimeout: 30
        )

        var hostStaging: URL?
        var staged = false
        var shareFailure: String?
        if let writeRoot = descriptor.writableDirectory,
           let guestPath = stagedSharePath(writableDirectory: writeRoot, descriptor: descriptor) {
            do {
                let file = try stageRunnerOnShare(runnerData, writableDirectory: writeRoot)
                hostStaging = file
                let copy = try await serialStep(
                    channel,
                    argv: ["/bin/sh", "-c", "cp \(guestPath) \(stagedBinary) && chmod 0600 \(stagedBinary)"],
                    deadline: deadline,
                    stepTimeout: 60
                )
                staged = copy.exitCode == 0
                if !staged {
                    shareFailure = boundedDetail(copy.stderr)
                }
            } catch {
                staged = false
                shareFailure = error.localizedDescription
            }
            if let hostStaging {
                // The guest copy is complete (or failed): never leave the
                // staged bytes in the user's environment share.
                try? FileManager.default.removeItem(at: hostStaging)
                try? FileManager.default.removeItem(at: hostStaging.deletingLastPathComponent())
            }
        }
        if !staged {
            // Fallback: the environment share may not be mounted in this
            // guest (or there is no share at all). Upload the bytes through
            // the console in bounded chunks, then decode in the guest.
            let base64 = runnerData.base64EncodedString()
            let encodedPath = stagingDirectory + "/floe-exec.b64"
            _ = try await serialStep(
                channel,
                argv: ["/bin/sh", "-c", "rm -f \(encodedPath) && : > \(encodedPath)"],
                deadline: deadline,
                stepTimeout: 30
            )
            var offset = base64.startIndex
            var chunkIndex = 0
            while offset < base64.endIndex {
                let end = base64.index(offset, offsetBy: 30000, limitedBy: base64.endIndex) ?? base64.endIndex
                let chunk = String(base64[offset..<end])
                offset = end
                chunkIndex += 1
                let result = try await serialStep(
                    channel,
                    argv: ["/bin/sh", "-c", "printf '%s' '\(chunk)' >> \(encodedPath)"],
                    deadline: deadline,
                    stepTimeout: 60
                )
                guard result.exitCode == 0 else {
                    throw LinuxGuestError.startFailed(
                        "runner upload failed in guest at chunk \(chunkIndex): \(boundedDetail(result.stderr))"
                    )
                }
            }
            let decoded = try await serialStep(
                channel,
                argv: ["/bin/sh", "-c", "base64 -d \(encodedPath) > \(stagedBinary) && rm -f \(encodedPath) && chmod 0600 \(stagedBinary)"],
                deadline: deadline,
                stepTimeout: 60
            )
            guard decoded.exitCode == 0 else {
                throw LinuxGuestError.startFailed(
                    "runner upload could not be decoded inside the guest: \(boundedDetail(decoded.stderr))"
                )
            }
            staged = true
        }
        guard staged else {
            let shareDetail = shareFailure.map { " (share copy failed: \($0))" } ?? ""
            throw LinuxGuestError.startFailed("the runner artifact could not be staged inside the guest\(shareDetail)")
        }

        // Verify the staged bytes against the manifest digest *inside* the
        // guest, keep the replaced runner for recovery, and promote the new
        // binary with a same-directory rename so a crash can never leave a
        // half-written init binary at the live path.
        let install = """
        set -e
        actual=$(sha512sum \(stagedBinary) | cut -d' ' -f1)
        [ "$actual" = "\(digest)" ]
        chmod 0755 \(stagedBinary)
        cp -f \(LinuxGuestImage.runnerGuestPath) \(LinuxGuestImage.runnerGuestPath).prev
        sync
        cp -f \(stagedBinary) \(LinuxGuestImage.runnerGuestPath).new
        chmod 0755 \(LinuxGuestImage.runnerGuestPath).new
        sync
        mv -f \(LinuxGuestImage.runnerGuestPath).new \(LinuxGuestImage.runnerGuestPath)
        sync
        rm -rf \(stagingDirectory)
        echo floe-runner-installed
        """
        let result = try await serialStep(
            channel,
            argv: ["/bin/sh", "-c", install],
            deadline: deadline,
            stepTimeout: 120
        )
        guard result.exitCode == 0 else {
            throw LinuxGuestError.startFailed(
                "in-guest runner replacement failed (exit \(result.exitCode)): \(boundedDetail(result.stderr))"
            )
        }
    }

    /// Runs one bounded exchange on the channel's single reader, refusing to
    /// start work after the
    /// upgrade deadline. `stepTimeout` is additionally clamped to the time
    /// left, so the whole sequence finishes inside one finite budget.
    private func serialStep(
        _ channel: LinuxGuestCommandChannel,
        argv: [String],
        deadline: Date,
        stepTimeout: TimeInterval
    ) async throws -> LinuxCommandResult {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 1 else {
            throw LinuxGuestError.startFailed("the runner upgrade did not finish inside its 300 second budget; the persistent disk is unchanged")
        }
        do {
            return try await channel.run(
                argv: argv,
                timeout: min(stepTimeout, remaining),
                cancellation: nil
            )
        } catch is LinuxGuestCommandTimeout {
            throw LinuxGuestError.startFailed("a runner upgrade step timed out; the persistent disk is unchanged")
        } catch let error as LinuxGuestError {
            if case .timedOut = error {
                throw LinuxGuestError.startFailed("a runner upgrade step timed out; the persistent disk is unchanged")
            }
            throw error
        }
    }

    private func boundedDetail(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\n", with: " ")
        return trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
    }

    /// Host-side staging next to the environment's persistent layer: the
    /// layer is the guest's `floe-env` share (`/floe/env`), so the guest can
    /// copy the bytes directly instead of receiving them over the console.
    /// Returns the host URL to remove afterwards, or nil when the descriptor
    /// has no share that maps this directory.
    private func stageRunnerOnShare(
        _ runnerData: Data,
        writableDirectory: URL
    ) throws -> URL {
        let directory = writableDirectory
            .appendingPathComponent(".floe-runner-upgrade", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let file = directory.appendingPathComponent("floe-exec-riscv64")
        try runnerData.write(to: file, options: .atomic)
        // The guest's 9p mount must be able to read it; the host file mode is
        // irrelevant to the guest root, but the digest is re-checked in-guest
        // anyway.
        return file
    }

    /// Guest path of the staged runner when the environment's writable
    /// directory is exported as a 9p share, nil otherwise. Only a path inside
    /// the share maps (the path map rejects escapes), and only characters
    /// that cannot break the shell script are accepted.
    private func stagedSharePath(
        writableDirectory: URL,
        descriptor: LinuxGuestEnvironmentDescriptor
    ) -> String? {
        guard let guestRoot = LinuxGuestPathMap(shares: descriptor.shares).environmentGuestRoot else { return nil }
        let hostPath = writableDirectory
            .appendingPathComponent(".floe-runner-upgrade", isDirectory: true)
            .appendingPathComponent("floe-exec-riscv64")
            .path
        guard let guestPath = LinuxGuestPathMap(shares: descriptor.shares).guestPath(forHostPath: hostPath),
              guestPath.hasPrefix(guestRoot + "/") else { return nil }
        let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789/._-")
        guard guestPath.allSatisfy({ allowed.contains($0) }) else { return nil }
        return guestPath
    }

    /// Runner-owned fields of a CAPS payload, for identity comparison. The
    /// `hostArchive=` field is the runner echoing whatever the host
    /// advertised in HELLO: it changes when this host starts or stops
    /// advertising the optional guest bridge, so comparing it verbatim would
    /// reject a manifest recorded against a different host advertisement even
    /// though the runner is exactly the expected one.
    private func runnerIdentity(of capabilities: String) -> String {
        capabilities.split(separator: " ")
            .filter { !$0.hasPrefix("hostArchive=") }
            .joined(separator: " ")
    }

    /// Legacy bounded entry. UNCHANGED semantics: internal callers keep
    /// their explicit budgets, clamped exactly as before.
    public func run(
        environmentID: String,
        argv: [String],
        workingDirectory: String?,
        standardInput: String?,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        try await run(
            environmentID: environmentID,
            argv: argv,
            workingDirectory: workingDirectory,
            standardInput: standardInput,
            deadline: .seconds(limits.clampedTimeout(timeout)),
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
    }

    /// Explicit-deadline entry (default-unlimited policy). Lifecycle
    /// ownership, active-command accounting and poison teardown are exactly
    /// the bounded entry's; only the deadline representation differs.
    public func run(
        environmentID: String,
        argv: [String],
        workingDirectory: String?,
        standardInput: String?,
        deadline: ShellExecutionDeadline,
        maxOutputBytes: Int,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        let session = try await runningSessionForNewWork(environmentID: environmentID)
        // The command is real activity on this guest: a scoped transient
        // release must wait for it instead of tearing the guest down under it.
        beginActiveCommand(environmentID: environmentID)
        defer { endActiveCommand(environmentID: environmentID) }
        do {
            return try await session.channel.run(
                argv: argv,
                workingDirectory: workingDirectory,
                standardInput: standardInput,
                deadline: deadline,
                maxOutputBytes: maxOutputBytes,
                cancellation: cancellation
            )
        } catch {
            lastErrors[environmentID] = error.localizedDescription
            if await session.channel.isPoisoned {
                // The guest may still be executing an interrupted command;
                // its state is unknown, so the session is torn down rather
                // than reused for the next caller.
                await stop(environmentID: environmentID)
            }
            throw error
        }
    }

    /// Marks one in-flight command on an environment (synchronous, actor
    /// isolated, so a release that checks inside the actor observes it).
    private func beginActiveCommand(environmentID: String) {
        activeCommands[environmentID, default: 0] += 1
    }

    private func endActiveCommand(environmentID: String) {
        guard let count = activeCommands[environmentID] else { return }
        if count <= 1 {
            activeCommands[environmentID] = nil
        } else {
            activeCommands[environmentID] = count - 1
        }
    }

    public func stop(environmentID: String) async {
        sharedStarts[environmentID]?.task.cancel()
        await teardown(environmentID: environmentID, action: "stop")
    }

    /// Stops the guest and discards only runtime state. The environment's
    /// persistent disk image, 9p shares and image manifest are preserved, so
    /// the next start boots the same disk fresh. Other environments — guests,
    /// disks, forwards — are never touched by one environment's reset.
    public func reset(environmentID: String) async {
        sharedStarts[environmentID]?.task.cancel()
        await teardown(environmentID: environmentID, action: "reset")
    }

    /// Cleans up a start that failed after its VM was created. Closing the
    /// handle *is* a stop attempt, so the same contract as stopGuest applies:
    /// if the engine's stop budget elapses while the run loop is still alive,
    /// the handle is not orphaned — it is retained as a quarantined session
    /// with its admission reservation, so a later stop can recover it and no
    /// new guest can boot on the same writable disk. Returns true when the
    /// guest is quarantined.
    private func abandonFailedStart(
        environmentID: String,
        descriptor: LinuxGuestEnvironmentDescriptor,
        image: LinuxGuestImage,
        handle: LinuxGuestSessionHandle,
        channel: LinuxGuestCommandChannel?,
        taskID: String?,
        error: Error,
        shareAccessLease: inout LinuxGuestShareAccessLease?,
        runtimeID: String? = nil
    ) async -> Bool {
        if let channel { await channel.close() }
        await handle.close()
        guard await handle.isRunning() else { return false }
        // The VM survived the close: own it instead of leaking it. The
        // retained channel (never used if there was none) only exists so a
        // later teardown can close the transport again.
        let retainedChannel = channel ?? LinuxGuestCommandChannel(transport: handle.transport, limits: limits)
        let retainedGeneration = nextSessionGeneration()
        await retainedChannel.setTraceContext(.init(
            environmentID: environmentID,
            launchGeneration: retainedGeneration,
            lease: runtimeID
        ))
        var quarantined = Session(
            descriptor: descriptor,
            image: image,
            handle: handle,
            channel: retainedChannel,
            startedAt: Date(),
            taskID: taskID,
            forwards: [],
            runtimeID: runtimeID,
            shareAccessLease: shareAccessLease,
            generation: retainedGeneration
        )
        quarantined.maintenanceUse = pendingMaintenanceUses.removeValue(forKey: environmentID)
        sessions[environmentID] = quarantined
        // The quarantined survivor may still touch its 9P shares; it owns the
        // lease until a later confirmed stop releases it.
        shareAccessLease = nil
        quarantinedEnvironments.insert(environmentID)
        lastErrors[environmentID] =
            "the guest failed to start (\(error.localizedDescription)) and is still running; retry stopGuest (the persistent disk is preserved and no new guest will start on it)"
        lastImpacts[environmentID] =
            "start failed: \(environmentID) is STILL RUNNING (the VM refused to stop); the persistent disk and shares are preserved, the guest is quarantined and no new guest may start on this disk"
        FloeLogger(category: .tools).error(
            "Linux guest start failed and could not be destroyed environment=\(environmentID): \(error.localizedDescription); quarantined"
        )
        return true
    }

    private func teardown(environmentID: String, action: String) async {
        // A stop request that lands while this environment's start is in
        // flight cannot tear down a session that does not exist yet: the
        // start observes the flag and destroys its own handle instead of
        // registering a guest the caller already asked to stop. A start that
        // is still queued for heavy-runtime admission is cancelled right here
        // — it must not hold the stop until the model happens to finish —
        // and its own defer releases the arbiter registration.
        if startingEnvironments.contains(environmentID) {
            pendingStops.insert(environmentID)
            HeavyRuntimeArbiter.shared.cancelLinuxStart(environmentID: environmentID)
        }
        // One teardown per environment: a second stop call while the first is
        // awaiting close must not race it, and a start must not reuse its disk
        // (see start's teardownsInFlight guard).
        guard teardownsInFlight.insert(environmentID).inserted else {
            lastImpacts[environmentID] = "\(action): a stop is already in progress for \(environmentID); no second teardown was started"
            return
        }
        // Serialize with an in-flight shape/RAM change: it holds the lifecycle
        // lock across its stop → apply → restart critical section, so the
        // destructive teardown below can never close the handle or release the
        // working disk, lease and pool slot while that operation is still
        // restarting the same guest. The reshape re-checks this registered
        // teardown after every await and aborts instead of resurrecting the VM.
        let lifecycleToken = nextLifecycleOperationToken()
        await acquireLifecycle(
            environmentID: environmentID, token: lifecycleToken, isShapeChange: false
        )
        defer {
            // Finish the teardown (including the in-flight marker a reshape
            // revalidates against) before the next lifecycle operation starts.
            teardownsInFlight.remove(environmentID)
            releaseLifecycle(environmentID: environmentID, token: lifecycleToken)
        }
        for (sessionID, terminal) in terminalSessions where terminal.environmentID == environmentID {
            terminalSessions.removeValue(forKey: sessionID)
            await terminal.handle.close()
        }
        guard let session = sessions[environmentID] else {
            // No session: still release a reservation left by an in-flight
            // start that will not register one.
            if !startingEnvironments.contains(environmentID) {
                guestReservations[environmentID] = nil
                clearReservation(environmentID: environmentID)
                quarantinedEnvironments.remove(environmentID)
            }
            return
        }
        await performTeardownBody(environmentID: environmentID, action: action, session: session)
    }

    /// The destructive teardown body shared by `teardown` (user stop/reset)
    /// and `releaseTransientGuest` (scoped own-transient release). The caller
    /// owns the lifecycle lock and the `teardownsInFlight` marker and has
    /// kept the session registered. Returns true when the VM survived the stop
    /// and is now quarantined. Actual liveness and ownership remain observable
    /// until writeback, engine close and disk capture have all finished.
    @discardableResult
    private func performTeardownBody(
        environmentID: String,
        action: String,
        session: Session
    ) async -> Bool {
        var session = session
        let stoppingGeneration = session.generation
        defer {
            // A failed stop below registers a fresh quarantine generation.
            // Never remove that survivor or a replacement from a stale close.
            if sessions[environmentID]?.generation == stoppingGeneration {
                sessions[environmentID] = nil
            }
        }
        let guestSynchronized = await synchronizeGuestFilesystemBeforeStop(
            environmentID: environmentID, session: session)
        await session.channel.close()
        await session.handle.close()
        // Truthful stop: the engine may have refused to destroy a VM whose
        // run loop did not leave its last slice inside the stop budget. The
        // guest is then NOT stopped, so the session, its admission slot and
        // the disk stay owned by this environment until a later stop really
        // succeeds; a start on the same disk would otherwise corrupt it.
        if await session.handle.isRunning() {
            // The retained handle gets a fresh identity: any shape change that
            // captured this session before the failed stop can no longer match
            // it and can never restart a quarantined guest.
            session.generation = nextSessionGeneration()
            sessions[environmentID] = session
            quarantinedEnvironments.insert(environmentID)
            if let runtimeV2, let runtimeID = session.runtimeID {
                // Keep the working disk, the lease and the pool slot owned by
                // this quarantined environment; record the interruption. The
                // result is consumed so a refused capture is never smoothed
                // into a clean save.
                let outcome = await runtimeV2StopOutcome(
                    runtimeV2, environmentID: environmentID, runtimeID: runtimeID,
                    imageID: session.descriptor.imageID, clean: false
                )
                recordStopOutcome(
                    outcome, environmentID: environmentID, action: action, runtimeID: runtimeID
                )
            }
            lastErrors[environmentID] =
                "the Linux guest did not stop within the engine's budget and is still running; retry stopGuest (the persistent disk is preserved and no new guest will start on it)"
            lastImpacts[environmentID] =
                "\(action): \(environmentID) is STILL RUNNING (the VM refused to stop); the persistent disk and shares are preserved, the guest is quarantined and no new guest may start on it"
            FloeLogger(category: .tools).error(
                "Linux guest \(action) environment=\(environmentID) still running after the stop budget; quarantined"
            )
            return true
        }
        quarantinedEnvironments.remove(environmentID)
        guestReservations[environmentID] = nil
        clearReservation(environmentID: environmentID)
        // The guest is gone: its managed services died with it and can no
        // longer make a later scoped release refuse. In-flight command
        // counters are deliberately left to their balanced increment/decrement
        // pairs, so a stale defer can never hide a future command.
        spawnedServices[environmentID] = nil
        var stopSavedCleanly = guestSynchronized
        if let runtimeV2, let runtimeID = session.runtimeID {
            // Confirmed stop: flush + capture the delta, record the shutdown,
            // sweep the runtime dir and release the lease. The result is
            // consumed: a refused capture (retained for repair) is reported
            // truthfully instead of as a clean save. The arbiter/pool slot is
            // released by the actual stop — the VM's threads are gone and the
            // handle is closed — separately from whether the persistence
            // succeeded (the store refuses a fresh boot over the retained
            // disk until the repair completes).
            let outcome = await runtimeV2StopOutcome(
                runtimeV2, environmentID: environmentID, runtimeID: runtimeID,
                imageID: session.descriptor.imageID, clean: true,
                filesystemSynchronized: guestSynchronized
            )
            let captured = recordStopOutcome(
                outcome, environmentID: environmentID, action: action, runtimeID: runtimeID
            )
            stopSavedCleanly = guestSynchronized && captured
            await runtimeV2.releaseSlot(environmentID: environmentID, runtimeID: runtimeID)
        }
        // The VM stopped AND its runtime disk/slot work is done: nothing can
        // touch the 9P shares again, so the boot's durable share access ends
        // here. A quarantined session (returned above) keeps its lease until a
        // later stop really succeeds. The lease releases exactly once even if
        // a failure path also ran.
        session.shareAccessLease?.release()
        session.shareAccessLease = nil
        // The VM is confirmed stopped and its working disk/capture/slot work is
        // complete: no native worker or fd of this session can reach the domain
        // anymore. A quarantined survivor returned earlier and keeps the claim.
        await session.maintenanceUse?.release()
        session.maintenanceUse = nil
        if stopSavedCleanly {
            // The disk and shares are untouched; only runtime state was dropped.
            lastImpacts[environmentID] =
                "\(action): guest runtime for \(environmentID) stopped and destroyed; persistent disk and shares preserved; other environments untouched"
        } else if !guestSynchronized {
            let detail = FloeL10n.l("execution.linux_guest.pending_writes_not_confirmed")
            lastErrors[environmentID] = lastErrors[environmentID].map { "\($0); \(detail)" } ?? detail
            lastImpacts[environmentID] =
                "\(action): \(detail); existing disk and shares retained"
        }
        FloeLogger(category: .tools).info(
            "Linux guest \(action) environment=\(environmentID) activeGuests=\(guestReservations.count) reservedRAMMB=\(reservedGuestRAMMB) stopSavedCleanly=\(stopSavedCleanly)"
        )
        return false
    }

    /// The lifecycle owner has already fenced new commands. Commit the
    /// kernel's dirty filesystem pages before destroying its RAM, rather
    /// than only fsyncing the backing file after those pages were lost.
    /// A busy or poisoned guest still stops within the normal bounded
    /// channel contract, but is never reported as a clean shutdown.
    private func synchronizeGuestFilesystemBeforeStop(
        environmentID: String, session: Session
    ) async -> Bool {
        guard session.handle.requiresGuestSyncBeforeStop,
              await session.handle.isRunning() else { return true }
        let hadWriters = (activeCommands[environmentID] ?? 0) > 0
            || !(spawnedServices[environmentID]?.isEmpty ?? true)
        let channel = session.channel
        do {
            // Cleanup must complete even when the initiating task was
            // cancelled. An unstructured task owns this bounded operation;
            // no caller's scoped credential ticket may reach /bin/sync.
            let sync = Task {
                try await SensitiveProcessEnvironmentCarrier.$pending.withValue(nil) {
                    try await channel.run(argv: ["/bin/sync"], deadline: .seconds(10),
                                          maxOutputBytes: 4096, cancellation: nil)
                }
            }
            let result = try await sync.value
            return result.exitCode == 0 && !hadWriters
                && (activeCommands[environmentID] ?? 0) == 0
                && (spawnedServices[environmentID]?.isEmpty ?? true)
        } catch {
            FloeLogger(category: .tools).warning(
                "Linux guest filesystem synchronization not confirmed environment=\(environmentID)")
            return false
        }
    }

    /// Stops guests started by this task id (task ownership teardown).
    public func stop(taskID: String) async {
        let owned = sessions.filter { $0.value.taskID == taskID }.map(\.key)
        for id in owned {
            await stop(environmentID: id)
        }
    }

    /// Environment ids whose guest was started by this task.
    public func environments(taskID: String) async -> [String] {
        sessions.filter { $0.value.taskID == taskID }.map(\.key)
    }

    public func stopAll() async {
        let previousFence = restoringInitialState
        restoringInitialState = true
        defer { restoringInitialState = previousFence }
        for id in Set(sessions.keys).union(startingEnvironments) {
            await stop(environmentID: id)
        }
        await factory.shutdown()
    }

    public func sharedMachinePhase() async -> LinuxSharedMachinePhase? {
        await factory.sharedMachinePhase()
    }

    public func sharedStartupStatus() async -> LinuxSharedStartupStatus? {
        await factory.sharedStartupStatus()
    }

    func sharedStartupStatus(waitingRunID: UUID) async -> LinuxSharedStartupStatus? {
        await sharedStartupSnapshot(waitingRunID: waitingRunID)?.status
    }

    func sharedStartupSnapshot(waitingRunID: UUID) async -> LinuxStartupSnapshot? {
        let waiters = sharedBootWaiters.filter { $0.value.runID == waitingRunID }
        guard !waiters.isEmpty, let status = await factory.sharedStartupStatus(),
              status.attempt != nil else { return nil }
        // The actor is reentrant. A replacement waiter must never inherit the
        // previous attempt, even for a retry in the same run.
        let live = waiters.filter { sharedBootWaiters[$0.key] != nil }
        guard !live.isEmpty else { return nil }
        return LinuxStartupSnapshot(runID: waitingRunID, status: status,
                                    origins: Set(live.values.compactMap(\.origin)))
    }

    func sharedStartupLog() async -> String? {
        await factory.sharedStartupLog()
    }

    public func sharedMemoryStatus() async -> LinuxSharedMemoryStatus? {
        await factory.sharedMemoryStatus()
    }

    public func sharedGPUStatus() async -> ARM64GPUBudget? {
        await factory.sharedGPUStatus()
    }

    public func sharedVideoStatus() async -> ARM64VideoStatus? {
        await factory.sharedVideoStatus()
    }

    public func setSharedVideoNativeSoftware(_ enabled: Bool) async throws {
        try await factory.setSharedVideoNativeSoftware(enabled)
    }

    public func stopAll(allowing observedActivities: [LinuxGuestActivityDetail]) async throws -> [String] {
        guard factory.usesResidentMachine, !restoringInitialState else {
            throw LinuxGuestError.guestBusy(environmentID: "shared")
        }
        restoringInitialState = true
        defer { restoringInitialState = false }
        let observed = Dictionary(uniqueKeysWithValues: observedActivities.map { ($0.environmentID, $0) })
        let current = await guestActivityDetails()
        let active = Set(sessions.keys).union(startingEnvironments).union(quarantinedEnvironments)
        guard active.isSubset(of: Set(observed.keys)), current.allSatisfy({ actual in
            observed[actual.environmentID].map { actual.hasNoNewWork(since: $0) } == true
        }) else {
            throw LinuxGuestError.invalidConfiguration("Shared runtime ownership changed; inspect and coordinate with its current owners again")
        }
        for id in active { await stop(environmentID: id) }
        guard sessions.isEmpty, startingEnvironments.isEmpty, quarantinedEnvironments.isEmpty else {
            throw LinuxGuestError.stopFailed(environmentID: "shared", detail: "Some running work did not stop; the machine and files were retained")
        }
        try await factory.powerOffSharedMachine()
        guard await factory.sharedMachinePhase() == .poweredOff else {
            throw LinuxGuestError.stopFailed(environmentID: "shared", detail: "Physical power off was not confirmed")
        }
        return active.sorted()
    }

    public func sharedConfiguration() -> LinuxGuestLifecycleConfig? { factory.preferredSharedConfiguration }

    public func configureSharedMachine(_ configuration: LinuxGuestLifecycleConfig) async throws {
        guard factory.usesResidentMachine, !restoringInitialState,
              startingEnvironments.isEmpty, quarantinedEnvironments.isEmpty else {
            throw LinuxGuestError.invalidConfiguration("The shared runtime is busy; try again when it finishes starting")
        }
        restoringInitialState = true
        defer { restoringInitialState = false }
        try await factory.configureSharedMachine(configuration)
        // All projects share the same online CPUs. Preserve session/boot
        // generations, streams, forwards and task ownership when publishing it.
        for id in Array(sessions.keys) {
            sessions[id]?.descriptor.vcpus = configuration.vcpus
            sessions[id]?.descriptor.ramMB = configuration.memoryMB
        }
    }

    /// Restores only the shared physical runtime. App-owned workspaces,
    /// installed Skill records and shared downloads are outside this disk.
    public func restoreInitialState(imageID: String,
        prepareForReset: @escaping @Sendable () async throws -> Void = {}) async throws -> LinuxGuestInitialResetReceipt {
        guard factory.usesResidentMachine, !restoringInitialState else {
            throw LinuxGuestError.invalidConfiguration("The shared runtime cannot be restored right now")
        }
        restoringInitialState = true
        defer { restoringInitialState = false }
        guard let image = await images.linuxGuestImage(id: imageID),
              await images.linuxGuestImageVerificationFailure(id: imageID) == nil else {
            throw LinuxGuestError.imageNotQualified(environmentID: "shared", reason: "The initial runtime image is unavailable")
        }
        let directory: URL
        if let runtimeV2 { directory = try await runtimeV2.expandedImageDirectory(imageID: imageID) }
        else if let root = images.imageRoot { directory = root.appendingPathComponent(imageID, isDirectory: true) }
        else { throw LinuxGuestError.invalidConfiguration("The initial runtime image is unavailable") }
        if let failure = image.qualificationFailure(imageDirectory: directory) {
            throw LinuxGuestError.imageNotQualified(environmentID: "shared", reason: failure)
        }
        let affected = Set(sessions.keys).union(startingEnvironments)
        try await prepareForReset()
        await stopAll()
        guard sessions.isEmpty, startingEnvironments.isEmpty, quarantinedEnvironments.isEmpty else {
            throw LinuxGuestError.stopFailed(environmentID: "shared", detail: "Running work has not stopped; existing data was retained")
        }
        try Task.checkCancellation()
        try await factory.restoreInitialState(image: image, imageDirectory: directory)
        return LinuxGuestInitialResetReceipt(imageID: imageID, environmentIDs: affected.sorted())
    }

    public func residentRecoveryReceipt() async throws -> LinuxResidentRecoveryReceipt? {
        try await factory.residentRecoveryReceipt()
    }
    public func acquireResidentRecoveryGuard() async throws -> LinuxResidentRecoveryGuard {
        try await factory.acquireResidentRecoveryGuard()
    }
    public func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket? {
        try await factory.residentIdentityRepairTicket()
    }

    /// Explicit fresh install with the complete old resident disk retained.
    /// This uses the existing registry admission fence and real stop/join, but
    /// intentionally never resets host dependency layers or their metadata.
    public func rebuildPreservingData(imageID: String) async throws -> LinuxResidentRecoveryReceipt {
        try await rebuildPreservingData(imageID: imageID, onPhase: { _ in })
    }

    public func rebuildPreservingData(imageID: String, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        try await rebuildPreservingData(imageID: imageID, repairTicket: nil, onPhase: onPhase)
    }

    public func rebuildPreservingData(imageID: String, repairTicket: LinuxResidentRepairTicket?, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        guard factory.usesResidentMachine, !restoringInitialState else {
            throw LinuxGuestError.guestBusy(environmentID: "shared")
        }
        restoringInitialState = true
        defer { restoringInitialState = false }
        guard let image = await images.linuxGuestImage(id: imageID),
              await images.linuxGuestImageVerificationFailure(id: imageID) == nil else {
            throw LinuxGuestError.imageNotQualified(environmentID: "shared", reason: "The replacement runtime image is unavailable")
        }
        let directory: URL
        if let runtimeV2 { directory = try await runtimeV2.expandedImageDirectory(imageID: imageID) }
        else if let root = images.imageRoot { directory = root.appendingPathComponent(imageID, isDirectory: true) }
        else { throw LinuxResidentRecoveryError.invalidStorage }
        if let failure = image.qualificationFailure(imageDirectory: directory) {
            throw LinuxGuestError.imageNotQualified(environmentID: "shared", reason: failure)
        }
        let affected = Set(sessions.keys).union(startingEnvironments).union(quarantinedEnvironments)
        await stopAll()
        guard sessions.isEmpty, startingEnvironments.isEmpty, quarantinedEnvironments.isEmpty else {
            throw LinuxGuestError.stopFailed(environmentID: "shared", detail: "Running work has not stopped; existing data was retained")
        }
        try Task.checkCancellation()
        var receipt: LinuxResidentRecoveryReceipt
        if let repairTicket {
            receipt = try await factory.rebuildPreservingData(image: image, imageDirectory: directory, repairTicket: repairTicket, onPhase: onPhase)
        } else {
            receipt = try await factory.rebuildPreservingData(image: image, imageDirectory: directory, onPhase: onPhase)
        }
        receipt.environmentIDs = affected.sorted()
        return receipt
    }

    // MARK: logical-run ownership / scoped transient release

    /// Verified activity and ownership facts for every environment holding
    /// guest capacity (running, starting, stopping or stop-quarantined). The
    /// heavy-runtime arbiter consumes these to tell a logical run's own
    /// disposable tool guest from work that needs an explicit user decision;
    /// every field is a real registry measurement, never an inference.
    public func guestActivityDetails() async -> [LinuxGuestActivityDetail] {
        var details: [LinuxGuestActivityDetail] = []
        for environmentID in guestReservations.keys.sorted() {
            let terminalCount = terminalSessions.values.lazy
                .filter { $0.environmentID == environmentID }.count
            let serviceCount = spawnedServices[environmentID]?.count ?? 0
            let commandCount = activeCommands[environmentID] ?? 0
            if let session = sessions[environmentID] {
                details.append(LinuxGuestActivityDetail(
                    environmentID: environmentID,
                    ownerRunID: session.taskID,
                    running: await session.handle.isRunning(),
                    starting: startingEnvironments.contains(environmentID),
                    quarantined: quarantinedEnvironments.contains(environmentID),
                    activeCommandCount: commandCount,
                    activeTerminalCount: terminalCount,
                    activeServiceCount: serviceCount,
                    requestedForwardCount: session.forwards.count
                ))
            } else {
                // A reservation without a session is a start in flight or a
                // quarantined placeholder: never transient, never auto-released.
                details.append(LinuxGuestActivityDetail(
                    environmentID: environmentID,
                    ownerRunID: nil,
                    running: false,
                    starting: startingEnvironments.contains(environmentID),
                    quarantined: quarantinedEnvironments.contains(environmentID),
                    activeCommandCount: commandCount,
                    activeTerminalCount: terminalCount,
                    activeServiceCount: serviceCount,
                    requestedForwardCount: 0
                ))
            }
        }
        return details
    }

    /// Scoped release of a logical run's OWN transient tool guest, used by the
    /// heavy-runtime arbiter for that run's continuation. Deliberately
    /// narrower than `stop`:
    ///
    ///  * The guest must still be owned by `expectedOwnerRunID` — the run
    ///    whose tool started it on demand — and must still be verified
    ///    transient: no in-flight command (the run's own commands are waited
    ///    for, bounded), no interactive terminal, no managed service, no
    ///    requested forward and no quarantined stop.
    ///  * A guest that stopped being transient is REFUSED, never destroyed:
    ///    the caller falls back to the explicit conflict decision.
    ///  * A successful release runs the same teardown body as a user stop, so
    ///    Runtime v2 flushes/captures the working disk and releases the lease
    ///    and pool slot before the caller may map model weights.
    ///
    /// Never touches another environment and never clears a quarantine.
    public func releaseTransientGuest(
        environmentID: String,
        expectedOwnerRunID: String,
        commandDrainTimeout: Duration = .seconds(2)
    ) async -> LinuxGuestTransientReleaseOutcome {
        guard let snapshot = sessions[environmentID] else {
            return .refused(reason: "no guest session is owned for this environment")
        }
        guard LinuxGuestActivityDetail.runIDsMatch(snapshot.taskID, expectedOwnerRunID) else {
            return .refused(reason: "the guest is not owned by this logical run")
        }
        // The run's own in-flight commands finish first (bounded): a release
        // must never interrupt the command whose result the run is about to
        // use.
        let clock = ContinuousClock()
        let deadline = clock.now + commandDrainTimeout
        while (activeCommands[environmentID] ?? 0) > 0 {
            if clock.now >= deadline {
                return .refused(reason: "a command started by this run is still running in the guest")
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        if startingEnvironments.contains(environmentID) {
            return .refused(reason: "the guest is still starting")
        }
        if isShapeChangeInFlight(environmentID: environmentID) {
            return .refused(reason: "a shape change owns this environment's lifecycle")
        }
        guard teardownsInFlight.insert(environmentID).inserted else {
            return .refused(reason: "a stop is already in progress for this environment")
        }
        let lifecycleToken = nextLifecycleOperationToken()
        await acquireLifecycle(
            environmentID: environmentID, token: lifecycleToken, isShapeChange: false
        )
        defer {
            teardownsInFlight.remove(environmentID)
            releaseLifecycle(environmentID: environmentID, token: lifecycleToken)
        }
        guard let current = sessions[environmentID],
              current.generation == snapshot.generation else {
            return .refused(reason: "the guest session was replaced while this release waited")
        }
        guard await current.handle.isRunning() else {
            return .refused(reason: "the guest is no longer running")
        }
        // Revalidate after the last await. The teardown marker fences new
        // work while the still-registered session writes back and closes.
        guard LinuxGuestActivityDetail.runIDsMatch(current.taskID, expectedOwnerRunID) else {
            return .refused(reason: "the guest is not owned by this logical run")
        }
        guard (activeCommands[environmentID] ?? 0) == 0 else {
            return .refused(reason: "a command started by this run is still running in the guest")
        }
        if terminalSessions.values.contains(where: { $0.environmentID == environmentID }) {
            return .refused(reason: "an interactive terminal session is open in this guest")
        }
        if let services = spawnedServices[environmentID], !services.isEmpty {
            return .refused(reason: "a managed service is running in this guest")
        }
        guard current.forwards.isEmpty else {
            return .refused(reason: "the guest has requested host port forwards")
        }
        guard !quarantinedEnvironments.contains(environmentID) else {
            return .refused(reason: "the guest is quarantined after a failed stop")
        }
        FloeLogger(category: .tools).info(
            "Linux guest transientRelease environment=\(environmentID) owner=\(expectedOwnerRunID)"
        )
        let stillRunning = await performTeardownBody(
            environmentID: environmentID, action: "transientRelease", session: current
        )
        if stillRunning {
            return .stopFailedQuarantined(
                detail: "the guest did not stop within the engine's budget; it is quarantined and a later stop can recover it"
            )
        }
        return .released
    }

    // MARK: exclusive lifecycle transaction (hard restart)

    /// How long `beginLifecycleTransaction` / its stop wait for a start that
    /// was already in flight to abort. Bounded: a start in the middle of a VM
    /// boot is signalled to yield, never waited for forever.
    private static let lifecycleTransactionStartDrainTimeout: TimeInterval = 15

    /// Begins an exclusive stop → start transaction for one environment,
    /// reusing the registry's existing per-environment lifecycle lock (no
    /// parallel lock, no second owner). While the transaction is held a
    /// direct start, guest command, terminal or shape change is refused
    /// (`guestBusy`) instead of preempting the restart.
    ///
    /// A start already in flight (it passed its shape-change check before
    /// this call) is signalled to abort through the same `pendingStops`
    /// mechanism an explicit stop uses, and the transaction waits, bounded,
    /// for its marker to clear. A second transaction for the same
    /// environment is refused. The caller must always pair this with
    /// `endLifecycleTransaction`.
    public func beginLifecycleTransaction(environmentID: String) async throws -> UInt64 {
        guard await environments.linuxGuestEnvironment(id: environmentID) != nil else {
            throw LinuxGuestError.notOwned(environmentID: environmentID)
        }
        guard lifecycleTransactions[environmentID] == nil else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        let token = nextLifecycleOperationToken()
        // Shape-change-like ownership: `isShapeChangeInFlight` is the
        // predicate every direct start/reshape already checks, so this adds
        // no parallel lock and no second predicate.
        await acquireLifecycle(
            environmentID: environmentID, token: token, isShapeChange: true
        )
        // From here no NEW start can pass its shape-change check. A start
        // already in flight must be asked to abort: it would otherwise boot a
        // second VM on this environment's disk while the transaction prepares
        // its replacement.
        if startingEnvironments.contains(environmentID) {
            pendingStops.insert(environmentID)
            HeavyRuntimeArbiter.shared.cancelLinuxStart(environmentID: environmentID)
            let deadline = Date().addingTimeInterval(Self.lifecycleTransactionStartDrainTimeout)
            while startingEnvironments.contains(environmentID), Date() < deadline {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let drained = !startingEnvironments.contains(environmentID)
            pendingStops.remove(environmentID)
            guard drained else {
                releaseLifecycle(environmentID: environmentID, token: token)
                throw LinuxGuestError.guestBusy(environmentID: environmentID)
            }
        }
        lifecycleTransactions[environmentID] = token
        FloeLogger(category: .tools).info(
            "Linux guest lifecycle transaction began environment=\(environmentID)"
        )
        return token
    }

    /// Ends a lifecycle transaction and releases the environment's lifecycle
    /// lock. A stale token (already ended) is ignored. A quarantine left by a
    /// stop that never confirmed is preserved: only a later successful stop
    /// clears it.
    public func endLifecycleTransaction(environmentID: String, token: UInt64) async {
        guard lifecycleTransactions[environmentID] == token else { return }
        lifecycleTransactions[environmentID] = nil
        releaseLifecycle(environmentID: environmentID, token: token)
        FloeLogger(category: .tools).info(
            "Linux guest lifecycle transaction ended environment=\(environmentID)"
        )
    }

    /// Stops the actual instance under the transaction's ownership. The
    /// transaction already owns the lifecycle lock, so this neither
    /// re-acquires it nor deadlocks; the destructive body and the truthful
    /// quarantine semantics are the same as an explicit stop. The caller
    /// still verifies the outcome through the read-only probes.
    public func stopForLifecycleTransaction(environmentID: String, token: UInt64) async {
        guard lifecycleTransactions[environmentID] == token else { return }
        await performLockedTeardown(environmentID: environmentID, action: "hardRestart")
    }

    /// Starts the replacement instance under the transaction's ownership,
    /// carrying the explicit typed shape. Refuses when the transaction no
    /// longer owns the environment.
    ///
    /// This is a REAL boot path: the replacement takes the same boot-pair
    /// auto-adoption step and the same start lease as an ordinary start, so a
    /// pending verified pair is adopted on restart and a commit can never
    /// interleave with the replacement's boot-path resolution. The lifecycle
    /// transaction token only replaces the shape-change refusal in the start
    /// body; the boot-asset gate is a separate latch, so there is no double
    /// lock and no self-deadlock.
    public func startForLifecycleTransaction(
        environmentID: String,
        token: UInt64,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool {
        guard lifecycleTransactions[environmentID] == token else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        let selected = await environments.linuxGuestEnvironment(id: environmentID)
        if let failure = selected?.imageResolutionFailure {
            lastErrors[environmentID] = failure
            throw LinuxGuestError.imageNotQualified(environmentID: environmentID, reason: failure)
        }
        let imageID = selected?.imageID
        return try await bootAssetStart(imageID: imageID, environmentID: environmentID, taskID: taskID) {
            try await self.start(
                environmentID: environmentID,
                taskID: taskID,
                explicitShape: shape,
                transactionToken: token
            )
        }
    }

    /// One observable boundary of the raced orderly-poweroff stage.
    fileprivate enum PoweroffRaceEvent: Sendable {
        /// The session's liveness dropped: the machine left.
        case poweredOff
        /// The command answered (the machine demonstrably did not go down).
        case commandCompleted(exitCode: Int32, stderr: String)
        /// The command threw; the machine may still have gone down.
        case commandFailed(description: String)
        /// The deadline elapsed with the machine alive / a cancelled watcher.
        case aliveAtDeadline
    }

    /// Settles exactly ONE race event: the first reporter wins, later
    /// reports (and a late waiter) observe the settled value. A plain actor:
    /// the race is per-call, never hot-path, and the continuation hop keeps
    /// the structured caller free of unstructured-task leaks.
    fileprivate actor PoweroffRaceFirst {
        private var settled: PoweroffRaceEvent?

        func report(_ event: PoweroffRaceEvent) {
            guard settled == nil else { return }
            settled = event
            let parked = continuation
            continuation = nil
            parked?.resume(returning: event)
        }

        func wait() async -> PoweroffRaceEvent {
            // Actor-serialized against report: the settled check and the
            // continuation registration cannot interleave with a report.
            if let event = settled { return event }
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                if let event = settled {
                    self.continuation = nil
                    continuation.resume(returning: event)
                }
            }
        }

        private var continuation: CheckedContinuation<PoweroffRaceEvent, Never>?
    }

    /// Runs ONE bounded ordered stage command on the transaction-owned
    /// session's console channel. The transaction token is the authority:
    /// the admission check is the token comparison, NOT a lifecycle-lock
    /// acquisition, so the ordered soft-restart sequence never deadlocks on
    /// the lease it holds. External commands stay refused (`guestBusy`) for
    /// the whole transaction window.
    public func runForLifecycleTransaction(
        environmentID: String,
        token: UInt64,
        argv: [String],
        timeout: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        guard lifecycleTransactions[environmentID] == token else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard let session = sessions[environmentID],
              await session.handle.isRunning() else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        return try await session.channel.run(
            argv: argv,
            timeout: timeout,
            maxOutputBytes: nil,
            cancellation: cancellation
        )
    }

    /// Submits the orderly poweroff (`<poweroffPath> -f`) on the
    /// transaction-owned session and reports which boundary was observed.
    /// The orderly poweroff ends the whole machine, so the command is
    /// expected to NEVER answer END: the observable boundaries are the
    /// machine leaving (`.poweredOff`), the command answering
    /// (`.refused`/`.completedWithoutPoweringOff`), or no boundary inside
    /// the deadline (`.unconfirmed` — an unknown outcome, never a force
    /// reset here).
    ///
    /// The liveness poll and the command run as INDEPENDENT unstructured
    /// tasks raced through a first-event box, NOT in a structured task
    /// group: a structured group cannot return while a cancelled child is
    /// still blocked in `channel.run`'s token stream, and cancelling that
    /// child kills its own timeout machinery, turning every non-exit path
    /// into a multi-minute wait cycle. Here each reporter owns its bounded
    /// completion:
    ///
    ///  * Machine wins (`.poweredOff`): the exact captured, PROVEN-exited
    ///    machine's channel is closed BEFORE the command task is joined, so
    ///    its blocked reader wakes immediately; nothing waits for the later
    ///    disk capture. Only that old channel is touched.
    ///  * Command answers or errors: the machine is alive; the outcome is
    ///    known (or re-read for liveness before being called unknown).
    ///  * Deadline elapses with the machine alive (`.unconfirmed`): the
    ///    command task is NOT cancelled — it keeps its own channel timeout/
    ///    interrupt/recovery machinery and finishes independently, bounded.
    ///    A live, unconfirmed machine's channel is NEVER closed or reset
    ///    merely to finish the race.
    ///
    /// The caller's cancellation token is deliberately not forwarded into
    /// the poweroff command: a submitted poweroff is never retracted, and an
    /// interrupt-driven END would masquerade as the guest's own refusal.
    /// Post-submission cancellation is reported by the orchestrator as the
    /// real outcome — committed or unknown, never a clean cancel.
    public func requestOrderlyPoweroffForLifecycleTransaction(
        environmentID: String,
        token: UInt64,
        argv: [String],
        deadline: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestSoftRestartPoweroffOutcome {
        guard lifecycleTransactions[environmentID] == token else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard let session = sessions[environmentID],
              await session.handle.isRunning() else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        let budget = max(0.05, deadline)
        let deadlineClock = ContinuousClock.now.advanced(by: .seconds(budget))
        let handle = session.handle
        let channel = session.channel
        let first = PoweroffRaceFirst()
        let watcher = Task { [handle] in
            while true {
                if Task.isCancelled || cancellation?.isCancelled == true {
                    await first.report(.aliveAtDeadline)
                    return
                }
                if !(await handle.isRunning()) {
                    await first.report(.poweredOff)
                    return
                }
                if ContinuousClock.now >= deadlineClock {
                    await first.report(.aliveAtDeadline)
                    return
                }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        // Independent command completion: NOT a child of any structured
        // scope, so its own bounded channel machinery (timeout → interrupt →
        // recovery) stays live even after this call returns.
        let command = Task { [channel] in
            do {
                let result = try await channel.run(
                    argv: argv,
                    timeout: budget,
                    maxOutputBytes: nil,
                    cancellation: nil
                )
                await first.report(.commandCompleted(
                    exitCode: result.exitCode, stderr: result.stderr
                ))
            } catch {
                await first.report(.commandFailed(description: error.localizedDescription))
            }
        }
        let event = await first.wait()
        switch event {
        case .poweredOff:
            // The exact captured machine has PROVEN exited while this
            // transaction still excludes a replacement. Close only that old
            // channel before joining the command task: its reader wakes from
            // the stream finish instead of hanging until the later disk
            // capture. A live machine never reaches this branch.
            watcher.cancel()
            await channel.close()
            await command.value
            return .poweredOff
        case .commandCompleted(let exitCode, let stderr):
            watcher.cancel()
            if exitCode == 0 {
                return .completedWithoutPoweringOff(exitCode: exitCode)
            }
            return .refused(
                exitCode: exitCode,
                detail: String(stderr.prefix(200))
            )
        case .commandFailed(let description):
            watcher.cancel()
            // The machine may have gone down between the command error
            // and now: re-read liveness before calling it unknown. Only a
            // PROVEN-exited machine's channel is closed here.
            if await !(handle.isRunning()) {
                await channel.close()
                await command.value
                return .poweredOff
            }
            return .unconfirmed(detail:
                "the poweroff command failed without the machine leaving: \(description)")
        case .aliveAtDeadline:
            // The machine stayed alive past the budget and the command has
            // not answered. The command task is left to its own bounded
            // channel timeout/interrupt/recovery — the live channel is
            // deliberately NOT closed and the guest is NOT reset.
            watcher.cancel()
            return .unconfirmed(detail:
                "the guest stayed alive past the \(Int(budget))s orderly-poweroff deadline")
        }
    }

    /// Destructive teardown of an environment whose lifecycle lock the CALLER
    /// already owns (an explicit transaction): no lock acquisition, no
    /// deadlock, but the same marker, terminal close, retained ownership and
    /// truthful quarantine semantics as `teardown`. A start that slipped in
    /// before the transaction's own admission check is signalled and waited
    /// for, bounded, so no second VM can be booting while the replacement is
    /// prepared.
    @discardableResult
    private func performLockedTeardown(environmentID: String, action: String) async -> Bool {
        let markerOwned = teardownsInFlight.insert(environmentID).inserted
        defer { if markerOwned { teardownsInFlight.remove(environmentID) } }
        if startingEnvironments.contains(environmentID) {
            pendingStops.insert(environmentID)
            HeavyRuntimeArbiter.shared.cancelLinuxStart(environmentID: environmentID)
            let deadline = Date().addingTimeInterval(Self.lifecycleTransactionStartDrainTimeout)
            while startingEnvironments.contains(environmentID), Date() < deadline {
                try? await Task.sleep(nanoseconds: 5_000_000)
            }
            let drained = !startingEnvironments.contains(environmentID)
            pendingStops.remove(environmentID)
            guard drained else {
                // A start that refuses to yield keeps the environment: the
                // transaction's stop did not reach a state it can start a
                // replacement from, and the caller's verification will refuse.
                lastErrors[environmentID] =
                    "a concurrent guest start did not yield to the \(action); the restart did not proceed"
                return false
            }
        }
        for (sessionID, terminal) in terminalSessions where terminal.environmentID == environmentID {
            terminalSessions.removeValue(forKey: sessionID)
            await terminal.handle.close()
        }
        guard let session = sessions[environmentID] else {
            if !startingEnvironments.contains(environmentID) {
                guestReservations[environmentID] = nil
                clearReservation(environmentID: environmentID)
                quarantinedEnvironments.remove(environmentID)
            }
            return false
        }
        return await performTeardownBody(environmentID: environmentID, action: action, session: session)
    }

    /// Changes the running guest's memory tier through the safe
    /// stop → flush → restart path. Kept for call-site compatibility;
    /// forwards to `setShape` without changing the vCPU count.
    public func setMemoryTier(environmentID: String, ramMB: Int) async throws {
        try await setShape(
            environmentID: environmentID,
            ramMB: ramMB,
            vcpus: sessions[environmentID]?.descriptor.vcpus ?? 1
        )
    }

    /// Changes the running guest's full shape (RAM tier + vCPU count) through
    /// the safe stop → flush → restart path. Documented boundary: the pinned
    /// Linux runtime engine allocates guest RAM and its harts once at create time
    /// and exposes no balloon/resize or hotplug API, so an online shape
    /// change is impossible by construction — the machine is stopped (its
    /// working disk stays exactly where it is), recreated with the new shape,
    /// and the console stream and command channel survive the reboot (the
    /// same boundary the in-guest runner upgrade already uses). The budget
    /// is validated BEFORE anything is disrupted, a failed restart restores
    /// the previous shape, and the whole sequence is serialized against
    /// teardown/start by the per-environment lifecycle lock: the session
    /// captured here is revalidated after every suspension, so a stale shape
    /// change can never restart the old handle, rebook a released reservation
    /// or overwrite a replacement session.
    public func setShape(environmentID: String, ramMB: Int, vcpus: Int) async throws {
        guard !restoringInitialState else { throw LinuxGuestError.guestBusy(environmentID: environmentID) }
        if isLifecycleTransactionInFlight(environmentID: environmentID) {
            // A hard restart owns the environment across its stop → start
            // window: a shape change must not preempt (or queue behind) it.
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        // Fast fail without a session, then capture the identity this request
        // is about. The capture is only a candidate; it is revalidated under
        // the lifecycle lock before anything is touched.
        guard let snapshot = sessions[environmentID], await snapshot.handle.isRunning() else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        let lifecycleToken = nextLifecycleOperationToken()
        await acquireLifecycle(
            environmentID: environmentID, token: lifecycleToken, isShapeChange: true
        )
        defer { releaseLifecycle(environmentID: environmentID, token: lifecycleToken) }
        guard isCurrentSession(environmentID: environmentID, generation: snapshot.generation),
              let session = sessions[environmentID] else {
            // A stop removed the session — or a replacement start registered a
            // new handle — while this request waited: the request belongs to
            // the old guest and must not touch the new one.
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        guard !teardownsInFlight.contains(environmentID) else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard !startingEnvironments.contains(environmentID) else {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard let setRAMMB = session.handle.setRAMMB else {
            throw LinuxGuestError.invalidConfiguration("this guest session does not support memory tiers")
        }
        let tier = RuntimeMemoryTier.tier(forRequestedMB: ramMB, minimumMB: limits.minRAMMB)
        let clamped = limits.clampedRAMMB(tier.mb)
        let previous = limits.clampedRAMMB(session.descriptor.ramMB)
        let previousVCPUs: Int = {
            (try? releasePolicy.resolve(requestedVCPUs: session.descriptor.vcpus))?.count ?? 1
        }()
        let requestedVCPUs: GuestVCPUCount
        do {
            requestedVCPUs = try releasePolicy.resolve(requestedVCPUs: vcpus)
        } catch GuestReleaseShapeError.invalidVCPUCount {
            throw LinuxGuestError.invalidConfiguration(
                "invalid guest core count \(vcpus); this release supports 1 or 2"
            )
        } catch GuestReleaseShapeError.unsupportedReleaseVCPUCount {
            throw LinuxGuestError.releaseShapeUnsupported(
                requested: vcpus, maximum: releasePolicy.maximumSupportedVCPUs
            )
        }
        if requestedVCPUs.count == previousVCPUs {
            // RAM-only path: pure retier, planned through the RAM-only seam.
            guard clamped != previous else { return }
            try await applyShapeChange(
                environmentID: environmentID,
                session: session,
                ramMB: clamped,
                vcpus: nil,
                previousRAMMB: previous,
                previousVCPUs: previousVCPUs,
                setRAMMB: setRAMMB,
                setVCPUs: nil
            )
            return
        }
        guard let setVCPUs = session.handle.setVCPUs else {
            throw LinuxGuestError.invalidConfiguration(
                "this guest session does not support vCPU changes"
            )
        }
        try await applyShapeChange(
            environmentID: environmentID,
            session: session,
            ramMB: clamped,
            vcpus: requestedVCPUs.count,
            previousRAMMB: previous,
            previousVCPUs: previousVCPUs,
            setRAMMB: setRAMMB,
            setVCPUs: setVCPUs
        )
    }

    /// The disruptive half of a shape change, run while `setShape` holds the
    /// environment's lifecycle lock. The lock keeps a teardown's destructive
    /// phase (delta capture, working-disk/lease/slot release) from overlapping
    /// a reshape restart; `teardownsInFlight` is re-checked after every await
    /// so a stop that lands meanwhile always wins — this method then leaves the
    /// stopped handle to that stop instead of restarting, rebooking or
    /// confirming anything.
    private func applyShapeChange(
        environmentID: String,
        session: Session,
        ramMB: Int,
        vcpus: Int?,
        previousRAMMB: Int,
        previousVCPUs: Int,
        setRAMMB: @Sendable (Int) -> Void,
        setVCPUs: (@Sendable (Int) throws -> Void)?
    ) async throws {
        // Budget validation BEFORE any disruption: the requested shape must fit
        // next to the other running guests, or the VM stays untouched. Nothing
        // is stopped if this throws.
        if let runtimeV2 {
            if let vcpus {
                try await runtimeV2.planReshape(
                    environmentID: environmentID,
                    ramMB: ramMB,
                    vcpus: vcpus,
                    currentVCPUs: previousVCPUs,
                    imageID: session.descriptor.imageID
                )
            } else {
                try await runtimeV2.planRetier(environmentID: environmentID, ramMB: ramMB)
            }
        } else {
            let others = reservedGuestRAMMB - previousRAMMB
            guard others + ramMB <= limits.maxGuestRAMMB else {
                throw LinuxGuestError.capacityReached(
                    detail: "moving to the \(ramMB) MB tier would reserve \(others + ramMB) MB of the \(limits.maxGuestRAMMB) MB device guest RAM budget; \(others) MB is reserved by other guests"
                )
            }
        }
        // From here on the guest is disrupted; the caller's task is only
        // honoured before the stop, and a registered teardown always wins.
        try Task.checkCancellation()
        try requireShapeChangeOwnership(environmentID: environmentID)
        if session.handle.requiresGuestSyncBeforeStop {
            guard (activeCommands[environmentID] ?? 0) == 0,
                  spawnedServices[environmentID]?.isEmpty ?? true,
                  !terminalSessions.values.contains(where: { $0.environmentID == environmentID }) else {
                throw LinuxGuestError.guestBusy(environmentID: environmentID)
            }
            guard await synchronizeGuestFilesystemBeforeStop(environmentID: environmentID, session: session) else {
                throw LinuxGuestError.invalidConfiguration(
                    FloeL10n.l("execution.linux_guest.finish_saving_before_resource_change"))
            }
            try requireShapeChangeOwnership(environmentID: environmentID)
        }
        await session.handle.stop()
        try requireShapeChangeOwnership(environmentID: environmentID)
        let changeLabel = vcpus == nil ? "memory-tier change" : "shape change"
        let shapeLabel = vcpus == nil
            ? "the previous \(previousRAMMB) MB tier stays in effect"
            : "the previous \(previousRAMMB) MB / \(previousVCPUs) vCPU shape stays in effect"
        guard await session.handle.isRunning() == false else {
            throw LinuxGuestError.stopFailed(
                environmentID: environmentID,
                detail: "the guest did not stop for the \(changeLabel); \(shapeLabel)"
            )
        }
        try requireShapeChangeOwnership(environmentID: environmentID)
        setRAMMB(ramMB)
        // Last-boundary release gate (B4): setShape and planReshape already
        // validated this count; a throw here means the machine itself still
        // refuses the unqualified shape, so roll the previous shape back in
        // before restarting instead of booting a silently different one.
        do {
            try setVCPUs?(vcpus ?? previousVCPUs)
        } catch {
            setRAMMB(previousRAMMB)
            try? setVCPUs?(previousVCPUs)
            if !teardownsInFlight.contains(environmentID) {
                try? await session.handle.start()
            }
            throw error
        }
        do {
            try await session.handle.start()
        } catch {
            // Rollback: restore the previous shape and, unless a stop is
            // already registered (it owns the handle and will close it), try
            // to bring the guest back exactly as it was. The session stays
            // registered either way, so a later start/stop can heal a failed
            // rollback.
            setRAMMB(previousRAMMB)
            try? setVCPUs?(previousVCPUs)
            if !teardownsInFlight.contains(environmentID) {
                try? await session.handle.start()
            }
            throw error
        }
        guard !teardownsInFlight.contains(environmentID) else {
            // A stop landed while the restart was in flight. The VM is running
            // again at the requested shape; the teardown waiting on this lock
            // owns the handle from here and will stop it. Do not rebook the new
            // shape, re-register the session or confirm anything.
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        guard isCurrentSession(environmentID: environmentID, generation: session.generation) else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        var updated = session
        updated.descriptor.ramMB = ramMB
        if let vcpus { updated.descriptor.vcpus = vcpus }
        sessions[environmentID] = updated
        guestReservations[environmentID] = ramMB
        publishReservation(environmentID: environmentID, ramMB: ramMB)
        if let runtimeV2 {
            if let vcpus {
                await runtimeV2.confirmReshape(
                    environmentID: environmentID, ramMB: ramMB, vcpus: vcpus
                )
            } else {
                await runtimeV2.confirmTier(environmentID: environmentID, ramMB: ramMB)
            }
        }
    }

    /// Re-checks, after every await in the disruptive path, that this shape
    /// change still owns the environment: no stop was registered and no start
    /// slipped in. The operation aborts without touching the guest otherwise.
    private func requireShapeChangeOwnership(environmentID: String) throws {
        if teardownsInFlight.contains(environmentID) {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
        if startingEnvironments.contains(environmentID) {
            throw LinuxGuestError.guestBusy(environmentID: environmentID)
        }
    }

    // MARK: interactive sessions

    public func openSession(
        environmentID: String,
        sessionID: String,
        argv: [String],
        workingDirectory: String?,
        columns: Int,
        rows: Int
    ) async throws {
        let session = try await runningSessionForNewWork(environmentID: environmentID)
        guard terminalSessions[sessionID] == nil else {
            throw LinuxGuestError.invalidConfiguration("session \(sessionID) already exists")
        }
        let handle = try await session.channel.openSession(
            sessionID: sessionID,
            argv: argv,
            workingDirectory: workingDirectory,
            columns: columns,
            rows: rows
        )
        terminalSessions[sessionID] = TerminalSession(environmentID: environmentID, handle: handle)
    }

    /// Reads buffered terminal output. Returns nil when the session is
    /// unknown; the tuple's info carries aliveness/exit state.
    public func readSession(
        sessionID: String,
        maxBytes: Int,
        waitMs: Int
    ) async -> (output: Data, info: LinuxGuestSessionInfo)? {
        guard let terminal = terminalSessions[sessionID] else { return nil }
        var collected = Data()
        let deadline = Date().addingTimeInterval(Double(max(0, waitMs)) / 1000)
        var sawData = false
        while collected.count < maxBytes {
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 || !sawData else { break }
            let wait = sawData ? min(20, max(0, Int(remaining * 1000))) : max(0, Int(remaining * 1000))
            guard let chunk = await terminal.handle.nextOutput(timeoutMs: wait) else {
                if await terminal.handle.isFinished { break }
                if sawData { break }
                break
            }
            sawData = true
            collected.append(chunk)
        }
        let info = LinuxGuestSessionInfo(
            sessionID: sessionID,
            alive: await !terminal.handle.isFinished,
            exitCode: await terminal.handle.terminalExitCode,
            failure: await terminal.handle.failure
        )
        if await terminal.handle.isFinished {
            terminalSessions[sessionID] = nil
        }
        return (collected, info)
    }

    public func writeSession(sessionID: String, text: String) async throws {
        guard let terminal = terminalSessions[sessionID] else {
            throw LinuxGuestError.notRunning(environmentID: "session \(sessionID)")
        }
        try await terminal.handle.write(text)
    }

    public func signalSession(sessionID: String, signal: LinuxGuestSessionSignal) async {
        guard let terminal = terminalSessions[sessionID] else { return }
        await terminal.handle.signal(signal)
    }

    public func resizeSession(sessionID: String, columns: Int, rows: Int) async {
        guard let terminal = terminalSessions[sessionID] else { return }
        await terminal.handle.signal(.window, rows: rows, columns: columns)
    }

    public func closeSession(sessionID: String) async {
        guard let terminal = terminalSessions.removeValue(forKey: sessionID) else { return }
        await terminal.handle.close()
    }

    public func sessionInfo(sessionID: String) async -> LinuxGuestSessionInfo? {
        guard let terminal = terminalSessions[sessionID] else { return nil }
        return LinuxGuestSessionInfo(
            sessionID: sessionID,
            alive: await !terminal.handle.isFinished,
            exitCode: await terminal.handle.terminalExitCode
        )
    }

    public func addForward(environmentID: String, forward: LinuxGuestServiceForward) async throws {
        let session = try await runningSessionForNewWork(environmentID: environmentID)
        guard session.forwards.count < limits.maxServiceForwards else {
            throw LinuxGuestError.invalidConfiguration(
                "at most \(limits.maxServiceForwards) host forwards are supported per guest"
            )
        }
        // Revalidate the captured session identity after the await: a stop or
        // shape change may have replaced it, and writing the stale copy back
        // would resurrect its descriptor over the replacement.
        guard let current = sessions[environmentID],
              current.generation == session.generation else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        try await current.handle.addForward(forward)
        guard var latest = sessions[environmentID], latest.generation == current.generation else {
            try? await current.handle.removeForward(forward)
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        latest.forwards.append(forward)
        sessions[environmentID] = latest
    }

    public func removeForward(environmentID: String, forward: LinuxGuestServiceForward) async {
        guard let session = sessions[environmentID] else { return }
        try? await session.handle.removeForward(forward)
        guard var latest = sessions[environmentID], latest.generation == session.generation else { return }
        latest.forwards.removeAll { $0 == forward }
        sessions[environmentID] = latest
    }

    // MARK: background services (exec.localService)

    /// The environment 9P table that is authoritative at this instant.
    private enum CurrentEnvironmentShares {
        case resolved([LinuxGuestShare])
        /// A Runtime v2 substrate is configured but cannot name the
        /// environment's data directory. Callers must omit the environment
        /// share (fail closed): a v2 boot never mounts the legacy layer, so
        /// advertising it would stage bytes the guest cannot see.
        case unavailable
    }

    /// Resolve the share table a boot would really mount at this instant.
    ///
    /// - A registered session's descriptor is the exact table its guest
    ///   mounted, including the Runtime v2 data directory chosen at boot.
    /// - With no session, the CURRENT Runtime v2 substrate answers the same
    ///   per-environment data directory the boot path uses. That answer is a
    ///   pure layout read: it never prepares, migrates, creates a directory,
    ///   boots a VM or downloads.
    /// - Without Runtime v2 the legacy provider descriptor is authoritative.
    ///
    /// A reconnect can replace the substrate while the mapping call is
    /// suspended. `wiringGeneration` makes that detectable: a stale answer is
    /// discarded and resolved again against the new wiring (bounded retry);
    /// if the wiring keeps changing the environment share is fenced off.
    private func currentEnvironmentShares(
        environmentID: String,
        descriptor: LinuxGuestEnvironmentDescriptor
    ) async -> CurrentEnvironmentShares {
        if factory.usesResidentMachine { return .resolved(sessions[environmentID]?.descriptor.shares ?? descriptor.shares) }
        if let session = sessions[environmentID] {
            return .resolved(session.descriptor.shares)
        }
        for _ in 0..<3 {
            let generation = wiringGeneration
            guard let runtimeV2 else {
                // No v2 substrate is active: the legacy layer is exactly what
                // the next start boots, so preserving it is not a fallback.
                return .resolved(descriptor.shares)
            }
            guard let dataDirectory = await runtimeV2.environmentDataDirectoryIfKnown(
                environmentID: environmentID
            ) else {
                // A configured substrate that cannot answer must never turn
                // into a legacy advertisement.
                return .unavailable
            }
            guard wiringGeneration == generation else { continue }
            var shares = descriptor.shares
            shares.removeAll { $0.tag == LinuxGuestShare.environmentTag }
            shares.insert(
                LinuxGuestShare(
                    tag: LinuxGuestShare.environmentTag,
                    hostDirectory: dataDirectory
                ),
                at: 0
            )
            return .resolved(shares)
        }
        return .unavailable
    }

    /// Guest-side operations for the local-service supervisor. These keep the
    /// same single-session rule as commands and sessions: a SPAWN/KILL/ALIVE
    /// exchange owns the console only while it is in flight.
    ///
    /// Only the 9P table follows the live substrate; `writableDirectory`
    /// remains the legacy layer because Runtime v2 consumes it as the
    /// migration input and the lifecycle config still lives there.
    public func guestDescriptor(environmentID: String) async -> LinuxGuestEnvironmentDescriptor? {
        guard var descriptor = await environments.linuxGuestEnvironment(id: environmentID) else {
            return nil
        }
        switch await currentEnvironmentShares(
            environmentID: environmentID, descriptor: descriptor
        ) {
        case .resolved(let shares):
            descriptor.shares = shares
        case .unavailable:
            descriptor.shares.removeAll { $0.tag == LinuxGuestShare.environmentTag }
        }
        return descriptor
    }

    /// Host↔guest path mapping for this environment's 9p shares. This is the
    /// same live table the boot mounts, so a component staged through it is
    /// visible at `/floe/env`; a configured-but-unanswerable Runtime v2
    /// mapping removes the environment share instead of reverting to legacy.
    public func linuxGuestPathMap(environmentID: String) async -> LinuxGuestPathMap? {
        guard let descriptor = await environments.linuxGuestEnvironment(id: environmentID) else { return nil }
        switch await currentEnvironmentShares(
            environmentID: environmentID, descriptor: descriptor
        ) {
        case .resolved(let shares):
            return LinuxGuestPathMap(shares: shares)
        case .unavailable:
            return LinuxGuestPathMap(
                shares: descriptor.shares.filter { $0.tag != LinuxGuestShare.environmentTag }
            )
        }
    }

    public func guestSpawn(
        environmentID: String, argv: [String], workingDirectory: String?, logPath: String,
        timeout: TimeInterval, cancellation: CancellationToken?
    ) async throws -> Int32 {
        try await guestSpawnOwnedService(environmentID: environmentID, argv: argv,
            workingDirectory: workingDirectory, logPath: logPath, timeout: timeout, cancellation: cancellation).pid
    }

    public func guestSpawnOwnedService(
        environmentID: String, argv: [String], workingDirectory: String?, logPath: String,
        timeout: TimeInterval, cancellation: CancellationToken?
    ) async throws -> LinuxGuestServiceProcessReceipt {
        let session = try await runningSessionForNewWork(environmentID: environmentID)
        beginActiveCommand(environmentID: environmentID)
        defer { endActiveCommand(environmentID: environmentID) }
        let controlGeneration = await session.channel.serviceControlGeneration
        guard sessions[environmentID]?.generation == session.generation else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        do {
            let pid = try await session.channel.spawnService(argv: argv, workingDirectory: workingDirectory,
                logPath: logPath, timeout: timeout, cancellation: cancellation)
            let receipt = LinuxGuestServiceProcessReceipt(environmentID: environmentID,
                generation: session.generation, pid: pid)
            // Keep the captured owner even if a stop/restart crossed SPAWN.
            // Its later proof/cleanup must never be routed to the new guest.
            ownedServiceBindings[receipt.reference] = OwnedServiceBinding(receipt: receipt,
                channel: session.channel, handle: session.handle, controlGeneration: controlGeneration)
            if serviceSessionMatches(receipt, channel: session.channel) {
                spawnedServices[environmentID, default: []].insert(receipt.reference)
            }
            return receipt
        } catch {
            if sessions[environmentID]?.generation == session.generation {
                lastErrors[environmentID] = error.localizedDescription
            }
            if await session.channel.isPoisoned,
               serviceSessionMatches(environmentID: environmentID, generation: session.generation, channel: session.channel) {
                await stop(environmentID: environmentID)
            }
            throw error
        }
    }

    private func serviceSessionMatches(environmentID: String, generation: UInt64,
        channel: LinuxGuestCommandChannel) -> Bool {
        guard let current = sessions[environmentID] else { return false }
        return current.generation == generation && current.channel === channel
    }

    private func serviceSessionMatches(_ receipt: LinuxGuestServiceProcessReceipt,
        channel: LinuxGuestCommandChannel) -> Bool {
        serviceSessionMatches(environmentID: receipt.environmentID, generation: receipt.generation, channel: channel)
    }

    private func ownedServiceBinding(_ receipt: LinuxGuestServiceProcessReceipt) throws -> OwnedServiceBinding {
        guard let binding = ownedServiceBindings[receipt.reference], binding.receipt == receipt else {
            throw LinuxGuestError.consoleUnavailable("the original guest service owner cannot be verified")
        }
        return binding
    }

    public func guestOwnedServiceState(_ receipt: LinuxGuestServiceProcessReceipt,
        timeout: TimeInterval) async throws -> LinuxGuestServiceProcessState {
        if closedServiceReceipts[receipt.reference] == receipt { return .exited }
        let binding = try ownedServiceBinding(receipt)
        if let terminal = binding.terminal { return terminal }
        let running = await binding.handle.isRunning()
        _ = try ownedServiceBinding(receipt)
        if !running {
            ownedServiceBindings[receipt.reference]?.terminal = .environmentGone
            return .environmentGone
        }
        guard serviceSessionMatches(receipt, channel: binding.channel) else {
            throw LinuxGuestError.consoleUnavailable("the service's original guest generation is no longer available")
        }
        let alive = try await binding.channel.serviceTreeAlive(pid: receipt.pid,
            generation: binding.controlGeneration, timeout: timeout)
        _ = try ownedServiceBinding(receipt)
        guard serviceSessionMatches(receipt, channel: binding.channel) else {
            throw LinuxGuestError.consoleUnavailable("the service's guest generation changed during its liveness query")
        }
        if !alive { ownedServiceBindings[receipt.reference]?.terminal = .exited }
        return alive ? .running : .exited
    }

    public func guestStopOwnedService(_ receipt: LinuxGuestServiceProcessReceipt,
        timeout: TimeInterval) async throws -> Bool {
        if closedServiceReceipts[receipt.reference] == receipt { return true }
        let binding = try ownedServiceBinding(receipt)
        if binding.terminal != nil { return true }
        let running = await binding.handle.isRunning()
        _ = try ownedServiceBinding(receipt)
        if !running {
            ownedServiceBindings[receipt.reference]?.terminal = .environmentGone
            return true
        }
        guard serviceSessionMatches(receipt, channel: binding.channel) else {
            throw LinuxGuestError.consoleUnavailable("the service's original guest generation is no longer available")
        }
        let confirmed = try await binding.channel.killServiceAndJoin(pid: receipt.pid,
            generation: binding.controlGeneration, timeout: timeout)
        _ = try ownedServiceBinding(receipt)
        guard serviceSessionMatches(receipt, channel: binding.channel) else {
            throw LinuxGuestError.consoleUnavailable("the service's guest generation changed before termination was confirmed")
        }
        if confirmed { ownedServiceBindings[receipt.reference]?.terminal = .exited }
        return confirmed
    }

    public func guestEnsureOwnedServiceForward(_ receipt: LinuxGuestServiceProcessReceipt,
        forward: LinuxGuestServiceForward) async throws {
        let binding = try ownedServiceBinding(receipt)
        guard binding.terminal == nil, !binding.forwardPending, binding.forward == nil,
              serviceSessionMatches(receipt, channel: binding.channel) else {
            throw LinuxGuestError.notRunning(environmentID: receipt.environmentID)
        }
        ownedServiceBindings[receipt.reference]?.forward = forward
        ownedServiceBindings[receipt.reference]?.forwardPending = true
        defer { ownedServiceBindings[receipt.reference]?.forwardPending = false }
        var added = false
        do {
            try await addForward(environmentID: receipt.environmentID, forward: forward)
            added = true
            let current = try ownedServiceBinding(receipt)
            guard current.terminal == nil, serviceSessionMatches(receipt, channel: binding.channel) else {
                throw LinuxGuestError.notRunning(environmentID: receipt.environmentID)
            }
        } catch {
            if !added { ownedServiceBindings[receipt.reference]?.forward = nil }
            throw error
        }
    }

    public func guestReleaseOwnedService(_ receipt: LinuxGuestServiceProcessReceipt,
        forward: LinuxGuestServiceForward) async -> Bool {
        if closedServiceReceipts[receipt.reference] == receipt { return true }
        guard let binding = try? ownedServiceBinding(receipt), binding.terminal != nil,
              !binding.forwardPending else { return false }
        if let ownedForward = binding.forward {
            guard ownedForward == forward else { return false }
            if await binding.handle.isRunning() {
                guard (try? ownedServiceBinding(receipt)) != nil,
                      serviceSessionMatches(receipt, channel: binding.channel) else { return false }
                do { try await binding.handle.removeForward(ownedForward) }
                catch { return false }
                if var current = sessions[receipt.environmentID],
                   current.generation == receipt.generation, current.channel === binding.channel {
                    current.forwards.removeAll { $0 == ownedForward }
                    sessions[receipt.environmentID] = current
                }
            }
        }
        guard let currentBinding = try? ownedServiceBinding(receipt), currentBinding.terminal != nil else {
            return closedServiceReceipts[receipt.reference] == receipt
        }
        if serviceSessionMatches(receipt, channel: binding.channel) {
            spawnedServices[receipt.environmentID]?.remove(receipt.reference)
            if spawnedServices[receipt.environmentID]?.isEmpty == true { spawnedServices[receipt.environmentID] = nil }
        }
        ownedServiceBindings[receipt.reference] = nil
        closedServiceReceipts[receipt.reference] = receipt
        if closedServiceReceipts.count > 1_024, let old = closedServiceReceipts.keys.first {
            closedServiceReceipts[old] = nil
        }
        return true
    }

    private func currentServiceReceipt(environmentID: String, pid: Int32) throws -> LinuxGuestServiceProcessReceipt {
        guard let binding = ownedServiceBindings.values.first(where: {
            $0.receipt.environmentID == environmentID && $0.receipt.pid == pid
                && serviceSessionMatches($0.receipt, channel: $0.channel)
        }) else { throw LinuxGuestError.consoleUnavailable("the original guest service owner cannot be verified") }
        return binding.receipt
    }

    public func guestServiceAlive(environmentID: String, pid: Int32, timeout: TimeInterval) async throws -> Bool {
        let receipt = try currentServiceReceipt(environmentID: environmentID, pid: pid)
        return try await guestOwnedServiceState(receipt, timeout: timeout) == .running
    }

    public func guestKillService(environmentID: String, pid: Int32, timeout: TimeInterval) async throws -> Bool {
        let receipt = try currentServiceReceipt(environmentID: environmentID, pid: pid)
        let confirmed = try await guestStopOwnedService(receipt, timeout: timeout)
        if confirmed, let binding = ownedServiceBindings[receipt.reference], binding.forward == nil {
            _ = await guestReleaseOwnedService(receipt,
                forward: LinuxGuestServiceForward(hostPort: 0, guestPort: 0))
        }
        return confirmed
    }

    public func guestEnsureForward(environmentID: String, forward: LinuxGuestServiceForward) async throws {
        try await addForward(environmentID: environmentID, forward: forward)
    }

    public func guestRemoveForward(environmentID: String, forward: LinuxGuestServiceForward) async {
        await removeForward(environmentID: environmentID, forward: forward)
    }
}

extension LinuxGuestRegistry: LinuxGuestLocalServiceHosting {}

extension LinuxGuestRegistry {
    /// The service supervisor's acknowledged pending-terminal store lives in
    /// the app's own support directory, following the same convention as the
    /// other FloeExecution stores. The store is a bounded hand-off: events
    /// stay there only until the app's durable notification pipeline accepts
    /// and acknowledges them. `nonisolated`: the path is a pure function of
    /// the process's support directory, no actor state involved.
    public nonisolated var localServiceTerminalStoreDirectory: URL? {
        let base = try? FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        return base?.appendingPathComponent("FloeAgent/LinuxServiceTerminal", isDirectory: true)
    }
}

extension LinuxGuestCommandService {
    /// Installs (or clears, with nil) the app's builder for the optional
    /// guest → host control bridge. Forwarded to the one registry every copy
    /// of this service shares; a guest started after this call advertises the
    /// capability in its HELLO handshake, and one started before it does not.
    public func installHostRequestHandlerFactory(
        _ factory: LinuxGuestHostRequestHandlerFactory?
    ) {
        registry.installHostRequestHandlerFactory(factory)
    }
}

extension LinuxGuestCommandService: LinuxGuestPathMapping {
    public func linuxGuestPathMap(environmentID: String) async -> LinuxGuestPathMap? {
        await registry.linuxGuestPathMap(environmentID: environmentID)
    }
}

/// The injected `LinuxCommandRunning` implementation: one service per app,
/// one guest per environment, shared by shell, localPython and localService.
public struct LinuxGuestCommandService: LinuxCommandRunning, LinuxGuestControlling, LinuxGuestLocalServiceControlling, LinuxGuestLocalServiceLifecycleReporting {
    private let registry: LinuxGuestRegistry
    private let localServices: LinuxGuestLocalServiceSupervisor

    public init(registry: LinuxGuestRegistry, limits: LinuxGuestLimits = .standard) {
        self.registry = registry
        self.localServices = LinuxGuestLocalServiceSupervisor(host: registry, limits: limits)
    }

    /// Reconnects the resolver/v2 substrate after recoverable initialization.
    /// Returns false when a guest is active (then the caller waits for the
    /// next stopped state instead of swapping under a live VM).
    /// Two-phase reconnect, phase 1: idle check + resolver swap + barrier.
    public func beginLinuxBackendReconnect(
        images: any LinuxGuestImageResolving,
        runtimeV2: (any LinuxGuestRuntimeV2Integrating)?
    ) async -> Bool {
        await registry.beginReconnect(images: images, runtimeV2: runtimeV2)
    }

    /// Two-phase reconnect, phase 2: hooks published; admit starts again.
    public func commitLinuxBackendReconnect() async {
        await registry.commitReconnect()
    }

    /// Rolls a begin back; old resolver restored before the barrier lifts.
    public func abortLinuxBackendReconnect() async {
        await registry.abortReconnect()
    }

    // MARK: LinuxCommandRunning

    public func supports(environmentID: String) async -> Bool {
        await registry.supports(environmentID: environmentID)
    }

    public func ownsLinuxEnvironment(environmentID: String) async -> Bool {
        await registry.owns(environmentID: environmentID)
    }

    public func guestDescriptor(environmentID: String) async -> LinuxGuestEnvironmentDescriptor? {
        await registry.guestDescriptor(environmentID: environmentID)
    }

    public func run(
        environmentID: String,
        argv: [String],
        workingDirectory: String?,
        standardInput: String?,
        timeout: TimeInterval,
        maxOutputBytes: Int,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        try await registry.run(
            environmentID: environmentID,
            argv: argv,
            workingDirectory: workingDirectory,
            standardInput: standardInput,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
    }

    /// Production override of the protocol's fail-closed default: the pinned
    /// Linux runtime runner supports unlimited EXEC (the deadline is host-side
    /// only), so the real deadline path is used instead of the refusal.
    public func run(
        environmentID: String,
        argv: [String],
        workingDirectory: String?,
        standardInput: String?,
        deadline: ShellExecutionDeadline,
        maxOutputBytes: Int,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        try await registry.run(
            environmentID: environmentID,
            argv: argv,
            workingDirectory: workingDirectory,
            standardInput: standardInput,
            deadline: deadline,
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
    }

    // MARK: LinuxGuestControlling

    public func preferredGuestConfiguration(environmentID: String) async -> LinuxGuestLifecycleConfig? {
        if let shared = await registry.sharedConfiguration() { return shared }
        let descriptor = await registry.guestDescriptor(environmentID: environmentID)
        return LinuxGuestLifecycleConfig.load(from: descriptor?.writableDirectory)
    }

    public func sharedGuestConfiguration() async -> LinuxGuestLifecycleConfig? { await registry.sharedConfiguration() }

    public func configureSharedGuest(_ configuration: LinuxGuestLifecycleConfig) async throws {
        try await registry.configureSharedMachine(configuration)
    }

    public func stopSharedGuest() async { await shutdown() }

    public func sharedMachinePhase() async -> LinuxSharedMachinePhase? {
        await registry.sharedMachinePhase()
    }

    public func sharedStartupStatus() async -> LinuxSharedStartupStatus? {
        await registry.sharedStartupStatus()
    }

    /// A follower may join an in-flight lifecycle operation before reaching
    /// the registry's start lease. Do not launch or adopt the leader's session.
    func joinStartup(_ task: Task<LinuxGuestLifecycleReceipt, Error>,
                     ownerTaskID: String?) async throws -> LinuxGuestLifecycleReceipt {
        try await registry.withBootProgress(taskID: ownerTaskID) { try await task.value }
    }

    public func sharedStartupSnapshot(waitingRunID: UUID) async -> LinuxStartupSnapshot? {
        await registry.sharedStartupSnapshot(waitingRunID: waitingRunID)
    }

    public func sharedStartupStatus(waitingRunID: UUID) async -> LinuxSharedStartupStatus? {
        await registry.sharedStartupStatus(waitingRunID: waitingRunID)
    }

    public func sharedStartupLog() async -> String? {
        await registry.sharedStartupLog()
    }

    public func sharedMemoryStatus() async -> LinuxSharedMemoryStatus? {
        await registry.sharedMemoryStatus()
    }

    public func sharedGPUStatus() async -> ARM64GPUBudget? {
        await registry.sharedGPUStatus()
    }

    public func sharedVideoStatus() async -> ARM64VideoStatus? {
        await registry.sharedVideoStatus()
    }

    public func setSharedVideoNativeSoftware(_ enabled: Bool) async throws {
        try await registry.setSharedVideoNativeSoftware(enabled)
    }

    public func stopSharedGuest(allowing observedActivities: [LinuxGuestActivityDetail]) async throws -> [String] {
        let stopped = try await registry.stopAll(allowing: observedActivities)
        for id in stopped { await localServices.environmentDidStop(environmentID: id) }
        return stopped
    }

    public func restoreInitialState(imageID: String,
        prepareForReset: @escaping @Sendable () async throws -> Void) async throws -> LinuxGuestInitialResetReceipt {
        await localServices.stopAllLocalServices()
        return try await registry.restoreInitialState(imageID: imageID, prepareForReset: prepareForReset)
    }

    public func residentRecoveryReceipt() async throws -> LinuxResidentRecoveryReceipt? {
        try await registry.residentRecoveryReceipt()
    }
    public func acquireResidentRecoveryGuard() async throws -> LinuxResidentRecoveryGuard {
        try await registry.acquireResidentRecoveryGuard()
    }
    public func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket? {
        try await registry.residentIdentityRepairTicket()
    }
    public func rebuildPreservingData(imageID: String, repairTicket: LinuxResidentRepairTicket, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        guard try await registry.residentIdentityRepairTicket() == repairTicket else {
            throw LinuxResidentRecoveryError.identityChanged
        }
        await localServices.stopAllLocalServices()
        return try await registry.rebuildPreservingData(imageID: imageID, repairTicket: repairTicket, onPhase: onPhase)
    }

    public func rebuildPreservingData(imageID: String) async throws -> LinuxResidentRecoveryReceipt {
        await localServices.stopAllLocalServices()
        return try await registry.rebuildPreservingData(imageID: imageID)
    }
    public func rebuildPreservingData(imageID: String, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        await localServices.stopAllLocalServices()
        return try await registry.rebuildPreservingData(imageID: imageID, onPhase: onPhase)
    }

    public func startGuest(environmentID: String, taskID: String?) async throws -> Bool {
        try await registry.start(environmentID: environmentID, taskID: taskID)
    }

    /// A launch preference starts the installed guest through the same
    /// registry lease and physical boot as a manual start.
    public func prestartInstalledGuest(environmentID: String) async throws -> Bool {
        try await registry.start(environmentID: environmentID, taskID: nil,
            explicitShape: nil, offerImageUpdate: false)
    }

    public func startGuest(
        environmentID: String,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool {
        try await registry.start(
            environmentID: environmentID,
            taskID: taskID,
            explicitShape: shape
        )
    }

    public func stopGuest(environmentID: String) async {
        // Services die with their guest: kill them explicitly first so the
        // host forwarding table and the job log are closed out, not just
        // discarded with the VM. The shared interpreter caches are dropped as
        // well; a restart re-probes the (persistent) venv/Node environment
        // instead of trusting paths resolved before the layer was remounted.
        await localServices.stopLocalServices(environmentID: environmentID)
        await registry.stop(environmentID: environmentID)
        // The stop owns the environment: a service start that still crossed it
        // is released as an explicit host stop, never kept as a live handle.
        await localServices.environmentDidStop(environmentID: environmentID)
        await LinuxGuestPythonProvisioner.shared.forget(environmentID: environmentID)
        await LinuxGuestNodeProvisioner.shared.forget(environmentID: environmentID)
    }

    public func resetGuest(environmentID: String) async {
        // Same teardown as stopGuest (services first, then the guest), but
        // explicitly scoped: the persistent disk image and shares survive;
        // other environments are untouched. The impact text is surfaced
        // through guestStatus.lastResetSharedImpact.
        await localServices.stopLocalServices(environmentID: environmentID)
        await registry.reset(environmentID: environmentID)
        await localServices.environmentDidStop(environmentID: environmentID)
        await LinuxGuestPythonProvisioner.shared.forget(environmentID: environmentID)
        await LinuxGuestNodeProvisioner.shared.forget(environmentID: environmentID)
    }

    public func deleteGuest(environmentID: String) async {
        await localServices.stopLocalServices(environmentID: environmentID)
        await registry.stop(environmentID: environmentID)
        await localServices.environmentDidStop(environmentID: environmentID)
        await LinuxGuestPythonProvisioner.shared.forget(environmentID: environmentID)
        await LinuxGuestNodeProvisioner.shared.forget(environmentID: environmentID)
    }

    public func guestIsRunning(environmentID: String) async -> Bool {
        await registry.status(environmentID: environmentID).running
    }

    public func restoreRepair(environmentID: String) async throws -> RuntimeV2Store.RepairResolutionReport {
        try await registry.restoreRepair(environmentID: environmentID)
    }

    /// Lease-based activity truth for the heavy-runtime arbiter's probe:
    /// every environment holding guest capacity (running, starting,
    /// stopping, or stop-quarantined). See
    /// `LinuxGuestRegistry.environmentsWithGuestActivity`.
    public func environmentsWithGuestActivity() async -> [String] {
        await registry.environmentsWithGuestActivity
    }

    /// Verified ownership/activity facts feeding the arbiter's own-transient
    /// auto-release decision. See `LinuxGuestRegistry.guestActivityDetails`.
    public func guestActivityDetails() async -> [LinuxGuestActivityDetail] {
        await registry.guestActivityDetails()
    }

    /// Scoped release of a logical run's OWN transient tool guest, used by the
    /// arbiter for that run's continuation. The supervisor's service table is
    /// checked first: a guest with a live managed service is persistent work
    /// and is refused here, never stopped silently. The registry then
    /// revalidates ownership/transience itself (including services it spawned)
    /// before running the same teardown body as a user stop.
    public func releaseTransientGuest(
        environmentID: String,
        expectedOwnerRunID: String
    ) async -> LinuxGuestTransientReleaseOutcome {
        if await localServices.activeLocalServiceCount(environmentID: environmentID) > 0 {
            return .refused(reason: "a managed service is running in this guest")
        }
        let outcome = await registry.releaseTransientGuest(
            environmentID: environmentID,
            expectedOwnerRunID: expectedOwnerRunID
        )
        if outcome.isReleased {
            // Same cache hygiene as stopGuest: a later start re-probes the
            // (persistent) venv/Node environment instead of trusting paths
            // resolved before the guest was released.
            await LinuxGuestPythonProvisioner.shared.forget(environmentID: environmentID)
            await LinuxGuestNodeProvisioner.shared.forget(environmentID: environmentID)
        }
        return outcome
    }

    // MARK: exclusive lifecycle transaction (hard restart)

    /// Holds this environment's shared registry lifecycle ownership for the
    /// whole hard-restart transaction. See
    /// `LinuxGuestRegistry.beginLifecycleTransaction`.
    public func beginLifecycleTransaction(
        environmentID: String
    ) async throws -> LinuxGuestLifecycleTransaction? {
        let token = try await registry.beginLifecycleTransaction(environmentID: environmentID)
        return LinuxGuestLifecycleTransaction(environmentID: environmentID, token: token)
    }

    public func endLifecycleTransaction(_ transaction: LinuxGuestLifecycleTransaction) async {
        await registry.endLifecycleTransaction(
            environmentID: transaction.environmentID, token: transaction.token
        )
    }

    /// Stops the actual instance under the transaction's ownership. Same
    /// ordering as `stopGuest` (services first, then the VM, then the
    /// interpreter caches), but the registry stop runs under the
    /// transaction's ownership so it neither re-acquires the lifecycle lock
    /// nor deadlocks.
    public func stopForLifecycleTransaction(_ transaction: LinuxGuestLifecycleTransaction) async {
        await localServices.stopLocalServices(environmentID: transaction.environmentID)
        await registry.stopForLifecycleTransaction(
            environmentID: transaction.environmentID, token: transaction.token
        )
        // The stop owns the environment: a service start that still crossed it
        // is released as an explicit host stop, never kept as a live handle.
        await localServices.environmentDidStop(environmentID: transaction.environmentID)
        await LinuxGuestPythonProvisioner.shared.forget(environmentID: transaction.environmentID)
        await LinuxGuestNodeProvisioner.shared.forget(environmentID: transaction.environmentID)
    }

    public func startForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool {
        try await registry.startForLifecycleTransaction(
            environmentID: transaction.environmentID,
            token: transaction.token,
            taskID: taskID,
            shape: shape
        )
    }

    /// Ordered stage command on the transaction-owned channel. The token —
    /// never a second lifecycle-lock acquisition — is the authority, so the
    /// soft-restart stage sequence cannot deadlock on the lease it holds.
    public func runForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        argv: [String],
        timeout: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxCommandResult {
        try await registry.runForLifecycleTransaction(
            environmentID: transaction.environmentID,
            token: transaction.token,
            argv: argv,
            timeout: timeout,
            cancellation: cancellation
        )
    }

    /// The raced orderly-poweroff boundary on the transaction-owned guest.
    public func requestOrderlyPoweroffForLifecycleTransaction(
        _ transaction: LinuxGuestLifecycleTransaction,
        poweroffPath: String,
        deadline: TimeInterval,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestSoftRestartPoweroffOutcome {
        try await registry.requestOrderlyPoweroffForLifecycleTransaction(
            environmentID: transaction.environmentID,
            token: transaction.token,
            argv: [poweroffPath, "-f"],
            deadline: deadline,
            cancellation: cancellation
        )
    }

    /// Authoritative runtime identity for one environment (metrics sampler
    /// provider seam). See `LinuxGuestRegistry.runtimeIdentity`.
    public func runtimeIdentity(environmentID: String) async -> LinuxGuestRuntimeIdentity {
        await registry.runtimeIdentity(environmentID: environmentID)
    }

    /// Authoritative per-launch states (identity, liveness, granted shape)
    /// for metrics/notification surfaces. See
    /// `LinuxGuestRegistry.runtimeStates`.
    public func runtimeStates() async -> [LinuxGuestRuntimeState] {
        await registry.runtimeStates()
    }

    public func guestStatus(environmentID: String) async -> LinuxGuestStatus {
        await registry.status(environmentID: environmentID)
    }

    public func stopGuests(taskID: String) async {
        let environmentIDs = await registry.environments(taskID: taskID)
        for environmentID in environmentIDs {
            await localServices.stopLocalServices(environmentID: environmentID)
        }
        await registry.stop(taskID: taskID)
        // Nothing above can restart these guests; release any start that still
        // crossed the stop as an explicit host stop instead of a dead handle.
        for environmentID in environmentIDs {
            await localServices.environmentDidStop(environmentID: environmentID)
        }
    }

    public func forwardService(environmentID: String, forward: LinuxGuestServiceForward) async throws {
        try await registry.addForward(environmentID: environmentID, forward: forward)
    }

    public func removeServiceForward(environmentID: String, forward: LinuxGuestServiceForward) async {
        await registry.removeForward(environmentID: environmentID, forward: forward)
    }

    // MARK: interactive sessions

    public func openSession(
        environmentID: String,
        sessionID: String,
        argv: [String],
        workingDirectory: String?,
        columns: Int,
        rows: Int
    ) async throws {
        try await registry.openSession(
            environmentID: environmentID,
            sessionID: sessionID,
            argv: argv,
            workingDirectory: workingDirectory,
            columns: columns,
            rows: rows
        )
    }

    public func readSession(
        sessionID: String,
        maxBytes: Int,
        waitMs: Int
    ) async -> (output: Data, info: LinuxGuestSessionInfo)? {
        await registry.readSession(sessionID: sessionID, maxBytes: maxBytes, waitMs: waitMs)
    }

    public func writeSession(sessionID: String, text: String) async throws {
        try await registry.writeSession(sessionID: sessionID, text: text)
    }

    public func signalSession(sessionID: String, signal: LinuxGuestSessionSignal) async {
        await registry.signalSession(sessionID: sessionID, signal: signal)
    }

    public func resizeSession(sessionID: String, columns: Int, rows: Int) async {
        await registry.resizeSession(sessionID: sessionID, columns: columns, rows: rows)
    }

    public func closeSession(sessionID: String) async {
        await registry.closeSession(sessionID: sessionID)
    }

    public func sessionInfo(sessionID: String) async -> LinuxGuestSessionInfo? {
        await registry.sessionInfo(sessionID: sessionID)
    }

    public func shutdown() async {
        await localServices.stopAllLocalServices()
        await registry.stopAll()
    }

    // MARK: LinuxGuestLocalServiceControlling

    public func startLocalService(
        environmentID: String,
        request: LinuxGuestLocalServiceRequest,
        cancellation: CancellationToken?
    ) async throws -> LinuxGuestLocalServiceHandle {
        try await localServices.startLocalService(
            environmentID: environmentID,
            request: request,
            cancellation: cancellation
        )
    }

    public func localServiceSnapshot(_ handle: LinuxGuestLocalServiceHandle) async -> LinuxGuestLocalServiceSnapshot {
        await localServices.localServiceSnapshot(handle)
    }

    public func stopLocalService(_ handle: LinuxGuestLocalServiceHandle) async {
        await localServices.stopLocalService(handle)
    }

    public func stopLocalServices(environmentID: String) async {
        await localServices.stopLocalServices(environmentID: environmentID)
    }

    public func activeLocalServiceCount(environmentID: String) async -> Int {
        await localServices.activeLocalServiceCount(environmentID: environmentID)
    }

    /// Bounded lifecycle stream of the owned local-service supervisor: the
    /// app's durable terminal pipeline consumes it and acknowledges every
    /// accepted observed end, so a slow or restarted consumer can never lose
    /// one (explicit stops are transient notices and must not be alerted).
    /// See `LinuxGuestLocalServiceLifecycleReporting`.
    public func localServiceLifecycleEvents() async -> AsyncStream<LinuxGuestLocalServiceLifecycleEvent> {
        await localServices.localServiceLifecycleEvents()
    }

    public func acknowledgeLocalServiceLifecycleEvent(
        _ event: LinuxGuestLocalServiceLifecycleEvent
    ) async {
        await localServices.acknowledgeLocalServiceLifecycleEvent(event)
    }

    /// Interactive sessions currently open inside one environment's guest;
    /// nil when this service does not own the environment (unknown, never a
    /// fabricated zero).
    public func activeSessionCount(environmentID: String) async -> Int? {
        await registry.activeSessionCount(environmentID: environmentID)
    }

    /// Latest cumulative emulator-thread CPU sample for one environment. The
    /// metrics sampler derives a host-side emulator CPU fraction from two
    /// samples; nil means "not measured", never zero.
    public func emulatorThreadCPUSample(environmentID: String) async -> LinuxGuestEmulatorCPUSample? {
        await registry.emulatorThreadCPUSample(environmentID: environmentID)
    }
}

// Appended to LinuxGuestRegistry.swift in the private source overlay, so
// private session/admission/accounting state remains owned by that registry.
extension LinuxGuestRegistry: LinuxGuestOAuthPrivateHosting {
    public func oauthPrivateGeneration(environmentID: String) async throws -> UInt64 {
        do {
            return try await runningSessionForNewWork(environmentID: environmentID).generation
        } catch { throw LinuxGuestOAuthPrivateError.unavailable }
    }

    public func runOAuthPrivate(environmentID: String, generation: UInt64, argv: [String],
        standardInput: Data?, deadline: ShellExecutionDeadline, maxOutputBytes: Int,
        cancellation: CancellationToken?) async throws -> LinuxGuestOAuthPrivateCommandResult {
        guard (standardInput?.count ?? 0) <= 65_536,
              standardInput == nil || String(data: standardInput!, encoding: .utf8) != nil else {
            throw LinuxGuestOAuthPrivateError.protocolViolation
        }
        let session: Session
        do { session = try await runningSessionForNewWork(environmentID: environmentID) }
        catch { throw LinuxGuestOAuthPrivateError.unavailable }
        guard session.generation == generation else { throw LinuxGuestOAuthPrivateError.staleRuntime }
        beginActiveCommand(environmentID: environmentID)
        defer { endActiveCommand(environmentID: environmentID) }
        do {
            let result = try await session.channel.run(argv: argv, workingDirectory: nil,
                standardInput: standardInput.map { String(decoding: $0, as: UTF8.self) },
                deadline: deadline, maxOutputBytes: min(65_536, max(128, maxOutputBytes)), cancellation: cancellation)
            guard sessions[environmentID]?.generation == generation else {
                throw LinuxGuestOAuthPrivateError.staleRuntime
            }
            return LinuxGuestOAuthPrivateCommandResult(stdout: Data(result.stdout.utf8), exitCode: result.exitCode)
        } catch {
            // Channel trace contains only phase/IDs/exit. Its timeout's
            // partialStdout/stderr are discarded HERE, before lastErrors or
            // an ordinary logger/receipt can inspect the thrown object.
            let safe: LinuxGuestOAuthPrivateError = (Task.isCancelled || cancellation?.isCancelled == true) ? .cancelled : .unavailable
            lastErrors[environmentID] = safe.errorDescription
            if await session.channel.isPoisoned { await stop(environmentID: environmentID) }
            throw safe
        }
    }

    public func spawnOAuthPrivateWorker(environmentID: String, generation: UInt64, argv: [String],
        cancellation: CancellationToken?) async throws -> LinuxGuestOAuthProcessReceipt {
        let session: Session
        do { session = try await runningSessionForNewWork(environmentID: environmentID) }
        catch { throw LinuxGuestOAuthPrivateError.unavailable }
        guard session.generation == generation else { throw LinuxGuestOAuthPrivateError.staleRuntime }
        beginActiveCommand(environmentID: environmentID)
        defer { endActiveCommand(environmentID: environmentID) }
        let controlGeneration = await session.channel.serviceControlGeneration
        do {
            let pid = try await session.channel.spawnService(argv: argv, workingDirectory: nil,
                logPath: "/dev/null", timeout: 30, cancellation: cancellation)
            let receipt = LinuxGuestOAuthProcessReceipt(reference: UUID(), environmentID: environmentID,
                generation: generation, pid: pid)
            oauthPrivateProcesses[receipt.reference] = OAuthPrivateProcessBinding(receipt: receipt,
                channel: session.channel, handle: session.handle, controlGeneration: controlGeneration)
            if serviceSessionMatches(environmentID: environmentID, generation: generation, channel: session.channel) {
                spawnedServices[environmentID, default: []].insert(receipt.reference)
            }
            return receipt
        } catch {
            let safe: LinuxGuestOAuthPrivateError = cancellation?.isCancelled == true ? .cancelled : .unavailable
            lastErrors[environmentID] = safe.errorDescription
            throw safe
        }
    }

    public func stopOAuthPrivateWorker(_ receipt: LinuxGuestOAuthProcessReceipt) async -> Bool {
        guard let binding = oauthPrivateProcesses[receipt.reference] else {
            return oauthPrivateClosed.contains(receipt.reference)
        }
        guard binding.receipt == receipt else { return false }
        var confirmed = !(await binding.handle.isRunning())
        if !confirmed,
           serviceSessionMatches(environmentID: receipt.environmentID, generation: receipt.generation, channel: binding.channel) {
            confirmed = (try? await binding.channel.killServiceAndJoin(pid: receipt.pid,
                generation: binding.controlGeneration, timeout: 15)) == true
            if confirmed,
               !serviceSessionMatches(environmentID: receipt.environmentID, generation: receipt.generation, channel: binding.channel) {
                confirmed = false
            }
            if !confirmed { confirmed = !(await binding.handle.isRunning()) }
        }
        if !confirmed { return oauthPrivateClosed.contains(receipt.reference) }
        guard oauthPrivateProcesses[receipt.reference]?.receipt == receipt else {
            return oauthPrivateClosed.contains(receipt.reference)
        }
        oauthPrivateProcesses[receipt.reference] = nil
        oauthPrivateClosed.insert(receipt.reference)
        if oauthPrivateClosed.count > 1_024, let oldest = oauthPrivateClosed.first { oauthPrivateClosed.remove(oldest) }
        if serviceSessionMatches(environmentID: receipt.environmentID, generation: receipt.generation, channel: binding.channel) {
            spawnedServices[receipt.environmentID]?.remove(receipt.reference)
            if spawnedServices[receipt.environmentID]?.isEmpty == true { spawnedServices[receipt.environmentID] = nil }
        }
        return true
    }
}

extension LinuxGuestCommandService: LinuxGuestOAuthPrivateWorkerManaging {
    public func openOAuthPrivateWorker(configuration: LinuxGuestOAuthPrivateWorkerConfiguration) async throws -> any LinuxGuestOAuthPrivateWorker {
        try await LinuxGuestOAuthPipeWorker.open(host: registry, supervisor: localServices, configuration: configuration)
    }
    public func stopOAuthPrivateWorkers(environmentID: String, ownershipKey: String) async -> Bool {
        await localServices.stopOAuthPrivateWorkers(environmentID: environmentID, ownershipKey: ownershipKey)
    }
}
