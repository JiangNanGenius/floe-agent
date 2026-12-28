// SPDX-License-Identifier: MPL-2.0

import Foundation
import FloeDeviceSync
import FloeMacSelfCore
import FloePersistence
import SwiftUI

/// Presentation only. Duplicate names never determine the destination or authority.
enum MacAttentionMenuNames {
    static func labels(_ rows: [(id: UUID, title: String, device: String)]) -> [UUID: String] {
        func clean(_ text: String) -> String {
            text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        }
        let names = rows.map { clean($0.title) }
        let repeated = Set(Dictionary(grouping: names, by: { $0 }).filter { $0.value.count > 1 }.keys)
        let qualified = zip(rows, names).map { row, name in
            let device = clean(row.device)
            return repeated.contains(name) && !device.isEmpty ? name + " · " + device : name
        }
        var labels: [UUID: String] = [:]
        let duplicates = Dictionary(grouping: rows.indices, by: { qualified[$0] })
        for (name, indices) in duplicates {
            if indices.count == 1, let index = indices.first {
                labels[rows[index].id] = name
                continue
            }
            let ids = indices.map { rows[$0].id.uuidString.replacingOccurrences(of: "-", with: "") }
            var width = 6
            while width < 32 && Set(ids.map { $0.prefix(width) }).count != ids.count { width += 1 }
            for (index, id) in zip(indices, ids) {
                labels[rows[index].id] = name + " · " + String(id.prefix(width))
            }
        }
        return labels
    }
}

/// A local caption only. Repeated message hits in one conversation count once.
/// Use the whole visible scope before filtering so reordering doesn't change ownership.
enum MacTaskSwitchNames {
    private static func clean(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    // Never lengthen a prefix into a full ID, even for imported IDs with identical starts.
    private static func tags(_ ids: Set<UUID>) -> [UUID: String] {
        var result: [UUID: String] = [:]
        for (prefix, group) in Dictionary(grouping: ids, by: { String($0.uuidString.prefix(6)) }) {
            if group.count == 1, let only = group.first {
                result[only] = "#" + prefix
            } else {
                for (i, id) in group.sorted(by: { $0.uuidString < $1.uuidString }).enumerated() {
                    result[id] = "#\(prefix)-\(i + 1)"
                }
            }
        }
        return result
    }

    static func projectCaptions(_ projects: [(id: UUID, name: String)], noProject: String) -> [UUID: String] {
        var names: [UUID: String] = [:]
        for project in projects {
            let name = clean(project.name)
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\") else { continue }
            names[project.id] = name.count > 18 ? String(name.prefix(17)) + "…" : name
        }
        let projectTags = tags(Set(names.keys))
        let counts = Dictionary(grouping: names.values, by: { $0.lowercased() })
        for (id, name) in names where counts[name.lowercased()]?.count != 1 || name.lowercased() == noProject.lowercased() {
            names[id] = name + " " + (projectTags[id] ?? "")
        }
        return names
    }

    static func prefixes(tasks: [UUID: String], projects: [(id: UUID, name: String)],
                         membership: [UUID: Set<UUID>]?, unlisted: Set<UUID> = [], noProject: String) -> [UUID: String] {
        guard tasks.count > 1 else { return [:] }
        let groups = Dictionary(grouping: tasks.keys, by: { clean(tasks[$0] ?? "").lowercased() })
        let repeated = groups.values.filter { $0.count > 1 }
        guard !repeated.isEmpty else { return [:] }
        let ids = Set(repeated.joined())
        let taskTags = tags(ids)
        let names = projectCaptions(projects, noProject: noProject)
        var owners: [UUID: [UUID]] = [:]
        for (project, members) in membership ?? [:] {
            for id in members where ids.contains(id) { owners[id, default: []].append(project) }
        }
        var result: [UUID: String] = [:]
        for group in repeated {
            let captions = Dictionary(grouping: group) { id -> String in
                guard membership != nil, !unlisted.contains(id) else { return "" }
                guard let assigned = owners[id] else { return noProject }
                guard assigned.count == 1, let owner = assigned.first, let name = names[owner] else { return "" }
                return name
            }
            for (caption, members) in captions {
                for id in members {
                    var label = caption
                    if caption.isEmpty || members.count > 1 {
                        label += (caption.isEmpty ? "" : " ") + (taskTags[id] ?? "")
                    }
                    result[id] = label + " · "
                }
            }
        }
        return result
    }
}

extension MacTaskSwitchNames {
    static func display(_ hits: [ConversationSearchMatch], prefixes: [UUID: String]) -> [ConversationSearchMatch] {
        return hits.map { hit in
            var display = hit
            if let prefix = prefixes[hit.conversationID] {
                display.conversationTitle = prefix + hit.conversationTitle
            }
            return display
        }
    }
}

extension HostAgentWorkspace {
    func taskSwitchPrefixes(archived: Bool = false, extra: [(UUID, String)] = [],
                            noProject: String) -> [UUID: String] {
        var titles: [UUID: String] = [:]
        for record in conversations {
            if archived {
                guard record.purpose == .ordinary, record.visibility == .normal,
                      record.editorOwnership == nil, record.archivedAt != nil else { continue }
            } else if !record.isVisibleInOrdinaryList { continue }
            titles[record.id] = record.workbenchDisplayTitle
        }
        // A hit may arrive before the corresponding list row. Do not infer its workspace.
        var unlisted = Set<UUID>()
        for (id, title) in extra where titles[id] == nil {
            titles[id] = title
            unlisted.insert(id)
        }
        return MacTaskSwitchNames.prefixes(tasks: titles,
            projects: workspaces.filter { $0.kind == .project }.map { ($0.id, $0.name) },
            membership: projectTasksUnavailable ? nil : projectTaskMembership, unlisted: unlisted, noProject: noProject)
    }
}

/// Mac task center: the durable conversation list with the newest persisted
/// run state per task. Every status comes from real `ConversationRecord` /
/// `RunRecord` rows published by `HostAgentWorkspace`; the view fabricates
/// nothing and falls back to an honest "unknown" for unrecognized states.
///
/// History management mirrors the iPad Chat list on the same durable
/// commands: pin/unpin and rename (metadata changes), move/archive/delete,
/// an archived scope with the archived date, restore and a confirmed
/// clear-archive, plus cross-conversation search that combines title/goal
/// matches with durable message-text matches. A message hit shows its
/// projected snippet and opens the conversation at that exact message; the
/// archived scope keeps the restore workflow instead of opening.
///
/// Inline selection reuses the shared iPad `TaskBulkSelectionRules` and
/// serial `TaskBulkRunner`: archive/restore and a confirmed bulk delete run
/// one task at a time through the existing single-target metadata command
/// (never bypassing its running-task / busy / terminal guards), with a
/// cooperative Stop between items and a truthful per-item failure receipt
/// that keeps unresolved tasks selected for retry.
struct MacWorkspaceTaskCenter: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let projectID: UUID?
    let onOpen: (UUID) -> Void
    let onReviewSchedule: (UUID) -> Bool
    let onNew: () -> Void
    let onArchive: (UUID, Bool) -> Void
    let onMove: (ConversationRecord) -> Void
    let onDelete: (ConversationRecord) -> Void
    /// Host cleanup after a bulk-deleted task (draft, browser owner,
    /// inspector and selection/navigation reconciliation).
    var onDeletedTask: ((UUID) async -> Void)? = nil
    /// Optional owner hook for a verified content hit
    /// `(conversationID, messageID)`; nil falls back to plain `onOpen`.
    let onOpenMatch: ((UUID, UUID) -> Void)?
    let didArchiveTask: (UUID) -> Void

    @Environment(\.locale) private var locale
    let findRequest: UUID?
    let didDeleteArchived: (UUID) -> Void
    @FocusState private var searchFocused: Bool
    @State private var renameTarget: ConversationRecord?
    @State private var renameDraft = ""
    @State private var renameError: String?
    /// Inline, dismissible banner for failed management actions (pin,
    /// rename, clear archive). Honest text only; cleared by the next action.
    @State private var actionError: String?
    @State private var confirmsClearArchive = false
    @State private var archiveDeletionIDs: [UUID] = []
    @State private var clearingArchive = false
    @State private var selectingTasks = false
    @State private var selection = Set<UUID>()
    @State private var applyingSelection = false
    @State private var confirmsDeleteSelection = false
    /// Frozen identities for the pending bulk-delete confirmation, so a
    /// filter/search/selection change can never redirect the confirmed batch.
    @State private var pendingDeleteItems: [TaskBulkItem] = []
    @State private var batchCancellation: TaskBulkCancellationToken?
    @State private var batchCompleted = 0
    @State private var batchTotal = 0
    @State private var batchStopRequested = false
    @State private var batchSummary: TaskBulkSummary?
    @State private var showsSchedules = false
    private struct AttentionTap: Equatable {
        let id = UUID()
        let item: HostAgentWorkspace.DeviceAttention
    }
    @State private var openingAttention: AttentionTap?
    private let relativeFormatter: RelativeDateTimeFormatter

    #if FLOE_MAC_HOST_SMOKE
    /// Live geometry of each result's open button, recorded by the smoke
    /// frame reader; memory-only and never persisted.
    static var smokeResultFrames: [UUID: CGRect] = [:]
    static var smokeSelectedIDs = Set<UUID>()
    static var smokeSelectAllFrame: CGRect?
    static var smokeSelectionFrame: CGRect?
    static var smokeApplySelectionFrame: CGRect?
    static var smokeSchedulesFrame: CGRect?
    #endif

    init(workspace: HostAgentWorkspace, projectID: UUID? = nil, findRequest: UUID? = nil,
         onOpen: @escaping (UUID) -> Void, onReviewSchedule: @escaping (UUID) -> Bool,
         onNew: @escaping () -> Void,
         onArchive: @escaping (UUID, Bool) -> Void, onMove: @escaping (ConversationRecord) -> Void,
         onDelete: @escaping (ConversationRecord) -> Void, didDeleteArchived: @escaping (UUID) -> Void,
         onDeletedTask: ((UUID) async -> Void)? = nil,
         onOpenMatch: ((UUID, UUID) -> Void)? = nil, didArchiveTask: @escaping (UUID) -> Void) {
        self.didDeleteArchived = didDeleteArchived
        self.onDeletedTask = onDeletedTask
        self.findRequest = findRequest
        self.workspace = workspace
        self.projectID = projectID
        self.onOpen = onOpen
        self.onReviewSchedule = onReviewSchedule
        self.onNew = onNew
        self.onArchive = onArchive
        self.onMove = onMove
        self.onDelete = onDelete
        self.onOpenMatch = onOpenMatch
        self.didArchiveTask = didArchiveTask
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        self.relativeFormatter = formatter
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if workspace.isPreparing {
                ProgressView(t("正在打开任务…", "Opening tasks…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if !workspace.isReady {
                ContentUnavailableView {
                    Label(t("任务不可用", "Tasks Unavailable"),
                          systemImage: "externaldrive.badge.exclamationmark")
                } description: {
                    Text(t("Floe 无法读取任务历史。", "Floe could not read the task history."))
                } actions: {
                    Button(t("重试", "Try Again")) { Task { await workspace.prepare() } }
                        .accessibilityIdentifier("workspace.task.retry.ready")
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if projectID != nil, workspace.projectTasksUnavailable {
                ContentUnavailableView {
                    Label("mac.workspace.projectTasksUnavailable", systemImage: "exclamationmark.triangle")
                } actions: {
                    Button(t("重试", "Retry")) { Task { await workspace.retryProjectTasks() } }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if projectID != nil, workspace.projectTaskMembership == nil {
                ProgressView(t("正在打开任务…", "Opening tasks…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                content
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Re-read run states when storage becomes ready, when the conversation
        // set changes, and when a send finishes (the id array alone does not
        // change when an existing conversation is updated by a run). The same
        // moments re-arm the debounced content search so results track the
        // durable store; the latest query owns every publish.
        .task(id: workspace.isReady) {
            await workspace.loadTaskRuns()
            refreshContentSearch()
        }
        .onChange(of: workspace.conversations) { _, _ in
            Task { await workspace.loadTaskRuns() }
            refreshContentSearch()
        }
        .onChange(of: workspace.taskCenterQuery) { _, _ in
            openingAttention = nil
            refreshContentSearch()
        }
        .onChange(of: projectMembers) { _, _ in refreshContentSearch() }
        .onChange(of: workspace.taskCenterShowsArchived) { _, _ in
            openingAttention = nil
            selectingTasks = false
            selection.removeAll()
            batchSummary = nil
            pendingDeleteItems = []
            confirmsDeleteSelection = false
            refreshContentSearch()
        }
        .onChange(of: workspace.activeRunCount) { previous, count in
            if count < previous {
                Task { await workspace.loadTaskRuns() }
                refreshContentSearch()
            }
        }
        #if FLOE_MAC_HOST_SMOKE
        .onChange(of: selection, initial: true) { _, ids in Self.smokeSelectedIDs = ids }
        #endif
        .onChange(of: selectableTaskIDs) { _, ids in
            selection = TaskBulkSelectionRules.pruned(selection, to: ids)
        }
        .popover(item: $renameTarget, arrowEdge: .trailing) { record in
            renamePopover(for: record)
        }
        .sheet(isPresented: $showsSchedules) {
            MacTaskScheduleView(center: workspace.taskSchedules, workspace: workspace, projectID: projectID,
                                openTask: onOpen, reviewTask: onReviewSchedule)
        }
        .alert(t("清空归档？", "Clear Archive?"), isPresented: $confirmsClearArchive) {
            Button(t("取消", "Cancel"), role: .cancel) {}
            Button(t("永久删除", "Delete Permanently"), role: .destructive) {
                Task { await clearArchived() }
            }
        } message: {
            Text(t("归档中的 \(archiveDeletionIDs.count) 个任务及其会话记录将被永久删除。",
                   "The \(archiveDeletionIDs.count) archived tasks and their conversation history will be deleted permanently."))
        }
        .alert(t("删除所选任务？", "Delete Selected Tasks?"), isPresented: Binding(
            get: { confirmsDeleteSelection },
            set: { presented in
                confirmsDeleteSelection = presented
                if !presented { pendingDeleteItems = [] }
            }
        )) {
            Button(t("取消", "Cancel"), role: .cancel) {
                pendingDeleteItems = []
            }
            .accessibilityIdentifier("workspace.task.batch.delete.cancel")
            Button(t("永久删除", "Delete Permanently"), role: .destructive) {
                let items = pendingDeleteItems
                pendingDeleteItems = []
                Task { await runBatch(.delete, items: items) }
            }
            .accessibilityIdentifier("workspace.task.batch.delete.confirm")
        } message: {
            Text(deleteSelectionMessage)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                taskFilters
                    .disabled(applyingSelection || clearingArchive)
                if workspace.isReady, !selectingTasks {
                    Button(t("定时任务", "Scheduled Tasks"), systemImage: "calendar.badge.clock") { showsSchedules = true }
                        .accessibilityIdentifier("workspace.task.schedules")
                        #if FLOE_MAC_HOST_SMOKE
                        .background(MacWorkbenchButtonFrameReader { Self.smokeSchedulesFrame = $0 })
                        #endif
                }
                if !visible.isEmpty && !selectingTasks {
                    Button(t("选择", "Select")) { selectingTasks = true }
                        .controlSize(.large)
                        .disabled(selectableTaskIDs.isEmpty || !canChangeSelection)
                        .accessibilityIdentifier("workspace.task.batch.select")
                        #if FLOE_MAC_HOST_SMOKE
                        .background(MacWorkbenchButtonFrameReader { Self.smokeSelectionFrame = $0 })
                        #endif
                }
                if projectID == nil && workspace.taskCenterShowsArchived && !tasks.isEmpty && !selectingTasks {
                    Spacer(minLength: 8)
                    Button(t("清空归档…", "Clear Archive…")) {
                        archiveDeletionIDs = tasks.map(\.id)
                        confirmsClearArchive = true
                    }
                        .disabled(clearingArchive || workspace.isTerminating || workspace.isAcceptingPlan)
                        .accessibilityIdentifier("workspace.task.clearArchive")
                }
            }
            if !selectingTasks && !workspace.taskCenterShowsArchived && !workspace.deviceAttention.isEmpty {
                deviceAttentionMenu
            }
            if selectingTasks { selectionControls }
            if workspace.taskRunLookupFailed {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(t("运行状态读取失败。", "Couldn’t read run states."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(t("重试", "Retry")) { Task { await workspace.loadTaskRuns() } }
                        .accessibilityIdentifier("workspace.task.retry.runs")
                }
            }
            if workspace.taskContentSearchFailed {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(t("消息内容搜索失败。", "Couldn’t search message content."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer()
                    Button(t("重试", "Retry"), action: refreshContentSearch)
                    .accessibilityIdentifier("workspace.task.retry.contentSearch")
                }
                .accessibilityIdentifier("workspace.task.contentSearchError")
            }
            if let actionError {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                    Text(actionError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button(t("关闭", "Dismiss")) { self.actionError = nil }
                        .accessibilityIdentifier("workspace.task.actionError.dismiss")
                }
                .accessibilityIdentifier("workspace.task.actionError")
            }
            if let batchSummary, !batchSummary.isEmpty {
                batchReceipt(batchSummary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .onChange(of: findRequest) { _, request in
            if request != nil { searchFocused = true }
        }
    }

    private var canChangeSelection: Bool {
        !applyingSelection && !clearingArchive && !workspace.isTerminating && !workspace.isAcceptingPlan
    }

    /// Running tasks stay protected: they cannot be selected for a bulk
    /// archive/restore/delete, matching the single-row command's refusal.
    private var selectableTaskIDs: Set<UUID> {
        Set(visible.lazy.map(\.id).filter { !workspace.isTaskRunning($0) })
    }

    private var selectionControls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button(t("完成", "Done")) {
                    selectingTasks = false
                    selection.removeAll()
                    batchSummary = nil
                }
                Button(TaskBulkSelectionRules.allVisibleSelected(selection, visible: selectableTaskIDs)
                       ? t("取消全选", "Deselect All") : t("全选", "Select All")) {
                    selection = TaskBulkSelectionRules.selectionAfterSelectAllToggle(selection, visible: selectableTaskIDs)
                }
                .disabled(selectableTaskIDs.isEmpty)
                .accessibilityIdentifier("workspace.task.batch.selectAll")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { Self.smokeSelectAllFrame = $0 })
                #endif
                Spacer()
                Text(t("已选择 \(selection.count) 项", "\(selection.count) selected")).foregroundStyle(.secondary)
                Button(workspace.taskCenterShowsArchived ? t("恢复所选", "Restore Selected") : t("归档所选", "Archive Selected")) {
                    Task { await applySelection() }
                }
                .accessibilityIdentifier("workspace.task.batch.apply")
                .disabled(selection.isEmpty)
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { Self.smokeApplySelectionFrame = $0 })
                #endif
                Button(t("删除所选…", "Delete Selected…"), role: .destructive) {
                    requestDeleteSelection()
                }
                .accessibilityIdentifier("workspace.task.batch.delete")
                .disabled(selection.isEmpty)
            }
            .controlSize(.large)
            .disabled(!canChangeSelection)
            if applyingSelection {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(batchProgressText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(t("停止", "Stop"), action: stopBatch)
                        .disabled(batchStopRequested)
                        .accessibilityIdentifier("workspace.task.batch.stop")
                }
            }
        }
    }

    private var batchProgressText: String {
        if batchStopRequested {
            return t("正在停止（已完成 \(batchCompleted)/\(batchTotal)）…",
                     "Stopping (\(batchCompleted)/\(batchTotal) done)…")
        }
        return t("正在处理 \(batchCompleted)/\(batchTotal)…", "Processing \(batchCompleted)/\(batchTotal)…")
    }

    private var deleteSelectionMessage: String {
        var lines = [
            t("所选的 \(pendingDeleteItems.count) 个任务及其会话记录将被永久删除，此操作无法撤销。",
              "The \(pendingDeleteItems.count) selected tasks and their conversation history will be deleted permanently. This cannot be undone.")
        ]
        let running = pendingDeleteItems.filter { workspace.isTaskRunning($0.id) }.count
        if running > 0 {
            lines.append(t("其中 \(running) 个任务正在运行，受现有删除保护限制将不会被删除。",
                           "\(running) of these tasks are now running and are protected from deletion."))
        }
        return lines.joined(separator: "\n")
    }

    private func batchReceipt(_ summary: TaskBulkSummary) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: summary.retainedIDs.isEmpty ? "info.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(summary.retainedIDs.isEmpty ? Color.secondary : Color.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.batchSummaryText(summary, isChinese: isChinese))
                    .font(.caption)
                ForEach(summary.unresolvedItems.prefix(5)) { result in
                    Text("\(result.item.title) · \(result.outcome.issueText ?? "")")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
                if summary.unresolvedItems.count > 5 {
                    Text(t("另有 \(summary.unresolvedItems.count - 5) 项未列出。",
                           "And \(summary.unresolvedItems.count - 5) more."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if summary.wasCancelled {
                    Text(t("已停止批量操作，未处理的任务保持选中。",
                           "Batch stopped. Unprocessed tasks stay selected."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if !summary.retainedIDs.isEmpty {
                    Text(t("未完成的任务保持选中，可直接重试。",
                           "Unresolved tasks stay selected so you can retry."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 4)
            Button(t("关闭", "Dismiss")) { self.batchSummary = nil }
                .accessibilityIdentifier("workspace.task.batchReceipt.dismiss")
        }
        .accessibilityIdentifier("workspace.task.batchReceipt")
    }

    @ViewBuilder private var taskFilters: some View {
        Picker(t("任务列表", "Task List"), selection: $workspace.taskCenterShowsArchived) {
            Text(t("当前任务", "Current")).tag(false)
            Text(t("已归档", "Archived")).tag(true)
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize()
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(t("搜索任务或消息", "Search tasks or messages"), text: $workspace.taskCenterQuery)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .accessibilityIdentifier("workspace.task.search")
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(.fill.quaternary, in: .rect(cornerRadius: 6))
    }

    @ViewBuilder private var deviceAttentionMenu: some View {
        let byID = workspace.deviceAttention
        let records = tasks.filter { byID[$0.id] != nil }
        let peers = workspace.deviceHistorySync?.peers ?? []
        let labels = MacAttentionMenuNames.labels(records.compactMap { record in
            guard let item = byID[record.id] else { return nil }
            let name = peers.first(where: { $0.id == item.peer })?.name ?? ""
            return (record.id, attentionLabel(item, title: title(for: record)), name)
        })
        if !records.isEmpty {
            Menu {
                ForEach(records) { record in
                    if let item = byID[record.id] {
                        Button {
                            guard workspace.deviceAttention[record.id] == item else { return }
                            openingAttention = AttentionTap(item: item)
                        } label: {
                            Text(verbatim: labels[record.id] ?? title(for: record))
                        }
                        .accessibilityIdentifier("workspace.deviceAttention.\(item.id)")
                    }
                }
            } label: {
                Label(t("设备任务待处理 · \(records.count)", "Device tasks needing attention · \(records.count)"),
                      systemImage: "exclamationmark.bubble")
                    .lineLimit(1)
            }
            .fixedSize(horizontal: false, vertical: true)
            .disabled(workspace.isTerminating || workspace.isAcceptingPlan)
            .accessibilityIdentifier("workspace.deviceAttention")
            .task(id: openingAttention) {
                guard let tap = openingAttention else { return }
                let item = tap.item
                let valid = await workspace.canOpenAttention(item)
                guard !Task.isCancelled, openingAttention == tap, !selectingTasks,
                      !workspace.taskCenterShowsArchived else { return }
                if valid, workspace.deviceAttention[item.id] == item, projectMembers?.contains(item.id) != false {
                    openingAttention = nil
                    onOpen(item.id)
                } else {
                    await workspace.refreshDeviceAttention()
                    if openingAttention == tap { openingAttention = nil }
                }
            }
            .onDisappear { openingAttention = nil }
        }
    }

    private func attentionLabel(_ item: HostAgentWorkspace.DeviceAttention, title: String) -> String {
        let reason = switch item.reason {
        case .approval: t("等待审批", "Awaiting approval")
        case .question: t("等待回答", "Waiting for your answer")
        case .failed: statusText(for: "failed")
        case .interrupted: statusText(for: "interrupted")
        case .blocked: statusText(for: "blocked")
        case .budget: statusText(for: "budgetLimited")
        case .truncated: statusText(for: "truncated")
        }
        return "\(reason) · \(item.project.name) · \(title)"
    }

    @ViewBuilder private var content: some View {
        if tasks.isEmpty && workspace.taskCenterShowsArchived {
            ContentUnavailableView(t("暂无已归档任务", "No Archived Tasks"), systemImage: "archivebox")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if tasks.isEmpty {
            ContentUnavailableView {
                Label(t("暂无任务", "No Tasks Yet"), systemImage: "checklist")
            } description: {
                Text(t("新建一个任务，开始与 Floe 协作。", "Create a task to start working with Floe."))
            } actions: {
                Button(t("新建任务", "New Task"), action: onNew)
                    .buttonStyle(.borderedProminent)
                    .disabled(workspace.isTerminating)
                    .accessibilityIdentifier("workspace.task.empty.new")
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if visible.isEmpty {
            ContentUnavailableView(t("没有匹配的任务", "No Matching Tasks"),
                                   systemImage: "magnifyingglass")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            let prefixes = workspace.taskSwitchPrefixes(archived: workspace.taskCenterShowsArchived,
                noProject: t("无项目", "No Project"))
            List {
                ForEach(visible) { record in
                    row(for: record, prefix: prefixes[record.id] ?? "")
                }
            }
            .listStyle(.inset)
        }
    }

    private var tasks: [ConversationRecord] {
        let records = workspace.conversations.filter { record in
            if !workspace.taskCenterShowsArchived { return record.isVisibleInOrdinaryList }
            return record.purpose == .ordinary && record.visibility == .normal
                && record.editorOwnership == nil && record.archivedAt != nil
        }
        guard let projectMembers else { return records }
        return records.filter { projectMembers.contains($0.id) }
    }

    private var projectMembers: Set<UUID>? {
        projectID.map { workspace.projectTaskMembership?[$0] ?? [] }
    }

    private func refreshContentSearch() {
        workspace.scheduleTaskContentSearch(query: workspace.taskCenterQuery, archived: workspace.taskCenterShowsArchived,
                                            projectID: projectID)
    }

    /// A conversation stays listed when its title, its latest run goal, or a
    /// persisted message body matches the query. Content matches come from
    /// the scoped durable search; title/goal matching stays client-side.
    private var visible: [ConversationRecord] {
        let ordered = ConversationListOrdering.sorted(tasks)
        let trimmed = searchQuery
        guard !trimmed.isEmpty else { return ordered }
        return ordered.filter { record in
            if record.title.localizedStandardContains(trimmed) { return true }
            if workspace.taskContentMatchesByID[record.id] != nil { return true }
            guard let run = workspace.recentTaskRuns[record.id] else { return false }
            return run.goal.localizedStandardContains(trimmed)
        }
    }

    private var searchQuery: String { workspace.taskCenterQuery.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// iPad list parity: a durable message hit shows its projected snippet;
    /// otherwise, when the query matched persisted run content rather than
    /// the title, surface a small window around the first hit so the match
    /// is explainable (the iPad row shows the same kind of snippet).
    private func matchSnippet(for record: ConversationRecord) -> String? {
        let trimmed = searchQuery
        guard !trimmed.isEmpty else { return nil }
        if let match = workspace.taskContentMatchesByID[record.id] { return match.snippet }
        guard !record.title.localizedStandardContains(trimmed),
              let run = workspace.recentTaskRuns[record.id],
              run.goal.localizedStandardContains(trimmed) else { return nil }
        return Self.matchSnippet(goal: run.goal, query: trimmed)
    }

    /// Pure snippet helper: a bounded window around the first
    /// case/diacritic-insensitive occurrence, honest ellipses when clipped.
    static func matchSnippet(goal: String, query: String, limit: Int = 120) -> String? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let range = goal.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive])
        else { return nil }
        guard goal.utf8.count > limit else { return goal }
        let lower = goal.index(range.lowerBound, offsetBy: -(limit / 3),
                               limitedBy: goal.startIndex) ?? goal.startIndex
        let upper = goal.index(range.upperBound, offsetBy: limit / 2,
                               limitedBy: goal.endIndex) ?? goal.endIndex
        return (lower > goal.startIndex ? "…" : "")
            + goal[lower..<upper]
            + (upper < goal.endIndex ? "…" : "")
    }

    private func row(for record: ConversationRecord, prefix: String) -> some View {
        let run = workspace.recentTaskRuns[record.id]
        let snippet = matchSnippet(for: record)
        // A persisted nonterminal row is the LAST RECORDED state, not proof of
        // live ownership: only the workspace's actual current send spins.
        let sendingHere = workspace.isTaskRunning(record.id)
        return HStack {
            Button {
                if selectingTasks {
                    selection = TaskBulkSelectionRules.toggled(selection, id: record.id)
                    return
                }
                guard !workspace.taskCenterShowsArchived else { return }
                openingAttention = nil
                // A verified durable content hit opens at its exact message;
                // anything else opens the conversation as before.
                if let match = workspace.taskContentMatchesByID[record.id],
                   let messageID = match.messageID,
                   let onOpenMatch {
                    onOpenMatch(match.conversationID, messageID)
                } else {
                    onOpen(record.id)
                }
            } label: {
                HStack(alignment: .center, spacing: 10) {
                    if selectingTasks {
                        TaskHistoryPresentation.SelectionMark(isSelected: selection.contains(record.id))
                    } else if workspace.hasPendingApproval(in: record.id) {
                        Image(systemName: "hand.raised.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    } else if workspace.isWaitingForAnswer(in: record.id) {
                        Image(systemName: "questionmark.bubble.fill").foregroundStyle(.orange).accessibilityHidden(true)
                    } else if sendingHere {
                        ProgressView().controlSize(.mini)
                            .accessibilityHidden(true)
                    } else {
                        Circle()
                        .fill(run.map { statusColor(for: displayedState($0)) } ?? Color.clear)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                    }
                    // Same shared history anatomy as the iPad run-history row;
                    // the status line stays the Mac state caption with its own
                    // colors, and the pin stays a Mac-only title accessory.
                    TaskHistoryPresentation.HistoryRow(
                        title: prefix + title(for: record),
                        subtitle: snippet,
                        subtitleLineLimit: 2,
                        subtitleAccessibilityIdentifier: "workspace.task.snippet",
                        titleFont: .body,
                        statusFont: .caption,
                        titleAccessory: {
                            if record.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .accessibilityHidden(true)
                            }
                        },
                        statusLine: {
                            caption(run: run, taskID: record.id, sendingHere: sendingHere)
                                .lineLimit(1)
                        }
                    )
                    Spacer(minLength: 8)
                    Text(timeText(rowDate(record: record, run: run)))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
                .contentShape(Rectangle())
                .padding(.vertical, 2)
                .frame(minHeight: FloeTheme.minimumTarget)
            }
            .buttonStyle(.plain)
            .disabled(selectingTasks ? (!canChangeSelection || sendingHere) : workspace.taskCenterShowsArchived)
            .accessibilityAddTraits(selection.contains(record.id) ? .isSelected : [])
            .accessibilityIdentifier("workspace.task.open.\(record.id.uuidString)")
            #if FLOE_MAC_HOST_SMOKE
            .background(MacWorkbenchButtonFrameReader {
                Self.smokeResultFrames[record.id] = $0
            })
            #endif
            if workspace.taskCenterShowsArchived && !selectingTasks {
                Button(t("恢复", "Restore")) { onArchive(record.id, false) }
                    .disabled(sendingHere || workspace.isTerminating || workspace.isAcceptingPlan)
            }
        }
        .contextMenu {
            if sendingHere {
                Button("host.chat.stop", systemImage: "stop.circle") { workspace.stopTask(record.id) }
            }
            if !workspace.taskCenterShowsArchived {
                Button(LocalizedStringKey(record.isPinned ? "mac.workspace.unpin" : "mac.workspace.pin"),
                       systemImage: record.isPinned ? "pin.slash" : "pin") {
                    Task { await setPinned(!record.isPinned, for: record.id) }
                }
                .disabled(sendingHere || workspace.isTerminating || workspace.isAcceptingPlan)
                Button("mac.workspace.rename", systemImage: "pencil") {
                    renameTarget = record
                    renameDraft = record.title
                    renameError = nil
                }
                .disabled(sendingHere || workspace.isTerminating || workspace.isAcceptingPlan)
                Button("mac.workspace.moveTask", systemImage: "folder") { onMove(record) }
                    .disabled(sendingHere || workspace.isTerminating || workspace.isAcceptingPlan)
                Button(t("归档", "Archive"), systemImage: "archivebox") { onArchive(record.id, true) }
                    .disabled(sendingHere || workspace.isTerminating || workspace.isAcceptingPlan)
            } else {
                Button(t("恢复", "Restore"), systemImage: "arrow.uturn.backward") { onArchive(record.id, false) }
                    .disabled(sendingHere || workspace.isTerminating || workspace.isAcceptingPlan)
            }
            Button(t("删除任务…", "Delete Task…"), systemImage: "trash", role: .destructive) { onDelete(record) }
                .disabled(sendingHere || workspace.isTerminating || workspace.isAcceptingPlan)
        }
        .listRowBackground(workspace.selectedID == record.id
                           ? Color.accentColor.opacity(0.12) : Color.clear)
        .accessibilityIdentifier("workspace.task.row.\(record.id.uuidString)")
    }

    private func applySelection() async {
        guard selectingTasks, canChangeSelection else { return }
        let ids = selection.intersection(selectableTaskIDs)
        let items = visible.filter { ids.contains($0.id) }.map { TaskBulkItem(id: $0.id, title: title(for: $0)) }
        await runBatch(workspace.taskCenterShowsArchived ? .restore : .archive, items: items)
    }

    private func requestDeleteSelection() {
        guard selectingTasks, canChangeSelection else { return }
        let ids = selection.intersection(selectableTaskIDs)
        let items = visible.filter { ids.contains($0.id) }.map { TaskBulkItem(id: $0.id, title: title(for: $0)) }
        guard !items.isEmpty else { return }
        actionError = nil
        batchSummary = nil
        pendingDeleteItems = items
        confirmsDeleteSelection = true
    }

    private func stopBatch() {
        guard applyingSelection, !batchStopRequested else { return }
        batchStopRequested = true
        batchCancellation?.cancel()
    }

    /// Runs one frozen batch through the shared iPad serial runner over the
    /// existing single-target metadata command. Cancellation stops BETWEEN
    /// items only: an in-flight single-task change is never cut halfway.
    private func runBatch(_ operation: TaskBulkOperation, items: [TaskBulkItem]) async {
        guard selectingTasks, canChangeSelection, !items.isEmpty else { return }
        applyingSelection = true
        actionError = nil
        batchSummary = nil
        batchStopRequested = false
        batchCompleted = 0
        batchTotal = items.count
        let token = TaskBulkCancellationToken()
        batchCancellation = token
        defer {
            applyingSelection = false
            batchCancellation = nil
            batchStopRequested = false
        }
        let summary = await TaskBulkRunner().run(operation: operation, items: items, cancellation: token) { item in
            await runBulkItem(item, operation: operation)
        }
        switch operation {
        case .archive:
            for result in summary.results where result.outcome == .archived {
                didArchiveTask(result.item.id)
            }
        case .restore:
            break
        case .delete:
            for result in summary.results where result.outcome == .deleted {
                await onDeletedTask?(result.item.id)
            }
        }
        await workspace.loadTaskRuns()
        selection.subtract(summary.removedIDs)
        if summary.wasCancelled || !summary.retainedIDs.isEmpty {
            if selectingTasks {
                batchSummary = summary
            } else {
                actionError = Self.batchSummaryText(summary, isChinese: isChinese)
            }
        } else {
            selectingTasks = false
            selection.removeAll()
        }
    }

    @MainActor
    private func runBulkItem(_ item: TaskBulkItem, operation: TaskBulkOperation) async -> TaskBulkItemOutcome {
        let outcome = await evaluateBulkItem(item, operation: operation)
        batchCompleted += 1
        return outcome
    }

    /// Re-checks live guards right before each item and delegates to the
    /// exact single-target command (`changeConversationMetadata`), which
    /// independently enforces running/busy/terminal/ordinary-task rules.
    private func evaluateBulkItem(_ item: TaskBulkItem, operation: TaskBulkOperation) async -> TaskBulkItemOutcome {
        let isChinese = self.isChinese
        guard workspace.isReady, !workspace.isTerminating, !workspace.isAcceptingPlan else {
            return .failed(Self.bulkUnavailableText(isChinese: isChinese))
        }
        let record = workspace.conversations.first(where: { $0.id == item.id })
        let ordinary = record.map {
            $0.purpose == .ordinary && $0.visibility == .normal && $0.editorOwnership == nil
        } ?? false
        if let resolved = Self.bulkPreflight(
            operation: operation,
            isRunning: workspace.isTaskRunning(item.id),
            isArchived: record.map { $0.archivedAt != nil },
            isOrdinary: ordinary,
            isChinese: isChinese
        ) {
            return resolved
        }
        let change: FloeMacSelfRuntime.ConversationMetadataChange
        switch operation {
        case .archive: change = .archive(true)
        case .restore: change = .archive(false)
        case .delete: change = .delete
        }
        if await workspace.changeConversationMetadata(id: item.id, change: change) {
            switch operation {
            case .archive: return .archived
            case .restore: return .restored
            case .delete: return .deleted
            }
        }
        return Self.bulkFailure(operation: operation, isRunning: workspace.isTaskRunning(item.id), isChinese: isChinese)
    }

    // MARK: - Pure bulk rules (shared decision + receipt copy)

    /// Pre-command decision. `isArchived == nil` means the row is no longer
    /// in the published conversation list. A running row is NEVER attempted:
    /// it reports a retryable failure instead of bypassing Mac's existing
    /// refusal to delete or archive live work.
    nonisolated static func bulkPreflight(
        operation: TaskBulkOperation,
        isRunning: Bool,
        isArchived: Bool?,
        isOrdinary: Bool,
        isChinese: Bool
    ) -> TaskBulkItemOutcome? {
        guard let isArchived else { return .skipped(.alreadyGone) }
        guard isOrdinary else { return .skipped(.notManagedHere) }
        switch operation {
        case .archive where isArchived, .restore where !isArchived:
            return .skipped(.alreadyInTargetState)
        default:
            break
        }
        if isRunning { return .failed(runningProtectedText(isChinese: isChinese)) }
        return nil
    }

    /// Truthful outcome after the single-target command returns `false`.
    nonisolated static func bulkFailure(
        operation: TaskBulkOperation,
        isRunning: Bool,
        isChinese: Bool
    ) -> TaskBulkItemOutcome {
        if isRunning { return .failed(runningProtectedText(isChinese: isChinese)) }
        switch operation {
        case .delete:
            return .failed(localized(
                "删除未完成：任务可能正忙、仍有子任务运行或终端未关闭，请重试。",
                "Could not delete: the task may be busy, have running subtasks, or have an open terminal. Try again.",
                isChinese: isChinese))
        case .archive, .restore:
            return .unverified(localized(
                "未能确认任务状态更改，请重试。",
                "Could not confirm the task state change. Try again.",
                isChinese: isChinese))
        }
    }

    nonisolated static func batchSummaryText(_ summary: TaskBulkSummary, isChinese: Bool) -> String {
        var parts: [String] = []
        if summary.archivedCount > 0 {
            parts.append(localized("已归档 \(summary.archivedCount) 项", "\(summary.archivedCount) archived", isChinese: isChinese))
        }
        if summary.restoredCount > 0 {
            parts.append(localized("已恢复 \(summary.restoredCount) 项", "\(summary.restoredCount) restored", isChinese: isChinese))
        }
        if summary.deletedCount > 0 {
            parts.append(localized("已删除 \(summary.deletedCount) 项", "\(summary.deletedCount) deleted", isChinese: isChinese))
        }
        if summary.skippedCount > 0 {
            parts.append(localized("已跳过 \(summary.skippedCount) 项", "\(summary.skippedCount) skipped", isChinese: isChinese))
        }
        if summary.failedCount > 0 {
            parts.append(localized("失败 \(summary.failedCount) 项", "\(summary.failedCount) failed", isChinese: isChinese))
        }
        if summary.unverifiedCount > 0 {
            parts.append(localized("未确认 \(summary.unverifiedCount) 项", "\(summary.unverifiedCount) unverified", isChinese: isChinese))
        }
        if summary.notAttemptedCount > 0 {
            parts.append(localized("未处理 \(summary.notAttemptedCount) 项", "\(summary.notAttemptedCount) not attempted", isChinese: isChinese))
        }
        return parts.joined(separator: " · ")
    }

    private nonisolated static func runningProtectedText(isChinese: Bool) -> String {
        localized("任务正在运行，受删除保护未执行。请先停止任务或稍后重试。",
                  "Task is running and was protected from this action. Stop it first or try again later.",
                  isChinese: isChinese)
    }

    private nonisolated static func bulkUnavailableText(isChinese: Bool) -> String {
        localized("工作区暂不可更改任务，请重试。",
                  "The workspace cannot change tasks right now. Try again.",
                  isChinese: isChinese)
    }

    private nonisolated static func localized(_ chinese: String, _ english: String, isChinese: Bool) -> String {
        isChinese ? chinese : english
    }

    /// Archived rows answer "when was it archived" (iPad archive parity);
    /// current rows keep the run/activity recency date.
    private func rowDate(record: ConversationRecord, run: RunRecord?) -> Date {
        if workspace.taskCenterShowsArchived { return record.archivedAt ?? record.updatedAt }
        return run?.startedAt ?? record.updatedAt
    }

    private func caption(run: RunRecord?, taskID: UUID, sendingHere: Bool) -> Text {
        if sendingHere {
            if workspace.hasPendingApproval(in: taskID) {
                return Text(t("等待审批", "Awaiting approval")).foregroundStyle(Color.orange)
            }
            if workspace.isWaitingForAnswer(in: taskID) {
                return Text(t("等待你回答", "Waiting for your answer")).foregroundStyle(Color.orange)
            }
            var text = Text(t("运行中", "Running")).foregroundStyle(Color.blue)
            if let run, let duration = durationText(startedAt: run.startedAt, endedAt: run.endedAt) {
                text = text + Text(" · ").foregroundStyle(.secondary)
                    + Text(t("用时 ", "Took ") + duration).foregroundStyle(.secondary)
            }
            return text
        }
        guard let run else { return Text(" ").foregroundStyle(.secondary) }
        let state = displayedState(run)
        var text = Text(statusText(for: state)).foregroundStyle(statusColor(for: state))
        if let duration = durationText(startedAt: run.startedAt, endedAt: run.endedAt) {
            text = text + Text(" · ").foregroundStyle(.secondary)
                + Text(t("用时 ", "Took ") + duration).foregroundStyle(.secondary)
        }
        return text
    }

    private func displayedState(_ run: RunRecord) -> String {
        guard run.endedAt == nil,
              !workspace.isTaskRunning(run.conversationID) else { return run.state }
        switch run.state {
        case "idle", "preparing", "running", "streamingModel", "preparingToolCall", "executingTool",
             "verifying", "committingResults", "reconnecting", "compacting", "reviewingApproval",
             "waitingApproval", "waitingTool", "waitingUser", "waitingUserQuestion", "waitingNativeInput",
             "cancelling":
            return "interrupted"
        default:
            return run.state
        }
    }

    private func title(for record: ConversationRecord) -> String {
        record.workbenchDisplayTitle
    }

    // MARK: - Task management actions (durable runtime commands)

    /// Pin/unpin through the same metadata command the sidebar uses; a
    /// failure is surfaced inline instead of failing silently.
    private func setPinned(_ pinned: Bool, for id: UUID) async {
        actionError = nil
        let changed = await workspace.changeConversationMetadata(id: id, change: .pin(pinned))
        if !changed { actionError = String(localized: "mac.workspace.saveFailed") }
    }

    /// The runtime caps titles at 200 UTF-8 bytes; the Save button stays
    /// disabled past that, and the inline message explains why.
    private var renameTooLong: Bool { renameDraft.utf8.count > 200 }

    private func renamePopover(for record: ConversationRecord) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            TextField("mac.workspace.taskName", text: $renameDraft)
                .textFieldStyle(.roundedBorder)
                .frame(minWidth: 280)
                .accessibilityIdentifier("workspace.task.rename.field")
            if renameTooLong {
                Text(t("名称过长（最多 200 字节）。", "The name is too long (200 bytes maximum)."))
                    .font(.caption)
                    .foregroundStyle(.red)
            } else if let renameError {
                Text(renameError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            HStack(spacing: 10) {
                Spacer(minLength: 0)
                Button("host.chat.cancel", role: .cancel) { renameTarget = nil }
                    .accessibilityIdentifier("workspace.task.rename.cancel")
                Button("host.chat.save") { Task { await saveRename(for: record) } }
                    .keyboardShortcut(.defaultAction)
                    .disabled(renameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || renameTooLong)
                    .accessibilityIdentifier("workspace.task.rename.save")
            }
        }
        .padding(14)
        .accessibilityIdentifier("workspace.task.rename.popover")
    }

    private func saveRename(for record: ConversationRecord) async {
        let title = renameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title.utf8.count <= 200 else {
            renameError = t("请输入有效名称。", "Enter a valid name.")
            return
        }
        actionError = nil
        let saved = await workspace.changeConversationMetadata(id: record.id, change: .rename(title))
        renameTarget = nil
        renameError = nil
        if !saved { actionError = String(localized: "mac.workspace.saveFailed") }
    }

    private func clearArchived() async {
        guard !clearingArchive else { return }
        clearingArchive = true
        defer { clearingArchive = false }
        actionError = nil
        var failures = 0
        let confirmed = archiveDeletionIDs
        for id in confirmed {
            guard let record = workspace.conversations.first(where: { $0.id == id }),
                  record.archivedAt != nil, record.purpose == .ordinary, record.visibility == .normal,
                  record.editorOwnership == nil else { continue }
            guard !workspace.isTaskRunning(id),
                  await workspace.changeConversationMetadata(id: id, change: .delete) else {
                failures += 1
                continue
            }
            didDeleteArchived(id)
        }
        if failures > 0 {
            actionError = t("\(failures) 个任务删除失败，请重试。",
                            "\(failures) tasks could not be deleted. Try again.")
        }
    }

    // MARK: - Run state presentation (machine name → concise bilingual label)

    private func statusText(for state: String) -> String {
        switch state {
        case "preparing", "idle": t("准备中", "Preparing")
        case "streamingModel": t("模型回复中", "Streaming")
        case "preparingToolCall": t("准备工具", "Preparing tool")
        case "executingTool": t("执行工具", "Running tool")
        case "verifying": t("校验中", "Verifying")
        case "committingResults": t("保存结果", "Saving results")
        case "reconnecting": t("重连中", "Reconnecting")
        case "compacting": t("压缩上下文", "Compacting")
        case "reviewingApproval": t("审批复核", "Reviewing approval")
        case "waitingApproval": t("等待批准", "Waiting for approval")
        case "waitingTool": t("等待工具", "Waiting for tool")
        case "waitingUser", "waitingUserQuestion": t("等待输入", "Waiting for you")
        case "waitingNativeInput": t("等待输入", "Waiting for input")
        case "cancelling": t("正在停止", "Stopping")
        case "completed": t("已完成", "Completed")
        case "failed": t("失败", "Failed")
        case "recoveryFailed": t("恢复失败", "Recovery failed")
        case "interrupted": t("已中断", "Interrupted")
        case "checkpointed", "paused": t("已暂停", "Paused")
        case "blocked", "noProgress": t("被阻塞", "Blocked")
        case "budgetLimited": t("预算已用完", "Budget reached")
        case "truncated": t("输出截断", "Truncated")
        case "cancelled", "canceled": t("已停止", "Stopped")
        default: t("未知", "Unknown")
        }
    }

    private func statusColor(for state: String) -> Color {
        switch state {
        case "completed": .green
        case "failed", "recoveryFailed", "cancelling": .red
        case "interrupted", "checkpointed", "paused", "blocked", "noProgress",
             "budgetLimited", "truncated", "waitingApproval", "waitingTool",
             "waitingUser", "waitingUserQuestion", "waitingNativeInput", "compacting",
             "reviewingApproval": .orange
        default: .blue
        }
    }

    private func durationText(startedAt: Date, endedAt: Date?) -> String? {
        guard let endedAt else { return nil }
        let total = max(0, Int(endedAt.timeIntervalSince(startedAt).rounded()))
        if total < 60 { return t("\(total) 秒", "\(total)s") }
        let minutes = total / 60
        if minutes < 60 { return t("\(minutes) 分钟", "\(minutes)m") }
        let hours = minutes / 60
        let rest = minutes % 60
        return rest > 0 ? t("\(hours) 小时 \(rest) 分钟", "\(hours)h \(rest)m")
                        : t("\(hours) 小时", "\(hours)h")
    }

    private func timeText(_ date: Date) -> String {
        relativeFormatter.locale = locale
        return relativeFormatter.localizedString(for: date, relativeTo: Date())
    }

    private var isChinese: Bool { locale.language.languageCode?.identifier == "zh" }

    private func t(_ chinese: String, _ english: String) -> String {
        Self.localized(chinese, english, isChinese: isChinese)
    }
}
