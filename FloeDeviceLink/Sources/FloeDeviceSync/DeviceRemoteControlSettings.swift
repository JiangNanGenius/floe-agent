// SPDX-License-Identifier: MPL-2.0

import SwiftUI

// MARK: - Task list

@MainActor
private final class DeviceRemoteTasksModel: ObservableObject {
    enum State: Equatable {
        case loading
        case ready
        case requiresHostAuthorization
        case requiresPeerUpdate
        case unpaired
        case failed
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var tasks: [DeviceRemoteTaskSummary] = []
    @Published private(set) var totalCount = 0
    @Published private(set) var hasMore = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var connectionLost = false

    private let center: DeviceHistorySyncCenter
    private let peerID: String
    private var pollTask: Task<Void, Never>?
    private var loadedPages = 1

    init(center: DeviceHistorySyncCenter, peerID: String) {
        self.center = center
        self.peerID = peerID
    }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .milliseconds(1_500))
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() async {
        guard center.peers.contains(where: { $0.id == peerID }) else {
            state = .unpaired
            stop()
            return
        }
        do {
            let first = try await center.remoteTaskPage(from: peerID, offset: 0)
            var merged = first.tasks
            var seen = Set(merged.map(\.conversationID))
            var more = first.hasMore
            if loadedPages > 1 {
                for pageIndex in 1..<loadedPages {
                    let page = try await center.remoteTaskPage(
                        from: peerID, offset: pageIndex * DeviceRemoteControlLimits.maximumTaskPageSize)
                    for task in page.tasks where seen.insert(task.conversationID).inserted {
                        merged.append(task)
                    }
                    more = page.hasMore
                    if !page.hasMore { loadedPages = pageIndex + 1; break }
                }
            }
            guard !Task.isCancelled else { return }
            tasks = merged
            totalCount = first.totalCount
            hasMore = more && merged.count < first.totalCount
            connectionLost = false
            state = .ready
        } catch DeviceHistorySyncError.unsupportedVersion {
            state = .requiresPeerUpdate
            stop()
        } catch DeviceHistorySyncError.notShared {
            state = center.peers.contains(where: { $0.id == peerID }) ? .requiresHostAuthorization : .unpaired
            stop()
        } catch {
            guard !Task.isCancelled else { return }
            connectionLost = true
            if tasks.isEmpty { state = .failed }
        }
    }

    func loadMore() async {
        guard hasMore, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await center.remoteTaskPage(from: peerID, offset: tasks.count)
            var seen = Set(tasks.map(\.conversationID))
            for task in page.tasks where seen.insert(task.conversationID).inserted {
                tasks.append(task)
            }
            totalCount = page.totalCount
            hasMore = page.hasMore
            loadedPages += 1
            connectionLost = false
        } catch {
            connectionLost = true
        }
    }
}

public struct DeviceRemoteTasksView: View {
    @ObservedObject private var center: DeviceHistorySyncCenter
    private let peerID: String
    private let title: String
    @StateObject private var model: DeviceRemoteTasksModel

    public init(center: DeviceHistorySyncCenter, peerID: String, title: String) {
        self.center = center
        self.peerID = peerID
        self.title = title
        _model = StateObject(wrappedValue: DeviceRemoteTasksModel(center: center, peerID: peerID))
    }

    public var body: some View {
        Group {
            switch model.state {
            case .loading:
                ProgressView(deviceSyncLabel("正在连接…", "Connecting…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .requiresPeerUpdate:
                ContentUnavailableView(
                    deviceSyncLabel("需要更新对方设备", "Update the Other Device"),
                    systemImage: "arrow.up.circle",
                    description: Text(deviceSyncLabel(
                        "对方设备暂不支持远程控制。请将对方 Floe 更新到最新版本。",
                        "The other device doesn’t support remote control yet. Update Floe on the other device to the latest version.")))
            case .requiresHostAuthorization:
                ContentUnavailableView(
                    deviceSyncLabel("对方未开启远程控制", "Remote Control Is Off"),
                    systemImage: "lock",
                    description: Text(deviceSyncLabel(
                        "请在对方设备的 Floe 设置中，对此设备开启“允许远程控制”。",
                        "Turn on “Allow Remote Control” for this device in Floe Settings on the other device.")))
            case .unpaired:
                ContentUnavailableView(
                    deviceSyncLabel("设备已解除配对", "Device Unpaired"),
                    systemImage: "link.badge.plus",
                    description: Text(deviceSyncLabel("请重新配对后再试。", "Pair the devices again to continue.")))
            case .failed:
                ContentUnavailableView(
                    deviceSyncLabel("暂时无法连接", "Connection Unavailable"),
                    systemImage: "wifi.exclamationmark",
                    description: Text(deviceSyncLabel("请检查两台设备的同步开关和网络后重试。",
                                                       "Check device sync and the network on both devices, then try again.")))
            case .ready:
                taskList
            }
        }
        .navigationTitle(title)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(deviceSyncLabel("刷新", "Refresh"), systemImage: "arrow.clockwise") {
                    Task { await model.refresh() }
                }
                .disabled(model.state == .loading)
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .accessibilityIdentifier("deviceRemoteControl.taskList")
    }

    private var taskList: some View {
        List {
            if model.connectionLost {
                Section {
                    Label(deviceSyncLabel("连接已断开，正在重试…", "Connection lost. Reconnecting…"),
                          systemImage: "wifi.exclamationmark")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Section {
                if model.tasks.isEmpty {
                    Text(deviceSyncLabel("对方暂无普通任务。", "No ordinary tasks on the other device."))
                        .foregroundStyle(.secondary)
                }
                ForEach(model.tasks) { task in
                    NavigationLink {
                        DeviceRemoteTaskDetailView(center: center, peerID: peerID, taskID: task.id, title: task.title)
                    } label: {
                        DeviceRemoteTaskRow(task: task)
                    }
                    .accessibilityIdentifier("deviceRemoteControl.task.\(task.id.uuidString)")
                }
                if model.hasMore {
                    Button {
                        Task { await model.loadMore() }
                    } label: {
                        HStack {
                            Spacer()
                            if model.isLoadingMore {
                                ProgressView()
                            } else {
                                Text(deviceSyncLabel("加载更多（共 \(model.totalCount) 项）",
                                                     "Load More (\(model.totalCount) total)"))
                            }
                            Spacer()
                        }
                    }
                    .disabled(model.isLoadingMore)
                    .accessibilityIdentifier("deviceRemoteControl.loadMore")
                }
            } footer: {
                Text(deviceSyncLabel("每 1.5 秒自动刷新进度。",
                                     "Progress refreshes every 1.5 seconds."))
            }
        }
        .formStyle(.grouped)
    }
}

private struct DeviceRemoteTaskRow: View {
    let task: DeviceRemoteTaskSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(task.title).lineLimit(2)
                Spacer()
                statusBadge
            }
            if let preview = task.preview, !preview.isEmpty {
                Text(preview).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private var statusBadge: some View {
        if task.stopping {
            Label(deviceSyncLabel("正在停止", "Stopping"), systemImage: "stop.circle")
                .font(.caption).foregroundStyle(.orange)
        } else if task.hasPendingApproval {
            Label(deviceSyncLabel("待审批", "Approval"), systemImage: "hand.raised")
                .font(.caption).foregroundStyle(.orange)
        } else if task.hasPendingQuestion {
            Label(deviceSyncLabel("待回答", "Question"), systemImage: "questionmark.circle")
                .font(.caption).foregroundStyle(.blue)
        } else if task.isRunning {
            Label(deviceSyncLabel("运行中", "Running"), systemImage: "circle.fill")
                .font(.caption).foregroundStyle(.green)
        }
    }
}

// MARK: - Task detail and commands

@MainActor
private final class DeviceRemoteTaskDetailModel: ObservableObject {
    @Published private(set) var detail: DeviceRemoteTaskDetail?
    @Published private(set) var failed = false
    @Published private(set) var connectionLost = false
    @Published private(set) var actionInFlight = false
    @Published private(set) var stoppingRunID: UUID?
    @Published private(set) var notice: String?

    let taskID: UUID
    let peerID: String
    private let center: DeviceHistorySyncCenter
    private var pollTask: Task<Void, Never>?

    init(center: DeviceHistorySyncCenter, peerID: String, taskID: UUID) {
        self.center = center
        self.peerID = peerID
        self.taskID = taskID
    }

    var isStopping: Bool {
        guard let stoppingRunID else { return false }
        return detail?.confirmedTerminal(for: stoppingRunID) == nil
    }

    var confirmedStop: DeviceRemoteTerminalReceipt? {
        stoppingRunID.flatMap { detail?.confirmedTerminal(for: $0) }
    }

    var canInteractWithRun: Bool {
        guard let run = detail?.run, run.isActive, !isStopping, !actionInFlight else { return false }
        return true
    }

    func start() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .milliseconds(1_000))
            }
        }
    }

    func stop() {
        pollTask?.cancel()
        pollTask = nil
    }

    func refresh() async {
        do {
            let next = try await center.remoteTaskDetail(taskID, from: peerID)
            guard !Task.isCancelled else { return }
            detail = next
            failed = false
            connectionLost = false
            if let stoppingRunID, next.confirmedTerminal(for: stoppingRunID) != nil {
                notice = deviceSyncLabel("已停止", "Stopped")
            }
        } catch DeviceHistorySyncError.notShared, DeviceHistorySyncError.unsupportedVersion {
            failed = true
            stop()
        } catch {
            guard !Task.isCancelled else { return }
            connectionLost = true
            if detail == nil { failed = true }
        }
    }

    /// Sends one command and then reconciles with a read-only refresh. A
    /// disconnected mutation is never replayed automatically; if the refresh
    /// already proves the target state, that observed state wins.
    private func runCommand(_ label: String, reconciled: @MainActor () -> Bool = { false },
                            _ operation: () async throws -> Void) async {
        guard !actionInFlight else { return }
        actionInFlight = true
        notice = nil
        defer { actionInFlight = false }
        do {
            try await operation()
            await refresh()
        } catch DeviceHistorySyncError.disconnected {
            await refresh()
            if !reconciled() {
                notice = deviceSyncLabel("\(label)未确认，已刷新任务状态，未重复发送。",
                                         "\(label) was not confirmed. Refreshed task state without resending.")
            }
        } catch DeviceHistorySyncError.notShared {
            notice = deviceSyncLabel("对方已撤销远程控制授权。", "The other device revoked remote control.")
            await refresh()
        } catch {
            notice = deviceSyncLabel("\(label)未完成，请查看任务状态。",
                                     "\(label) didn’t finish. Check the task state.")
            await refresh()
        }
    }

    func resolveApproval(_ approval: DeviceRemoteApproval, decision: DeviceRemoteApprovalDecision) async {
        guard !isStopping, approval.conversationID == taskID,
              DeviceRemoteApprovalReview.permits(decision, shown: approval, current: detail?.pendingApproval)
        else { return }
        let label = decision.allow ? deviceSyncLabel("审批", "Approval") : deviceSyncLabel("拒绝", "Denial")
        await runCommand(label, reconciled: { [weak self] in
            self?.detail?.pendingApproval?.id != approval.id
        }) { [center, peerID] in
            _ = try await center.resolveRemoteApproval(approval, decision: decision, on: peerID)
        }
    }

    func answerQuestion(_ question: DeviceRemoteQuestion, item: DeviceRemoteQuestionItem,
                        answer: DeviceRemoteQuestionAnswer) async {
        await runCommand(deviceSyncLabel("回答", "Answer"), reconciled: { [weak self] in
            self?.detail?.pendingQuestion?.cardIdentity != question.cardIdentity
        }) { [center, peerID] in
            _ = try await center.answerRemoteQuestion(question, item: item, answer: answer, on: peerID)
        }
    }

    func cancelQuestion(_ question: DeviceRemoteQuestion) async {
        await runCommand(deviceSyncLabel("取消提问", "Decline"), reconciled: { [weak self] in
            self?.detail?.pendingQuestion?.cardIdentity != question.cardIdentity
        }) { [center, peerID] in
            _ = try await center.cancelRemoteQuestion(question, on: peerID)
        }
    }

    func steer(_ text: String) async -> Bool {
        guard let run = detail?.run, run.isActive, !isStopping else { return false }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        var accepted = false
        await runCommand(deviceSyncLabel("引导", "Guidance")) { [center, peerID, taskID] in
            let receipt = try await center.steerRemoteTask(taskID, runID: run.runID, text: trimmed, on: peerID)
            accepted = receipt.accepted
            if !receipt.accepted {
                await MainActor.run { [weak self] in
                    self?.notice = deviceSyncLabel("任务已结束，引导未发送。", "The run ended before guidance could be sent.")
                }
            }
        }
        return accepted
    }

    func stopTask() async {
        guard let run = detail?.run, run.isActive, stoppingRunID == nil else { return }
        stoppingRunID = run.runID
        await runCommand(deviceSyncLabel("停止", "Stop"), reconciled: { [weak self] in
            self?.detail?.confirmedTerminal(for: run.runID) != nil
        }) { [center, peerID, taskID] in
            _ = try await center.stopRemoteTask(taskID, runID: run.runID, on: peerID)
        }
        // Only `detail.confirmedTerminal(for:)` clears `isStopping` and shows
        // "已停止". Until then the UI stays in "正在停止…" while polling.
        await refresh()
        if detail?.confirmedTerminal(for: run.runID) != nil {
            notice = deviceSyncLabel("已停止", "Stopped")
        }
    }
}

public struct DeviceRemoteTaskDetailView: View {
    @ObservedObject private var center: DeviceHistorySyncCenter
    private let title: String
    @StateObject private var model: DeviceRemoteTaskDetailModel
    @State private var steerText = ""
    @State private var confirmsStop = false

    public init(center: DeviceHistorySyncCenter, peerID: String, taskID: UUID, title: String) {
        self.center = center
        self.title = title
        _model = StateObject(wrappedValue: DeviceRemoteTaskDetailModel(center: center, peerID: peerID, taskID: taskID))
    }

    public var body: some View {
        Group {
            if let detail = model.detail {
                detailForm(detail)
            } else if model.failed {
                ContentUnavailableView(
                    deviceSyncLabel("无法查看任务", "Task Unavailable"),
                    systemImage: "exclamationmark.triangle",
                    description: Text(deviceSyncLabel("请确认对方仍允许远程控制，并检查网络连接。",
                                                       "Make sure the other device still allows remote control and check the network.")))
            } else {
                ProgressView(deviceSyncLabel("正在加载任务…", "Loading Task…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(title)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .accessibilityIdentifier("deviceRemoteControl.taskDetail")
    }

    private func detailForm(_ detail: DeviceRemoteTaskDetail) -> some View {
        Form {
            if model.connectionLost {
                Section {
                    Label(deviceSyncLabel("连接已断开，正在重试…", "Connection lost. Reconnecting…"),
                          systemImage: "wifi.exclamationmark")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if let notice = model.notice {
                Section {
                    Text(notice).font(.callout).foregroundStyle(.secondary)
                        .accessibilityIdentifier("deviceRemoteControl.notice")
                }
            }
            statusSection(detail)
            if let approval = detail.pendingApproval {
                DeviceRemoteApprovalCard(approval: approval,
                                         isBusy: model.actionInFlight || model.isStopping,
                                         onResolve: { decision in
                                             Task { await model.resolveApproval(approval, decision: decision) }
                                         })
                    .id(approval.id)
            }
            if let question = detail.pendingQuestion, let item = question.currentQuestion {
                DeviceRemoteQuestionCard(question: question, item: item,
                                         isBusy: model.actionInFlight || model.isStopping,
                                         onSubmit: { answer in
                                             Task { await model.answerQuestion(question, item: item, answer: answer) }
                                         },
                                         onCancel: {
                                             Task { await model.cancelQuestion(question) }
                                         })
                    .id(question.cardIdentity)
            }
            if let run = detail.run {
                liveOutputSection(run)
                if run.isActive {
                    guidanceSection(run)
                    stopSection(run)
                }
            } else if detail.lastTerminal == nil {
                Section {
                    Text(deviceSyncLabel("当前没有运行中的任务。", "No active run."))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .confirmationDialog(deviceSyncLabel("停止这个任务？", "Stop This Task?"), isPresented: $confirmsStop) {
            Button(deviceSyncLabel("停止任务", "Stop Task"), role: .destructive) {
                Task { await model.stopTask() }
            }
            Button(deviceSyncLabel("取消", "Cancel"), role: .cancel) {}
        }
    }

    @ViewBuilder
    private func statusSection(_ detail: DeviceRemoteTaskDetail) -> some View {
        Section(deviceSyncLabel("状态", "Status")) {
            if let run = detail.run, run.isActive {
                HStack {
                    if model.isStopping || run.stopping {
                        ProgressView()
                        Text(deviceSyncLabel("正在停止…", "Stopping…"))
                            .accessibilityIdentifier("deviceRemoteControl.stopping")
                    } else if model.actionInFlight {
                        ProgressView()
                        Text(deviceSyncLabel("正在处理…", "Working…"))
                    } else {
                        Text(phaseText(run))
                    }
                    Spacer()
                    Text(run.startedAt, style: .relative)
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let terminal = detail.lastTerminal, terminal.confirmed {
                Label(terminalText(terminal), systemImage: "checkmark.circle")
                    .foregroundStyle(terminal.outcome == .completed ? .green : .secondary)
                    .accessibilityIdentifier("deviceRemoteControl.stopped")
            } else {
                Text(deviceSyncLabel("未在运行", "Not Running")).foregroundStyle(.secondary)
            }
        }
    }

    private func liveOutputSection(_ run: DeviceRemoteRunSnapshot) -> some View {
        Section(deviceSyncLabel("本轮输出", "Current Output")) {
            if let prompt = run.prompt, !prompt.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text(deviceSyncLabel("指令", "Prompt")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    Text(prompt).font(.callout).lineLimit(4).textSelection(.enabled)
                }
            }
            if run.answerText.isEmpty {
                Text(run.awaitingModel
                     ? deviceSyncLabel("正在等待模型回复…", "Waiting for model…")
                     : deviceSyncLabel("暂无输出。", "No output yet."))
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    Text(run.answerText)
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
                .frame(maxHeight: 260)
                .accessibilityIdentifier("deviceRemoteControl.output")
            }
            if run.answerTruncated || run.reasoningTruncated {
                Text(deviceSyncLabel("内容较长，已显示部分输出；完整内容请在 Mac 上查看。",
                                     "Long output is shortened here. View the full text on the Mac."))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !run.reasoningText.isEmpty {
                DisclosureGroup(deviceSyncLabel("思考过程", "Reasoning")) {
                    ScrollView {
                        Text(run.reasoningText)
                            .font(.caption.monospaced())
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .frame(maxHeight: 160)
                }
            }
            if !run.toolActivities.isEmpty {
                DisclosureGroup(deviceSyncLabel("工具活动（\(run.toolActivities.count)）",
                                                "Tool Activity (\(run.toolActivities.count))")) {
                    ForEach(run.toolActivities) { activity in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(activity.toolName).font(.caption.monospaced())
                                Spacer()
                                Text(activity.state).font(.caption2).foregroundStyle(.secondary)
                            }
                            if let summary = activity.summary, !summary.isEmpty {
                                Text(summary).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }
                }
            }
            if !run.queuedInputs.isEmpty {
                DisclosureGroup(deviceSyncLabel("排队输入（\(run.queuedInputs.count)）",
                                                "Queued Input (\(run.queuedInputs.count))")) {
                    ForEach(run.queuedInputs) { input in
                        Text(input.text).font(.caption).lineLimit(3)
                    }
                }
            }
        }
    }

    private func guidanceSection(_ run: DeviceRemoteRunSnapshot) -> some View {
        Section {
            TextField(deviceSyncLabel("给正在运行的任务发送引导…", "Send guidance to the running task…"),
                      text: $steerText, axis: .vertical)
                .lineLimit(2...5)
                .disabled(!model.canInteractWithRun)
                .accessibilityIdentifier("deviceRemoteControl.steerInput")
            Button(deviceSyncLabel("发送引导", "Send Guidance")) {
                let draft = steerText
                Task {
                    if await model.steer(draft) { steerText = "" }
                }
            }
            .disabled(steerText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !model.canInteractWithRun)
            .accessibilityIdentifier("deviceRemoteControl.sendSteer")
        } header: {
            Text(deviceSyncLabel("引导", "Guidance"))
        } footer: {
            Text(deviceSyncLabel("断线时不会自动重发引导，重连后会刷新实际状态。",
                                 "Guidance is never resent automatically after a disconnect; state refreshes on reconnect."))
        }
    }

    private func stopSection(_ run: DeviceRemoteRunSnapshot) -> some View {
        Section {
            Button(deviceSyncLabel("停止任务", "Stop Task"), role: .destructive) {
                confirmsStop = true
            }
            .disabled(model.isStopping || model.actionInFlight || run.stopping)
            .accessibilityIdentifier("deviceRemoteControl.stop")
        }
    }

    private func phaseText(_ run: DeviceRemoteRunSnapshot) -> String {
        if run.phase == .cancelling { return deviceSyncLabel("正在停止…", "Stopping…") }
        if run.reconnectAttempt != nil { return deviceSyncLabel("正在重连模型…", "Reconnecting to model…") }
        if run.awaitingModel { return deviceSyncLabel("等待模型回复…", "Waiting for model…") }
        return deviceSyncLabel("运行中", "Running")
    }

    private func terminalText(_ terminal: DeviceRemoteTerminalReceipt) -> String {
        switch terminal.outcome {
        case .completed: deviceSyncLabel("已结束 · 已完成", "Ended · Completed")
        case .cancelled: deviceSyncLabel("已停止 · 已取消", "Stopped · Cancelled")
        case .failed, .abortedBeforeDispatch: deviceSyncLabel("已结束 · 失败", "Ended · Failed")
        case .interrupted: deviceSyncLabel("已结束 · 已中断", "Ended · Interrupted")
        case .blocked: deviceSyncLabel("已结束 · 已阻止", "Ended · Blocked")
        case .paused: deviceSyncLabel("已结束 · 已暂停", "Ended · Paused")
        case .unknown: deviceSyncLabel("已确认终止", "Termination Confirmed")
        }
    }
}

// MARK: - Approval card

/// Review the two received fields independently. The wire limit is in UTF-8
/// bytes. A short preview never overrides a refusal from the sending host.
public struct DeviceRemoteApprovalReview {
    enum Restriction { case incomplete, host }
    let original: String?
    let proposed: String?
    let restriction: Restriction?
    let replacementOnly: Bool
    public var canAllow: Bool { restriction == nil }

    /// Check the actual display path after redaction, before wire clamping.
    public static func pathFits(_ displayPath: String?) -> Bool {
        (displayPath?.utf8.count ?? 0) <= DeviceRemoteControlLimits.maximumTitleBytes
    }

    public init(_ card: DeviceRemoteApproval) {
        let limit = DeviceRemoteControlLimits.maximumApprovalTextBytes
        let oldFits = (card.previousText?.utf8.count ?? 0) <= limit
        let newFits = (card.text?.utf8.count ?? 0) <= limit
        original = oldFits ? card.previousText : nil
        proposed = newFits ? card.text : nil
        let replacing = card.toolName == "workspace.replaceText" || card.toolName == "workspace_replaceText"
        replacementOnly = replacing && card.previousText == nil && newFits && card.text != nil
        if !Self.pathFits(card.path) || !oldFits || !newFits || ((replacing || card.previousText != nil) && card.text == nil) {
            restriction = .incomplete
        } else {
            restriction = card.canAllow ? nil : .host
        }
    }

    public static func permits(_ decision: DeviceRemoteApprovalDecision, shown: DeviceRemoteApproval,
                        current: DeviceRemoteApproval?) -> Bool {
        guard let current, current == shown else { return false }
        return !decision.allow || Self(current).canAllow
    }
}

@MainActor
public extension DeviceRemoteApprovalReview {
    /// Keep project approvals expanded, and retain the existing disclosure on remote control.
    @ViewBuilder
    func preview(disclose: Bool) -> some View {
        if let restriction = self.restriction {
            Label(restriction == .incomplete
                  ? deviceSyncLabel("无法完整显示审批内容。请在执行设备上核对，或在此拒绝。",
                                    "The full request cannot be shown. Review it on the host or deny it here.")
                  : deviceSyncLabel("执行设备不允许远程批准。预览可能不完整，可在此拒绝。",
                                    "The host does not allow remote approval. The preview may be incomplete. You can deny it here."),
                  systemImage: "exclamationmark.triangle")
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("deviceRemoteControl.reviewUnavailable")
        }
        if original != nil || proposed != nil {
            if disclose {
                DisclosureGroup(original != nil
                                ? deviceSyncLabel("查看替换内容", "Review Replacement")
                                : deviceSyncLabel("查看详情", "Review Details")) {
                    fields
                }
            } else {
                fields
            }
        }
    }

    @ViewBuilder private var fields: some View {
        if let original {
            previewBlock(deviceSyncLabel("原文", "Original"), original)
        }
        if let proposed {
            let title = replacementOnly
                ? deviceSyncLabel("替换为（执行设备未提供原文）", "Replacement (original not provided by host)")
                : original == nil ? nil : deviceSyncLabel("替换为", "Replacement")
            previewBlock(title, proposed)
        }
    }

    @ViewBuilder
    private func previewBlock(_ title: String?, _ text: String) -> some View {
        if let title { Text(title).font(.caption.weight(.semibold)) }
        if text.isEmpty {
            Text(deviceSyncLabel("（空文本）", "(Empty text)"))
                .font(.caption).foregroundStyle(.secondary)
        } else {
            ScrollView {
                Text(verbatim: text)
                    .font(.caption.monospaced())
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
            }
            .frame(minHeight: 44, maxHeight: 180)
        }
    }
}

private struct DeviceRemoteApprovalCard: View {
    let approval: DeviceRemoteApproval
    let isBusy: Bool
    let onResolve: (DeviceRemoteApprovalDecision) -> Void
    @State private var rememberFile: DeviceRemoteFileGrantScope?
    @State private var rememberTool: DeviceRemoteToolGrantScope?

    var body: some View {
        let review = DeviceRemoteApprovalReview(approval)
        Section {
            VStack(alignment: .leading, spacing: 6) {
                Text(approval.actionTitle ?? defaultActionTitle)
                    .font(.headline)
                Text(approval.toolName).font(.caption.monospaced()).foregroundStyle(.secondary)
                if !approval.reason.isEmpty {
                    Text(approval.reason).font(.callout).foregroundStyle(.secondary)
                }
                if let path = approval.path, !path.isEmpty {
                    Text(verbatim: path).font(.caption.monospaced()).lineLimit(nil)
                        .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
            }
            review.preview(disclose: true)
            if review.canAllow && !approval.rememberFileScopes.isEmpty {
                Picker(deviceSyncLabel("记住文件访问", "Remember File Access"), selection: $rememberFile) {
                    Text(deviceSyncLabel("仅此一次", "Just Once")).tag(nil as DeviceRemoteFileGrantScope?)
                    if approval.rememberFileScopes.contains(.task) {
                        Text(deviceSyncLabel("在此任务中", "For This Task")).tag(Optional(DeviceRemoteFileGrantScope.task))
                    }
                    if approval.rememberFileScopes.contains(.workspace) {
                        Text(deviceSyncLabel("在此项目中", "For This Project")).tag(Optional(DeviceRemoteFileGrantScope.workspace))
                    }
                }
                .accessibilityIdentifier("deviceRemoteControl.rememberFile")
            }
            if review.canAllow && !approval.rememberToolScopes.isEmpty {
                Picker(deviceSyncLabel("记住此工具", "Remember This Tool"), selection: $rememberTool) {
                    Text(deviceSyncLabel("仅此一次", "Just Once")).tag(nil as DeviceRemoteToolGrantScope?)
                    if approval.rememberToolScopes.contains(.task) {
                        Text(deviceSyncLabel("在此任务中", "For This Task")).tag(Optional(DeviceRemoteToolGrantScope.task))
                    }
                    if approval.rememberToolScopes.contains(.project) {
                        Text(deviceSyncLabel("在此项目中", "For This Project")).tag(Optional(DeviceRemoteToolGrantScope.project))
                    }
                    if approval.rememberToolScopes.contains(.session) {
                        Text(deviceSyncLabel("本次会话", "For This Session")).tag(Optional(DeviceRemoteToolGrantScope.session))
                    }
                }
                .accessibilityIdentifier("deviceRemoteControl.rememberTool")
            }
            HStack {
                Button(deviceSyncLabel("拒绝", "Deny"), role: .destructive) {
                    onResolve(.deny)
                }
                .disabled(isBusy)
                .accessibilityIdentifier("deviceRemoteControl.deny")
                Spacer()
                Button(deviceSyncLabel("允许", "Allow")) {
                    onResolve(.allow(rememberFile: rememberFile, rememberTool: rememberTool))
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy || !review.canAllow)
                .accessibilityIdentifier("deviceRemoteControl.allow")
            }
        } header: {
            Label(deviceSyncLabel("需要审批", "Approval Required"), systemImage: "hand.raised")
        }
    }

    private var defaultActionTitle: String {
        switch approval.toolName {
        case "exec.shell", "exec_shell": deviceSyncLabel("执行本机命令", "Run Local Command")
        case "workspace.createFile", "workspace_createFile": deviceSyncLabel("创建文件", "Create File")
        case "workspace.replaceText", "workspace_replaceText": deviceSyncLabel("替换文件内容", "Replace File Text")
        case "workspace.applyPatch", "workspace_applyPatch": deviceSyncLabel("应用文件补丁", "Apply File Patch")
        case "workspace.writeFile", "workspace_writeFile",
             "workspace.appendFile", "workspace_appendFile": deviceSyncLabel("写入文件", "Write File")
        case "agent.delegate", "delegate": deviceSyncLabel("启动子任务", "Start Subtask")
        default: deviceSyncLabel("允许此操作？", "Allow This Action?")
        }
    }
}

// MARK: - Question card

private struct DeviceRemoteQuestionCard: View {
    let question: DeviceRemoteQuestion
    let item: DeviceRemoteQuestionItem
    let isBusy: Bool
    let onSubmit: (DeviceRemoteQuestionAnswer) -> Void
    let onCancel: () -> Void

    @State private var selected: Set<String> = []
    @State private var customText = ""
    @State private var noteText = ""

    var body: some View {
        Section {
            if question.isCredentialQuestion {
                Label(deviceSyncLabel("请勿在此输入密码或密钥，请前往设置保存凭据。",
                                      "Don’t type passwords or keys here. Save credentials in Settings."),
                      systemImage: "key.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            Text(item.text).font(.body.weight(.medium))
            if !item.options.isEmpty {
                ForEach(item.options) { option in
                    Button {
                        toggle(option.id)
                    } label: {
                        HStack(alignment: .top) {
                            Image(systemName: selected.contains(option.id)
                                  ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selected.contains(option.id) ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(option.label).foregroundStyle(.primary)
                                if let detail = option.detail, !detail.isEmpty {
                                    Text(detail).font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("deviceRemoteControl.option.\(option.id)")
                }
                TextField(deviceSyncLabel("其他答案…", "Your own answer…"), text: $customText)
                    .accessibilityIdentifier("deviceRemoteControl.customAnswer")
            }
            if item.isTextOnly || item.allowsFreeText {
                TextField(item.isTextOnly
                          ? deviceSyncLabel("输入回答…", "Type your answer…")
                          : deviceSyncLabel("补充说明（可选）…", "Additional note (optional)…"),
                          text: $noteText, axis: .vertical)
                    .lineLimit(2...5)
                    .accessibilityIdentifier("deviceRemoteControl.answerText")
            }
            if let deadline = item.deadlineAt {
                Text(deviceSyncLabel("截止：", "Deadline: ") + deadline.formatted(date: .omitted, time: .shortened))
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Button(deviceSyncLabel("取消提问", "Decline"), role: .destructive, action: onCancel)
                    .disabled(isBusy)
                Spacer()
                Button(deviceSyncLabel("提交回答", "Submit Answer")) {
                    onSubmit(draftAnswer)
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy || !isComplete)
                .accessibilityIdentifier("deviceRemoteControl.submitAnswer")
            }
        } header: {
            Label(deviceSyncLabel("需要回答", "Question"), systemImage: "questionmark.circle")
        }
    }

    private var draftAnswer: DeviceRemoteQuestionAnswer {
        if item.isTextOnly {
            return DeviceRemoteQuestionAnswer(freeText: noteText)
        }
        let custom = customText.trimmingCharacters(in: .whitespacesAndNewlines)
        let ordered = item.options.map(\.id).filter { selected.contains($0) }
        return DeviceRemoteQuestionAnswer(
            selectedOptionIDs: custom.isEmpty ? ordered : (item.selectionMode == .single ? [] : ordered),
            freeText: noteText,
            customText: custom.isEmpty ? nil : custom)
    }

    private var isComplete: Bool {
        (try? item.validated(draftAnswer)) != nil
    }

    private func toggle(_ id: String) {
        if item.selectionMode == .single {
            if selected.contains(id) {
                selected = []
            } else {
                selected = [id]
                customText = ""
            }
        } else if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }
}
