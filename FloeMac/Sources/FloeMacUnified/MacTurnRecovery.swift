// SPDX-License-Identifier: MPL-2.0
import Foundation
import SwiftUI
import FloeModels
import FloePersistence

private typealias Copy = MacRecoveryText

struct MacTurnRecoveryButton: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let owner: WorkspaceRecord
    let conversation: UUID
    @State private var presented = false

    var body: some View {
        Button(Copy.t("查看与撤销", "Review & undo"), systemImage: "arrow.uturn.backward") {
            presented = true
        }
        .accessibilityIdentifier("task.changes.recovery")
        .disabled(workspace.isSending || workspace.isLoadingHistory)
        .sheet(isPresented: $presented) {
            MacTurnRecoveryPanel(workspace: workspace, owner: owner, conversation: conversation)
        }
    }
}

private struct MacTurnRecoveryPanel: View {
    @ObservedObject var workspace: HostAgentWorkspace
    let owner: WorkspaceRecord
    let conversation: UUID
    @Environment(\.dismiss) var dismiss
    @State private var selectedRun: UUID?
    @State private var plan: MacUndoPlan?
    @State private var checked: Set<UUID> = []
    @State private var busy = false
    @State private var failure: String?
    @State private var results: [MacUndoItemOutcome] = []
    @State private var confirm: MacUndoPlanItem?
    @State private var preview = ""
    @State private var untracked: [String] = []

    private var current: Bool {
        workspace.selectedID == conversation && workspace.selectedConversationWorkspace == owner
            && !workspace.isSending && !workspace.isTerminating && !workspace.isLoadingHistory
    }

    private func store() throws -> MacProjectRecoveryStore {
        guard current else { throw MacRecoveryError.workspaceRebound }
        let url = try owner.kind == .project ? MacAgentWorkspaceTools.resolveProjectRoot(owner)
            : MacAgentWorkspaceTools.resolvePrivateTaskRoot(owner, base: workspace.personalTaskLeaseBase)
        return try MacTaskWriteHistory.open(root: url, id: owner.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(Copy.t("撤销文件改动", "Undo file changes")).font(.headline)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(Copy.t("完成", "Done")) { dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
            }
            Picker(Copy.t("任务轮次", "Turn"), selection: $selectedRun) {
                ForEach(workspace.transcriptRuns) { run in
                    Text(run.startedAt.formatted() + " · " + String(run.goal.prefix(46))).tag(Optional(run.id))
                }
            }.disabled(busy)
            Text(Copy.t("仅撤销有原件记录的工作区写入。终端和外部软件的未记录改动无法直接撤销。冲突文件会保留，等待单独确认。",
                        "Only recorded workspace writes can be undone. Unrecorded shell and external edits cannot be reversed. Conflicts stay untouched until reviewed."))
                .font(.callout).foregroundStyle(.secondary)
            if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
            List {
                if let plan {
                    ForEach(plan.items) { item in itemRow(item) }
                    if plan.items.isEmpty { Text(Copy.t("本轮没有可撤销的记录", "No reversible records in this turn")) }
                }
                ForEach(untracked, id: \.self) { path in
                    Label(path + Copy.t(" · 未记录原件", " · No original recorded"), systemImage: "minus.circle")
                        .foregroundStyle(.secondary)
                }
                if !results.isEmpty {
                    Section(Copy.t("上次操作结果", "Last operation")) {
                        ForEach(results) { Text($0.summaryLine) }
                    }
                }
            }.disabled(busy || !current)
            HStack {
                Button(Copy.t("重新核对", "Recheck")) { load() }
                Spacer()
                Button(Copy.t("撤销所选", "Undo selection")) { execute(checked) }.disabled(checked.isEmpty)
                Button(Copy.t("撤销整轮", "Undo turn")) {
                    execute(Set(plan?.items.map(\.id) ?? []))
                }.disabled(plan?.items.isEmpty != false)
            }.disabled(busy || !current)
        }
        .frame(width: 665, height: 475).padding(18).interactiveDismissDisabled(busy)
        .onAppear { selectedRun = workspace.transcriptRuns.first?.id }
        .onChange(of: selectedRun) { _, _ in results = []; load() }
        .sheet(item: $confirm) { item in
            VStack(alignment: .leading, spacing: 12) {
                Text(item.path).font(.headline)
                Text(item.target.exists ? Copy.t("当前内容 → 撤销后的内容", "Current → after undo")
                     : Copy.t("将移除此轮新建的项目", "This item was created in this turn and will be removed"))
                ScrollView([.vertical, .horizontal]) {
                    Text(verbatim: preview).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                }
                HStack {
                    Spacer()
                    Button(Copy.t("保留当前文件", "Keep current")) { confirm = nil }.keyboardShortcut(.cancelAction)
                    Button(Copy.t("确认撤销此文件", "Undo this file"), role: .destructive) {
                        confirm = nil
                        if let plan { submit(plan, items: [item], confirmations: [item.id]) }
                    }.disabled(!current)
                }
            }.frame(width: 570, height: 368).padding()
        }
    }

    private func itemRow(_ item: MacUndoPlanItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Toggle(item.path, isOn: Binding(get: { checked.contains(item.id) }, set: {
                    if $0 { checked.insert(item.id) } else { checked.remove(item.id) }
                })).toggleStyle(.checkbox).disabled(item.assessment != .ready)
                Spacer()
                if case .blocked = item.assessment {} else {
                    if item.recordIDs.count > 1 {
                        Button(Copy.t("最后一次", "Last edit")) { review(item, last: true) }
                    }
                    Button(Copy.t("查看差异", "Review")) { review(item, last: false) }
                }
            }
            switch item.assessment {
            case .blocked(let error): Text(error.localizedDescription).foregroundStyle(.secondary)
            case .conflict: Text(Copy.t("内容已改变，请单独确认", "Changed since the task. Review separately.")).foregroundStyle(.orange)
            case .alreadyRestored: Text(Copy.t("内容已恢复", "Already restored")).foregroundStyle(.secondary)
            case .ready: EmptyView()
            }
        }.buttonStyle(.bordered).padding(.vertical, 3)
    }

    private func load() {
        guard let run = selectedRun, !busy else { return }
        busy = true
        plan = nil
        failure = nil
        checked = []
        untracked = []
        let visible = FloeTaskActivityProjection.changes(runs: workspace.transcriptRuns.filter { $0.id == run },
                                                         events: workspace.transcriptEventsByRun)
        Task { @MainActor in
            defer { busy = false }
            do {
                let ledger = try store()
                let fresh = try await Task.detached(priority: .userInitiated) { [conversation] in
                    try ledger.makeUndoPlan(.turn(runID: run, conversationID: conversation))
                }.value
                guard current, selectedRun == run else { return }
                plan = fresh
                let known = Set(fresh.items.map(\.path) + results.map(\.path))
                untracked = Array(Set(visible.map(\.path)).subtracting(known)).sorted()
            } catch { failure = error.localizedDescription }
        }
    }

    private func review(_ selected: MacUndoPlanItem, last: Bool) {
        guard !busy, let record = selected.recordIDs.last else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let ledger = try store()
                let (item, text) = try await Task.detached(priority: .userInitiated) {
                    let item: MacUndoPlanItem
                    if last {
                        guard let one = try ledger.makeUndoPlan(.record(record)).items.first else {
                            throw MacRecoveryError.notFound(selected.path)
                        }
                        item = one
                    } else { item = selected }
                    if case .blocked(let error) = item.assessment { throw error }
                    func text(_ state: MacRecoveryFileState) throws -> String? {
                        guard state.exists else { return "" }
                        guard state.isText, let blob = state.blobID else { return nil }
                        return String(data: try ledger.loadBlob(blob), encoding: .utf8)
                    }
                    let before: String?
                    if case .conflict(let conflict) = item.assessment { before = conflict.currentText }
                    else { before = try text(item.expectedCurrent) }
                    let diff: String?
                    if let before, let after = try text(item.target) {
                        diff = MacRecoveryTextDiff.unifiedDiff(before: before, after: after, path: item.path)
                    } else { diff = nil }
                    return (item, diff ?? Copy.t("无法预览文本差异", "Text diff unavailable"))
                }.value
                guard current else { return }
                preview = text
                confirm = item
            } catch { failure = error.localizedDescription }
        }
    }

    private func execute(_ ids: Set<UUID>) {
        guard let plan else { return }
        submit(plan, items: plan.items.filter { ids.contains($0.id) }, confirmations: [])
    }

    private func submit(_ plan: MacUndoPlan, items: [MacUndoPlanItem], confirmations: Set<UUID>) {
        guard current, !busy, !items.isEmpty else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                let ledger = try store()
                let result = try await Task.detached(priority: .userInitiated) {
                    var subset = plan
                    subset.items = items
                    return try ledger.executeUndoPlan(subset, confirmedConflictIDs: confirmations)
                }.value
                results = result.outcomes
                busy = false
                load()
                NotificationCenter.default.post(name: MacProjectRecoveryStore.didChangeNotification, object: nil)
            } catch { busy = false; failure = error.localizedDescription }
        }
    }
}
