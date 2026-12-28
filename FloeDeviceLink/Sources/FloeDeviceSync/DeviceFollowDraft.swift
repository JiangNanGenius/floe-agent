// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Deterministic, local projection. No shell, model, external links, price lookup or project writes.
enum DeviceFollowDraft {
    struct Input: Codable, Sendable {
        let name: String
        let text: String
    }

    static func accepts(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["md", "txt", "csv"].contains((lower as NSString).pathExtension)
            && !lower.hasPrefix(".") && !lower.hasPrefix("~")
            && !["password", "secret", "credential", "token", "api_key", "apikey", "private_key", "密钥", "密码"]
                .contains(where: lower.contains)
    }

    private static func number(_ raw: String) -> Decimal? {
        let parts = raw.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2, let first = parts.first, (1...12).contains(first.count),
              parts.count == 1 || (1...4).contains(parts[1].count),
              parts.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { return nil }
        return Decimal(string: raw, locale: Locale(identifier: "en_US_POSIX"))
    }

    // Same quote rules as CSVTableReader, without the building module. Only
    // quoted comma records need this path. Never price a continuation line.
    private static func quotedRecord(_ first: Substring, in text: String,
                                     rows: inout ArraySlice<Substring>, count: inout Int) -> [String]? {
        var row = first
        var fields: [String] = []
        var field = ""
        var quoted = false
        var closed = false
        while true {
            // Count the original UTF-8 bytes, including embedded CRLF and empty lines.
            guard text[first.startIndex..<row.endIndex].utf8.count <= 1024 else { return nil }
            for scalar in row.unicodeScalars {
                if quoted {
                    if scalar == "\"" { quoted = false; closed = true }
                    else { field.unicodeScalars.append(scalar) }
                } else if scalar == "," {
                    fields.append(field.trimmingCharacters(in: .whitespaces))
                    field = ""
                    closed = false
                } else if scalar == "\"" {
                    if closed { field.append("\"") } // doubled quote
                    else if !field.isEmpty { return nil }
                    quoted = true
                    closed = false
                } else {
                    guard !closed else { return nil }
                    field.unicodeScalars.append(scalar)
                }
            }
            if !quoted {
                fields.append(field.trimmingCharacters(in: .whitespaces))
                return fields
            }
            guard count < 512, let continuation = rows.popFirst() else { return nil }
            count += 1
            row = continuation
            field.append(" ") // keep one displayed item on one line
        }
    }

    // Store only path and content digests. A deletion forgets that path,
    // but cannot pull unrelated, previously handled rows into a new draft.
    static func render(_ inputs: [Input], kind: DeviceFollowKind, previous: [String: String]?,
                       legacyDigest: String?, at: Int64) throws
        -> (versions: [String: String], check: DeviceFollowCheck) {
        var versions: [String: String] = [:]
        var usable: [Input] = []
        var hasText = false
        for input in inputs {
            let key = deviceDigest(Data(input.name.utf8))
            let digest = deviceDigest(Data(input.text.utf8))
            versions[key] = digest
            guard !input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            hasText = true
            if previous?[key] != digest { usable.append(input) }
        }
        guard hasText else { return (versions, .init(at: at, outcome: .empty)) }
        if let legacyDigest, previous == nil, try deviceDigest(deviceCanonical(inputs)) == legacyDigest {
            return (versions, .init(at: at, outcome: .unchanged))
        }
        guard !usable.isEmpty else { return (versions, .init(at: at, outcome: .unchanged)) }
        let zh = Locale.preferredLanguages.first?.hasPrefix("zh") == true
        let review = zh ? "待核对" : "Verify"
        var lines = [kind == .quote ? (zh ? "报价草稿" : "Quote draft") : (zh ? "项目简报" : "Project brief")]
        var remaining = 7900
        var truncated = false
        func append(_ line: String) {
            guard !truncated else { return }
            remaining -= line.utf8.count + 1
            if remaining < 0 { truncated = true; return }
            lines.append(line)
        }
        for input in usable {
            try Task.checkCancellation()
            append("【" + input.name + "】")
            let text = input.text.trimmingCharacters(in: CharacterSet(charactersIn: "\u{feff}"))
            var columns: Character?
            var count = 0
            let csv = input.name.lowercased().hasSuffix(".csv")
            var rows = text.split(maxSplits: 512, whereSeparator: \.isNewline)[...]
            // split's last element can be the entire unparsed suffix. It is
            // never safe to use it as one field or continuation.
            let omitted = kind == .quote && rows.count > 512
            if omitted { rows = rows.prefix(512) }
            while let row = rows.popFirst() {
                if truncated { break }
                var line = String(row).trimmingCharacters(in: .whitespaces)
                if line.isEmpty { continue }
                if count >= 512 { truncated = true; break }
                count += 1
                var parsed: [String]?
                if kind == .quote, columns != "|", csv || columns == ",", row.utf8.contains(0x22) {
                    guard let fields = quotedRecord(row, in: text, rows: &rows, count: &count) else {
                        append(zh ? "CSV 记录格式异常或过长，未计算该记录及后续内容，请核对原件。"
                                  : "Invalid or oversized CSV record. Check the source. This record and the rest of this file were skipped.")
                        break
                    }
                    parsed = fields
                    line = fields.joined(separator: ",")
                }
                if line.utf8.count > 1024 {
                    append(String(line.prefix(160)) + "… · " + review)
                    continue
                }
                if kind == .brief {
                    if count <= 6 { append("• " + line) }
                    else { append("…"); break }
                    continue
                }
                let separator: Character = columns ?? (parsed == nil && line.contains("|") ? "|" : ",")
                var cells = parsed ?? line.split(separator: separator, omittingEmptySubsequences: false)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                if separator == "|" {
                    if cells.first == "" { cells.removeFirst() }
                    if cells.last == "" { cells.removeLast() }
                }
                let header = cells.map { $0.lowercased() }
                if header == ["项目","数量","单价"] || header == ["item","quantity","unit price"] {
                    columns = separator
                    continue
                }
                if columns == "|" && cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0 == "-" || $0 == ":" } }) { continue }
                guard columns != nil, cells.count == 3, !cells[0].isEmpty,
                      let quantity = number(cells[1]), quantity > 0, let price = number(cells[2])
                else { append("• " + line + " · " + review); continue }
                let subtotal = NSDecimalNumber(decimal: quantity * price).stringValue
                append("• " + cells[0] + " · " + cells[1] + " × " + cells[2] +
                       (zh ? " · 小计 " : " · Subtotal ") + subtotal)
            }
            if omitted { truncated = true }
        }
        if truncated { lines.append(zh ? "部分资料未列出，请核对原件。" : "Partial draft. Check the source documents.") }
        return (versions, .init(at: at, outcome: .draft, draft: lines.joined(separator: "\n")))
    }
}
