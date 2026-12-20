// FloeApp — Integrated IDE left sidebar.
//
// SPDX-License-Identifier: MPL-2.0
//
// The IDE's own left sidebar replaces the modal source-control sheet: the
// same `SourceControlCenter`/`SourceControlView` services render inside the
// workbench chrome, so staged/unstaged/untracked trees, diff, stage, unstage,
// commit and safe initialize stay available while the editor is visible.
// Ownership is pinned to the workspace the IDE was opened for; a global
// workspace or task switch is reported instead of silently showing another
// repository.
//
// The same sidebar hosts the native file tree/search mode
// (`FileTreeView`/`FileTreeViewModel`), so the native editing kernel keeps a
// workspace tree with rename/move/create/delete and file+content search
// without depending on the Web workbench.

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import FloeCore
import FloeWorkspace

enum IDESidebarMode: String, Identifiable, CaseIterable, Sendable {
    case files
    case search
    case sourceControl

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: IDELanguageRunText.t("文件", "Files")
        case .search: IDELanguageRunText.t("搜索", "Search")
        case .sourceControl: IDELanguageRunText.t("源码管理", "Source Control")
        }
    }

    var systemImage: String {
        switch self {
        case .files: "folder"
        case .search: "magnifyingglass"
        case .sourceControl: "arrow.triangle.branch"
        }
    }
}

struct IDESidebar: View {
    let mode: IDESidebarMode
    @ObservedObject var center: WorkspaceCenter
    @ObservedObject var sourceControl: SourceControlCenter
    /// The workspace this IDE session was opened for; nil when it was opened
    /// without one.
    let workspaceID: UUID?
    let workspaceName: String
    /// The workspace root this IDE session was opened for. The source-control
    /// pane is pinned to it: a switch to another workspace locks its writes
    /// instead of operating the global center's new repository.
    let pinnedRootURL: URL?
    var onClose: () -> Void
    /// Native file-tree selection. The IDE routes the path to the native text
    /// pane or to the typed viewer tab, never to a text decode.
    var onOpenFile: (String) -> Void = { _ in }

    @State private var addingProject = false
    @StateObject private var tree: FileTreeViewModel

    init(
        mode: IDESidebarMode,
        center: WorkspaceCenter,
        sourceControl: SourceControlCenter,
        workspaceID: UUID?,
        workspaceName: String,
        pinnedRootURL: URL?,
        onClose: @escaping () -> Void,
        onOpenFile: @escaping (String) -> Void = { _ in }
    ) {
        self.mode = mode
        self.center = center
        self.sourceControl = sourceControl
        self.workspaceID = workspaceID
        self.workspaceName = workspaceName
        self.pinnedRootURL = pinnedRootURL
        self.onClose = onClose
        self.onOpenFile = onOpenFile
        _tree = StateObject(wrappedValue: FileTreeViewModel(center: center))
    }

    private var pinnedWorkspaceIsCurrent: Bool {
        guard let workspaceID else { return false }
        return center.currentWorkspace?.id == workspaceID
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Label(mode.title, systemImage: mode.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 0)
                if mode == .files && pinnedWorkspaceIsCurrent {
                    Button { addingProject = true } label: {
                        Image(systemName: "plus").frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(IDELanguageRunText.t("专业工程", "Professional Project"))
                    .accessibilityIdentifier("workspace.ide.newProject")
                    .sheet(isPresented: $addingProject) {
                        WorkspaceProfessionalComposer(center: center, parent: "") { path in
                            Task {
                                await tree.loadRoot()
                                guard pinnedWorkspaceIsCurrent else { return }
                                onOpenFile(path)
                            }
                        }
                    }
                }
                Button {
                    refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                .disabled(!pinnedWorkspaceIsCurrent)
                .accessibilityLabel(IDELanguageRunText.t("刷新", "Refresh"))
                .accessibilityIdentifier("workspace.ide.sidebar.refresh")
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                .accessibilityLabel(IDELanguageRunText.t("关闭侧边栏", "Close sidebar"))
                .accessibilityIdentifier("workspace.ide.sidebar.close")
            }
            .padding(.horizontal, 8)
            .frame(minHeight: FloeTheme.minimumTarget)
            .background(FloeTheme.sidebarSurface)
            Divider()
            if !pinnedWorkspaceIsCurrent {
                Label(
                    String(format: IDELanguageRunText.t("当前工作区已切换；此处仍显示“%@”。", "The current workspace changed; this still shows “%@”."), workspaceName),
                    systemImage: "exclamationmark.triangle"
                )
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.bar)
                .accessibilityIdentifier("workspace.ide.sidebar.ownershipNotice")
            }
            modeContent.floeRouteFade(mode)
        }
        .background(FloeTheme.readingSurface)
        // An explicit container keeps the sidebar itself discoverable; without
        // it SwiftUI inherits the identifier into every child.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.ide.sidebar")
    }

    @ViewBuilder
    private var modeContent: some View {
        switch mode {
        case .files, .search:
            // Files and search share a single file tree.
            FileTreeView(viewModel: tree, showsToolbar: mode == .search, dense: true) { path in
                onOpenFile(path)
            }
            .task { await tree.loadRoot() }
            .disabled(!pinnedWorkspaceIsCurrent)
            .accessibilityIdentifier(mode == .search ? "workspace.ide.sidebar.search" : "workspace.ide.sidebar.files")
        case .sourceControl:
            SourceControlView(center: sourceControl, pinnedRootURL: pinnedRootURL)
                .id(workspaceID?.uuidString ?? "no-workspace")
        }
    }

    private func refresh() {
        switch mode {
        case .files, .search:
            Task { await tree.loadRoot() }
        case .sourceControl:
            // A locked (switched-away) pane never drives a global refresh.
            if pinnedWorkspaceIsCurrent {
                Task { await sourceControl.refreshRepository() }
            }
        }
    }
}

/// Compact-width presentation: a slide-over drawer over the workbench with a
/// dismiss scrim, so iPhone keeps the editor visible underneath.
struct IDESidebarDrawer<Content: View>: View {
    let mode: IDESidebarMode?
    var onDismiss: () -> Void
    @ViewBuilder var content: (IDESidebarMode) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack(alignment: .leading) {
            if let mode {
                Color.black.opacity(0.25)
                    .ignoresSafeArea()
                    .onTapGesture { onDismiss() }
                    .accessibilityLabel(IDELanguageRunText.t("关闭侧边栏", "Close sidebar"))
                    .transition(reduceMotion ? .identity : .opacity)
                content(mode)
                    .frame(maxWidth: 320)
                    .frame(maxHeight: .infinity)
                    .background(FloeTheme.readingSurface)
                    .transition(FloeTheme.panelTransition(from: .leading, reduceMotion: reduceMotion))
            }
        }
        .allowsHitTesting(mode != nil)
        .accessibilityHidden(mode == nil)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("workspace.ide.sidebar.drawer")
    }
}
#endif
