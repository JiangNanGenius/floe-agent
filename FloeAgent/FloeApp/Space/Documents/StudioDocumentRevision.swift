// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeDocuments

// MARK: - Text outline

struct StudioTextHeading: Codable, Equatable, Sendable, Identifiable {
    /// Document-order index (stable while the text is unchanged).
    let id: Int
    /// 1...6 (`#` count, or 1/2 for setext `=` / `-` underlines).
    let level: Int
    let title: String
    /// 0-based line index of the heading's first line.
    let line: Int
    /// UTF-16 offset of the heading's first character (NSRange space).
    let utf16Location: Int
}

/// Pure Markdown/text heading extraction over the live buffer. Fenced code
/// blocks (``` / ~~~) never contribute headings. Bounded so a large paste
/// cannot stall the editor or a tool read.
enum StudioTextOutline {
    static let maximumHeadings = 500

    static func headings(in text: String) -> [StudioTextHeading] {
        guard text.utf8.count <= 4 * 1_024 * 1_024 else { return [] }
        var result: [StudioTextHeading] = []
        var utf16Offset = 0
        var lineIndex = 0
        var fence: (marker: Character, length: Int)?
        var previous: (text: String, trimmed: String, utf16: Int, line: Int)?
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        for (index, lineSub) in lines.enumerated() {
            let line = String(lineSub)
            let lineUTF16 = line.utf16.count
            let currentOffset = utf16Offset
            defer {
                utf16Offset += lineUTF16 + (index + 1 < lines.count ? 1 : 0)
                lineIndex += 1
            }
            let trimmed = line.drop(while: { $0 == " " || $0 == "\t" })
            let indent = line.utf16.count - trimmed.utf16.count
            if indent <= 3 {
                let first = trimmed.first
                let run = first.map { ch in trimmed.prefix(while: { $0 == ch }).count } ?? 0
                if let active = fence {
                    if first == active.marker, run >= active.length,
                       trimmed.dropFirst(run).allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }) {
                        fence = nil
                    }
                    previous = nil
                    continue
                }
                if let first, (first == "`" || first == "~"), run >= 3 {
                    fence = (first, run)
                    previous = nil
                    continue
                }
                if (1...6).contains(run), first == "#" {
                    let rest = trimmed.dropFirst(run)
                    if rest.isEmpty || rest.first == " " || rest.first == "\t" {
                        var title = rest.trimmingCharacters(in: .whitespaces)
                        while title.hasSuffix("#") { title.removeLast() }
                        title = title.trimmingCharacters(in: .whitespaces)
                        if !title.isEmpty {
                            result.append(.init(id: result.count, level: run, title: title,
                                                line: lineIndex, utf16Location: currentOffset))
                        }
                        previous = nil
                        if result.count >= maximumHeadings { return result }
                        continue
                    }
                }
                // Setext underline: a non-empty previous line followed by === or ---.
                if let prior = previous, indent <= 3, let first, (first == "=" || first == "-"),
                   run >= 1, trimmed.dropFirst(run).allSatisfy({ $0 == " " || $0 == "\t" || $0 == "\r" }),
                   !prior.trimmed.isEmpty, !prior.trimmed.hasPrefix(">") {
                    let title = prior.trimmed.trimmingCharacters(in: .whitespaces)
                    if !title.isEmpty {
                        result.append(.init(id: result.count, level: first == "=" ? 1 : 2,
                                            title: title, line: prior.line, utf16Location: prior.utf16))
                        if result.count >= maximumHeadings { return result }
                    }
                    previous = nil
                    continue
                }
            }
            previous = line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : (line, String(trimmed), currentOffset, lineIndex)
        }
        return result
    }
}

// MARK: - Text diff preview

struct StudioTextDiffLine: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case context, added, removed }
    let kind: Kind
    let text: String
    /// 1-based line number in the old buffer (nil for added lines).
    let oldLine: Int?
    /// 1-based line number in the new buffer (nil for removed lines).
    let newLine: Int?
}

struct StudioTextDiffHunk: Codable, Equatable, Sendable {
    let oldStart: Int
    let newStart: Int
    let lines: [StudioTextDiffLine]
}

struct StudioTextDiffPreview: Codable, Equatable, Sendable {
    let addedLines: Int
    let removedLines: Int
    let unchangedLines: Int
    let truncated: Bool
    let hunks: [StudioTextDiffHunk]

    var isEmpty: Bool { addedLines == 0 && removedLines == 0 }
}

/// Bounded line diff used for assistant edit previews, receipts and history
/// recovery. Trims common prefix/suffix, then runs LCS on the changed middle
/// when the quadratic budget allows; otherwise falls back to one exact
/// remove/add block so large documents never stall the caller.
enum StudioTextDiff {
    static func preview(before: String, after: String,
                        contextLines: Int = 2, maximumLines: Int = 400) -> StudioTextDiffPreview {
        let oldLines = before.components(separatedBy: "\n")
        let newLines = after.components(separatedBy: "\n")
        var prefix = 0
        while prefix < oldLines.count, prefix < newLines.count, oldLines[prefix] == newLines[prefix] {
            prefix += 1
        }
        var suffix = 0
        while suffix < oldLines.count - prefix, suffix < newLines.count - prefix,
              oldLines[oldLines.count - 1 - suffix] == newLines[newLines.count - 1 - suffix] {
            suffix += 1
        }
        let oldMiddle = Array(oldLines[prefix..<(oldLines.count - suffix)])
        let newMiddle = Array(newLines[prefix..<(newLines.count - suffix)])
        let operations: [StudioTextDiffLine]
        if oldMiddle.isEmpty && newMiddle.isEmpty {
            operations = []
        } else if oldMiddle.count * newMiddle.count <= 250_000, oldMiddle.count <= 4_000, newMiddle.count <= 4_000 {
            operations = lcs(oldMiddle: oldMiddle, newMiddle: newMiddle, startOld: prefix + 1, startNew: prefix + 1)
        } else {
            var block: [StudioTextDiffLine] = []
            for (index, line) in oldMiddle.enumerated() {
                block.append(.init(kind: .removed, text: line, oldLine: prefix + 1 + index, newLine: nil))
            }
            for (index, line) in newMiddle.enumerated() {
                block.append(.init(kind: .added, text: line, oldLine: nil, newLine: prefix + 1 + index))
            }
            operations = block
        }
        let added = operations.reduce(0) { $0 + ($1.kind == .added ? 1 : 0) }
        let removed = operations.reduce(0) { $0 + ($1.kind == .removed ? 1 : 0) }
        let unchanged = oldLines.count - removed
        let (hunks, truncated) = makeHunks(operations: operations, oldLines: oldLines, newLines: newLines,
                                           prefix: prefix, suffix: suffix, context: max(0, contextLines),
                                           maximumLines: max(1, maximumLines))
        return StudioTextDiffPreview(addedLines: added, removedLines: removed,
                                     unchangedLines: max(0, unchanged),
                                     truncated: truncated, hunks: hunks)
    }

    private static func lcs(oldMiddle: [String], newMiddle: [String],
                            startOld: Int, startNew: Int) -> [StudioTextDiffLine] {
        let n = oldMiddle.count, m = newMiddle.count, width = m + 1
        var table = [Int](repeating: 0, count: (n + 1) * (m + 1))
        if n > 0, m > 0 {
            for i in stride(from: n - 1, through: 0, by: -1) {
                let row = i * width, next = (i + 1) * width
                for j in stride(from: m - 1, through: 0, by: -1) {
                    table[row + j] = oldMiddle[i] == newMiddle[j]
                        ? table[next + j + 1] + 1
                        : max(table[next + j], table[row + j + 1])
                }
            }
        }
        var result: [StudioTextDiffLine] = []
        result.reserveCapacity(n + m)
        var i = 0, j = 0
        while i < n, j < m {
            if oldMiddle[i] == newMiddle[j] {
                result.append(.init(kind: .context, text: oldMiddle[i], oldLine: startOld + i, newLine: startNew + j))
                i += 1; j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                result.append(.init(kind: .removed, text: oldMiddle[i], oldLine: startOld + i, newLine: nil))
                i += 1
            } else {
                result.append(.init(kind: .added, text: newMiddle[j], oldLine: nil, newLine: startNew + j))
                j += 1
            }
        }
        while i < n {
            result.append(.init(kind: .removed, text: oldMiddle[i], oldLine: startOld + i, newLine: nil))
            i += 1
        }
        while j < m {
            result.append(.init(kind: .added, text: newMiddle[j], oldLine: nil, newLine: startNew + j))
            j += 1
        }
        return result
    }

    private static func makeHunks(operations: [StudioTextDiffLine], oldLines: [String], newLines: [String],
                                  prefix: Int, suffix: Int, context: Int,
                                  maximumLines: Int) -> (hunks: [StudioTextDiffHunk], truncated: Bool) {
        guard !operations.isEmpty else { return ([], false) }
        var keep = Set<Int>()
        for (index, op) in operations.enumerated() where op.kind != .context {
            let lower = max(0, index - context), upper = min(operations.count - 1, index + context)
            if lower <= upper { keep.formUnion(lower...upper) }
        }
        let lastOp = operations.lastIndex(where: { $0.kind != .context }) ?? -1
        let firstOp = operations.firstIndex(where: { $0.kind != .context }) ?? 0
        let leading = min(context, prefix, firstOp)
        let trailing = min(context, suffix, max(0, operations.count - 1 - lastOp))
        let planned = leading + keep.count + trailing
        var truncated = planned > maximumLines

        var hunks: [StudioTextDiffHunk] = []
        var current: [StudioTextDiffLine] = []
        var emitted = 0
        func flush() {
            guard !current.isEmpty else { return }
            hunks.append(.init(oldStart: current.first?.oldLine ?? 1,
                               newStart: current.first?.newLine ?? 1, lines: current))
            current = []
        }
        func append(_ line: StudioTextDiffLine) -> Bool {
            guard emitted < maximumLines else { truncated = true; return false }
            current.append(line); emitted += 1
            return true
        }
        if leading > 0 {
            for offset in (firstOp - leading)..<firstOp {
                let oldNumber = offset + 1
                if !append(.init(kind: .context, text: oldLines[offset], oldLine: oldNumber, newLine: oldNumber)) { break }
            }
        }
        if emitted < maximumLines {
            var previousKept: Int?
            for index in operations.indices where keep.contains(index) {
                if let previousKept, index > previousKept + 1 { flush() }
                if !append(operations[index]) { break }
                previousKept = index
            }
        }
        if emitted < maximumLines, trailing > 0 {
            flush()
            let oldStart = oldLines.count - suffix
            let newStart = newLines.count - suffix
            for offset in 0..<trailing where oldStart + offset < oldLines.count && newStart + offset < newLines.count {
                if !append(.init(kind: .context, text: oldLines[oldStart + offset],
                                 oldLine: oldStart + offset + 1, newLine: newStart + offset + 1)) { break }
            }
        }
        flush()
        return (hunks, truncated)
    }
}

// MARK: - Text history entries

struct StudioTextHistoryEntry: Codable, Equatable, Sendable, Identifiable {
    let id: UUID
    let fileName: String
    let byteCount: Int
    let sha256: String
    let modifiedAt: Date
}

struct StudioTextHistoryItem: Codable, Equatable, Sendable {
    let entry: StudioTextHistoryEntry
    let addedLines: Int
    let removedLines: Int
}

struct StudioTextHistorySummary: Codable, Equatable, Sendable {
    let projectID: UUID
    let revision: String
    let canUndo: Bool
    let truncated: Bool
    let items: [StudioTextHistoryItem]
}

struct StudioTextEditReceipt: Codable, Equatable, Sendable {
    let projectID: UUID
    let action: String
    let baseRevision: String
    let revision: String
    let diff: StudioTextDiffPreview
    let canUndo: Bool
    let outline: [StudioTextHeading]
}

// MARK: - Office visible-field diff and receipts

struct StudioOfficeFieldChange: Codable, Equatable, Sendable, Identifiable {
    var id: String { fieldID }
    let fieldID: String
    let section: String
    let label: String
    let before: String
    let after: String
    let isNewCell: Bool
}

struct StudioOfficeEditPreview: Codable, Equatable, Sendable {
    let projectID: UUID
    let format: String
    let baseRevision: String
    let changes: [StudioOfficeFieldChange]
    let needsRecalculation: Bool
    var totalChanges: Int = 0
    var truncated: Bool = false

    var summary: String {
        let count = totalChanges > 0 ? totalChanges : changes.count
        return IDELanguageRunText.t("将修改 \(count) 个可见字段",
                                    "Will update \(count) visible field(s)")
    }

    /// Tool payloads are capped at 96 KiB; bound very large previews while
    /// keeping the exact total count and truncation flag explicit.
    func boundedForTool(maxChanges: Int = 80, maxFieldBytes: Int = 2_000) -> Self {
        var copy = self
        copy.totalChanges = changes.count
        let clipped = changes.prefix(maxChanges).map { change in
            StudioOfficeFieldChange(fieldID: change.fieldID, section: change.section, label: change.label,
                                    before: String(change.before.prefix(maxFieldBytes)),
                                    after: String(change.after.prefix(maxFieldBytes)),
                                    isNewCell: change.isNewCell)
        }
        copy = Self(projectID: projectID, format: format, baseRevision: baseRevision,
                    changes: clipped, needsRecalculation: needsRecalculation,
                    totalChanges: changes.count,
                    truncated: changes.count > maxChanges
                        || zip(changes, clipped).contains { pair in
                            pair.0.before != pair.1.before || pair.0.after != pair.1.after
                        })
        return copy
    }
}

struct StudioOfficeEditReceipt: Codable, Equatable, Sendable {
    let projectID: UUID
    let action: String
    let baseRevision: String
    let revision: String
    let changes: [StudioOfficeFieldChange]
    let undoBatchID: String?
    let canUndo: Bool
    let needsRecalculation: Bool
    let verifiedFields: Int
    let openURL: String

    func boundedForTool(maxChanges: Int = 80, maxFieldBytes: Int = 2_000) -> Self {
        guard changes.count > maxChanges || changes.contains(where: { $0.before.utf8.count > maxFieldBytes || $0.after.utf8.count > maxFieldBytes }) else {
            return self
        }
        let clipped = changes.prefix(maxChanges).map { change in
            StudioOfficeFieldChange(fieldID: change.fieldID, section: change.section, label: change.label,
                                    before: String(change.before.prefix(maxFieldBytes)),
                                    after: String(change.after.prefix(maxFieldBytes)),
                                    isNewCell: change.isNewCell)
        }
        return Self(projectID: projectID, action: action, baseRevision: baseRevision, revision: revision,
                    changes: clipped, undoBatchID: undoBatchID, canUndo: canUndo,
                    needsRecalculation: needsRecalculation, verifiedFields: verifiedFields, openURL: openURL)
    }
}

struct StudioOfficeHistoryRecord: Codable, Equatable, Sendable, Identifiable {
    /// Lowercase batch UUID; also the snapshot file stem.
    let id: String
    let fileExtension: String
    let baseRevision: String
    let committedRevision: String
    let fieldCount: Int
    let committedAt: Date
    var undoneAt: Date?
    /// Write-ahead phase; `nil` on pre-435 journals means `.committed`.
    var phase: StudioOfficeTransactionPhase?
    /// Write-ahead fence persisted before an undo replaces the original.
    var undoPreparedAt: Date?
    /// Bounded, user-safe reason when automatic reconciliation fences undo.
    var failure: String?
    /// Canonical digest of the requested field updates for idempotent replay.
    var updatesDigest: String?

    var isUndoable: Bool {
        undoneAt == nil && undoPreparedAt == nil && (phase ?? .committed) == .committed && failure == nil
    }

    init(id: String, fileExtension: String, baseRevision: String, committedRevision: String,
         fieldCount: Int, committedAt: Date, undoneAt: Date? = nil,
         phase: StudioOfficeTransactionPhase? = nil, undoPreparedAt: Date? = nil,
         failure: String? = nil, updatesDigest: String? = nil) {
        self.id = id
        self.fileExtension = fileExtension
        self.baseRevision = baseRevision
        self.committedRevision = committedRevision
        self.fieldCount = fieldCount
        self.committedAt = committedAt
        self.undoneAt = undoneAt
        self.phase = phase
        self.undoPreparedAt = undoPreparedAt
        self.failure = failure
        self.updatesDigest = updatesDigest
    }

    private enum CodingKeys: String, CodingKey {
        case id, fileExtension, baseRevision, committedRevision, fieldCount, committedAt
        case undoneAt, phase, undoPreparedAt, failure, updatesDigest
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(String.self, forKey: .id)
        fileExtension = try container.decode(String.self, forKey: .fileExtension)
        baseRevision = try container.decode(String.self, forKey: .baseRevision)
        committedRevision = try container.decode(String.self, forKey: .committedRevision)
        fieldCount = try container.decode(Int.self, forKey: .fieldCount)
        committedAt = try container.decode(Date.self, forKey: .committedAt)
        undoneAt = try container.decodeIfPresent(Date.self, forKey: .undoneAt)
        phase = try container.decodeIfPresent(StudioOfficeTransactionPhase.self, forKey: .phase)
        undoPreparedAt = try container.decodeIfPresent(Date.self, forKey: .undoPreparedAt)
        failure = try container.decodeIfPresent(String.self, forKey: .failure)
        updatesDigest = try container.decodeIfPresent(String.self, forKey: .updatesDigest)
    }
}

struct StudioOfficeHistoryItem: Codable, Equatable, Sendable {
    let record: StudioOfficeHistoryRecord
    let available: Bool
}

struct StudioOfficeHistorySummary: Codable, Equatable, Sendable {
    let projectID: UUID
    let revision: String
    let canUndo: Bool
    let nextUndoBatchID: String?
    let truncated: Bool
    let items: [StudioOfficeHistoryItem]
}

enum StudioOfficeFieldDiff {
    static let maximumUpdates = 500
    static let maximumValueBytes = 100_000

    static func validate(_ updates: [String: String]) throws {
        guard (1...maximumUpdates).contains(updates.count),
              updates.values.allSatisfy({ $0.utf8.count <= maximumValueBytes }) else {
            throw FloeError.validationFailed(IDELanguageRunText.t(
                "请提供 1–500 个有界的字段修改（每个不超过 100 KB）。",
                "Provide 1–500 bounded field updates (each at most 100 KB)."))
        }
    }

    static func make(projectID: UUID, file: URL, updates: [String: String]) throws -> StudioOfficeEditPreview {
        try validate(updates)
        let page = try StudioOfficePage.inspect(file, updates: updates)
        let existing = Dictionary(uniqueKeysWithValues: page.fields.map { ($0.id, $0) })
        let changes = updates.keys.sorted().compactMap { key -> StudioOfficeFieldChange? in
            let after = updates[key] ?? ""
            if let field = existing[key] {
                guard field.text != after else { return nil }
                return .init(fieldID: key, section: field.section, label: field.label,
                             before: field.text, after: after, isNewCell: false)
            }
            return .init(fieldID: key, section: key.components(separatedBy: "|c|").first ?? "",
                         label: key.components(separatedBy: "|c|").last ?? key,
                         before: "", after: after, isNewCell: true)
        }
        guard !changes.isEmpty else {
            throw FloeError.validationFailed(IDELanguageRunText.t(
                "没有需要应用的字段修改。",
                "There are no field changes to apply."))
        }
        let isWorkbook = page.format == OfficeDocumentKind.workbook.rawValue
        let formulaProbe: Bool? = isWorkbook
            ? try? OfficeOutputSnapshot.capture(url: file).formulaCells.isEmpty : nil
        let hasFormulas = isWorkbook && formulaProbe == false
        let formulaWritten = changes.contains { $0.after.hasPrefix("=") }
        return .init(projectID: projectID, format: page.format, baseRevision: page.revision,
                     changes: changes, needsRecalculation: hasFormulas || formulaWritten)
    }

    /// Reopen proof: every requested field reads back verbatim AND unchanged
    /// package structure (entries, media, tables, slides, sheets) is preserved.
    static func verify(staged: URL, before: OfficeOutputSnapshot,
                       updates: [String: String]) throws -> OfficeOutputSnapshot {
        let after = try OfficeOutputSnapshot.capture(url: staged)
        guard after.entryCount == before.entryCount,
              after.wordMediaCount == before.wordMediaCount,
              after.tables.count == before.tables.count,
              after.slideCount == before.slideCount,
              after.presentationMediaCount == before.presentationMediaCount,
              after.sheetNamesInOrder == before.sheetNamesInOrder else {
            throw OfficeDocumentError.verificationFailed
        }
        let page = try StudioOfficePage.inspect(staged)
        let values = Dictionary(uniqueKeysWithValues: page.fields.map { ($0.id, $0.text) })
        guard updates.allSatisfy({ (values[$0.key] ?? "") == $0.value }) else {
            throw OfficeDocumentError.verificationFailed
        }
        return after
    }

    /// Canonical digest binding an idempotent batch ID to its exact updates.
    static func digest(of updates: [String: String]) -> String {
        let canonical = updates.keys.sorted().map { [$0, updates[$0] ?? ""] }
        let data = (try? JSONEncoder().encode(canonical)) ?? Data()
        return FloeDigest.sha256Hex(data)
    }

    /// Visible-field diff between two inspected revisions of the same package.
    static func changes(from current: StudioOfficePage, to restored: StudioOfficePage) -> [StudioOfficeFieldChange] {
        let currentValues = Dictionary(uniqueKeysWithValues: current.fields.map { ($0.id, $0) })
        let restoredValues = Dictionary(uniqueKeysWithValues: restored.fields.map { ($0.id, $0) })
        let keys = Set(currentValues.keys).union(restoredValues.keys).sorted()
        return keys.compactMap { key -> StudioOfficeFieldChange? in
            let before = currentValues[key]?.text ?? ""
            let after = restoredValues[key]?.text ?? ""
            guard before != after else { return nil }
            let source = restoredValues[key] ?? currentValues[key]
            return .init(fieldID: key, section: source?.section ?? "", label: source?.label ?? key,
                         before: before, after: after, isNewCell: currentValues[key] == nil)
        }
    }
}

/// Durable per-original undo journal for structured Office original edits.
/// Snapshots live beside (never inside) `Original/` in `OfficeHistory/`; only
/// lowercase UUID batch names are accepted, so a model can never steer a path.
nonisolated enum StudioOfficeHistoryStore {
    static let maximumEntries = 20
    private static let lock = NSLock()

    private static func directory(for projectDirectory: URL) -> URL {
        projectDirectory.appendingPathComponent("OfficeHistory", isDirectory: true)
    }

    private static func journalURL(for projectDirectory: URL) -> URL {
        directory(for: projectDirectory).appendingPathComponent("journal.json")
    }

    static func snapshotURL(for projectDirectory: URL, batchID: String,
                            fileExtension: String) throws -> URL {
        guard let uuid = UUID(uuidString: batchID) else { throw PersonalContentError.invalidProject }
        let canonicalID = uuid.uuidString.lowercased()
        let ext = fileExtension.lowercased()
        let allowed: Set<String> = ["docx", "xlsx", "pptx"]
        guard canonicalID == batchID.lowercased(), allowed.contains(ext) else {
            throw PersonalContentError.invalidProject
        }
        return directory(for: projectDirectory)
            .appendingPathComponent(canonicalID)
            .appendingPathExtension(ext)
    }

    private static func readRecordsStrict(projectDirectory: URL) throws -> [StudioOfficeHistoryRecord] {
        let url = journalURL(for: projectDirectory)
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let data = try? Data(contentsOf: url, options: [.mappedIfSafe]),
              data.count <= 256 * 1_024,
              let records = try? JSONDecoder().decode([StudioOfficeHistoryRecord].self, from: data) else {
            throw StudioOfficeTransactionError.historyCorrupted
        }
        return records.filter { UUID(uuidString: $0.id) != nil }.sorted { $0.committedAt > $1.committedAt }
    }

    private static func writeRecords(_ records: [StudioOfficeHistoryRecord], projectDirectory: URL) throws {
        let folder = directory(for: projectDirectory)
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw PersonalContentError.invalidProject
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(Array(records.prefix(maximumEntries))).write(to: journalURL(for: projectDirectory), options: .atomic)
    }

    /// Read-only journal snapshot. Reconciliation runs explicitly at open,
    /// recovery-retry and transaction boundaries so a concurrent reader can
    /// never delete a staged snapshot or settle an in-flight write-ahead entry.
    static func recordsThrowing(projectDirectory: URL) throws -> [StudioOfficeHistoryRecord] {
        lock.lock(); defer { lock.unlock() }
        return try readRecordsStrict(projectDirectory: projectDirectory)
    }

    static func records(projectDirectory: URL) -> [StudioOfficeHistoryRecord] {
        (try? recordsThrowing(projectDirectory: projectDirectory)) ?? []
    }

    /// Read-only undo lookup: only a fully committed, unfenced entry whose
    /// verified snapshot matches the actual original bytes is offered.
    static func latestActive(projectDirectory: URL, committedRevision: String? = nil) -> StudioOfficeHistoryRecord? {
        lock.lock(); defer { lock.unlock() }
        guard let all = try? readRecordsStrict(projectDirectory: projectDirectory) else { return nil }
        let expected: String?
        if let committedRevision {
            expected = committedRevision.lowercased()
        } else if let original = PersonalOfficeOriginalFactory.locateOriginal(in: projectDirectory),
                  let digest = try? FloeDigest.sha256Hex(ofFileAt: original) {
            // An unfiltered query (e.g. `studio.read`'s canUndoOriginal) must
            // still match the actual original bytes, never an older batch.
            expected = digest.lowercased()
        } else {
            expected = nil
        }
        return all.first { entry in
            guard entry.isUndoable else { return false }
            if let expected, entry.committedRevision.lowercased() != expected { return false }
            return (try? verifiedSnapshotLocked(projectDirectory: projectDirectory, record: entry)) != nil
        }
    }

    private static func verifiedSnapshotLocked(projectDirectory: URL, record: StudioOfficeHistoryRecord) throws -> URL {
        let url = try snapshotURL(for: projectDirectory, batchID: record.id, fileExtension: record.fileExtension)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw PersonalContentError.missingDocument }
        guard try FloeDigest.sha256Hex(ofFileAt: url).lowercased() == record.baseRevision.lowercased() else {
            throw PersonalContentError.changedDocument
        }
        return url
    }

    static func verifiedSnapshot(projectDirectory: URL, record: StudioOfficeHistoryRecord) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        return try verifiedSnapshotLocked(projectDirectory: projectDirectory, record: record)
    }

    /// Persists the verified pre-edit bytes before the original is replaced.
    /// A replay of the same batch with identical bytes is idempotent; different
    /// bytes under an existing batch id are refused.
    static func stageSnapshot(projectDirectory: URL, batchID: String, fileExtension: String,
                              sourceURL: URL, expectedBaseSHA: String) throws -> URL {
        lock.lock(); defer { lock.unlock() }
        let folder = directory(for: projectDirectory)
        if !FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let folderValues = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard folderValues.isDirectory == true, folderValues.isSymbolicLink != true else {
            throw PersonalContentError.invalidProject
        }
        let target = try snapshotURL(for: projectDirectory, batchID: batchID, fileExtension: fileExtension)
        if FileManager.default.fileExists(atPath: target.path) {
            guard try FloeDigest.sha256Hex(ofFileAt: target).lowercased() == expectedBaseSHA.lowercased() else {
                throw PersonalContentError.changedDocument
            }
            return target
        }
        let staging = folder.appendingPathComponent(".snapshot-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staging) }
        try FileManager.default.copyItem(at: sourceURL, to: staging)
        guard try FloeDigest.sha256Hex(ofFileAt: staging).lowercased() == expectedBaseSHA.lowercased() else {
            throw PersonalContentError.changedDocument
        }
        try FileManager.default.moveItem(at: staging, to: target)
        return target
    }

    /// Phase 1 of apply: durable write-ahead intent BEFORE the original changes.
    static func prepareCommit(projectDirectory: URL, batchID: String, fileExtension: String,
                              baseRevision: String, committedRevision: String,
                              fieldCount: Int, updatesDigest: String,
                              committedAt: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        let id = batchID.lowercased()
        var records = try readRecordsStrict(projectDirectory: projectDirectory)
        if let existing = records.first(where: { $0.id == id }) {
            guard existing.undoneAt == nil,
                  existing.baseRevision.lowercased() == baseRevision.lowercased(),
                  existing.updatesDigest == nil || existing.updatesDigest == updatesDigest else {
                throw PersonalContentError.changedDocument
            }
            return
        }
        records.insert(.init(id: id, fileExtension: fileExtension.lowercased(),
                             baseRevision: baseRevision.lowercased(), committedRevision: committedRevision.lowercased(),
                             fieldCount: fieldCount, committedAt: committedAt, undoneAt: nil,
                             phase: .prepared, updatesDigest: updatesDigest), at: 0)
        try writeRecords(records, projectDirectory: projectDirectory)
        for evicted in records.dropFirst(maximumEntries) where evicted.isUndoable || evicted.undoneAt != nil {
            if let url = try? snapshotURL(for: projectDirectory, batchID: evicted.id, fileExtension: evicted.fileExtension) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Phase 2 of apply: the original now has `committedRevision` on disk.
    static func markCommitted(projectDirectory: URL, batchID: String) throws {
        lock.lock(); defer { lock.unlock() }
        var records = try readRecordsStrict(projectDirectory: projectDirectory)
        guard let index = records.firstIndex(where: { $0.id == batchID.lowercased() }) else {
            throw PersonalContentError.changedDocument
        }
        guard records[index].undoneAt == nil else { return }
        records[index].phase = .committed
        records[index].failure = nil
        try writeRecords(records, projectDirectory: projectDirectory)
    }

    static func commit(projectDirectory: URL, batchID: String, fileExtension: String,
                       baseRevision: String, committedRevision: String,
                       fieldCount: Int, committedAt: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        var records = try readRecordsStrict(projectDirectory: projectDirectory)
        records.removeAll { $0.id == batchID.lowercased() }
        records.insert(.init(id: batchID.lowercased(), fileExtension: fileExtension.lowercased(),
                             baseRevision: baseRevision.lowercased(), committedRevision: committedRevision.lowercased(),
                             fieldCount: fieldCount, committedAt: committedAt, undoneAt: nil,
                             phase: .committed), at: 0)
        let kept = Array(records.prefix(maximumEntries))
        try writeRecords(kept, projectDirectory: projectDirectory)
        for evicted in records.dropFirst(maximumEntries) {
            if let url = try? snapshotURL(for: projectDirectory, batchID: evicted.id, fileExtension: evicted.fileExtension) {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Phase 1 of undo: fence the record BEFORE restoring the pre-edit bytes.
    static func prepareUndo(projectDirectory: URL, batchID: String) throws {
        lock.lock(); defer { lock.unlock() }
        var records = try readRecordsStrict(projectDirectory: projectDirectory)
        guard let index = records.firstIndex(where: { $0.id == batchID.lowercased() }),
              records[index].isUndoable else { throw PersonalContentError.changedDocument }
        records[index].undoPreparedAt = Date()
        try writeRecords(records, projectDirectory: projectDirectory)
    }

    static func markUndone(projectDirectory: URL, batchID: String, at date: Date = Date()) throws {
        lock.lock(); defer { lock.unlock() }
        var records = try readRecordsStrict(projectDirectory: projectDirectory)
        guard let index = records.firstIndex(where: { $0.id == batchID.lowercased() }) else { return }
        records[index].undoneAt = date
        records[index].undoPreparedAt = nil
        records[index].phase = .committed
        try writeRecords(records, projectDirectory: projectDirectory)
    }

    static func markNeedsRecovery(projectDirectory: URL, batchID: String, reason: String) throws {
        lock.lock(); defer { lock.unlock() }
        var records = try readRecordsStrict(projectDirectory: projectDirectory)
        guard let index = records.firstIndex(where: { $0.id == batchID.lowercased() }) else { return }
        records[index].phase = .needsRecovery
        records[index].failure = reason
        try writeRecords(records, projectDirectory: projectDirectory)
    }

    static func removeRecord(projectDirectory: URL, batchID: String, removeSnapshot: Bool) throws {
        lock.lock(); defer { lock.unlock() }
        var records = try readRecordsStrict(projectDirectory: projectDirectory)
        guard let index = records.firstIndex(where: { $0.id == batchID.lowercased() }) else { return }
        let removed = records.remove(at: index)
        try writeRecords(records, projectDirectory: projectDirectory)
        if removeSnapshot, let url = try? snapshotURL(for: projectDirectory, batchID: removed.id, fileExtension: removed.fileExtension) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// Restart/reopen reconciliation: finalizes landed commits/undos, drops
    /// uncommitted prepared entries and fences any ambiguous state with a
    /// user-visible reason instead of silently losing or misapplying undo.
    @discardableResult
    static func reconcile(projectDirectory: URL, originalURL: URL? = nil) -> StudioOfficeHistoryRecoveryReport {
        lock.lock(); defer { lock.unlock() }
        return reconcileLocked(projectDirectory: projectDirectory, originalURL: originalURL)
    }

    private static func reconcileLocked(projectDirectory: URL, originalURL: URL?) -> StudioOfficeHistoryRecoveryReport {
        var report = StudioOfficeHistoryRecoveryReport()
        let records: [StudioOfficeHistoryRecord]
        do {
            records = try readRecordsStrict(projectDirectory: projectDirectory)
        } catch {
            report.issues.append(error.localizedDescription)
            return report
        }
        guard !records.isEmpty else { return report }
        let original = originalURL ?? PersonalOfficeOriginalFactory.locateOriginal(in: projectDirectory)
        let currentSHA = original.flatMap { try? FloeDigest.sha256Hex(ofFileAt: $0).lowercased() }
        var updated = records
        var discarded: [StudioOfficeHistoryRecord] = []
        var changed = false
        for index in updated.indices {
            let record = updated[index]
            guard record.undoneAt == nil else { continue }
            let snapshotOK = (try? verifiedSnapshotLocked(projectDirectory: projectDirectory, record: record)) != nil
            if (record.phase ?? .committed) == .committed, record.undoPreparedAt == nil, snapshotOK { continue }
            let decision = OfficeHistoryRecovery.decide(
                phase: record.phase, undoPrepared: record.undoPreparedAt != nil, undone: false,
                baseRevision: record.baseRevision, committedRevision: record.committedRevision,
                currentFileSHA: currentSHA, snapshotValid: snapshotOK)
            switch decision {
            case .finalizeCommit:
                updated[index].phase = .committed
                updated[index].failure = nil
                changed = true
                report.finalizedCommits.append(record.id)
            case .finalizeUndo:
                updated[index].undoneAt = Date()
                updated[index].undoPreparedAt = nil
                updated[index].phase = .committed
                updated[index].failure = nil
                changed = true
                report.finalizedUndos.append(record.id)
            case .discardPreparedApply:
                discarded.append(record)
                report.discardedPrepared.append(record.id)
            case .resetUndoPreparation:
                updated[index].undoPreparedAt = nil
                updated[index].phase = .committed
                updated[index].failure = nil
                changed = true
            case .keep:
                break
            case .fence(let reason):
                if updated[index].phase != .needsRecovery || updated[index].failure != reason {
                    updated[index].phase = .needsRecovery
                    updated[index].failure = reason
                    changed = true
                }
                if !report.fencedBatchIDs.contains(record.id) { report.fencedBatchIDs.append(record.id) }
                if !report.issues.contains(reason) { report.issues.append(reason) }
            }
        }
        if !discarded.isEmpty {
            let ids = Set(discarded.map(\.id))
            updated.removeAll { ids.contains($0.id) }
            changed = true
        }
        if changed {
            do {
                try writeRecords(updated, projectDirectory: projectDirectory)
                for record in discarded {
                    if let url = try? snapshotURL(for: projectDirectory, batchID: record.id, fileExtension: record.fileExtension) {
                        try? FileManager.default.removeItem(at: url)
                    }
                }
            } catch {
                report.issues.append(StudioOfficeTransactionError.historyCommitPending.localizedDescription)
            }
        }
        return report
    }
}

/// Coordinated CAS transaction for Office original edits when no live editable
/// engine session owns the commit. Staged files stay OUTSIDE `Original/` so the
/// library's single-original invariant (`originalFile`) is never violated.
nonisolated enum StudioOfficeOriginalTransaction {
    static func commit(originalURL: URL, stagedURL: URL, expectedRevision: String) throws {
        var coordinationError: NSError?
        var outcome: Result<Void, Error>?
        NSFileCoordinator().coordinate(writingItemAt: originalURL, options: .forReplacing, error: &coordinationError) { target in
            outcome = Result {
                let canonicalTarget = target.standardizedFileURL.resolvingSymlinksInPath()
                let canonicalOriginal = originalURL.standardizedFileURL.resolvingSymlinksInPath()
                let values = try target.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard canonicalTarget == canonicalOriginal, values.isRegularFile == true,
                      values.isSymbolicLink != true else { throw PersonalContentError.changedDocument }
                guard try FloeDigest.sha256Hex(ofFileAt: target).lowercased() == expectedRevision.lowercased() else {
                    throw OfficeDocumentError.revisionConflict
                }
                _ = try FileManager.default.replaceItemAt(target, withItemAt: stagedURL)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let outcome else { throw PersonalContentError.storageUnavailable }
        try outcome.get()
    }

    static func apply(projectID: UUID, projectDirectory: URL, originalURL: URL,
                      updates: [String: String], expectedRevision: String,
                      batchID: String, check: @Sendable () throws -> Void,
                      faultHook: (@Sendable (StudioOfficeTransactionCheckpoint) throws -> Void)? = nil) throws -> StudioOfficeEditReceipt {
        try check()
        try StudioOfficeFieldDiff.validate(updates)
        let canonical = expectedRevision.lowercased()
        let batch = batchID.lowercased()
        _ = try StudioOfficeHistoryStore.snapshotURL(
            for: projectDirectory, batchID: batch, fileExtension: originalURL.pathExtension)
        _ = StudioOfficeHistoryStore.reconcile(projectDirectory: projectDirectory, originalURL: originalURL)
        let updatesDigest = StudioOfficeFieldDiff.digest(of: updates)
        let existing = try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: projectDirectory)
            .first { $0.id == batch }

        if let existing {
            guard existing.undoneAt == nil,
                  existing.baseRevision.lowercased() == canonical,
                  existing.updatesDigest == nil || existing.updatesDigest == updatesDigest else {
                throw PersonalContentError.changedDocument
            }
            let currentSHA = try FloeDigest.sha256Hex(ofFileAt: originalURL).lowercased()
            if existing.isUndoable,
               currentSHA == existing.committedRevision.lowercased() {
                // Idempotent replay of an already-durable batch: verify the
                // exact requested effect and return its receipt, never re-run.
                let snapshot = try StudioOfficeHistoryStore.verifiedSnapshot(projectDirectory: projectDirectory, record: existing)
                let before = try OfficeOutputSnapshot.capture(url: snapshot)
                _ = try StudioOfficeFieldDiff.verify(staged: originalURL, before: before, updates: updates)
                let preview = try StudioOfficeFieldDiff.make(projectID: projectID, file: snapshot, updates: updates)
                return makeApplyReceipt(projectID: projectID, record: existing, preview: preview)
            }
        }

        let currentSHA = try FloeDigest.sha256Hex(ofFileAt: originalURL).lowercased()
        if currentSHA != canonical {
            if let adopted = try adoptOrphanedCommitIfExact(
                projectID: projectID, projectDirectory: projectDirectory, originalURL: originalURL,
                batchID: batch, expectedBaseSHA: canonical, updates: updates,
                updatesDigest: updatesDigest, currentSHA: currentSHA) {
                return adopted
            }
            throw OfficeDocumentError.revisionConflict
        }

        let preview = try StudioOfficeFieldDiff.make(projectID: projectID, file: originalURL, updates: updates)
        guard preview.baseRevision.lowercased() == canonical else { throw OfficeDocumentError.revisionConflict }
        let before = try OfficeOutputSnapshot.capture(url: originalURL)
        _ = try StudioOfficeHistoryStore.stageSnapshot(
            projectDirectory: projectDirectory, batchID: batch,
            fileExtension: originalURL.pathExtension, sourceURL: originalURL, expectedBaseSHA: canonical)
        try faultHook?(.afterSnapshotStaged)
        let staged = projectDirectory
            .appendingPathComponent(".floe-fields-\(UUID().uuidString).\(originalURL.pathExtension)")
        defer { try? FileManager.default.removeItem(at: staged) }
        try check()
        _ = try OfficeDocumentService.update(sourceURL: originalURL, outputURL: staged,
            updates: updates, expectedSHA256: canonical, allowsWorkbookCellCreation: true)
        let after = try StudioOfficeFieldDiff.verify(staged: staged, before: before, updates: updates)
        let committedSHA = after.sha256.lowercased()
        guard committedSHA != canonical else { throw PersonalContentError.changedDocument }

        try StudioOfficeHistoryStore.prepareCommit(
            projectDirectory: projectDirectory, batchID: batch,
            fileExtension: originalURL.pathExtension, baseRevision: canonical,
            committedRevision: committedSHA, fieldCount: preview.changes.count,
            updatesDigest: updatesDigest)
        try faultHook?(.afterPreparedJournal)
        try check()
        try commit(originalURL: originalURL, stagedURL: staged, expectedRevision: canonical)
        try faultHook?(.afterOriginalCommit)

        do {
            try StudioOfficeHistoryStore.markCommitted(projectDirectory: projectDirectory, batchID: batch)
            try faultHook?(.afterHistoryCommit)
        } catch {
            let report = StudioOfficeHistoryStore.reconcile(projectDirectory: projectDirectory, originalURL: originalURL)
            let settled = StudioOfficeHistoryStore.latestActive(projectDirectory: projectDirectory, committedRevision: committedSHA)
            guard settled?.id == batch else {
                if !report.fencedBatchIDs.isEmpty, let issue = report.issues.first {
                    throw StudioOfficeTransactionError.recoveryRequired(issue)
                }
                throw StudioOfficeTransactionError.historyCommitPending
            }
        }
        guard let record = StudioOfficeHistoryStore.latestActive(projectDirectory: projectDirectory, committedRevision: committedSHA),
              record.id == batch else {
            throw StudioOfficeTransactionError.historyCommitPending
        }
        return makeApplyReceipt(projectID: projectID, record: record, preview: preview)
    }

    static func undo(projectID: UUID, projectDirectory: URL, originalURL: URL,
                     batchID: String?, expectedRevision: String,
                     check: @Sendable () throws -> Void,
                     faultHook: (@Sendable (StudioOfficeTransactionCheckpoint) throws -> Void)? = nil) throws -> StudioOfficeEditReceipt {
        try check()
        _ = StudioOfficeHistoryStore.reconcile(projectDirectory: projectDirectory, originalURL: originalURL)
        let records = try StudioOfficeHistoryStore.recordsThrowing(projectDirectory: projectDirectory)
        let record: StudioOfficeHistoryRecord?
        if let batchID {
            record = records.first { $0.id == batchID.lowercased() }
        } else {
            record = StudioOfficeHistoryStore.latestActive(projectDirectory: projectDirectory, committedRevision: expectedRevision)
        }
        guard let record else {
            throw FloeError.validationFailed(IDELanguageRunText.t(
                "没有可撤销的助手修改。",
                "There is no assistant edit to undo."))
        }
        let currentSHA = try FloeDigest.sha256Hex(ofFileAt: originalURL).lowercased()
        if record.undoneAt != nil {
            // Idempotent undo read-back: the original is already at the exact
            // restored revision, so retrying never writes or reverses anything.
            guard batchID != nil, currentSHA == record.baseRevision.lowercased(),
                  expectedRevision.lowercased() == record.committedRevision.lowercased()
                    || expectedRevision.lowercased() == record.baseRevision.lowercased() else {
                throw OfficeDocumentError.revisionConflict
            }
            let snapshot = try StudioOfficeHistoryStore.verifiedSnapshot(projectDirectory: projectDirectory, record: record)
            let restoredPage = try StudioOfficePage.inspect(snapshot)
            let changes = StudioOfficeFieldDiff.changes(from: try StudioOfficePage.inspect(originalURL), to: restoredPage)
            return try makeUndoReceipt(projectID: projectID, projectDirectory: projectDirectory,
                                       record: record, restoredRevision: record.baseRevision, changes: changes)
        }
        guard record.isUndoable, record.committedRevision.lowercased() == expectedRevision.lowercased(),
              currentSHA == expectedRevision.lowercased() else {
            throw OfficeDocumentError.revisionConflict
        }
        let snapshot = try StudioOfficeHistoryStore.verifiedSnapshot(projectDirectory: projectDirectory, record: record)
        let currentPage = try StudioOfficePage.inspect(originalURL)
        guard currentPage.revision.lowercased() == expectedRevision.lowercased() else {
            throw OfficeDocumentError.revisionConflict
        }
        let restoredPage = try StudioOfficePage.inspect(snapshot)
        let changes = StudioOfficeFieldDiff.changes(from: currentPage, to: restoredPage)
        guard !changes.isEmpty else { throw PersonalContentError.changedDocument }
        let before = try OfficeOutputSnapshot.capture(url: originalURL)
        let staged = projectDirectory
            .appendingPathComponent(".floe-undo-\(UUID().uuidString).\(originalURL.pathExtension)")
        defer { try? FileManager.default.removeItem(at: staged) }
        try FileManager.default.copyItem(at: snapshot, to: staged)
        _ = try StudioOfficeFieldDiff.verify(
            staged: staged, before: before,
            updates: Dictionary(uniqueKeysWithValues: changes.map { ($0.fieldID, $0.after) }))

        try StudioOfficeHistoryStore.prepareUndo(projectDirectory: projectDirectory, batchID: record.id)
        try faultHook?(.afterUndoPrepared)
        try check()
        try commit(originalURL: originalURL, stagedURL: staged, expectedRevision: expectedRevision)
        try faultHook?(.afterUndoOriginalCommit)
        do {
            try StudioOfficeHistoryStore.markUndone(projectDirectory: projectDirectory, batchID: record.id)
            try faultHook?(.afterUndoHistoryCommit)
        } catch {
            let report = StudioOfficeHistoryStore.reconcile(projectDirectory: projectDirectory, originalURL: originalURL)
            let settled = StudioOfficeHistoryStore.records(projectDirectory: projectDirectory).first { $0.id == record.id }
            guard settled?.undoneAt != nil else {
                if !report.fencedBatchIDs.isEmpty, let issue = report.issues.first {
                    throw StudioOfficeTransactionError.recoveryRequired(issue)
                }
                throw StudioOfficeTransactionError.historyUndoPending
            }
        }
        guard try FloeDigest.sha256Hex(ofFileAt: originalURL).lowercased() == record.baseRevision.lowercased() else {
            throw PersonalContentError.changedDocument
        }
        return try makeUndoReceipt(projectID: projectID, projectDirectory: projectDirectory,
                                   record: record, restoredRevision: record.baseRevision, changes: changes)
    }

    private static func makeApplyReceipt(projectID: UUID, record: StudioOfficeHistoryRecord,
                                         preview: StudioOfficeEditPreview) -> StudioOfficeEditReceipt {
        StudioOfficeEditReceipt(
            projectID: projectID, action: "editOriginal",
            baseRevision: record.baseRevision.lowercased(), revision: record.committedRevision.lowercased(),
            changes: preview.changes, undoBatchID: record.id, canUndo: true,
            needsRecalculation: preview.needsRecalculation,
            verifiedFields: preview.changes.count,
            openURL: "floe://work/" + projectID.uuidString.lowercased())
    }

    private static func makeUndoReceipt(projectID: UUID, projectDirectory: URL,
                                        record: StudioOfficeHistoryRecord, restoredRevision: String,
                                        changes: [StudioOfficeFieldChange]) throws -> StudioOfficeEditReceipt {
        let remaining = StudioOfficeHistoryStore.latestActive(
            projectDirectory: projectDirectory, committedRevision: restoredRevision)
        return StudioOfficeEditReceipt(
            projectID: projectID, action: "undoOfficeEdit",
            baseRevision: record.committedRevision.lowercased(), revision: restoredRevision.lowercased(),
            changes: changes, undoBatchID: remaining?.id,
            canUndo: remaining != nil,
            needsRecalculation: record.fileExtension.lowercased() == "xlsx",
            verifiedFields: changes.count,
            openURL: "floe://work/" + projectID.uuidString.lowercased())
    }

    /// Recovers a pre-435 crash (or lost journal write) where the verified
    /// pre-edit snapshot exists and the original already carries this exact
    /// request — and nothing else. Refuses if any later edit also landed.
    private static func adoptOrphanedCommitIfExact(
        projectID: UUID, projectDirectory: URL, originalURL: URL,
        batchID: String, expectedBaseSHA: String, updates: [String: String],
        updatesDigest: String, currentSHA: String) throws -> StudioOfficeEditReceipt? {
        guard let snapshot = try? StudioOfficeHistoryStore.snapshotURL(
            for: projectDirectory, batchID: batchID, fileExtension: originalURL.pathExtension),
              let snapshotSHA = try? FloeDigest.sha256Hex(ofFileAt: snapshot).lowercased(),
              snapshotSHA == expectedBaseSHA else { return nil }
        guard let basePage = try? StudioOfficePage.inspect(snapshot),
              let preview = try? StudioOfficeFieldDiff.make(projectID: projectID, file: snapshot, updates: updates),
              let before = try? OfficeOutputSnapshot.capture(url: snapshot),
              (try? StudioOfficeFieldDiff.verify(staged: originalURL, before: before, updates: updates)) != nil,
              let currentPage = try? StudioOfficePage.inspect(originalURL) else { return nil }
        // Compare the forward diff (staged base -> bytes on disk) with the
        // requested updates; the reverse diff would describe an undo instead.
        let actual = StudioOfficeFieldDiff.changes(from: basePage, to: currentPage)
        let actualUpdates = Dictionary(uniqueKeysWithValues: actual.map { ($0.fieldID, $0.after) })
        guard actual.count == preview.changes.count, actualUpdates == updates else { return nil }
        try StudioOfficeHistoryStore.prepareCommit(
            projectDirectory: projectDirectory, batchID: batchID,
            fileExtension: originalURL.pathExtension, baseRevision: expectedBaseSHA,
            committedRevision: currentSHA, fieldCount: preview.changes.count,
            updatesDigest: updatesDigest)
        try StudioOfficeHistoryStore.markCommitted(projectDirectory: projectDirectory, batchID: batchID)
        return StudioOfficeEditReceipt(
            projectID: projectID, action: "editOriginal",
            baseRevision: expectedBaseSHA, revision: currentSHA,
            changes: preview.changes, undoBatchID: batchID, canUndo: true,
            needsRecalculation: preview.needsRecalculation,
            verifiedFields: preview.changes.count,
            openURL: "floe://work/" + projectID.uuidString.lowercased())
    }
}
#endif
