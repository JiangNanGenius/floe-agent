// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI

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
    @State private var comparison: String?
    var requestAssistant = false
    var showProjectDetails = false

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
                        Task { await saveCopy(project) }
                    }
                    if !history.isEmpty {
                        Menu(IDELanguageRunText.t("从历史版本恢复副本", "Restore a Version as a Copy")) {
                            ForEach(history) { version in
                                Button(version.date.formatted(date: .abbreviated, time: .standard) + " · " +
                                       ByteCountFormatter.string(fromByteCount: Int64(version.size), countStyle: .file)) {
                                    Task { await restore(version, project) }
                                }
                            }
                        }
                    }
                    if let receipt { Text(receipt).font(.footnote) }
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
        .alert(IDELanguageRunText.t("版本比较", "Compare Versions"), isPresented: Binding(
            get: { comparison != nil }, set: { if !$0 { comparison = nil } }
        )) {
            Button(IDELanguageRunText.t("关闭", "Close"), role: .cancel) {}
        } message: { Text(comparison ?? "") }
        .fullScreenCover(item: $presented, onDismiss: { Task { await save() } }) { record in
            Group {
                if record.kind == .game {
                    GameProjectSpaceScreen(record: record, opensAssistantOnLoad: assistant)
                } else {
                    PersonalContentEditor(record: record, opensAssistantOnLoad: assistant)
                }
            }
            .interactiveDismissDisabled()
            .overlay(alignment: .bottomTrailing) {
                if let session {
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
        busy = true
        defer { busy = false }
        do {
            let request = project.request
            let remoteSize: Int64
            let remoteDigest: String
            let originalBytes: Data?
            if project.isRemote {
                let live = try await center.studioRead(request.relativePath, scope: request.scope)
                remoteSize = Int64(live.data.count)
                remoteDigest = live.digest
                originalBytes = live.data
            } else {
                let live = try await WorkspaceFileDeletion.prepare(path: request.relativePath, scope: request.scope, center: center)
                remoteSize = live.metadata.size
                remoteDigest = live.metadata.sha256
                originalBytes = try? await WorkspaceProfessionalProject.bytes(live, limit: 32 << 20)
            }
            let local = try await project.snapshotCopy(center: center)
            defer { try? FileManager.default.removeItem(at: local.deletingLastPathComponent()) }
            let localSize = try local.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let localRevision = try await project.revision()
            let original = ByteCountFormatter.string(fromByteCount: remoteSize, countStyle: .file)
            let working = ByteCountFormatter.string(fromByteCount: Int64(localSize), countStyle: .file)
            let fileLine = IDELanguageRunText.t("原件", "Original") + " · \(original) · \(remoteDigest.prefix(10))"
            let editedLine = IDELanguageRunText.t("工作副本", "Working copy") + " · \(working) · \(localRevision.prefix(12))"
            let syncedLine = IDELanguageRunText.t("上次同步", "Last synced") + " · \(project.binding.digest.prefix(10))"
            var lines = [fileLine, editedLine, syncedLine]
            let kind = project.record.kind
            if let originalBytes, let changes = try? await personalPreviewOffMain({
                try WorkspaceProfessionalProject.differences(original: originalBytes, working: local, kind: kind)
            }), !changes.isEmpty {
                lines.insert(contentsOf: changes.prefix(8), at: 0)
                if changes.count > 8 {
                    lines.insert(IDELanguageRunText.t("另有 \(changes.count - 8) 项变化", "\(changes.count - 8) more changes"), at: 8)
                }
            } else if remoteDigest != project.binding.digest {
                lines.insert(IDELanguageRunText.t("原件已更改，无法逐项比较。", "The original changed. Itemized comparison unavailable."), at: 0)
            }
            try request.scope.validate(center)
            comparison = lines.joined(separator: "\n")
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

    private func saveCopy(_ project: WorkspaceProfessionalProject) async {
        guard !busy, let scope else { return }
        busy = true
        defer { busy = false }
        do {
            let stem = (project.request.name as NSString).deletingPathExtension
            let name = stem + "-" + UUID().uuidString.prefix(6)
            let parent = project.isRemote ? "" : (project.request.relativePath as NSString).deletingLastPathComponent
            let saved = try await WorkspaceProfessionalProject.create(project.record, name: name, parent: parent, scope: scope, center: center, bindOriginal: false)
            receipt = IDELanguageRunText.t("已另存为 ", "Saved as ") + saved
        } catch { failure = error.localizedDescription }
    }

    private func restore(_ version: StudioProjectHistory.Version, _ project: WorkspaceProfessionalProject) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let saved = try await StudioProjectHistory.recover(version, project: project, center: center)
            receipt = IDELanguageRunText.t("已另存为 ", "Saved as ") + saved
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
#endif
