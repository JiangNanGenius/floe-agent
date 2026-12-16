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

    private var format: ProfessionalFormat { .output(link ? selected?.kind ?? kind : kind) }
    private var title: String { IDELanguageRunText.t("专业工程", "Professional Project") }

    var body: some View {
        NavigationStack {
            Form {
                Picker(title, selection: $link) {
                    Text(IDELanguageRunText.t("新建工程", "New Project")).tag(false)
                    Text(IDELanguageRunText.t("从空间添加副本", "Copy from Space")).tag(true)
                }.pickerStyle(.segmented)
                if link {
                    if records.isEmpty {
                        Text(IDELanguageRunText.t("空间里还没有可关联的作品。", "There are no works to copy in Space."))
                    } else {
                        Picker(IDELanguageRunText.t("作品", "Work"), selection: $selected) {
                            Text(IDELanguageRunText.t("选择作品", "Choose a work")).tag(nil as PersonalContentRecord?)
                            ForEach(records) { record in
                                Label((record.folders + [record.title]).joined(separator: " / "), systemImage: record.kind.systemImage)
                                    .tag(Optional(record))
                            }
                        }.pickerStyle(.navigationLink)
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
            try WorkspaceProfessionalProject.preflight(name: name, parent: parent, format: format, scope: scope, center: center)
            let record: PersonalContentRecord
            if link {
                guard let selected else { throw PersonalContentError.missingDocument }
                record = try await PersonalContentService.shared.library().resolve(selected.id).record
            } else {
                record = try await PersonalContentService.shared.create(kind: kind, title: name.trimmingCharacters(in: .whitespacesAndNewlines))
                created = record
            }
            let path = try await WorkspaceProfessionalProject.create(record, name: name, parent: parent, scope: scope, center: center, bindOriginal: !link)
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
                    if let export {
                        ShareLink(item: export) { Label(IDELanguageRunText.t("分享工程文件", "Share Project File"), systemImage: "square.and.arrow.up") }
                    } else {
                        Button(IDELanguageRunText.t("导出工程", "Export Project")) {
                            Task { await prepareExport(project) }
                        }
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
        .onDisappear { discardExport() }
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
            if project.isRemote {
                let live = try await center.studioRead(request.relativePath, scope: request.scope)
                remoteSize = Int64(live.data.count)
                remoteDigest = live.digest
            } else {
                let live = try await WorkspaceFileDeletion.prepare(path: request.relativePath, scope: request.scope, center: center)
                remoteSize = live.metadata.size
                remoteDigest = live.metadata.sha256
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
            comparison = [fileLine, editedLine, syncedLine].joined(separator: "\n")
        } catch { failure = error.localizedDescription }
    }

    private func inspect(_ project: WorkspaceProfessionalProject) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { receipt = try await project.inspect(center: center) }
        catch { failure = error.localizedDescription }
    }

    private func prepareExport(_ project: WorkspaceProfessionalProject) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do { export = try await project.snapshotCopy(center: center) }
        catch { failure = error.localizedDescription }
    }

    private func open(withAssistant: Bool = false, detailsOnly: Bool = false, reloadOriginal: Bool = false) async {
        guard !busy, let scope else { return }
        busy = true; failure = nil; receipt = nil; discardExport()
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
#endif
