// SPDX-License-Identifier: MPL-2.0
//
// MacRecoveryTextDiff — bounded unified-diff generation, exact reverse-patch
// application and conservative three-way line merging for undo conflict
// review.
//
// Semantics mirror the shipping iPad workspace implementation:
//   * FloeAgent/Sources/FloeWorkspace/WorkspaceFileChangeEvidence.swift
//     (`diff(original:modified:label:)`, byte-based LF/CRLF/BOM boundaries)
//   * FloeAgent/Sources/FloeWorkspace/WorkspaceFileChangeEvidence.swift
//     (`prepareReversal`, reverse-hunk construction validated by the shared
//     `WorkspaceTextMutationContract` engine)
//   * FloeAgent/Sources/FloeWorkspace/TextMergePlan.swift
//     (conservative three-way line merge)
//
// Hunk parsing and application always go through `WorkspaceTextMutationContract`
// so a reverse patch accepted here is byte-identical to the iPad engine.

import Foundation
import FloeCore

public enum MacRecoveryTextDiff {
    private static let maxDiffLines = 20_000
    private static let maxDiffCells = 2_000_000
    static let maxReversalBytes = 256 * 1024

    private struct Line {
        var text: String
        var ending: String
    }

    private static func splitLines(_ text: String) -> [Line] {
        guard !text.isEmpty else { return [] }
        let pieces = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
        let trailingLF = text.utf8.last == 10
        return pieces.indices.dropLast(trailingLF ? 1 : 0).map { index in
            let bytes = pieces[index]
            let terminated = index < pieces.count - 1
            let crlf = terminated && bytes.last == 13
            let content = crlf ? bytes.dropLast() : bytes
            return Line(text: String(decoding: content, as: UTF8.self),
                        ending: crlf ? "\r\n" : (terminated ? "\n" : ""))
        }
    }

    private static func escapedLabel(_ path: String) -> String {
        path.replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
            .replacingOccurrences(of: "\t", with: "\\t")
    }

    /// Byte-preserving unified diff (`diff -u` subset) accepted by
    /// `WorkspaceTextMutationContract.parseUnifiedDiff`. Returns nil when the
    /// comparison exceeds the bounded LCS budget.
    public static func unifiedDiff(before: String, after: String, path: String) -> String? {
        guard !before.utf8.elementsEqual(after.utf8) else { return "" }
        let old = splitLines(before).map { $0.text + $0.ending }
        let new = splitLines(after).map { $0.text + $0.ending }
        guard old.count <= maxDiffLines, new.count <= maxDiffLines,
              old.count * new.count <= maxDiffCells else { return nil }
        let hunks = diffHunks(old: old, new: new, context: 3)
        var out = "--- a/\(escapedLabel(path))\n+++ b/\(escapedLabel(path))\n"
        for hunk in hunks {
            out += "@@ -\(hunk.oldStart),\(hunk.oldCount) +\(hunk.newStart),\(hunk.newCount) @@\n"
            for body in hunk.body {
                if body.utf8.last == 10 { out += body }
                else { out += body + "\n\\ No newline at end of file\n" }
            }
        }
        return out
    }

    private struct HunkDraft {
        var oldStart: Int
        var oldCount: Int
        var newStart: Int
        var newCount: Int
        var body: [String]
    }

    private enum Row { case equal(String), removed(String), added(String) }

    private static func diffHunks(old: [String], new: [String], context: Int) -> [HunkDraft] {
        let width = new.count + 1
        var lcs = [Int32](repeating: 0, count: (old.count + 1) * width)
        if !old.isEmpty && !new.isEmpty {
            for i in stride(from: old.count - 1, through: 0, by: -1) {
                for j in stride(from: new.count - 1, through: 0, by: -1) {
                    lcs[i * width + j] = old[i] == new[j]
                        ? lcs[(i + 1) * width + j + 1] + 1
                        : max(lcs[(i + 1) * width + j], lcs[i * width + j + 1])
                }
            }
        }
        var rows: [Row] = []
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i] == new[j] {
                rows.append(.equal(old[i])); i += 1; j += 1
                continue
            }
            // Standard unified diff emits all removals of a changed run
            // before its additions.
            var removed: [Row] = []
            var added: [Row] = []
            while i < old.count || j < new.count {
                if i < old.count, j < new.count, old[i] == new[j] { break }
                if j < new.count, i == old.count || lcs[i * width + j + 1] >= lcs[(i + 1) * width + j] {
                    added.append(.added(new[j])); j += 1
                } else {
                    removed.append(.removed(old[i])); i += 1
                }
            }
            rows.append(contentsOf: removed)
            rows.append(contentsOf: added)
        }
        var changedIndices: [Int] = []
        for (index, row) in rows.enumerated() {
            if case .equal = row {} else { changedIndices.append(index) }
        }
        guard let firstChange = changedIndices.first else { return [] }
        var hunks: [HunkDraft] = []
        var groupStart = max(0, firstChange - context)
        var previousChange = firstChange
        for change in changedIndices.dropFirst() {
            if change - previousChange > context * 2 + 1 {
                let groupEnd = min(rows.count - 1, previousChange + context)
                hunks.append(makeHunk(rows: rows, range: groupStart...groupEnd))
                groupStart = max(0, change - context)
            }
            previousChange = change
        }
        let groupEnd = min(rows.count - 1, previousChange + context)
        hunks.append(makeHunk(rows: rows, range: groupStart...groupEnd))
        return hunks
    }

    private static func makeHunk(rows: [Row], range: ClosedRange<Int>) -> HunkDraft {
        var oldLine = 1, newLine = 1
        for index in 0..<range.lowerBound {
            switch rows[index] {
            case .equal: oldLine += 1; newLine += 1
            case .removed: oldLine += 1
            case .added: newLine += 1
            }
        }
        let oldStart = oldLine, newStart = newLine
        var oldCount = 0, newCount = 0
        var body: [String] = []
        for index in range {
            switch rows[index] {
            case .equal(let text):
                oldCount += 1; newCount += 1; body.append(" " + text)
            case .removed(let text):
                oldCount += 1; body.append("-" + text)
            case .added(let text):
                newCount += 1; body.append("+" + text)
            }
        }
        return HunkDraft(oldStart: oldCount == 0 ? oldStart - 1 : oldStart, oldCount: oldCount,
                         newStart: newCount == 0 ? newStart - 1 : newStart, newCount: newCount, body: body)
    }

    /// Reverses a parsed unified diff (iPad `prepareReversal` semantics).
    public static func reversedHunks(_ hunks: [WorkspaceTextMutationContract.Hunk]) -> [WorkspaceTextMutationContract.Hunk] {
        hunks.map { hunk in
            var copy = WorkspaceTextMutationContract.Hunk(
                oldStart: hunk.newStart, oldCount: hunk.newCount,
                newStart: hunk.oldStart, newCount: hunk.oldCount,
                oldLines: hunk.newLines, newLines: hunk.oldLines,
                addedCount: hunk.removedCount, removedCount: hunk.addedCount,
                body: hunk.body.map { line in
                    switch line.first {
                    case "+": "-" + line.dropFirst()
                    case "-": "+" + line.dropFirst()
                    default: line
                    }
                })
            copy.oldNoNewline = hunk.newNoNewline
            copy.newNoNewline = hunk.oldNoNewline
            return copy
        }
    }

    /// Applies `patch` (before → after) in reverse to `current` (which must
    /// equal `after`). Throws when the patch does not match `current` exactly.
    public static func applyReverse(patch: String, to current: String) throws -> String {
        guard patch.utf8.count <= 512 * 1024 else { throw MacRecoveryError.tooLarge(limit: 512 * 1024) }
        let hunks = try WorkspaceTextMutationContract.parseUnifiedDiff(patch)
        return try WorkspaceTextMutationContract.apply(hunks: reversedHunks(hunks), to: current).text
    }
}

// MARK: - Three-way conflict merge (iPad TextMergePlan)

/// Conservative three-way, line-based merge used when the live file diverged
/// from the tool's post-write revision:
///   * `base`    = the post-write text recorded by the write (`expectedCurrent`)
///   * `target`  = the pre-write text undo wants to restore (`mine` on iPad)
///   * `current` = the live text currently on disk
/// Non-overlapping edits combine automatically; overlapping edits are exposed
/// as conflict blocks that the user must resolve explicitly per block.
public struct MacRecoveryMergePlan: Sendable, Equatable {
    public enum Choice: String, Sendable, CaseIterable, Equatable {
        case target
        case current
    }

    public struct Block: Identifiable, Sendable, Equatable {
        public let id: Int
        public let base: [String]
        public let target: [String]
        public let current: [String]
        public let isConflict: Bool
    }

    public let blocks: [Block]
    public var conflicts: [Block] { blocks.filter(\.isConflict) }

    /// Returns nil until every conflict block has an explicit choice.
    public func resolved(_ choices: [Int: Choice] = [:]) -> String? {
        var lines: [String] = []
        for block in blocks {
            if !block.isConflict { lines += block.target }
            else {
                guard let choice = choices[block.id] else { return nil }
                lines += choice == .target ? block.target : block.current
            }
        }
        return lines.joined(separator: "\n")
    }

    private struct Edit { var start: Int; var end: Int; var replacement: [String]; var isTarget: Bool }

    public init(base: String?, target: String, current: String) {
        let a = base?.components(separatedBy: "\n")
        let b = target.components(separatedBy: "\n")
        let c = current.components(separatedBy: "\n")
        func single(_ lines: [String]) -> [Block] {
            [.init(id: 0, base: a ?? [], target: lines, current: lines, isConflict: false)]
        }
        if b == c { blocks = single(b); return }
        if a == b { blocks = single(c); return }
        if a == c { blocks = single(b); return }
        guard let a, let left = Self.diff(a, b, isTarget: true),
              let right = Self.diff(a, c, isTarget: false) else {
            blocks = [.init(id: 0, base: a ?? [], target: b, current: c, isConflict: true)]
            return
        }
        let edits = (left + right).sorted { ($0.start, $0.end) < ($1.start, $1.end) }
        var groups: [[Edit]] = []
        for edit in edits {
            if let last = groups.last, last.contains(where: { Self.overlaps($0, edit) }) {
                groups[groups.count - 1].append(edit)
            } else { groups.append([edit]) }
        }
        var result: [Block] = [], cursor = 0
        func append(_ base: [String], _ target: [String], _ current: [String], conflict: Bool = false) {
            result.append(.init(id: result.count, base: base, target: target, current: current, isConflict: conflict))
        }
        for group in groups {
            let start = group.map(\.start).min()!, end = group.map(\.end).max()!
            if cursor < start { let unchanged = Array(a[cursor..<start]); append(unchanged, unchanged, unchanged) }
            let original = Array(a[start..<end])
            func apply(_ edits: [Edit]) -> [String] {
                var output = original
                for edit in edits.sorted(by: { $0.start > $1.start }) {
                    output.replaceSubrange((edit.start - start)..<(edit.end - start), with: edit.replacement)
                }
                return output
            }
            let own = group.filter(\.isTarget), external = group.filter { !$0.isTarget }
            let targetLines = apply(own), currentLines = apply(external)
            if own.isEmpty { append(original, currentLines, currentLines) }
            else if external.isEmpty || targetLines == currentLines { append(original, targetLines, targetLines) }
            else { append(original, targetLines, currentLines, conflict: true) }
            cursor = end
        }
        if cursor < a.count { let suffix = Array(a[cursor...]); append(suffix, suffix, suffix) }
        blocks = result
    }

    private static func overlaps(_ a: Edit, _ b: Edit) -> Bool {
        if a.start == a.end { return a.start >= b.start && a.start <= b.end }
        if b.start == b.end { return b.start >= a.start && b.start <= a.end }
        return max(a.start, b.start) < min(a.end, b.end)
    }

    private static func diff(_ base: [String], _ changed: [String], isTarget: Bool) -> [Edit]? {
        var prefix = 0
        while prefix < min(base.count, changed.count), base[prefix] == changed[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < min(base.count, changed.count) - prefix,
              base[base.count - suffix - 1] == changed[changed.count - suffix - 1] { suffix += 1 }
        let a = Array(base[prefix..<(base.count - suffix)]), b = Array(changed[prefix..<(changed.count - suffix)])
        guard !a.isEmpty || !b.isEmpty else { return [] }
        if a.isEmpty || b.isEmpty {
            return [.init(start: prefix, end: prefix + a.count, replacement: b, isTarget: isTarget)]
        }
        guard a.count <= 10_000, b.count <= 10_000, (a.count + 1) * (b.count + 1) <= 2_000_000 else { return nil }
        let width = b.count + 1
        var lcs = [Int32](repeating: 0, count: (a.count + 1) * width)
        for i in stride(from: a.count - 1, through: 0, by: -1) {
            for j in stride(from: b.count - 1, through: 0, by: -1) {
                lcs[i * width + j] = a[i] == b[j]
                    ? lcs[(i + 1) * width + j + 1] + 1
                    : max(lcs[(i + 1) * width + j], lcs[i * width + j + 1])
            }
        }
        var edits: [Edit] = [], i = 0, j = 0
        while i < a.count || j < b.count {
            if i < a.count, j < b.count, a[i] == b[j] { i += 1; j += 1; continue }
            let start = i
            var replacement: [String] = []
            while i < a.count || j < b.count {
                if i < a.count, j < b.count, a[i] == b[j] { break }
                if j < b.count, i == a.count || lcs[i * width + j + 1] >= lcs[(i + 1) * width + j] {
                    replacement.append(b[j]); j += 1
                } else { i += 1 }
            }
            edits.append(.init(start: prefix + start, end: prefix + i, replacement: replacement, isTarget: isTarget))
        }
        return edits
    }
}
