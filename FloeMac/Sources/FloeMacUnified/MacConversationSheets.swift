// SPDX-License-Identifier: MPL-2.0

import AppKit
import SwiftUI

/// Keep the bookmark open for Quick Look's asynchronous reads.
final class MacConversationAttachmentPreview: Identifiable {
    let id: UUID
    let url: URL
    let name: String
    private let scoped: Bool

    init(id: UUID, url: URL, name: String) {
        self.id = id
        self.url = url
        self.name = name
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }
}

struct MacConversationAttachmentSheet: View {
    let preview: MacConversationAttachmentPreview
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(verbatim: preview.name).font(.headline).lineLimit(1)
                Spacer()
                Button("mac.attachment.reveal") { NSWorkspace.shared.activateFileViewerSelecting([preview.url]) }
                Button("mac.composer.done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("thread.attachment.preview.done")
            }
            .padding(12)
            Divider()
            MacWorkspaceQuickLook(url: preview.url)
                .accessibilityIdentifier("thread.attachment.preview")
        }
        .frame(width: min(720, (NSScreen.main?.visibleFrame.width ?? 820) - 64),
               height: min(500, (NSScreen.main?.visibleFrame.height ?? 620) - 96))
    }
}

struct MacExpandedComposer: View {
    @Binding var text: String
    let draftOwner: MacDraftText?
    @Binding var selection: NSRange
    let canSend: Bool
    let sendLabel: LocalizedStringKey
    let submit: () -> Void
    @StateObject private var input = EditorInput()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("mac.composer.editPrompt").font(.headline)
                Spacer()
                Button {
                    let action = NSMenuItem()
                    action.tag = NSTextFinder.Action.showFindInterface.rawValue
                    input.view?.performTextFinderAction(action)
                } label: { Image(systemName: "magnifyingglass") }
                .help("mac.workspace.find")
                .accessibilityLabel("mac.workspace.find")
                .accessibilityIdentifier("thread.composer.expanded.find")
                .keyboardShortcut("f", modifiers: .command)
                Button("mac.composer.done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("thread.composer.expanded.done")
                Button(sendLabel) {
                    guard canSend, let view = input.view, !view.hasMarkedText() else { return }
                    submit()
                    dismiss()
                }
                .disabled(!canSend)
                .keyboardShortcut(.return, modifiers: .command)
                .accessibilityIdentifier("thread.composer.expanded.send")
            }
            .padding(12)
            Divider()
            PromptEditor(text: $text, draftOwner: draftOwner, selection: $selection, input: input)
        }
        .frame(width: min(680, (NSScreen.main?.visibleFrame.width ?? 770) - 64),
               height: min(460, (NSScreen.main?.visibleFrame.height ?? 580) - 96))
    }

    @MainActor private final class EditorInput: ObservableObject {
        weak var view: NSTextView?
    }

    private struct PromptEditor: NSViewRepresentable {
        @Binding var text: String
        let draftOwner: MacDraftText?
        @Binding var selection: NSRange
        let input: EditorInput

        final class Coordinator: MacDraftUndoSync {
            var editor: PromptEditor
            var displayedText: String
            init(_ editor: PromptEditor) {
                self.editor = editor
                displayedText = editor.text
            }

            override func textDidChange(_ notification: Notification) {
                guard !applyingSnapshot, let view = notification.object as? NSTextView,
                      view === editor.input.view, view.delegate === self, !view.hasMarkedText() else { return }
                displayedText = committedText(in: view, for: editor.draftOwner)
                editor.text = displayedText
                displayedRevision = editor.draftOwner?.revision
                editor.selection = view.selectedRange()
            }

            override func textViewDidChangeSelection(_ notification: Notification) {
                super.textViewDidChangeSelection(notification)
                guard !applyingSnapshot, let view = notification.object as? NSTextView,
                      view === editor.input.view, !view.hasMarkedText() else { return }
                editor.selection = view.selectedRange()
            }
        }

        func makeCoordinator() -> Coordinator { Coordinator(self) }

        func makeNSView(context: Context) -> NSScrollView {
            let scroll = NSTextView.scrollableTextView()
            guard let view = scroll.documentView as? NSTextView else { return scroll }
            input.view = view
            view.isRichText = false
            view.allowsUndo = true
            view.usesFindBar = true
            view.font = .systemFont(ofSize: NSFont.systemFontSize)
            view.textContainerInset = NSSize(width: 12, height: 12)
            view.setAccessibilityIdentifier("thread.composer.expanded.input")
            view.string = text
            let count = (text as NSString).length
            let start = min(selection.location, count)
            view.setSelectedRange(NSRange(location: start, length: min(selection.length, count - start)))
            view.delegate = context.coordinator
            context.coordinator.observeUndo(in: view, owner: draftOwner)
            DispatchQueue.main.async { [weak view] in
                guard let view else { return }
                view.window?.makeFirstResponder(view)
            }
            return scroll
        }

        static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
            guard let view = scroll.documentView as? NSTextView else { return }
            view.delegate = nil
            if coordinator.editor.input.view === view { coordinator.editor.input.view = nil }
        }

        func updateNSView(_ scroll: NSScrollView, context: Context) {
            context.coordinator.editor = self
            guard let view = scroll.documentView as? NSTextView, !view.hasMarkedText() else { return }
            context.coordinator.displayedRevision = draftOwner?.revision
            guard !MacDraftText.identical(context.coordinator.displayedText, text) else { return }
            context.coordinator.displayedText = text
            context.coordinator.applyingSnapshot = true
            defer { context.coordinator.applyingSnapshot = false }
            let selected = view.selectedRange()
            context.coordinator.history.removeAllActions()
            view.string = text
            let length = (text as NSString).length
            let cursor = min(selected.location, length)
            view.setSelectedRange(NSRange(location: cursor, length: min(selected.length, length - cursor)))
        }
    }
}
