// FloeApp — Execution environment settings section.
//
// SPDX-License-Identifier: MPL-2.0
//
// See docs/ARCHITECTURE_SETTINGS.md §5 row 5: JS probe (real), local
// Python/Node (Linux guest component with honest install state), remote
// Python, remote terminal counts, and the persisted execution preferences.
// Unavailable capabilities are greyed out, never faked.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import FloeCore
import FloeEnvironments
import FloeExecution
import FloeSSH
import FloePersistence

struct ExecutionEnvironmentView: View {
    @ObservedObject var center: SettingsCenter

    /// Deep links focus project details. Machine controls use the shared
    /// runtime and its own maintenance workspace.
    var initialEnvironmentID: String? = nil

    /// Explicit Linux component state for the top-level execution screen: the
    /// same App-shared install job the environment manager and the terminal
    /// empty state use, so a first-use download here is shared, cancellable
    /// and retryable rather than a second implementation.
    @State private var linuxImageModel: LinuxImageInstallModel? = LinuxImageInstallModel()
    @State private var linuxImageStatus: LinuxGuestImageInstallationService.ImageStatus?
    @State private var linuxEnvironmentID: String?
    @State private var stopEnvironmentID: String?
    @State private var stopImpact = ""
    @State private var linuxEnvironmentTitle = String(localized: "exec.linux.env_title")
    @State private var linuxGuestStatus: LinuxGuestStatus?
    @State private var linuxBusy = false
    @State private var linuxError: String?
    /// Shared background-work record for the Linux session (state + the
    /// bounded metrics sample). Read from the app-wide registry so this screen
    /// shows the same numbers as notifications and the status surface.
    @State private var linuxBackgroundWork: BackgroundWorkSnapshot?
    @State private var activeServiceCount: Int?
    /// Live identity probed from the running guest itself (never the host
    /// kernel): kernel release and Python/Node versions. Hidden while stopped
    /// or when a probe fails, so an unknown value never renders as a fact.
    @State private var guestKernel: String?
    @State private var guestRuntimes: [String: String] = [:]
    /// vCPUs the running guest was actually granted, read from the runtime
    /// owner's session table (never inferred from the image or the quota).
    /// nil while stopped or when the service cannot answer.
    @State private var guestVCPUs: Int?
    @ObservedObject private var packageJobs = EnvironmentPackageJobs.shared
    @State private var runtimeRecovery: RuntimeRecovery?
    @State private var runtimeRecoveryNotice: String?
    @State private var sharedConfiguration: LinuxGuestLifecycleConfig?
    @State private var sharedCPUs = 2
    @State private var sharedMemoryMB = 512
    @State private var sharedGPUMemoryMB = 1024
    @State private var sharedGPUStatus: ARM64GPUBudget?
    /// Live video truth; nil while stopped or when the backend has no video.
    @State private var sharedVideoStatus: ARM64VideoStatus?
    /// Persisted native-software policy preference (not a launch shape).
    @State private var sharedVideoNativeSoftware = true
    @State private var videoPolicyBusy = false
    @State private var videoPolicyError: (requested: Bool, message: String)?
    /// Live online-memory truth (desired/effective/plugged) read from the
    /// runtime owner; nil while stopped or when the backend has no device.
    @State private var sharedMemoryStatus: LinuxSharedMemoryStatus?
    @State private var sharedRuntimeRunning = false
    @State private var sharedPhase: LinuxSharedMachinePhase?
    @State private var sharedStartup: LinuxSharedStartupStatus?
    @State private var sharedRunningIDs: Set<String> = []
    @AppStorage(FloePlatformServices.linuxPrestartOnLaunchKey) private var prestartLinuxOnLaunch = false

    enum GraphicsStatus {
        case idle, updateComponent, unavailable, restart, active

        static func resolve(image status: LinuxGuestImageInstallationService.ImageStatus?,
                            running: Bool, present: Bool?, needsReset: Bool) -> Self {
            if running, let present {
                if needsReset { return .restart }
                if present { return .active }
            }
            if let status, status.installed, status.verificationIssue == nil, let image = status.image,
               image.id == status.id, image.qualified, image.deviceCapabilities?.vulkanGPU != true {
                return .updateComponent
            }
            return running && present == false ? .unavailable : .idle
        }
    }

    private var proposedSharedConfiguration: LinuxGuestLifecycleConfig {
        .init(vcpus: sharedCPUs, memoryMB: sharedMemoryMB, gpuMemoryMB: sharedGPUMemoryMB,
              videoNativeSoftware: sharedVideoNativeSoftware)
    }

    private var graphicsStatus: GraphicsStatus {
        .resolve(image: linuxImageStatus, running: sharedRuntimeRunning, present: sharedGPUStatus?.present,
                 needsReset: sharedGPUStatus?.needsReset == true)
    }

    private var runtimeRecoveryRunning: Bool {
        packageJobs.running.contains(FloePlatformServices.residentRecoveryJobID)
    }

    private var sharedStartRunning: Bool {
        packageJobs.running.contains(FloePlatformServices.sharedLinuxStartJobID) || sharedPhase == .starting
    }

    private enum RuntimeRecovery: Equatable {
        case restore, redownload, stopShared([LinuxGuestActivityDetail])
        var titleKey: String {
            switch self { case .restore: "execution.runtime_reset.title"; case .redownload: "execution.runtime_redownload.title"; case .stopShared: "execution.shared.stop" }
        }
        var messageKey: String {
            switch self { case .restore: "execution.runtime_reset.confirm"; case .redownload: "execution.runtime_redownload.confirm"; case .stopShared: "execution.shared.stop_confirm" }
        }
    }

    var body: some View {
        Form {
            if MacBridgeConnectionCenter.isMac {
                MacBridgePairingSection()
                Section {
                    NavigationLink { MacBridgeConnectionView() } label: {
                        Label("mac.bridge.manage", systemImage: "desktopcomputer")
                    }
                }
            }
            Section {
                linuxComponentSection
                if center.environment.linuxGuestService != nil {
                    NavigationLink {
                        LocalLinuxComponentsView(environmentID: initialEnvironmentID == EnvironmentRegistry.sharedContainerID ? nil : initialEnvironmentID)
                            .environmentObject(center.environment)
                    } label: {
                        Label(IDELanguageRunText.t("Linux 软件组件", "Linux software"), systemImage: "shippingbox")
                    }
                    .accessibilityIdentifier("execution.linux.software")
                }
                if sharedPhase != nil {
                    Toggle("execution.shared.prestart_on_launch", isOn: $prestartLinuxOnLaunch)
                        .accessibilityIdentifier("execution.shared.prestart_on_launch")
                    if let service = center.environment.linuxGuestService {
                        NavigationLink {
                            LinuxStartupLogView(service: service)
                        } label: {
                            Label("execution.shared.boot_log", systemImage: "doc.text.magnifyingglass")
                        }
                        .accessibilityIdentifier("execution.shared.boot_log")
                    }
                }
            } header: {
                Text("settings.exec.linux.section")
            } footer: {
                if sharedPhase != nil { Text("execution.shared.prestart_on_launch_detail") }
            }

            if sharedConfiguration != nil {
                Section {
                    Picker("execution.shared.cpus", selection: $sharedCPUs) {
                        ForEach(1...4, id: \.self) { Text("\($0)").tag($0) }
                    }
                    Picker("execution.shared.memory", selection: $sharedMemoryMB) {
                        ForEach([256, 512, 768, 1024], id: \.self) { value in
                            Text(value == 1024 ? "1 GB" : "\(value) MB").tag(value)
                        }
                    }
                    .accessibilityIdentifier("execution.shared.memory")
                    .helpSettingsControlAnchor("execution.shared.memory")
                    if let status = sharedMemoryStatus, sharedRuntimeRunning {
                        LabeledContent("execution.shared.memory_current") {
                            Text(status.effectiveMiB == 1024 ? "1 GB" : "\(status.effectiveMiB) MB")
                                .foregroundStyle(.secondary)
                        }
                        if status.pendingShrink {
                            Text(String.localizedStringWithFormat(
                                String(localized: "execution.shared.memory_pending"),
                                status.desiredMiB == 1024 ? "1 GB" : "\(status.desiredMiB) MB"))
                                .font(.subheadline)
                                .foregroundStyle(FloeTheme.pending)
                        }
                    }
                    Picker("execution.shared.gpu_memory", selection: $sharedGPUMemoryMB) {
                        ForEach([256, 512, 768, 1024, 1536, 2048], id: \.self) { value in
                            Text(value == 1024 ? "1 GB" : value == 2048 ? "2 GB" : "\(value) MB").tag(value)
                        }
                    }
                    .accessibilityIdentifier("execution.shared.gpu_memory")
                    switch graphicsStatus {
                    case .active:
                        if let gpu = sharedGPUStatus {
                            LabeledContent("execution.shared.gpu_current", value: gpuMemoryLabel(gpu.effectiveBytes))
                            if gpu.pending {
                                Text(String.localizedStringWithFormat(
                                    String(localized: "execution.shared.gpu_pending"), gpuMemoryLabel(gpu.targetBytes)))
                                    .font(.subheadline).foregroundStyle(FloeTheme.pending)
                            } else if gpu.clamped {
                                Text("execution.shared.gpu_limited").font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    case .updateComponent:
                        Text("execution.shared.gpu_update_image").font(.footnote).foregroundStyle(.secondary)
                    case .unavailable:
                        Text("execution.shared.gpu_not_active").font(.footnote).foregroundStyle(.secondary)
                    case .restart:
                        Text("execution.shared.gpu_unavailable").font(.footnote).foregroundStyle(.secondary)
                    case .idle:
                        EmptyView()
                    }
                    if let video = sharedVideoStatus {
                        if video.present {
                            LabeledContent("execution.shared.video_hardware_outputs",
                                           value: "\(video.hardwareOutputs)")
                            LabeledContent("execution.shared.video_software_outputs",
                                           value: "\(video.nativeSoftwareOutputs)")
                            Toggle("execution.shared.video_allow_software",
                                   isOn: Binding(
                                       get: { sharedVideoNativeSoftware },
                                       set: { value in Task { await applyVideoPolicy(value) } }))
                                .disabled(videoPolicyBusy || linuxBusy)
                            Text("execution.shared.video_software_note")
                                .font(.footnote).foregroundStyle(.secondary)
                            if let error = videoPolicyError {
                                Text("execution.shared.video_failed")
                                    .font(.subheadline).foregroundStyle(.red)
                                Text(error.message).font(.caption).foregroundStyle(.secondary)
                                Button("execution.shared.video_retry") {
                                    Task { await applyVideoPolicy(error.requested) }
                                }
                                .disabled(videoPolicyBusy || linuxBusy)
                            }
                        } else {
                            Text("execution.shared.video_unavailable")
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if sharedRuntimeRunning {
                        LabeledContent("execution.shared.projects", value: String(sharedRunningIDs.count))
                    }
                    if sharedConfiguration != proposedSharedConfiguration
                        || (graphicsStatus == .active && sharedGPUStatus?.clamped == true) {
                        Button("execution.shared.save") { Task { await saveSharedConfiguration() } }
                            .disabled(linuxBusy)
                    }
                } header: { Text("execution.shared.title") }
                  footer: { Text(sharedRuntimeRunning ? "execution.shared.stop_first" : "execution.shared.detail") }
                  .disabled(linuxBusy)
            }

            if let environmentID = linuxEnvironmentID, linuxGuestStatus?.running == true {
                linuxBackgroundSection(environmentID: environmentID)
            }

            if let environmentID = linuxEnvironmentID {
                LinuxPortForwardSection(
                    environmentID: environmentID,
                    environmentTitle: linuxEnvironmentTitle,
                    guestRunning: linuxGuestStatus?.running == true
                )
            }

            notificationDiagnosticsSection

            Section("settings.exec.runtimes") {
                if center.runtimeInventory.isEmpty {
                    Text("settings.exec.runtimes.empty")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                ForEach(center.runtimeInventory) { entry in
                    runtimeRow(entry)
                }
                LabeledContent("settings.exec.remote_terminal") {
                    Text(String.localizedStringWithFormat(
                        String(localized: "settings.exec.remote_terminal.value"),
                        center.remoteHostCount,
                        center.activeRemoteSessionCount
                    ))
                        .foregroundStyle(.secondary)
                }
                .frame(minHeight: FloeTheme.minimumTarget)
            }

            Section("settings.exec.packages") {
                NavigationLink {
                    EnvironmentManagerView(ownerTitles: Dictionary(uniqueKeysWithValues:
                        center.environment.conversationCenter.conversations.map { ($0.id.uuidString, $0.title) }
                    ))
                } label: {
                    Label("environment.manager.entry", systemImage: "shippingbox")
                }
                Text("exec.packages.detail")
                    .font(.subheadline).foregroundStyle(.secondary)
            }

            Section("settings.exec.defaults") {
                Picker("settings.exec.target", selection: Binding(
                    get: { center.execution.target },
                    set: { newValue in
                        Task { await center.setExecutionTarget(newValue) }
                    }
                )) {
                    Text("settings.exec.target.local").tag(ExecutionTargetPreference.local)
                    ForEach(center.environment.remoteSessionCenter.hosts.filter {
                        $0.isRemoteExecutionEnvironment && $0.hasSSHConnection
                    }) { host in
                        Text(host.displayName).tag(ExecutionTargetPreference.host(host.id))
                    }
                }
                .frame(minHeight: FloeTheme.minimumTarget)

                // Hidden: timeout / maxOutputBytes / savesArtifacts are
                // persisted but not yet consumed by any execution path, so
                // the controls are removed until they take real effect.
            }
        }
        .confirmationDialog(FloeL10n.bilingual(chinese: "关闭此工作区的 Linux 会话？", english: "Close this workspace’s Linux session?"), isPresented: Binding(get: { stopEnvironmentID != nil }, set: { if !$0 { stopEnvironmentID = nil } })) {
            Button(IDELanguageRunText.t("停止", "Stop"), role: .destructive) {
                if let id = stopEnvironmentID { Task { await stopLinuxEnvironment(id: id) } }
                stopEnvironmentID = nil
            }
        } message: { Text(stopImpact) }
        .onChange(of: runtimeRecoveryRunning) { wasRunning, isRunning in
            if wasRunning && !isRunning { Task { await refreshLinux(force: true) } }
        }
        .confirmationDialog(
            String(localized: String.LocalizationValue(runtimeRecovery?.titleKey ?? "execution.runtime_reset.title")),
            isPresented: Binding(get: { runtimeRecovery != nil }, set: { if !$0 { runtimeRecovery = nil } }),
            titleVisibility: .visible, presenting: runtimeRecovery
        ) { action in
            Button(String(localized: String.LocalizationValue(action.titleKey)), role: action != .redownload ? .destructive : nil) {
                runtimeRecovery = nil
                Task { await performRuntimeRecovery(action) }
            }
        } message: { action in
            Text(String(localized: String.LocalizationValue(action.messageKey)))
        }
        .navigationTitle(FloeL10n.l("settings.section.execution"))
        .task {
            async let settings: Void = center.load()
            async let hosts: Void = center.environment.remoteSessionCenter.loadHosts()
            async let linux: Void = refreshLinux()
            _ = await (settings, hosts, linux)
        }
        .task(id: linuxEnvironmentID) { await observeLinuxBackgroundWork() }
        .task(id: linuxGuestStatus?.running) { await pollServiceCount() }
        .task(id: sharedConfiguration != nil) { await pollSharedResources() }
    }

    // MARK: - Linux background session (explicit user control)

    /// The user's explicit keep-alive switch plus the bounded, truthful
    /// resource sample. Nothing here claims the guest survives process
    /// termination; the caption says what the system actually does.
    @ViewBuilder
    private func linuxBackgroundSection(environmentID: String) -> some View {
        Section {
            Toggle("exec.linux.allow_background", isOn: backgroundSessionBinding(environmentID: environmentID))
                .frame(minHeight: FloeTheme.minimumTarget)
            Text("exec.linux.background_note")
                .font(.footnote)
                .foregroundStyle(.secondary)
            LabeledContent("exec.linux.background_status") {
                Text(linuxBackgroundWork?.progressText ?? (center.environment.backgroundRunCoordinator
                    .linuxBackgroundSessionIsEnabled(environmentID: environmentID)
                    ? String(localized: "environment.backend.checking") : String(localized: "exec.linux.not_enabled")))
                    .foregroundStyle(.secondary)
            }
            if let work = linuxBackgroundWork {
                LabeledContent("exec.linux.elapsed", value: work.elapsedTimeLabel())
                metricsRows(work.metrics)
                LabeledContent("exec.linux.command_service_port") {
                    Text("\(work.activeCommandCount) / \(work.activeServiceCount) / \(work.portForwardCount)")
                        .foregroundStyle(.secondary)
                }
            }
            LabeledContent("exec.linux.managed_services") {
                Text(activeServiceCount.map(String.init) ?? "—")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text("exec.linux.background_section")
        }
    }

    /// Real authorization plus the last scheduling failure/success, so a
    /// missing alert can be explained instead of guessed at.
    @ViewBuilder
    private var notificationDiagnosticsSection: some View {
        let diagnostics = center.environment.backgroundRunCoordinator.notificationDiagnostics()
        Section {
            LabeledContent("exec.notifications.authorization", value: diagnostics.authorizationSummary)
            LabeledContent("exec.notifications.pending", value: String(diagnostics.pendingCount))
            LabeledContent("exec.notifications.last_failure") {
                Text(diagnostics.lastFailureSummary)
                    .foregroundStyle(.secondary)
            }
            if let at = diagnostics.lastScheduledAt {
                LabeledContent("exec.notifications.last_sent", value: at.formatted(date: .abbreviated, time: .standard))
            }
            Text("exec.notifications.note")
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("exec.notifications.section")
        }
    }

    private func backgroundSessionBinding(environmentID: String) -> Binding<Bool> {
        let coordinator = center.environment.backgroundRunCoordinator
        return Binding(
            get: { coordinator.linuxBackgroundSessionIsEnabled(environmentID: environmentID) },
            set: { enabled in
                coordinator.setLinuxBackgroundSessionEnabled(
                    enabled,
                    environmentID: environmentID,
                    title: linuxEnvironmentTitle
                )
            }
        )
    }

    /// Only measured Linux runtime values are shown; a missing sample renders "—".
    @ViewBuilder
    private func metricsRows(_ metrics: BackgroundWorkMetrics?) -> some View {
        LabeledContent("exec.metrics.emulator_cpu", value: percentText(metrics?.emulatorCPUFraction))
        LabeledContent("exec.metrics.guest_cpu", value: percentText(metrics?.guestCPUFraction))
        LabeledContent("exec.metrics.guest_memory", value: memoryText(metrics))
        LabeledContent("exec.metrics.network", value: networkText(metrics))
    }

    private func percentText(_ fraction: Double?) -> String {
        guard let fraction else { return "—" }
        return String(format: "%.0f%%", min(1, max(0, fraction)) * 100)
    }

    private func memoryText(_ metrics: BackgroundWorkMetrics?) -> String {
        guard let used = metrics?.guestMemoryUsedMB, let total = metrics?.guestMemoryTotalMB else {
            return "—"
        }
        return "\(used) / \(total) MB"
    }

    private func networkText(_ metrics: BackgroundWorkMetrics?) -> String {
        guard let rx = metrics?.networkRxKB, let tx = metrics?.networkTxKB else { return "—" }
        return String(format: "↓ %.0f KB · ↑ %.0f KB", rx, tx)
    }

    /// A Linux guest only outlives the screen when the user asked for it, so
    /// the work record is only sampled while the switch is on.
    private func observeLinuxBackgroundWork() async {
        guard let environmentID = linuxEnvironmentID else {
            linuxBackgroundWork = nil
            return
        }
        let workID = BackgroundWorkSnapshot.stableID(for: environmentID)
        for await snapshots in await BackgroundWorkRegistry.shared.snapshots() {
            if Task.isCancelled { return }
            linuxBackgroundWork = snapshots.first { $0.id == workID }
        }
    }

    private func pollServiceCount() async {
        guard linuxGuestStatus?.running == true, let environmentID = linuxEnvironmentID else {
            activeServiceCount = nil
            return
        }
        let controller = FloePlatformServices.shared.linuxLocalServiceController()
        while !Task.isCancelled {
            activeServiceCount = await controller?.activeLocalServiceCount(
                environmentID: environmentID
            )
            do {
                try await Task.sleep(for: .seconds(5))
            } catch {
                return
            }
        }
    }

    // MARK: - Linux component (download / update / start)

    @ViewBuilder
    private var linuxComponentSection: some View {
        // The card is always mounted and derives the real state itself:
        // storageInitializing/storageUnavailable render in-card with a real
        // retry action instead of hiding the shared runtime controls.
        if let model = linuxImageModel {
            LinuxImageInstallCard(
                model: model,
                onInstalled: { await refreshActiveImage(force: true) },
                allowsManualStart: false,
                embeddedInForm: true
            )
        }
        if linuxImageStatus?.installed == true {
            Menu {
                Button("execution.runtime_reset.title", systemImage: "arrow.counterclockwise", role: .destructive) {
                    runtimeRecovery = .restore
                }
                Button("execution.runtime_redownload.title", systemImage: "arrow.down.circle") {
                    runtimeRecovery = .redownload
                }
            } label: { Label("execution.runtime.manage", systemImage: "ellipsis.circle") }
            .disabled(linuxBusy || linuxImageModel?.running == true || packageJobs.running.contains("linux-runtime-reset"))
        }
        if let failure = sharedStartup?.failure {
            DisclosureGroup(FloeL10n.bilingual(chinese: "启动诊断", english: "Startup Diagnostics")) {
                if let progress = failure.progress {
                    LabeledContent(FloeL10n.bilingual(chinese: "启动阶段", english: "Startup phase"), value: progress.label)
                }
                if let elapsed = failure.elapsedSeconds {
                    LabeledContent(FloeL10n.bilingual(chinese: "用时", english: "Elapsed"),
                                   value: Duration.seconds(elapsed).formatted(.units(allowed: [.minutes, .seconds])))
                }
                let encoder = JSONEncoder()
                let diagnostic = (try? encoder.encode(failure)).map { String(decoding: $0, as: UTF8.self) }
                Text(verbatim: diagnostic ?? failure.reason.rawValue)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }
        }
        if sharedRuntimeRunning {
            LabeledContent("environment.backend.status", value: String(localized: "environment.backend.status.running"))
            if sharedStartup?.compatibilityMode == true {
                Label(FloeL10n.bilingual(chinese: "兼容模式使用固定内存，图形与视频加速已停用。",
                                        english: "Compatibility mode uses fixed memory and disables graphics and video acceleration."),
                      systemImage: "info.circle")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Button("execution.shared.stop", systemImage: "stop", role: .destructive) {
                Task { await confirmSharedStop() }
            }
            .disabled(linuxBusy)
        } else if sharedStartRunning {
            if let startup = sharedStartup, startup.attempt != nil {
                LinuxStartupProgressRow(status: startup)
            } else {
                ProgressView(FloeL10n.bilingual(chinese: "正在启动 Linux…", english: "Starting Linux…"))
            }
        } else if sharedConfiguration != nil, sharedPhase != .stopping {
            Button("environment.backend.start", systemImage: "play") {
                Task { await startLinuxEnvironment() }
            }
            .disabled(linuxBusy || linuxImageModel?.running == true)
        }
        if let environmentID = linuxEnvironmentID, let status = linuxGuestStatus, status.running {
            if let network = status.networkStatus {
                LabeledContent("environment.backend.network", value: networkLabel(network))
            }
            if let kernel = guestKernel {
                LabeledContent("exec.kernel", value: kernel)
            }
            if let python = guestRuntimes["Python"] {
                LabeledContent("Python", value: python)
            }
            if let node = guestRuntimes["Node"] {
                LabeledContent("Node", value: node)
            }
            if let guestVCPUs {
                LabeledContent("exec.vcpu.label",
                               value: "\(guestVCPUs)")
                Text(guestShapeCapacityNote)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let resize = status.diskResizeFailure {
                Label(resize, systemImage: "wrench.and.screwdriver")
                    .font(.caption2)
                    .foregroundStyle(FloeTheme.pending)
                    .textSelection(.enabled)
            }
            if let message = status.lastError, status.networkStatus?.isReady != true {
                Text(message)
                    .font(.caption2)
                    .foregroundStyle(FloeTheme.pending)
                    .textSelection(.enabled)
            }
            if environmentID == initialEnvironmentID, environmentID != EnvironmentRegistry.sharedContainerID {
                Button {
                    Task { await confirmSessionStop(environmentID: environmentID) }
                } label: {
                    Label(FloeL10n.bilingual(chinese: "关闭此会话", english: "Close this session"), systemImage: "stop")
                }
                .disabled(linuxBusy)
            }
        }
        if packageJobs.running.contains("linux-runtime-reset") {
            ProgressView("execution.runtime_reset.progress")
        } else if linuxBusy && !sharedStartRunning { ProgressView("environment.backend.checking") }
        if let runtimeRecoveryNotice {
            Label(runtimeRecoveryNotice, systemImage: "checkmark.circle")
                .font(.footnote).foregroundStyle(.secondary)
        }
        if !sharedStartRunning, !runtimeRecoveryRunning,
           let message = linuxError ?? sharedStartup?.failure?.localizedDescription {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(FloeTheme.destructive)
                .textSelection(.enabled)
        }
    }

    @MainActor private func confirmSharedStop() async {
        guard !linuxBusy, let service = center.environment.linuxGuestService else { return }
        let observed = await service.guestActivityDetails()
        guard !linuxBusy, sharedRuntimeRunning else { return }
        runtimeRecovery = .stopShared(observed)
    }

    @MainActor private func confirmSessionStop(environmentID: String) async {
        let terminalIDs = await center.environment.shellSessionCenter.activeSessionIDs(environmentID: environmentID)
        let jobs = (try? await BackgroundJobStore(database: center.environment.database)
            .jobs(environmentID: environmentID, targetTool: "exec.localService")) ?? []
        let services = jobs.filter { !$0.state.isTerminal }
        stopImpact = FloeL10n.l("app.execution_environment_view.this_stops_terminals_web_services", terminalIDs.count, services.count)
        let serviceNames = services.map { job in
            (try? JSONDecoder().decode(LocalServiceTool.Arguments.self, from: job.payloadJSON))?.entry ?? String(job.id.uuidString.prefix(8))
        }
        let affected = terminalIDs.map { "Terminal " + String($0.prefix(8)) } + serviceNames
        if !affected.isEmpty { stopImpact += "\n\n" + affected.joined(separator: "\n") }
        stopEnvironmentID = environmentID
    }

    @MainActor private func performRuntimeRecovery(_ action: RuntimeRecovery) async {
        guard !linuxBusy else { return }
        linuxBusy = true; linuxError = nil; runtimeRecoveryNotice = nil
        defer { linuxBusy = false }
        do {
            switch action {
            case .restore:
                try await FloePlatformServices.shared.restoreLinuxInitialState()
                runtimeRecoveryNotice = String(localized: "execution.runtime_reset.complete")
            case .redownload:
                let imageID = try await FloePlatformServices.shared.linuxImageIDForRedownload()
                try await FloePlatformServices.shared.redownloadLinuxImage(imageID: imageID)
                runtimeRecoveryNotice = String(localized: "execution.runtime_redownload.complete")
            case .stopShared(let observed):
                try await FloePlatformServices.shared.stopSharedLinuxRuntime(allowing: observed)
                runtimeRecoveryNotice = String(localized: "execution.shared.stopped")
            }
            await refreshLinux(force: true)
        } catch { linuxError = error.localizedDescription }
    }

    @MainActor private func saveSharedConfiguration() async {
        guard !linuxBusy, let service = center.environment.linuxGuestService else { return }
        linuxBusy = true; linuxError = nil
        defer { linuxBusy = false }
        do {
            try await service.configureSharedGuest(proposedSharedConfiguration)
            sharedConfiguration = await service.sharedGuestConfiguration()
        } catch { linuxError = error.localizedDescription }
        sharedMemoryStatus = await service.sharedMemoryStatus()
        sharedGPUStatus = await service.sharedGPUStatus()
        sharedVideoStatus = await service.sharedVideoStatus()
        sharedVideoNativeSoftware = sharedConfiguration?.resolvedVideoNativeSoftware
            ?? sharedVideoStatus?.nativeSoftwareEnabled ?? true
    }

    @MainActor private func applyVideoPolicy(_ enabled: Bool) async {
        guard !videoPolicyBusy, let service = center.environment.linuxGuestService else { return }
        let previous = sharedVideoNativeSoftware
        sharedVideoNativeSoftware = enabled
        videoPolicyBusy = true
        videoPolicyError = nil
        defer { videoPolicyBusy = false }
        do {
            try await service.setSharedVideoNativeSoftware(enabled)
            sharedConfiguration = await service.sharedGuestConfiguration()
            sharedVideoStatus = await service.sharedVideoStatus()
        } catch {
            videoPolicyError = (enabled, error.localizedDescription)
            sharedVideoStatus = await service.sharedVideoStatus()
            sharedVideoNativeSoftware = sharedVideoStatus?.nativeSoftwareEnabled ?? previous
        }
    }

    private func gpuMemoryLabel(_ bytes: UInt64) -> String {
        let mib = bytes / 1_048_576
        return mib == 1024 ? "1 GB" : mib == 2048 ? "2 GB" : "\(mib) MB"
    }

    @MainActor private func refreshSharedResources(_ service: LinuxGuestCommandService) async {
        let phase = await service.sharedMachinePhase()
        sharedPhase = phase
        sharedStartup = await service.sharedStartupStatus()
        let runningIDs = phase == nil || phase == .running
            ? Set(await service.runtimeStates().filter(\.running).map(\.environmentID)) : []
        sharedRuntimeRunning = phase.map { $0 == .running } ?? !runningIDs.isEmpty
        sharedRunningIDs = runningIDs
        if sharedRuntimeRunning {
            sharedMemoryStatus = await service.sharedMemoryStatus()
            sharedGPUStatus = await service.sharedGPUStatus()
            sharedVideoStatus = await service.sharedVideoStatus()
            if !videoPolicyBusy, let video = sharedVideoStatus {
                sharedVideoNativeSoftware = video.nativeSoftwareEnabled
            }
        } else {
            sharedMemoryStatus = nil
            sharedGPUStatus = nil
            sharedVideoStatus = nil
        }
    }

    @MainActor private func pollSharedResources() async {
        guard sharedConfiguration != nil, let service = center.environment.linuxGuestService else { return }
        while !Task.isCancelled {
            do { try await Task.sleep(for: .seconds(sharedStartRunning ? 1 : 3)) } catch { return }
            await refreshSharedResources(service)
        }
    }

    /// The honest per-release core ceiling for a running Linux environment.
    /// The message is shown only next to a real granted count, so it never
    /// pretends a stopped environment was measured.
    private var guestShapeCapacityNote: String {
        let maximum = GuestReleaseShapePolicy.production.maximumSupportedVCPUs
        if maximum <= 1 {
            return String(localized: "exec.vcpu.note_single")
        }
        return String.localizedStringWithFormat(
            String(localized: "exec.vcpu.note_dual"),
            Int64(maximum)
        )
    }

    private func networkLabel(_ status: LinuxGuestNetworkStatus) -> String {
        switch status {
        case .up: return String(localized: "environment.backend.network.up")
        case .partial: return String(localized: "environment.backend.network.partial")
        case .down: return String(localized: "environment.backend.network.down")
        }
    }

    @MainActor private func refreshActiveImage(force: Bool) async {
        do {
            let id = try await FloePlatformServices.shared.activeLinuxImageID()
            linuxImageStatus = await FloePlatformServices.shared.linuxImageStatus(id: id, force: force)
        } catch {
            linuxImageStatus = nil
            linuxError = error.localizedDescription
        }
    }

    /// Reads the App-shared image state, finds the first Linux environment and
    /// reports the real guest state. No state is invented when the service is
    /// unavailable. `force` (start/stop and other explicit actions) bypasses
    /// the service-owned status snapshot; a plain view appear reuses a fully
    /// successful recent read, so repeated re-entry never repeats the
    /// underlying real-file work.
    private func refreshLinux(force: Bool = false) async {
        // No storage guard: the install model performs recoverable init and
        // reports its own real state; environment reports below are
        // independent of image storage.
        linuxError = nil
        if let service = center.environment.linuxGuestService {
            sharedConfiguration = await service.sharedGuestConfiguration()
            sharedCPUs = sharedConfiguration?.vcpus ?? 2
            sharedMemoryMB = sharedConfiguration?.memoryMB ?? 512
            sharedGPUMemoryMB = sharedConfiguration?.resolvedGPUMemoryMB ?? 1024
            sharedVideoNativeSoftware = sharedConfiguration?.resolvedVideoNativeSoftware ?? true
            await refreshSharedResources(service)
        }
        if linuxImageModel == nil {
            linuxImageModel = LinuxImageInstallModel()
        }
        await linuxImageModel?.probeOnce()
        await refreshActiveImage(force: force)
        guard let reports = try? await FloePlatformServices.shared.environmentReports() else { return }
        let linuxReports = reports.filter {
            $0.record.effectiveExecutionBackend == .linuxVM && $0.record.state != .deleting
        }
        // Device controls and their maintenance session use a stable
        // identity. A notification can explicitly focus its own project.
        let linux = linuxReports.first { $0.id == initialEnvironmentID }
            ?? linuxReports.first { $0.id == EnvironmentRegistry.sharedContainerID }
        linuxEnvironmentID = linux?.id
        if let name = linux?.record.name, !name.isEmpty, linux?.id != EnvironmentRegistry.sharedContainerID {
            linuxEnvironmentTitle = name
        } else {
            linuxEnvironmentTitle = String(localized: "exec.linux.env_title")
        }
        linuxGuestStatus = await FloePlatformServices.shared.linuxGuestStatus(id: linux?.id)
        await refreshGuestVCPUs(environmentID: linux?.id, running: linuxGuestStatus?.running == true)
        await refreshGuestIdentity(environmentID: linux?.id)
        await linuxImageModel?.refresh(environmentIDHint: linux?.id)
    }

    /// Reads the granted vCPU count from the runtime owner's session table.
    /// The value is only kept for a running guest; stopped/unknown states
    /// leave it nil so the row is hidden instead of showing a guessed number.
    @MainActor private func refreshGuestVCPUs(environmentID: String?, running: Bool) async {
        guard let environmentID, running,
              let service = center.environment.linuxGuestService else {
            guestVCPUs = nil
            return
        }
        let states = await service.runtimeStates()
        guestVCPUs = states.first { $0.environmentID == environmentID }?.vcpus
    }

    /// Probes kernel + runtime versions from the running guest itself. A
    /// stopped guest or a failed probe leaves the values nil (rows hidden),
    /// never a host-side or image-side guess.
    @MainActor private func refreshGuestIdentity(environmentID: String?) async {
        guard let environmentID, linuxGuestStatus?.running == true else {
            guestKernel = nil
            guestRuntimes = [:]
            return
        }
        if let uname = try? await FloePlatformServices.shared.runLinuxCommand(
            id: environmentID, argv: ["uname", "-sr"], timeout: 15
        ), uname.exitCode == 0 {
            let kernel = uname.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guestKernel = kernel.isEmpty ? nil : kernel
        } else {
            guestKernel = nil
        }
        var versions: [String: String] = [:]
        for (name, argv) in [("Python", ["python3", "--version"]), ("Node", ["node", "--version"])] {
            guard let result = try? await FloePlatformServices.shared.runLinuxCommand(
                id: environmentID, argv: argv, timeout: 20
            ), result.exitCode == 0 else { continue }
            let line = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty { versions[name] = line }
        }
        guestRuntimes = versions
    }

    @MainActor private func startLinuxEnvironment() async {
        guard !linuxBusy else { return }
        linuxBusy = true
        linuxError = nil
        defer { linuxBusy = false }
        do {
            try await FloePlatformServices.shared.startSharedLinuxRuntime()
            await refreshLinux(force: true)
            let id = EnvironmentRegistry.sharedContainerID
            let coordinator = center.environment.backgroundRunCoordinator
            if coordinator.linuxBackgroundSessionIsEnabled(environmentID: id),
               await center.environment.linuxGuestService?.guestIsRunning(environmentID: id) == true {
                coordinator.setLinuxBackgroundSessionEnabled(true, environmentID: id,
                    title: String(localized: "exec.linux.env_title"))
            }
        } catch {
            linuxError = error.localizedDescription
            if let service = center.environment.linuxGuestService { await refreshSharedResources(service) }
        }
    }

    private func stopLinuxEnvironment(id: String) async {
        guard !linuxBusy else { return }
        linuxBusy = true
        defer { linuxBusy = false }
        // Stopping the guest ends the current background hold; the durable
        // "allow background running" preference is preserved so starting the
        // environment again restores it.
        await center.environment.shellSessionCenter.closeAll(environmentID: id)
        await LinuxPortForwardCenter.shared.clearEngineForwards(environmentID: id)
        await FloePlatformServices.shared.stopLinuxGuest(id: id)
        let stoppedStatus = await FloePlatformServices.shared.linuxGuestStatus(id: id)
        await refreshLinux(force: true)
        if stoppedStatus?.running != false {
            linuxError = IDELanguageRunText.t("虚拟机未能停止，数据已保留，请重试。", "The virtual machine did not stop. Data was retained; retry stopping.")
        } else {
            await center.environment.backgroundRunCoordinator.linuxEnvironmentDidStop(
                environmentID: id, title: linuxEnvironmentTitle
            )
        }
    }

    private func runtimeRow(_ entry: RuntimeInventoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(entry.displayName)
                Spacer()
                Text(sourceLabel(entry.source))
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(FloeTheme.primary)
            }
            HStack(spacing: 8) {
                availabilityLabel(entry)
                Spacer()
                updateLabel(entry)
            }
            if let detail = entry.detail {
                Text(detail).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: FloeTheme.minimumTarget)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func availabilityLabel(_ entry: RuntimeInventoryEntry) -> some View {
        switch entry.availability {
        case .available(let version):
            Label(version, systemImage: "checkmark.circle.fill")
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.success)
        case .notInstalled:
            Label("settings.exec.runtime.not_installed", systemImage: "circle.dashed")
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.pending)
        case .unavailable(let reason):
            Label(reason, systemImage: "minus.circle")
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.trailing)
        }
    }

    @ViewBuilder
    private func updateLabel(_ entry: RuntimeInventoryEntry) -> some View {
        switch entry.update {
        case .current:
            Text("settings.exec.runtime.update.current")
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(.secondary)
        case .installable(let version):
            Text(String.localizedStringWithFormat(
                String(localized: "settings.exec.runtime.update.installable"), version
            ))
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.primary)
        case .updatable(_, let available):
            Text(String.localizedStringWithFormat(
                String(localized: "settings.exec.runtime.update.updatable"), available
            ))
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(FloeTheme.pending)
        case .unavailable:
            EmptyView()
        }
    }

    private func sourceLabel(_ source: RuntimeInventoryEntry.Source) -> String {
        switch source {
        case .bundled: return String(localized: "settings.exec.runtime.source.bundled")
        case .user: return String(localized: "settings.exec.runtime.source.user")
        case .project: return String(localized: "settings.exec.runtime.source.project")
        case .remote: return String(localized: "settings.exec.runtime.source.remote")
        case .component: return String(localized: "settings.exec.runtime.source.component")
        }
    }
}

private struct LinuxStartupLogView: View {
    let service: LinuxGuestCommandService
    @State private var logText: String?

    var body: some View {
        Group {
            if let logText, !logText.isEmpty {
                ScrollView {
                    Text(verbatim: logText)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                }
            } else {
                ContentUnavailableView("execution.shared.boot_log_empty", systemImage: "doc.text.magnifyingglass")
            }
        }
        .navigationTitle("execution.shared.boot_log")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("action.copy", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = logText
                }
                .disabled(logText?.isEmpty != false)
            }
        }
        .task {
            while !Task.isCancelled {
                let updated = await service.sharedStartupLog()
                guard !Task.isCancelled else { return }
                logText = updated
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }
}

#endif
