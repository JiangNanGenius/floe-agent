// SPDX-License-Identifier: MPL-2.0

import Combine
import FloeDeviceSync
import FloeMacBridgeProtocol
import SwiftUI

struct MacProjectFollowUpEntry: View {
    @ObservedObject var model: BridgeAppModel
    @ObservedObject var sync: DeviceHistorySyncCenter
    let host: PairedDraftHost?
    @State private var review: MacProjectFollowUpCenter?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label(MacPermissionsText.t("项目接续与主动跟进", "Project Continuation & Follow-Up"),
                      systemImage: "doc.text.magnifyingglass")
                Spacer()
                Button(MacPermissionsText.t("查看报价草稿", "Review quotes")) {
                    review = MacProjectFollowUpCenter(model: model, sync: sync, host: host)
                }
                .accessibilityIdentifier("mac.followup.open")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { model.smokeFollowUpFrame = $0 })
                #endif
            }.padding()
            Divider()
            DeviceHistorySyncSettings(center: sync)
        }
        .sheet(item: $review) { center in
            MacProjectFollowUpView(center: center, onDone: { review = nil })
                #if FLOE_MAC_HOST_SMOKE
                .onAppear { model.smokeFollowUp = center }
                .onDisappear { model.smokeFollowUp = nil }
                #endif
        }
        .onChange(of: sync.activeDraftGrants) { _, _ in review?.invalidatePairedRows() }
        .onChange(of: sync.peers) { _, _ in review?.invalidateStalePeers() }
        .onChange(of: model.clients.map { $0.0 }) { _, ids in review?.invalidateLegacyRows(Set(ids)) }
    }
}

@MainActor
final class MacProjectFollowUpCenter: ObservableObject, Identifiable {
    @Published private(set) var overviews: [BridgeService.ProjectFollowUpOverview] = []
    @Published private(set) var isRefreshing = false
    @Published var errorMessage: String?
    @Published var receipt: BridgeProjectFollowUp.QuoteDraftReceipt?
    @Published var receiptMarkdown = ""
    @Published var showingReceipt = false

    private weak var model: BridgeAppModel?
    private let sync: DeviceHistorySyncCenter
    private let host: PairedDraftHost?
    private var routes: [String: MacDraftRoute] = [:]
    private var generation = 0
    private var receiptOwner: String?
    private var previewTicket = UUID()

    init(model: BridgeAppModel, sync: DeviceHistorySyncCenter, host: PairedDraftHost?) {
        self.model = model
        self.sync = sync
        self.host = host
    }

    func invalidateLegacyRows(_ ids: Set<String>) {
        generation &+= 1
        previewTicket = UUID()
        if let owner = receiptOwner, !owner.hasPrefix("paired/"), !ids.contains(owner) { clearReceipt() }
        overviews.removeAll { !$0.clientID.hasPrefix("paired/") && !ids.contains($0.clientID) }
    }

    func invalidateStalePeers() {
        if routes.values.contains(where: { !$0.isCurrent(sync) }) { invalidatePairedRows() }
    }

    func invalidatePairedRows() {
        generation &+= 1
        previewTicket = UUID()
        routes = routes.filter { $0.value.isCurrent(sync) }
        if let owner = receiptOwner, owner.hasPrefix("paired/"), routes[owner] == nil { clearReceipt() }
        overviews.removeAll { $0.clientID.hasPrefix("paired/") && routes[$0.clientID] == nil }
        Task { await refresh() }
    }

    func clearReceipt() {
        previewTicket = UUID()
        showingReceipt = false
        receiptOwner = nil
        receipt = nil
        receiptMarkdown = ""
    }

    func refresh() async {
        guard !isRefreshing else { return }
        isRefreshing = true
        defer { isRefreshing = false }
        let stamp = generation
        let ticket = previewTicket
        let service = model?.followUpService
        var rows = await service?.projectFollowUpOverview() ?? []
        guard service === model?.followUpService else {
            invalidateLegacyRows([])
            return
        }
        var fresh: [String: MacDraftRoute] = [:]
        if let host {
            for peer in sync.peers {
                guard let grant = peer.projectDraftGrant, sync.activeDraftGrants.contains(grant) else { continue }
                do {
                    for project in try await host.projects(peer: peer.id, grant: grant) {
                        let route = MacDraftRoute(peer: peer.id, grant: grant, project: project.id)
                        guard route.isCurrent(sync) else { continue }
                        fresh[route.key] = route
                        rows.append(.init(clientID: route.key, clientName: peer.name + " · " + project.id,
                                          rules: project.rules, tasks: project.tasks))
                    }
                } catch { errorMessage = error.localizedDescription }
            }
        }
        guard stamp == generation, fresh.values.allSatisfy({ $0.isCurrent(sync) }) else { return }
        // A client may remain paired while this task is cancelled, revoked,
        // confirmed, or its source root replaced. Never refresh by client alone.
        if ticket == previewTicket, let owner = receiptOwner, let open = receipt {
            let task = rows.first { $0.clientID == owner }?.tasks.first { $0.id == open.taskID }
            if !showingReceipt || !Self.matches(open, task) {
                clearReceipt()
            } else {
                let verified = try? await readPreview(clientID: owner, taskID: open.taskID)
                if ticket == previewTicket, verified?.0 != open { clearReceipt() }
            }
        }
        guard stamp == generation, fresh.values.allSatisfy({ $0.isCurrent(sync) }) else { return }
        routes = fresh
        if rows != overviews { overviews = rows }
    }

    private func request(_ id: String, _ action: String, _ input: [String: BridgeValue],
                         legacy: (BridgeService) async throws -> [String: BridgeValue]) async throws -> [String: BridgeValue] {
        if id.hasPrefix("paired/") {
            guard let route = routes[id], route.isCurrent(sync), let host else { throw BridgeFailure.authentication }
            let bytes = try BridgeWire.encode(["version": BridgeValue.integer(1), "projectID": .string(route.project),
                                               "action": .string(action), "input": .object(input)])
            let reply = try await host.handle(peer: route.peer, grant: route.grant, request: bytes)
            guard route.isCurrent(sync), routes[id] == route else { throw BridgeFailure.authentication }
            return try BridgeWire.decode([String: BridgeValue].self, from: reply)
        }
        guard let service = model?.followUpService else { throw BridgeFailure.authentication }
        return try await legacy(service)
    }

    func confirm(clientID: String, taskID: String) async {
        await perform(clientID, "followup.confirm", ["taskID": .string(taskID)]) {
            try await $0.confirmFollowUpTask(clientID: clientID, taskID: taskID)
        }
    }

    func cancel(clientID: String, taskID: String) async {
        await perform(clientID, "followup.cancel", ["taskID": .string(taskID)]) {
            try await $0.cancelFollowUpTask(clientID: clientID, taskID: taskID)
        }
    }

    func setPaused(clientID: String, rule: BridgeProjectFollowUp.FollowUpRule, paused: Bool) async {
        await perform(clientID, "followup.rule.pause", ["ruleID": .string(rule.id),
            "ruleVersion": .integer(rule.version + 1), "isPaused": .bool(paused)]) {
            try await $0.pauseFollowUpRule(clientID: clientID, ruleID: rule.id, version: rule.version + 1, paused: paused)
        }
    }

    func revoke(clientID: String, rule: BridgeProjectFollowUp.FollowUpRule) async {
        await perform(clientID, "followup.rule.revoke", ["ruleID": .string(rule.id)]) {
            try await $0.revokeFollowUpRule(clientID: clientID, ruleID: rule.id)
        }
    }

    static func matches(_ receipt: BridgeProjectFollowUp.QuoteDraftReceipt,
                        _ task: BridgeProjectFollowUp.QuoteDraftTask?) -> Bool {
        guard let task, task.id == receipt.taskID, task.projectID == receipt.projectID,
              task.workspaceID == receipt.workspaceID, task.ownerClientID == receipt.ownerClientID,
              task.source == receipt.source, task.sourcePath == receipt.sourcePath,
              task.sourceSHA256 == receipt.sourceSHA256,
              task.draftSHA256 == receipt.draftSHA256 else { return false }
        if task.requiresConfirmation { return receipt.requiresConfirmation && receipt.confirmedAt == nil }
        return task.state == .completed && !receipt.requiresConfirmation && receipt.confirmedAt != nil
    }

    private func readPreview(clientID: String, taskID: String) async throws
        -> (BridgeProjectFollowUp.QuoteDraftReceipt, String) {
        let (value, markdown): (BridgeProjectFollowUp.QuoteDraftReceipt, String)
        if clientID.hasPrefix("paired/") {
            guard let route = routes[clientID], route.isCurrent(sync), let host else { throw BridgeFailure.authentication }
            (value, markdown) = try await host.localPreview(peer: route.peer, grant: route.grant,
                                                           project: route.project, taskID: taskID)
            guard route.isCurrent(sync), routes[clientID] == route else { throw BridgeFailure.authentication }
        } else {
            guard let service = model?.followUpService else { throw BridgeFailure.authentication }
            (value, markdown) = try await service.localFollowUpPreview(clientID: clientID, taskID: taskID)
            guard service === model?.followUpService else { throw BridgeFailure.authentication }
        }
        return (value, markdown)
    }

    func openReceipt(clientID: String, taskID: String) async {
        clearReceipt()
        let ticket = previewTicket
        do {
            let (value, markdown) = try await readPreview(clientID: clientID, taskID: taskID)
            guard ticket == previewTicket, !Task.isCancelled else { return }
            receiptOwner = clientID
            receipt = value
            receiptMarkdown = markdown
            showingReceipt = true
            errorMessage = nil
        } catch {
            if ticket == previewTicket, !Task.isCancelled { errorMessage = error.localizedDescription }
        }
    }

    private func perform(_ id: String, _ action: String, _ input: [String: BridgeValue],
                         legacy: (BridgeService) async throws -> Void) async {
        generation &+= 1
        previewTicket = UUID()
        if receiptOwner == id { clearReceipt() }
        do {
            _ = try await request(id, action, input) { service in
                try await legacy(service)
                return [:]
            }
            errorMessage = nil
        } catch { errorMessage = error.localizedDescription }
        previewTicket = UUID()
        if receiptOwner == id { clearReceipt() }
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
                Text(MacPermissionsText.t("项目接续与主动跟进 · Beta", "Project Continuation & Follow-Up · Beta")).font(.headline)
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
        .sheet(isPresented: Binding(get: { center.showingReceipt }, set: { if !$0 { center.clearReceipt() } })) {
            MacProjectFollowUpReceiptView(center: center)
        }
        .onDisappear { center.clearReceipt() }
        .accessibilityIdentifier("mac.followup.view")
    }

    @ViewBuilder
    private func ruleRow(clientID: String, rule: BridgeProjectFollowUp.FollowUpRule) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(rule.watchPath) · \(rule.ownerLabel)").lineLimit(1)
                if rule.isPaused && !rule.isRevoked {
                    Text(MacPermissionsText.t("如无法核对原目录，请重新选择并新建跟进。",
                                              "If the original folder can’t be verified, select it again and create a new follow-up."))
                        .font(.caption).foregroundStyle(.secondary)
                }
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
            if task.draftRelativePath != nil && (task.state == .completed || task.requiresConfirmation) {
                Button(task.requiresConfirmation ? MacPermissionsText.t("预览", "Preview") : MacPermissionsText.t("回执", "Receipt")) {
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
        case .completed: MacPermissionsText.t("草稿就绪", "Draft Ready")
        case .cancelled: MacPermissionsText.t("已取消", "Cancelled")
        case .failed: MacPermissionsText.t("需核对", "Needs Review")
        }
    }
}

private struct MacProjectFollowUpReceiptView: View {
    @ObservedObject var center: MacProjectFollowUpCenter
    private var receipt: BridgeProjectFollowUp.QuoteDraftReceipt? { center.receipt }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(receipt?.requiresConfirmation == true
                     ? MacPermissionsText.t("待确认预览", "Preview · Pending confirmation")
                     : MacPermissionsText.t("报价草稿回执", "Quote Draft Receipt")).font(.headline)
                Spacer()
                Button(MacPermissionsText.t("完成", "Done")) { center.clearReceipt() }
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
                    Text(center.receiptMarkdown).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                }
            }
            .formStyle(.grouped)
        }
        .frame(width: 620, height: 520)
    }
}
