// FloeApp — Home overview column (iPad second column).
//
// SPDX-License-Identifier: MPL-2.0
//
// The workbench overview prioritizes tasks that need attention (pending
// approvals, interrupted/failed and input-waiting runs), then live runs,
// one-tap Continue Last Work and recently completed tasks, with the
// persisted file-task area collapsed below. Rows open the owning thread
// or bound work via the router.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import AppIntents
import FloeCore
import FloeModels
import FloePersistence

/// The iPad Home content column: task overview for the launchpad.
struct HomeOverviewView: View {
    @Environment(\.floeHolidayTheme) private var theme
    @Environment(\.colorScheme) private var scheme
    private var navigationAccent: Color { theme?.accent(scheme) ?? FloeTheme.primary }

    @ObservedObject private var center: ConversationCenter
    @StateObject private var viewModel: HomeLaunchpadViewModel
    /// The explicit foreground work session (Task Center control). The
    /// coordinator owns the instance; this view only reads its published
    /// record and sends the two user intents.
    @ObservedObject private var workSession: BackgroundWorkSessionController
    @EnvironmentObject private var authoring: SkillAuthoringCoordinator
    @EnvironmentObject private var router: AppRouter
    @State private var searchText = ""
    @AppStorage("floe.proactiveAssistant.enabled") private var assistantEnabled = false
    @State private var showAssistant = false
    @State private var showingDeliveries = false
    @State private var schedules: [TaskScheduleRecord] = []
    @State private var showingSchedule = false
    @State private var editingSchedule: TaskScheduleRecord?
    @State private var automationSetupSchedule: TaskScheduleRecord?
    @State private var detailSchedule: ScheduleDetailRequest?
    @State private var cleanupReminders: [TaskScheduleCleanupReminder] = []
    @Environment(\.scenePhase) private var scenePhase
    @State private var pendingOccurrenceScheduleIDs: Set<UUID> = []
    @State private var archivedTasks: [ConversationRecord] = []
    @State private var presentsTaskManagement = false
    @State private var managementFilter: ConversationBatchManagementView.Filter = .active
    @State private var restoreFailure: String?
    /// The file-task area is a quiet, persistent home for document-bound
    /// assistants; it starts collapsed so many finished file tasks never
    /// inflate the ordinary sections. Running file tasks remain globally
    /// visible in the running section above.
    @State private var fileTasksExpanded = false
    @State private var fileTaskKind: PersonalContentKind?
    @State private var openingFileTask: PersonalContentRecord?
    private struct CanvasTaskOpenRequest: Identifiable {
        let id: UUID
        let documentID: UUID
        let title: String
        let workspace: WorkspaceRecord?
    }
    @State private var openingCanvasTask: CanvasTaskOpenRequest?
    @State private var fileTaskOpen: Task<Void, Never>?
    @State private var fileTaskOpenID: UUID?
    /// Long-press multi-select in this overview (no management sheet; bulk
    /// archive/delete run through the existing task bulk engine). The
    /// dedicated archived-management page keeps its own restore surface.
    @StateObject private var selection = InlineConversationSelectionModel()

    init(center: ConversationCenter) {
        self.center = center
        let launchpad = HomeLaunchpadViewModel(center: center)
        _viewModel = StateObject(wrappedValue: launchpad)
        _workSession = ObservedObject(
            wrappedValue: launchpad.environment.backgroundRunCoordinator.workSession)
    }

    var body: some View {
        List {
            // The work-session row is always present: the user must see the
            // honest state (idle/armed/running/waiting/interrupted) and the
            // real counts, and can start or stop from the foreground only.
            Section {
                workSessionRow
                Button { showingDeliveries = true } label: {
                    Label {
                        Text(scheduleText(zh: "任务成果与工程", en: "Results and projects"))
                    } icon: {
                        Image(systemName: "shippingbox").foregroundStyle(navigationAccent)
                    }
                }
                .tint(theme?.accent(scheme))
                .accessibilityIdentifier("taskCenter.results")
                if viewModel.environment.persistenceReady, let host = viewModel.environment.deviceHistorySync {
                    RemoteTaskCenterButton(center: host.center, journal: host.remoteJournal, folder: host.remoteResults)
                }
                if assistantEnabled {
                    Button { showAssistant = true } label: {
                        Label(scheduleText(zh: "助理跟进", en: "Assistant follow-ups"), systemImage: "sparkles")
                    }
                    .accessibilityIdentifier("taskCenter.assistant")
                }
            }
            if !visiblePendingApprovals.isEmpty || !attentionTasks.isEmpty {
                Section(scheduleText(zh: "待处理", en: "Needs attention")) {
                    ForEach(visiblePendingApprovals) { approval in
                        Button {
                            router.openThreadFromHome(approval.conversationID, runID: approval.runID)
                        } label: {
                            HStack(spacing: 8) {
                                Label(approval.toolCall.toolName,
                                      systemImage: "exclamationmark.shield")
                                    .foregroundStyle(FloeTheme.pending)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                if let title = conversationTitle(for: approval.conversationID) {
                                    Text(title)
                                        .font(FloeTheme.Typography.metadata)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                        .frame(minHeight: FloeTheme.minimumTarget)
                        .accessibilityLabel(
                            String(localized: "approval.required")
                            + " " + approval.toolCall.toolName
                        )
                        .accessibilityIdentifier("taskCenter.approval.\(approval.conversationID.uuidString)")
                    }
                    ForEach(attentionTasks) { conversation in
                        overviewRow(conversation, showsState: true)
                    }
                }
            }
            if !runningTasks.isEmpty {
                Section("home.home_overview_view.running") {
                    ForEach(runningTasks) { conversation in
                        overviewRow(conversation, showsState: true)
                    }
                }
            }
            if let lastWork = priority.continueLastWork {
                Section(scheduleText(zh: "继续上次工作", en: "Continue last work")) {
                    overviewRow(lastWork, showsState: true, showsContinue: true)
                }
                .accessibilityIdentifier("taskCenter.continueLastWork")
            }
            if !completedTasks.isEmpty {
                Section(scheduleText(zh: "最近完成", en: "Recently completed")) {
                    ForEach(completedTasks) { conversation in
                        overviewRow(conversation, showsState: true)
                    }
                }
            }
            if !viewModel.fileAssistantTasks.isEmpty {
                Section {
                    DisclosureGroup(isExpanded: $fileTasksExpanded) {
                        Picker(scheduleText(zh: "文件类型", en: "File type"), selection: $fileTaskKind) {
                            Text(scheduleText(zh: "全部类型", en: "All types")).tag(nil as PersonalContentKind?)
                            ForEach(fileTaskKinds, id: \.self) { kind in
                                Text(kind.title).tag(Optional(kind))
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("taskCenter.fileTasks.kind")
                        ForEach(fileTasks) { conversation in
                            overviewRow(conversation, showsState: true)
                        }
                        if fileTasks.isEmpty {
                            Text(scheduleText(zh: "没有匹配的文件任务", en: "No matching file tasks"))
                                .foregroundStyle(.secondary)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Label(scheduleText(zh: "文件任务", en: "File Tasks"),
                                  systemImage: "doc.text.magnifyingglass")
                            Spacer(minLength: 4)
                            Text("\(fileTasks.count)")
                                .font(FloeTheme.Typography.metadata)
                                .foregroundStyle(.secondary)
                        }
                        .frame(minHeight: FloeTheme.minimumTarget)
                        .accessibilityIdentifier("taskCenter.fileTasks.header")
                    }
                }
                .accessibilityIdentifier("taskCenter.fileTasks")
            }
            // Retired-schedule cleanup reminders: full list, every row
            // actionable (no hidden preview cap). They record that the USER
            // should remove the matching system automation; Floe cannot
            // detect or delete it. Rows exist only for plans whose actual
            // Shortcut handoff/confirmation was monitored (or that a stale
            // automation still fires for), survive deletion and relaunch,
            // and dedupe per schedule at the store level.
            if !cleanupReminders.isEmpty {
                Section(scheduleText(zh: "待清理的系统自动化", en: "Automation cleanup")) {
                    ForEach(cleanupReminders) { reminder in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(cleanupReasonCopy(reminder))
                                .font(.subheadline)
                            HStack(spacing: 12) {
                                ShortcutsLink { }
                                Button(TaskScheduleCleanupCopy.removed()) {
                                    Task { await resolveCleanup(reminder.id, removed: true) }
                                }
                                Button(TaskScheduleCleanupCopy.dismiss()) {
                                    Task { await resolveCleanup(reminder.id, removed: false) }
                                }
                            }
                            .buttonStyle(.borderless)
                        }
                        .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget,
                               alignment: .leading)
                        .accessibilityElement(children: .contain)
                    }
                }
            }
            if !schedules.isEmpty {
                Section("home.home_overview_view.scheduled") {
                    ForEach(schedules) { schedule in
                        HStack(alignment: .top, spacing: 6) {
                            Button {
                                detailSchedule = ScheduleDetailRequest(scheduleID: schedule.id)
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(schedule.title, systemImage: "calendar.badge.clock")
                                        .foregroundStyle(schedule.isEnabled ? .primary : .secondary)
                                    if !schedule.isEnabled {
                                        Text(ScheduleCopy.paused)
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if let expected = schedule.nextExpectedAt {
                                        Text(FloeL10n.l("home.home_overview_view.estimated", expected.formatted(date: .abbreviated, time: .shortened)))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if let actual = schedule.lastStartedAt {
                                        Text(FloeL10n.l("home.home_overview_view.last_actual", actual.formatted(date: .abbreviated, time: .shortened)))
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                    if pendingOccurrenceScheduleIDs.contains(schedule.id) {
                                        Text(scheduleText(zh: "待执行（等待应用运行）", en: "Pending (waiting for the app to run)"))
                                            .font(.caption).foregroundStyle(FloeTheme.pending)
                                    }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("home.schedule.row.\(schedule.id.uuidString)")
                            Spacer(minLength: 4)
                            if schedule.cadence == .once || schedule.cadence == .daily || schedule.cadence == .weekly {
                                Button {
                                    automationSetupSchedule = schedule
                                } label: {
                                    Label(scheduleText(zh: "系统定时", en: "Automation"), systemImage: "clock.badge.checkmark")
                                        .font(.subheadline)
                                        .frame(minHeight: FloeTheme.minimumTarget)
                                }
                                .buttonStyle(.borderless)
                                .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .contextMenu {
                            Button {
                                Task {
                                    _ = try? await TaskScheduleCommands.runNow(
                                        scheduleID: schedule.id,
                                        environment: viewModel.environment)
                                    await load()
                                }
                            } label: { Label(ScheduleCopy.runNow, systemImage: "play.circle") }
                            .disabled(!schedule.isEnabled)
                            if schedule.isEnabled, schedule.cadence != .afterSuccess {
                                Button {
                                    Task {
                                        _ = try? await TaskScheduleCommands.skipNext(
                                            scheduleID: schedule.id,
                                            environment: viewModel.environment)
                                        await load()
                                    }
                                } label: { Label(ScheduleCopy.skipNext, systemImage: "forward.end") }
                            }
                            if schedule.isEnabled {
                                Button(role: .destructive) {
                                    Task {
                                        try? await TaskScheduleCommands.cancelFuture(
                                            scheduleID: schedule.id,
                                            environment: viewModel.environment)
                                        await load()
                                    }
                                } label: {
                                    Label(ScheduleCopy.cancelFuture, systemImage: "pause.circle")
                                }
                            } else {
                                Button {
                                    Task {
                                        let store = SQLiteTaskScheduleStore(
                                            database: viewModel.environment.database)
                                        try? await store.setEnabled(
                                            id: schedule.id, enabled: true, at: Date())
                                        await viewModel.environment.backgroundRunCoordinator
                                            .runDueSchedulesNow()
                                        await load()
                                    }
                                } label: {
                                    Label(scheduleText(zh: "启用", en: "Enable"),
                                          systemImage: "play.circle")
                                }
                            }
                            if schedule.cadence == .once || schedule.cadence == .daily || schedule.cadence == .weekly {
                                Button {
                                    automationSetupSchedule = schedule
                                } label: { Label(scheduleText(zh: "系统定时", en: "Automation"), systemImage: "clock.badge.checkmark") }
                            }
                            Button {
                                editingSchedule = schedule
                            } label: { Label("workspace.workspace_canvas_view.edit", systemImage: "pencil") }
                            Button {
                                detailSchedule = ScheduleDetailRequest(scheduleID: schedule.id)
                            } label: { Label(ScheduleCopy.detail, systemImage: "info.circle") }
                            Button(role: .destructive) {
                                Task {
                                    try? await SQLiteTaskScheduleStore(database: viewModel.environment.database)
                                        .delete(id: schedule.id)
                                    // Drop the deleted schedule's insurance reminder through
                                    // the same shared reconciliation pass.
                                    await viewModel.environment.backgroundRunCoordinator.runDueSchedulesNow()
                                    await load()
                                }
                            } label: { Label("home.home_overview_view.delete_schedule", systemImage: "trash") }
                        }
                    }
                }
            }
            if !archivedTasks.isEmpty {
                Section("settings.all_workspaces_files_view.archived") {
                    ForEach(archivedTasks) { conversation in
                        HStack {
                            Text(conversation.title.isEmpty ? String(localized: "chat.untitled") : conversation.title)
                                .lineLimit(1)
                            Spacer()
                            Button("canvas.drawingHistory.restore") {
                                Task { await restoreArchived(conversation) }
                            }
                            .buttonStyle(.borderless)
                        }
                        .frame(minHeight: FloeTheme.minimumTarget)
                    }
                    // One canonical management surface for the archive too:
                    // selection, restore and delete happen in the same screen
                    // the Task Center and Settings open.
                    Button {
                        openTaskManagement(.archived)
                    } label: {
                        Label(
                            TaskManagementCopy.archivedRow(archivedTasks.count),
                            systemImage: "archivebox"
                        )
                    }
                    .accessibilityIdentifier("taskCenter.manageArchived")
                }
            }
            if overviewIsEmpty && !viewModel.isLoading {
                ContentUnavailableView {
                    Label("tab.workbench", systemImage: "rectangle.grid.2x2")
                } description: {
                    Text("home.overview.empty")
                }
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .accessibilityIdentifier("taskCenter.empty")
            }
        }
        .listStyle(.insetGrouped)
        .floeThemeSidebarSurface()
        .disabled(selection.busy)
        .navigationTitle("tab.workbench")
        .searchable(text: $searchText, prompt: "home.home_overview_view.search_tasks")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button {
                    // The Tasks entry now opens the SAME inline selection the
                    // long press uses — circles appear inside this list; no
                    // selection sheet is launched.
                    selection.begin(with: nil)
                } label: {
                    Label(FloeL10n.l("settings.data_management_view.manage"), systemImage: "checklist")
                }
                .disabled(viewModel.isLoading || selection.busy)
                .accessibilityIdentifier("taskCenter.manage")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    showingSchedule = true
                } label: {
                    Image(systemName: "calendar.badge.plus")
                }
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .accessibilityLabel("home.home_overview_view.schedule_task")
                .accessibilityIdentifier("home.schedule.add")
            }
            ToolbarItem(placement: .primaryAction) {
                Button {
                    router.startNewTask()
                } label: {
                    Image(systemName: "plus")
                }
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                .accessibilityLabel("workbench.new_task")
                .accessibilityIdentifier("workbench.overview.new_task")
            }
        }
        .task { await authoring.reload(); await load() }
        .refreshable { await authoring.reload(); await load() }
        .onChange(of: authoring.records.filter(\.isPromoted).map(\.id)) { _, _ in
            Task { await load() }
        }
        .onChange(of: scenePhase) { _, phase in
            // Foreground re-entry refreshes THIS inline list too (stale
            // fires, terminals and lost auxiliary writes received while
            // inactive must not sit invisibly until a manual pull-to-
            // refresh). The popup itself is the root-attached single
            // source (`floeScheduleCleanupPopup`), so no alert lives
            // here anymore — exactly one popup source app-wide.
            if phase == .active {
                Task { await load() }
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if selection.isActive {
                InlineConversationSelectionBar(
                    model: selection,
                    center: center,
                    visibleIDs: { visibleTaskIDs },
                    selectedItems: { selectedTaskItems }
                )
            }
        }
        .inlineConversationSelectionChrome(
            model: selection,
            center: center,
            afterRun: {
                await load()
                selection.pruneInvisible(visibleTaskIDs)
            }
        )
        .onChange(of: visibleTaskIDList) { _, ids in
            // A search or a finished run moving rows between sections must
            // never leave an invisible pending selection behind.
            selection.pruneInvisible(Set(ids))
        }
        .onChange(of: fileTaskKinds) { _, kinds in
            if let fileTaskKind, !kinds.contains(fileTaskKind) { self.fileTaskKind = nil }
        }
        .onChange(of: selection.isActive) { _, active in
            if active { cancelFileTaskOpen() }
        }
        .onDisappear { cancelFileTaskOpen() }
        // The canonical management surface, shared with Settings > Data
        // Management: selection, archive/restore and delete all run here
        // through the existing lifecycle commands. Reached from the
        // archived section; the Tasks toolbar entry now starts the same
        // inline selection the long press uses.
        .sheet(isPresented: $presentsTaskManagement) {
            ConversationBatchManagementView(center: center, initialFilter: managementFilter)
                .id(managementFilter)
        }
        .fullScreenCover(item: $openingFileTask, onDismiss: { Task { await load() } }) { record in
            Group {
                if record.kind == .game {
                    GameProjectSpaceScreen(record: record, opensAssistantOnLoad: true)
                } else {
                    PersonalContentEditor(record: record, opensAssistantOnLoad: true)
                }
            }
            .environmentObject(viewModel.environment)
        }
        .fullScreenCover(item: $openingCanvasTask, onDismiss: { Task { await load() } }) { request in
            WorkspaceCanvasView(canvasID: request.id, name: request.title, workspace: request.workspace,
                                assistantDocumentID: request.documentID)
                .environmentObject(viewModel.environment)
        }
        .sheet(isPresented: $showingSchedule) {
            TaskScheduleSheet {
                // A save must register its insurance reminder through the
                // shared pass instead of waiting for an unrelated due pass.
                await viewModel.environment.backgroundRunCoordinator.runDueSchedulesNow()
                await load()
            }
        }
        .sheet(item: $editingSchedule) { record in
            TaskScheduleSheet(editing: record) {
                await viewModel.environment.backgroundRunCoordinator.runDueSchedulesNow()
                await load()
            }
        }
        .sheet(isPresented: $showingDeliveries) {
            PersonalLibraryView()
                .environmentObject(viewModel.environment)
        }
        .sheet(isPresented: $showAssistant) {
            if assistantEnabled { ProactiveAssistantView(environment: viewModel.environment) }
        }
        .sheet(item: $automationSetupSchedule) { record in
            TaskScheduleAutomationSetupView(
                schedule: record,
                cleanupStore: TaskScheduleCleanupReminderStore(
                    database: viewModel.environment.database))
        }
        .sheet(item: $detailSchedule, onDismiss: {
            Task { await load() }
        }) { request in
            TaskScheduleDetailView(scheduleID: request.scheduleID)
        }
        .alert("chat.conversation_list_view.action_failed", isPresented: Binding(
            get: { restoreFailure != nil },
            set: { if !$0 { restoreFailure = nil } }
        )) {
            Button("workspace.office_document_editor_view.ok", role: .cancel) { restoreFailure = nil }
        } message: {
            Text(restoreFailure ?? "")
        }
    }

    private func openTaskManagement(_ filter: ConversationBatchManagementView.Filter) {
        managementFilter = filter
        presentsTaskManagement = true
    }

    private func restoreArchived(_ conversation: ConversationRecord) async {
        do {
            try await center.restoreConversation(id: conversation.id)
            await load()
        } catch {
            restoreFailure = ConversationTaskBulkService.failureText(for: error)
        }
    }

    /// Archived tasks and cleanup reminders remain actionable content.
    /// Keep the empty state in the list's layout, below the work-session row.
    private var overviewIsEmpty: Bool {
        visiblePendingApprovals.isEmpty
            && attentionTasks.isEmpty
            && runningTasks.isEmpty
            && priority.continueLastWork == nil
            && completedTasks.isEmpty
            && viewModel.fileAssistantTasks.isEmpty
            && schedules.isEmpty
            && cleanupReminders.isEmpty
            && archivedTasks.isEmpty
    }

    /// Prioritized task-center projection (pending/interrupted → running →
    /// continue last work → recently completed), title-filtered by search.
    private var priority: FileAssistantTaskProjection.PriorityDisplay {
        let base = FileAssistantTaskProjection.priorityDisplay(
            sections: FileAssistantTaskProjection.TaskCenterSections(
                ordinary: viewModel.recentConversations,
                fileArea: viewModel.fileAssistantTasks.map {
                    .init(conversation: $0, state: viewModel.latestRunStates[$0.id])
                },
                running: viewModel.activeTasks,
                failed: viewModel.failedTasks,
                completed: viewModel.completedTasks),
            latestRunState: { viewModel.latestRunStates[$0] },
            pendingApprovalConversationIDs: Set(viewModel.pendingApprovals.map(\.conversationID)))
        return FileAssistantTaskProjection.PriorityDisplay(
            needsAttention: searchFiltered(base.needsAttention),
            running: searchFiltered(base.running),
            continueLastWork: base.continueLastWork.flatMap { searchFiltered([$0]).first },
            recentlyCompleted: searchFiltered(base.recentlyCompleted))
    }

    private var pendingApprovalIDs: Set<UUID> {
        Set(viewModel.pendingApprovals.map(\.conversationID))
    }

    private var visiblePendingApprovals: [PendingApproval] {
        guard !searchText.isEmpty else { return viewModel.pendingApprovals }
        return viewModel.pendingApprovals.filter {
            conversationTitle(for: $0.conversationID)?.localizedCaseInsensitiveContains(searchText) == true
                || $0.toolCall.toolName.localizedCaseInsensitiveContains(searchText)
        }
    }

    /// Attention rows not already represented by an exact pending-approval
    /// button directly above them.
    private var attentionTasks: [ConversationRecord] {
        priority.needsAttention.filter { !pendingApprovalIDs.contains($0.id) }
    }

    private func conversationTitle(for id: UUID) -> String? {
        if let file = viewModel.fileAssistantFiles[id]?.title, !file.isEmpty { return file }
        let candidates = viewModel.recentConversations
            + viewModel.activeTasks
            + viewModel.failedTasks
            + viewModel.completedTasks
            + viewModel.fileAssistantTasks
        guard let record = candidates.first(where: { $0.id == id }) else { return nil }
        return record.title.isEmpty ? String(localized: "chat.untitled") : record.title
    }

    /// Idle/finished file tasks. Running and attention rows remain outside.
    private var fileTasks: [ConversationRecord] {
        searchFiltered(viewModel.fileAssistantTasks).filter { conversation in
            fileTaskKind == nil || viewModel.fileAssistantFiles[conversation.id]?.kind == fileTaskKind
        }
    }

    private var fileTaskKinds: [PersonalContentKind] {
        Set(viewModel.fileAssistantTasks.compactMap { viewModel.fileAssistantFiles[$0.id]?.kind })
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Live runs not waiting on user input, title-filtered by search.
    private var runningTasks: [ConversationRecord] {
        priority.running
    }

    /// Bounded most-recently-completed ordinary tasks.
    private var completedTasks: [ConversationRecord] {
        priority.recentlyCompleted
    }

    private func searchFiltered(_ records: [ConversationRecord]) -> [ConversationRecord] {
        guard !searchText.isEmpty else { return records }
        return records.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
                || viewModel.fileAssistantFiles[$0.id]?.title.localizedCaseInsensitiveContains(searchText) == true
        }
    }

    /// Inline bilingual fallback for strings whose central catalog entry has
    /// not landed yet: a missing key must never render raw.
    private func scheduleText(zh: String, en: String) -> String {
        FloeL10n.isChinese ? zh : en
    }

    /// One short, actionable bilingual line per retired schedule — shared
    /// with the cleanup popup so the same event never reads differently
    /// in two places (see `TaskScheduleCleanupCopy`).
    private func cleanupReasonCopy(_ reminder: TaskScheduleCleanupReminder) -> String {
        TaskScheduleCleanupCopy.reason(reminder)
    }

    private func resolveCleanup(_ id: UUID, removed: Bool) async {
        let store = TaskScheduleCleanupReminderStore(database: viewModel.environment.database)
        // User-side marks only: neither branch touches schedules, occurrences
        // or the system. Neither claims Floe detected an automation removal.
        let didResolve: Bool
        do {
            if removed {
                try await store.markRemoved(id: id)
            } else {
                try await store.dismiss(id: id)
            }
            didResolve = true
        } catch {
            didResolve = false
        }
        if didResolve {
            // Successful durable write ONLY: release this row's
            // process-scoped popup marks so a FUTURE durable event for
            // the same row — notably the store-sanctioned case of a new
            // stale fire reopening a `removed` row at its same
            // monitoring epoch — presents fresh instead of inheriting
            // the answered-and-resolved round's suppression. This is a
            // presentation mark reset; it deletes nothing and claims no
            // system-automation removal.
            TaskScheduleCleanupPopupLedger.shared.releaseRowSuppressions(rowID: id)
        }
        cleanupReminders = (try? await store.openReminders()) ?? []
    }

    private func load() async {
        await viewModel.load()
        // The work-session row shows durable facts; refresh them alongside
        // the rest of the overview (no separate polling loop).
        await workSession.refresh()
        let store = SQLiteTaskScheduleStore(database: viewModel.environment.database)
        schedules = (try? await store.schedules()) ?? []
        let reminderStore = TaskScheduleCleanupReminderStore(
            database: viewModel.environment.database)
        // Load/foreground safety net: monitoring rows whose retirement write
        // was lost (crash, failed auxiliary write) open now; then read the
        // full open list. Neither step can touch schedule lifecycle.
        try? await reminderStore.reconcileMonitoring()
        cleanupReminders = (try? await reminderStore.openReminders()) ?? []
        let pending = (try? await store.pendingOccurrences(limit: 200)) ?? []
        pendingOccurrenceScheduleIDs = Set(pending.map(\.scheduleID))
        archivedTasks = ((try? await viewModel.environment.conversationStore
            .conversations(includeArchived: true)) ?? []).filter {
                $0.archivedAt != nil && !viewModel.environment.conversationCenter
                    .unavailableFileAssistantConversationIDs.contains($0.id)
            }
    }

    // MARK: - Work session row (foreground start/stop; honest counts only)

    /// One compact row: honest state capsule, real counts line, explicit
    /// start/stop button. A saved/armed record is never presented as an
    /// accepted result, and no invented progress percent is ever rendered —
    /// every visible number comes from the durable stores via the
    /// controller's counts snapshot.
    private var workSessionRow: some View {
        let snapshot = workSession.snapshot
        return HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(sessionTitle(for: snapshot.state))
                    .font(FloeTheme.Typography.body.weight(.medium))
                let detail = sessionDetail(for: snapshot)
                if !detail.isEmpty {
                    Text(detail)
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("workbench.session.detail")
                }
            }
            Spacer(minLength: 8)
            Text(sessionStateLabel(for: snapshot))
                .font(FloeTheme.Typography.metadata)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(sessionStateColor(for: snapshot.state).opacity(0.16), in: Capsule())
                .foregroundStyle(sessionStateColor(for: snapshot.state))
                .accessibilityIdentifier("workbench.session.state")
            Button {
                Task {
                    switch snapshot.state {
                    case .idle, .armed, .interrupted:
                        await workSession.foregroundStart()
                    case .running, .waiting:
                        await workSession.foregroundStop()
                    }
                    await load()
                }
            } label: {
                Text(sessionActionLabel(for: snapshot.state))
                    .frame(minHeight: FloeTheme.minimumTarget)
            }
            .buttonStyle(.borderless)
            .disabled(selection.busy)
            .accessibilityIdentifier("workbench.session.control")
        }
        .frame(minHeight: FloeTheme.minimumTarget)
        .accessibilityElement(children: .contain)
    }

    private func sessionTitle(for state: BackgroundWorkSessionState) -> String {
        switch state {
        case .interrupted:
            return scheduleText(zh: "后台工作", en: "Background work")
        case .idle:
            return scheduleText(zh: "后台工作", en: "Background work")
        case .armed, .running, .waiting:
            return scheduleText(zh: "后台工作", en: "Background work")
        }
    }

    private func sessionStateLabel(for snapshot: BackgroundWorkSessionSnapshot) -> String {
        if snapshot.showsServiceOnlyActivity {
            return scheduleText(zh: "服务", en: "Services")
        }
        switch snapshot.state {
        case .idle: return scheduleText(zh: "未开始", en: "Not started")
        case .armed: return scheduleText(zh: "待命", en: "Ready")
        case .running: return String(localized: "home.home_overview_view.running")
        case .waiting: return scheduleText(zh: "等待中", en: "Waiting")
        case .interrupted: return scheduleText(zh: "已中断", en: "Interrupted")
        }
    }

    private func sessionStateColor(for state: BackgroundWorkSessionState) -> Color {
        switch state {
        case .running: return FloeTheme.success
        case .waiting, .armed: return FloeTheme.pending
        case .interrupted: return FloeTheme.destructive
        case .idle: return .secondary
        }
    }

    private func sessionActionLabel(for state: BackgroundWorkSessionState) -> String {
        switch state {
        case .idle, .armed: return scheduleText(zh: "开始", en: "Start")
        case .interrupted: return scheduleText(zh: "重新开始", en: "Restart")
        case .running, .waiting: return scheduleText(zh: "停止", en: "Stop")
        }
    }

    /// The honest line: real durable counts and, while waiting, the named
    /// blocker. Nothing is inferred and nothing is padded.
    private func sessionDetail(for snapshot: BackgroundWorkSessionSnapshot) -> String {
        var parts: [String] = []
        let counts = snapshot.counts
        if counts.liveRuns > 0 {
            parts.append(FloeL10n.l("app.home_overview_view.runs", counts.liveRuns))
        }
        if counts.runningJobs > 0 {
            parts.append(FloeL10n.l("app.home_overview_view.jobs", counts.runningJobs))
        }
        if counts.queuedJobs > 0 {
            parts.append(FloeL10n.l("app.home_overview_view.queued", counts.queuedJobs))
        }
        if counts.activeServices > 0 {
            parts.append(FloeL10n.l("app.home_overview_view.services", counts.activeServices))
        }
        if counts.claimedScheduleOccurrences > 0 {
            parts.append(FloeL10n.l("app.home_overview_view.schedules", counts.claimedScheduleOccurrences))
        }
        if counts.pendingApprovals > 0 {
            parts.append(FloeL10n.l("app.home_overview_view.approvals", counts.pendingApprovals))
        }
        if !snapshot.showsServiceOnlyActivity, snapshot.state == .waiting, let reason = snapshot.waitReason {
            parts.append(waitReasonText(reason))
        }
        if snapshot.state == .interrupted {
            return scheduleText(
                zh: "点按重新开始以继续处理任务",
                en: "Restart to continue processing tasks."
            )
        }
        if snapshot.state == .armed {
            return ""
        }
        // A live session reports the REAL framework qualification: the
        // continued-processing request/acceptance state, not the saved
        // toggle. A stored choice is never shown as accepted.
        if snapshot.state.isActiveSurface {
            switch workSession.qualification {
            case .accepted:
                parts.append(scheduleText(zh: "可后台运行", en: "background ready"))
            case .requested:
                parts.append(scheduleText(zh: "等待系统", en: "waiting for system"))
            case .none:
                parts.append(scheduleText(zh: "仅前台运行", en: "foreground only"))
            }
        }
        if parts.isEmpty {
            switch snapshot.state {
            case .idle:
                return ""
            case .running:
                return scheduleText(zh: "正在处理当前队列", en: "Processing the current queues")
            case .waiting:
                return scheduleText(zh: "等待任务", en: "Waiting for work")
            default:
                return ""
            }
        }
        return parts.joined(separator: " · ")
    }

    private func waitReasonText(_ reason: BackgroundWorkSessionWaitReason) -> String {
        switch reason {
        case .approvals:
            return scheduleText(zh: "等待你批准", en: "waiting on your approval")
        case .environmentBusy:
            return scheduleText(zh: "等待环境空闲", en: "waiting for the busy environment")
        case .network:
            return scheduleText(zh: "等待网络", en: "waiting for network")
        case .dueWork:
            return scheduleText(zh: "等待到期任务", en: "waiting for due work")
        }
    }

    @MainActor private func cancelFileTaskOpen() {
        fileTaskOpen?.cancel()
        fileTaskOpen = nil
        fileTaskOpenID = nil
    }

    @MainActor private func openTask(_ conversation: ConversationRecord) {
        cancelFileTaskOpen()
        guard conversation.editorOwnership != nil || center.isFileAssistantConversation(conversation.id)
                || viewModel.fileAssistantFiles[conversation.id] != nil else {
            router.openThreadFromHome(conversation.id)
            return
        }
        let requestID = UUID()
        fileTaskOpenID = requestID
        fileTaskOpen = Task { @MainActor in
            defer {
                if fileTaskOpenID == requestID {
                    fileTaskOpenID = nil
                    fileTaskOpen = nil
                }
            }
            do {
                if let owner = conversation.editorOwnership, owner.kind == .canvas {
                    let project = try WorkspaceCanvasRegistry.project(canvasID: owner.containerID)
                    guard project.agentConversationIDsByDocument[owner.documentID] == conversation.id
                        || (owner.documentID == project.id && project.agentConversationID == conversation.id) else {
                        throw PersonalContentError.changedDocument
                    }
                    let workspace: WorkspaceRecord?
                    if let id = project.workspaceID {
                        workspace = try await SQLiteWorkspaceStore(database: viewModel.environment.database).workspace(id: id)
                    } else { workspace = nil }
                    try Task.checkCancellation()
                    guard fileTaskOpenID == requestID else { return }
                    openingCanvasTask = .init(id: project.id, documentID: owner.documentID,
                                              title: project.name, workspace: workspace)
                    return
                }
                let authority = try viewModel.environment.studioCoordinator.access.get()
                guard let projectID = try await authority.assistantProject(conversationID: conversation.id) else {
                    throw PersonalContentError.changedDocument
                }
                let library = try await PersonalContentService.shared.library()
                let location = try await library.resolve(projectID)
                guard try await authority.assistant(projectID: projectID) == conversation.id else {
                    throw PersonalContentError.changedDocument
                }
                try Task.checkCancellation()
                guard fileTaskOpenID == requestID else { return }
                openingFileTask = location.record
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, fileTaskOpenID == requestID else { return }
                if case PersonalContentError.missingDocument = error {
                    restoreFailure = scheduleText(
                        zh: "请到空间检查此文件；如在最近删除中，请恢复后再打开。",
                        en: "Check this file in Space. If it is in Recently Deleted, restore it before opening.")
                } else {
                    restoreFailure = ConversationTaskBulkService.failureText(for: error)
                }
            }
        }
    }

    private func overviewRow(_ conversation: ConversationRecord, showsState: Bool, showsContinue: Bool = false) -> some View {
        Button {
            if selection.isActive {
                selection.toggle(conversation.id)
            } else {
                openTask(conversation)
            }
        } label: {
            HStack(spacing: 10) {
                if selection.isActive {
                    InlineSelectionCircle(
                        conversationID: conversation.id,
                        isSelected: selection.selectedIDs.contains(conversation.id)
                    )
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(viewModel.fileAssistantFiles[conversation.id]?.title ?? (conversation.title.isEmpty
                         ? String(localized: "chat.untitled")
                         : conversation.title))
                        .font(FloeTheme.Typography.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(
                        conversation.updatedAt,
                        format: .dateTime.month(.abbreviated).day().hour().minute()
                    )
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if showsContinue && !selection.isActive {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.right.circle.fill")
                        Text(scheduleText(zh: "继续", en: "Continue"))
                    }
                    .font(FloeTheme.Typography.metadata)
                    .lineLimit(1)
                    .fixedSize()
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(navigationAccent.opacity(0.14), in: Capsule())
                    .foregroundStyle(navigationAccent)
                } else if showsState, let state = viewModel.latestRunStates[conversation.id] {
                    Text(RunStateLocalizer.title(for: state))
                        .font(FloeTheme.Typography.metadata)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            RunStateLocalizer.color(for: state).opacity(0.16),
                            in: Capsule()
                        )
                        .foregroundStyle(RunStateLocalizer.color(for: state))
                }
            }
        }
        .buttonStyle(.plain)
        .frame(minHeight: FloeTheme.minimumTarget)
        .accessibilityLabel(conversation.title.isEmpty
            ? String(localized: "chat.untitled")
            : conversation.title)
        .accessibilityIdentifier("workbench.row.\(conversation.id.uuidString)")
        .inlineSelectionRowTraits(model: selection, conversationID: conversation.id)
        // Long press enters the inline selection in this list directly; it
        // never launches a management sheet and the release never navigates.
        .inlineSelectionLongPress(conversationID: conversation.id, model: selection)
    }

    /// The conversation rows the user can currently see as manageable
    /// tasks. Archived rows are a disjoint scope: their restore semantics
    /// stay on the inline restore button and the dedicated archived
    /// management page, exactly like the canonical filter split.
    private var visibleTaskIDs: Set<UUID> {
        Set(visibleTaskIDList)
    }

    private var visibleTaskIDList: [UUID] {
        // A running/attention file task can also appear in the collapsed file
        // area: selection identity stays unique across every section.
        var seen: Set<UUID> = []
        return manageableVisibleRows
            .filter { seen.insert($0.id).inserted }
            .map(\.id)
    }

    private var manageableVisibleRows: [ConversationRecord] {
        var rows = attentionTasks + runningTasks + completedTasks + fileTasks
        if let lastWork = priority.continueLastWork { rows.append(lastWork) }
        return rows
    }

    /// Selected visible task rows with visible titles, frozen by the
    /// confirmation dialog.
    private var selectedTaskItems: [TaskBulkItem] {
        var seen: Set<UUID> = []
        return manageableVisibleRows
            .filter { selection.selectedIDs.contains($0.id) }
            .filter { seen.insert($0.id).inserted }
            .map { TaskBulkItem(id: $0.id, title: InlineSelectionCopy.untitled($0.title)) }
    }
}
#endif
