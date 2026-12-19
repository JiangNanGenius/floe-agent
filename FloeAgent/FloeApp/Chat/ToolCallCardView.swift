// FloeApp — Tool call card.
//
// SPDX-License-Identifier: MPL-2.0
//
// One card per tool invocation: name, semantic status chip, optional
// duration, foldable input/result summaries (monospaced evidence
// typography). Status colors come exclusively from FloeTheme semantic
// tokens — pending amber, success green, failure red.

#if canImport(SwiftUI) && (canImport(UIKit) || os(macOS))
import SwiftUI
import CryptoKit
import FloeCore
import FloeModels
import FloeTools

#if canImport(UIKit)
import UIKit
/// Platform image for verified tool-artifact thumbnails.
typealias ThreadToolCardImage = UIImage
#else
import AppKit
/// Platform image for verified tool-artifact thumbnails.
typealias ThreadToolCardImage = NSImage
#endif

#if FLOE_UNIFIED_MAC
import ImageIO

/// Task ownership is supplied by the Mac workbench. A tool row must match the
/// runtime's saved workspace receipt before the image may resolve through it.
struct MacToolImageWorkspace: Sendable, Hashable {
    let conversationID: UUID
    let workspace: WorkspaceRecord
    let privateTaskRootBase: URL

    func load(_ artifact: ToolArtifactReference) -> VerifiedToolImageArtifact? {
        guard artifact.byteCount > 0, artifact.byteCount <= VerifiedToolImageArtifact.maximumStoredImageBytes else { return nil }
        var verified: VerifiedToolImageArtifact?
        try? MacAgentWorkspaceTools.withWorkspaceFile(
            workspace, privateTaskRootBase: privateTaskRootBase, path: artifact.relativePath, artifact: artifact
        ) { url in
            let root = artifact.relativePath.split(separator: "/").reduce(url) { parent, _ in
                parent.deletingLastPathComponent()
            }
            verified = try? VerifiedToolImageArtifact.loadWorkspace(artifact, root: root)
        }
        return verified
    }

    func thumbnail(_ artifact: ToolArtifactReference) -> (image: CGImage, url: URL)? {
        guard let retained = load(artifact),
              let source = CGImageSourceCreateWithData(retained.data as CFData, [
                  kCGImageSourceShouldCache: false
              ] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1600
              ] as CFDictionary) else { return nil }
        return (image, retained.fileURL)
    }
}

private struct MacToolImageWorkspaceKey: EnvironmentKey {
    static let defaultValue: MacToolImageWorkspace? = nil
}

extension EnvironmentValues {
    var macToolImageWorkspace: MacToolImageWorkspace? {
        get { self[MacToolImageWorkspaceKey.self] }
        set { self[MacToolImageWorkspaceKey.self] = newValue }
    }
}
#endif

/// Provider call IDs are unique only within their owning run. A legacy row
/// without a call ID uses its durable event ID instead of sharing an empty key.
struct ToolCallDisclosureKey: Hashable {
    private enum Invocation: Hashable { case call(String), event(UUID) }
    private let runID: UUID
    private let invocation: Invocation

    init(runID: UUID, callID: String?, eventID: UUID) {
        self.runID = runID
        if let callID, !callID.isEmpty { invocation = .call(callID) }
        else { invocation = .event(eventID) }
    }
}

enum ToolCallDisclosurePolicy {
    static func isExpanded(status: String, manualChoice: Bool?) -> Bool {
        manualChoice ?? ["failed", "error", "denied", "expired", "needsUser"].contains(status)
    }
}

/// Presentation model for one tool call card. `status` accepts the
/// producer's raw vocabulary (`ok` / `failed` / `pending`) plus the
/// run-state name when available; colors resolve through RunStateLocalizer.
struct ToolCallCardView: View {
    /// Tool name (e.g. "workspace.readFile").
    let name: String
    /// Raw status: "pending", "ok", "failed" (payload vocabulary).
    var status: String = "pending"
    /// One-line summary of the arguments (input).
    var inputSummary: String? = nil
    /// One-line summary of the result (output).
    var resultSummary: String? = nil
    /// Approval decision/reason for this exact invocation, shown inside the
    /// expanded tool details rather than as a detached timeline footer.
    var approvalSummary: String? = nil
    /// Concise proposal-decision record projected onto this call (automatic
    /// apply path); shown as its own labeled line inside the details.
    var decisionSummary: String? = nil
    /// Wall-clock duration when known.
    var duration: TimeInterval? = nil
    /// Digest-addressed files returned by the tool. Image artifacts render
    /// directly in the conversation and expose the system save/share sheet.
    var artifacts: [ToolArtifactReference] = []
    /// Sealed run-owned user files produced by this exact call. Kept outside
    /// the fold so a delivered file remains visible when the diagnostic
    /// details are collapsed.
    var outputFiles: [RunOutputFile] = []
    /// Trusted identity of the persisted tool-result row that carries the
    /// receipts; nil for calls without a verifiable envelope.
    var outputContext: RunOutputReceiptContext? = nil
    /// Native outcome uncertainty must never become a Saved badge.
    var outcomeUnknown = false
    /// The exact native completion, never a link parsed from model text.
    /// The reference type depends on FloeGit (not vendored by the unified
    /// macOS host); macOS supplies nil until that adapter lands.
    #if canImport(UIKit)
    var gitHubSource: GitHubSourceReference? = nil
    var startupRow: LinuxToolStartupRow? = nil
    #endif
    var diagnosticProgress: [TaskDiagnosticProgress] = []
    #if FLOE_UNIFIED_MAC
    var workspaceImages: MacToolImageWorkspace? = nil
    #endif

    /// The thread supplies its run/call-scoped choice; other hosts retain a
    /// local choice. Nil means use the first-status default, never a command
    /// to overwrite an explicit manual collapse on a later status update.
    var detailExpansion: Binding<Bool?>? = nil
    @State private var localDetailExpansion: Bool? = nil

    var isExpanded: Bool {
        let choice: Bool?
        if let detailExpansion { choice = detailExpansion.wrappedValue }
        else { choice = localDetailExpansion }
        return ToolCallDisclosurePolicy.isExpanded(status: status, manualChoice: choice)
    }

    /// Only a completed, outcome-certain call may offer adding its sealed
    /// output files to the current local project. Pending, failed and
    /// uncertain calls never expose that write entry point.
    var allowsOutputProjectImport: Bool {
        ["ok", "completed", "succeeded"].contains(status) && !outcomeUnknown
    }

    func toggleDetails() {
        guard hasDetail else { return }
        let expanded = !isExpanded
        if let detailExpansion { detailExpansion.wrappedValue = expanded }
        else { localDetailExpansion = expanded }
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            header
            #if canImport(UIKit)
            if let startupRow { startupRow }
            #endif
            if name == "network.traceroute", !diagnosticProgress.isEmpty {
                NativeTracerouteProgressView(observations: diagnosticProgress)
            }
            #if canImport(UIKit)
            if let gitHubSource { GitHubSourceCard(reference: gitHubSource, inputSummary: inputSummary) }
            if let mapResult = ToolboxMapResult.fromTool(name, status: status, summary: resultSummary) {
                ToolboxMapResultCard(result: mapResult, conversationID: outputContext?.conversationID)
            }
            if name.hasPrefix("studio."), ["ok", "success", "succeeded"].contains(status), let resultSummary {
                StudioToolResultView(toolName: name, summary: resultSummary, outputContext: outputContext)
            }
            #endif
            if !imageArtifacts.isEmpty {
                ArtifactImageGallery(artifacts: imageArtifacts)
                    #if FLOE_UNIFIED_MAC
                    .environment(\.macToolImageWorkspace, workspaceImages)
                    #endif
            }
            // File changes remain visible even when technical tool details are folded.
            #if FLOE_UNIFIED_MAC
            if name == "workspace.applyPatch", let inputSummary,
               ["pending", "needsUser", "running", "executingTool"].contains(status) {
                MacPendingPatchCard(input: inputSummary, status: status)
            }
            #endif
            #if canImport(UIKit)
            if let proposal = NativeFileDiffDisposition.proposedPatch(tool: name, status: status, input: inputSummary),
               !richArtifacts.contains(where: { $0.mimeType == "text/x-diff" }) {
                NativeFileChangeCard(diffText: proposal, disposition: .proposal)
            }
            #endif
            if !richArtifacts.isEmpty {
                #if canImport(UIKit)
                RichArtifactGallery(artifacts: richArtifacts,
                    fileDiffDisposition: NativeFileDiffDisposition.result(tool: name, status: status,
                        summary: resultSummary, outcomeUnknown: outcomeUnknown))
                #endif
            }
            if let outputContext, !outputFiles.isEmpty {
                RunOutputFilesCard(receipts: outputFiles, context: outputContext,
                                   allowsProjectImport: allowsOutputProjectImport)
            }
            if isExpanded {
                Divider()
                detail.transition(FloeTheme.stepTransition(reduceMotion: reduceMotion))
            }
        }
        .padding(12)
        .background(FloeTheme.stepSurface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(FloeTheme.separator.opacity(0.45), lineWidth: 0.5))
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: status)
        .accessibilityElement(children: .contain)
    }

    // MARK: - Header: icon + name + status chip + duration + fold

    private var header: some View {
        Button {
            withAnimation(FloeTheme.motionAnimation(reduceMotion: reduceMotion)) { toggleDetails() }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: statusIcon)
                    .font(.body.weight(.medium)).foregroundStyle(statusColor)
                    .frame(width: 26, height: 26)
                    .contentTransition(reduceMotion ? .identity : .symbolEffect(.replace))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(Self.cardTitle(for: name)).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                        .lineLimit(2).multilineTextAlignment(.leading)
                    HStack(spacing: 8) {
                        Text(statusTitle).foregroundStyle(statusColor)
                        if let duration { Text(durationText(duration)).monospacedDigit().foregroundStyle(.secondary) }
                    }.font(.caption)
                }
                Spacer(minLength: 4)
                if hasDetail {
                    Image(systemName: "chevron.down").font(.caption.weight(.semibold))
                        .rotationEffect(.degrees(isExpanded ? 180 : 0))
                        .foregroundStyle(.secondary).frame(width: 24, height: 26)
                }
            }
            .frame(maxWidth: .infinity, minHeight: FloeTheme.minimumTarget, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isExpanded ? FloeL10n.l("chat.step_group_view.expanded") : FloeL10n.l("chat.step_group_view.collapsed"))
        .accessibilityHint(hasDetail ? "chat.tool_call_card_view.view_call_arguments_results_and_approval" : "")
    }

    // MARK: - Folded-out detail

    @ViewBuilder
    private var detail: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let inputSummary, !inputSummary.isEmpty {
                labeledEvidence(title: "tool.input", text: inputSummary)
            }
            if let resultSummary, !resultSummary.isEmpty {
                labeledEvidence(title: "tool.result", text: resultSummary)
            }
            if let approvalSummary, !approvalSummary.isEmpty {
                labeledEvidence(title: "tool.approval", text: approvalSummary)
            }
            if let decisionSummary, !decisionSummary.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text(decisionLabel)
                        .font(FloeTheme.Typography.metadata)
                        .foregroundStyle(.secondary)
                    BoundedToolEvidence(text: decisionSummary)
                        .font(FloeTheme.Typography.evidence)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
    }

    /// The decision line label. Prefers the catalog key the integration owner
    /// registers, with an inline bilingual fallback so no raw dotted key can
    /// render before registration.
    private var decisionLabel: String {
        ChatBilingualCatalog.localized(key: "tool.decision", en: "Decision", zh: "决定")
    }

    private func labeledEvidence(title: LocalizedStringKey, text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(FloeTheme.Typography.metadata)
                .foregroundStyle(.secondary)
            BoundedToolEvidence(text: text)
                .font(FloeTheme.Typography.evidence)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Status mapping

    private var hasDetail: Bool {
        (inputSummary?.isEmpty == false)
            || (resultSummary?.isEmpty == false)
            || (approvalSummary?.isEmpty == false)
            || (decisionSummary?.isEmpty == false)
    }

    private var imageArtifacts: [ToolArtifactReference] {
        displayedArtifacts.filter(ToolArtifactPresentation.isImage)
    }

    private var richArtifacts: [ToolArtifactReference] {
        displayedArtifacts.filter { !ToolArtifactPresentation.isImage($0) }
    }

    private var displayedArtifacts: [ToolArtifactReference] {
        ToolArtifactPresentation.withoutLegacyPlaygroundDuplicates(artifacts,
            outputs: outputFiles, context: outputContext)
    }

    /// The card's accessible title. The studio display names are a UIKit
    /// surface today; macOS shows the raw tool name until that catalog is
    /// shared.
    private static func cardTitle(for name: String) -> String {
        #if canImport(UIKit)
        return StudioToolResultView.title(for: name)
        #else
        return name
        #endif
    }

    private var statusIcon: String {
        switch status {
        case "ok", "completed": "checkmark.circle"
        case "failed", "error": "xmark.octagon"
        case "denied": "hand.raised"
        case "expired": "clock.badge.exclamationmark"
        case "cancelled": "stop.circle"
        case "pending", "needsUser": "hourglass"
        default: "wrench.and.screwdriver"
        }
    }

    private var statusColor: Color {
        switch status {
        case "ok", "completed": FloeTheme.success
        case "failed", "error", "denied", "expired": FloeTheme.destructive
        case "running", "executingTool": FloeTheme.primary
        case "pending", "needsUser": FloeTheme.pending
        default: FloeTheme.unknown
        }
    }

    private var statusTitle: LocalizedStringKey {
        switch status {
        case "ok", "completed": "tool.status.succeeded"
        case "failed", "error": "tool.status.failed"
        case "running", "executingTool": "tool.status.running"
        case "pending": "tool.status.pending"
        case "needsUser": "tool.status.needsUser"
        case "denied": "tool.status.denied"
        case "expired": "tool.status.expired"
        case "cancelled": "tool.status.cancelled"
        default: "tool.status.unknown"
        }
    }

    private func durationText(_ seconds: TimeInterval) -> String {
        if seconds < 1 {
            return String(
                format: String(localized: "tool.duration.ms"),
                Int((seconds * 1000).rounded())
            )
        }
        return String(format: String(localized: "tool.duration.s"), seconds)
    }
}

/// Shared image-artifact classification. The chat row and the gallery must use
/// the same canonical MIME policy so an image row is never collapsed into one
/// accessibility element that hides its individual preview controls.
enum ToolArtifactPresentation {
    static func withoutLegacyPlaygroundDuplicates(_ artifacts: [ToolArtifactReference], outputs: [RunOutputFile],
        context: RunOutputReceiptContext?) -> [ToolArtifactReference] {
        guard let context, context.toolName == "image.playground", let callID = context.callID else { return artifacts }
        let owned = outputs.filter {
            $0.runID == context.runID && $0.producerCallID == callID && $0.producerTool == context.toolName
                && (context.conversationID == nil || $0.taskID == context.conversationID)
        }
        return artifacts.filter { artifact in
            // Older native calls incorrectly called a workspace file an App
            // artifact. Keep its sealed output card; do not adopt its path.
            guard artifact.relativePath.hasPrefix("GeneratedImages/Apple/\(context.runID.uuidString)/") else { return true }
            return !owned.contains { $0.sha256 == artifact.sha256 && $0.byteCount == artifact.byteCount && $0.mimeType == artifact.mimeType }
        }
    }
    static func isImage(_ artifact: ToolArtifactReference) -> Bool {
        ProviderImageEvidencePolicy.canonicalMIMEType(artifact.mimeType) != nil
    }
}

/// One-based accessible name for a gallery entry. The catalog key is optional;
/// an inline bilingual fallback keeps DEBUG fixtures and older catalogs honest.
private enum ArtifactImageCopy {
    static func title(index: Int) -> String {
        let key = "chat.tool_call_card_view.image_number"
        let resolved = FloeL10n.l(key, index + 1)
        if resolved != key { return resolved }
        return FloeL10n.l("chat.tool_call_card_view.image_number", index + 1)
    }
}

private struct ArtifactImageGallery: View {
    let artifacts: [ToolArtifactReference]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(artifacts.enumerated()), id: \.element.id) { index, artifact in
                ArtifactImageView(artifact: artifact, index: index)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.artifact.image.gallery")
    }
}

struct ArtifactImageView: View {
    let artifact: ToolArtifactReference
    let index: Int
    var preverified: VerifiedChatInlineArtifact? = nil
    #if FLOE_UNIFIED_MAC
    @Environment(\.macToolImageWorkspace) private var workspaceImages
    #endif
    @State private var image: ThreadToolCardImage?
    @State private var fileURL: URL?
    @State private var failed = false
    @State private var showingFullScreen = false

    private struct ImageLoadIdentity: Hashable {
        let artifact: ToolArtifactReference
        #if FLOE_UNIFIED_MAC
        let workspace: MacToolImageWorkspace?
        #endif
    }

    private var imageLoadIdentity: ImageLoadIdentity {
        #if FLOE_UNIFIED_MAC
        .init(artifact: artifact, workspace: workspaceImages)
        #else
        .init(artifact: artifact)
        #endif
    }

    /// Platform decode of verified image bytes.
    private static func decode(_ data: Data) -> ThreadToolCardImage? {
        #if canImport(UIKit)
        return UIImage(data: data)
        #else
        return NSImage(data: data)
        #endif
    }

    /// The verified thumbnail, rendered with the platform image initializer.
    /// Concrete `Image` return: the call sites apply Image-specific members
    /// (`.resizable()`), which an opaque `some View` would hide.
    private func thumbnail(_ image: ThreadToolCardImage) -> Image {
        #if canImport(UIKit)
        return Image(uiImage: image)
        #else
        return Image(nsImage: image)
        #endif
    }

    var body: some View {
        Group {
            if let image, let fileURL {
                VStack(alignment: .leading, spacing: 8) {
                    thumbnail(image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) { showingFullScreen = true }
                        .accessibilityLabel(Text(verbatim: imageTitle))
                        .accessibilityHint("chat.tool_call_card_view.double_tap_for_full_screen")
                        .accessibilityIdentifier("chat.artifact.image.thumbnail.\(index)")
                    ShareLink(item: fileURL) {
                        Label("chat.tool_call_card_view.save_or_share_image", systemImage: "square.and.arrow.up")
                    }
                    .font(FloeTheme.Typography.metadata)
                }
            } else if failed {
                Label("chat.tool_call_card_view.the_generated_image_returned_but_local", systemImage: "exclamationmark.triangle")
                    .font(FloeTheme.Typography.metadata)
                    .foregroundStyle(FloeTheme.destructive)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .task(id: imageLoadIdentity) { await loadVerifiedImage() }
        #if canImport(UIKit)
        .fullScreenCover(isPresented: $showingFullScreen) {
            if let image, let fileURL {
                FullScreenArtifactImage(image: image, fileURL: fileURL, title: imageTitle)
            }
        }
        #else
        .sheet(isPresented: $showingFullScreen) {
            if let image, let fileURL {
                FullScreenArtifactImage(image: image, fileURL: fileURL, title: imageTitle)
            }
        }
        #endif
        .onChange(of: imageLoadIdentity) { _, _ in showingFullScreen = false }
    }

    private var imageTitle: String {
        ArtifactImageCopy.title(index: index)
    }

    private func loadVerifiedImage() async {
        failed = false
        image = nil
        fileURL = nil
        if let preverified, preverified.artifact == artifact {
            let bytes = await Task.detached(priority: .utility) { preverified.imagePreviewData() }.value
            guard !Task.isCancelled else { return }
            guard let bytes, let decoded = Self.decode(bytes) else { failed = true; return }
            image = decoded; fileURL = preverified.fileURL
            return
        }
        let reference = artifact
        #if FLOE_UNIFIED_MAC
        if let workspaceImages {
            let preview = await Task.detached(priority: .utility) { workspaceImages.thumbnail(reference) }.value
            guard !Task.isCancelled else { return }
            guard let preview else { failed = true; return }
            image = NSImage(cgImage: preview.image, size: .zero)
            fileURL = preview.url
            return
        }
        #endif
        let loaded = await Task.detached(priority: .userInitiated) {
            guard let support = FileManager.default.urls(for: .applicationSupportDirectory,
                                                        in: .userDomainMask).first else { return nil as VerifiedToolImageArtifact? }
            return try? VerifiedToolImageArtifact.load(reference,
                root: support.appendingPathComponent("FloeAgent", isDirectory: true))
        }.value
        guard !Task.isCancelled else { return }
        guard let loaded, let decoded = Self.decode(loaded.data) else {
            failed = true
            return
        }
        image = decoded
        fileURL = loaded.fileURL
    }
}

private struct FullScreenArtifactImage: View {
    let image: ThreadToolCardImage
    let fileURL: URL
    /// One-based gallery identity, visible in the navigation bar and exposed
    /// to assistive technology so a batch never becomes an anonymous image.
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1
    @State private var lastScale: CGFloat = 1

    private func presentedImage(_ image: ThreadToolCardImage) -> Image {
        #if canImport(UIKit)
        return Image(uiImage: image)
        #else
        return Image(nsImage: image)
        #endif
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color.black.ignoresSafeArea()
                presentedImage(image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(
                        MagnifyGesture()
                            .onChanged { value in
                                scale = min(6, max(1, lastScale * value.magnification))
                            }
                            .onEnded { _ in lastScale = scale }
                    )
                    .onTapGesture(count: 2) {
                        withAnimation(.snappy) {
                            scale = scale > 1 ? 1 : 2.5
                            lastScale = scale
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel(Text(verbatim: title))
                    .accessibilityIdentifier("chat.artifact.image.preview")
            }
            .navigationTitle(Text(verbatim: title))
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.black.opacity(0.72), for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            #else
            .toolbarBackground(.black.opacity(0.72), for: .windowToolbar)
            .toolbarBackground(.visible, for: .windowToolbar)
            #endif
            .toolbar {
                #if canImport(UIKit)
                ToolbarItem(placement: .topBarLeading) {
                    Button("workspace.workspace_canvas_view.done") { dismiss() }
                        .foregroundStyle(.white)
                        .frame(minHeight: FloeTheme.minimumTarget)
                        .accessibilityIdentifier("chat.artifact.image.preview.done")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ShareLink(item: fileURL) {
                        Label("chat.tool_call_card_view.save_or_share_image", systemImage: "square.and.arrow.up")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.white)
                    }
                }
                #else
                ToolbarItem(placement: .cancellationAction) {
                    Button("workspace.workspace_canvas_view.done") { dismiss() }
                        .foregroundStyle(.white)
                        .frame(minHeight: FloeTheme.minimumTarget)
                        .accessibilityIdentifier("chat.artifact.image.preview.done")
                }
                ToolbarItem(placement: .confirmationAction) {
                    ShareLink(item: fileURL) {
                        Label("chat.tool_call_card_view.save_or_share_image", systemImage: "square.and.arrow.up")
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.white)
                    }
                }
                #endif
            }
        }
    }
}
/// Expanding a large result lays out a bounded prefix. Loading more is explicit
/// and never alters the complete persisted tool result supplied to the model.
private struct BoundedToolEvidence: View {
    let text: String
    @State private var limit = 8_192
    var body: some View {
        let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex) ?? text.endIndex
        VStack(alignment: .leading) {
            Text(String(text[..<end]))
            if end != text.endIndex {
                Button(ChatBilingualCatalog.localized(
                    key: "tool.show_more_output",
                    en: "Show more output",
                    zh: "显示更多输出")) { limit += 8_192 }
                    .frame(minHeight: 44)
            }
        }
    }
}
#endif
