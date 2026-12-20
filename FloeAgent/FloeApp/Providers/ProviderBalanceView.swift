// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit) || FLOE_UNIFIED_MAC
import SwiftUI
import FloeCore
import FloeProviders

private func bt(_ zh: String, _ en: String) -> String { FloeL10n.bilingual(chinese: zh, english: en) }

private extension BalanceMethod {
    var name: String {
        switch self {
        case .deepSeek: "DeepSeek"
        case .moonshot: "Moonshot"
        case .stepFun: "StepFun"
        case .mimo: "MiMo"
        case .openRouter: "OpenRouter"
        case .newAPI: "New API"
        case .sub2API: "Sub2API"
        case .kimiCode: "Kimi Code"
        case .zhipu: "GLM Coding Plan"
        case .miniMax: "MiniMax Token Plan"
        }
    }
    var section: String {
        switch self {
        case .openRouter, .newAPI: bt("密钥额度", "Key limit")
        case .kimiCode, .zhipu, .miniMax: bt("套餐", "Plan")
        case .sub2API: bt("站点额度", "Service quota")
        default: bt("账户余额", "Account balance")
        }
    }
}

private extension BalanceItem {
    var fraction: Double? {
        guard let remaining, let total, total > 0 else { return nil }
        return NSDecimalNumber(decimal: remaining / total).doubleValue
    }
    func display(_ value: Decimal) -> String {
        let rounded = value.formatted(.number.precision(.fractionLength(0...8)))
        let text = value != 0 && abs(value) < Decimal(sign: .plus, exponent: -8, significand: 1)
            ? NSDecimalNumber(decimal: value).stringValue : rounded
        switch unit {
        case "percent": return text + "%"
        case "points": return bt(text + " 点", text + " points")
        case "count": return bt(text + " 次", text + " uses")
        default: return unit + " " + text
        }
    }
    var headline: String {
        if unlimited { return bt("未设上限", "No limit") }
        if let remaining { return display(remaining) }
        if let total { return bt("上限 ", "Limit ") + display(total) }
        return bt("暂时查不到", "Unavailable")
    }
}

private extension BalanceIssue {
    var title: String {
        switch self {
        case .credentials: bt("请检查已保存的密钥", "Check the saved key")
        case .forbidden: bt("查询被拒绝，请检查权限", "Query declined. Check permissions.")
        case .offline: bt("暂时无法连接", "Unable to connect")
        case .unsupported: bt("查询接口暂不可用", "Query unavailable")
        case .limited: bt("请求较多，请稍后重试", "Rate limited. Try again later.")
        }
    }
}

extension ProviderBalanceStore {
    func summary(_ p: ProviderProfile, compact: Bool = false) -> String? {
        guard let method = method(p), p.isEnabled else { return nil }
        let section = method.section
        if hidden { return compact ? "••••" : section + " · ••••" }
        guard let state = entries[p.id] else { return section }
        guard !state.items.isEmpty else {
            if let issue = state.issue { return compact ? bt("查询失败", "Check failed") : issue.title }
            return state.busy ? bt("查询中…", "Checking…") : section
        }
        var rows = state.items
        let warning = rows.firstIndex { item in
            guard !state.stale, let left = item.remaining,
                  let threshold = balanceThreshold(provider: p, unit: item.unit) else { return false }
            return left < threshold
        }
        // Never compare currencies. For rate windows prefer the tightest remaining fraction.
        if let warning {
            let item = rows.remove(at: warning)
            rows.insert(item, at: 0)
        } else if method == .kimiCode || method == .zhipu || method == .miniMax {
            rows.sort { ($0.fraction ?? 2) < ($1.fraction ?? 2) }
        }
        let count = compact ? 1 : 2
        let amounts = rows.prefix(count).map { item in
            if item.unit == "percent" || item.unit == "count" {
                if item.unlimited { return item.label + " · " + item.headline }
                return item.label + " " + bt("剩余 " + item.headline, item.headline + " left")
            }
            return item.headline
        }.joined(separator: " · ")
        let suffix = rows.count > count ? " +\(rows.count - count)" : ""
        let scope: String
        if !compact { scope = section }
        else if method == .openRouter || method == .newAPI { scope = bt("密钥", "Key") }
        else if method == .sub2API { scope = bt("额度", "Quota") }
        else { scope = "" }
        let status = state.stale ? bt("上次", "Last") : warning != nil ? bt("余额较低", "Low balance") : ""
        return [status, scope, amounts + suffix].filter { !$0.isEmpty }.joined(separator: " · ")
    }
}

#if canImport(UIKit) && !FLOE_UNIFIED_MAC
struct ComposerBalanceSummary: Equatable {
    let text: String
    let symbol: String
    let warning: Bool

    init(entry: ProviderBalanceStore.Entry, provider: ProviderProfile, hidden: Bool, enabled: Bool) {
        let valid = entry.items.filter { ($0.resetAt ?? .distantFuture) > Date() }
        let candidates = valid.isEmpty ? entry.items : valid
        let ordered = candidates.sorted { ($0.fraction ?? 2) < ($1.fraction ?? 2) }
        let low = ordered.first { item in
            guard !entry.stale, !item.unlimited, let left = item.remaining else { return false }
            if let threshold = balanceThreshold(provider: provider, unit: item.unit) { return left < threshold }
            return left <= 0 || (item.fraction ?? 1) < 0.2
        }
        let item = low ?? ordered.first(where: { $0.remaining != nil }) ?? ordered.first
        warning = !hidden && (low != nil || entry.issue != nil)
        if entry.busy { symbol = "arrow.triangle.2.circlepath" }
        else if warning { symbol = "exclamationmark.circle" }
        else if entry.stale && item != nil { symbol = "clock" }
        else { symbol = "creditcard" }
        if !enabled { text = bt("余额", "Balance") }
        else if hidden { text = "••••" }
        else if let item {
            let prefix = entry.stale ? bt("上次 ", "Last ") : ""
            if item.unlimited { text = prefix + item.headline }
            else if let amount = item.remaining, ["CNY", "USD"].contains(item.unit) {
                let formatted = amount.formatted(.number.precision(.fractionLength(2...6)))
                let number = amount != 0 && abs(amount) < Decimal(sign: .plus, exponent: -6, significand: 1)
                    ? NSDecimalNumber(decimal: amount).stringValue : formatted
                text = prefix + (item.unit == "CNY" ? "¥" : "$") + number
            } else if item.unit == "count", let fraction = item.fraction {
                text = prefix + (fraction > 0 && fraction < 0.0001 ? "<0.01%" :
                    fraction.formatted(.percent.precision(.fractionLength(0...2))))
            } else { text = prefix + item.headline }
        } else if entry.issue != nil { text = bt("查询失败", "Check failed") }
        else { text = entry.busy ? bt("查询中", "Checking") : bt("余额", "Balance") }
    }
}

#if DEBUG
/// No credentials or application preferences are touched by the narrow-width UI fixture.
@MainActor
enum ComposerBalanceFixture {
    static var active: Bool {
        ComposerDraftStore.isHomeComposerUITestEnabled &&
            ProcessInfo.processInfo.arguments.contains("--ui-test-balance-row")
    }
    static let profile = ProviderProfile(kind: .custom, wireProtocol: .openAIChatCompletions,
                                         baseURL: URL(string: "https://balance.invalid/v1")!)
    static let store: ProviderBalanceStore = {
        let defaults = UserDefaults(suiteName: "org.floeagent.uitests.balance")!
        let result = ProviderBalanceStore(defaults: defaults, read: { _ in Data("fixture".utf8) },
            request: { _, _, _ in [.init(label: "CNY", unit: "CNY", remaining: Decimal(12860) / 100)] })
        result.set(.deepSeek, for: profile)
        return result
    }()
}
#endif

private extension ProviderBalanceStore {
    static var composerStore: ProviderBalanceStore {
        #if DEBUG
        if ComposerBalanceFixture.active { return ComposerBalanceFixture.store }
        #endif
        return .shared
    }
}

struct ComposerBalanceButton: View {
    let provider: ProviderProfile
    @ObservedObject var center: ConversationCenter
    @Binding var expandedAccount: UUID?
    @ObservedObject private var store = ProviderBalanceStore.composerStore

    var body: some View {
        let enabled = store.method(provider) != nil
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            let entry = store.entries[provider.id] ?? .init()
            let badge = ComposerBalanceSummary(entry: entry, provider: provider, hidden: store.hidden, enabled: enabled)
            Button {
                expandedAccount = expandedAccount == provider.id ? nil : provider.id
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: badge.symbol)
                        .symbolEffect(.rotate, isActive: entry.busy)
                    Text(verbatim: badge.text).monospacedDigit().lineLimit(1).privacySensitive()
                }
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(badge.warning ? Color.orange : Color.secondary)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(FloeTheme.groupedSurface, in: Capsule())
                .fixedSize()
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("composer.balance")
            .accessibilityLabel(Text(bt("余额与额度", "Balances & limits") + " · " + (provider.displayName ?? provider.baseURL.host ?? "")))
            .accessibilityValue(Text(verbatim: [badge.text, entry.busy ? bt("刷新中", "Refreshing") :
                entry.issue?.title ?? (badge.warning ? bt("余额较低", "Low balance") : "")].joined(separator: " ")))
        }
        .modifier(BalanceWatch(providers: enabled ? [provider] : [], store: store))
    }
}

struct ComposerBalanceDetails: View {
    let provider: ProviderProfile
    @ObservedObject var center: ConversationCenter
    let close: () -> Void
    @ObservedObject private var store = ProviderBalanceStore.composerStore
    @State private var showing = false

    var body: some View {
        let enabled = store.method(provider) != nil
        let entry = store.entries[provider.id] ?? .init()
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 0) {
                Text(verbatim: provider.displayName ?? provider.baseURL.host ?? provider.kind.rawValue)
                    .font(.subheadline.bold()).lineLimit(1)
                Spacer(minLength: 4)
                if enabled {
                    TimelineView(.periodic(from: .now, by: 1)) { tick in
                        let wait = max(entry.next, entry.last.addingTimeInterval(30)).timeIntervalSince(tick.date)
                        Button {
                            Task { await store.refresh(provider, manual: true) }
                        } label: {
                            Group {
                                if entry.busy { ProgressView().controlSize(.small) }
                                else if wait > 0 { Text(verbatim: "\(Int(ceil(wait)))s").monospacedDigit() }
                                else { Image(systemName: "arrow.clockwise") }
                            }.frame(minWidth: 44, minHeight: 44)
                        }
                        .disabled(entry.busy || wait > 0)
                        .accessibilityLabel(bt("刷新余额", "Refresh balance"))
                        .accessibilityIdentifier("composer.balance.refresh")
                    }
                }
                Button(enabled ? bt("管理", "Manage") : bt("设置查询", "Configure")) { showing = true }
                    .frame(minHeight: 44)
                Button(action: close) {
                    Image(systemName: "xmark").frame(width: 44, height: 44)
                }.accessibilityLabel(bt("收起", "Collapse"))
                    .accessibilityIdentifier("composer.balance.close")
            }
            if enabled {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if let issue = entry.issue { Text(issue.title).foregroundStyle(.orange) }
                        else if ComposerBalanceSummary(entry: entry, provider: provider, hidden: store.hidden, enabled: enabled).warning {
                            Label(bt("余额较低，可从模型菜单切换账户", "Balance low. Switch accounts in the model menu."),
                                  systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                        }
                        if entry.items.isEmpty && entry.issue == nil {
                            Text(bt("正在查询余额…", "Checking balance…"))
                        }
                        ForEach(Array(entry.items.enumerated()), id: \.offset) { _, item in
                            LabeledContent(item.label, value: store.hidden ? "••••" : item.headline)
                            if let date = item.resetAt {
                                LabeledContent(bt("重置", "Resets"), value: date.formatted(date: .abbreviated, time: .shortened))
                                    .foregroundStyle(.secondary)
                            }
                        }
                        if let date = entry.observed {
                            LabeledContent(entry.stale ? bt("上次成功", "Last successful") : bt("更新于", "Updated"),
                                           value: date.formatted(date: .abbreviated, time: .shortened))
                                .foregroundStyle(.secondary)
                        }
                    }.privacySensitive()
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: 122)
                .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.balance.details")
        .sheet(isPresented: $showing) {
            NavigationStack {
                BalanceDetail(provider: provider)
                    .navigationTitle(bt("余额与额度", "Balances & limits"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(bt("完成", "Done")) { showing = false }
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            NavigationLink {
                                BalanceOverview(center: center)
                            } label: {
                                Text(bt("全部账户", "All accounts"))
                            }.accessibilityIdentifier("composer.balance.all")
                        }
                    }
            }
            .presentationDetents([.medium, .large])
        }
    }
}
#endif

extension View {
    @ViewBuilder
    func balanceControl(_ id: String) -> some View {
        accessibilityIdentifier(id)
            #if FLOE_MAC_HOST_SMOKE && FLOE_UNIFIED_MAC
            .background(MacWorkbenchButtonFrameReader { UnifiedMacSmoke.balanceFrames[id] = $0 })
            #endif
    }
}

struct ProviderBalanceHint: View {
    let provider: ProviderProfile
    #if FLOE_UNIFIED_MAC
    @ObservedObject var store: ProviderBalanceStore
    #else
    @ObservedObject private var store = ProviderBalanceStore.shared
    #endif
    var body: some View {
        if let text = store.summary(provider) {
            Text(verbatim: text).font(.caption).foregroundStyle(.secondary).lineLimit(2).privacySensitive()
        }
    }
}

private struct BalanceWatch: ViewModifier {
    let providers: [ProviderProfile]
    @ObservedObject var store: ProviderBalanceStore
    @Environment(\.scenePhase) var phase
    func body(content: Content) -> some View {
        content.task(id: phase == .active ? providers : []) {
            guard phase == .active, !providers.isEmpty else { return }
            while !Task.isCancelled {
                await store.refreshAll(providers, manual: false)
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
            }
        }
    }
}

struct BalanceOverview: View {
    #if FLOE_UNIFIED_MAC
    @ObservedObject var workspace: HostAgentWorkspace
    @ObservedObject private var store: ProviderBalanceStore
    @Environment(\.dismiss) private var dismiss
    init(workspace: HostAgentWorkspace, selected: UUID? = nil) {
        self.workspace = workspace
        self.store = workspace.balances
        _selected = State(initialValue: selected)
    }
    #else
    @ObservedObject var center: ConversationCenter
    @ObservedObject private var store = ProviderBalanceStore.shared
    @Environment(\.horizontalSizeClass) private var size
    #endif
    @State private var selected: UUID?
    @State private var refreshing = false
    @State private var result: String?
    private var profiles: [ProviderProfile] {
        #if FLOE_UNIFIED_MAC
        workspace.accounts.filter { $0.id != ProviderProfile.onDeviceProviderID && !$0.apiKey.isEmpty }.map(\.profile)
        #else
        center.configuredProviders.filter { $0.id != ProviderProfile.onDeviceProviderID && $0.secretRef != nil }
        #endif
    }
    private var selectedProfile: ProviderProfile? {
        profiles.first(where: { $0.id == selected }) ?? profiles.first
    }
    private func row(_ p: ProviderProfile) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(p.displayName ?? p.baseURL.host ?? "").font(.headline).lineLimit(2)
            if store.method(p) == nil || !p.isEnabled {
                Text(p.isEnabled ? bt("设置查询", "Configure") : bt("已停用", "Disabled"))
                    .font(.footnote).foregroundStyle(.secondary)
            } else if let text = store.summary(p) {
                Text(verbatim: text).font(.caption).foregroundStyle(.secondary).lineLimit(2).privacySensitive()
            }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 4).contentShape(Rectangle())
    }
    private var accountNote: String {
        result ?? bt("启用后向对应供应商查询。不同账户和币种分别显示。", "Enable each account to query its provider. Currencies and accounts stay separate.")
    }

    private var accounts: some View {
        List {
            Section {
                ForEach(profiles) { p in
                    #if FLOE_UNIFIED_MAC
                    Button { selected = p.id } label: { row(p) }
                        .buttonStyle(.plain)
                        .balanceControl("usage.balanceAccount." + p.id.uuidString)
                        .listRowBackground(selected == p.id
                            ? Color.accentColor.opacity(0.15) : Color.clear)
                    #else
                    if size == .regular {
                        Button { selected = p.id } label: { row(p) }
                            .buttonStyle(.plain)
                            .listRowBackground(selected == p.id ? Color.accentColor.opacity(0.13) : Color(uiColor: .secondarySystemGroupedBackground))
                    } else {
                        NavigationLink { BalanceDetail(provider: p) } label: { row(p) }
                    }
                    #endif
                }
            } header: { Text(bt("账户", "Accounts")) } footer: {
                #if !FLOE_UNIFIED_MAC
                Text(accountNote)
                #endif
            }
        }
    }
    private var content: some View {
        Group {
            if profiles.isEmpty {
                ContentUnavailableView(bt("暂无可查询的账户", "No accounts yet"), systemImage: "wallet.pass",
                    description: Text(bt("请先在「模型与供应商」保存密钥。", "Save a key in Models & Providers first.")))
            } else {
                #if FLOE_UNIFIED_MAC
                HStack(spacing: 0) {
                    VStack(alignment: .leading, spacing: 0) {
                        accounts
                        Divider()
                        Text(accountNote)
                            .font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(14)
                    }.frame(width: 242)
                    Divider()
                    if let p = selectedProfile {
                        BalanceDetail(provider: p, embedded: true, store: store)
                            .id(p).formStyle(.grouped)
                    }
                }
                #else
                if size == .regular {
                    HStack(spacing: 0) {
                        accounts.frame(minWidth: 210, idealWidth: 280, maxWidth: 320)
                        Divider()
                        if let p = selectedProfile {
                            BalanceDetail(provider: p, embedded: true).id(p.id)
                        }
                    }
                } else { accounts }
                #endif
            }
        }
        .accessibilityIdentifier("usage.balanceOverview")
        .modifier(BalanceWatch(providers: profiles, store: store))
    }

    var body: some View {
        #if FLOE_UNIFIED_MAC
        VStack(spacing: 0) {
            HStack {
                Text(bt("余额与额度", "Balances & limits")).font(.headline)
                Spacer()
                BalanceMaskButton(store: store)
                refreshButton
                Button(bt("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction).balanceControl("usage.balanceDone")
            }.padding().background(.background)
            Divider()
            content
        }
        .frame(minWidth: 690, idealWidth: 760, minHeight: 440, idealHeight: 560)
        .onChange(of: profiles.map(\.id), initial: true) { _, ids in
            if !ids.contains(where: { $0 == selected }) { selected = ids.first }
        }
        #else
        content
            .navigationTitle(bt("余额与额度", "Balances & limits"))
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    BalanceMaskButton(store: store)
                    refreshButton
                }
            }
        #endif
    }

    private var refreshButton: some View {
        Button {
            refreshing = true
            Task {
                let before = store.entries
                await store.refreshAll(profiles, manual: true)
                let queried = profiles.compactMap { p -> ProviderBalanceStore.Entry? in
                    guard let entry = store.entries[p.id], entry.last != before[p.id]?.last || entry.issue != before[p.id]?.issue else { return nil }
                    return entry
                }
                let failed = queried.filter { $0.issue != nil }.count
                let ok = queried.count - failed
                let skipped = profiles.count - queried.count
                result = bt("更新 \(ok) 项，失败 \(failed) 项，跳过 \(skipped) 项", "Updated \(ok), failed \(failed), skipped \(skipped)")
                refreshing = false
            }
        } label: { Label(bt("全部刷新", "Refresh all"), systemImage: "arrow.clockwise") }
        .disabled(refreshing || !profiles.contains { store.method($0) != nil && $0.isEnabled })
    }
}

private struct BalanceMaskButton: View {
    @ObservedObject var store: ProviderBalanceStore
    var body: some View {
        Button { store.hidden.toggle() } label: {
            Label(store.hidden ? bt("显示金额", "Reveal amounts") : bt("隐藏金额", "Hide amounts"),
                  systemImage: store.hidden ? "eye.slash" : "eye")
        }
        .balanceControl("usage.balanceMask")
    }
}

struct BalanceDetail: View {
    let provider: ProviderProfile
    var embedded = false
    #if FLOE_UNIFIED_MAC
    @ObservedObject var store: ProviderBalanceStore
    #else
    @ObservedObject private var store = ProviderBalanceStore.shared
    #endif
    @State private var custom: BalanceMethod?
    private var canQuery: Bool {
        #if FLOE_UNIFIED_MAC
        // The Mac overview only includes saved, keyed accounts. The host checks again on every read.
        provider.isEnabled
        #else
        provider.isEnabled && provider.secretRef != nil
        #endif
    }
    private var selected: BalanceMethod? { store.method(provider) }
    private var candidate: BalanceMethod? { custom ?? selected ?? BalanceMethod.suggested(for: provider.baseURL) }
    private var entry: ProviderBalanceStore.Entry { store.entries[provider.id] ?? .init() }
    var body: some View {
        Form {
            if let selected {
                Section {
                    if let issue = entry.issue {
                        Label(issue.title, systemImage: "exclamationmark.circle").foregroundStyle(.orange)
                    }
                    ForEach(Array(entry.items.enumerated()), id: \.offset) { _, item in
                        BalanceAmount(item: item, hidden: store.hidden, stale: entry.stale)
                    }
                    if !store.hidden, [.deepSeek, .moonshot, .stepFun, .mimo].contains(selected) {
                        ForEach(Set(entry.items.map(\.unit)).sorted(), id: \.self) { unit in
                            BalanceThreshold(provider: provider, unit: unit)
                        }
                    }
                    if let date = entry.observed {
                        LabeledContent(entry.stale ? bt("上次成功", "Last successful") : bt("更新于", "Updated"),
                                       value: date.formatted(date: .abbreviated, time: .shortened))
                    }
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        let until = max(entry.next, entry.last.addingTimeInterval(30))
                        Button {
                            Task { await store.refresh(provider, manual: true) }
                        } label: {
                            HStack {
                                Label(bt("刷新", "Refresh"), systemImage: "arrow.clockwise")
                                Spacer()
                                if entry.busy { ProgressView() }
                                else if until > context.date { Text(until, style: .timer) }
                            }
                        }.disabled(!provider.isEnabled || entry.busy || context.date < until)
                    }
                } header: { Text(selected.section) } footer: {
                    if selected == .openRouter {
                        Text(bt("这里只显示当前密钥的消费上限。账户积分请在官网查看。", "Only this key’s spending limit is shown. Check account credits on the website."))
                        Link(bt("查看账户积分", "View credits"), destination: URL(string: "https://openrouter.ai/settings/credits")!)
                    }
                }
            }
            Section {
                LabeledContent(bt("供应商", "Provider"), value: provider.displayName ?? provider.baseURL.host ?? "")
                if let suggested = BalanceMethod.suggested(for: provider.baseURL) {
                    LabeledContent(bt("自动匹配", "Detected"), value: suggested.name)
                } else if provider.baseURL.host?.lowercased() == "api.siliconflow.cn" {
                    Link(bt("请在硅基流动官网查看", "View on SiliconFlow"), destination: URL(string: "https://cloud.siliconflow.cn")!)
                } else if (try? BalanceMethod.newAPI.endpoint(for: provider.baseURL)) != nil {
                    Picker(bt("查询模板", "Query template"), selection: Binding(get: { candidate }, set: { choice in
                        if selected != nil { store.set(nil, for: provider) }
                        custom = choice
                    })) {
                        Text(bt("请选择", "Select")).tag(nil as BalanceMethod?)
                        Text("New API").tag(BalanceMethod.newAPI as BalanceMethod?)
                        Text("Sub2API").tag(BalanceMethod.sub2API as BalanceMethod?)
                    }
                } else { Text(bt("此地址不支持查询", "Unsupported endpoint")) }
                if let candidate, let url = try? candidate.endpoint(for: provider.baseURL) {
                    Text(verbatim: url.absoluteString).font(.footnote).foregroundStyle(.secondary)
                    if selected == nil {
                        Button(bt("启用并测试查询", "Enable and test")) {
                            store.set(candidate, for: provider)
                            Task { await store.refresh(provider, manual: true) }
                        }.disabled(!canQuery).balanceControl("providers.balance.enable")
                    }
                }
                if selected != nil {
                    #if FLOE_UNIFIED_MAC
                    MacBalanceDisableButton(title: bt("关闭查询", "Disable checks")) {
                        store.set(nil, for: provider)
                    }.fixedSize()
                    #else
                    Button(bt("关闭查询", "Disable checks"), role: .destructive) { store.set(nil, for: provider) }
                        .balanceControl("providers.balance.disable")
                    #endif
                }
            } header: { Text(bt("查询设置", "Query settings")) } footer: {
                Text(bt("仅使用此账户已保存的密钥。显示余额时每 10 分钟自动更新。", "Uses this account’s saved key only. Refreshes every 10 minutes while viewing balances."))
            }
        }
        #if !FLOE_UNIFIED_MAC
        .toolbar { if !embedded { ToolbarItem(placement: .topBarTrailing) { BalanceMaskButton(store: store) } } }
        #endif
        .modifier(BalanceWatch(providers: embedded ? [] : [provider], store: store))
    }
}

private func balanceThreshold(provider: ProviderProfile, unit: String) -> Decimal? {
    guard let saved = UserDefaults.standard.string(forKey: "balance.threshold.\(provider.id).\(unit)") else { return nil }
    return BalanceThresholdInput.value(saved)
}

enum BalanceThresholdInput {
    /// A decimal pad never supplies grouping separators. Reject mixed separators
    /// and partial parses instead of silently turning "0,50" into zero.
    static func value(_ input: String) -> Decimal? {
        let normalized = input.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "٫", with: ".")
        guard normalized.split(separator: ".", omittingEmptySubsequences: false).count <= 2,
              normalized.allSatisfy({ $0 == "." || $0.isWholeNumber }),
              let amount = Decimal(string: normalized, locale: Locale(identifier: "en_US_POSIX")),
              amount > 0 else { return nil }
        return amount
    }
}

private struct BalanceThreshold: View {
    @AppStorage private var threshold: String
    let unit: String
    init(provider: ProviderProfile, unit: String) {
        self.unit = unit
        _threshold = AppStorage(wrappedValue: "", "balance.threshold.\(provider.id).\(unit)")
    }
    var body: some View {
        LabeledContent(bt("低余额提醒", "Low balance") + " · " + unit) {
            TextField(bt("关闭", "Off"), text: $threshold)
                .multilineTextAlignment(.trailing)
                    #if canImport(UIKit)
                    .keyboardType(.decimalPad)
                    #else
                    .frame(maxWidth: 140)
                    #endif
                .accessibilityLabel(bt("低余额提醒", "Low balance") + " " + unit)
            if !threshold.isEmpty && BalanceThresholdInput.value(threshold) == nil {
                Text(bt("请输入正数", "Enter a positive amount")).font(.caption).foregroundStyle(.orange)
            }
        }
    }
}

private struct BalanceAmount: View {
    let item: BalanceItem
    let hidden: Bool
    let stale: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text(verbatim: item.label).font(.subheadline.weight(.medium))
                Spacer()
                if !hidden && !item.unlimited && item.remaining != nil {
                    Text(stale ? bt("上次剩余", "Last remaining") : bt("剩余", "Remaining"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if hidden { Text("••••").accessibilityLabel(bt("已隐藏", "Hidden")) }
            else {
                if !stale, let fraction = item.fraction, fraction < 0.2 {
                    Label(bt("剩余额度不足 20%", "Less than 20% remaining"), systemImage: "exclamationmark.circle").font(.footnote).foregroundStyle(.orange)
                }
                Text(verbatim: item.headline).font(.title2.weight(.semibold)).monospacedDigit()
                    .accessibilityLabel(Text(verbatim: bt("剩余 ", "Remaining ") + item.headline))
                    .foregroundStyle(!stale && (item.fraction ?? 1) < 0.2 ? Color.orange : Color.primary)
                if let fraction = item.fraction, !item.unlimited {
                    ProgressView(value: min(1, max(0, fraction))).tint(!stale && fraction < 0.2 ? .orange : .accentColor)
                    if let total = item.total, item.unit != "percent" {
                        LabeledContent(bt("上限", "Limit"), value: item.display(total))
                    }
                }
                if let amount = item.toppedUp { LabeledContent(bt("充值", "Purchased"), value: item.display(amount)) }
                if let amount = item.granted { LabeledContent(bt("赠送", "Granted"), value: item.display(amount)) }
            }
            if let reset = item.resetAt {
                LabeledContent(bt("重置时间", "Resets"), value: reset.formatted(date: .abbreviated, time: .shortened))
            }
        }.privacySensitive().padding(.vertical, 5)
    }
}
#endif
