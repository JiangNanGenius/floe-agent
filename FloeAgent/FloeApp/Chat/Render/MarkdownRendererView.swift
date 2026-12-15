// FloeApp — Markdown block tree → SwiftUI.
//
// SPDX-License-Identifier: MPL-2.0
//
// Maps [MarkdownBlock] (FloeMarkdown) onto reading-surface SwiftUI:
// headings scale with level, lists indent with nested bullets, quotes
// carry a leading accent bar, code blocks go through CodeBlockView,
// tables render as a lazy Grid. While `isStreaming` is true the source
// is split at the last newline (MarkdownBlockParser.parseStreaming) so
// only the unfinished tail is re-parsed per token; once the run
// terminates the full document is parsed once and cached.

#if canImport(SwiftUI) && (canImport(UIKit) || os(macOS))
import SwiftUI
import FloeMarkdown
#if (canImport(UIKit) || FLOE_UNIFIED_MAC) && canImport(SwiftMath)
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif
import SwiftMath
#endif

/// Renders Markdown source as native SwiftUI blocks on the reading
/// surface. All colors and fonts come from FloeTheme tokens.
struct MarkdownRendererView: View {
    /// Markdown source text (agent output subset — see ARCHITECTURE §1.2).
    let source: String
    /// True while the owning run is non-terminal: the trailing partial
    /// block is re-parsed on every update instead of the full document.
    var isStreaming: Bool = false

    /// Cache for the streaming completed prefix. `parseStreaming` splits at
    /// the last newline, but the completed portion only changes when a new
    /// line lands; caching it per source makes token ticks re-parse the
    /// unfinished tail only, which is what the streaming contract promised.
    /// One byte-bounded AST entry is reused for the completed prefix or
    /// terminal document until its exact source bytes change. The cache object never publishes, so
    /// reading/writing it during `body` cannot schedule a render.
    @StateObject private var prefixCache = StreamingPrefixCache()
    #if FLOE_UNIFIED_MAC
    @Environment(\.macReadingCache) private var readingCache
    @Environment(\.colorScheme) private var colorScheme
    #endif

    var body: some View {
        if isStreaming {
            let parts = streamingParts()
            // One stable sequence avoids remounting the visible tail whenever
            // a newline moves it into the completed portion. Only new blocks
            // animate; token updates never fade the entire answer.
            #if FLOE_UNIFIED_MAC
            // Newline bursts otherwise animate every preceding block while
            // the viewport is also tracking the live tail.
            MarkdownBlockSequenceView(blocks: parts.completed + parts.tail, animateInsertions: false)
            #else
            MarkdownBlockSequenceView(blocks: parts.completed + parts.tail, animateInsertions: true)
            #endif
        } else {
            // Reuse the actual AST across parent/status redraws, not just
            // the SwiftUI view value. Oversized inputs remain fully rendered.
            #if FLOE_UNIFIED_MAC
            MarkdownBlockSequenceView(blocks: settledBlocks())
            #else
            MarkdownBlockSequenceView(blocks: prefixCache.parser.blocks(for: source))
            #endif
        }
    }

    #if FLOE_UNIFIED_MAC
    /// Immediate settled rendering: a prepared/prewarmed AST (including one
    /// produced off-main during streaming or history prewarm) is used
    /// synchronously on a hit; a cold miss parses once now and populates the
    /// shared store so later switches never repeat the parse.
    private func settledBlocks() -> [MarkdownBlock] {
        if let readingCache {
            return readingCache.blocks(source) {
                Self.displayBlocks(prefixCache.parser.blocks(for: source))
            }
        }
        if let prepared = MacMarkupPreparedStore.shared.cachedDocument(for: source) {
            return prepared
        }
        let blocks = Self.displayBlocks(prefixCache.parser.blocks(for: source))
        MacMarkupPreparedStore.shared.storeDocument(blocks, for: source)
        return blocks
    }

    /// Each selectable Text creates its own AppKit selection/layout machinery.
    /// Batch adjacent short paragraphs without flattening their inline styling.
    /// The streaming renderer batches only complete, stable ranges and
    /// keeps the changing tail separate.
    /// `nonisolated` so background prewarm tasks can run the identical pass.
    nonisolated static func displayBlocks(_ source: [MarkdownBlock]) -> [MarkdownBlock] {
        guard source.count > 1 else { return source }
        var result: [MarkdownBlock] = []
        result.reserveCapacity(source.count)
        let separator = AttributedString("\n\n")
        var batch = AttributedString()
        var count = 0
        func flush() {
            guard count > 0 else { return }
            result.append(.paragraph(batch))
            batch = AttributedString()
            count = 0
        }
        for block in source {
            guard case .paragraph(let text) = block,
                  text.characters.prefix(513).count <= 512,
                  !text.runs.contains(where: { $0.link != nil || $0[MarkdownMath.self] != nil }) else {
                // Code, links, tables, lists and other interactive content
                // keep their existing views and individual actions.
                flush()
                result.append(block)
                continue
            }
            if count > 0 { batch.append(separator) }
            batch.append(text)
            count += 1
            if count == 48 { flush() }
        }
        flush()
        return result
    }
    #endif

    private func streamingParts() -> (completed: [MarkdownBlock], tail: [MarkdownBlock]) {
        #if FLOE_UNIFIED_MAC
        return prefixCache.macStreamingParts(for: source, colorScheme: colorScheme)
        #else
        return prefixCache.parser.streamingParts(for: source)
        #endif
    }
}

#if FLOE_UNIFIED_MAC
extension EnvironmentValues {
    @Entry var macReadingCache: MacReadingCache? = nil
}

/// Only finalized formatting is reusable. Never cache live rows, tool state,
/// permissions, or a reference back to a workspace or a message action.
/// Backed by the shared, byte-bounded `MacMarkupPreparedStore` so history
/// prewarm, live streaming and settled task switches share one cache instead
/// of copying UTF-8 `Data` keys on every SwiftUI pass.
@MainActor final class MacReadingCache {
    /// Appearance-independent convenience retained for existing callers.
    /// Math-bearing strings carry appearance-specific images and are formatted
    /// directly unless the caller supplies its `colorScheme`.
    func formatted(_ source: AttributedString, make: () -> NSAttributedString) -> NSAttributedString {
        guard !MacMarkupTextFormatter.containsMath(source) else { return make() }
        return formatted(
            source, font: NSFont.preferredFont(forTextStyle: .callout),
            colorScheme: .light, make: make
        )
    }

    func formatted(
        _ source: AttributedString,
        font: NSFont,
        colorScheme: ColorScheme,
        make: () -> NSAttributedString
    ) -> NSAttributedString {
        let store = MacMarkupPreparedStore.shared
        if let cached = store.cachedFormatted(source, font: font, colorScheme: colorScheme) {
            return cached
        }
        let layout = make()
        store.storeFormatted(layout, for: source, font: font, colorScheme: colorScheme)
        return layout
    }

    func blocks(_ text: String, render: () -> [MarkdownBlock]) -> [MarkdownBlock] {
        let store = MacMarkupPreparedStore.shared
        if let cached = store.cachedDocument(for: text) {
            return cached
        }
        let blocks = render()
        store.storeDocument(blocks, for: text)
        return blocks
    }

    /// Optional workspace-level prewarm hooks (e.g. after loading a page of
    /// history or before switching back to a long conversation).
    func prewarm(_ sources: [String], colorScheme: ColorScheme = .light) {
        MacMarkupPrewarmer.prewarm(sources, colorScheme: colorScheme)
    }

    func prewarm(_ source: String, colorScheme: ColorScheme = .light) async {
        await MacMarkupPrewarmer.prewarm(source, colorScheme: colorScheme)
    }
}
#endif

/// Non-publishing reference cache; `@StateObject` keeps one instance per
/// view identity without SwiftUI observing its writes.
@MainActor
private final class StreamingPrefixCache: ObservableObject {
    let parser = MarkdownBlockParseCache()
    #if FLOE_UNIFIED_MAC
    private var macStreaming = MacMarkdownStreamingCache()
    private var prewarmTask: Task<Void, Never>?
    private var lastPrewarmedBytes = 0

    func macStreamingParts(
        for source: String, colorScheme: ColorScheme
    ) -> (completed: [MarkdownBlock], tail: [MarkdownBlock]) {
        let parts = macStreaming.presentation(for: source)
        scheduleSettledPrewarm(source, colorScheme: colorScheme)
        return parts
    }

    /// Coalesced, non-publishing background preparation of the full document.
    /// At most one task runs per view and at most once per 4 KiB of growth;
    /// ticks arriving while a task is in flight are picked up by the next
    /// tick after it finishes (latest-wins without cancellation thrash).
    /// When `isStreaming` flips to false, the settled AST and plain formatted
    /// runs are already warm.
    private func scheduleSettledPrewarm(_ source: String, colorScheme: ColorScheme) {
        let totalBytes = source.utf8.count
        guard totalBytes >= 4_096,
              totalBytes <= MacMarkupPreparedStore.maximumDocumentSourceBytes,
              prewarmTask == nil,
              totalBytes - lastPrewarmedBytes >= 4_096 else { return }
        let font = NSFont.preferredFont(forTextStyle: .callout)
        let fontName = font.fontName
        let fontSize = font.pointSize
        let snapshot = source
        lastPrewarmedBytes = totalBytes
        prewarmTask = Task { @MainActor [weak self] in
            defer { self?.prewarmTask = nil }
            let payload = await Task.detached(priority: .utility) {
                MacMarkupPreparer.prepareSync(
                    snapshot, baseFontName: fontName, baseFontSize: fontSize
                )
            }.value
            guard !Task.isCancelled else { return }
            let store = MacMarkupPreparedStore.shared
            store.storeDocument(payload.blocks, for: snapshot)
            for (text, rendered) in payload.plainFormatted {
                store.storeFormatted(
                    rendered.value, for: text, font: font, colorScheme: colorScheme
                )
            }
            if !payload.mathBlocks.isEmpty {
                MacMarkupPreparer.commitMath(payload, colorScheme: colorScheme)
            }
        }
    }
    #endif
}

/// A vertical stack of rendered blocks. Recursive: quotes and list
/// children re-enter through this view.
struct MarkdownBlockSequenceView: View {
    let blocks: [MarkdownBlock]
    var animateInsertions = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Index identity matches the former `enumerated()` offset IDs
            // without allocating/copying an array of every MarkdownBlock on
            // each SwiftUI reconciliation pass.
            ForEach(blocks.indices, id: \.self) { index in
                MarkdownBlockView(block: blocks[index])
                    .transition(animateInsertions && !reduceMotion ? .opacity.combined(with: .offset(y: 4)) : .identity)
            }
        }
        .animation(animateInsertions && !reduceMotion ? .easeOut(duration: 0.16) : nil, value: blocks.count)
    }
}

/// One block of the tree. Kept internal to the render pipeline; public
/// entry point is MarkdownRendererView.
private struct MarkdownBlockView: View {
    let block: MarkdownBlock

    var body: some View {
        switch block {
        case .heading(let level, let text):
            Group {
                #if canImport(UIKit) && canImport(SwiftMath)
                if text.runs.contains(where: { $0[MarkdownMath.self] != nil }) {
                    MarkdownMathText(text: text, font: Self.headingFont(level: level))
                } else {
                    Text(text).font(Self.headingFont(level: level)).textSelection(.enabled)
                }
                #elseif FLOE_UNIFIED_MAC
                if text.runs.contains(where: { $0.link != nil }) {
                    MacChatLinkText(text, font: .systemFont(ofSize: NSFont.systemFontSize, weight: level < 4 ? .semibold : .medium))
                } else {
                    Text(text).font(Self.headingFont(level: level)).textSelection(.enabled)
                }
                #else
                Text(text).font(Self.headingFont(level: level)).textSelection(.enabled)
                #endif
            }
            .foregroundStyle(.primary)
            .accessibilityAddTraits(.isHeader)

        case .paragraph(let text):
            Self.bodyText(text)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .list(let ordered, let items):
            MarkdownListView(ordered: ordered, items: items)

        case .quote(let inner):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(FloeTheme.primary.opacity(0.5))
                    .frame(width: 3)
                    .accessibilityHidden(true)
                MarkdownBlockSequenceView(blocks: inner)
            }
            .padding(.leading, 2)
            .accessibilityElement(children: .contain)

        case .codeBlock(let language, let code):
            CodeBlockView(language: language, code: code)

        case .table(let header, let rows):
            MarkdownTableView(header: header, rows: rows)

        case .thematicBreak:
            Divider()
                .padding(.vertical, 2)
        }
    }

    @ViewBuilder static func bodyText(_ text: AttributedString) -> some View {
        #if canImport(UIKit) && canImport(SwiftMath)
        if text.runs.contains(where: { $0[MarkdownMath.self] != nil }) {
            MarkdownMathText(text: text)
        } else {
            Text(text).font(FloeTheme.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
        }
        #else
        #if FLOE_UNIFIED_MAC
        if let formula = text.runs.first?[MarkdownMath.self], formula.display, text.runs.count == 1 {
            MacDisplayFormula(formula: formula, fallback: text)
        } else if text.runs.contains(where: { $0.link != nil || $0[MarkdownMath.self] != nil })
                    // Short streaming batches stay in SwiftUI. Larger settled
                    // groups reuse AppKit's measured, selectable layout.
                    || (text.characters.prefix(513).count > 512 && text.characters.contains("\n")) {
            MacChatLinkText(text)
        } else {
            Text(text).font(FloeTheme.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
        }
        #else
        Text(text).font(FloeTheme.Typography.body).foregroundStyle(.primary).textSelection(.enabled)
        #endif
        #endif
    }

    /// Heading levels map onto the typography ramp: h1 ≈ title, h2 ≈
    /// section, deeper levels stay at semibold body so hierarchy reads
    /// without shouting on a phone.
    static func headingFont(level: Int) -> Font {
        switch level {
        case 1: FloeTheme.Typography.title
        case 2: FloeTheme.Typography.section
        case 3: FloeTheme.Typography.body.weight(.semibold)
        default: FloeTheme.Typography.body.weight(.medium)
        }
    }
}

#if canImport(UIKit) && canImport(SwiftMath)
private struct MarkdownMathText: View {
    let text: AttributedString
    var font: Font = FloeTheme.Typography.body
    @ScaledMetric(relativeTo: .body) private var fontSize: CGFloat = 17
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if let formula = text.runs.first?[MarkdownMath.self], formula.display,
           let rendered = MarkdownMathImageCache.image(for: formula, size: fontSize, scheme: colorScheme) {
            ScrollView(.horizontal) {
                Image(uiImage: rendered.image)
                    .fixedSize()
                    .accessibilityLabel(Text(verbatim: formula.latex))
                    .padding(.vertical, 3)
            }
        } else {
            inlineText
                .font(font)
                .foregroundStyle(.primary)
                .textSelection(.enabled)
                .accessibilityLabel(Text(verbatim: String(text.characters)))
        }
    }

    private var inlineText: Text {
        var result = Text(verbatim: "")
        for run in text.runs {
            if let formula = run[MarkdownMath.self],
               let rendered = MarkdownMathImageCache.image(for: formula, size: fontSize, scheme: colorScheme),
               rendered.image.size.width <= fontSize * 14 {
                result = result + Text(Image(uiImage: rendered.image)).baselineOffset(-rendered.descent)
            } else {
                result = result + Text(AttributedString(text[run.range]))
            }
        }
        return result
    }
}

#elseif FLOE_UNIFIED_MAC
private struct MacDisplayFormula: View {
    let formula: MarkdownMath
    let fallback: AttributedString
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        if let rendered = MarkdownMathImageCache.image(for: formula, size: NSFont.preferredFont(forTextStyle: .body).pointSize, scheme: scheme) {
            ScrollView(.horizontal) {
                Image(nsImage: rendered.image).fixedSize().padding(.vertical, 3)
                    .accessibilityLabel(Text(verbatim: formula.latex))
            }
        } else {
            Text(fallback).font(FloeTheme.Typography.body).textSelection(.enabled)
        }
    }
}
#endif

#if (canImport(UIKit) || FLOE_UNIFIED_MAC) && canImport(SwiftMath)
@MainActor
enum MarkdownMathImageCache {
    #if FLOE_UNIFIED_MAC
    typealias PlatformImage = NSImage
    #else
    typealias PlatformImage = UIImage
    #endif
    final class Rendered {
        let image: PlatformImage
        let descent: CGFloat

        init(image: PlatformImage, descent: CGFloat) {
            self.image = image
            self.descent = descent
        }
    }

    private static let cache: NSCache<NSString, Rendered> = {
        let cache = NSCache<NSString, Rendered>()
        cache.countLimit = 128
        cache.totalCostLimit = 16 * 1024 * 1024
        return cache
    }()

    static func image(for formula: MarkdownMath, size: CGFloat, scheme: ColorScheme) -> Rendered? {
        let key = "\(formula.display)|\(size)|\(scheme)|\(formula.latex)" as NSString
        if let cached = cache.object(forKey: key) { return cached }
        #if FLOE_UNIFIED_MAC
        var depth = 0
        for ch in formula.latex {
            if ch == "{" { depth += 1 }
            if ch == "}" { depth -= 1 }
            guard (0...64).contains(depth) else { return nil }
        }
        guard depth == 0 else { return nil }
        let color: NSColor = scheme == .dark ? .white : .black
        #else
        let color = UIColor.label.resolvedColor(with: UITraitCollection(userInterfaceStyle: scheme == .dark ? .dark : .light))
        #endif
        var source = MathImage(latex: formula.latex, fontSize: size, textColor: color,
                               labelMode: formula.display ? .display : .text)
        let (error, image, layout) = source.asImage()
        #if FLOE_UNIFIED_MAC
        guard error == nil, let image, let layout, image.size.width > 0, image.size.width <= 8192,
              image.size.height > 0, image.size.height <= 4096,
              let pixels = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        #else
        guard error == nil, let image, let layout, let pixels = image.cgImage else { return nil }
        #endif
        let rendered = Rendered(image: image, descent: layout.descent)
        cache.setObject(rendered, forKey: key, cost: pixels.bytesPerRow * pixels.height)
        return rendered
    }
}
#endif

/// Bullet/numbered list with hanging indent and recursive children.
private struct MarkdownListView: View {
    let ordered: Bool
    let items: [MarkdownBlock.ListItem]

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { position, item in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(marker(at: position))
                            .font(FloeTheme.Typography.body)
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        MarkdownBlockView.bodyText(item.content)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !item.children.isEmpty {
                        MarkdownBlockSequenceView(blocks: item.children)
                            .padding(.leading, 22)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func marker(at position: Int) -> String {
        ordered ? "\(position + 1)." : "•"
    }
}

/// GFM table rendered as a lazy grid inside a horizontal scroll view so
/// wide tables never clip on a phone.
private struct MarkdownTableView: View {
    let header: [AttributedString]
    let rows: [[AttributedString]]

    @ViewBuilder private func cellText(_ cell: AttributedString, isHeader: Bool) -> some View {
        #if canImport(UIKit) && canImport(SwiftMath)
        let font = isHeader ? FloeTheme.Typography.metadata.weight(.semibold) : FloeTheme.Typography.metadata
        if cell.runs.contains(where: { $0[MarkdownMath.self] != nil }) {
            MarkdownMathText(text: cell, font: font)
        } else {
            Text(cell).font(font).foregroundStyle(isHeader ? .primary : .secondary)
        }
        #elseif FLOE_UNIFIED_MAC
        if cell.runs.contains(where: { $0.link != nil || $0[MarkdownMath.self] != nil }) {
            MacChatLinkText(cell, font: .systemFont(ofSize: NSFont.smallSystemFontSize, weight: isHeader ? .semibold : .regular))
        } else {
            Text(cell).font(isHeader ? FloeTheme.Typography.metadata.weight(.semibold) : FloeTheme.Typography.metadata)
                .foregroundStyle(isHeader ? .primary : .secondary)
        }
        #else
        Text(cell).font(isHeader ? FloeTheme.Typography.metadata.weight(.semibold) : FloeTheme.Typography.metadata)
            .foregroundStyle(isHeader ? .primary : .secondary)
        #endif
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                        cellText(cell, isHeader: true)
                    }
                }
                Divider()
                    .gridCellUnsizedAxes(.horizontal)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            cellText(cell, isHeader: false)
                        }
                    }
                }
            }
            .padding(10)
        }
        .background(FloeTheme.groupedSurface, in: RoundedRectangle(cornerRadius: 10))
        .textSelection(.enabled)
        .accessibilityElement(children: .contain)
    }
}
#endif
