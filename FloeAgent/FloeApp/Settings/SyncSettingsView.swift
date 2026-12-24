// FloeApp — iCloud and paired-device synchronization settings.

// SPDX-License-Identifier: MPL-2.0

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import FloeCore
import FloeDeviceSync
import FloeSyncCore
import LocalAuthentication

struct SyncSettingsView: View {
    @ObservedObject var center: SettingsCenter
    @State private var isSynchronizing = false
    @State private var credentialAuthenticationError: String?
    /// Live engine truth while this screen is open. The cached
    /// `SettingsCenter` value is refreshed on load; iCloud Keychain secrets
    /// can still land afterwards, so the status row follows the engine's
    /// arrival re-checks instead of freezing on a stale "waiting" state.
    @State private var liveConfigSnapshot: ConfigSyncSnapshot?
    /// Bumped on every SettingsCenter publication so a suspended poll can
    /// detect that a newer pause/error/toggle value landed while it was
    /// awaiting the engine and must not be applied afterwards.
    @State private var configStatusPublicationGeneration = 0
    /// One-shot flag: the center just published a fresh `.waitingForSecret`
    /// (manual sync, toggle, load) while this screen is open. The mirror loop
    /// spends it on exactly one immediate honest re-check; the engine-owned
    /// arrival monitor remains the only durable re-computation owner.
    @State private var newlyPublishedWaiting = false

    var body: some View {
        Form {
            if center.environment.persistenceReady, let host = center.environment.deviceHistorySync {
                DeviceHistorySyncSection(center: host.center, journal: host.remoteJournal, folder: host.remoteResults)
            }

            Section {
                Toggle("settings.sync.enabled", isOn: Binding(
                    get: { center.overallSyncEnabled },
                    set: { value in
                        center.setOverallSyncEnabled(value)
                    }
                ))
                .accessibilityIdentifier("settings.sync.master")
                .disabled(center.syncControlBusy)
                .frame(minHeight: FloeTheme.minimumTarget)

                LabeledContent("settings.sync.icloud_status") {
                    capabilityText(center.iCloudDrive)
                }
                .frame(minHeight: FloeTheme.minimumTarget)
            } header: {
                Text("settings.sync.master.header")
            } footer: {
                Text("settings.sync.master.footer")
            }

            Section {
                Toggle("settings.sync.configuration.enabled", isOn: Binding(
                    get: { center.configurationSyncEnabled },
                    set: { value in
                        center.setConfigurationSyncEnabled(value)
                    }
                ))
                .accessibilityIdentifier("settings.sync.configuration")
                .disabled(!center.overallSyncEnabled || center.syncControlBusy)
                .frame(minHeight: FloeTheme.minimumTarget)

                LabeledContent("settings.sync.configuration.status") {
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(syncStatusText)
                            .foregroundStyle(syncStatusColor)
                        if let lastSync = liveConfigSnapshot?.lastSyncAt ?? center.configSyncLastSyncAt {
                            HStack(spacing: 3) {
                                Text(FloeL10n.isChinese ? "上次同步" : "Last sync")
                                Text(lastSync, style: .relative)
                            }
                            .font(FloeTheme.Typography.metadata)
                            .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(minHeight: FloeTheme.minimumTarget)

                if center.overallSyncEnabled && center.configurationSyncEnabled {
                    HeldSettingsNotice(coordinator: center.environment.applicationSettingsSync,
                                       busy: !canSynchronizeManually)
                }

                if let failure = effectiveConfigSyncFailure {
                    Text(failure.message(chinese: FloeL10n.isChinese))
                        .font(.footnote).foregroundStyle(FloeTheme.pending)
                        .accessibilityIdentifier("settings.sync.configuration.failure")
                }

                Button {
                    Task {
                        isSynchronizing = true
                        await center.synchronizeConfiguration()
                        isSynchronizing = false
                    }
                } label: {
                    HStack {
                        Text("settings.sync.now")
                        Spacer()
                        if isSynchronizing { ProgressView() }
                    }
                }
                .accessibilityIdentifier("settings.sync.now")
                .accessibilityValue(canSynchronizeManually ? "available" : "disabled")
                .disabled(
                    !canSynchronizeManually
                )
                .frame(minHeight: FloeTheme.minimumTarget)
            } header: {
                Text("settings.sync.configuration.header")
            } footer: {
                Text("settings.sync.configuration.footer")
            }

            Section {
                Toggle("settings.sync_settings_view.sync_saved_credentials", isOn: Binding(
                    get: { center.savedCredentialsSyncEnabled },
                    set: { value in Task { await changeCredentialSync(to: value) } }
                ))
                .disabled(!center.overallSyncEnabled || center.syncControlBusy)
                .accessibilityIdentifier("settings.sync.saved_credentials")
                Label("settings.sync_settings_view.api_keys_saved_ssh_vnc_keys", systemImage: "key.icloud")
                    .frame(minHeight: FloeTheme.minimumTarget)
            } footer: {
                Text("settings.sync_settings_view.off_by_default_enabling_requires_device")
            }

            if let credentialAuthenticationError {
                Section {
                    Label(credentialAuthenticationError, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(FloeTheme.destructive)
                }
            } else if let error = center.syncControlError {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(FloeTheme.pending)
                        .textSelection(.enabled)
                    // Exactly one actionable message per failed operation;
                    // retry re-runs the matching saved-credentials request
                    // idempotently and a clean run clears this error.
                    if center.credentialSyncRetryDirection != nil {
                        Button {
                            Task { await center.retrySavedCredentialsSync() }
                        } label: {
                            HStack {
                                Text("settings.sync.saved_credentials.retry")
                                Spacer()
                                if center.syncControlBusy { ProgressView() }
                            }
                        }
                        .disabled(center.syncControlBusy)
                        .accessibilityIdentifier("settings.sync.saved_credentials.retry")
                    }
                }
            }
        }
        .navigationTitle(FloeL10n.l("settings.section.sync"))
        .task {
            await center.load()
            await trackConfigurationStatus()
        }
        .onChange(of: center.configSyncStatus) { _, newValue in
            // A freshly published engine value (sync cycle, toggle, pause)
            // takes precedence; the mirror loop re-reads on its next pass.
            // A newly published wait also arms exactly one immediate
            // re-check, so a resolved-then-re-waiting cycle can never freeze
            // the row even though the .task chain already started once.
            configStatusPublicationGeneration += 1
            liveConfigSnapshot = nil
            newlyPublishedWaiting = newValue == .waitingForSecret
        }
    }

    /// Single screen-bounded mirror of the engine's live status. Secrets and
    /// CloudKit records arrive independently: the engine-owned arrival
    /// monitor re-derives the credential wait in the background, while this
    /// loop cheaply mirrors it so the row follows late arrivals for as long
    /// as the screen is visible — including a `synced → new waiting → late
    /// arrival` cycle that starts after the first observation exited.
    /// Cancelling this `.task` (navigation away) stops UI polling entirely;
    /// no duplicate durable poll owner is created.
    ///
    /// Every application revalidates the SettingsCenter publication
    /// generation, so a value read BEFORE a pause/error/toggle was published
    /// can never be applied AFTER it.
    @MainActor
    private func trackConfigurationStatus() async {
        let engine = center.environment.configurationSync
        // Entry: one immediate honest per-account re-check. It only ever
        // promotes a cached `.waitingForSecret`; other lifecycle states are
        // returned unchanged.
        let entryGeneration = configStatusPublicationGeneration
        _ = await engine.refreshStatusIfWaiting()
        let entry = await engine.configurationSnapshot()
        if entryGeneration == configStatusPublicationGeneration {
            liveConfigSnapshot = entry
        }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { break }
            let recheck = newlyPublishedWaiting
            newlyPublishedWaiting = false
            let cycleGeneration = configStatusPublicationGeneration
            if recheck { _ = await engine.refreshStatusIfWaiting() }
            let latest = await engine.configurationSnapshot()
            if cycleGeneration == configStatusPublicationGeneration {
                liveConfigSnapshot = latest
            }
        }
    }

    private var effectiveConfigSyncStatus: SyncStatus {
        liveConfigSnapshot?.status ?? center.configSyncStatus
    }
    private var effectiveConfigSyncFailure: ConfigSyncFailure? {
        guard center.overallSyncEnabled, center.configurationSyncEnabled else { return nil }
        switch effectiveConfigSyncStatus {
        case .error, .paused:
            if let liveConfigSnapshot { return liveConfigSnapshot.failure }
            return center.configSyncFailure
        default: return nil
        }
    }

    private var syncStatusText: String {
        guard center.overallSyncEnabled, center.configurationSyncEnabled else {
            return String(localized: "settings.sync.status.paused")
        }
        switch effectiveConfigSyncStatus {
        case .syncing: return String(localized: "settings.sync.status.syncing")
        case .synced: return String(localized: "settings.sync.status.synced")
        case .paused: return String(localized: "settings.sync.status.paused")
        case .waitingForSecret: return String(localized: "settings.sync.status.waiting_secret")
        case .error: return String(localized: "settings.sync.status.error")
        }
    }

    private func changeCredentialSync(to enabled: Bool) async {
        // Each new attempt owns the error area outright: a stale auth or
        // sync message must never linger beside the result of this one.
        credentialAuthenticationError = nil
        if enabled {
            do {
                guard try await DeviceOwnerAuthenticator.authenticate(
                    reason: FloeL10n.l("settings.sync_settings_view.sync_explicitly_saved_keys_and_website")
                ) else { return }
            } catch {
                // The raw LocalAuthentication error stays in the log; the
                // row shows concise user copy only.
                FloeLogger(category: .sync).error("Saved credentials device owner authentication failed")
                credentialAuthenticationError = FloeL10n.l("settings.sync.saved_credentials.auth_failed")
                return
            }
        }
        // The sync operation's own error is rendered by the single
        // `center.syncControlError` section below; mirroring it into the
        // authentication state here previously showed the same message
        // twice (red and yellow) for one failure.
        await center.setSavedCredentialsSyncEnabled(enabled)
    }

    private var canSynchronizeManually: Bool {
        center.overallSyncEnabled
            && center.configurationSyncEnabled
            && !center.syncControlBusy
            && !isSynchronizing
    }

    private var syncStatusColor: Color {
        switch effectiveConfigSyncStatus {
        case .synced: FloeTheme.success
        case .error: FloeTheme.destructive
        case .syncing: FloeTheme.primary
        case .paused, .waitingForSecret: .secondary
        }
    }

    @ViewBuilder
    private func capabilityText(_ state: CapabilityState) -> some View {
        switch state {
        case .available:
            Label("settings.sync.icloud.available", systemImage: "checkmark.circle.fill")
                .foregroundStyle(FloeTheme.success)
        case .unavailable:
            Text("settings.sync.icloud.unavailable").foregroundStyle(.secondary)
        case .unknown:
            Text("settings.capability.unknown").foregroundStyle(FloeTheme.unknown)
        }
    }
}

private struct DeviceHistorySyncSection: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    let journal: RemoteWorkJournal
    let folder: URL
    @State private var storageError = false

    var body: some View {
        Section {
            Toggle("settings.sync.device_history.enable", isOn: Binding(
                get: { center.enabled },
                set: { enabled in Task { await center.setEnabled(enabled) } }
            ))
            .disabled(center.busy)
            .frame(minHeight: FloeTheme.minimumTarget)
            .accessibilityIdentifier("settings.sync.device_history.enabled")

            if center.enabled {
                NavigationLink {
                    DeviceHistorySyncSettings(center: center, showsEnableControl: false)
                        .navigationTitle(FloeL10n.l("settings.sync.device_history.devices") + " · Beta")
                } label: {
                    HStack {
                        Label("settings.sync.device_history.devices", systemImage: "laptopcomputer.and.iphone")
                        Spacer()
                        if center.busy { ProgressView().controlSize(.small) }
                    }
                    .frame(minHeight: FloeTheme.minimumTarget)
                }
                .accessibilityIdentifier("settings.sync.device_history.devices")
                NavigationLink {
                    RemoteWorkDevices(center: center, journal: journal, folder: folder)
                } label: {
                    Label(remoteLabel("远程任务", "Remote tasks"), systemImage: "desktopcomputer")
                        .frame(minHeight: FloeTheme.minimumTarget)
                }
                .accessibilityIdentifier("settings.sync.remoteTasks")
                if storageError {
                    Text(remoteLabel("请检查本机存储后重试。", "Check device storage and retry."))
                }
            }

            if center.status == .unableToStart {
                Label("settings.sync.device_history.unavailable", systemImage: "exclamationmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(FloeL10n.l("settings.sync.device_history") + " · Beta")
        } footer: {
            Text("settings.sync.device_history.footer")
        }
        .onChange(of: center.peers.map(\.id)) { _, ids in
            do {
                try journal.prune { !ids.contains($0.peer) }
                storageError = false
            } catch { storageError = true }
        }
    }
}

/// A local decoding problem should stay visible after a successful cloud
/// exchange. Show only names from our fixed settings list, never stored text.
private struct HeldSettingsNotice: View {
    @ObservedObject var coordinator: ApplicationSettingsSyncCoordinator
    let busy: Bool
    @State private var retrying = false

    var body: some View {
        if coordinator.speechBindingPending || !coordinator.heldSettings.isEmpty {
            let zh = FloeL10n.isChinese
            VStack(alignment: .leading, spacing: 6) {
                if coordinator.speechBindingPending {
                    Text(zh ? "部分语音密钥尚未关联，请解锁设备后重试。" : "Some speech keys couldn’t be linked. Unlock the device and retry.")
                        .foregroundStyle(FloeTheme.pending)
                }
                if !coordinator.heldSettings.isEmpty {
                    Text(zh ? "以下设置暂未同步，已保留原值" : "These settings couldn’t sync. Their values were kept.")
                        .foregroundStyle(FloeTheme.pending)
                    Text(Set(coordinator.heldSettings.map(label)).sorted().joined(separator: zh ? "、" : ", "))
                        .foregroundStyle(.secondary)
                }
                Button(zh ? "重试读取" : "Retry reading settings") {
                    retrying = true
                    Task {
                        if coordinator.speechBindingPending { await coordinator.prepareLegacyCredentials() }
                        await coordinator.flush()
                        retrying = false
                    }
                }
                .disabled(busy || retrying)
                .accessibilityIdentifier("settings.sync.retryLocal")
            }
            .font(.footnote)
            .accessibilityIdentifier("settings.sync.held")
        }
    }

    private func label(_ key: String) -> String {
        let zh = FloeL10n.isChinese
        if key.hasPrefix(ApplicationSettingPolicy.ttsProfilePrefix) { return zh ? "语音输出" : "Speech output" }
        if key.hasPrefix(ApplicationSettingPolicy.asrProfilePrefix) { return zh ? "语音识别" : "Speech recognition" }
        switch key {
        case ApplicationSettingPolicy.asrSelection: return zh ? "语音识别" : "Speech recognition"
        case ApplicationSettingPolicy.ttsProfilePrefix, ApplicationSettingPolicy.ttsSelection,
             ApplicationSettingPolicy.ttsVoiceNames, "database.speech.voiceIdentifier",
             "database.speech.rate", "database.speech.pitch": return zh ? "语音输出" : "Speech output"
        case ApplicationSettingPolicy.audioPriorities: return zh ? "语音优先顺序" : "Voice priority"
        case "defaults.floe.settings.userQuestionDefaults.v1": return zh ? "提问等待时间" : "Question timeout"
        case "defaults.floe.settings.language": return zh ? "语言" : "Language"
        case "defaults.floe.settings.appearance": return zh ? "外观" : "Appearance"
        case "defaults.documentAssistant.leavePolicy.v1": return zh ? "作品助手" : "Project assistant"
        case "defaults.voice.input.method.v1", "defaults.org.floeagent.voice.recognitionLanguage":
            return zh ? "语音输入" : "Voice input"
        case "defaults.floe.settings.hardwareReturnBehavior": return zh ? "键盘回车键" : "Return key"
        case "database.remote.ssh", "database.remote.vnc", "database.remote.idleDisconnectMinutes":
            return zh ? "远程连接" : "Remote connections"
        default: return key.hasPrefix("database.exec.") ? (zh ? "执行设置" : "Execution") : (zh ? "通用设置" : "General")
        }
    }
}
#endif
