// SPDX-License-Identifier: MPL-2.0

#if canImport(UIKit)
import SwiftUI
import FloeDeviceSync

func remoteLabel(_ zh: String, _ en: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}

/// Keep the native navigation stack on both compact phones and the iPad
/// settings column. A project is never inferred from the list order.
struct RemoteProjectView: View {
    @ObservedObject var center: DeviceHistorySyncCenter
    @Environment(\.scenePhase) private var phase
    @State private var session: RemoteProjectSession
    @State private var prompt = ""
    @State private var guidance = ""
    @State private var filePath = ""
    @State private var confirmStop = false

    init(center: DeviceHistorySyncCenter, peer: String, journal: RemoteWorkJournal, folder: URL) {
        self.center = center
        _session = State(initialValue: .init(peer: peer, journal: journal, folder: folder) {
            request, id in
            guard center.enabled, center.peers.contains(where: { $0.id == id }) else {
                throw DeviceHistorySyncError.notShared
            }
            return try await center.deviceTask(request, from: id)
        })
    }

    private var peer: DeviceHistoryPeer? { center.peers.first { $0.id == session.peer } }
    private var active: Bool { phase == .active && center.enabled && peer != nil }
    private var canSend: Bool {
        session.state == .ready && session.pending == nil && !session.sending && !session.downloading
    }

    var body: some View {
        Form {
            if active {
                status
                if let project = session.selected {
                    Section {
                        Button { session.select(nil) } label: {
                            LabeledContent(remoteLabel("切换项目", "Switch project"), value: project.name)
                        }
                        .disabled(session.sending)
                    }
                    pending
                    if let id = session.conversation {
                        Section {
                            Button(remoteLabel("返回项目任务", "All project tasks"), systemImage: "list.bullet") {
                                session.open(nil)
                            }
                            .disabled(session.sending)
                        }
                        if let detail = session.detail, detail.conversationID == id {
                            snapshot(detail, project: project)
                        } else if session.state == .ready {
                            ProgressView(remoteLabel("正在读取进度…", "Loading progress…"))
                        }
                    } else {
                        compose
                    }
                } else {
                    projects
                }
            } else {
                Text(remoteLabel("连接已暂停", "Connection paused"))
            }
        }
        .navigationTitle(peer?.name ?? remoteLabel("远程任务", "Remote tasks"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await session.refresh(forceDirectory: true) }
        .task(id: active) {
            guard active else { session.suspend(); return }
            session.resume()
            while !Task.isCancelled {
                await session.refresh()
                let waiting = session.pending != nil || session.conversation != nil || session.state == .reconnecting
                do { try await Task.sleep(for: .seconds(waiting ? 1.5 : 4)) } catch { return }
            }
        }
        .onChange(of: session.accessChanged) { session.discardStaleSnapshot() }
        .onChange(of: session.selected?.grantID) { clearInputs() }
        .onChange(of: session.conversation) { clearInputs() }
        .onChange(of: session.detail?.run?.runID) { guidance = ""; filePath = ""; confirmStop = false }
        .onChange(of: session.detail?.lastTerminal?.runID) { filePath = "" }
        .onDisappear { session.suspend(); clearInputs() }
        .privacySensitive()
    }

    private func clearInputs() {
        prompt = ""
        guidance = ""
        filePath = ""
        confirmStop = false
    }

    @ViewBuilder private var status: some View {
        if session.state != .ready || session.notice != nil {
            Section {
                switch session.state {
                case .connecting: ProgressView(remoteLabel("正在连接…", "Connecting…"))
                case .ready: EmptyView()
                case .reconnecting:
                    Label(remoteLabel("连接中断，正在重新连接原电脑。", "Reconnecting to the same computer…"),
                          systemImage: "wifi.exclamationmark")
                case .legacy:
                    Text(remoteLabel("需要更新电脑端才能交办项目任务。", "Update the computer app to start project tasks."))
                    if let peer {
                        NavigationLink(remoteLabel("查看旧版远程任务", "Open legacy remote tasks")) {
                            DeviceRemoteTasksView(center: center, peerID: peer.id, title: peer.name)
                        }
                    }
                case .revoked: Text(remoteLabel("请在电脑上重新授权项目。", "Grant project access again on the computer."))
                case .invalid: Text(remoteLabel("无法读取电脑回复，请刷新。", "Couldn’t read the reply. Refresh to try again."))
                case .storageFailure: Text(remoteLabel("无法保存任务记录，请检查本机存储后重试。", "Check device storage and retry."))
                }
                if let notice = session.notice {
                    switch notice {
                    case .rejected: Text(remoteLabel("电脑未接受这次操作。", "The computer declined the action."))
                    case .notPending: Text(remoteLabel("请求已处理或过期。", "Already resolved or expired."))
                    case .changed: Text(remoteLabel("内容已变化，请刷新后核对。", "Content changed. Refresh to review."))
                    case .notFetched: Text(remoteLabel("本次未取到文件，请核对路径后重试。", "Couldn’t fetch the file this time. Check the path and try again."))
                    case .invalidResult: Text(remoteLabel("文件已变化或不完整，请重新取回。", "The file changed or is incomplete. Fetch it again."))
                    case .retryDownload: Text(remoteLabel("下载中断，请重新取回。", "Download interrupted. Fetch it again."))
                    }
                }
                if session.state != .connecting {
                    Button(remoteLabel("刷新", "Refresh")) { Task { await session.refresh(forceDirectory: true) } }
                }
            }
        }
    }

    @ViewBuilder private var projects: some View {
        if session.state == .ready {
            Section {
                if session.projects.isEmpty {
                    Text(remoteLabel("请在这台电脑上为本设备授权项目。", "Grant this device access to a project on the computer."))
                }
                ForEach(session.projects) { project in
                    let stamp = session.stamp(for: project)
                    Button {
                        guard session.selectListed(project, stamp: stamp) else { return }
                        Task { await session.refresh() }
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(project.name).lineLimit(3)
                            Text(project.files ? remoteLabel("任务与文件", "Tasks and files") : remoteLabel("仅任务", "Tasks only"))
                                .font(.caption).foregroundStyle(.secondary)
                            if session.hasPending(project) {
                                Label(remoteLabel("等待电脑确认", "Awaiting receipt"), systemImage: "clock")
                                    .font(.caption).foregroundStyle(.orange)
                            }
                            if session.projects.filter({ $0.name == project.name }).count > 1 {
                                Text(project.projectID.uuidString.prefix(8)).font(.caption.monospaced())
                            }
                        }
                    }
                    .accessibilityIdentifier("remote.project.\(project.id)")
                }
            } header: {
                Text(remoteLabel("选择已授权项目", "Choose an authorized project"))
            }
        }
    }

    @ViewBuilder private var pending: some View {
        if session.pending != nil {
            Section {
                switch session.pendingMutation {
                case .create(let text):
                    Text(remoteLabel("新任务", "New task")).font(.headline)
                    Text(text).lineLimit(3)
                case .control(let command):
                    switch command {
                    case .resolveApproval(_, _, _, _, let decision):
                        Text(decision.allow ? remoteLabel("允许这次操作", "Allow once") : remoteLabel("拒绝操作", "Deny action"))
                    case .answerQuestion: Text(remoteLabel("提交回答", "Submit answer"))
                    case .cancelQuestion: Text(remoteLabel("取消提问", "Cancel question"))
                    case .steer(_, _, _, let text): Text(text).lineLimit(3)
                    case .stop: Text(remoteLabel("停止任务", "Stop task"))
                    default: EmptyView()
                    }
                case nil: EmptyView()
                }
                if session.canRetry {
                    Text(remoteLabel("电脑未查到本次操作。", "The computer has no record of this action."))
                    Button(remoteLabel("重试原操作", "Retry original action")) {
                        Task { await session.retry(); await session.refresh() }
                    }
                        .disabled(session.state != .ready || session.sending)
                } else {
                    ProgressView(remoteLabel("正在确认电脑是否已收到…", "Checking whether the computer received the action…"))
                }
            }
        }
    }

    @ViewBuilder private var compose: some View {
        Section {
            TextField(remoteLabel("请电脑完成什么工作？", "What should this computer do?"), text: $prompt, axis: .vertical)
                .lineLimit(3...9).disabled(session.pending != nil).accessibilityIdentifier("remote.prompt")
            Button(remoteLabel("交给这台电脑", "Start on this computer"), systemImage: "paperplane") {
                let text = prompt
                Task { await session.create(text); await session.refresh() }
            }
            .disabled(!canSend || prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || prompt.utf8.count > 65536)
            .accessibilityIdentifier("remote.create")
        } footer: {
            Text(remoteLabel("任务和原文件保留在这台电脑上。", "Tasks and originals stay on this computer."))
        }
        if !session.tasks.isEmpty {
            Section(remoteLabel("已交办的任务", "Assigned tasks")) {
                ForEach(session.tasks) { task in
                    let stamp = session.currentStamp
                    Button {
                        guard session.openListed(task, stamp: stamp) else { return }
                        Task { await session.refresh() }
                    } label: {
                        Label(task.started.formatted(date: .abbreviated, time: .standard), systemImage: "clock.arrow.circlepath")
                    }
                }
            }.disabled(session.sending)
        }
    }

    @ViewBuilder private func snapshot(_ detail: DeviceRemoteTaskDetail, project: DeviceTaskProject) -> some View {
        Section {
            Text(detail.title).font(.headline).textSelection(.enabled)
            if let run = detail.run {
                if let prompt = run.prompt { Text(prompt).foregroundStyle(.secondary) }
                if !run.answerText.isEmpty { Text(run.answerText).textSelection(.enabled) }
                if run.isActive {
                    ProgressView(run.stopping ? remoteLabel("正在停止…", "Stopping…") :
                                    remoteLabel("正在执行", "Running"))
                }
                ForEach(run.toolActivities.suffix(5)) { activity in
                    Label(activity.summary ?? activity.toolName, systemImage: "wrench.and.screwdriver").font(.callout)
                }
                ForEach(run.queuedInputs) { item in
                    Label(item.text, systemImage: "clock").foregroundStyle(.secondary)
                }
            }
        }
        if let run = detail.run, run.isActive {
            if let approval = detail.pendingApproval {
                approvalCard(approval).disabled(!canSend)
            }
            if let question = detail.pendingQuestion, let item = question.currentQuestion {
                RemoteQuestionCard(session: session, card: question, item: item)
                    .id("\(question.id)-\(item.id)-\(item.revision)").disabled(!canSend)
            }
            Section {
                TextField(remoteLabel("追加要求", "Add instructions"), text: $guidance, axis: .vertical).lineLimit(1...5)
                Button(remoteLabel("发送", "Send")) {
                    let text = guidance
                    Task {
                        await session.control(.steer(operationID: UUID(), conversationID: detail.conversationID,
                                                     runID: run.runID, text: text))
                        if session.notice == nil, session.state == .ready, guidance == text { guidance = "" }
                        await session.refresh()
                    }
                }
                .disabled(guidance.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          guidance.utf8.count > DeviceRemoteControlLimits.maximumSteerBytes)
                Button(remoteLabel("停止任务", "Stop task"), role: .destructive) { confirmStop = true }
                    .confirmationDialog(remoteLabel("停止电脑上的任务？", "Stop the task on this computer?"),
                                        isPresented: $confirmStop, titleVisibility: .visible) {
                        Button(remoteLabel("停止", "Stop"), role: .destructive) {
                            Task {
                                await session.control(.stop(operationID: UUID(), conversationID: detail.conversationID,
                                                            runID: run.runID))
                                await session.refresh()
                            }
                        }
                    }
            }.disabled(!canSend || run.stopping)
        } else if let end = detail.lastTerminal, end.confirmed {
            if end.outcome == .completed { results(project: project, run: detail.run) }
            else { Text(remoteLabel("任务未完成，请在电脑上查看原因。", "Task didn’t finish. Check the computer for details.")) }
        } else {
            Text(remoteLabel("正在等待电脑确认任务状态。", "Waiting for the computer to confirm task status."))
        }
    }

    private func approvalCard(_ card: DeviceRemoteApproval) -> some View {
        let review = DeviceRemoteApprovalReview(card)
        return Section(remoteLabel("需要批准", "Approval requested")) {
            Text(card.actionTitle ?? card.toolName).font(.headline)
            if !card.reason.isEmpty { Text(card.reason) }
            if let path = card.path {
                Text(verbatim: path).lineLimit(nil).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            review.preview(disclose: false)
            if !card.riskLabels.isEmpty { Text(card.riskLabels.joined(separator: " · ")).foregroundStyle(.orange) }
            if let data = card.argumentsJSON, let text = String(data: data, encoding: .utf8) {
                DisclosureGroup(remoteLabel("操作详情", "Action details")) { Text(text).font(.caption.monospaced()) }
            }
            Button(remoteLabel("仅允许这次", "Allow once")) { decide(card, .allow()) }
                .disabled(!review.canAllow)
            Button(remoteLabel("拒绝", "Deny"), role: .destructive) { decide(card, .deny) }
        }
    }

    private func decide(_ card: DeviceRemoteApproval, _ decision: DeviceRemoteApprovalDecision) {
        Task {
            guard active, canSend,
                  DeviceRemoteApprovalReview.permits(decision, shown: card, current: session.detail?.pendingApproval)
            else { return }
            await session.control(.resolveApproval(operationID: UUID(), conversationID: card.conversationID,
                                                   runID: card.runID, callID: card.callID, decision: decision))
            await session.refresh()
        }
    }

    private func results(project: DeviceTaskProject, run: DeviceRemoteRunSnapshot?) -> some View {
        Section(remoteLabel("任务已完成", "Task completed")) {
            if session.downloading {
                if session.total > 0 {
                    ProgressView(value: Double(session.received), total: Double(session.total))
                } else { ProgressView() }
                Button(remoteLabel("取消下载", "Cancel download"), role: .cancel) { session.cancelDownload() }
            } else {
                if let file = session.result {
                    let source = session.resultPath ?? remoteLabel("完整回复", "Full reply")
                    Text(remoteLabel("上次校验的副本 · ", "Last verified copy · ") + source)
                        .font(.footnote).foregroundStyle(.secondary)
                    ShareLink(item: file) {
                        Label(remoteLabel("分享或存储到文件", "Share or save to Files"), systemImage: "square.and.arrow.up")
                    }
                    .id(file)
                }
                Group {
                    Button(remoteLabel("取回完整回复", "Fetch full reply")) { session.fetch(path: nil) }
                    if project.files {
                        Text(remoteLabel("按路径取回电脑上的当前文件，内容可能已变化。",
                                         "Files are fetched by path and may have changed since the task finished."))
                            .font(.footnote).foregroundStyle(.secondary)
                        ForEach(run?.toolActivities ?? []) { activity in
                            if let path = activity.outputPath, RemoteWorkDownload.safePath(path) {
                                Button(path, systemImage: "arrow.down.doc") { session.fetch(path: path) }
                            }
                        }
                        TextField(remoteLabel("项目内的文件路径", "File path within the project"), text: $filePath)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                        Button(remoteLabel("取回文件", "Fetch file")) { session.fetch(path: filePath) }
                            .disabled(!RemoteWorkDownload.safePath(filePath))
                    }
                }.disabled(!session.canFetch)
            }
        }
    }
}

private struct RemoteQuestionCard: View {
    let session: RemoteProjectSession
    let card: DeviceRemoteQuestion
    let item: DeviceRemoteQuestionItem
    @State private var choices: Set<String> = []
    @State private var text = ""

    var body: some View {
        Section {
            Text(item.text).font(.headline)
            if item.answerSensitivity == .credential {
                Text(remoteLabel("请在电脑上输入凭据。", "Enter credentials on the computer."))
            } else {
                ForEach(item.options) { option in
                    Button {
                        if choices.contains(option.id) { choices.remove(option.id) }
                        else if item.selectionMode == .single { choices = [option.id] }
                        else { choices.insert(option.id) }
                    } label: {
                        Label(option.label, systemImage: choices.contains(option.id) ? "checkmark.circle.fill" : "circle")
                        if let detail = option.detail { Text(detail).font(.caption) }
                    }
                }
                if item.isTextOnly || item.allowsFreeText {
                    TextField(remoteLabel("输入回答", "Your answer"), text: $text, axis: .vertical)
                }
                Button(remoteLabel("提交回答", "Submit answer")) {
                    guard let answer else { return }
                    submit(.answerQuestion(operationID: UUID(), target: card.target(for: item), answer: answer))
                }.disabled(answer == nil)
            }
            Button(remoteLabel("取消提问", "Cancel question"), role: .destructive) {
                submit(.cancelQuestion(operationID: UUID(), conversationID: card.conversationID,
                                       runID: card.runID, requestID: card.requestID))
            }
        }
    }

    private var answer: DeviceRemoteQuestionAnswer? {
        let ids = item.options.map(\.id).filter { choices.contains($0) }
        let custom = !item.isTextOnly && ids.isEmpty
        return try? item.validated(.init(selectedOptionIDs: ids, freeText: custom ? nil : text,
                                         customText: custom ? text : nil))
    }

    private func submit(_ request: DeviceRemoteControlRequest) {
        Task { await session.control(request); await session.refresh() }
    }
}
#endif
