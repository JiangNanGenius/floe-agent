// FloeWorkspace — Shared text-mutation contract.
//
// SPDX-License-Identifier: MPL-2.0
//
// One Foundation-only contract backs every `workspace.applyPatch`
// implementation (the iPad/Linux `WorkspaceFileService` and the unified Mac
// host's pinned-descriptor tool lane) so a single-file unified diff is parsed
// and applied with byte-identical semantics on every platform. The contract
// operates on the *decoded* text: callers decode with
// `WorkspaceTextPolicy.decodeUTF8`. Byte-based line boundaries preserve the
// UTF-8 BOM and each line ending through the read/modify/write round trip.
//
// Deliberate scope: parsing and sequential hunk application only. Filesystem
// access, locking, staging, conflict detection and publication stay with each
// host's proven mutation path.

import Foundation

/// Shared single-file editing and receipt contract.
public enum WorkspaceTextMutationContract {
    public enum Change: String, Sendable { case created, modified, unchanged, saved }

    public static func paths(_ path: String?, from: String? = nil, kind: String? = nil,
                             change: Change? = nil) -> String {
        guard let path else { return " paths={}" }
        var fields = ["path": path]
        fields["from"] = from
        fields["kind"] = kind
        fields["change"] = change?.rawValue
        guard let data = try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return " paths={}"
        }
        return " paths=" + String(decoding: data, as: UTF8.self)
    }

    public static func savedReceipt(_ summary: String, path: String?, change: Change) -> String {
        summary + paths(path) + " change=\(change.rawValue) saved=true"
    }

    /// One parsed unified-diff hunk.
    public struct Hunk: Sendable, Equatable {
        public var oldStart: Int
        public var oldCount: Int
        public var newStart: Int
        public var newCount: Int
        /// Lines expected in the file (context + removals, in order).
        public var oldLines: [String]
        /// Replacement lines (context + additions, in order).
        public var newLines: [String]
        public var addedCount: Int
        public var removedCount: Int
        /// Ordered diff rows used for both application and re-emission.
        public var body: [String]
        var oldNoNewline = false
        var newNoNewline = false

        public init(
            oldStart: Int, oldCount: Int, newStart: Int, newCount: Int,
            oldLines: [String], newLines: [String],
            addedCount: Int, removedCount: Int, body: [String]
        ) {
            self.oldStart = oldStart
            self.oldCount = oldCount
            self.newStart = newStart
            self.newCount = newCount
            self.oldLines = oldLines
            self.newLines = newLines
            self.addedCount = addedCount
            self.removedCount = removedCount
            self.body = body
        }
    }

    /// The verified result of applying every hunk to one revision.
    public struct Application: Sendable, Equatable {
        /// The complete patched text with the resulting line endings.
        public var text: String
        public var hunksApplied: Int
        public var linesAdded: Int
        public var linesRemoved: Int

        public init(text: String, hunksApplied: Int, linesAdded: Int, linesRemoved: Int) {
            self.text = text
            self.hunksApplied = hunksApplied
            self.linesAdded = linesAdded
            self.linesRemoved = linesRemoved
        }
    }

    /// Deterministic failure surface of the contract. Hosts map this onto
    /// their own tool error (`WorkspaceToolError.invalidPatch`,
    /// `MacAgentWorkspaceToolsError.invalidPatch`, …) so user-facing wording
    /// stays stable per surface.
    public enum ContractError: Error, Equatable, LocalizedError {
        case invalidPatch(String)

        /// The original machine-readable reason.
        public var reason: String {
            switch self {
            case .invalidPatch(let reason): reason
            }
        }

        public var errorDescription: String? { reason }
    }

    struct PatchLine {
        var text: String
        var ending: String
    }

    /// Split at LF bytes so CRLF is handled independently of Swift's
    /// grapheme segmentation. The final separator never creates a fake row.
    static func patchLines(_ text: String) -> [PatchLine] {
        guard !text.isEmpty else { return [] }
        let pieces = text.utf8.split(separator: 10, omittingEmptySubsequences: false)
        let trailingLF = text.utf8.last == 10
        return pieces.indices.dropLast(trailingLF ? 1 : 0).map { index in
            let bytes = pieces[index]
            let terminated = index < pieces.count - 1
            let crlf = terminated && bytes.last == 13
            let content = crlf ? bytes.dropLast() : bytes
            return PatchLine(text: String(decoding: content, as: UTF8.self),
                ending: crlf ? "\r\n" : (terminated ? "\n" : ""))
        }
    }

    /// Apply the verified hunks before either host commits its file write.
    public static func apply(
        hunks: [Hunk],
        to original: String,
        reportCancellation: (() throws -> Void)? = nil
    ) throws -> Application {
        let bom = "\u{FEFF}"
        let hasBOM = original.hasPrefix(bom)
        let source = patchLines(hasBOM ? String(original.dropFirst()) : original)
        let defaultEnding = source.first { !$0.ending.isEmpty }?.ending ?? "\n"
        var result = [PatchLine]()
        result.reserveCapacity(source.count)
        var cursor = 0
        var declaredEnd = 0
        var offset = 0
        for hunk in hunks {
            try reportCancellation?()
            try Task.checkCancellation()
            guard hunk.oldStart >= 0, hunk.oldCount >= 0,
                  hunk.oldCount == hunk.oldLines.count, hunk.newCount == hunk.newLines.count,
                  hunk.oldCount == 0 || hunk.oldStart > 0 else {
                throw ContractError.invalidPatch("invalid hunk coordinates")
            }
            let anchor = hunk.oldCount == 0 ? hunk.oldStart : hunk.oldStart - 1
            let (end, endOverflow) = anchor.addingReportingOverflow(hunk.oldCount)
            let (expected, positionOverflow) = anchor.addingReportingOverflow(offset)
            guard !endOverflow, !positionOverflow, anchor >= declaredEnd else {
                throw ContractError.invalidPatch("hunks overlap, are out of order, or have invalid line coordinates")
            }
            declaredEnd = end
            let lastStart = source.count - hunk.oldCount
            func matches(at index: Int) -> Bool {
                guard index >= cursor, index <= lastStart else { return false }
                if hunk.oldNoNewline {
                    guard index == lastStart, source.last?.ending == "" else { return false }
                }
                return hunk.oldLines.enumerated().allSatisfy { position, expected in
                    let actual = source[index + position].text
                    let text = index + position == 0 && hasBOM && expected.hasPrefix(bom)
                        ? String(expected.dropFirst()) : expected
                    return actual.utf8.elementsEqual(text.utf8)
                }
            }
            let position: Int
            if matches(at: expected) {
                position = expected
            } else {
                guard hunk.oldCount > 0, cursor <= lastStart else {
                    throw ContractError.invalidPatch("cannot locate hunk near line \(hunk.oldStart)")
                }
                var found: Int?
                for index in cursor...lastStart {
                    if index.isMultiple(of: 1_024) {
                        try reportCancellation?()
                        try Task.checkCancellation()
                    }
                    guard matches(at: index) else { continue }
                    guard found == nil else {
                        throw ContractError.invalidPatch("ambiguous hunk near line \(hunk.oldStart); include more unchanged context")
                    }
                    found = index
                }
                guard let found else {
                    throw ContractError.invalidPatch("context mismatch near line \(hunk.oldStart); read the current file and regenerate the hunk")
                }
                position = found
            }
            offset = position - anchor
            result.append(contentsOf: source[cursor..<position])
            let ending = source.dropFirst(position).first?.ending
            let preferredEnding = ending.flatMap { $0.isEmpty ? nil : $0 } ?? defaultEnding
            var oldIndex = position
            let endIndex = position + hunk.oldCount
            let rows = hunk.body.isEmpty
                ? hunk.oldLines.map { "-" + $0 } + hunk.newLines.map { "+" + $0 }
                : hunk.body
            for row in rows {
                if row.first != "+", oldIndex >= endIndex {
                    throw ContractError.invalidPatch("hunk body exceeds its old line count")
                }
                switch row.first {
                case " ":
                    result.append(source[oldIndex])
                    oldIndex += 1
                case "-":
                    oldIndex += 1
                case "+":
                    var text = String(row.dropFirst())
                    if result.isEmpty && hasBOM && text.hasPrefix(bom) { text.removeFirst() }
                    result.append(PatchLine(text: text, ending: preferredEnding))
                default:
                    break
                }
            }
            guard oldIndex == endIndex else {
                throw ContractError.invalidPatch("hunk body does not match its old line count")
            }
            if hunk.newNoNewline {
                guard oldIndex == source.count, let index = result.indices.last, hunk.newCount > 0 else {
                    throw ContractError.invalidPatch("no-newline marker must describe the last line")
                }
                result[index].ending = ""
            }
            cursor = oldIndex
        }
        result.append(contentsOf: source[cursor...])
        // An insertion at EOF creates a new line boundary for the old last line.
        for index in result.indices.dropLast() where result[index].ending.isEmpty {
            result[index].ending = defaultEnding
        }
        return Application(
            text: (hasBOM ? bom : "") + result.map { $0.text + $0.ending }.joined(),
            hunksApplied: hunks.count,
            linesAdded: hunks.reduce(0) { $0 + $1.addedCount },
            linesRemoved: hunks.reduce(0) { $0 + $1.removedCount }
        )
    }

    /// Accept standard diff -u and one complete git diff. Paths inside the
    /// envelope are display metadata. The separately authorized path is the
    /// sole destination, and file additions, deletions and renames are excluded.
    public static func parseUnifiedDiff(_ patch: String) throws -> [Hunk] {
        var lines = patchLines(patch).map(\.text)
        while lines.last == "" { lines.removeLast() }
        while lines.first == "" { lines.removeFirst() }
        if let opening = lines.first, ["```diff", "```patch", "```"].contains(opening), lines.last == "```", lines.count > 2 {
            lines.removeLast()
            lines.removeFirst()
        }
        var hunks: [Hunk] = []
        var index = 0
        var sawFileHeader = false
        var sawGitHeader = false
        while index < lines.count {
            let line = lines[index]
            if line.hasPrefix("diff --git ") {
                guard !sawGitHeader, !sawFileHeader, hunks.isEmpty else {
                    throw ContractError.invalidPatch("apply one file per call")
                }
                sawGitHeader = true
            } else if line.hasPrefix("--- ") {
                guard !sawFileHeader, hunks.isEmpty, lines.indices.contains(index + 1),
                      lines[index + 1].hasPrefix("+++ ") else {
                    throw ContractError.invalidPatch("expected one old/new file header pair")
                }
                guard !line.hasPrefix("--- /dev/null"), !lines[index + 1].hasPrefix("+++ /dev/null") else {
                    throw ContractError.invalidPatch("use a file creation or deletion tool for this patch")
                }
                sawFileHeader = true
                index += 1
            } else if line.hasPrefix("@@") {
                hunks.append(try parseHunk(lines, index: &index))
                continue
            } else if line.hasPrefix("+") || line.hasPrefix("-") || line.hasPrefix("\\")
                        || line.hasPrefix("rename ") || line.hasPrefix("copy ")
                        || line.hasPrefix("new file mode") || line.hasPrefix("deleted file mode") {
                throw ContractError.invalidPatch("unexpected patch content outside a hunk")
            }
            index += 1
        }
        guard !hunks.isEmpty else {
            throw ContractError.invalidPatch("no unified diff hunks found")
        }
        return hunks
    }

    private static let patchHeader = try! NSRegularExpression(
        pattern: #"^@@ -([0-9]+)(?:,([0-9]+))? \+([0-9]+)(?:,([0-9]+))? @@"#)

    private static func parseHunk(_ lines: [String], index: inout Int) throws -> Hunk {
        let header = lines[index]
        guard let match = patchHeader.firstMatch(in: header, range: NSRange(header.startIndex..., in: header)) else {
            throw ContractError.invalidPatch("expected a unified diff hunk header")
        }
        func value(_ capture: Int, default fallback: Int? = nil) -> Int? {
            let range = match.range(at: capture)
            guard range.location != NSNotFound else { return fallback }
            return Range(range, in: header).flatMap { Int(header[$0]) }
        }
        guard let oldStart = value(1), let oldCount = value(2, default: 1),
              let newStart = value(3), let newCount = value(4, default: 1),
              (oldCount == 0 || oldStart > 0), (newCount == 0 || newStart > 0),
              oldCount > 0 || newCount > 0 else {
            throw ContractError.invalidPatch("invalid hunk coordinates")
        }
        var hunk = Hunk(oldStart: oldStart, oldCount: oldCount, newStart: newStart,
            newCount: newCount, oldLines: [], newLines: [], addedCount: 0, removedCount: 0, body: [])
        index += 1
        while index < lines.count {
            let row = lines[index]
            if row == #"\ No newline at end of file"#, let last = hunk.body.last?.first {
                if last != "+" { hunk.oldNoNewline = true }
                if last != "-" { hunk.newNoNewline = true }
                index += 1
                continue
            }
            if hunk.oldLines.count == oldCount && hunk.newLines.count == newCount { return hunk }
            guard let marker = row.first, marker == " " || marker == "-" || marker == "+" else { break }
            let text = String(row.dropFirst())
            if marker != "+" { hunk.oldLines.append(text) }
            if marker != "-" { hunk.newLines.append(text) }
            if marker == "-" { hunk.removedCount += 1 }
            if marker == "+" { hunk.addedCount += 1 }
            hunk.body.append(row)
            index += 1
        }
        guard hunk.oldLines.count == oldCount && hunk.newLines.count == newCount else {
            throw ContractError.invalidPatch("hunk counts -\(oldCount)/+\(newCount) do not match its body")
        }
        return hunk
    }

}
