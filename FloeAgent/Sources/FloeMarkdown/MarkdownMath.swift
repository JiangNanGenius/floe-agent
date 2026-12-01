// SPDX-License-Identifier: MPL-2.0
import Foundation

public struct MarkdownMath: Sendable, Hashable, AttributedStringKey {
    public typealias Value = MarkdownMath
    public static let name = "FloeMarkdown.math"
    public static let maximumSourceLength = 1024

    public let latex: String
    public let display: Bool

    static func displayText(source: String, latex: String) -> AttributedString {
        var result = AttributedString(source)
        result[Self.self] = Self(latex: latex, display: true)
        return result
    }

    static func extract(from source: String) -> [(range: Range<String.Index>, latex: String)] {
        var matches: [(Range<String.Index>, String)] = []
        var index = source.startIndex
        var codeWidth: Int?

        while index < source.endIndex {
            let char = source[index]
            let next = source.index(after: index)
            if char == "`" {
                let end = source[index...].firstIndex(where: { $0 != "`" }) ?? source.endIndex
                let width = source.distance(from: index, to: end)
                if codeWidth == width { codeWidth = nil }
                else if codeWidth == nil { codeWidth = width }
                index = end
                continue
            }
            if codeWidth != nil { index = next; continue }

            // A link destination is not conversational text.
            if char == "]", next < source.endIndex, source[next] == "(" {
                index = endOfDestination(in: source, from: next)
                continue
            }
            if char == "<", let end = source[next...].firstIndex(where: { $0 == ">" || $0.isWhitespace }),
               source[end] == ">", source[next..<end].contains(where: { $0 == ":" || $0 == "@" }) {
                index = source.index(after: end)
                continue
            }
            let parentheses = char == "\\" && next < source.endIndex && source[next] == "("
            let dollar = char == "$" && next < source.endIndex && source[next] != "$"
                && !source[next].isWhitespace && (index == source.startIndex || source[source.index(before: index)] != "$")
            if parentheses || dollar {
                let start = parentheses ? source.index(after: next) : next
                if let end = closingDelimiter(in: source, from: start, parentheses: parentheses) {
                    let after = source.index(end, offsetBy: parentheses ? 2 : 1)
                    if end > start {
                        matches.append((index..<after, String(source[start..<end])))
                        if matches.count == 256 { return matches }
                        index = after
                        continue
                    }
                }
            }
            if char == "\\", next < source.endIndex { index = source.index(after: next) }
            else { index = next }
        }
        return matches
    }

    private static func closingDelimiter(in source: String, from start: String.Index,
                                         parentheses: Bool) -> String.Index? {
        var index = start
        let limit = source.index(start, offsetBy: maximumSourceLength, limitedBy: source.endIndex) ?? source.endIndex
        while index < limit {
            let char = source[index]
            let next = source.index(after: index)
            if char.isNewline || char == "`" { return nil }
            if char == "]", next < source.endIndex, source[next] == "(" { return nil }
            if char == "\\" {
                if parentheses, next < source.endIndex, source[next] == ")" { return index }
                index = next < source.endIndex ? source.index(after: next) : next
                continue
            }
            if !parentheses, char == "$" {
                let validClosing = index > start && !source[source.index(before: index)].isWhitespace
                    && (next == source.endIndex || (!source[next].isNumber && source[next] != "$"))
                return validClosing ? index : nil
            }
            index = next
        }
        return nil
    }

    private static func endOfDestination(in source: String, from start: String.Index) -> String.Index {
        var depth = 0
        var index = start
        let limit = source.index(start, offsetBy: 2048, limitedBy: source.endIndex) ?? source.endIndex
        while index < limit {
            let char = source[index]
            index = source.index(after: index)
            if char == "\\", index < source.endIndex { index = source.index(after: index) }
            else if char == "(" { depth += 1 }
            else if char == ")" {
                depth -= 1
                if depth == 0 { return index }
            } else if char.isNewline { break }
        }
        return source.index(after: start)
    }
}
