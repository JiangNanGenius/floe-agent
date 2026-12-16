// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeCAD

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

    private var format: ProfessionalFormat { link ? .link : .output(kind) }
    private var nativeCAD: Bool { !link && (kind == .cad2D || kind == .cad3D) }
    private var title: String { IDELanguageRunText.t("专业工程", "Professional Project") }

    var body: some View {
        NavigationStack {
            Form {
                Picker(title, selection: $link) {
                    Text(IDELanguageRunText.t("新建工程", "New Project")).tag(false)
                    Text(IDELanguageRunText.t("关联空间作品", "Link from Space")).tag(true)
                }.pickerStyle(.segmented)
                if link {
                    if records.isEmpty {
                        Text(IDELanguageRunText.t("空间里还没有可关联的作品。", "There are no works to link in Space."))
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
                        Text(nativeCAD ? (path as NSString).deletingPathExtension + ".floecad" : path).font(.footnote).foregroundStyle(.secondary)
                    }
                } footer: {
                    if nativeCAD {
                        Text(IDELanguageRunText.t("CAD 工程包保存在当前项目中，可从建模工具进入切片和加工。", "The CAD package stays in the project. Open slicing and machining from the modeling tools."))
                    } else if format == .link {
                        Text(IDELanguageRunText.t("本机快捷方式。原件和助手保留在空间，复制这个文件不会带走作品。", "Local shortcut. The original and its assistant stay in Space. Copying this file does not transfer the work."))
                    } else {
                        Text(IDELanguageRunText.t("可携带的工程文件。完成编辑时写回项目，空间保留工作副本。", "Portable project file. Done updates the file and keeps a working copy in Space."))
                    }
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
            if nativeCAD {
                try scope.validate(center)
                let tree = FileTreeViewModel(center: center)
                let path = try await tree.createNativeCADDocument(parent: parent, name: name)
                try scope.validate(center)
                if kind == .cad2D {
                    guard let service = center.fileService else { throw WorkspaceFileDeletionError.changed }
                    let document = try await FloeCADDocument.open(at: service.guardResolver.resolve(path))
                    defer { document.close() }
                    document.activate2DWorkspace()
                    let outcome = await document.save()
                    guard outcome.succeeded else { throw PersonalContentError.storageUnavailable }
                    try scope.validate(center)
                }
                dismiss()
                onOpen(path)
                return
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
            let path = try await WorkspaceProfessionalProject.create(record, name: name, parent: parent, scope: scope, center: center, link: link)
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

    private var kind: PersonalContentKind? { project?.record.kind ?? format.kind }
    private var detail: String {
        if let failure { return failure }
        switch format {
        case .building: return IDELanguageRunText.t("在空间编辑副本，原建筑包保持不变。", "Edit a copy in Space. The building package stays unchanged.")
        case .link: return IDELanguageRunText.t("本机快捷方式，编辑会保存到空间里的原件。", "Local shortcut. Changes are saved to the original in Space.")
        default: return IDELanguageRunText.t("完成编辑时写回工程文件，空间保留工作副本。", "Done updates the project file and keeps a working copy in Space.")
        }
    }
    var body: some View {
        ContentUnavailableView {
            Label((path as NSString).lastPathComponent, systemImage: kind?.systemImage ?? "link")
        } description: {
            Text(detail)
        } actions: {
            if busy { ProgressView() }
            else {
                Button(format == .building ? IDELanguageRunText.t("打开副本", "Open Copy") : IDELanguageRunText.t("打开编辑器", "Open Editor")) {
                    Task { await open() }
                }.buttonStyle(.borderedProminent).accessibilityIdentifier("studio.project.open")
                if format.kind != nil || project != nil {
                    Button(IDELanguageRunText.t("打开作品助手", "Open Assistant")) {
                        Task { await open(withAssistant: true) }
                    }.accessibilityIdentifier("studio.project.assistant")
                }
            }
        }
        .task {
            guard !opened else { return }
            opened = true
            do { scope = try WorkspaceFileActionScope(center: center) }
            catch { failure = error.localizedDescription; return }
            if autoOpen && format != .building { await open() }
        }
        .fullScreenCover(item: $presented, onDismiss: { Task { await save() } }) { record in
            PersonalContentEditor(record: record, opensAssistantOnLoad: assistant)
                .interactiveDismissDisabled()
        }
    }

    private func open(withAssistant: Bool = false) async {
        guard !busy, let scope else { return }
        busy = true; failure = nil
        defer { busy = false }
        do {
            let result = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
            try Task.checkCancellation()
            try scope.validate(center)
            project = result
            assistant = withAssistant
            presented = result.record
        } catch { failure = error.localizedDescription }
    }

    private func save() async {
        guard let project else { return }
        busy = true
        defer { busy = false }
        do { try await project.save(center: center) }
        catch {
            failure = IDELanguageRunText.t("未写回工程，编辑内容保留在空间。", "File not updated. Your edits are in Space.") + "\n" + error.localizedDescription
        }
    }
}
#endif
