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

    var body: some View {
        GISEditorView(controller: session.controller, onClose: onClose)
            .onAppear { session.controller.onAssistant = onAssistant }
            .task(id: session.id) { await session.loadExportHistory() }
            .onDisappear { pending?.cancel() }
            .sheet(item: $sharing, onDismiss: { cleanup?.finish(); cleanup = nil }) { artifact in
                PersonalLibraryShareSheet(artifact: artifact, onFinished: {
                    artifact.finish()
                    if sharing?.id == artifact.id { sharing = nil }
                })
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if !session.exportHistory.isEmpty || session.listingError != nil || session.incompleteHistory || shareError {
                    VStack(alignment: .leading, spacing: 5) {
                        if let error = session.listingError { Text(error).font(.caption).foregroundStyle(.secondary) }
                        if shareError {
                            Text(IDELanguageRunText.t("无法核对或分享该文件，请重新导出。", "Could not verify or share this file. Export it again.")).font(.caption)
                        } else if session.incompleteHistory {
                            Text(IDELanguageRunText.t("仅显示近期可核验的导出。", "Only recent verified exports are shown.")).font(.caption)
                        }
                        if !session.exportHistory.isEmpty {
                            ScrollView(.horizontal) {
                                HStack(spacing: 12) {
                                    ForEach(session.exportHistory) { item in
                                        Button { prepare(item) } label: {
                                            Label {
                                                VStack(alignment: .leading) {
                                                    Text(verbatim: item.receipt.name).lineLimit(1)
                                                    Text(session.isCurrent(item) ? "r\(item.revision)" :
                                                        IDELanguageRunText.t("历史 · r\(item.revision)", "History · r\(item.revision)"))
                                                        .font(.caption).foregroundStyle(.secondary)
                                                }
                                            } icon: { Image(systemName: "square.and.arrow.up") }
                                            .frame(minHeight: 44)
                                        }
                                        .disabled(pending != nil || session.isRefreshing || session.isClosed)
                                    }
                                }
                            }
                        }
                    }.padding(.horizontal, 12).background(.bar)
                }
            }
    }
    private func prepare(_ item: GISExportRecord) {
        guard pending == nil else { return }
        shareError = false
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
