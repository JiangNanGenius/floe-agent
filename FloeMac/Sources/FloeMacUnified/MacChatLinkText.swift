// SPDX-License-Identifier: MPL-2.0
import AppKit
import FloeMarkdown
import SwiftUI

/// A selectable Markdown run routes clicks through the owning SwiftUI window.
/// AppKit's default link action would open the user's external browser.
struct MacChatLinkText: NSViewRepresentable {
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
        init(open: OpenURLAction) { self.open = open }
        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            if let url = link as? URL { open(url) }
            else if let address = link as? String, let url = URL(string: address) { open(url) }
            return true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(open: openURL) }

    func makeNSView(context: Context) -> NSTextView {
        let view = NSTextView()
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isHorizontallyResizable = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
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
        if let cache, baseFont == NSFont.preferredFont(forTextStyle: .callout),
           !content.runs.contains(where: { $0[MarkdownMath.self] != nil || $0.link != nil }) {
            output = cache.formatted(content, make: format)
        } else {
            output = format()
        }
        view.textStorage?.setAttributedString(output)
        view.invalidateIntrinsicContentSize()
    }

    private func format() -> NSAttributedString {
        let output = NSMutableAttributedString()
        output.beginEditing()
        for run in content.runs {
            let intent = run.inlinePresentationIntent
            var font = intent?.contains(.code) == true ? NSFont.monospacedSystemFont(ofSize: baseFont.pointSize, weight: .regular) : baseFont
            if intent?.contains(.stronglyEmphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask) }
            if intent?.contains(.emphasized) == true { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            if let formula = run[MarkdownMath.self],
               let rendered = MarkdownMathImageCache.image(for: formula, size: baseFont.pointSize, scheme: colorScheme),
               rendered.image.size.width <= baseFont.pointSize * 14 {
                let attachment = NSTextAttachment()
                attachment.image = rendered.image
                attachment.bounds = CGRect(x: 0, y: -rendered.descent, width: rendered.image.size.width,
                                           height: rendered.image.size.height)
                let segment = NSMutableAttributedString(attachment: attachment)
                if let url = run.link { segment.addAttribute(.link, value: url, range: NSRange(location: 0, length: segment.length)) }
                output.append(segment)
                continue
            }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            if let url = run.link { attributes[.link] = url }
            if intent?.contains(.strikethrough) == true { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            output.append(NSAttributedString(string: String(content[run.range].characters), attributes: attributes))
        }
        output.endEditing()
        return output
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView view: NSTextView, context: Context) -> CGSize? {
        guard let layout = view.layoutManager, let container = view.textContainer else { return nil }
        let width = max(1, proposal.width ?? view.attributedString().size().width.rounded(.up))
        if let measured = context.coordinator.measured, measured.width == width { return measured }
        container.containerSize = CGSize(width: width, height: .greatestFiniteMagnitude)
        layout.ensureLayout(for: container)
        let measured = CGSize(width: width, height: ceil(layout.usedRect(for: container).height))
        context.coordinator.measured = measured
        return measured
    }
}
