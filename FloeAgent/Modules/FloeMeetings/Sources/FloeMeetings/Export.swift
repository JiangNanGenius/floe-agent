// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit

public enum MeetingExportFormat: String, Sendable, Codable, CaseIterable {
    case txt
    case markdown
    case srt
    case vtt

    public var fileExtension: String { self == .markdown ? "md" : rawValue }
}

public enum MeetingExportError: Error, Sendable, Hashable {
    case nonFiniteTimeReference(TranscriptSegmentID)
    case unsupportedFormat(MeetingExportFormat)
    case emptyContent
    case verificationFailed(String)
}

/// Pure-data exporters. SRT/VTT follow the same formatting rules as the
/// app's existing caption export (`FloeApp/Voice/SpeechCaptionExport.swift`):
/// `,` millisecond separator for SRT, `.` for VTT, `WEBVTT` header, HTML
/// escaping of `& < >`, and single-line captions. Every cue keeps its segment
/// id so time references remain verifiable back to the transcript.
public enum MeetingExport {
    /// Cue with its source segment — the export keeps the link intact.
    public struct Cue: Sendable, Hashable {
        public let segmentID: TranscriptSegmentID
        public let range: MediaTimeRange
        public let text: String
    }

    public static func cues(segments: [TranscriptSegment]) throws -> [Cue] {
        try segments.sorted { lhs, rhs in
            if lhs.range.start != rhs.range.start { return lhs.range.start < rhs.range.start }
            return lhs.ordinal < rhs.ordinal
        }.map { segment in
            guard segment.range.start.isFinite, segment.range.end.isFinite,
                  segment.range.start >= 0, segment.range.end > segment.range.start,
                  segment.range.end < 1_000_000_000 else {
                throw MeetingExportError.nonFiniteTimeReference(segment.id)
            }
            return Cue(segmentID: segment.id, range: segment.range, text: segment.text)
        }
    }

    static func timestamp(_ seconds: Double, srtStyle: Bool) -> String {
        let ms = Int((seconds * 1000).rounded())
        return String(
            format: "%02d:%02d:%02d%@%03d",
            ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, srtStyle ? "," : ".", ms % 1000
        )
    }

    static func escapedLine(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .components(separatedBy: .newlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    public static func captionData(cues: [Cue], format: MeetingExportFormat) throws -> Data {
        switch format {
        case .srt, .vtt:
            break
        case .txt, .markdown:
            throw MeetingExportError.unsupportedFormat(format)
        }
        var text = format == .vtt ? "WEBVTT\n\n" : ""
        for (index, cue) in cues.enumerated() {
            let line = escapedLine(cue.text)
            text += "\(index + 1)\n\(timestamp(cue.range.start, srtStyle: format == .srt)) --> \(timestamp(cue.range.end, srtStyle: format == .srt))\n\(line)\n\n"
        }
        return Data(text.utf8)
    }

    /// Plain-text / Markdown transcript export with speaker labels. Segments
    /// the engine never attributed keep their timestamp and text with NO
    /// fabricated "unknown speaker" identity.
    public static func documentData(
        segments: [TranscriptSegment],
        speakers: [Speaker],
        title: String,
        format: MeetingExportFormat
    ) throws -> Data {
        let cues = try cues(segments: segments)
        let resolved = Dictionary(uniqueKeysWithValues: speakers.map { ($0.id, $0) })
        func label(for id: SpeakerID?) -> String? {
            guard let id else { return nil }
            var current = id
            var seen: Set<SpeakerID> = []
            while let speaker = resolved[current], let next = speaker.mergedInto, !seen.contains(current) {
                seen.insert(current)
                current = next
            }
            let value = resolved[current]?.label ?? ""
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        var lines: [String] = []
        if format == .markdown {
            lines.append("# \(title)")
            lines.append("")
        } else {
            lines.append(title)
            lines.append("")
        }
        for cue in cues {
            let stamp = timestamp(cue.range.start, srtStyle: false)
            let segment = segments.first { $0.id == cue.segmentID }
            if let label = label(for: segment?.speakerID) {
                lines.append("[\(stamp)] \(label): \(cue.text)")
            } else {
                lines.append("[\(stamp)] \(cue.text)")
            }
        }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
}

/// Unified full-meeting document input: minutes, decisions, follow-ups,
/// manual notes and the timestamped transcript in one verified export.
public struct MeetingMinutesInput: Sendable {
    public var title: String
    public var segments: [TranscriptSegment]
    public var speakers: [Speaker]
    public var notes: [NoteEntry]
    public var todos: [TodoItem]
    public var decisions: [MeetingDecision]
    public var summaries: [SummaryRecord]
    /// Personal notebook reading text from FloeNotes, when available.
    public var personalNotes: String
    /// Localized section headings supplied by the host so the core module
    /// stays language-neutral while the App exports Chinese or English.
    public var headings: MeetingMinutesHeadings
    /// Pre-resolved readable recording/time labels keyed by source anchor.
    /// Value-only dictionary keeps `MeetingMinutesInput` strictly `Sendable`.
    public var sourceLabels: [SourceReference: String]

    public init(title: String, segments: [TranscriptSegment], speakers: [Speaker],
                notes: [NoteEntry] = [], todos: [TodoItem] = [], decisions: [MeetingDecision] = [],
                summaries: [SummaryRecord] = [], personalNotes: String = "",
                headings: MeetingMinutesHeadings = .init(),
                sourceLabels: [SourceReference: String] = [:]) {
        self.title = title
        self.segments = segments
        self.speakers = speakers
        self.notes = notes
        self.todos = todos
        self.decisions = decisions
        self.summaries = summaries
        self.personalNotes = personalNotes
        self.headings = headings
        self.sourceLabels = sourceLabels
    }
}

public struct MeetingMinutesHeadings: Sendable, Equatable {
    public var personalNotes: String
    public var summary: String
    public var decisions: String
    public var todos: String
    public var notes: String
    public var transcript: String

    public init(personalNotes: String = "Personal notes", summary: String = "Summary",
                decisions: String = "Decisions", todos: String = "Follow-ups",
                notes: String = "Notes", transcript: String = "Transcript") {
        self.personalNotes = personalNotes
        self.summary = summary
        self.decisions = decisions
        self.todos = todos
        self.notes = notes
        self.transcript = transcript
    }
}

extension MeetingExport {
    /// Renders one unified meeting document (`.markdown` or `.txt`) including
    /// every non-dismissed to-do, decision, summary, manual note and verified
    /// transcript cue. Caption formats are rejected here and use `captionData`.
    public static func minutesData(input: MeetingMinutesInput, format: MeetingExportFormat) throws -> Data {
        guard format == .markdown || format == .txt else { throw MeetingExportError.unsupportedFormat(format) }
        let cues = try cues(segments: input.segments)
        let resolved = Dictionary(uniqueKeysWithValues: input.speakers.map { ($0.id, $0) })
        func speakerLabel(for id: SpeakerID?) -> String? {
            guard let id else { return nil }
            var current = id, seen: Set<SpeakerID> = []
            while let speaker = resolved[current], let next = speaker.mergedInto, seen.insert(current).inserted {
                current = next
            }
            let value = resolved[current]?.label.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return value.isEmpty ? nil : value
        }
        func stamp(_ range: MediaTimeRange) -> String { timestamp(range.start, srtStyle: false) }
        func anchor(_ source: SourceReference) -> String {
            guard let text = input.sourceLabels[source]?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return "" }
            return " [\(text)]"
        }
        func plain(_ value: String) -> String {
            value.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        }

        let markdown = format == .markdown
        var lines: [String] = []
        lines.append(markdown ? "# \(input.title)" : input.title)
        lines.append("")

        func section(_ heading: String, _ rows: [String]) {
            guard !rows.isEmpty else { return }
            lines.append(markdown ? "## \(heading)" : heading)
            lines.append(contentsOf: rows)
            lines.append("")
        }

        let personal = input.personalNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        section(input.headings.personalNotes, personal.isEmpty ? [] : [personal])
        var summaryRows: [String] = []
        for summary in input.summaries {
            if !summaryRows.isEmpty { summaryRows.append("") }
            let stamp = summary.createdAt.formatted(date: .abbreviated, time: .shortened)
            summaryRows.append(markdown ? "### \(stamp)" : stamp)
            summaryRows.append(summary.text)
        }
        section(input.headings.summary, summaryRows)
        section(input.headings.decisions, input.decisions.map { "- " + plain($0.text) + anchor($0.source) })
        section(input.headings.todos, input.todos.filter { $0.status != .dismissed }.map { item in
            let box = item.status == .done ? "[x] " : "[ ] "
            return "- " + box + plain(item.text) + anchor(item.source)
        })
        section(input.headings.notes, input.notes.map { "- " + plain($0.body) + anchor($0.source) })
        section(input.headings.transcript, cues.map { cue in
            let segment = input.segments.first { $0.id == cue.segmentID }
            let label = speakerLabel(for: segment?.speakerID).map { "\($0): " } ?? ""
            let body = plain(cue.text)
            return markdown ? "- [\(stamp(cue.range))] \(label)\(body)" : "[\(stamp(cue.range))] \(label)\(body)"
        })

        while lines.last == "" { lines.removeLast() }
        guard lines.count > 2 else { throw MeetingExportError.emptyContent }
        let text = lines.joined(separator: "\n") + "\n"
        guard text.utf8.count <= 16 * 1_024 * 1_024 else { throw MeetingExportError.verificationFailed("documentTooLarge") }
        return Data(text.utf8)
    }
}

/// Structural read-back proof for one exported file. Produced only after the
/// written bytes were re-read from disk and checked against their format.
public struct MeetingExportVerification: Codable, Sendable, Equatable {
    public let byteCount: Int
    public let sha256: String
    public let itemCount: Int
    public let method: String

    public init(byteCount: Int, sha256: String, itemCount: Int, method: String) {
        self.byteCount = byteCount
        self.sha256 = sha256
        self.itemCount = itemCount
        self.method = method
    }
}

/// Pure-data reopen verification for meeting exports. Never trusts a success
/// string from the writer: every exported file is re-read and checked here.
public enum MeetingExportVerifier {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func verify(data: Data, format: MeetingExportFormat, expectedCues: Int? = nil) throws -> MeetingExportVerification {
        guard !data.isEmpty else { throw MeetingExportError.emptyContent }
        let digest = sha256Hex(data)
        switch format {
        case .txt, .markdown:
            guard let text = String(data: data, encoding: .utf8),
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !text.unicodeScalars.contains(where: { $0.value == 0xFFFD || $0.value == 0 }) else {
                throw MeetingExportError.verificationFailed("invalidUTF8")
            }
            let cueLines = text.components(separatedBy: .newlines).filter {
                $0.range(of: #"^\s*(?:-\s*)?\[\d{2}:\d{2}:\d{2}\.\d{3}\]"#, options: .regularExpression) != nil
            }.count
            if let expectedCues, expectedCues > 0, cueLines != expectedCues {
                throw MeetingExportError.verificationFailed("cueCountMismatch:\(cueLines)!=\(expectedCues)")
            }
            return MeetingExportVerification(byteCount: data.count, sha256: digest, itemCount: cueLines, method: "utf8-readback")
        case .srt, .vtt:
            guard let text = String(data: data, encoding: .utf8) else { throw MeetingExportError.verificationFailed("invalidUTF8") }
            let count = try verifyCaptions(text, format: format)
            if let expectedCues, count != expectedCues {
                throw MeetingExportError.verificationFailed("cueCountMismatch:\(count)!=\(expectedCues)")
            }
            return MeetingExportVerification(byteCount: data.count, sha256: digest, itemCount: count, method: "caption-readback")
        }
    }

    /// Verifies SRT/VTT cue numbering, timestamps (`end > start`), monotonic
    /// order and non-empty cue payloads.
    public static func verifyCaptions(_ text: String, format: MeetingExportFormat) throws -> Int {
        var body = text.replacingOccurrences(of: "\r\n", with: "\n")
        if format == .vtt {
            guard body.hasPrefix("WEBVTT") else { throw MeetingExportError.verificationFailed("missingWEBVTTHeader") }
            body = String(body.dropFirst("WEBVTT".count))
        }
        let separator = format == .srt ? "," : "."
        let pattern = #"^(\d{2}):(\d{2}):(\d{2})[,.](\d{3})\s+-->\s+(\d{2}):(\d{2}):(\d{2})[,.](\d{3})$"#
        let regex = try NSRegularExpression(pattern: pattern)
        var previousStart = -1.0
        var count = 0
        for rawBlock in body.components(separatedBy: "\n\n") {
            let lines = rawBlock.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            let timingIndex: Int
            // captionData emits numbered cues for both formats. VTT also
            // allows a timestamp as the first line with no cue identifier.
            if format == .srt || Int(lines[0]) != nil {
                guard lines.count >= 2, Int(lines[0]) == count + 1 else {
                    throw MeetingExportError.verificationFailed("invalidCueNumber")
                }
                timingIndex = 1
            } else {
                timingIndex = 0
            }
            guard lines.count > timingIndex else { throw MeetingExportError.verificationFailed("missingCueText") }
            let timing = lines[timingIndex]
            guard timing.components(separatedBy: separator).count == 3,
                  let match = regex.firstMatch(in: timing, range: NSRange(timing.startIndex..., in: timing)),
                  match.numberOfRanges == 9 else {
                throw MeetingExportError.verificationFailed("invalidCueTiming")
            }
            func number(_ index: Int) -> Int {
                guard let range = Range(match.range(at: index), in: timing) else { return -1 }
                return Int(timing[range]) ?? -1
            }
            let startMs = ((number(1) * 60 + number(2)) * 60 + number(3)) * 1000 + number(4)
            let endMs = ((number(5) * 60 + number(6)) * 60 + number(7)) * 1000 + number(8)
            guard number(2) < 60, number(3) < 60, number(6) < 60, number(7) < 60,
                  startMs >= 0, endMs > startMs, Double(startMs) >= previousStart else {
                throw MeetingExportError.verificationFailed("nonMonotonicCueTiming")
            }
            let cueText = lines[(timingIndex + 1)...].joined(separator: " ").trimmingCharacters(in: .whitespaces)
            guard !cueText.isEmpty else { throw MeetingExportError.verificationFailed("emptyCueText") }
            previousStart = Double(startMs)
            count += 1
        }
        return count
    }

    /// Reopens PDF bytes structurally (`%PDF-` header, `%%EOF` trailer and at
    /// least one page object). Callers with PDFKit/CoreGraphics additionally
    /// verify the rendered page count.
    public static func verifyPDF(data: Data) throws -> MeetingExportVerification {
        guard data.count >= 16, data.prefix(5) == Data("%PDF-".utf8),
              let tail = String(data: data.suffix(min(data.count, 4096)), encoding: .isoLatin1),
              tail.contains("%%EOF") else {
            throw MeetingExportError.verificationFailed("invalidPDFStructure")
        }
        let text = String(data: data, encoding: .isoLatin1) ?? ""
        let pageMarkers = text.components(separatedBy: "/Type").dropFirst().filter {
            let trimmed = $0.trimmingCharacters(in: .whitespaces)
            return trimmed.hasPrefix("/Page") && !trimmed.hasPrefix("/Pages")
        }.count
        guard pageMarkers > 0 || text.contains("/Type /Page") || text.contains("/Type/Page") else {
            throw MeetingExportError.verificationFailed("pdfHasNoPages")
        }
        return MeetingExportVerification(byteCount: data.count, sha256: sha256Hex(data), itemCount: max(1, pageMarkers), method: "pdf-readback")
    }

    /// Verifies a `.docx` ZIP package contains its content types and main
    /// document part, and that local ZIP headers are readable.
    public static func verifyDOCX(data: Data) throws -> MeetingExportVerification {
        guard data.count >= 22, data.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]) else {
            throw MeetingExportError.verificationFailed("invalidDOCXContainer")
        }
        guard let text = String(data: data, encoding: .isoLatin1),
              text.contains("[Content_Types].xml"), text.contains("word/document.xml") else {
            throw MeetingExportError.verificationFailed("missingDOCXParts")
        }
        return MeetingExportVerification(byteCount: data.count, sha256: sha256Hex(data), itemCount: 1, method: "docx-readback")
    }
}
