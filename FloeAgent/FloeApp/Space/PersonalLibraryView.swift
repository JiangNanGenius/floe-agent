// FloeApp — Space recent projects, centralized results and task return.
//
// SPDX-License-Identifier: MPL-2.0
//
// Every entry is resolved from real native authority:
//   * originals come from `PersonalContentLibrary` by stable UUID (rename or
//     move keeps pointing at the same project; Trash stays excluded);
//   * task links come from `StudioDocumentAccess` (`document_assistants` and
//     `document_access`), never from a title, summary or model path;
//   * chat outputs come from `SQLiteRunOutputReader` bound to the exact run +
//     conversation, gated by `RunOutputReceiptGate` and re-resolved through
//     `ChatInlineContentResolver` + `RunOutputSnapshotStore.verify` before
//     any preview, share or Space import;
//   * Studio deliveries keep `StudioDeliveryBatch.history` and open in the
//     existing `StudioDeliveryPanel` (persistence/panel owned elsewhere).

#if canImport(UIKit)
import SwiftUI
import UIKit
import FloeCore
import FloeModels
import FloePersistence
import FloeTools

// MARK: - Pure projection (directly unit-testable)

nonisolated struct SpaceTaskLink: Equatable, Sendable, Identifiable {
    let conversationID: UUID
    let title: String
    let isAssistant: Bool
    var id: UUID { conversationID }
}

nonisolated struct SpaceProjectSummary: Equatable, Sendable, Identifiable {
    let record: PersonalContentRecord
    let tasks: [SpaceTaskLink]
    var id: UUID { record.id }
    var lastActivity: Date { record.lastOpenedAt ?? record.modifiedAt }
}

nonisolated struct SpaceResultItem: Equatable, Sendable, Identifiable {
    enum Content: Equatable, Sendable {
        case delivery(batchID: UUID, area: StudioDeliveryArea, draft: Bool, memberCount: Int)
        case runOutput(RunOutputFile, callID: String, toolName: String)
    }

    let projectID: UUID?
    let projectTitle: String?
    let conversationID: UUID
    let runID: UUID?
    let date: Date
    let content: Content

    var id: String {
        switch content {
        case .delivery(let batchID, _, _, _):
            return "delivery/\((projectID ?? conversationID).uuidString)/\(batchID.uuidString)"
        case .runOutput(let receipt, _, _):
            return "output/\(receipt.outputID)"
        }
    }

    var title: String {
        switch content {
        case .delivery(let batchID, let area, let draft, _):
            let base = area.title
            let short = String(batchID.uuidString.prefix(8))
            return draft
                ? IDELanguageRunText.t("\(base) 草稿 · \(short)", "\(base) draft · \(short)")
                : IDELanguageRunText.t("\(base) 交付包 · \(short)", "\(base) package · \(short)")
        case .runOutput(let receipt, _, _):
            return receipt.displayName
        }
    }

    var symbolName: String {
        switch content {
        case .delivery(_, _, let draft, _):
            return draft ? "doc.badge.clock" : "shippingbox"
        case .runOutput(let receipt, _, _):
            switch receipt.mimeType {
            case "application/pdf": return "doc.richtext"
            case let type where type.hasPrefix("image/"): return "photo"
            case let type where type.hasPrefix("audio/"): return "waveform"
            case let type where type.hasPrefix("video/"): return "film"
            case "application/zip": return "doc.zipper"
            default: return "doc"
            }
        }
    }

    var isDraft: Bool {
        if case .delivery(_, _, let draft, _) = content { return draft }
        return false
    }
}

nonisolated enum SpaceResultsProjection {
    static func recentProjects(
        from records: [PersonalContentRecord],
        tasksByProject: [UUID: [SpaceTaskLink]] = [:],
        limit: Int = 6
    ) -> [SpaceProjectSummary] {
        records
            .filter { $0.deletedAt == nil }
            .sorted {
                let lhs = $0.lastOpenedAt ?? $0.modifiedAt
                let rhs = $1.lastOpenedAt ?? $1.modifiedAt
                if lhs != rhs { return lhs > rhs }
                return $0.id.uuidString < $1.id.uuidString
            }
            .prefix(max(0, limit))
            .map { SpaceProjectSummary(record: $0, tasks: tasksByProject[$0.id] ?? []) }
    }

    static func mergedResults(
        deliveries: [SpaceResultItem],
        outputs: [SpaceResultItem],
        limit: Int = 100
    ) -> [SpaceResultItem] {
        var seen: Set<String> = []
        return (deliveries + outputs)
            .filter { seen.insert($0.id).inserted }
            .sorted {
                if $0.date != $1.date { return $0.date > $1.date }
                return $0.id < $1.id
            }
            .prefix(max(0, limit))
            .map { $0 }
    }
}

// MARK: - Authorized index & verified actions

@MainActor
enum SpaceResultBridge {
    /// Lists real task links for one original: its dedicated file assistant
    /// first, then recent ordinary tasks holding `document_access`.
    static func authorizedTasks(
        for projectID: UUID,
        environment: AppEnvironment,
        recentConversationLimit: Int = 30
    ) async -> [SpaceTaskLink] {
        guard let authority = try? environment.studioCoordinator.access.get() else { return [] }
        var links: [SpaceTaskLink] = []
        var seen: Set<UUID> = []
        if let assistantID = try? await authority.assistant(projectID: projectID),
           let row = try? await environment.conversationStore.conversation(id: assistantID),
           row.purpose == .ordinary {
            seen.insert(assistantID)
            links.append(SpaceTaskLink(
                conversationID: assistantID,
                title: row.title.isEmpty ? IDELanguageRunText.t("作品助手", "Work assistant") : row.title,
                isAssistant: true))
        }
        for conversation in environment.conversationCenter.conversations.prefix(max(0, recentConversationLimit)) {
            guard !seen.contains(conversation.id), conversation.purpose == .ordinary else { continue }
            let allowed = (try? await authority.canAccess(
                conversationID: conversation.id, projectID: projectID, editing: false)) == true
            guard allowed else { continue }
            seen.insert(conversation.id)
            links.append(SpaceTaskLink(
                conversationID: conversation.id,
                title: conversation.title.isEmpty ? String(localized: "chat.untitled") : conversation.title,
                isAssistant: false))
        }
        return links
    }

    /// Re-validates that `link` still holds native authority for `projectID`
    /// immediately before navigating. Never trusts a stale row or model path.
    static func requireAuthorized(
        _ link: SpaceTaskLink,
        projectID: UUID?,
        environment: AppEnvironment
    ) async throws {
        guard let row = try await environment.conversationStore.conversation(id: link.conversationID),
              row.purpose == .ordinary else { throw FloeError.unauthorized }
        guard let projectID else { return }
        let authority = try environment.studioCoordinator.access.get()
        if link.isAssistant {
            guard try await authority.assistant(projectID: projectID) == link.conversationID else {
                throw PersonalFileAssistantLifecycleError.changed
            }
        } else {
            guard try await authority.canAccess(
                conversationID: link.conversationID, projectID: projectID, editing: false) else {
                throw FloeError.unauthorized
            }
        }
    }

    /// Loads centralized results for all active works (or one `projectID`),
    /// combining `StudioDeliveryBatch.history` with sealed chat run outputs
    /// from conversations that actually own or can access those works.
    static func loadResults(
        projectID: UUID?,
        environment: AppEnvironment,
        artifactRoot: URL? = nil,
        maxProjects: Int = 40,
        maxChatTasks: Int = 20,
        runsPerTask: Int = 4
    ) async throws -> [SpaceResultItem] {
        let library = try await PersonalContentService.shared.library()
        let records: [PersonalContentRecord]
        if let projectID {
            records = [try await library.resolve(projectID).record]
        } else {
            records = Array(try await library.records().prefix(max(0, maxProjects)))
        }
        let titles = Dictionary(records.map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
        let areasByProject = records.map { record in
            (record.id, StudioDeliveryArea.choices(record.kind))
        }
        let deliveries: [SpaceResultItem] = try await personalPreviewOffMain {
            var items: [SpaceResultItem] = []
            for (id, areas) in areasByProject {
                if !areas.isEmpty {
                    let batches = (try? StudioDeliveryBatch.all(id)) ?? []
                    for batch in batches where batch.review.request.projectID == id && areas.contains(batch.review.request.area) && !batch.members.isEmpty {
                        let area = batch.review.request.area
                        items.append(SpaceResultItem(
                            projectID: id,
                            projectTitle: titles[id],
                            conversationID: id,
                            runID: nil,
                            date: batch.date,
                            content: .delivery(
                                batchID: batch.id, area: area,
                                draft: batch.draft, memberCount: batch.members.count)))
                    }
                }
            }
            return items
        }

        guard let authority = try? environment.studioCoordinator.access.get() else {
            return SpaceResultsProjection.mergedResults(deliveries: deliveries, outputs: [])
        }
        // (conversationID, primary authorized projectID) pairs. Dedicated
        // assistants come from `document_assistants`; ordinary tasks from
        // `document_access` grants recorded when a work was created/shared.
        var chatScopes: [(conversationID: UUID, projectID: UUID?)] = []
        var seenConversations: Set<UUID> = []
        let bindings = Array(await environment.studioCoordinator.assistantBindings().prefix(20))
        for binding in bindings where titles[binding.projectID] != nil || projectID == nil {
            guard seenConversations.insert(binding.conversationID).inserted else { continue }
            chatScopes.append((binding.conversationID, binding.projectID))
        }
        for conversation in environment.conversationCenter.conversations.prefix(max(0, maxChatTasks)) {
            guard !seenConversations.contains(conversation.id), conversation.purpose == .ordinary else { continue }
            let granted = (try? await authority.projectIDs(conversationID: conversation.id)) ?? []
            // Output receipts belong to the task. Never guess which of several
            // authorized projects owns a file based on UUID order.
            let boundID = granted.count == 1 ? granted.first : nil
            if let projectID, boundID != projectID { continue }
            seenConversations.insert(conversation.id)
            chatScopes.append((conversation.id, boundID.flatMap { titles[$0] == nil ? nil : $0 }))
        }

        let reader = SQLiteRunOutputReader(database: environment.database)
        var outputs: [SpaceResultItem] = []
        var seenOutputs: Set<String> = []
        for scope in chatScopes.prefix(max(0, maxChatTasks) + bindings.count) {
            try Task.checkCancellation()
            if let projectID, scope.projectID != projectID { continue }
            let runs = (try? await environment.runStore.recentRuns(
                conversationID: scope.conversationID, limit: max(1, runsPerTask))) ?? []
            for run in runs where run.conversationID == scope.conversationID {
                guard let rows = try? await reader.manifestRows(
                    runID: run.id, expectedConversationID: scope.conversationID) else { continue }
                for row in rows where row.status == "ok" {
                    let context = RunOutputReceiptContext(
                        runID: run.id, conversationID: scope.conversationID,
                        callID: row.callID, toolName: row.tool)
                    for receipt in row.receipts {
                        guard RunOutputReceiptGate.accepts(receipt, in: context),
                              seenOutputs.insert(receipt.outputID).inserted else { continue }
                        outputs.append(SpaceResultItem(
                            projectID: scope.projectID,
                            projectTitle: scope.projectID.flatMap { titles[$0] },
                            conversationID: scope.conversationID,
                            runID: run.id,
                            date: run.startedAt,
                            content: .runOutput(
                                receipt,
                                callID: receipt.producerCallID,
                                toolName: receipt.producerTool)))
                    }
                }
            }
        }
        return SpaceResultsProjection.mergedResults(deliveries: deliveries, outputs: outputs)
    }

    /// Copies one freshly verified chat output into Space's personal library
    /// as an independent document original. The bytes stream from the
    /// anchored snapshot descriptor, must match the sealed SHA-256, and the
    /// snapshot is re-verified before the staging package can commit.
    @discardableResult
    static func importVerifiedOutputToSpace(
        _ receipt: RunOutputFile,
        context: RunOutputReceiptContext,
        folders: [String] = [],
        library suppliedLibrary: PersonalContentLibrary? = nil,
        conversations: any ConversationStore,
        runs: any RunStore,
        artifactRoot: URL? = nil
    ) async throws -> PersonalContentRecord {
        guard let taskID = context.conversationID, receipt.taskID == taskID,
              RunOutputReceiptGate.accepts(receipt, in: context),
              RunOutputFile.isValidDisplayName(receipt.displayName),
              let reference = ChatContentReference(
                kind: .output, ownerID: receipt.runID, contentID: receipt.outputID) else {
            throw FloeError.unauthorized
        }
        let resolved = try await ChatInlineContentResolver.resolve(
            reference, scope: .init(conversationID: taskID, isTemporary: false),
            conversations: conversations, runs: runs)
        guard case .output(let sealed, let sealedContext) = resolved,
              sealed == receipt,
              RunOutputReceiptGate.accepts(sealed, in: sealedContext) else {
            throw FloeError.unauthorized
        }
        guard case .verified(let sourceURL) = RunOutputSnapshotStore.verify(
            receipt, artifactRoot: artifactRoot) else {
            throw PersonalContentError.changedDocument
        }
        let library: PersonalContentLibrary
        if let suppliedLibrary {
            library = suppliedLibrary
        } else {
            library = try await PersonalContentService.shared.library()
        }
        let stem = sanitizedTitle(for: receipt.displayName)
        let expectedDigest = receipt.sha256
        let displayName = receipt.displayName
        let byteCount = receipt.byteCount
        let record = try await library.create(kind: .document, title: stem, in: folders) { staging, _ in
            let originalDirectory = staging.appendingPathComponent("Original", isDirectory: true)
            try FileManager.default.createDirectory(at: originalDirectory, withIntermediateDirectories: false)
            let destination = originalDirectory.appendingPathComponent(displayName)
            if byteCount > 0 {
                let source = try PersonalPreviewFile(
                    root: sourceURL.deletingLastPathComponent(),
                    url: sourceURL,
                    maximumBytes: RunOutputCaps.standard.perFileBytes)
                let written = try source.copy(to: destination) {
                    try Task.checkCancellation()
                }
                guard written == expectedDigest else { throw PersonalContentError.changedDocument }
            } else {
                guard expectedDigest == FloeDigest.sha256Hex(Data()) else {
                    throw PersonalContentError.changedDocument
                }
                try Data().write(to: destination, options: .withoutOverwriting)
            }
            guard case .verified = RunOutputSnapshotStore.verify(
                receipt, artifactRoot: artifactRoot) else {
                throw PersonalContentError.changedDocument
            }
        }
        NotificationCenter.default.post(name: .floeStudioDocumentDidChange, object: record.id)
        return record
    }

    private static func sanitizedTitle(for displayName: String) -> String {
        let raw = (displayName as NSString).deletingPathExtension
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = raw.isEmpty ? IDELanguageRunText.t("聊天成果", "Chat result") : raw
        return String(fallback.prefix(120))
    }
}

// MARK: - Space recent projects strip

struct SpaceRecentProjectsSection: View {
    let projects: [SpaceProjectSummary]
    var onOpen: (PersonalContentRecord) -> Void
    var onShowAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(IDELanguageRunText.t("最近工程", "Recent projects"))
                    .font(.title3.weight(.semibold))
                Spacer()
                Button(IDELanguageRunText.t("成果与工程", "Results & projects"), systemImage: "shippingbox") {
                    onShowAll()
                }
                .font(.subheadline)
                .frame(minHeight: FloeTheme.minimumTarget)
                .accessibilityIdentifier("space.recentProjects.all")
            }
            if projects.isEmpty {
                Text(IDELanguageRunText.t("打开或修改工程后，会在这里按最近使用显示。", "Projects you open or edit appear here by recent use."))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(projects) { project in
                            Button { onOpen(project.record) } label: {
                                VStack(alignment: .leading, spacing: 8) {
                                    HStack(spacing: 8) {
                                        Image(systemName: project.record.kind.systemImage)
                                            .font(.title3)
                                            .foregroundStyle(.tint)
                                            .frame(width: 32, height: 32)
                                            .background(Color.accentColor.opacity(0.12), in: .rect(cornerRadius: 8))
                                        Spacer(minLength: 4)
                                        if !project.tasks.isEmpty {
                                            Image(systemName: "bubble.left.and.text.bubble.right")
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Text(project.record.title)
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Text(project.lastActivity, format: .dateTime.month().day().hour().minute())
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(12)
                                .frame(width: 180, height: 112, alignment: .topLeading)
                                .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 12))
                                .contentShape(.rect(cornerRadius: 12))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("space.recentProject.\(project.record.id.uuidString)")
                        }
                    }
                    .padding(.horizontal, 2)
                }
            }
        }
        .accessibilityIdentifier("space.recentProjects")
    }
}

// MARK: - Centralized results & recent projects sheet

struct PersonalLibraryView: View {
    /// Optional single-project scope; nil aggregates every active work.
    var projectID: UUID? = nil
    /// When embedded from Space, opens a work through Space's own cover
    /// boundary after this sheet dismisses.
    var onOpenWork: ((PersonalContentRecord) -> Void)? = nil

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var router: AppRouter
    @Environment(\.dismiss) private var dismiss
    @SceneStorage("floe.windowSceneIdentity") private var sceneID = UUID().uuidString

    @State private var scope: Scope = .results
    @State private var results: [SpaceResultItem] = []
    @State private var projects: [SpaceProjectSummary] = []
    @State private var tasksByProject: [UUID: [SpaceTaskLink]] = [:]
    @State private var libraryRefresh = SpaceLibraryRefresh()
    @State private var isLoading = true
    @State private var message: String?
    @State private var deliveryTarget: DeliveryTarget?
    @State private var outputTarget: OutputTarget?
    @State private var returnRequest: ReturnRequest?
    @State private var busy = false

    private enum Scope: String, CaseIterable, Identifiable {
        case results, projects
        var id: Self { self }
        var title: String {
            switch self {
            case .results: IDELanguageRunText.t("成果", "Results")
            case .projects: IDELanguageRunText.t("最近工程", "Recent projects")
            }
        }
    }

    private struct DeliveryTarget: Identifiable {
        let record: PersonalContentRecord
        let area: StudioDeliveryArea
        let batchID: UUID
        var id: UUID { batchID }
    }

    private struct OutputTarget: Identifiable {
        let receipt: RunOutputFile
        let context: RunOutputReceiptContext
        let projectID: UUID?
        let conversationID: UUID
        let runID: UUID
        var id: String { receipt.outputID }
    }

    private struct ReturnRequest: Identifiable {
        let projectID: UUID?
        let runID: UUID?
        let tasks: [SpaceTaskLink]
        var id: String { (projectID?.uuidString ?? "task") + ":" + (runID?.uuidString ?? "") }
    }

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if projectID == nil {
                    Picker(t("查看", "View"), selection: $scope) {
                        ForEach(Scope.allCases) { value in Text(value.title).tag(value) }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)
                    .padding(.vertical, 8)
                    .accessibilityIdentifier("space.results.scope")
                }
                content
            }
            .navigationTitle(projectID == nil ? t("成果与工程", "Results & projects") : t("工程成果", "Project results"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("完成", "Done")) { dismiss() }
                        .frame(minHeight: FloeTheme.minimumTarget)
                }
            }
            .spaceRefresh(libraryRefresh) { await load() }
            .refreshable { await load() }
            .sheet(item: $deliveryTarget) { target in
                StudioDeliveryPanel(record: target.record, initialArea: target.area, batchID: target.batchID)
            }
            .sheet(item: $outputTarget, onDismiss: { Task { await load() } }) { target in
                RunOutputResultDetailSheet(target: receiptTarget(for: target))
            }
            .confirmationDialog(
                t("返回原任务", "Return to task"),
                isPresented: Binding(get: { returnRequest != nil }, set: { if !$0 { returnRequest = nil } }),
                titleVisibility: .visible,
                presenting: returnRequest
            ) { request in
                ForEach(request.tasks) { link in
                    Button(link.title) {
                        returnRequest = nil
                        Task { await returnToTask(link, projectID: request.projectID, runID: request.runID) }
                    }
                }
                Button(t("取消", "Cancel"), role: .cancel) { returnRequest = nil }
            } message: { request in
                if request.tasks.isEmpty {
                    Text(t("未找到仍可用的关联任务。", "No linked task is available anymore."))
                } else {
                    Text(t("选择要返回的任务。", "Choose the task to return to."))
                }
            }
            .alert(t("未能完成", "Unable to finish"), isPresented: Binding(
                get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button(t("好", "OK"), role: .cancel) { message = nil }
            } message: {
                Text(message ?? "")
            }
            .overlay {
                if busy { ProgressView().controlSize(.large) }
            }
        }
        .accessibilityIdentifier("space.results.view")
    }

    @ViewBuilder
    private var content: some View {
        if isLoading {
            ProgressView(t("正在读取成果…", "Loading results…"))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if scope == .results || projectID != nil {
            if results.isEmpty {
                ContentUnavailableView {
                    Label(t("还没有成果", "No results yet"), systemImage: "shippingbox")
                } description: {
                    Text(t("聊天生成的文件和工程交付包会集中显示在这里。", "Files produced in chats and project delivery packages appear here."))
                }
            } else {
                List(results) { item in
                    resultRow(item)
                }
                .listStyle(.plain)
            }
        } else {
            if projects.isEmpty {
                ContentUnavailableView {
                    Label(t("还没有工程", "No projects yet"), systemImage: "folder")
                } description: {
                    Text(t("在空间新建或导入作品后会显示在这里。", "Works created or imported in Space appear here."))
                }
            } else {
                List(projects) { project in
                    projectRow(project)
                }
                .listStyle(.plain)
            }
        }
    }

    private func resultRow(_ item: SpaceResultItem) -> some View {
        Button { open(item) } label: {
            HStack(spacing: 12) {
                Image(systemName: item.symbolName)
                    .font(.body)
                    .foregroundStyle(.tint)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    HStack(spacing: 4) {
                        if let projectTitle = item.projectTitle {
                            Text(projectTitle).lineLimit(1)
                            Text("·")
                        }
                        Text(item.date, format: .dateTime.month().day().hour().minute())
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                if item.isDraft {
                    Text(t("草稿", "Draft"))
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(FloeTheme.pending.opacity(0.16), in: Capsule())
                        .foregroundStyle(FloeTheme.pending)
                }
                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget, alignment: .leading)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityIdentifier("space.result.\(item.id)")
    }

    private func projectRow(_ project: SpaceProjectSummary) -> some View {
        HStack(spacing: 10) {
            Button { openWork(project.record) } label: {
                HStack(spacing: 12) {
                    Image(systemName: project.record.kind.systemImage)
                        .frame(width: 28).foregroundStyle(.tint)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(project.record.title).foregroundStyle(.primary).lineLimit(1)
                        Text(project.lastActivity, format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget, alignment: .leading)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            if !project.tasks.isEmpty {
                Button {
                    returnRequest = ReturnRequest(projectID: project.record.id, runID: nil, tasks: project.tasks)
                } label: {
                    Image(systemName: "arrow.uturn.backward.circle")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(t("返回原任务", "Return to task"))
                .accessibilityIdentifier("space.project.return.\(project.record.id.uuidString)")
            }
        }
    }

    private func receiptTarget(for target: OutputTarget) -> RunOutputResultDetailSheet.Target {
        .init(receipt: target.receipt, context: target.context,
              projectID: target.projectID, conversationID: target.conversationID, runID: target.runID)
    }

    @MainActor
    private func load() async {
        isLoading = results.isEmpty && projects.isEmpty
        defer { isLoading = false }
        do {
            guard let (records, links, loaded) = try await libraryRefresh.read({
                let library = try await PersonalContentService.shared.library()
                let records: [PersonalContentRecord]
                if let projectID {
                    records = [try await library.resolve(projectID).record]
                } else {
                    records = try await library.records()
                }
                var links: [UUID: [SpaceTaskLink]] = [:]
                for record in SpaceResultsProjection.recentProjects(from: records, limit: 12).map(\.record) {
                    let tasks = await SpaceResultBridge.authorizedTasks(for: record.id, environment: environment)
                    if !tasks.isEmpty { links[record.id] = tasks }
                }
                let loaded = try await SpaceResultBridge.loadResults(projectID: projectID, environment: environment)
                return (records, links, loaded)
            }) else { return }
            tasksByProject = links
            projects = SpaceResultsProjection.recentProjects(from: records, tasksByProject: links, limit: 30)
            results = loaded
        } catch {
            guard !Task.isCancelled else { return }
            message = SpaceLibraryRefresh.message(error, reading: true)
        }
    }

    private func open(_ item: SpaceResultItem) {
        guard !busy else { return }
        switch item.content {
        case .delivery(let batchID, let area, _, _):
            guard let projectID = item.projectID else { return }
            busy = true
            Task {
                defer { busy = false }
                do {
                    // Fresh UUID resolution: rename/move still opens the same original.
                    let value = try await PersonalContentService.shared.library().resolve(projectID)
                    _ = try await personalPreviewOffMain { try StudioDeliveryBatch.load(projectID, id: batchID) }
                    deliveryTarget = DeliveryTarget(record: value.record, area: area, batchID: batchID)
                } catch {
                    message = SpaceLibraryRefresh.message(error)
                }
            }
        case .runOutput(let receipt, let callID, let toolName):
            outputTarget = OutputTarget(
                receipt: receipt,
                context: .init(runID: receipt.runID, conversationID: item.conversationID, callID: callID, toolName: toolName),
                projectID: item.projectID,
                conversationID: item.conversationID,
                runID: receipt.runID)
        }
    }

    private func openWork(_ record: PersonalContentRecord) {
        if let onOpenWork {
            dismiss()
            onOpenWork(record)
        } else {
            environment.studioOpenRequest = StudioOpenRequest(record: record, sceneID: sceneID)
            router.openMore(.notes)
            dismiss()
        }
    }

    private func returnToTask(_ link: SpaceTaskLink, projectID: UUID?, runID: UUID?) async {
        do {
            try await SpaceResultBridge.requireAuthorized(link, projectID: projectID, environment: environment)
            if link.isAssistant, let projectID {
                let value = try await PersonalContentService.shared.library().resolve(projectID)
                openWork(value.record)
            } else {
                router.openConversation(link.conversationID, runID: runID)
                dismiss()
            }
        } catch {
            message = SpaceLibraryRefresh.message(error)
        }
    }
}

/// Detail sheet for one chat output listed in Space. Reuses the receipt-backed
/// `RunOutputFileView` (fresh verification on every preview/share) and offers
/// Save to Space, Open Original Project and Return to Original Task.
private struct RunOutputResultDetailSheet: View {
    struct Target: Identifiable {
        let receipt: RunOutputFile
        let context: RunOutputReceiptContext
        let projectID: UUID?
        let conversationID: UUID
        let runID: UUID
        var id: String { receipt.outputID }
    }

    let target: Target
    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var router: AppRouter
    @Environment(\.dismiss) private var dismiss
    @SceneStorage("floe.windowSceneIdentity") private var sceneID = UUID().uuidString
    @State private var busy = false
    @State private var errorMessage: String?
    @State private var savedRecord: PersonalContentRecord?

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    RunOutputFileView(receipt: target.receipt, context: target.context, allowsProjectImport: false)
                }
                Section {
                    Button {
                        Task { await saveToSpace() }
                    } label: {
                        Label(t("保存到空间", "Save to Space"), systemImage: "square.and.arrow.down")
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("space.result.saveToSpace")
                    if let projectID = target.projectID {
                        Button {
                            Task { await openProject(projectID) }
                        } label: {
                            Label(t("打开原工程", "Open original project"), systemImage: "folder")
                        }
                        .disabled(busy)
                        .accessibilityIdentifier("space.result.openProject")
                    }
                    Button {
                        Task { await returnToTask() }
                    } label: {
                        Label(t("返回原任务", "Return to original task"), systemImage: "arrow.uturn.backward")
                    }
                    .disabled(busy)
                    .accessibilityIdentifier("space.result.returnToTask")
                }
                if let savedRecord {
                    Section {
                        Button {
                            openWork(savedRecord)
                        } label: {
                            Label(t("已在空间保存，点按打开", "Saved in Space. Tap to open."), systemImage: "checkmark.circle")
                                .foregroundStyle(FloeTheme.success)
                        }
                    }
                }
                if let errorMessage {
                    Section { Text(errorMessage).font(.footnote).foregroundStyle(FloeTheme.destructive) }
                }
            }
            .navigationTitle(t("聊天成果", "Chat result"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(t("完成", "Done")) { dismiss() } }
        }
        .interactiveDismissDisabled(busy)
    }

    @MainActor
    private func saveToSpace() async {
        guard !busy else { return }
        busy = true; errorMessage = nil
        defer { busy = false }
        do {
            savedRecord = try await SpaceResultBridge.importVerifiedOutputToSpace(
                target.receipt, context: target.context,
                conversations: environment.conversationStore, runs: environment.runStore)
        } catch {
            errorMessage = SpaceLibraryRefresh.message(error)
        }
    }

    @MainActor
    private func openProject(_ projectID: UUID) async {
        guard !busy else { return }
        busy = true; errorMessage = nil
        defer { busy = false }
        do {
            let authority = try environment.studioCoordinator.access.get()
            guard try await authority.canAccess(
                conversationID: target.conversationID, projectID: projectID, editing: false) else {
                throw FloeError.unauthorized
            }
            let value = try await PersonalContentService.shared.library().resolve(projectID)
            openWork(value.record)
        } catch {
            errorMessage = SpaceLibraryRefresh.message(error)
        }
    }

    @MainActor
    private func returnToTask() async {
        guard !busy else { return }
        busy = true; errorMessage = nil
        defer { busy = false }
        do {
            guard let row = try await environment.conversationStore.conversation(id: target.conversationID),
                  row.purpose == .ordinary else { throw FloeError.unauthorized }
            if row.editorOwnership != nil {
                if let projectID = target.projectID {
                    let value = try await PersonalContentService.shared.library().resolve(projectID)
                    openWork(value.record)
                    return
                }
            }
            router.openConversation(target.conversationID, runID: target.runID)
            dismiss()
        } catch {
            errorMessage = SpaceLibraryRefresh.message(error)
        }
    }

    private func openWork(_ record: PersonalContentRecord) {
        environment.studioOpenRequest = StudioOpenRequest(record: record, sceneID: sceneID)
        router.openMore(.notes)
        dismiss()
    }
}
#endif
