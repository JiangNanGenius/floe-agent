// SPDX-License-Identifier: MPL-2.0
//
// FloeMacUnified MacComposerParity — composer account balance/quota chip and
// native popover detail, aligned with iPad 1.9.8 `ComposerBalanceButton` and
// `ComposerBalanceDetails`. Reuses `ProviderBalanceStore` (per-account opt-in,
// key binding, cooldown, masking) and `BalanceOverview` without duplicating
// transport or credential access.

#if FLOE_UNIFIED_MAC
import SwiftUI
import FloeCore
import FloeProviders

private func macBalanceText(_ zh: String, _ en: String) -> String {
    FloeL10n.bilingual(chinese: zh, english: en)
}

private extension BalanceIssue {
    var macTitle: String {
        switch self {
        case .credentials: macBalanceText("请检查已保存的密钥", "Check the saved key")
        case .forbidden: macBalanceText("查询被拒绝，请检查权限", "Query declined. Check permissions.")
        case .offline: macBalanceText("暂时无法连接", "Unable to connect")
        case .unsupported: macBalanceText("查询接口暂不可用", "Query unavailable")
        case .limited: macBalanceText("请求较多，请稍后重试", "Rate limited. Try again later.")
        }
    }
}

private extension BalanceMethod {
    var macSection: String {
        switch self {
        case .openRouter, .newAPI: macBalanceText("密钥额度", "Key limit")
        case .kimiCode, .zhipu, .miniMax: macBalanceText("套餐", "Plan")
        case .sub2API: macBalanceText("站点额度", "Service quota")
        default: macBalanceText("账户余额", "Account balance")
        }
    }
}

/// Resolves the saved cloud account behind the composer's current model and
/// renders its balance chip. On-device models, disabled accounts and accounts
/// without a saved key never show a balance control.
struct MacComposerBalanceControl: View {
    @ObservedObject var workspace: HostAgentWorkspace
    var openModelSettings: (() -> Void)? = nil

    private var activeAccount: HostProviderAccount? {
        guard let profile = workspace.composerProvider?.profile,
              profile.id != ProviderProfile.onDeviceProviderID,
              profile.isEnabled,
              let account = workspace.accounts.first(where: { $0.id == profile.id }),
              account.profile == profile, !account.apiKey.isEmpty else { return nil }
        return account
    }

    var body: some View {
        if let account = activeAccount {
            MacComposerAccountBalanceChip(workspace: workspace, account: account, openModelSettings: openModelSettings)
                // Query state belongs to the account. Switching tasks only
                // dismisses the UI, without replacing its polling task.
                .id(account.id)
        }
    }
}

private struct MacComposerAccountBalanceChip: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let account: HostProviderAccount
    var openModelSettings: (() -> Void)? = nil
    @ObservedObject private var store: ProviderBalanceStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var showingDetails = false
    @State private var showingOverview = false

    init(workspace: HostAgentWorkspace, account: HostProviderAccount, openModelSettings: (() -> Void)? = nil) {
        self.workspace = workspace
        self.account = account
        self.openModelSettings = openModelSettings
        _store = ObservedObject(wrappedValue: workspace.balances)
    }

    private var profile: ProviderProfile { account.profile }

    var body: some View {
        let enabled = store.method(profile) != nil
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let entry = store.entries[profile.id] ?? ProviderBalanceStore.Entry()
            let chip = chipPresentation(entry: entry, enabled: enabled)
            Button {
                showingDetails.toggle()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: chip.symbol)
                        .symbolEffect(.rotate, isActive: entry.busy)
                    Text(verbatim: chip.text)
                        .monospacedDigit()
                        .lineLimit(1)
                }
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(chip.warning ? Color.orange : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(FloeTheme.groupedSurface, in: Capsule())
                .fixedSize()
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .contentShape(Rectangle())
                .privacySensitive()
            }
            .buttonStyle(.plain)
            .balanceControl("composer.balance")
            .accessibilityLabel(Text(macBalanceText("余额与额度", "Balances & limits") + " · " + account.name))
            .accessibilityValue(Text(verbatim: [chip.text, entry.busy ? macBalanceText("刷新中", "Refreshing") :
                (entry.issue?.macTitle ?? (chip.warning ? macBalanceText("余额较低", "Low balance") : ""))]
                .filter { !$0.isEmpty }.joined(separator: " ")))
            .popover(isPresented: $showingDetails, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
                MacComposerBalancePopover(
                    workspace: workspace, account: account,
                    openAllAccounts: {
                        showingDetails = false
                        showingOverview = true
                    },
                    openModelSettings: openModelSettings.map { action in
                        {
                            showingDetails = false
                            action()
                        }
                    },
                    close: { showingDetails = false }
                )
                .id(profile.id)
            }
        }
        .onChange(of: workspace.attachmentOwnerID) { _, _ in
            showingDetails = false
            showingOverview = false
        }
        .task(id: watchKey) {
            guard scenePhase == .active, profile.isEnabled, store.method(profile) != nil else { return }
            while !Task.isCancelled {
                await store.refreshAll([profile], manual: false)
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
            }
        }
        .sheet(isPresented: $showingOverview) {
            BalanceOverview(workspace: workspace, selected: profile.id)
        }
    }

    private var watchKey: String {
        let method = store.method(profile)?.rawValue ?? "off"
        return "\(profile.id.uuidString)-\(method)-\(scenePhase == .active)"
    }

    private func chipPresentation(entry: ProviderBalanceStore.Entry, enabled: Bool) -> MacComposerParityPolicy.BalanceChipOutput {
        let valid = entry.items.filter { ($0.resetAt ?? .distantFuture) > Date() }
        let candidates = valid.isEmpty ? entry.items : valid
        let ordered = candidates.sorted { ($0.fractionValue ?? 2) < ($1.fractionValue ?? 2) }
        let low = ordered.first { item in
            MacComposerParityPolicy.isLowBalance(
                remaining: item.remaining, total: item.total, unlimited: item.unlimited,
                stale: entry.stale, hidden: store.hidden,
                threshold: macBalanceThreshold(provider: profile, unit: item.unit))
        }
        let item = low ?? ordered.first(where: { $0.remaining != nil }) ?? ordered.first
        return MacComposerParityPolicy.balanceChip(.init(
            hidden: store.hidden, enabled: enabled, busy: entry.busy, stale: entry.stale,
            hasIssue: entry.issue != nil, remaining: item?.remaining, total: item?.total,
            unit: item?.unit ?? "", unlimited: item?.unlimited ?? false,
            lowThreshold: item.flatMap { macBalanceThreshold(provider: profile, unit: $0.unit) },
            resetAt: item?.resetAt
        ), isChinese: MacPermissionsText.isChinese)
    }
}

private func macBalanceThreshold(provider: ProviderProfile, unit: String) -> Decimal? {
    guard let saved = UserDefaults.standard.string(forKey: "balance.threshold.\(provider.id).\(unit)") else { return nil }
    return BalanceThresholdInput.value(saved)
}

private struct MacComposerBalancePopover: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let account: HostProviderAccount
    let openAllAccounts: () -> Void
    let openModelSettings: (() -> Void)?
    let close: () -> Void
    @ObservedObject private var store: ProviderBalanceStore

    init(workspace: HostAgentWorkspace, account: HostProviderAccount,
         openAllAccounts: @escaping () -> Void, openModelSettings: (() -> Void)?,
         close: @escaping () -> Void) {
        self.workspace = workspace
        self.account = account
        self.openAllAccounts = openAllAccounts
        self.openModelSettings = openModelSettings
        self.close = close
        _store = ObservedObject(wrappedValue: workspace.balances)
    }

    private var profile: ProviderProfile { account.profile }
    private var selectedMethod: BalanceMethod? { store.method(profile) }
    private var suggested: BalanceMethod? { BalanceMethod.suggested(for: profile.baseURL) }
    private var supportsTemplates: Bool { (try? BalanceMethod.newAPI.endpoint(for: profile.baseURL)) != nil }

    var body: some View {
        let entry = store.entries[profile.id] ?? ProviderBalanceStore.Entry()
        let hidden = store.hidden
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Text(verbatim: account.name)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                if selectedMethod != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        let wait = MacComposerParityPolicy.manualRefreshCooldownSeconds(
                            next: entry.next, last: entry.last, now: tick.date)
                        Button {
                            Task { await store.refresh(profile, manual: true) }
                        } label: {
                            Group {
                                if entry.busy { ProgressView().controlSize(.small) }
                                else if wait > 0 { Text(verbatim: "\(wait)s").monospacedDigit() }
                                else { Image(systemName: "arrow.clockwise") }
                            }
                            .frame(minWidth: 28, minHeight: 28)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .disabled(entry.busy || wait > 0 || !profile.isEnabled)
                        .help(macBalanceText("刷新余额", "Refresh balance"))
                        .accessibilityLabel(macBalanceText("刷新余额", "Refresh balance"))
                        .balanceControl("composer.balance.refresh")
                    }
                }
                Button {
                    store.hidden.toggle()
                } label: {
                    Image(systemName: hidden ? "eye.slash" : "eye")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .help(hidden ? macBalanceText("显示金额", "Reveal amounts") : macBalanceText("隐藏金额", "Hide amounts"))
                .accessibilityLabel(hidden ? macBalanceText("显示金额", "Reveal amounts") : macBalanceText("隐藏金额", "Hide amounts"))
                .balanceControl("composer.balance.mask")
                Button(action: close) {
                    Image(systemName: "xmark")
                        .frame(width: 28, height: 28)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help(macBalanceText("收起", "Collapse"))
                .accessibilityLabel(macBalanceText("收起", "Collapse"))
                .balanceControl("composer.balance.close")
            }

            Toggle(isOn: queryToggle) {
                Text(macBalanceText("查询此账户余额与额度", "Query this account’s balance"))
                    .font(.caption)
            }
            .toggleStyle(.switch)
            .controlSize(.small)
            .disabled(!profile.isEnabled || (selectedMethod == nil && suggested == nil))
            .balanceControl("composer.balance.toggle")

            Divider()

            if let method = selectedMethod {
                ScrollView {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(method.macSection)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                        if let issue = entry.issue {
                            Label(issue.macTitle, systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange)
                        } else if entry.items.contains(where: { item in
                            MacComposerParityPolicy.isLowBalance(
                                remaining: item.remaining, total: item.total, unlimited: item.unlimited,
                                stale: entry.stale, hidden: hidden,
                                threshold: macBalanceThreshold(provider: profile, unit: item.unit))
                        }) {
                            Label(macBalanceText("余额较低，可从模型菜单切换账户", "Balance low. Switch accounts in the model menu."),
                                  systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange)
                        }
                        if entry.items.isEmpty && entry.issue == nil {
                            HStack(spacing: 6) {
                                if entry.busy { ProgressView().controlSize(.small) }
                                Text(entry.busy ? macBalanceText("正在查询余额…", "Checking balance…")
                                               : macBalanceText("暂无数据，点按刷新查询。", "No data yet. Tap refresh to check."))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        ForEach(Array(entry.items.enumerated()), id: \.offset) { _, item in
                            balanceRow(item, hidden: hidden, stale: entry.stale)
                        }
                        if let date = entry.observed {
                            Text((entry.stale ? macBalanceText("上次成功 ", "Last successful ")
                                               : macBalanceText("更新于 ", "Updated "))
                                 + date.formatted(date: .abbreviated, time: .shortened))
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .privacySensitive()
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 190)
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    if let suggested {
                        Text(macBalanceText("开启后使用此账户已保存的密钥查询（\(suggested.macSection)）。",
                                            "Uses this account’s saved key to query \(suggested.macSection.lowercased())."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else if profile.baseURL.host?.lowercased() == "api.siliconflow.cn" {
                        Link(macBalanceText("请在硅基流动官网查看", "View on SiliconFlow"),
                             destination: URL(string: "https://cloud.siliconflow.cn")!)
                            .font(.caption)
                    } else if supportsTemplates {
                        HStack(spacing: 8) {
                            Button("New API") { enable(.newAPI) }
                            Button("Sub2API") { enable(.sub2API) }
                        }
                        .controlSize(.small)
                    } else {
                        Text(macBalanceText("此地址不支持自动查询，可在官网查看用量。",
                                            "Automatic checks are unavailable for this endpoint; check usage on the provider’s site."))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Divider()

            HStack(spacing: 8) {
                Button(macBalanceText("全部账户…", "All accounts…"), action: openAllAccounts)
                    .balanceControl("composer.balance.all")
                Spacer(minLength: 4)
                if let openModelSettings {
                    Button(macBalanceText("模型设置…", "Model settings…"), action: openModelSettings)
                }
            }
            .buttonStyle(.borderless)
            .font(.caption)
        }
        .padding(12)
        .frame(width: 326)
        .accessibilityElement(children: .contain)
        .balanceControl("composer.balance.details")
    }

    private var queryToggle: Binding<Bool> {
        Binding(
            get: { selectedMethod != nil },
            set: { isOn in
                if isOn {
                    if let suggested { enable(suggested) }
                } else {
                    store.set(nil, for: profile)
                }
            }
        )
    }

    private func enable(_ method: BalanceMethod) {
        store.set(method, for: profile)
        Task { await store.refresh(profile, manual: true) }
    }

    @ViewBuilder
    private func balanceRow(_ item: BalanceItem, hidden: Bool, stale: Bool) -> some View {
        let fraction = item.fractionValue
        let low = MacComposerParityPolicy.isLowBalance(
            remaining: item.remaining, total: item.total, unlimited: item.unlimited,
            stale: stale, hidden: hidden, threshold: macBalanceThreshold(provider: profile, unit: item.unit))
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(verbatim: item.label)
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 6)
                Text(verbatim: hidden ? "••••" : MacComposerParityPolicy.balanceItemHeadline(
                    remaining: item.remaining, total: item.total, unit: item.unit,
                    unlimited: item.unlimited, isChinese: MacPermissionsText.isChinese))
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(low ? Color.orange : Color.primary)
            }
            if !hidden, let fraction, !item.unlimited {
                ProgressView(value: min(1, max(0, fraction)))
                    .tint(low ? .orange : .accentColor)
            }
            if let reset = item.resetAt {
                Text(macBalanceText("重置 ", "Resets ") + reset.formatted(date: .abbreviated, time: .shortened))
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private extension BalanceItem {
    var fractionValue: Double? {
        guard let remaining, let total, total > 0 else { return nil }
        return (remaining as NSDecimalNumber).dividing(by: total as NSDecimalNumber).doubleValue
    }
}

/// Keep a native target/action as the detail form inserts the balance section
/// and changes row identities. Bind the action to the displayed account.
struct MacBalanceDisableButton: NSViewRepresentable {
    static let identifier = "providers.balance.disable"
    let title: String
    let disable: @MainActor () -> Void

    @MainActor final class Coordinator: NSObject {
        var disable: (@MainActor () -> Void)?
        @objc func disableAccountQuery(_ sender: NSButton) { disable?() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(title: title, target: context.coordinator, action: #selector(Coordinator.disableAccountQuery(_:)))
        button.identifier = NSUserInterfaceItemIdentifier(Self.identifier)
        button.setAccessibilityIdentifier(Self.identifier)
        button.hasDestructiveAction = true
        return button
    }

    func updateNSView(_ button: NSButton, context: Context) {
        context.coordinator.disable = disable
        button.title = title
    }
}
#endif
