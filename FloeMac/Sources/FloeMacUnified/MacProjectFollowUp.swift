// SPDX-License-Identifier: MPL-2.0

import Combine
import FloeMacBridgeProtocol
import SwiftUI

/// Unified Mac status and review surface for project-scoped quote-draft
/// continuation and proactive follow-up. Reads and acts on the live embedded
/// `BridgeService` directly; it does not touch `HostAgentWorkspace` or the
/// workspace root view, and exposes no shell or external-send action.
@MainActor
final class MacProjectFollowUpCenter: ObservableObject {
    @Published private(set) var overviews: [BridgeService.ProjectFollowUpOverview] = []
    @Published private(set) var isRefreshing = false
    @Published var errorMessage: String?
    @Published var receipt: BridgeProjectFollowUp.QuoteDraftReceipt?
    @Published var receiptMarkdown = ""
    @Published var showingReceipt = false

    private let serviceProvider: @Sendable () async -> BridgeService?

    init(serviceProvider: @escaping @Sendable () async -> BridgeService?) {
        self.serviceProvider = serviceProvider
    }

    convenience init(model: BridgeAppModel) {
        self.init(serviceProvider: { [weak model] in
            await MainActor.run { model?.followUpService }
        })
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        guard let service = await serviceProvider() else {
            overviews = []
            return
        }
        overviews = await service.projectFollowUpOverview()
    }

    func confirm(clientID: String, taskID: String) async {
        await perform { service in
            try await service.confirmFollowUpTask(clientID: clientID, taskID: taskID)
        }
    }

    func cancel(clientID: String, taskID: String) async {
        await perform { service in
            try await service.cancelFollowUpTask(clientID: clientID, taskID: taskID)
        }
    }

    func setPaused(clientID: String, rule: BridgeProjectFollowUp.FollowUpRule, paused: Bool) async {
        await perform { service in
            try await service.pauseFollowUpRule(clientID: clientID, ruleID: rule.id, version: rule.version + 1, paused: paused)
        }
    }

    func revoke(clientID: String, rule: BridgeProjectFollowUp.FollowUpRule) async {
        await perform { service in
            try await service.revokeFollowUpRule(clientID: clientID, ruleID: rule.id)
        }
    }

    func openReceipt(clientID: String, taskID: String) async {
        guard let service = await serviceProvider() else { return }
        do {
            let (receipt, markdown) = try await service.followUpReceipt(clientID: clientID, taskID: taskID)
            self.receipt = receipt
            self.receiptMarkdown = markdown
            self.showingReceipt = true
            self.errorMessage = nil
        } catch {
            self.errorMessage = error.localizedDescription
        }
    }

    private func perform(_ operation: (BridgeService) async throws -> Void) async {
        guard let service = await serviceProvider() else { return }
        do {
            try await operation(service)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
        await refresh()
    }
}

/// Standalone SwiftUI entry mainline can embed in a settings pane or present
/// as a sheet from any Mac entry point.
struct MacProjectFollowUpView: View {
    @ObservedObject var center: MacProjectFollowUpCenter
    var onDone: (() -> Void)? = nil

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(MacPermissionsText.t("项目接续与主动跟进", "Project Continuation & Follow-Up")).font(.headline)
                Spacer()
                if let onDone {
                    Button(MacPermissionsText.t("完成", "Done"), action: onDone)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("mac.followup.done")
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: FloeTheme.minimumTarget + 4)
            Divider()
            Form {
                if let error = center.errorMessage {
                    Section { Text(error).foregroundStyle(.red) }
                }
                Section {
                    Text(MacPermissionsText.t(
                        "已配对的手机可为项目授权普通接续或主动报价草稿。Mac 只整理限定工作区内的 Markdown 纪要，不自动发送消息或执行命令。",
                        "Paired phones can authorize manual continuation or proactive quote drafts per project. The Mac only prepares Markdown notes inside the scoped workspace; it never sends messages or runs commands."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if center.overviews.isEmpty {
                    Section {
                        Text(MacPermissionsText.t("暂无已配对设备或跟进事项", "No paired devices or follow-up items yet"))
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(center.overviews, id: \.clientID) { overview in
                    Section(MacPermissionsText.t("设备：\(overview.clientName)", "Device: \(overview.clientName)")) {
                        ForEach(overview.rules) { rule in
                            ruleRow(clientID: overview.clientID, rule: rule)
                        }
                        ForEach(overview.tasks) { task in
                            taskRow(clientID: overview.clientID, task: task)
                        }
                        if overview.rules.isEmpty && overview.tasks.isEmpty {
                            Text(MacPermissionsText.t("此设备暂无项目规则或草稿", "No project rules or drafts for this device"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 690, height: 540)
        .task {
            await center.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
                await center.refresh()
            }
        }
        .sheet(isPresented: $center.showingReceipt) {
            MacProjectFollowUpReceiptView(receipt: center.receipt, markdown: center.receiptMarkdown)
        }
        .accessibilityIdentifier("mac.followup.view")
    }

    @ViewBuilder
    private func ruleRow(clientID: String, rule: BridgeProjectFollowUp.FollowUpRule) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(rule.watchPath) · \(rule.ownerLabel)").lineLimit(1)
                Text(rule.expiresAt, format: .dateTime.year().month().day().hour().minute())
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(ruleStatus(rule)).font(.caption).foregroundStyle(.secondary)
            if !rule.isRevoked {
                Button(rule.isPaused ? MacPermissionsText.t("恢复", "Resume") : MacPermissionsText.t("暂停", "Pause")) {
                    Task { await center.setPaused(clientID: clientID, rule: rule, paused: !rule.isPaused) }
                }
                .buttonStyle(.borderless)
                Button(MacPermissionsText.t("撤回", "Revoke"), role: .destructive) {
                    Task { await center.revoke(clientID: clientID, rule: rule) }
                }
                .buttonStyle(.borderless)
            }
        }
        .accessibilityIdentifier("mac.followup.rule.\(rule.id)")
    }

    @ViewBuilder
    private func taskRow(clientID: String, task: BridgeProjectFollowUp.QuoteDraftTask) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(task.title).lineLimit(1)
                Text(task.sourcePath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Text(taskState(task.state)).font(.caption).foregroundStyle(.secondary)
            if task.draftRelativePath != nil {
                Button(MacPermissionsText.t("回执", "Receipt")) {
                    Task { await center.openReceipt(clientID: clientID, taskID: task.id) }
                }
                .buttonStyle(.borderless)
            }
            if task.requiresConfirmation {
                Button(MacPermissionsText.t("确认", "Confirm")) {
                    Task { await center.confirm(clientID: clientID, taskID: task.id) }
                }
                .buttonStyle(.borderless)
                Button(MacPermissionsText.t("取消", "Cancel"), role: .destructive) {
                    Task { await center.cancel(clientID: clientID, taskID: task.id) }
                }
                .buttonStyle(.borderless)
            }
        }
        .accessibilityIdentifier("mac.followup.task.\(task.id)")
    }

    private func ruleStatus(_ rule: BridgeProjectFollowUp.FollowUpRule) -> String {
        if rule.isRevoked { return MacPermissionsText.t("已撤回", "Revoked") }
        if rule.isPaused { return MacPermissionsText.t("已暂停", "Paused") }
        if rule.expiresAt <= Date() { return MacPermissionsText.t("已过期", "Expired") }
        return MacPermissionsText.t("跟进中", "Active")
    }

    private func taskState(_ state: BridgeProjectFollowUp.TaskState) -> String {
        switch state {
        case .pendingConfirmation: MacPermissionsText.t("待确认", "Pending")
        case .completed: MacPermissionsText.t("已确认草稿", "Draft Ready")
        case .cancelled: MacPermissionsText.t("已取消", "Cancelled")
        case .failed: MacPermissionsText.t("需核对", "Needs Review")
        }
    }
}

private struct MacProjectFollowUpReceiptView: View {
    let receipt: BridgeProjectFollowUp.QuoteDraftReceipt?
    let markdown: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(MacPermissionsText.t("报价草稿回执", "Quote Draft Receipt")).font(.headline)
                Spacer()
                Button(MacPermissionsText.t("完成", "Done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
            Divider()
            Form {
                if let receipt {
                    Section {
                        LabeledContent("Task ID", value: receipt.taskID)
                        LabeledContent("SHA-256", value: receipt.draftSHA256)
                        Text(MacPermissionsText.t("仅本地草稿，未发送，未执行命令。",
                                                  "Local draft only. Nothing was sent or executed."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section {
                    Text(markdown).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 620, height: 520)
    }
}
