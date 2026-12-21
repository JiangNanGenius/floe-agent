// SPDX-License-Identifier: MPL-2.0
import Foundation

/// The draft template uses one plain Markdown table. Unsupported currency,
/// formulas, tax rows and incomplete amounts require manual review.
public enum AssistantQuote {
    public static func recalculated(_ markdown: String) throws -> String {
        guard markdown.utf8.count <= 128 * 1024 else { throw AssistantError.inputTooLarge }
        let newline = markdown.contains("\r\n") ? "\r\n" : "\n"
        var lines = markdown.components(separatedBy: newline)
        let local = Locale(identifier: "en_US_POSIX")
        func cells(_ line: String) -> [String] {
            let stripped = line.trimmingCharacters(in: .whitespaces)
            guard stripped.first == "|", stripped.last == "|", stripped.count > 1 else { return [] }
            return stripped.dropFirst().dropLast().components(separatedBy: "|")
                .map { $0.trimmingCharacters(in: .whitespaces) }
        }
        func amount(_ value: String) throws -> Decimal {
            guard value.range(of: #"^[0-9]{1,10}(\.[0-9]{1,4})?$"#, options: .regularExpression) != nil,
                  let result = Decimal(string: value, locale: local) else { throw AssistantError.invalidDraft }
            return result
        }
        func format(_ value: Decimal) -> String {
            let text = NSDecimalNumber(decimal: value).stringValue
            guard let dot = text.firstIndex(of: ".") else { return text + ".00" }
            return text[dot...].count == 2 ? text + "0" : text
        }
        let headers = [["项目", "数量", "单价", "小计"], ["item", "quantity", "unit price", "subtotal"]]
        let candidates = lines.indices.filter { index in
            headers.contains(cells(lines[index]).map { $0.lowercased() })
        }
        guard candidates.count == 1, let start = candidates.first, start + 3 < lines.count else {
            throw AssistantError.invalidDraft
        }
        let divider = cells(lines[start + 1])
        guard divider.count == 4, divider.allSatisfy({
            $0.range(of: #"^:?-{3,}:?$"#, options: .regularExpression) != nil
        }) else { throw AssistantError.invalidDraft }
        var sum = Decimal.zero
        var final = false
        for index in (start + 2)..<lines.count {
            var fields = cells(lines[index])
            if fields.isEmpty { break }
            guard !final, fields.count == 4, !fields[0].isEmpty else { throw AssistantError.invalidDraft }
            if ["合计", "总计", "total"].contains(fields[0].lowercased()) {
                guard index > start + 2, fields[1].isEmpty, fields[2].isEmpty else { throw AssistantError.invalidDraft }
                fields[3] = format(sum)
                final = true
            } else {
                let quantity = try amount(fields[1])
                guard quantity > 0 else { throw AssistantError.invalidDraft }
                var subtotal = try quantity * amount(fields[2])
                var rounded = Decimal.zero
                NSDecimalRound(&rounded, &subtotal, 2, .plain)
                sum += rounded
                fields[3] = format(rounded)
            }
            lines[index] = "| " + fields.joined(separator: " | ") + " |"
        }
        guard final else { throw AssistantError.invalidDraft }
        return lines.joined(separator: newline)
    }
}
