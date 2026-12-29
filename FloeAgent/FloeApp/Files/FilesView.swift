// FloeApp — Files tab root.
//
// SPDX-License-Identifier: MPL-2.0
//
// Recent files, a document picker entry, Quick Look preview and the image
// editor. Honest empty state; every file action goes through FilesCenter
// (security-scoped bookmarks, conflict-safe writeback).

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import FloeModels
import FloeWorkspace

/// The Files tab root.
struct FilesView: View {
    @StateObject private var viewModel: FilesViewModel
    @StateObject private var center: FilesCenter
    @State private var lanTransfer: LANTransferView.Start?
    @State private var imageCreation: RemoteImageCreationView.Start?
    @State private var videoEditingAttachment: AttachmentRef?
    @State private var engineeringAttachment: AttachmentRef?
    @ObservedObject private var layoutPreferences = LayoutPreferences.shared

    init(center: FilesCenter) {
        self._center = StateObject(wrappedValue: center)
        _viewModel = StateObject(wrappedValue: FilesViewModel(center: center))
    }

    var body: some View {
        Group {
            if viewModel.recentFiles.isEmpty {
                ContentUnavailableView {
                    Label("tab.files", systemImage: "folder")
                } description: {
                    Text("empty.files")
                } actions: {
                    HStack {
                        Button("files.open") { viewModel.showingPicker = true }
                        Button("files.files_view.generate_image") { imageCreation = .init() }
                    }
                    .buttonStyle(.borderedProminent)
                    lanButton.buttonStyle(.bordered)
                }
            } else {
                recentList
            }
        }
        .background(FloeTheme.readingSurface)
        .navigationTitle("tab.files")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                lanButton
            }
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("files.open", systemImage: "doc.badge.plus") {
                        viewModel.showingPicker = true
                    }
                    Button("files.files_view.generate_image", systemImage: "wand.and.stars") {
                        imageCreation = .init()
                    }
                    Button("files.image.reference_action", systemImage: "photo.badge.plus") {
                        imageCreation = .init(useReferences: true)
                    }
                } label: {
                    Image(systemName: "plus.circle")
                }
                .accessibilityLabel("files.open")
                .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
            }
        }
        .sheet(isPresented: $viewModel.showingPicker) {
            DocumentPickerView { url in
                viewModel.showingPicker = false
                Task { await viewModel.didPickDocument(url: url) }
            }
            .ignoresSafeArea()
        }
        .sheet(item: $lanTransfer) { start in
            LANTransferView(start: start)
        }
        .sheet(item: $imageCreation) { start in
            RemoteImageCreationView(center: center, start: start)
        }
        .sheet(item: $viewModel.quickLookAttachment) { attachment in
            quickLookSheet(for: attachment)
        }
        // Recognized engineering formats use the same controlled read-only
        // package as workspace/IDE and chat attachments. Files only has a
        // single-file grant for picked documents, so sibling references are
        // reported rather than resolved outside that grant.
        .sheet(item: $engineeringAttachment) { attachment in
            engineeringSheet(for: attachment)
        }
        // The unified media workbench replaces the old single-file editor:
        // interactive crop/resize/color plus layers, undo/redo and export.
        .sheet(item: $viewModel.editingImage) { attachment in
            WorkbenchBootstrapSheet(
                center: center.environment.workbenchCenter,
                title: attachment.displayName,
                kind: .image,
                urls: (try? center.resolveURL(for: attachment)).map { [$0] } ?? [],
                owner: WorkbenchCenter.Owner(kind: .files, id: nil, environmentID: nil))
        }
        .sheet(item: $videoEditingAttachment) { attachment in
            WorkbenchBootstrapSheet(
                center: center.environment.workbenchCenter,
                title: attachment.displayName,
                kind: .video,
                urls: (try? center.resolveURL(for: attachment)).map { [$0] } ?? [],
                owner: WorkbenchCenter.Owner(kind: .files, id: nil, environmentID: nil))
        }
        .alert(item: $center.conflict) { conflict in
            Alert(
                title: Text("files.conflict.title"),
                message: Text(conflict.displayName),
                dismissButton: .default(Text("action.done")) {
                    center.conflict = nil
                }
            )
        }
    }

    private var lanButton: some View {
        Button { lanTransfer = .init() } label: {
            Label(WorkbenchText.t("局域网传输", "Local Network Transfer"), systemImage: "arrow.left.arrow.right.circle")
        }.accessibilityIdentifier("files.lan")
    }

    static func isVideoAttachment(_ attachment: AttachmentRef) -> Bool {
        let extensionName = (attachment.displayName as NSString).pathExtension.lowercased()
        return ["mp4", "mov", "m4v", "avi", "mkv", "webm"].contains(extensionName)
    }

    /// File-name display lines per the persisted layout options (1/2 lines,
    /// extension visibility, optional path).
    private func layoutDisplayLines(for attachment: AttachmentRef) -> [String] {
        layoutPreferences.fileDisplayLines(name: attachment.displayName,
                                           relativePath: attachment.relativePath)
    }

    private var recentList: some View {        List {
            ForEach(viewModel.recentFiles) { attachment in
                HStack {
                    Image(systemName: icon(for: attachment))
                        .foregroundStyle(FloeTheme.primary)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(layoutDisplayLines(for: attachment).enumerated()), id: \.offset) { index, line in
                            Text(line)
                                .font(.system(size: LayoutPreferences.shared.settings
                                    .fontSize(for: .files).pointSize))
                                .foregroundStyle(index == 0 ? .primary : .secondary)
                                .lineLimit(1)
                        }
                        Text(byteCount(attachment.byteCount))
                            .font(FloeTheme.Typography.metadata)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Menu {
                        Button {
                            if Self.isEngineeringAttachment(attachment) {
                                engineeringAttachment = attachment
                            } else {
                                viewModel.openQuickLook(attachment)
                            }
                        } label: {
                            Label("files.preview", systemImage: "eye")
                        }
                        .accessibilityIdentifier("files.row.preview")
                        Button(WorkbenchText.t("发送到附近设备", "Send to Nearby Device"), systemImage: "paperplane") {
                            if let source = try? center.resolveURL(for: attachment) {
                                lanTransfer = .init(file: .init(source, name: attachment.displayName))
                            } else {
                                lanTransfer = .init(inaccessible: true)
                            }
                        }
                        .accessibilityIdentifier("files.row.sendNearby")
                        if attachment.kind == .image {
                            Button("files.image.reference_action", systemImage: "photo.badge.plus") {
                                imageCreation = .init(useReferences: true, source: attachment)
                            }
                            .accessibilityIdentifier("files.row.referenceImage")
                            Button {
                                viewModel.openImageEditor(attachment)
                            } label: {
                                Label("files.edit_image", systemImage: "wand.and.stars")
                            }
                        }
                        if Self.isVideoAttachment(attachment) {
                            Button {
                                videoEditingAttachment = attachment
                            } label: {
                                Label(WorkbenchText.t("媒体工作台", "Media workbench"), systemImage: "film.stack")
                            }
                        }
                        Button(role: .destructive) {
                            viewModel.removeRecent(attachment)
                        } label: {
                            Label(WorkbenchText.t("从最近文件移除", "Remove from Recents"), systemImage: "trash")
                        }
                        .accessibilityIdentifier("files.row.removeRecent")
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel(Text("workspace.workspace_canvas_view.more"))
                    .accessibilityIdentifier("files.row.menu")
                    .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                }
                .frame(minHeight: FloeTheme.minimumTarget)
                .accessibilityIdentifier("files.row.\(attachment.id.uuidString)")
            }
            .onDelete { offsets in
                let targets = offsets.map { viewModel.recentFiles[$0] }
                for attachment in targets {
                    viewModel.removeRecent(attachment)
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    static func isEngineeringAttachment(_ attachment: AttachmentRef) -> Bool {
        guard let kind = EngineeringPreviewKind.identify(attachment.displayName) else {
            return false
        }
        return kind != .unsupported
    }

    private func engineeringSheet(for attachment: AttachmentRef) -> some View {
        Group {
            if let url = try? center.resolveURL(for: attachment) {
                EngineeringPreviewURLView(source: EngineeringPreviewSource(
                    url: url,
                    displayName: attachment.displayName,
                    includeSiblingResources: false,
                    startsSecurityScope: attachment.storage != .applicationSupport))
            } else {
                ContentUnavailableView {
                    Label("files.unavailable", systemImage: "doc.questionmark")
                } description: {
                    Text("files.unavailable.hint")
                }
            }
        }
    }

    private func quickLookSheet(for attachment: AttachmentRef) -> some View {
        Group {
            if let url = try? center.resolveURL(for: attachment) {
                NavigationStack {
                    QuickLookView(url: url)
                        .navigationTitle(attachment.displayName)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("action.done") { viewModel.quickLookAttachment = nil }
                            }
                        }
                }
            } else {
                ContentUnavailableView {
                    Label("files.unavailable", systemImage: "doc.questionmark")
                } description: {
                    Text("files.unavailable.hint")
                }
            }
        }
    }

    private func icon(for attachment: AttachmentRef) -> String {
        switch attachment.kind {
        case .image: "photo"
        case .document: "doc"
        case .audio: "waveform"
        case .other: "doc"
        }
    }

    private func byteCount(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
#endif
