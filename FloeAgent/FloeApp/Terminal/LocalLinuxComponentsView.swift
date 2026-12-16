// SPDX-License-Identifier: MPL-2.0

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import FloeExecution
import FloeEnvironments

private extension LinuxSoftwareGroup {
    var title: String {
        let t = IDELanguageRunText.t
        return switch self {
        case .recommended: t("全部常用组件", "All common components")
        case .basics: t("基础工具", "Essentials")
        case .development: t("开发工具", "Development")
        case .science: t("科学计算与数据处理", "Scientific Python")
        case .multimedia: t("音视频工具", "Media tools")
        case .graphics: t("图形诊断", "Graphics diagnostics")
        }
    }

    var icon: String {
        switch self {
        case .recommended: "square.stack.3d.up"
        case .basics: "terminal"
        case .development: "hammer"
        case .science: "chart.xyaxis.line"
        case .multimedia: "film"
        case .graphics: "display"
        }
    }
}

/// A machine-level settings entry has no authority to silently pick a project.
struct LocalLinuxComponentsView: View {
    let environmentID: String?
    @EnvironmentObject private var app: AppEnvironment
    @State private var targets: [ContainerRecord]?
    @State private var loadFailed = false
    @ObservedObject private var jobs = EnvironmentPackageJobs.shared
    private let t = IDELanguageRunText.t

    var body: some View {
        Group {
            if loadFailed {
                ContentUnavailableView(t("无法读取 Linux 环境", "Couldn’t load Linux environments"),
                                       systemImage: "exclamationmark.triangle")
            } else if let targets {
                if let id = environmentID, let target = targets.first(where: { $0.id == id }) {
                    LinuxSoftwareList(target: target).id(id)
                } else if targets.isEmpty || environmentID != nil {
                    ContentUnavailableView(t("没有可用的 Linux 环境", "No available Linux environment"),
                                           systemImage: "terminal",
                                           description: Text(t("请先在项目或会话中启用 Linux。", "Enable Linux in a project or session first.")))
                } else {
                    List {
                        Section(t("选择安装位置", "Select a destination")) {
                            ForEach(targets) { target in
                                NavigationLink {
                                    LinuxSoftwareList(target: target)
                                } label: {
                                    HStack {
                                        Label(Self.name(target), systemImage: EnvironmentManagerView.icon(target.kind))
                                        if jobs.running.contains(target.id) { ProgressView() }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                ProgressView()
            }
        }
        .navigationTitle(t("Linux 软件组件", "Linux software"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: environmentID) {
            do {
                try await app.environmentRegistry.prepare()
                targets = await app.environmentRegistry.all().filter {
                    $0.kind.isWritableLayer && $0.effectiveExecutionBackend == .linuxVM && $0.state == .active && !$0.requiresRebuild
                }
                loadFailed = false
            } catch { loadFailed = true }
        }
    }

    static func name(_ record: ContainerRecord) -> String {
        if let name = record.name, !name.isEmpty { return name }
        return EnvironmentManagerView.title(record.kind) + " · " + record.id.prefix(8)
    }
}

private struct LinuxSoftwareList: View {
    let target: ContainerRecord
    @EnvironmentObject private var app: AppEnvironment
    @ObservedObject private var jobs = EnvironmentPackageJobs.shared
    @State private var startup: LinuxSharedStartupStatus?
    @State private var confirmation: LocalLinuxComponentsService.Plan?
    private let service = LocalLinuxComponentsService.shared
    private let t = IDELanguageRunText.t
    private var busy: Bool { jobs.running.contains(target.id) }
    private var status: LocalLinuxComponentsService.Status { service.status(target.id) }

    var body: some View {
        Form {
            Section {
                LabeledContent(t("安装位置", "Destination"), value: LocalLinuxComponentsView.name(target))
                Button {
                    service.start(.check, id: target.id, app: app)
                } label: {
                    Label(t("检查已安装版本", "Check installed versions"), systemImage: "arrow.clockwise")
                }
                .disabled(busy)
                .accessibilityIdentifier("linux.software.check")
                if let phase = status.phase {
                    if let startup {
                        LinuxStartupProgressRow(status: startup)
                    } else {
                        HStack { ProgressView().controlSize(.small); Text(phase) }
                    }
                    if status.canCancel {
                        Button(t("取消操作", "Cancel operation"), role: .cancel) { service.cancel(target.id) }
                    }
                } else if let message = status.message {
                    Text(message).foregroundStyle(status.failed ? Color.orange : Color.secondary)
                }
                if !status.details.isEmpty {
                    DisclosureGroup(t("查看详情", "Details")) {
                        Text(verbatim: status.details).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
            } footer: {
                Text(t("检查会按需启动 Linux。查看系统组件方案会联网更新软件源索引。",
                       "Checks start Linux if needed. Reviewing system packages refreshes package lists online."))
            }
            ForEach(LinuxSoftwareGroup.allCases) { group in
                component(group)
            }
        }
        .navigationTitle(t("Linux 软件组件", "Linux software"))
        .navigationBarTitleDisplayMode(.inline)
        .task(id: status.phase) {
            startup = nil
            guard status.phase != nil else { return }
            while !Task.isCancelled {
                let progress = await FloePlatformServices.shared.activeLinuxStartup()
                guard !Task.isCancelled else { return }
                startup = progress
                try? await Task.sleep(for: .milliseconds(600))
            }
        }
    }

    private func component(_ group: LinuxSoftwareGroup) -> some View {
        let missing = group.packages.filter { status.versions?[$0] == nil }
        return Section {
            Label(group.title, systemImage: group.icon).font(.headline)
            Text(group == .recommended ? t("一次检查并补齐下方五组组件。", "Check and install missing items across all five groups.") : group.commands.joined(separator: " · ")).font(.subheadline).foregroundStyle(.secondary)
            if let versions = status.versions {
                DisclosureGroup(t("已安装", "Installed") + " \(group.packages.count - missing.count)/\(group.packages.count)") {
                    ForEach(group.packages, id: \.self) { name in
                        LabeledContent(name, value: versions[name] ?? t("未安装", "Missing"))
                    }
                }
            }
            if let plan = status.plan, plan.group == group {
                preview(plan)
            } else {
                Button(missing.isEmpty ? t("验证组件", "Verify components") : t("查看安装方案", "Review installation")) {
                    service.start(.prepare(group), id: target.id, app: app)
                }
                .disabled(busy)
                .accessibilityIdentifier("linux.software.review." + group.rawValue)
            }
        } footer: {
            if group == .graphics {
                Text(t("图形诊断工具不包含桌面或显示服务。", "Diagnostics do not include a desktop or display server."))
            }
        }
    }

    @ViewBuilder private func preview(_ plan: LocalLinuxComponentsService.Plan) -> some View {
        let unknown = t("暂时无法估算", "Estimate unavailable")
        LabeledContent(t("将安装", "To install"), value: plan.missing.joined(separator: ", "))
        if plan.group == .recommended && !LinuxSoftwareGroup.split(plan.missing).python.isEmpty {
            Text(t("大小估算仅含系统软件包，Python 包会另行下载。", "Estimates cover system packages only. Python packages download separately."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        LabeledContent(t("预计下载", "Estimated download"), value: plan.download ?? unknown)
        LabeledContent(t("新增占用", "Additional storage"), value: plan.disk ?? unknown)
        Text(plan.group == .science
             ? t("将通过所选环境的 Python 包管理器安装，依赖大小由软件源决定。", "The selected Python environment manages installation. Dependency sizes vary by source.")
             : t("将下载系统软件包，可能更新依赖。安装期间请勿停止 Linux。", "System packages may update dependencies. Keep Linux running during installation."))
            .font(.footnote).foregroundStyle(.secondary)
        Button(t("安装缺少的组件", "Install missing components")) { confirmation = plan }
            .disabled(busy)
            .accessibilityIdentifier("linux.software.install." + plan.group.rawValue)
            .confirmationDialog(t("确认联网安装？", "Download and install?"),
                                isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
                                titleVisibility: .visible, presenting: confirmation) { approved in
                Button(t("确认安装", "Install")) {
                    service.start(.install(approved), id: target.id, app: app)
                }
                Button(t("取消", "Cancel"), role: .cancel) {}
            } message: { approved in
                Text(LocalLinuxComponentsView.name(target) + " · " + approved.group.title + "\n" + approved.missing.joined(separator: ", "))
            }
    }
}
#endif
