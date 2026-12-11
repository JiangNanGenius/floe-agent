// FloeApp — Platform services and shell commands for containers, apt/dpkg,
// media and Node. The app configures the engines once at startup; the shell
// command registry dispatches to them afterwards.

import Foundation
import Combine
import FloeCore
import FloeEnvironments
import FloeExecution
import FloeMedia
import FloePackages
import FloeTools
#if canImport(AVFoundation)
import AVFoundation
#endif
#if canImport(UIKit)
import UIKit
#endif

struct LinuxImageRetirementResult: Sendable {
    var removed = 0
    var incomplete = false
    var hostAvailableBefore: Int64?
    var hostAvailableAfter: Int64?
    mutating func include(_ result: RuntimeV2FactoryImageRetirementReport) {
        removed += result.retiredImages.count
        if result.retiredImages.isEmpty, result.deletedFiles > 0 || result.releasedBlobs > 0 {
            removed += 1
        }
        incomplete = incomplete || !result.failures.isEmpty || result.trigger == .deferred || result.cancelled
    }
}

/// One foreground consent for a cold start whose verified resident disk is a
/// KNOWN older trusted catalog image. Concurrent cold starts JOIN one dialog
/// and receive the same answer, so a second loader never stacks and no start
/// blocks another. A cancelled waiter, the last waiter leaving, a dismissal or
/// the app leaving the foreground resolves `.useInstalled`: never an
/// unconsented upgrade, never a dangling wait, never an orphaned alert.
///
/// Presented with a UIKit alert from the topmost controller of the active
/// scene's key window, so a start from inside an existing SwiftUI sheet or a
/// second scene is still clickable instead of being hidden behind that sheet.
@MainActor
final class LinuxImageUpgradeConsentCenter: ObservableObject {
    static let shared = LinuxImageUpgradeConsentCenter()

    @Published private(set) var pending: LinuxGuestStartupImageContext?
    private var waiters: [UUID: CheckedContinuation<LinuxGuestStartupImageDecision, Never>] = [:]
    private var alert: AnyObject?

    init() {
        #if canImport(UIKit)
        // A backgrounded app cannot answer a foreground prompt: resolve the
        // safe non-destructive choice instead of holding a waiting start.
        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard UIApplication.shared.applicationState == .background else { return }
                self?.resolve(.useInstalled)
            }
        }
        #endif
    }

    var promptTitle: String {
        IDELanguageRunText.t("升级 Linux 环境？", "Upgrade Linux environment?")
    }

    var promptMessage: String {
        String(localized: "app.bilingual.954a70b10c3e1c63")
    }

    var upgradeTitle: String {
        IDELanguageRunText.t("升级 Linux 环境", "Upgrade Linux environment")
    }

    var keepTitle: String {
        IDELanguageRunText.t("本次继续使用当前版本", "Use current version for this start")
    }

    /// Suspends until the one visible decision settles. Joining callers share
    /// it; a cancelled caller leaves without cancelling the visible answer.
    func request(_ context: LinuxGuestStartupImageContext) async -> LinuxGuestStartupImageDecision {
        guard !Task.isCancelled else { return .useInstalled }
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: .useInstalled)
                    return
                }
                waiters[waiterID] = continuation
                if pending == nil {
                    pending = context
                    presentPrompt()
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancelWaiter(waiterID) }
        }
    }

    /// Settles every waiter once. Idempotent: a late dismissal after the
    /// button action cannot resume the same continuation twice.
    func resolve(_ decision: LinuxGuestStartupImageDecision) {
        let all = waiters
        waiters.removeAll()
        pending = nil
        dismissPrompt()
        for continuation in all.values { continuation.resume(returning: decision) }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let continuation = waiters.removeValue(forKey: id) else { return }
        continuation.resume(returning: .useInstalled)
        if waiters.isEmpty {
            pending = nil
            dismissPrompt()
        }
    }

    private func presentPrompt() {
        #if canImport(UIKit)
        guard let presenter = Self.topmostPresenter() else {
            // No foreground window can host the alert: keep the installed
            // version rather than holding the start or upgrading unseen.
            resolve(.useInstalled)
            return
        }
        let controller = UIAlertController(
            title: promptTitle, message: promptMessage, preferredStyle: .alert
        )
        controller.addAction(UIAlertAction(title: upgradeTitle, style: .default) { [weak self] _ in
            Task { @MainActor in self?.resolve(.upgrade) }
        })
        controller.addAction(UIAlertAction(title: keepTitle, style: .cancel) { [weak self] _ in
            Task { @MainActor in self?.resolve(.useInstalled) }
        })
        alert = controller
        presenter.present(controller, animated: true)
        #endif
    }

    private func dismissPrompt() {
        #if canImport(UIKit)
        guard let controller = alert as? UIAlertController else { return }
        alert = nil
        if controller.presentingViewController != nil {
            controller.dismiss(animated: true)
        }
        #endif
    }

    #if canImport(UIKit)
    private static func topmostPresenter() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first(where: { $0.activationState == .foregroundActive })
            ?? scenes.first(where: { $0.activationState == .foregroundInactive })
        guard let window = scene?.windows.first(where: \.isKeyWindow) ?? scene?.windows.first,
              let root = window.rootViewController else { return nil }
        var presenter: UIViewController = root
        while let presented = presenter.presentedViewController {
            // Another alert owns the visible slot; presenting over it can fail
            // silently, so report no presenter and keep the installed version.
            if presented is UIAlertController { return nil }
            presenter = presented
        }
        return presenter
    }
    #endif
}

final class FloePlatformServices: @unchecked Sendable {
    static let shared = FloePlatformServices()
    // Bump only when bundled runtime ABI/layer compatibility changes, never for an App build.
    static let environmentBaseRevision = "linux-arm64-debian13-resident-v1"

    private let lock = NSLock()
    private var registry: EnvironmentRegistry?
    private var lifecycle: ContainerLifecycle?
    private var executionCoordinator: EnvironmentExecutionCoordinator?
    private var cas: ContainerCAS?
    private var promote: ContainerPromote?
    private var envCommand: FloeEnvCommand?
    private var aptEngine: AptEngine?
    private var contextProvider: (@Sendable () async -> PackagesCLI.Context?)?
    /// Injected Linux guest command runner (ARM64 backend, supplied by the
    /// app integration). Nil until a Linux environment backend exists; the
    /// apt/dpkg shell commands then answer honestly that a Linux environment
    /// is required instead of pretending to manage packages on iOS.
    private var linuxCommandService: (any LinuxCommandRunning)?
    /// Verified Linux guest image storage (import/remove/status). App assembly
    /// publishes it when the durable root resolved at launch; a transient
    /// assembly-time root failure is recovered through `ensureLinuxImageService`
    /// and published only after the guest resolver is fully reconnected.
    private let linuxImageBox = BoundedRecoverableBox<LinuxGuestImageInstallationService>()
    /// One bounded launch/upgrade pass owned by the service, never a View.
    private var imageResidueCleanupRequested = false
    private var imageResidueCleanupDidRun = false
    private var imageResidueCleanupTask: Task<Void, Never>?
    private var imageResidueCleanupReport: LinuxGuestUpgradeResidueReport?
    private var legacyImageRetirementTask: Task<LinuxImageRetirementResult, Never>?
    /// One service-owned preserving upgrade started from the cold-start
    /// consent prompt. It outlives the waiting start (which unwinds) and never
    /// duplicates the shared rebuild job.
    private var linuxRuntimeUpgradeTask: Task<Void, Never>?
    /// Runtime v2 verified-image truth, injected by the Linux backend
    /// assembly. Once the v2 migration moves the legacy image directory into
    /// its rollback point, the legacy-only status below would wrongly report
    /// "not installed" and offer a re-download; the v2 store is the truth.
    private var linuxImageRuntimeV2: LinuxGuestRuntimeV2ImageStatus?
    /// Service-owned snapshot of the composed image status. Settings, the
    /// terminal and first-use preparation all read the same status; this
    /// cache (invalidated by every mutation and by reconnect) keeps repeated
    /// view creation from repeating the real-file read, and only a fully
    /// successful read is ever cached.
    private let linuxImageStatusCache = LinuxImageStatusSnapshotCache<LinuxGuestImageInstallationService.ImageStatus>()
    /// How long a completed image-status snapshot may be reused before a read
    /// re-derives it. Bounded so externally changed bytes are noticed quickly.
    static let linuxImageStatusCacheMaxAge: TimeInterval = 3
    /// Dynamic, reconnect-safe resolver for the base image a pinned
    /// environment boots with (C5 templates). Owned here so the environment
    /// provider built at launch and the recoverable reconnect path share one
    /// read point: reconnect updates the source instead of leaving a stale
    /// closure inside the provider. nil/absent means preparation uses the
    /// shared default image.
    let linuxPinnedImageSource = PinnedImageSource()
    let linuxResidentImageSource = ResidentImageSource()
    /// Late-injection, single-slot notification seam installed once by the
    /// production `AppEnvironment` after full initialization. It receives the
    /// environment id only after the runtime owner confirms a Linux guest has
    /// actually ended (the guest is no longer running) from a direct stop, a
    /// delete, a backend switch away from `linuxVM` or a confirmed transient
    /// release. A quarantined survivor (the engine refused to stop the VM) is
    /// never reported here. Nil (previews, tests, early launch) makes every
    /// report an honest no-op; there is no polling and no second observer
    /// architecture.
    private var linuxRuntimeEndedHandler: (@Sendable (String) async -> Void)?
    /// Verified boot-pair update service owned by the Linux backend
    /// assembly (Bundle-staged `bundled-boot-pair` resource). Exposed here
    /// so settings/tools can drive explicit adopt/rollback without the
    /// assembly returning extra values.
    private var linuxBootAssetUpdater: LinuxGuestBootAssetUpdateService?
    /// Official software-template distribution/registration service (C5).
    /// Nil until the Linux backend assembly injects it; the Templates UI then
    /// reports the dependency honestly instead of offering a download.
    private var linuxOfficialTemplates: RuntimeV2OfficialTemplateService?
    /// Runtime v2 hooks for pinning a NEW environment before its first boot.
    private var linuxOfficialTemplateRuntime: LinuxOfficialTemplateRuntime?
    private var mediaRenderer: Any?
    private var baseSliceURL: URL?
    private var management: EnvironmentManagementService?
    private var languageManagement: EnvironmentLanguagePackageService?
    private var linuxImageMirrorPolicyProvider: LinuxGuestImageHTTPDownloader.MirrorPolicy?

    // Receives the App's existing authenticated policy owner, never a new
    // cache/discovery root. Installing this closure does not perform I/O.
    func setLinuxImageMirrorPolicyProvider(_ provider: @escaping LinuxGuestImageHTTPDownloader.MirrorPolicy) {
        lock.withLock { linuxImageMirrorPolicyProvider = provider }
    }

    func linuxImageMirrorPolicy(waitForRefresh: Bool) async -> LinuxGuestImageMirrorPolicy {
        let provider = lock.withLock { linuxImageMirrorPolicyProvider }
        return await provider?(waitForRefresh) ?? .unavailable
    }

    private var configured = false

    func configure(
        registry: EnvironmentRegistry,
        lifecycle: ContainerLifecycle,
        cas: ContainerCAS,
        promote: ContainerPromote,
        aptEngine: AptEngine,
        contextProvider: @escaping @Sendable () async -> PackagesCLI.Context?,
        baseSliceURL: URL?,
        languageManagement: EnvironmentLanguagePackageService,
        executionCoordinator: EnvironmentExecutionCoordinator? = nil
    ) {
        lock.lock()
        self.languageManagement = languageManagement
        self.registry = registry
        self.lifecycle = lifecycle
        self.executionCoordinator = executionCoordinator
        self.cas = cas
        self.promote = promote
        self.aptEngine = aptEngine
        self.contextProvider = contextProvider
        self.baseSliceURL = baseSliceURL
        self.envCommand = FloeEnvCommand(
            registry: registry,
            lifecycle: lifecycle,
            promote: promote,
            bundledBaseURL: baseSliceURL
        )
        self.management = EnvironmentManagementService(registry: registry, lifecycle: lifecycle, engine: aptEngine, baseSliceURL: baseSliceURL)
        self.configured = true
        lock.unlock()
    }

    struct EnvironmentReport: Identifiable, Sendable {
        var id: String { record.id }
        let record: ContainerRecord
        let packages: [InstalledPackage]
        let bytes: Int64
        var issue: String? = nil
    }

    func prepareWorkspaceEnvironment(root: URL) async throws {
        guard let registry = lock.withLock({ registry }) else { return }
        let canonical = root.resolvingSymlinksInPath().standardizedFileURL
        let owner = FloeDigest.sha256Hex(Data(canonical.path.utf8))
        let created = try await registry.ensureProjectContainer(workspaceID: owner, workspaceRootPath: canonical.path)
        // A new/adopted project environment changes real on-disk data.
        StorageMutationHooks.invalidate(.environmentChanged)
        _ = created
    }

    func environmentReports() async throws -> [EnvironmentReport] {
        guard let registry = lock.withLock({ registry }) else {
            throw FloeError.invalidConfiguration("Environment service is unavailable")
        }
        try await registry.prepare()
        var reports: [EnvironmentReport] = []
        for record in await registry.all() {
            guard let root = await registry.layerURL(for: record.id) else { continue }
            do {
                let report = try await Task.detached(priority: .utility) {
                    guard let manifest = try LayerManifest.loadChecked(from: root) else {
                        throw FloeError.validationFailed(FloeL10n.l("execution.floe_platform_services.the_environment_manifest_is_missing_data"))
                    }
                    var bytes: Int64 = 0
                    if let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]) {
                        while let file = files.nextObject() as? URL {
                            try Task.checkCancellation()
                            let values = try file.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey])
                            if values.isRegularFile == true && values.isSymbolicLink != true {
                                let (sum, overflow) = bytes.addingReportingOverflow(Int64(values.fileSize ?? 0))
                                guard !overflow else { throw FloeError.validationFailed("Environment size overflow") }
                                bytes = sum
                            }
                        }
                    }
                    return EnvironmentReport(record: record, packages: manifest.packages, bytes: bytes)
                }.value
                reports.append(report)
            } catch is CancellationError { throw CancellationError() }
            catch { reports.append(EnvironmentReport(record: record, packages: [], bytes: record.bytes, issue: String(describing: error))) }
        }
        return reports
    }

    typealias PackageReport = EnvironmentManagementService.PackageReport
    typealias PackageAction = EnvironmentManagementService.PackageAction

    /// One installed package read straight from an environment layer manifest.
    struct LayerPackageSummary: Sendable {
        let environmentID: String
        let layerKind: LayerKind
        let name: String
        let version: String
    }

    /// Reads only the layer manifests (no file-size walk) for the
    /// execution-runtime inventory. A missing or malformed manifest is skipped
    /// instead of guessed; environment reports show the recovery state.
    func installedLayerPackages() async -> [LayerPackageSummary] {
        guard let registry = lock.withLock({ registry }) else { return [] }
        var result: [LayerPackageSummary] = []
        for record in await registry.all() {
            guard let root = await registry.layerURL(for: record.id),
                  let manifest = try? LayerManifest.loadChecked(from: root) else { continue }
            for package in manifest.packages {
                result.append(LayerPackageSummary(
                    environmentID: record.id,
                    layerKind: package.layer,
                    name: package.name,
                    version: package.version
                ))
            }
        }
        return result
    }
    private func managementService() throws -> EnvironmentManagementService {
        guard let service = lock.withLock({ management }) else { throw FloeError.invalidConfiguration("Environment service unavailable") }
        return service
    }
    func languagePackageService() throws -> EnvironmentLanguagePackageService {
        guard let service = lock.withLock({ languageManagement }) else {
            throw FloeError.invalidConfiguration(FloeL10n.l("execution.floe_platform_services.language_dependency_management_is_not_ready"))
        }
        return service
    }
    func packageReport(id: String) async throws -> PackageReport { try await managementService().packageReport(id: id) }
    func managePackage(id: String, action: PackageAction) async throws -> String { try await managementService().managePackage(id: id, action: action) }
    func stopEnvironment(id: String) async throws {
        // Stop the guest before the layer goes cold: its console may still be
        // executing with the writable layer attached.
        if let guests = currentLinuxCommandService() as? any LinuxGuestControlling {
            await guests.stopGuest(environmentID: id)
            await LinuxPortForwardCenter.shared.guestStopped(environmentID: id)
            // The runtime owner's own post-stop status decides: a virtual
            // machine the engine could not destroy stays running and must not
            // have its background-location authority or surface records
            // invalidated as if it had ended.
            await reportLinuxRuntimeEndedIfStopped(guests, environmentID: id)
        }
        try await managementService().stopEnvironment(id: id)
    }
    /// Resuming a Linux environment starts its guest. If the guest cannot
    /// start (for example no qualified image exists yet), the environment goes
    /// back to stopped and the honest reason is thrown, so the record never
    /// claims an active Linux environment without a guest behind it.
    func resumeEnvironment(id: String) async throws {
        try await managementService().resumeEnvironment(id: id)
        guard currentLinuxCommandService() is any LinuxGuestControlling else { return }
        do {
            _ = try await startLinuxGuest(id: id, taskID: nil)
        } catch {
            try? await managementService().stopEnvironment(id: id)
            throw error
        }
    }
    func deleteEnvironment(id: String) async throws {
        // Ownership is read while the record still exists; after a successful
        // delete only the runtime's own session table can answer.
        let wasLinuxOwned = await linuxEnvironmentOwned(id: id)
        try await managementService().deleteEnvironment(id: id)
        // A deleted environment has no future VM to restore: forget its rules.
        await LinuxPortForwardCenter.shared.forget(environmentID: id)
        // The container's files are gone: the cached snapshot is stale.
        StorageMutationHooks.invalidate(.environmentChanged)
        // A deleted Linux environment ends its background-location authority
        // and surface cache. The runtime owner's post-delete status still
        // decides: a stop-quarantined VM the engine reports running is not
        // claimed dead, so a live guest can never be marked stopped.
        if wasLinuxOwned, let guests = currentLinuxCommandService() as? any LinuxGuestControlling {
            await reportLinuxRuntimeEndedIfStopped(guests, environmentID: id)
        }
    }
    func saveEnvironmentTemplate(id: String, name: String) async throws { try await managementService().saveEnvironmentTemplate(id: id, name: name) }

    var isConfigured: Bool {
        lock.lock(); defer { lock.unlock() }
        return configured
    }

    /// Late-injection seam for the Linux guest command runner. The Linux runtime
    /// app integration sets this once its backend can own Linux environments;
    /// shell command handlers read it per invocation, so registration order
    /// does not matter.
    func setLinuxCommandService(_ service: (any LinuxCommandRunning)?) {
        lock.withLock { linuxCommandService = service }
    }

    /// Current Linux runner, read under the lock on every invocation.
    private func currentLinuxCommandService() -> (any LinuxCommandRunning)? {
        lock.withLock { linuxCommandService }
    }

    /// The local-service supervisor inside the injected Linux runner, when the
    /// backend supports guest services. `exec.localService` routes through
    /// this for Linux environments so Node/Python services run in the guest.
    func linuxLocalServiceController() -> (any LinuxGuestLocalServiceControlling)? {
        lock.withLock { linuxCommandService as? any LinuxGuestLocalServiceControlling }
    }

    /// The Linux guest controller (start/stop/status/forward) when this build
    /// has a Linux backend. Build 222 port-forward restoration and the
    /// background surface read/observe it instead of touching the concrete
    /// runtime implementation type.
    func linuxGuestController() -> (any LinuxGuestControlling)? {
        lock.withLock { linuxCommandService as? any LinuxGuestControlling }
    }

    /// A command runner for bounded guest reads (the background surface's
    /// active-command probe). The same injected service the tools use.
    func linuxCommandRunner() -> (any LinuxCommandRunning)? {
        lock.withLock { linuxCommandService }
    }

    /// Injected verified image storage (same artifact root as the resolver).
    /// A nil offer is ignored; a service already present always wins.
    func setLinuxImageService(_ service: LinuxGuestImageInstallationService?) {
        linuxImageBox.publish(service)
        launchRequestedImageResidueCleanup()
    }

    /// Called once by durable bootstrap. No download, runtime stop, VM open,
    /// scan of recovery disks, host shell, model invocation, or UI lifetime.
    func startAutomaticLinuxImageResidueCleanup() {
        lock.withLock { imageResidueCleanupRequested = true }
        launchRequestedImageResidueCleanup()
    }

    func cancelAutomaticLinuxImageResidueCleanup() {
        lock.withLock {
            imageResidueCleanupTask?.cancel()
            legacyImageRetirementTask?.cancel()
        }
    }

    func cancelLegacyImageRetirement() {
        lock.withLock { legacyImageRetirementTask?.cancel() }
    }

    func automaticLinuxImageResidueCleanupReport() -> LinuxGuestUpgradeResidueReport? {
        lock.withLock { imageResidueCleanupReport }
    }

    private func launchRequestedImageResidueCleanup() {
        guard let service = linuxImageBox.value else { return }
        lock.withLock {
            guard imageResidueCleanupRequested, !imageResidueCleanupDidRun else { return }
            imageResidueCleanupDidRun = true
            imageResidueCleanupTask = Task.detached(priority: .utility) { [weak self, service] in
                let report = await service.cleanupUpgradeResidue()
                guard let self else { return }
                let retirement = await self.retireObsoleteLinuxImages(cleanTransfers: false,
                    isCancelled: { Task.isCancelled })
                if report.deletedJobs > 0 || retirement.removed > 0 {
                    StorageMutationHooks.invalidate(.environmentChanged)
                }
                self.lock.withLock {
                    self.imageResidueCleanupReport = report
                    self.imageResidueCleanupTask = nil
                }
                let volumeChange = report.volumeAvailableDeltaBytes.map { String($0) } ?? "unknown"
                FloeLogger(category: .tools).info(
                    "imageUpgradeResidue deleted=\(report.deletedJobs) busy=\(report.skippedBusy) "
                    + "legacyRetained=\(report.retainedLegacyEntries) localRetained=\(report.retainedLocalRecovery) "
                    + "allocatedUnlinked=\(report.summedDeletedAllocatedBytes) volumeAvailableDelta=\(volumeChange) "
                    + "unknownRetained=\(report.retainedUnknownOwnership) failures=\(report.failedJobs) "
                    + "bounded=\(report.budgetReached) cancelled=\(report.wasCancelled)")
            }
        }
    }

    /// Only opens old metadata when its actual registry exists. It must close
    /// before the old sparse-rewrite authority audits native file descriptors.
    private static func retireLegacyLinuxImages() async -> LinuxImageRetirementResult {
        var result = LinuxImageRetirementResult()
        guard let root = RuntimeV2MaintenanceDomain.trustedLegacyRoot() else { return result }
        let layout = RuntimeV2Layout(root: root)
        guard FileManager.default.fileExists(atPath: layout.registryDatabaseURL.path) else { return result }
        guard LinuxGuestMaintenanceAssembly.currentRuntime() != nil else {
            result.incomplete = true
            return result
        }
        let store = RuntimeV2Store(layout: layout)
        // Working disks must be classified while their source image records
        // still exist. Only the discontinued architecture is discarded here.
        // An upgraded device can have more legacy environments than one
        // metadata batch. Keep advancing while that batch actually removes
        // something. A busy or unreadable item must not create a retry loop.
        let limits = RuntimeV2RecoveredDiskRetirement.Limits(maximumCandidates: 128)
        while !Task.isCancelled {
            let disks = await store.disposeEligibleObsoleteRISCVRuntime(limits: limits)
            result.removed += disks.disposedCount
            result.incomplete = !disks.isComplete
            if disks.isComplete || disks.disposedCount == 0 || !(disks.scanTruncated || disks.limitsReached) {
                break
            }
            await Task.yield()
        }
        if Task.isCancelled { result.incomplete = true }
        if !result.incomplete, !Task.isCancelled {
            result.include(await store.images.retireRetiredArchitectureFactoryImages(isCancelled: { Task.isCancelled }))
        }
        do { try await store.registry.close() } catch { result.incomplete = true }
        return result
    }

    private func sharedLegacyImageRetirement(isCancelled: @Sendable () -> Bool) async -> LinuxImageRetirementResult {
        let job: Task<LinuxImageRetirementResult, Never>? = lock.withLock {
            guard !isCancelled() else { return nil }
            if let existing = legacyImageRetirementTask { return existing }
            let task = Task.detached(priority: .utility) { [weak self] in
                let result = await Self.retireLegacyLinuxImages()
                self?.lock.withLock { self?.legacyImageRetirementTask = nil }
                return result
            }
            legacyImageRetirementTask = task
            return task
        }
        guard let job else { return LinuxImageRetirementResult() }
        return await job.value
    }

    func retireObsoleteLinuxImages(cleanTransfers: Bool = true,
                                   isCancelled: @escaping @Sendable () -> Bool) async -> LinuxImageRetirementResult {
        var result = LinuxImageRetirementResult()
        guard !isCancelled() else { return result }
        func availableBytes() -> Int64? {
            guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first,
                  let values = try? support.resourceValues(forKeys: [.volumeAvailableCapacityKey]),
                  let capacity = values.volumeAvailableCapacity else { return nil }
            return Int64(capacity)
        }
        result.hostAvailableBefore = availableBytes()
        if cleanTransfers, let images = linuxImageBox.value {
            let transfers = await images.cleanupUpgradeResidue(isCancelled: isCancelled)
            result.removed += transfers.deletedJobs
            result.incomplete = transfers.failedJobs > 0 || transfers.budgetReached || transfers.wasCancelled
        }
        if !isCancelled() {
            let legacy = await sharedLegacyImageRetirement(isCancelled: isCancelled)
            result.removed += legacy.removed
            result.incomplete = result.incomplete || legacy.incomplete
        }
        if !isCancelled(), let status = linuxImageRuntimeV2Snapshot(), let retire = status.retireFactoryImages,
           FileManager.default.fileExists(atPath: status.expandedImagesRoot.path) {
            // Only the actual resident disk can authorize replacing its boot source.
            let current = try? await linuxResidentImageSource.imageID(requireExistingDisk: true)
            if !isCancelled() { result.include(await retire(current, isCancelled)) }
        }
        result.hostAvailableAfter = availableBytes()
        return result
    }

    /// Runtime v2 verified-image truth for install-state composition. Set by
    /// the Linux backend assembly when the Runtime v2 substrate exists.
    func setLinuxImageRuntimeV2(_ status: LinuxGuestRuntimeV2ImageStatus?) {
        lock.withLock { linuxImageRuntimeV2 = status }
        // The truth source changed (launch wiring or a recoverable reconnect):
        // previously cached composed states may describe another substrate.
        linuxImageStatusCache.bumpRevision()
    }

    /// Updates the pinned-image resolver (production wiring or nil).
    func setLinuxPinnedImageIDProbe(_ probe: (@Sendable (String) async -> String?)?) {
        linuxPinnedImageSource.set(probe)
    }

    /// Installs the single runtime-ended notification (or nil to detach).
    /// Called by the production `AppEnvironment` from its post-initialization
    /// bootstrap; the handler must be `Sendable` and must not call back into a
    /// stop path. Replacing the slot is idempotent, and reading it never
    /// happens while the lock is held across an await.
    func setLinuxRuntimeEndedHandler(_ handler: (@Sendable (String) async -> Void)?) {
        lock.withLock { linuxRuntimeEndedHandler = handler }
    }

    /// Reports one confirmed Linux runtime termination to the installed
    /// handler. This is the only fan-in: the direct service paths
    /// (stop/delete/backend switch), the explicit guest stop and the
    /// heavy-runtime arbiter's confirmation stop and confirmed transient
    /// release all call it. Callers must have already proven the guest is no
    /// longer running; a quarantined survivor must not reach this method.
    func reportLinuxRuntimeEnded(environmentID: String) async {
        let handler = lock.withLock { linuxRuntimeEndedHandler }
        await handler?(environmentID)
    }

    /// Post-stop classification shared by the direct stop entry points: the
    /// runtime owner's own status is the truth (`running` stays true for a
    /// quarantined survivor the engine could not destroy). Reports only a
    /// confirmed stop, so a failed/quarantined stop never marks a live guest
    /// dead. Returns whether the termination was reported.
    @discardableResult
    private func reportLinuxRuntimeEndedIfStopped(
        _ guests: any LinuxGuestControlling,
        environmentID: String
    ) async -> Bool {
        let status = await guests.guestStatus(environmentID: environmentID)
        guard !status.running else { return false }
        await reportLinuxRuntimeEnded(environmentID: environmentID)
        return true
    }

    func setLinuxBootAssetUpdater(_ updater: LinuxGuestBootAssetUpdateService?) {
        lock.withLock { linuxBootAssetUpdater = updater }
    }

    /// The shared boot-pair updater for explicit adopt/rollback UI/tools.
    func linuxBootAssetUpdaterService() -> LinuxGuestBootAssetUpdateService? {
        lock.withLock { linuxBootAssetUpdater }
    }

    /// Real image state for the environment UI: manifest present, digest
    /// verification failure, and whether this build may distribute it.
    ///
    /// The legacy directory is checked against its actual artifact bytes
    /// (with the verifier's success fingerprint cache). When the verified
    /// Runtime v2 migration already moved that directory aside — or when v2
    /// otherwise holds the image — the answer comes from the v2 substrate's
    /// real-file health: registry row + manifest + expanded bytes + blob
    /// availability. A migrated image never reports "not installed" merely
    /// because its legacy directory moved, and it never reports "verified"
    /// merely because a registry row exists.
    ///
    /// `force` bypasses the service-owned snapshot (explicit re-read after an
    /// action); the default path reuses a fully successful recent read so
    /// repeated view creation never repeats the underlying real-file work.
    func linuxImageStatus(id: String?, force: Bool = false) async -> LinuxGuestImageInstallationService.ImageStatus? {
        guard let id, let images = linuxImageBox.value else { return nil }
        if !force, let entry = linuxImageStatusCache.cached(
            id: id, maxAge: Self.linuxImageStatusCacheMaxAge
        ) {
            return entry.status
        }
        let ticket = linuxImageStatusCache.currentRevision
        let legacy = await images.status(id: id)
        guard !LinuxGuestImageDistributionCatalog.isRetiredImage(id: id),
              let v2 = lock.withLock({ linuxImageRuntimeV2 }),
              let check = await v2.health(id, nil),
              case .health(let health) = check else {
            linuxImageStatusCache.storeIfRevisionUnchanged(legacy, id: id, ticket: ticket)
            return legacy
        }
        let composed = Self.composedImageStatus(legacy: legacy, health: health)
        linuxImageStatusCache.storeIfRevisionUnchanged(composed, id: id, ticket: ticket)
        return composed
    }

    /// Synchronous read of the service-owned snapshot, for live capability
    /// probes that must re-derive availability without awaiting. Returns the
    /// last fully-successful status while it is fresh (same short max age as
    /// the async path); nil means "unknown — re-read asynchronously", which
    /// probes must treat as NOT proof of availability.
    func cachedLinuxImageStatus(id: String?) -> LinuxGuestImageInstallationService.ImageStatus? {
        guard let id else { return nil }
        return linuxImageStatusCache.cached(
            id: id, maxAge: Self.linuxImageStatusCacheMaxAge
        )?.status
    }

    /// Cancellation-aware variant for the component card: the card's refresh
    /// replaces its previous task, and a superseded refresh must stop a large
    /// real-file verification at its next read instead of holding the
    /// "preparing storage" spinner until the hash finishes. Throws
    /// `CancellationError` when the caller's signal fires; no verdict is
    /// cached for a cancelled read.
    func linuxImageStatus(
        id: String?,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> LinuxGuestImageInstallationService.ImageStatus? {
        guard let id else { return nil }
        return try await linuxImageStatusChecked(id: id, isCancelled: isCancelled)
    }

    /// Cancellation-aware status composition for the shared job: a long
    /// real-file verification stops when the owner's token fires, instead of
    /// finishing the hash and only then noticing the cancel.
    private func linuxImageStatusChecked(
        id: String,
        isCancelled: (@Sendable () -> Bool)?
    ) async throws -> LinuxGuestImageInstallationService.ImageStatus? {
        guard let images = linuxImageBox.value else { return nil }
        // The card's refresh is cancellable and re-created with the view, so
        // it reads the SAME service-owned snapshot: a fresh entry answers
        // immediately. A caller that has already been cancelled keeps its
        // contract (throw, publish nothing) instead of serving a snapshot.
        if let entry = linuxImageStatusCache.cached(
            id: id, maxAge: Self.linuxImageStatusCacheMaxAge
        ) {
            if isCancelled?() == true { throw CancellationError() }
            return entry.status
        }
        // A revision ticket bounds the read: when a mutation bumps the
        // revision while this read is in flight, the result is returned to
        // THIS caller but never enters the cache.
        let ticket = linuxImageStatusCache.currentRevision
        let legacy = try await images.status(id: id, isCancelled: isCancelled)
        guard !LinuxGuestImageDistributionCatalog.isRetiredImage(id: id),
              let v2 = lock.withLock({ linuxImageRuntimeV2 }),
              let check = await v2.health(id, isCancelled) else {
            // No v2 substrate: the legacy answer is the whole truth. Only a
            // completed read is cached; a cancelled read threw above.
            linuxImageStatusCache.storeIfRevisionUnchanged(legacy, id: id, ticket: ticket)
            return legacy
        }
        switch check {
        case .health(let health):
            let composed = Self.composedImageStatus(legacy: legacy, health: health)
            linuxImageStatusCache.storeIfRevisionUnchanged(composed, id: id, ticket: ticket)
            return composed
        case .cancelled:
            throw CancellationError()
        }
    }

    /// Composes the legacy directory status with Runtime v2 real-file health.
    /// v2 dominates whenever it holds the image: that is the substrate the
    /// guest actually boots, so a damaged expanded view must surface even
    /// while a stale legacy manifest still exists.
    private static func composedImageStatus(
        legacy: LinuxGuestImageInstallationService.ImageStatus,
        health: RuntimeV2ImageStore.ImageHealth
    ) -> LinuxGuestImageInstallationService.ImageStatus {
        var status = legacy
        status.installed = true
        if let image = health.image { status.image = image }
        switch health.readiness {
        case .verified:
            status.verificationIssue = nil
        case .rebuildableFromBlobs, .replacementRequired:
            status.verificationIssue = health.issue
        }
        return status
    }

    /// True when this build has injected verified image storage. The settings
    /// UI offers the download entry only when storage really exists, so the
    /// button never promises an install this build cannot perform.
    func linuxGuestImageStorageAvailable() -> Bool {
        linuxImageBox.isAvailable
    }

    /// Re-initializes the durable image service when assembly-time root
    /// resolution failed. Concurrent callers coalesce onto one bounded build
    /// (see `BoundedRecoverableBox`), and the service becomes observable only
    /// after:
    ///   1. the durable root resolves (bounded retries distinguish a transient
    ///      Application Support failure from a permanent one), and
    ///   2. the real guest resolver / preparation path is reconnected — not
    ///      just the Settings card.
    /// A refused/failed reconnect publishes nothing, so `ensure` retries on
    /// the next Linux use and a half-wired service is visible to nobody. No
    /// temporary image directory is ever fabricated.
    @discardableResult
    func ensureLinuxImageService() async -> Bool {
        let ready = await linuxImageBox.ensure { [weak self] in
            await self?.buildRecoveredLinuxImageService()
        }
        if ready { launchRequestedImageResidueCleanup() }
        return ready
    }

    /// Builds and wires the recovered service, returning it only when fully
    /// ready.
    private func buildRecoveredLinuxImageService() async -> LinuxGuestImageInstallationService? {
        var root: URL?
        for attempt in 0..<3 {
            if let resolved = try? FloeArtifactStore.root() {
                root = resolved
                break
            }
            let milliseconds = [50, 200, 400][min(attempt, 2)]
            try? await Task.sleep(for: .milliseconds(milliseconds))
        }
        guard let root else { return nil }
        let service = LinuxGuestImageInstallationService(root: root, limits: .standard)
        // Reconnect the real resolver and Runtime v2 substrate so first-Linux-use
        // preparation and exec use the recovered root instead of the unavailable
        // placeholder. Nothing is published if the backend refuses.
        guard let guest = currentLinuxCommandService() as? LinuxGuestCommandService else {
            return nil
        }
        guard await LinuxGuestBackendAssembly.reconnectBackend(
            commandService: guest,
            artifactRoot: root,
            imageService: service
        ) else {
            return nil
        }
        return service
    }

    /// Selects the base already bound to the shared resident disk. Only an
    /// absent disk/origin may choose the catalog default for first creation.
    func activeLinuxImageID() async throws -> String {
        guard await ensureLinuxImageService() else {
            throw LinuxResidentImageResolutionError.storageUnavailable
        }
        return try await linuxResidentImageSource.imageID()
    }

    /// Re-verifies an installed image without any download (a transient file
    /// I/O condition may clear). Returns the fresh status. Runtime v2 images
    /// are re-verified against their actual expanded bytes with the cached
    /// success fingerprint dropped first. The check is tied to the caller's
    /// task cancellation, so leaving the re-verify view stops a long disk
    /// read; a cancelled check reports no state (the next refresh re-reads).
    /// Reconstruction belongs to the separate, shared and cancellable repair
    /// action.
    func reverifyLinuxImage(imageID: String? = nil) async -> LinuxGuestImageInstallationService.ImageStatus? {
        guard await ensureLinuxImageService(),
              let images = linuxImageBox.value else { return nil }
        let automaticID: String?
        if imageID == nil { automaticID = try? await activeLinuxImageID() }
        else { automaticID = nil }
        guard let id = imageID ?? automaticID else { return nil }
        // A re-verify changes the truth this cache serves.
        linuxImageStatusCache.bumpRevision()
        let cancelCheck: @Sendable () -> Bool = { Task.isCancelled }
        let legacy: LinuxGuestImageInstallationService.ImageStatus
        do {
            legacy = try await images.reverify(id: id, isCancelled: cancelCheck)
        } catch {
            // Cancelled (or an unreachable throw): report no fresh state
            // rather than a fabricated one.
            return nil
        }
        guard !LinuxGuestImageDistributionCatalog.isRetiredImage(id: id),
              let v2 = lock.withLock({ linuxImageRuntimeV2 }),
              let check = await v2.reverifyHealth(id, cancelCheck),
              case .health(let health) = check else {
            return legacy
        }
        return Self.composedImageStatus(legacy: legacy, health: health)
    }

    /// Repairs an installed image that still fails after re-verification by
    /// re-downloading the pinned image through the same safe staged promote
    /// used by a normal install: the image directory is replaced only after a
    /// fully verified replacement exists. Per-environment deltas, working
    /// disks, 9p data directories and workspaces live outside the shared
    /// image directory and are never touched.
    func repairLinuxImage(
        imageID: String? = nil,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws {
        let selectedID: String
        if let imageID { selectedID = imageID }
        else { selectedID = try await activeLinuxImageID() }
        _ = try await prepareLinuxImage(
            imageID: selectedID, cancellation: CancellationToken(), onProgress: onProgress
        )
    }

    /// Exact-origin selection for an explicit re-download. A missing original
    /// image does not need to resolve successfully before it can be downloaded.
    /// Unknown provenance still requires the separate preserve-and-rebuild path.
    func linuxImageIDForRedownload() async throws -> String {
        let id: String
        do { id = try await activeLinuxImageID() }
        catch let error as LinuxResidentImageResolutionError {
            guard let recoverable = error.recoverableImageID else { throw error }
            id = recoverable
        }
        return LinuxGuestImageDistributionCatalog.isRetiredImage(id: id)
            ? LinuxGuestImageDistributionCatalog.defaultImageID : id
    }

    func redownloadLinuxImage(imageID: String) async throws {
        _ = try await prepareLinuxImage(imageID: imageID, cancellation: CancellationToken(),
            onProgress: { _, _ in }, forceDownload: true)
    }

    /// Called only on Linux binding paths. A crash after physical commit can
    /// finish the native receipt before registry publication; a precommit
    /// cancellation produces no new generation. Other execution targets do not
    /// depend on the local Linux environment being available.
    func reconcileResidentRuntimeGeneration() async throws {
        guard let registry = lock.withLock({ registry }),
              let guests = currentLinuxCommandService() as? any LinuxGuestControlling else { return }
        try await ResidentRecoveryAvailability.checked {
            let receipt = try await guests.residentRecoveryReceipt()
            try await registry.reconcileResidentRuntimeGeneration(recoveryID: receipt?.recoveryID)
        }
    }

    /// A ticket is available only for a committed identity mismatch with no
    /// pending exchange. It cannot authorize adopting the old disk.
    func residentIdentityRepairTicket() async throws -> LinuxResidentRepairTicket? {
        guard let guests = currentLinuxCommandService() as? any LinuxGuestControlling else { return nil }
        return try await guests.residentIdentityRepairTicket()
    }

    static let residentRecoveryJobID = "linux-resident-recovery"

    /// Both callers report through the existing attempt epoch/sequence gate.
    /// Bytes are forwarded in their real phase; no overall percentage is invented.
    static func residentRecoveryProgress(jobID: String, epoch: UUID) -> (
        phase: @Sendable (LinuxGuestImageTransferPhase) -> Void,
        bytes: @Sendable (Int64, Int64) -> Void
    ) {
        let box = LinuxImageJobPhaseBox()
        let phase: @Sendable (LinuxGuestImageTransferPhase) -> Void = { phase in
            let stamp = box.advance(phase)
            Task { @MainActor in
                EnvironmentPackageJobs.shared.reportPhase(id: jobID, epoch: epoch,
                    sequence: stamp.sequence, phase: stamp.phase)
            }
        }
        let bytes: @Sendable (Int64, Int64) -> Void = { received, expected in
            let stamp = box.snapshot()
            Task { @MainActor in
                EnvironmentPackageJobs.shared.reportBytes(id: jobID, epoch: epoch,
                    sequence: stamp.sequence, phase: stamp.phase, received: received, expected: expected)
            }
        }
        return (phase, bytes)
    }

    /// Single app decision point for a cold start on a KNOWN older trusted
    /// shared image. Called by `LinuxGuestRegistry` before any start lease or
    /// admission. Noninteractive/background starts never hang and never
    /// upgrade: they keep the installed version, and Settings already offers
    /// the explicit upgrade. A delayed confirmation re-reads the disk's own
    /// provenance and the shared machine's phase before anything is rebuilt.
    func decideLinuxStartupImage(
        _ context: LinuxGuestStartupImageContext
    ) async -> LinuxGuestStartupImageDecision {
        guard !Task.isCancelled else { return .useInstalled }
        // A Settings-owned rebuild already has a user decision. Do not ask
        // again or initiate another rebuild; the caller must release any
        // execution lease before waiting for that attempt.
        if await isLinuxRuntimeUpgradePending() {
            return .upgrade
        }
        guard await linuxUpgradePromptIsAvailable() else {
            FloeLogger(category: .tools).info(
                "Linux startup image is older than the catalog default; noninteractive start keeps the installed version")
            return .useInstalled
        }
        let choice = await LinuxImageUpgradeConsentCenter.shared.request(context)
        guard choice == .upgrade, !Task.isCancelled else { return .useInstalled }
        if await isLinuxRuntimeUpgradePending() {
            return .upgrade
        }
        // A delayed confirmation (or a concurrent Settings upgrade) must not
        // rebuild a disk that is already current, and must never stop work
        // that started while the prompt was open.
        let resolved: String?
        do {
            resolved = try await linuxResidentImageSource.imageID(requireExistingDisk: true)
        } catch let error as LinuxResidentImageResolutionError {
            // The known v1-derived disk whose exact v2 component is absent is
            // still provably the same old disk: its repair target is the id
            // the prompt was for. Unknown provenance is not.
            guard error.recoverableImageID == context.installedImageID else { return .useInstalled }
            resolved = context.installedImageID
        } catch {
            return .useInstalled
        }
        guard resolved == context.installedImageID else {
            FloeLogger(category: .tools).info(
                "Linux startup image changed while the upgrade prompt was open; the installed disk is used for this start")
            return .useInstalled
        }
        if let guests = currentLinuxCommandService() as? any LinuxGuestControlling,
           let phase = await guests.sharedMachinePhase(),
           phase == .starting || phase == .running || phase == .stopping {
            return .useInstalled
        }
        startLinuxRuntimeUpgradeInBackground()
        return .upgrade
    }

    private func linuxUpgradePromptIsAvailable() async -> Bool {
        #if canImport(UIKit)
        return await MainActor.run { UIApplication.shared.applicationState == .active }
        #else
        return false
        #endif
    }

    /// Read-only join of the upgrade that is already in flight. It snapshots
    /// the current task under the lock and awaits that value outside it; it
    /// never starts, restarts or cancels a rebuild. Returns immediately when no
    /// upgrade is running.
    func waitForLinuxStartupUpgrade() async {
        let task = lock.withLock { linuxRuntimeUpgradeTask }
        await task?.value
        _ = try? await EnvironmentPackageJobs.shared.waitForExistingShared(
            id: Self.residentRecoveryJobID, cancellation: nil)
    }

    @MainActor
    private func isLinuxRuntimeUpgradePending() -> Bool {
        lock.withLock { linuxRuntimeUpgradeTask != nil }
            || EnvironmentPackageJobs.shared.attemptEpoch(id: Self.residentRecoveryJobID) != nil
    }

    /// Join an authorized upgrade outside the execution lease. The run owns
    /// its progress and cancellation, while the service owns the rebuild.
    @MainActor
    func waitForLinuxRuntimeUpgrade(
        expectedImageID: String? = nil,
        runID: UUID?,
        environmentID: String?,
        cancellation: CancellationToken
    ) async throws {
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()
        guard expectedImageID != nil || isLinuxRuntimeUpgradePending() else { return }
        let jobs = EnvironmentPackageJobs.shared
        let waitToken = cancellation.derived()
        let activity = TaskRuntimePreparationCenter.shared.begin(
            runID: runID,
            imageID: expectedImageID ?? LinuxGuestImageDistributionCatalog.defaultImageID,
            environmentID: environmentID,
            waitToken: waitToken,
            jobID: Self.residentRecoveryJobID
        )
        defer { TaskRuntimePreparationCenter.shared.end(activity?.id) }
        while true {
            try waitToken.throwIfCancelled()
            try Task.checkCancellation()
            if try await jobs.waitForExistingShared(
                id: Self.residentRecoveryJobID, cancellation: waitToken, activityID: activity?.id) { break }
            // The prompt-owned Task may not yet have registered its shared
            // attempt. Poll without holding a lease and keep user cancellation
            // responsive; never cancel that task from this waiter.
            let launching = lock.withLock { linuxRuntimeUpgradeTask != nil }
            guard launching else { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        try waitToken.throwIfCancelled()
        try Task.checkCancellation()
        guard let expectedImageID else { return }
        let current = try? await linuxResidentImageSource.imageID(requireExistingDisk: true)
        try waitToken.throwIfCancelled()
        try Task.checkCancellation()
        guard current == expectedImageID else {
            let message = jobs.messages[Self.residentRecoveryJobID]
            throw FloeError.validationFailed(message ?? String(localized: "execution.runtime_rebuild.cancelled_wait"))
        }
    }

    /// Service-owned upgrade for an explicit prompt choice. `runShared` joins
    /// an already-running rebuild job, so repeated confirmations (and the
    /// Settings action) never start a second download/rebuild.
    func startLinuxRuntimeUpgradeInBackground() {
        lock.lock()
        guard linuxRuntimeUpgradeTask == nil else { lock.unlock(); return }
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                _ = try await self.rebuildLinuxRuntimePreservingData(cancellation: CancellationToken())
            } catch {
                FloeLogger(category: .tools).error(
                    "Linux preserving upgrade failed: \(error.localizedDescription)")
            }
            self.lock.withLock { self.linuxRuntimeUpgradeTask = nil }
        }
        linuxRuntimeUpgradeTask = task
        lock.unlock()
    }

    /// A new environment, explicitly requested after unresolved provenance.
    /// Downloads the trusted default without adopting the retained disk as that
    /// image. Old disk bytes and host environment metadata are kept unchanged.
    func rebuildLinuxRuntimePreservingData(cancellation: CancellationToken = CancellationToken(), repairTicket: LinuxResidentRepairTicket? = nil) async throws {
        guard let guests = currentLinuxCommandService() as? any LinuxGuestControlling,
              let registry = lock.withLock({ registry }), let lifecycle = lock.withLock({ lifecycle }),
              let coordinator = lock.withLock({ executionCoordinator }) else {
            throw FloeError.invalidConfiguration(String(localized: "execution.runtime_reset.unavailable"))
        }
        _ = try await EnvironmentPackageJobs.shared.runShared(id: Self.residentRecoveryJobID,
            title: String(localized: "execution.runtime_rebuild.progress"), cancellation: cancellation) { epoch, cancellation in
            let report = Self.residentRecoveryProgress(jobID: Self.residentRecoveryJobID, epoch: epoch)
            report.phase(.checking)
            let replacementImageID = LinuxGuestImageDistributionCatalog.defaultImageID
            // Reuse an already verified current image (the normal prepare is
            // integrity-verified and repairs damaged bytes); only a missing or
            // damaged image transfers bytes. A previous attempt's download is
            // therefore never repeated by this explicit rebuild.
            _ = try await self.prepareLinuxImage(imageID: replacementImageID, cancellation: cancellation,
                onProgress: report.bytes, forceDownload: false, onPhase: report.phase)
            try cancellation.throwIfCancelled()
            try Task.checkCancellation()
            try await registry.prepare()
            if let repairTicket, try await guests.residentIdentityRepairTicket() != repairTicket {
                throw LinuxResidentRecoveryError.identityChanged
            }
            // A delayed confirmation (or a concurrent upgrade) may have
            // already replaced the disk while this pass prepared the image.
            // NO-OP BEFORE the admission fence: beginLinuxRuntimeMaintenance
            // cancels every active Linux lease, so a stale confirmation must
            // not disturb unrelated work just because it arrived late.
            if repairTicket == nil, let active = try? await self.linuxResidentImageSource.imageID(requireExistingDisk: true),
               active == replacementImageID {
                self.linuxImageStatusCache.bumpRevision()
                // Converge a previous pass's deferred cleanup; the retirement
                // records make this idempotent.
                await self.retireSupersededFactoryImagesAfterRebuild(replacementImageID)
                return FloeL10n.l("app.floe_platform_services.linux_is_already_on_the")
            }
            // Fence ALL Linux admissions, including future IDs, then cancel
            // and join the already-owned sessions/jobs/tools. Their SH guards
            // are released by real finish callbacks, never a timeout.
            report.phase(.stoppingRuntime)
            let maintenance = try await coordinator.beginLinuxRuntimeMaintenance()
            do {
                // Recheck under the replacement fence: only the tiny window
                // between the pre-fence read and the fence can still race a
                // concurrent commit. The destructive rebuild must never run
                // twice for one target.
                let activeImageID = try? await self.linuxResidentImageSource.imageID(requireExistingDisk: true)
                if let repairTicket, try await guests.residentIdentityRepairTicket() != repairTicket {
                    throw LinuxResidentRecoveryError.identityChanged
                }
                if repairTicket == nil, activeImageID == replacementImageID {
                    await coordinator.endLinuxRuntimeMaintenance(maintenance)
                    self.linuxImageStatusCache.bumpRevision()
                    StorageMutationHooks.invalidate(.environmentChanged)
                    await self.retireSupersededFactoryImagesAfterRebuild(replacementImageID)
                    return FloeL10n.l("app.floe_platform_services.linux_is_already_on_the")
                }
                let records = await registry.all().filter { $0.effectiveExecutionBackend == .linuxVM && $0.kind != .template }
                try await lifecycle.quiesceLinuxRuntime(containerIDs: records.map(\.id))
                try await coordinator.waitForLinuxRuntimeMaintenance(maintenance)
                try cancellation.throwIfCancelled(); try Task.checkCancellation()
                let receipt: LinuxResidentRecoveryReceipt
                if let repairTicket {
                    receipt = try await guests.rebuildPreservingData(imageID: replacementImageID, repairTicket: repairTicket, onPhase: report.phase)
                } else {
                    receipt = try await guests.rebuildPreservingData(imageID: replacementImageID, onPhase: report.phase)
                }
                report.phase(.finalizing)
                // Publish the physical commit, not merely successful download or
                // a stop request. The persistent native receipt repairs this step
                // after a crash, so old task pins cannot silently use a new disk.
                try await registry.reconcileResidentRuntimeGeneration(recoveryID: receipt.recoveryID)
                await self.sharedLinuxRuntimeDidStop(guests: guests, environmentIDs: receipt.environmentIDs)
                self.linuxImageStatusCache.bumpRevision()
                StorageMutationHooks.invalidate(.environmentChanged)
                await coordinator.endLinuxRuntimeMaintenance(maintenance)
                // The swap and generation commit are real. Run the existing
                // reference-aware factory cleanup in THIS pass, after the
                // admission fence is released so it can take its own shared
                // use. Its failure is logged, never reported as an upgrade
                // failure: the committed environment is already usable.
                await self.retireSupersededFactoryImagesAfterRebuild(replacementImageID)
                return String(localized: "execution.runtime_rebuild.complete")
            } catch {
                await coordinator.endLinuxRuntimeMaintenance(maintenance)
                throw error
            }
        }
    }

    /// Retires factory images superseded by a committed preserving rebuild.
    /// Runs ONLY when the re-read active boot image is the replacement, so the
    /// disk the app will boot is never retired. The existing pass is
    /// metadata/plan-based (no whole-disk scan), preserves old writable disks,
    /// environment records and still-referenced dependencies, and is
    /// idempotent through its durable retirement rows.
    private func retireSupersededFactoryImagesAfterRebuild(_ replacementImageID: String) async {
        guard let retire = linuxImageRuntimeV2Snapshot()?.retireFactoryImages,
              let active = try? await linuxResidentImageSource.imageID(requireExistingDisk: true),
              active == replacementImageID else { return }
        let cleanup = await retire(active, { false })
        if cleanup.deletedFiles > 0 || cleanup.releasedBlobs > 0 {
            StorageMutationHooks.invalidate(.environmentChanged)
        }
        if cleanup.trigger == .deferred || !cleanup.failures.isEmpty {
            FloeLogger(category: .tools).warning(
                "Linux superseded-image cleanup stayed retryable: trigger=\(cleanup.trigger.rawValue) retained=\(cleanup.retainedImages.count) failures=\(cleanup.failures.count)")
        } else if !cleanup.retiredImages.isEmpty {
            FloeLogger(category: .tools).info(
                "Linux superseded-image cleanup retired \(cleanup.retiredImages.count) image(s), \(cleanup.deletedFiles) file(s), \(cleanup.releasedBlobs) blob(s)")
        }
    }

    static let sharedLinuxStartJobID = "linux-shared-start"
    static let linuxPrestartOnLaunchKey = "execution.linux.prestartOnLaunch"

    func activeLinuxStartup() async -> LinuxSharedStartupStatus? {
        guard let guests = currentLinuxCommandService() as? LinuxGuestCommandService,
              let status = await guests.sharedStartupStatus(), status.attempt != nil else { return nil }
        return status
    }

    func prestartSharedLinuxRuntime() async {
        guard let registry = lock.withLock({ registry }),
              let guests = currentLinuxCommandService() as? LinuxGuestCommandService else { return }
        do {
            try await registry.prepare()
            guard let phase = await guests.sharedMachinePhase(), phase == .poweredOff || phase == .failed else {
                return
            }
            let id = EnvironmentRegistry.sharedContainerID
            if try await guests.prestartInstalledGuest(environmentID: id) {
                await LinuxPortForwardCenter.shared.applyRules(environmentID: id)
            }
        } catch LinuxGuestError.imageNotQualified(_, _) {
            return
        } catch is CancellationError {
            return
        } catch {
            FloeLogger(category: .tools).info("Linux launch prestart ended: \(type(of: error))")
        }
    }

    /// A native device control owns the maintenance session. Task sessions
    /// join the same physical boot and attach their own workspaces separately.
    func startSharedLinuxRuntime() async throws {
        guard let registry = lock.withLock({ registry }),
              let guests = currentLinuxCommandService() as? any LinuxGuestControlling else {
            throw FloeError.invalidConfiguration(String(localized: "environment.backend.image_store_unavailable"))
        }
        _ = try await EnvironmentPackageJobs.shared.runShared(id: Self.sharedLinuxStartJobID,
            title: String(localized: "environment.backend.start"), cancellation: CancellationToken()) { _, cancellation in
            try await registry.prepare()
            try cancellation.throwIfCancelled()
            if await guests.sharedMachinePhase() != .running {
                try await self.activateLinuxGuestWithPreparation(id: EnvironmentRegistry.sharedContainerID,
                                                                  cancellation: cancellation)
            }
            try cancellation.throwIfCancelled()
            guard await guests.sharedMachinePhase() == .running else {
                throw LinuxGuestError.notRunning(environmentID: EnvironmentRegistry.sharedContainerID)
            }
            return String(localized: "environment.backend.started")
        }
    }

    func stopSharedLinuxRuntime(allowing observedActivities: [LinuxGuestActivityDetail]) async throws {
        guard let guests = currentLinuxCommandService() as? any LinuxGuestControlling else {
            throw FloeError.invalidConfiguration(String(localized: "execution.runtime_reset.unavailable"))
        }
        _ = try await EnvironmentPackageJobs.shared.runShared(id: "linux-shared-stop",
            title: String(localized: "execution.shared.stopping"), cancellation: CancellationToken()) { _, _ in
            let stopped = try await guests.stopSharedGuest(allowing: observedActivities)
            guard await guests.runtimeStates().allSatisfy({ !$0.running }) else {
                throw FloeError.validationFailed(String(localized: "execution.shared.stop_failed"))
            }
            await self.sharedLinuxRuntimeDidStop(guests: guests, environmentIDs: stopped)
            return String(localized: "execution.shared.stopped")
        }
    }

    func sharedLinuxRuntimeDidStop(guests: any LinuxGuestControlling, environmentIDs: [String]) async {
        for id in environmentIDs {
            await LinuxPortForwardCenter.shared.guestStopped(environmentID: id)
            await reportLinuxRuntimeEndedIfStopped(guests, environmentID: id)
        }
    }

    /// Service-owned restore: the registry fences all new guest work while
    /// existing lifecycle hooks cancel/join workers. User project folders,
    /// chat storage and installed Skill records are outside these layers.
    func restoreLinuxInitialState() async throws {
        guard let registry = lock.withLock({ registry }),
              let lifecycle = lock.withLock({ lifecycle }),
              let guests = currentLinuxCommandService() as? any LinuxGuestControlling else {
            throw FloeError.invalidConfiguration(String(localized: "execution.runtime_reset.unavailable"))
        }
        _ = try await EnvironmentPackageJobs.shared.runShared(id: "linux-runtime-reset",
            title: String(localized: "execution.runtime_reset.progress"), cancellation: CancellationToken()) { _, cancellation in
            // An explicit restore selects the current initial image even
            // when the retained resident disk still uses an older base.
            // Download/verification must finish before any existing work or
            // dependency layer is stopped or reset.
            let initialImageID = LinuxGuestImageDistributionCatalog.defaultImageID
            _ = try await self.prepareLinuxImage(imageID: initialImageID,
                cancellation: cancellation, onProgress: { _, _ in })
            try cancellation.throwIfCancelled()
            try Task.checkCancellation()
            let resetID = UUID().uuidString
            let receipt = try await guests.restoreInitialState(imageID: initialImageID) {
                let records = try await registry.beginRuntimeReset(id: resetID)
                // Descendants release their work before their project/shared
                // dependencies are replaced. The durable fences already cover all.
                let order = records.sorted { first, second in
                    func rank(_ value: ContainerKind) -> Int { value == .session ? 0 : value == .project ? 1 : 2 }
                    return rank(first.kind) < rank(second.kind)
                }
                for record in order {
                    try cancellation.throwIfCancelled()
                    try await lifecycle.resetDependencies(containerID: record.id, resetID: resetID)
                }
            }
            // Once the physical swap committed, finish the atomic metadata
            // publication even if the initiating view has gone away.
            try await registry.finishRuntimeReset(id: resetID)
            for id in receipt.environmentIDs {
                await LinuxPortForwardCenter.shared.guestStopped(environmentID: id)
                await self.reportLinuxRuntimeEndedIfStopped(guests, environmentID: id)
            }
            StorageMutationHooks.invalidate(.environmentChanged)
            return String(localized: "execution.runtime_reset.complete")
        }
    }

    /// SMP capability PROVEN by the verified image manifest for `id`, from
    /// the Runtime v2 verified store — never the engine's capability query and
    /// never a loose manifest claim. False when the image is missing,
    /// unverified or declares no SMP. The IDE run entry uses this as the image
    /// gate of its automatic/dual shape plan.
    func linuxImageSMPProven(id: String?) async -> Bool {
        guard let id, let status = lock.withLock({ linuxImageRuntimeV2 }) else { return false }
        return await status.smpCapability(id)
    }

    func linuxImageMaximumVCPUs(id: String?) async -> Int {
        guard let id, let status = lock.withLock({ linuxImageRuntimeV2 }) else { return 1 }
        return await status.maximumVCPUs(id)
    }

    /// Injected official software-template distribution service (C5). Set by
    /// the Linux backend assembly together with the v2 store it registers in.
    func setLinuxOfficialTemplateService(_ service: RuntimeV2OfficialTemplateService?) {
        lock.withLock { linuxOfficialTemplates = service }
    }

    /// Injected Runtime v2 pinning hooks for explicit environment creation.
    func setLinuxOfficialTemplateRuntime(_ runtime: LinuxOfficialTemplateRuntime?) {
        lock.withLock { linuxOfficialTemplateRuntime = runtime }
    }

    /// Honest status of the official software templates for the Templates UI.
    func officialTemplateAvailability() async throws -> [RuntimeV2OfficialTemplateAvailability] {
        guard let service = lock.withLock({ linuxOfficialTemplates }) else {
            return RuntimeV2TemplateCatalog.officialTemplateIDs.map {
                RuntimeV2OfficialTemplateAvailability(
                    templateID: $0, state: .dependencyMissing,
                    reason: FloeL10n.l("execution.floe_platform_services.official_software_template_service_unavailable")
                )
            }
        }
        return try await service.availability()
    }

    /// Downloads and registers one pinned official template artifact. Returns
    /// the verified registration (version + content digest + package listing).
    @discardableResult
    func prepareOfficialTemplate(
        templateID: String,
        onProgress: @escaping @Sendable (RuntimeV2OfficialTemplatePhase) -> Void = { _ in }
    ) async throws -> RuntimeV2TemplateStore.Registration {
        guard let service = lock.withLock({ linuxOfficialTemplates }) else {
            throw FloeError.invalidConfiguration(FloeL10n.l("execution.floe_platform_services.official_software_template_service_unavailable"))
        }
        return try await service.prepare(templateID: templateID, onProgress: onProgress)
    }

    func cancelPrepareOfficialTemplate(templateID: String) async {
        guard let service = lock.withLock({ linuxOfficialTemplates }) else { return }
        await service.cancelPrepare(templateID: templateID)
    }

    /// Creates a NEW environment pinned to exactly the verified template
    /// version, then records the durable Runtime v2 row and pin so the first
    /// boot materializes a clone of that install. An existing environment for
    /// the same workspace is never modified (no rebase, no mapping move).
    ///
    /// `rememberWorkspaceAccess` runs first, while the caller still holds the
    /// fileImporter's security scope, and must persist durable access to the
    /// workspace root through the existing WorkspaceRecord/bookmark mechanism
    /// (see `WorkspaceCenter.ensureWorkspaceRecord`). It receives the URL the
    /// picker handed out, unchanged: deriving a symlink-resolved URL before
    /// creating the bookmark can lose the security-scoped authorization
    /// identity. Path normalization below is only for the registry identity.
    /// The registry stores a path, so without this step an external Files
    /// folder would lose access after relaunch while the environment record
    /// claims it. A failure here aborts before any environment record exists,
    /// so the v2 registration rollback below is never entered; the rollback
    /// itself is unchanged.
    func createPinnedEnvironment(
        templateID: String,
        workspaceRootURL: URL,
        name: String?,
        rememberWorkspaceAccess: @MainActor @Sendable (URL, String?) async throws -> Void
    ) async throws -> EnvironmentRegistry.PinnedEnvironmentCreation {
        let registry = lock.withLock { self.registry }
        let runtime = lock.withLock { linuxOfficialTemplateRuntime }
        guard let registry, let runtime else {
            throw FloeError.invalidConfiguration(FloeL10n.l("execution.floe_platform_services.official_software_template_service_unavailable"))
        }
        let template = try await officialTemplateRegistration(templateID: templateID)
        try await rememberWorkspaceAccess(workspaceRootURL, name)
        let root = workspaceRootURL.resolvingSymlinksInPath().standardizedFileURL
        let workspaceID = FloeDigest.sha256Hex(Data(root.path.utf8))
        let creation = try await registry.createPinnedEnvironment(
            workspaceID: workspaceID,
            workspaceRootPath: root.path,
            name: name,
            templateID: template.pin.templateID,
            templateVersion: template.pin.version,
            templateDigest: template.pin.digest
        )
        do {
            try await runtime.registerPinnedEnvironment(
                creation.record.id, name, template.pin.templateID, template.pin.version
            )
        } catch {
            // The environment never booted: destroy the just-created record
            // and remove the never-started v2 row, so a failed creation does
            // not publish a usable-looking environment.
            if let lifecycle = lock.withLock({ self.lifecycle }) {
                _ = try? await lifecycle.destroy(containerID: creation.record.id)
            }
            await runtime.rollbackEnvironment(creation.record.id)
            throw error
        }
        // A pinned environment materialized template data on disk.
        StorageMutationHooks.invalidate(.environmentChanged)
        return creation
    }

    private func officialTemplateRegistration(templateID: String) async throws -> RuntimeV2TemplateStore.Registration {
        guard let service = lock.withLock({ linuxOfficialTemplates }) else {
            throw FloeError.invalidConfiguration(FloeL10n.l("execution.floe_platform_services.official_software_template_service_unavailable"))
        }
        guard let registration = try await service.registered(templateID: templateID) else {
            throw FloeError.validationFailed(FloeL10n.l("execution.floe_platform_services.no_verified_template_version_yet_download"))
        }
        return registration
    }

    /// Explicit runner-update state for the installed component, read from
    /// the image manifest's optional runner metadata. nil when the component
    /// is current, not installed, or carries no runner record. The Runtime v2
    /// EXPANDED manifest is read FIRST — it is the substrate the guest
    /// actually boots, so a migrated image never misreports "outdated" from a
    /// stale legacy directory — and the legacy manifest is the fallback for
    /// an unmigrated install.
    func linuxComponentUpdateNeeded(id: String?) async -> String? {
        guard let id, let images = linuxImageBox.value else { return nil }
        var data: Data?
        if let v2 = lock.withLock({ linuxImageRuntimeV2 }) {
            // The expanded view is the substrate the guest boots; its verbatim
            // manifest is the runner-truth source for a migrated image.
            data = try? Data(contentsOf: v2.expandedImagesRoot
                .appendingPathComponent(id, isDirectory: true)
                .appendingPathComponent("manifest.json"))
        }
        if data == nil {
            data = try? Data(contentsOf: images.imagesDirectory
                .appendingPathComponent(id, isDirectory: true)
                .appendingPathComponent("manifest.json"))
        }
        return LinuxComponentUpdatePolicy.updateNeededReason(manifestData: data)
    }

    /// Durable repair exclusion for one Linux environment's guest disk, nil
    /// when the environment is not repair-excluded. Inspection only.
    func linuxRepairHoldStatus(id: String?) async -> RuntimeV2RepairHoldStore.Hold? {
        guard let id else { return nil }
        guard let v2 = lock.withLock({ linuxImageRuntimeV2 }) else { return nil }
        return await v2.repairHoldStatus(id)
    }

    /// What repairing this environment's guest disk would recover (the
    /// preserved bytes' layout-relative path, or nothing). Inspection only.
    func linuxRepairRecoverable(id: String?) async -> RuntimeV2RepairHoldStore.RecoverableState {
        guard let id else { return .nothingToRecover }
        guard let v2 = lock.withLock({ linuxImageRuntimeV2 }) else { return .nothingToRecover }
        return await v2.repairRecoverable(id)
    }

    /// VERIFIED repair of a Linux environment's guest disk after a stop that
    /// could not save its delta: the preserved bytes are proven (provenance +
    /// content) and captured into the environment delta, the durable
    /// exclusion lifts, and nothing is deleted. This is the only repair path
    /// — it never discards data, never re-downloads the image and never
    /// swaps the environment's base. The call runs through the ONE
    /// serialized Linux control service (the same registry lifecycle
    /// ownership the model-facing repair tool uses), so a UI repair, a tool
    /// repair and a guest start can never interleave.
    func restoreLinuxEnvironmentRepair(id: String) async throws -> RuntimeV2Store.RepairResolutionReport {
        guard let guests = currentLinuxCommandService() as? any LinuxGuestControlling else {
            throw FloeError.invalidConfiguration(
                String(localized: "environment.backend.image_store_unavailable")
            )
        }
        return try await guests.restoreRepair(environmentID: id)
    }

    /// Narrow install entry for the pinned Floe Linux image, reachable from
    /// environment settings. It uses the same verified storage and the same
    /// bounded HTTPS downloader as `floe-env image install`; the id must be a
    /// pinned catalog entry (installTrustedImage refuses anything else), and
    /// nothing is written into an environment layer — the image belongs to the
    /// App and is shared by every Linux environment. Routed through the shared
    /// preparation path so a migrated image is repaired through v2 as well.
    @discardableResult
    func installLinuxGuestImage(
        id: String,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> String {
        _ = try await prepareLinuxImage(
            imageID: id, cancellation: CancellationToken(), onProgress: onProgress
        )
        return id
    }

    /// Explicit environment preparation: downloads, verifies and installs
    /// the pinned App-shared Linux image. Used by the `environment.prepareLinux`
    /// tool and by Linux-routed execution before it resumes the original
    /// command. No arbitrary image URL or install script is accepted.
    func prepareLinuxEnvironment(
        environmentID: String? = nil,
        cancellation: CancellationToken,
        runID: UUID? = nil,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) async throws -> String {
        guard await ensureLinuxImageService() else {
            throw FloeError.invalidConfiguration(String(localized: "environment.backend.image_store_unavailable"))
        }
        // Missing/corrupt/unknown provenance fails before any download.
        // An existing resident disk never follows a new catalog default.
        let resolvedImageID = try await activeLinuxImageID()
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()
        // Fast path: a verified installed image is answered before any task
        // activity is published, so a cache hit never flashes a download
        // banner. The shared job repeats the check under its own epoch for a
        // joining caller/repair race; this early read uses the same snapshot.
        if let current = try await linuxImageStatusChecked(
            id: resolvedImageID,
            isCancelled: { cancellation.isCancelled || Task.isCancelled }
        ), current.installed, current.verificationIssue == nil {
            try cancellation.throwIfCancelled()
            try Task.checkCancellation()
            return "Linux image \(resolvedImageID) is already installed"
        }
        try cancellation.throwIfCancelled()
        try Task.checkCancellation()
        // This call's own lease. Deriving from the run/tool token means either
        // that token or the task banner can stop THIS wait without cancelling
        // another run's wait on the same image.
        let waitToken = cancellation.derived()
        let activity = await TaskRuntimePreparationCenter.shared.begin(
            runID: runID,
            imageID: resolvedImageID,
            environmentID: environmentID,
            waitToken: waitToken
        )
        let activityID = activity?.id
        do {
            let result = try await prepareLinuxImage(
                imageID: resolvedImageID,
                cancellation: waitToken,
                onProgress: onProgress,
                activityID: activityID
            )
            await TaskRuntimePreparationCenter.shared.end(activityID)
            try cancellation.throwIfCancelled()
            try Task.checkCancellation()
            return result
        } catch {
            await TaskRuntimePreparationCenter.shared.end(activityID)
            // A stopped task/banner (or a cancelled shared job) is a clean
            // cancellation, not a repair failure. A cancelled waiter never
            // resumes its run from a late successful callback.
            if error is CancellationError { throw FloeError.cancelled }
            throw error
        }
    }

    /// Mutable phase cell for one shared image job. The byte-progress callback
    /// reads it synchronously, so the phase a chunk belongs to is fixed at the
    /// call site even though phase changes and progress reach the UI through
    /// independent MainActor hops. Each stamp carries an increasing sequence;
    /// the jobs store drops an older sequence, so a delayed hop cannot move
    /// the UI back to a previous phase.
    private final class LinuxImageJobPhaseBox: @unchecked Sendable {
        struct Stamp: Sendable {
            let sequence: UInt64
            let phase: LinuxGuestImageTransferPhase
        }

        private let lock = NSLock()
        private var sequence: UInt64 = 0
        private var phase: LinuxGuestImageTransferPhase = .checking

        func advance(_ next: LinuxGuestImageTransferPhase) -> Stamp {
            lock.lock()
            sequence += 1
            phase = next
            let stamp = Stamp(sequence: sequence, phase: phase)
            lock.unlock()
            return stamp
        }

        func snapshot() -> Stamp {
            lock.lock()
            defer { lock.unlock() }
            return Stamp(sequence: sequence, phase: phase)
        }
    }

    /// UI repair and automatic preparation share ownership, progress, errors
    /// and cancellation through the same image-keyed job.
    ///
    /// Order of recovery:
    ///   1. real-file status (legacy bytes or v2 expanded bytes) — a verified
    ///      image is never re-downloaded;
    ///   2. local reconstruction from verified v2 blobs — no download;
    ///   3. verified download through the legacy installer, then a same-id v2
    ///      repair so a migrated image boots the repaired blobs, not the
    ///      damaged ones;
    ///   4. a final real-file check — success is never claimed from the
    ///      download alone.
    /// An old private/pinned image that is not in the pinned catalog is never
    /// rebased onto the default: `installTrustedImage` refuses it and the
    /// honest error is surfaced.
    private func prepareLinuxImage(
        imageID: String,
        cancellation: CancellationToken,
        onProgress: @escaping @Sendable (Int64, Int64) -> Void,
        activityID: UUID? = nil,
        forceDownload: Bool = false,
        onPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void = { _ in }
    ) async throws -> String {
        guard !LinuxGuestImageDistributionCatalog.isRetiredImage(id: imageID) else {
            throw LinuxGuestImageInstallError.noDistributableImage(id: imageID, detail: "unsupported guest architecture")
        }
        let jobID = "linux-image:" + imageID
        // Register this waiter BEFORE any awaits: a settings-level global
        // cancel in the small window before the shared attempt exists must
        // still reach this caller. A coalesced waiter adds another lease; it
        // never replaces anyone else's.
        registerLinuxImageWaitToken(cancellation, jobID: jobID)
        defer { unregisterLinuxImageWaitToken(cancellation, jobID: jobID) }
        guard await ensureLinuxImageService(), let images = linuxImageBox.value else {
            throw FloeError.invalidConfiguration(String(localized: "environment.backend.image_store_unavailable"))
        }
        try cancellation.throwIfCancelled()
        if !forceDownload, let current = try await linuxImageStatusChecked(
            id: imageID, isCancelled: { cancellation.isCancelled || Task.isCancelled }
        ), current.installed && current.verificationIssue == nil {
            return "Linux image \(imageID) is already installed"
        }
        // From here this call installs, reconstructs or repairs: the cached
        // composed states describe pre-mutation truth and are dropped, so the
        // refresh that follows the job re-derives instead of serving stale.
        linuxImageStatusCache.bumpRevision()
        // Local reconstruction also belongs to the shared job below. Doing
        // it outside the job would let concurrent callers replace the
        // expanded view twice and leave the card without cancellation or a
        // completion transition while the disk is being reconstructed.
        // The phase channel belongs to this job, not to the view: the service
        // operation reports what it is doing (download/verify/extract/
        // finalize/rebuild/check) and the UI only mirrors it. Reports are
        // stamped with the job epoch and a sequence so a delayed MainActor hop
        // can never land on a newer job or regress a later phase.
        // One shared, cancellable job whether the user pressed the card or
        // first Linux use (shell, Python, services, apt/npm) auto-prepares:
        // two callers never start two downloads and both see progress. The
        // operation observes the JOB's token, never this caller's token: one
        // waiter leaving cannot stop another waiter's transfer.
        return try await EnvironmentPackageJobs.shared.runShared(
            id: jobID,
            title: String(format: String(localized: "environment.backend.image_download_title"), imageID),
            cancellation: cancellation,
            activityID: activityID
        ) { epoch, jobCancellation in
            let phaseBox = LinuxImageJobPhaseBox()
            let reportPhase: @Sendable (LinuxGuestImageTransferPhase) -> Void = { phase in
                if !cancellation.isCancelled { onPhase(phase) }
                let stamp = phaseBox.advance(phase)
                Task { @MainActor in
                    EnvironmentPackageJobs.shared.reportPhase(
                        id: jobID, epoch: epoch, sequence: stamp.sequence, phase: stamp.phase
                    )
                }
            }
            let reportProgress: @Sendable (Int64, Int64) -> Void = { received, expected in
                // Every real downloader sample rides one MainActor hop: the
                // jobs store publishes the actual cumulative counter, the
                // server's real total (or nil when the server sent none) and
                // a rate measured only from real byte growth, and derives the
                // fraction there exactly as before (only when the total is
                // known). No separate observer or timer exists: this IS the
                // progress channel, one hop per sample. A caller that already
                // stopped waiting never receives further callback bytes; the
                // shared job store still publishes the real progress.
                if !cancellation.isCancelled {
                    onProgress(received, expected)
                }
                let stamp = phaseBox.snapshot()
                Task { @MainActor in
                    EnvironmentPackageJobs.shared.reportBytes(
                        id: jobID, epoch: epoch, sequence: stamp.sequence,
                        phase: stamp.phase, received: received, expected: expected
                    )
                }
            }
            let cancelCheck: @Sendable () -> Bool = { jobCancellation.isCancelled || Task.isCancelled }
            return try await withTaskCancellationHandler {
                try Task.checkCancellation()
                reportPhase(.checking)
                // A coalesced caller may have repaired the image while this
                // job was queued: re-check the real bytes under the job. The
                // check honours this job's cancel token.
                if !forceDownload, let current = try await self.linuxImageStatusChecked(
                    id: imageID, isCancelled: cancelCheck
                ), current.installed && current.verificationIssue == nil {
                    return "Linux image \(imageID) is already installed"
                }
                if !forceDownload, let repaired = try await self.reconstructLinuxImageIfRebuildable(
                    imageID: imageID, cancellation: jobCancellation, reportPhase: reportPhase
                ) {
                    return repaired
                }
                let image: LinuxGuestImage
                do {
                    image = try await images.installTrustedImage(
                        id: imageID,
                        downloader: LinuxGuestImageHTTPDownloader(mirrorPolicy: { waitForRefresh in
                            await self.linuxImageMirrorPolicy(waitForRefresh: waitForRefresh)
                        }),
                        forceDownload: forceDownload,
                        onProgress: reportProgress,
                        onPhase: reportPhase,
                        isCancelled: { jobCancellation.isCancelled || Task.isCancelled }
                    )
                } catch let error as LinuxGuestImageInstallError {
                    // A cancelled transfer is cancellation, not a repair
                    // failure: the shared job must not record it as an error
                    // that would hide the image's real verification state.
                    if case .cancelled = error { throw CancellationError() }
                    throw error
                }
                // A migrated image boots the v2 blobs/expanded view, not the
                // legacy directory this install just populated: same-id repair
                // re-hashes the blobs, rebuilds the expanded view and moves the
                // verified legacy copy into the migration rollback area. The
                // presence check is cancellation-aware, so a cancel during the
                // v2 re-check aborts instead of starting a rebuild.
                var repairFailure: Error?
                let v2Presence = await self.linuxImageRuntimeV2Snapshot()?.health(imageID, cancelCheck)
                if case .cancelled? = v2Presence { throw CancellationError() }
                if case .health? = v2Presence, let v2 = self.linuxImageRuntimeV2Snapshot() {
                    reportPhase(.reconstructing)
                    do {
                        try await v2.repairFromLegacyInstall(imageID, cancelCheck)
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        repairFailure = error
                    }
                }
                reportPhase(.checking)
                // The pre-install check cached the missing/broken state. Do
                // not reuse it as the verdict for newly installed bytes.
                self.linuxImageStatusCache.bumpRevision()
                guard let final = try await self.linuxImageStatusChecked(id: imageID, isCancelled: cancelCheck),
                      final.installed, final.verificationIssue == nil else {
                    let checked = try? await self.linuxImageStatusChecked(id: imageID, isCancelled: cancelCheck)
                    let detail = (checked ?? nil)?.verificationIssue?.message
                        ?? repairFailure?.localizedDescription
                        ?? "the installed image did not verify"
                    throw FloeError.validationFailed(
                        "Linux image \(imageID) did not verify after the install: \(SecretRedactor.redact(detail))"
                    )
                }
                if !cancelCheck(), let retire = self.linuxImageRuntimeV2Snapshot()?.retireFactoryImages,
                   let active = try? await self.linuxResidentImageSource.imageID(requireExistingDisk: true),
                   active == image.id {
                    let cleanup = await retire(active, cancelCheck)
                    if cleanup.deletedFiles > 0 || cleanup.releasedBlobs > 0 {
                        StorageMutationHooks.invalidate(.environmentChanged)
                    }
                }
                return "Linux image \(image.id) installed and verified"
            } onCancel: {
                // Only the job's own token reaches here: the last waiter left
                // or the settings-level global cancel stopped this attempt.
                // A single coalesced waiter's token never cancels the job.
                jobCancellation.cancel()
                self.cancelLinuxImageInstall(imageID: imageID)
            }
        }
    }

    /// Rebuilds the expanded boot view when Runtime v2 reports the image as
    /// locally rebuildable. Returns the success message, or nil when v2 does
    /// not hold a rebuildable image (or the reconstruction failed — the
    /// verified download path then still runs). Never downloads and never
    /// touches environment deltas/workspaces.
    private func reconstructLinuxImageIfRebuildable(
        imageID: String,
        cancellation: CancellationToken,
        reportPhase: @escaping @Sendable (LinuxGuestImageTransferPhase) -> Void = { _ in }
    ) async throws -> String? {
        let cancelCheck: @Sendable () -> Bool = { cancellation.isCancelled || Task.isCancelled }
        guard let v2 = linuxImageRuntimeV2Snapshot() else { return nil }
        // The check hashes the expanded view when its fingerprint is stale; it
        // must observe the owner's cancel signal instead of finishing a large
        // disk read first.
        let check = await v2.health(imageID, cancelCheck)
        let health: RuntimeV2ImageStore.ImageHealth
        switch check {
        case .health(let value):
            health = value
        case .cancelled:
            throw CancellationError()
        case nil:
            return nil
        }
        guard health.readiness == .rebuildableFromBlobs else { return nil }
        reportPhase(.reconstructing)
        do {
            try await v2.reconstructExpanded(imageID, cancelCheck)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            // A reconstruction that failed for another reason falls through
            // to the verified download repair path.
            return nil
        }
        guard let current = try await linuxImageStatusChecked(id: imageID, isCancelled: cancelCheck),
              current.installed, current.verificationIssue == nil else { return nil }
        return "Linux image \(imageID) reconstructed from its verified artifacts"
    }

    private func linuxImageRuntimeV2Snapshot() -> LinuxGuestRuntimeV2ImageStatus? {
        lock.withLock { linuxImageRuntimeV2 }
    }

    // MARK: Linux image job cancellation
    //
    // Every caller waiting on the shared image job has its own lease. A
    // caller's token stops only that wait; the shared operation observes the
    // job's own token and stops only when its last lease is explicitly
    // cancelled. The settings card's cancel calls the global entry below,
    // which stops every waiter and the real operation.

    /// All live waiter leases per job id. This is not an owner map: any number
    /// of callers coexist, and a lease is removed by its own defer when its
    /// wait ends. It lets an explicit global cancel reach a waiter that is
    /// still in the pre-attempt status check, before the shared job exists.
    private var linuxImageWaitTokens: [String: [CancellationToken]] = [:]

    private func registerLinuxImageWaitToken(_ token: CancellationToken, jobID: String) {
        lock.withLock {
            linuxImageWaitTokens[jobID, default: []].append(token)
        }
    }

    private func unregisterLinuxImageWaitToken(_ token: CancellationToken, jobID: String) {
        lock.withLock {
            guard var tokens = linuxImageWaitTokens[jobID] else { return }
            tokens.removeAll { $0 === token }
            if tokens.isEmpty {
                linuxImageWaitTokens[jobID] = nil
            } else {
                linuxImageWaitTokens[jobID] = tokens
            }
        }
    }

    /// Explicit GLOBAL cancellation of the shared Linux image job for
    /// `imageID` (the settings/card cancel and the service's existing entry).
    /// Every current waiter lease is cancelled and the shared attempt is
    /// stopped: the download, extraction and pre-promotion checkpoint all
    /// observe it, so a cancelled repair never promotes a partial candidate
    /// and never replaces a working image with an unverified one. A task
    /// banner's cancel deliberately does NOT call this; it cancels only that
    /// task's own wait token.
    func cancelLinuxImagePreparation(imageID: String) {
        let jobID = "linux-image:" + imageID
        // Copy under the lock, then cancel outside it: token cancellation
        // propagates synchronously and must not run under this lock.
        let waiters: [CancellationToken] = lock.withLock {
            linuxImageWaitTokens[jobID] ?? []
        }
        for waiter in waiters {
            waiter.cancel()
        }
        Task { @MainActor in
            // Global stop: resumes every live lease for this job and cancels
            // the service-owned attempt. The epoch-bound note is applied by
            // the store itself, so a delayed hop can never suppress a newer
            // attempt.
            EnvironmentPackageJobs.shared.cancelSharedJob(id: jobID)
        }
        cancelLinuxImageInstall(imageID: imageID)
    }

    private func cancelLinuxImageInstall(imageID: String) {
        guard let images = linuxImageBox.value else { return }
        Task { await images.cancelInstallTrustedImage(id: imageID) }
    }

    /// `floe-env image status|import|install|remove` — the reachable image
    /// entry. `install` downloads the catalog-pinned Floe archive; `import`
    /// takes an already-downloaded zip plus its SHA-512, which is what a local
    /// qualification run produces. Storage is recovered when assembly-time
    /// root resolution failed, and status/install compose the same Runtime v2
    /// real-file truth the UI uses.
    func runImageCommand(arguments: [String]) async -> (output: String, exitCode: Int32) {
        let usage = """
        usage: floe-env image status <id>
               floe-env image import <id> <archive.zip> <sha512>
               floe-env image install <id>          (pinned Floe archive only)
               floe-env image remove <id>
        """
        let args = Array(arguments.dropFirst())
        guard args.count >= 2 else { return (usage, 2) }
        let action = args[1]
        // Recover the durable image service when a transient launch-time root
        // failure left it unpublished: this CLI is the diagnostic entry and
        // must not stay dead.
        guard await ensureLinuxImageService(), let images = linuxImageBox.value else {
            return ("floe-env image: image storage is unavailable in this build (no durable artifact root); native environments are unchanged", 1)
        }
        do {
            switch action {
            case "status":
                guard args.count == 3 else { return (usage, 2) }
                let composed = await linuxImageStatus(id: args[2])
                let status: LinuxGuestImageInstallationService.ImageStatus
                if let composed {
                    status = composed
                } else {
                    status = await images.status(id: args[2])
                }
                var lines = [
                    "image \(status.id): \(status.installed ? "installed" : "not installed")",
                    "distributable: \(status.distributable ? "yes" : "no (no pinned Floe archive)")"
                ]
                if let failure = status.verificationFailure {
                    lines.append("verification: \(failure)")
                } else if status.installed {
                    lines.append("verification: ok (artifacts match the qualification record)")
                }
                if let image = status.image {
                    lines.append("qualificationRun: \(image.qualificationRun ?? "-")")
                    lines.append("cmdline: \(image.effectiveCmdline)")
                }
                return (lines.joined(separator: "\n"), 0)
            case "import":
                guard args.count == 5 else { return (usage, 2) }
                guard let archiveURL = authorizedImageArchivePath(args[3]) else {
                    return ("floe-env image: place the archive inside the current workspace or the image directory", 1)
                }
                let image = try await images.importArchive(at: archiveURL, expectedSHA512: args[4])
                var v2Note = ""
                // A migrated image boots the Runtime v2 substrate, not the
                // freshly imported legacy directory: give v2 the same-id
                // verified replacement and say what happened. This CLI path
                // has no cancel token, so the checks run without one.
                if let v2 = linuxImageRuntimeV2Snapshot(),
                   case .health? = await v2.health(image.id, nil) {
                    do {
                        try await v2.repairFromLegacyInstall(image.id, { false })
                        if case .health(let health)? = await v2.health(image.id, nil), health.readiness == .verified {
                            v2Note = " (Runtime v2 refreshed)"
                        }
                    } catch {
                        v2Note = " (Runtime v2 refresh failed: \(SecretRedactor.redact(error.localizedDescription)))"
                    }
                }
                return ("installed \(image.id) (verified artifacts; qualificationRun=\(image.qualificationRun ?? "-"))\(v2Note)", 0)
            case "install":
                guard args.count == 3 else { return (usage, 2) }
                let message = try await prepareLinuxImage(
                    imageID: args[2],
                    cancellation: CancellationToken(),
                    onProgress: { _, _ in }
                )
                return (message, 0)
            case "remove":
                guard args.count == 3 else { return (usage, 2) }
                try await images.removeImage(id: args[2])
                return ("removed image \(args[2])", 0)
            default:
                return (usage, 2)
            }
        } catch {
            return ("floe-env image: " + SecretRedactor.redact(error.localizedDescription), 1)
        }
    }

    /// Image archives may be read only from the current workspace or from the
    /// app's own image directory; an arbitrary host path is not an import
    /// source.
    private func authorizedImageArchivePath(_ path: String) -> URL? {
        guard let images = linuxImageBox.value else { return nil }
        let candidate = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        var allowed: [URL] = [images.imagesDirectory]
        if let root = FloeShellCommandRegistry.shared.context?.rootURL {
            allowed.append(root)
        }
        for base in allowed {
            let resolved = base.resolvingSymlinksInPath().standardizedFileURL
            if candidate.path.hasPrefix(resolved.path + "/") { return candidate }
        }
        return nil
    }

    /// True when a running Linux guest backs this environment. The package UI
    /// reads real guest state only when this is true; otherwise it says a
    /// Linux environment is required instead of showing a host-side catalog.
    func linuxEnvironmentAvailable(id: String?) async -> Bool {
        guard let id, let service = currentLinuxCommandService() else { return false }
        return await service.supports(environmentID: id)
    }

    /// Real guest state for honest UI: nil when no Linux runner is injected.
    /// `lastError` carries the recorded reason a guest cannot start (for
    /// example an unqualified image).
    func linuxEnvironmentStatus(id: String?) async -> LinuxGuestStatus? {
        guard let id, let guests = currentLinuxCommandService() as? any LinuxGuestControlling else { return nil }
        return await guests.guestStatus(environmentID: id)
    }

    /// User-reachable backend selection for one environment. Switching away
    /// from `linuxVM` stops the guest first; switching to `linuxVM` records
    /// the choice and tries to start the guest, throwing the real reason when
    /// it cannot (the record keeps the selection so apt/dpkg never fall back
    /// to host-layer writes for a Linux environment).
    func setEnvironmentExecutionBackend(id: String, backend: EnvironmentExecutionBackend?) async throws {
        guard let registry else {
            throw FloeError.invalidConfiguration("container support is not configured in this build")
        }
        let guests = currentLinuxCommandService() as? any LinuxGuestControlling
        if backend != .linuxVM {
            if let guests {
                await guests.stopGuest(environmentID: id)
                // Switching away must not leave background-location
                // eligibility armed; only a stop the engine confirms counts.
                await reportLinuxRuntimeEndedIfStopped(guests, environmentID: id)
            }
            // A different backend must not reuse the Linux environment's
            // shared-Python or Node resolution.
            await LinuxGuestPythonProvisioner.shared.forget(environmentID: id)
            await LinuxGuestNodeProvisioner.shared.forget(environmentID: id)
        }
        try await registry.setExecutionBackend(id: id, backend: backend)
        if backend == .linuxVM, guests != nil {
            _ = try await startLinuxGuest(id: id, taskID: nil)
        }
    }

    /// `floe-env backend <id> native|linux` — the reachable selection entry
    /// (also usable by the settings UI through setEnvironmentExecutionBackend).
    func runBackendCommand(arguments: [String]) async -> (output: String, exitCode: Int32) {
        guard arguments.count >= 3 else {
            return ("usage: floe-env backend <id|owner-id> native|linux", 2)
        }
        let selector = arguments[1]
        let raw = arguments[2].lowercased()
        let backend: EnvironmentExecutionBackend?
        switch raw {
        case "native", "posix": backend = .native
        case "linux", "linuxvm", "linux-vm": backend = .linuxVM
        default:
            return ("floe-env backend: expected native or linux, got '\(arguments[2])'", 2)
        }
        do {
            let id = try await resolveEnvironmentID(selector: selector)
            try await setEnvironmentExecutionBackend(id: id, backend: backend)
            if backend == .linuxVM, let status = await linuxEnvironmentStatus(id: id) {
                if status.running {
                    return ("environment \(id) executionBackend=linuxVM; guest running", 0)
                }
                let reason = status.lastError ?? "guest is not running"
                return ("environment \(id) executionBackend=linuxVM; guest not started: \(reason)", 3)
            }
            return ("environment \(id) executionBackend=\(backend?.rawValue ?? "native")", 0)
        } catch {
            return ("floe-env backend: \(error.localizedDescription)", 100)
        }
    }

    private func resolveEnvironmentID(selector: String) async throws -> String {
        guard let registry else {
            throw FloeError.invalidConfiguration("container support is not configured in this build")
        }
        if await registry.record(id: selector) != nil { return selector }
        if let record = await registry.containersOwned(by: selector).first { return record.id }
        throw FloeError.notFound("environment \(selector)")
    }

    /// True when the injected runner owns the environment as a Linux guest,
    /// even if the guest is not running yet. The shell uses this to keep
    /// host-side data-only dpkg operations out of Linux environments, and the
    /// UI uses it to ask for a Linux start instead of reporting that Linux
    /// does not exist on this device.
    func linuxEnvironmentOwned(id: String?) async -> Bool {
        guard let id, let service = currentLinuxCommandService() else { return false }
        return await service.ownsLinuxEnvironment(environmentID: id)
    }

    /// Host URL of an environment's writable layer (legacy package seeding,
    /// diagnostics). Nil for unknown environments.
    func layerURL(for environmentID: String) async -> URL? {
        guard let registry = lock.withLock({ registry }) else { return nil }
        return await registry.layerURL(for: environmentID)
    }

    /// Starts an owned project in the shared runtime. CPU and memory come
    /// exclusively from the durable global configuration, never an IDE run.
    @discardableResult
    func startLinuxGuest(id: String, taskID: String? = nil, runID: UUID? = nil) async throws -> Bool {
        guard let service = currentLinuxCommandService(),
              let guests = service as? any LinuxGuestControlling else {
            throw FloeError.invalidConfiguration(String(localized: "environment.backend.image_store_unavailable"))
        }
        guard await service.ownsLinuxEnvironment(environmentID: id) else { return false }
        if await guests.guestIsRunning(environmentID: id) { return true }
        _ = try await guests.startGuest(environmentID: id, taskID: taskID)
        await LinuxPortForwardCenter.shared.applyRules(environmentID: id)
        return true
    }

    /// Shared lazy activation for shell sessions, services and package work.
    /// Existing project ownership is preserved when a project is already running.
    func activateLinuxGuest(id: String, taskID: String? = nil, runID: UUID? = nil) async throws {
        guard let service = currentLinuxCommandService() else {
            throw FloeError.invalidConfiguration(String(localized: "environment.backend.image_store_unavailable"))
        }
        if let taskID {
            try await ensureRunningOwnedByRun(environmentID: id, ownerRunID: taskID, service: service)
        } else {
            try await LinuxGuestActivator.ensureRunning(
                environmentID: id, guests: service,
                controller: service as? any LinuxGuestControlling,
                onColdStart: { _ in }
            )
        }
        await LinuxPortForwardCenter.shared.applyRules(environmentID: id)
    }

    /// Tool-owned cold start: same contract as `LinuxGuestActivator` (honest
    /// errors after a real cold start) plus the
    /// logical-run ownership the guest session records for the arbiter's
    /// scoped transient release.
    private func ensureRunningOwnedByRun(
        environmentID: String,
        ownerRunID: String,
        service: any LinuxCommandRunning
    ) async throws {
        guard await service.ownsLinuxEnvironment(environmentID: environmentID) else {
            throw LinuxGuestError.notOwned(environmentID: environmentID)
        }
        // An already-running guest keeps its existing ownership: activating
        // for a tool never silently re-owns a guest someone else (or the
        // user) started.
        if await service.supports(environmentID: environmentID) { return }
        guard let controller = service as? any LinuxGuestControlling else {
            throw LinuxGuestError.notRunning(environmentID: environmentID)
        }
        let started = try await controller.startGuest(environmentID: environmentID, taskID: ownerRunID)
        guard started else {
            throw LinuxGuestError.notOwned(environmentID: environmentID)
        }
    }

    /// Every Linux-required entry point (shell, guest Python, local services,
    /// apt/node/pip commands) goes through this: activate, and when the only
    /// obstacle is a missing/unverified image run the same preparation flow
    /// the model tool uses, then activate once more. Callers therefore never
    /// need tools.list, an explicit prepareLinux decision or a separate
    /// download step; the user sees the shared, cancellable install job.
    func activateLinuxGuestWithPreparation(
        id: String,
        cancellation: CancellationToken? = nil
    ) async throws {
        do {
            try await activateLinuxGuest(id: id)
        } catch let error as LinuxGuestError {
            guard case .imageNotQualified = error else { throw error }
            let token = cancellation ?? CancellationToken()
            _ = try await prepareLinuxEnvironment(cancellation: token)
            try await activateLinuxGuest(id: id)
        }
    }

    /// First environment record configured with the Linux backend, if any.
    /// Used by UI that must attach the shared component card to one real
    /// environment instead of inventing a guest state.
    func firstLinuxEnvironmentID() async -> String? {
        guard let reports = try? await environmentReports() else { return nil }
        return reports.first { $0.record.effectiveExecutionBackend == .linuxVM && $0.record.state != .deleting }?.id
    }

    /// Real guest status for the execution-environment screen. nil when this
    /// build/service cannot answer for the id.
    func linuxGuestStatus(id: String?) async -> LinuxGuestStatus? {
        guard let id, let guests = currentLinuxCommandService() as? any LinuxGuestControlling else { return nil }
        return await guests.guestStatus(environmentID: id)
    }

    /// Explicit stop entry for the settings screen. Honest no-op when the
    /// controller is unavailable; the caller re-reads the real status after.
    func stopLinuxGuest(id: String) async {
        guard let guests = currentLinuxCommandService() as? any LinuxGuestControlling else { return }
        await guests.stopGuest(environmentID: id)
        // The engine drops the VM's forwards with it; clear the applied view
        // but keep the durable rules.
        await LinuxPortForwardCenter.shared.guestStopped(environmentID: id)
        // Covers the environment card and install card: both stop through
        // this entry. A quarantined survivor is not reported as ended.
        await reportLinuxRuntimeEndedIfStopped(guests, environmentID: id)
    }

    /// Runs one command inside the environment's Linux guest with exactly the
    /// argv the caller supplies: no command-name or argument rewriting. An
    /// owned-but-stopped guest is started on demand (lazy activation); a
    /// start failure surfaces the engine's honest reason.
    func runLinuxCommand(
        id: String,
        argv: [String],
        timeout: TimeInterval = 300,
        maxOutputBytes: Int = 256 * 1024,
        cancellation: CancellationToken? = nil
    ) async throws -> LinuxCommandResult {
        guard !argv.isEmpty else {
            throw FloeError.validationFailed(String(localized: "environment.packages.linux.command_missing"))
        }
        guard let service = currentLinuxCommandService() else {
            throw FloeError.validationFailed(String(localized: "environment.packages.linux.guest_not_running"))
        }
        do {
            try await activateLinuxGuestWithPreparation(id: id, cancellation: cancellation)
        } catch {
            throw FloeError.validationFailed(error.localizedDescription)
        }
        return try await service.run(
            environmentID: id,
            argv: argv,
            workingDirectory: nil,
            standardInput: nil,
            timeout: timeout,
            maxOutputBytes: maxOutputBytes,
            cancellation: cancellation
        )
    }

    func registerCommands(in commandRegistry: FloeShellCommandRegistry) {
        lock.lock()
        let envCommand = self.envCommand
        let aptEngine = self.aptEngine
        let contextProvider = self.contextProvider
        lock.unlock()

        commandRegistry.register("floe-env") { arguments, stdout, stderr in
            if arguments.first == "backend" {
                let result = await FloePlatformServices.shared.runBackendCommand(arguments: arguments)
                FloeShellWrite(result.exitCode == 0 ? stdout : stderr, result.output + "\n")
                return result.exitCode
            }
            if arguments.first == "image" {
                let result = await FloePlatformServices.shared.runImageCommand(arguments: arguments)
                FloeShellWrite(result.exitCode == 0 ? stdout : stderr, result.output + "\n")
                return result.exitCode
            }
            guard let envCommand else {
                FloeShellWrite(stderr, "floe-env: container support is not configured in this build\n")
                return 1
            }
            let result = await envCommand.run(arguments)
            FloeShellWrite(stdout, result.output + "\n")
            return result.exitCode ?? 0
        }

        registerPythonPackageCommands(in: commandRegistry)
        registerNodeCommands(in: commandRegistry)
        registerMediaCommands(in: commandRegistry)
        registerLinuxPackageCommands(in: commandRegistry, aptEngine: aptEngine, contextProvider: contextProvider)

    }

    /// apt/dpkg command names mean real Linux distribution packages only.
    /// When the shell's environment is a Linux guest backed by the injected
    /// runner, argv is forwarded to the guest verbatim. Otherwise the apt
    /// family fails honestly (no Linux environment), while dpkg/dpkg-deb keep
    /// their reviewed host-side data-only archive operations through
    /// PackagesCLI. WASM, Python and Node never resolve here.
    private func registerLinuxPackageCommands(
        in commandRegistry: FloeShellCommandRegistry,
        aptEngine: AptEngine?,
        contextProvider: (@Sendable () async -> PackagesCLI.Context?)?
    ) {
        let cli = aptEngine.flatMap { engine in
            contextProvider.map { PackagesCLI(engine: engine, contextProvider: $0) }
        }
        for name in LinuxShellCommandRouter.routedCommandNames {
            commandRegistry.register(name) { arguments, stdout, stderr in
                let invocation = FloeShellCommandRegistry.shared.context
                // Lazy activation plus first-use preparation: an owned guest
                // is started on demand, and a missing/unverified image runs
                // the same shared download flow the model tool uses. A
                // failure is printed with the command name instead of being
                // flattened into "not running".
                if let environmentID = invocation?.environment?.id,
                   await FloePlatformServices.shared.linuxEnvironmentOwned(id: environmentID) {
                    do {
                        try await FloePlatformServices.shared.activateLinuxGuestWithPreparation(
                            id: environmentID,
                            cancellation: invocation?.cancellation
                        )
                    } catch {
                        FloeShellWrite(stderr, "\(name): \(error.localizedDescription)\n")
                        return 127
                    }
                }
                let router = LinuxShellCommandRouter(service: FloePlatformServices.shared.currentLinuxCommandService())
                if let result = await router.runIfSupported(
                    command: name,
                    arguments: arguments,
                    environmentID: invocation?.environment?.id,
                    workingDirectory: invocation?.workingDirectory.path,
                    cancellation: invocation?.cancellation
                ) {
                    if !result.stdout.isEmpty { FloeShellWrite(stdout, result.stdout.hasSuffix("\n") ? result.stdout : result.stdout + "\n") }
                    if !result.stderr.isEmpty { FloeShellWrite(stderr, result.stderr.hasSuffix("\n") ? result.stderr : result.stderr + "\n") }
                    return result.exitCode
                }
                // A Linux-backed environment must never fall back to host-side
                // layer writes: its package state lives inside the guest. Only
                // non-Linux environments keep the reviewed data-only archive
                // operations of PackagesCLI.
                let ownedByLinux = await FloePlatformServices.shared.linuxEnvironmentOwned(id: invocation?.environment?.id)
                if name == "dpkg" || name == "dpkg-deb", !ownedByLinux, let cli {
                    // Host-side reviewed data-only .deb operations (extract,
                    // inspect, build, data-package install into an environment
                    // layer). Executable payloads are refused inside PackagesCLI.
                    let result = await cli.run(command: name, arguments: arguments,
                        cancellation: invocation?.cancellation)
                    if !result.output.isEmpty {
                        let newline = result.output.hasSuffix("\n") ? "" : "\n"
                        FloeShellWrite(result.exitCode == 0 ? stdout : stderr, result.output + newline)
                    }
                    return result.exitCode
                }
                let unavailable = ownedByLinux
                    ? LinuxShellCommandRouter.linuxNotRunningOutput(command: name)
                    : LinuxShellCommandRouter.linuxRequiredOutput(command: name)
                FloeShellWrite(stderr, unavailable.stderr + "\n")
                return unavailable.exitCode
            }
        }
    }

    private func registerPythonPackageCommands(in registry: FloeShellCommandRegistry) {
        let manager = lock.withLock { languageManagement }
        for name in ["pip", "pip3"] {
            registry.register(name) { arguments, stdout, stderr in
                do {
                    guard let manager, let context = FloeShellCommandRegistry.shared.context, let environment = context.environment else {
                        throw FloeError.invalidConfiguration(FloeL10n.l("execution.floe_platform_services.the_current_shell_is_not_bound"))
                    }
                    let operation = try ManagedPythonPackageSpecParser.parseShell(arguments: Array(arguments.dropFirst()))
                    let output = try await manager.pythonFromShell(environment: environment, operation: operation, cancellation: context.cancellation)
                    if !output.isEmpty { FloeShellWrite(stdout, output.hasSuffix("\n") ? output : output + "\n") }
                    return 0
                } catch is CancellationError { return 130 }
                catch { FloeShellWrite(stderr, "\(name): \(error.localizedDescription)\n"); return 1 }
            }
        }
    }

    // MARK: - Node

    /// node/npm/npx/pnpm/pnpx/yarn run inside the task environment's Linux
    /// guest (Phase 2: the nodejs-mobile runtime left the app). Package
    /// changes go through the environment's managed guest transaction;
    /// everything else runs the guest's real CLI with the environment prefix
    /// on PATH/NODE_PATH and the workspace cwd mapped through the 9p shares.
    /// A native-backend environment gets the honest "Linux backend required"
    /// answer — there is no host Node to fall back to.
    private func registerNodeCommands(in commandRegistry: FloeShellCommandRegistry) {
        let languageManagement = lock.withLock { self.languageManagement }
        for name in ["node", "npm", "npx", "pnpm", "pnpx", "yarn"] {
            commandRegistry.register(name) { arguments, stdout, stderr in
                guard let context = FloeShellCommandRegistry.shared.context else {
                    FloeShellWrite(stderr, "\(name): no workspace is attached\n")
                    return 2
                }
                let userArguments = Array(arguments.dropFirst())
                if let manager = NodePackageManager(rawValue: name) {
                    do {
                        if let change = try NodePackageManagerPolicy.shellChange(arguments: userArguments,
                            directory: context.workingDirectory, workspace: context.rootURL) {
                            guard let languageManagement, let environment = context.environment else {
                                throw FloeError.invalidConfiguration(FloeL10n.l("execution.floe_platform_services.the_current_shell_is_not_bound"))
                            }
                            // The shell command named its manager explicitly.
                            // The configured environment default and the
                            // project's lock are automatic-selection hints
                            // for the UI/agent path; they must not silently
                            // substitute a different manager here, so
                            // `npm install` stays npm even in a pnpm project.
                            let selected = try NodePackageManagerPolicy.resolve(
                                .explicit(manager), workspace: context.rootURL)
                            let output = try await languageManagement.changeNodeFromShell(environment: environment,
                                change: change, manager: selected, cancellation: context.cancellation)
                            if !output.isEmpty { FloeShellWrite(stdout, output + "\n") }
                            return 0
                        }
                    } catch is CancellationError { return 130 }
                    catch { FloeShellWrite(stderr, "\(name): \(error.localizedDescription)\n"); return 1 }
                }
                guard let environment = context.environment else {
                    FloeShellWrite(stderr, "\(name): no environment is attached\n")
                    return 2
                }
                guard let service = self.currentLinuxCommandService(),
                      await service.ownsLinuxEnvironment(environmentID: environment.id) else {
                    FloeShellWrite(stderr, "\(name): Node.js runs inside this environment's Linux guest; select the Linux backend for this environment (Settings → Execution) and install the Linux component\n")
                    return 127
                }
                do {
                    try await self.activateLinuxGuestWithPreparation(
                        id: environment.id,
                        cancellation: context.cancellation
                    )
                } catch {
                    FloeShellWrite(stderr, "\(name): \(error.localizedDescription)\n")
                    return 127
                }
                let node: LinuxGuestNodeEnvironment
                do {
                    node = try await LinuxGuestNodeProvisioner.shared.ensure(
                        environmentID: environment.id,
                        runner: service,
                        cancellation: context.cancellation
                    )
                } catch is CancellationError {
                    return 130
                } catch {
                    FloeShellWrite(stderr, "\(name): \(error.localizedDescription)\n")
                    return 127
                }
                if name == "yarn" {
                    // yarn is not part of the guest's base distribution.
                    FloeShellWrite(stderr, "yarn: not bundled with the guest; install yarn in this environment (npm i -g yarn) or use npm/pnpm\n")
                    return 127
                }
                // pnpm is an optional guest manager; say so honestly when the
                // guest does not expose it.
                let executable: String
                switch name {
                case "node": executable = node.nodePath
                case "npm": executable = node.npmPath
                case "npx":
                    executable = node.npmPath.replacingOccurrences(of: "/npm$", with: "/npx")
                case "pnpm", "pnpx":
                    guard let pnpm = node.pnpmPath else {
                        FloeShellWrite(stderr, "\(name): pnpm is not installed in this Linux environment; install it with apt/npm or use npm\n")
                        return 127
                    }
                    executable = name == "pnpx" ? pnpm.replacingOccurrences(of: "/pnpm$", with: "/pnpx") : pnpm
                default:
                    executable = node.nodePath
                }
                let variables: [String: String] = [
                    "PATH": ([node.pathDirectory, LinuxGuestNodeEnvironment.guestBin]
                        + [LinuxGuestPythonEnvironment.guestVenvPath + "/bin", LinuxGuestNodeEnvironment.defaultGuestPath]).joined(separator: ":"),
                    "NODE_PATH": LinuxGuestNodeEnvironment.guestNodeModules,
                    "HOME": LinuxGuestMountPoint.environment + "/home",
                    "TMPDIR": LinuxGuestWritablePaths.tmp,
                    "TMP": LinuxGuestWritablePaths.tmp,
                    "TEMP": LinuxGuestWritablePaths.tmp,
                    "XDG_CACHE_HOME": LinuxGuestWritablePaths.xdgCache,
                    "npm_config_cache": LinuxGuestWritablePaths.npmCache,
                    "CI": "1",
                    "FLOE_ENVIRONMENT_ID": environment.id
                ]
                if name == "yarn" {
                    FloeShellWrite(stderr, "yarn: not bundled with the guest; install yarn in this environment (npm i -g yarn) or use npm/pnpm\n")
                    return 127
                }
                var argv: [String] = ["env"]
                argv.append(contentsOf: LinuxGuestEnvironmentEncoding.argv(variables) ?? [])
                argv.append(executable)
                argv.append(contentsOf: userArguments)
                let workingDirectory = await (service as? any LinuxGuestPathMapping)?
                    .linuxGuestPathMap(environmentID: environment.id)
                    .flatMap { $0.guestPath(forHostPath: context.workingDirectory.path) }
                if context.workingDirectory.path != context.rootURL.path, workingDirectory == nil {
                    FloeShellWrite(stderr, "\(name): the working directory is outside this environment's shared folders\n")
                    return 2
                }
                var standardInput: String?
                if let input = FloeShellCommandRegistry.input, !input.isTerminal {
                    guard let value = await input.readAsync(cancellation: context.cancellation) else {
                        if context.cancellation.isCancelled { return 130 }
                        FloeShellWrite(stderr, "\(name): stdin exceeds 256 KiB or could not be read\n")
                        return 2
                    }
                    standardInput = value
                }
                do {
                    let result = try await service.run(
                        environmentID: environment.id,
                        argv: argv,
                        workingDirectory: workingDirectory,
                        standardInput: standardInput,
                        timeout: 300,
                        maxOutputBytes: 256 * 1024,
                        cancellation: context.cancellation
                    )
                    if !result.stdout.isEmpty { FloeShellWrite(stdout, result.stdout.hasSuffix("\n") ? result.stdout : result.stdout + "\n") }
                    if !result.stderr.isEmpty { FloeShellWrite(stderr, result.stderr.hasSuffix("\n") ? result.stderr : result.stderr + "\n") }
                    return result.exitCode
                } catch FloeError.cancelled {
                    return 130
                } catch {
                    FloeShellWrite(stderr, "\(name): \(error.localizedDescription)\n")
                    return 1
                }
            }
        }
    }

    // MARK: - Media command bridges

    private func registerMediaCommands(in commandRegistry: FloeShellCommandRegistry) {
        #if canImport(AVFoundation)
        commandRegistry.register("ffprobe") { arguments, stdout, stderr in
            guard let context = FloeShellCommandRegistry.shared.context else {
                FloeShellWrite(stderr, "ffprobe: no workspace is attached\n")
                return 2
            }
            let path = arguments.dropFirst().last { !$0.hasPrefix("-") }
            guard let path else {
                FloeShellWrite(stderr, "usage: ffprobe <file>\n")
                return 2
            }
            do {
                let renderer = MediaRenderer(rootProvider: { context.rootURL })
                let report = try await renderer.inspect(path: path)
                FloeShellWrite(stdout, report.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n")
                return 0
            } catch {
                FloeShellWrite(stderr, "ffprobe: \(error.localizedDescription)\n")
                return 1
            }
        }
        commandRegistry.register("ffmpeg") { arguments, stdout, stderr in
            _ = arguments
            FloeShellWrite(stderr, """
            ffmpeg: this build uses the native media engine instead of the FFmpeg CLI.
            Use the video.* and audio.* tools with explicit parameters:
              video.inspect / video.edit / video.transcode / video.remux
              video.extractFrames / video.thumbnail / video.interpolate / video.superResolution
              audio.inspect / audio.edit
            Run media.capabilities first to see what this device supports. Missing parameters never default.

            """)
            _ = stdout
            return 1
        }
        #endif
    }

    /// Media commands are registered lazily because the renderer needs the
    /// current workspace root, which changes per run.
    func makeMediaRenderer(rootProvider: @escaping @Sendable () -> URL?) -> MediaRenderer? {
        #if canImport(AVFoundation)
        return MediaRenderer(rootProvider: rootProvider)
        #else
        return nil
        #endif
    }

    /// Model artifacts visible to `media.capabilities` (installed + available).
    func modelReport() async -> (installed: [MediaCapabilities.Model], available: [MediaCapabilities.Model]) {
        (( [], [] ))
    }
}
