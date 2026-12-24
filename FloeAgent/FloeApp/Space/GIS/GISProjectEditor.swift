// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeGISKit

/// The qualified GIS native panels own their split-view chrome.
struct GISProjectEditorSurface: View {
    @Bindable var session: GISProjectSession
    let onClose: () -> Void
    let onAssistant: () -> Void
    @State private var sharing: PersonalShareArtifact?
    @State private var cleanup: PersonalShareArtifact?
    @State private var pending: Task<Void, Never>?
    @State private var shareError = false

    @State private var searching = false
    @State private var search = ""
    @State private var reload = UUID()
    @State private var visibleExport: UUID?
    @State private var paging: Task<Void, Never>?
    @FocusState private var searchFocused: Bool
    private var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    private struct Lookup: Equatable {
        let project: UUID
        let query: String
        let reload: UUID
    }

    var body: some View {
        GISEditorView(controller: session.controller, onClose: onClose)
            .onAppear { session.controller.onAssistant = onAssistant }
            .task(id: Lookup(project: session.id, query: query, reload: reload)) {
                paging?.cancel()
                visibleExport = nil
                let term = query
                if !term.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
                guard !Task.isCancelled else { return }
                await session.loadExportHistory(query: term)
            }
            .onDisappear { pending?.cancel(); paging?.cancel() }
            .sheet(item: $sharing, onDismiss: { cleanup?.finish(); cleanup = nil }) { artifact in
                PersonalLibraryShareSheet(artifact: artifact, onFinished: {
                    artifact.finish()
                    if sharing?.id == artifact.id { sharing = nil }
                })
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if searching || !session.exportHistory.isEmpty || session.hasMoreHistory || session.listingError != nil
                    || session.incompleteHistory || session.historyFailed || shareError {
                    VStack(alignment: .leading, spacing: 5) {
                        if let error = session.listingError { Text(error).font(.caption).foregroundStyle(.secondary) }
                        if shareError {
                            Text(IDELanguageRunText.t("无法核对或分享该文件，请重新导出。", "Could not verify or share this file. Export it again.")).font(.caption)
                        }
                        if session.historyFailed {
                            HStack {
                                Text(IDELanguageRunText.t("导出记录读取失败", "Could not load exports"))
                                Button(IDELanguageRunText.t("重试", "Retry")) { reload = UUID() }
                                    .frame(minHeight: 44)
                            }.font(.caption)
                        } else if session.incompleteHistory {
                            Text(IDELanguageRunText.t("部分记录无法读取，仅显示可核验的导出。", "Some records could not be read. Only verified exports are shown."))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        if searching {
                            TextField(IDELanguageRunText.t("文件名、修订号或导出编号", "Filename, revision or export number"), text: $search)
                                .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                                .textInputAutocapitalization(.never).submitLabel(.search)
                                .focused($searchFocused).onSubmit { searchFocused = false }
                                .accessibilityIdentifier("gis.exports.search")
                        }
                        historyBar
                    }.padding(.horizontal, 12).background(.bar)
                }
            }
    }

    private var historyBar: some View {
        HStack(spacing: 6) {
            Button {
                searching.toggle()
                if !searching { search = "" }
                searchFocused = searching
            } label: {
                Image(systemName: searching ? "xmark" : "magnifyingglass").frame(width: 44, height: 44)
            }
            .accessibilityLabel(searching ? IDELanguageRunText.t("关闭查找", "Close search")
                                : IDELanguageRunText.t("查找导出", "Find exports"))
            .accessibilityIdentifier("gis.exports.find")
            if session.historyQuery != query || (session.loadingHistory && session.exportHistory.isEmpty) {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44)
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(spacing: 16) {
                        ForEach(session.exportHistory) { item in
                            exportButton(item).id(item.id)
                        }
                    }.scrollTargetLayout()
                }
                .fixedSize(horizontal: false, vertical: true)
                .scrollPosition(id: $visibleExport, anchor: .leading)
                .id(query)
                .overlay {
                    if searching && session.exportHistory.isEmpty && !session.historyFailed && !session.hasMoreHistory {
                        Text(IDELanguageRunText.t("未找到可用导出", "No matching exports")).font(.caption)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44)
                if session.hasMoreHistory {
                    Button {
                        let boundary = session.exportHistory.last?.cursor
                        paging = Task { @MainActor in
                            defer { paging = nil }
                            await session.loadExportHistory(query: query, more: true)
                            guard !Task.isCancelled else { return }
                            if let boundary {
                                visibleExport = session.exportHistory.first { $0.cursor < boundary }?.id
                            } else {
                                visibleExport = session.exportHistory.first?.id
                            }
                        }
                    } label: {
                        if session.loadingHistory { ProgressView().frame(width: 44, height: 44) }
                        else {
                            Text(IDELanguageRunText.t("更早", "Older")).font(.callout)
                                .fixedSize().frame(minWidth: 44, minHeight: 44)
                        }
                    }
                    .disabled(session.loadingHistory || paging != nil)
                    .accessibilityLabel(IDELanguageRunText.t("载入更早的导出", "Load older exports"))
                    .accessibilityIdentifier("gis.exports.more")
                }
            }
        }
        .disabled(pending != nil || session.isRefreshing || session.isClosed)
    }

    private func exportButton(_ item: GISExportRecord) -> some View {
        let version = session.isCurrent(item) ? "r\(item.revision)" :
            IDELanguageRunText.t("历史 · r\(item.revision)", "History · r\(item.revision)")
        return Button { prepare(item) } label: {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.receipt.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 240, alignment: .leading)
                    Text(verbatim: version + " · " + item.created.formatted(date: .abbreviated, time: .standard))
                        .font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: ByteCountFormatter.string(fromByteCount: Int64(item.receipt.byteCount), countStyle: .file)
                         + " · #" + item.exportNumber).font(.caption2).foregroundStyle(.secondary)
                }
            } icon: { Image(systemName: "square.and.arrow.up") }
            .frame(minHeight: 44)
        }
    }

    private func prepare(_ item: GISExportRecord) {
        guard pending == nil else { return }
        shareError = false
        searchFocused = false
        pending = Task { @MainActor in
            defer { pending = nil }
            do {
                let artifact = try await session.share(item)
                guard !Task.isCancelled && !session.isClosed else { artifact.finish(); return }
                cleanup = artifact; sharing = artifact
            } catch {
                if !Task.isCancelled { shareError = true }
            }
        }
    }
}
#endif
