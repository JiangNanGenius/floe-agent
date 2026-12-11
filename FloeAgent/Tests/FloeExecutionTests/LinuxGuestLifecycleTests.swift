// FloeExecutionTests — Linux lifecycle manager + real tool dispatch.
//
// Covers the safe ownership/restart/error contract and default-vs-explicit
// core behavior against an in-memory controller, plus cross-concurrency with
// a shell-style direct start on the REAL registry, plus JSON → handler
// dispatch through the real tools.

import Foundation
import XCTest
import FloeCore
import FloeTools
@testable import FloeExecution

// MARK: - in-memory controller

/// One rendezvous between a scripted in-flight operation and the test:
/// the operation parks at `park()` (after marking arrival), the test waits on
/// `arrived`, drives the probe, then calls `release()`.
fileprivate final class CheckedContinuationGate: @unchecked Sendable {
    private final class Latch: @unchecked Sendable {
        let lock = NSLock()
        var open = false
        var waiters: [CheckedContinuation<Void, Never>] = []
        func park(_ continuation: CheckedContinuation<Void, Never>) {
            lock.lock()
            if open { lock.unlock(); continuation.resume(); return }
            waiters.append(continuation)
            lock.unlock()
        }
        func wait() async {
            await withCheckedContinuation { continuation in park(continuation) }
        }
        func release() {
            lock.lock()
            open = true
            let pending = waiters
            waiters = []
            lock.unlock()
            for continuation in pending { continuation.resume() }
        }
    }
    private let arrival = Latch()
    private let released = Latch()

    /// Called by the parked operation once it is in flight and holds the
    /// manager's busy flag.
    func signalArrived() { arrival.release() }
    /// Test side: wait until the operation is parked in flight.
    func waitForArrival() async { await arrival.wait() }
    /// Parked operation blocks here until the test releases it.
    func park() async { await released.wait() }
    /// Test side: let the parked operation finish.
    func release() { released.release() }
}

private actor FakeLifecycleController: LinuxGuestControlling {
    struct Guest {
        var vcpus: Int
        var ramMB: Int
        var generation: UInt64
        var services: Int
        var terminals: Int
    }

    private var active: [String: Guest] = [:]
    private var ownedImages: [String: String] = [:]
    private var nextGeneration: UInt64 = 0
    private var savedConfiguration: LinuxGuestLifecycleConfig?
    private var sharedConfiguration: LinuxGuestLifecycleConfig?
    private var physicalPhase: LinuxSharedMachinePhase?
    private(set) var sharedStops = 0
    func enableSharedPower() { physicalPhase = active.isEmpty ? .poweredOff : .running }
    func sharedMachinePhase() async -> LinuxSharedMachinePhase? { physicalPhase }
    func stopSharedGuest(allowing activities: [LinuxGuestActivityDetail]) async throws -> [String] {
        let observed = Dictionary(uniqueKeysWithValues: activities.map { ($0.environmentID, $0) })
        let actual = await guestActivityDetails()
        guard Set(active.keys).isSubset(of: Set(observed.keys)), actual.allSatisfy({ current in
            observed[current.environmentID].map { current.hasNoNewWork(since: $0) } == true
        }) else {
            throw LinuxGuestError.guestBusy(environmentID: "shared")
        }
        sharedStops += 1
        guard !stopIsIneffective else {
            throw LinuxGuestError.stopFailed(environmentID: "shared", detail: "synthetic physical stop failure")
        }
        let stopped = active.keys.sorted()
        active.removeAll()
        physicalPhase = .poweredOff
        return stopped
    }
    func enableSharedConfiguration(_ value: LinuxGuestLifecycleConfig) {
        sharedConfiguration = value
        savedConfiguration = value
    }
    func sharedGuestConfiguration() async -> LinuxGuestLifecycleConfig? { sharedConfiguration }
    func configureSharedGuest(_ value: LinuxGuestLifecycleConfig) async throws {
        guard let previous = sharedConfiguration,
              active.isEmpty || value.memoryMB == previous.memoryMB else {
            throw LinuxGuestError.invalidConfiguration("Memory changes require stopping the shared runtime")
        }
        for id in Array(active.keys) { active[id]?.vcpus = value.vcpus ?? previous.vcpus ?? 2 }
        sharedConfiguration = value
        savedConfiguration = value
    }
    func setSavedConfiguration(_ value: LinuxGuestLifecycleConfig) { savedConfiguration = value }
    func preferredGuestConfiguration(environmentID: String) async -> LinuxGuestLifecycleConfig? {
        if let gate = preferredConfigGate {
            preferredConfigGate = nil
            gate.signalArrived()
            await gate.park()
        }
        return savedConfiguration
    }
    /// Direct controller-side boot that bypasses the manager's busy set and
    /// operation epoch (e.g. an engine/registry start not routed through the
    /// lifecycle manager). Used to prove the probe's terminal generation read
    /// rejects a mixed snapshot even with no manager operation in flight.
    func bootDirectly(environmentID: String, vcpus: Int = 1, ramMB: Int = 256) {
        nextGeneration += 1
        active[environmentID] = Guest(
            vcpus: vcpus, ramMB: ramMB, generation: nextGeneration, services: 0, terminals: 0
        )
        if physicalPhase != nil { physicalPhase = .running }
    }
    /// When true a start fails with imageNotQualified (used to test the
    /// prepare-and-retry path).
    var failNextStartUnqualified = false
    var prepareCount = 0
    /// Scripted ineffective stop: the guest survives every stop call.
    var stopIsIneffective = false
    /// When set, a start really boots this RAM instead of the requested shape
    /// (a scripted external preemption / silent downgrade).
    var forcedStartMemoryMB: Int?
    /// Scripted verified-repair outcome (nil = refuse like a substrate-less
    /// backend).
    var scriptedRepair: RuntimeV2Store.RepairResolutionReport?
    var diskRepairRequired: Bool?
    private(set) var repairCalls = 0
    /// Optional scripted suspend points inside start/stop, used by the
    /// reconciliation probe races to hold a lifecycle operation in flight
    /// (busy, epoch bumped) across the probe's read window.
    var startGate: CheckedContinuationGate?
    var stopGate: CheckedContinuationGate?
    /// Parks INSIDE `preferredGuestConfiguration`, after the probe's pre-read
    /// and before its terminal read, so a test can mutate the controller
    /// directly (bypassing the manager's busy set / epoch) in that window.
    var preferredConfigGate: CheckedContinuationGate?

    func restoreRepair(environmentID: String) async throws -> RuntimeV2Store.RepairResolutionReport {
        repairCalls += 1
        guard let scriptedRepair else {
            throw LinuxGuestError.invalidConfiguration(
                "this Linux guest backend does not support environment disk repair"
            )
        }
        return scriptedRepair
    }

    func own(_ environmentID: String, imageID: String = "floe-image") {
        ownedImages[environmentID] = imageID
    }

    func startGuest(environmentID: String, taskID: String?) async throws -> Bool {
        if let gate = consumeStartGate() {
            gate.signalArrived()
            await gate.park()
        }
        return try start(environmentID, vcpus: 1, ramMB: 256)
    }

    func startGuest(
        environmentID: String,
        taskID: String?,
        shape: GuestResourceRequest?
    ) async throws -> Bool {
        if let gate = consumeStartGate() {
            gate.signalArrived()
            await gate.park()
        }
        guard let shape else {
            return try await startGuest(environmentID: environmentID, taskID: taskID)
        }
        return try start(
            environmentID,
            vcpus: shape.vcpus.count,
            ramMB: shape.memory.mb
        )
    }

    private func consumeStartGate() -> CheckedContinuationGate? {
        let gate = startGate
        startGate = nil
        return gate
    }

    private func start(_ environmentID: String, vcpus: Int, ramMB: Int) throws -> Bool {
        guard ownedImages[environmentID] != nil else { return false }
        if failNextStartUnqualified {
            failNextStartUnqualified = false
            throw LinuxGuestError.imageNotQualified(
                environmentID: environmentID, reason: "synthetic missing image"
            )
        }
        nextGeneration += 1
        active[environmentID] = Guest(
            vcpus: vcpus,
            ramMB: forcedStartMemoryMB ?? ramMB,
            generation: nextGeneration,
            services: 0,
            terminals: 0
        )
        if physicalPhase != nil { physicalPhase = .running }
        return true
    }

    func stopGuest(environmentID: String) async {
        let gate = stopGate
        stopGate = nil
        // A scripted ineffective stop (the engine never confirmed the guest
        // left) keeps the guest present so the manager must quarantine.
        guard !stopIsIneffective else {
            if let gate { gate.signalArrived(); await gate.park() }
            return
        }
        active.removeValue(forKey: environmentID)
        // Park AFTER the instance left but BEFORE stop returns: the manager
        // still holds the busy flag, reproducing the stopping window where a
        // naive probe would see no instance and misread it as "quiet".
        if let gate { gate.signalArrived(); await gate.park() }
    }

    func resetGuest(environmentID: String) async {
        active.removeValue(forKey: environmentID)
    }

    func deleteGuest(environmentID: String) async {
        active.removeValue(forKey: environmentID)
        ownedImages.removeValue(forKey: environmentID)
    }

    func guestIsRunning(environmentID: String) async -> Bool {
        active[environmentID] != nil
    }

    func guestStatus(environmentID: String) async -> LinuxGuestStatus {
        if let guest = active[environmentID] {
            return LinuxGuestStatus(
                environmentID: environmentID, running: true,
                imageID: ownedImages[environmentID], ramMB: guest.ramMB,
                diskRepairRequired: diskRepairRequired
            )
        }
        return LinuxGuestStatus(
            environmentID: environmentID, running: false,
            imageID: ownedImages[environmentID], ramMB: nil,
            diskRepairRequired: diskRepairRequired
        )
    }

    func stopGuests(taskID: String) async {}

    func environmentsWithGuestActivity() async -> [String] { Array(active.keys) }

    func guestActivityDetails() async -> [LinuxGuestActivityDetail] {
        active.map { entry in
            LinuxGuestActivityDetail(
                environmentID: entry.key,
                ownerRunID: "run-1",
                running: true,
                activeTerminalCount: entry.value.terminals,
                activeServiceCount: entry.value.services
            )
        }
    }

    func runtimeStates() async -> [LinuxGuestRuntimeState] {
        active.map { entry in
            LinuxGuestRuntimeState(
                environmentID: entry.key,
                identity: LinuxGuestRuntimeIdentity(
                    runtimeID: "rt-\(entry.key)",
                    launchGeneration: entry.value.generation
                ),
                running: true,
                ramMB: entry.value.ramMB,
                vcpus: entry.value.vcpus,
                startedAt: Date(timeIntervalSince1970: 1)
            )
        }
    }

    func releaseTransientGuest(
        environmentID: String, expectedOwnerRunID: String
    ) async -> LinuxGuestTransientReleaseOutcome {
        .refused(reason: "not used")
    }

    func forwardService(environmentID: String, forward: LinuxGuestServiceForward) async throws {}
    func removeServiceForward(environmentID: String, forward: LinuxGuestServiceForward) async {}

    func openSession(
        environmentID: String, sessionID: String, argv: [String], workingDirectory: String?,
        columns: Int, rows: Int
    ) async throws {
        guard var guest = active[environmentID] else { return }
        guest.terminals += 1
        active[environmentID] = guest
    }

    func readSession(
        sessionID: String, maxBytes: Int, waitMs: Int
    ) async -> (output: Data, info: LinuxGuestSessionInfo)? { nil }
    func writeSession(sessionID: String, text: String) async throws {}
    func signalSession(sessionID: String, signal: LinuxGuestSessionSignal) async {}
    func resizeSession(sessionID: String, columns: Int, rows: Int) async {}
    func closeSession(sessionID: String) async {}
    func sessionInfo(sessionID: String) async -> LinuxGuestSessionInfo? { nil }

    // test controls
    func setScriptedRepair(_ report: RuntimeV2Store.RepairResolutionReport?) {
        scriptedRepair = report
    }
    func setDiskRepairRequired(_ required: Bool?) { diskRepairRequired = required }
    func setServices(_ environmentID: String, _ count: Int) {
        active[environmentID]?.services = count
    }
    func setTerminals(_ environmentID: String, _ count: Int) {
        active[environmentID]?.terminals = count
    }
    func setUnqualifiedStartFailure() { failNextStartUnqualified = true }
    func makeStopsIneffective() { stopIsIneffective = true }
    func forceStartMemory(_ mb: Int) { forcedStartMemoryMB = mb }
    func recordPrepare() { prepareCount += 1 }
    func startGuestGate(_ gate: CheckedContinuationGate) { startGate = gate }
    func stopGuestGate(_ gate: CheckedContinuationGate) { stopGate = gate }
    func preferredConfigGate(_ gate: CheckedContinuationGate) { preferredConfigGate = gate }
    var preparations: Int { prepareCount }
    func activeGeneration(_ environmentID: String) -> UInt64? {
        active[environmentID]?.generation
    }
    func isActive(_ environmentID: String) -> Bool { active[environmentID] != nil }
}

// MARK: - manager behavior tests

final class LinuxGuestLifecycleTests: XCTestCase {
    func testRunningSharedCPUChangeReusesBootAndUpdatesOtherProjects() async throws {
        let controller = FakeLifecycleController()
        await controller.own("shared-A")
        await controller.own("shared-B")
        await controller.enableSharedConfiguration(.init(vcpus: 1, memoryMB: 512))
        await controller.bootDirectly(environmentID: "shared-A", vcpus: 1, ramMB: 512)
        await controller.bootDirectly(environmentID: "shared-B", vcpus: 1, ramMB: 512)
        let generation = await controller.activeGeneration("shared-A")
        let manager = makeManager(controller: controller)
        let receipt = try await manager.start(environmentID: "shared-A", config: .init(vcpus: 4), ownerTaskID: nil)
        XCTAssertTrue(receipt.reused)
        XCTAssertEqual(receipt.actualVCPUs, 4)
        XCTAssertEqual(receipt.actualMemoryMB, 512)
        let after = await controller.activeGeneration("shared-A")
        XCTAssertEqual(generation, after)
        let states = await controller.runtimeStates()
        XCTAssertTrue(states.allSatisfy { $0.vcpus == 4 })
        do {
            _ = try await manager.start(environmentID: "shared-A", config: .init(vcpus: 2, memoryMB: 1024), ownerTaskID: nil)
            XCTFail("A RAM change cannot implicitly restart Linux")
        } catch {}
        let unchanged = await controller.runtimeStates()
        XCTAssertTrue(unchanged.allSatisfy { $0.vcpus == 4 && $0.ramMB == 512 })
    }
    private let environmentID = "env-life"

    private func makeManager(
        controller: FakeLifecycleController,
        softRestart: LinuxGuestSoftRestartPerformer? = nil,
        releasePolicy: GuestReleaseShapePolicy = .production
    ) -> LinuxGuestLifecycleManager {
        LinuxGuestLifecycleManager(
            controller: controller,
            releasePolicy: releasePolicy,
            softRestartPerformer: softRestart,
            prepareImage: { [weak controller] _, _ in
                await controller?.recordPrepare()
            },
            stopVerificationTimeout: 0.2
        )
    }

    func testConcurrentStartsShareOneGuestAndPreserveShape() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        let id = environmentID
        let results = try await withThrowingTaskGroup(of: LinuxGuestLifecycleReceipt.self) { group in
            for _ in 0..<8 {
                group.addTask { try await manager.start(environmentID: id, config: .init(vcpus: 2, memoryMB: 512)) }
            }
            var receipts: [LinuxGuestLifecycleReceipt] = []
            for try await receipt in group { receipts.append(receipt) }
            return receipts
        }
        XCTAssertEqual(results.count, 8)
        XCTAssertTrue(results.allSatisfy { $0.actualVCPUs == 2 })
        let generation = await controller.activeGeneration(id)
        XCTAssertEqual(generation, 1)
    }

    /// Parameterless cold start: default single core, 512 MiB requested tier;
    /// the receipt reports requested/actual honestly and reused=false.
    func testDefaultColdStartIsSingleCore() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        let receipt = try await manager.start(
            environmentID: environmentID, config: .init(), ownerTaskID: "run-1"
        )
        XCTAssertEqual(receipt.phase, .running)
        XCTAssertEqual(receipt.actualVCPUs, 1)
        XCTAssertEqual(receipt.actualMemoryMB, 256)
        XCTAssertFalse(receipt.reused)
        XCTAssertNil(receipt.requestedVCPUs)
        XCTAssertEqual(receipt.launchGeneration, 1)
        XCTAssertTrue(receipt.capability.contains("1–4 online CPUs"))
        XCTAssertTrue(receipt.capability.contains("no workload speedup is promised"))
    }

    /// Explicit single-core start is carried to the runtime descriptor.
    func testColdStartRestoresSavedShapeAndExplicitDimensionWins() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setSavedConfiguration(.init(vcpus: 3, memoryMB: 768))
        let manager = makeManager(controller: controller)
        let stopped = try await manager.status(environmentID: environmentID)
        XCTAssertEqual(stopped.actualVCPUs, 0)
        XCTAssertTrue(stopped.detail.contains("saved startup configuration: 3 vCPU, 768 MiB"))
        let resumed = try await manager.start(environmentID: environmentID)
        XCTAssertEqual(resumed.actualVCPUs, 3)
        XCTAssertEqual(resumed.actualMemoryMB, 768)
        _ = try await manager.stop(environmentID: environmentID)
        let overridden = try await manager.start(environmentID: environmentID, config: .init(vcpus: 2))
        XCTAssertEqual(overridden.actualVCPUs, 2)
        XCTAssertEqual(overridden.actualMemoryMB, 768)
    }

    func testSavedShapeRoundTripAndCorruptRecord() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let configured = LinuxGuestLifecycleConfig(vcpus: 4, memoryMB: 512)
        try configured.save(to: root)
        XCTAssertEqual(LinuxGuestLifecycleConfig.load(from: root), configured)
        try LinuxGuestLifecycleConfig(vcpus: 5, memoryMB: 512).save(to: root)
        XCTAssertNil(LinuxGuestLifecycleConfig.load(from: root))
    }

    func testExplicitSingleCoreCarriedToRuntime() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        let receipt = try await manager.start(
            environmentID: environmentID,
            config: .init(vcpus: 1, memoryMB: 512),
            ownerTaskID: nil
        )
        XCTAssertEqual(receipt.requestedVCPUs, 1)
        XCTAssertEqual(receipt.requestedMemoryMB, 512)
        XCTAssertEqual(receipt.actualVCPUs, 1)
    }

    /// Explicit dual start is carried to the runtime under the production
    /// policy (the second hart is still image-gated inside the registry/pool);
    /// the receipt reports the requested and actual counts honestly.
    func testExplicitDualStartCarriedToRuntimeUnderProduction() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        let receipt = try await manager.start(
            environmentID: environmentID,
            config: .init(vcpus: 2, memoryMB: 512),
            ownerTaskID: nil
        )
        XCTAssertEqual(receipt.phase, .running)
        XCTAssertEqual(receipt.requestedVCPUs, 2)
        XCTAssertEqual(receipt.actualVCPUs, 2)
    }

    /// A narrower release ceiling still refuses an explicit dual start with
    /// the typed capability error; nothing boots and no single-core guest is
    /// substituted.
    func testExplicitDualRefusedUnderANarrowerReleaseCeilingNoBoot() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(
            controller: controller,
            releasePolicy: GuestReleaseShapePolicy.internalSyntheticTesting(
                maximumSupportedVCPUs: 1, provenance: "LinuxGuestLifecycleTests narrow ceiling"
            )
        )

        do {
            _ = try await manager.start(
                environmentID: environmentID,
                config: .init(vcpus: 2, memoryMB: 512),
                ownerTaskID: nil
            )
            XCTFail("dual start must be refused by the narrower ceiling")
        } catch let error as LinuxGuestLifecycleError {
            guard case .capabilityUnsupported(let id, let requested, let reason) = error else {
                return XCTFail("expected capabilityUnsupported, got \(error)")
            }
            XCTAssertEqual(id, environmentID)
            XCTAssertEqual(requested, 2)
            XCTAssertTrue(reason.contains("qualified ladder"))
        }
        let isActive = await controller.isActive(environmentID)
        XCTAssertFalse(isActive)
    }

    /// A later start reuses an already-running guest and never resets it.
    func testRunningGuestReusedUntouched() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)
        let generation = await controller.activeGeneration(environmentID)

        let again = try await manager.start(
            environmentID: environmentID, config: .init(), ownerTaskID: nil
        )
        XCTAssertTrue(again.reused)
        XCTAssertEqual(again.launchGeneration.flatMap(UInt64.init), generation)
        let generationAfterStart = await controller.activeGeneration(environmentID)
        XCTAssertEqual(generationAfterStart, generation)
    }

    /// Explicit dual against a running single guest is refused, not reset.
    func testExplicitDualOnRunningSingleRefused() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)

        do {
            _ = try await manager.start(
                environmentID: environmentID,
                config: .init(vcpus: 2),
                ownerTaskID: nil
            )
            XCTFail("must refuse conflicting running shape")
        } catch let error as LinuxGuestLifecycleError {
            guard case .runningShapeMismatch(let id, let requested, let running) = error else {
                return XCTFail("expected runningShapeMismatch, got \(error)")
            }
            XCTAssertEqual(id, environmentID)
            XCTAssertEqual(requested, 2)
            XCTAssertEqual(running, 1)
        }
        let generationAfterRefusal = await controller.activeGeneration(environmentID)
        XCTAssertEqual(generationAfterRefusal, 1, "guest was reset")
    }

    /// Explicit memory tier that contradicts the running guest's RAM is also
    /// refused (not just vCPU).
    func testExplicitMemoryMismatchOnRunningGuestRefused() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)

        do {
            _ = try await manager.start(
                environmentID: environmentID,
                config: .init(memoryMB: 1024),
                ownerTaskID: nil
            )
            XCTFail("must refuse memory mismatch")
        } catch let error as LinuxGuestLifecycleError {
            guard case .runningMemoryMismatch(let id, let requested, let running) = error else {
                return XCTFail("expected runningMemoryMismatch, got \(error)")
            }
            XCTAssertEqual(id, environmentID)
            XCTAssertEqual(requested, 1024)
            XCTAssertEqual(running, 256)
        }
    }

    /// Matching explicit shape on the running guest reuses it.
    func testMatchingExplicitShapeReusesRunningGuest() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)

        let receipt = try await manager.start(
            environmentID: environmentID,
            config: .init(vcpus: 1, memoryMB: 256),
            ownerTaskID: nil
        )
        XCTAssertTrue(receipt.reused)
    }

    /// Stop terminates the actual guest; an open interactive terminal blocks.
    func testStopRefusedWithActiveTerminal() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)
        await controller.setTerminals(environmentID, 1)

        do {
            _ = try await manager.stop(environmentID: environmentID)
            XCTFail("stop must refuse with a terminal open")
        } catch let error as LinuxGuestLifecycleError {
            guard case .activeInteractiveTerminal(let id, let count) = error else {
                return XCTFail("expected activeInteractiveTerminal, got \(error)")
            }
            XCTAssertEqual(id, environmentID)
            XCTAssertEqual(count, 1)
        }
        let isActive = await controller.isActive(environmentID)
        XCTAssertTrue(isActive)
    }

    /// Stop without a terminal stops the guest and reports terminated services.
    func testStopSucceedsAndCountsServices() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)
        await controller.setServices(environmentID, 2)

        let receipt = try await manager.stop(environmentID: environmentID)
        XCTAssertEqual(receipt.phase, .stopped)
        XCTAssertEqual(receipt.servicesStopped, 2)
        XCTAssertEqual(receipt.actualVCPUs, 0)
        let isActive = await controller.isActive(environmentID)
        XCTAssertFalse(isActive)
    }

    /// Soft restart without a performer is an explicit unsupported error.
    func testSoftRestartUnsupportedByDefault() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        do {
            _ = try await manager.softRestart(environmentID: environmentID, config: nil)
            XCTFail("soft restart must be unsupported")
        } catch let error as LinuxGuestLifecycleError {
            guard case .capabilityUnsupported = error else {
                return XCTFail("expected capabilityUnsupported, got \(error)")
            }
        }
    }

    /// Hard restart stops and verifies the old instance, rotates the
    /// generation and boots a fresh instance.
    func testHardRestartRotatesInstance() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)
        let oldGeneration = await controller.activeGeneration(environmentID)

        let receipt = try await manager.hardRestart(
            environmentID: environmentID, config: .init()
        )
        XCTAssertEqual(receipt.phase, .running)
        XCTAssertFalse(receipt.reused)
        let newGeneration = await controller.activeGeneration(environmentID)
        XCTAssertNotEqual(oldGeneration, newGeneration)
        XCTAssertEqual(receipt.launchGeneration.flatMap(UInt64.init), newGeneration)
    }

    /// Hard restart requested dual under production restarts the guest at two
    /// harts (the registry/pool image gate still decides delivery).
    func testHardRestartDualUnderProductionAppliesTwoHarts() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)

        let receipt = try await manager.hardRestart(
            environmentID: environmentID, config: .init(vcpus: 2)
        )
        XCTAssertEqual(receipt.phase, .running)
        XCTAssertEqual(receipt.requestedVCPUs, 2)
        XCTAssertEqual(receipt.actualVCPUs, 2)
        let isActive = await controller.isActive(environmentID)
        XCTAssertTrue(isActive)
        let generationAfterRestart = await controller.activeGeneration(environmentID)
        XCTAssertEqual(generationAfterRestart, 2)
    }

    /// Hard restart requested dual under a narrower release ceiling refuses
    /// BEFORE stopping the running guest.
    func testHardRestartDualRefusedBeforeDisruptionUnderANarrowerCeiling() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(
            controller: controller,
            releasePolicy: GuestReleaseShapePolicy.internalSyntheticTesting(
                maximumSupportedVCPUs: 1, provenance: "LinuxGuestLifecycleTests hard restart narrow ceiling"
            )
        )
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)

        do {
            _ = try await manager.hardRestart(
                environmentID: environmentID, config: .init(vcpus: 2)
            )
            XCTFail("dual hard restart must refuse under the narrower ceiling")
        } catch let error as LinuxGuestLifecycleError {
            guard case .capabilityUnsupported = error else {
                return XCTFail("expected capabilityUnsupported, got \(error)")
            }
        }
        // The original guest keeps running; no disruption happened.
        let isActive = await controller.isActive(environmentID)
        XCTAssertTrue(isActive)
        let generationAfterRestart = await controller.activeGeneration(environmentID)
        XCTAssertEqual(generationAfterRestart, 1)
    }

    /// Cancellation before the operation yields a cancelled result.
    func testCancelledStartPropagatesCancellation() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        let token = CancellationToken()
        token.cancel()

        do {
            _ = try await manager.start(
                environmentID: environmentID, config: .init(),
                ownerTaskID: nil, cancellation: token
            )
            XCTFail("cancelled start must throw")
        } catch FloeError.cancelled {
            // expected
        }
        let isActive = await controller.isActive(environmentID)
        XCTAssertFalse(isActive)
    }

    /// A start whose only failure is an unqualified image prepares the image
    /// (the same preparation the shell path uses) and retries once.
    func testStartPreparesImageThenRetries() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setUnqualifiedStartFailure()
        let manager = makeManager(controller: controller)

        let receipt = try await manager.start(
            environmentID: environmentID, config: .init(), ownerTaskID: nil
        )
        XCTAssertEqual(receipt.actualVCPUs, 1)
        let prepareCount = await controller.preparations
        XCTAssertEqual(prepareCount, 1)
    }

    /// Hard restart with no explicit config PRESERVES the running guest's
    /// configured shape instead of silently resetting it to the default.
    func testHardRestartPreservesRunningConfiguration() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(
            environmentID: environmentID,
            config: .init(vcpus: 1, memoryMB: 1024),
            ownerTaskID: nil
        )

        let receipt = try await manager.hardRestart(environmentID: environmentID, config: nil)
        XCTAssertEqual(receipt.requestedVCPUs, 1, "the configured core count was not preserved")
        XCTAssertEqual(receipt.requestedMemoryMB, 1024, "the configured RAM was reset to the default")
        XCTAssertEqual(receipt.actualMemoryMB, 1024)
        XCTAssertFalse(receipt.reused)
    }

    /// A partially specified restart config preserves the other dimension.
    func testHardRestartPartialConfigPreservesOtherDimension() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(
            environmentID: environmentID,
            config: .init(vcpus: 1, memoryMB: 1024),
            ownerTaskID: nil
        )

        let receipt = try await manager.hardRestart(
            environmentID: environmentID, config: .init(vcpus: 1)
        )
        XCTAssertEqual(receipt.requestedMemoryMB, 1024, "unspecified RAM must be preserved")
        XCTAssertEqual(receipt.actualMemoryMB, 1024)
    }

    /// A memory size between ladder steps is rejected server-side, never
    /// silently rounded (600 must not become 768).
    func testInvalidMemoryRejectedWithoutRounding() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        do {
            _ = try await manager.start(
                environmentID: environmentID,
                config: .init(memoryMB: 600),
                ownerTaskID: nil
            )
            XCTFail("600 MiB must be rejected")
        } catch let error as LinuxGuestLifecycleError {
            guard case .invalidConfiguration(let id, let detail) = error else {
                return XCTFail("expected invalidConfiguration, got \(error)")
            }
            XCTAssertEqual(id, environmentID)
            XCTAssertTrue(detail.contains("never rounded"), detail)
        }
        let isActive = await controller.isActive(environmentID)
        XCTAssertFalse(isActive)
    }

    /// A malformed core count is rejected server-side too.
    func testInvalidVCPUsRejectedServerSide() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        do {
            _ = try await manager.start(
                environmentID: environmentID,
                config: .init(vcpus: 5),
                ownerTaskID: nil
            )
            XCTFail("vcpus=5 must be rejected")
        } catch let error as LinuxGuestLifecycleError {
            guard case .invalidConfiguration = error else {
                return XCTFail("expected invalidConfiguration, got \(error)")
            }
        }
        let isActive = await controller.isActive(environmentID)
        XCTAssertFalse(isActive)
    }

    /// A stop the engine never confirms leaves the guest treated as
    /// quarantined: no false "stopped" receipt, no disk reuse claim.
    func testStopThatNeverLeavesIsQuarantined() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)
        await controller.makeStopsIneffective()

        do {
            _ = try await manager.stop(environmentID: environmentID)
            XCTFail("an unconfirmed stop must not report success")
        } catch let error as LinuxGuestLifecycleError {
            guard case .stopFailedQuarantined(let id, let detail) = error else {
                return XCTFail("expected stopFailedQuarantined, got \(error)")
            }
            XCTAssertEqual(id, environmentID)
            XCTAssertTrue(detail.contains("not reused"), detail)
        }
        let stillRunning = await controller.isActive(environmentID)
        XCTAssertTrue(stillRunning, "the guest really is still running")
    }

    /// Status reports a running vs stopped guest truthfully.
    func testStatusReportsRunningAndStopped() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)

        let stopped = try await manager.status(environmentID: environmentID)
        XCTAssertEqual(stopped.phase, .stopped)

        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)
        let running = try await manager.status(environmentID: environmentID)
        XCTAssertEqual(running.phase, .running)
        XCTAssertEqual(running.actualVCPUs, 1)
    }

    /// A hard restart whose replacement really booted a different RAM than
    /// requested must fail honestly instead of reporting requested/actual
    /// values that disagree (scripted external preemption / silent downgrade).
    func testHardRestartRefusesToReportUngrantedShape() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)

        await controller.forceStartMemory(1024)
        do {
            _ = try await manager.hardRestart(
                environmentID: environmentID, config: .init(memoryMB: 512)
            )
            XCTFail("a restart that booted another shape must not report success")
        } catch let error as LinuxGuestLifecycleError {
            guard case .capabilityUnsupported(let id, _, let reason) = error else {
                return XCTFail("expected capabilityUnsupported, got \(error)")
            }
            XCTAssertEqual(id, environmentID)
            XCTAssertTrue(reason.contains("1024"), reason)
        }
        let isActive = await controller.isActive(environmentID)
        XCTAssertTrue(isActive, "the guest really is running at the other shape")
    }

    /// A cold start whose runtime granted another shape is refused the same
    /// way; the receipt never smooths the mismatch into success.
    func testColdStartRefusesUngrantedShape() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.forceStartMemory(1024)
        let manager = makeManager(controller: controller)

        do {
            _ = try await manager.start(
                environmentID: environmentID, config: .init(memoryMB: 512), ownerTaskID: nil
            )
            XCTFail("a start that booted another shape must not report success")
        } catch let error as LinuxGuestLifecycleError {
            guard case .capabilityUnsupported = error else {
                return XCTFail("expected capabilityUnsupported, got \(error)")
            }
        }
    }

    /// A hard restart cancelled before it begins refuses without disturbing
    /// the running guest (the existing token check runs before any
    /// transaction or disruption).
    func testCancelledHardRestartPropagatesCancellation() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: nil)
        let token = CancellationToken()
        token.cancel()

        do {
            _ = try await manager.hardRestart(
                environmentID: environmentID, config: .init(), cancellation: token
            )
            XCTFail("a cancelled hard restart must throw")
        } catch FloeError.cancelled {
            // expected
        }
        let isActive = await controller.isActive(environmentID)
        XCTAssertTrue(isActive, "a cancelled restart must not disturb the running guest")
        let generation = await controller.activeGeneration(environmentID)
        XCTAssertEqual(generation, 1, "the cancelled restart replaced the instance")
    }
}

// MARK: - real tool dispatch from JSON

final class LinuxLifecycleToolDispatchTests: XCTestCase {
    private let environmentID = "env-tool"

    private func context() -> ToolContext {
        ToolContext(
            runID: UUID(),
            cancellation: CancellationToken(),
            environmentID: environmentID
        )
    }

    func testHealthyRunningRepairIsNoOpAndKeepsPowerState() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setDiskRepairRequired(false)
        let manager = LinuxGuestLifecycleManager(controller: controller)
        _ = try await manager.start(environmentID: environmentID, config: .init(), ownerTaskID: "run-healthy")
        let before = try await manager.status(environmentID: environmentID)
        let tool = AnyAgentTool(RepairLinuxGuestLifecycleTool(lifecycle: manager))
        let output = try await tool.run(Data("{}".utf8), context())
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertTrue(output.summary.contains("resolution=notRequired"))
        let after = try await manager.status(environmentID: environmentID)
        XCTAssertEqual(after.phase, .running)
        XCTAssertEqual(after.launchGeneration, before.launchGeneration)
        let calls = await controller.repairCalls
        XCTAssertEqual(calls, 0, "A healthy ARM64 runtime must never enter the old disk-restore path")
    }

    func testStoppedRepairIsNoOpWithoutBootOrReset() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setDiskRepairRequired(false)
        let manager = LinuxGuestLifecycleManager(controller: controller)
        let tool = RepairLinuxGuestLifecycleTool(lifecycle: manager)
        let output = try await tool.execute(.init(), context: context())
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertTrue(output.summary.contains("resolution=notRequired"))
        XCTAssertTrue(output.summary.contains("being stopped is not disk damage"))
        let after = try await manager.status(environmentID: environmentID)
        XCTAssertEqual(after.phase, .stopped)
        let calls = await controller.repairCalls
        XCTAssertEqual(calls, 0)
    }

    func testStartToolDispatchesThroughManager() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = LinuxGuestLifecycleManager(controller: controller)
        let tool = AnyAgentTool(StartLinuxGuestLifecycleTool(lifecycle: manager))

        let output = try await tool.run(Data("{}".utf8), context())
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertTrue(output.summary.contains("actualVCPUs=1"))
        XCTAssertTrue(output.summary.contains("phase=running"))
    }

    func testDualStartToolUnderANarrowerCeilingReturnsUnsupportedReceipt() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = LinuxGuestLifecycleManager(
            controller: controller,
            releasePolicy: GuestReleaseShapePolicy.internalSyntheticTesting(
                maximumSupportedVCPUs: 1, provenance: "LinuxLifecycleToolDispatchTests narrow ceiling"
            )
        )
        let tool = AnyAgentTool(StartLinuxGuestLifecycleTool(lifecycle: manager))

        let output = try await tool.run(Data(#"{"vcpus":2}"#.utf8), context())
        XCTAssertEqual(output.exitStatus, 125)
        XCTAssertTrue(output.summary.contains("status=unsupported"))
        let isActive = await controller.isActive(environmentID)
        XCTAssertFalse(isActive)
    }

    /// Normal model access: the same JSON under the production policy reaches
    /// the runtime and reports the actual two-hart shape — no feature flag or
    /// manual unlock is required (the registry/pool image gate still decides
    /// whether the second hart is delivered to a real guest).
    func testDualStartToolDispatchesTwoHartsUnderProduction() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = LinuxGuestLifecycleManager(controller: controller)
        let tool = AnyAgentTool(StartLinuxGuestLifecycleTool(lifecycle: manager))

        let output = try await tool.run(Data(#"{"vcpus":2,"memoryMB":512}"#.utf8), context())
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertTrue(output.summary.contains("requestedVCPUs=2"))
        XCTAssertTrue(output.summary.contains("actualVCPUs=2"))
        let isActive = await controller.isActive(environmentID)
        XCTAssertTrue(isActive)
    }

    func testStatusAndStopToolRoundTrip() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = LinuxGuestLifecycleManager(controller: controller)

        let start = AnyAgentTool(StartLinuxGuestLifecycleTool(lifecycle: manager))
        _ = try await start.run(Data("{}".utf8), context())

        let status = AnyAgentTool(LinuxGuestStatusLifecycleTool(lifecycle: manager))
        let statusOutput = try await status.run(Data("{}".utf8), context())
        XCTAssertEqual(statusOutput.exitStatus, 0)
        XCTAssertTrue(statusOutput.summary.contains("phase=running"))

        let stop = AnyAgentTool(StopLinuxGuestLifecycleTool(lifecycle: manager))
        let stopOutput = try await stop.run(Data("{}".utf8), context())
        XCTAssertEqual(stopOutput.exitStatus, 0)
        XCTAssertTrue(stopOutput.summary.contains("phase=stopped"))
    }

    func testHardRestartToolRotatesGeneration() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = LinuxGuestLifecycleManager(controller: controller)
        let start = AnyAgentTool(StartLinuxGuestLifecycleTool(lifecycle: manager))
        _ = try await start.run(Data("{}".utf8), context())

        let restart = AnyAgentTool(HardRestartLinuxGuestLifecycleTool(lifecycle: manager))
        let output = try await restart.run(Data("{}".utf8), context())
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertTrue(output.summary.contains("phase=running"))
    }

    func testNoEnvironmentInScopeReturnsNotOwned() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = LinuxGuestLifecycleManager(controller: controller)
        let tool = StartLinuxGuestLifecycleTool(lifecycle: manager)

        let noEnvContext = ToolContext(runID: UUID(), cancellation: CancellationToken())
        let output = try await tool.execute(.init(), context: noEnvContext)
        XCTAssertEqual(output.exitStatus, 127)
    }

    /// An out-of-ladder memory request is refused server-side and surfaces as
    /// an invalid-argument receipt, never a rounded boot.
    func testInvalidMemoryToolReceipt() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = LinuxGuestLifecycleManager(controller: controller)
        let tool = AnyAgentTool(StartLinuxGuestLifecycleTool(lifecycle: manager))

        let output = try await tool.run(Data(#"{"memoryMB":600}"#.utf8), context())
        XCTAssertEqual(output.exitStatus, 2)
        XCTAssertTrue(output.summary.contains("status=invalidArgument"))
        let isActive = await controller.isActive(environmentID)
        XCTAssertFalse(isActive)
    }

    // MARK: - verified disk repair

    /// The repair renders the verified restore outcome, and a substrate-less
    /// backend refuses honestly instead of pretending.
    func testRepairToolReceiptOnVerifiedRestore() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setScriptedRepair(RuntimeV2Store.RepairResolutionReport(
            resolution: "restored",
            preservedPath: "recovery/quarantine/runtime-vm-rt-x",
            diskDigestSHA512: String(repeating: "b", count: 128),
            restoredGeneration: 4
        ))
        let manager = LinuxGuestLifecycleManager(controller: controller)
        let tool = RepairLinuxGuestLifecycleTool(lifecycle: manager)

        let output = try await tool.execute(.init(), context: context())
        XCTAssertEqual(output.exitStatus, 0)
        XCTAssertTrue(output.summary.contains("resolution=restored"))
        XCTAssertTrue(output.summary.contains("preservedPath=recovery/quarantine/runtime-vm-rt-x"))
        XCTAssertTrue(output.summary.contains("restoredGeneration=4"))
        XCTAssertTrue(output.summary.contains("diskSHA512="))
        let repairCalls = await controller.repairCalls
        XCTAssertEqual(repairCalls, 1)
    }

    /// Repair refuses while a guest instance is running: the verification
    /// must see a quiet disk.
    func testRepairRefusedWhileGuestRunning() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setScriptedRepair(RuntimeV2Store.RepairResolutionReport(
            resolution: "restored"
        ))
        let manager = LinuxGuestLifecycleManager(controller: controller)
        _ = try await manager.start(
            environmentID: environmentID, config: .init(), ownerTaskID: "run-1"
        )

        do {
            _ = try await manager.repair(environmentID: environmentID, cancellation: nil)
            XCTFail("repair must refuse while a guest is running")
        } catch let error as LinuxGuestLifecycleError {
            guard case .capabilityUnsupported = error else {
                return XCTFail("expected capabilityUnsupported, got \(error)")
            }
        }
        let repairCalls = await controller.repairCalls
        XCTAssertEqual(repairCalls, 0, "no restore ran against a live guest")
    }

    /// The model tool surfaces the running-guest refusal as a repairRefused
    /// nonzero receipt, never a thrown pipeline error.
    func testRepairToolRefusalReceiptWhileRunning() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setScriptedRepair(RuntimeV2Store.RepairResolutionReport(
            resolution: "restored"
        ))
        let manager = LinuxGuestLifecycleManager(controller: controller)
        _ = try await manager.start(
            environmentID: environmentID, config: .init(), ownerTaskID: "run-1"
        )
        let tool = AnyAgentTool(RepairLinuxGuestLifecycleTool(lifecycle: manager))

        let output = try await tool.run(Data("{}".utf8), context())
        XCTAssertEqual(output.exitStatus, 125)
        XCTAssertTrue(output.summary.contains("status=repairRefused"))
    }
}

// MARK: - reconciliation probe races (R3 hardening)
//
// A read-only reconciliation snapshot straddles several awaits. A start,
// restart or stop that is in flight — or that fully elapses during the probe
// — can leave the environment transiently with no registered instance and no
// engine signal. These tests prove such mixed-generation windows are never
// reported as `isQuietlyStopped`, which is the authority an interrupted
// startLinux retry needs before it may run. XCTest in this toolchain runs
// each method on the main actor; the race helpers use Sendable boxes and
// parked @Sendable barrier closures so the cross-actor interleave is explicit.

/// A sendable reference box so a value can cross into a parked @Sendable
/// barrier closure or a detached Task without capturing actor-isolated state.
/// Its payload is only ever touched through its own synchronization or after
/// a clear happens-before edge, so the unchecked conformance is sound.
private struct SendableBox<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

final class LinuxReconciliationProbeRaceTests: XCTestCase {
    private let environmentID = "env-probe-race"

    private func makeManager(controller: FakeLifecycleController) -> LinuxGuestLifecycleManager {
        LinuxGuestLifecycleManager(
            controller: controller,
            releasePolicy: .production,
            prepareImage: nil,
            stopVerificationTimeout: 0.2
        )
    }

    private func startArgs() -> Data {
        Data(#"{}"#.utf8) // omitted dimensions preserve the saved shape
    }

    func testIdleStoppedEnvironmentIsAQuietConsistentSnapshot() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setSavedConfiguration(.init(vcpus: 1, memoryMB: 256))
        let manager = makeManager(controller: controller)

        let snapshot = await manager.reconciliationSnapshot(environmentID: environmentID)
        XCTAssertTrue(snapshot.probeConsistent)
        XCTAssertFalse(snapshot.operationActive)
        XCTAssertFalse(snapshot.instanceRegistered)
        XCTAssertFalse(snapshot.engineRunning)
        XCTAssertTrue(snapshot.isQuietlyStopped)

        // The reconciler may allow the guarded retry on this evidence.
        let decision = await LinuxUnknownOutcomeReconciler(
            environmentID: environmentID, lifecycle: manager
        ).reconcile(
            reason: "interruptedDispatch",
            retryToolName: LinuxUnknownOutcomeReconciler.startToolName,
            retryArgumentsJSON: startArgs()
        )
        guard case .allowed = decision else {
            return XCTFail("expected .allowed for a quiet consistent snapshot, got \(decision)")
        }
    }

    func testProbeDuringStartWindowIsNeverQuiet() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setSavedConfiguration(.init(vcpus: 1, memoryMB: 256))
        let manager = makeManager(controller: controller)

        let probeGate = CheckedContinuationGate()
        let probeBox = SendableBox(probeGate)
        await manager.setReconciliationProbeBarrier {
            probeBox.value.signalArrived()
            await probeBox.value.park()
        }

        let snapshotBox = SendableBox(manager)
        let snapshotEnv = SendableBox(environmentID)
        let probeTask = Task {
            await snapshotBox.value.reconciliationSnapshot(environmentID: snapshotEnv.value)
        }
        // Deterministically wait until the probe is parked between its gates.
        await probeGate.waitForArrival()

        // Begin a start and park it INSIDE startGuest: the manager holds the
        // busy flag and bumped the epoch, but no instance is registered and
        // the engine reports not running — the dangerous window.
        let startGate = CheckedContinuationGate()
        await controller.startGuestGate(startGate)
        let startBox = SendableBox(manager)
        let startEnv = SendableBox(environmentID)
        let startTask = Task {
            try? await startBox.value.start(
                environmentID: startEnv.value,
                config: .init(vcpus: 1, memoryMB: 256),
                ownerTaskID: "run-1"
            )
        }
        await startGate.waitForArrival()

        // Release the probe while the start is still in flight.
        probeGate.release()
        let snapshot = await probeTask.value
        XCTAssertTrue(snapshot.operationActive, "an in-flight start must be visible as activity")
        XCTAssertFalse(snapshot.isQuietlyStopped,
                       "missing instance/engine probes during a start must not read as stopped")

        let decision = await LinuxUnknownOutcomeReconciler(
            environmentID: environmentID, lifecycle: manager
        ).reconcile(
            reason: "interruptedDispatch",
            retryToolName: LinuxUnknownOutcomeReconciler.startToolName,
            retryArgumentsJSON: startArgs()
        )
        XCTAssertEqual(decision, .stillSuppressed)

        startGate.release()
        _ = await startTask.result
        await manager.setReconciliationProbeBarrier(nil)
    }

    func testProbeAcrossACompletingStopIsMixedGenerationAndNotQuiet() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setSavedConfiguration(.init(vcpus: 1, memoryMB: 256))
        let manager = makeManager(controller: controller)
        _ = try await manager.start(
            environmentID: environmentID, config: .init(vcpus: 1, memoryMB: 256), ownerTaskID: "run-1"
        )
        let oldGeneration = await controller.activeGeneration(environmentID)
        XCTAssertNotNil(oldGeneration)

        let probeGate = CheckedContinuationGate()
        let probeBox = SendableBox(probeGate)
        await manager.setReconciliationProbeBarrier {
            probeBox.value.signalArrived()
            await probeBox.value.park()
        }
        let snapshotBox = SendableBox(manager)
        let snapshotEnv = SendableBox(environmentID)
        let probeTask = Task {
            await snapshotBox.value.reconciliationSnapshot(environmentID: snapshotEnv.value)
        }
        await probeGate.waitForArrival()

        // Run the stop fully WHILE the probe is parked: post-read sees no
        // instance and no engine (raw "stopped"), but pre-read saw the guest
        // and the operation epoch changed — different generations.
        let stopGate = CheckedContinuationGate()
        await controller.stopGuestGate(stopGate)
        let stopBox = SendableBox(manager)
        let stopEnv = SendableBox(environmentID)
        let stopTask = Task {
            try? await stopBox.value.stop(environmentID: stopEnv.value)
        }
        await stopGate.waitForArrival()
        stopGate.release()
        _ = await stopTask.result

        probeGate.release()
        let snapshot = await probeTask.value
        XCTAssertFalse(snapshot.probeConsistent,
                       "a stop that completed during the probe straddles two epochs/generations")
        XCTAssertFalse(snapshot.instanceRegistered)
        XCTAssertFalse(snapshot.engineRunning)
        XCTAssertFalse(snapshot.isQuietlyStopped,
                       "a quiet post-read after a generation change is mixed evidence")

        await manager.setReconciliationProbeBarrier(nil)

        // After everything settles, a fresh probe with no barrier is quiet.
        let settled = await manager.reconciliationSnapshot(environmentID: environmentID)
        XCTAssertTrue(settled.probeConsistent)
        XCTAssertTrue(settled.isQuietlyStopped)
    }

    func testProbeAcrossACompletingRestartRotatesGenerationAndIsNotQuiet() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setSavedConfiguration(.init(vcpus: 1, memoryMB: 256))
        let manager = makeManager(controller: controller)
        _ = try await manager.start(
            environmentID: environmentID, config: .init(vcpus: 1, memoryMB: 256), ownerTaskID: "run-1"
        )
        let oldGeneration = await controller.activeGeneration(environmentID)
        XCTAssertNotNil(oldGeneration)

        // The probe parks BEFORE the manager's own pre-read, so a whole hard
        // restart (stop → verify → replacement start) can elapse inside the
        // probe window without any extra stop gate.
        let probeGate = CheckedContinuationGate()
        let probeBox = SendableBox(probeGate)
        await manager.setReconciliationProbeBarrier {
            probeBox.value.signalArrived()
            await probeBox.value.park()
        }
        let snapshotBox = SendableBox(manager)
        let snapshotEnv = SendableBox(environmentID)
        let probeTask = Task {
            await snapshotBox.value.reconciliationSnapshot(environmentID: snapshotEnv.value)
        }
        await probeGate.waitForArrival()

        // Run the complete restart while the probe is parked: the replacement
        // boots a NEW generation and the operation epoch bumps twice.
        _ = try await manager.hardRestart(
            environmentID: environmentID, config: .init(vcpus: 1, memoryMB: 256)
        )
        let newGeneration = await controller.activeGeneration(environmentID)
        XCTAssertNotNil(newGeneration)
        XCTAssertNotEqual(oldGeneration, newGeneration)

        probeGate.release()
        let snapshot = await probeTask.value
        XCTAssertFalse(snapshot.probeConsistent,
                       "the probe straddled a full stop→start restart: different epochs/generations")
        XCTAssertNotEqual(snapshot.launchGeneration, oldGeneration)
        XCTAssertFalse(snapshot.isQuietlyStopped,
                       "a guest booted by the restart that elapses in the probe window is not quiet")

        await manager.setReconciliationProbeBarrier(nil)
    }

    func testDirectControllerGenerationChangeDuringSavedConfigReadIsMixed() async throws {
        // A controller-side boot that does NOT go through the manager leaves
        // busyEnvironments empty and the operation epoch unchanged. The probe
        // must still detect it via its terminal runtimeStates/engine read and
        // the BEFORE→AFTER generation comparison, so a guest booted (or an
        // instance removed) during the saved-config await never reads as a
        // single quiet generation.
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        await controller.setSavedConfiguration(.init(vcpus: 1, memoryMB: 256))
        let manager = makeManager(controller: controller)

        // Park the probe inside its preferredConfig read, after its BEFORE
        // generation read and before its terminal read.
        let configGate = CheckedContinuationGate()
        await controller.preferredConfigGate(configGate)

        let probeGate = CheckedContinuationGate()
        let probeBox = SendableBox(probeGate)
        await manager.setReconciliationProbeBarrier {
            probeBox.value.signalArrived()
            await probeBox.value.park()
        }
        let snapshotBox = SendableBox(manager)
        let snapshotEnv = SendableBox(environmentID)
        let probeTask = Task {
            await snapshotBox.value.reconciliationSnapshot(environmentID: snapshotEnv.value)
        }
        await probeGate.waitForArrival()
        probeGate.release()
        // Now the probe is parked inside preferredGuestConfiguration.
        await configGate.waitForArrival()

        // Boot a guest DIRECTLY on the controller (no manager busy/epoch).
        await controller.bootDirectly(environmentID: environmentID)
        configGate.release()

        let snapshot = await probeTask.value
        XCTAssertFalse(snapshot.probeConsistent,
                       "generation nil→booted during the reads must invalidate the snapshot")
        XCTAssertTrue(snapshot.instanceRegistered)
        XCTAssertTrue(snapshot.engineRunning)
        XCTAssertFalse(snapshot.isQuietlyStopped)
        await manager.setReconciliationProbeBarrier(nil)

        // After it settles, a normal guarded start retry still works: the
        // running guest is reused and a fresh quiet probe succeeds after a
        // normal manager stop (single consistent generation).
        let reused = try await manager.status(environmentID: environmentID)
        XCTAssertEqual(reused.phase, .running)
        _ = try await manager.stop(environmentID: environmentID)
        let settled = await manager.reconciliationSnapshot(environmentID: environmentID)
        XCTAssertTrue(settled.probeConsistent)
        XCTAssertTrue(settled.isQuietlyStopped)
        let decision = await LinuxUnknownOutcomeReconciler(
            environmentID: environmentID, lifecycle: manager
        ).reconcile(
            reason: "interruptedDispatch",
            retryToolName: LinuxUnknownOutcomeReconciler.startToolName,
            retryArgumentsJSON: Data("{}".utf8)
        )
        guard case .allowed = decision else {
            return XCTFail("a normal guarded start must be allowed once the environment is quiet: \(decision)")
        }
    }

    func testRunningGuestSnapshotIsNotQuiet() async throws {
        let controller = FakeLifecycleController()
        await controller.own(environmentID)
        let manager = makeManager(controller: controller)
        _ = try await manager.start(
            environmentID: environmentID, config: .init(vcpus: 1, memoryMB: 256), ownerTaskID: "run-1"
        )
        let snapshot = await manager.reconciliationSnapshot(environmentID: environmentID)
        XCTAssertFalse(snapshot.isQuietlyStopped)
        XCTAssertTrue(snapshot.instanceRegistered && snapshot.engineRunning)
        XCTAssertTrue(snapshot.probeConsistent)
    }
}


// Whole-machine operations use real tool dispatch and the lifecycle manager;
// the controller supplies measured physical power and project ownership.
final class LinuxSharedPowerTests: XCTestCase {
    private func fixture(activeRuns: @escaping @Sendable (Set<String>) async -> [LinuxSharedRuntimeOwner] = { _ in [] },
                         onStopped: @escaping @Sendable ([String]) async -> Void = { _ in }) async -> (FakeLifecycleController, LinuxSharedPowerService) {
        let controller = FakeLifecycleController()
        await controller.own("power-A"); await controller.own("power-B")
        await controller.enableSharedConfiguration(.init(vcpus: 4, memoryMB: 512))
        await controller.enableSharedPower()
        return (controller, LinuxSharedPowerService(controller: controller,
            lifecycle: LinuxGuestLifecycleManager(controller: controller),
            onStopped: onStopped, activeRuns: activeRuns))
    }

    func testForeignLiveRunRequiresCoordinationAndCannotBeSilentlyInterrupted() async throws {
        let other = UUID()
        let (controller, service) = await fixture(activeRuns: { _ in
            [.init(runID: other, environmentID: "power-B", title: "Another task")]
        })
        await controller.bootDirectly(environmentID: "power-B")
        let output = try await AnyAgentTool(LinuxSharedPowerTool(service: service))
            .run(Data(#"{"action":"shutdown"}"#.utf8), ToolContext(runID: UUID(),
                cancellation: CancellationToken(), environmentID: "power-A"))
        XCTAssertEqual(output.exitStatus, 75)
        XCTAssertTrue(output.summary.contains("coordinationRequired"))
        XCTAssertTrue(output.summary.contains(other.uuidString))
        let stops = await controller.sharedStops
        XCTAssertEqual(stops, 0)
        let active = await controller.isActive("power-B")
        XCTAssertTrue(active)
    }

    func testForceRequiresCanonicalHumanDecisionAndDenialKeepsOtherWork() async throws {
        let (controller, service) = await fixture()
        await controller.bootDirectly(environmentID: "power-B")
        await controller.setServices("power-B", 1)
        let tool = AnyAgentTool(LinuxSharedPowerTool(service: service))
        let args = Data(#"{"action":"shutdown","force":true}"#.utf8)
        let missing = try await tool.run(args, ToolContext(runID: UUID(),
            cancellation: CancellationToken(), environmentID: "power-A"))
        XCTAssertEqual(missing.exitStatus, 77)
        let denied = try await tool.run(args, ToolContext(runID: UUID(),
            cancellation: CancellationToken(), environmentID: "power-A",
            nestedApproval: .init(escalate: { _ in .denied(reason: "Keep running") })))
        XCTAssertEqual(denied.exitStatus, 77)
        let stops = await controller.sharedStops
        XCTAssertEqual(stops, 0)
        let allowed = try await tool.run(args, ToolContext(runID: UUID(),
            cancellation: CancellationToken(), environmentID: "power-A",
            nestedApproval: .init(escalate: { _ in .allowed })))
        XCTAssertEqual(allowed.exitStatus, 0)
        let phase = await controller.sharedMachinePhase()
        XCTAssertEqual(phase, .poweredOff)
    }

    func testRestartOnlyReopensTheResolvedProjectAndKeepsSharedResources() async throws {
        let (controller, service) = await fixture()
        await controller.bootDirectly(environmentID: "power-A", vcpus: 4, ramMB: 512)
        await controller.bootDirectly(environmentID: "power-B", vcpus: 4, ramMB: 512)
        let result = try await service.perform(.restart, environmentID: "power-A", ownerRunID: UUID(),
            allowingActiveEnvironmentIDs: ["power-A", "power-B"], allowingActiveRunIDs: [],
            cancellation: CancellationToken())
        XCTAssertEqual(result.restartedEnvironmentID, "power-A")
        XCTAssertEqual(result.stoppedEnvironmentIDs, ["power-A", "power-B"])
        XCTAssertEqual(result.after.phase, .running)
        XCTAssertEqual(result.after.vcpus, 4)
        XCTAssertEqual(result.after.memoryMB, 512)
        let active = await controller.environmentsWithGuestActivity()
        XCTAssertEqual(active, ["power-A"], "Do not replay or reopen another task's work")
    }

    func testNewLiveOwnerAfterInspectionRefusesOldAuthorization() async throws {
        let other = UUID()
        let (controller, service) = await fixture(activeRuns: { _ in
            [.init(runID: other, environmentID: "power-B")]
        })
        await controller.bootDirectly(environmentID: "power-B")
        do {
            _ = try await service.perform(.shutdown, environmentID: "power-A", ownerRunID: UUID(),
                allowingActiveEnvironmentIDs: ["power-B"], allowingActiveRunIDs: [],
                cancellation: CancellationToken())
            XCTFail("A stale task-ownership decision cannot authorize power off")
        } catch {}
        let stops = await controller.sharedStops
        XCTAssertEqual(stops, 0)
    }

    func testCancellationAfterShutdownNeverRevivesMachine() async throws {
        let token = CancellationToken()
        let (controller, service) = await fixture(onStopped: { _ in token.cancel() })
        await controller.bootDirectly(environmentID: "power-A")
        let result = try await service.perform(.restart, environmentID: "power-A", ownerRunID: UUID(),
            allowingActiveEnvironmentIDs: ["power-A"], allowingActiveRunIDs: [], cancellation: token)
        XCTAssertTrue(result.cancelledAfterShutdown)
        XCTAssertNil(result.restartedEnvironmentID)
        XCTAssertEqual(result.after.phase, .poweredOff)
    }

    func testNewTerminalAfterObservationRefusesOldPowerDecision() async throws {
        let (controller, service) = await fixture()
        await controller.bootDirectly(environmentID: "power-B")
        let observed = try await service.inspect()
        await controller.setTerminals("power-B", 1)
        do {
            _ = try await service.perform(.shutdown, environmentID: "power-A", ownerRunID: UUID(),
                allowingActiveEnvironmentIDs: ["power-B"], allowingActiveRunIDs: [],
                observedActivities: observed.activities, cancellation: CancellationToken())
            XCTFail("New work on the same project must invalidate old power authorization")
        } catch LinuxGuestError.guestBusy(environmentID: _) { }
        let stops = await controller.sharedStops
        XCTAssertEqual(stops, 0)
    }

    func testUnownedTaskCannotPowerOffTheSharedMachine() async throws {
        let (controller, service) = await fixture()
        await controller.bootDirectly(environmentID: "power-A")
        do {
            _ = try await service.perform(.shutdown, environmentID: "remote-unowned", ownerRunID: UUID(),
                allowingActiveEnvironmentIDs: ["power-A"], allowingActiveRunIDs: [], cancellation: CancellationToken())
            XCTFail("Power operations require the caller's native resolved Linux ownership")
        } catch LinuxGuestError.notOwned(environmentID: _) { }
        let stops = await controller.sharedStops
        XCTAssertEqual(stops, 0)
    }

    func testFailedPhysicalStopIsNotReportedAsSuccess() async throws {
        let (controller, service) = await fixture()
        await controller.bootDirectly(environmentID: "power-A")
        await controller.makeStopsIneffective()
        let output = try await AnyAgentTool(LinuxSharedPowerTool(service: service))
            .run(Data(#"{"action":"shutdown"}"#.utf8), ToolContext(runID: UUID(),
                cancellation: CancellationToken(), environmentID: "power-A"))
        XCTAssertNotEqual(output.exitStatus, 0)
        XCTAssertTrue(output.summary.contains("powerFailed"))
        let active = await controller.isActive("power-A")
        XCTAssertTrue(active)
    }
}

// MARK: - cold-start image consent gate

/// One scripted answer for every cold-start consent request. The decision and
/// the shared-machine phase are mutable so one test can script "continue",
/// "upgrade" and "another project already booted the machine".
private final class StartupImageGateLedger: @unchecked Sendable {
    private let lock = NSLock()
    private var contexts: [LinuxGuestStartupImageContext] = []
    private var sessions = 0
    private var phase: LinuxSharedMachinePhase = .poweredOff
    private var decision: LinuxGuestStartupImageDecision = .useInstalled

    func record(_ context: LinuxGuestStartupImageContext) -> LinuxGuestStartupImageDecision {
        lock.lock(); defer { lock.unlock() }
        contexts.append(context)
        return decision
    }
    func setDecision(_ value: LinuxGuestStartupImageDecision) {
        lock.lock(); decision = value; lock.unlock()
    }
    func setPhase(_ value: LinuxSharedMachinePhase) {
        lock.lock(); phase = value; lock.unlock()
    }
    var requested: [LinuxGuestStartupImageContext] { lock.withLock { contexts } }
    func recordSession() { lock.lock(); sessions += 1; lock.unlock() }
    var sessionCount: Int { lock.withLock { sessions } }
    var sharedPhase: LinuxSharedMachinePhase { lock.withLock { phase } }
}

/// A resident shared-machine factory. It performs the real runner handshake so
/// the registry's start path completes, and records exactly one boot per
/// session creation.
private struct StartupImageGateFactory: LinuxGuestSessionCreating {
    let ledger: StartupImageGateLedger

    var usesResidentMachine: Bool { true }
    func sharedMachinePhase() async -> LinuxSharedMachinePhase? { ledger.sharedPhase }

    func makeSession(
        descriptor: LinuxGuestEnvironmentDescriptor,
        image: LinuxGuestImage,
        limits: LinuxGuestLimits
    ) throws -> LinuxGuestSessionHandle {
        ledger.recordSession()
        let console = TestLinuxGuestConsole { token in
            token.hasPrefix("hello-") ? caps(token) : reply(token, stdout: "ok", stderr: "", exit: 0)
        }
        let running = FakeSessionState()
        return LinuxGuestSessionHandle(
            transport: console,
            start: { await running.didStart() },
            stop: { await running.didStop() },
            close: { await running.didStop() },
            isRunning: { await running.running },
            addForward: { _ in },
            removeForward: { _ in }
        )
    }
}

final class LinuxGuestStartupImageGateTests: XCTestCase {
    private let environmentID = "env-gate"
    private let oldImageID = "floe-debian13-arm64-basic-resident-20261105-v2"
    private let currentImageID = LinuxGuestImageDistributionCatalog.defaultImageID

    private struct Fixture {
        let registry: LinuxGuestRegistry
        let service: LinuxGuestCommandService
        let ledger: StartupImageGateLedger
    }

    private func fixture(imageID: String,
                         environmentIDs: [String] = ["env-gate"]) -> Fixture {
        let ledger = StartupImageGateLedger()
        var descriptors: [String: LinuxGuestEnvironmentDescriptor] = [:]
        for id in environmentIDs {
            descriptors[id] = LinuxGuestEnvironmentDescriptor(id: id, ownerID: "owner", imageID: imageID)
        }
        let registry = LinuxGuestRegistry(
            environments: FakeEnvironmentProvider(descriptors: descriptors),
            images: FakeImageResolver(images: [imageID: makeImage()]),
            limits: .standard,
            factory: StartupImageGateFactory(ledger: ledger),
            startupImageDecision: { context in ledger.record(context) }
        )
        return Fixture(registry: registry,
                       service: LinuxGuestCommandService(registry: registry),
                       ledger: ledger)
    }

    /// The decision input is the disk's own provenance id and the pinned
    /// catalog default — nothing is derived from the id's spelling.
    func testKnownOlderImageAsksExactlyOnceAndStartsWithCurrentVersion() async throws {
        let fixture = fixture(imageID: oldImageID)
        fixture.ledger.setDecision(.useInstalled)
        let started = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        XCTAssertTrue(started)
        XCTAssertEqual(fixture.ledger.requested, [
            LinuxGuestStartupImageContext(
                environmentID: environmentID,
                installedImageID: oldImageID,
                currentImageID: currentImageID
            )
        ])
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    func testLaunchPrestartUsesInstalledImageAndManualStartReusesIt() async throws {
        let fixture = fixture(imageID: oldImageID)
        fixture.ledger.setDecision(.upgrade)
        let prestarted = try await fixture.service.prestartInstalledGuest(environmentID: environmentID)
        let manual = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        XCTAssertTrue(prestarted)
        XCTAssertTrue(manual)
        XCTAssertTrue(fixture.ledger.requested.isEmpty)
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    func testLaunchPrestartAndManualStartShareAnInFlightBoot() async throws {
        let fixture = fixture(imageID: currentImageID)
        async let prestart = fixture.service.prestartInstalledGuest(environmentID: environmentID)
        async let manual = fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        let (prestarted, started) = try await (prestart, manual)
        XCTAssertTrue(prestarted)
        XCTAssertTrue(started)
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    /// Choosing the upgrade refuses THIS start before any lease/admission; the
    /// app performs the preserving rebuild outside it. No VM is created.
    func testUpgradeChoiceRefusesBeforeBootAndLeavesARetryableState() async throws {
        let fixture = fixture(imageID: oldImageID)
        fixture.ledger.setDecision(.upgrade)
        do {
            _ = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
            XCTFail("the old guest must not boot after an upgrade choice")
        } catch let pending as LinuxGuestImageUpgradePending {
            XCTAssertEqual(pending.environmentID, environmentID)
            XCTAssertEqual(pending.installedImageID, oldImageID)
            XCTAssertEqual(pending.currentImageID, currentImageID)
        }
        XCTAssertEqual(fixture.ledger.sessionCount, 0)
        let running = await fixture.registry.status(environmentID: environmentID).running
        XCTAssertFalse(running)

        // The refusal is not sticky: after the rebuild the next start reuses
        // the now-current disk (scripted as "continue") without a deadlock.
        fixture.ledger.setDecision(.useInstalled)
        let started = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        XCTAssertTrue(started)
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    /// Fresh installs/current disks never ask. The scripted answer is
    /// `upgrade` on purpose: a prompt for a current image would refuse here.
    func testFreshCurrentImageNeverPrompts() async throws {
        let fixture = fixture(imageID: currentImageID)
        fixture.ledger.setDecision(.upgrade)
        let started = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        XCTAssertTrue(started)
        XCTAssertTrue(fixture.ledger.requested.isEmpty)
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    /// An id outside the pinned catalog is NOT a known older environment: no
    /// name/version guessing, no prompt, and the ordinary start path decides.
    func testUnknownImageIDNeverPrompts() async throws {
        let fixture = fixture(imageID: "unknown-legacy-image")
        fixture.ledger.setDecision(.upgrade)
        let started = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        XCTAssertTrue(started)
        XCTAssertTrue(fixture.ledger.requested.isEmpty)
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    /// Reusing the already-active guest neither asks again nor interrupts it.
    func testRunningGuestIsReusedWithoutPrompt() async throws {
        let fixture = fixture(imageID: oldImageID)
        fixture.ledger.setDecision(.useInstalled)
        _ = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        XCTAssertEqual(fixture.ledger.requested.count, 1)

        fixture.ledger.setDecision(.upgrade)
        let reused = try await fixture.service.startGuest(environmentID: environmentID, taskID: nil)
        XCTAssertTrue(reused)
        XCTAssertEqual(fixture.ledger.requested.count, 1)
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    /// Another project's cold start on an already-running shared machine boots
    /// its own project session without a prompt: its running work stays up.
    func testActiveSharedMachineSkipsPromptForAnotherEnvironment() async throws {
        let fixture = fixture(imageID: oldImageID, environmentIDs: ["env-gate", "env-other"])
        fixture.ledger.setPhase(.running)
        fixture.ledger.setDecision(.upgrade)
        let started = try await fixture.service.startGuest(environmentID: "env-other", taskID: nil)
        XCTAssertTrue(started)
        XCTAssertTrue(fixture.ledger.requested.isEmpty)
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
    }

    /// Concurrent cold starts share the registry's start and boot ONE guest;
    /// both waiters resolve, so no start is left hanging.
    func testConcurrentColdStartsBootExactlyOnce() async throws {
        let fixture = fixture(imageID: oldImageID)
        fixture.ledger.setDecision(.useInstalled)
        // Detached from self (XCTestCase is not Sendable): only the service
        // and the id cross into the two concurrent starts.
        let service = fixture.service
        let id = environmentID
        let first = Task { try await service.startGuest(environmentID: id, taskID: "task-a") }
        let second = Task { try await service.startGuest(environmentID: id, taskID: "task-b") }
        let results = [try await first.value, try await second.value]
        XCTAssertEqual(results, [true, true])
        XCTAssertEqual(fixture.ledger.sessionCount, 1)
        XCTAssertLessThanOrEqual(fixture.ledger.requested.count, 2)
    }

    /// A v1-origin disk adopted by v2, whose exact v2 component is currently
    /// absent, is a KNOWN old image: ask before re-downloading v2.
    func testKnownOldRepairPendingImageAsksBeforeRepair() async throws {
        let ledger = StartupImageGateLedger()
        let descriptor = LinuxGuestEnvironmentDescriptor(
            id: environmentID, ownerID: "owner", imageID: oldImageID,
            imageResolutionFailure: "A verified runtime component for this environment is unavailable. Download it again."
        )
        let registry = LinuxGuestRegistry(
            environments: FakeEnvironmentProvider(descriptors: [environmentID: descriptor]),
            images: FakeImageResolver(images: [oldImageID: makeImage()]),
            limits: .standard,
            factory: StartupImageGateFactory(ledger: ledger),
            startupImageDecision: { context in ledger.record(context) }
        )
        ledger.setDecision(.upgrade)
        let service = LinuxGuestCommandService(registry: registry)
        do {
            _ = try await service.startGuest(environmentID: environmentID, taskID: nil)
            XCTFail("a repair-pending old disk must not start after an upgrade choice")
        } catch let pending as LinuxGuestImageUpgradePending {
            XCTAssertEqual(pending.installedImageID, oldImageID)
        }
        XCTAssertEqual(ledger.requested.map(\.installedImageID), [oldImageID])
        XCTAssertEqual(ledger.sessionCount, 0)
    }

    /// "Keep the current version" on that same disk keeps the existing exact
    /// v2 repair/download route (imageNotQualified), not a silent boot.
    func testKnownOldRepairPendingKeepsExistingRepairRoute() async throws {
        let ledger = StartupImageGateLedger()
        let descriptor = LinuxGuestEnvironmentDescriptor(
            id: environmentID, ownerID: "owner", imageID: oldImageID,
            imageResolutionFailure: "A verified runtime component for this environment is unavailable. Download it again."
        )
        let registry = LinuxGuestRegistry(
            environments: FakeEnvironmentProvider(descriptors: [environmentID: descriptor]),
            images: FakeImageResolver(images: [oldImageID: makeImage()]),
            limits: .standard,
            factory: StartupImageGateFactory(ledger: ledger),
            startupImageDecision: { context in ledger.record(context) }
        )
        ledger.setDecision(.useInstalled)
        let service = LinuxGuestCommandService(registry: registry)
        do {
            _ = try await service.startGuest(environmentID: environmentID, taskID: nil)
            XCTFail("a repair-pending disk cannot boot before its component is repaired")
        } catch LinuxGuestError.imageNotQualified(environmentID: let id, reason: _) {
            XCTAssertEqual(id, environmentID)
        }
        XCTAssertEqual(ledger.requested.count, 1)
        XCTAssertEqual(ledger.sessionCount, 0)
    }

    /// Unknown provenance (no trusted repair target) is never treated as a
    /// known old environment: no prompt, the existing repair route decides.
    func testUnknownProvenanceRepairPendingNeverPrompts() async throws {
        let ledger = StartupImageGateLedger()
        let descriptor = LinuxGuestEnvironmentDescriptor(
            id: environmentID, ownerID: "owner", imageID: "",
            imageResolutionFailure: "The current runtime's origin could not be confirmed. Existing data was retained."
        )
        let registry = LinuxGuestRegistry(
            environments: FakeEnvironmentProvider(descriptors: [environmentID: descriptor]),
            images: FakeImageResolver(images: [:]),
            limits: .standard,
            factory: StartupImageGateFactory(ledger: ledger),
            startupImageDecision: { context in ledger.record(context) }
        )
        ledger.setDecision(.upgrade)
        let service = LinuxGuestCommandService(registry: registry)
        do {
            _ = try await service.startGuest(environmentID: environmentID, taskID: nil)
            XCTFail("unknown provenance cannot boot")
        } catch LinuxGuestError.imageNotQualified(environmentID: _, reason: _) {
        }
        XCTAssertTrue(ledger.requested.isEmpty)
        XCTAssertEqual(ledger.sessionCount, 0)
    }

    /// The real model-facing lifecycle caller (`environment.startLinux`) sees
    /// the upgrade refusal as an honest error, not a fabricated running guest.
    func testLifecycleManagerSurfacesUpgradeChoice() async throws {
        let fixture = fixture(imageID: oldImageID)
        fixture.ledger.setDecision(.upgrade)
        let manager = LinuxGuestLifecycleManager(controller: fixture.service)
        do {
            _ = try await manager.start(environmentID: environmentID)
            XCTFail("an upgrade choice must not report a started guest")
        } catch is LinuxGuestImageUpgradePending {
        }
        XCTAssertEqual(fixture.ledger.sessionCount, 0)
    }

    /// The lazy activator used by shell/package paths surfaces the same
    /// refusal and never starts the old guest.
    func testActivatorSurfacesUpgradeChoice() async throws {
        let fixture = fixture(imageID: oldImageID)
        fixture.ledger.setDecision(.upgrade)
        do {
            try await LinuxGuestActivator.ensureRunning(
                environmentID: environmentID,
                guests: fixture.service,
                controller: fixture.service
            )
            XCTFail("the activator must not start the old guest after an upgrade choice")
        } catch is LinuxGuestImageUpgradePending {
        }
        XCTAssertEqual(fixture.ledger.sessionCount, 0)
    }
}
