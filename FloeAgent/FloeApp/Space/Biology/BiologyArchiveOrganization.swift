// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeBiologyCore
import FloeBiologyEngine

/// File organization, descriptive annotations and historical provenance only.
/// No laboratory workflows, experiment steps or protocol guidance live here.
nonisolated struct BiologyFileEntry: Sendable, Equatable, Identifiable {
    let assetID: UUID
    let title: String
    let kind: String
    let format: String
    let revision: UInt64
    let byteCount: Int
    let sha256: String
    let isFileBacked: Bool
    let environmentID: String?
    let origin: String
    let sourceAssetID: UUID?
    let sourceRunID: UUID?
    let annotationCount: Int
    let hasSavedSelection: Bool
    let warnings: [String]
    var id: UUID { assetID }
}

nonisolated struct BiologyAnnotationEntry: Sendable, Equatable, Identifiable {
    let assetID: UUID
    let assetTitle: String
    let assetRevision: UInt64
    let recordIndex: Int
    let recordName: String
    let sequenceLength: Int
    let annotation: SequenceAnnotation
    let savedSelection: String?
    var id: UUID { annotation.id }
}

nonisolated struct BiologyProvenanceNode: Sendable, Equatable, Identifiable {
    let assetID: UUID
    let title: String
    let kind: String
    let sha256: String
    let sourceAssetID: UUID?
    let sourceRunID: UUID?
    let run: BiologyRun?
    let receipt: BiologyMutationReceipt?
    var id: UUID { assetID }
}

nonisolated struct BiologyRevisionSummary: Sendable, Equatable, Identifiable {
    let revision: UInt64
    let modifiedAt: Date
    let title: String
    let digest: String
    let assetCount: Int
    let runCount: Int
    let notesLength: Int
    let addedAssets: [String]
    let removedAssets: [String]
    let modifiedAssets: [String]
    let addedRunCount: Int
    let notesChanged: Bool
    var id: UInt64 { revision }
}

nonisolated struct BiologyOrganizationManifest: Encodable, Sendable {
    let format = "org.floe.biology.file-organization"
    let version = 1
    let projectID: UUID
    let projectRevision: UInt64
    let title: String
    let files: [File]
    let chemistryLinks: [String]
    struct File: Encodable, Sendable {
        let assetID: UUID
        let title: String
        let kind: String
        let format: String
        let revision: UInt64
        let byteCount: Int
        let sha256: String
        let isFileBacked: Bool
        let environmentID: String?
        let provenance: [String: String]
        let annotationCount: Int
    }
}

nonisolated enum BiologyOrganizationEngine {
    static func fileEntries(in project: BiologyProject) -> [BiologyFileEntry] {
        project.assets.map { asset in
            let provenance = asset.provenance
            let sourceAsset = provenance["sourceAsset"].flatMap(UUID.init(uuidString:))
            let sourceRun = provenance["sourceRun"].flatMap(UUID.init(uuidString:))
            let annotations: Int
            if case .sequence(let records) = asset.payload { annotations = records.reduce(0) { $0 + $1.annotations.count } }
            else { annotations = 0 }
            return BiologyFileEntry(assetID: asset.id, title: asset.title, kind: asset.kind.rawValue,
                format: asset.originalFormat, revision: asset.revision,
                byteCount: asset.fileReference.map { Int($0.byteCount) } ?? asset.originalData.count,
                sha256: asset.fileReference?.sha256 ?? BiologyProjectStore.digest(asset.originalData),
                isFileBacked: asset.fileReference != nil, environmentID: asset.fileReference?.environmentID,
                origin: sourceAsset != nil ? "derived" : (provenance["origin"] ?? "imported"),
                sourceAssetID: sourceAsset, sourceRunID: sourceRun, annotationCount: annotations,
                hasSavedSelection: project.selections?[asset.id.uuidString]?.object?.isEmpty == false,
                warnings: asset.warnings)
        }
    }

    static func annotationEntries(in project: BiologyProject) -> [BiologyAnnotationEntry] {
        var output: [BiologyAnnotationEntry] = []
        for asset in project.assets {
            guard case .sequence(let records) = asset.payload else { continue }
            let selection = project.selections?[asset.id.uuidString]
            let selectionText = selection.flatMap { try? BiologyCoding.encode($0) }.map { String(decoding: $0, as: UTF8.self) }
            for (index, record) in records.enumerated() {
                for annotation in record.annotations {
                    output.append(BiologyAnnotationEntry(assetID: asset.id, assetTitle: asset.title,
                        assetRevision: asset.revision, recordIndex: index, recordName: record.name,
                        sequenceLength: record.sequence.count, annotation: annotation, savedSelection: selectionText))
                }
            }
        }
        return output
    }

    static func provenanceGraph(in project: BiologyProject) -> [BiologyProvenanceNode] {
        project.assets.map { asset in
            let sourceAsset = asset.provenance["sourceAsset"].flatMap(UUID.init(uuidString:))
            let sourceRun = asset.provenance["sourceRun"].flatMap(UUID.init(uuidString:))
            let run = sourceRun.flatMap { id in project.runs.first { $0.id == id } }
                ?? project.runs.last { $0.assetID == asset.id && $0.status == .succeeded }
            let receipt = project.mutationReceipts?.last { receipt in
                guard let object = try? JSONDecoder().decode(BiologyJSON.self, from: receipt.result).object else { return false }
                return object["assetID"]?.string?.lowercased() == asset.id.uuidString.lowercased()
            }
            return BiologyProvenanceNode(assetID: asset.id, title: asset.title, kind: asset.kind.rawValue,
                sha256: asset.fileReference?.sha256 ?? BiologyProjectStore.digest(asset.originalData),
                sourceAssetID: sourceAsset, sourceRunID: sourceRun, run: run, receipt: receipt)
        }
    }

    static func summarize(current: BiologyProject, revision: UInt64, snapshot: BiologyProject, digest: String) -> BiologyRevisionSummary {
        let old = Dictionary(uniqueKeysWithValues: snapshot.assets.map { ($0.id, $0) })
        let now = Dictionary(uniqueKeysWithValues: current.assets.map { ($0.id, $0) })
        let added = current.assets.filter { old[$0.id] == nil }.map(\.title)
        let removed = snapshot.assets.filter { now[$0.id] == nil }.map(\.title)
        let modified = current.assets.compactMap { asset -> String? in
            guard let before = old[asset.id], before != asset else { return nil }
            return "\(before.title) → \(asset.title) (r\(before.revision)→r\(asset.revision))"
        }
        let oldRuns = Set(snapshot.runs.map(\.id))
        return BiologyRevisionSummary(revision: revision, modifiedAt: snapshot.modifiedAt, title: snapshot.title,
            digest: digest, assetCount: snapshot.assets.count, runCount: snapshot.runs.count,
            notesLength: snapshot.notes.count, addedAssets: added, removedAssets: removed,
            modifiedAssets: modified, addedRunCount: current.runs.filter { !oldRuns.contains($0.id) }.count,
            notesChanged: snapshot.notes != current.notes)
    }

    static func renamePlan(entries: [BiologyFileEntry], selected: Set<UUID>, prefix: String, suffix: String,
                           find: String, replace: String) throws -> [(assetID: UUID, expectedRevision: UInt64, title: String)] {
        guard !selected.isEmpty else { throw BiologyError.invalid("Choose at least one dataset.") }
        let targets = entries.filter { selected.contains($0.assetID) }
        var plan: [(UUID, UInt64, String)] = []
        for entry in targets {
            var title = entry.title
            if !find.isEmpty { title = title.replacingOccurrences(of: find, with: replace) }
            title = prefix + title + suffix
            title = title.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty, title.utf8.count <= 4096 else {
                throw BiologyError.invalid("Renamed dataset titles must be 1–4096 UTF-8 bytes.")
            }
            if title != entry.title { plan.append((entry.assetID, entry.revision, title)) }
        }
        return plan
    }

    static func manifestData(project: BiologyProject) throws -> Data {
        let entries = Dictionary(uniqueKeysWithValues: fileEntries(in: project).map { ($0.assetID, $0) })
        let manifest = BiologyOrganizationManifest(projectID: project.id, projectRevision: project.revision,
            title: project.title, files: project.assets.map { asset in
                let entry = entries[asset.id]!
                return .init(assetID: asset.id, title: asset.title, kind: asset.kind.rawValue, format: asset.originalFormat,
                    revision: asset.revision, byteCount: entry.byteCount, sha256: entry.sha256,
                    isFileBacked: entry.isFileBacked, environmentID: entry.environmentID,
                    provenance: asset.provenance, annotationCount: entry.annotationCount)
            }, chemistryLinks: project.chemistryLinks)
        return try BiologyCoding.encode(manifest)
    }

    /// Read-only historical snapshot from the canonical Biology store.
    static func loadRevision(store: BiologyProjectStore, id: UUID, revision: UInt64) async throws -> (project: BiologyProject, digest: String) {
        try await Task.detached(priority: .userInitiated) {
            let history = try await store.history(id)
            guard history.contains(revision) else { throw BiologyHostError.changed }
            let directory = store.root.appendingPathComponent(id.uuidString.lowercased(), isDirectory: true)
            let folder = directory.appendingPathComponent("revisions", isDirectory: true)
            let url = folder.appendingPathComponent("\(revision).json")
            for component in [directory, folder, url] {
                guard try component.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else {
                    throw BiologyHostError.changed
                }
            }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0,
                  size <= BiologyProjectStore.maximumProjectBytes else { throw BiologyHostError.changed }
            let bytes = try Data(contentsOf: url, options: [.mappedIfSafe])
            guard bytes.count == size else { throw BiologyHostError.changed }
            let project = try JSONDecoder().decode(BiologyProject.self, from: bytes)
            guard project.id == id, project.revision == revision else { throw BiologyHostError.changed }
            try BiologyProjectStore.validate(project)
            return (project, BiologyProjectStore.digest(bytes))
        }.value
    }
}

#if canImport(UIKit)
import SwiftUI

/// Native organization, descriptive annotation and provenance surface.
@MainActor struct BiologyFilesAndProvenanceSheet: View {
    let session: BiologyProjectSession
    @Environment(\.dismiss) private var dismiss
    @State private var tab = 0
    @State private var entries: [BiologyFileEntry] = []
    @State private var annotations: [BiologyAnnotationEntry] = []
    @State private var graph: [BiologyProvenanceNode] = []
    @State private var revisions: [UInt64] = []
    @State private var summaries: [BiologyRevisionSummary] = []
    @State private var selected = Set<UUID>()
    @State private var query = ""
    @State private var prefix = ""
    @State private var suffix = ""
    @State private var findText = ""
    @State private var replaceText = ""
    @State private var notesDraft = ""
    @State private var editingAnnotation: BiologyAnnotationEntry?
    @State private var addingAnnotation = false
    @State private var confirmRestore: BiologyRevisionSummary?
    @State private var manifestURL: URL?
    @State private var shareManifest = false
    @State private var busy = false
    @State private var error: String?

    private var filteredFiles: [BiologyFileEntry] {
        guard !query.isEmpty else { return entries }
        return entries.filter { "\($0.title) \($0.kind) \($0.format) \($0.origin)".localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(IDELanguageRunText.t("资料管理", "Archive"), selection: $tab) {
                    Text(IDELanguageRunText.t("文件 (\(entries.count))", "Files (\(entries.count))")).tag(0)
                    Text(IDELanguageRunText.t("注释 (\(annotations.count))", "Annotations (\(annotations.count))")).tag(1)
                    Text(IDELanguageRunText.t("溯源", "Provenance")).tag(2)
                }.pickerStyle(.segmented).padding(10)
                Divider()
                if let error {
                    Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading).background(.bar)
                }
                if busy && entries.isEmpty {
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if tab == 0 { filesTab }
                else if tab == 1 { annotationsTab }
                else { provenanceTab }
            }
            .navigationTitle(IDELanguageRunText.t("文件、注释与溯源", "Files, annotations & provenance"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: IDELanguageRunText.t("名称、类型或格式", "Name, kind or format"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(IDELanguageRunText.t("完成", "Done")) { dismiss() }.disabled(busy) }
                if tab == 0 {
                    ToolbarItem(placement: .primaryAction) {
                        Button { exportManifest() } label: { Image(systemName: "square.and.arrow.up").frame(minWidth: 44, minHeight: 44) }
                            .accessibilityLabel(IDELanguageRunText.t("导出文件清单", "Export file manifest"))
                            .accessibilityIdentifier("biology.files.exportManifest")
                    }
                } else if tab == 1 {
                    ToolbarItem(placement: .primaryAction) {
                        Button { addingAnnotation = true } label: { Image(systemName: "plus").frame(minWidth: 44, minHeight: 44) }
                            .disabled(!entries.contains { $0.kind == "sequence" })
                            .accessibilityLabel(IDELanguageRunText.t("添加序列注释", "Add sequence annotation"))
                    }
                }
            }
            .sheet(item: $editingAnnotation) { item in
                BiologyAnnotationEditSheet(session: session, entry: item, onSaved: { await reload() })
            }
            .sheet(isPresented: $addingAnnotation) {
                BiologyAnnotationEditSheet(session: session, entry: nil, onSaved: { await reload() })
            }
            .sheet(isPresented: $shareManifest) {
                if let manifestURL { NavigationStack { ShareLink(item: manifestURL) { Label(manifestURL.lastPathComponent, systemImage: "doc") } } }
            }
            .confirmationDialog(IDELanguageRunText.t("恢复此历史版本？", "Restore this historical revision?"),
                                isPresented: Binding(get: { confirmRestore != nil }, set: { if !$0 { confirmRestore = nil } }),
                                titleVisibility: .visible) {
                Button(IDELanguageRunText.t("恢复为新版本", "Restore as new revision")) {
                    if let item = confirmRestore { Task { await restore(item) } }
                }
                Button(IDELanguageRunText.t("取消", "Cancel"), role: .cancel) {}
            } message: {
                if let item = confirmRestore {
                    Text(IDELanguageRunText.t("新增 \(item.addedAssets.count) 项、移除 \(item.removedAssets.count) 项、修改 \(item.modifiedAssets.count) 项数据。进行中的计算会阻止恢复。",
                        "\(item.addedAssets.count) added, \(item.removedAssets.count) removed, \(item.modifiedAssets.count) modified datasets. Active calculations block restore."))
                }
            }
            .task { await reload() }
        }
    }

    private var filesTab: some View {
        List {
            Section {
                HStack {
                    Button(IDELanguageRunText.t("全选", "All")) { selected = Set(filteredFiles.map(\.assetID)) }
                    Spacer()
                    Button(IDELanguageRunText.t("清空", "None")) { selected.removeAll() }
                }.font(.caption).buttonStyle(.borderless)
                ForEach(filteredFiles) { entry in
                    HStack(spacing: 8) {
                        Toggle(isOn: Binding(get: { selected.contains(entry.assetID) }, set: { on in
                            if on { selected.insert(entry.assetID) } else { selected.remove(entry.assetID) }
                        })) { EmptyView() }.labelsHidden()
                        Button {
                            session.workbenchModel.selectedRunID = nil
                            session.workbenchModel.selectedID = entry.assetID
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                HStack {
                                    Text(entry.title).font(.subheadline.weight(.medium)).lineLimit(1)
                                    Spacer()
                                    Text("r\(entry.revision)").font(.caption).foregroundStyle(.secondary)
                                }
                                Text("\(entry.kind) · \(entry.format) · \(entry.byteCount) B · \(entry.origin)")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                                Text("SHA-256 \(entry.sha256.prefix(16))… · \(IDELanguageRunText.t("注释", "annotations")): \(entry.annotationCount)")
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                                if !entry.warnings.isEmpty {
                                    Text(entry.warnings.joined(separator: "; ")).font(.caption2).foregroundStyle(.orange).lineLimit(2)
                                }
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        .accessibilityIdentifier("biology.files.item.\(entry.assetID.uuidString)")
                    }
                }
            } header: { Text(IDELanguageRunText.t("数据集与原始文件", "Datasets & original files")) }

            Section(IDELanguageRunText.t("批量重命名 (\(selected.count))", "Batch rename (\(selected.count))")) {
                TextField(IDELanguageRunText.t("前缀", "Prefix"), text: $prefix)
                TextField(IDELanguageRunText.t("后缀", "Suffix"), text: $suffix)
                TextField(IDELanguageRunText.t("查找", "Find"), text: $findText)
                TextField(IDELanguageRunText.t("替换为", "Replace with"), text: $replaceText)
                Button(IDELanguageRunText.t("预览并重命名", "Preview & rename")) { Task { await batchRename() } }
                    .disabled(busy || selected.isEmpty || (prefix.isEmpty && suffix.isEmpty && findText.isEmpty))
                    .accessibilityIdentifier("biology.files.batchRename")
            }
            Section(IDELanguageRunText.t("研究记录", "Research notes")) {
                TextEditor(text: $notesDraft).frame(minHeight: 100)
                Button(IDELanguageRunText.t("保存研究记录", "Save notes")) { Task { await saveNotes() } }.disabled(busy)
            }
        }.listStyle(.insetGrouped).disabled(busy)
    }

    private var annotationsTab: some View {
        List {
            if annotations.isEmpty {
                ContentUnavailableView(IDELanguageRunText.t("暂无序列注释", "No sequence annotations"),
                    systemImage: "tag", description: Text(IDELanguageRunText.t("可添加描述性序列区段注释，或在工作台保存视图选区。", "Add descriptive sequence feature annotations or save view selections in the workbench.")))
            }
            ForEach(annotations) { item in
                Section {
                    HStack {
                        Text(item.annotation.name).font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(item.annotation.start + 1)–\(item.annotation.end) / \(item.sequenceLength)")
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    LabeledContent(IDELanguageRunText.t("数据集 / 记录", "Dataset / record"), value: "\(item.assetTitle) · \(item.recordName)")
                    LabeledContent(IDELanguageRunText.t("链方向", "Strand"), value: item.annotation.strand == -1 ? "−1" : item.annotation.strand == 0 ? "0" : "+1")
                    if !item.annotation.qualifiers.isEmpty {
                        ForEach(item.annotation.qualifiers.sorted(by: { $0.key < $1.key }), id: \.key) { key, values in
                            LabeledContent(key, value: values.joined(separator: ", "))
                        }
                    }
                    if let selection = item.savedSelection {
                        Text(IDELanguageRunText.t("已保存选区: ", "Saved selection: ") + selection).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(2)
                    }
                    HStack {
                        Button(IDELanguageRunText.t("编辑", "Edit")) { editingAnnotation = item }
                        Spacer()
                        Button(IDELanguageRunText.t("删除", "Remove"), role: .destructive) { Task { await removeAnnotation(item) } }
                    }.font(.caption).buttonStyle(.borderless)
                }
            }
        }.listStyle(.insetGrouped).disabled(busy)
    }

    private var provenanceTab: some View {
        List {
            Section(IDELanguageRunText.t("历史版本 (\(revisions.count))", "Historical revisions (\(revisions.count))")) {
                ForEach(summaries) { summary in
                    DisclosureGroup {
                        LabeledContent(IDELanguageRunText.t("数据 / 计算", "Datasets / runs"), value: "\(summary.assetCount) / \(summary.runCount)")
                        if !summary.addedAssets.isEmpty { Text("+" + summary.addedAssets.joined(separator: ", ")).font(.caption).foregroundStyle(.green) }
                        if !summary.removedAssets.isEmpty { Text("−" + summary.removedAssets.joined(separator: ", ")).font(.caption).foregroundStyle(.red) }
                        ForEach(summary.modifiedAssets, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
                        if summary.notesChanged { Text(IDELanguageRunText.t("研究记录有变化", "Research notes changed")).font(.caption).foregroundStyle(.secondary) }
                        Button(IDELanguageRunText.t("恢复此版本…", "Restore this revision…")) { confirmRestore = summary }
                            .font(.caption).disabled(summary.revision == session.project.revision || busy)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("r\(summary.revision) · \(summary.title)").font(.subheadline.weight(.medium))
                            Text(summary.modifiedAt, format: .dateTime.year().month().day().hour().minute())
                                .font(.caption).foregroundStyle(.secondary)
                            Text("SHA-256 \(summary.digest.prefix(16))…").font(.caption2.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityIdentifier("biology.provenance.revision.\(summary.revision)")
                }
            }
            Section(IDELanguageRunText.t("数据溯源链", "Dataset provenance")) {
                ForEach(graph) { node in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(node.title).font(.subheadline.weight(.medium))
                        if let sourceID = node.sourceAssetID {
                            let source = graph.first { $0.assetID == sourceID }?.title ?? sourceID.uuidString
                            Label("\(IDELanguageRunText.t("来源于", "Derived from")) \(source)", systemImage: "arrow.triangle.branch").font(.caption)
                        }
                        if let run = node.run {
                            Text("\(run.method) · \(run.environmentID) · \(run.engineVersion) · \(run.status.rawValue)")
                                .font(.caption).foregroundStyle(.secondary)
                            Text("Input \(run.inputDigest.prefix(16))…").font(.caption2.monospaced()).foregroundStyle(.secondary)
                            if let owner = run.owner {
                                Text("Task \(owner.taskID.uuidString.prefix(8)) · Run \(owner.hostRunID.uuidString.prefix(8))")
                                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
                            }
                        }
                        if let receipt = node.receipt {
                            Text("\(IDELanguageRunText.t("操作", "Call")) \(receipt.identity.requestID.prefix(16)) · \(receipt.createdAt.formatted(date: .abbreviated, time: .shortened))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }.padding(.vertical, 2)
                }
            }
        }.listStyle(.insetGrouped)
    }

    private func reload() async {
        busy = true; error = nil
        defer { busy = false }
        do {
            let saved = try await session.host.service.project(session.projectID)
            entries = BiologyOrganizationEngine.fileEntries(in: saved)
            annotations = BiologyOrganizationEngine.annotationEntries(in: saved)
            graph = BiologyOrganizationEngine.provenanceGraph(in: saved)
            notesDraft = saved.notes
            let history = try await session.host.service.history(session.projectID)
            revisions = history
            var loaded: [BiologyRevisionSummary] = []
            for revision in history.prefix(30) {
                let snap = try await BiologyOrganizationEngine.loadRevision(store: session.host.store, id: session.projectID, revision: revision)
                loaded.append(BiologyOrganizationEngine.summarize(current: saved, revision: revision, snapshot: snap.project, digest: snap.digest))
            }
            summaries = loaded
        } catch { self.error = error.localizedDescription }
    }

    private func batchRename() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let plan = try BiologyOrganizationEngine.renamePlan(entries: entries, selected: selected,
                prefix: prefix, suffix: suffix, find: findText, replace: replaceText)
            for item in plan {
                _ = try await session.host.service.update(session.projectID, operation: "asset.rename", assetID: item.assetID,
                    expectedRevision: item.expectedRevision, parameters: .object(["title": .string(item.title)]))
            }
            try await session.refreshFromHost()
            selected.removeAll(); prefix = ""; suffix = ""; findText = ""; replaceText = ""
            await reload()
        } catch { self.error = error.localizedDescription; await reload() }
    }

    private func saveNotes() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let saved = try await session.host.service.project(session.projectID)
            _ = try await session.host.service.update(session.projectID, operation: "project.notes", assetID: nil,
                expectedRevision: saved.revision, parameters: .object(["text": .string(notesDraft)]))
            try await session.refreshFromHost()
            await reload()
        } catch { self.error = error.localizedDescription }
    }

    private func removeAnnotation(_ item: BiologyAnnotationEntry) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let saved = try await session.host.service.project(session.projectID)
            guard let asset = saved.assets.first(where: { $0.id == item.assetID }) else { throw BiologyHostError.changed }
            _ = try await session.host.service.update(session.projectID, operation: "annotation.remove", assetID: item.assetID,
                expectedRevision: asset.revision, parameters: .object([
                    "record": .number(Double(item.recordIndex)), "annotationID": .string(item.annotation.id.uuidString)]))
            try await session.refreshFromHost()
            await reload()
        } catch { self.error = error.localizedDescription; await reload() }
    }

    private func restore(_ summary: BiologyRevisionSummary) async {
        confirmRestore = nil
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            _ = try await session.host.service.restore(session.projectID, revision: summary.revision, expectedRevision: session.project.revision)
            try await session.refreshFromHost()
            await reload()
        } catch { self.error = error.localizedDescription; await reload() }
    }

    private func exportManifest() {
        do {
            let project = session.project
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("Biology-\(project.id.uuidString.lowercased())-r\(project.revision)-manifest.json")
            try BiologyOrganizationEngine.manifestData(project: project).write(to: url, options: .atomic)
            manifestURL = url; shareManifest = true
        } catch { self.error = error.localizedDescription }
    }
}

@MainActor private struct BiologyAnnotationEditSheet: View {
    let session: BiologyProjectSession
    let entry: BiologyAnnotationEntry?
    let onSaved: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var assetID: UUID?
    @State private var name = ""
    @State private var start = ""
    @State private var end = ""
    @State private var strand = 1
    @State private var note = ""
    @State private var sequenceAssets: [(id: UUID, title: String, revision: UInt64, recordName: String, length: Int)] = []
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section(IDELanguageRunText.t("描述性序列注释", "Descriptive sequence annotation")) {
                    if entry == nil {
                        Picker(IDELanguageRunText.t("序列数据集", "Sequence dataset"), selection: $assetID) {
                            ForEach(sequenceAssets, id: \.id) { asset in Text("\(asset.title) · \(asset.recordName)").tag(Optional(asset.id)) }
                        }
                    } else {
                        LabeledContent(IDELanguageRunText.t("数据集", "Dataset"), value: entry?.assetTitle ?? "")
                    }
                    TextField(IDELanguageRunText.t("名称", "Name"), text: $name)
                    TextField(IDELanguageRunText.t("起点（从 1 计）", "Start (1-based)"), text: $start).keyboardType(.numberPad)
                    TextField(IDELanguageRunText.t("终点（含）", "End (inclusive)"), text: $end).keyboardType(.numberPad)
                    Picker(IDELanguageRunText.t("链方向", "Strand"), selection: $strand) {
                        Text("+1").tag(1); Text("−1").tag(-1); Text("0").tag(0)
                    }
                    TextField(IDELanguageRunText.t("备注", "Note"), text: $note)
                }
                if let error { Section { Text(error).font(.caption).foregroundStyle(.red) } }
            }
            .navigationTitle(entry == nil ? IDELanguageRunText.t("添加注释", "Add annotation") : IDELanguageRunText.t("编辑注释", "Edit annotation"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(IDELanguageRunText.t("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(IDELanguageRunText.t("保存", "Save")) { Task { await save() } }.disabled(busy || !valid) }
            }
            .task {
                if let project = try? await session.host.service.project(session.projectID) {
                    sequenceAssets = project.assets.compactMap { asset in
                        guard case .sequence(let records) = asset.payload, let first = records.first else { return nil }
                        return (asset.id, asset.title, asset.revision, first.name, first.sequence.count)
                    }
                    if assetID == nil { assetID = sequenceAssets.first?.id }
                }
                if let entry {
                    name = entry.annotation.name; start = "\(entry.annotation.start + 1)"; end = "\(entry.annotation.end)"
                    strand = entry.annotation.strand; note = entry.annotation.qualifiers["note"]?.joined(separator: ", ") ?? ""
                }
            }
        }
    }

    private var valid: Bool {
        guard assetID != nil, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let s = Int(start), let e = Int(end), s >= 1, e >= s,
              let asset = sequenceAssets.first(where: { $0.id == assetID }) else { return false }
        return e <= asset.length
    }

    private func save() async {
        guard let assetID, let asset = sequenceAssets.first(where: { $0.id == assetID }),
              let s = Int(start), let e = Int(end) else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            var qualifiers: [String: [String]] = entry?.annotation.qualifiers ?? [:]
            if !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { qualifiers["note"] = [note] }
            var fields: [String: BiologyJSON] = [
                "name": .string(name), "start": .number(Double(s - 1)), "end": .number(Double(e)),
                "strand": .number(Double(strand)), "qualifiers": try BiologyCoding.json(qualifiers)]
            if let id = entry?.annotation.id { fields["id"] = .string(id.uuidString) }
            _ = try await session.host.service.update(session.projectID, operation: "annotation.upsert", assetID: assetID,
                expectedRevision: asset.revision, parameters: .object(["record": .number(0), "annotation": .object(fields)]))
            try await session.refreshFromHost()
            await onSaved(); dismiss()
        } catch { self.error = error.localizedDescription }
    }
}
#endif
