// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeChemistryUI

typealias ChemistryNotesInsertion = @MainActor (UUID, UUID, UUID?) async throws -> Void

struct ChemistryEditorSurface: View {
    let session: ChemistryProjectSession
    var onInsertIntoNotes: ChemistryNotesInsertion?
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showingEnvironment = false
    @State private var preparationObjectID: UUID?
    @State private var showingSearch = false
    @State private var showingArchiveComparison = false
    @State private var showingRename = false
    @State private var renameDraft = ""
    private var projectTitle: String {
        session.editor.project?.title ?? IDELanguageRunText.t("化学工程", "Chemistry project")
    }
    var body: some View {
        VStack(spacing: 0) {
            Button {
                renameDraft = projectTitle
                showingRename = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "atom").foregroundStyle(.secondary)
                    Text(projectTitle)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(projectTitle)
            .accessibilityHint(IDELanguageRunText.t("轻点以查看或重命名工程", "Tap to view or rename the project"))
            .accessibilityIdentifier("chemistry.projectTitle")
            .help(projectTitle)
            Divider()
            ChemistryWorkbench(state: session.editor, onPrepareStructure: { id in
                preparationObjectID = id; showingEnvironment = true
            })
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(IDELanguageRunText.t("搜索资料", "Search reference"), systemImage: "magnifyingglass") {
                        showingSearch = true
                    }.accessibilityIdentifier("chemistry.referenceSearch.open")
                    Button(IDELanguageRunText.t("归档对比", "Archive comparison"), systemImage: "clock.arrow.2.circlepath") {
                        showingArchiveComparison = true
                    }.accessibilityIdentifier("chemistry.archiveComparison.open")
                    Button(IDELanguageRunText.t("重命名工程", "Rename project"), systemImage: "pencil") {
                        renameDraft = projectTitle; showingRename = true
                    }.accessibilityIdentifier("chemistry.rename.open")
                    Button(IDELanguageRunText.t("环境计算", "Environment calculations"), systemImage: "network") {
                        preparationObjectID = nil; showingEnvironment = true
                    }.accessibilityIdentifier("chemistry.environment.open")
                    if let onInsertIntoNotes {
                        Divider()
                        Button(IDELanguageRunText.t("插入选中对象", "Insert selected object"), systemImage: "atom") {
                            insert(session.editor.selectedID, using: onInsertIntoNotes)
                        }.disabled(session.editor.selectedID == nil)
                        Button(IDELanguageRunText.t("插入工程链接", "Insert project link"), systemImage: "link") {
                            insert(nil, using: onInsertIntoNotes)
                        }
                    }
                } label: {
                    moreMenuLabel
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityLabel(IDELanguageRunText.t("工程操作", "Project actions"))
                .accessibilityIdentifier("chemistry.more")
            }
        }
        .sheet(isPresented: $showingEnvironment, onDismiss: {
            preparationObjectID = nil
            Task { await session.editor.refreshCapabilities(); await session.refreshFromHost() }
        }) { ChemistryEnvironmentPanel(session: session, preparingObjectID: preparationObjectID) }
        .sheet(isPresented: $showingSearch) { ChemistryReferenceSearchSheet(session: session) }
        .sheet(isPresented: $showingArchiveComparison) { ChemistryArchiveComparisonSheet(session: session) }
        .alert(IDELanguageRunText.t("重命名工程", "Rename project"), isPresented: $showingRename) {
            TextField(IDELanguageRunText.t("名称", "Name"), text: $renameDraft)
                .accessibilityIdentifier("chemistry.rename.field")
            Button(IDELanguageRunText.t("保存", "Save")) {
                let draft = renameDraft
                Task {
                    do { try await session.rename(title: draft) }
                    catch { session.diagnostic = error.localizedDescription }
                }
            }.accessibilityIdentifier("chemistry.rename.save")
            Button(IDELanguageRunText.t("取消", "Cancel"), role: .cancel) {}
        } message: {
            Text(projectTitle).lineLimit(3)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 8) {
                if let notice = session.notice {
                    Label(notice, systemImage: "checkmark.circle")
                        .font(.caption).frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                        .accessibilityIdentifier("chemistry.notice")
                        .task(id: notice) {
                            do {
                                try await Task.sleep(for: .seconds(5))
                            } catch {
                                // Cancellation (view swap or a newer notice):
                                // never clear a message that may have been
                                // re-shown under this identifier.
                                return
                            }
                            if session.notice == notice { session.notice = nil }
                        }
                }
                if let error = session.diagnostic {
                    DisclosureGroup(IDELanguageRunText.t("操作未完成，查看详情", "Unable to finish. View details")) {
                        Text(error).font(.caption).textSelection(.enabled)
                        Button(IDELanguageRunText.t("关闭", "Dismiss")) { session.diagnostic = nil }
                    }.padding().background(.regularMaterial)
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chemistry.personalEditor")
    }
    @ViewBuilder private var moreMenuLabel: some View {
        if horizontalSizeClass == .compact {
            Label(IDELanguageRunText.t("更多", "More"), systemImage: "ellipsis.circle")
                .labelStyle(.iconOnly)
        } else {
            Label(IDELanguageRunText.t("更多", "More"), systemImage: "ellipsis.circle")
                .labelStyle(.titleAndIcon)
        }
    }
    private func insert(_ objectID: UUID?, using callback: @escaping ChemistryNotesInsertion) {
        Task { @MainActor in
            guard await session.flushForClose() else { return }
            do { try await callback(session.projectID, session.projectID, objectID) }
            catch is CancellationError {} catch { session.diagnostic = error.localizedDescription }
        }
    }
}

/// Read-only search over the saved Chemistry original (objects, drawing text
/// annotations, document text and calculation history). Selecting an object
/// locates it in the existing workbench without modifying source data.
private struct ChemistryReferenceSearchSheet: View {
    let session: ChemistryProjectSession
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var kind: ChemistryReferenceMatch.Kind?
    @State private var matches: [ChemistryReferenceMatch] = []
    @State private var loading = false
    @State private var error: String?

    private var filtered: [ChemistryReferenceMatch] {
        guard let kind else { return matches }
        return matches.filter { $0.kind == kind }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker(IDELanguageRunText.t("类型", "Type"), selection: $kind) {
                    Text(IDELanguageRunText.t("全部", "All")).tag(nil as ChemistryReferenceMatch.Kind?)
                    Text(IDELanguageRunText.t("对象", "Objects")).tag(Optional(ChemistryReferenceMatch.Kind.object))
                    Text(IDELanguageRunText.t("文字", "Text")).tag(Optional(ChemistryReferenceMatch.Kind.text))
                    Text(IDELanguageRunText.t("计算", "Runs")).tag(Optional(ChemistryReferenceMatch.Kind.run))
                }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 8)
                if loading {
                    ProgressView(IDELanguageRunText.t("正在搜索…", "Searching…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filtered.isEmpty {
                    ContentUnavailableView {
                        Label(IDELanguageRunText.t("没有匹配的资料", "No matching reference"),
                              systemImage: "magnifyingglass")
                    } description: {
                        Text(error ?? IDELanguageRunText.t("试试对象名称、分子式、注释或文档文字。", "Try an object name, formula, annotation or document text."))
                    }
                } else {
                    List(filtered) { item in
                        if item.kind == .text {
                            NavigationLink {
                                ChemistryReferenceTextView(session: session, blockID: item.id, title: item.title)
                            } label: { row(item) }
                        } else {
                            Button {
                                if let objectID = item.objectID { session.locateObject(objectID) }
                                dismiss()
                            } label: { row(item) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("chemistry.referenceSearch.item.\(item.id.uuidString)")
                        }
                    }.listStyle(.plain)
                }
            }
            .navigationTitle(IDELanguageRunText.t("搜索资料", "Search reference"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: IDELanguageRunText.t("名称、分子式、注释或文字", "Name, formula, annotation or text"))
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

    private func row(_ item: ChemistryReferenceMatch) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: symbol(item.kind)).foregroundStyle(.secondary)
                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Spacer(minLength: 4)
                if item.kind == .object {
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
    private func symbol(_ kind: ChemistryReferenceMatch.Kind) -> String {
        switch kind {
        case .object: "atom"
        case .text: "text.alignleft"
        case .run: "clock.arrow.circlepath"
        }
    }
}

private struct ChemistryReferenceTextView: View {
    let session: ChemistryProjectSession
    let blockID: UUID
    let title: String
    @State private var text: String?
    @State private var error: String?
    var body: some View {
        Group {
            if let text {
                ScrollView {
                    Text(text.isEmpty ? IDELanguageRunText.t("（空段落）", "(Empty section)") : text)
                        .font(.body).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding()
                }
            } else if let error {
                ContentUnavailableView(IDELanguageRunText.t("无法读取段落", "Unable to read section"),
                    systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView()
            }
        }
        .navigationTitle(title).navigationBarTitleDisplayMode(.inline)
        .task {
            do { text = try await session.textBlock(blockID) ?? "" }
            catch { self.error = error.localizedDescription }
        }
    }
}
#endif
