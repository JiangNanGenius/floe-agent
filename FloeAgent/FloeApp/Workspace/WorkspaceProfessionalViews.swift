// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI

/// The electronics editor already shows its local save state beside the
/// grid readout. Reserve space only when the original needs attention.
private struct ElectronicsOriginalStatus: View {
    @ObservedObject var session: StudioProjectSession

    var body: some View {
        if session.state != .saved || session.historyNotice != nil {
            StudioSaveLabel(session: session)
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
        }
    }
}

struct WorkspaceProfessionalComposer: View {
    @ObservedObject var center: WorkspaceCenter
    let parent: String
    let onOpen: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var scope: WorkspaceFileActionScope?
    @State private var records: [PersonalContentRecord] = []
    @State private var selected: PersonalContentRecord?
    @State private var kind: PersonalContentKind = .electronics
    @State private var name = ""
    @State private var error: String?
    @State private var busy = false
    @State private var link = false
    @State private var copy = false

    private var supportsOriginal: Bool {
        center.currentWorkspace?.kind == .project && center.currentWorkspace?.activeTarget == .local
    }
    private var format: ProfessionalFormat { .output(link ? selected?.kind ?? kind : kind) }
    private var title: String { IDELanguageRunText.t("专业工程", "Professional Project") }

    var body: some View {
        NavigationStack {
            Form {
                Picker(title, selection: $link) {
                    Text(IDELanguageRunText.t("新建工程", "New Project")).tag(false)
                    Text(IDELanguageRunText.t("从空间添加", "From Space")).tag(true)
                }.pickerStyle(.segmented)
                if link {
                    if records.isEmpty {
                        Text(IDELanguageRunText.t("空间里还没有作品。", "There are no works in Space."))
                    } else {
                        Picker(IDELanguageRunText.t("作品", "Work"), selection: $selected) {
                            Text(IDELanguageRunText.t("选择作品", "Choose a work")).tag(nil as PersonalContentRecord?)
                            ForEach(records) { record in
                                Label((record.folders + [record.title]).joined(separator: " / "), systemImage: record.kind.systemImage)
                                    .tag(Optional(record))
                            }
                        }.pickerStyle(.navigationLink)
                        if supportsOriginal {
                            Picker(IDELanguageRunText.t("添加方式", "Add as"), selection: $copy) {
                                Text(IDELanguageRunText.t("继续编辑原件", "Continue original")).tag(false)
                                Text(IDELanguageRunText.t("独立副本", "Independent copy")).tag(true)
                            }.pickerStyle(.segmented)
                        }
                        Text(copy ? IDELanguageRunText.t("副本单独编辑，保留原作品和助手。", "Changes to the copy stay separate from the original and its assistant.")
                                  : IDELanguageRunText.t("在项目和空间中编辑同一份作品。", "Edit the same work in the project and in Space."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                } else {
                    Picker(IDELanguageRunText.t("编辑器", "Editor"), selection: $kind) {
                        ForEach(PersonalContentKind.creationKinds + [.game], id: \.self) { item in
                            Label(item.title, systemImage: item.systemImage).tag(item)
                        }
                    }.accessibilityIdentifier("studio.project.kind")
                }
                Section {
                    TextField(IDELanguageRunText.t("工程名称", "Project name"), text: $name)
                        .accessibilityIdentifier("studio.project.name")
                    if let path = try? WorkspaceProfessionalProject.destination(name: name, parent: parent, format: format) {
                        Text(path).font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    Text(IDELanguageRunText.t("工程文件包含作品和素材。编辑时自动保存，点完成核验原件。", "The project includes your work and assets. Edits save automatically. Done verifies the original."))
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(IDELanguageRunText.t("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(IDELanguageRunText.t("添加", "Add")) { Task { await add() } }
                        .accessibilityIdentifier("studio.project.add")
                        .disabled(scope == nil || (link && selected == nil) || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .onChange(of: selected) { _, value in if let value { name = value.title } }
            .onChange(of: link) { _, value in name = value ? selected?.title ?? "" : ""; error = nil }
            .disabled(busy).interactiveDismissDisabled(busy)
            .overlay { if busy { ProgressView() } }
            .task {
                do {
                    scope = try WorkspaceFileActionScope(center: center)
                    copy = !supportsOriginal
                    records = try await PersonalContentService.shared.library().records().filter { !$0.needsRecovery }
                } catch { self.error = error.localizedDescription }
            }
        }
    }

    private func add() async {
        guard let scope, !busy else { return }
        busy = true
        defer { busy = false }
        var created: PersonalContentRecord?
        do {
            if link, !copy, let selected {
                if let origin = WorkspaceProfessionalProject.origin(selected.id) {
                    guard origin.workspaceID == scope.workspaceID else { throw StudioDeliveryError.alreadyLinked }
                    _ = try await WorkspaceProfessionalProject.bound(selected.id, origin: origin, center: center)
                    dismiss()
                    onOpen(origin.path)
                    return
                }
                guard center.currentWorkspace?.kind == .project, center.currentWorkspace?.activeTarget == .local else {
                    throw StudioDeliveryError.unavailable
                }
            }
            try WorkspaceProfessionalProject.preflight(name: name, parent: parent, format: format, scope: scope, center: center)
            let record: PersonalContentRecord
            if link {
                guard let selected else { throw PersonalContentError.missingDocument }
                record = try await PersonalContentService.shared.library().resolve(selected.id).record
            } else {
                record = try await PersonalContentService.shared.create(kind: kind, title: name.trimmingCharacters(in: .whitespacesAndNewlines))
                created = record
            }
            let path = try await WorkspaceProfessionalProject.create(record, name: name, parent: parent, scope: scope, center: center, bindOriginal: !link || !copy)
            dismiss()
            onOpen(path)
        } catch {
            self.error = error.localizedDescription + (created == nil ? "" : IDELanguageRunText.t(" 新作品已保留在空间。", " Your new work is in Space."))
        }
    }
}

struct WorkspaceProfessionalView: View {
    let path: String
    let format: ProfessionalFormat
    @ObservedObject var center: WorkspaceCenter
    let autoOpen: Bool
    @State private var scope: WorkspaceFileActionScope?
    @State private var project: WorkspaceProfessionalProject?
    @State private var deliveryProject: PersonalContentRecord?
    @State private var presented: PersonalContentRecord?
    @State private var busy = false
    @State private var failure: String?
    @State private var opened = false
    @State private var assistant = false
    @State private var session: StudioProjectSession?
    @State private var importRequired = false
    @State private var receipt: String?
    @State private var models: WorkspaceProfessionalProject.ModelCheck?
    @State private var sharing = false
    @State private var history: [StudioProjectHistory.Version] = []
    @State private var export: URL?
    @State private var comparison: StudioComparisonRoute?
    @State private var comparisonMeta: [String] = []
    @State private var copyContinuation: StudioCopyRoute?
    @State private var savedCopyPath: String?
    var requestAssistant = false
    var showProjectDetails = false
    var showsCloseButton = false
    @Environment(\.dismiss) private var dismiss

    private var kind: PersonalContentKind? { project?.record.kind ?? format.kind }
    private var detail: String {
        if let failure { return failure }
        switch format {
        case .building: return IDELanguageRunText.t("在空间编辑副本，原建筑包保持不变。", "Edit a copy in Space. The building package stays unchanged.")
        default: return IDELanguageRunText.t("编辑时自动保存，完成时核验原文件。", "Edits save automatically. Done verifies the original file.")
        }
    }
    var body: some View {
        ContentUnavailableView {
            Label((path as NSString).lastPathComponent, systemImage: kind?.systemImage ?? "link")
        } description: {
            Text(detail)
        } actions: {
            if busy { ProgressView() }
            else if importRequired {
                Button(IDELanguageRunText.t("导入空间副本", "Import a Copy into Space")) {
                    Task { await importCopy() }
                }.buttonStyle(.borderedProminent)
            } else {
                if let session {
                    StudioSaveLabel(session: session)
                    if session.state == .conflict {
                        Button(IDELanguageRunText.t("比较两个版本", "Compare Versions")) {
                            Task { await compare(session.project) }
                        }
                        Button(IDELanguageRunText.t("重新载入原件", "Reload Original")) {
                            Task { await open(reloadOriginal: true) }
                        }
                    }
                }
                Button(format == .building ? IDELanguageRunText.t("打开副本", "Open Copy") : IDELanguageRunText.t("打开编辑器", "Open Editor")) {
                    Task { await open() }
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("studio.project.open")
                if format != .building || project != nil {
                    Button(IDELanguageRunText.t("打开作品助手", "Open Assistant")) {
                        Task { await open(withAssistant: true) }
                    }.accessibilityIdentifier("studio.project.assistant")
                }
                if let project, format != .building {
                    if !StudioDeliveryArea.choices(project.record.kind).isEmpty {
                        Button(IDELanguageRunText.t("检查与交付", "Review & deliver"), systemImage: "shippingbox") {
                            deliveryProject = project.record
                        }
                        .accessibilityIdentifier("studio.project.delivery")
                        .sheet(item: $deliveryProject, onDismiss: { Task { await save() } }) { record in
                            StudioDeliveryPanel(record: record)
                        }
                    }
                    Button(IDELanguageRunText.t("检查工程资源", "Check Project Resources")) {
                        Task { await inspect(project) }
                    }
                    if let models, !models.missing.isEmpty {
                        Button(IDELanguageRunText.t("修复缺失模型", "Repair missing models")) {
                            Task { await inspect(project, repair: models) }
                        }
                    }
                    Button {
                        Task { await prepareExport(project) }
                    } label: {
                        Label(IDELanguageRunText.t("导出工程", "Export Project"), systemImage: "square.and.arrow.up")
                    }
                    Button(IDELanguageRunText.t("将工作副本另存为新工程", "Save Working Copy as New Project")) {
                        Task { await saveCopy(project, openAssistant: false) }
                    }
                    if !project.isRemote {
                        Button(IDELanguageRunText.t("保存恢复点", "Save Recovery Point")) {
                            Task { await rebuildRecoveryPoint(project) }
                        }
                        .accessibilityIdentifier("studio.project.saveRecoveryPoint")
                        if !history.isEmpty {
                            Menu(IDELanguageRunText.t("从历史版本恢复副本", "Restore a Version as a Copy")) {
                                ForEach(history) { version in
                                    Button(historyLabel(version, project: project)) {
                                        Task { await restore(version, project) }
                                    }
                                }
                            }
                        }
                    }
                    if let savedCopyPath {
                        Button(IDELanguageRunText.t("打开刚保存的副本", "Open Saved Copy")) {
                            copyContinuation = StudioCopyRoute(path: savedCopyPath, format: format, openAssistant: false)
                        }
                        Button(IDELanguageRunText.t("在副本中继续（独立助手）", "Continue in Copy (Separate Assistant)")) {
                            copyContinuation = StudioCopyRoute(path: savedCopyPath, format: format, openAssistant: true)
                        }
                        .accessibilityIdentifier("studio.project.continueInCopy")
                    }
                    if let receipt { Text(receipt).font(.footnote).textSelection(.enabled) }
                }
            }
        }
        .toolbar {
            if showsCloseButton {
                ToolbarItem(placement: .cancellationAction) {
                    Button(IDELanguageRunText.t("关闭", "Close")) { dismiss() }
                }
            }
        }
        .task {
            guard !opened else { return }
            opened = true
            do { scope = try WorkspaceFileActionScope(center: center) }
            catch { failure = error.localizedDescription; return }
            if showProjectDetails { await open(detailsOnly: true); return }
            if (autoOpen && format != .building) || requestAssistant { await open(withAssistant: requestAssistant) }
        }
        .sheet(isPresented: $sharing, onDismiss: discardExport) {
            if let export { StudioProjectShare(url: export) }
        }
        .onDisappear { if !sharing { discardExport() } }
        .sheet(item: $comparison) { route in
            StudioComparisonSheet(report: route.report, meta: comparisonMeta,
                                  canResolve: session?.state == .conflict,
                                  onSaveCopy: {
                                      comparison = nil
                                      if let project { Task { await saveCopy(project, openAssistant: false) } }
                                  },
                                  onReload: {
                                      comparison = nil
                                      Task { await open(reloadOriginal: true) }
                                  })
        }
        .sheet(item: $copyContinuation) { route in
            NavigationStack {
                WorkspaceProfessionalView(path: route.path, format: route.format, center: center,
                                          autoOpen: true, requestAssistant: route.openAssistant, showsCloseButton: true)
            }
        }
        .fullScreenCover(item: $presented, onDismiss: { Task { await save() } }) { record in
            Group {
                if record.kind == .game {
                    GameProjectSpaceScreen(record: record, opensAssistantOnLoad: assistant)
                } else {
                    PersonalContentEditor(record: record, opensAssistantOnLoad: assistant)
                }
            }
            .interactiveDismissDisabled()
            .safeAreaInset(edge: .bottom, alignment: .trailing, spacing: 0) {
                if record.kind == .electronics, let session {
                    ElectronicsOriginalStatus(session: session)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if record.kind != .electronics, let session {
                    StudioSaveLabel(session: session).padding(.trailing, 12)
                        .padding(.bottom, session.state == .saved ? 4 : 12)
                        .opacity(session.state == .saved ? 0.78 : 1)
                }
            }
            .task(id: record.id) {
                guard let session else { return }
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(4)) } catch { return }
                    await session.probe()
                }
            }
        }
    }

    private func discardExport() {
        if let export { try? FileManager.default.removeItem(at: export.deletingLastPathComponent()) }
        export = nil
    }

    private func compare(_ project: WorkspaceProfessionalProject) async {
        guard !busy else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let request = project.request
            let remoteSize: Int64
            let remoteDigest: String
            let originalBytes: Data?
            var readNote: String?
            if project.isRemote {
                let live = try await center.studioRead(request.relativePath, scope: request.scope)
                remoteSize = Int64(live.data.count)
                remoteDigest = live.digest
                originalBytes = live.data
            } else {
                let live = try await WorkspaceFileDeletion.prepare(path: request.relativePath, scope: request.scope, center: center)
                remoteSize = live.metadata.size
                remoteDigest = live.metadata.sha256
                do {
                    originalBytes = try await WorkspaceProfessionalProject.bytes(live, limit: StudioConflictComparator.byteLimit)
                } catch {
                    try Task.checkCancellation()
                    originalBytes = nil
                    readNote = StudioHistoryCaptureStatus.describe(error)
                }
            }
            let local = try await project.snapshotCopy(center: center)
            defer { try? FileManager.default.removeItem(at: local.deletingLastPathComponent()) }
            let localSize = try local.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let localRevision = try await project.revision()
            let original = ByteCountFormatter.string(fromByteCount: remoteSize, countStyle: .file)
            let working = ByteCountFormatter.string(fromByteCount: Int64(localSize), countStyle: .file)
            let originalChanged = remoteDigest != project.binding.digest
            var meta = [
                IDELanguageRunText.t("原件", "Original") + " · \(original) · \(remoteDigest.prefix(10))"
                    + (originalChanged ? IDELanguageRunText.t("（已被外部修改）", " (changed externally)") : ""),
                IDELanguageRunText.t("工作副本", "Working copy") + " · \(working) · \(localRevision.prefix(12))",
                IDELanguageRunText.t("上次同步", "Last synced") + " · \(project.binding.revision.prefix(12)) · \(project.binding.digest.prefix(10))",
            ]
            let report: StudioConflictComparison
            if let originalBytes {
                let kind = project.record.kind
                report = try await personalPreviewOffMain {
                    try WorkspaceProfessionalProject.comparison(original: originalBytes, working: local, kind: kind)
                }
            } else {
                let reason = readNote ?? IDELanguageRunText.t("原件无法读取。", "The original couldn't be read.")
                report = .unsupported(IDELanguageRunText.t(
                    "无法逐项比较：\(reason)",
                    "Itemized comparison unavailable: \(reason)"))
            }
            try request.scope.validate(center)
            if originalChanged, report.isItemized, report.lines.isEmpty, report.notes.isEmpty {
                meta.append(IDELanguageRunText.t("两个版本字节内容一致，仅保存元数据不同。",
                                                 "Both versions have identical bytes; only save metadata differs."))
            }
            comparisonMeta = meta
            comparison = StudioComparisonRoute(report: report)
        } catch { failure = error.localizedDescription }
    }

    private func inspect(_ project: WorkspaceProfessionalProject, repair: WorkspaceProfessionalProject.ModelCheck? = nil) async {
        guard !busy else { return }
        busy = true; failure = nil; models = nil; receipt = nil
        defer { busy = false }
        do {
            if project.record.kind == .electronics {
                if let repair { models = try await project.repairModels(repair, center: center) }
                else { models = try await project.checkModels(center: center) }
                receipt = models?.message
            } else { receipt = try await project.inspect(center: center) }
        } catch { failure = error.localizedDescription }
    }

    private func prepareExport(_ project: WorkspaceProfessionalProject) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            failure = nil
            discardExport()
            export = try await project.snapshotCopy(center: center)
            try Task.checkCancellation()
            sharing = true
        } catch { discardExport(); failure = error.localizedDescription }
    }

    private func open(withAssistant: Bool = false, detailsOnly: Bool = false, reloadOriginal: Bool = false) async {
        guard !busy, let scope else { return }
        busy = true; failure = nil; receipt = nil; models = nil; discardExport()
        defer { busy = false }
        do {
            let result = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope,
                                                                      reloadOriginal: reloadOriginal)
            try Task.checkCancellation()
            try scope.validate(center)
            if format != .building {
                let owner = try center.attachStudio(result)
                guard !owner.presenting else { throw PersonalFileActionError.busy }
                let needsReview = owner.state == .conflict && session !== owner
                session = owner
                if detailsOnly || needsReview {
                    project = owner.project
                    let id = owner.project.record.id
                    history = (try? await personalPreviewOffMain { try StudioProjectHistory.versions(id) }) ?? []
                    return
                }
                owner.begin()
            }
            project = session?.project ?? result
            assistant = withAssistant
            presented = result.record
        } catch StudioSyncError.copyRequired {
            importRequired = true
            failure = StudioSyncError.copyRequired.localizedDescription
        } catch { failure = error.localizedDescription }
    }

    private func importCopy() async {
        guard !busy, let scope else { return }
        busy = true
        defer { busy = false }
        do {
            let record = try await WorkspaceProfessionalProject.importCopy(path, scope: scope, center: center)
            try scope.validate(center)
            session = nil
            project = nil
            assistant = requestAssistant
            presented = record
        } catch { failure = error.localizedDescription }
    }

    private func historyLabel(_ version: StudioProjectHistory.Version, project: WorkspaceProfessionalProject) -> String {
        let size = ByteCountFormatter.string(fromByteCount: Int64(version.size), countStyle: .file)
        var label = version.date.formatted(date: .abbreviated, time: .shortened) + " · " + size
        if version.matchesLastSaved(digest: project.binding.digest, revision: project.binding.revision) {
            label += IDELanguageRunText.t(" · 上次保存", " · Last saved")
        }
        if let path = version.relativePath, path != project.request.relativePath {
            label += IDELanguageRunText.t(" · 改名前", " · Before rename")
        }
        return label
    }

    private func rebuildRecoveryPoint(_ project: WorkspaceProfessionalProject) async {
        guard !busy, let session else { return }
        busy = true; failure = nil; receipt = nil
        defer { busy = false }
        do {
            let result = try await session.rebuildRecoveryPoint()
            try project.request.scope.validate(center)
            let id = project.record.id
            history = try await personalPreviewOffMain { try StudioProjectHistory.versions(id) }
            switch result {
            case .captured:
                receipt = IDELanguageRunText.t("已保存恢复点，对应当前已写入原件的修订。",
                                               "Recovery point saved for the revision currently written to the original.")
            case .alreadySaved:
                receipt = IDELanguageRunText.t("当前修订的恢复点已存在，无需重复创建。",
                                               "A recovery point for this revision already exists.")
            case .overLimit(let size, let limit):
                receipt = StudioHistoryCaptureStatus.overLimit(size: size, limit: limit).notice
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func saveCopy(_ project: WorkspaceProfessionalProject, openAssistant: Bool) async {
        guard !busy, let scope else { return }
        busy = true; failure = nil; receipt = nil
        defer { busy = false }
        do {
            if let session, !project.isRemote {
                await session.flush()
            }
            let stem = (project.request.name as NSString).deletingPathExtension
            let name = stem + "-" + UUID().uuidString.prefix(6)
            let parent = project.isRemote ? "" : (project.request.relativePath as NSString).deletingLastPathComponent
            let saved = try await WorkspaceProfessionalProject.create(
                project.record, name: name, parent: parent, scope: scope, center: center, bindOriginal: false)
            try scope.validate(center)
            savedCopyPath = saved
            let keptBoth = session?.state == .conflict
            receipt = (keptBoth
                       ? IDELanguageRunText.t("已保留两个版本，原工程未改动。副本：",
                                              "Both versions kept; the original is unchanged. Copy: ")
                       : IDELanguageRunText.t("已另存为 ", "Saved as ")) + saved
            if openAssistant {
                copyContinuation = StudioCopyRoute(path: saved, format: format, openAssistant: true)
            }
        } catch { failure = error.localizedDescription }
    }

    private func restore(_ version: StudioProjectHistory.Version, _ project: WorkspaceProfessionalProject) async {
        guard !busy else { return }
        busy = true; failure = nil; receipt = nil
        defer { busy = false }
        do {
            let saved = try await StudioProjectHistory.recover(version, project: project, center: center)
            try project.request.scope.validate(center)
            savedCopyPath = saved
            receipt = IDELanguageRunText.t("已从恢复点另存副本（原工程未改动）：",
                                           "Saved a copy from the recovery point (original unchanged): ") + saved
        } catch { failure = error.localizedDescription }
    }

    private func save() async {
        guard let session else { return }
        busy = true
        defer { busy = false }
        await session.end()
        let id = session.project.record.id
        history = (try? await personalPreviewOffMain { try StudioProjectHistory.versions(id) }) ?? []
        if session.state != .saved {
            failure = IDELanguageRunText.t("未写回工程，编辑内容保留在空间。", "File not updated. Your edits are in Space.") + "\n" + (session.detail ?? session.state.title)
        }
    }
}
struct StudioProjectShare: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Scrollable, selectable comparison sheet sized for iPad. Keeps itemized
/// changes, unsupported reasons and summary-only notes visibly distinct.
private struct StudioComparisonSheet: View {
    let report: StudioConflictComparison
    let meta: [String]
    let canResolve: Bool
    let onSaveCopy: () -> Void
    let onReload: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var statusText: String {
        switch report.availability {
        case .unsupported(let reason):
            return reason
        case .itemized:
            if !report.lines.isEmpty {
                return IDELanguageRunText.t("逐项差异（原件 → 工作副本）", "Itemized changes (original → working copy)")
            }
            return IDELanguageRunText.t("没有可逐项列出的参数或对象差异。",
                                        "No itemized parameter or object differences.")
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(meta, id: \.self) { line in
                            Text(line).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .textSelection(.enabled)
                    Divider()
                    Text(statusText)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(report.isItemized ? .primary : .secondary)
                    if !report.lines.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(Array(report.lines.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.system(.footnote, design: .monospaced))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .textSelection(.enabled)
                    }
                    if report.totalChanges > report.lines.count {
                        Text(IDELanguageRunText.t("另有 \(report.totalChanges - report.lines.count) 项变化未展开。",
                                                  "\(report.totalChanges - report.lines.count) more changes not shown."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    ForEach(report.notes, id: \.self) { note in
                        Label(note, systemImage: "info.circle")
                            .font(.footnote).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if canResolve {
                        Text(IDELanguageRunText.t("两个版本均已保留。另存副本不会改动原工程；重新载入原件会放弃空间工作副本中的未保存修改。",
                                                  "Both versions are kept. Saving a copy leaves the original unchanged; reloading the original discards unsaved Space working-copy edits."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle(IDELanguageRunText.t("版本比较", "Compare Versions"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(IDELanguageRunText.t("关闭", "Close")) { dismiss() }
                }
                if canResolve {
                    ToolbarItem(placement: .bottomBar) {
                        Button(IDELanguageRunText.t("另存副本", "Save a Copy"), action: onSaveCopy)
                    }
                    ToolbarItem(placement: .bottomBar) {
                        Button(IDELanguageRunText.t("重新载入原件", "Reload Original"), role: .destructive, action: onReload)
                    }
                }
            }
        }
        .frame(minWidth: horizontalSizeClass == .regular ? 420 : nil, minHeight: 360)
    }
}
#endif
