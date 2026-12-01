// FloeMarkdown — Inline Markdown → AttributedString.
//
// SPDX-License-Identifier: MPL-2.0
//
// Inline styling (bold, italic, strikethrough, links, inline code) is
// delegated to the system AttributedString markdown parser with
// `.inlineOnlyPreservingWhitespace` so block markers never leak into
// block payloads and no custom emphasis/link state machine is needed
// (see docs/ARCHITECTURE_AGENT_WORKSPACE.md §1.2, plan C).

import Foundation

/// Renders the inline layer of a Markdown source fragment.
public enum InlineRenderer {

    /// Parses inline Markdown in `source` into an `AttributedString`.
    ///
    /// Block-level syntax is NOT interpreted here: `#` stays literal,
    /// single newlines are preserved, and GFM-only constructs (tables,
    /// strikethrough) fall back to their literal marker characters —
    /// acceptable degradation for agent output. Failures of the system
    /// parser degrade to the raw source string (never crashes, never
    /// drops content).
    public static func render(_ source: String) -> AttributedString {
        guard !source.isEmpty else { return AttributedString() }
        let spans = MarkdownMath.extract(from: source)
        guard !spans.isEmpty else { return parseInline(source) }

        // Give the system parser the complete Markdown, so styles applied
        // around a formula still cover the text on either side of it.
        let marker = "\u{E000}FloeMath"
        guard !source.contains(marker) else { return parseInline(source) }
        var substituted = ""
        var start = source.startIndex
        for (offset, span) in spans.enumerated() {
            substituted += source[start..<span.range.lowerBound]
            substituted += "\(marker)\(offset)\u{E001}"
            start = span.range.upperBound
        }
        substituted += source[start...]
        var parsed = parseInline(substituted)
        // Replacing in order keeps repeated formulas independent and preserves
        // the surrounding attributes from their original Markdown runs.
        for (offset, span) in spans.enumerated() {
            guard let range = parsed.range(of: "\(marker)\(offset)\u{E001}") else { return parseInline(source) }
            var literal = AttributedString(String(source[span.range]))
            if let attributes = parsed[range].runs.first?.attributes { literal.setAttributes(attributes) }
            literal[MarkdownMath.self] = MarkdownMath(latex: span.latex, display: false)
            parsed.replaceSubrange(range, with: literal)
        }
        return parsed
    }

    private static func parseInline(_ source: String) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        if let parsed = try? AttributedString(markdown: source, options: options) {
            return parsed
        }
        return AttributedString(source)
    }
}
