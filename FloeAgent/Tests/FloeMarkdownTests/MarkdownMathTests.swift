// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeMarkdown

struct MarkdownMathTests {
    @Test func textbookMathAndRequestedSourceKeepTheirOwnFormats() throws {
        let rendered = #"""
        设 $f(x)$ 在区间 $[a,b]$ 上连续，则

        \[
        f'(\xi) = 0
        \]
        """#
        let rawFormula = #"\frac{1}{2}"#
        let source = "```latex\n\(rawFormula)\n```"
        let textbook = MarkdownBlockParser.parse(rendered)
        let sourceOnly = MarkdownBlockParser.parse(source)
        let both = MarkdownBlockParser.parse(rendered + "\n\n" + source)

        let math = textbook.flatMap { block -> [String] in
            guard case .paragraph(let text) = block else { return [] }
            return text.runs.compactMap { $0[MarkdownMath.self]?.latex }
        }
        #expect(math == ["f(x)", "[a,b]", #"f'(\xi) = 0"#])
        #expect(sourceOnly == [.codeBlock(language: "latex", code: rawFormula)])
        #expect(both == textbook + sourceOnly)
    }

    @Test func preservesInlineSourceAndSkipsCodeCurrenciesAndLinkDestinations() throws {
        let source = #"**Use $a^2$ or \(\sqrt{x}\)**, `echo $a$`, prices $10 and $20, \$30, [link](https://example.invalid/$arg$)."#
        let blocks = MarkdownBlockParser.parse(source)
        guard case .paragraph(let text) = try #require(blocks.first) else { Issue.record("Expected paragraph"); return }
        let formulas = text.runs.compactMap { $0[MarkdownMath.self] }
        #expect(formulas.map(\.latex) == ["a^2", #"\sqrt{x}"#])
        #expect(text.runs.filter { $0[MarkdownMath.self] != nil }.allSatisfy { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        #expect(String(text.characters).contains(#"\(\sqrt{x}\)"#))
        #expect(String(text.characters).contains("$10 and $20"))
        #expect(text.runs.compactMap(\.link).first?.absoluteString.contains("$arg$") == true)
    }

    @Test @MainActor func streamingDisplayFormulaOnlyAppearsAfterClosingDelimiter() throws {
        let cache = MarkdownBlockParseCache()
        let prefix = "Before\n\n$$\n\\frac{1}{2}\n"
        let partial = cache.streamingParts(for: prefix)
        let complete = cache.streamingParts(for: prefix + "$$")
        func display(_ blocks: [MarkdownBlock]) -> [String] {
            blocks.flatMap { block -> [String] in
                guard case .paragraph(let text) = block else { return [] }
                return text.runs.compactMap { $0[MarkdownMath.self] }.filter(\.display).map(\.latex)
            }
        }
        #expect(display(partial.completed + partial.tail).isEmpty)
        #expect(display(complete.completed + complete.tail) == [#"\frac{1}{2}"#])
        #expect(display(MarkdownBlockParser.parse(#"\[ x = y \]"#)) == ["x = y"])
    }
}
