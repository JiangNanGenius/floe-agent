#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import FloeCore
import FloeExecution
import FloeMacBridgeProtocol

/// Explicit project context supplied by mainline when opening project follow-up.
public struct MacBridgeFollowUpProjectContext: Sendable, Equatable {
    public let projectID: String
    public let projectName: String
    public let workspaceRoot: URL

    public init(projectID: String, projectName: String, workspaceRoot: URL) {
        self.projectID = projectID; self.projectName = projectName; self.workspaceRoot = workspaceRoot
    }
}

@MainActor
public final class MacBridgeProjectFollowUpCenter: ObservableObject {
    public static let shared = MacBridgeProjectFollowUpCenter()

    @Published public private(set) var proactiveEnabled: Bool
    @Published public private(set) var pendingRevocationCount = 0
    @Published public private(set) var persistenceFailed = false
    @Published public private(set) var authorizations: [ProjectFollowUpAuthorization] = []
    @Published public private(set) var continuationTasks: [BridgeProjectFollowUp.QuoteDraftTask] = []
    @Published public private(set) var proactiveTasks: [BridgeProjectFollowUp.QuoteDraftTask] = []
    @Published public private(set) var supported: Bool?
    @Published public private(set) var busy = false
    @Published public private(set) var error: String?
    @Published public var receipt: BridgeProjectFollowUp.QuoteDraftReceipt?
    @Published public var receiptMarkdown = ""
    @Published public var showingReceipt = false

    private let coordinator: MacBridgeProjectFollowUpCoordinator
    private let client: any MacBridgeProjectFollowUpTransport

    public init(
        coordinator: MacBridgeProjectFollowUpCoordinator = .shared,
        client: any MacBridgeProjectFollowUpTransport = MacBridgeClient.shared
    ) {
        self.coordinator = coordinator; self.client = client
        proactiveEnabled = MacBridgeProactivePreference.isEnabled()
    }

    func refresh() async {
        proactiveEnabled = await coordinator.isProactiveEnabled()
        guard await client.hasPairing() else {
            supported = nil; authorizations = []; continuationTasks = []; proactiveTasks = []
            pendingRevocationCount = 0; persistenceFailed = false
            return
        }
        do {
            let available = try await client.supportsProjectFollowUp()
            supported = available
            let remaining = await coordinator.flushPendingRevocations()
            persistenceFailed = remaining.contains(MacBridgeProjectFollowUpCoordinator.localPersistenceFailureSentinel)
            pendingRevocationCount = remaining.filter { $0 != MacBridgeProjectFollowUpCoordinator.localPersistenceFailureSentinel }.count
            authorizations = try await coordinator.authorizations()
            if available {
                let lists = try await coordinator.refreshTasks()
                continuationTasks = lists.continuation
                proactiveTasks = lists.proactive
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    func setProactiveEnabled(_ enabled: Bool) async {
        busy = true
        defer { busy = false }
        let result = await coordinator.setProactiveEnabledDetailed(enabled)
        proactiveEnabled = enabled
        switch result {
        case .enabled, .revocationSettled:
            pendingRevocationCount = 0; persistenceFailed = false; error = nil
        case .revocationPending(let ids):
            pendingRevocationCount = ids.count; persistenceFailed = false; error = nil
        case .persistenceFailed(let message):
            pendingRevocationCount = (try? await coordinator.pendingRevocations().count) ?? 0
            persistenceFailed = true
            error = message
        }
        await refresh()
    }

    func authorize(project: MacBridgeFollowUpProjectContext, watchPath: String,
                   intervalSeconds: Int64, expiresAt: Date, confirmed: Bool) async -> Bool {
        busy = true
        defer { busy = false }
        do {
            _ = try await coordinator.authorizeProject(
                projectID: project.projectID, projectName: project.projectName,
                workspaceRoot: project.workspaceRoot, watchPath: watchPath,
                intervalSeconds: intervalSeconds, expiresAt: expiresAt,
                ownerLabel: "Mac", confirmed: confirmed)
            await refresh()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }

    func setPaused(_ authorization: ProjectFollowUpAuthorization, paused: Bool) async {
        do {
            _ = try await coordinator.setRulePaused(authorization, paused: paused)
            await refresh()
        } catch { self.error = error.localizedDescription }
    }

    func revoke(_ authorization: ProjectFollowUpAuthorization) async {
        let remaining = await coordinator.revokeProjectRule(authorization)
        persistenceFailed = remaining.contains(MacBridgeProjectFollowUpCoordinator.localPersistenceFailureSentinel)
        pendingRevocationCount = remaining.filter { $0 != MacBridgeProjectFollowUpCoordinator.localPersistenceFailureSentinel }.count
        await refresh()
    }

    func confirm(_ taskID: String) async {
        do { _ = try await coordinator.confirmTask(taskID: taskID); await refresh() }
        catch { self.error = error.localizedDescription }
    }

    func cancel(_ taskID: String) async {
        do { _ = try await coordinator.cancelTask(taskID: taskID); await refresh() }
        catch { self.error = error.localizedDescription }
    }

    func openReceipt(_ taskID: String) async {
        do {
            let (receipt, markdown) = try await coordinator.receipt(taskID: taskID)
            self.receipt = receipt; self.receiptMarkdown = markdown; showingReceipt = true
        } catch { self.error = error.localizedDescription }
    }

    func submitContinuation(project: MacBridgeFollowUpProjectContext, sourcePath: String,
                            notes: String, title: String) async -> Bool {
        guard let data = notes.data(using: .utf8) else { return false }
        busy = true
        defer { busy = false }
        do {
            _ = try await coordinator.submitContinuation(
                projectID: project.projectID, projectName: project.projectName,
                workspaceRoot: project.workspaceRoot, sourcePath: sourcePath,
                notes: data, title: title)
            await refresh()
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

private struct MacBridgeDraftFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText] }
    var text: String

    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        text = String(decoding: data, as: UTF8.self)
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}

/// Settings and status entry for paired-Mac project continuation and proactive
/// quote-draft follow-up. When `project` is supplied by mainline (Proactive
/// Assistant or IDE), rules and tasks are filtered to that project.
public struct MacBridgeProjectFollowUpView: View {
    public var project: MacBridgeFollowUpProjectContext? = nil
    @ObservedObject private var center: MacBridgeProjectFollowUpCenter
    @AppStorage(MacBridgeProactivePreference.defaultsKey) private var proactiveEnabled = false
    @State private var showingAuthorize = false
    @State private var showingContinuation = false
    @State private var exportingDraft = false
    @State private var exportDocument = MacBridgeDraftFileDocument(text: "")

    public init(
        project: MacBridgeFollowUpProjectContext? = nil,
        center: MacBridgeProjectFollowUpCenter = .shared
    ) {
        self.project = project
        _center = ObservedObject(wrappedValue: center)
    }

    private func t(_ zh: String, _ en: String) -> String { FloeL10n.isChinese ? zh : en }

    private var visibleAuthorizations: [ProjectFollowUpAuthorization] {
        guard let project else { return center.authorizations }
        return center.authorizations.filter { $0.projectID == project.projectID }
    }

    private var visibleContinuationTasks: [BridgeProjectFollowUp.QuoteDraftTask] {
        guard let project else { return center.continuationTasks }
        return center.continuationTasks.filter { $0.projectID == project.projectID }
    }

    private var visibleProactiveTasks: [BridgeProjectFollowUp.QuoteDraftTask] {
        guard let project else { return center.proactiveTasks }
        return center.proactiveTasks.filter { $0.projectID == project.projectID }
    }

    public var body: some View {
        Form {
            if center.supported == false {
                Section {
                    Label(t("请更新此 Mac 上的 Floe Bridge 以使用项目接续与主动报价草稿。",
                            "Update Floe Bridge on this Mac to use project continuation and proactive quote drafts."),
                          systemImage: "arrow.up.circle")
                        .foregroundStyle(.secondary)
                }
            }
            if let error = center.error {
                Section { Text(error).foregroundStyle(.red) }
            }
            if center.pendingRevocationCount > 0 || center.persistenceFailed {
                Section {
                    if center.pendingRevocationCount > 0 {
                        LabeledContent(t("待确认撤回", "Pending Revocations"),
                                       value: "\(center.pendingRevocationCount)")
                    }
                    if center.persistenceFailed {
                        Text(t("本地撤权状态保存失败，请检查磁盘空间后重试。",
                               "Saving local revocation state failed. Check disk space and try again."))
                            .foregroundStyle(.red)
                    }
                    Button(t("重试撤回", "Retry Revocation")) {
                        Task { await center.refresh() }
                    }
                }
            }
            // The master Beta switch lives only in mainline Settings so local
            // shutdown and all-device revocation stay on one path. Here we
            // only reflect `floe.proactiveAssistant.enabled`.
            if !proactiveEnabled {
                Section {
                    Text(t("主动助理 Beta 未开启。可在设置的主动助理页面开启后，再为此项目单独确认。",
                           "Proactive Assistant Beta is off. Turn it on in the Proactive Assistant settings before confirming this project."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }

            // Proactive follow-up is hidden entirely when the Beta switch is off.
            if proactiveEnabled {
                Section {
                    if visibleProactiveTasks.isEmpty {
                        Text(t("暂无待跟进的报价草稿", "No proactive quote drafts yet")).foregroundStyle(.secondary)
                    }
                    ForEach(visibleProactiveTasks) { task in
                        taskRow(task, proactive: true)
                    }
                } header: {
                    Text(t("主动跟进事项", "Proactive Follow-Up"))
                } footer: {
                    Text(t("由已确认规则发现，确认前不会标记为完成。", "Discovered by confirmed rules; stays unconfirmed until you review it."))
                }

                Section {
                    if visibleAuthorizations.isEmpty {
                        Text(t("尚未授权任何项目", "No projects authorized yet")).foregroundStyle(.secondary)
                    }
                    ForEach(visibleAuthorizations) { authorization in
                        ruleRow(authorization)
                    }
                    if project != nil {
                        Button(t("为此项目开启主动跟进…", "Enable Proactive Follow-Up for This Project…")) {
                            showingAuthorize = true
                        }
                        .disabled(center.supported == false || center.busy)
                    }
                } header: {
                    Text(t("主动跟进规则", "Proactive Rules"))
                }
            }

            Section {
                if visibleContinuationTasks.isEmpty {
                    Text(t("暂无接续任务", "No continuation tasks yet")).foregroundStyle(.secondary)
                }
                ForEach(visibleContinuationTasks) { task in
                    taskRow(task, proactive: false)
                }
                if project != nil {
                    Button(t("从纪要生成报价草稿", "Draft Quote from Notes"), systemImage: "doc.badge.plus") {
                        showingContinuation = true
                    }
                    .disabled(center.supported == false || center.busy)
                }
            } header: {
                Text(t("普通接续任务", "Manual Continuation"))
            } footer: {
                Text(t("由你手动发起，不受主动助理开关影响。", "Started by you and independent of the proactive assistant switch."))
            }
        }
        .navigationTitle(t("项目接续与跟进", "Project Follow-Up"))
        .task { await center.refresh() }
        .sheet(isPresented: $center.showingReceipt) {
            NavigationStack {
                MacBridgeFollowUpReceiptView(
                    receipt: center.receipt,
                    markdown: center.receiptMarkdown,
                    onSave: {
                        exportDocument = MacBridgeDraftFileDocument(text: center.receiptMarkdown)
                        exportingDraft = true
                    })
            }
        }
        .fileExporter(
            isPresented: $exportingDraft,
            document: exportDocument,
            contentType: .plainText,
            defaultFilename: (center.receipt?.title ?? "quote-draft") + ".md"
        ) { _ in }
        .sheet(isPresented: $showingAuthorize) {
            if let project {
                MacBridgeFollowUpAuthorizeSheet(project: project) { path, interval, expiry in
                    await center.authorize(project: project, watchPath: path,
                                           intervalSeconds: interval, expiresAt: expiry, confirmed: true)
                }
            }
        }
        .sheet(isPresented: $showingContinuation) {
            if let project {
                MacBridgeFollowUpContinuationSheet { path, title, notes in
                    await center.submitContinuation(project: project, sourcePath: path, notes: notes, title: title)
                }
            }
        }
    }

    @ViewBuilder
    private func taskRow(_ task: BridgeProjectFollowUp.QuoteDraftTask, proactive: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(task.title).lineLimit(2)
            Text(task.sourcePath).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            HStack {
                Text(stateLabel(task.state)).font(.caption).foregroundStyle(.secondary)
                Spacer()
                if task.draftRelativePath != nil {
                    Button(t("查看草稿", "View Draft")) { Task { await center.openReceipt(task.id) } }
                        .buttonStyle(.borderless).font(.caption)
                }
                if task.requiresConfirmation {
                    Button(t("确认", "Confirm")) { Task { await center.confirm(task.id) } }
                        .buttonStyle(.borderless).font(.caption)
                        .disabled(center.supported == false || (proactive && !proactiveEnabled))
                    Button(t("取消", "Cancel"), role: .destructive) { Task { await center.cancel(task.id) } }
                        .buttonStyle(.borderless).font(.caption)
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func ruleRow(_ authorization: ProjectFollowUpAuthorization) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(authorization.projectName).font(.headline)
                Spacer()
                Text(ruleStatus(authorization)).font(.caption).foregroundStyle(.secondary)
            }
            Text("\(authorization.watchPath) · \(authorization.ownerLabel)")
                .font(.caption).foregroundStyle(.secondary)
            Text(authorization.expiresAt, format: .dateTime.year().month().day())
                .font(.caption2).foregroundStyle(.secondary)
            if !authorization.isRevoked {
                HStack {
                    Button(authorization.isPaused ? t("恢复", "Resume") : t("暂停", "Pause")) {
                        Task { await center.setPaused(authorization, paused: !authorization.isPaused) }
                    }
                    .buttonStyle(.borderless).font(.caption)
                    .disabled(authorization.isPaused && (!proactiveEnabled || authorization.pendingRevocation))
                    Spacer()
                    Button(t("撤回", "Revoke"), role: .destructive) {
                        Task { await center.revoke(authorization) }
                    }
                    .buttonStyle(.borderless).font(.caption)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func stateLabel(_ state: BridgeProjectFollowUp.TaskState) -> String {
        switch state {
        case .pendingConfirmation: t("待确认", "Pending Confirmation")
        case .completed: t("已确认草稿", "Draft Ready")
        case .cancelled: t("已取消", "Cancelled")
        case .failed: t("需核对", "Needs Review")
        }
    }

    private func ruleStatus(_ rule: ProjectFollowUpAuthorization) -> String {
        if rule.pendingRevocation { return t("撤回待确认", "Revocation Pending") }
        if rule.pendingRegistration { return t("正在开启", "Enabling") }
        if rule.isRevoked { return t("已撤回", "Revoked") }
        if rule.isPaused { return t("已暂停", "Paused") }
        if rule.expiresAt <= Date() { return t("已过期", "Expired") }
        return t("跟进中", "Active")
    }
}

private struct MacBridgeFollowUpReceiptView: View {
    let receipt: BridgeProjectFollowUp.QuoteDraftReceipt?
    let markdown: String
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        Form {
            if let receipt {
                Section {
                    LabeledContent(FloeL10n.isChinese ? "来源文件" : "Source", value: receipt.sourcePath)
                    if let total = receipt.totalAmount {
                        LabeledContent(FloeL10n.isChinese ? "合计" : "Total",
                                       value: (receipt.currency.map { $0 + " " } ?? "") + String(total))
                    }
                    Text(receipt.sentExternally || receipt.executedCommand
                         ? (FloeL10n.isChinese ? "回执校验失败" : "Invalid receipt")
                         : (FloeL10n.isChinese ? "仅本地草稿，未发送，未执行命令。" : "Local draft only. Nothing was sent or executed."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            Section {
                Text(markdown).font(.system(.footnote, design: .monospaced)).textSelection(.enabled)
            }
        }
        .navigationTitle(FloeL10n.isChinese ? "报价草稿" : "Quote Draft")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                Button(FloeL10n.isChinese ? "保存草稿…" : "Save Draft…", action: onSave)
                    .accessibilityIdentifier("mac.bridge.followup.saveDraft")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button(FloeL10n.isChinese ? "完成" : "Done") { dismiss() }
            }
        }
    }
}

private struct MacBridgeFollowUpAuthorizeSheet: View {
    let project: MacBridgeFollowUpProjectContext
    let onSave: (String, Int64, Date) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var watchPath = "notes"
    @State private var intervalHours = 1
    @State private var expiryDays = 30
    @State private var confirmed = false
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section(project.projectName) {
                    TextField(FloeL10n.isChinese ? "纪要目录（工作区内）" : "Notes Folder (in workspace)", text: $watchPath)
                    Stepper(FloeL10n.isChinese ? "每 \(intervalHours) 小时检查" : "Check every \(intervalHours) h", value: $intervalHours, in: 1...168)
                    Stepper(FloeL10n.isChinese ? "\(expiryDays) 天后过期" : "Expires in \(expiryDays) days", value: $expiryDays, in: 1...90)
                }
                Section {
                    Toggle(FloeL10n.isChinese ? "我确认仅在此项目工作区发现报价草稿" : "I confirm quote-draft discovery only in this project workspace", isOn: $confirmed)
                    Text(FloeL10n.isChinese ? "仅整理 Markdown 纪要为本地报价草稿，不发送消息、不执行命令。" : "Only turns Markdown notes into local quote drafts. Never sends messages or runs commands.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(FloeL10n.isChinese ? "确认项目主动跟进" : "Confirm Project Follow-Up")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FloeL10n.isChinese ? "取消" : "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(FloeL10n.isChinese ? "确认开启" : "Confirm") {
                        saving = true
                        Task {
                            let ok = await onSave(watchPath, Int64(intervalHours * 3_600), Date().addingTimeInterval(TimeInterval(expiryDays * 86_400)))
                            saving = false
                            if ok { dismiss() }
                        }
                    }
                    .disabled(!confirmed || saving || watchPath.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

private struct MacBridgeFollowUpContinuationSheet: View {
    let onSave: (String, String, String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var sourcePath = "notes/meeting.md"
    @State private var title = ""
    @State private var notes = ""
    @State private var saving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(FloeL10n.isChinese ? "纪要相对路径（.md）" : "Relative Notes Path (.md)", text: $sourcePath)
                    TextField(FloeL10n.isChinese ? "标题（可选）" : "Title (optional)", text: $title)
                }
                Section(FloeL10n.isChinese ? "授权的纪要 Markdown" : "Authorized Meeting Notes Markdown") {
                    TextEditor(text: $notes).frame(minHeight: 180)
                }
            }
            .navigationTitle(FloeL10n.isChinese ? "生成报价草稿" : "Draft Quote")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(FloeL10n.isChinese ? "取消" : "Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(FloeL10n.isChinese ? "生成草稿" : "Create Draft") {
                        saving = true
                        Task {
                            let ok = await onSave(sourcePath, title, notes)
                            saving = false
                            if ok { dismiss() }
                        }
                    }
                    .disabled(saving || notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || notes.utf8.count > BridgeProjectFollowUp.maximumNotesBytes)
                }
            }
        }
    }
}
#endif
