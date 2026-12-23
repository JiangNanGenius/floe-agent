// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeAssistantKit
import FloeDeviceSync
import FloeModels
import FloeExecution

private func labelText(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

extension AssistantNote.Category {
    var displayTitle: String {
        switch self {
        case .preference: labelText("偏好", "Preference")
        case .goal: labelText("长期目标", "Long-term goal")
        case .project: labelText("项目背景", "Project context")
        case .todo: labelText("待办", "To-do")
        case .quiet: labelText("免打扰", "Quiet hours")
        }
    }
}

struct AssistantManagementSections: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    @ObservedObject var workspace: WorkspaceCenter
    var body: some View {
        Section(labelText("记忆与偏好", "Memory and preferences")) {
            NavigationLink {
                AssistantNotes(assistant: assistant, workspace: workspace)
            } label: {
                LabeledContent(labelText("助理记忆", "Assistant memory"),
                               value: assistant.profile.paused ? labelText("已暂停", "Paused") : String(assistant.profile.notes.count))
            }.accessibilityIdentifier("assistant.notes")
        }
        Section(labelText("项目与设备", "Projects and devices") + " · Beta") {
            if let host = workspace.environment.deviceHistorySync {
                NavigationLink {
                    AssistantComputers(assistant: assistant, center: host.center)
                } label: {
                    Label(labelText("在电脑上跟进", "Follow on computer"), systemImage: "desktopcomputer")
                }.accessibilityIdentifier("assistant.computers")
                NavigationLink {
                    RemoteWorkDevices(center: host.center, journal: host.remoteJournal, folder: host.remoteResults)
                } label: {
                    Label(labelText("远程任务", "Remote tasks"), systemImage: "list.bullet.rectangle")
                }
            } else {
                Text(labelText("设备连接暂不可用", "Device connection unavailable")).foregroundStyle(.secondary)
            }
        }
        Section(labelText("持续任务", "Ongoing tasks")) {
            if let session = assistant.computer, !session.items.isEmpty {
                ForEach(session.items.reversed()) { item in
                    NavigationLink {
                        ComputerPlanDetail(assistant: assistant, session: session, id: item.id)
                    } label: {
                        VStack(alignment: .leading) {
                            Text(assistant.computerName(item.peer) + " · " + item.project.name).lineLimit(2)
                            Text(item.summary).font(.subheadline).foregroundStyle(.secondary)
                        }
                    }.accessibilityIdentifier("assistant.computer.plan")
                }
            } else {
                Text(labelText("暂无电脑跟进", "No computer follow-ups")).foregroundStyle(.secondary)
            }
        }
    }
}

private struct AssistantNotes: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    @ObservedObject var workspace: WorkspaceCenter
    @State private var editing: AssistantNote?
    @State private var removing: AssistantNote?
    @State private var failed = false
    private func apply(_ operation: @escaping @MainActor () async throws -> Void) {
        Task { do { try await operation() } catch { failed = true } }
    }
    var body: some View {
        List {
            Section {
                Toggle(labelText("暂停记忆", "Pause memory"), isOn: Binding(get: { assistant.profile.paused }, set: { pause in
                    apply { try await assistant.pauseRecall(pause) }
                })).accessibilityIdentifier("assistant.notes.pause")
            } footer: {
                Text(labelText("暂停后不再读取或保存记忆。免打扰仍生效。修改或忘记记忆不会改变授权、停止任务或删除聊天。",
                               "Pausing stops recall and saving. Quiet hours stay on. Editing or forgetting notes leaves permissions, tasks and chat history intact."))
            }
            ForEach(AssistantNote.Category.allCases, id: \.self) { category in
                Section(category.displayTitle) {
                    ForEach(assistant.profile.notes.filter { $0.category == category }) { note in
                        Button { editing = note } label: {
                            VStack(alignment: .leading) {
                                if let project = note.workspaceID {
                                    Text(workspace.workspaces.first { $0.id == project }?.name ?? labelText("项目不可用", "Project unavailable"))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Text(note.text).foregroundStyle(.primary)
                                if note.paused { Text(labelText("已暂停", "Paused")).font(.caption) }
                            }
                        }
                        .swipeActions {
                            Button(labelText("忘记", "Forget"), role: .destructive) { removing = note }
                        }
                    }
                    Button {
                        editing = AssistantNote(category: category, text: category == .quiet ? "22:00-07:00" : "")
                    } label: { Label(category.displayTitle, systemImage: "plus") }
                    .disabled(assistant.profile.paused)
                    .accessibilityIdentifier("assistant.notes.add." + category.rawValue)
                }
            }
        }
        .navigationTitle(labelText("助理记忆", "Assistant memory"))
        .sheet(item: $editing) { note in
            NoteEditor(assistant: assistant, workspace: workspace, note: note)
        }
        .confirmationDialog(labelText("忘记这条记忆？", "Forget this note?"),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { note in
            Button(labelText("忘记", "Forget"), role: .destructive) { apply { try await assistant.forgetNote(note) } }
        }
        .alert(labelText("未能更新，请重新查看记忆。", "Could not update. Review this note again."), isPresented: $failed) {}
    }
}

private struct NoteEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var assistant: ProactiveAssistantCenter
    @ObservedObject var workspace: WorkspaceCenter
    @State var note: AssistantNote
    @State private var failed = false
    @State private var forgetting = false
    private func time(_ index: Int) -> Binding<Date> {
        Binding {
            let parts = note.text.split(separator: "-")
            guard parts.count == 2, let clock = AssistantDailyBrief.parseTime(String(parts[index])) else { return Date() }
            return Calendar.current.date(bySettingHour: clock.hour, minute: clock.minute, second: 0, of: Date()) ?? Date()
        } set: { date in
            let clock = Calendar.current.dateComponents([.hour, .minute], from: date)
            var parts = note.text.components(separatedBy: "-")
            guard parts.count == 2 else { return }
            parts[index] = String(format: "%02d:%02d", clock.hour ?? 0, clock.minute ?? 0)
            note.text = parts.joined(separator: "-")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if note.category == .quiet {
                        DatePicker(labelText("开始", "Start"), selection: time(0), displayedComponents: .hourAndMinute)
                        DatePicker(labelText("结束", "End"), selection: time(1), displayedComponents: .hourAndMinute)
                    } else {
                        TextField(note.category.displayTitle, text: $note.text, axis: .vertical).lineLimit(2...8)
                            .accessibilityIdentifier("assistant.notes.text")
                        Picker(labelText("项目", "Project"), selection: $note.workspaceID) {
                            Text(labelText("未选择", "None")).tag(UUID?.none)
                            ForEach(workspace.workspaces.filter { $0.kind == .project && $0.activeTarget == .local }) { project in
                                Text(project.name).tag(Optional(project.id))
                            }
                        }
                    }
                    Toggle(labelText("暂停此项", "Pause this item"), isOn: $note.paused)
                }.disabled(assistant.profile.paused)
                if note.revision > 0 {
                    Button(labelText("忘记", "Forget"), role: .destructive) { forgetting = true }
                }
            }
            .navigationTitle(note.category.displayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(labelText("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(labelText("保存", "Save")) {
                        Task { do { try await assistant.saveNote(note); dismiss() } catch { failed = true } }
                    }.disabled(!note.valid || assistant.profile.paused)
                }
            }
            .confirmationDialog(labelText("忘记这条记忆？", "Forget this note?"), isPresented: $forgetting) {
                Button(labelText("忘记", "Forget"), role: .destructive) {
                    Task { do { try await assistant.forgetNote(note); dismiss() } catch { failed = true } }
                }
            }
            .alert(labelText("记忆或项目已变化，请重新打开。", "Note or project changed. Reopen to review."), isPresented: $failed) {}
        }
    }
}

private extension AssistantFollowSession.Item {
    var summary: String {
        switch phase {
        case .stopping: return labelText("停止待确认", "Stop pending")
        case .waiting: return labelText("等待电脑确认", "Awaiting computer")
        case .rejected: return labelText("未接单", "Not accepted")
        case .failed: return labelText("操作未完成，请刷新", "Action failed. Refresh to review.")
        case .accepted: break
        }
        guard let plan else { return labelText("已接单，等待读取进度", "Accepted, waiting for progress") }
        if plan.state == .paused { return labelText("已暂停", "Paused") }
        if plan.state == .stopped && !once { return labelText("已停止", "Stopped") }
        if plan.checks.isEmpty {
            return ended ? labelText("未执行", "Not run") : labelText("已接单，等待检查", "Accepted, awaiting check")
        }
        if plan.checks.last?.outcome == .failed { return labelText("上次检查失败", "Last check failed") }
        return once ? labelText("单次检查已结束", "One-time check ended") : labelText("每 24 小时", "Every 24 hours")
    }
}

private struct AssistantComputers: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    @ObservedObject var center: DeviceHistorySyncCenter
    var body: some View {
        List {
            Section {
                if !center.enabled || center.peers.isEmpty {
                    Text(labelText("请在同步设置中连接电脑，并在电脑上授权项目和文件。",
                                   "Connect a computer in Sync settings and grant project and file access on it."))
                } else {
                    ForEach(center.peers) { peer in
                        NavigationLink(peer.name) { ComputerProjects(assistant: assistant, center: center, peer: peer) }
                            .accessibilityIdentifier("assistant.computer.peer")
                    }
                }
            } footer: {
                Text(labelText("断开连接不会停止已接单的任务。请先停止跟进，或在原电脑上撤销授权。",
                               "Disconnecting leaves accepted tasks running. Stop them first or revoke access on the original computer."))
            }
        }.navigationTitle(labelText("在电脑上跟进", "Follow on computer") + " · Beta")
    }
}

private struct ComputerProjects: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    @ObservedObject var center: DeviceHistorySyncCenter
    let peer: DeviceHistoryPeer
    @State private var projects: [DeviceTaskProject] = []
    @State private var loading = true
    @State private var failure: DeviceHistorySyncError?
    @State private var loadID = UUID()

    private func load() async {
        let key = UUID()
        loadID = key
        loading = true
        defer { if key == loadID { loading = false } }
        do {
            let reply = try await center.deviceTask(.directory, from: peer.id)
            guard loadID == key, !Task.isCancelled else { return }
            guard center.enabled, center.peers.contains(where: { $0.id == peer.id }) else {
                throw DeviceHistorySyncError.notShared
            }
            guard let list = reply.projects else { throw DeviceHistorySyncError.invalidResponse }
            projects = list.filter { $0.files && $0.followVersion == 1 }
            let session = assistant.followSession()
            for item in session.items where item.peer == peer.id {
                if !list.contains(where: { $0.files && $0.id == item.project.id && $0.grantID == item.project.grantID }) {
                    try session.revoke(peer: peer.id, project: item.project.id)
                }
            }
            if !projects.isEmpty { failure = nil }
            else if list.isEmpty { failure = .notShared }
            else { failure = list.contains(where: { $0.files }) ? .unsupportedVersion : .unavailable }
        } catch {
            guard key == loadID, !Task.isCancelled else { return }
            projects = []
            switch error {
            case DeviceHistorySyncError.notShared:
                failure = .notShared
                do { try assistant.followSession().revoke(peer: peer.id) } catch { assistant.report(error) }
            case DeviceHistorySyncError.unsupportedVersion: failure = .unsupportedVersion
            default: failure = .disconnected
            }
        }
    }
    var body: some View {
        List {
            if loading { ProgressView() }
            else if let failure {
                switch failure {
                case .notShared:
                    Text(labelText("请在这台电脑上允许访问项目。", "Grant project access on this computer."))
                        .accessibilityIdentifier("assistant.computer.noProject")
                case .unavailable:
                    Text(labelText("请在这台电脑上允许读取项目文件。", "Grant file access on this computer."))
                        .accessibilityIdentifier("assistant.computer.noFiles")
                case .unsupportedVersion:
                    Text(labelText("这台电脑暂不支持跟进，请更新电脑端。", "Update the computer app to support follow-ups."))
                default:
                    Text(labelText("暂时无法连接这台电脑。", "Could not reach this computer."))
                }
                Button(failure == .disconnected ? labelText("重新连接", "Reconnect") : labelText("刷新", "Refresh")) {
                    Task { await load() }
                }.accessibilityIdentifier("assistant.computer.refresh")
            }
            ForEach(projects) { project in
                NavigationLink(project.name) { ComputerScope(assistant: assistant, peer: peer, project: project) }
                    .accessibilityIdentifier("assistant.computer.project")
            }
        }.navigationTitle(peer.name).task { await load() }.refreshable { await load() }
    }
}

private struct ComputerScope: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    let peer: DeviceHistoryPeer
    let project: DeviceTaskProject
    @State private var folder = ""
    @State private var kind: DeviceFollowKind = .quote
    @State private var submitting = false
    @State private var failed = false
    @State private var selected: UUID?

    private func start(once: Bool) {
        submitting = true
        let session = assistant.followSession()
        let operationID = UUID()
        Task {
            defer { submitting = false }
            do {
                selected = try await session.start(peer: peer.id, project: project, folder: folder.isEmpty ? "." : folder,
                    kind: kind, once: once, confirmed: true, operationID: operationID)
            } catch {
                if session.items.contains(where: { $0.id == operationID }) { selected = operationID }
                else { failed = true }
            }
        }
    }

    var body: some View {
        Form {
            Section {
                LabeledContent(labelText("电脑", "Computer"), value: peer.name)
                LabeledContent(labelText("项目", "Project"), value: project.name)
                TextField(labelText("目录（留空为项目根目录）", "Folder (blank for project root)"), text: $folder)
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                Picker(labelText("整理", "Prepare"), selection: $kind) {
                    Text(labelText("报价草稿", "Quote draft")).tag(DeviceFollowKind.quote)
                    Text(labelText("简报", "Brief")).tag(DeviceFollowKind.brief)
                }.pickerStyle(.segmented)
            } footer: {
                Text(labelText("只读取本层的 MD、TXT 和 CSV。草稿保留在电脑上，不改原件、不外发。",
                               "Read MD, TXT and CSV files in this folder only. Drafts stay on the computer. No edits or external sends."))
            }
            Section {
                Button(labelText("立即检查，之后每 24 小时一次", "Check now and every 24 hours")) { start(once: false) }
                    .accessibilityIdentifier("assistant.computer.daily")
                Button(labelText("仅检查一次", "Check once")) { start(once: true) }
                    .accessibilityIdentifier("assistant.computer.once")
            }.disabled(!DeviceFollowPlan.permitsFolder(folder.isEmpty ? "." : folder))
        }
        .disabled(submitting)
        .navigationTitle(labelText("确认范围", "Confirm scope"))
        .navigationDestination(item: $selected) { id in
            if let session = assistant.computer { ComputerPlanDetail(assistant: assistant, session: session, id: id) }
        }
        .alert(labelText("未能交办，请检查连接和项目授权。", "Could not submit. Check the connection and project access."), isPresented: $failed) {}
    }
}

private struct ComputerPlanDetail: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    let session: AssistantFollowSession
    let id: UUID
    @State private var actionFailed = false
    @State private var stop = false
    private func control(_ action: DeviceFollowAction) {
        Task { do { try await session.control(id: id, action: action) } catch { actionFailed = true } }
    }
    var body: some View {
        List {
            if let item = session.items.first(where: { $0.id == id }) {
                Section {
                    Text(item.project.name).font(.headline)
                    Text(assistant.computerName(item.peer))
                    Text(item.folder == "." ? labelText("项目根目录", "Project root") : item.folder)
                    Text(item.kind == .quote ? labelText("报价草稿", "Quote draft") : labelText("简报", "Brief"))
                    Text(item.summary).accessibilityIdentifier("assistant.computer.state")
                    if session.offline.contains(item.peer) {
                        Text(labelText("离线，显示上次进度", "Offline. Showing last known progress.")).foregroundStyle(.secondary)
                    }
                    if let next = item.plan?.nextAt {
                        LabeledContent(labelText("下次检查", "Next check")) { Text(Date(timeIntervalSince1970: Double(next)), style: .relative) }
                    }
                    Button(labelText("刷新", "Refresh")) { assistant.refreshComputers() }
                }
                if !item.ended && item.phase != .rejected {
                    Section {
                        if !item.once, let plan = item.plan, item.operation == nil && !item.stopRequested {
                            if plan.state == .paused {
                                Button(labelText("恢复", "Resume")) { control(.resume) }.accessibilityIdentifier("assistant.computer.resume")
                            } else {
                                Button(labelText("暂停", "Pause")) { control(.pause) }.accessibilityIdentifier("assistant.computer.pause")
                            }
                        }
                        Button(labelText("停止跟进", "Stop follow-up"), role: .destructive) { stop = true }.accessibilityIdentifier("assistant.computer.stop")
                    }.disabled(session.busy.contains(item.peer))
                }
                ForEach(Array((item.plan?.checks ?? []).reversed().enumerated()), id: \.offset) { _, check in
                    Section {
                        Text(assistant.followOutcome(check)).font(.headline)
                        if let draft = check.draft { Text(verbatim: draft).textSelection(.enabled) }
                    } header: { Text(Date(timeIntervalSince1970: Double(check.at)), format: .dateTime) }
                }
            } else { Text(labelText("任务或授权已失效", "Task or access no longer available")).accessibilityIdentifier("assistant.computer.revoked") }
        }
        .task(id: id) {
            while !Task.isCancelled, session.items.contains(where: { $0.id == id }) {
                assistant.refreshComputers()
                try? await Task.sleep(for: .seconds(8))
            }
        }
        .confirmationDialog(labelText("停止跟进？", "Stop following?"), isPresented: $stop) {
            Button(labelText("停止跟进", "Stop follow-up"), role: .destructive) { control(.stop) }.accessibilityIdentifier("assistant.computer.confirmStop")
        }
        .alert(labelText("操作尚未完成，请刷新查看最新进度。", "Action incomplete. Refresh to review the latest state."), isPresented: $actionFailed) {}
    }
}
#endif
