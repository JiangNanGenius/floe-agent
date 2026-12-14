// SPDX-License-Identifier: MPL-2.0
//
// MacMarkupPerformance — off-main Markdown preprocessing and shared, bounded
// formatting caches for the unified macOS reading surface and composer.
//
// Design contract:
// - First paint is never delayed waiting for background work. Cold views may
//   still parse synchronously once, while streaming ticks, prewarm calls and
//   subsequent task switches reuse the prepared AST / NSAttributedString.
// - Only pure values (`String`, `[MarkdownBlock]`, `AttributedString`) cross
//   actor boundaries. AppKit objects (`NSFont`, `NSAttributedString`) stay
//   inside lock-protected stores or explicit `@unchecked Sendable` boxes and
//   are treated as immutable after creation.
// - No workspace, message action, binding, undo manager or callback is cached.

#if FLOE_UNIFIED_MAC
import AppKit
import FloeMarkdown
import Foundation
import SwiftUI
#if canImport(SwiftMath)
import SwiftMath
#endif

/// Explicit cross-actor box for immutable AppKit reference values that the
/// macOS SDK marks `@_nonSendable` (`NSFont`, `NSAttributedString`).
struct MacMarkupSendableBox<Value>: @unchecked Sendable {
    let value: Value
    init(_ value: Value) { self.value = value }
}

// MARK: - Derived font cache

/// Resolving bold/italic/code traits through `NSFontManager` for every run of
/// every paragraph on every task switch is pure repeated work. A base font has
/// at most eight trait combinations, so a tiny locked table removes all
/// repeated font-manager conversions from both main and background formatting.
final class MacMarkupFontCache: @unchecked Sendable {
    static let shared = MacMarkupFontCache()

    private struct Key: Hashable {
        let name: String
        let size: CGFloat
        let intent: UInt
    }

    private let lock = NSLock()
    private var fonts: [Key: NSFont] = [:]

    func resolvedFont(base: NSFont, intent: InlinePresentationIntent?) -> NSFont {
        let key = Key(name: base.fontName, size: base.pointSize, intent: intent?.rawValue ?? 0)
        lock.lock()
        if let cached = fonts[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let resolved = Self.makeFont(base: base, intent: intent)
        lock.lock()
        if fonts.count >= 64 { fonts.removeAll(keepingCapacity: true) }
        fonts[key] = resolved
        lock.unlock()
        return resolved
    }

    /// Creates a base font from a detached task without sending `NSFont`.
    func resolvedBaseFont(named name: String, size: CGFloat) -> NSFont {
        let key = Key(name: name, size: size, intent: 0)
        lock.lock()
        if let cached = fonts[key] {
            lock.unlock()
            return cached
        }
        lock.unlock()
        let created = name.hasPrefix(".") ? NSFont.systemFont(ofSize: size)
            : NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size)
        lock.lock()
        if fonts.count >= 64 { fonts.removeAll(keepingCapacity: true) }
        fonts[key] = created
        lock.unlock()
        return created
    }

    private static func makeFont(base: NSFont, intent: InlinePresentationIntent?) -> NSFont {
        var font = intent?.contains(.code) == true
            ? NSFont.monospacedSystemFont(ofSize: base.pointSize, weight: .regular)
            : base
        if intent?.contains(.stronglyEmphasized) == true {
            font = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        }
        if intent?.contains(.emphasized) == true {
            font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
        }
        return font
    }
}

// MARK: - AttributedString formatting

enum MacMarkupTextFormatter {
    nonisolated static func containsMath(_ content: AttributedString) -> Bool {
        #if canImport(SwiftMath)
        content.runs.contains(where: { $0[MarkdownMath.self] != nil })
        #else
        false
        #endif
    }

    /// Builds the complete `NSAttributedString` off the main actor when no
    /// inline formula attachment is needed. Returns `nil` for math runs so the
    /// main-actor path can resolve `MarkdownMathImageCache` identically to the
    /// original renderer.
    nonisolated static func formatOffMain(
        _ content: AttributedString,
        baseFontName: String,
        baseFontSize: CGFloat
    ) -> MacMarkupSendableBox<NSAttributedString>? {
        guard !containsMath(content) else { return nil }
        let cache = MacMarkupFontCache.shared
        let base = cache.resolvedBaseFont(named: baseFontName, size: baseFontSize)
        let output = NSMutableAttributedString()
        output.beginEditing()
        for run in content.runs {
            let font = cache.resolvedFont(base: base, intent: run.inlinePresentationIntent)
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.labelColor,
            ]
            if let url = run.link { attributes[.link] = url }
            if run.inlinePresentationIntent?.contains(.strikethrough) == true {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            output.append(NSAttributedString(
                string: String(content[run.range].characters),
                attributes: attributes
            ))
        }
        output.endEditing()
        return MacMarkupSendableBox(output)
    }

    /// Exact main-actor equivalent of the original `MacChatLinkText.format`,
    /// using the shared font cache and preserving inline math attachments,
    /// link routing attributes, code styling and strikethrough.
    @MainActor static func format(
        _ content: AttributedString,
        baseFont: NSFont,
        colorScheme: ColorScheme
    ) -> NSAttributedString {
        let cache = MacMarkupFontCache.shared
        let output = NSMutableAttributedString()
        output.beginEditing()
        for run in content.runs {
            let intent = run.inlinePresentationIntent
            let font = cache.resolvedFont(base: baseFont, intent: intent)
            #if canImport(SwiftMath)
            if let formula = run[MarkdownMath.self],
               let rendered = MarkdownMathImageCache.image(
                   for: formula, size: baseFont.pointSize, scheme: colorScheme
               ),
               rendered.image.size.width <= baseFont.pointSize * 14 {
                let attachment = NSTextAttachment()
                attachment.image = rendered.image
                attachment.bounds = CGRect(
                    x: 0, y: -rendered.descent,
                    width: rendered.image.size.width,
                    height: rendered.image.size.height
                )
                let segment = NSMutableAttributedString(attachment: attachment)
                if let url = run.link {
                    segment.addAttribute(
                        .link, value: url,
                        range: NSRange(location: 0, length: segment.length)
                    )
                }
                output.append(segment)
                continue
            }
            #endif
            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.labelColor,
            ]
            if let url = run.link { attributes[.link] = url }
            if intent?.contains(.strikethrough) == true {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            output.append(NSAttributedString(
                string: String(content[run.range].characters),
                attributes: attributes
            ))
        }
        output.endEditing()
        return output
    }
}

// MARK: - Source identity

/// Allocation-free lookup key. Unlike `Data(text.utf8)`, hashing the `String`
/// does not copy up to hundreds of kilobytes on every SwiftUI `body` pass.
/// Every hit is still verified with an exact UTF-8 byte comparison.
struct MacMarkupSourceKey: Hashable, Sendable {
    let byteCount: Int
    let hash: Int

    init(_ source: String) {
        byteCount = source.utf8.count
        hash = source.hashValue
    }

    static func matches(_ lhs: String, _ rhs: String) -> Bool {
        let left = lhs.utf8
        let right = rhs.utf8
        return left.count == right.count && left.elementsEqual(right)
    }
}

// MARK: - Shared bounded prepared store

/// Thread-safe, byte-bounded store for prepared display ASTs and immutable
/// `NSAttributedString`s. All methods are synchronous and safe to call from
/// any actor or detached task.
final class MacMarkupPreparedStore: @unchecked Sendable {
    static let shared = MacMarkupPreparedStore()

    static let maximumDocumentSourceBytes = 512 * 1024
    static let maximumDocumentBlocks = 512
    private static let maximumDocuments = 48
    private static let maximumTotalDocumentBytes = 4 * 1_048_576
    private static let maximumFormattedEntries = 256
    private static let maximumTotalFormattedCharacters = 2 * 1_048_576

    private struct DocumentEntry {
        let source: String
        let blocks: [MarkdownBlock]
        let cost: Int
    }

    private struct FormattedKey: Hashable {
        let contentHash: Int
        let fontName: String
        let fontSize: CGFloat
        /// 0 when no math is present (dynamic `NSColor.labelColor` adapts to
        /// any appearance); 1 = light, 2 = dark when math attachments exist.
        let appearance: Int
    }

    private struct FormattedEntry {
        let content: AttributedString
        let rendered: MacMarkupSendableBox<NSAttributedString>
        let cost: Int
    }

    private let lock = NSLock()
    private var documents: [MacMarkupSourceKey: [DocumentEntry]] = [:]
    private var documentOrder: [MacMarkupSourceKey] = []
    private var documentBytes = 0

    private var formatted: [FormattedKey: [FormattedEntry]] = [:]
    private var formattedOrder: [FormattedKey] = []
    private var formattedCharacters = 0

    private static func appearanceKey(
        for content: AttributedString, scheme: ColorScheme
    ) -> Int {
        guard MacMarkupTextFormatter.containsMath(content) else { return 0 }
        return scheme == .dark ? 2 : 1
    }

    func cachedDocument(for source: String) -> [MarkdownBlock]? {
        guard !source.isEmpty,
              source.utf8.count <= Self.maximumDocumentSourceBytes else { return nil }
        let key = MacMarkupSourceKey(source)
        lock.lock()
        defer { lock.unlock() }
        guard let bucket = documents[key],
              let entry = bucket.first(where: { MacMarkupSourceKey.matches($0.source, source) }) else {
            return nil
        }
        touchDocumentLocked(key)
        return entry.blocks
    }

    func storeDocument(_ blocks: [MarkdownBlock], for source: String) {
        guard !source.isEmpty,
              source.utf8.count <= Self.maximumDocumentSourceBytes,
              blocks.count <= Self.maximumDocumentBlocks else { return }
        let key = MacMarkupSourceKey(source)
        let cost = max(1, key.byteCount)
        lock.lock()
        defer { lock.unlock() }
        if let index = documentOrder.firstIndex(of: key) {
            documentOrder.remove(at: index)
            documentBytes -= documents[key]?.reduce(0) { $0 + $1.cost } ?? 0
            documents.removeValue(forKey: key)
        }
        while !documentOrder.isEmpty,
              (documents.count >= Self.maximumDocuments
               || documentBytes + cost > Self.maximumTotalDocumentBytes) {
            let oldest = documentOrder.removeFirst()
            if let removed = documents.removeValue(forKey: oldest) {
                documentBytes -= removed.reduce(0) { $0 + $1.cost }
            }
        }
        documents[key] = [DocumentEntry(source: source, blocks: blocks, cost: cost)]
        documentOrder.append(key)
        documentBytes += cost
    }

    func cachedFormatted(
        _ content: AttributedString, font: NSFont, colorScheme: ColorScheme
    ) -> NSAttributedString? {
        let key = FormattedKey(
            contentHash: content.hashValue,
            fontName: font.fontName,
            fontSize: font.pointSize,
            appearance: Self.appearanceKey(for: content, scheme: colorScheme)
        )
        lock.lock()
        defer { lock.unlock() }
        guard let bucket = formatted[key],
              let entry = bucket.first(where: { $0.content == content }) else {
            return nil
        }
        touchFormattedLocked(key)
        return entry.rendered.value
    }

    func storeFormatted(
        _ rendered: NSAttributedString,
        for content: AttributedString,
        font: NSFont,
        colorScheme: ColorScheme
    ) {
        guard !content.characters.isEmpty else { return }
        let cost = max(1, rendered.length)
        let key = FormattedKey(
            contentHash: content.hashValue,
            fontName: font.fontName,
            fontSize: font.pointSize,
            appearance: Self.appearanceKey(for: content, scheme: colorScheme)
        )
        lock.lock()
        defer { lock.unlock() }
        if let index = formattedOrder.firstIndex(of: key) {
            formattedOrder.remove(at: index)
            formattedCharacters -= formatted[key]?.reduce(0) { $0 + $1.cost } ?? 0
            formatted.removeValue(forKey: key)
        }
        while !formattedOrder.isEmpty,
              (formatted.count >= Self.maximumFormattedEntries
               || formattedCharacters + cost > Self.maximumTotalFormattedCharacters) {
            let oldest = formattedOrder.removeFirst()
            if let removed = formatted.removeValue(forKey: oldest) {
                formattedCharacters -= removed.reduce(0) { $0 + $1.cost }
            }
        }
        formatted[key] = [FormattedEntry(
            content: content, rendered: MacMarkupSendableBox(rendered), cost: cost
        )]
        formattedOrder.append(key)
        formattedCharacters += cost
    }

    func removeAll() {
        lock.lock()
        documents.removeAll()
        documentOrder.removeAll()
        documentBytes = 0
        formatted.removeAll()
        formattedOrder.removeAll()
        formattedCharacters = 0
        lock.unlock()
    }

    private func touchDocumentLocked(_ key: MacMarkupSourceKey) {
        guard let index = documentOrder.firstIndex(of: key) else { return }
        documentOrder.remove(at: index)
        documentOrder.append(key)
    }

    private func touchFormattedLocked(_ key: FormattedKey) {
        guard let index = formattedOrder.firstIndex(of: key) else { return }
        formattedOrder.remove(at: index)
        formattedOrder.append(key)
    }
}

// MARK: - Background preparation & public prewarm API

struct MacMarkupPreparedPayload: Sendable {
    let blocks: [MarkdownBlock]
    let plainFormatted: [(AttributedString, MacMarkupSendableBox<NSAttributedString>)]
    let mathBlocks: [AttributedString]
}

enum MacMarkupPreparer {
    /// Pure CPU work: block parse → display batching → font/link formatting.
    /// Safe to run on a detached task; never touches SwiftUI state or views.
    nonisolated static func prepareSync(
        _ source: String,
        baseFontName: String,
        baseFontSize: CGFloat
    ) -> MacMarkupPreparedPayload {
        let parsed = MarkdownBlockParser.parse(source)
        let blocks = MarkdownRendererView.displayBlocks(parsed)
        var plain: [(AttributedString, MacMarkupSendableBox<NSAttributedString>)] = []
        var math: [AttributedString] = []
        for block in blocks {
            if Task.isCancelled { break }
            guard case .paragraph(let text) = block, !text.characters.isEmpty else { continue }
            if MacMarkupTextFormatter.containsMath(text) {
                math.append(text)
            } else if let formatted = MacMarkupTextFormatter.formatOffMain(
                text, baseFontName: baseFontName, baseFontSize: baseFontSize
            ) {
                plain.append((text, formatted))
            }
        }
        return MacMarkupPreparedPayload(
            blocks: blocks, plainFormatted: plain, mathBlocks: math
        )
    }

    @MainActor static func commitMath(
        _ payload: MacMarkupPreparedPayload,
        colorScheme: ColorScheme
    ) {
        let font = NSFont.preferredFont(forTextStyle: .callout)
        for text in payload.mathBlocks {
            if MacMarkupPreparedStore.shared.cachedFormatted(
                text, font: font, colorScheme: colorScheme
            ) != nil {
                continue
            }
            let rendered = MacMarkupTextFormatter.format(
                text, baseFont: font, colorScheme: colorScheme
            )
            MacMarkupPreparedStore.shared.storeFormatted(
                rendered, for: text, font: font, colorScheme: colorScheme
            )
        }
    }
}

/// Optional integration point for `HostAgentWorkspace` / history paging.
/// Prewarming runs at most two documents concurrently so background work never
/// starves the main thread while the user types or scrolls.
public enum MacMarkupPrewarmer {
    private final class BatchToken: @unchecked Sendable {
        private let lock = NSLock()
        private var task: Task<Void, Never>?
        func set(_ task: Task<Void, Never>?) {
            lock.lock(); self.task = task; lock.unlock()
        }
        func cancel() {
            lock.lock(); let current = task; task = nil; lock.unlock()
            current?.cancel()
        }
    }

    private static let batch = BatchToken()
    private static let maximumPrewarmSourceBytes = 512 * 1024

    /// Prewarm one settled answer off the main thread.
    public static func prewarm(
        _ source: String, colorScheme: ColorScheme = .light
    ) async {
        let bytes = source.utf8.count
        guard bytes > 0, bytes <= maximumPrewarmSourceBytes else { return }
        if MacMarkupPreparedStore.shared.cachedDocument(for: source) != nil { return }
        let fontBox = await MainActor.run {
            MacMarkupSendableBox(NSFont.preferredFont(forTextStyle: .callout))
        }
        let font = fontBox.value
        let name = font.fontName
        let size = font.pointSize
        let payload = await Task.detached(priority: .utility) {
            MacMarkupPreparer.prepareSync(source, baseFontName: name, baseFontSize: size)
        }.value
        guard !Task.isCancelled else { return }
        MacMarkupPreparedStore.shared.storeDocument(payload.blocks, for: source)
        for (text, rendered) in payload.plainFormatted {
            MacMarkupPreparedStore.shared.storeFormatted(
                rendered.value, for: text, font: font, colorScheme: colorScheme
            )
        }
        if !payload.mathBlocks.isEmpty {
            await MainActor.run { MacMarkupPreparer.commitMath(payload, colorScheme: colorScheme) }
        }
    }

    /// Prewarm a batch of settled answers (for example newly loaded history).
    /// Deduplicates identical bodies and bounds concurrency to two workers.
    public static func prewarm(
        _ sources: [String], colorScheme: ColorScheme = .light
    ) {
        var seen = Set<MacMarkupSourceKey>()
        let unique = sources.filter { source in
            let bytes = source.utf8.count
            guard bytes > 0, bytes <= maximumPrewarmSourceBytes else { return false }
            if MacMarkupPreparedStore.shared.cachedDocument(for: source) != nil { return false }
            return seen.insert(MacMarkupSourceKey(source)).inserted
        }
        guard !unique.isEmpty else { return }
        batch.cancel()
        let task = Task.detached(priority: .utility) {
            await withTaskGroup(of: Void.self) { group in
                var index = 0
                let workers = min(2, unique.count)
                for _ in 0..<workers {
                    let source = unique[index]
                    index += 1
                    group.addTask {
                        await MacMarkupPrewarmer.prewarm(source, colorScheme: colorScheme)
                    }
                }
                while await group.next() != nil {
                    guard !Task.isCancelled, index < unique.count else { continue }
                    let next = unique[index]
                    index += 1
                    group.addTask {
                        await MacMarkupPrewarmer.prewarm(next, colorScheme: colorScheme)
                    }
                }
            }
        }
        batch.set(task)
    }

    public static func cancelAll() {
        batch.cancel()
    }
}

// MARK: - Incremental streaming prefix cache

/// Mac streaming prefix cache that reuses already-parsed completed blocks when
/// append-only prose crosses a proven top-level paragraph boundary (`\n\n`).
///
/// The shared `MarkdownBlockParseCache` clears and reparses the entire
/// completed prefix whenever a new line lands. For long prose answers that
/// turns each streamed paragraph into an O(document) main-thread parse. This
/// cache only appends when the previous prefix:
///   1. is byte-identical at the start of the new completed prefix,
///   2. ends with a blank line (`\n\n`),
///   3. ended in a flushed top-level `.paragraph` (never a list, quote, table
///      or code block, which can legally continue across a single blank line),
///   4. has balanced code fences and display-math delimiters, and
///   5. stays within `MarkdownBlockParser.maximumStreamingCharacters`.
/// Every other input (including sliding 128 KiB windows) falls back to the
/// exact `MarkdownBlockParser.parse` result, so output is byte-for-byte equal
/// to `MarkdownBlockParser.parseStreaming`.
struct MacMarkdownStreamingCache {
    private var parsedPrefix: String = ""
    private var parsedPrefixUTF8Count = 0
    private var parsedBlocks: [MarkdownBlock] = []
    private var delimiters = DelimiterState()
    private var grouped: [MarkdownBlock] = []
    private var groupedCount = 0

    // Keep the parser's canonical blocks intact. Freeze complete ranges of
    // short prose into selectable paragraphs, leaving only the last few rows
    // and the streaming tail to change size on each tick.
    mutating func presentation(for source: String) -> (completed: [MarkdownBlock], tail: [MarkdownBlock]) {
        let parts = streamingParts(for: source)
        while groupedCount + 12 <= parts.completed.count {
            let range = groupedCount..<(groupedCount + 12)
            grouped += MarkdownRendererView.displayBlocks(Array(parts.completed[range]))
            groupedCount = range.upperBound
        }
        return (grouped + parts.completed.dropFirst(groupedCount), parts.tail)
    }

    mutating func reset() {
        parsedPrefix = ""
        parsedPrefixUTF8Count = 0
        parsedBlocks = []
        grouped = []
        groupedCount = 0
        delimiters = DelimiterState()
    }

    mutating func streamingParts(
        for source: String
    ) -> (completed: [MarkdownBlock], tail: [MarkdownBlock]) {
        let window = source.suffix(MarkdownBlockParser.maximumStreamingCharacters)
        guard let newline = Self.streamingBoundary(in: window) else {
            reset()
            return ([], MarkdownBlockParser.parse(String(window)))
        }
        let completed = String(window[...newline])
        let tail = String(window[window.index(after: newline)...])
        let completedBytes = completed.utf8.count

        if completedBytes == parsedPrefixUTF8Count,
           completed.utf8.elementsEqual(parsedPrefix.utf8) {
            return (parsedBlocks, MarkdownBlockParser.parse(tail))
        }

        let blocks: [MarkdownBlock]
        let nextDelimiters: DelimiterState
        if Self.canAppend(from: parsedPrefix, to: completed),
           delimiters.isBalanced,
           case .paragraph? = parsedBlocks.last {
            // `String.UTF8View.Index` is `String.Index`; because `canAppend`
            // proved a byte-identical String prefix, this offset is already on
            // a Character boundary and slices in O(1).
            let splitIndex = completed.utf8.index(
                completed.utf8.startIndex, offsetBy: parsedPrefixUTF8Count
            )
            let suffix = completed[splitIndex...]
            var state = delimiters
            state.consume(suffix)
            nextDelimiters = state
            if suffix.isEmpty {
                blocks = parsedBlocks
            } else {
                blocks = parsedBlocks + MarkdownBlockParser.parse(String(suffix))
            }
        } else {
            grouped = []
            groupedCount = 0
            blocks = MarkdownBlockParser.parse(completed)
            var state = DelimiterState()
            state.consume(completed)
            nextDelimiters = state
        }

        parsedPrefix = completed
        parsedPrefixUTF8Count = completedBytes
        parsedBlocks = blocks
        delimiters = nextDelimiters
        return (blocks, MarkdownBlockParser.parse(tail))
    }

    /// Mirrors `MarkdownBlockParser.streamingBoundary(in:)`, which is
    /// `internal` to `FloeMarkdown`: split at the last newline unless the
    /// trailing line is a standalone display-math closing delimiter.
    private static func streamingBoundary(in window: Substring) -> String.Index? {
        guard let newline = window.lastIndex(of: "\n") else { return nil }
        let lastLine = window[window.index(after: newline)...]
            .trimmingCharacters(in: .whitespaces)
        return lastLine == "$$" || lastLine == "\\]" ? nil : newline
    }

    private static func canAppend(from old: String, to new: String) -> Bool {
        guard !old.isEmpty, old.hasSuffix("\n\n"),
              new.utf8.count <= MarkdownBlockParser.maximumStreamingCharacters else { return false }
        return new.utf8.starts(with: old.utf8)
    }

    /// Incremental fence / display-math delimiter tracker. When a prefix ends
    /// with an open delimiter, the next tick falls back to a full parse until
    /// the delimiter closes again.
    private struct DelimiterState {
        private var fence: (char: Character, length: Int)?
        private var mathClosing: String?

        var isBalanced: Bool { fence == nil && mathClosing == nil }

        mutating func consume(_ source: some StringProtocol) {
            for rawLine in source.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = rawLine.drop(while: { $0 == " " || $0 == "\t" })
                if let open = fence {
                    if line.count >= open.length,
                       line.allSatisfy({ $0 == open.char }) {
                        fence = nil
                    }
                    continue
                }
                if let closing = mathClosing {
                    if line == closing { mathClosing = nil }
                    continue
                }
                if let first = line.first, first == "`" || first == "~" {
                    let run = line.prefix(while: { $0 == first }).count
                    if run >= 3 {
                        fence = (first, run)
                        continue
                    }
                }
                if line.hasPrefix("$$") {
                    let rest = line.dropFirst(2)
                    if !(rest.count >= 2 && rest.hasSuffix("$$")) { mathClosing = "$$" }
                } else if line.hasPrefix("\\[") {
                    let rest = line.dropFirst(2)
                    if !(rest.count >= 2 && rest.hasSuffix("\\]")) { mathClosing = "\\]" }
                }
            }
        }
    }
}
#endif
