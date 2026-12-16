// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeBiologyUI

/// Reuses the component's workbench; no second library, navigation stack,
/// assistant model implementation, file importer, or scientific executor.
struct BiologyEditorSurface: View {
    let session: BiologyProjectSession
    var onInsertIntoNotes: BiologyNotesInsertion?
    var onAssistant: (() -> Void)?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showingSearch = false
    @State private var showingOrganization = false
    private var assistantPresenter: (@MainActor (BiologyAIContext) async throws -> Void)? {
        guard let action = onAssistant else { return nil }
        return { context in
            try await session.syncAssistantSelection(context)
            try Task.checkCancellation()
            action()
        }
    }
    var body: some View {
        BiologyWorkbench(model: session.workbenchModel,
            onInsertInNotes: { project, asset, run in
                guard let onInsertIntoNotes else { throw BiologyHostError.unavailable }
                let payload = try await session.notePayload(projectID: project, assetID: asset, runID: run)
                try Task.checkCancellation()
                try await onInsertIntoNotes(payload)
            },
            executionOwner: { project, asset in try await session.executionOwner(project, assetID: asset) },
            makeTools: { project in try await session.makeTools(project) },
            onRunAnalysis: { intent in try await session.runAnalysis(intent) },
            onImportFile: { project, url in try await session.importFile(project, url: url) },
            onAuthorizeFile: { project, asset, revision in try await session.authorizeFile(project, assetID: asset, revision: revision) },
            scientificEnvironmentID: session.scientificEnvironmentID,
            // The same persistent, shared file assistant as every other editor:
            // streaming/history/tool feedback and queue semantics live there.
            // Opening it validates the current asset/revision and refreshes the
            // persisted real selection through the existing service path, so the
            // shared conversation reads the same current asset via biology.read.
            assistantContent: { _ in
                AnyView(StudioAssistantView(record: session.record, embedded: true))
            },
            prepareAssistant: { context in try await session.syncAssistantSelection(context) },
            onPresentAssistant: assistantPresenter)
        .safeAreaInset(edge: .top, spacing: 0) {
            if horizontalSizeClass == .compact {
                Button { showingSearch = true } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        Text(IDELanguageRunText.t("搜索数据、注释或研究记录", "Search datasets, annotations or notes"))
                            .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12).frame(minHeight: 44)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(IDELanguageRunText.t("搜索资料", "Search reference"))
                .accessibilityIdentifier("biology.referenceSearch.open")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                HStack(spacing: 4) {
                    if horizontalSizeClass != .compact {
                        Button { showingSearch = true } label: {
                            Image(systemName: "magnifyingglass").frame(minWidth: 44, minHeight: 44)
                        }
                        .accessibilityLabel(IDELanguageRunText.t("搜索资料", "Search reference"))
                        .accessibilityIdentifier("biology.referenceSearch.open")
                    }
                    Button { showingOrganization = true } label: {
                        Image(systemName: "folder.badge.gearshape").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel(IDELanguageRunText.t("文件、注释与溯源", "Files, annotations & provenance"))
                    .accessibilityIdentifier("biology.organization.open")
                }
            }
        }
        .sheet(isPresented: $showingSearch) { BiologyReferenceSearchSheet(session: session) }
        .sheet(isPresented: $showingOrganization) { BiologyFilesAndProvenanceSheet(session: session) }
        .accessibilityIdentifier("biology.personalEditor")
        .task { await session.prepareExecutionLocation() }
    }
}

/// Read-only search over saved Biology notes, datasets, sequence annotations
/// and run summaries. Selecting a result locates it in the existing workbench.
private struct BiologyReferenceSearchSheet: View {
    let session: BiologyProjectSession
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var kind: BiologyReferenceMatch.Kind?
    @State private var matches: [BiologyReferenceMatch] = []
    @State private var loading = false
    @State private var error: String?

    private var filtered: [BiologyReferenceMatch] {
        guard let kind else { return matches }
        return matches.filter { $0.kind == kind }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(IDELanguageRunText.t("类型", "Type"), selection: $kind) {
                    Text(IDELanguageRunText.t("全部", "All")).tag(nil as BiologyReferenceMatch.Kind?)
                    Text(IDELanguageRunText.t("数据", "Data")).tag(Optional(BiologyReferenceMatch.Kind.asset))
                    Text(IDELanguageRunText.t("注释", "Annotations")).tag(Optional(BiologyReferenceMatch.Kind.annotation))
                    Text(IDELanguageRunText.t("结果", "Results")).tag(Optional(BiologyReferenceMatch.Kind.run))
                    Text(IDELanguageRunText.t("记录", "Notes")).tag(Optional(BiologyReferenceMatch.Kind.notes))
                }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 8)
                if loading {
                    ProgressView(IDELanguageRunText.t("正在搜索…", "Searching…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filtered.isEmpty {
                    ContentUnavailableView {
                        Label(IDELanguageRunText.t("没有匹配的资料", "No matching reference"),
                              systemImage: "magnifyingglass")
                    } description: {
                        Text(error ?? IDELanguageRunText.t("试试数据名称、注释、记录或结果摘要。", "Try a dataset name, annotation, record or result summary."))
                    }
                } else {
                    List(filtered) { item in
                        if item.kind == .notes {
                            NavigationLink {
                                ScrollView {
                                    Text(session.project.notes.isEmpty ? IDELanguageRunText.t("（暂无研究记录）", "(No research notes yet)") : session.project.notes)
                                        .font(.body).textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                                }.navigationTitle(item.title).navigationBarTitleDisplayMode(.inline)
                            } label: { row(item) }
                        } else {
                            Button {
                                locate(item)
                                dismiss()
                            } label: { row(item) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("biology.referenceSearch.item.\(item.id.uuidString)")
                        }
                    }.listStyle(.plain)
                }
            }
            .navigationTitle(IDELanguageRunText.t("搜索资料", "Search reference"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: IDELanguageRunText.t("数据、注释、记录或结果", "Dataset, annotation, record or result"))
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(IDELanguageRunText.t("完成", "Done")) { dismiss() }
                }
            }
            .task(id: query) {
                loading = true; error = nil
                if !query.isEmpty {
                    do { try await Task.sleep(for: .milliseconds(150)) } catch { return }
                }
                do {
                    let found = try await session.searchReference(query)
                    guard !Task.isCancelled else { return }
                    matches = found; loading = false
                } catch is CancellationError {
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription; matches = []; loading = false
                }
            }
        }
    }

    private func locate(_ item: BiologyReferenceMatch) {
        let model = session.workbenchModel
        switch item.kind {
        case .asset, .annotation:
            if let assetID = item.assetID {
                model.selectedRunID = nil
                model.selectedID = assetID
            }
        case .run:
            if let assetID = item.assetID, model.selectedID != assetID { model.selectedID = assetID }
            if let runID = item.runID { _ = model.selectRun(runID) }
        case .notes:
            break
        }
    }

    private func row(_ item: BiologyReferenceMatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: symbol(item.kind)).foregroundStyle(.secondary)
                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Spacer(minLength: 4)
                if item.kind != .notes {
                    Image(systemName: "location").font(.caption).foregroundStyle(.secondary)
                }
            }
            if !item.detail.isEmpty {
                Text(item.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            if !item.snippet.isEmpty {
                Text(item.snippet).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }.padding(.vertical, 2)
    }
    private func symbol(_ kind: BiologyReferenceMatch.Kind) -> String {
        switch kind {
        case .asset: "folder"
        case .annotation: "tag"
        case .run: "checkmark.circle"
        case .notes: "note.text"
        }
    }
}
#endif
