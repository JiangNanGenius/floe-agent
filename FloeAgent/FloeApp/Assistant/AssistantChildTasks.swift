// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeAssistantKit
import FloeCore
import FloeModels
import FloePersistence

/// Separate, project-scoped conversations owned by a single assistant thread.
/// The ledger remembers their identities. The normal run store remains authoritative.
@MainActor
final class AssistantChildTasks {
    enum Action: String, CaseIterable {
        case task_start, task_status, task_pause, task_resume, task_adjust
    }

    /// One launched child. `id` doubles as the external handle (UUID string).
    struct Child: Codable, Hashable, Identifiable {
        let id: UUID
        let parentID: UUID
        let conversationID: UUID
        let runID: UUID
        let workspaceID: UUID
        let title: String
        let createdAt: Date
        var parentPaused: Bool
    }

    struct Activity: Identifiable, Equatable {
        let id: UUID
        let conversationID: UUID
        let title: String
        let state: String
        let running: Bool
    }

    private(set) var activities: [Activity] = []

    var taskSummary: [String] {
        activities.prefix(24).map { "child \($0.id) \($0.state) \($0.title)" }
    }

    private struct Ledger: Codable {
        var formatVersion: Int
        var children: [Child]
        /// Start-dedup map: requestID (parent run ID) -> child handle.
        var starts: [String: String]
    }

    private static let currentFormatVersion = 1
    private static let maximumActiveChildren = 16
    private static let maximumRetainedChildren = 128
    private static let resultExcerptLimit = 500
    private static let registryDirectory = "FloeAgent/Assistant"
    private static let registryFileName = "child-tasks.json"
    private static let updateKeyPrefix = "assistant.child."

    private weak var environment: AppEnvironment?
    private let parentID: UUID
    private var children: [String: Child] = [:]
    private var starts: [String: String] = [:]
    private var loaded = false
    private var starting = Set<UUID>()
    /// Last-emitted pump stamp per key (diff state for `updates()`).
    private var stamps: [String: String] = [:]

    private var registryURL: URL {
        URL.applicationSupportDirectory
            .appending(path: Self.registryDirectory, directoryHint: .isDirectory)
            .appending(path: Self.registryFileName)
    }

    init(environment: AppEnvironment, parentID: UUID) {
        self.environment = environment
        self.parentID = parentID
    }

    private var available: Bool {
        UserDefaults.standard.bool(forKey: ProactiveAssistantCenter.enabledKey)
            && environment?.isEphemeral == false
    }

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    // MARK: - Ledger persistence

    private func ensureLoaded() {
        guard !loaded else { return }
        loaded = true
        guard let data = try? Data(contentsOf: registryURL) else { return }
        guard let ledger = try? JSONDecoder().decode(Ledger.self, from: data),
              ledger.formatVersion == Self.currentFormatVersion else { return }
        var restored: [String: Child] = [:]
        for child in ledger.children where child.parentID == parentID { restored[child.id.uuidString] = child }
        children = restored
        starts = ledger.starts
    }

    private func save() throws {
        let ledger = Ledger(
            formatVersion: Self.currentFormatVersion,
            children: children.values.sorted { $0.createdAt < $1.createdAt },
            starts: starts
        )
        let url = registryURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(ledger).write(to: url, options: .atomic)
    }

    /// Drops ledger entries whose conversation was deleted, so restored state
    /// can never resurrect or address removed user data.
    private func reconcile() async {
        ensureLoaded()
        guard let store = environment?.conversationStore else { return }
        var changed = false
        for (handle, child) in children {
            let existing: ConversationRecord?
            do { existing = try await store.conversation(id: child.conversationID) }
            catch { continue } // A suspended database is not a deleted task.
            guard let record = existing,
                  record.archivedAt == nil else {
                children.removeValue(forKey: handle)
                for (request, mapped) in starts where mapped == handle { starts.removeValue(forKey: request) }
                changed = true
                continue
            }
        }
        if changed { try? save() }
    }

    // MARK: - Child resolution

    /// Validates that `handle` names one of THIS parent's children. Model
    /// text can only ever supply handles we minted, and ownership is checked
    /// against the exact parent identity passed at init.
    private func ownedChild(_ handle: String?) throws -> Child {
        ensureLoaded()
        guard let handle, let child = children[handle], child.parentID == parentID else {
            throw FloeError.unauthorized
        }
        return child
    }

    private func authorizeProject(_ id: UUID) throws -> WorkspaceRecord {
        guard let center = environment?.workspaceCenter,
              let record = center.workspaces.first(where: {
                  $0.id == id && $0.kind == .project && $0.activeTarget == .local
              }) else {
            throw AssistantError.sourceUnavailable
        }
        return record
    }

    private func latestRun(_ child: Child) async throws -> RunRecord {
        guard let environment else { throw AssistantError.sourceUnavailable }
        guard let run = try await environment.runStore
            .recentRuns(conversationID: child.conversationID, limit: 1).first else {
            throw AssistantError.sourceUnavailable
        }
        return run
    }

    /// Live state wins over the durable row; both are ownership-checked.
    private func observedState(_ child: Child, run: RunRecord) -> String {
        if let live = environment?.conversationCenter.activeRuns[run.id],
           live.conversationID == child.conversationID {
            return live.state
        }
        return run.state
    }

    // MARK: - chat(action:)

    func chat(
        action: String,
        workspaceID: UUID?,
        id: String?,
        request: String?,
        requestID: UUID
    ) async throws -> String {
        guard available else { throw AssistantError.ruleUnavailable }
        let raw = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let parsed = Action(rawValue: raw) else {
            throw FloeError.validationFailed(t(
                "不支持的操作 \(raw.isEmpty ? "?" : raw)。可用：task_start、task_status、task_pause、task_resume、task_adjust。",
                "Unsupported action \(raw.isEmpty ? "?" : raw). Available: task_start, task_status, task_pause, task_resume, task_adjust."))
        }
        await reconcile()
        switch parsed {
        case .task_start: return try await startChild(workspaceID: workspaceID, request: request, requestID: requestID)
        case .task_status: return try await statusChild(id: id)
        case .task_pause: return try await pauseChild(id: id)
        case .task_resume: return try await resumeChild(id: id)
        case .task_adjust: return try await adjustChild(id: id, request: request)
        }
    }

    // MARK: task_start

    private func startChild(workspaceID: UUID?, request: String?, requestID: UUID) async throws -> String {
        guard let center = environment?.conversationCenter else { throw AssistantError.sourceUnavailable }
        // Retry dedup: one requestID (one parent chat turn) maps to one child.
        if let handle = starts[requestID.uuidString], let existing = children[handle] {
            return t("已存在该请求创建的子任务（未重复创建）：\(existing.title)（\(handle)）。",
                     "The child for this request already exists (nothing new was created): \(existing.title) (\(handle)).")
        }
        guard let workspaceID else {
            throw FloeError.validationFailed(t("创建子任务必须明确指定一个本地项目空间。",
                                               "Starting a child task requires an explicit local project."))
        }
        guard starting.insert(requestID).inserted else {
            throw FloeError.validationFailed(t("正在创建这个任务。", "This task is already starting."))
        }
        defer { starting.remove(requestID) }
        let project = try authorizeProject(workspaceID)
        guard let trimmed = request?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            throw FloeError.validationFailed(t("子任务请求不能为空。", "The child task request must not be empty."))
        }
        guard let (provider, model) = center.generalAuxiliaryProviderAndModel() else {
            throw AssistantError.sourceUnavailable
        }
        var activeCount = 0
        for child in children.values {
            if let run = try? await latestRun(child),
               !RunStateLocalizer.isTerminal(observedState(child, run: run)) {
                activeCount += 1
            }
        }
        guard available else { throw CancellationError() }
        guard activeCount + starting.count <= Self.maximumActiveChildren else {
            throw FloeError.validationFailed(t(
                "同时运行的子任务已达上限（\(Self.maximumActiveChildren)）。请先暂停或等待部分子任务完成。",
                "Too many children are running at once (limit \(Self.maximumActiveChildren)). Pause some or let them finish first."))
        }
        let title = Self.title(from: trimmed)
        let started = try await center.startTask(
            goal: trimmed,
            title: title,
            provider: provider,
            model: model,
            workspaceID: workspaceID,
            attachments: [],
            executionMode: .agent,
            startOrigin: .automaticTool
        )
        let child = Child(
            id: UUID(),
            parentID: parentID,
            conversationID: started.conversationID,
            runID: started.run.runID,
            workspaceID: workspaceID,
            title: title,
            createdAt: Date(),
            parentPaused: false
        )
        // Retention: keep the registry bounded; oldest finished children drop first.
        children[child.id.uuidString] = child
        starts[requestID.uuidString] = child.id.uuidString
        await pruneRetainedChildren()
        do {
            try save()
            guard available else { throw CancellationError() }
        } catch {
            await center.cancel(runID: started.run.runID)
            throw error
        }
        return t("已创建子任务 \(title)（\(child.id.uuidString)）。它作为独立标准任务在项目「\(project.name)」中运行，使用你现有的审批设置，不新增任何权限。",
                 "Created child task \(title) (\(child.id.uuidString)). It runs as an independent standard task in project “\(project.name)” with your existing approval settings and no new permissions.")
    }

    private func pruneRetainedChildren() async {
        guard children.count > Self.maximumRetainedChildren else { return }
        // Retention drops the OLDEST children beyond the cap; the pump and
        // controls already published everything they own for those handles.
        let ordered = children.sorted { $0.value.createdAt < $1.value.createdAt }
        var excess = children.count - Self.maximumRetainedChildren
        for (handle, child) in ordered {
            guard excess > 0 else { break }
            guard !child.parentPaused, let run = try? await latestRun(child),
                  RunStateLocalizer.isTerminal(observedState(child, run: run)) else { continue }
            children.removeValue(forKey: handle)
            for (request, mapped) in starts where mapped == handle { starts.removeValue(forKey: request) }
            excess -= 1
        }
    }

    private static func title(from goal: String) -> String {
        let trimmed = goal.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count <= 40 { return trimmed }
        return String(trimmed.prefix(40)) + "…"
    }

    // MARK: task_status

    private func statusChild(id: String?) async throws -> String {
        if id == nil {
            return taskSummary.isEmpty ? t("暂无独立任务。", "No independent tasks.") : taskSummary.joined(separator: "\n")
        }
        let child = try ownedChild(id)
        guard let environment else { throw AssistantError.sourceUnavailable }
        let run = try await latestRun(child)
        let state = observedState(child, run: run)
        let label = stateLabel(state)
        var detail = "\(child.title)（\(child.id.uuidString)）· \(label)"
        if child.parentPaused {
            detail += " · " + t("已由你暂停", "Paused by you")
        }
        if RunStateLocalizer.isTerminal(state) {
            if let reply = try? await SQLiteRunReplyReader(database: environment.database)
                .latestAssistantText(runID: run.id, conversationID: child.conversationID) {
                detail += " · " + Self.excerpt(reply, limit: Self.resultExcerptLimit)
            }
        } else {
            detail += " · " + t("开始于 %@", "Started at %@").replacingOccurrences(
                of: "%@", with: run.startedAt.formatted(date: .abbreviated, time: .shortened))
        }
        return detail
    }

    // MARK: task_pause

    private func pauseChild(id: String?) async throws -> String {
        let child = try ownedChild(id)
        guard let center = environment?.conversationCenter else { throw AssistantError.sourceUnavailable }
        let run = try await latestRun(child)
        guard !RunStateLocalizer.isTerminal(observedState(child, run: run)),
              center.activeRuns[run.id]?.conversationID == child.conversationID else {
            return t("这个任务已停止。", "This task has already stopped.")
        }
        await center.cancel(runID: run.id)
        var updated = child
        updated.parentPaused = true
        children[child.id.uuidString] = updated
        try save()
        return t("已暂停子任务 \(child.title)（\(child.id.uuidString)）。正在运行的步骤已停止，可用 task_resume 继续。",
                 "Paused child task \(child.title) (\(child.id.uuidString)). Running steps were stopped; use task_resume to continue.")
    }

    // MARK: task_resume

    private func resumeChild(id: String?) async throws -> String {
        let child = try ownedChild(id)
        guard let center = environment?.conversationCenter else { throw AssistantError.sourceUnavailable }
        guard child.parentPaused else {
            return t("子任务 \(child.title)（\(child.id.uuidString)）未处于暂停状态。",
                     "Child task \(child.title) (\(child.id.uuidString)) is not paused.")
        }
        let run = try await latestRun(child)
        guard ["failed", "interrupted", "checkpointed", "cancelled"].contains(run.state) else {
            throw FloeError.validationFailed(t("该子任务没有可恢复的已停止轮次。", "This child has no stopped round to resume."))
        }
        _ = try await center.retry(
            runID: run.id,
            startOrigin: .automaticTool,
            conversationID: child.conversationID,
            selectedModelID: nil
        )
        var updated = child
        updated.parentPaused = false
        children[child.id.uuidString] = updated
        try save()
        return t("已恢复子任务 \(child.title)（\(child.id.uuidString)），沿用原来的任务与上下文。",
                 "Resumed child task \(child.title) (\(child.id.uuidString)), keeping its original task and context.")
    }

    // MARK: task_adjust

    private func adjustChild(id: String?, request: String?) async throws -> String {
        let child = try ownedChild(id)
        guard let center = environment?.conversationCenter else { throw AssistantError.sourceUnavailable }
        guard let text = request?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            throw FloeError.validationFailed(t("调整说明不能为空。", "The adjustment request must not be empty."))
        }
        let run = try await latestRun(child)
        if !RunStateLocalizer.isTerminal(observedState(child, run: run)), center.activeRuns[run.id] != nil {
            // Steer the live round so the adjustment joins the current context.
            try await center.submitRunningInput(
                content: text,
                in: child.conversationID,
                expectedRunID: run.id,
                mode: .steer,
                selectedModelID: run.modelID,
                workspaceID: child.workspaceID,
                executionMode: .agent,
                attachments: []
            )
        } else {
            // No live round: deliver as the next message with the original
            // provider/model, falling back to the assistant's model.
            let pair = run.modelID.flatMap { center.providerAndModel(modelID: $0) }
                ?? center.generalAuxiliaryProviderAndModel()
            guard let (provider, model) = pair else { throw AssistantError.sourceUnavailable }
            try await center.send(
                goal: text,
                in: child.conversationID,
                provider: provider,
                model: model,
                workspaceID: child.workspaceID
            )
        }
        return t("已把调整要求交给子任务 \(child.title)（\(child.id.uuidString)）。",
                 "Sent the adjustment to child task \(child.title) (\(child.id.uuidString)).")
    }

    // MARK: - updates()

    /// Changed-since-last-call entries for the coordinator's deduplicated
    /// event pump. Keys are stable per child and aspect; values are bounded,
    /// secret-redacted, bilingual and never carry file contents.
    func updates() async -> [(key: String, text: String)] {
        guard available else { return [] }
        await reconcile()
        var out: [(key: String, text: String)] = []
        var rows: [Activity] = []
        for child in children.values.sorted(by: { $0.createdAt < $1.createdAt }) {
            guard let run = try? await latestRun(child) else { continue }
            let handle = child.id.uuidString
            let state = observedState(child, run: run)
            let base = Self.updateKeyPrefix + handle

            let terminal = RunStateLocalizer.isTerminal(state)
            let label = child.parentPaused ? t("已暂停", "Paused") : stateLabel(state)
            rows.append(Activity(id: child.id, conversationID: child.conversationID,
                                 title: Self.excerpt(child.title, limit: 60), state: label,
                                 running: !terminal && !child.parentPaused))
            // Keep transient tool progress in Activity. Only decisions and outcomes interrupt chat.
            if terminal {
                await emitResult(&out, child: child, run: run, key: base + ".result")
                resolveDecision(&out, child: child, key: base + ".decision." + run.id.uuidString)
            } else {
                emitDecision(&out, child: child, state: state, key: base + ".decision." + run.id.uuidString)
            }
        }
        activities = Array(rows.reversed())
        return out
    }

    private func emit(_ out: inout [(key: String, text: String)], key: String, stamp: String, text: String) {
        if stamps[key] == stamp { return }
        stamps[key] = stamp
        out.append((key + "." + AssistantWork.hash(stamp), text))
    }

    private func emitDecision(_ out: inout [(key: String, text: String)], child: Child, state: String, key: String) {
        let waiting: String?
        switch state {
        case "waitingApproval": waiting = t("等待你批准一个操作。", "Waiting for you to approve an action.")
        case "waitingUserQuestion", "waitingUser": waiting = t("等待你回答一个问题。", "Waiting for you to answer a question.")
        default: waiting = nil
        }
        if let waiting {
            emit(&out, key: key, stamp: state, text: "\(child.title) · \(waiting)")
        } else {
            resolveDecision(&out, child: child, key: key)
        }
    }

    /// One-shot resolution notice: if a decision was previously published for
    /// this key and the run moved on, tell the pump exactly once.
    private func resolveDecision(_ out: inout [(key: String, text: String)], child: Child, key: String) {
        guard let stamp = stamps.removeValue(forKey: key) else { return }
        out.append((key + ".resolved." + AssistantWork.hash(stamp), "\(child.title) · " + t("该待办决定已处理。", "That pending decision was handled.")))
    }

    private func emitResult(_ out: inout [(key: String, text: String)], child: Child, run: RunRecord, key: String) async {
        guard let environment else { return }
        let stamp = "\(run.id.uuidString)|\(run.state)|\(run.endedAt?.timeIntervalSince1970 ?? 0)"
        guard stamps[key] != stamp else { return }
        let reply = try? await SQLiteRunReplyReader(database: environment.database)
            .latestAssistantText(runID: run.id, conversationID: child.conversationID)
        let manifests = try? await SQLiteRunOutputReader(database: environment.database)
            .manifestRows(runID: run.id, expectedConversationID: child.conversationID)
        let names = (manifests ?? []).flatMap(\.receipts).map(\.displayName)
        let label = child.parentPaused ? t("已暂停", "Paused") : stateLabel(run.state)
        var text = Self.excerpt(child.title, limit: 60) + " · " + label
        if let reply, !child.parentPaused {
            text += " · " + Self.excerpt(reply, limit: Self.resultExcerptLimit)
        }
        if !names.isEmpty {
            text += " · " + t("产物文件：", "Output files: ") + names.joined(separator: ", ")
        }
        emit(&out, key: key, stamp: stamp, text: Self.excerpt(text, limit: 1000))
    }

    func retryDelivery() { stamps.removeAll() }

    // MARK: - stopAll()

    /// Disable cleanup: cancels every child's live run and resets the pump
    /// diff state. Deliberately NOT gated by the enabled flag — the
    /// coordinator calls this exactly because the feature is being turned off.
    func stopAll() {
        guard let center = environment?.conversationCenter else { return }
        ensureLoaded()
        stamps.removeAll()
        for child in children.values {
            let live = center.activeRuns.values.filter {
                $0.conversationID == child.conversationID
                && !RunStateLocalizer.isTerminal($0.state)
            }
            for run in live { Task { await center.cancel(runID: run.id) } }
        }
    }

    // MARK: - Presentation helpers

    private func stateLabel(_ state: String) -> String {
        switch state {
        case "preparing", "idle": return t("准备中", "Preparing")
        case "streamingModel": return t("正在生成", "Generating")
        case "preparingToolCall": return t("准备工具调用", "Preparing tool call")
        case "executingTool", "committingResults": return t("正在执行", "Executing")
        case "verifying": return t("正在核对", "Verifying")
        case "compacting": return t("正在整理上下文", "Compacting context")
        case "reconnecting": return t("正在重连", "Reconnecting")
        case "waitingApproval": return t("等待批准", "Waiting for approval")
        case "waitingUserQuestion", "waitingUser": return t("等待你的输入", "Waiting for your input")
        case "waitingTool": return t("等待工具", "Waiting on a tool")
        case "waitingNativeInput": return t("等待输入", "Waiting for input")
        case "reviewingApproval": return t("正在核对批准", "Reviewing approval")
        case "checkpointed", "paused": return t("已暂停", "Paused")
        case "cancelling": return t("正在停止", "Stopping")
        case "completed": return t("已完成", "Completed")
        case "failed", "recoveryFailed": return t("失败", "Failed")
        case "cancelled": return t("已停止", "Stopped")
        case "interrupted": return t("已中断", "Interrupted")
        case "truncated": return t("回答不完整", "Answer unfinished")
        case "blocked", "noProgress": return t("受阻，需要处理", "Blocked — action needed")
        case "budgetLimited": return t("已达预算上限", "Budget limit reached")
        default: return t("状态未知", "Unknown state")
        }
    }

    /// Bounded, single-line, secret-redacted excerpt for pump and chat text.
    private static func excerpt(_ text: String, limit: Int) -> String {
        let collapsed = text.split(whereSeparator: { $0.isNewline }).joined(separator: " ")
        let bounded = collapsed.count > limit ? String(collapsed.prefix(limit)) + "…" : collapsed
        return SecretRedactor.redact(bounded)
    }
}
#endif
