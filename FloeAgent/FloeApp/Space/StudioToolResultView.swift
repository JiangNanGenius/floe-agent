// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import SwiftUI
import FloeCore
import FloeModels
import FloePersistence

/// Pure visibility decision for one `studio.*` result card.
///
/// `editorWorkID` comes from the hosting editor's view environment, never
/// from tool JSON. Inside the editor already showing this work, actions that
/// would open a duplicate editor and redundant review entries are hidden;
/// substantive delivery files, batch reports and findings keep their actions.
nonisolated struct StudioResultPresentation: Equatable, Sendable {
    let isCurrentEditorWork: Bool
    let showsOpenWork: Bool
    let showsOpenProject: Bool
    let showsMoreActions: Bool
    let showsDelivery: Bool
    let openTitle: String
    let deliveryTitle: String?

    var hasPrimaryActions: Bool { showsOpenWork || showsOpenProject || showsMoreActions }

    static func make(
        workID: UUID,
        editorWorkID: UUID?,
        workKind: PersonalContentKind?,
        hasOrigin: Bool,
        hasChangeFocus: Bool,
        hasBatchOutput: Bool,
        isDraft: Bool,
        hasFindings: Bool,
        chinese: Bool = FloeL10n.isChinese
    ) -> StudioResultPresentation {
        let sameWork = editorWorkID == workID
        let isEditableWork = workKind != .meeting && workKind != .game
        let supportsDelivery = workKind.map { !StudioDeliveryArea.choices($0).isEmpty } ?? false
        let showsDelivery = supportsDelivery && (!sameWork || hasBatchOutput || hasFindings)
        let openTitle: String
        if !isEditableWork {
            openTitle = chinese ? "打开作品" : "Open work"
        } else if hasChangeFocus {
            openTitle = chinese ? "查看修改" : "View changes"
        } else {
            openTitle = chinese ? "继续编辑" : "Continue editing"
        }
        let deliveryTitle: String?
        if !showsDelivery {
            deliveryTitle = nil
        } else if hasBatchOutput {
            deliveryTitle = chinese
                ? (isDraft ? "查看草稿和报告" : "交付文件与报告")
                : (isDraft ? "Drafts & report" : "Files & report")
        } else {
            deliveryTitle = chinese ? "检查与交付" : "Review & deliver"
        }
        return StudioResultPresentation(
            isCurrentEditorWork: sameWork,
            showsOpenWork: !sameWork,
            showsOpenProject: !sameWork && isEditableWork && hasOrigin,
            showsMoreActions: !sameWork && isEditableWork && workKind != nil,
            showsDelivery: showsDelivery,
            openTitle: openTitle,
            deliveryTitle: deliveryTitle
        )
    }
}

/// Summary IDs are navigation hints. The task's native authority and the
/// user's chosen workspace are both required before offering file actions.
struct StudioToolResultView: View {
    let toolName: String
    let summary: String
    var outputContext: RunOutputReceiptContext? = nil
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.studioEditorWorkID) private var editorWorkID
    @State private var work: PersonalContentRecord?
    @State private var origin: WorkspaceProfessionalProject.Origin?
    @State private var destinations: [WorkspaceRecord] = []
    @State private var route: Route?
    @State private var error: String?
    @State private var showingDelivery = false
    @State private var busy = false
    @State private var delivery: StudioDelivery.Outcome?
    @State private var exported: URL?
    @State private var focusedEdit: FocusedEdit?

    private struct FocusedEdit: Identifiable {
        let id = UUID()
        let focus: StudioChangeFocus
    }
    private struct Route: Identifiable {
        let id = UUID()
        var work: PersonalContentRecord?
        var center: WorkspaceCenter?
        var path: String?
        var file: URL?
    }
    struct Result: Decodable {
        struct Record: Decodable { let id: UUID; let title: String? }
        let record: Record?
        let projectID: UUID?
        let title: String?
        let area: StudioDeliveryArea?
        let revision: String?
        let findings: [StudioDeliveryFinding]?
        let batchID: UUID?
        let draft: Bool?
        let fileCount: Int?
        let publishedFile: String?
        let totalFindings: Int?
        let changeFocus: StudioChangeFocus?
        let delivery: StudioDelivery.Outcome?
        var id: UUID? { projectID ?? record?.id }
        /// A packaged delivery batch (files/report/snapshot) or a published member.
        var hasBatchOutput: Bool { batchID != nil || (fileCount ?? 0) > 0 || publishedFile != nil }
        /// Findings that belong to a delivery area supported by this work.
        func review(for work: PersonalContentRecord) -> StudioDeliveryReview? {
            guard let area, let findings, !findings.isEmpty,
                  StudioDeliveryArea.choices(work.kind).contains(area) else { return nil }
            let request = StudioDeliveryRequest(projectID: work.id, area: area)
            return StudioDeliveryReview(request: request, revision: revision ?? "", findings: findings)
        }
        func presentation(workID: UUID, work: PersonalContentRecord?, editorWorkID: UUID?,
                          hasOrigin: Bool, chinese: Bool = FloeL10n.isChinese) -> StudioResultPresentation {
            StudioResultPresentation.make(
                workID: workID, editorWorkID: editorWorkID, workKind: work?.kind, hasOrigin: hasOrigin,
                hasChangeFocus: changeFocus != nil, hasBatchOutput: hasBatchOutput, isDraft: draft == true,
                hasFindings: work.flatMap { review(for: $0) } != nil, chinese: chinese)
        }
    }
    private var result: Result? {
        guard summary.utf8.count <= 100 * 1024 else { return nil }
        return try? JSONDecoder().decode(Result.self, from: Data(summary.utf8))
    }
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        if let result, let id = result.id {
            let presentation = result.presentation(workID: id, work: work, editorWorkID: editorWorkID,
                                                   hasOrigin: origin != nil)
            VStack(alignment: .leading, spacing: 6) {
                Label(work?.title ?? result.title ?? result.record?.title ?? t("作品", "Work"),
                      systemImage: work?.kind.systemImage ?? "doc").lineLimit(2)
                if let state = delivery ?? result.delivery {
                    Text(state.title).font(.caption).foregroundStyle(.secondary)
                }
                if let focus = result.changeFocus { Text(focus.summaryText).font(.caption).lineLimit(3) }
                if presentation.hasPrimaryActions || busy {
                    HStack(spacing: 8) {
                        if let work, work.kind != .meeting && work.kind != .game {
                            if presentation.showsOpenWork {
                                Button(presentation.openTitle) {
                                    route = Route(work: work)
                                }.accessibilityIdentifier("studio.result.open")
                            }
                            if presentation.showsOpenProject, let origin {
                                Button(t("打开工程", "Open project")) { open(origin) }
                                    .accessibilityIdentifier("studio.result.ide")
                            }
                            if presentation.showsMoreActions {
                                Menu {
                                    if origin == nil { destinationMenu(work, copy: false) }
                                    destinationMenu(work, copy: true)
                                    Button(t("导出工程", "Export project"), systemImage: "square.and.arrow.up") {
                                        perform { try await export(work) }
                                    }
                                } label: {
                                    Label(t("更多操作", "More actions"), systemImage: "ellipsis")
                                        .labelStyle(.iconOnly)
                                        .font(.system(size: 16, weight: .medium))
                                        .frame(width: 32, height: 32)
                                        .background(Color.secondary.opacity(0.12), in: Circle())
                                        .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("studio.result.actions")
                            }
                        } else if presentation.showsOpenWork {
                            Link(destination: FloeAppEntryRoute.work(id).url) {
                                Label(t("打开作品", "Open work"), systemImage: "arrow.up.forward.app")
                            }.accessibilityIdentifier("studio.result.open")
                        }
                        if busy { ProgressView() }
                    }.buttonStyle(.bordered).disabled(busy)
                }
                if let work, presentation.showsDelivery {
                    Button {
                        showingDelivery = true
                    } label: {
                        Label(presentation.deliveryTitle ?? t("检查与交付", "Review & deliver"), systemImage: "shippingbox")
                    }
                    .frame(minHeight: StudioCompactControlMetrics.visualSize, alignment: .leading)
                    .accessibilityIdentifier("studio.result.delivery")
                    .sheet(isPresented: $showingDelivery) {
                        StudioDeliveryPanel(record: work, initialArea: result.area, batchID: result.batchID)
                            // Delivery is a separate surface: an assistant
                            // opened from it must not inherit editor identity.
                            .environment(\.studioEditorWorkID, nil)
                    }
                }
                if let work, let review = deliveryReview(for: work) {
                    let ordered = review.findings.sorted { ($0.severity == .blocker ? 0 : 1) < ($1.severity == .blocker ? 0 : 1) }
                    ForEach(Array(ordered.prefix(3).enumerated()), id: \.offset) { entry in
                        let issue = entry.element
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: issue.severity == .blocker ? "exclamationmark.octagon" : "exclamationmark.triangle")
                                .foregroundStyle(issue.severity == .blocker ? Color.red : Color.orange)
                                .font(.caption)
                            Text(t(issue.zh, issue.en)).font(.caption).lineLimit(2)
                            Spacer(minLength: 4)
                            if let focus = StudioChangeFocus.delivery(issue: issue, review: review) {
                                Button(t("定位", "Locate")) { focusedEdit = FocusedEdit(focus: focus) }
                                    .font(.caption).buttonStyle(.borderless)
                                    .accessibilityIdentifier("studio.result.locateIssue")
                            }
                        }
                    }
                    if review.findings.count > 3 {
                        Button(t("查看全部 \(review.findings.count) 项问题", "Review all \(review.findings.count) issues")) {
                            showingDelivery = true
                        }.font(.caption).buttonStyle(.borderless)
                    }
                }
                if let error { Text(error).font(.caption).foregroundStyle(.secondary) }
            }
            .font(.subheadline)
            .task(id: outputContext) { await load(id) }
            .fullScreenCover(item: $route, onDismiss: {
                if let exported { try? FileManager.default.removeItem(at: exported.deletingLastPathComponent()) }
                exported = nil
                Task { delivery = await environment.studioDelivery.flush(id); await load(id) }
            }) { item in
                if let center = item.center, let path = item.path {
                    WorkspaceIDEView(initialRelativePath: path, center: center)
                } else if let record = item.work {
                    PersonalContentEditor(record: record, changeFocus: result.changeFocus)
                        .interactiveDismissDisabled()
                } else if let file = item.file {
                    StudioProjectShare(url: file)
                }
            }
            .fullScreenCover(item: $focusedEdit, onDismiss: {
                Task { delivery = await environment.studioDelivery.flush(id); await load(id) }
            }) { item in
                if let work {
                    PersonalContentEditor(record: work, changeFocus: item.focus)
                        .interactiveDismissDisabled()
                }
            }
        }
    }

    private func deliveryReview(for work: PersonalContentRecord) -> StudioDeliveryReview? {
        result?.review(for: work)
    }

    private func load(_ id: UUID) async {
        work = nil
        guard let context = outputContext, context.toolName == toolName,
              let run = try? await environment.runStore.run(id: context.runID),
              context.conversationID == nil || context.conversationID == run.conversationID,
              (try? await environment.studioCoordinator.access.get().canAccess(
                conversationID: run.conversationID, projectID: id, editing: true)) == true,
              let record = try? await PersonalContentService.shared.library().resolve(id).record else { return }
        let all = (try? await SQLiteWorkspaceStore(database: environment.database).workspaces()) ?? []
        guard !Task.isCancelled else { return }
        destinations = all.filter { $0.kind == .project && $0.activeTarget == .local }
        origin = WorkspaceProfessionalProject.origin(id).flatMap { candidate in
            destinations.contains { $0.id == candidate.workspaceID } ? candidate : nil
        }
        work = record
    }

    @ViewBuilder private func destinationMenu(_ work: PersonalContentRecord, copy: Bool) -> some View {
        Menu(copy ? t("另存副本", "Save a copy") : t("加入项目", "Add to project")) {
            if destinations.isEmpty {
                Text(t("请先在项目菜单添加本地文件夹", "Add a local folder in Projects first"))
            }
            ForEach(destinations) { owner in
                Button(owner.name) {
                    perform {
                        let center = try await workspace(owner.id)
                        let scope = try WorkspaceFileActionScope(center: center)
                        let record = try await PersonalContentService.shared.library().resolve(work.id).record
                        let name = copy ? record.title + "-" + UUID().uuidString.prefix(6) : record.title
                        let path = try await WorkspaceProfessionalProject.create(record, name: name, parent: "",
                            scope: scope, center: center, bindOriginal: !copy)
                        origin = WorkspaceProfessionalProject.origin(record.id)
                        route = Route(center: center, path: path)
                    }
                }
            }
        }
    }

    private func perform(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        error = nil; busy = true
        Task {
            defer { busy = false }
            do { try await action() }
            catch { self.error = error.localizedDescription }
        }
    }

    private func workspace(_ id: UUID) async throws -> WorkspaceCenter {
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        try await center.openWorkspace(id: id)
        guard center.currentWorkspace?.id == id, center.currentWorkspace?.kind == .project,
              center.currentWorkspace?.activeTarget == .local else { throw StudioDeliveryError.unavailable }
        return center
    }

    private func open(_ target: WorkspaceProfessionalProject.Origin) {
        perform {
            let center = try await workspace(target.workspaceID)
            guard let work, let live = WorkspaceProfessionalProject.origin(work.id),
                  live.workspaceID == target.workspaceID else { throw StudioDeliveryError.unavailable }
            route = Route(center: center, path: live.path)
        }
    }

    private func export(_ record: PersonalContentRecord) async throws {
        let folder = try PortableWorkArchive.staging()
        do {
            let format = ProfessionalFormat.output(record.kind)
            let name = try WorkspaceProfessionalProject.destination(name: record.title, parent: "", format: format)
            let file = folder.appendingPathComponent(name)
            if format == .portable {
                _ = try await PortableWorkOriginal.export(record, sourceID: record.id, target: file)
            } else {
                let snapshot = try await PersonalContentService.shared.projectSnapshot(record)
                try await personalPreviewOffMain { try snapshot.data.write(to: file, options: .withoutOverwriting) }
            }
            try Task.checkCancellation()
            exported = file
            route = Route(file: file)
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }
    static func title(for name: String) -> String {
        switch name {
        case "workspace.importOutput": IDELanguageRunText.t("复制到工作区", "Copy to workspace")
        case "studio.create": IDELanguageRunText.t("新建作品", "Create work")
        case "studio.list": IDELanguageRunText.t("查看作品", "List works")
        case "studio.read": IDELanguageRunText.t("读取作品", "Inspect work")
        case "studio.edit": IDELanguageRunText.t("编辑作品", "Edit work")
        case "studio.review": IDELanguageRunText.t("检查工程", "Review project")
        case "studio.copy": IDELanguageRunText.t("工程副本", "Project copy")
        case "studio.merge": IDELanguageRunText.t("合并工程修改", "Merge project changes")
        case "studio.repair": IDELanguageRunText.t("自动修复与复查", "Repair and recheck")
        case "studio.deliver": IDELanguageRunText.t("生成交付文件", "Package files")
        case "studio.deliveryStatus": IDELanguageRunText.t("查看交付状态", "Check delivery")
        case "studio.run": IDELanguageRunText.t("制作与导出", "Produce and export")
        case "studio.machining": IDELanguageRunText.t("CAD 加工", "CAD manufacturing")
        case "studio.simulation": IDELanguageRunText.t("仿真与动画", "Simulation & Animation")
        default: name
        }
    }
}
#endif
