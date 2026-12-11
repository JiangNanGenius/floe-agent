// FloeApp — authoritative Linux component card for Settings and Terminal.
//
// One view model derives `LinuxGuestInstallState` from verified facts
// (image install/digest, per-environment guest runtime, the shared
// cancellable download job) and exposes the download/cancel/start/stop/
// repair actions. A verified installed or running guest can never render
// the download card: the derivation lives in FloeExecution and is unit
// tested there (`LinuxInstallStateDerivationTests`).

import SwiftUI
import FloeExecution
import FloeTools

import FloeCore
@MainActor
final class LinuxImageInstallModel: ObservableObject {
    static func confirmationRequiresMissingDiskWarning(_ issue: LinuxResidentImageResolutionError?) -> Bool {
        issue == .missingDisk
    }
    static func mayOfferPreservingRebuild(_ issue: LinuxResidentImageResolutionError?) -> Bool {
        issue != .missingDisk
    }
    private let requestedImageID: String?
    @Published private(set) var imageID: String
    @Published private(set) var state: LinuxGuestInstallState = .storageInitializing
    @Published private(set) var sizeBytes: Int64?
    @Published private(set) var probingSize = true
    /// The image-level verification issue, kept so the repair action knows a
    /// re-verify/repair-image sequence is required instead of starting a guest.
    @Published private(set) var imageIssue: LinuxImageVerificationIssue?
    @Published private(set) var resolutionIssue: LinuxResidentImageResolutionError?
    @Published private(set) var rebuilding = false
    @Published private(set) var recoveryError: String?
    @Published private(set) var recoveryNotice: String?
    @Published private(set) var recoveryCancelling = false
    @Published private(set) var identityRepairTicket: LinuxResidentRepairTicket?
    private var recoveryCancellation: CancellationToken?

    var canRebuildPreservingData: Bool {
        requestedImageID == nil &&
            Self.mayOfferPreservingRebuild(resolutionIssue) &&
            (identityRepairTicket != nil || resolutionIssue?.permitsPreservingRebuild == true || canUpgradeKnownOldImage)
    }
    /// A valid retained disk stays pinned to its original component. A plain
    /// re-download repairs that old image and cannot add newer screen/service
    /// capabilities; only an explicit preserving replacement switches the
    /// active disk while retaining the complete old one for recovery.
    var canUpgradeKnownOldImage: Bool {
        guard requestedImageID == nil,
              !imageID.isEmpty,
              imageID != LinuxGuestImageDistributionCatalog.defaultImageID,
              LinuxGuestImageDistributionCatalog.entry(id: imageID) != nil else { return false }
        if let resolutionIssue {
            // A v1 origin whose exact reviewed predecessor is v2 remains a
            // known old disk even if that v2 component is currently absent.
            // Do not force a download of v2 before offering the explicit
            // preserving replacement with the current component.
            guard resolutionIssue.recoverableImageID == imageID else { return false }
            if case .imageRepairRequired = state { return true }
            return false
        }
        switch state {
        case .running, .installedStopped, .updateAvailable: return true
        default: return false
        }
    }
    var recoveryJobID: String { FloePlatformServices.residentRecoveryJobID }
    var recoveryRunning: Bool { rebuilding || jobs.running.contains(recoveryJobID) }
    var currentImageJobID: String { Self.jobPrefix + LinuxGuestImageDistributionCatalog.defaultImageID }
    var currentImageDownloadRunning: Bool { jobs.running.contains(currentImageJobID) }
    var canStartPreservingRebuild: Bool {
        canRebuildPreservingData && !recoveryRunning && !running && !currentImageDownloadRunning
    }
    /// Immediate local feedback after a cancel request, until the shared job
    /// task actually unwinds and reports its terminal state.
    @Published private(set) var cancelling = false
    /// True while the explicit re-verify action reads the installed bytes
    /// (which can hash a large disk); the card disables a second tap instead
    /// of silently starting a second full read.
    @Published private(set) var reverifying = false
    /// One-shot success signal for the owner's `onInstalled` continuation:
    /// set only when THIS image's shared job transitioned from running to
    /// finished with a real-file verified status, never for an unrelated job
    /// revision. Consumed exactly once.
    @Published private(set) var completedInstall = false

    private var didProbe = false
    private var environmentIDHint: String?
    private var refreshTask: Task<Void, Never>?
    /// Bumped by every refresh start: a reload that was superseded mid-flight
    /// (a newer refresh, or this task was cancelled) must never publish its
    /// facts over the newer read.
    private var refreshGeneration = 0
    private var completionGate = LinuxGuestInstallCompletionGate()

    static let jobPrefix = "linux-image:"
    var jobID: String { Self.jobPrefix + imageID }

    /// nil follows the resident origin; a supplied id remains an explicit
    /// image download/repair choice and never changes that origin.
    init(imageID: String? = nil) {
        self.requestedImageID = imageID
        self.imageID = imageID ?? ""
    }

    private func selectedImageID() async throws -> String {
        if let requestedImageID { return requestedImageID }
        return try await FloePlatformServices.shared.activeLinuxImageID()
    }

    private func acceptImageID(_ id: String) {
        resolutionIssue = nil
        guard imageID != id else { return }
        imageID = id
        didProbe = false
        sizeBytes = nil
        probingSize = true
        completedInstall = false
        completionGate = LinuxGuestInstallCompletionGate()
    }

    private func showResolutionFailure(_ error: Error) {
        resolutionIssue = error as? LinuxResidentImageResolutionError
        let recoverable = resolutionIssue?.recoverableImageID
        imageID = recoverable ?? ""
        imageIssue = nil
        completedInstall = false
        probingSize = false
        if recoverable != nil {
            state = .imageRepairRequired(transient: false, message: error.localizedDescription)
        } else {
            state = .repairRequired(environmentID: environmentIDHint, message: error.localizedDescription)
        }
    }

    var running: Bool { jobs.running.contains(jobID) }
    var failed: Bool { jobs.failures.contains(jobID) }
    var fraction: Double? { jobs.fractions[jobID] }
    /// Live service-reported phase of THIS image's job, nil when no phase was
    /// reported yet. Read live from the shared jobs object so the card does
    /// not need a full state reload to display it.
    var phase: LinuxGuestImageTransferPhase? { jobs.phases[jobID] }
    var message: String? { jobs.messages[jobID] }

    private var jobs: EnvironmentPackageJobs { .shared }

    func probeOnce() async {
        guard identityRepairTicket == nil else { return }
        guard !didProbe else { return }
        do {
            acceptImageID(try await selectedImageID())
            didProbe = true
            sizeBytes = await LinuxGuestImageHTTPDownloader.probePinnedArchiveBytes(imageID: imageID)
            probingSize = false
        } catch {
            guard !Task.isCancelled else { return }
            showResolutionFailure(error)
        }
    }

    /// Re-reads every fact and derives the single state. `environmentIDHint`
    /// is the environment the terminal is attached to, if known; the model
    /// otherwise finds the first Linux-backend environment itself.
    ///
    /// An internal refresh (a shared-jobs revision notification) passes no
    /// hint and must NOT forget which environment this card was attached to:
    /// only an explicit hint — a new attachment — updates the identity.
    func refresh(environmentIDHint: String? = nil) async {
        if recoveryRunning { recoveryError = nil; recoveryNotice = nil }
        if let environmentIDHint {
            self.environmentIDHint = environmentIDHint
        }
        await beginRefresh().value
    }

    func retryStorage() async {
        await beginRefresh().value
    }

    /// Cancels the previous refresh, bumps the generation and starts the new
    /// read. Awaiting the returned task keeps the owner's ordering contract
    /// (refresh-then-observe) intact.
    @discardableResult
    private func beginRefresh() -> Task<Void, Never> {
        refreshTask?.cancel()
        refreshGeneration += 1
        let generation = refreshGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            await self.reload(generation: generation)
        }
        refreshTask = task
        return task
    }

    /// Consumes the one-shot completion signal. The owner calls this after
    /// its own refresh; a stale/unrelated revision can never trigger it.
    func consumeCompletedInstall() -> Bool {
        guard completedInstall else { return false }
        completedInstall = false
        return true
    }

    private func reload(generation: Int) async {
        // True while this read is still the card's latest request: the image
        // status read observes task cancellation, but the follow-on queries
        // do not; every publication passes this guard so a superseded reload
        // can never overwrite the newer state.
        func isCurrent() -> Bool {
            generation == refreshGeneration && !Task.isCancelled
        }

        let services = FloePlatformServices.shared
        // Loading vs permanent unavailable: try the bounded recoverable init
        // first so a transient assembly-time failure becomes usable.
        if !services.linuxGuestImageStorageAvailable() {
            guard isCurrent() else { return }
            state = .storageInitializing
            let initialized = await services.ensureLinuxImageService()
            guard initialized else {
                guard isCurrent() else { return }
                state = .storageUnavailable
                imageIssue = nil
                return
            }
        }
        if requestedImageID == nil {
            do {
                let ticket = try await services.residentIdentityRepairTicket()
                guard isCurrent() else { return }
                identityRepairTicket = ticket
                if ticket != nil {
                    imageID = ""
                    resolutionIssue = nil
                    imageIssue = nil
                    state = .repairRequired(environmentID: environmentIDHint,
                        message: IDELanguageRunText.t("无法确认当前运行盘，请保留旧环境并重建。", "The current runtime disk could not be verified. Retain it and rebuild the environment."))
                    return
                }
            } catch {
                guard isCurrent() else { return }
                identityRepairTicket = nil
                showResolutionFailure(error)
                return
            }
        }
        do {
            let selected = try await selectedImageID()
            guard isCurrent() else { return }
            acceptImageID(selected)
        } catch {
            guard isCurrent() else { return }
            showResolutionFailure(error)
            return
        }
        // The status read hashes real image bytes when the success
        // fingerprint is stale; without the caller's cancel signal a
        // superseded refresh (every jobs/running change starts a new one)
        // would hold the storage-initializing spinner until the whole disk
        // was read. Cancellation aborts the read and leaves the last
        // published state for the newer refresh to replace; any other read
        // failure settles to the retryable unavailable state instead of the
        // spinner (the service maps real I/O to typed issues, so this is the
        // defensive last net — nonthrowing reload must still publish).
        let imageStatus: LinuxGuestImageInstallationService.ImageStatus?
        do {
            imageStatus = try await services.linuxImageStatus(
                id: imageID, isCancelled: { Task.isCancelled }
            )
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent() else { return }
            state = .storageUnavailable
            imageIssue = nil
            return
        }
        let updateDetail = await services.linuxComponentUpdateNeeded(id: imageID)
        // `??` takes an autoclosure, so the asynchronous lookup has to be
        // awaited into a local value before the fallback is chosen.
        let environmentID: String?
        if let environmentIDHint {
            environmentID = environmentIDHint
        } else {
            environmentID = await services.firstLinuxEnvironmentID()
        }
        let guestStatus = await services.linuxGuestStatus(id: environmentID)

        // Publication guard: the queries above cannot observe cancellation,
        // so a refresh superseded during them must drop its result here
        // instead of publishing stale facts over the newer read.
        guard isCurrent() else { return }

        let runningNow = running
        let failedNow = failed
        // This image's own job success transition: running → finished with
        // the image really verified. A revision for any other job never sets
        // it, and a cancellation or failure never does.
        let verifiedNow = imageStatus?.installed == true && imageStatus?.verificationIssue == nil
        if completionGate.observe(running: runningNow, failed: failedNow, verified: verifiedNow) {
            completedInstall = true
        }

        var facts = LinuxGuestInstallFacts()
        facts.storageAvailable = true
        facts.imageInstalled = imageStatus?.installed ?? false
        facts.imageVerificationIssue = imageStatus?.verificationIssue
        facts.imageDistributable = imageStatus?.distributable ?? false
        facts.componentUpdateDetail = updateDetail
        facts.guestEnvironmentID = environmentID
        facts.guestRunning = guestStatus?.running ?? false
        facts.guestLastError = guestStatus?.lastError
        facts.guestDiskResizeFailure = guestStatus?.diskResizeFailure
        facts.downloadRunning = runningNow
        facts.downloadFraction = fraction
        facts.downloadCancelling = runningNow && (cancelling
            || message?.contains(FloeL10n.l("terminal.linux_image_install_card.cancel")) == true || message?.contains("ancell") == true)
        facts.downloadFailureMessage = failedNow ? message : nil
        imageIssue = imageStatus?.verificationIssue
        state = LinuxGuestInstallStateDerivation.state(from: facts)
        if !runningNow { cancelling = false }
        // The status read settled: any first-preparation pass this read
        // waited on has finished; clear the recovery-stage progress line.
        jobs.reportLinuxStorageStage(nil)
    }

    // MARK: actions

    func redownloadOriginalImage() {
        guard !imageID.isEmpty, !running else { return }
        let selected = imageID
        recoveryError = nil
        Task {
            do { try await FloePlatformServices.shared.redownloadLinuxImage(imageID: selected) }
            catch { recoveryError = error.localizedDescription }
            await refresh()
        }
    }

    func rebuildPreservingData(confirmedTicket: LinuxResidentRepairTicket?, confirmedIssue: LinuxResidentImageResolutionError?) {
        guard canStartPreservingRebuild else { return }
        let repairTicket = confirmedTicket
        // A refresh while the confirmation was open cannot retarget it.
        guard repairTicket == identityRepairTicket, confirmedIssue == resolutionIssue else {
            recoveryError = IDELanguageRunText.t("环境已变化，请重新检查后确认。", "The environment changed. Check it and confirm again.")
            return
        }
        rebuilding = true
        recoveryNotice = nil; recoveryCancelling = false
        recoveryError = nil
        let cancellation = CancellationToken()
        recoveryCancellation = cancellation
        Task {
            var notice: String?
            var failure: String?
            do {
                try await FloePlatformServices.shared.rebuildLinuxRuntimePreservingData(cancellation: cancellation, repairTicket: repairTicket)
                notice = String(localized: "execution.runtime_rebuild.complete")
            } catch is CancellationError { notice = String(localized: "envmgr.job_cancelled") }
            catch { failure = error.localizedDescription }
            // Keep this operation visible until the installed state has
            // been read back, then publish its real outcome.
            await refresh()
            recoveryNotice = notice
            recoveryError = failure
            recoveryCancellation = nil
            rebuilding = false; recoveryCancelling = false
        }
    }

    func cancelPreservingRecovery() {
        recoveryCancelling = true
        recoveryCancellation?.cancel()
        jobs.cancel(id: recoveryJobID)
    }

    func startDownload() {
        guard !imageID.isEmpty else { Task { await refresh() }; return }
        // Runs the same shared, cancellable job as automatic first-use
        // preparation; concurrent callers share one download.
        cancelling = false
        Task {
            do {
                try await FloePlatformServices.shared.repairLinuxImage(imageID: imageID)
            } catch {
                // The shared job records the failure message; the card's
                // derived state shows it next to the verification reason.
            }
            await refresh()
        }
        Task { await refresh() }
    }

    func cancelDownload() {
        guard !imageID.isEmpty else { return }
        // Immediate feedback, then the real cancellation path: the shared
        // job's owner token and the in-flight install task are both
        // signalled, so the download/extraction/hash stops at its next
        // checkpoint and a partial candidate is never promoted. The reload
        // makes the cancelling state visible without waiting for a revision,
        // which only fires when the job actually ends.
        cancelling = true
        FloePlatformServices.shared.cancelLinuxImagePreparation(imageID: imageID)
        Task { await refresh() }
    }

    @Published private(set) var startingGuest = false

    func startGuest(environmentID: String?) async {
        guard !startingGuest else { return }
        startingGuest = true
        defer { startingGuest = false }
        do {
            let id: String
            if let environmentID {
                id = environmentID
            } else if let found = await FloePlatformServices.shared.firstLinuxEnvironmentID() {
                id = found
            } else {
                // No Linux environment exists yet; first use still flows
                // through the shared preparation entry.
                _ = try await FloePlatformServices.shared.prepareLinuxEnvironment(cancellation: CancellationToken())
                await refresh()
                return
            }
            try await FloePlatformServices.shared.activateLinuxGuestWithPreparation(id: id)
        } catch {
            // Keep the honest message visible in the card's repair state.
        }
        await refresh()
    }

    func stopGuest(environmentID: String) async {
        await FloePlatformServices.shared.stopLinuxGuest(id: environmentID)
        await refresh()
    }

    /// First recovery step: re-verify the installed image without a download.
    /// A transient file I/O condition may clear; the card then shows the
    /// normal installed state. The flag stays published so the card can show
    /// the check is running instead of accepting a second tap that would
    /// start another full hash of the same bytes.
    func reverifyImage() async {
        guard !imageID.isEmpty else { await refresh(); return }
        reverifying = true
        defer { reverifying = false }
        _ = await FloePlatformServices.shared.reverifyLinuxImage(imageID: imageID)
        await refresh()
    }

    /// Repair that persists: rebuild from verified blobs when possible,
    /// otherwise re-download the pinned image through the safe staged promote.
    /// Runs under the same shared job as a normal download, so it stays
    /// cancellable and coalesced.
    func repairImage() {
        guard !imageID.isEmpty else { Task { await refresh() }; return }
        cancelling = false
        Task {
            do {
                try await FloePlatformServices.shared.repairLinuxImage(imageID: imageID)
            } catch {
                // The shared job and the following reload surface the honest
                // message; do not fabricate success.
            }
            await refresh()
        }
    }
}

/// Renders the authoritative state. Used by both Settings and Terminal; it
/// never shows a download button for an installed or running component.
struct LinuxImageInstallCard: View {
    @State private var showsPreservingRecovery = false
    @State private var confirmedRepairTicket: LinuxResidentRepairTicket?
    @State private var confirmedResolutionIssue: LinuxResidentImageResolutionError?
    @State private var startup: LinuxSharedStartupStatus?
    @ObservedObject var model: LinuxImageInstallModel
    /// Observed directly: byte progress and the phase of the shared job live
    /// here, so the card re-renders on every service report instead of only
    /// when a full state reload happens (which previously left the bar frozen
    /// at whatever fraction the last revision carried).
    @ObservedObject private var jobs = EnvironmentPackageJobs.shared
    /// Called once after a successful install so the owner can start Linux.
    var onInstalled: (() async -> Void)? = nil
    /// Whether the card may offer a manual guest start. Settings passes
    /// false: execution prepares and leases the conversation's environment
    /// automatically, so a standalone "Start Linux guest" control there only
    /// suggests the user must boot a VM by hand before running anything.
    /// The Terminal keeps its explicit start affordance.
    var allowsManualStart: Bool = true
    /// A Form already owns row chrome and padding. Keep the same status and
    /// actions without drawing another material card inside the settings row.
    var embeddedInForm: Bool = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // The title follows the DERIVED state: a fixed "isn't installed"
            // label here rendered "未安装 Linux" even while a verified guest
            // was running (Build 240 device feedback). Only the genuine
            // not-installed states keep that wording; every other state —
            // including running and installed-stopped — carries the neutral
            // component title.
            Label(Self.title(for: model.state), systemImage: statusSymbol)
                .font(.subheadline.weight(.semibold))
            if model.canUpgradeKnownOldImage {
                Text(knownUpgradeDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if model.startingGuest, let startup {
                LinuxStartupProgressRow(status: startup)
            } else {
                content
            }
        }
        .controlSize(.small)
        .padding(embeddedInForm ? 0 : 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            if !embeddedInForm {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemGroupedBackground))
            }
        }
        .accessibilityElement(children: .contain)
        .task(id: model.startingGuest) {
            startup = nil
            guard model.startingGuest else { return }
            while !Task.isCancelled {
                let updated = await FloePlatformServices.shared.activeLinuxStartup()
                guard !Task.isCancelled else { return }
                startup = updated
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
        .confirmationDialog(preservingRecoveryTitle, isPresented: $showsPreservingRecovery, titleVisibility: .visible) {
            Button(preservingRecoveryTitle) { model.rebuildPreservingData(confirmedTicket: confirmedRepairTicket, confirmedIssue: confirmedResolutionIssue) }
            Button("action.cancel", role: .cancel) { }
        } message: {
            if LinuxImageInstallModel.confirmationRequiresMissingDiskWarning(confirmedResolutionIssue) {
                Text(IDELanguageRunText.t("当前运行盘已缺失，无法保留其中的内容。工作区文件会保留；新环境需要重新安装软件。", "The current runtime disk is missing, so its contents cannot be retained. Workspace files are kept; reinstall software in the new environment."))
            } else {
                Text("execution.runtime_rebuild.confirm")
            }
        }
        .onChange(of: EnvironmentPackageJobs.shared.revision) { _, _ in
            // Refresh first, then continue only when THIS image's own shared
            // job completed with a verified status. An unrelated package job
            // revision (or a stale pre-refresh observation) must not start a
            // guest; cancellation and failure never do.
            Task {
                await model.refresh()
                if model.consumeCompletedInstall() {
                    await onInstalled?()
                }
            }
        }
        .onChange(of: EnvironmentPackageJobs.shared.running) { _, _ in
            // A job can start outside this card (first Linux use auto-prepares
            // through the same shared job). Refresh the derived state on the
            // running transition so the card switches to its downloading
            // presentation immediately; byte updates themselves only need the
            // job object above.
            Task { await model.refresh() }
        }
    }

    private var statusSymbol: String {
        switch model.state {
        case .running, .installedStopped: "terminal"
        case .downloading, .needsDownload: "arrow.down.circle"
        case .imageRepairRequired, .repairRequired: "exclamationmark.triangle"
        case .updateAvailable: "arrow.triangle.2.circlepath"
        case .storageInitializing, .storageUnavailable: "externaldrive"
        }
    }

    private var preservingRecoveryTitle: String {
        model.canUpgradeKnownOldImage
            ? IDELanguageRunText.t("升级 Linux 环境", "Upgrade Linux environment")
            : String(localized: "execution.runtime_rebuild.title")
    }

    private var knownUpgradeDetail: String {
        let old = model.imageID.split(separator: "-").last.map(String.init) ?? "old"
        let current = LinuxGuestImageDistributionCatalog.defaultImageID
            .split(separator: "-").last.map(String.init) ?? "current"
        return FloeL10n.l("app.linux_image_install_card.older_environment_identified_component_upgrade", old, current)
    }

    @ViewBuilder
    private var content: some View {
        if model.recoveryRunning {
            if model.recoveryCancelling || jobs.isCancelling(id: model.recoveryJobID) {
                ProgressView("envmgr.cancelling")
            } else {
                LinuxRuntimeUpgradeProgress()
            }
            Button("terminal.linux_image_install_card.cancel") { model.cancelPreservingRecovery() }
                .buttonStyle(.bordered).disabled(model.recoveryCancelling || jobs.isCancelling(id: model.recoveryJobID))
        } else if model.canUpgradeKnownOldImage && model.currentImageDownloadRunning {
            ProgressView(value: jobs.fractions[model.currentImageJobID]) {
                Text(IDELanguageRunText.t("正在准备新版 Linux 环境…", "Preparing the new Linux environment…"))
            }
            .font(.caption)
        } else if model.running {
            downloadingContent(cancelling: model.cancelling)
        } else {
        if let notice = model.recoveryNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
        if let error = model.recoveryError ?? (jobs.failures.contains(model.recoveryJobID) ? jobs.messages[model.recoveryJobID] : nil) {
            Label(error, systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(FloeTheme.destructive)
        }
        switch model.state {
        case .storageUnavailable:
            Text("environment.backend.image_store_unavailable")
                .font(.caption)
                .foregroundStyle(.secondary)
            Button {
                Task { await model.retryStorage() }
            } label: {
                Label("environment.backend.retry_init", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.bordered)
            .font(.caption)
        case .storageInitializing:
            ProgressView("environment.backend.storage_initializing")
                .font(.caption)
            if let raw = jobs.linuxStorageStage,
               let stage = RuntimeV2Store.RecoveryStage(rawValue: raw) {
                Text(Self.storageStageText(stage))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        case .downloading(_, let cancelling):
            downloadingContent(cancelling: cancelling || model.cancelling)
        case .needsDownload(let failure):
            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(FloeTheme.destructive)
                    .textSelection(.enabled)
            }
            if let message = model.message, !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(model.failed ? FloeTheme.destructive : .secondary)
                    .textSelection(.enabled)
            }
            Button {
                model.startDownload()
            } label: {
                Label(model.failed
                      ? String(localized: "terminal.linux.retry")
                      : String(localized: "terminal.linux.download_start"),
                      systemImage: model.failed ? "arrow.clockwise" : "arrow.down.circle")
            }
            .buttonStyle(.borderedProminent)
            sizeRow
        case .installedStopped(let environmentID):
            Label("environment.backend.status.installed_stopped", systemImage: "checkmark.seal")
                .font(.caption)
                .foregroundStyle(.secondary)
            if allowsManualStart, let environmentID {
                Button {
                    Task { await model.startGuest(environmentID: environmentID) }
                } label: {
                    Label("environment.backend.start", systemImage: "play")
                }
                .buttonStyle(.bordered)
                .disabled(model.startingGuest)
            }
        case .updateAvailable(let environmentID, let detail):
            Label(detail ?? String(localized: "environment.backend.update_needed"),
                  systemImage: "arrow.triangle.2.circlepath")
                .font(.caption)
                .foregroundStyle(FloeTheme.pending)
            if allowsManualStart, let environmentID {
                Button {
                    Task { await model.startGuest(environmentID: environmentID) }
                } label: {
                    Label("environment.backend.update_start", systemImage: "arrow.triangle.2.circlepath")
                }
                .buttonStyle(.bordered)
                .disabled(model.startingGuest)
            }
        case .imageRepairRequired(let transient, let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(FloeTheme.destructive)
                .textSelection(.enabled)
            if transient {
                if model.reverifying {
                    ProgressView("environment.backend.reverify")
                        .font(.caption)
                } else {
                    Button {
                        Task { await model.reverifyImage() }
                    } label: {
                        Label("environment.backend.reverify", systemImage: "arrow.clockwise")
                    }
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            }
            Button {
                if model.resolutionIssue?.recoverableImageID != nil { model.redownloadOriginalImage() }
                else { model.repairImage() }
            } label: {
                if model.resolutionIssue?.recoverableImageID != nil {
                    Label("execution.runtime_redownload.title", systemImage: "arrow.down.circle")
                } else {
                    Label("environment.backend.repair_image", systemImage: "wrench.and.screwdriver")
                }
            }
            .buttonStyle(.bordered)
            .font(.caption)
        case .repairRequired(let environmentID, let message):
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(FloeTheme.destructive)
                .textSelection(.enabled)
            if model.imageID.isEmpty || model.identityRepairTicket != nil {
                if model.canStartPreservingRebuild {
                    Button {
                        confirmedRepairTicket = model.identityRepairTicket
                        confirmedResolutionIssue = model.resolutionIssue
                        showsPreservingRecovery = true
                    } label: {
                        Label("execution.runtime_rebuild.title", systemImage: "arrow.down.circle")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button {
                    Task { await model.retryStorage() }
                } label: {
                    Label("action.retry", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            } else if allowsManualStart, let environmentID {
                Button {
                    Task { await model.startGuest(environmentID: environmentID) }
                } label: {
                    Label("environment.backend.repair", systemImage: "wrench.and.screwdriver")
                }
                .buttonStyle(.bordered)
                .disabled(model.startingGuest)
            }
        case .running:
            // The owner renders the running row (stop action) outside the
            // card; the card itself shows no download/start affordance.
            Label("environment.backend.status.running", systemImage: "checkmark.seal.fill")
                .font(.caption)
                .foregroundStyle(FloeTheme.success)
            if model.running { downloadingContent(cancelling: model.cancelling) }
        }
        if model.canUpgradeKnownOldImage && model.canStartPreservingRebuild {
            Button {
                confirmedRepairTicket = model.identityRepairTicket
                confirmedResolutionIssue = model.resolutionIssue
                showsPreservingRecovery = true
            } label: {
                Label(preservingRecoveryTitle, systemImage: "arrow.up.circle")
            }
            .buttonStyle(.bordered)
        }
        }
    }

    /// Live downloading presentation. The fraction and phase come from the
    /// shared job object (observed above), not from the state snapshot: a
    /// fraction is only shown while the service reports the download phase, so
    /// "100% downloaded" can never stand in for a later verification or
    /// extraction phase. Phase changes clear the fraction in the jobs object,
    /// which is why a stale associated value is intentionally not used here.
    @ViewBuilder
    private func downloadingContent(cancelling: Bool) -> some View {
        let phase = jobs.phases[model.jobID]
        if let phase, phase != .downloading {
            ProgressView()
                .font(.caption)
            Text(Self.phaseText(phase))
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if let fraction = jobs.fractions[model.jobID] {
            ProgressView(value: fraction) {
                Text("environment.backend.image_downloading")
            }
            .font(.caption)
            Text("\(Int((fraction * 100).rounded()))%")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
        } else {
            ProgressView("environment.backend.image_downloading")
                .font(.caption)
        }
        if let transfer = jobs.transfers[model.jobID] {
            Text(Self.recoveryByteText(transfer)).font(.caption2.monospacedDigit())
        }
        Button(role: .cancel) {
            model.cancelDownload()
        } label: {
            Label("action.cancel_task", systemImage: "xmark.circle")
        }
        .font(.caption)
        .disabled(cancelling)
    }

    /// The card title follows the derived state. Only the genuine
    /// not-installed entry keeps the explicit "Linux isn't installed" wording;
    /// a verified component (running, installed-stopped, downloading, repair
    /// or update states) carries the neutral component title so the card can
    /// never label a running/installed environment as uninstalled.
    static func title(for state: LinuxGuestInstallState) -> String {
        switch state {
        case .needsDownload:
            return String(localized: "terminal.linux.title")
        case .storageInitializing, .storageUnavailable, .downloading,
             .installedStopped, .updateAvailable, .imageRepairRequired,
             .repairRequired, .running:
            return String(localized: "settings.exec.linux.section")
        }
    }

    /// Localized label for the Runtime v2 startup-recovery stage reported by
    /// the shared preparation pass. Each stage has its own catalog entry in
    /// both languages; an unknown raw id falls back to the generic
    /// storage-initializing text instead of rendering a diagnostic id.
    static func storageStageText(_ stage: RuntimeV2Store.RecoveryStage) -> String {
        switch stage {
        case .queue:
            return String(localized: "environment.backend.storage_stage.queue")
        case .leases:
            return String(localized: "environment.backend.storage_stage.leases")
        case .runtimeDirectories:
            return String(localized: "environment.backend.storage_stage.runtime_directories")
        case .preservedQuarantine:
            return String(localized: "environment.backend.storage_stage.preserved_quarantine")
        case .stagedImages:
            return String(localized: "environment.backend.storage_stage.staged_images")
        case .orphanManifests:
            return String(localized: "environment.backend.storage_stage.orphan_manifests")
        case .expandedViews:
            return String(localized: "environment.backend.storage_stage.expanded_views")
        case .templates:
            return String(localized: "environment.backend.storage_stage.templates")
        }
    }

    static func recoveryByteText(_ transfer: LinuxImageTransferSnapshot) -> String {
        let received = ByteCountFormatter.string(fromByteCount: transfer.receivedBytes, countStyle: .file)
        guard let total = transfer.totalBytes else { return received }
        return received + " / " + ByteCountFormatter.string(fromByteCount: total, countStyle: .file)
    }

    /// Localized label for the service-owned phase. Each phase has its own
    /// catalog entry in both languages, so only the active app language is
    /// shown (never inline bilingual product text).
    static func phaseText(_ phase: LinuxGuestImageTransferPhase) -> String {
        switch phase {
        case .checking:
            return String(localized: "environment.backend.image_phase.checking")
        case .reconstructing:
            return String(localized: "environment.backend.image_phase.reconstructing")
        case .downloading:
            return String(localized: "environment.backend.image_phase.downloading")
        case .verifyingArchive:
            return String(localized: "environment.backend.image_phase.verifying_archive")
        case .extracting:
            return String(localized: "environment.backend.image_phase.extracting")
        case .verifyingImage:
            return String(localized: "environment.backend.image_phase.verifying_image")
        case .finalizing:
            return String(localized: "environment.backend.image_phase.finalizing")
        case .stoppingRuntime:
            return String(localized: "execution.runtime_rebuild.phase.stopping")
        case .creatingEnvironment:
            return String(localized: "execution.runtime_rebuild.phase.creating")
        case .retainingEnvironment:
            return String(localized: "execution.runtime_rebuild.phase.retaining")
        }
    }

    @ViewBuilder
    private var sizeRow: some View {
        if model.probingSize {
            Text("terminal.linux.size_checking").font(.caption2).foregroundStyle(.secondary)
        } else if let size = model.sizeBytes {
            Text(ByteCountFormatter.string(fromByteCount: size, countStyle: .file))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }
}

struct LinuxRuntimeUpgradeProgress: View {
    @ObservedObject private var jobs = EnvironmentPackageJobs.shared

    var body: some View {
        let id = FloePlatformServices.residentRecoveryJobID
        let phase = jobs.phases[id] ?? .checking
        VStack(alignment: .leading, spacing: 4) {
            Text(LinuxImageInstallCard.phaseText(phase))
                .font(.caption)
                .foregroundStyle(.secondary)
            ProgressView(value: phase == .downloading ? jobs.fractions[id] : nil)
                .progressViewStyle(.linear)
            if phase == .downloading, let transfer = jobs.transfers[id] {
                Text(LinuxImageInstallCard.recoveryByteText(transfer))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
