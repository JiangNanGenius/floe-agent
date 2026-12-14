// SPDX-License-Identifier: MPL-2.0
import AppKit
import FloeMarkdown
import SwiftUI

/// A selectable Markdown run routes clicks through the owning SwiftUI window.
/// AppKit's default link action would open the user's external browser.
///
/// Use an explicit read-only TextKit 1 layout for immutable paragraphs.
/// Keep a weak identity cache for dimensions across task switches. The editor
/// uses TextKit 2 independently and never shares storage with these rows.
struct MacChatLinkText: NSViewRepresentable {
    private static let dimensions = NSMapTable<NSAttributedString, NSValue>(
        keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: [.strongMemory]
    )
    let content: AttributedString
    let baseFont: NSFont
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.macReadingCache) private var cache
    @Environment(\.openURL) private var openURL

    init(_ content: AttributedString, font: NSFont = .preferredFont(forTextStyle: .callout)) {
        self.content = content
        self.baseFont = font
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var open: OpenURLAction
        var displayed: AttributedString?
        var font: NSFont?
        var scheme: ColorScheme?
        var measured: CGSize?
        var appliedOutput: NSAttributedString?
        init(open: OpenURLAction) { self.open = open }
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL { open(url) }
            else if let address = link as? String, let url = URL(string: address) { open(url) }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(open: openURL) }

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        // Read-only rendered Markdown: links come from `.link` runs and
        // spelling/data detectors only rescan settled text on the main thread.
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.open = openURL
        guard context.coordinator.displayed != content || context.coordinator.font != baseFont
                || context.coordinator.scheme != colorScheme else { return }
        context.coordinator.scheme = colorScheme
        context.coordinator.measured = nil
        context.coordinator.displayed = content
        context.coordinator.font = baseFont
        let output: NSAttributedString
        if let cache {
            output = cache.formatted(
                content, font: baseFont, colorScheme: colorScheme, make: format
            )
        } else {
            let store = MacMarkupPreparedStore.shared
            if let cached = store.cachedFormatted(content, font: baseFont, colorScheme: colorScheme) {
                output = cached
            } else {
                output = format()
                store.storeFormatted(output, for: content, font: baseFont, colorScheme: colorScheme)
            }
        }
        if context.coordinator.appliedOutput !== output {
            view.textStorage?.setAttributedString(output)
            context.coordinator.appliedOutput = output
            view.invalidateIntrinsicContentSize()
        }
    }

    private func format() -> NSAttributedString {
        MacMarkupTextFormatter.format(content, baseFont: baseFont, colorScheme: colorScheme)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite, proposed > 0 {
            width = proposed
        } else {
            width = max(1, ceil(view.attributedString().size().width))
        }
        if let measured = context.coordinator.measured, measured.width == width { return measured }
        guard let container = view.textContainer, let layout = view.layoutManager else { return nil }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        if let output = context.coordinator.appliedOutput, let saved = Self.dimensions.object(forKey: output)?.sizeValue,
           saved.width == width {
            context.coordinator.measured = saved
            return saved
        }
        layout.ensureLayout(for: container)
        let measured = CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
        if let output = context.coordinator.appliedOutput {
            if Self.dimensions.count >= 512 { Self.dimensions.removeAllObjects() }
            Self.dimensions.setObject(NSValue(size: measured), forKey: output)
        }
        context.coordinator.measured = measured
        return measured
    }
}
