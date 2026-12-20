// FloeApp — Receipt-backed run output file card.
//
// SPDX-License-Identifier: MPL-2.0
//
// The S3-D transport already seals a `RunOutputFile` receipt to the real
// run/call/tool and freezes its bytes under `RunOutputs/`. This view is the
// in-surface delivery for those receipts: a tool result stays findable after
// the diagnostic details collapse, and the row only becomes actionable after
// `RunOutputSnapshotStore` re-verifies the canonical snapshot (containment,
// plain file, exact size, streaming SHA-256) — never by trusting a path from
// tool text.
//
// Ownership: the card receives only the completion-critical tool-result
// payload it belongs to. It filters receipts by the event's own run, the
// persisted call id and tool name, and the runtime-sealed task binding
// (conversation). A receipt from another run/call/tool/task is never shown;
// global Get Run Files keeps its own, stricter notes/temporary exclusion.

#if canImport(SwiftUI) && (canImport(UIKit) || os(macOS))
import SwiftUI
import FloeCore
import FloeModels
import FloeTools
#if canImport(UIKit)
import FloeWorkspace
#endif

/// The trusted identity of the tool-result row that carries the receipts.
/// Values come from the persisted event envelope, never from model text.
struct RunOutputReceiptContext: Sendable, Hashable {
    /// The event's persisted run identity.
    var runID: UUID
    /// The owning conversation, when the surface can prove it. ThreadEventView
    /// may not know it; nil then relies on the runtime-sealed non-nil taskID.
    var conversationID: UUID?
    /// Persisted provider call id (`payload["id"]`).
    var callID: String?
    /// Persisted tool name (`payload["tool"]`).
    var toolName: String?
}

/// Which read-only surface a verified run-output row opens. A recognized
/// engineering format always uses the same controlled preview package as
/// workspace/IDE/files entries; everything else keeps Quick Look. The receipt
/// has already been identity- and digest-verified before this decision runs.
#if canImport(UIKit)
enum RunOutputPreviewRoute: Equatable {
    case engineering
    case text
    case quickLook
}

enum RunOutputPreviewRouting {
    static func route(for receipt: RunOutputFile) -> RunOutputPreviewRoute {
        if let kind = EngineeringPreviewKind.identify(receipt.displayName), kind != .unsupported { return .engineering }
        if RunOutputTextPreviewPolicy.supports(name: receipt.displayName, mimeType: receipt.mimeType) { return .text }
        return .quickLook
    }
}
#endif

/// Pure ownership gate for receipts rendered inside one tool-result row.
/// Kept separate from the view so the focused tests can exercise the exact
/// production predicate without rendering SwiftUI.
enum RunOutputReceiptGate {
    static func accepts(_ receipt: RunOutputFile, in context: RunOutputReceiptContext) -> Bool {
        guard receipt.role == .userFile,
              receipt.runID == context.runID,
              let callID = context.callID, !callID.isEmpty,
              let toolName = context.toolName, !toolName.isEmpty,
              receipt.producerCallID == callID,
              receipt.producerTool == toolName,
              // The runtime seal always writes the run's real task binding and
              // rejects a receipt that claims a different one. A missing task
              // is never adopted here.
              let taskID = receipt.taskID,
              // Canonical path for its own identity + stable identity derived
              // from (runID, callID, slot). A copied/foreign receipt fails.
              receipt.isCanonicalForCurrentRun,
              receipt.hasRuntimeConsistentIdentity else { return false }
        if let conversationID = context.conversationID, taskID != conversationID { return false }
        return true
    }

    static func accepted(_ receipts: [RunOutputFile],
                         in context: RunOutputReceiptContext) -> [RunOutputFile] {
        receipts.filter { accepts($0, in: context) }
    }

    static func accepted(encoded: String?, in context: RunOutputReceiptContext) -> [RunOutputFile] {
        guard let encoded, encoded.utf8.count <= 196_608,
              let receipts = try? JSONDecoder().decode([RunOutputFile].self, from: Data(encoded.utf8)) else { return [] }
        return accepted(receipts, in: context)
    }
}

#if canImport(UIKit)
/// Pure availability gate for the "Add to Current Project" card action.
/// Durable `.project` / local-target eligibility is re-resolved from SQLite
/// when the action runs; temporary sessions and uncertain calls never expose it.
enum RunOutputProjectImportPolicy {
    static func isAvailable(allowsProjectImport: Bool, isTemporary: Bool, taskID: UUID?) -> Bool {
        allowsProjectImport && !isTemporary && taskID != nil
    }
}
#endif

/// A compact list of verified run-owned files for one tool result. Rows are
/// intentionally independent of `isExpanded`: the result stays reachable
/// even when the tool's diagnostic evidence is collapsed.
struct RunOutputFilesCard: View {
    let receipts: [RunOutputFile]
    let context: RunOutputReceiptContext
    var allowsProjectImport: Bool = true

    var body: some View {
        let accepted = RunOutputReceiptGate.accepted(receipts, in: context)
        if !accepted.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(accepted) { receipt in
                    RunOutputFileView(receipt: receipt, context: context,
                                      allowsProjectImport: allowsProjectImport)
                }
            }
        }
    }
}

struct RunOutputImagePreviewRequest: Sendable, Hashable {
    let receipt: RunOutputFile
    let context: RunOutputReceiptContext
    var artifactRoot: URL? = nil
}

extension EnvironmentValues {
    @Entry var runOutputArtifactRoot: URL? = nil
}

/// One receipt row with a bounded inline bitmap when available. Thumbnail
/// verification is independent of the fresh check on every preview/share.
struct RunOutputFileView: View {
    let receipt: RunOutputFile
    let context: RunOutputReceiptContext
    var allowsProjectImport: Bool = true
    /// Test seam only: production resolves the real artifact root.
    var artifactRoot: URL? = nil
    @Environment(\.runOutputArtifactRoot) private var hostArtifactRoot
    #if canImport(UIKit)
    @Environment(\.chatInlineContentScope) private var inlineScope
    #endif

    @State private var state: VerificationState = .unverified
    @State private var pendingAction: PendingAction?
    @State private var presentation: Presentation?
    @State private var verificationGeneration = 0
    #if FLOE_MAC_HOST_SMOKE
    static var smokePreviewFrames: [String: CGRect] = [:]
    #endif
    #if canImport(UIKit)
    @State private var imagePreview: InlinePreview?

    private struct InlinePreview {
        let request: RunOutputImagePreviewRequest
        let image: UIImage
    }
    #endif

    private var imageRequest: RunOutputImagePreviewRequest {
        RunOutputImagePreviewRequest(receipt: receipt, context: context, artifactRoot: artifactRoot ?? hostArtifactRoot)
    }

    private struct ActionVerificationID: Hashable {
        let request: RunOutputImagePreviewRequest
        let generation: Int
    }

    private enum VerificationState: Equatable {
        case unverified
        case verifying
        case verified(URL)
        case failed
    }

    private enum PendingAction {
        case preview
        case systemPreview
        case share
        #if canImport(UIKit)
        case addToProject
        case spaceBridge
        #endif
    }

    private struct Presentation: Identifiable {
        enum Kind {
            case preview, share, engineering, text
            #if canImport(UIKit)
            case addToProject
            case spaceBridge
            #endif
        }
        let id = UUID()
        let url: URL
        let kind: Kind
    }

    #if canImport(UIKit)
    private var canAddToProject: Bool {
        RunOutputProjectImportPolicy.isAvailable(
            allowsProjectImport: allowsProjectImport,
            isTemporary: inlineScope?.isTemporary ?? false,
            taskID: context.conversationID ?? inlineScope?.conversationID ?? receipt.taskID)
    }
    #endif

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            #if canImport(UIKit)
            if let imagePreview, imagePreview.request == imageRequest {
                Button { activate(.preview) } label: {
                    Image(uiImage: imagePreview.image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: 250, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(ChatBilingualCatalog.localized(
                    key: "chat.run_output_file_view.preview",
                    en: "Preview \(receipt.displayName)",
                    zh: "预览 \(receipt.displayName)")))
            }
            #endif
            fileRow
        }
        #if canImport(UIKit)
        .task(id: imageRequest) {
            let request = imageRequest
            imagePreview = nil
            let preview = await RunOutputImagePreviewLoader.load(request)
            guard !Task.isCancelled, request == imageRequest else { return }
            if let preview, let image = UIImage(data: preview.pngData) {
                imagePreview = InlinePreview(request: preview.request, image: image)
            }
        }
        #endif
        .onChange(of: imageRequest) { _, _ in
            state = .unverified
            pendingAction = nil
            presentation = nil
        }
        .task(id: ActionVerificationID(request: imageRequest, generation: verificationGeneration)) {
            guard pendingAction != nil else { return }
            await verify()
        }
        .sheet(item: $presentation) { item in
            #if canImport(UIKit)
            switch item.kind {
            case .preview:
                NavigationStack {
                    QuickLookView(url: item.url)
                        .ignoresSafeArea(edges: .bottom)
                        .navigationTitle(receipt.displayName)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                if receipt.mimeType.hasPrefix("image/") {
                                    SaveImageToPhotosButton(imageURL: item.url, expectedSHA256: receipt.sha256)
                                }
                            }
                            ToolbarItem(placement: .confirmationAction) {
                                Button("workspace.workspace_canvas_view.done") { presentation = nil }
                                    .frame(minHeight: FloeTheme.minimumTarget)
                            }
                        }
                }
            case .text:
                TextReaderView(source: RunOutputTextPreviewPolicy.source(receipt: receipt, context: context,
                    artifactRoot: artifactRoot),
                    onOpenFile: { presentation = nil; activate(.systemPreview) },
                    onShareFile: { presentation = nil; activate(.share) })
                    .id(item.id)
            case .share:
                RunOutputShareSheet(url: item.url)
            case .engineering:
                EngineeringPreviewURLView(source: EngineeringPreviewSource(
                    url: item.url,
                    displayName: receipt.displayName,
                    expectedSHA256: receipt.sha256,
                    includeSiblingResources: false,
                    startsSecurityScope: false))
            case .addToProject:
                RunOutputProjectImportSheet(
                    receipt: receipt, context: context,
                    verifiedURL: item.url, artifactRoot: artifactRoot ?? hostArtifactRoot)
            case .spaceBridge:
                RunOutputSpaceBridgeSheet(
                    receipt: receipt, context: context,
                    verifiedURL: item.url, artifactRoot: artifactRoot ?? hostArtifactRoot)
            }
            #else
            VStack(spacing: 0) {
                HStack {
                    Text(receipt.displayName).font(.headline).lineLimit(1)
                    Spacer()
                    ShareLink(item: item.url)
                    Button("mac.composer.done") { presentation = nil }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("chat.runOutput.preview.done")
                }
                .padding(12)
                if item.kind != .share {
                    Divider()
                    MacWorkspaceQuickLook(url: item.url)
                        .frame(minWidth: 440, minHeight: 300)
                        .accessibilityIdentifier("chat.runOutput.verifiedPreview")
                }
            }
            .frame(minWidth: 340)
            #endif
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.runOutput.\(receipt.outputID)")
    }

    private var fileRow: some View {
        HStack(spacing: 10) {
            Image(systemName: symbolName)
                .font(.body.weight(.medium))
                .foregroundStyle(FloeTheme.primary)
                .frame(width: 26, height: 26)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(receipt.displayName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                Text(ByteCountFormatter.string(fromByteCount: Int64(receipt.byteCount), countStyle: .file))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            Spacer(minLength: 8)
            actions
        }
        .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget, alignment: .leading)
    }

    @ViewBuilder
    private var actions: some View {
        switch state {
        case .verifying:
            ProgressView()
                .controlSize(.small)
                .frame(width: 44, height: 44)
                .accessibilityLabel(Text(ChatBilingualCatalog.localized(
                    key: "chat.run_output_file_view.verifying",
                    en: "Verifying file", zh: "正在验证文件")))
        case .unverified, .verified(_):
            HStack(spacing: 4) {
                Button {
                    activate(.preview)
                } label: {
                    Image(systemName: "eye")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(ChatBilingualCatalog.localized(
                    key: "chat.run_output_file_view.preview",
                    en: "Preview \(receipt.displayName)",
                    zh: "预览 \(receipt.displayName)")))
                .accessibilityIdentifier("chat.runOutput.preview")
                #if FLOE_MAC_HOST_SMOKE
                .background(MacWorkbenchButtonFrameReader { frame in Self.smokePreviewFrames[receipt.outputID] = frame })
                #endif
                Button {
                    activate(.share)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(ChatBilingualCatalog.localized(
                    key: "chat.run_output_file_view.share",
                    en: "Share \(receipt.displayName)",
                    zh: "分享 \(receipt.displayName)")))
                .accessibilityIdentifier("chat.runOutput.share")
                #if canImport(UIKit)
                if canAddToProject {
                    Button {
                        activate(.addToProject)
                    } label: {
                        Image(systemName: "folder.badge.plus")
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(ChatBilingualCatalog.localized(
                        key: "chat.run_output_file_view.add_to_project",
                        en: "Add \(receipt.displayName) to Current Project",
                        zh: "将 \(receipt.displayName) 加入当前项目")))
                    .accessibilityIdentifier("chat.runOutput.addToProject")
                }
                Menu {
                    Button {
                        activate(.spaceBridge)
                    } label: {
                        Label(ChatBilingualCatalog.localized(
                            key: "chat.run_output_file_view.space.save",
                            en: "Save to Space", zh: "保存到空间"),
                            systemImage: "square.and.arrow.down")
                    }
                    .disabled(!canAddToProject)
                    .accessibilityIdentifier("chat.runOutput.saveToSpace")
                    Button {
                        activate(.spaceBridge)
                    } label: {
                        Label(ChatBilingualCatalog.localized(
                            key: "chat.run_output_file_view.space.openBound",
                            en: "Open Bound Work in Space", zh: "在空间中打开关联作品"),
                            systemImage: "square.stack.3d.up")
                    }
                    .accessibilityIdentifier("chat.runOutput.openBoundWork")
                    Button {
                        activate(.spaceBridge)
                    } label: {
                        Label(ChatBilingualCatalog.localized(
                            key: "chat.run_output_file_view.space.returnToTask",
                            en: "Return to Original Task", zh: "返回原任务"),
                            systemImage: "arrow.uturn.backward")
                    }
                    .disabled(!canAddToProject)
                    .accessibilityIdentifier("chat.runOutput.returnToTask")
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(ChatBilingualCatalog.localized(
                    key: "chat.run_output_file_view.space_actions",
                    en: "Space and task actions", zh: "空间与任务操作")))
                .accessibilityIdentifier("chat.runOutput.spaceActions")
                #endif
            }
            .font(.body)
            .foregroundStyle(FloeTheme.primary)
        case .failed:
            Button {
                state = .verifying
                pendingAction = .preview
                verificationGeneration &+= 1
            } label: {
                Image(systemName: "exclamationmark.arrow.triangle.2.circlepath")
                    .foregroundStyle(FloeTheme.destructive)
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text(ChatBilingualCatalog.localized(
                key: "chat.run_output_file_view.retry",
                en: "File unavailable; verify again",
                zh: "文件不可用，重新验证")))
        }
    }

    private func activate(_ action: PendingAction) {
        pendingAction = action
        state = .verifying
        verificationGeneration &+= 1
    }

    @MainActor
    private func verify() async {
        let request = imageRequest
        let generation = verificationGeneration
        guard RunOutputReceiptGate.accepts(request.receipt, in: request.context) else {
            state = .failed
            pendingAction = nil
            return
        }
        let verification = await Task.detached(priority: .utility) {
            RunOutputSnapshotStore.verify(request.receipt, artifactRoot: request.artifactRoot)
        }.value
        guard !Task.isCancelled, request == imageRequest,
              generation == verificationGeneration else { return }
        switch verification {
        case .verified(let url):
            state = .verified(url)
            if let action = pendingAction {
                pendingAction = nil
                present(action, url: url)
            }
        case .missing, .changed, .oversized, .rejected:
            state = .failed
            pendingAction = nil
        }
    }

    private func present(_ action: PendingAction, url: URL) {
        switch action {
        case .preview:
            #if canImport(UIKit)
            let kind: Presentation.Kind
            switch RunOutputPreviewRouting.route(for: receipt) {
            case .engineering: kind = .engineering
            case .text: kind = .text
            case .quickLook: kind = .preview
            }
            presentation = Presentation(url: url, kind: kind)
            #else
            presentation = Presentation(url: url, kind: .preview)
            #endif
        case .systemPreview:
            presentation = Presentation(url: url, kind: .preview)
        case .share:
            presentation = Presentation(url: url, kind: .share)
        #if canImport(UIKit)
        case .addToProject:
            presentation = Presentation(url: url, kind: .addToProject)
        case .spaceBridge:
            presentation = Presentation(url: url, kind: .spaceBridge)
        #endif
        }
    }

    private var symbolName: String {
        switch receipt.mimeType {
        case "application/pdf": return "doc.richtext"
        case "application/vnd.openxmlformats-officedocument.wordprocessingml.document": return "doc.text"
        case "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet": return "tablecells"
        case "application/vnd.openxmlformats-officedocument.presentationml.presentation": return "rectangle.on.rectangle"
        case "text/markdown", "text/plain": return "doc.plaintext"
        case "application/zip": return "archivebox"
        case let type where type.hasPrefix("image/"): return "photo"
        case let type where type.hasPrefix("audio/"): return "waveform"
        case let type where type.hasPrefix("video/"): return "film"
        default: return "doc"
        }
    }
}
#if canImport(UIKit)
private struct RunOutputShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Destination confirmation and locate flow for adding one freshly verified
/// output to the conversation's own local `.project` workspace. Environment
/// objects are read lazily inside the sheet (same pattern as GitHubSourceSheet)
/// so bare card hosts still render the row without App-level injection.
private struct RunOutputProjectImportSheet: View {
    let receipt: RunOutputFile
    let context: RunOutputReceiptContext
    let verifiedURL: URL
    let artifactRoot: URL?

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var router: AppRouter
    @Environment(\.chatInlineContentScope) private var inlineScope
    @Environment(\.dismiss) private var dismiss

    @State private var importer: WorkspaceProjectOutputImporter?
    @State private var target: WorkspaceProjectImportTarget?
    @State private var subdirectory = ""
    @State private var fileName = ""
    @State private var unavailable: WorkspaceProjectImportError?
    @State private var errorMessage: String?
    @State private var importedPath: String?
    @State private var showsEditor = false
    @State private var isLoading = true
    @State private var isWorking = false
    @State private var operationTask: Task<Void, Never>?

    private var taskID: UUID? {
        context.conversationID ?? inlineScope?.conversationID ?? receipt.taskID
    }

    private var trimmedName: String {
        fileName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isNameValid: Bool {
        guard let target else { return false }
        return (try? WorkspaceProjectOutputImporter.validateDestination(
            fileName: trimmedName, subdirectory: subdirectory, root: target.rootURL)) != nil
    }

    private var nameConflicts: Bool {
        guard isNameValid, let importer, let target else { return false }
        return importer.destinationExists(
            fileName: trimmedName, subdirectory: subdirectory, target: target)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView(copy("loading", "Checking project…", "正在检查项目…"))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let importedPath {
                    addedView(importedPath)
                } else if let target {
                    destinationForm(target)
                } else {
                    ContentUnavailableView {
                        Label(copy("unavailable.title", "Can't Add to Project", "无法加入项目"),
                              systemImage: "folder.badge.questionmark")
                    } description: {
                        Text(Self.message(for: unavailable ?? .failed))
                    } actions: {
                        Button("action.done") { dismiss() }
                            .frame(minHeight: FloeTheme.minimumTarget)
                    }
                }
            }
            .navigationTitle(copy("title", "Add to Current Project", "加入当前项目"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if importedPath == nil {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("action.cancel") {
                            operationTask?.cancel()
                            dismiss()
                        }
                        .disabled(isWorking)
                        .frame(minHeight: FloeTheme.minimumTarget)
                    }
                }
            }
        }
        .interactiveDismissDisabled(isWorking)
        .fullScreenCover(isPresented: $showsEditor, onDismiss: { Task { await prepare() } }) {
            if let importedPath, let target, router.selectedConversationID == target.conversationID,
               environment.workspaceCenter.currentWorkspace?.id == target.workspaceID {
                WorkspaceIDEView(initialRelativePath: importedPath, center: environment.workspaceCenter,
                                 conversationID: target.conversationID)
            } else {
                Button("action.done") { showsEditor = false }
            }
        }
        .task { await prepare() }
        .onDisappear { operationTask?.cancel() }
        .accessibilityIdentifier("chat.runOutput.addToProject.sheet")
    }

    private func destinationForm(_ target: WorkspaceProjectImportTarget) -> some View {
        Form {
            Section {
                LabeledContent(copy("file", "File", "文件")) {
                    Text(receipt.displayName).lineLimit(2).multilineTextAlignment(.trailing)
                }
                LabeledContent(copy("project", "Project", "项目")) {
                    Text(target.projectName).lineLimit(2).multilineTextAlignment(.trailing)
                }
            }
            Section {
                Picker(copy("location", "Location", "保存位置"), selection: $subdirectory) {
                    Text(copy("root", "Project Root", "项目根目录")).tag("")
                    if let selected = target.selectedSubdirectory {
                        Text(copy("selectedFolder", "Selected Folder: \(selected)", "所选子目录：\(selected)"))
                            .tag(selected)
                    }
                }
                .accessibilityIdentifier("chat.runOutput.addToProject.location")
                TextField(copy("fileName", "File Name", "文件名"), text: $fileName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("chat.runOutput.addToProject.fileName")
                if !isNameValid {
                    Text(copy("invalidName", "Enter a valid file name.", "请输入有效的文件名。"))
                        .font(.caption).foregroundStyle(.secondary)
                } else if nameConflicts {
                    Text(copy("conflict",
                              "A file with this name already exists here. The original will be kept; choose another name.",
                              "此位置已有同名文件，原文件不会被覆盖。请更换文件名。"))
                        .font(.caption).foregroundStyle(FloeTheme.pending)
                }
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle")
                        .font(.callout).foregroundStyle(FloeTheme.destructive)
                }
                Button {
                    importFile()
                } label: {
                    HStack(spacing: 8) {
                        if isWorking { ProgressView().controlSize(.small) }
                        Text(copy("add", "Add", "添加")).font(.body.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isNameValid || nameConflicts || isWorking)
                .accessibilityIdentifier("chat.runOutput.addToProject.confirm")
            }
        }
    }

    private func addedView(_ path: String) -> some View {
        VStack(spacing: 16) {
            Spacer(minLength: 8)
            Label(copy("added", "Added to Current Project", "已加入当前项目"),
                  systemImage: "checkmark.circle.fill")
                .font(.headline).foregroundStyle(FloeTheme.success)
            Text(path)
                .font(.callout).foregroundStyle(.secondary)
                .textSelection(.enabled).multilineTextAlignment(.center)
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(FloeTheme.destructive)
            }
            Button {
                Task { await reveal(path, edit: true) }
            } label: {
                Label(IDELanguageRunText.t("继续编辑", "Continue editing"), systemImage: "square.and.pencil")
                    .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("chat.runOutput.continueInIDE")
            Button(IDELanguageRunText.t("另存副本", "Save a copy")) {
                if let target, let importer {
                    fileName = importer.suggestedFileName(for: receipt, subdirectory: subdirectory, target: target)
                    errorMessage = nil
                    importedPath = nil
                }
            }
            .accessibilityIdentifier("chat.runOutput.saveCopy")
            Button {
                Task { await reveal(path) }
            } label: {
                Text(copy("showInFiles", "Show in Files", "在文件中查看"))
                    .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget)
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("chat.runOutput.addToProject.showInFiles")
            Button("action.done") { dismiss() }
                .frame(minHeight: FloeTheme.minimumTarget)
            Spacer(minLength: 8)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @MainActor
    private func prepare() async {
        isLoading = true
        importedPath = nil
        target = nil
        unavailable = nil
        defer { isLoading = false }
        guard inlineScope?.isTemporary != true else {
            unavailable = .temporaryUnavailable
            return
        }
        guard let taskID else {
            unavailable = .unauthorized
            return
        }
        let service = WorkspaceProjectOutputImporter(
            environment: environment, workspaceCenter: environment.workspaceCenter,
            artifactRoot: artifactRoot)
        do {
            let resolved = try await service.resolveTarget(
                taskID: taskID, activeConversationID: router.selectedConversationID)
            try Task.checkCancellation()
            let initialFolder = resolved.selectedSubdirectory ?? ""
            let initialName = service.suggestedFileName(
                for: receipt, subdirectory: initialFolder, target: resolved)
            let existing = try await service.previousImport(receipt: receipt, context: context,
                target: resolved, activeConversationID: router.selectedConversationID)
            try Task.checkCancellation()
            guard router.selectedConversationID == taskID else { throw WorkspaceProjectImportError.unauthorized }
            importedPath = existing
            importer = service
            target = resolved
            subdirectory = initialFolder
            fileName = initialName
        } catch is CancellationError {
        } catch {
            unavailable = WorkspaceProjectImportError.map(error)
        }
    }

    private func importFile() {
        guard let importer, let target, isNameValid, !nameConflicts, !isWorking else { return }
        let name = trimmedName
        let folder = subdirectory
        isWorking = true
        errorMessage = nil
        operationTask = Task { @MainActor in
            defer { isWorking = false }
            do {
                let outcome = try await importer.importOutput(
                    receipt: receipt, context: context, fileName: name, subdirectory: folder,
                    target: target, activeConversationID: router.selectedConversationID)
                guard !Task.isCancelled else { return }
                importedPath = outcome.importedPath
            } catch is CancellationError {
            } catch {
                errorMessage = Self.message(for: WorkspaceProjectImportError.map(error))
            }
        }
    }

    @MainActor
    private func reveal(_ path: String, edit: Bool = false) async {
        guard let target, router.selectedConversationID == target.conversationID else {
            dismiss()
            return
        }
        let center = environment.workspaceCenter
        do {
            try await center.openTaskWorkspace(conversationID: target.conversationID)
            guard router.selectedConversationID == target.conversationID,
                  center.currentWorkspace?.id == target.workspaceID else {
                throw WorkspaceProjectImportError.unauthorized
            }
            guard let importer, try await importer.previousImport(receipt: receipt, context: context,
                      target: target, activeConversationID: router.selectedConversationID) == path,
                  router.selectedConversationID == target.conversationID,
                  center.currentWorkspace?.id == target.workspaceID else {
                throw WorkspaceProjectImportError.unauthorized
            }
            if edit {
                showsEditor = true
                return
            }
            var state = center.currentWorkspace?.inspectorState ?? InspectorState()
            state.selectedRelativePath = path
            state.isExpanded = true
            await center.updateInspectorState(state)
            router.showInspector(.workspaceFiles)
            dismiss()
        } catch {
            errorMessage = copy("revealFailed",
                                "The file was added, but the file list couldn't be opened.",
                                "文件已添加，但无法打开文件列表。")
        }
    }

    private func copy(_ suffix: String, _ en: String, _ zh: String) -> String {
        ChatBilingualCatalog.localized(
            key: "chat.run_output_file_view.add_to_project.\(suffix)", en: en, zh: zh)
    }

    private static func message(for error: WorkspaceProjectImportError) -> String {
        func text(_ suffix: String, _ en: String, _ zh: String) -> String {
            ChatBilingualCatalog.localized(
                key: "chat.run_output_file_view.add_to_project.\(suffix)", en: en, zh: zh)
        }
        switch error {
        case .temporaryUnavailable:
            return text("error.temporary",
                        "Files from temporary chats can't be added to a project.",
                        "临时会话中的文件无法加入项目。")
        case .noLocalProject:
            return text("error.noProject",
                        "This chat isn't linked to a local project. Choose a local project in the composer first.",
                        "当前会话未关联本地项目。请先在输入框选择本地项目。")
        case .unauthorized:
            return text("error.unauthorized",
                        "This file belongs to another task, or the current chat has changed.",
                        "该文件属于其他任务，或当前会话已切换。")
        case .invalidFileName:
            return text("error.invalidName",
                        "Enter a valid file name.",
                        "请输入有效的文件名。")
        case .invalidSubdirectory:
            return text("error.invalidFolder",
                        "That folder isn't a writable local project directory.",
                        "所选目录不是可写的本地项目目录。")
        case .destinationExists:
            return text("error.exists",
                        "A file with this name already exists. Nothing was overwritten.",
                        "目标位置已存在同名文件，未覆盖原文件。")
        case .snapshotUnavailable:
            return text("error.changed",
                        "The saved file is missing or has changed. Generate it again.",
                        "已保存的文件缺失或已更改，请重新生成。")
        case .emptyOrOversized:
            return text("error.size",
                        "This file is empty or exceeds the supported size.",
                        "文件为空或超出支持的大小。")
        case .failed:
            return text("error.failed",
                        "Couldn't add the file to the project. Try again.",
                        "无法将文件加入项目，请重试。")
        }
    }
}

/// Bridges one freshly verified chat output to Space and its originating
/// task. Environment objects are read lazily inside this sheet (same pattern
/// as `RunOutputProjectImportSheet`) so bare card hosts still render the row
/// without App-level injection. Every write/navigation re-checks durable
/// ownership; no path or project id from model text is ever trusted.
private struct RunOutputSpaceBridgeSheet: View {
    let receipt: RunOutputFile
    let context: RunOutputReceiptContext
    let verifiedURL: URL
    let artifactRoot: URL?

    @EnvironmentObject private var environment: AppEnvironment
    @EnvironmentObject private var router: AppRouter
    @Environment(\.chatInlineContentScope) private var inlineScope
    @Environment(\.dismiss) private var dismiss
    @SceneStorage("floe.windowSceneIdentity") private var sceneID = UUID().uuidString

    @State private var savedRecord: PersonalContentRecord?
    @State private var boundWork: PersonalContentRecord?
    @State private var canWrite = false
    @State private var isLoading = true
    @State private var isWorking = false
    @State private var errorMessage: String?

    private var taskID: UUID? {
        context.conversationID ?? inlineScope?.conversationID ?? receipt.taskID
    }

    private func copy(_ suffix: String, _ en: String, _ zh: String) -> String {
        ChatBilingualCatalog.localized(
            key: "chat.run_output_file_view.space.\(suffix)", en: en, zh: zh)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent(copy("file", "File", "文件")) {
                        Text(receipt.displayName).lineLimit(2).multilineTextAlignment(.trailing)
                    }
                }
                if isLoading {
                    Section { ProgressView(copy("loading", "Checking links…", "正在检查关联…")) }
                } else {
                    Section {
                        Button {
                            Task { await saveToSpace() }
                        } label: {
                            Label(copy("save", "Save to Space", "保存到空间"),
                                  systemImage: "square.and.arrow.down")
                        }
                        .disabled(!canWrite || isWorking)
                        .accessibilityIdentifier("chat.runOutput.spaceBridge.save")
                        if let savedRecord {
                            Button {
                                openInSpace(savedRecord)
                            } label: {
                                Label(copy("savedOpen", "Saved in Space. Open now", "已保存到空间，点按打开"),
                                      systemImage: "checkmark.circle.fill")
                                    .foregroundStyle(FloeTheme.success)
                            }
                            .accessibilityIdentifier("chat.runOutput.spaceBridge.openSaved")
                        }
                    } footer: {
                        if !canWrite {
                            Text(copy("temporary", "Temporary chats can't save files to Space.", "临时会话无法将文件保存到空间。"))
                        }
                    }
                    Section {
                        Button {
                            if let boundWork { openInSpace(boundWork) }
                        } label: {
                            Label(boundWork.map { copy("openBoundNamed", "Open \($0.title)", "打开 \($0.title)") }
                                  ?? copy("noBound", "No bound Space work", "未关联空间作品"),
                                  systemImage: "square.stack.3d.up")
                        }
                        .disabled(boundWork == nil || isWorking)
                        .accessibilityIdentifier("chat.runOutput.spaceBridge.openBound")
                        Button {
                            Task { await returnToTask() }
                        } label: {
                            Label(copy("return", "Return to Original Task", "返回原任务"),
                                  systemImage: "arrow.uturn.backward")
                        }
                        .disabled(!canWrite || isWorking)
                        .accessibilityIdentifier("chat.runOutput.spaceBridge.return")
                    }
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).font(.footnote).foregroundStyle(FloeTheme.destructive)
                    }
                }
            }
            .navigationTitle(copy("title", "Space & Original Task", "空间与原任务"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.done") { dismiss() }
                        .disabled(isWorking)
                        .frame(minHeight: FloeTheme.minimumTarget)
                }
            }
        }
        .interactiveDismissDisabled(isWorking)
        .task { await prepare() }
    }

    @MainActor
    private func prepare() async {
        isLoading = true
        defer { isLoading = false }
        let writable = inlineScope?.isTemporary != true && taskID != nil
        canWrite = writable
        guard writable, let taskID,
              let authority = try? environment.studioCoordinator.access.get() else { return }
        var boundID = try? await authority.assistantProject(conversationID: taskID)
        if boundID == nil, let granted = try? await authority.projectIDs(conversationID: taskID),
           granted.count == 1 {
            boundID = granted.first
        }
        if let boundID,
           (try? await authority.canAccess(conversationID: taskID, projectID: boundID, editing: false)) == true,
           let value = try? await PersonalContentService.shared.library().resolve(boundID) {
            boundWork = value.record
        }
    }

    @MainActor
    private func saveToSpace() async {
        guard !isWorking, canWrite else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            savedRecord = try await SpaceResultBridge.importVerifiedOutputToSpace(
                receipt, context: context,
                conversations: environment.conversationStore, runs: environment.runStore,
                artifactRoot: artifactRoot)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    @MainActor
    private func returnToTask() async {
        guard !isWorking, canWrite, let taskID else { return }
        isWorking = true
        errorMessage = nil
        defer { isWorking = false }
        do {
            guard let conversation = try await environment.conversationStore.conversation(id: taskID),
                  conversation.purpose != .temporary,
                  try await environment.runStore.run(id: receipt.runID)?.conversationID == taskID else {
                throw FloeError.unauthorized
            }
            router.openConversation(taskID, runID: receipt.runID)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func openInSpace(_ record: PersonalContentRecord) {
        environment.studioOpenRequest = StudioOpenRequest(record: record, sceneID: sceneID)
        router.openMore(.notes)
        dismiss()
    }
}
#endif
#endif
