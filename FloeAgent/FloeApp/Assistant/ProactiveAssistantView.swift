// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import UniformTypeIdentifiers
import CoreTransferable
import FloeAssistantKit
import FloeModels
import FloePersistence
import EventKit
import FloeExecution

private func copyForAssistant(_ zh: String, _ en: String) -> String {
    IDELanguageRunText.t(zh, en)
}

struct ProactiveAssistantSettings: View {
    @EnvironmentObject private var environment: AppEnvironment
    @AppStorage("floe.proactiveAssistant.enabled") private var enabled = false
    @State private var showingAssistant = false
    @State private var managing = false
    @AppStorage("floe.proactiveAssistant.agenda") private var calendarEnabled = false
    @AppStorage("floe.proactiveAssistant.awaitingRemoteAck") private var remoteAck = false
    @AppStorage("floe.proactiveAssistant.stopRemote") private var stoppingRemote = false

    var body: some View {
        Form {
            Section {
                Toggle(isOn: Binding(get: { enabled }, set: { value in
                    environment.proactiveAssistant.setEnabled(value)
                })) {
                    Label(copyForAssistant("主动助理", "Proactive assistant"), systemImage: "sparkles")
                }.accessibilityIdentifier("assistant.enabled")
                .disabled(stoppingRemote)
                if stoppingRemote || remoteAck {
                    Label(copyForAssistant("等待电脑确认停止跟进", "Waiting for the computer to stop follow-ups"), systemImage: "clock")
                    Button(copyForAssistant("重新连接", "Reconnect")) {
                        Task { await environment.proactiveAssistant.flushRemoteStop() }
                    }
                }
            } footer: {
                Text(copyForAssistant("跟进你选定的项目，整理每日简报，需要你决定时提醒你。",
                                      "Follow selected projects, prepare daily briefs and flag decisions for you."))
            }
            if enabled {
                Section {
                    Button(copyForAssistant("打开助理", "Open assistant")) { showingAssistant = true }
                    AssistantUsageRow(assistant: environment.proactiveAssistant)
                    LabeledContent(copyForAssistant("草稿模型", "Draft model"), value: environment.conversationCenter.generalAuxiliaryModelLabel)
                    if AppleCapabilityPreferences.isEnabled(.calendar), EKEventStore.authorizationStatus(for: .event) == .fullAccess {
                        Toggle(copyForAssistant("在本机显示今日日程和时间冲突", "Show today’s calendar and overlaps on this device"),
                               isOn: $calendarEnabled)
                    }
                    Button(copyForAssistant("助理管理", "Assistant management")) { managing = true }
                        .accessibilityIdentifier("assistant.settings.manage")
                } footer: {
                    Text(copyForAssistant("关闭后停止自动跟进并向电脑请求停止。收到确认前，电脑可能仍在运行。",
                                          "Turning this off requests a stop. Computers may keep working until they confirm."))
                }
            }
        }
        .navigationTitle(copyForAssistant("主动助理 · Beta", "Proactive assistant · Beta"))
        .sheet(isPresented: $managing) { AssistantActivityView(environment: environment) }
        .sheet(isPresented: $showingAssistant) {
            ProactiveAssistantView(environment: environment)
        }
    }
}

private struct AssistantUsageRow: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    @AppStorage("floe.proactiveAssistant.dailyRequests") private var limit = 0
    var body: some View {
        Picker(copyForAssistant("每日草稿调用上限", "Daily draft requests"), selection: $limit) {
            Text(copyForAssistant("不限次数", "No daily cap")).tag(0)
            ForEach([1, 3, 5, 10, 20, 50, 100], id: \.self) { count in
                Text(String(count)).tag(count)
            }
        }
        if let usage = assistant.usage {
            LabeledContent(copyForAssistant("今日调用", "Requests today"), value: String(usage.attempts))
            if usage.attempts > 0 {
                if usage.unknown < usage.attempts {
                    LabeledContent(copyForAssistant("已报告用量", "Reported usage"), value: String(usage.tokens) + " tokens")
                }
                if usage.unknown > 0 {
                    Text(copyForAssistant("有 \(usage.unknown) 次调用未返回用量。", "Usage unavailable for \(usage.unknown) requests."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

struct ProactiveAssistantView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var assistant: ProactiveAssistantCenter
    @AppStorage("floe.proactiveAssistant.enabled") private var enabled = false
    @Environment(\.phoneSidebarAction) private var openSidebar
    @State private var showingActivity = false
    @State private var failed = false
    @State private var retry = 0
    private let environment: AppEnvironment
    private let inWorkbench: Bool

    init(environment: AppEnvironment, inWorkbench: Bool = false) {
        self.environment = environment
        self.assistant = environment.proactiveAssistant
        self.inWorkbench = inWorkbench
    }

    var body: some View {
        NavigationStack {
            Group {
                if enabled, let id = assistant.threadID {
                    ThreadDetailView(conversationID: id, center: environment.conversationCenter,
                                     embedded: true, ownsNavigationTitle: false, personalAssistant: true)
                        .id(id)
                } else if failed {
                    ContentUnavailableView {
                        Label(copyForAssistant("暂时无法打开对话", "Conversation unavailable"), systemImage: "bubble.left")
                    } actions: {
                        Button(copyForAssistant("重试", "Try again")) { retry += 1 }
                    }
                } else { ProgressView() }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if inWorkbench, openSidebar != nil {
                    ToolbarItem(placement: .topBarLeading) { PhoneSidebarButton() }
                } else if !inWorkbench {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("action.done") { dismiss() }.accessibilityIdentifier("assistant.close")
                    }
                }
                ToolbarItem(placement: .principal) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(copyForAssistant("Floe 助理", "Floe Assistant")).font(.headline)
                        let count = assistant.rules.filter(\.enabled).count +
                            (assistant.computer?.items.filter { !$0.once && $0.plan?.state == .active && $0.phase == .accepted }.count ?? 0)
                        if !assistant.running.isEmpty || assistant.childActivities.contains(where: { $0.running }) {
                            Text(copyForAssistant("正在处理…", "Working…")).font(.caption)
                        } else if count > 0 {
                            Text(copyForAssistant("正在跟进 \(count) 件事", "Following \(count)")).font(.caption)
                        }
                    }.lineLimit(1)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingActivity = true } label: {
                        Image(systemName: "sparkles").foregroundStyle(.white)
                            .frame(width: 32, height: 32).background(.blue.gradient, in: Circle())
                            .frame(width: 44, height: 44).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(copyForAssistant("助理管理", "Assistant management"))
                    .accessibilityIdentifier("assistant.activityButton")
                }
            }
            .sheet(isPresented: $showingActivity) { AssistantActivityView(environment: environment) }
        }
        .onChange(of: assistant.managementRequest) { _, _ in showingActivity = true }
        .task(id: retry) {
            failed = false
            do {
                _ = try await assistant.openChat()
                await assistant.refresh()
            } catch { if !Task.isCancelled { failed = true } }
        }
        .onChange(of: enabled) { _, value in if !value && !inWorkbench { dismiss() } }
    }
}

/// A delivery button can only originate from a local job receipt. Never
/// interpret model prose, Markdown links or external file names as authority.
struct AssistantDeliveryLink: View {
    @ObservedObject var assistant: ProactiveAssistantCenter
    let messageID: UUID
    @State private var preview: String?
    @State private var failed = false

    var body: some View {
        if let job = assistant.delivery(for: messageID) {
            Button {
                Task {
                    do { preview = try await assistant.deliveryText(job) }
                    catch { failed = true }
                }
            } label: {
                Label(copyForAssistant("查看文件", "View file"), systemImage: "doc.text")
            }
            .buttonStyle(.bordered)
            .sheet(isPresented: Binding(get: { preview != nil }, set: { if !$0 { preview = nil } })) {
                NavigationStack {
                    ScrollView { Text(verbatim: preview ?? "").textSelection(.enabled).padding() }
                        .navigationTitle(job.filename)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .cancellationAction) { Button("action.done") { preview = nil } }
                            ToolbarItem(placement: .primaryAction) {
                                if let preview {
                                    ShareLink(item: AssistantDocument(data: Data(preview.utf8), name: job.filename),
                                              preview: SharePreview(job.filename))
                                }
                            }
                        }
                }
            }
            .alert(copyForAssistant("文件已更改或无法读取，请重新检查。", "The file changed or is unavailable. Check again."), isPresented: $failed) {
                Button("OK") {}
            }
        }
    }

    private struct AssistantDocument: Transferable {
        let data: Data
        let name: String
        static var transferRepresentation: some TransferRepresentation {
            DataRepresentation(exportedContentType: .plainText) { $0.data }.suggestedFileName { $0.name }
        }
    }
}

private struct AssistantActivityView: View {
    @EnvironmentObject private var router: AppRouter
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var assistant: ProactiveAssistantCenter
    @ObservedObject private var workspace: WorkspaceCenter
    @ObservedObject private var conversations: ConversationCenter
    @AppStorage("floe.proactiveAssistant.enabled") private var enabled = false
    @AppStorage("floe.proactiveAssistant.agenda") private var calendarEnabled = false
    @State private var picker: WorkspaceRecord?
    @State private var opened: Document?
    @State private var planTask: PlanTask?
    private struct PlanTask: Identifiable {
        let plan: AssistantWork
        var id: UUID { plan.id }
        let prompt: String
    }
    @State private var schedule: TaskScheduleRecord?
    @State private var removing: AssistantRule?
    @State private var pendingDecision: AssistantSuggestion?
    @State private var decisionModel: String?
    private struct Document: Identifiable {
        let id = UUID()
        let workspaceID: UUID
        let path: String
    }

    init(environment: AppEnvironment) {
        assistant = environment.proactiveAssistant
        workspace = environment.workspaceCenter
        conversations = environment.conversationCenter
    }

    private var projects: [WorkspaceRecord] {
        workspace.workspaces.filter { $0.kind == .project && $0.activeTarget == .local }
    }

    private func name(_ id: UUID) -> String {
        projects.first(where: { $0.id == id })?.name ?? copyForAssistant("项目不可用", "Project unavailable")
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        Task { do { try await action() } catch { assistant.report(error) } }
    }

    var body: some View {
        NavigationStack {
            List {
                if let problem = assistant.problem {
                    Section {
                        Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                        Button(copyForAssistant("重新检查", "Check again")) {
                            assistant.problem = nil
                            Task { await assistant.refresh() }
                        }
                    }
                }
                AssistantManagementSections(assistant: assistant, workspace: workspace)
                today
                following
                activity(assistant.jobs)
                Section(copyForAssistant("授权与用量", "Access and usage")) {
                    AssistantUsageRow(assistant: assistant)
                }
            }
            .navigationTitle(copyForAssistant("助理管理", "Assistant management"))
            .accessibilityIdentifier("assistant.activity")
            .refreshable { await assistant.refresh() }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("action.done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { addSource }
            }
            .sheet(item: $schedule, onDismiss: { Task { await assistant.refresh() } }) { record in
                TaskScheduleDetailView(scheduleID: record.id)
            }
            .sheet(item: $picker) { record in
                AssistantSourcePicker(project: record, assistant: assistant, model: conversations.generalAuxiliaryModelLabel)
            }
            .fullScreenCover(item: $planTask) { task in
                NavigationStack {
                    HomeLaunchpadView(center: conversations, workspaceID: task.plan.workspaceID,
                                      draftStorageID: task.id, initialDraft: task.prompt, onTaskCreated: { id in
                        Task { await assistant.rememberTask(id, for: task.plan) }
                        planTask = nil
                        openTask(id)
                    })
                    .navigationTitle(copyForAssistant("按计划新建任务", "New task from plan"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button(copyForAssistant("返回", "Back")) { planTask = nil }
                        }
                    }
                }
            }
            .fullScreenCover(item: $opened, onDismiss: { Task { await assistant.refresh() } }) { document in
                if workspace.currentWorkspace?.id == document.workspaceID {
                    WorkspaceIDEView(initialRelativePath: document.path, center: workspace)
                }
            }
            .confirmationDialog(copyForAssistant("移除跟进？", "Remove follow-up?"),
                isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                titleVisibility: .visible, presenting: removing) { rule in
                Button(copyForAssistant("移除跟进", "Remove follow-up"), role: .destructive) {
                    perform { try await assistant.forget(rule) }
                }
            } message: { _ in
                Text(copyForAssistant("将停止相关任务并清除建议，已保存的项目文件和草稿会保留。", "This stops pending tasks and clears suggestions. Saved files and drafts are kept."))
            }
            .confirmationDialog(copyForAssistant("准备草稿", "Prepare draft"),
                                isPresented: Binding(get: { pendingDecision != nil }, set: { if !$0 { pendingDecision = nil } }),
                                presenting: pendingDecision) { item in
                if AssistantWork.Kind.automaticKind(for: item.addedItems) != nil {
                    Button(copyForAssistant("本次及以后自动处理", "This time and automatically in future")) {
                        approve(item, remember: true)
                    }
                }
                Button(copyForAssistant("仅这一次", "Just once")) {
                    approve(item, remember: false)
                }
                Button(copyForAssistant("略过", "Skip"), role: .destructive) {
                    perform { try await assistant.dismiss(item) }
                }
            } message: { item in
                let kind = draftName(.classify(item.addedItems))
                let model = conversations.generalAuxiliaryModelLabel
                let scope = AssistantWork.Kind.automaticKind(for: item.addedItems) == nil
                    ? copyForAssistant("待办类型不同，仅处理这一次。", "These items differ, so this applies just once.")
                    : copyForAssistant("自动处理仅适用于这份资料中的同类待办。", "Automation applies only to similar items in this file.")
                Text(copyForAssistant("使用 \(model) 读取「\(item.sourceTitle)」并生成\(kind)。\(scope)",
                                      "Use \(model) to read “\(item.sourceTitle)” and create a \(kind). \(scope)"))
            }
        }
        .task { await assistant.refresh() }
        .onChange(of: enabled) { _, value in if !value { dismiss() } }
    }

    private func approve(_ item: AssistantSuggestion, remember: Bool) {
        let recipient = decisionModel
        perform {
            guard recipient == assistant.modelIdentity else { throw AssistantError.ruleChanged }
            try await assistant.decide(item, remember: remember)
        }
    }

    @ViewBuilder private var today: some View {
        if calendarEnabled && enabled {
            AssistantCalendarSection()
        }
        if !assistant.upcoming.isEmpty {
            Section(copyForAssistant("今日项目安排", "Scheduled today")) {
                ForEach(assistant.upcoming) { item in
                    Button { schedule = item } label: {
                        HStack {
                            if let date = item.nextExpectedAt { Text(date, style: .time).monospacedDigit() }
                            Text(verbatim: item.title).lineLimit(2)
                        }
                    }
                }
            }
        }
        if !assistant.missing.isEmpty || !assistant.duplicates.isEmpty {
            Section(copyForAssistant("资料提醒", "Source alerts")) {
                ForEach(assistant.missing) { rule in
                    VStack(alignment: .leading) {
                        Label(copyForAssistant("无法读取", "Unavailable"), systemImage: "exclamationmark.triangle")
                        Text(name(rule.source.workspaceID) + " · " + rule.source.sourceID).font(.caption)
                        Button(copyForAssistant("暂停跟进", "Pause follow-up")) { perform { try await assistant.pause(rule) } }
                    }
                }
                ForEach(assistant.duplicates) { rule in
                    Button { open(rule.source) } label: {
                        VStack(alignment: .leading) {
                            Label(copyForAssistant("与另一份资料内容相同", "Same content as another source"), systemImage: "doc.on.doc")
                            Text(name(rule.source.workspaceID) + " · " + rule.source.sourceID).font(.caption)
                        }
                    }
                }
            }
        }
        if !assistant.pending.isEmpty {
            Section(copyForAssistant("待处理", "Needs attention")) {
                ForEach(assistant.pending) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(name(item.source.key.workspaceID) + " · " + item.sourceTitle).font(.caption).foregroundStyle(.secondary)
                        ForEach(item.addedItems, id: \.self) { Text(verbatim: $0).lineLimit(4) }
                        HStack {
                            Button(draftName(.classify(item.addedItems))) {
                                decisionModel = assistant.modelIdentity
                                pendingDecision = item
                            }
                                .buttonStyle(.borderedProminent)
                            Button(copyForAssistant("查看依据", "Show source")) { open(item.source.key) }
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }
        }
    }

    private var addSource: some View {
        Menu {
            ForEach(projects) { record in
                Button(record.name) { picker = record }
            }
            if projects.isEmpty {
                Text(copyForAssistant("请先在空间添加本地项目", "Add a local project in Space first"))
            }
        } label: {
            Label(copyForAssistant("添加跟进", "Follow a file"), systemImage: "plus")
        }.accessibilityIdentifier("assistant.follow")
    }

    private func draftName(_ kind: AssistantWork.Kind) -> String {
        switch kind {
        case .quotation: copyForAssistant("报价草稿", "Quote draft")
        case .summary: copyForAssistant("项目简报", "Project brief")
        case .actionPlan: copyForAssistant("行动计划", "Action plan")
        }
    }

    @ViewBuilder private var following: some View {
        if let sync = workspace.environment.deviceHistorySync?.center, sync.enabled, !sync.peers.isEmpty, !projects.isEmpty {
            Section(copyForAssistant("交给已配对电脑", "Continue on a paired Mac") + " · Beta") {
                ForEach(projects) { record in
                    NavigationLink {
                        PairedDraftProjectsView(project: record, workspace: workspace, sync: sync)
                    } label: {
                        Label(record.name, systemImage: "desktopcomputer").lineLimit(2)
                    }
                }
            }
        }
        Section {
            ForEach(assistant.rules) { rule in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(rule.source.sourceID).font(.headline).lineLimit(2)
                        Spacer()
                        Menu {
                            Button(copyForAssistant("移除跟进", "Remove follow-up"), role: .destructive) { removing = rule }
                        } label: { Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44) }
                    }
                    Text(name(rule.source.workspaceID)).foregroundStyle(.secondary)
                    if rule.enabled {
                        if let kind = rule.automaticKind {
                            Label(draftName(kind), systemImage: "arrow.triangle.2.circlepath")
                        }
                        HStack {
                            Menu(copyForAssistant("生成草稿", "Create draft")) {
                                ForEach([AssistantWork.Kind.summary, .quotation, .actionPlan], id: \.rawValue) { kind in
                                    Button(draftName(kind)) {
                                        perform {
                                            try await assistant.prepare(rule, kind: kind)
                                        }
                                    }
                                }
                            }
                            Button(copyForAssistant("打开", "Open")) { open(rule.source) }
                            Spacer()
                            Button(copyForAssistant("暂停", "Pause")) { perform { try await assistant.pause(rule) } }
                        }.buttonStyle(.bordered)
                    } else {
                        Button(copyForAssistant("从当前版本恢复跟进", "Resume from current version")) {
                            perform { try await assistant.follow(rule.source) }
                        }.buttonStyle(.bordered)
                    }
                }
            }
        } footer: {
            if !assistant.rules.isEmpty {
                Text(copyForAssistant("本机文件跟进恢复后，会跳过暂停期间的变化。",
                                      "Local file follow-ups skip changes made while paused."))
            }
        }
    }

    private func openTask(_ id: UUID) {
        router.openConversation(id)
        router.presentedSettings = false
        dismiss()
    }

    private func open(_ key: AssistantSourceKey) {
        perform {
            guard enabled, projects.contains(where: { $0.id == key.workspaceID }) else { throw AssistantError.sourceUnavailable }
            try await workspace.openWorkspace(id: key.workspaceID)
            guard enabled, workspace.currentWorkspace?.id == key.workspaceID else { throw AssistantError.sourceChanged }
            opened = Document(workspaceID: key.workspaceID, path: key.sourceID)
        }
    }

    private func activity(_ records: [AssistantWork]) -> some View {
        Section(copyForAssistant("任务与成果", "Tasks and files")) {
            if records.isEmpty && assistant.childActivities.isEmpty {
                Text(copyForAssistant("暂无新活动", "No new activity")).foregroundStyle(.secondary)
            }
            ForEach(assistant.childActivities) { child in
                Button { openTask(child.conversationID) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(child.title, systemImage: "bubble.left.and.bubble.right").lineLimit(2)
                        Text(child.state).foregroundStyle(.secondary).font(.caption)
                    }
                }
            }
            ForEach(records.prefix(80)) { job in
                VStack(alignment: .leading, spacing: 6) {
                    Text(draftName(job.kind) + " · " + name(job.workspaceID))
                    Text(job.sourceID).lineLimit(1).foregroundStyle(.secondary).font(.caption)
                    let rule = assistant.rules.first { $0.id == job.ruleID && $0.enabled }
                    if let id = job.conversationID,
                       workspace.projectWorkspaceID(for: id) == job.workspaceID,
                       let row = conversations.conversations.first(where: { $0.id == id && $0.archivedAt == nil }) {
                        Button {
                            perform { openTask(try await assistant.linkedTask(for: job)) }
                        } label: {
                            Label(copyForAssistant("继续任务 · ", "Continue task · ") + row.title,
                                  systemImage: "arrow.right.circle").lineLimit(2)
                        }.buttonStyle(.borderless)
                    }
                    if job.state == .complete && job.filename.isEmpty {
                        Text(copyForAssistant("文件已删除", "File deleted")).foregroundStyle(.secondary)
                        if let rule, job.correctedFrom == nil {
                            Button(copyForAssistant("按最新资料重新生成", "Recreate from latest source")) {
                                perform { try await assistant.prepare(rule, kind: job.kind) }
                            }.buttonStyle(.bordered)
                        }
                    } else if job.state == .complete {
                        HStack {
                            Button(copyForAssistant("在 IDE 中打开", "Open in IDE")) {
                                open(.init(workspaceID: job.workspaceID, sourceID: job.filename))
                            }
                            if job.kind == .actionPlan {
                                Button(copyForAssistant("按计划新建任务", "New task from plan")) {
                                    perform {
                                        let prompt = try await assistant.taskPrompt(for: job)
                                        planTask = PlanTask(plan: job, prompt: prompt)
                                    }
                                }
                            }
                            if job.kind == .quotation, rule != nil {
                                Button(copyForAssistant("复算报价", "Recalculate")) {
                                    perform {
                                        do {
                                            if let copy = try await assistant.recalculate(job) {
                                                open(.init(workspaceID: copy.workspaceID, sourceID: copy.filename))
                                            }
                                        } catch AssistantError.invalidDraft {
                                            assistant.problem = copyForAssistant("请检查项目、数量、单价、小计和合计行，补全待定金额。", "Check item, quantity, unit price, subtotal and total rows. Fill in any missing prices.")
                                        }
                                    }
                                }
                            }
                        }.buttonStyle(.bordered)
                        if job.correctedFrom != nil {
                            Text(copyForAssistant("复算副本", "Recalculated copy")).font(.caption).foregroundStyle(.secondary)
                        }
                    } else if assistant.running.contains(job.id) {
                        HStack {
                            ProgressView(copyForAssistant("正在准备", "Preparing"))
                            Spacer()
                            Button(copyForAssistant("停止", "Stop")) { perform { try assistant.stop(job) } }
                        }.buttonStyle(.bordered)
                    } else if job.state == .stopped {
                        Text(copyForAssistant("已停止", "Stopped")).foregroundStyle(.secondary)
                    } else if let rule, job.correctedFrom == nil, rule.revision != job.revision {
                        Text(copyForAssistant("原资料有更新", "Source updated")).foregroundStyle(.secondary)
                        HStack {
                            Button(copyForAssistant("按最新资料重新生成", "Recreate from latest source")) {
                                perform { try await assistant.prepare(rule, kind: job.kind, replacing: job) }
                            }
                            Button(copyForAssistant("停止", "Stop")) { perform { try assistant.stop(job) } }
                        }.buttonStyle(.bordered)
                    } else {
                        HStack {
                            Button(copyForAssistant("核对并继续", "Check and resume")) {
                                perform { try assistant.retry(job) }
                            }
                            Button(copyForAssistant("停止", "Stop")) { perform { try assistant.stop(job) } }
                        }.buttonStyle(.bordered)
                    }
                }
            }
        }
    }
}

/// Only the explicit scheduling action may request Reminders access.
private struct AssistantCalendarSection: View {
    @Environment(\.scenePhase) private var phase
    @State private var events: [AssistantAgendaItem] = []
    @State private var conflicts = Set<String>()
    @State private var calendarStore: EKEventStore?

    var body: some View {
        Section(copyForAssistant("今日日程", "Today’s calendar")) {
            ForEach(events) { item in
                HStack(alignment: .firstTextBaseline) {
                    Text(item.start, style: .time).monospacedDigit()
                    VStack(alignment: .leading) {
                        Text(verbatim: item.title)
                        if conflicts.contains(item.id) {
                            Label(copyForAssistant("时间重叠", "Time overlap"), systemImage: "clock.badge.exclamationmark")
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }
            }
            if calendarStore != nil && AppleCapabilityPreferences.isEnabled(.reminders) {
                AssistantAgendaActions(events: events)
            }
        }
        .task(id: phase) { update() }
        .onReceive(NotificationCenter.default.publisher(for: .EKEventStoreChanged)) { _ in update() }
        .onReceive(NotificationCenter.default.publisher(for: AppleCapabilityPreferences.changed)) { _ in update() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in update() }
    }

    private func update() {
        guard phase == .active, UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey),
              UserDefaults.standard.bool(forKey: "floe.proactiveAssistant.agenda"),
              AppleCapabilityPreferences.isEnabled(.calendar), EKEventStore.authorizationStatus(for: .event) == .fullAccess,
              let day = Calendar.current.dateInterval(of: .day, for: Date()) else {
            events = []
            conflicts = []
            calendarStore = nil
            return
        }
        let store = calendarStore ?? EKEventStore()
        calendarStore = store
        var seen = Set<String>()
        var items: [AssistantAgendaItem] = []
        for event in store.events(matching: store.predicateForEvents(withStart: day.start, end: day.end, calendars: nil)) {
            guard !event.isAllDay, event.status != .canceled, event.availability != .free,
                  let key = event.eventIdentifier, let start = event.startDate, let end = event.endDate,
                  let title = event.title, end > Date() else { continue }
            let id = CalendarOccurrenceIdentity(eventIdentifier: key, start: start).token
            guard seen.insert(id).inserted else { continue }
            items.append(.init(id: id, title: title, start: start, end: end))
        }
        events = items.sorted { $0.start < $1.start }
        conflicts = AssistantAgendaItem.overlapping(items)
    }
}

private struct AssistantSourcePicker: View {
    let project: WorkspaceRecord
    let assistant: ProactiveAssistantCenter
    let model: String
    @Environment(\.dismiss) private var dismiss
    @State private var paths: [String]?
    @State private var error: String?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let error { Text(error).foregroundStyle(.secondary) }
                    else if let paths {
                        if paths.isEmpty { Text(copyForAssistant("项目根目录中没有可用的 Markdown 或文本文件。", "No Markdown or text files in the project root.")) }
                        ForEach(paths, id: \.self) { path in
                            Button(path) {
                                Task {
                                    do {
                                        try await assistant.follow(.init(workspaceID: project.id, sourceID: path))
                                        dismiss()
                                    } catch { self.error = copyForAssistant("无法读取这份资料。", "Unable to read this file.") }
                                }
                            }
                        }
                    } else { ProgressView() }
                } footer: {
                    Text(copyForAssistant("选择文件后从当前版本跟进。准备草稿时，选中的资料会交给 \(model) 处理。",
                                          "Follow changes from the current version. Drafting sends the selected document to \(model)."))
                }
            }
            .navigationTitle(project.name)
            .toolbar { Button("action.done") { dismiss() } }
            .task {
                do { paths = try await assistant.sources(in: project.id) }
                catch { self.error = copyForAssistant("项目暂时不可用。", "Project unavailable.") }
            }
        }
    }
}
#endif
