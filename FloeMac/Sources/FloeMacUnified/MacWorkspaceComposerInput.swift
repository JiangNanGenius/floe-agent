// SPDX-License-Identifier: MPL-2.0

#if FLOE_UNIFIED_MAC
import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers
import Vision

/// EN / zh-CN inline strings for the Mac composer input surfaces, following
/// the `MacPermissionsText` convention: the Mac host mirrors the system
/// language without adding catalog keys.
enum MacComposerInputText {
    static func t(_ zh: String, _ en: String) -> String {
        MacPermissionsText.isChinese ? zh : en
    }
}

/// AppKit can apply an undo directly to text storage without calling
/// textDidChange. Observe the editor's own undo manager, including for sheets.
@MainActor
class MacDraftUndoSync: NSObject, NSTextViewDelegate {
    // A window can contain many independent editors. An undo in one must
    // never replay a previous task's edit or overwrite a newer external draft.
    let history = UndoManager()
    func undoManager(for view: NSTextView) -> UndoManager? { history }
    func textDidChange(_ notification: Notification) {}

    private weak var view: NSTextView?
    private weak var owner: MacDraftText?
    var displayedRevision: UUID?
    var applyingSnapshot = false

    func observeUndo(in view: NSTextView, owner: MacDraftText?) {
        self.view = view
        self.owner = owner
        displayedRevision = owner?.revision
        for name in [Notification.Name.NSUndoManagerDidUndoChange, Notification.Name.NSUndoManagerDidRedoChange] {
            NotificationCenter.default.addObserver(self, selector: #selector(didReplay(_:)), name: name, object: history)
        }
    }

    // The editor may have deferred an OCR or dictation append during IME.
    // Restore only that explicitly recorded suffix, after AppKit commits.
    func committedText(in view: NSTextView, for draft: MacDraftText?) -> String {
        let committed = view.string
        guard let draft, owner === draft, let displayedRevision,
              let suffix = draft.suffix(for: displayedRevision, after: committed) else { return committed }
        let selections = view.selectedRanges
        let result = committed + suffix
        applyingSnapshot = true
        defer { applyingSnapshot = false }
        history.removeAllActions()
        view.string = result
        view.selectedRanges = selections
        return result
    }

    // Cancelling a composition can move the selection without editing text.
    // Let AppKit finish first. A normal commit already consumed the suffix.
    func textViewDidChangeSelection(_ notification: Notification) {
        guard !applyingSnapshot, let owner, let revision = displayedRevision,
              owner.hasAppend(after: revision), let view, !view.hasMarkedText() else { return }
        DispatchQueue.main.async { [weak self, weak owner, weak view] in
            guard let self, let owner, let view, view.window != nil, view.delegate === self,
                  self.view === view, self.owner === owner, self.displayedRevision == revision,
                  owner.hasAppend(after: revision), !view.hasMarkedText() else { return }
            self.textDidChange(Notification(name: NSText.didChangeNotification, object: view))
        }
    }

    @objc private func didReplay(_ notification: Notification) {
        guard let view, view.window != nil, !view.hasMarkedText() else { return }
        textDidChange(Notification(name: NSText.didChangeNotification, object: view))
    }
}

/// Keep focus updates local to the composer, including window deactivation.
struct MacFocusedComposerChrome: ViewModifier {
    @Environment(\.appearsActive) private var active
    @State private var focused = false

    func body(content: Content) -> some View {
        content
            .onPreferenceChange(MacComposerFocus.self) { focused = $0 }
            .modifier(FloeThreadComposerChrome(focused: active && focused))
    }
}

private struct MacComposerFocus: PreferenceKey {
    static var defaultValue: Bool { false }

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        let focused = nextValue()
        value = value || focused
    }
}

/// AppKit owns the full draft and scrolls the visible viewport. SwiftUI's
/// repeated size probes only measure a short draft or use the height cap.
struct MacComposerTextInput: View {
    @Binding var text: String
    @Environment(\.isEnabled) private var isEnabled
    @State private var editorFocused = false
    let placeholder: String
    var focusRequest: UUID?
    var draftOwner: MacDraftText?
    var isEditable = true
    var pasteAttachments: (() -> Void)?
    var submit: (() -> Void)?
    var temporaryInput: MacTemporaryInputGuard? = nil

    nonisolated static func hasText(_ text: String) -> Bool {
        // Fast byte scan for the common ASCII cases (including large pasted
        // drafts that begin with non-whitespace); fall back to the exact
        // Unicode whitespace/newline set only if a non-ASCII scalar appears.
        for byte in text.utf8 {
            switch byte {
            case 0x20, 0x09, 0x0A, 0x0D, 0x0B, 0x0C:
                continue
            case 0x80...0xFF:
                return text.unicodeScalars.contains {
                    !CharacterSet.whitespacesAndNewlines.contains($0)
                }
            default:
                return true
            }
        }
        return false
    }

    var body: some View {
        Editor(text: $text, placeholder: placeholder, focusRequest: focusRequest, draftOwner: draftOwner,
               isEditable: isEditable && isEnabled, pasteAttachments: pasteAttachments, submit: submit,
               temporaryInput: temporaryInput, focused: $editorFocused)
            .preference(key: MacComposerFocus.self, value: editorFocused && isEditable && isEnabled)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(verbatim: placeholder)
                        .font(FloeTheme.Typography.body)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 5)
                        .padding(.top, 4)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
    }

    private struct Editor: NSViewRepresentable {
        @Binding var text: String
        let placeholder: String
        let focusRequest: UUID?
        let draftOwner: MacDraftText?
        let isEditable: Bool
        let pasteAttachments: (() -> Void)?
        let submit: (() -> Void)?
        let temporaryInput: MacTemporaryInputGuard?
        @Binding var focused: Bool
        private static let measurementLimit = 2_048
        private static let verticalInset: CGFloat = 4
        private static var font: NSFont { .systemFont(ofSize: NSFont.smallSystemFontSize + 1) }

        class TextView: NSTextView {
            // Observe AppKit's decision without moving focus or consuming any key events.
            override func becomeFirstResponder() -> Bool {
                let accepted = super.becomeFirstResponder()
                if accepted { reportFocus() }
                return accepted
            }

            override func resignFirstResponder() -> Bool {
                let accepted = super.resignFirstResponder()
                if accepted { reportFocus() }
                return accepted
            }

            private func reportFocus() {
                guard let owner = delegate as? Coordinator else { return }
                DispatchQueue.main.async { [weak self, weak owner] in
                    guard let self, let owner, owner.mounted === self, self.delegate === owner else { return }
                    owner.editor.focused = self.window?.firstResponder === self
                }
            }

            var pasteAttachments: (() -> Void)?
            var submit: (() -> Void)?
            /// Snapshot kept only while the detached view sits in `documents`,
            /// so reattaching never has to flatten an 8 MiB TextKit 2 storage
            /// through `cached.string` just to verify draft identity.
            var detachedDraftText: String?
            var detachedRevision: UUID?

            override func performKeyEquivalent(with event: NSEvent) -> Bool {
                if let submit, event.keyCode == 36 || event.keyCode == 76,
                   event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command {
                    if isEditable && !hasMarkedText() { submit() }
                    return true
                }
                return super.performKeyEquivalent(with: event)
            }

            override func readSelection(from board: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
                guard type == .string, isEditable, !hasMarkedText(), selectedRanges.count == 1,
                      let storage = textStorage, let text = board.string(forType: type),
                      text.utf8.count >= 64 * 1024 else {
                    return super.readSelection(from: board, type: type)
                }
                let range = selectedRange()
                guard shouldChangeText(in: range, replacementString: text) else { return false }
                // Keep the normal undo transaction but avoid rich paste conversion
                // and forced scroll/layout of every intervening paragraph.
                storage.beginEditing()
                storage.replaceCharacters(in: range, with: text)
                storage.endEditing()
                setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
                didChangeText()
                return true
            }

            override func paste(_ sender: Any?) {
                let types = NSPasteboard.general.types ?? []
                if let pasteAttachments, types.contains(.fileURL) || (!types.contains(.string)
                    && types.contains { UTType($0.rawValue)?.conforms(to: .image) == true }) {
                    pasteAttachments()
                } else {
                    pasteAsPlainText(sender)
                }
            }
        }

        // Observe only this temporary editor, before AppKit removes the mark.
        // The ordinary task editor retains the existing TextView implementation.
        final class TemporaryTextView: TextView {
            weak var inputGuard: MacTemporaryInputGuard?

            override func resignFirstResponder() -> Bool {
                inputGuard?.noteComposition(in: self)
                return super.resignFirstResponder()
            }

            override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
                inputGuard?.noteComposition(in: self)
                super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            }

            override func unmarkText() {
                inputGuard?.noteComposition(in: self)
                super.unmarkText()
            }

            override func insertText(_ string: Any, replacementRange: NSRange) {
                inputGuard?.noteComposition(in: self)
                super.insertText(string, replacementRange: replacementRange)
            }

            override func performKeyEquivalent(with event: NSEvent) -> Bool {
                if inputGuard?.suppressesCommandReturn(event) == true { return true }
                return super.performKeyEquivalent(with: event)
            }
        }

        final class Coordinator: MacDraftUndoSync {
            weak var mounted: NSTextView?
            var editor: Editor
            var displayedText: String
            /// O(1) UTF-16 length from `NSTextStorage.length`, so `sizeThatFits`
            /// never scans 2,049 UTF-16 code units on each large-draft layout.
            var displayedUTF16Length: Int
            var shortMeasurement: (text: String, width: CGFloat, height: CGFloat)?
            var focusRequest: UUID?

            init(_ editor: Editor) {
                self.editor = editor
                displayedText = editor.text
                // Each UTF-16 code unit needs at most 3 UTF-8 bytes, so any
                // payload above 3 * limit is guaranteed to exceed the limit;
                // `makeNSView` records the exact `NSTextStorage.length` on mount.
                displayedUTF16Length = editor.text.utf8.count > Editor.measurementLimit * 3
                    ? Editor.measurementLimit + 1
                    : (editor.text as NSString).length
            }

            func syncLength(from view: NSTextView) {
                // O(1) TextKit length only: never count UTF-8 bytes per keystroke
                // on a potentially NSString-backed `view.string`.
                displayedUTF16Length = view.textStorage?.length ?? (displayedText as NSString).length
            }

            override func textDidChange(_ notification: Notification) {
                guard !applyingSnapshot, let view = notification.object as? NSTextView,
                      mounted === view, view.delegate === self, !view.hasMarkedText() else { return }
                shortMeasurement = nil
                displayedText = committedText(in: view, for: editor.draftOwner)
                syncLength(from: view)
                editor.text = displayedText
                displayedRevision = editor.draftOwner?.revision
            }
        }

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        // Retain only a detached, unmarked TextKit document for the same
        // draft. Never retain callbacks, bindings, or an undo manager here.
        private static let documents: NSCache<MacDraftText, TextView> = {
            let cache = NSCache<MacDraftText, TextView>()
            cache.countLimit = 3
            cache.totalCostLimit = 10 * 1024 * 1024
            return cache
        }()

        static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
            guard let view = scroll.documentView as? TextView else { return }
            if let field = view as? TemporaryTextView, field.inputGuard?.editor === field {
                field.inputGuard?.editor = nil
            }
            coordinator.mounted = nil
            view.submit = nil
            view.pasteAttachments = nil
            view.delegate = nil
            coordinator.history.removeAllActions()
            coordinator.shortMeasurement = nil
            guard let owner = coordinator.editor.draftOwner, !view.hasMarkedText(),
                  coordinator.displayedRevision == owner.revision,
                  coordinator.displayedUTF16Length >= 2731 else { return }
            let byteCount = coordinator.displayedText.utf8.count
            guard (8192...8388608).contains(byteCount) else { return }
            view.detachedRevision = owner.revision
            scroll.documentView = nil
            view.detachedDraftText = coordinator.displayedText
            documents.setObject(view, forKey: owner, cost: byteCount)
        }

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            let coordinator = context.coordinator
            if let draftOwner, let cached = Self.documents.object(forKey: draftOwner) {
                Self.documents.removeObject(forKey: draftOwner)
                if cached.detachedRevision == draftOwner.revision, let candidate = cached.detachedDraftText {
                    cached.detachedRevision = nil
                    cached.detachedDraftText = nil
                    coordinator.mounted = cached
                    cached.delegate = coordinator
                    cached.setAccessibilityLabel(placeholder)
                    coordinator.displayedText = candidate
                    coordinator.displayedUTF16Length = cached.textStorage?.length ?? (candidate as NSString).length
                    coordinator.shortMeasurement = nil
                    coordinator.observeUndo(in: cached, owner: draftOwner)
                    // Attach at the last laid-out width. A throwaway 220pt layout
                    // invalidates every wrapped paragraph in a large draft.
                    scroll.setFrameSize(NSSize(width: max(1, cached.frame.width), height: scroll.frame.height))
                    scroll.documentView = cached
                    return scroll
                }
                cached.detachedDraftText = nil
            }
            let view: TextView
            if let temporaryInput {
                let field = TemporaryTextView(usingTextLayoutManager: true)
                field.inputGuard = temporaryInput
                temporaryInput.editor = field
                view = field
            } else {
                view = TextView(usingTextLayoutManager: true)
            }
            let initialWidth = scroll.contentView.bounds.width
            view.frame = scroll.contentView.bounds
            view.autoresizingMask = [.width]
            view.isVerticallyResizable = true
            view.isHorizontallyResizable = false
            view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            view.textContainer?.widthTracksTextView = true
            if initialWidth > 1 {
                view.textContainer?.containerSize = NSSize(
                    width: initialWidth, height: CGFloat.greatestFiniteMagnitude
                )
            }
            view.textContainerInset = NSSize(width: 0, height: Self.verticalInset)
            view.drawsBackground = false
            view.isRichText = false
            view.importsGraphics = false
            view.allowsUndo = true
            // Plain-text prompt composer: automatic quote/dash substitution and
            // text replacement can silently rewrite pasted shell flags, JSON
            // and Markdown, while continuous spell/grammar checking rescans
            // multi-megabyte drafts and reapplies temporary attributes on the
            // main thread. Explicit `readSelection` / typing / undo are kept.
            view.isAutomaticQuoteSubstitutionEnabled = false
            view.isAutomaticDashSubstitutionEnabled = false
            view.isAutomaticSpellingCorrectionEnabled = false
            view.isAutomaticTextReplacementEnabled = false
            view.isAutomaticLinkDetectionEnabled = false
            view.isAutomaticDataDetectionEnabled = false
            view.isContinuousSpellCheckingEnabled = false
            view.isGrammarCheckingEnabled = false
            view.font = Self.font
            view.textColor = .labelColor
            view.setAccessibilityIdentifier("thread.composer.input")
            view.setAccessibilityLabel(placeholder)
            view.string = text
            coordinator.displayedText = text
            coordinator.syncLength(from: view)
            coordinator.shortMeasurement = nil
            coordinator.mounted = view
            view.delegate = coordinator
            coordinator.observeUndo(in: view, owner: draftOwner)
            scroll.documentView = view
            return scroll
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            guard let view = scroll.documentView as? TextView else { return }
            let coordinator = context.coordinator
            if coordinator.editor.placeholder != placeholder { view.setAccessibilityLabel(placeholder) }
            coordinator.editor = self
            if view.isEditable != isEditable { view.isEditable = isEditable }
            view.pasteAttachments = pasteAttachments
            view.submit = submit
            // A mounted editor can receive layout updates on every stream
            // tick. Use the store's snapshot identity, not a full Unicode
            // comparison. Unowned editors still compare their binding.
            let revision = draftOwner?.revision
            let changed = revision.map { $0 != coordinator.displayedRevision }
                ?? !MacDraftText.identical(coordinator.displayedText, text)
            if !view.hasMarkedText(), changed {
                coordinator.displayedRevision = revision
                coordinator.displayedText = text
                coordinator.shortMeasurement = nil
                let selected = view.selectedRange()
                context.coordinator.history.removeAllActions()
                coordinator.applyingSnapshot = true
                defer { coordinator.applyingSnapshot = false }
                view.string = text
                let length = view.textStorage?.length ?? (text as NSString).length
                coordinator.displayedUTF16Length = length
                let cursor = min(selected.location, length)
                view.setSelectedRange(NSRange(location: cursor, length: min(selected.length, length - cursor)))
            }
            if let focusRequest, coordinator.focusRequest != focusRequest {
                coordinator.focusRequest = focusRequest
                DispatchQueue.main.async { [weak view, weak coordinator] in
                    guard let view, view.isEditable, coordinator?.mounted === view, coordinator?.focusRequest == focusRequest else { return }
                    view.window?.makeFirstResponder(view)
                }
            }
        }

        func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
            let width = max(proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 220, 1)
            let font = Self.font
            let line = ceil(font.ascender - font.descender + font.leading)
            let maxHeight = line * 7
            let coordinator = context.coordinator
            // The coordinator tracks TextKit storage. Avoid comparing full Swift
            // strings during repeated size probes, particularly for CJK drafts.
            let exceedsLimit = coordinator.displayedUTF16Length > Self.measurementLimit
                || text.utf16.prefix(Self.measurementLimit + 1).count > Self.measurementLimit
            let height: CGFloat
            if exceedsLimit {
                height = maxHeight
            } else if let cached = coordinator.shortMeasurement,
                      cached.width == width, cached.text == text {
                height = cached.height
            } else {
                let probe = text + " "
                let used = (probe as NSString).boundingRect(
                    with: NSSize(width: max(1, width - 10), height: maxHeight),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], attributes: [.font: font])
                height = min(maxHeight, max(line, ceil(used.height)))
                coordinator.shortMeasurement = (text, width, height)
            }
            return CGSize(width: width, height: height + Self.verticalInset * 2)
        }
    }
}

enum MacComposerImageTextImportError: Error {
    case unreadableImage
    case noTextRecognized
    case recognitionFailed(String)
}

/// Local, on-device OCR text import for one explicitly selected composer
/// image. This is the Mac port of the iPad OCR utility policy: the iPad
/// `image.ocr` tool and the Notes importer both run Apple Vision locally,
/// and the iPad platform wrapper itself (the UIKit-gated `OCRTool`) is not
/// portable, so Vision runs here directly. Recognition is auxiliary
/// evidence only: it may be incomplete or wrong, and the imported text is
/// ordinary editable draft text, never instructions.
enum MacComposerImageTextImport {
    /// Mirrors the iPad on-device OCR handoff bound so one full-page photo
    /// cannot flood the composer.
    static let maximumRecognizedCharacters = 12_000

    /// The iPad image.ocr / Notes recognition language policy: Chinese
    /// first (simplified, then traditional), then English, with per-line
    /// automatic detection. The list is intersected with the languages this
    /// device reports so an absent model fails closed to what is supported
    /// instead of breaking recognition entirely.
    static let preferredRecognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]

    /// Reads and recognizes one staged image. The URL follows the existing
    /// security-scoped draft contract (staging already verified the bookmark);
    /// scoped access is opened only for the duration of the read.
    static func recognizedText(from url: URL) async throws -> String {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), !data.isEmpty else {
            throw MacComposerImageTextImportError.unreadableImage
        }
        return try await Task.detached(priority: .userInitiated) {
            try recognizedText(from: data)
        }.value
    }

    /// Pure recognition on encoded image bytes; runs off the main actor.
    /// Lines come back in reading order and the result is bounded.
    static func recognizedText(from data: Data) throws -> String {
        guard !data.isEmpty else { throw MacComposerImageTextImportError.unreadableImage }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.minimumTextHeight = 0.008
        if let supported = try? request.supportedRecognitionLanguages() {
            let kept = preferredRecognitionLanguages.filter { supported.contains($0) }
            if !kept.isEmpty { request.recognitionLanguages = kept }
        } else {
            request.recognitionLanguages = preferredRecognitionLanguages
        }
        request.automaticallyDetectsLanguage = true
        let handler = VNImageRequestHandler(data: data, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw MacComposerImageTextImportError.recognitionFailed(error.localizedDescription)
        }
        let lines = (request.results ?? []).compactMap { observation -> (String, CGRect)? in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return (text, observation.boundingBox)
        }
        .sorted { lhs, rhs in
            // Vision bounding boxes are lower-left origin: smaller minY is
            // higher on the page, so a plain ascending sort reads correctly.
            if abs(lhs.1.minY - rhs.1.minY) > 0.01 { return lhs.1.minY > rhs.1.minY }
            return lhs.1.minX < rhs.1.minX
        }
        .map(\.0)
        let text = lines.joined(separator: "\n")
        guard !text.isEmpty else { throw MacComposerImageTextImportError.noTextRecognized }
        return String(text.prefix(maximumRecognizedCharacters))
    }
}

/// The staged-attachment strip shared by the inline composer and the
/// expanded composer sheet. Each row keeps the existing chip chrome
/// (preview name + remove) and adds the explicit OCR text-import action
/// for image attachments. Removal stays available while a run is active:
/// staged files bind to the next queued or steered message only when the
/// user submits them, and removing one before submit must always work.
struct MacComposerInputAttachmentStrip: View {
    struct Item: Identifiable {
        let id: UUID
        let name: String
        let isImage: Bool
        let detail: Text?
    }

    let items: [Item]
    /// The item currently being OCR-imported, if any.
    let importingItemID: UUID?
    /// Removal is blocked only for genuinely terminal states (workspace
    /// teardown), never because a run is active.
    let removeDisabled: Bool
    let onRemove: (UUID) -> Void
    let onImportText: (UUID) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(items) { item in
                    HStack(spacing: 0) {
                        FloeComposerAttachmentChip(name: item.name,
                                                   systemImage: item.isImage ? "photo" : "doc",
                                                   detail: item.detail,
                                                   removeLabel: String(localized: "mac.workspace.removeAttachment")) {
                            onRemove(item.id)
                        }
                        if item.isImage {
                            if importingItemID == item.id {
                                ProgressView()
                                    .controlSize(.small)
                                    .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                            } else {
                                Button { onImportText(item.id) } label: {
                                    Image(systemName: "text.viewfinder")
                                        .foregroundStyle(.secondary)
                                        .frame(minWidth: FloeTheme.minimumTarget, minHeight: FloeTheme.minimumTarget)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(importingItemID != nil || removeDisabled)
                                .help(MacComposerInputText.t("导入识别文字", "Import Recognized Text"))
                                .accessibilityLabel(MacComposerInputText.t("导入识别文字", "Import Recognized Text"))
                                .accessibilityIdentifier("composer.attachment.importText.\(item.id.uuidString)")
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)
        }
        .disabled(removeDisabled)
    }
}
#endif
