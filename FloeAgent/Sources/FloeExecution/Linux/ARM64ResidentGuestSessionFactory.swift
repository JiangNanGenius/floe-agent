import Foundation
import FloeARM64Engine
import FloeCore
#if canImport(Darwin)
import Darwin
#endif

/// Whether the image's initrd carries the virtio_mem module plus the explicit
/// auto-online policy — the capability that makes a live memory budget change
/// real (plugged blocks actually onlined, MemTotal grows). Images without the
/// declared capability keep the historical fixed-RAM behavior, and
/// floe_ae_mem_resize honestly answers UNSUPPORTED on them (an old initrd
/// without the module would otherwise show only the 256 MiB boot RAM and
/// never plug up to the requested budget). The capability is the image
/// manifest's explicit field; absent (older images) means disabled. Never
/// gate on an imageID prefix.
func imageSupportsOnlineMemory(_ image: LinuxGuestImage) -> Bool {
    image.deviceCapabilities?.onlineMemory == true
}

/// Interprets the boot console until handshake. Only recognized startup
/// events and validated module names enter the local log.
actor ARM64ResidentBootObservation {
    private(set) var stage: LinuxGuestStartupFailure.BootStage?
    private(set) var progress: LinuxGuestStartupFailure.Progress?
    private(set) var logEntries: [String] = []
    private let began: ContinuousClock.Instant
    private var line: [UInt8] = []
    private var discarding = false

    init(began: ContinuousClock.Instant = .now) { self.began = began }

    func record(_ event: String) {
        let elapsed = began.duration(to: .now).components
        let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
        if logEntries.count == 96 { logEntries.removeFirst() }
        logEntries.append("[+\(milliseconds) ms] \(event)")
    }

    func consume(_ chunk: Data) -> LinuxGuestStartupFailure.BootStage? {
        for byte in chunk {
            if byte == 0x0a {
                if !discarding { readLine() }
                line.removeAll(keepingCapacity: true)
                discarding = false
                if let stage, stage != .ready { return stage }
            } else if line.count < 256 {
                line.append(byte)
            } else {
                discarding = true
            }
        }
        return nil
    }

    private func readLine() {
        let text = String(decoding: line.last == 0x0d ? line.dropLast() : line[...], as: UTF8.self)
        let message: Substring
        if text.first == "[", let end = text.firstIndex(of: "]"),
           Double(text[text.index(after: text.startIndex)..<end].trimmingCharacters(in: .whitespaces)) != nil {
            message = text[text.index(after: end)...].drop(while: \.isWhitespace)
        } else {
            message = text[...]
        }
        if text == "FLOE_PROJECT_READY" {
            stage = .ready
            advance(to: .supervisor)
        } else if text.hasPrefix("FLOE_PROJECT_BOOT_FAILED ") {
            let phase = text.dropFirst("FLOE_PROJECT_BOOT_FAILED ".count)
            stage = switch phase {
            case "proc": .proc
            case "sys": .sys
            case "dev": .dev
            case "devpts": .devpts
            case "memory-online-policy": .memoryOnlinePolicy
            case "disk": .disk
            case "bind-base": .bindBase
            case "readonly-base": .readonlyBase
            case "control-tty": .controlTTY
            default: phase.hasPrefix("/lib/modules/") ? .kernelModule : .other
            }
            if let stage { record("Boot failure: \(stage.rawValue)") }
        } else if message.hasPrefix("Kernel panic - not syncing:") {
            stage = .kernelPanic
            record("Kernel panic")
        } else if message.hasPrefix("UEFI firmware ") {
            advance(to: .firmware)
        } else if message.hasPrefix("Linux version ") || message.hasPrefix("Booting Linux on physical CPU ") {
            advance(to: .kernel)
        } else if message.hasPrefix("Run /init as init process") {
            record("Kernel started init")
        } else if message.hasPrefix("Unpacking initramfs") {
            record("Unpacking initramfs")
        } else if message.hasPrefix("Freeing initrd memory:") {
            record("Initramfs unpacked")
        } else if message.hasPrefix("Loading compiled-in X.509 certificates") {
            record("Loading kernel trust certificates")
        } else if message.hasPrefix("Loaded X.509 cert ") {
            record("Kernel trust certificate loaded")
        } else if message.hasPrefix("FLOE_INSMOD /lib/modules/") {
            advance(to: .drivers)
            let module = message.dropFirst("FLOE_INSMOD /lib/modules/".count)
            if module.hasSuffix(".ko"), module.utf8.count <= 72, module.utf8.allSatisfy({
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0)
                    || $0 == 45 || $0 == 46 || $0 == 95
            }) {
                record("Loading \(module)")
            }
        } else if message.hasPrefix("EXT4-fs (vda):") {
            advance(to: .disk)
            if message.contains("recovery complete") { record("Disk journal recovery complete") }
            if message.contains("mounted filesystem") { record("Disk mounted") }
        } else if message.hasPrefix("EXT4-fs error") || message.hasPrefix("Buffer I/O error on dev vda") {
            record("Disk I/O or ext4 error")
        } else if message.hasPrefix("floe-supervisor: recovered stale project state for ") {
            advance(to: .supervisor)
            record("Supervisor recovered project state")
        }
    }

    private func advance(to next: LinuxGuestStartupFailure.Progress) {
        let phases = LinuxGuestStartupFailure.Progress.allCases
        if let progress, let current = phases.firstIndex(of: progress),
           let incoming = phases.firstIndex(of: next), incoming <= current { return }
        progress = next
        record("Phase: \(next.rawValue)")
    }

    /// Give Linux one extra window for driver loading, disk recovery or
    /// supervisor initialization. Firmware output alone cannot extend it.
    func canExtendStartup(retained: Bool, wroteDisk: Bool) -> Bool {
        guard stage == nil || stage == .ready else { return false }
        switch progress {
        case .kernel, .drivers, .disk, .supervisor: return true
        default: return retained && wroteDisk
        }
    }

    static func diskModificationDate(at path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
    }

    static func waitForSupervisor(
        client: LinuxGuestProjectSupervisor, serial: any LinuxGuestConsoleTransport,
        observation: ARM64ResidentBootObservation, deadline: ContinuousClock.Instant,
        retainedDisk: Bool, disk: String, previousDiskStamp: Date?,
        onProgress: @escaping @Sendable (LinuxGuestStartupFailure.Progress) async -> Void = { _ in },
        onSlowBoot: @escaping @Sendable () async -> Void
    ) async throws -> LinuxGuestProjectSupervisorCapabilities {
        let (ready, readySignal) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        defer { readySignal.finish() }
        return try await withThrowingTaskGroup(of: LinuxGuestProjectSupervisorCapabilities?.self) { group in
            group.addTask {
                var observed: LinuxGuestStartupFailure.Progress?
                var reportedReady = false
                for await chunk in await serial.output() {
                    let failure = await observation.consume(chunk)
                    if !reportedReady, await observation.stage == .ready {
                        reportedReady = true
                        readySignal.yield(())
                    }
                    if let progress = await observation.progress, progress != observed {
                        observed = progress
                        await onProgress(progress)
                    }
                    if failure != nil { throw BootMarkerFailure() }
                }
                return nil
            }
            group.addTask {
                do {
                    // The init marker can arrive just after a HELLO was dropped.
                    // Cancel that probe and send with a fresh token immediately.
                    // Older guests can still complete ordinary negotiation.
                    let initial = try await withThrowingTaskGroup(
                        of: LinuxGuestProjectSupervisorCapabilities?.self
                    ) { race in
                        race.addTask { try await negotiate(client: client, until: deadline) }
                        race.addTask {
                            var signal = ready.makeAsyncIterator()
                            _ = await signal.next()
                            try Task.checkCancellation()
                            return nil
                        }
                        defer { race.cancelAll() }
                        return try await race.next() ?? nil
                    }
                    if let initial { return initial }
                    return try await negotiate(client: client, until: deadline)
                } catch let error as LinuxGuestSupervisorHandshakeFailure {
                    guard error == .noResponse || error == .incompleteResponse else { throw error }
                    try Task.checkCancellation()
                    let wroteDisk: Bool
                    if let previousDiskStamp, let current = diskModificationDate(at: disk) {
                        wroteDisk = current > previousDiskStamp
                    } else {
                        wroteDisk = false
                    }
                    guard await observation.canExtendStartup(retained: retainedDisk, wroteDisk: wroteDisk) else {
                        throw error
                    }
                    await onSlowBoot()
                    // Keep this exact worker, control console and disk. The
                    // second probe uses fresh tokens and its own hard deadline.
                    return try await client.capabilities(timeout: 90)
                }
            }
            defer { group.cancelAll() }
            while let result = try await group.next() {
                if let result { return result }
            }
            throw LinuxGuestSupervisorHandshakeFailure.consoleInterrupted
        }
    }

    private static func negotiate(client: LinuxGuestProjectSupervisor, until deadline: ContinuousClock.Instant)
        async throws -> LinuxGuestProjectSupervisorCapabilities {
        let remaining = ContinuousClock.now.duration(to: deadline).components
        let seconds = Double(remaining.seconds) + Double(remaining.attoseconds) / 1e18
        guard seconds >= 1 else { throw LinuxGuestSupervisorHandshakeFailure.noResponse }
        return try await client.capabilities(timeout: seconds)
    }

    private struct BootMarkerFailure: Error {}
}

enum ARM64ResidentBootMode: Equatable {
    case builtIn, normal, stock, compatibility

    static func retry(after failure: LinuxGuestStartupFailure, stopped: ARM64StopOutcome,
                      failedEarly: Bool, optionalDevicesEnabled: Bool, hasProjects: Bool,
                      loadedDriversInParallel: Bool = false, mode: Self = .normal,
                      triedBuiltIn: Bool = false) -> Self? {
        guard case let .stopped(exit) = stopped, !hasProjects else { return nil }
        if mode == .builtIn { return .normal }
        guard failure.attempt == (triedBuiltIn ? 2 : 1) else { return nil }
        switch (failure.reason, exit) {
        case (.noResponse, .stopped), (.incompleteResponse, .stopped), (.engineStartup, .guestFault):
            return optionalDevicesEnabled ? .compatibility : nil
        case (.bootFailed, .stopped) where loadedDriversInParallel && failure.bootStage == .kernelModule:
            return .stock
        case (.engineStartup, .createFailed(let code))
            where optionalDevicesEnabled && code == Int32(FLOE_AE_UNSUPPORTED):
            return .compatibility
        case (.controlInterrupted, .stopped) where failedEarly:
            return optionalDevicesEnabled ? .compatibility : .normal
        default: return nil
        }
    }
}

/// The conservative online-memory decision for a live budget change. Pure and
/// total so the policy is unit-testable without a machine.
enum SharedMemoryChange: Equatable {
    /// Grow (or any change with no active project): apply online now.
    case applyOnline
    /// Shrink while project leases are alive: persist the target, hold the
    /// native request, retry when the final project closes.
    case pendingShrink
    /// No virtio-mem device on this machine: refuse honestly.
    case unsupported
}

func planSharedMemoryChange(currentMiB: Int, newMiB: Int, projectsAlive: Bool, devicePresent: Bool) -> SharedMemoryChange {
    guard devicePresent else { return .unsupported }
    if newMiB >= currentMiB || !projectsAlive { return .applyOnline }
    return .pendingShrink
}

/// Production session seam: eight independently owned project runners on one
/// physical ARM64 Linux. The existing registry retains command/PTY/job policy.
public final class ARM64ResidentGuestSessionFactory: LinuxGuestSessionCreating, Sendable {
    private let root: URL
    private let resident: ARM64ResidentGuestOwner
    public var usesResidentMachine: Bool { true }
    public var preferredSharedConfiguration: LinuxGuestLifecycleConfig? {
        LinuxGuestLifecycleConfig.load(from: root) ?? .init(vcpus: 2, memoryMB: 512)
    }

    public init(root: URL) {
        self.root = root
        self.resident = ARM64ResidentGuestOwner(root: root)
    }

    public func makeSession(descriptor: LinuxGuestEnvironmentDescriptor,
                            image: LinuxGuestImage, limits: LinuxGuestLimits) throws -> LinuxGuestSessionHandle {
        throw LinuxGuestError.invalidConfiguration("The resident runtime requires its verified image directory")
    }

    public func makeSession(descriptor: LinuxGuestEnvironmentDescriptor, image: LinuxGuestImage,
                            imageDirectory: URL?, limits: LinuxGuestLimits) throws -> LinuxGuestSessionHandle {
        guard let imageDirectory else {
            throw LinuxGuestError.invalidConfiguration("The runtime image is not installed")
        }
        let state = ARM64ResidentProjectLease(environmentID: descriptor.id)
        let owner = resident
        return LinuxGuestSessionHandle(
            transport: state,
            start: { try await owner.open(state, descriptor: descriptor, image: image,
                                          imageDirectory: imageDirectory, limits: limits) },
            stop: { await Task { await owner.close(state) }.value },
            close: { await Task { await owner.close(state) }.value },
            isRunning: { await owner.isRunning(state) },
            addForward: { try await owner.addForward($0, lease: state) },
            removeForward: { try await owner.removeForward($0, lease: state) },
            requiresGuestSyncBeforeStop: true
        )
    }

    public func shutdown() async { await resident.shutdown() }
    public func sharedMachinePhase() async -> LinuxSharedMachinePhase? { await resident.machinePhase() }
    public func sharedStartupStatus() async -> LinuxSharedStartupStatus? { await resident.startupStatus() }
    public func sharedStartupLog() async -> String? { await resident.startupLog() }
    public func sharedMemoryStatus() async -> LinuxSharedMemoryStatus? { await resident.memoryStatus() }
    public func sharedGPUStatus() async -> ARM64GPUBudget? { await resident.gpuStatus() }
    public func sharedVideoStatus() async -> ARM64VideoStatus? { await resident.videoStatus() }
    public func setSharedVideoNativeSoftware(_ enabled: Bool) async throws {
        try await resident.setVideoNativeSoftware(enabled)
    }
    public func powerOffSharedMachine() async throws { try await resident.powerOff() }
    public func configureSharedMachine(_ configuration: LinuxGuestLifecycleConfig) async throws {
        try await resident.configure(configuration)
    }
    public func restoreInitialState(image: LinuxGuestImage, imageDirectory: URL) async throws {
        try await resident.restoreInitialState(image: image, directory: imageDirectory)
    }
    public func acquireResidentRecoveryGuard() async throws -> LinuxResidentRecoveryGuard {
        try LinuxResidentDiskBarrier.acquireRecoveryGuard(root: root)
    }
    public func residentRecoveryReceipt() async throws -> LinuxResidentRecoveryReceipt? {
        try LinuxResidentDiskBarrier.currentRecoveryReceipt(root: root)
    }
    public func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket? {
        try LinuxResidentDiskBarrier.committedIdentityRepairTicket(root: root)
    }
    public func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL, repairTicket: LinuxResidentRepairTicket, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        try await resident.rebuildPreservingData(image: image, directory: imageDirectory, onPhase: onPhase, repairTicket: repairTicket)
    }
    public func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL) async throws -> LinuxResidentRecoveryReceipt {
        try await resident.rebuildPreservingData(image: image, directory: imageDirectory)
    }
    public func rebuildPreservingData(image: LinuxGuestImage, imageDirectory: URL, onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void) async throws -> LinuxResidentRecoveryReceipt {
        try await resident.rebuildPreservingData(image: image, directory: imageDirectory, onPhase: onPhase)
    }
}

/// A handle never owns the physical machine or a sibling's stream. Closing
/// its byte transport stops delivery; only the supervisor ack releases its
/// actual running identity and share leases.
private final class ARM64ResidentProjectLease: LinuxGuestConsoleTransport, @unchecked Sendable {
    let id = UUID()
    let environmentID: String
    private let lock = NSLock()
    private var transport: ARM64ConsoleTransport?
    init(environmentID: String) { self.environmentID = environmentID }
    func install(_ transport: ARM64ConsoleTransport) { lock.withLock { self.transport = transport } }
    func write(_ bytes: [UInt8]) async throws {
        guard let current = lock.withLock({ transport }) else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        try await current.write(bytes)
    }
    func output() async -> AsyncStream<Data> {
        guard let current = lock.withLock({ transport }) else { return AsyncStream { $0.finish() } }
        return await current.output()
    }
    func close() async {
        let current = lock.withLock { transport }
        await current?.close()
    }
}

private actor ARM64ResidentGuestOwner {
    private struct Project {
        let lease: ARM64ResidentProjectLease
        let projectID: LinuxGuestProjectID
        let generation: LinuxGuestProjectGeneration
        let slot: Int
        let hasEnvironment: Bool
        var mayBeRunning: Bool = false
        var forwards = Set<LinuxGuestServiceForward>()
    }
    private struct StartupGroup {
        var waiters = 0
        var failure: LinuxGuestStartupFailure?
    }
    private let root: URL
    private var machine: ARM64GuestMachine?
    /// Held from before disk preparation/open through the real worker join.
    /// A failed stop deliberately retains this physical-use FD.
    private var diskUse: LinuxResidentDiskBarrier.Use?
    private var supervisor: LinuxGuestProjectSupervisor?
    private var projects: [String: Project] = [:]
    private var imageID: String?
    private var shape: LinuxGuestLifecycleConfig?
    private var cacheRoot: URL?
    private var nextGeneration: UInt64 = 0
    private var capacity = 0
    private var startup = LinuxSharedStartupStatus()
    private var startupBegan: ContinuousClock.Instant?
    private var startupLogHistory: [String] = []
    private var activeBootObservation: ARM64ResidentBootObservation?
    private var startupLogURL: URL { root.appendingPathComponent(".resident-startup.log") }
    private var pendingStartup: UUID?
    private var startupGroups: [UUID: StartupGroup] = [:]
    private var lifecycleLocked = false
    private var lifecycleWaiters: [(UUID, CheckedContinuation<Void, Error>)] = []
    /// A persisted lower memory target (MiB) that is deliberately NOT applied
    /// to the running machine because project leases are still alive. It is
    /// retried when the final project closes while the resident guest is
    /// still alive. nil when no shrink is pending.
    private var pendingMemoryTarget: Int?

    init(root: URL) { self.root = root }

    func startupStatus() -> LinuxSharedStartupStatus {
        var status = startup
        status.elapsedSeconds = startupBegan.map { Int($0.duration(to: .now).components.seconds) }
        return status
    }

    func startupLog() async -> String? {
        if !startupLogHistory.isEmpty {
            let current = await activeBootObservation?.logEntries ?? []
            return (startupLogHistory + current).joined(separator: "\n")
        }
        guard let file = try? FileHandle(forReadingFrom: startupLogURL) else { return nil }
        defer { try? file.close() }
        guard let data = try? file.read(upToCount: 32 * 1024) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func saveStartupLog(current: [String] = []) {
        let text = (startupLogHistory + current).joined(separator: "\n")
        try? Data(text.utf8).write(to: startupLogURL, options: .atomic)
    }

    private func finishBootAttempt(_ event: String, observation: ARM64ResidentBootObservation) async {
        await observation.record(event)
        startupLogHistory.append(contentsOf: await observation.logEntries)
        activeBootObservation = nil
        saveStartupLog()
    }

    func configure(_ request: LinuxGuestLifecycleConfig) async throws {
        guard let cores = request.vcpus, (1...4).contains(cores),
              let memory = request.memoryMB, [256, 512, 768, 1024].contains(memory),
              request.gpuMemoryMB == nil || [256, 512, 768, 1024, 1536, 2048].contains(request.resolvedGPUMemoryMB) else {
            throw LinuxGuestError.invalidConfiguration("Choose 1–4 CPUs, 256–1024 MiB RAM and 256–2048 MiB GPU memory")
        }
        try await acquireLifecycle()
        defer { releaseLifecycle() }
        let saved = LinuxGuestLifecycleConfig.load(from: root)
        let previousGPU = saved?.resolvedGPUMemoryMB
            ?? shape?.resolvedGPUMemoryMB ?? 1024
        let configuration = request.updating(
            gpuMemoryMB: request.gpuMemoryMB ?? previousGPU,
            videoNativeSoftware: request.videoNativeSoftware ?? saved?.videoNativeSoftware ?? shape?.videoNativeSoftware)
        var gpuAttempted = false
        do {
            try await configureCPUAndMemoryUnlocked(configuration)
            if let machine, machine.state == .running {
                let before = try await machine.gpuBudget()
                if before.present && (before.clamped || before.requestedBytes != UInt64(configuration.resolvedGPUMemoryMB) * 1_048_576) {
                    gpuAttempted = true
                    _ = try await machine.setGPUBudget(configuration.resolvedGPUMemoryMB)
                }
            }
            // A legacy image can save a GPU preference for its next capable image;
            // its live snapshot continues to report present=false.
            shape?.gpuMemoryMB = configuration.resolvedGPUMemoryMB
        } catch {
            // CPU/RAM may have applied before a later operation failed. Preserve
            // their recorded state and reconcile only the GPU preference.
            var gpuToKeep = previousGPU
            if gpuAttempted, let machine, machine.state == .running {
                if let actual = try? await machine.gpuBudget(), actual.present {
                    gpuToKeep = Int(actual.requestedBytes / 1_048_576)
                } else {
                    gpuToKeep = configuration.resolvedGPUMemoryMB
                }
            }
            if let saved = LinuxGuestLifecycleConfig.load(from: root) {
                try? saved.updating(gpuMemoryMB: gpuToKeep).save(to: root)
            }
            shape?.gpuMemoryMB = gpuToKeep
            throw error
        }
    }

    /// Lifecycle lock is held by configure; CPU and RAM policy retain their
    /// own partial-success record before the independent GPU operation.
    private func configureCPUAndMemoryUnlocked(_ configuration: LinuxGuestLifecycleConfig) async throws {
        guard let cores = configuration.vcpus, let memory = configuration.memoryMB else {
            throw LinuxGuestError.invalidConfiguration("Missing shared runtime resources")
        }
        if let machine, machine.state == .running {
            guard let current = shape, let currentMemory = current.memoryMB else {
                throw LinuxGuestError.invalidConfiguration("Stop active projects before changing memory; CPU changes do not require a restart")
            }
            if current.memoryMB != memory {
                /* Live memory budget change with the ABI v3 virtio-mem device.
                 * GROW (and any change with no active project) applies online:
                 * the engine raises the guest's requested size and the driver
                 * plugs/unplugs asynchronously — no project is stopped, files
                 * and machine identity are untouched, and the guest reports
                 * its true plugged size (never the target). A SHRINK while
                 * any project lease is alive is persisted as the desired
                 * target but stays PENDING: the native requested size is not
                 * lowered under active projects, and the owner retries it when
                 * the final project closes while the resident guest is still
                 * alive (see closeUnlocked). Until then a new project open is
                 * refused by the shape check: the runtime is transitioning to
                 * the smaller shape and a new lease would defeat the shrink.
                 * Without the device the historical stop-first rule applies. */
                let budget = try await machine.memoryBudget()
                switch planSharedMemoryChange(currentMiB: currentMemory, newMiB: memory,
                                              projectsAlive: !projects.isEmpty, devicePresent: budget.present) {
                case .unsupported:
                    throw LinuxGuestError.invalidConfiguration("Stop active projects before changing memory; CPU changes do not require a restart")
                case .pendingShrink:
                    // Persist the desired target now; the native request stays
                    // at the current effective size until the last project
                    // closes. CPU changes still apply online.
                    try configuration.save(to: root)
                    pendingMemoryTarget = memory
                    shape = current.updating(vcpus: cores, gpuMemoryMB: configuration.resolvedGPUMemoryMB)
                    if current.vcpus != cores {
                        guard let supervisor else { throw ARM64MachineError.notRunning }
                        do { try await supervisor.setOnlineCPUs(cores) }
                        catch {
                            // CPU failed; the RAM target is persisted but
                            // unapplied (hardware RAM unchanged), so keep the
                            // new target with the previous vCPU count rather
                            // than restoring a stale combined shape.
                            try? current.updating(memoryMB: memory, gpuMemoryMB: configuration.resolvedGPUMemoryMB).save(to: root)
                            shape = current.updating(gpuMemoryMB: configuration.resolvedGPUMemoryMB)
                            throw error
                        }
                    }
                    return
                case .applyOnline:
                    // Grow (or shrink with no active project): apply online now.
                    try configuration.save(to: root)
                    do {
                        let budget = try await machine.setMemoryBudget(memory)
                        noteMemoryReservation(budget)
                    }
                    catch { try? current.save(to: root); throw error }
                    pendingMemoryTarget = nil
                    shape = configuration
                    if current.vcpus == cores { return }
                    guard let supervisor else { throw ARM64MachineError.notRunning }
                    do { try await supervisor.setOnlineCPUs(cores) }
                    catch {
                        // The RAM budget already changed in hardware; persist the
                        // new RAM with the previous vCPU count instead of
                        // restoring the old RAM preference (which no longer
                        // matches the machine).
                        try? current.updating(memoryMB: memory, gpuMemoryMB: configuration.resolvedGPUMemoryMB).save(to: root)
                        shape = current.updating(memoryMB: memory, gpuMemoryMB: configuration.resolvedGPUMemoryMB)
                        throw error
                    }
                    shape = configuration
                    return
                }
            }
            // Choosing the existing RAM budget cancels an earlier held shrink.
            pendingMemoryTarget = nil
            if current.vcpus == cores {
                try configuration.save(to: root)
                shape = current.updating(gpuMemoryMB: configuration.resolvedGPUMemoryMB)
                return
            }
            guard let supervisor else { throw ARM64MachineError.notRunning }
            // Persist first, before hardware mutation. Restore the preference
            // on failure; never stop the guest to satisfy a CPU-only request.
            try configuration.save(to: root)
            do { try await supervisor.setOnlineCPUs(cores) }
            catch { try? current.save(to: root); throw error }
            shape = configuration
            return
        }
        guard projects.isEmpty else { throw LinuxGuestError.guestBusy(environmentID: "shared") }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try configuration.save(to: root)
    }

    private func acquireLifecycle(cancellable: Bool = true) async throws {
        if cancellable { try Task.checkCancellation() }
        if !lifecycleLocked { lifecycleLocked = true; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if cancellable && Task.isCancelled { continuation.resume(throwing: CancellationError()) }
                else { lifecycleWaiters.append((id, continuation)) }
            }
        } onCancel: {
            if cancellable { Task { await self.cancelWaiter(id) } }
        }
    }
    private func cancelWaiter(_ id: UUID) {
        guard let index = lifecycleWaiters.firstIndex(where: { $0.0 == id }) else { return }
        lifecycleWaiters.remove(at: index).1.resume(throwing: CancellationError())
    }
    private func releaseLifecycle() {
        if lifecycleWaiters.isEmpty { lifecycleLocked = false }
        else { lifecycleWaiters.removeFirst().1.resume(returning: ()) }
    }

    func open(_ lease: ARM64ResidentProjectLease, descriptor: LinuxGuestEnvironmentDescriptor,
              image: LinuxGuestImage, imageDirectory: URL, limits: LinuxGuestLimits) async throws {
        // The resident supervisor cannot open any project without this 9P
        // share. Check before booting the machine so a missing Settings
        // maintenance workspace does not leave a needless running guest.
        guard let workspace = descriptor.shares.first(where: { $0.tag == LinuxGuestShare.workspaceTag }) else {
            throw LinuxGuestError.invalidConfiguration(
                descriptor.id == "shared"
                    ? "The shared Linux maintenance workspace is unavailable"
                    : "The project folder is unavailable"
            )
        }
        let group = joinStartupGroup()
        defer { leaveStartupGroup(group) }
        try await acquireLifecycle()
        defer { releaseLifecycle() }
        try Task.checkCancellation()
        if let existing = projects[descriptor.id] {
            guard existing.lease.id == lease.id, existing.mayBeRunning else {
                throw LinuxGuestError.guestBusy(environmentID: descriptor.id)
            }
            return
        }
        if let group, let failure = startupGroups[group]?.failure { throw failure }
        do {
            try await ensureMachine(descriptor: descriptor, image: image, directory: imageDirectory, limits: limits)
            if let group, pendingStartup == group { pendingStartup = nil }
        } catch let failure as LinuxGuestStartupFailure {
            startup.failure = failure
            if let group {
                startupGroups[group]?.failure = failure
                if pendingStartup == group { pendingStartup = nil }
            }
            throw failure
        }
        guard let machine, let supervisor else { throw ARM64MachineError.notRunning }
        guard let slot = (0..<capacity).first(where: { index in !projects.values.contains { $0.slot == index } }) else {
            throw LinuxGuestError.capacityReached(detail: "All project sessions are in use")
        }
        let environment = descriptor.shares.first(where: { $0.tag == LinuxGuestShare.environmentTag })
        let requestedCache = descriptor.shares.first(where: { $0.tag == LinuxGuestShare.cacheTag })?.hostDirectory.standardizedFileURL
        if let cacheRoot, let requestedCache, cacheRoot != requestedCache {
            throw LinuxGuestError.invalidConfiguration("A different shared resource cache is already mounted")
        }
        nextGeneration &+= 1
        let project = Project(lease: lease,
            projectID: try LinuxGuestProjectID("e" + FloeDigest.sha256Hex(Data(descriptor.id.utf8)).prefix(63)),
            generation: try LinuxGuestProjectGeneration(String(nextGeneration)), slot: slot,
            hasEnvironment: environment != nil)
        projects[descriptor.id] = project
        do {
            try await machine.attachShare(slot: UInt32(slot), hostPath: workspace.hostDirectory.path,
                mountTag: "floe-ws-\(slot)", readOnly: false)
            if let environment {
                try await machine.attachShare(slot: UInt32(8 + slot), hostPath: environment.hostDirectory.path,
                    mountTag: "floe-ws-\(8 + slot)", readOnly: false)
            }
            if let requestedCache, cacheRoot == nil {
                try await machine.attachShare(slot: 16, hostPath: requestedCache.path,
                    mountTag: "floe-ws-16", readOnly: true)
                cacheRoot = requestedCache
            }
            let transport = try await machine.renewProjectConsole(channel: ARM64GuestMachine.projectChannel(slot))
            lease.install(transport)
            projects[descriptor.id]?.mayBeRunning = true
            let mount = try LinuxGuestProjectWorkspaceMount(directory: LinuxGuestMountPoint.workspace,
                shareSlot: slot, environmentShare: environment != nil, cacheShare: requestedCache != nil)
            _ = try await supervisor.open(projectID: project.projectID, generation: project.generation,
                baseRootfs: "/mnt/base", workspace: mount)
            try Task.checkCancellation()
        } catch {
            // An interrupted open may already have mounted the project. Keep
            // the reservation until the control owner proves it closed.
            await Task { await self.closeUnlocked(lease) }.value
            throw error
        }
    }

    // The first owner boots under the lifecycle lock. Requests already queued
    // for that physical boot receive its failure instead of rebooting for
    // every project. A later explicit retry gets a new group.
    private func joinStartupGroup() -> UUID? {
        guard machinePhase() != .running else { return nil }
        let id = pendingStartup ?? UUID()
        pendingStartup = id
        startupGroups[id, default: StartupGroup()].waiters += 1
        return id
    }

    private func leaveStartupGroup(_ id: UUID?) {
        guard let id, let group = startupGroups[id] else { return }
        if group.waiters > 1 {
            startupGroups[id]?.waiters -= 1
        } else {
            startupGroups.removeValue(forKey: id)
            if pendingStartup == id { pendingStartup = nil }
        }
    }

    private func ensureMachine(descriptor: LinuxGuestEnvironmentDescriptor, image: LinuxGuestImage,
                               directory: URL, limits: LinuxGuestLimits) async throws {
        let savedPreference = LinuxGuestLifecycleConfig.load(from: root)
        let requested = LinuxGuestLifecycleConfig(vcpus: descriptor.vcpus ?? 2,
            memoryMB: descriptor.ramMB ?? 512,
            gpuMemoryMB: savedPreference?.resolvedGPUMemoryMB ?? 1024,
            videoNativeSoftware: savedPreference?.videoNativeSoftware)
        if let machine, machine.state == .running, capacity > 0, supervisor != nil {
            guard imageID == image.id, shape == requested else {
                throw LinuxGuestError.invalidConfiguration("Stop active projects before changing the shared runtime")
            }
            return
        }
        guard projects.isEmpty else { throw LinuxGuestError.guestBusy(environmentID: descriptor.id) }
        if machine != nil { try await stopPhysicalMachine() }
        startup = LinuxSharedStartupStatus(attempt: 1, progress: .preparing)
        startupBegan = .now
        NotificationCenter.default.post(name: LinuxSharedStartupStatus.activityChanged, object: nil)
        startupLogHistory = [Date().formatted(.iso8601), "Linux startup", "Preparing boot files and disk"]
        defer {
            startup.attempt = nil
            startup.waitingForSlowBoot = false
            startupBegan = nil
            NotificationCenter.default.post(name: LinuxSharedStartupStatus.activityChanged, object: nil)
            saveStartupLog()
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        saveStartupLog()
        let use = try LinuxResidentDiskBarrier.acquireUse(root: root)
        var publishedMachine = false
        defer { if !publishedMachine { use.releaseAfterConfirmedClose() } }
        // Reuse the existing verified, sparse/COW disk preparer. All overlays
        // live on this one private disk, never one physical disk per task.
        let existingDisk = LinuxResidentDiskStorage.directory(in: root)
            .appendingPathComponent(LinuxResidentDiskStorage.diskFileName)
        let retainedDisk = FileManager.default.fileExists(atPath: existingDisk.path)
        let writableRoot = root
        let preparation = Task.detached(priority: .userInitiated) {
            try LinuxGuestRuntimeImagePreparer().prepare(image: image, imageDirectory: directory,
                environmentID: LinuxResidentDiskStorage.environmentID, writableDirectory: writableRoot)
        }
        let prepared = try await withTaskCancellationHandler {
            try await preparation.value
        } onCancel: {
            preparation.cancel()
        }
        try Task.checkCancellation()
        func asset(_ role: LinuxGuestImageArtifact.Role, _ path: String?) throws
            -> (file: ARM64VerifiedBootAsset, bytes: Data)? {
            guard let path else { return nil }
            guard let declared = image.artifactDigest(role: role) else {
                throw LinuxGuestStartupFailure(reason: .imageVerification, imageID: image.id)
            }
            do {
                let bytes = try LinuxGuestRuntimeImagePreparer.loadVerifiedArtifact(declared,
                    imageDirectory: directory, role: role.rawValue)
                return (ARM64VerifiedBootAsset(path: path, sha256: FloeDigest.sha256Hex(bytes)), bytes)
            } catch {
                throw LinuxGuestStartupFailure(reason: .imageVerification, imageID: image.id)
            }
        }
        guard let firmware = try asset(.bios, prepared.biosPath)?.file, let disk = prepared.diskPath else {
            throw LinuxGuestError.invalidConfiguration("The runtime image is incomplete")
        }
        let kernel = try asset(.kernel, prepared.kernelPath)?.file
        let originalInitrd = try asset(.initrd, prepared.initrdPath)
        let vcpus = requested.vcpus ?? 2
        let loadDriversInParallel = vcpus > 1
        let builtInBoot = ARM64ResidentInitrd.builtInBootPair(imageID: image.id, kernel: kernel, initrd: originalInitrd?.file)
        var bootArguments = (prepared.cmdline ?? "").split(whereSeparator: \.isWhitespace)
            .map(String.init).filter { !$0.hasPrefix("maxcpus=") }
        bootArguments.append("maxcpus=\(vcpus)")
        let config = ARM64MachineConfig(firmware: firmware,
            kernel: kernel, initrd: originalInitrd?.file, commandLine: bootArguments.joined(separator: " "),
            prefersDirectLinuxBoot: kernel != nil && originalInitrd != nil, privateWritableDiskPath: disk,
            ramMiB: requested.memoryMB ?? 512, possibleVCPUs: 4,
            onlineMemoryEnabled: imageSupportsOnlineMemory(image),
            gpuEnabled: image.deviceCapabilities?.vulkanGPU == true,
            gpuAllowsCPUFallback: true,
            gpuBudgetMiB: requested.resolvedGPUMemoryMB,
            gpuAppGroupIdentifier: FloeL10n.appGroupIdentifier,
            videoEnabled: image.deviceCapabilities?.videoAcceleration == true,
            videoAllowNativeSoftware: requested.resolvedVideoNativeSoftware,
            virtioConsoles: 9, networkEnabled: true)
        var attempt = 1
        var mode: ARM64ResidentBootMode = builtInBoot == nil ? .normal : .builtIn
        while true {
            try Task.checkCancellation()
            let began = ContinuousClock.now
            let deadline = began.advanced(by: .seconds(195))
            let observation = ARM64ResidentBootObservation(began: began)
            let bootID = UUID()
            startup.attempt = attempt
            startup.progress = .engine
            startup.compatibilityMode = mode == .compatibility
            startup.waitingForSlowBoot = false
            startupLogHistory.append("Attempt \(attempt) · \(vcpus) vCPU · \(requested.memoryMB ?? 512) MiB · \(mode)")
            var bootConfiguration = config
            var loadedDriversInParallel = false
            if mode == .compatibility {
                bootConfiguration.gpuEnabled = false
                bootConfiguration.videoEnabled = false
                bootConfiguration.onlineMemoryEnabled = false
            } else if mode == .builtIn, let builtInBoot {
                bootConfiguration.kernel = builtInBoot.kernel
                bootConfiguration.initrd = builtInBoot.initrd
                // The built-in memory driver can add RAM before /init starts.
                bootConfiguration.commandLine = (bootArguments + ["memhp_default_state=online_kernel"])
                    .joined(separator: " ")
            } else if mode == .normal, let originalInitrd,
                      let acceleratedInitrd = ARM64ResidentInitrd.stage(verifiedArchive: originalInitrd.bytes,
                        archive: originalInitrd.file, kernel: kernel, loadDriversInParallel: loadDriversInParallel, in: root) {
                bootConfiguration.initrd = acceleratedInitrd
                loadedDriversInParallel = loadDriversInParallel
            }
            var artifactHashes = ["bios": firmware.sha256]
            artifactHashes["kernel"] = bootConfiguration.kernel?.sha256
            artifactHashes["initrd"] = bootConfiguration.initrd?.sha256
            let diskStamp = retainedDisk ? ARM64ResidentBootObservation.diskModificationDate(at: disk) : nil
            let created: ARM64GuestMachine
            do {
                created = try ARM64GuestMachine(ownership: .init(label: "resident"), config: bootConfiguration)
            } catch {
                startupLogHistory.append("Virtual machine configuration failed")
                if mode == .builtIn {
                    await finishBootAttempt("Retrying the original verified boot files", observation: observation)
                    try Task.checkCancellation()
                    attempt += 1
                    mode = .normal
                    continue
                }
                throw error
            }
            activeBootObservation = observation
            await observation.record("Starting virtual machine")
            machine = created; diskUse = use; publishedMachine = true
            imageID = image.id; shape = requested
            capacity = 0
            ResidentMemoryReservations.set(id: "linux-resident-arm64", bytes: Int64(config.ramMiB) * 1_048_576)
            do {
                try created.start()
                let engineDeadline = min(deadline, began.advanced(by: .seconds(15)))
                while created.state == .starting, ContinuousClock.now < engineDeadline {
                    try await Task.sleep(for: .milliseconds(10))
                }
                guard created.state == .running else { throw created.startupError ?? ARM64MachineError.notRunning }
                await observation.record("Virtual machine started")
                let serial = try created.consoleTransport(channel: 0)
                let client = LinuxGuestProjectSupervisor(transport: try created.consoleTransport(channel: 1), limits: limits)
                supervisor = client
                let caps = try await ARM64ResidentBootObservation.waitForSupervisor(client: client, serial: serial, observation: observation,
                    deadline: min(deadline, ContinuousClock.now.advanced(by: .seconds(180))),
                    retainedDisk: retainedDisk, disk: disk, previousDiskStamp: diskStamp,
                    onProgress: { await self.noteBootProgress($0, observation: observation) },
                    onSlowBoot: { await self.noteSlowBoot(observation: observation) })
                try Task.checkCancellation()
                guard created.state == .running else { throw LinuxGuestSupervisorHandshakeFailure.consoleInterrupted }
                guard caps.baseRootfs == "/mnt/base" else { throw LinuxGuestSupervisorHandshakeFailure.malformedResponse }
                try requested.save(to: root)
                capacity = caps.maximumProjects
                startup.failure = nil
                await finishBootAttempt("Supervisor ready · protocol \(caps.protocolVersion) · network \(caps.network.rawValue)",
                    observation: observation)
                let seconds = began.duration(to: .now).components.seconds
                FloeLogger(category: .tools).info("Linux resident ready image=\(image.id) boot=\(bootID) generation=\(created.currentGeneration) attempt=\(attempt) protocol=\(caps.protocolVersion) elapsedSeconds=\(seconds)")
                return
            } catch {
                let stage = await observation.stage
                let elapsed = began.duration(to: .now)
                await supervisor?.close()
                // A cancelled startup still requests stop and waits for its
                // worker. The disk remains excluded if the join is uncertain.
                let stopped = await Task { await created.stop() }.value
                if case .stopped = stopped {
                    machine = nil; supervisor = nil; imageID = nil; shape = nil; capacity = 0
                    diskUse = nil; publishedMachine = false
                    ResidentMemoryReservations.set(id: "linux-resident-arm64", bytes: 0)
                }
                if Task.isCancelled {
                    await finishBootAttempt("Startup cancelled", observation: observation)
                    try Task.checkCancellation()
                }
                let failure = Self.startupFailure(error, stage: stage, stop: stopped, imageID: image.id,
                    generation: created.currentGeneration, bootID: bootID, attempt: attempt,
                    artifacts: artifactHashes, shape: requested, mode: mode,
                    progress: startup.progress, elapsedSeconds: Int(elapsed.components.seconds),
                    extendedForDiskProgress: startup.waitingForSlowBoot)
                guard let failure else {
                    await finishBootAttempt("Startup failed", observation: observation)
                    throw error
                }
                await finishBootAttempt("Startup failed: \(failure.reason.rawValue)", observation: observation)
                FloeLogger(category: .tools).warning("Linux resident startup image=\(image.id) boot=\(bootID) generation=\(created.currentGeneration) attempt=\(attempt) reason=\(failure.reason.rawValue) progress=\(startup.progress?.rawValue ?? "unknown") stage=\(stage?.rawValue ?? "unknown")")
                if let next = ARM64ResidentBootMode.retry(after: failure, stopped: stopped,
                    failedEarly: elapsed < .seconds(30),
                    optionalDevicesEnabled: config.gpuEnabled || config.videoEnabled || config.onlineMemoryEnabled,
                    hasProjects: !projects.isEmpty, loadedDriversInParallel: loadedDriversInParallel,
                    mode: mode, triedBuiltIn: builtInBoot != nil) {
                    attempt += 1
                    mode = next
                    continue
                }
                throw failure
            }
        }
    }

    private func noteSlowBoot(observation: ARM64ResidentBootObservation) async {
        startup.waitingForSlowBoot = true
        await observation.record("Continuing to wait for Linux")
        saveStartupLog(current: await observation.logEntries)
    }

    private func noteBootProgress(_ progress: LinuxGuestStartupFailure.Progress,
                                  observation: ARM64ResidentBootObservation) async {
        startup.progress = progress
        saveStartupLog(current: await observation.logEntries)
    }

    private static func startupFailure(
        _ error: Error, stage: LinuxGuestStartupFailure.BootStage?, stop: ARM64StopOutcome,
        imageID: String, generation: UInt64, bootID: UUID, attempt: Int,
        artifacts: [String: String], shape: LinuxGuestLifecycleConfig, mode: ARM64ResidentBootMode,
        progress: LinuxGuestStartupFailure.Progress?, elapsedSeconds: Int, extendedForDiskProgress: Bool
    ) -> LinuxGuestStartupFailure? {
        let reason: LinuxGuestStartupFailure.Reason
        var reportedProtocol: Int?
        var responseExit: Int32?
        var engineCode: Int32?
        if let stage, stage != .ready {
            reason = .bootFailed
        } else if case .stopped(.guestFault(let code)) = stop {
            reason = .engineStartup; engineCode = code
        } else if case .stopped(.createFailed(let code)) = stop {
            reason = .engineStartup; engineCode = code
        } else if let handshake = error as? LinuxGuestSupervisorHandshakeFailure {
            switch handshake {
            case .noResponse: reason = .noResponse
            case .incompleteResponse: reason = .incompleteResponse
            case .rejected(let exit): reason = .rejectedResponse; responseExit = exit
            case .malformedResponse: reason = .malformedResponse
            case .protocolMismatch(let version): reason = .protocolMismatch; reportedProtocol = version
            case .consoleInterrupted: reason = .controlInterrupted
            }
        } else if let engine = error as? ARM64MachineError {
            switch engine {
            case .assetDigestMismatch: reason = .imageVerification
            case .notRunning: reason = .engineStartup
            case .consoleFailed, .writeIncomplete: reason = .controlInterrupted
            default: reason = .engineStartup
            }
        } else if generation == 0 {
            reason = .engineStartup
        } else {
            return nil
        }
        return LinuxGuestStartupFailure(reason: reason, imageID: imageID, attempt: attempt,
            bootID: bootID, generation: generation, bootStage: stage,
            progress: progress, elapsedSeconds: elapsedSeconds, reportedProtocol: reportedProtocol,
            responseExit: responseExit, engineCode: engineCode, stopConfirmed: stop != .timeoutStillRunning,
            bootArtifactSHA256: artifacts, vcpus: shape.vcpus,
            memoryMiB: shape.memoryMB, gpuMemoryMiB: shape.resolvedGPUMemoryMB,
            compatibilityMode: mode == .compatibility ? true : nil,
            extendedForDiskProgress: extendedForDiskProgress ? true : nil)
    }

    func isRunning(_ lease: ARM64ResidentProjectLease) -> Bool {
        projects[lease.environmentID]?.lease.id == lease.id
            && projects[lease.environmentID]?.mayBeRunning == true && machine?.state == .running
    }

    func close(_ lease: ARM64ResidentProjectLease) async {
        do { try await acquireLifecycle(cancellable: false) }
        catch { return }
        defer { releaseLifecycle() }
        await closeUnlocked(lease)
    }

    private func closeUnlocked(_ lease: ARM64ResidentProjectLease) async {
        guard let project = projects[lease.environmentID], project.lease.id == lease.id else { return }
        guard let machine, let supervisor else { return }
        do {
            if project.mayBeRunning {
                do { try await supervisor.close(projectID: project.projectID, generation: project.generation) }
                catch LinuxGuestProjectSupervisorError.unknownProject { /* already closed */ }
            }
            // A successful close ack includes the runner/process-tree join.
            // Only then may an attached host root be replaced.
            try await machine.detachShare(slot: UInt32(project.slot), force: true)
            if project.hasEnvironment { try await machine.detachShare(slot: UInt32(8 + project.slot), force: true) }
            for forward in project.forwards {
                try await machine.removeForward(isUDP: forward.isUDP, hostPort: UInt32(forward.hostPort))
            }
            await lease.close()
            projects.removeValue(forKey: lease.environmentID)
            if projects.isEmpty {
                /* A persisted lower memory target waited for exactly this
                 * moment. Apply it while the resident guest is still alive:
                 * the lifecycle serial lock is held here, so no new project
                 * open can race the shrink. The guest driver migrates/unuses
                 * pages asynchronously and reports its true plugged size —
                 * never the target. The machine is never rebooted to satisfy
                 * the request; the ordinary stop below then proceeds. */
                if let pending = pendingMemoryTarget, machine.state == .running {
                    do { _ = try await machine.setMemoryBudget(pending) }
                    catch {
                        FloeLogger(category: .tools).warning(
                            "Pending memory shrink could not be applied before stop; it stays the boot target")
                    }
                    pendingMemoryTarget = nil
                }
                try await stopPhysicalMachine()
            }
        } catch {
            FloeLogger(category: .tools).warning("ARM64 project close incomplete; ownership retained")
        }
    }

    func addForward(_ forward: LinuxGuestServiceForward, lease: ARM64ResidentProjectLease) async throws {
        try await acquireLifecycle(); defer { releaseLifecycle() }
        guard isRunning(lease), let machine else { throw ARM64MachineError.notRunning }
        guard forward.hostAddress == "127.0.0.1" || forward.hostAddress == "localhost" else {
            throw LinuxGuestError.serviceForwardingUnavailable("Only local service listeners are supported")
        }
        if projects[lease.environmentID]?.forwards.contains(forward) == true { return }
        try await machine.addForward(.init(isUDP: forward.isUDP, hostPort: UInt32(forward.hostPort), guestPort: UInt32(forward.guestPort)))
        projects[lease.environmentID]?.forwards.insert(forward)
    }

    func removeForward(_ forward: LinuxGuestServiceForward, lease: ARM64ResidentProjectLease) async throws {
        try await acquireLifecycle(cancellable: false); defer { releaseLifecycle() }
        guard projects[lease.environmentID]?.lease.id == lease.id,
              projects[lease.environmentID]?.forwards.contains(forward) == true, let machine else { return }
        try await machine.removeForward(isUDP: forward.isUDP, hostPort: UInt32(forward.hostPort))
        projects[lease.environmentID]?.forwards.remove(forward)
    }

    private func stopPhysicalMachine() async throws {
        guard projects.isEmpty, let machine else { return }
        await supervisor?.close()
        guard case .stopped = await machine.stop() else { throw ARM64MachineError.stopTimeout }
        self.machine = nil; supervisor = nil; imageID = nil; shape = nil; cacheRoot = nil
        diskUse?.releaseAfterConfirmedClose(); diskUse = nil
        pendingMemoryTarget = nil
        capacity = 0
        startup = LinuxSharedStartupStatus()
        ResidentMemoryReservations.set(id: "linux-resident-arm64", bytes: 0)
    }

    func shutdown() async {
        do { try await powerOff() }
        catch { FloeLogger(category: .tools).warning("ARM64 machine stop incomplete; disk retained") }
    }

    func machinePhase() -> LinuxSharedMachinePhase {
        guard let machine else { return startup.attempt == nil ? .poweredOff : .starting }
        switch machine.state {
        case .idle, .stopped: return .poweredOff
        case .starting: return .starting
        case .running:
            if startup.attempt != nil { return .starting }
            return capacity > 0 ? .running : .failed
        case .stopping: return .stopping
        case .failed: return .failed
        }
    }

    func gpuStatus() async -> ARM64GPUBudget? {
        do { try await acquireLifecycle(cancellable: false) } catch { return nil }
        defer { releaseLifecycle() }
        guard let machine, machine.state == .running else { return nil }
        return try? await machine.gpuBudget()
    }

    func videoStatus() async -> ARM64VideoStatus? {
        do { try await acquireLifecycle(cancellable: false) } catch { return nil }
        defer { releaseLifecycle() }
        guard let machine, machine.state == .running else { return nil }
        return try? await machine.videoStatus()
    }

    func setVideoNativeSoftware(_ enabled: Bool) async throws {
        try await acquireLifecycle(cancellable: false)
        defer { releaseLifecycle() }
        guard let machine, machine.state == .running, let current = shape else {
            throw ARM64MachineError.notRunning
        }
        // The saved memory target may differ from the live shape during a
        // pending shrink. A video preference must preserve both independently.
        let previous = LinuxGuestLifecycleConfig.load(from: root) ?? current
        try previous.updating(videoNativeSoftware: enabled).save(to: root)
        do {
            try await machine.setVideoNativeSoftware(enabled)
            shape = current.updating(videoNativeSoftware: enabled)
        } catch {
            try previous.save(to: root)
            throw error
        }
    }

    private func noteMemoryReservation(_ budget: ARM64MemoryBudget) {
        let committed = max(budget.targetMiB, budget.pluggedMiB)
        ResidentMemoryReservations.set(id: "linux-resident-arm64", bytes: Int64(committed) * 1_048_576)
    }

    /// Live online-memory truth for the settings surface: the persisted
    /// desired target, the machine's effective budget, and (while running)
    /// the guest's true plugged size stay deliberately distinct. A shrink
    /// requested under live projects reports `pendingShrink` with the native
    /// request unchanged. `pluggedMiB` is the device-attached size only — it
    /// is never the guest's usable MemTotal and is never called the target.
    func memoryStatus() async -> LinuxSharedMemoryStatus? {
        do { try await acquireLifecycle(cancellable: false) } catch { return nil }
        defer { releaseLifecycle() }
        let persisted = LinuxGuestLifecycleConfig.load(from: root)
        guard let desired = persisted?.memoryMB ?? shape?.memoryMB else { return nil }
        guard let machine, machine.state == .running else {
            return LinuxSharedMemoryStatus(desiredMiB: desired, effectiveMiB: desired,
                pluggedMiB: nil, pendingShrink: false)
        }
        var effective = shape?.memoryMB ?? desired
        var plugged: Int?
        if let budget = try? await machine.memoryBudget(), budget.present {
            noteMemoryReservation(budget)
            effective = Int(budget.targetMiB)
            plugged = Int(budget.pluggedMiB)
        }
        return LinuxSharedMemoryStatus(desiredMiB: desired, effectiveMiB: effective,
            pluggedMiB: plugged, pendingShrink: pendingMemoryTarget != nil || (plugged ?? 0) > desired)
    }

    func powerOff() async throws {
        try await acquireLifecycle(cancellable: false)
        defer { releaseLifecycle() }
        for project in Array(projects.values) { await closeUnlocked(project.lease) }
        guard projects.isEmpty else { throw LinuxGuestError.guestBusy(environmentID: "shared") }
        try await stopPhysicalMachine()
    }

    func restoreInitialState(image: LinuxGuestImage, directory: URL) async throws {
        try await acquireLifecycle()
        defer { releaseLifecycle() }
        guard projects.isEmpty else { throw LinuxGuestError.guestBusy(environmentID: "shared") }
        try await stopPhysicalMachine()
        try LinuxResidentDiskBarrier.withExclusiveAccess(root: root) {
            let fm = FileManager.default
            let staging = root.appendingPathComponent("reset-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: staging) }
            _ = try LinuxGuestRuntimeImagePreparer().prepare(image: image, imageDirectory: directory,
                environmentID: LinuxResidentDiskStorage.environmentID, writableDirectory: staging)
            let fresh = LinuxGuestRuntimeImagePreparer.environmentDiskDirectory(writableDirectory: staging,
                environmentID: LinuxResidentDiskStorage.environmentID)
            let current = LinuxGuestRuntimeImagePreparer.environmentDiskDirectory(writableDirectory: root,
                environmentID: LinuxResidentDiskStorage.environmentID)
            try Task.checkCancellation()
            if fm.fileExists(atPath: current.path) {
                guard (try fm.attributesOfItem(atPath: current.path))[.type] as? FileAttributeType == .typeDirectory else {
                    throw LinuxGuestError.invalidConfiguration("The runtime storage is not a managed directory")
                }
                #if canImport(Darwin)
                let swapped = fresh.path.withCString { first in
                    current.path.withCString { second in
                        renameatx_np(AT_FDCWD, first, AT_FDCWD, second, UInt32(RENAME_SWAP))
                    }
                }
                guard swapped == 0 else {
                    throw LinuxGuestError.startFailed("The initial state could not be committed; the current runtime was retained")
                }
                #else
                throw LinuxGuestError.invalidConfiguration("Atomic runtime replacement is unavailable")
                #endif
            } else {
                try fm.createDirectory(at: current.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.moveItem(at: fresh, to: current)
            }
            // Commit is complete. Deferred cleanup removes only the retired
            // managed VM directory; no project file or installed Skill is here.
        }
    }

    func rebuildPreservingData(image: LinuxGuestImage, directory: URL,
        onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void = { _ in }, repairTicket: LinuxResidentRepairTicket? = nil) async throws -> LinuxResidentRecoveryReceipt {
        try await acquireLifecycle()
        defer { releaseLifecycle() }
        guard projects.isEmpty else { throw LinuxGuestError.guestBusy(environmentID: "shared") }
        let transaction = try LinuxResidentRecoveryStore(root: root).begin(imageID: image.id, repairTicket: repairTicket, requireExistingDisk: true)
        defer { transaction.endAdmission() }
        // The durable admission fence already exists. Other factory instances
        // cannot open the disk while this owner awaits its real worker join.
        try await stopPhysicalMachine()
        return try transaction.replace(onPhase: onPhase) { build in
            _ = try LinuxGuestRuntimeImagePreparer().prepare(image: image, imageDirectory: directory,
                environmentID: LinuxResidentDiskStorage.environmentID, writableDirectory: build)
            return LinuxResidentDiskStorage.directory(in: build)
        }
    }
}
