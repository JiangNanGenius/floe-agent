// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeBuildingEditor

/// Space's building-project surface. The central Space editor resolves the
/// record and presents this view; it never mounts a CAD-document workspace for
/// a personal building record. The creator has already published the original.
/// A missing package must never be replaced with an empty building on retry.
@MainActor
struct BuildingProjectSpaceEditor: View {
    let recordID: UUID
    let title: String
    let directory: URL
    var opensAssistantOnLoad: Bool = false
    let onClose: () -> Void

    enum Preparation: Equatable, Sendable {
        case loading
        case ready(URL, URL)
        case failed(String)

        /// Retry revalidates the same published package. A full-screen child
        /// returning to an already mounted editor does not reopen its session.
        func opening(recordID: UUID, title: String, directory: URL) async -> Self {
            if case .ready = self { return self }
            do {
                return try await personalPreviewOffMain {
                    try Task.checkCancellation()
                    _ = try BuildingProjectSpaceOriginal.verify(
                        spaceRecordID: recordID, title: title, directory: directory)
                    return .ready(
                        BuildingProjectSpaceOriginal.projectURL(directory: directory),
                        BuildingProjectSpaceOriginal.assetLibraryURL(directory: directory))
                }
            } catch {
                return .failed(error.localizedDescription)
            }
        }
    }

    @State private var preparation: Preparation = .loading
    @State private var attempt = 0
    @Environment(\.locale) private var locale

    private func copy(_ zh: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zh : en
    }

    var body: some View {
        Group {
            switch preparation {
            case .ready(let project, let library):
                BuildingProjectWorkspaceView(
                    projectDirectory: project,
                    assetLibraryDirectory: library,
                    launch: .open,
                    spaceRecordID: recordID,
                    opensAssistantOnLoad: opensAssistantOnLoad,
                    onFinished: onClose
                )
            case .loading:
                VStack(spacing: 12) {
                    ProgressView(copy("正在打开建筑项目…", "Opening building project…"))
                    Button(copy("取消", "Cancel"), role: .cancel) { onClose() }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .failed(let message):
                ContentUnavailableView {
                    Label(copy("建筑项目未能打开", "The building project could not be opened"),
                          systemImage: "exclamationmark.folder")
                } description: {
                    Text(message).textSelection(.enabled)
                } actions: {
                    Button(copy("重试", "Retry")) { attempt += 1 }
                    Button(copy("关闭", "Close"), role: .cancel) { onClose() }
                }
            }
        }
        .task(id: attempt) {
            if case .ready = preparation { return }
            let pending = preparation
            let generation = attempt
            preparation = .loading
            let result = await pending.opening(recordID: recordID, title: title, directory: directory)
            guard !Task.isCancelled, generation == attempt else { return }
            preparation = result
        }
        .onChange(of: directory) { _, _ in
            preparation = .loading
            attempt += 1
        }
    }
}
#endif
