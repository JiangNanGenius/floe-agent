// SPDX-License-Identifier: MPL-2.0

import AppKit
import Darwin
import FloeMacBridgeProtocol
import FloeMacSelfCore
import FloeModels
import Quartz
import SwiftUI
import UniformTypeIdentifiers

/// An open/preview artifact event reported by the workspace files UI.
/// Shared by the full Files workspace and the task inspector embedding.
enum MacWorkspaceArtifactEvent: Sendable, Equatable {
    /// The user asked to open the file with its default macOS application.
    case opened(URL)
    /// The file became the focused inline preview.
    case previewed(URL)
}

/// The same descriptor-pinned publication used when the user imports a file
/// from Finder into the task inspector.
enum MacWorkspaceFileImport {
    static func save(_ source: URL, in root: URL) throws -> URL {
        let name = try MacWorkspaceFolderSnapshot.importFile(source, into: root, in: root)
        return root.appendingPathComponent(name)
    }
}

/// How the inline preview/editor is arranged next to the file list.
enum MacWorkspaceFilesLayout: Sendable {
    /// Pick side-by-side or stacked automatically from the available width.
    /// This is the default and is safe for both the full Files workspace
    /// column and the narrow task-inspector column.
    case adaptive
    /// Always show the file list and the inline preview/editor side by side.
    case split
    /// Always stack the file list above the inline preview/editor.
    case stacked
    /// Inspector browsing flow for the narrow task-sidebar column, mirroring
    /// the iPad `FileInspectorView`: the file list fills the whole column
    /// first, and selecting a file pushes its preview (or the text editor)
    /// as the next page in place of the list, with a Back button returning
    /// to the list. Unlike `.stacked`, the preview/editor never squeezes the
    /// list into a half-height pair inside the narrow column.
    case inspector
}

/// Real Mac workspace files + preview surface.
///
/// One shared view backs both the full "Files" workspace column and the task
/// inspector sidebar; embed it in either location without any changes.
///
/// Optional wiring callbacks (all default to nil, so the existing
/// `MacWorkspaceFilesView(insertInDraft:canInsertInDraft:)` call site keeps
/// compiling unchanged):
/// - `onFolderPicked`: receives the resolved root the user selects in the
///   folder picker. Restoring a bookmark only opens the folder.
/// - `onAttachmentsChanged`: fired with the current tracked attachment URLs
///   (sorted by name) every time the set changes. Attachments are verified
///   regular files inside the granted root; nothing outside the root is ever
///   reported. When `taskAttachmentURLs` is non-nil this callback carries the
///   candidate set after each add/remove and the view stores nothing (see
///   below).
/// - `onArtifact`: fired with `.opened` when a file is opened in its default
///   app, and `.previewed` when a file becomes the focused inline preview.
///
/// `taskAttachmentURLs`: when the host composer already tracks staged file
/// URLs for the active task, inject them here. While non-nil, every
/// attachment badge/add/remove reads this set verbatim and each mutation only
/// proposes the candidate set through `onAttachmentsChanged` — the view keeps
/// no copy, so the display can never go stale after a send or after a
/// composer-side removal. While nil, the view falls back to tracking the set
/// locally (the original behavior). The "a run is in progress" attach gate is
/// the host's `canInsertInDraft`.
///
/// `layout` selects the inline arrangement: `.adaptive` (the default) measures
/// the available width and switches between side-by-side and stacked, so one
/// instance works both as the full Files workspace and inside the task
/// inspector; `.split` and `.stacked` pin the arrangement when the host wants
/// explicit control; `.inspector` gives the narrow task-inspector column the
/// iPad file-inspector browsing flow — list first, preview/editor pushed in
/// place, Back returning to the list — and leaves every selection,
/// attachment, editing and security behavior to the existing paths.
///
/// `fixedRootURL` (default `nil`) pins the root to a host-resolved directory
/// that carries no bookmark — the app-owned default conversations directory
/// is the current use. It behaves exactly like `fixedRootBookmark`: the user
/// cannot close or change the folder, nothing is persisted here, and an
/// unreadable or missing directory shows the fixed-root unavailable state
/// instead of the picker.
///
/// `remembersRoot` (default `true`) persists the chosen root as a bookmark so
/// the folder survives relaunch. Smoke/embedder hosts that must never touch
/// production state pass `false`; in addition, `FLOE_MAC_HOST_SMOKE` builds
/// never restore a saved bookmark.
///
/// Security model (unchanged from the original view): every read, preview,
/// drag, attach, import, and save goes through `MacWorkspaceFolderSnapshot`
/// containment checks, `O_NOFOLLOW` descriptor verification, and
/// `BridgeAbsoluteFileRead.isSecretPath`, so no path outside the chosen root —
/// and no credential material — is ever read or written. Lightweight text
/// editing (UTF-8, at most 32 KB, no NUL bytes) saves in place on Command-S:
/// the bytes are staged as an exclusive temp file inside the pinned
/// directory with the opened file's metadata (permissions, ACLs, extended
/// attributes) and atomically exchanged with it (`renameatx_np(RENAME_SWAP)`
/// — never a plain rename) after the on-disk revision still matches the
/// identity captured at open, so an external edit or a path replacement is a
/// conflict that leaves the original recoverable and keeps the user's text in
/// the editor. The
/// separate "Save a Copy" keeps the earlier behavior: the text is published
/// under a new, previously non-existing name (`RENAME_EXCL` hard-link
/// exchange inside a pinned directory) and the editor switches to that file,
/// with bounded read-back verification before the save is accepted.
///
/// Office documents (`.docx`, `.xlsx`, `.pptx`) keep Quick Look as their visual
/// preview and add "Edit Body…" and "Quote Body in Task". Body reading reuses
/// `FloeDocuments.OfficeDocumentService` through `MacWorkspaceFileOperations`
/// with the iPad 425 `StudioOfficePage` visible-cell rules (visible sheets and
/// unhidden cells only, slide text without speaker notes, Word body/headers/
/// footers). Saving an Office edit always writes a separate editable copy
/// through a private 0700 staging directory inside the workspace and publishes
/// it under a fresh `RENAME_EXCL` name after SHA-256/identity conflict checks;
/// the original is never overwritten, and the copy can be opened in an
/// external macOS application.
struct MacWorkspaceFilesView: View {
    #if FLOE_MAC_HOST_SMOKE
    static let syncEditorRequest = Notification.Name("FloeMacWorkspaceFilesView.SyncEditorRequest")

    @MainActor
    final class SyncEditorRequest {
        let url: URL
        let replacement: String?
        var accepted = false
        var text: String?
        var panel: String?

        init(url: URL, replacement: String?) {
            self.url = url
            self.replacement = replacement
        }
    }
    #endif

    let insertInDraft: (String) -> Void
    var canInsertInDraft: Bool
    var officeOwner: UUID? = nil
    var officeReply: ((UUID) -> String?)? = nil
    var remembersRoot: Bool = true
    var recoveryWorkspaceID: UUID? = nil
    var fixedRootBookmark: Data?
    var fixedRootURL: URL? = nil
    var fixedPrivateWorkspace: WorkspaceRecord? = nil
    var privateTaskRootBase: URL? = nil
    var managedConversationsRoot: URL? = nil
    var recentlyDeletedDirectory: URL? = nil
    var workspaceRevision: UUID? = nil
    /// When the host composer tracks staged file URLs for the active task it
    /// injects them here; while non-nil the UI reads this set verbatim and
    /// mutations only propose candidates through `onAttachmentsChanged`.
    var taskAttachmentURLs: Set<URL>? = nil
    var protectedDraftFiles: () -> Set<URL> = { [] }
    var onFolderPicked: ((URL) -> Void)? = nil
    var onAttachmentsChanged: (([URL]) -> Void)? = nil
    var canChangeFiles: () -> Bool = { true }
    var officeRegistration: WorkspaceRecord? = nil
    var officeScopeCurrent: (UUID?) -> Bool = { _ in false }
    var copyScopeCurrent: () -> Bool = { false }
    // Standalone panels have no task owner. The unified host supplies all three.
    var draftSelectionID: UUID? = nil
    var onPanelPresence: (UUID, Bool) -> Void = { _, _ in }
    var isCurrentPanel: (UUID) -> Bool = { _ in true }
    var onPendingChanges: ((Bool) -> Void)? = nil
    var onArtifact: ((MacWorkspaceArtifactEvent) -> Void)? = nil
    var layout: MacWorkspaceFilesLayout = .adaptive
    var findRequest: UUID? = nil
    /// Display-only ownership labels for immediate folder children of the
    /// app-owned default conversations root, keyed by real folder basename
    /// (the per-task UUID). The host supplies known conversation titles;
    /// every filesystem operation keeps the real name and URL.
    var rootFolderLabels: [String: String] = [:]
    /// Task-inspector mode without a usable host-provided per-task root: the
    /// surface shows an unavailable state with a choose-project action instead
    /// of the folder picker, and the remembered ad-hoc bookmark is never
    /// restored. Space's custom selection is a different mode and keeps its
    /// own restore path.
    var requiresTaskRoot = false
    var onChooseProject: (() -> Void)? = nil
    var parked = false
    var returnToEditor: (() -> Bool) -> Bool = { _ in false }
    @State private var needsParentCheck = false
    @State private var returnFailed = false

    @FocusState private var filterFocused: Bool
    @Environment(\.locale) private var locale
    @AppStorage("floe.mac.workspace.files.rootBookmark") private var savedRootBookmark: Data?
    @State private var root: URL?
    @State private var directory: URL?
    @State private var entries: [MacWorkspaceFileEntry] = []
    @State private var selection: Set<URL> = []
    @State private var focused: URL?
    @State private var filter = ""
    @State private var restoringRoot = true
    @State private var reloadID = UUID()
    @State private var listedReloadID: UUID?
    @State private var loading = false
    @State private var limited = false
    @State private var failed = false
    @State private var attachments: Set<URL> = []
    @State private var editing: MacWorkspaceTextEditSession?
    @Environment(\.isEnabled) private var panelEnabled
    @State private var panelInstance = UUID()
    @State private var editEpoch = UUID()
    @State private var pendingReload: MacWorkspaceReadTicket?
    @State private var conflictTicket: MacWorkspaceReadTicket?
    @State private var launchEpoch = UUID()
    @State private var launchFocus: URL?
    @State private var handoff: MacWorkspaceExternalFile?
    @State private var previewRevision = UUID()
    @State private var officeEditing: MacWorkspaceOfficeEditSession?
    @State private var officeLoadingURL: URL?
    @State private var quotingOfficeURL: URL?
    private enum CopyState { case notCreated, unverified, verified }
    // Only the original in-memory editor can display this status. A change of
    // visit drops the destination name even when the dirty editor is retained.
    @State private var copyReceipt: (session: UUID, state: CopyState, selection: UUID?, name: String?)?
    @State private var savedOfficeCopy: MacWorkspaceOfficeSavedCopy?
    @State private var officeErrorMessage: String?
    @State private var officeConflict: MacOfficeConflict?
    @State private var officeTextReceipt: String?
    @State private var pendingOfficeVersion: MacWorkspaceFileIdentity?
    @State private var pendingOfficeRevision: UUID?
    @State private var importingText = false
    @State private var fileImportsInProgress = 0
    @State private var dropImportStatus: String?
    @State private var showTextImportError = false
    @State private var showSaveError = false
    @State private var showConflict = false
    @State private var pendingClose: MacWorkspaceReadTicket?
    @State private var showScopeAlert = false
    @State private var htmlSite: MacWorkspaceHTMLSite?
    @State private var mutationRequest: FileMutationRequest?
    @State private var mutationError: String?
    @State private var mutationInProgress = false
    @State private var restoreHistory: [MacWorkspaceFileOperations.TrashReceipt] = []
    @State private var showRecentlyDeleted = false
    @State private var recentDeletions: [MacWorkspaceTrashRecord] = []
    @State private var unavailableDeletions: Set<UUID> = []
    @State private var deletionSelection: Set<UUID> = []
    @State private var deletionNotice: String?
    @State private var loadingDeletions = false
    @State private var deletionLoadFailed = false
    @State private var latestTrashIDs: Set<UUID> = []
    @State private var showTrashFinderNotice = false
    @State private var trashFinderDirectory: URL?
    @State private var trashOriginalDirectory: URL?

    private struct FileMutationRequest: Identifiable, Sendable {
        enum Action: Sendable { case create, rename, trash }
        let id = UUID()
        let action: Action
        let root: URL
        let operations: MacWorkspaceFileOperations
        /// Identities pinned when the user opened the action. Empty for
        /// create; exactly one for rename; one per selected item for trash,
        /// where a batch shares this single confirmation and per-item guard.
        let items: [MacWorkspaceFileOperations.Item]
        /// Selected rows that could not even be pinned (inaccessible or
        /// already gone when the action opened). They are reported as
        /// failures of the same confirmed run instead of vanishing silently.
        let skipped: [MacWorkspaceFileOperations.TrashBatchFailure]
    }

    // Keep the edit sessions and registry on the mounted panel. Remove the
    // actual controls (including Command-S, focus and accessibility) off scope.
    @ViewBuilder private var displayedContents: some View {
        if parked || needsParentCheck {
            parkedEditor
        } else {
            fileContents
        }
    }

    private var parkedEditor: some View {
        VStack(spacing: 12) {
            if editing?.dirty == true || officeEditing?.dirty == true {
                Text(t("已保留原文件的未保存修改", "Unsaved edits kept for the original file"))
                    .font(.headline)
                if returnFailed || !parked {
                    Text(t("暂时无法返回。请检查原任务、目录和访问权限。如有待发送附件，请先处理附件。",
                           "Can’t return yet. Check the original task, folder and access. Resolve any pending attachments first."))
                }
                Button(t("返回原编辑位置", "Return to Editor")) {
                    guard panelEnabled, isCurrentPanel(panelInstance) else { return }
                    if parked {
                        returnFailed = !returnToEditor({ editorParentCurrent })
                    } else if canChangeFiles() {
                        recheckEditorParent()
                    }
                }
                .accessibilityIdentifier("workspace.files.returnToEditor")
                Button(t("放弃原修改…", "Discard Original Edits…"), role: .destructive) {
                    guard panelEnabled, isCurrentPanel(panelInstance) else { return }
                    closeEdits()
                }
                .accessibilityIdentifier("workspace.files.discardParked")
            } else {
                ProgressView(t("正在完成原文件操作…", "Finishing the previous file operation…"))
            }
        }
        .multilineTextAlignment(.center)
        .disabled(editing?.saving == true || officeEditing?.saving == true || officeLoadingURL != nil)
        .padding()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var editorParentCurrent: Bool {
        (editing?.operations ?? officeEditing?.operations)?.parentIsCurrent() == true
    }

    private func recheckEditorParent() {
        needsParentCheck = (editing?.dirty == true || officeEditing?.dirty == true) && !editorParentCurrent
        if !needsParentCheck { checkReturn() }
    }

    private var fileContents: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let handoff { externalStatus(handoff) }
            copyStatus
            if restoringRoot {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if directory == nil && fixedRootBookmark != nil {
                ContentUnavailableView(t("无法读取项目文件夹", "Project Folder Unavailable"),
                                       systemImage: "folder.badge.questionmark")
            } else if directory == nil && (fixedRootURL != nil || fixedPrivateWorkspace != nil) {
                ContentUnavailableView(t("无法读取任务文件夹", "Task Files Unavailable"),
                                       systemImage: "folder.badge.questionmark")
            } else if directory == nil && requiresTaskRoot {
                ContentUnavailableView {
                    Label(t("任务文件不可用", "Task Files Unavailable"), systemImage: "folder.badge.questionmark")
                } description: {
                    Text(t("此任务还没有可用的文件工作区。为任务选择一个项目后即可浏览和附加文件。",
                           "This task has no file workspace yet. Choose a project to browse and attach files."))
                } actions: {
                    if let onChooseProject {
                        Button(t("选择项目…", "Choose Project…")) { onChooseProject() }
                            .disabled(!canChangeFiles())
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if directory == nil {
                ContentUnavailableView {
                    Label(t("选择文件夹", "Choose a Folder"), systemImage: "folder")
                } description: {
                    Text(t("查看文件，或在其他应用中打开。", "Browse files and open them in other apps."))
                } actions: {
                    Button(t("选择文件夹…", "Choose Folder…"), action: chooseFolder)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loading && editing == nil && officeEditing == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if failed && editing == nil && officeEditing == nil {
                ContentUnavailableView {
                    Label(t("无法读取此文件夹", "Couldn’t Read This Folder"), systemImage: "folder.badge.questionmark")
                } actions: {
                    Button(t("重试", "Retry")) { reloadID = UUID() }
                }
            } else {
                adaptiveContent
            }
        }
    }

    private var filePanelLifecycle: some View {
        displayedContents
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .disabled(mutationInProgress)
        .task { await restoreSavedRoot() }
        .background(returnObserver)
        .task(id: parked || needsParentCheck ? nil : reloadID) {
            if !parked && !needsParentCheck { await loadDirectory() }
        }
        .background(MacEditorRecoveryRegistration(text: editing?.entry.url, office: officeEditing?.entry.url))
        .onReceive(NotificationCenter.default.publisher(for: MacProjectRecoveryStore.didChangeNotification)
            .receive(on: RunLoop.main)) { _ in
                if !hasPendingChanges { reloadID = UUID() }
            }
        .onAppear {
            onPanelPresence(panelInstance, true)
            reportPending()
        }
        .onDisappear {
            onPanelPresence(panelInstance, false)
            cancelFileCallbacks()
        }
        .onChange(of: draftSelectionID) {
            // Two drafts can have the same root and no Office owner. Keep the editor.
            cancelFileCallbacks()
            reportPending()
        }
        .onChange(of: parked) { _, away in
            cancelFileCallbacks()
            returnFailed = false
            if away {
                officeEditing?.cell.invalidateBindings()
                filterFocused = false
                conflictTicket = nil
                showConflict = false
                savedOfficeCopy = nil
                needsParentCheck = true
            } else {
                recheckEditorParent()
            }
        }
        .onChange(of: hasPendingChanges) { reportPending() }
        #if FLOE_MAC_HOST_SMOKE
        .onReceive(NotificationCenter.default.publisher(for: Self.syncEditorRequest)) { notification in
            guard let request = notification.object as? SyncEditorRequest, !request.accepted else { return }
            request.panel = "folder=\(directory?.lastPathComponent ?? "none"), files=\(entries.map(\.name)), loading=\(loading)"
            let requestedPath = request.url.resolvingSymlinksInPath().standardizedFileURL.path
            guard let entry = entries.first(where: { $0.url.standardizedFileURL.path == requestedPath }),
                  isEditableText(entry) else { return }
            request.accepted = true
            if editing?.entry.url != entry.url { edit(entry) }
            Task { @MainActor in
                let deadline = ContinuousClock.now + .seconds(2)
                while editing?.entry.url != entry.url && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(30))
                }
                guard editing?.entry.url == entry.url else { return }
                if let replacement = request.replacement { editorBinding.wrappedValue = replacement }
                request.text = editing?.text
            }
        }
        #endif
    }

    private var filePanelSheets: some View {
        filePanelLifecycle
        .onChange(of: workspaceRevision) { reloadID = UUID() }
        .onChange(of: officeRegistration) {
            copyReceipt?.name = nil
            if officeEditing != nil { cancelFileCallbacks() }
        }
        .onChange(of: findRequest) { _, request in
            if !parked, !needsParentCheck, request != nil, directory != nil, !loading, !failed { filterFocused = true }
        }
        .onChange(of: selection) { _, newSelection in
            editEpoch = UUID()
            guard newSelection.count == 1, let url = newSelection.first,
                  let entry = entries.first(where: { $0.url == url }), entry.openable else { return }
            focused = url
            onArtifact?(.previewed(url))
        }
        .sheet(item: $htmlSite) { site in
            MacWorkspaceHTMLPreview(site: site)
        }
        .onChange(of: root) { _, _ in
            htmlSite = nil; mutationRequest = nil; restoreHistory = []; latestTrashIDs = []
            showRecentlyDeleted = false; recentDeletions = []; unavailableDeletions = []
            savedOfficeCopy = nil
        }
        .sheet(isPresented: $showRecentlyDeleted) { recentlyDeletedSheet }
        .sheet(item: $mutationRequest) { request in
            FileActionSheet(
                title: mutationTitle(request.action), initial: request.action == .rename ? request.items.first?.name ?? "" : "",
                trashName: request.action == .trash ? trashConfirmationText(request.items) : nil,
                confirm: { name in perform(request, name: name) }
            )
        }
    }

    private var filePanelActions: some View {
        filePanelSheets
        .alert(t("文件操作未完成", "File Action Couldn’t Finish"), isPresented: Binding<Bool>(
            get: { mutationError != nil }, set: { if !$0 { mutationError = nil } }
        )) { Button(t("好", "OK"), role: .cancel) {} } message: {
            Text(verbatim: mutationError ?? "")
        }
        .alert(t("已移到废纸篓", "Moved to Trash"), isPresented: $showTrashFinderNotice) {
            Button(t("在 Finder 中打开废纸篓", "Open Trash in Finder")) {
                openTrashInFinder(directory: trashFinderDirectory)
            }
            Button(t("打开原文件夹", "Open Original Folder")) {
                if let trashOriginalDirectory { _ = NSWorkspace.shared.open(trashOriginalDirectory) }
            }
            Button(t("好", "OK"), role: .cancel) {}
        } message: {
            Text(t("如需恢复，请将项目从 Finder 的废纸篓拖回原文件夹。", "To restore the item, drag it from the Trash in Finder to its original folder."))
        }
        .alert(t("无法读取文本", "Couldn’t Read Text"), isPresented: $showTextImportError) {
            Button(t("确定", "OK"), role: .cancel) {}
        } message: {
            Text(t("请选择 32 KB 以内的 UTF-8 文本文件。", "Choose a UTF-8 text file of 32 KB or less."))
        }
        .alert(t("无法保存文件", "Couldn’t Save File"), isPresented: $showSaveError) {
            Button(t("确定", "OK"), role: .cancel) {}
        } message: {
            Text(t("请确认文件仍在所选文件夹内，且未被其他应用锁定。",
                   "Make sure the file is still inside the chosen folder and not locked by another app."))
        }
        .alert(t("保存冲突", "Save Conflict"), isPresented: $showConflict) {
            Button(t("取消", "Cancel"), role: .cancel) {}
            Button(t("放弃修改并重新加载", "Discard Changes & Reload"), role: .destructive) {
                if let conflictTicket { reloadEditor(ifCurrent: conflictTicket) }
            }
            Button(t("另存副本", "Save a Copy")) {
                if let conflictTicket, accepts(conflictTicket) { saveEditsAsCopy() }
            }
        } message: {
            Text(t("文件在打开后被其他应用修改或替换，因此没有覆盖它。你的更改仍保留在编辑器中，可另存副本或重新加载。",
                   "The file was changed or replaced by another app after it was opened, so it was not overwritten. Your edits remain in the editor; save a copy or reload."))
        }
    }

    private var filePanelOfficeAlerts: some View {
        filePanelActions
        .alert(t("保存冲突", "Save Conflict"), isPresented: Binding<Bool>(
            get: { officeConflict != nil }, set: { if !$0 { officeConflict = nil } }
        ), presenting: officeConflict) { conflict in
            Button(t("取消", "Cancel"), role: .cancel) {}
            Button(t("另存修改内容为文本", "Save Changes as Text")) {
                exportOfficeChanges(conflict)
            }
            Button(t("放弃修改并重新加载", "Discard Changes & Reload"), role: .destructive) {
                reloadEditor(ifCurrent: conflict.ticket, expectedOfficeVersion: conflict.version,
                             expectedRevision: conflict.revision)
            }
        } message: { _ in
            Text(t("原件已更改。选择“另存修改内容为文本”只在当前文件夹新建 .txt，保留修改位置和修改后的文字。不会保存 Office 文档或合并外部修改。草稿仍在编辑器中。",
                   "The original changed. Save Changes as Text creates a new .txt here with edited locations and values only. It won’t save the Office document or merge external changes. Your draft stays open."))
        }
        .alert(t("另存修改内容为文本", "Save Changes as Text"), isPresented: Binding<Bool>(
            get: { officeTextReceipt != nil }, set: { if !$0 { officeTextReceipt = nil } }
        )) {
            Button(t("好", "OK"), role: .cancel) {}
        } message: {
            Text(verbatim: officeTextReceipt ?? "")
        }
        .alert(t("Office 正文不可用", "Office Body Unavailable"), isPresented: Binding<Bool>(
            get: { officeErrorMessage != nil }, set: { if !$0 { officeErrorMessage = nil } }
        )) {
            Button(t("好", "OK"), role: .cancel) { officeErrorMessage = nil }
        } message: {
            Text(verbatim: officeErrorMessage ?? "")
        }
    }

    var body: some View {
        filePanelOfficeAlerts
        .alert(t("已另存可编辑副本", "Editable Copy Saved"), isPresented: Binding<Bool>(
            get: { visibleOfficeCopy != nil }, set: { if !$0 { savedOfficeCopy = nil } }
        )) {
            Button(t("用外部应用打开副本", "Open Copy in External App")) {
                if let copy = visibleOfficeCopy, editorParentCurrent { openOfficeCopyExternally(copy.url) }
                savedOfficeCopy = nil
            }
            Button(t("打开方式…", "Open With…")) {
                if let copy = visibleOfficeCopy, editorParentCurrent { openOfficeCopyExternally(copy.url, chooseApp: true) }
                savedOfficeCopy = nil
            }
            Button(t("好", "OK"), role: .cancel) { savedOfficeCopy = nil }
        } message: {
            Text(t("已创建“\(visibleOfficeCopy?.name ?? "")”，原文件未更改。",
                   "Created “\(visibleOfficeCopy?.name ?? "")”. The original file was not changed."))
        }
        .alert(t("放弃未保存的更改？", "Discard Unsaved Changes?"), isPresented: Binding<Bool>(
            get: { pendingClose != nil }, set: { if !$0 { pendingClose = nil } }
        ), presenting: pendingClose) { ticket in
            Button(t("放弃更改", "Discard Changes"), role: .destructive) {
                // Discarding the retained session needs no file access.
                guard panelEnabled, isCurrentPanel(panelInstance), ticket == currentReadTicket else { return }
                needsParentCheck = false
                editing = nil
                officeEditing = nil
            }
            Button(t("继续编辑", "Keep Editing"), role: .cancel) {}
        } message: { _ in
            Text(t("关闭编辑器将丢弃此文件未保存的修改。", "Closing the editor discards unsaved changes to this file."))
        }
        .alert(t("超出所选文件夹", "Outside the Chosen Folder"), isPresented: $showScopeAlert) {
            Button(t("确定", "OK"), role: .cancel) {}
        } message: {
            Text(t("只能引用或导入所选文件夹内的文件。", "Only files inside the chosen folder can be referenced or imported."))
        }
    }

    // MARK: - Layout

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(directory?.lastPathComponent.nonEmpty ?? t("文件", "Files"), systemImage: "folder")
                    .font(.headline)
                    .lineLimit(1)
                    .contextMenu {
                        if directory != nil && !rootIsFixed {
                            Button(t("关闭文件夹", "Close Folder"), action: clearFolder)
                                .disabled(hasPendingChanges)
                        }
                    }
                Spacer()
                if directory != nil {
                    Menu {
                        Button(mutationTitle(.create), systemImage: "folder.badge.plus") { prepare(.create) }
                            .disabled(!canManageHere)
                        if let entry = selectedEntries.count == 1 ? selectedEntries.first : (selection.isEmpty ? focusedEntry : nil) {
                            mutationItems(entry)
                        } else if selectedEntries.count > 1 {
                            batchTrashItem(selectedEntries)
                        }
                        if recentlyDeletedDirectory != nil {
                            Divider()
                            Button(t("最近删除", "Recently Deleted"), systemImage: "trash") { showRecentlyDeleted = true }
                                .accessibilityIdentifier("workspace.files.recentlyDeleted")
                        }
                        if let receipt = restoreHistory.last {
                            Divider()
                            Button(t("放回“\(receipt.item.name)”", "Put Back “\(receipt.item.name)”"), systemImage: "arrow.uturn.backward") {
                                restore(receipt)
                            }
                            .disabled(!canChangeFiles() || hasPendingChanges)
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: FloeTheme.minimumTarget, height: FloeTheme.minimumTarget)
                            .contentShape(Rectangle())
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(t("管理文件", "Manage Files"))
                    .accessibilityLabel(t("管理文件", "Manage Files"))
                    .accessibilityIdentifier("workspace.files.manage")
                    if let receipt = restoreHistory.last {
                        Button { restore(receipt) } label: { Image(systemName: "arrow.uturn.backward") }
                            .help(t("放回“\(receipt.item.name)”", "Put Back “\(receipt.item.name)”"))
                            .accessibilityLabel(t("放回“\(receipt.item.name)”", "Put Back “\(receipt.item.name)”"))
                            .accessibilityIdentifier("workspace.files.restore")
                            .disabled(!canChangeFiles() || hasPendingChanges)
                    }
                    Button { goUp() } label: { Image(systemName: "arrow.up") }
                        .help(t("上一级", "Enclosing Folder"))
                        .accessibilityLabel(t("上一级", "Enclosing Folder"))
                        .accessibilityIdentifier("workspace.files.up")
                        .keyboardShortcut(.upArrow, modifiers: .command)
                        .disabled(directory == root)
                    Button {
                        checkReturn()
                        if editing == nil && officeEditing == nil { reloadID = UUID() }
                    } label: { Image(systemName: "arrow.clockwise") }
                        .help(t("刷新", "Refresh"))
                        .accessibilityLabel(t("刷新", "Refresh"))
                        .accessibilityIdentifier("workspace.files.reload")
                    Button(action: revealRootInFinder) {
                        Image(systemName: "folder")
                    }
                    .help(t("在 Finder 中显示根文件夹", "Reveal Root in Finder"))
                    .accessibilityLabel(t("在 Finder 中显示根文件夹", "Reveal Root in Finder"))
                    .accessibilityIdentifier("workspace.files.revealRoot")
                    if let application = MacExternalFileOpening.codeApplication {
                        Button {
                            guard let root, let operations = try? MacWorkspaceFileOperations(root: root, directory: root,
                                managedConversationsRoot: managedConversationsRoot ?? fixedRootURL) else { return }
                            MacExternalFileOpening.open(operations.directory, in: application)
                        } label: { Image(systemName: "chevron.left.forwardslash.chevron.right") }
                        .help("mac.external.projectInCode")
                        .accessibilityLabel("mac.external.projectInCode")
                        .accessibilityIdentifier("workspace.files.openProjectInCode")
                    }
                    if !rootIsFixed {
                        Button(action: chooseFolder) {
                            Label(t("更换文件夹…", "Change Folder…"), systemImage: "folder.badge.gearshape")
                        }
                        .labelStyle(.iconOnly)
                        .help(t("更换文件夹…", "Change Folder…"))
                        .accessibilityIdentifier("workspace.files.changeFolder")
                        .disabled(hasPendingChanges)
                    }
                    if let recoveryWorkspaceID, let root, rootIsFixed {
                        MacProjectVersionsButton(id: recoveryWorkspaceID, root: root)
                            .id(root)
                            .disabled(hasPendingChanges)
                    }
                    if canInsertInDraft {
                        Button { chooseFiles() } label: { Image(systemName: "doc.badge.plus") }
                            .help(t("添加附件…", "Add Attachments…"))
                            .accessibilityLabel(t("添加附件…", "Add Attachments…"))
                            .accessibilityIdentifier("workspace.files.chooseFiles")
                        if !effectiveAttachments.isEmpty { attachmentsMenu }
                    }
                }
            }
            if let directory, let root, directory != root {
                HStack(spacing: 5) {
                    Button(root.lastPathComponent) { navigate(to: root) }
                        .buttonStyle(.plain)
                        .help(root.path)
                    Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                    Text(verbatim: String(directory.path.dropFirst(root.path.count + (root.path.hasSuffix("/") ? 0 : 1))))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(directory.path)
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .controlSize(.small)
    }

    @ViewBuilder private var attachmentsMenu: some View {
        let sorted = effectiveAttachments.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        Menu {
            if sorted.isEmpty {
                Text(t("没有附件", "No Attachments"))
            } else {
                ForEach(sorted, id: \.self) { url in
                    Button(url.lastPathComponent) {
                        selection = [url]
                        focused = url
                    }
                }
                Divider()
                Button(t("全部移除", "Remove All"), role: .destructive) { updateAttachments([]) }
            }
        } label: {
            Image(systemName: "paperclip")
        }
        .help(t("附件", "Attachments"))
        .accessibilityLabel(t("附件", "Attachments"))
        .accessibilityIdentifier("workspace.files.attachments")
        .disabled(sorted.isEmpty)
        .overlay(alignment: .topTrailing) {
            if !sorted.isEmpty {
                Text("\(sorted.count)")
                    .font(.caption2)
                    .padding(.horizontal, 4)
                    .background(Circle().fill(.tint))
                    .offset(x: 6, y: -6)
            }
        }
    }

    /// Wide layout: list and inline preview side by side.
    private var wideContent: some View {
        HSplitView {
            fileSidebar
                .frame(minWidth: 220, idealWidth: 280, maxWidth: 420)
            detailPane
                .frame(minWidth: 260, idealWidth: 380)
                .layoutPriority(1)
        }
    }

    /// Narrow layout (for example inside the task inspector): list above, inline
    /// preview below whenever a file is focused or being edited.
    private var narrowContent: some View {
        VStack(spacing: 0) {
            fileSidebar
            if editing != nil || officeEditing != nil || focusedEntry?.openable == true {
                Divider()
                detailPane
                    .frame(minHeight: 170, idealHeight: 280)
            }
        }
    }

    @ViewBuilder private var adaptiveContent: some View {
        switch layout {
        case .adaptive:
            ViewThatFits(in: .horizontal) {
                wideContent
                narrowContent
            }
        case .split:
            wideContent
        case .stacked:
            narrowContent
        case .inspector:
            inspectorContent
        }
    }

    // MARK: - Inspector layout (iPad FileInspectorView browsing flow)

    /// The narrow task-inspector column behaves like the iPad file
    /// inspector: the file list is the first page, and the focused preview
    /// or the active editor becomes the next page shown in its place. There
    /// is deliberately no list-above-detail stacking here — at sidebar width
    /// that pairing squeezed both halves; pushing the detail keeps the
    /// preview, editor and its toolbar at full column height.
    @ViewBuilder private var inspectorContent: some View {
        if editing != nil || officeEditing != nil || focusedEntry?.openable == true {
            inspectorDetailPage
        } else {
            fileSidebar
        }
    }

    /// Preview/editor page for `.inspector`. The header rows are the
    /// existing preview toolbar and editor toolbar with a Back button
    /// prepended, so every action (Open, Edit, quote, attachments, save,
    /// conflict, discard) is literally the existing control set.
    @ViewBuilder private var inspectorDetailPage: some View {
        VStack(spacing: 0) {
            if let session = editing {
                editorBar(session, showsBack: true)
                Divider()
                editorBody(session)
            } else if let session = officeEditing {
                officeEditorPane(session, showsBack: true)
            } else if let entry = focusedEntry, entry.openable {
                inspectorPreviewBar(entry)
                Divider()
                currentPreview(entry)
            }
        }
    }

    /// Inspector preview header: Back, the file name, then the same action
    /// buttons as the wide/narrow preview toolbar.
    @ViewBuilder private func inspectorPreviewBar(_ entry: MacWorkspaceFileEntry) -> some View {
        HStack(spacing: 10) {
            inspectorBackButton()
            Text(verbatim: entry.name).font(.headline).lineLimit(1)
            Spacer()
            previewActions(entry)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .controlSize(.small)
    }

    private func inspectorBackButton() -> some View {
        Button(action: inspectorBack) {
            Label(t("返回", "Back"), systemImage: "chevron.left")
        }
        .help(t("返回文件列表", "Back to File List"))
        .accessibilityLabel(t("返回", "Back"))
        .accessibilityIdentifier("workspace.files.back")
    }

    /// Inspector Back navigation. From the editor this is exactly the
    /// existing Done path: a dirty session still passes through the
    /// "Discard Unsaved Changes?" confirmation before it closes. From a
    /// preview it clears the focused file and removes it from the selection
    /// (without touching any other multi-selection) so the list page
    /// reappears and the same row can be selected again. No data path
    /// changes: the same selection, attachment, conflict, discard and
    /// security-domain checks keep governing what the pages show and do.
    private func inspectorBack() {
        if editing != nil || officeEditing != nil {
            closeEdits()
        } else if let focused {
            selection.remove(focused)
            self.focused = nil
        }
    }

    private var fileSidebar: some View {
        VStack(spacing: 0) {
            TextField(t("筛选当前文件夹", "Filter This Folder"), text: $filter)
                .textFieldStyle(.roundedBorder)
                .focused($filterFocused)
                .onExitCommand { filter = "" }
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .accessibilityIdentifier("workspace.files.filter")
            let shown = visible
            if shown.isEmpty {
                ContentUnavailableView(t("没有匹配的文件", "No Matching Files"), systemImage: "doc")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(shown) { entry in
                        Group {
                            if canAccess(entry) {
                                Label(displayTitle(entry), systemImage: entry.folder ? "folder" : "doc")
                                    .lineLimit(1)
                                    .tag(entry.url)
                                    .contextMenu { actions(for: entry) }
                                    .onDrag {
                                        NSItemProvider(item: entry.url as NSURL,
                                                       typeIdentifier: UTType.fileURL.identifier)
                                    }
                                    .simultaneousGesture(TapGesture(count: 2).onEnded { open(entry) })
                            } else {
                                Label(displayTitle(entry), systemImage: entry.folder ? "folder" : "doc")
                                    .lineLimit(1)
                                    .tag(entry.url)
                                    .contextMenu { actions(for: entry) }
                            }
                        }
                        .accessibilityIdentifier("workspace.files.row.\(entry.name)")
                    }
                }
                .listStyle(.inset)
                .onKeyPress(.downArrow, phases: .down) { event in
                    guard event.modifiers == .command, selectedEntries.count == 1,
                          let entry = selectedEntries.first, canAccess(entry) else { return .ignored }
                    open(entry)
                    return .handled
                }
                .onKeyPress("n", phases: .down) { key in
                    guard key.modifiers == [.command, .shift], canManageHere else { return .ignored }
                    prepare(.create)
                    return .handled
                }
                .onKeyPress("a", phases: .down) { key in
                    // Select exactly what is on screen now: the filtered,
                    // sorted visible rows — never hidden entries.
                    guard key.modifiers == .command, !visible.isEmpty else { return .ignored }
                    selection = Set(visible.map(\.url))
                    return .handled
                }
                .onKeyPress("d", phases: .down) { key in
                    guard key.modifiers == .command, selectedEntries.count == 1,
                          let entry = selectedEntries.first, entry.openable, !entry.folder, canManageHere else { return .ignored }
                    transfer(entry, action: .duplicate)
                    return .handled
                }
                .onKeyPress("z", phases: .down) { key in
                    guard key.modifiers == .command, !latestTrashIDs.isEmpty, !hasPendingChanges else { return .ignored }
                    restore(restoreHistory.filter { latestTrashIDs.contains($0.id) })
                    return .handled
                }
                .onKeyPress(.return, phases: .down) { key in
                    guard key.modifiers.isEmpty, selectedEntries.count == 1,
                          let entry = selectedEntries.first, canManage(entry) else { return .ignored }
                    prepare(.rename, [entry])
                    return .handled
                }
                .onKeyPress(.delete, phases: .down) { key in
                    // Command-Delete uses the same single confirmation for
                    // one item or the whole current selection; each row's
                    // guards still decide its own fate inside the batch.
                    guard key.modifiers == .command, !selectedEntries.isEmpty, canManageHere else { return .ignored }
                    prepare(.trash, selectedEntries)
                    return .handled
                }
            }
            Divider()
            HStack(spacing: 10) {
                if let dropImportStatus {
                    Text(verbatim: dropImportStatus)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                } else if limited {
                    Text(t("仅显示扫描到的前 2,000 项", "Showing the first 2,000 scanned items"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if !selectedEntries.isEmpty {
                    Text(t("已选 \(selectedEntries.count) 项", "\(selectedEntries.count) selected"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Menu {
                        selectionActions(selectedEntries)
                    } label: {
                        Label(t("操作", "Actions"), systemImage: "ellipsis.circle")
                    }
                    .menuStyle(.borderlessButton)
                }
            }
            .padding(8)
            .controlSize(.small)
        }
        .onDrop(of: [UTType.fileURL], isTargeted: nil) { providers in
            guard canWriteInDirectory else { return false }
            importDroppedFiles(providers)
            return true
        }
    }

    @ViewBuilder private var detailPane: some View {
        if let session = editing {
            editorPane(session)
        } else if let session = officeEditing {
            officeEditorPane(session, showsBack: false)
        } else if let entry = focusedEntry {
            if entry.openable {
                VStack(spacing: 0) {
                    previewToolbar(entry)
                    Divider()
                    currentPreview(entry)
                }
            } else if entry.folder {
                folderPane(entry)
            } else {
                ContentUnavailableView(t("无法预览此项目", "Can’t Preview This Item"), systemImage: "eye.slash")
            }
        } else {
            ContentUnavailableView {
                Label(t("选择文件以预览", "Select a File to Preview"), systemImage: "eye")
            } description: {
                Text(t("选中一个文件即可在此安全预览。", "Select a file to preview it here safely."))
            }
        }
    }

    private func folderPane(_ entry: MacWorkspaceFileEntry) -> some View {
        ContentUnavailableView {
            Label(displayTitle(entry), systemImage: "folder")
        } description: {
            Text(t("打开此文件夹以浏览其内容。", "Open this folder to browse its contents."))
        } actions: {
            Button(t("打开", "Open")) { open(entry) }
        }
    }

    @ViewBuilder private func previewToolbar(_ entry: MacWorkspaceFileEntry) -> some View {
        HStack(spacing: 10) {
            Text(verbatim: entry.name).font(.headline).lineLimit(1)
            Spacer()
            previewActions(entry)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .controlSize(.small)
    }

    /// The preview action buttons (Open / Edit / quote / attach / Finder)
    /// shared verbatim by the wide/narrow preview toolbar and the inspector
    /// preview header.
    @ViewBuilder private func previewActions(_ entry: MacWorkspaceFileEntry) -> some View {
        if entry.openable {
            let acceptsText = isEditableText(entry)
            let acceptsOffice = isEditableOffice(entry)
            let webPage = MacWorkspaceHTMLSite.isPage(entry.url)
            let openTitle = webPage ? t("在内置浏览器中打开", "Open in Built-in Browser") : t("打开", "Open")
            Button { open(entry) } label: { Image(systemName: webPage ? "safari" : "arrow.up.forward.app") }
                .help(openTitle)
                .accessibilityLabel(openTitle)
                .accessibilityIdentifier("workspace.files.open")
            if entry.isPDFOrCAD {
                let ticket = currentReadTicket
                Button {
                    guard accepts(ticket), focused == entry.url else { return }
                    openExternal(entry, choose: true, previewTicket: ticket)
                } label: {
                    Image(systemName: "square.grid.2x2")
                }
                .help("mac.external.openWith")
                .accessibilityLabel("mac.external.openWith")
                .accessibilityIdentifier("workspace.files.previewOpenWith")
                .fixedSize()
            }
            if acceptsText {
                Button { edit(entry) } label: { Image(systemName: "pencil") }
                    .help(t("编辑", "Edit"))
                    .accessibilityLabel(t("编辑", "Edit"))
                    .accessibilityIdentifier("workspace.files.edit")
                    .disabled(hasPendingChanges)
            } else if acceptsOffice {
                Button { editOffice(entry) } label: { Image(systemName: "pencil") }
                    .help(t("编辑正文并另存副本", "Edit Body & Save a Copy"))
                    .accessibilityLabel(t("编辑正文", "Edit Body"))
                    .accessibilityIdentifier("workspace.files.editOffice")
                    .disabled(officeLoadingURL != nil || editing?.dirty == true || officeEditing?.dirty == true)
            }
            if acceptsText {
                Button { quoteText(entry) } label: { Image(systemName: "text.quote") }
                    .help(t("引用到任务输入框", "Quote in Task"))
                    .accessibilityLabel(t("引用到任务输入框", "Quote in Task"))
                    .disabled(!canInsertInDraft || importingText)
            } else if acceptsOffice {
                Button { quoteOfficeText(entry) } label: { Image(systemName: "text.quote") }
                    .help(t("引用正文到任务输入框", "Quote Body in Task"))
                    .accessibilityLabel(t("引用正文到任务输入框", "Quote Body in Task"))
                    .disabled(!canInsertInDraft || importingText || quotingOfficeURL != nil)
            }
            Button {
                if effectiveAttachments.contains(entry.url) {
                    updateAttachments(effectiveAttachments.subtracting([entry.url]))
                } else {
                    updateAttachments(effectiveAttachments.union([entry.url]))
                }
            } label: {
                Image(systemName: effectiveAttachments.contains(entry.url) ? "paperclip.fill" : "paperclip")
            }
            .help(effectiveAttachments.contains(entry.url) ? t("从附件移除", "Remove Attachment") : t("添加为附件", "Add as Attachment"))
            .accessibilityLabel(effectiveAttachments.contains(entry.url) ? t("从附件移除", "Remove Attachment") : t("添加为附件", "Add as Attachment"))
            .accessibilityIdentifier("workspace.files.attach")
            .disabled(!canInsertInDraft)
            Button {
                if canAccess(entry, allowLink: true) { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
            } label: { Image(systemName: "folder") }
            .help(t("在 Finder 中显示", "Show in Finder"))
            .accessibilityLabel(t("在 Finder 中显示", "Show in Finder"))
        }
    }

    @ViewBuilder private func editorPane(_ session: MacWorkspaceTextEditSession) -> some View {
        VStack(spacing: 0) {
            editorBar(session, showsBack: false)
            Divider()
            editorBody(session)
        }
    }

    /// Lightweight Office body editor shared by the wide/narrow detail pane
    /// and the inspector detail page. Edits only ever go to a new copy.
    @ViewBuilder private func officeEditorPane(_ session: MacWorkspaceOfficeEditSession, showsBack: Bool) -> some View {
        VStack(spacing: 0) {
            officeEditorBar(session, showsBack: showsBack)
            Divider()
            if session.cell.hasInput {
                Text(t("请先添加或取消新增单元格，再另存副本。",
                       "Add or cancel the new cell before saving a copy."))
                    .font(.caption)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(8)
                    .accessibilityIdentifier("workspace.files.officeCellPending")
            }
            MacWorkspaceOfficeEditorBody(
                page: session.page,
                values: officeValuesBinding,
                cell: officeCellBinding(session),
                addCell: { draft in updateOfficeCell(draft, for: session, adding: true) },
                saving: session.saving,
                canEdit: canWriteInDirectory
            )
            .id(session.id)
            Divider()
            HStack(spacing: 8) {
                Text(t("原件不会被覆盖", "Original is never overwritten"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Label(officeSessionStatus(session), systemImage: sessionStatusIcon(dirty: session.dirty, saving: session.saving))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
    }

    @ViewBuilder private func officeEditorBar(_ session: MacWorkspaceOfficeEditSession, showsBack: Bool) -> some View {
        HStack(spacing: 10) {
            if showsBack {
                inspectorBackButton()
            }
            Text(verbatim: session.entry.name).font(.headline).lineLimit(1)
            if session.dirty {
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Spacer()
            if let owner = officeOwner {
                Menu {
                    Button(t("请助手润色可见正文…", "Request suggestions for visible text…")) {
                        reviewOffice(session, owner: owner, accepting: false)
                    }.disabled(!canInsertInDraft)
                    Button(t("将最近回复载入编辑器供审阅", "Review latest reply in editor")) {
                        reviewOffice(session, owner: owner, accepting: true)
                    }
                } label: { Image(systemName: "sparkles") }
                .menuIndicator(.hidden).fixedSize()
                .help(t("先将可见正文放入草稿，发送后可载入修改建议。仅另存副本。", "Stage visible text in a draft. Review the reply and save a copy."))
                .accessibilityIdentifier("workspace.files.officeReview")
                .disabled(session.dirty || session.saving || session.page.partial)
            }
            let openTitle = session.dirty
                ? t("另存副本并用外部应用打开", "Save Copy & Open in External App")
                : t("用外部应用打开", "Open in External App")
            Button {
                if session.dirty { saveOfficeCopy(openAfterSave: true) }
                else { openOfficeCopyExternally(session.entry.url) }
            } label: { Image(systemName: "arrow.up.forward.app") }
                .help(openTitle)
                .accessibilityLabel(openTitle)
                .accessibilityIdentifier("workspace.files.officeOpenExternal")
                .disabled(session.saving || session.cell.hasInput || (session.dirty && !canWriteInDirectory))
            Button { saveOfficeCopy() } label: { Image(systemName: "doc.on.doc") }
                .help(t("另存可编辑副本", "Save Editable Copy"))
                .accessibilityLabel(t("另存可编辑副本", "Save Editable Copy"))
                .accessibilityIdentifier("workspace.files.officeSaveCopy")
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!session.dirty || session.saving || session.cell.hasInput || !canWriteInDirectory)
            Button { requestReload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(officeLoadingURL != nil)
                .help(t("重新加载", "Reload From Disk"))
                .accessibilityLabel(t("重新加载", "Reload From Disk"))
                .accessibilityIdentifier("workspace.files.officeReload")
                .disabled(session.saving)
            Button { closeEdits() } label: { Image(systemName: "xmark") }
                .help(t("完成", "Done"))
                .accessibilityLabel(t("完成", "Done"))
                .keyboardShortcut(.cancelAction)
                .disabled(session.saving)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .controlSize(.small)
    }

    /// Editor header row shared by the wide/narrow editor pane and the
    /// inspector editor page. `showsBack` prepends the inspector Back
    /// navigation; the name, dirty marker and every action (Save, Save a
    /// Copy, Reload, Done with the unsaved-changes guard) are unchanged.
    @ViewBuilder private func editorBar(_ session: MacWorkspaceTextEditSession, showsBack: Bool) -> some View {
        HStack(spacing: 10) {
            if showsBack {
                inspectorBackButton()
            }
            Text(verbatim: session.entry.name).font(.headline).lineLimit(1)
            if session.dirty {
                Image(systemName: "circle.fill")
                    .font(.system(size: 7))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
            Spacer()
            Button { saveEdits() } label: { Image(systemName: "square.and.arrow.down") }
                .help(t("保存", "Save"))
                .accessibilityLabel(t("保存", "Save"))
                .accessibilityIdentifier("workspace.files.save")
                .keyboardShortcut("s", modifiers: .command)
                .disabled(!session.dirty || session.saving)
            Button { saveEditsAsCopy() } label: { Image(systemName: "doc.on.doc") }
                .help(t("另存副本", "Save a Copy"))
                .accessibilityLabel(t("另存副本", "Save a Copy"))
                .accessibilityIdentifier("workspace.files.saveCopy")
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!session.dirty || session.saving)
            Button { requestReload() } label: { Image(systemName: "arrow.clockwise") }
                .disabled(officeLoadingURL != nil)
                .help(t("重新加载", "Reload From Disk"))
                .accessibilityLabel(t("重新加载", "Reload From Disk"))
                .disabled(session.saving)
            Button { closeEdits() } label: { Image(systemName: "xmark") }
                .help(t("完成", "Done"))
                .accessibilityLabel(t("完成", "Done"))
                .keyboardShortcut(.cancelAction)
                .disabled(session.saving)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .controlSize(.small)
    }

    /// Text editor surface and status footer shared by all layouts.
    @ViewBuilder private func editorBody(_ session: MacWorkspaceTextEditSession) -> some View {
        TextEditor(text: editorBinding)
            .id(session.id)
            .font(.system(.body, design: .monospaced))
            .scrollContentBackground(.hidden)
            .padding(4)
            .accessibilityIdentifier("workspace.files.editor")
        Divider()
        HStack(spacing: 8) {
            Text(byteCountLabel(session.text))
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
            Label(sessionStatus(session), systemImage: sessionStatusIcon(session))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private var editorBinding: Binding<String> {
        let sessionID = editing?.id
        return Binding(get: { editing?.text ?? "" }, set: { newValue in
            guard !parked, !needsParentCheck, let sessionID, editing?.id == sessionID, canChangeFiles(),
                  editing?.text != newValue else { return }
            editEpoch = UUID()
            editing?.text = newValue
            reportPending()
        })
    }

    private func officeCellBinding(_ source: MacWorkspaceOfficeEditSession) -> Binding<MacOfficeCellDraft> {
        Binding(get: {
            guard let current = officeEditing, current.id == source.id, current.cell.id == source.cell.id
            else { return source.cell }
            return current.cell
        }, set: { draft in updateOfficeCell(draft, for: source, adding: false) })
    }

    private func updateOfficeCell(_ draft: MacOfficeCellDraft, for source: MacWorkspaceOfficeEditSession,
                                  adding: Bool) {
        guard !parked, !needsParentCheck, panelEnabled, canChangeFiles(), isCurrentPanel(panelInstance),
              var current = officeEditing, !current.saving, current.id == source.id,
              current.cell.id == source.cell.id else { return }
        var next = draft
        if adding {
            guard current.cell == draft, canWriteInDirectory,
                  next.add(to: &current.values, on: current.page) else { return }
        } else {
            guard draft != current.cell else { return }
        }
        current.cell = next
        editEpoch = UUID()
        officeEditing = current
        reportPending()
    }

    private var officeValuesBinding: Binding<[String: String]> {
        let sessionID = officeEditing?.id
        return Binding(get: { officeEditing?.values ?? [:] }, set: { newValue in
            guard !parked, !needsParentCheck, let sessionID, officeEditing?.id == sessionID, canChangeFiles(),
                  officeEditing?.values != newValue else { return }
            editEpoch = UUID()
            officeEditing?.values = newValue
            reportPending()
        })
    }

    // An old task may finish after another panel took ownership. Publish live
    // state only. The mounted view also republishes on selection/dirty changes.
    private func reportPending() {
        guard isCurrentPanel(panelInstance) else { return }
        onPendingChanges?(hasPendingChanges)
    }

    private var hasPendingChanges: Bool {
        editing?.dirty == true || editing?.saving == true
            || officeEditing?.dirty == true || officeEditing?.saving == true
            || officeLoadingURL != nil
            || fileImportsInProgress > 0 || mutationInProgress
    }

    private func officeSessionStatus(_ session: MacWorkspaceOfficeEditSession) -> String {
        if session.saving { return t("保存中…", "Saving…") }
        return session.dirty ? t("有未保存的更改", "Unsaved Changes") : t("无未保存的修改", "No unsaved changes")
    }

    private func sessionStatusIcon(dirty: Bool, saving: Bool) -> String {
        if saving { return "ellipsis.circle" }
        return dirty ? "pencil.circle" : "checkmark.circle"
    }

    private func byteCountLabel(_ text: String) -> String {
        let bytes = text.utf8.count
        let limit = 32 * 1024
        return "\(bytes.formatted()) / \(limit.formatted()) B"
    }

    private func sessionStatus(_ session: MacWorkspaceTextEditSession) -> String {
        if session.saving { return t("保存中…", "Saving…") }
        return session.dirty ? t("有未保存的更改", "Unsaved Changes") : t("已保存", "Saved")
    }

    private func sessionStatusIcon(_ session: MacWorkspaceTextEditSession) -> String {
        if session.saving { return "ellipsis.circle" }
        return session.dirty ? "pencil.circle" : "checkmark.circle"
    }

    // MARK: - Entries & selection

    /// What the user reads in the list: the ownership label when the host
    /// provided one (known conversation title for a per-task folder of the
    /// default conversations root), otherwise the real on-disk name.
    private func displayTitle(_ entry: MacWorkspaceFileEntry) -> String {
        entry.displayName ?? entry.name
    }

    private var visible: [MacWorkspaceFileEntry] {
        entries.filter {
            filter.isEmpty
                || $0.name.localizedStandardContains(filter)
                || displayTitle($0).localizedStandardContains(filter)
        }
    }

    private var selectedEntries: [MacWorkspaceFileEntry] {
        visible.filter { selection.contains($0.url) }
    }

    private var focusedEntry: MacWorkspaceFileEntry? {
        guard let focused else { return nil }
        return entries.first { $0.url == focused }
    }

    private func isEditableText(_ entry: MacWorkspaceFileEntry) -> Bool {
        entry.openable && !entry.isPDFOrCAD && WorkspaceTextPolicy.isTextualPath(entry.name) && canAccess(entry)
    }

    /// Only `.docx`, `.xlsx` and `.pptx` have an `OfficeDocumentService`
    /// surface; legacy `.doc`/`.xls`/`.ppt`/`.odt` stay Quick Look + Open With.
    private func isEditableOffice(_ entry: MacWorkspaceFileEntry) -> Bool {
        entry.openable && !entry.folder && OfficeDocumentKind(url: entry.url) != nil && canAccess(entry)
    }

    // MARK: - Row & selection actions

    @ViewBuilder private func actions(for entry: MacWorkspaceFileEntry) -> some View {
        if entry.folder || entry.openable {
            Button(t("打开", "Open")) { open(entry) }
        }
        if entry.openable {
            let acceptsText = isEditableText(entry)
            let acceptsOffice = isEditableOffice(entry)
            Button(t("快速查看", "Quick Look")) { focusPreview(of: entry) }
            if acceptsText {
                Button(t("编辑", "Edit")) { edit(entry) }
                    .disabled(hasPendingChanges)
            } else if acceptsOffice {
                Button(t("编辑正文并另存副本…", "Edit Body & Save a Copy…")) { editOffice(entry) }
                    .accessibilityIdentifier("workspace.files.editOffice")
                    .disabled(officeLoadingURL != nil || editing?.dirty == true || officeEditing?.dirty == true)
            }
            // The clicked row need not be selected or own the preview.
            let panel = panelInstance
            let listing = listedReloadID
            let target = menuTarget(for: entry)
            Button("mac.external.openWith") {
                guard panel == panelInstance, isCurrentPanel(panel) else { return }
                guard let listing, listing == reloadID, listing == listedReloadID, !loading, !failed, let target,
                      visible.contains(where: { $0.url == entry.url && $0.openable }) else {
                    mutationError = t("文件列表已变化或文件不可用，请重新选择。",
                                      "The file list changed or the file is unavailable. Select it again.")
                    return
                }
                openExternal(entry, choose: true, menuTarget: target)
            }
            .accessibilityIdentifier("workspace.files.openWith")
            if acceptsText {
                Button(t("引用到任务输入框", "Quote in Task")) { quoteText(entry) }
                    .disabled(!canInsertInDraft || importingText)
            } else if acceptsOffice {
                Button(t("引用正文到任务输入框", "Quote Body in Task")) { quoteOfficeText(entry) }
                    .accessibilityIdentifier("workspace.files.quoteOffice")
                    .disabled(!canInsertInDraft || importingText || quotingOfficeURL != nil)
            }
            if canInsertInDraft {
                if effectiveAttachments.contains(entry.url) {
                    Button(t("从附件移除", "Remove Attachment")) {
                        updateAttachments(effectiveAttachments.subtracting([entry.url]))
                    }
                } else {
                    Button(t("添加为附件", "Add as Attachment")) {
                        updateAttachments(effectiveAttachments.union([entry.url]))
                    }
                }
            }
        }
        if (entry.folder || isEditableText(entry)), let application = MacExternalFileOpening.codeApplication {
            Button("mac.external.openInCode") {
                guard canAccess(entry) else { return }
                if entry.folder { MacExternalFileOpening.open(entry.url, in: application) }
                else { openExternal(entry, application: application) }
            }
            .accessibilityIdentifier("workspace.files.openInCode")
        }
        mutationItems(entry)
        Button(t("在 Finder 中显示", "Show in Finder")) {
            if canAccess(entry, allowLink: true) { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
        }
    }

    @ViewBuilder private func selectionActions(_ selected: [MacWorkspaceFileEntry]) -> some View {
        if selected.count == 1, let entry = selected.first {
            actions(for: entry)
        } else {
            batchTrashItem(selected)
            let files = selected.filter { $0.openable }
            if !files.isEmpty {
                Button(t("打开 \(files.count) 项", "Open \(files.count) Items")) {
                    for entry in files { open(entry) }
                }
            }
            if !files.isEmpty && canInsertInDraft {
                Button(t("添加为附件", "Add as Attachments")) {
                    updateAttachments(effectiveAttachments.union(files.map(\.url)))
                }
            }
            Button(t("在 Finder 中显示", "Show in Finder")) {
                let urls = selected.filter { canAccess($0, allowLink: true) }.map(\.url)
                if !urls.isEmpty { NSWorkspace.shared.activateFileViewerSelecting(urls) }
            }
        }
    }

    // MARK: - User-initiated file management

    private var canManageHere: Bool {
        guard canWriteInDirectory, !hasPendingChanges, let root, let directory else { return false }
        let managed = managedConversationsRoot ?? fixedRootURL
        return managed?.resolvingSymlinksInPath().standardizedFileURL != directory.resolvingSymlinksInPath().standardizedFileURL
            && MacWorkspaceFolderSnapshot.containsPhysicalDirectory(directory, in: root)
    }

    private func canManage(_ entry: MacWorkspaceFileEntry) -> Bool {
        canManageHere && (entry.openable || entry.folder) && canAccess(entry)
            && MacWorkspaceFileOperations.canMove(entry.url, protecting: effectiveAttachments,
                    managedConversationsRoot: managedConversationsRoot ?? fixedRootURL)
    }

    @ViewBuilder private func mutationItems(_ entry: MacWorkspaceFileEntry) -> some View {
        Button(mutationTitle(.rename), systemImage: "pencil") { prepare(.rename, [entry]) }
            .disabled(!canManage(entry))
        if entry.folder || entry.openable {
            Button(t("移到文件夹…", "Move to Folder…"), systemImage: "folder") { transfer(entry, action: .move) }
                .accessibilityIdentifier("workspace.files.move")
                .disabled(!canManage(entry))
        }
        if entry.openable && !entry.folder {
            Button(t("制作副本", "Duplicate"), systemImage: "plus.square.on.square") { transfer(entry, action: .duplicate) }
                .accessibilityIdentifier("workspace.files.duplicate")
                .disabled(!canManageHere || !canAccess(entry))
        }
        Button(mutationTitle(.trash), systemImage: "trash", role: .destructive) { prepare(.trash, [entry]) }
            .disabled(!canManage(entry))
    }

    /// Batch trash for a multi-selection: one confirmation, per-item guards.
    @ViewBuilder private func batchTrashItem(_ entries: [MacWorkspaceFileEntry]) -> some View {
        let candidates = entries.filter { $0.folder || $0.openable }
        if !candidates.isEmpty {
            Button(t("移到废纸篓（\(candidates.count) 项）", "Move to Trash (\(candidates.count))"),
                   systemImage: "trash", role: .destructive) { prepare(.trash, candidates) }
                .accessibilityIdentifier("workspace.files.batchTrash")
                .disabled(!canManageHere)
        }
    }

    private func mutationTitle(_ action: FileMutationRequest.Action) -> String {
        switch action {
        case .create: t("新建文件夹", "New Folder")
        case .rename: t("重命名", "Rename")
        case .trash: t("移到废纸篓", "Move to Trash")
        }
    }

    /// One confirmation for single and batch trash alike. A single item is
    /// named; a batch states its count and lists the first few names so the
    /// destructive scope is explicit before anything is pinned again.
    private func trashConfirmationText(_ items: [MacWorkspaceFileOperations.Item]) -> String? {
        guard let first = items.first else { return nil }
        guard items.count > 1 else { return first.name }
        let listed = items.prefix(3).map(\.name).joined(separator: "、")
        let more = items.count > 3 ? t(" 等", ", …") : ""
        return t("所选 \(items.count) 项：\(listed)\(more)", "\(items.count) selected: \(listed)\(more)")
    }

    private enum TransferAction { case move, duplicate }

    private func transfer(_ entry: MacWorkspaceFileEntry, action: TransferAction) {
        guard canManageHere, canAccess(entry), let root, let directory else { return }
        let managed = managedConversationsRoot ?? fixedRootURL
        do {
            let source = try MacWorkspaceFileOperations(root: root, directory: directory, managedConversationsRoot: managed)
            let item = try source.capture(entry.name)
            let destination: MacWorkspaceFileOperations?
            switch action {
            case .move:
                guard checkDraftFiles(entry.url) else { return }
                let panel = NSOpenPanel()
                panel.canChooseDirectories = true
                panel.canChooseFiles = false
                panel.canCreateDirectories = false
                panel.allowsMultipleSelection = false
                panel.resolvesAliases = false
                panel.directoryURL = directory
                panel.message = t("在当前工作区内选择目标文件夹。", "Choose a destination folder in this workspace.")
                panel.prompt = t("移到这里", "Move Here")
                guard panel.runModal() == .OK, let folder = panel.url else { return }
                guard canManageHere, self.root == root, self.directory == directory, checkDraftFiles(entry.url) else { return }
                guard MacWorkspaceFolderSnapshot.containsPhysicalDirectory(folder, in: root) else {
                    mutationError = t("请选择当前工作区内的文件夹。", "Choose a folder inside this workspace.")
                    return
                }
                destination = try MacWorkspaceFileOperations(root: root, directory: folder, managedConversationsRoot: managed)
                guard destination?.directoryIdentity != source.directoryIdentity else {
                    mutationError = t("项目已经在此文件夹中。", "This item is already in that folder.")
                    return
                }
            case .duplicate:
                guard entry.openable, !entry.folder else { return }
                destination = nil
            }
            let protected = effectiveAttachments.union(protectedDraftFiles())
            let suffix = t("副本", "copy")
            mutationInProgress = true
            Task {
                defer { mutationInProgress = false; reloadID = UUID() }
                do {
                    let copiedName = try await Task.detached(priority: .userInitiated) { () -> String? in
                        if let destination {
                            try source.move(item, to: destination, protecting: protected, managedConversationsRoot: managed)
                            return nil
                        }
                        return try source.duplicate(item, suffix: suffix)
                    }.value
                    guard self.root == root, self.directory == directory else { return }
                    if let copiedName {
                        dropImportStatus = t("已创建“\(copiedName)”", "Created “\(copiedName)”")
                        selection = [directory.appendingPathComponent(copiedName)]
                    } else {
                        selection.remove(entry.url)
                        if focused == entry.url { focused = nil }
                        if editing?.entry.url == entry.url { editing = nil }
                        if officeEditing?.entry.url == entry.url { officeEditing = nil }
                        if let destination {
                            dropImportStatus = t("已移到“\(destination.directory.lastPathComponent)”", "Moved to “\(destination.directory.lastPathComponent)”")
                        }
                    }
                } catch { reportMutationFailure(error) }
            }
        } catch { reportMutationFailure(error) }
    }

    private func checkDraftFiles(_ url: URL) -> Bool {
        let protected = effectiveAttachments.union(protectedDraftFiles())
        guard MacWorkspaceFileOperations.canMove(url, protecting: protected, managedConversationsRoot: managedConversationsRoot ?? fixedRootURL) else {
            mutationError = t("此项目属于会话，或仍有附件在草稿中使用。", "This item belongs to a conversation or contains an attachment used by a draft.")
            return false
        }
        return true
    }

    private func prepare(_ action: FileMutationRequest.Action, _ entries: [MacWorkspaceFileEntry] = []) {
        guard canManageHere, let root, let directory else { return }
        do {
            let managed = managedConversationsRoot ?? fixedRootURL
            let ops = try MacWorkspaceFileOperations(root: root, directory: directory, managedConversationsRoot: managed)
            var targets: [MacWorkspaceFileOperations.Item] = []
            switch action {
            case .create:
                break
            case .rename:
                guard entries.count == 1, let entry = entries.first,
                      canManage(entry), checkDraftFiles(entry.url) else { return }
                targets = [try ops.capture(entry.url.lastPathComponent)]
            case .trash:
                guard !entries.isEmpty else { return }
                // Batch trash mirrors iPad: every selected row joins one
                // confirmed run. Per-item guards (attachments, drafts,
                // managed roots, pinned identity) decide each fate inside the
                // operation and are reported per survivor; rows that cannot
                // be pinned at all are carried as skipped failures so nothing
                // the user selected disappears without an explanation.
                var skipped: [MacWorkspaceFileOperations.TrashBatchFailure] = []
                for entry in entries where entry.folder || entry.openable {
                    guard canAccess(entry) else {
                        skipped.append(.init(name: entry.name, kind: .denied))
                        continue
                    }
                    do {
                        targets.append(try ops.capture(entry.url.lastPathComponent))
                    } catch let error as NSError {
                        let missing = (error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT))
                            || (error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileNoSuchFile.rawValue)
                        skipped.append(.init(name: entry.name, kind: missing ? .missing : .denied))
                    }
                }
                guard !targets.isEmpty || !skipped.isEmpty else { return }
                let request = FileMutationRequest(action: action, root: root, operations: ops,
                                                  items: targets, skipped: skipped)
                if targets.isEmpty { applyTrashOutcome(request, outcome: .init()) }
                else { mutationRequest = request }
                return
            }
            mutationRequest = FileMutationRequest(action: action, root: root, operations: ops,
                                                  items: targets, skipped: [])
        } catch { reportMutationFailure(error) }
    }

    private func perform(_ request: FileMutationRequest, name: String) {
        guard canManageHere, request.root == root,
              request.operations.directory.resolvingSymlinksInPath().standardizedFileURL.path == directory?.resolvingSymlinksInPath().standardizedFileURL.path else { return }
        if request.action == .rename, let item = request.items.first {
            let url = request.operations.directory.appendingPathComponent(item.name)
            guard checkDraftFiles(url) else { return }
        }
        mutationInProgress = true
        let history = recentlyDeletedDirectory
        let protected = effectiveAttachments.union(protectedDraftFiles())
        let managed = managedConversationsRoot ?? fixedRootURL
        Task {
            defer { mutationInProgress = false; reloadID = UUID() }
            do {
                switch request.action {
                case .create:
                    try await Task.detached(priority: .userInitiated) {
                        try request.operations.createFolder(name)
                    }.value
                    latestTrashIDs = []
                case .rename:
                    guard let item = request.items.first else { throw CocoaError(.fileNoSuchFile) }
                    try await Task.detached(priority: .userInitiated) {
                        try request.operations.rename(item, to: name)
                    }.value
                    latestTrashIDs = []
                case .trash:
                    let outcome = try await Task.detached(priority: .userInitiated) {
                        request.operations.trashBatch(request.items, protecting: protected,
                                                      managedConversationsRoot: managed, recordingIn: history)
                    }.value
                    applyTrashOutcome(request, outcome: outcome)
                }
            } catch { reportMutationFailure(error) }
        }
    }

    /// Batch-trash bookkeeping shared by the confirmed run: survivors stay
    /// selected with their reasons, successful items leave focus/selection/
    /// the editor, and every verified receipt becomes immediately put-back-
    /// able (menu, ⌘Z and Recently Deleted alike). The moved count comes from
    /// the batch itself, not from receipts, so restricted-Trash Macs still
    /// report honestly while the Finder-only fallback stays distinguishable
    /// from a real failure.
    @MainActor private func applyTrashOutcome(_ request: FileMutationRequest,
                                              outcome: MacWorkspaceFileOperations.TrashBatchOutcome) {
        var failures = outcome.failures
        failures.append(contentsOf: request.skipped)
        restoreHistory.append(contentsOf: outcome.receipts)
        if !outcome.moved.isEmpty { latestTrashIDs = Set(outcome.receipts.map(\.id)) }
        let movedPaths = Set(outcome.moved.map {
            request.operations.directory.appendingPathComponent($0).standardizedFileURL.path
        })
        if let focused, movedPaths.contains(focused.standardizedFileURL.path) { self.focused = nil }
        if let editing, movedPaths.contains(editing.entry.url.standardizedFileURL.path) { self.editing = nil }
        if let officeEditing, movedPaths.contains(officeEditing.entry.url.standardizedFileURL.path) { self.officeEditing = nil }
        selection = selection.filter { !movedPaths.contains($0.standardizedFileURL.path) }
        if !failures.isEmpty {
            let detail = failures.prefix(3).map { "“\($0.name)”：\(trashFailureReason($0.kind))" }
                .joined(separator: "\n")
            mutationError = t("已移到废纸篓 \(outcome.moved.count) 项，\(failures.count) 项未能完成。",
                              "Moved \(outcome.moved.count) item(s) to the Trash; \(failures.count) could not be completed.")
                + "\n" + detail
        } else if outcome.moved.count == request.items.count, outcome.receipts.isEmpty, !request.items.isEmpty {
            // The system Trash accepted every item but no receipt could be
            // verified on this Mac; point at Finder instead of a put-back.
            trashOriginalDirectory = request.operations.directory
            trashFinderDirectory = try? FileManager.default.url(
                for: .trashDirectory, in: .userDomainMask,
                appropriateFor: request.operations.directory, create: false
            )
            showTrashFinderNotice = true
        }
    }

    private func trashFailureReason(_ kind: MacWorkspaceFileOperations.TrashFailureKind) -> String {
        switch kind {
        case .protected:
            t("此项目属于会话，或仍有附件在草稿中使用。", "This item belongs to a conversation or contains an attachment used by a draft.")
        case .changed:
            t("项目已更改或已被替换，请刷新后重试。", "The item changed or was replaced. Refresh and try again.")
        case .missing:
            t("项目已不在原位置。", "The item is no longer in its original location.")
        case .denied:
            t("请确认文件夹可写，并且项目仍在原处。", "Check that the folder is writable and the item is still in its original location.")
        }
    }

    private func restore(_ receipt: MacWorkspaceFileOperations.TrashReceipt) {
        restore([receipt])
    }

    private func restore(_ receipts: [MacWorkspaceFileOperations.TrashReceipt]) {
        guard canChangeFiles(), !hasPendingChanges, !receipts.isEmpty else { return }
        mutationInProgress = true
        Task {
            defer { mutationInProgress = false; reloadID = UUID() }
            var failures: [String] = []
            for receipt in receipts {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try MacWorkspaceFileOperations.restore(receipt)
                    }.value
                    restoreHistory.removeAll { $0.id == receipt.id }
                    latestTrashIDs.remove(receipt.id)
                } catch {
                    failures.append("“\(receipt.item.name)”：\(restoreFailureReason(error))")
                }
            }
            if !failures.isEmpty {
                mutationError = t("已恢复 \(receipts.count - failures.count) 项，\(failures.count) 项未能完成。",
                                  "Restored \(receipts.count - failures.count) item(s); \(failures.count) could not be completed.")
                    + "\n" + failures.prefix(3).joined(separator: "\n")
            }
        }
    }

    private var recentlyDeletedSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(t("最近删除", "Recently Deleted")).font(.headline)
                Spacer()
                let restorable = recentDeletions.filter { !unavailableDeletions.contains($0.id) }
                let allSelected = !restorable.isEmpty && deletionSelection == Set(restorable.map(\.id))
                if !restorable.isEmpty {
                    Button(allSelected ? t("取消全选", "Deselect All") : t("全选", "Select All")) {
                        deletionSelection = allSelected ? [] : Set(restorable.map(\.id))
                    }
                    .accessibilityIdentifier("workspace.files.trash.selectAll")
                }
                Button { reloadID = UUID() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel(t("刷新", "Refresh"))
                    .disabled(loadingDeletions || mutationInProgress)
                Button(t("完成", "Done")) { showRecentlyDeleted = false }
                    .keyboardShortcut(.cancelAction)
            }
            if loadingDeletions {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if deletionLoadFailed {
                ContentUnavailableView(t("无法读取最近删除", "Couldn’t Read Recently Deleted"),
                                       systemImage: "exclamationmark.triangle")
            } else if recentDeletions.isEmpty {
                ContentUnavailableView(t("没有最近删除的项目", "No Recently Deleted Items"), systemImage: "trash")
            } else {
                List(recentDeletions, selection: $deletionSelection) { record in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: record.name).lineLimit(1)
                            let folder = record.subdirectory.isEmpty ? root?.lastPathComponent ?? "" : record.subdirectory
                            Text(verbatim: folder).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                                .font(.caption)
                        }
                        Spacer()
                        if unavailableDeletions.contains(record.id) {
                            VStack(alignment: .trailing, spacing: 4) {
                                Text(t("请在 Finder 中查看，或连接原磁盘。", "Check in Finder or reconnect the original disk."))
                                    .font(.caption).foregroundStyle(.secondary)
                                Button(t("在 Finder 中查看", "Show in Finder")) {
                                    if let item = record.finderTrashItemURL {
                                        NSWorkspace.shared.activateFileViewerSelecting([item])
                                    } else {
                                        openTrashInFinder(directory: nil)
                                    }
                                }
                                Button(t("打开原文件夹", "Open Original Folder")) {
                                    openOriginalFolder(for: record)
                                }
                            }
                        } else {
                            Button(t("放回", "Put Back")) { putBack(record) }
                                .disabled(!canChangeFiles() || hasPendingChanges)
                                .accessibilityIdentifier("workspace.files.putBack")
                        }
                    }
                    .tag(record.id)
                }
                HStack(spacing: 10) {
                    let selected = recentDeletions.filter { deletionSelection.contains($0.id) && !unavailableDeletions.contains($0.id) }
                    Button(t("放回所选（\(selected.count) 项）", "Put Back Selected (\(selected.count))")) {
                        putBackSelected(selected)
                    }
                    .disabled(selected.isEmpty || !canChangeFiles() || hasPendingChanges || mutationInProgress)
                    .accessibilityIdentifier("workspace.files.putBackSelected")
                    Spacer()
                    if !selected.isEmpty {
                        Text(t("已选 \(selected.count) 项", "\(selected.count) selected"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .controlSize(.small)
            }
        }
        .padding(16)
        .frame(minWidth: 380, idealWidth: 440, minHeight: 260)
        .task(id: reloadID) { await loadDeletedItems() }
        .alert(t("未能完成", "Unable to Finish"), isPresented: Binding(
            get: { deletionNotice != nil }, set: { if !$0 { deletionNotice = nil } }
        )) {
            Button(t("好", "OK"), role: .cancel) { deletionNotice = nil }
        } message: {
            Text(verbatim: deletionNotice ?? "")
        }
    }

    @MainActor private func loadDeletedItems() async {
        guard let root, let history = recentlyDeletedDirectory else { return }
        loadingDeletions = true
        let managed = managedConversationsRoot ?? fixedRootURL
        do {
            let (entries, unavailable) = try await Task.detached(priority: .userInitiated) {
                var entries: [MacWorkspaceTrashRecord] = []
                var unavailable: Set<UUID> = []
                for record in try MacWorkspaceTrashRecord.entries(for: root, in: history) {
                    switch record.availability(root: root, history: history, managed: managed) {
                    case .available: entries.append(record)
                    case .unavailable:
                        // Keep interrupted/pre-move records as well: a later
                        // metadata save may have failed after the system move.
                        entries.append(record); unavailable.insert(record.id)
                    case .removed: MacWorkspaceTrashRecord.forget(record.id, in: history)
                    }
                }
                return (entries, unavailable)
            }.value
            guard !Task.isCancelled, self.root == root else { return }
            deletionLoadFailed = false
            recentDeletions = entries
            unavailableDeletions = unavailable
            let live = Set(entries.map(\.id))
            restoreHistory.removeAll { !live.contains($0.id) }
            // Never keep a selection on a row that vanished or became
            // unverifiable while the sheet was closed.
            deletionSelection.formIntersection(live.subtracting(unavailable))
        } catch {
            guard !Task.isCancelled, self.root == root else { return }
            deletionLoadFailed = true
        }
        loadingDeletions = false
    }

    /// Batch put-back mirrors iPad: every selected record goes through the
    /// same availability-checked restore as a single put-back; one failure
    /// never blocks the rest, survivors stay selected, and the notice names
    /// the count plus the first reasons.
    private func putBackSelected(_ records: [MacWorkspaceTrashRecord]) {
        guard let root, let history = recentlyDeletedDirectory, canChangeFiles(), !hasPendingChanges,
              !records.isEmpty else { return }
        let managed = managedConversationsRoot ?? fixedRootURL
        mutationInProgress = true
        Task {
            defer { mutationInProgress = false; reloadID = UUID() }
            var failures: [(id: UUID, name: String, reason: String)] = []
            for record in records {
                do {
                    try await Task.detached(priority: .userInitiated) {
                        try record.restore(root: root, history: history, managed: managed)
                    }.value
                    restoreHistory.removeAll { $0.id == record.id }
                    latestTrashIDs.remove(record.id)
                } catch {
                    failures.append((record.id, record.name, restoreFailureReason(error)))
                }
            }
            deletionSelection = Set(failures.map(\.id))
            if !failures.isEmpty {
                let restoredCount = records.count - failures.count
                let detail = failures.prefix(3).map { "“\($0.name)”：\($0.reason)" }.joined(separator: "\n")
                deletionNotice = t("已恢复 \(restoredCount) 项，\(failures.count) 项未能完成。",
                                   "Restored \(restoredCount) item(s); \(failures.count) could not be completed.")
                    + "\n" + detail
            }
        }
    }

    private func restoreFailureReason(_ error: Error) -> String {
        if let failure = error as? MacWorkspaceTrashRecord.HistoryError {
            switch failure {
            case .removed: return t("该项目已离开废纸篓。", "This item is no longer in the Trash.")
            case .unavailable: return t("请连接原磁盘，并确认原文件夹和废纸篓可访问。", "Connect the original disk and check access to the folder and Trash.")
            }
        }
        return t("请确认文件夹可写，并且项目仍在废纸篓中。", "Check that the folder is writable and the item is still in the Trash.")
    }

    private func putBack(_ record: MacWorkspaceTrashRecord) {
        guard let root, let history = recentlyDeletedDirectory, canChangeFiles(), !hasPendingChanges else { return }
        let managed = managedConversationsRoot ?? fixedRootURL
        mutationInProgress = true
        Task {
            defer { mutationInProgress = false; reloadID = UUID() }
            do {
                try await Task.detached(priority: .userInitiated) {
                    try record.restore(root: root, history: history, managed: managed)
                }.value
                restoreHistory.removeAll { $0.id == record.id }
                latestTrashIDs.remove(record.id)
            } catch {
                showRecentlyDeleted = false
                reportMutationFailure(error)
            }
        }
    }

    private func openTrashInFinder(directory: URL?) {
        let volumeBin = root.flatMap { try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask,
                                                                     appropriateFor: $0, create: false) }
        let bin = directory ?? volumeBin ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
            .appendingPathComponent(".Trash", isDirectory: true)
        _ = NSWorkspace.shared.open(bin)
    }

    private func openOriginalFolder(for record: MacWorkspaceTrashRecord) {
        guard let root else { return }
        let directory = record.subdirectory.isEmpty ? root : root.appendingPathComponent(record.subdirectory, isDirectory: true)
        guard let operations = try? MacWorkspaceFileOperations(root: root, directory: directory,
                                                                 managedConversationsRoot: managedConversationsRoot ?? fixedRootURL)
        else { return }
        _ = NSWorkspace.shared.open(operations.directory)
    }

    private func reportMutationFailure(_ error: Error) {
        if let failure = error as? MacWorkspaceTrashRecord.HistoryError {
            switch failure {
            case .removed:
                mutationError = t("该项目已离开废纸篓。", "This item is no longer in the Trash.")
            case .unavailable:
                mutationError = t("请连接原磁盘，并确认原文件夹和废纸篓可访问。", "Connect the original disk and check access to the folder and Trash.")
            }
            return
        }
        let ns = error as NSError
        if (ns.domain == NSPOSIXErrorDomain && ns.code == Int(EEXIST)) || (ns.domain == NSCocoaErrorDomain && ns.code == CocoaError.fileWriteFileExists.rawValue) {
            mutationError = t("名称已被使用，或所选项目已更改。请刷新后重试。", "The name is in use or the selected item changed. Refresh and try again.")
        } else {
            mutationError = t("请确认文件夹可写，并且项目仍在原处。", "Check that the folder is writable and the item is still in its original location.")
        }
    }

    // MARK: - Root folder

    /// The root is host-fixed (project bookmark or default directory): the
    /// user cannot close or change it, and the choice is never persisted.
    private var rootIsFixed: Bool { fixedRootBookmark != nil || fixedRootURL != nil || fixedPrivateWorkspace != nil }

    /// Reveals the current root folder in Finder. The root is either
    /// host-verified (fixed) or was picked through the guarded panel, so this
    /// only ever exposes a directory the surface already browses.
    private func revealRootInFinder() {
        guard let root else { return }
        NSWorkspace.shared.activateFileViewerSelecting([root])
    }

    private func chooseFolder() {
        guard !rootIsFixed, !hasPendingChanges else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = false
        panel.directoryURL = directory
        if panel.runModal() == .OK, let url = panel.url {
            guard !hasPendingChanges else { return }
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            setRoot(resolved)
            onFolderPicked?(resolved)
        }
    }

    private func setRoot(_ resolved: URL, remember: Bool = true) {
        root = resolved
        if remember && !rootIsFixed && remembersRoot {
            savedRootBookmark = try? resolved.bookmarkData(options: [],
                                                           includingResourceValuesForKeys: nil, relativeTo: nil)
        }
        if taskAttachmentURLs == nil {
            let kept = attachments.filter { MacWorkspaceFolderSnapshot.canReference($0, in: resolved) }
            if kept.count != attachments.count { updateAttachments(Set(kept)) }
        }
        if let session = editing, !MacWorkspaceFolderSnapshot.canReference(session.entry.url, in: resolved) {
            editing = nil
        }
        if let session = officeEditing, !MacWorkspaceFolderSnapshot.canReference(session.entry.url, in: resolved) {
            officeEditing = nil
        }
        if let copy = savedOfficeCopy, !MacWorkspaceFolderSnapshot.canReference(copy.url, in: resolved) {
            savedOfficeCopy = nil
        }
        navigate(to: resolved)
    }

    private func restoreSavedRoot() async {
        // A task inspector without a usable per-task root stays empty: the
        // remembered ad-hoc folder must never load or stage here. Space's
        // custom selection restores through this same bookmark branch, so
        // the guard keys on the task mode only.
        defer { restoringRoot = false }
        guard !Task.isCancelled, !requiresTaskRoot, root == nil else { return }
        let fixed = rootIsFixed
        let privateWorkspace = fixedPrivateWorkspace
        let leaseBase = privateTaskRootBase
        let fixedURL = fixedRootURL
        #if FLOE_MAC_HOST_SMOKE
        let bookmark = fixedRootBookmark
        #else
        let bookmark = fixedRootBookmark ?? (remembersRoot && !fixed ? savedRootBookmark : nil)
        #endif
        guard fixed || bookmark != nil else { return }

        let worker = Task.detached(priority: .userInitiated) { () -> (url: URL, updatedBookmark: Data?)? in
            guard !Task.isCancelled else { return nil }
            var stale = false
            let url: URL
            if let privateWorkspace {
                guard let root = try? MacAgentWorkspaceTools.resolvePrivateTaskRoot(privateWorkspace, base: leaseBase) else { return nil }
                url = root
            } else if let fixedURL {
                url = fixedURL
            } else {
                guard let bookmark,
                      let root = try? URL(resolvingBookmarkData: bookmark, options: [.withoutUI],
                                          relativeTo: nil, bookmarkDataIsStale: &stale),
                      !fixed || !stale else { return nil }
                url = root
            }
            let resolved = url.resolvingSymlinksInPath().standardizedFileURL
            // Foundation can spell a pinned /private/var directory as /var.
            // Compare its physical path with the already verified task root.
            guard privateWorkspace == nil || MacAgentWorkspacePinSupport.physicalPath(resolved.path) == url.path,
                  FileManager.default.isReadableFile(atPath: resolved.path),
                  (try? resolved.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else {
                return nil
            }
            let refreshed = stale && !fixed ? try? resolved.bookmarkData() : nil
            return (resolved, refreshed)
        }
        let result = await withTaskCancellationHandler { await worker.value } onCancel: { worker.cancel() }
        guard !Task.isCancelled, root == nil else { return }
        if let result {
            if let updatedBookmark = result.updatedBookmark, savedRootBookmark == bookmark {
                savedRootBookmark = updatedBookmark
            }
            setRoot(result.url, remember: false)
        } else if !fixed, savedRootBookmark == bookmark {
            savedRootBookmark = nil
        }
    }

    private func clearFolder() {
        guard !hasPendingChanges else { return }
        root = nil
        directory = nil
        entries = []
        selection = []
        focused = nil
        editing = nil
        officeEditing = nil
        savedOfficeCopy = nil
        // The composer owns an injected attachment set; clearing the folder
        // must not propose wiping it.
        if taskAttachmentURLs == nil { updateAttachments([]) }
        savedRootBookmark = nil
    }

    private func navigate(to url: URL) {
        cancelFileCallbacks()
        handoff = nil
        directory = url
        selection = []
        focused = nil
        filter = ""
        dropImportStatus = nil
        entries = []
        reloadID = UUID()
    }

    private func goUp() {
        guard let root, let directory, directory != root else { return }
        navigate(to: directory.deletingLastPathComponent())
    }

    // MARK: - Files & attachments

    private var returnObserver: some View {
        Color.clear
            .onChange(of: panelEnabled) { _, visible in
                if visible { checkReturn() } else { cancelFileCallbacks() }
            }
            .onChange(of: officeOwner) { cancelFileCallbacks() }
            .onChange(of: focused) { _, url in
                if launchFocus != url { launchEpoch = UUID() }
                if let handoff, handoff.entry.url != url { self.handoff = nil }
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                checkReturn()
            }
            .alert(t("重新加载文件？", "Reload File?"), isPresented: Binding(
                get: { pendingReload != nil }, set: { if !$0 { pendingReload = nil } }
            ), presenting: pendingReload) { ticket in
                Button(t("继续编辑", "Keep Editing"), role: .cancel) {}
                Button(t("放弃修改并重新加载", "Discard Changes & Reload"), role: .destructive) {
                    reloadEditor(ifCurrent: ticket, expectedOfficeVersion: pendingOfficeVersion,
                                 expectedRevision: pendingOfficeRevision)
                }
            } message: { _ in
                Text(t("重新加载成功后将放弃未保存的修改。", "Unsaved changes will be discarded only if the file reloads successfully."))
            }
    }

    private func cancelFileCallbacks() {
        launchEpoch = UUID()
        editEpoch = UUID()
        pendingReload = nil
        pendingOfficeVersion = nil
        pendingOfficeRevision = nil
        officeConflict = nil
        officeTextReceipt = nil
        savedOfficeCopy = nil
        copyReceipt?.name = nil
        pendingClose = nil
    }

    private struct MenuTarget {
        let pin: MacWorkspaceFileOperations
        let version: MacWorkspaceFileIdentity
    }

    // Capture metadata only. Do not open the document to build a menu.
    private func menuTarget(for entry: MacWorkspaceFileEntry) -> MenuTarget? {
        var info = stat()
        guard listedReloadID == reloadID, let root, let directory, canAccess(entry),
              let pin = try? MacWorkspaceFileOperations(root: root, directory: directory, managedConversationsRoot: nil),
              lstat(entry.url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return MenuTarget(pin: pin, version: MacWorkspaceFileIdentity(info))
    }

    /// Only explicit file actions enter this path. Activation never launches an application.
    private func openExternal(_ entry: MacWorkspaceFileEntry, choose: Bool = false,
                              application: URL? = nil, fallback: Bool = false,
                              previewTicket: MacWorkspaceReadTicket? = nil, menuTarget: MenuTarget? = nil) {
        guard isCurrentPanel(panelInstance), panelEnabled, canChangeFiles(), let root, let directory, entry.openable, canAccess(entry),
              let pin = menuTarget?.pin ?? (try? MacWorkspaceFileOperations(root: root, directory: directory, managedConversationsRoot: nil)),
              let baseline = version(of: entry, pinned: pin) else { showScopeAlert = true; return }
        if let menuTarget, menuTarget.version != baseline {
            mutationError = t("文件已变化或不可用，请重新选择。", "File changed or unavailable. Select it again.")
            return
        }
        let epoch = UUID()
        launchEpoch = epoch
        launchFocus = focused
        let previousFocus = focused
        let stillHere = {
            isCurrentPanel(panelInstance) && launchEpoch == epoch && self.root == root && self.directory == directory
                && (focused == previousFocus || focused == entry.url) && canChangeFiles()
                && (previewTicket.map { accepts($0) } ?? true)
        }
        let valid = {
            guard stillHere() else { return false }
            guard version(of: entry, pinned: pin) == baseline else {
                mutationError = t("文件已变化或不可用，请重新选择。", "File changed or unavailable. Select it again.")
                return false
            }
            return true
        }
        let accepted = {
            guard stillHere() else { return }
            handoff = MacWorkspaceExternalFile(entry: entry, pin: pin, version: baseline)
            onArtifact?(.opened(entry.url))
        }
        if let application {
            MacExternalFileOpening.open(entry.url, in: application, isCurrent: valid, opened: accepted)
        } else if choose {
            MacExternalFileOpening.chooseApplication(for: entry.url, isCurrent: valid, opened: accepted)
        } else if NSWorkspace.shared.open(entry.url) {
            accepted()
        } else if fallback {
            MacExternalFileOpening.chooseApplication(for: entry.url, isCurrent: valid, opened: accepted)
        } else {
            mutationError = String(localized: "mac.external.openFailed")
        }
    }

    private func version(of entry: MacWorkspaceFileEntry, pinned pin: MacWorkspaceFileOperations,
                         singleLink: Bool = false) -> MacWorkspaceFileIdentity? {
        guard let root, let directory, pin.matchesCurrentDirectory(directory), canAccess(entry),
              let version = try? MacWorkspaceFolderSnapshot.identity(of: entry.url, in: root, singleLink: singleLink),
              pin.parentIsCurrent() else { return nil }
        return version
    }

    private func checkReturn() {
        guard !parked, !needsParentCheck, isCurrentPanel(panelInstance), panelEnabled, let current = handoff else { return }
        let version = version(of: current.entry, pinned: current.pin)
        handoff?.state = MacWorkspaceReturnState.inspect(version, baseline: current.version)
    }

    @ViewBuilder private func currentPreview(_ entry: MacWorkspaceFileEntry) -> some View {
        if let root, canAccess(entry), MacWorkspaceFolderSnapshot.canReference(entry.url, in: root),
           handoff?.entry.url != entry.url || handoff?.state != .unavailable {
            MacWorkspaceQuickLook(url: entry.url, unavailableMessage: entry.isPDFOrCAD
                ? t("无法启动快速查看。可用其他应用打开当前文件。",
                    "Quick Look couldn’t start. Try Open With to view this file.")
                : t("无法启动快速查看。", "Quick Look couldn’t start."))
                .id(previewRevision)
        } else {
            ContentUnavailableView(t("文件不可用", "File Unavailable"), systemImage: "eye.slash")
        }
    }

    private func externalStatus(_ file: MacWorkspaceExternalFile) -> some View {
        let label = switch file.state {
        case .requested: t("已请求打开，尚未检查", "Open requested, not checked")
        case .unchanged: t("未检测到版本变化", "No version change detected")
        case .changed: t("文件版本已变化", "File version changed")
        case .unavailable: t("无法核对文件", "Couldn’t verify file")
        case .reloaded: t("已重新载入", "Reloaded from disk")
        }
        return HStack(spacing: 6) {
            Text(verbatim: file.entry.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
            Text(verbatim: label).layoutPriority(1)
            Spacer(minLength: 0)
            if file.state == .changed, (editing?.entry ?? officeEditing?.entry)?.url == file.entry.url {
                Button(t("重新加载", "Reload")) {
                    if handoff?.id == file.id, (editing?.entry ?? officeEditing?.entry)?.url == file.entry.url {
                        requestReload()
                    }
                }
                    .disabled(editing?.saving == true || officeEditing?.saving == true || officeLoadingURL != nil)
            } else if file.state == .changed, focused == file.entry.url, editing == nil, officeEditing == nil {
                let ticket = currentReadTicket
                Button(t("刷新预览", "Refresh Preview")) {
                    guard accepts(ticket), panelEnabled, handoff?.id == file.id, focused == file.entry.url else { return }
                    guard version(of: file.entry, pinned: file.pin) != nil else {
                        handoff?.state = .unavailable
                        return
                    }
                    previewRevision = UUID()
                    handoff = nil
                }
                .help(t("只刷新当前路径，不切换到另存的副本。", "Refresh this path only. A separate copy won’t be selected."))
            } else {
                Button(t("检查", "Check")) { if handoff?.id == file.id { checkReturn() } }
            }
            Button { if handoff?.id == file.id { handoff = nil } } label: { Image(systemName: "xmark") }
                .accessibilityLabel(t("关闭提示", "Dismiss"))
        }
        .accessibilityIdentifier("workspace.files.externalStatus")
        .controlSize(.small).font(.caption).padding(8)
    }

    private func open(_ entry: MacWorkspaceFileEntry) {
        guard canAccess(entry) else { return }
        if entry.folder { navigate(to: entry.url) }
        else if entry.openable {
            if MacWorkspaceHTMLSite.isPage(entry.url), let root {
                do {
                    htmlSite = try MacWorkspaceHTMLSite(page: entry.url, workspace: root)
                    onArtifact?(.previewed(entry.url))
                } catch { showScopeAlert = true }
            } else {
                openExternal(entry)
            }
        }
    }

    private func focusPreview(of entry: MacWorkspaceFileEntry) {
        guard entry.openable, canAccess(entry) else { return }
        editEpoch = UUID()
        focused = entry.url
        onArtifact?(.previewed(entry.url))
    }

    private func updateAttachments(_ urls: Set<URL>) {
        guard taskAttachmentURLs == nil || canInsertInDraft else { return }
        let sorted = urls.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }
        if taskAttachmentURLs == nil {
            attachments = urls
        }
        // With an injected composer set this only proposes the candidate set;
        // the host applies it and re-injects the authoritative list.
        onAttachmentsChanged?(sorted)
    }

    /// The attachment set shown by badges/menus: the injected composer set
    /// when present, otherwise the locally tracked set.
    private var effectiveAttachments: Set<URL> {
        taskAttachmentURLs ?? attachments
    }

    /// Choosing files only accepts regular files that stay inside the granted
    /// root; anything else is rejected with a scope alert.
    private func chooseFiles() {
        guard canInsertInDraft, let root else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = directory
        guard panel.runModal() == .OK else { return }
        let accepted = panel.urls.filter { MacWorkspaceFolderSnapshot.canReference($0, in: root) }
        guard !accepted.isEmpty else {
            showScopeAlert = true
            return
        }
        updateAttachments(effectiveAttachments.union(accepted))
    }

    private var canWriteInDirectory: Bool {
        guard canChangeFiles(), let root, let directory else { return false }
        return MacWorkspaceFolderSnapshot.containsPhysicalDirectory(directory, in: root)
            && FileManager.default.isWritableFile(atPath: directory.path)
    }

    /// Dragging files in from Finder copies them into the current directory.
    /// Sources are validated (regular file, not a credential path) and the
    /// destination is created through the same pinned-directory descriptor
    /// discipline as text saves, with `O_EXCL` so nothing is overwritten.
    private func importDroppedFiles(_ providers: [NSItemProvider]) {
        guard canWriteInDirectory, let root, let directory else { return }
        fileImportsInProgress += 1
        dropImportStatus = nil
        reportPending()
        Task {
            defer {
                fileImportsInProgress -= 1
                reportPending()
            }
            var imported = 0
            for provider in providers {
                guard let source = await loadDroppedURL(provider) else { continue }
                let resolved = source.resolvingSymlinksInPath().standardizedFileURL
                let copied = await Task.detached(priority: .userInitiated) {
                    Result { try MacWorkspaceFolderSnapshot.importFile(resolved, into: directory, in: root) }
                }.value
                if case .success = copied { imported += 1 }
            }
            guard self.root == root, self.directory == directory else { return }
            if imported > 0 { reloadID = UUID() }
            let failedCount = providers.count - imported
            if failedCount == 0 {
                dropImportStatus = t("已导入 \(imported) 项", "Imported \(imported) items")
            } else if imported == 0 {
                dropImportStatus = t("无法导入所选文件", "Couldn’t import the selected files")
            } else {
                dropImportStatus = t("已导入 \(imported) 项，\(failedCount) 项失败",
                                     "Imported \(imported) items. \(failedCount) failed.")
            }
        }
    }

    private func loadDroppedURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            provider.loadObject(ofClass: NSURL.self) { object, _ in
                continuation.resume(returning: object as? URL)
            }
        }
    }

    // MARK: - Text quoting

    private func quoteText(_ entry: MacWorkspaceFileEntry) {
        guard canInsertInDraft, !importingText, let root, isEditableText(entry) else { return }
        importingText = true
        Task {
            defer { importingText = false }
            do {
                let text = try await Task.detached(priority: .userInitiated) {
                    try MacWorkspaceFolderSnapshot.readPlainText(entry.url, in: root)
                }.value
                guard self.root == root, canAccess(entry) else { return }
                let name = entry.name.components(separatedBy: .newlines).joined(separator: " ")
                let quote = text.components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
                insertInDraft("\(name)\n\n\(quote)")
            } catch { showTextImportError = true }
        }
    }

    // MARK: - Lightweight editing

    private var currentReadTicket: MacWorkspaceReadTicket {
        MacWorkspaceReadTicket(epoch: editEpoch, root: root, directory: directory,
                               focused: focused, selection: selection,
                               session: editing?.id ?? officeEditing?.id, selectionID: draftSelectionID)
    }

    private func accepts(_ ticket: MacWorkspaceReadTicket) -> Bool {
        !parked && !needsParentCheck && canChangeFiles() && isCurrentPanel(panelInstance) && ticket == currentReadTicket
    }

    private func edit(_ entry: MacWorkspaceFileEntry) {
        guard isEditableText(entry), !hasPendingChanges else { return }
        readEditor(entry, office: false)
    }

    private func requestReload() {
        guard !parked, !needsParentCheck, canChangeFiles(), editing?.saving != true,
              officeEditing?.saving != true, officeLoadingURL == nil else { return }
        editEpoch = UUID()
        if editing?.dirty == true || officeEditing?.dirty == true {
            pendingOfficeVersion = nil
            if let session = officeEditing {
                guard officeScopeCurrent(workspaceRevision),
                      let version = currentOfficeVersion(session) else { showScopeAlert = true; return }
                pendingOfficeVersion = version
                pendingOfficeRevision = workspaceRevision
            }
            pendingReload = currentReadTicket
        } else {
            reloadEditor(ifCurrent: currentReadTicket)
        }
    }

    private func reloadEditor(ifCurrent ticket: MacWorkspaceReadTicket,
                              expectedOfficeVersion: MacWorkspaceFileIdentity? = nil,
                              expectedRevision: UUID? = nil) {
        guard accepts(ticket), let entry = editing?.entry ?? officeEditing?.entry else { return }
        if let session = officeEditing, session.dirty {
            guard let expectedOfficeVersion, officeScopeCurrent(expectedRevision),
                  currentOfficeVersion(session) == expectedOfficeVersion else { officeDraftRetained(); return }
        }
        readEditor(entry, office: officeEditing != nil, replacing: true,
                   expectedOfficeVersion: expectedOfficeVersion, expectedRevision: expectedRevision)
    }

    private var visibleOfficeCopy: MacWorkspaceOfficeSavedCopy? {
        guard let copy = savedOfficeCopy, copy.selectionID == draftSelectionID,
              officeEditing?.entry.url == copy.url, !parked, !needsParentCheck,
              isCurrentPanel(panelInstance), copyScopeCurrent() else { return nil }
        return copy
    }

    @ViewBuilder private var copyStatus: some View {
        if let receipt = copyReceipt, receipt.session == (editing?.id ?? officeEditing?.id),
           panelEnabled, isCurrentPanel(panelInstance), copyScopeCurrent() {
            let name = receipt.selection == draftSelectionID ? receipt.name : nil
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    switch receipt.state {
                    case .notCreated:
                        Text(t("上次另存未创建副本。", "The last save didn’t create a copy."))
                    case .unverified:
                        Text(t("已创建副本，但未能确认结果。请先核对目标文件，再决定是否另存一份。",
                               "A copy was created but couldn’t be verified. Check the destination file before saving another copy."))
                    case .verified:
                        Text(t("已核对副本。编辑器仍保留当前修改。",
                               "Copy verified. Your current edits are still in the editor."))
                    }
                    if let name { Text(verbatim: name).lineLimit(2).textSelection(.enabled).help(name) }
                }
                .font(.caption)
                .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button { copyReceipt = nil } label: { Image(systemName: "xmark") }
                    .accessibilityLabel(t("关闭提示", "Dismiss"))
                    .buttonStyle(.plain)
            }
            .padding(8)
            .accessibilityIdentifier("workspace.files.copyReceipt")
        }
    }

    private func reportCopy(_ state: CopyState, _ ticket: MacWorkspaceReadTicket,
                            name: String? = nil, pinned: MacWorkspaceFileOperations) {
        guard let session = ticket.session, session == (editing?.id ?? officeEditing?.id) else { return }
        let visible = name != nil && panelEnabled && accepts(ticket) && copyScopeCurrent() && pinned.parentIsCurrent()
        copyReceipt = (session, state, ticket.selectionID, visible ? name : nil)
        if visible { reloadID = UUID() }
    }

    /// Read first, publish once. Even an explicit discard only takes effect
    /// after the source and this exact editor revision have been rechecked.
    private func readEditor(_ entry: MacWorkspaceFileEntry, office: Bool, replacing: Bool = false,
                            expectedOfficeVersion: MacWorkspaceFileIdentity? = nil, expectedRevision: UUID? = nil) {
        guard isCurrentPanel(panelInstance), panelEnabled, let root, let directory, officeLoadingURL == nil,
              editing?.saving != true, officeEditing?.saving != true else { return }
        guard canAccess(entry) else { showScopeAlert = true; return }
        if let handoff, handoff.entry.url == entry.url, !handoff.pin.parentIsCurrent() {
            showScopeAlert = true
            return
        }
        if replacing, let pin = editing?.operations ?? officeEditing?.operations, !pin.parentIsCurrent() {
            showScopeAlert = true
            return
        }
        editEpoch = UUID()
        let ticket = currentReadTicket
        let managed = managedConversationsRoot ?? fixedRootURL
        if office {
            officeLoadingURL = entry.url
            reportPending()
        }
        Task {
            defer {
                if office { officeLoadingURL = nil }
                reportPending()
            }
            do {
                guard accepts(ticket), !Task.isCancelled else { return }
                let previous = replacing ? (editing?.operations ?? officeEditing?.operations) : nil
                let pin = try previous ?? MacWorkspaceFileOperations(
                    root: root, directory: directory, managedConversationsRoot: office ? managed : nil)
                guard pin.matchesCurrentDirectory(directory) else {
                    throw MacWorkspaceFileEditError.vanished
                }
                let before = try MacWorkspaceFolderSnapshot.identity(of: entry.url, in: root)
                if let expectedOfficeVersion {
                    guard officeScopeCurrent(expectedRevision), before == expectedOfficeVersion else {
                        throw MacWorkspaceFileEditError.conflict
                    }
                }
                let replacement: MacWorkspaceLoadedEditor
                if office {
                    let item = try pin.capture(entry.url.lastPathComponent)
                    let page = try await Task.detached(priority: .userInitiated) {
                        try pin.readOffice(item)
                    }.value
                    replacement = .office(MacWorkspaceOfficeEditSession(
                        entry: entry, operations: pin, item: item, page: page, baseline: before,
                        values: Dictionary(uniqueKeysWithValues: page.fields.map { ($0.id, $0.text) })
                    ))
                } else {
                    let loaded = try await Task.detached(priority: .userInitiated) {
                        try MacWorkspaceFolderSnapshot.readEditableText(entry.url, in: root)
                    }.value
                    guard before == loaded.identity else { throw MacWorkspaceFileEditError.conflict }
                    replacement = .text(MacWorkspaceTextEditSession(entry: entry, operations: pin, text: loaded.text,
                                                                  savedText: loaded.text, baseline: before))
                }
                guard accepts(ticket), !Task.isCancelled else { return }
                let after = version(of: entry, pinned: pin)
                guard expectedOfficeVersion == nil || officeScopeCurrent(expectedRevision),
                      ticket.canReplace(current: currentReadTicket, before: before, after: after) else {
                    throw MacWorkspaceFileEditError.conflict
                }
                if !replacing { focused = entry.url }
                switch replacement {
                case .text(let loaded): officeEditing = nil; editing = loaded
                case .office(let loaded): editing = nil; officeEditing = loaded
                }
                if handoff?.entry.url == entry.url {
                    handoff = MacWorkspaceExternalFile(entry: entry, pin: pin, version: before, state: .reloaded)
                }
            } catch {
                guard accepts(ticket), !Task.isCancelled else { return }
                if handoff?.entry.url == entry.url { handoff?.state = .unavailable }
                if replacing {
                    mutationError = t("无法重新加载，已保留当前编辑。请检查文件后重试。",
                                      "Couldn’t reload. Your edits are intact. Check the file and try again.")
                } else if office { reportOfficeFailure(error, reading: true) }
                else { showTextImportError = true }
            }
        }
    }

    /// Command-S: atomically replaces the open file's contents in place. Any
    /// external modification or path replacement since the file was opened is
    /// a conflict: the original stays on disk and the session keeps the
    /// user's text.
    private func saveEdits() {
        guard canChangeFiles(), let session = editing, session.dirty, !session.saving,
              let root else { return }
        guard session.operations.parentIsCurrent() else { showScopeAlert = true; return }
        editEpoch = UUID()
        editing?.saving = true
        let text = session.text
        let entryURL = session.entry.url
        let fileName = entryURL.lastPathComponent
        let fileDirectory = entryURL.deletingLastPathComponent()
        let baseline = session.baseline
        let saveTicket = currentReadTicket
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Result { try MacWorkspaceFolderSnapshot.saveEditInPlace(
                    text, fileName: fileName, in: fileDirectory, root: root, expected: baseline) }
            }.value
            guard self.editing?.id == session.id else { return }
            switch result {
            case .success(let identity):
                if var session = self.editing {
                    session.savedText = text
                    session.baseline = identity
                    session.saving = false
                    self.editing = session
                    if handoff?.entry.url == entryURL { handoff = nil }
                    self.reloadID = UUID()
                }
            case .failure(let error as MacWorkspaceFileEditError) where error == .conflict:
                // Disk revision untouched (or restored); keep the user's text.
                self.editing?.saving = false
                guard accepts(saveTicket) else { return }
                self.conflictTicket = currentReadTicket
                self.showConflict = true
            case .failure:
                self.editing?.saving = false
                guard accepts(saveTicket) else { return }
                self.showSaveError = true
            }
        }
    }

    private func copyPublication(_ ticket: MacWorkspaceReadTicket,
                                 pinned: MacWorkspaceFileOperations) -> MacFileCopyPublication {
        MacFileCopyPublication {
            accepts(ticket) && panelEnabled && copyScopeCurrent()
                && canWriteInDirectory && pinned.parentIsCurrent()
        }
    }

    // The name is already committed. Never roll back or retry when the
    // original visit ended while the worker verified the result.
    private func canAdoptCopy(ticket: MacWorkspaceReadTicket,
                              pinned: MacWorkspaceFileOperations) -> Bool {
        guard panelEnabled, accepts(ticket), copyScopeCurrent(), pinned.parentIsCurrent() else {
            reportCopy(.verified, ticket, pinned: pinned)
            return false
        }
        return true
    }

    /// "Save a Copy": publishes the edited text under a new, previously
    /// non-existing name in the current folder and switches the editor to
    /// that file; the file that was opened is left untouched.
    private func saveEditsAsCopy() {
        guard canChangeFiles(), let session = editing, session.dirty, !session.saving,
              let directory, let root else { return }
        guard panelEnabled, isCurrentPanel(panelInstance), copyScopeCurrent(),
              session.operations.matchesCurrentDirectory(directory) else {
            showScopeAlert = true
            return
        }
        editEpoch = UUID()
        editing?.saving = true
        let text = session.text
        let baseName = session.entry.url.lastPathComponent
        let saveTicket = currentReadTicket
        let publication = copyPublication(saveTicket, pinned: session.operations)
        let originalParent = session.operations.directoryIdentity
        copyReceipt = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                MacFileCopyPublication.tracking { published in
                    try MacWorkspaceFolderSnapshot.saveEditCopy(
                        text, in: directory, root: root, baseName: baseName, publication: publication,
                        published: published
                    ) { MacWorkspaceFileOperations.Identity($0) == originalParent }
                }
            }.value
            guard self.editing?.id == session.id else { return }
            switch result {
            case .success(let saved):
                self.editing?.saving = false
                guard canAdoptCopy(ticket: saveTicket, pinned: session.operations) else { return }
                self.reloadID = UUID()
                // The editor now tracks the published copy; the original file
                // on disk is untouched.
                let newURL = directory.appendingPathComponent(saved.name)
                let newEntry = MacWorkspaceFileEntry(url: newURL, name: saved.name, folder: false, openable: true)
                self.focused = newURL
                self.selection = [newURL]
                self.editing = MacWorkspaceTextEditSession(entry: newEntry, operations: session.operations, text: text,
                                                           savedText: text, baseline: saved.identity)
            case .unverified(let name):
                self.editing?.saving = false
                reportCopy(.unverified, saveTicket, name: name, pinned: session.operations)
            case .failure(let error):
                self.editing?.saving = false
                reportCopy(.notCreated, saveTicket, pinned: session.operations)
                guard accepts(saveTicket) else { return }
                if (error as? MacWorkspaceFileEditError) == .conflict {
                    self.conflictTicket = currentReadTicket
                    self.showConflict = true
                } else {
                    self.showSaveError = true
                }
            }
        }
    }

    private func closeEdits() {
        guard editing?.saving != true, officeEditing?.saving != true else { return }
        editEpoch = UUID()
        if editing?.dirty == true || officeEditing?.dirty == true {
            pendingClose = currentReadTicket
        } else {
            editing = nil
            officeEditing = nil
        }
    }

    // MARK: - Office body reading & verified editable copies

    /// Require an explicit user gesture in both directions. Recheck the
    /// source descriptor and revision even when the file panel stayed open.
    private func reviewOffice(_ session: MacWorkspaceOfficeEditSession, owner: UUID, accepting: Bool) {
        guard officeOwner == owner, !session.dirty, !session.saving, !session.page.partial,
              quotingOfficeURL == nil, canAccess(session.entry) else { return }
        let reviewTicket = currentReadTicket
        let answer = accepting ? officeReply?(owner) : nil
        let entryURL = session.entry.url
        let ops = session.operations, item = session.item, revision = session.page.revision
        let chinese = (Locale.preferredLanguages.first ?? "").hasPrefix("zh")
        quotingOfficeURL = entryURL
        Task {
            defer { if quotingOfficeURL == entryURL { quotingOfficeURL = nil } }
            do {
                let result = try await Task.detached(priority: .userInitiated) { () throws -> (String, [String: String]) in
                    let fresh = try ops.readOffice(item)
                    guard fresh.revision == revision, !fresh.partial, fresh.fields.count <= 500 else {
                        throw FloeMacOfficeError.invalidUpdate
                    }
                    let fields = Dictionary(fresh.fields.map { ($0.id, $0.text) }, uniquingKeysWith: { first, _ in first })
                    guard fields.count == fresh.fields.count else { throw FloeMacOfficeError.invalidUpdate }
                    let review = MacOfficeReview(owner: owner, url: entryURL, revision: revision, fields: fields)
                    if accepting {
                        guard let answer else { throw FloeMacOfficeError.invalidUpdate }
                        return ("", try review.suggestions(answer))
                    }
                    return (try review.request(chinese: chinese), [:])
                }.value
                guard !Task.isCancelled, officeOwner == owner, accepts(reviewTicket), var current = officeEditing,
                      current.entry.url == entryURL, current.page.revision == revision,
                      !current.dirty, !current.saving, canAccess(current.entry) else { return }
                if accepting {
                    guard officeReply?(owner) == answer else { return }
                    editEpoch = UUID()
                    current.values.merge(result.1) { _, new in new }
                    officeEditing = current
                } else if canInsertInDraft { insertInDraft(result.0) }
            } catch {
                guard accepts(reviewTicket), officeEditing?.entry.url == entryURL else { return }
                officeErrorMessage = accepting
                    ? t("无法应用建议。请检查当前会话的最近回复、原件版本与可见字段。", "Check the latest reply, source version and visible fields.")
                    : t("请刷新原件。一次最多处理 500 个可见字段和 128 KiB 内容。", "Refresh the file. Review supports up to 500 visible fields and 128 KiB.")
            }
        }
    }

    private func editOffice(_ entry: MacWorkspaceFileEntry) {
        guard isEditableOffice(entry), !hasPendingChanges else { return }
        readEditor(entry, office: true)
    }

    private func quoteOfficeText(_ entry: MacWorkspaceFileEntry) {
        guard canInsertInDraft, !importingText, quotingOfficeURL == nil,
              isEditableOffice(entry), let root, let directory else { return }
        quotingOfficeURL = entry.url
        let managed = managedConversationsRoot ?? fixedRootURL
        Task {
            defer { quotingOfficeURL = nil }
            do {
                let ops = try MacWorkspaceFileOperations(root: root, directory: directory, managedConversationsRoot: managed)
                let item = try ops.capture(entry.name)
                let text = try await Task.detached(priority: .userInitiated) {
                    try ops.readOffice(item).bodyText(limit: 128 * 1_024)
                }.value
                guard !Task.isCancelled, self.root == root, canAccess(entry) else { return }
                let name = entry.name.components(separatedBy: .newlines).joined(separator: " ")
                let quote = text.components(separatedBy: .newlines).map { "> " + $0 }.joined(separator: "\n")
                insertInDraft("\(name)\n\n\(quote)")
            } catch {
                guard !Task.isCancelled, self.root == root else { return }
                reportOfficeFailure(error, reading: true)
            }
        }
    }

    /// Saves the edited visible fields into a fresh `<stem> copy.<ext>` beside
    /// the original, then either offers to open the copy externally or opens it
    /// immediately (`openAfterSave`). The original file is never replaced.
    private func saveOfficeCopy(openAfterSave: Bool = false) {
        guard canChangeFiles(), canWriteInDirectory, let session = officeEditing,
              session.dirty, !session.cell.hasInput, !session.saving, let root, let directory else { return }
        guard isCurrentPanel(panelInstance), panelEnabled, officeScopeCurrent(workspaceRevision) else {
            officeDraftRetained()
            return
        }
        let updates = session.page.changedUpdates(session.values)
        guard !updates.isEmpty else { return }
        editEpoch = UUID()
        officeEditing?.saving = true
        reportPending()
        let saveTicket = currentReadTicket
        let publication = copyPublication(saveTicket, pinned: session.operations)
        let observed = currentOfficeVersion(session)
        let revision = workspaceRevision
        let suffix = t("副本", "copy")
        copyReceipt = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                MacFileCopyPublication.tracking { published in
                    try session.operations.saveOfficeCopy(
                        session.item, updates: updates,
                        expectedRevision: session.page.revision, suffix: suffix, publication: publication,
                        published: published
                    )
                }
            }.value
            defer { reportPending() }
            guard self.officeEditing?.id == session.id else { return }
            self.officeEditing?.saving = false
            switch result {
            case .success(let saved):
                guard canAdoptCopy(ticket: saveTicket, pinned: session.operations) else { return }
                self.reloadID = UUID()
                // Switch the editor to the verified copy; the original stays untouched.
                let newEntry = MacWorkspaceFileEntry(url: saved.url, name: saved.name, folder: false, openable: true)
                let newItem = MacWorkspaceFileOperations.Item(name: saved.name, identity: saved.identity)
                self.focused = saved.url
                self.selection = [saved.url]
                self.officeEditing = MacWorkspaceOfficeEditSession(
                    entry: newEntry, operations: session.operations, item: newItem, page: saved.page,
                    baseline: version(of: newEntry, pinned: session.operations, singleLink: true),
                    values: Dictionary(uniqueKeysWithValues: saved.page.fields.map { ($0.id, $0.text) })
                )
                if openAfterSave {
                    self.openOfficeCopyExternally(saved.url)
                } else {
                    self.savedOfficeCopy = MacWorkspaceOfficeSavedCopy(url: saved.url, name: saved.name,
                                                                       selectionID: saveTicket.selectionID)
                }
            case .unverified(let name):
                reportCopy(.unverified, saveTicket, name: name, pinned: session.operations)
            case .failure(let error):
                reportCopy(.notCreated, saveTicket, pinned: session.operations)
                guard accepts(saveTicket), !Task.isCancelled else { return }
                let conflict = observed.map { MacOfficeConflict(ticket: saveTicket, version: $0, revision: revision) }
                // An in-place edit may have removed the target field. Projection can then
                // reject the update before the Office writer reaches its digest check.
                if let conflict, let baseline = session.baseline, baseline != conflict.version,
                   (error as? FloeMacOfficeError) == .invalidUpdate || error is OfficeDocumentError {
                    guard canExport(conflict) else { officeDraftRetained(); return }
                    officeConflict = conflict
                } else {
                    self.reportOfficeFailure(error, reading: false, conflict: conflict)
                }
            }
        }
    }

    /// Opens a workspace Office file (including a just-published copy) in its
    /// default external application, or lets the user pick one. Containment and
    /// the credential denylist are re-checked before handing the URL to AppKit.
    private func openOfficeCopyExternally(_ url: URL, chooseApp: Bool = false) {
        guard let root, let directory else { return }
        let fresh = URL(fileURLWithPath: url.path, isDirectory: false)
        guard fresh.deletingLastPathComponent().path == directory.path,
              MacWorkspaceFolderSnapshot.canReference(fresh, in: root),
              OfficeDocumentKind(url: fresh) != nil else {
            showScopeAlert = true
            return
        }
        let entry = MacWorkspaceFileEntry(url: fresh, name: fresh.lastPathComponent, folder: false, openable: true)
        guard canAccess(entry) else { showScopeAlert = true; return }
        openExternal(entry, choose: chooseApp, fallback: true)
    }

    private func currentOfficeVersion(_ session: MacWorkspaceOfficeEditSession) -> MacWorkspaceFileIdentity? {
        version(of: session.entry, pinned: session.operations, singleLink: true)
    }

    private func canExport(_ conflict: MacOfficeConflict) -> Bool {
        guard accepts(conflict.ticket), panelEnabled, officeScopeCurrent(conflict.revision),
              canWriteInDirectory, let session = officeEditing, !session.cell.hasInput,
              officeLoadingURL == nil, !mutationInProgress else {
            return false
        }
        return currentOfficeVersion(session) == conflict.version
    }

    private func officeDraftRetained() {
        mutationError = t("修改仍在。请先核对原件和文件夹权限，再决定是否另存。",
                          "Your edits are still here. Check the original and folder access before saving a copy.")
    }

    private func exportOfficeChanges(_ conflict: MacOfficeConflict) {
        guard accepts(conflict.ticket), let session = officeEditing, !session.saving, session.dirty,
              let root, let directory else { return }
        guard canExport(conflict) else { officeDraftRetained(); return }
        officeEditing?.saving = true
        reportPending()
        let chinese = locale.language.languageCode?.identifier == "zh"
        let name = t("Office 修改内容.txt", "Office changes.txt")
        Task {
            defer {
                if officeEditing?.id == session.id { officeEditing?.saving = false }
                reportPending()
            }
            var published: String?
            do {
                let text = try await Task.detached(priority: .userInitiated) {
                    try MacOfficeChangeText.render(session.page, values: session.values, chinese: chinese)
                }.value
                guard !Task.isCancelled, canExport(conflict) else { throw MacWorkspaceFileEditError.conflict }
                let stage = try MacWorkspaceFolderSnapshot.stageText(
                    text, in: directory, root: root
                ) { parent in
                    MacWorkspaceFileOperations.Identity(parent) == session.operations.directoryIdentity
                        && canExport(conflict)
                }
                defer { stage.close() }
                try await Task.detached(priority: .userInitiated) { try stage.write() }.value

                // Revalidate on the main actor on every collision and hard-link fallback.
                // No suspension between this check and the exclusive publication.
                let saved = try MacWorkspaceFolderSnapshot.publishText(stage, baseName: name, validate: {
                    guard !Task.isCancelled, canExport(conflict) else { throw MacWorkspaceFileEditError.conflict }
                }, published: { published = $0 })
                reloadID = UUID()
                officeTextReceipt = t("已核对“\(saved.name)”。文本仅含改动字段的位置和完整新值。Office 修改仍未保存。",
                                      "Verified “\(saved.name)”. The text file lists each edited field’s location and full new value. Your Office edits are still unsaved.")
            } catch {
                guard accepts(conflict.ticket), !Task.isCancelled else { return }
                if let published {
                    officeTextReceipt = t("已新建“\(published)”，内容未确认。重试前请打开文本核对。Office 修改仍未保存。",
                                          "Created “\(published)” but couldn’t verify it. Check the text before trying again. Your Office edits are still unsaved.")
                } else if (error as? MacWorkspaceFileEditError) == .tooLarge {
                    mutationError = t("修改内容含位置和换行超过 32 KiB，无法另存文本。已保留全部修改。",
                                      "Changes including locations and line breaks exceed 32 KiB. No text was saved. All edits are intact.")
                } else {
                    mutationError = t("未能另存文本。请检查原件、文件夹和访问权限。已保留全部修改。",
                                      "Couldn’t save text. Check the original, folder and access. All edits are intact.")
                }
            }
        }
    }

    private func reportOfficeFailure(_ error: Error, reading: Bool, conflict: MacOfficeConflict? = nil) {
        if let office = error as? FloeMacOfficeError {
            switch office {
            case .changedDocument:
                if reading {
                    officeErrorMessage = t("文件在读取时被其他应用修改或替换，请重试。",
                                           "The file was changed or replaced by another app while it was being read. Try again.")
                } else {
                    guard let conflict, canExport(conflict) else { officeDraftRetained(); return }
                    officeConflict = conflict
                }
            case .invalidUpdate:
                officeErrorMessage = reading
                    ? t("无法读取此 Office 文档的正文。", "Couldn’t read the body of this Office document.")
                    : t("没有可保存的修改。请检查改动是否在可编辑字段中。重新加载成功后会放弃当前修改。",
                        "No edits could be saved. Check that you changed an editable field. A successful reload discards unsaved edits.")
            case .unsupportedFormat:
                officeErrorMessage = t("仅支持读取和另存 docx、xlsx、pptx 副本；其他格式请用外部应用打开。",
                                       "Only .docx, .xlsx, and .pptx bodies can be read and saved as copies. Open other formats in an external app.")
            case .noReadableText:
                officeErrorMessage = t("此文档的可见正文中没有可读取的文本，可用外部应用打开。",
                                       "This document has no readable visible body text. You can open it in an external app.")
            case .limitExceeded:
                officeErrorMessage = t("正文超过 128,000 字符，无法整体引用到任务输入框；可打开正文编辑器查看或复制片段。",
                                       "The body exceeds 128,000 characters and can’t be quoted all at once; open the body editor to review or copy a section.")
            case .verificationFailed:
                officeErrorMessage = t("副本重新打开校验未通过，未保留该副本，原文件未更改。",
                                       "The saved copy failed its reopen check and was discarded. The original file was not changed.")
            }
            return
        }
        if let documentError = error as? OfficeDocumentError {
            switch documentError {
            case .revisionConflict:
                if reading {
                    officeErrorMessage = t("文件在读取时被其他应用修改，请重试。",
                                           "The file was changed by another app while it was being read. Try again.")
                } else {
                    guard let conflict, canExport(conflict) else { officeDraftRetained(); return }
                    officeConflict = conflict
                }
                return
            case .emptyDocument:
                officeErrorMessage = t("此文档没有可编辑的正文字段（可能仅含图片、绘图或受保护内容），请用外部应用打开编辑。",
                                       "This document has no editable body fields (it may contain only images, drawings, or protected content). Open it in an external app to edit.")
                return
            default:
                break
            }
        }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain,
           ns.code == CocoaError.fileReadNoPermission.rawValue || ns.code == CocoaError.fileWriteNoPermission.rawValue {
            officeErrorMessage = t("无法访问该文件：请确认文件仍在所选文件夹内、不是凭证或链接文件，且文件夹可写。",
                                   "Can’t access this file. Make sure it is still inside the chosen folder, is not a credential or link, and the folder is writable.")
        } else if reading {
            officeErrorMessage = t("无法读取此 Office 文档。请确认它是未损坏、未加密的 docx、xlsx 或 pptx 文件。",
                                   "Couldn’t read this Office document. Make sure it is an unencrypted, undamaged .docx, .xlsx, or .pptx file.")
        } else {
            officeErrorMessage = t("无法另存 Office 副本。请确认文件夹可写且文件未被锁定，原文件未被更改。",
                                   "Couldn’t save an Office copy. Make sure the folder is writable and the file is not locked. The original file was not changed.")
        }
    }

    // MARK: - Access & loading (unchanged guards)

    private func canAccess(_ entry: MacWorkspaceFileEntry, allowLink: Bool = false) -> Bool {
        guard let root, let directory, entry.url.deletingLastPathComponent().path == directory.path,
              MacWorkspaceFolderSnapshot.contains(directory, in: root),
              directory.resolvingSymlinksInPath().path == directory.path else { return false }
        if allowLink { return true }
        let freshURL = URL(fileURLWithPath: entry.url.path, isDirectory: entry.folder)
        guard let values = try? freshURL.resourceValues(forKeys: [.isAliasFileKey, .isSymbolicLinkKey,
                                                                 .isDirectoryKey, .isPackageKey, .isRegularFileKey]),
              values.isAliasFile == false, values.isSymbolicLink == false,
              freshURL.resolvingSymlinksInPath().path == freshURL.path else { return false }
        return entry.folder ? values.isDirectory == true && values.isPackage != true : values.isRegularFile == true
    }

    private func loadDirectory() async {
        guard let root, let directory else { return }
        let request = reloadID
        loading = true
        failed = false
        let labels = rootFolderLabels
        let worker = Task.detached(priority: .userInitiated) {
            try MacWorkspaceFolderSnapshot.read(directory, in: root, ownershipLabels: labels)
        }
        let result = await withTaskCancellationHandler { await worker.result } onCancel: { worker.cancel() }
        guard !Task.isCancelled, self.directory == directory else { return }
        switch result {
        case .success(let snapshot):
            entries = snapshot.entries
            listedReloadID = request
            limited = snapshot.limited
        case .failure:
            if editing == nil && officeEditing == nil {
                entries = []
                limited = false
                failed = true
            } else {
                mutationError = t("无法刷新文件夹，已保留当前编辑。", "Couldn’t refresh the folder. Your edits are intact.")
            }
        }
        loading = false
    }

    private func t(_ chinese: String, _ english: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? chinese : english
    }
}

// MARK: - Editing session

private enum MacWorkspaceLoadedEditor {
    case text(MacWorkspaceTextEditSession)
    case office(MacWorkspaceOfficeEditSession)
}

enum MacFilePanelGuard {
    static func accepts(_ instance: UUID, mounted: UUID?, samePane: Bool, selection: UUID, current: UUID) -> Bool {
        instance == mounted && samePane && selection == current
    }
}

enum MacOfficeProjectGuard {
    static func matches(opened: WorkspaceRecord, expected: WorkspaceRecord?, current: WorkspaceRecord?) -> Bool {
        guard let expected, expected.kind == .project, opened.kind == .project,
              opened.id == expected.id, opened.createdAt == expected.createdAt,
              !opened.rootBookmark.isEmpty, opened.rootBookmark == expected.rootBookmark,
              opened.activeTarget == expected.activeTarget else { return false }
        return expected == current
    }
}

private struct MacOfficeConflict {
    let ticket: MacWorkspaceReadTicket
    let version: MacWorkspaceFileIdentity
    let revision: UUID?
}

private enum MacOfficeChangeText {
    // The page is a visible projection, never the original ZIP. Do not emit
    // package paths, editor IDs, formatting, untouched fields or old values.
    static func render(_ page: FloeMacOfficePage, values: [String: String], chinese: Bool) throws -> String {
        var changes = page.changedUpdates(values)
        guard !changes.isEmpty else { throw FloeMacOfficeError.invalidUpdate }
        let limit = MacWorkspaceFolderSnapshot.textLimit
        var output = chinese ? "Office 修改内容（纯文本）\n" : "Office changes (text only)\n"
        var count = output.utf8.count
        func append(_ text: String) throws {
            guard text.utf8.count <= limit - count else { throw MacWorkspaceFileEditError.tooLarge }
            count += text.utf8.count
            output += text
        }
        func field(_ location: String, _ value: String) throws {
            try append("\n[\(location)]\n")
            if value.isEmpty {
                try append(chinese ? "已清空\n" : "Cleared\n")
                return
            }
            guard !value.utf8.contains(0) else { throw FloeMacOfficeError.invalidUpdate }
            guard value.utf8.count <= limit else {
                throw MacWorkspaceFileEditError.tooLarge
            }
            // Quote even empty lines so a value cannot look like a field heading.
            for line in value.split(omittingEmptySubsequences: false, whereSeparator: { $0.isNewline }) {
                try append("  | \(line)\n")
            }
        }
        func cell(_ id: String, _ value: String) throws {
            let pieces = id.components(separatedBy: "|c|")
            guard pieces.count == 2, page.allowsCell(pieces[1], inSheet: pieces[0]),
                  let index = page.sheets.firstIndex(where: { $0.part == pieces[0] }) else {
                throw FloeMacOfficeError.invalidUpdate
            }
            let sheet = page.sheets[index].name
            guard !sheet.isEmpty, sheet.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
                throw FloeMacOfficeError.invalidUpdate
            }
            let label = chinese ? "工作表 \(index + 1)" : "Sheet \(index + 1)"
            try field("\(label) · \(sheet) · \(pieces[1])", value)
        }
        for original in page.fields {
            guard let value = changes.removeValue(forKey: original.id) else { continue }
            if page.format == "xlsx" { try cell(original.id, value); continue }
            let parts = original.id.components(separatedBy: "|p|")
            guard parts.count == 2, let offset = Int(parts[1]), (0..<Int.max).contains(offset) else {
                throw FloeMacOfficeError.invalidUpdate
            }
            let section: String
            if page.format == "docx", parts[0] == "word/document.xml" {
                section = chinese ? "正文" : "Document"
            } else {
                let prefix: String
                let label: String
                switch page.format {
                case "docx" where parts[0].hasPrefix("word/header"):
                    prefix = "word/header"
                    label = chinese ? "页眉" : "Header"
                case "docx" where parts[0].hasPrefix("word/footer"):
                    prefix = "word/footer"
                    label = chinese ? "页脚" : "Footer"
                case "pptx":
                    prefix = "ppt/slides/slide"
                    label = chinese ? "幻灯片" : "Slide"
                default: throw FloeMacOfficeError.invalidUpdate
                }
                guard parts[0].hasPrefix(prefix), parts[0].hasSuffix(".xml"),
                      let number = Int(parts[0].dropFirst(prefix.count).dropLast(4)), number > 0 else {
                    throw FloeMacOfficeError.invalidUpdate
                }
                section = "\(label) \(number)"
            }
            let position = chinese ? "段落 \(offset + 1)" : "Paragraph \(offset + 1)"
            try field("\(section) · \(position)", value)
        }
        guard changes.isEmpty || page.format == "xlsx" else { throw FloeMacOfficeError.invalidUpdate }
        for (key, value) in changes.sorted(by: { $0.key < $1.key }) {
            try cell(key, value)
        }
        return output
    }
}

private struct MacWorkspaceReadTicket: Equatable {
    let epoch: UUID
    let root: URL?
    let directory: URL?
    let focused: URL?
    let selection: Set<URL>
    let session: UUID?
    var selectionID: UUID? = nil

    func canReplace<Version: Equatable>(current: Self, before: Version, after: Version?) -> Bool {
        self == current && MacWorkspaceReturnState.inspect(after, baseline: before) == .unchanged
    }
}

private enum MacWorkspaceReturnState: Equatable {
    case requested, unchanged, changed, unavailable, reloaded

    static func inspect<Version: Equatable>(_ current: Version?, baseline: Version) -> Self {
        guard let current else { return .unavailable }
        return current == baseline ? .unchanged : .changed
    }
}

private struct MacWorkspaceExternalFile {
    let id = UUID()
    let entry: MacWorkspaceFileEntry
    let pin: MacWorkspaceFileOperations
    let version: MacWorkspaceFileIdentity
    var state = MacWorkspaceReturnState.requested
}

private struct MacWorkspaceTextEditSession {
    let id = UUID()
    let entry: MacWorkspaceFileEntry
    let operations: MacWorkspaceFileOperations
    var text: String
    var savedText: String
    var baseline: MacWorkspaceFileIdentity
    var saving = false

    var dirty: Bool { text != savedText }
}

/// This form is part of the in-memory editor, never an entry in the document
/// until Add succeeds. A cleared field still belongs to the unfinished form.
private struct MacOfficeCellDraft: Equatable, Sendable {
    private(set) var id = UUID()
    let expanded: Bool
    private(set) var hasInput = false
    var sheet: String { didSet { if sheet != oldValue { hasInput = true } } }
    var reference = "" { didSet { if reference != oldValue { hasInput = true } } }
    var value = "" { didSet { if value != oldValue { hasInput = true } } }

    init(sheet: String = "", expanded: Bool = false) {
        self.sheet = sheet
        self.expanded = expanded
    }

    mutating func invalidateBindings() { id = UUID() }
    func closed() -> Self { Self(sheet: sheet) }

    var normalizedReference: String {
        reference.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }

    var hasValidValueLength: Bool { !value.isEmpty && value.utf8.count <= 65_536 }
}

private extension MacOfficeCellDraft {
    enum Rejection { case missing, invalid, hidden, duplicate, value }

    var fieldID: String { "\(sheet)|c|\(normalizedReference)" }

    // Use the same visibility and value checks on display and at the
    // explicit Add action, against the editor's current fields.
    func rejection(on page: FloeMacOfficePage, values: [String: String]) -> Rejection? {
        let ref = normalizedReference
        guard expanded, !ref.isEmpty else { return .missing }
        guard FloeMacOfficeProjection.canonicalCellPosition(ref) != nil else { return .invalid }
        guard !sheet.isEmpty, page.allowsCell(ref, inSheet: sheet) else { return .hidden }
        guard values[fieldID] == nil else { return .duplicate }
        return hasValidValueLength ? nil : .value
    }

    mutating func add(to values: inout [String: String], on page: FloeMacOfficePage) -> Bool {
        guard rejection(on: page, values: values) == nil else { return false }
        values[fieldID] = value
        self = closed()
        return true
    }
}

/// An open Office body projection plus the user's in-memory field edits.
/// `item` and `page.revision` pin the exact source revision that was read;
/// saving always creates a separate copy and never mutates `entry.url`.
private struct MacWorkspaceOfficeEditSession {
    let id = UUID()
    let entry: MacWorkspaceFileEntry
    let operations: MacWorkspaceFileOperations
    let item: MacWorkspaceFileOperations.Item
    let page: FloeMacOfficePage
    let baseline: MacWorkspaceFileIdentity?
    var values: [String: String]
    var saving = false
    var cell = MacOfficeCellDraft()

    var dirty: Bool { cell.hasInput || !page.changedUpdates(values).isEmpty }
}

/// The freshly published editable copy offered to external applications.
private struct MacWorkspaceOfficeSavedCopy: Equatable {
    let url: URL
    let name: String
    let selectionID: UUID?
}

private enum MacWorkspaceFileEditError: Error, Equatable {
    case tooLarge
    case conflict
    case vanished
    /// Another app holds a non-blocking-incompatible exclusive lock.
    case locked
    /// The filesystem cannot perform the required atomic exchange; the save
    /// fails closed (Save a Copy remains available).
    case unsupported
}

// MARK: - File entry

private struct MacWorkspaceFileEntry: Identifiable, Sendable {
    let url: URL
    /// Real basename on disk; every filesystem operation uses this or the URL.
    let name: String
    /// Ownership label (known conversation title) for per-task folders of the
    /// app-owned conversations root; display-only.
    var displayName: String? = nil
    let folder: Bool
    let openable: Bool
    var id: URL { url }

    // A localized display name may omit the extension.
    var isPDFOrCAD: Bool {
        switch WorkspaceTextPolicy.kind(forPath: url.lastPathComponent) {
        case .pdf, .cad: true
        default: false
        }
    }
}

// MARK: - Folder snapshot, identity, and guarded I/O

private struct MacWorkspaceFileIdentity: Equatable, Sendable {
    var device: UInt64
    var inode: UInt64
    var size: Int64
    var modifiedSeconds: Int64
    var modifiedNanoseconds: Int64
    var changedSeconds: Int64
    var changedNanoseconds: Int64

    init(_ info: stat) {
        device = UInt64(info.st_dev)
        inode = UInt64(info.st_ino)
        size = Int64(info.st_size)
        modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
        modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
        changedSeconds = Int64(info.st_ctimespec.tv_sec)
        changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
    }
}

private struct MacWorkspaceFolderSnapshot: Sendable {
    let entries: [MacWorkspaceFileEntry]
    let limited: Bool

    static let textLimit = 32 * 1024

    static func contains(_ directory: URL, in root: URL) -> Bool {
        directory.pathComponents.starts(with: root.pathComponents)
    }

    static func containsPhysicalDirectory(_ directory: URL, in root: URL) -> Bool {
        guard let physicalRoot = physicalPath(root.path), let physicalDirectory = physicalPath(directory.path) else {
            return false
        }
        return contains(URL(fileURLWithPath: physicalDirectory), in: URL(fileURLWithPath: physicalRoot))
    }

    /// Shared verified-open preamble: physical containment inside the root,
    /// the credential denylist, an `O_NOFOLLOW` regular-file descriptor, and
    /// `F_GETPATH` equivalence with the requested path. Returns the opened
    /// descriptor (caller closes it) and the canonical requested path.
    private static func openVerifiedRegularFile(_ url: URL, in root: URL) throws -> (Int32, String) {
        guard let rootPath = physicalPath(root.path), let requested = physicalPath(url.path),
              contains(URL(fileURLWithPath: requested), in: URL(fileURLWithPath: rootPath)),
              !BridgeAbsoluteFileRead.isSecretPath(requested) else { throw CocoaError(.fileReadNoPermission) }
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        var info = stat()
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              fcntl(descriptor, F_GETPATH, &path) == 0, let openedPath = path.withUnsafeBufferPointer({ buffer in
                  buffer.baseAddress.flatMap { String(validatingCString: $0) }
              }),
              physicalPath(openedPath) == requested else {
            close(descriptor)
            throw CocoaError(.fileReadNoPermission)
        }
        return (descriptor, requested)
    }

    /// Quote a bounded, nonempty text file through the same path as the editor.
    static func readPlainText(_ url: URL, in root: URL) throws -> String {
        let loaded = try readEditableText(url, in: root)
        guard !loaded.text.isEmpty else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return loaded.text
    }

    /// Loads editable text together with the on-disk revision identity used
    /// later for conflict rejection.
    static func readEditableText(_ url: URL, in root: URL) throws -> (text: String, identity: MacWorkspaceFileIdentity) {
        guard WorkspaceTextPolicy.isTextualPath(url.lastPathComponent) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        let (descriptor, _) = try openVerifiedRegularFile(url, in: root)
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        let limit = textLimit
        guard info.st_size <= limit else { throw MacWorkspaceFileEditError.tooLarge }
        let bytes = try file.read(upToCount: limit + 1) ?? Data()
        guard bytes.count <= limit, let text = WorkspaceTextPolicy.decodeUTF8(bytes) else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        var after = stat()
        guard bytes.count == info.st_size, fstat(descriptor, &after) == 0,
              MacWorkspaceFileIdentity(info) == MacWorkspaceFileIdentity(after) else {
            throw MacWorkspaceFileEditError.conflict
        }
        return (text, MacWorkspaceFileIdentity(info))
    }

    /// Stages the edited text as a temp file inside the pinned directory
    /// (`openat`/`O_NOFOLLOW` per component), fsyncs it, then publishes it
    /// under a unique, previously non-existing name with an exclusive
    /// `renameatx_np(RENAME_EXCL)` (hard-link fallback), so the original file
    /// is never replaced and no existing file can be clobbered. The published
    /// copy is re-opened through the pinned descriptor with `O_NONBLOCK` and
    /// verified against the written bytes; any divergence is a conflict.
    /// Returns the published name and its on-disk identity.
    static func saveEditCopy(_ text: String, in directory: URL, root: URL,
                             baseName: String, publication: MacFileCopyPublication? = nil,
                             published: (String) -> Void = { _ in },
                             allowParent: (stat) -> Bool = { _ in true }) throws -> (name: String, identity: MacWorkspaceFileIdentity) {
        let stage = try stageText(text, in: directory, root: root, allowParent: allowParent)
        defer { stage.close() }
        try stage.write()
        return try publishText(stage, baseName: baseName, publication: publication, published: published)
    }

    // The caller owns both descriptors until the write has finished. An Office
    // export returns to the main actor before attempting the exclusive rename.
    struct TextStage: Sendable {
        let dirfd: Int32
        let fd: Int32
        let tempName: String
        let data: Data

        func write() throws {
            let bytes = [UInt8](data)
            var offset = 0
            var writeFailed = false
            while offset < bytes.count {
                let written = bytes[offset...].withUnsafeBytes { raw in
                    Darwin.write(fd, raw.baseAddress!, raw.count)
                }
                if written <= 0 { writeFailed = true; break }
                offset += written
            }
            let syncOK = !writeFailed && fsync(fd) == 0
            guard syncOK else { throw CocoaError(.fileWriteUnknown) }
        }

        func removeTemporaryName() {
            var named = stat(), staged = stat()
            if fstat(fd, &staged) == 0, fstatat(dirfd, tempName, &named, AT_SYMLINK_NOFOLLOW) == 0,
               staged.st_dev == named.st_dev, staged.st_ino == named.st_ino {
                unlinkat(dirfd, tempName, 0)
            }
        }

        func close() {
            removeTemporaryName()
            Darwin.close(fd)
            Darwin.close(dirfd)
        }
    }

    static func stageText(_ text: String, in directory: URL, root: URL,
                          allowParent: (stat) -> Bool = { _ in true }) throws -> TextStage {
        guard let data = text.data(using: .utf8), data.count <= textLimit, !data.contains(0) else {
            throw MacWorkspaceFileEditError.tooLarge
        }
        let dirfd = try openPinnedDirectory(directory, in: root)
        var parent = stat()
        guard fstat(dirfd, &parent) == 0, allowParent(parent) else {
            Darwin.close(dirfd)
            throw MacWorkspaceFileEditError.conflict
        }
        let tempName = ".floe-edit-\(UUID().uuidString).tmp"
        let fd = openat(dirfd, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { Darwin.close(dirfd); throw CocoaError(.fileWriteNoPermission) }
        return TextStage(dirfd: dirfd, fd: fd, tempName: tempName, data: data)
    }

    static func publishText(_ stage: TextStage, baseName: String, publication: MacFileCopyPublication? = nil,
                            validate: () throws -> Void = {},
                            published: (String) -> Void = { _ in }) throws -> (name: String, identity: MacWorkspaceFileIdentity) {
        let dirfd = stage.dirfd
        let data = stage.data
        var staged = stat()
        // Check the staged bytes as well as the name before making them visible.
        let checkFD = openat(dirfd, stage.tempName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard checkFD >= 0 else { throw MacWorkspaceFileEditError.vanished }
        let check = FileHandle(fileDescriptor: checkFD, closeOnDealloc: true)
        var readable = stat()
        guard fstat(stage.fd, &staged) == 0, fstat(checkFD, &readable) == 0,
              staged.st_dev == readable.st_dev, staged.st_ino == readable.st_ino,
              staged.st_size == data.count, staged.st_nlink == 1,
              try (check.read(upToCount: textLimit + 1) ?? Data()) == data else {
            throw MacWorkspaceFileEditError.conflict
        }
        let verified = staged
        let validateStage: @Sendable () throws -> Void = {
            var live = stat()
            guard fstat(stage.fd, &live) == 0, MacWorkspaceFileIdentity(live) == MacWorkspaceFileIdentity(verified),
                  matches(verified, named: stage.tempName, in: dirfd) else { throw MacWorkspaceFileEditError.conflict }
        }
        let name = try publishTemporaryCopy(stage.tempName, baseName: baseName, directory: dirfd,
                                            publication: publication, validateStage: validateStage, validate: validate)
        published(name)
        stage.removeTemporaryName() // hard-link fallback still has the staging name
        let verifyFD = openat(dirfd, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard verifyFD >= 0 else { throw MacWorkspaceFileEditError.vanished }
        let verify = FileHandle(fileDescriptor: verifyFD, closeOnDealloc: true)
        var finalInfo = stat()
        guard fstat(verifyFD, &finalInfo) == 0, finalInfo.st_mode & S_IFMT == S_IFREG,
              finalInfo.st_dev == staged.st_dev, finalInfo.st_ino == staged.st_ino, finalInfo.st_size == data.count,
              try (verify.read(upToCount: textLimit + 1) ?? Data()) == data,
              matches(finalInfo, named: name, in: dirfd) else {
            throw MacWorkspaceFileEditError.conflict
        }
        return (name, MacWorkspaceFileIdentity(finalInfo))
    }

    /// Atomically replaces the contents of the tracked file while keeping
    /// its name and parent directory, preserving the metadata (mode, ACLs,
    /// extended attributes) of the opened revision.
    ///
    /// Mirrors the proven `MacAgentWorkspaceReplaceTextTool` exchange. The
    /// revision the editor opened is re-opened `O_NOFOLLOW` through the
    /// pinned descriptor and locked `flock(LOCK_EX | LOCK_NB)`; its device/
    /// inode/size/timestamps must still equal the identity captured at open,
    /// otherwise the save is rejected as `.conflict` and the file is never
    /// touched. The edited bytes are staged as an exclusive temp file inside
    /// the pinned directory carrying the original's metadata
    /// (`fcopyfile(COPYFILE_METADATA)`), fsynced and verified. After
    /// re-validating the pinned parent and both names, the staged file and
    /// the tracked file are exchanged with `renameatx_np(RENAME_SWAP)` —
    /// never a plain rename, which could overwrite a distinct inode a
    /// concurrent editor swapped into the path. The displaced entry lands at
    /// the temp name and is validated against the original identity, and the
    /// still-open original descriptor is re-read, so both a path replacement
    /// and an in-place write inside the window are observed; either triggers
    /// a guarded swap-back that restores whatever occupied the path, and the
    /// save fails closed as `.conflict`. Filesystems without exchange support
    /// fail closed as `.unsupported` ("Save a Copy" remains available there).
    /// Only after every check does the displaced original get unlinked, and
    /// the published identity is returned.
    static func saveEditInPlace(_ text: String, fileName: String, in directory: URL, root: URL,
                                expected baseline: MacWorkspaceFileIdentity) throws -> MacWorkspaceFileIdentity {
        let limit = textLimit
        guard let data = text.data(using: .utf8), data.count <= limit, !data.contains(0) else {
            throw MacWorkspaceFileEditError.tooLarge
        }
        let dirfd = try openPinnedDirectory(directory, in: root)
        defer { Darwin.close(dirfd) }
        guard let directoryPath = physicalPath(directory.path) else {
            throw CocoaError(.fileReadNoPermission)
        }

        // 1) Open and exclusively lock the tracked revision; it must still be
        //    the revision the editor opened.
        let originalFD = openat(dirfd, fileName, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard originalFD >= 0 else {
            if errno == ENOENT { throw MacWorkspaceFileEditError.vanished }
            throw CocoaError(.fileReadNoPermission)
        }
        defer { Darwin.close(originalFD) }
        guard flock(originalFD, LOCK_EX | LOCK_NB) == 0 else {
            throw MacWorkspaceFileEditError.locked
        }
        var originalInfo = stat()
        guard fstat(originalFD, &originalInfo) == 0, originalInfo.st_mode & S_IFMT == S_IFREG else {
            throw MacWorkspaceFileEditError.vanished
        }
        guard originalInfo.st_mode & (S_ISUID | S_ISGID) == 0 else {
            throw CocoaError(.fileReadNoPermission)
        }
        guard MacWorkspaceFileIdentity(originalInfo) == baseline else {
            throw MacWorkspaceFileEditError.conflict
        }
        let originalBytes = try readAll(originalFD, limit: limit)

        // 2) Stage the edited bytes beside the original with its metadata.
        let tempName = ".floe-edit-\(UUID().uuidString).tmp"
        let stagedFD = openat(dirfd, tempName, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard stagedFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        var stagedInfo = stat()
        guard fstat(stagedFD, &stagedInfo) == 0 else {
            Darwin.close(stagedFD)
            unlinkat(dirfd, tempName, 0)
            throw CocoaError(.fileWriteUnknown)
        }
        defer {
            // Unlink only the inode we staged: after a successful exchange
            // this name holds the displaced original (removed explicitly
            // below), and after a failed or restored exchange it may hold a
            // concurrent writer's entry, which must be kept.
            if matches(stagedInfo, named: tempName, in: dirfd) {
                unlinkat(dirfd, tempName, 0)
            }
            Darwin.close(stagedFD)
        }
        guard fcopyfile(originalFD, stagedFD, nil, copyfile_flags_t(COPYFILE_METADATA)) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        try writeAll(stagedFD, bytes: [UInt8](data))
        guard fsync(stagedFD) == 0, try readAll(stagedFD, limit: limit) == data else {
            throw CocoaError(.fileWriteUnknown)
        }

        // 3) Re-validate the pinned parent, both names and the open revision
        //    immediately before the exchange.
        var heldParent = stat(), currentParent = stat()
        guard fstat(dirfd, &heldParent) == 0, stat(directoryPath, &currentParent) == 0,
              heldParent.st_dev == currentParent.st_dev, heldParent.st_ino == currentParent.st_ino,
              matches(originalInfo, named: fileName, in: dirfd),
              matches(stagedInfo, named: tempName, in: dirfd),
              try readAll(originalFD, limit: limit) == originalBytes else {
            throw MacWorkspaceFileEditError.conflict
        }

        // 4) Atomic exchange; fail closed when the filesystem cannot swap.
        guard renameatx_np(dirfd, tempName, dirfd, fileName, UInt32(RENAME_SWAP)) == 0 else {
            if errno == ENOTSUP || errno == EOPNOTSUPP { throw MacWorkspaceFileEditError.unsupported }
            throw CocoaError(.fileWriteNoPermission)
        }

        // 5) The target must now hold the staged inode and the temp name the
        //    original; anything else means a concurrent writer displaced the
        //    tracked revision, in which case the path is handed back.
        var displaced = stat()
        let foundDisplaced = fstatat(dirfd, tempName, &displaced, AT_SYMLINK_NOFOLLOW) == 0
        guard matches(stagedInfo, named: fileName, in: dirfd),
              matches(originalInfo, named: tempName, in: dirfd),
              (try? readAll(originalFD, limit: limit)) == originalBytes else {
            if foundDisplaced,
               matches(stagedInfo, named: fileName, in: dirfd),
               matches(displaced, named: tempName, in: dirfd),
               renameatx_np(dirfd, tempName, dirfd, fileName, UInt32(RENAME_SWAP)) == 0 {
                // The path again holds whatever displaced our revision; only
                // our staged bytes remain at the temp name, and the defer
                // above unlinks exactly those.
                throw MacWorkspaceFileEditError.conflict
            }
            throw MacWorkspaceFileEditError.conflict
        }

        // 6) Durability, then remove the displaced original — only while it
        //    is still the exact revision we opened — and report the new
        //    identity.
        guard fsync(dirfd) == 0,
              (try? readAll(stagedFD, limit: limit)) == data,
              matches(stagedInfo, named: fileName, in: dirfd) else {
            throw MacWorkspaceFileEditError.conflict
        }
        if matches(originalInfo, named: tempName, in: dirfd) {
            unlinkat(dirfd, tempName, 0)
        }
        var published = stat()
        guard fstatat(dirfd, fileName, &published, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw MacWorkspaceFileEditError.vanished
        }
        return MacWorkspaceFileIdentity(published)
    }

    /// Reads exactly the bytes of a regular-file descriptor, refusing to
    /// exceed `limit`. Offset-free (`pread`), so it stays correct when the
    /// descriptor is shared with verification reads.
    private static func readAll(_ descriptor: Int32, limit: Int) throws -> Data {
        var bytes: [UInt8] = []
        var offset: off_t = 0
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        while true {
            let count = chunk.withUnsafeMutableBytes { raw in
                Darwin.pread(descriptor, raw.baseAddress!, raw.count, offset)
            }
            if count < 0 && errno == EINTR { continue }
            guard count >= 0 else { throw CocoaError(.fileReadUnknown) }
            if count == 0 { break }
            bytes.append(contentsOf: chunk[0..<count])
            offset += off_t(count)
            guard bytes.count <= limit else { throw MacWorkspaceFileEditError.tooLarge }
        }
        return Data(bytes)
    }

    /// Writes every byte at the descriptor's start (offset-free `pwrite`).
    private static func writeAll(_ descriptor: Int32, bytes: [UInt8]) throws {
        var offset = 0
        while offset < bytes.count {
            let written = bytes[offset...].withUnsafeBytes { raw in
                Darwin.pwrite(descriptor, raw.baseAddress!, raw.count, off_t(offset))
            }
            if written <= 0 { throw CocoaError(.fileWriteUnknown) }
            offset += written
        }
    }

    /// Identity-plus-shape check for a name inside the pinned directory:
    /// same device/inode, exactly one link and still a regular file. The
    /// single-link requirement makes multi-link files fail closed instead of
    /// letting an exchange detach a shared inode.
    private static func matches(_ expected: stat, named name: String, in parent: Int32) -> Bool {
        var actual = stat()
        return fstatat(parent, name, &actual, AT_SYMLINK_NOFOLLOW) == 0
            && actual.st_dev == expected.st_dev && actual.st_ino == expected.st_ino
            && actual.st_nlink == 1 && actual.st_mode & S_IFMT == S_IFREG
    }

    private static func publishTemporaryCopy(_ tempName: String, baseName: String, directory: Int32,
                                             publication: MacFileCopyPublication? = nil,
                                             validateStage: @Sendable () throws -> Void = {},
                                             validate: () throws -> Void = {}) throws -> String {
        let base = (baseName as NSString).deletingPathExtension
        let ext = (baseName as NSString).pathExtension
        for attempt in 0..<100 {
            let name = attempt == 0 ? baseName
                : (ext.isEmpty ? "\(base) \(attempt + 1)" : "\(base) \(attempt + 1).\(ext)")
            if publication == nil { try validateStage() }
            try validate()
            let code = try MacFileCopyPublication.attempt(publication) {
                if publication != nil { try validateStage() }
                return renameatx_np(directory, tempName, directory, name, UInt32(RENAME_EXCL))
            }
            if code == 0 { return name }
            if code == EEXIST { continue }
            if code == ENOTSUP {
                if publication == nil { try validateStage() }
                try validate()
                let linked = try MacFileCopyPublication.attempt(publication) {
                    if publication != nil { try validateStage() }
                    return linkat(directory, tempName, directory, name, 0)
                }
                if linked == 0 { return name }
                if linked == EEXIST { continue }
            }
            throw CocoaError(.fileWriteNoPermission)
        }
        throw CocoaError(.fileWriteFileExists)
    }

    /// Copies `source` into `directory` (which must be contained in `root`)
    /// through the same pinned-directory descriptor as edit saves. The source
    /// is opened `O_NOFOLLOW` and its real opened path is checked with
    /// `F_GETPATH` against the credential denylist. Bytes are staged through
    /// an exclusive temporary file and published without overwriting.
    @discardableResult
    static func importFile(_ source: URL, into directory: URL, in root: URL) throws -> String {
        let dirfd = try openPinnedDirectory(directory, in: root)
        defer { Darwin.close(dirfd) }
        let srcFD = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard srcFD >= 0 else { throw CocoaError(.fileReadNoPermission) }
        defer { Darwin.close(srcFD) }
        var srcInfo = stat()
        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fstat(srcFD, &srcInfo) == 0, srcInfo.st_mode & S_IFMT == S_IFREG,
              fcntl(srcFD, F_GETPATH, &pathBuffer) == 0,
              let openedPath = pathBuffer.withUnsafeBufferPointer({ buffer in
                  buffer.baseAddress.flatMap { String(validatingCString: $0) }
              }),
              let physical = physicalPath(openedPath),
              !BridgeAbsoluteFileRead.isSecretPath(physical) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let tempName = ".floe-import-\(UUID().uuidString).tmp"
        let dstFD = openat(dirfd, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard dstFD >= 0 else { throw CocoaError(.fileWriteNoPermission) }
        defer {
            Darwin.close(dstFD)
            unlinkat(dirfd, tempName, 0)
        }

        var copied: Int64 = 0
        var buffer = [UInt8](repeating: 0, count: 256 * 1024)
        while true {
            try Task.checkCancellation()
            let readCount = buffer.withUnsafeMutableBytes { raw in
                Darwin.read(srcFD, raw.baseAddress!, raw.count)
            }
            if readCount < 0 && errno == EINTR { continue }
            guard readCount >= 0 else { throw CocoaError(.fileReadUnknown) }
            if readCount == 0 { break }
            copied += Int64(readCount)
            guard copied <= srcInfo.st_size else { throw MacWorkspaceFileEditError.conflict }
            var writtenTotal = 0
            while writtenTotal < readCount {
                let written = buffer[writtenTotal..<readCount].withUnsafeBytes { raw in
                    Darwin.write(dstFD, raw.baseAddress!, raw.count)
                }
                if written < 0 && errno == EINTR { continue }
                guard written > 0 else { throw CocoaError(.fileWriteUnknown) }
                writtenTotal += written
            }
        }
        var finalSource = stat()
        guard fstat(srcFD, &finalSource) == 0, copied == srcInfo.st_size,
              MacWorkspaceFileIdentity(finalSource) == MacWorkspaceFileIdentity(srcInfo) else {
            throw MacWorkspaceFileEditError.conflict
        }
        guard fchmod(dstFD, srcInfo.st_mode & 0o777) == 0, fsync(dstFD) == 0 else {
            throw CocoaError(.fileWriteUnknown)
        }
        return try publishTemporaryCopy(tempName, baseName: source.lastPathComponent, directory: dirfd)
    }

    /// Opens `directory` — which must be contained in `root` and free of
    /// symlinks itself — by walking each path component from `/` with
    /// `openat(O_DIRECTORY | O_NOFOLLOW)`, verifying the device/inode of the
    /// pinned descriptor against the canonical path at each boundary, so no
    /// component can be swapped for a link after verification. The caller
    /// owns the returned descriptor.
    private static func openPinnedDirectory(_ directory: URL, in root: URL) throws -> Int32 {
        guard let rootPath = physicalPath(root.path), let directoryPath = physicalPath(directory.path) else {
            throw CocoaError(.fileReadNoPermission)
        }
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        var descriptor = Darwin.open("/", flags)
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        for component in rootPath.split(separator: "/") {
            let child = openat(descriptor, String(component), flags)
            Darwin.close(descriptor)
            guard child >= 0 else { throw CocoaError(.fileReadNoPermission) }
            descriptor = child
        }
        var expectedRoot = stat(), pinnedRoot = stat()
        guard stat(rootPath, &expectedRoot) == 0, fstat(descriptor, &pinnedRoot) == 0,
              pinnedRoot.st_dev == expectedRoot.st_dev, pinnedRoot.st_ino == expectedRoot.st_ino else {
            Darwin.close(descriptor)
            throw CocoaError(.fileReadNoPermission)
        }
        let rootComponents = rootPath.split(separator: "/").map(String.init)
        let directoryComponents = directoryPath.split(separator: "/").map(String.init)
        guard directoryComponents.count >= rootComponents.count,
              Array(directoryComponents.prefix(rootComponents.count)) == rootComponents else {
            Darwin.close(descriptor)
            throw CocoaError(.fileReadNoPermission)
        }
        for component in directoryComponents.dropFirst(rootComponents.count) {
            let child = openat(descriptor, component, flags)
            Darwin.close(descriptor)
            guard child >= 0 else { throw CocoaError(.fileReadNoPermission) }
            descriptor = child
        }
        var expectedDirectory = stat(), pinnedDirectory = stat()
        guard stat(directoryPath, &expectedDirectory) == 0, fstat(descriptor, &pinnedDirectory) == 0,
              pinnedDirectory.st_dev == expectedDirectory.st_dev,
              pinnedDirectory.st_ino == expectedDirectory.st_ino else {
            Darwin.close(descriptor)
            throw CocoaError(.fileReadNoPermission)
        }
        return descriptor
    }

    static func identity(of url: URL, in root: URL, singleLink: Bool = false) throws -> MacWorkspaceFileIdentity {
        let (descriptor, _) = try openVerifiedRegularFile(url, in: root)
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, !singleLink || info.st_nlink == 1 else {
            throw MacWorkspaceFileEditError.vanished
        }
        return MacWorkspaceFileIdentity(info)
    }

    /// Attachment/drag-out eligibility: a regular file, no symlinks, inside
    /// the granted root, and not credential material.
    static func canReference(_ url: URL, in root: URL) -> Bool {
        guard let rootPath = physicalPath(root.path),
              let target = physicalPath(url.resolvingSymlinksInPath().standardizedFileURL.path),
              contains(URL(fileURLWithPath: target), in: URL(fileURLWithPath: rootPath)),
              !BridgeAbsoluteFileRead.isSecretPath(target) else { return false }
        guard let values = try? URL(fileURLWithPath: target).resourceValues(forKeys: [.isRegularFileKey]),
              values.isRegularFile == true else { return false }
        return true
    }

    private static func physicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(validatingCString: resolved)
    }

    static func read(_ directory: URL, in root: URL, ownershipLabels: [String: String] = [:]) throws -> Self {
        guard containsPhysicalDirectory(directory, in: root),
              FileManager.default.isReadableFile(atPath: directory.path),
              try directory.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw CocoaError(.fileReadNoPermission)
        }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .isSymbolicLinkKey, .isAliasFileKey,
                                         .isRegularFileKey, .localizedNameKey]
        var enumerationError: (any Error)?
        guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles, .skipsPackageDescendants, .skipsSubdirectoryDescendants],
                errorHandler: { _, error in enumerationError = error; return false }) else {
            throw CocoaError(.fileReadUnknown)
        }
        var entries: [MacWorkspaceFileEntry] = []
        var limited = false
        let showOwnership = !ownershipLabels.isEmpty && directory.standardizedFileURL == root.standardizedFileURL
        for (index, item) in enumerator.enumerated() {
            try Task.checkCancellation()
            guard index < 2_000 else { limited = true; break }
            guard let url = item as? URL, let values = try? url.resourceValues(forKeys: keys) else { continue }
            let real = values.isSymbolicLink == false && values.isAliasFile == false
            let isFolder = real && values.isDirectory == true && values.isPackage != true
            let name = values.localizedName ?? url.lastPathComponent
            // FileManager can return a different spelling of the same parent.
            // Keep immediate children under the directory the browser verified.
            let childURL = directory.appendingPathComponent(url.lastPathComponent, isDirectory: values.isDirectory == true)
            // Ownership labels apply only to the immediate folders of the
            // app-owned conversations root itself, never inside them. Keys
            // are real basenames (per-task UUIDs), not localized names.
            let ownership = showOwnership && isFolder ? ownershipLabels[url.lastPathComponent] : nil
            entries.append(MacWorkspaceFileEntry(url: childURL, name: name, displayName: ownership,
                                                 folder: isFolder,
                                                 openable: real && values.isRegularFile == true))
        }
        if let enumerationError { throw enumerationError }
        entries.sort {
            if $0.folder != $1.folder { return $0.folder }
            let left = $0.displayName ?? $0.name, right = $1.displayName ?? $1.name
            return left.localizedStandardCompare(right) == .orderedAscending
        }
        return Self(entries: entries, limited: limited)
    }
}

#if FLOE_MAC_HOST_SMOKE
// MARK: - Synthetic edit checks

/// Bounded, host-free checks for the workspace file editor. Every check
/// creates a unique temporary root under the system temporary directory,
/// exercises one save path through the same pinned-descriptor primitives the
/// view uses, and removes the fixture on return. Nothing outside the fixture
/// root is read or written, so the checks are safe to run from any smoke
/// host, including `FLOE_MAC_HOST_SMOKE` builds.
enum MacWorkspaceFileEditingSmoke {
    /// Runs the save, conflict and save-a-copy checks and returns one
    /// failure description per broken invariant; an empty array means every
    /// check passed. Purely synchronous; no window, device or network.
    static func runSyntheticChecks() -> [String] {
        var failures: [String] = []
        checkInPlaceSave(&failures)
        checkConflictPreservesOriginal(&failures)
        checkSaveCopy(&failures)
        checkSharedTextPolicy(&failures)
        return failures
    }

    private static func checkSharedTextPolicy(_ failures: inout [String]) {
        do {
            let root = try makeFixtureRoot("shared-text-policy")
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("handoff.floetext")
            let original = Data("\u{FEFF}original\n".utf8)
            try original.write(to: file, options: .withoutOverwriting)
            let loaded = try MacWorkspaceFolderSnapshot.readEditableText(file, in: root)
            let quoted = try MacWorkspaceFolderSnapshot.readPlainText(file, in: root)
            guard Data(loaded.text.utf8) == original, quoted == loaded.text else {
                failures.append("shared-text-policy: the reader changed the UTF-8 text")
                return
            }
            let edited = loaded.text + "edited\n"
            _ = try MacWorkspaceFolderSnapshot.saveEditInPlace(edited, fileName: file.lastPathComponent,
                in: root, root: root, expected: loaded.identity)
            guard try Data(contentsOf: file) == Data(edited.utf8) else {
                failures.append("shared-text-policy: saving changed the UTF-8 byte order mark")
                return
            }
            let pdf = root.appendingPathComponent("document.pdf")
            try original.write(to: pdf, options: .withoutOverwriting)
            do {
                _ = try MacWorkspaceFolderSnapshot.readEditableText(pdf, in: root)
                failures.append("shared-text-policy: a PDF was accepted by the text editor")
            } catch let error as CocoaError where error.code == .fileReadInapplicableStringEncoding {
            }
        } catch {
            failures.append("shared-text-policy: \(error.localizedDescription)")
        }
    }

    private static func makeFixtureRoot(_ label: String) throws -> URL {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("floe-edit-smoke-\(label).XXXXXX", isDirectory: true)
        var template = Array(base.path.utf8CString)
        let root = template.withUnsafeMutableBufferPointer { buffer -> URL? in
            mkdtemp(buffer.baseAddress).map { URL(fileURLWithPath: String(cString: $0), isDirectory: true) }
        }
        guard let root else { throw CocoaError(.fileWriteUnknown) }
        return root
    }

    private static func permissions(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
            .flatMap { $0?.intValue } ?? -1
    }

    /// Command-S path: content lands at the same path, declared UNIX
    /// permissions survive, the new baseline matches a fresh read, and a
    /// save attempted against the stale baseline is rejected as a conflict
    /// without touching the file.
    private static func checkInPlaceSave(_ failures: inout [String]) {
        let label = "save"
        do {
            let root = try makeFixtureRoot(label)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("note.txt")
            try Data("hello\n".utf8).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
            let loaded = try MacWorkspaceFolderSnapshot.readEditableText(file, in: root)
            guard loaded.text == "hello\n" else {
                failures.append("\(label): initial read returned \(loaded.text.debugDescription)")
                return
            }
            let identity = try MacWorkspaceFolderSnapshot.saveEditInPlace(
                "world\n", fileName: "note.txt", in: root, root: root, expected: loaded.identity)
            guard String(data: try Data(contentsOf: file), encoding: .utf8) == "world\n" else {
                failures.append("\(label): in-place save did not update the file contents")
                return
            }
            guard permissions(of: file) == 0o640 else {
                failures.append("\(label): declared permissions not preserved (got \(String(permissions(of: file), radix: 8)))")
                return
            }
            let reloaded = try MacWorkspaceFolderSnapshot.readEditableText(file, in: root)
            guard reloaded.text == "world\n", reloaded.identity == identity else {
                failures.append("\(label): post-save baseline does not match a fresh read")
                return
            }
            let residue = try FileManager.default.contentsOfDirectory(atPath: root.path)
            guard residue == ["note.txt"] else {
                failures.append("\(label): successful save left residue \(residue)")
                return
            }
            do {
                _ = try MacWorkspaceFolderSnapshot.saveEditInPlace(
                    "again\n", fileName: "note.txt", in: root, root: root, expected: loaded.identity)
                failures.append("\(label): stale baseline was accepted")
            } catch MacWorkspaceFileEditError.conflict {
                // Expected: the on-disk revision no longer matches.
            }
            guard String(data: try Data(contentsOf: file), encoding: .utf8) == "world\n" else {
                failures.append("\(label): rejected stale save still modified the file")
                return
            }
        } catch {
            failures.append("\(label): \(error.localizedDescription)")
        }
    }

    /// Both conflict shapes — an atomic replace (new inode) and an in-place
    /// append (same inode) — are rejected, leave the external content on
    /// disk, and the caller can still read the on-disk revision to reload.
    private static func checkConflictPreservesOriginal(_ failures: inout [String]) {
        // Path replacement: external writer swaps the file (new inode).
        do {
            let label = "conflict-replace"
            let root = try makeFixtureRoot(label)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("note.txt")
            try Data("v1\n".utf8).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
            let loaded = try MacWorkspaceFolderSnapshot.readEditableText(file, in: root)
            try Data("v2\n".utf8).write(to: file, options: .atomic)
            do {
                _ = try MacWorkspaceFolderSnapshot.saveEditInPlace(
                    "mine\n", fileName: "note.txt", in: root, root: root, expected: loaded.identity)
                failures.append("\(label): save succeeded despite a replaced path")
            } catch MacWorkspaceFileEditError.conflict {
            } catch {
                failures.append("\(label): unexpected error \(error.localizedDescription)")
            }
            guard String(data: try Data(contentsOf: file), encoding: .utf8) == "v2\n" else {
                failures.append("\(label): external content was not preserved")
                return
            }
            let onDisk = try MacWorkspaceFolderSnapshot.readEditableText(file, in: root)
            guard onDisk.text == "v2\n" else {
                failures.append("\(label): on-disk revision is not readable for a reload")
                return
            }
        } catch {
            failures.append("conflict-replace: \(error.localizedDescription)")
        }
        // In-place external append: same inode, new mtime/size/ctime.
        do {
            let label = "conflict-append"
            let root = try makeFixtureRoot(label)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("note.txt")
            try Data("a\n".utf8).write(to: file, options: .withoutOverwriting)
            let loaded = try MacWorkspaceFolderSnapshot.readEditableText(file, in: root)
            let handle = try FileHandle(forWritingTo: file)
            handle.seekToEndOfFile()
            handle.write(Data("b\n".utf8))
            try handle.close()
            do {
                _ = try MacWorkspaceFolderSnapshot.saveEditInPlace(
                    "mine\n", fileName: "note.txt", in: root, root: root, expected: loaded.identity)
                failures.append("\(label): save succeeded despite an in-place external write")
            } catch MacWorkspaceFileEditError.conflict {
            } catch {
                failures.append("\(label): unexpected error \(error.localizedDescription)")
            }
            guard String(data: try Data(contentsOf: file), encoding: .utf8) == "a\nb\n" else {
                failures.append("\(label): in-place external write was overwritten")
                return
            }
        } catch {
            failures.append("conflict-append: \(error.localizedDescription)")
        }
    }

    /// Save a Copy keeps publishing under a fresh name without touching the
    /// opened file; the published copy carries the existing 0o600 staging
    /// mode (documented behavior of this action).
    private static func checkSaveCopy(_ failures: inout [String]) {
        let label = "copy"
        do {
            let root = try makeFixtureRoot(label)
            defer { try? FileManager.default.removeItem(at: root) }
            let file = root.appendingPathComponent("note.txt")
            try Data("original\n".utf8).write(to: file, options: .withoutOverwriting)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            _ = try MacWorkspaceFolderSnapshot.readEditableText(file, in: root)
            let first = try MacWorkspaceFolderSnapshot.saveEditCopy(
                "edited\n", in: root, root: root, baseName: "note.txt")
            guard first.name != "note.txt" else {
                failures.append("\(label): copy was not published under a fresh name")
                return
            }
            let firstURL = URL(fileURLWithPath: root.path).appendingPathComponent(first.name)
            guard String(data: try Data(contentsOf: file), encoding: .utf8) == "original\n" else {
                failures.append("\(label): save-a-copy modified the opened file")
                return
            }
            guard String(data: try Data(contentsOf: firstURL), encoding: .utf8) == "edited\n",
                  permissions(of: firstURL) == 0o600 else {
                failures.append("\(label): published copy content or mode is wrong")
                return
            }
            let second = try MacWorkspaceFolderSnapshot.saveEditCopy(
                "edited again\n", in: root, root: root, baseName: "note.txt")
            guard second.name != first.name else {
                failures.append("\(label): second copy reused the first name")
                return
            }
            let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
            guard names.filter({ $0.hasPrefix("note") }).count == 3 else {
                failures.append("\(label): expected original plus two copies, got \(names)")
                return
            }
        } catch {
            failures.append("\(label): \(error.localizedDescription)")
        }
    }
}

#endif

struct MacWorkspaceQuickLook: NSViewRepresentable {
    let url: URL
    var unavailableMessage: String? = nil

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        if let view = QLPreviewView(frame: .zero, style: .normal) {
            container.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                view.topAnchor.constraint(equalTo: container.topAnchor),
                view.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            ])
        } else if let unavailableMessage {
            let label = NSTextField(wrappingLabelWithString: unavailableMessage)
            label.alignment = .center
            label.textColor = .secondaryLabelColor
            label.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 8),
                label.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                label.centerYAnchor.constraint(equalTo: container.centerYAnchor),
            ])
        }
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        if let view = container.subviews.first as? QLPreviewView {
            view.previewItem = url as NSURL
        } else if let label = container.subviews.first as? NSTextField, let unavailableMessage {
            label.stringValue = unavailableMessage
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

private struct FileActionSheet: View {
    let title: String
    let previousName: String
    let trashName: String?
    let confirm: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var name: String

    init(title: String, initial: String, trashName: String?, confirm: @escaping (String) -> Void) {
        self.title = title
        previousName = initial
        self.trashName = trashName
        self.confirm = confirm
        _name = State(initialValue: initial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: title).font(.headline)
            if let trashName {
                Text(verbatim: trashName).lineLimit(2)
            } else {
                TextField(MacPermissionsText.t("名称", "Name"), text: $name)
                    .focused($focused)
                    .accessibilityIdentifier("workspace.files.name")
            }
            HStack {
                Spacer()
                Button(MacPermissionsText.t("取消", "Cancel")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(title, role: trashName == nil ? nil : .destructive) {
                    dismiss()
                    confirm(name)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trashName == nil && (!MacWorkspaceFileOperations.validName(name) || name == previousName))
                .accessibilityIdentifier("workspace.files.confirmAction")
            }
        }
        .frame(width: 320)
        .padding(18)
        .onAppear { focused = trashName == nil }
    }
}

// MARK: - Office body editor surface

/// Structured editor for the visible fields of an iPad 425-aligned Office
/// projection. Word body/header/footer paragraphs, slide text and visible
/// workbook cells are editable; hidden sheets/rows/columns and speaker notes
/// are never surfaced or modified. All edits stay in memory until the host
/// publishes a separate, verified copy.
private struct MacWorkspaceOfficeEditorBody: View {
    let page: FloeMacOfficePage
    @Binding var values: [String: String]
    @Binding var cell: MacOfficeCellDraft
    let addCell: (MacOfficeCellDraft) -> Void
    let saving: Bool
    let canEdit: Bool

    @Environment(\.locale) private var locale
    @State private var filter = ""

    private enum Row: Identifiable {
        case section(String, Int)
        case field(OfficeEditableField)

        var id: String {
            switch self {
            case .section(let name, let index): return "section:\(index):\(name)"
            case .field(let field): return field.id
            }
        }
    }

    private var rows: [Row] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        let fields = page.fields.filter { field in
            query.isEmpty
                || field.label.localizedStandardContains(query)
                || field.section.localizedStandardContains(query)
                || (values[field.id] ?? field.text).localizedStandardContains(query)
        }
        var result: [Row] = []
        var lastSection: String?
        for field in fields {
            if field.section != lastSection {
                lastSection = field.section
                result.append(.section(field.section, result.count))
            }
            result.append(.field(field))
        }
        return result
    }

    private var editable: Bool { canEdit && !saving }

    var body: some View {
        VStack(spacing: 0) {
            if page.partial {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "eye.slash").foregroundStyle(.secondary)
                    Text(t("仅显示可见工作表、未隐藏的单元格与幻灯片正文；隐藏或超出上限的内容不会显示或修改。",
                           "Only visible sheets, unhidden cells and slide text are shown. Hidden or over-limit content is not displayed or modified."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                Divider()
            }
            if page.fields.count > 8 {
                TextField(t("筛选正文或单元格", "Filter Body or Cells"), text: $filter)
                    .textFieldStyle(.roundedBorder)
                    .padding(8)
                    .accessibilityIdentifier("workspace.files.officeFilter")
            }
            if page.fields.isEmpty && !(page.format == "xlsx" && !page.sheets.isEmpty) {
                ContentUnavailableView {
                    Label(t("没有可编辑的正文", "No Editable Body Text"), systemImage: "doc.text")
                } description: {
                    Text(t("此文档没有可读取的可见文本字段。你可以用外部应用打开原件进行完整编辑。",
                           "This document has no readable visible text fields. Open the original in an external app for full editing."))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(rows) { row in
                            switch row {
                            case .section(let name, _):
                                Text(verbatim: name)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                    .padding(.top, 4)
                            case .field(let field):
                                fieldEditor(field)
                            }
                        }
                        if page.format == "xlsx" && !page.sheets.isEmpty {
                            addCellSection
                        }
                    }
                    .padding(10)
                }
            }
        }
    }

    private func fieldEditor(_ field: OfficeEditableField) -> some View {
        let current = values[field.id] ?? field.text
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: field.label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if current != field.text {
                    Button(t("还原", "Revert")) { values[field.id] = field.text }
                        .buttonStyle(.borderless)
                        .font(.caption)
                        .disabled(!editable)
                }
            }
            TextField(field.label, text: Binding(
                get: { values[field.id] ?? field.text },
                set: { values[field.id] = $0 }
            ), axis: .vertical)
                .lineLimit(1...6)
                .textFieldStyle(.roundedBorder)
                .disabled(!editable)
                .accessibilityLabel("\(field.section) \(field.label)")
                .accessibilityIdentifier("workspace.files.officeField.\(field.id)")
        }
    }

    @ViewBuilder private var addCellSection: some View {
        Divider().padding(.top, 4)
        if !cell.expanded {
            Button(t("添加单元格…", "Add Cell…"), systemImage: "plus") {
                let sheet = cell.sheet.isEmpty ? (page.sheets.first?.part ?? "") : cell.sheet
                cell = MacOfficeCellDraft(sheet: sheet, expanded: true)
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .disabled(!editable)
            .accessibilityIdentifier("workspace.files.officeAddCell")
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text(t("在可见工作表中新建单元格", "Create a Cell in a Visible Sheet"))
                    .font(.caption.weight(.semibold))
                Picker(t("工作表", "Sheet"), selection: $cell.sheet) {
                    ForEach(page.sheets) { sheet in
                        Text(verbatim: sheet.name).tag(sheet.part)
                    }
                }
                .disabled(!editable)
                .accessibilityIdentifier("workspace.files.officeNewCellSheet")
                HStack(spacing: 8) {
                    TextField(t("单元格（如 B2）", "Cell (e.g. B2)"), text: $cell.reference)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 130)
                        .accessibilityIdentifier("workspace.files.officeNewCellRef")
                    TextField(t("内容", "Value"), text: $cell.value, axis: .vertical)
                        .lineLimit(1...3)
                        .textFieldStyle(.roundedBorder)
                        .accessibilityIdentifier("workspace.files.officeNewCellValue")
                }
                .disabled(!editable)
                if let reason = newCellRejection {
                    Text(verbatim: reason).font(.caption).foregroundStyle(.orange)
                } else {
                    Text(t("新单元格支持不含数字的文本、标准数字（如 120、1.5）或以 = 开头的公式。",
                           "New cells accept text without digits, standard numbers (such as 120 or 1.5), or formulas starting with =."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Spacer()
                    Button(t("取消新增", "Cancel New Cell")) {
                        cell = cell.closed()
                    }
                    .disabled(saving)
                    .accessibilityIdentifier("workspace.files.officeCancelAddCell")
                    Button(t("添加", "Add")) {
                        guard editable, cell.rejection(on: page, values: values) == nil else { return }
                        addCell(cell)
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!editable || cell.rejection(on: page, values: values) != nil)
                    .accessibilityIdentifier("workspace.files.officeConfirmAddCell")
                }
            }
            .controlSize(.small)
        }
    }

    private var newCellRejection: String? {
        guard let problem = cell.rejection(on: page, values: values) else { return nil }
        switch problem {
        case .missing:
            return cell.hasInput ? t("请输入单元格地址。", "Enter a cell reference.") : nil
        case .invalid:
            return t("请输入 A1 到 XFD1048576 之间的单元格地址。", "Enter a cell reference between A1 and XFD1048576.")
        case .hidden:
            return t("该单元格位于隐藏行、隐藏列或不可见工作表中，不能编辑。", "That cell is in a hidden row, hidden column, or non-visible sheet and can’t be edited.")
        case .duplicate:
            return t("该单元格已在上方列表中，请直接编辑。", "That cell is already listed above; edit it directly.")
        case .value:
            return t("请输入非空且不超过 65,536 字节的内容。", "Enter a non-empty value of at most 65,536 UTF-8 bytes.")
        }
    }

    private func t(_ chinese: String, _ english: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? chinese : english
    }
}

private struct MacEditorRecoveryRegistration: View {
    let text: URL?
    let office: URL?
    @State private var active: Set<URL> = []

    private func replace(_ urls: Set<URL>) {
        let registry = MacWorkspaceEditorRegistry.shared
        for file in active.subtracting(urls) { registry.didClose(file) }
        for file in urls.subtracting(active) { registry.didOpen(file) }
        active = urls
    }

    var body: some View {
        Color.clear.allowsHitTesting(false)
            .onChange(of: Set([text, office].compactMap { $0 }), initial: true) { _, next in replace(next) }
            .onDisappear { replace([]) }
    }
}
