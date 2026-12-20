// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreGraphics
import FloeCore
import FloeDocuments
import FloeMeetings
import FloeNotes
import FloeTools

/// Single export surface for both the meeting UI and the bound assistant.
/// Every format is written into a private `.partial` staging folder, re-opened
/// and verified from disk, hashed, indexed and only then atomically published.
enum MeetingDocumentFormat: String, Sendable, CaseIterable {
    case word, pdf, notebookPDF, sources
    case minutesMarkdown, minutesText
    case transcriptMarkdown, transcriptText, captionsSRT, captionsVTT

    /// Full documents bind the saved personal notebook; transcript/caption
    /// exports and the standalone source index never require opening a notebook.
    var requiresNotebook: Bool {
        switch self {
        case .word, .pdf, .notebookPDF, .minutesMarkdown, .minutesText: true
        case .sources, .transcriptMarkdown, .transcriptText, .captionsSRT, .captionsVTT: false
        }
    }

    var transcriptFormat: MeetingExportFormat? {
        switch self {
        case .transcriptMarkdown: .markdown
        case .transcriptText: .txt
        case .captionsSRT: .srt
        case .captionsVTT: .vtt
        default: nil
        }
    }

    static func transcript(_ format: MeetingExportFormat) -> MeetingDocumentFormat {
        switch format {
        case .markdown: .transcriptMarkdown
        case .txt: .transcriptText
        case .srt: .captionsSRT
        case .vtt: .captionsVTT
        }
    }

    var title: String {
        switch self {
        case .word: IDELanguageRunText.t("Word 文字纪要", "Word minutes")
        case .pdf: IDELanguageRunText.t("PDF 文字纪要", "PDF minutes")
        case .notebookPDF: IDELanguageRunText.t("笔记 PDF（含手写）", "Notes PDF with handwriting")
        case .sources: IDELanguageRunText.t("来源与时间索引", "Source and time index")
        case .minutesMarkdown: IDELanguageRunText.t("完整会议纪要（Markdown）", "Full meeting notes (Markdown)")
        case .minutesText: IDELanguageRunText.t("完整会议纪要（纯文本）", "Full meeting notes (plain text)")
        case .transcriptMarkdown: "Markdown"
        case .transcriptText: IDELanguageRunText.t("逐字稿（TXT）", "Transcript (TXT)")
        case .captionsSRT: "SRT"
        case .captionsVTT: "WebVTT"
        }
    }
}

struct MeetingSourceIndex: Codable, Sendable {
    struct Media: Codable, Sendable { let sessionID: UUID; let displayName: String; let fileName: String? }
    struct Segment: Codable, Sendable {
        let segmentID: UUID
        let originalSessionID: UUID
        let start: Double
        let end: Double
        let speaker: String
        let text: String
    }
    struct Anchor: Codable, Sendable { let id: UUID; let text: String; let source: SourceReference }
    struct Summary: Codable, Sendable {
        let id: UUID
        let createdAt: Date
        let window: MediaTimeRange?
        let segmentIDs: [UUID]?
        let sourceStatus: String
    }
    let schemaVersion: Int
    let meetingID: UUID
    let title: String
    let capturedAt: Date
    let selectedTemplate: String
    let personalNoteID: UUID?
    let personalNoteRevision: Int?
    let media: [Media]
    let segments: [Segment]
    let notes: [Anchor]
    let decisions: [Anchor]
    let todos: [Anchor]
    let summaries: [Summary]
    var exportedFileName: String?
    var exportedSHA256: String?
    var exportedByteCount: Int?
    var verification: MeetingExportVerification?
}

/// Identity of the meeting content captured by one export. Compared again
/// after writing and whenever the UI offers sharing, so an export of A is
/// never presented as the current export once the meeting has moved to B.
struct MeetingExportContentStamp: Equatable, Sendable {
    let meetingDigest: String
    let notebookID: UUID?
    let notebookRevision: Int?

    func matches(meetingDigest: String, openNotebook: NoteDocument?, notebookPending: Bool) -> Bool {
        guard self.meetingDigest == meetingDigest else { return false }
        // Transcript, caption and source-index exports never embed the personal
        // notebook, so notebook edits do not stale those files.
        guard let notebookID else { return true }
        guard let openNotebook else { return !notebookPending }
        return openNotebook.id == notebookID
            && openNotebook.revision == notebookRevision
            && openNotebook.deletedAt == nil
            && !notebookPending
    }
}

struct MeetingExportReceipt: Equatable, Sendable, Identifiable {
    let id: UUID
    let format: MeetingDocumentFormat
    let file: URL
    let sourceIndex: URL
    let verification: MeetingExportVerification?
    let exportedAt: Date
    let stamp: MeetingExportContentStamp
}

enum MeetingExportNotice: Equatable, Sendable {
    case contentChanged
    case cancelled
    case failed
}

/// What the meeting share bar is allowed to present. Only `.current` offers
/// the primary "Share exported file" action; an older export is collapsed
/// under an explicit historical disclosure and never shared by default.
enum MeetingExportPresentation: Equatable, Sendable {
    case idle
    case exporting(MeetingDocumentFormat)
    case current(MeetingExportReceipt)
    case historical(MeetingExportReceipt, MeetingExportNotice)

    var shareableCurrent: MeetingExportReceipt? {
        guard case .current(let receipt) = self else { return nil }
        return receipt
    }

    static func refreshed(_ presentation: MeetingExportPresentation,
                          isCurrent: (MeetingExportReceipt) -> Bool) -> MeetingExportPresentation {
        switch presentation {
        case .current(let receipt) where !isCurrent(receipt):
            return .historical(receipt, .contentChanged)
        case .historical(let receipt, _) where isCurrent(receipt):
            return .current(receipt)
        default:
            return presentation
        }
    }

    static func settledAfterUnsuccessfulExport(previous: MeetingExportReceipt?,
                                               notice: MeetingExportNotice,
                                               isCurrent: (MeetingExportReceipt) -> Bool) -> MeetingExportPresentation {
        guard let previous else { return .idle }
        // If the meeting still matches the previous export byte-for-byte,
        // that file remains an exact export of the current content.
        return isCurrent(previous) ? .current(previous) : .historical(previous, notice)
    }
}

/// Only fields that actually appear in an exported meeting document or its
/// source index participate in the export freshness digest. Live settings
/// such as summary interval or the selected ASR service do not stale a file.
private struct MeetingExportDigestPayload: Encodable {
    struct Recording: Encodable {
        let id: UUID
        let displayName: String?
        let sourceFile: String?
        let state: CaptureSessionState
    }
    let meetingID: UUID
    let title: String
    let createdAt: Date
    let template: String
    let recordings: [Recording]
    let transcript: [TranscriptSegment]
    let speakers: [Speaker]
    let notes: [NoteEntry]
    let todos: [TodoItem]
    let decisions: [MeetingDecision]
    let summaries: [SummaryRecord]
    let summarySourceIDs: [UUID: [UUID]]?
    let answers: [MeetingIntelligenceState.Answer]
}

private struct MeetingDocumentSnapshot: Sendable {
    let title: String
    let paragraphs: [String]
    let minutesInput: MeetingMinutesInput
    let transcriptCueCount: Int
    var index: MeetingSourceIndex
    let notebook: NoteDocument?
    let stamp: MeetingExportContentStamp
}

extension MeetingProjectSession {
    /// Synchronous digest of the exported meeting fields. Runs only when saved
    /// meeting state or exported intelligence settings change, never per frame.
    func computeExportMeetingDigest() -> String {
        let payload = MeetingExportDigestPayload(
            meetingID: meeting.id.rawValue, title: meeting.title, createdAt: meeting.createdAt,
            template: minutesTemplate.rawValue,
            recordings: recordings.map { .init(id: $0.id.rawValue, displayName: $0.displayName,
                                               sourceFile: $0.sourceFile, state: $0.state) },
            transcript: transcript, speakers: speakers, notes: notes, todos: todos,
            decisions: decisions, summaries: summaries,
            summarySourceIDs: intelligence.summarySourceIDs, answers: intelligence.answers)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(payload) {
            return MeetingExportVerifier.sha256Hex(data)
        }
        return "fallback:\(meeting.updatedAt.timeIntervalSince1970):\(transcript.count):\(notes.count):\(todos.count):\(decisions.count):\(summaries.count)"
    }

    func isExportStampCurrent(_ stamp: MeetingExportContentStamp) -> Bool {
        let pending = notebook.pendingWrites > 0
            || notebook.unsavedDocumentIDs.contains(where: { stamp.notebookID == $0 })
        return stamp.matches(meetingDigest: exportMeetingDigest,
                             openNotebook: notebook.document,
                             notebookPending: pending)
    }

    /// Re-evaluates whether the last successful export still matches the live
    /// meeting. Called after refreshes, template/answer updates and notebook edits.
    func refreshExportPresentation() {
        exportPresentation = MeetingExportPresentation.refreshed(exportPresentation) { [self] receipt in
            isExportStampCurrent(receipt.stamp)
        }
    }

    func meetingTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1_000_000_000 else { return "--:--" }
        let ms = Int64((seconds * 1000).rounded())
        return String(format: "%02lld:%02lld:%02lld.%03lld", ms / 3_600_000, ms / 60_000 % 60, ms / 1000 % 60, ms % 1000)
    }
    func sourceDescription(_ source: SourceReference) -> String? {
        switch source {
        case .recording(let session, let range):
            let original = originalCaptureSession(for: session)
            let recording = recordings.first { $0.id == original }
            let number = recordings.firstIndex { $0.id == original }.map { $0 + 1 } ?? 1
            let name = recording?.sourceFile.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? FloeL10n.l("app.meeting_document_export.recording", number)
            return "\(name) · \(meetingTime(range.start))–\(meetingTime(range.end))"
        case .segment(let id):
            guard let segment = sourceSegment(id) else { return nil }
            return sourceDescription(.recording(session: segment.sessionID, range: segment.range))
        case .importedFile(let file, let range):
            let name = URL(fileURLWithPath: file).lastPathComponent
            return range.map { "\(name) · \(meetingTime($0.start))–\(meetingTime($0.end))" } ?? name
        case .none: return nil
        }
    }
    private func normalizedSource(_ source: SourceReference) -> SourceReference {
        switch source {
        case .recording(let session, let range): return .recording(session: originalCaptureSession(for: session), range: range)
        case .importedFile(let file, let range): return .importedFile(fileName: URL(fileURLWithPath: file).lastPathComponent, range: range)
        default: return source
        }
    }
    private func speakerLabel(_ id: SpeakerID?) -> String {
        guard var current = id else { return IDELanguageRunText.t("未标注发言人", "Unlabelled speaker") }
        var visited: Set<SpeakerID> = []
        while let speaker = speakers.first(where: { $0.id == current }), let next = speaker.mergedInto,
              visited.insert(current).inserted { current = next }
        return speakers.first(where: { $0.id == current })?.label ?? IDELanguageRunText.t("未标注发言人", "Unlabelled speaker")
    }
    typealias CheckedMeetingNote = @MainActor @Sendable () async throws -> NoteDocument

    private func documentSnapshot(checkedNote: CheckedMeetingNote?, includeNotebook: Bool) async throws -> MeetingDocumentSnapshot {
        let saved: NoteDocument?
        if let checkedNote {
            saved = try await checkedNote()
        } else if includeNotebook {
            await loadNotebook()
            guard let document = notebook.document, notebook.pendingWrites == 0,
                  !notebook.unsavedDocumentIDs.contains(document.id) else { throw NoteError.conflict }
            let store = try await NotesRepository.shared.store()
            let stored = try await store.document(document.id)
            guard notebook.pendingWrites == 0, !notebook.unsavedDocumentIDs.contains(document.id),
                  notebook.document?.id == stored.id, notebook.document?.revision == stored.revision,
                  stored.deletedAt == nil else { throw NoteError.conflict }
            saved = stored
        } else {
            saved = nil
        }
        let cues = try MeetingExport.cues(segments: transcript)
        let capturedAt = Date()
        func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
        let personalText: String?
        if let saved {
            let text = NoteTextContent.reading(saved).text
            personalText = text.isEmpty ? nil : text
        } else {
            personalText = nil
        }
        var paragraphs = [meeting.createdAt.formatted(date: .abbreviated, time: .shortened),
            t("当前纪要模板：", "Selected minutes template: ") + minutesTemplate.title]
        func section(_ title: String, _ values: [String]) {
            guard !values.isEmpty else { return }
            paragraphs += ["", title]
            paragraphs += values.flatMap { $0.components(separatedBy: .newlines) }
        }
        if let personalText { section(t("个人笔记（文字）", "Personal notes (text)"), [personalText]) }
        section(t("会议笔记", "Meeting notes"), notes.map { $0.body + (sourceDescription($0.source).map { " [\($0)]" } ?? "") })
        section(t("AI 纪要", "AI minutes"), summaries.map { $0.createdAt.formatted(date: .abbreviated, time: .shortened) + "\n" + $0.text })
        section(t("累计结论", "Decisions"), decisions.map { $0.text + (sourceDescription($0.source).map { " [\($0)]" } ?? "") })
        section(t("跟进事项", "Follow-ups"), todos.filter { $0.status != .dismissed }.map {
            ($0.status == .done ? "[x] " : "[ ] ") + $0.text + (sourceDescription($0.source).map { " [\($0)]" } ?? "")
        })
        section(t("会议问答", "Meeting questions"), intelligence.answers.map { $0.question + "\n" + $0.answer })
        section(t("逐字稿与原片时间", "Transcript and source times"), transcript.map {
            "[\(sourceDescription(.recording(session: $0.sessionID, range: $0.range)) ?? meetingTime($0.range.start))] \(speakerLabel($0.speakerID)): \($0.text)"
        })
        guard paragraphs.count <= 40_000, paragraphs.reduce(0, { $0 + $1.utf8.count }) <= 8 * 1_024 * 1_024 else {
            throw NoteError.invalidOperation(t("会议文字过长，请先导出逐字稿或部分笔记。", "The meeting is too long for one document. Export the transcript or selected notes first."))
        }
        var seen: Set<CaptureSessionID> = []
        let media = recordings.compactMap { recording -> MeetingSourceIndex.Media? in
            let original = originalCaptureSession(for: recording.id)
            guard seen.insert(original).inserted else { return nil }
            let source = recordings.first { $0.id == original } ?? recording
            let actualFile = source.sourceFile.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? (try? mediaFile(for: source).lastPathComponent)
            let number = recordings.firstIndex { $0.id == original }.map { $0 + 1 } ?? 1
            return .init(sessionID: original.rawValue, displayName: source.sourceFile.map { URL(fileURLWithPath: $0).lastPathComponent }
                ?? t("现场录音 \(number)", "Recording \(number)"), fileName: actualFile)
        }
        // Include only historical rows referenced by notes/markers/summaries;
        // the visible transcript section above stays canonical and single-copy.
        var indexedSegments = transcript
        let visibleIDs = Set(transcript.map(\.id))
        let history = sourceReferences.values.filter { !visibleIDs.contains($0.id) }
        indexedSegments.append(contentsOf: history.sorted { $0.id.description < $1.id.description })
        let index = MeetingSourceIndex(schemaVersion: 1, meetingID: id, title: meeting.title, capturedAt: capturedAt,
            selectedTemplate: minutesTemplate.rawValue, personalNoteID: saved?.id, personalNoteRevision: saved?.revision,
            media: media, segments: indexedSegments.map { .init(segmentID: $0.id.rawValue,
                originalSessionID: originalCaptureSession(for: $0.sessionID).rawValue, start: $0.range.start,
                end: $0.range.end, speaker: speakerLabel($0.speakerID), text: $0.text) },
            notes: notes.map { .init(id: $0.id.rawValue, text: $0.body, source: normalizedSource($0.source)) },
            decisions: decisions.map { .init(id: $0.id.rawValue, text: $0.text, source: normalizedSource($0.source)) },
            todos: todos.map { .init(id: $0.id.rawValue, text: $0.text, source: normalizedSource($0.source)) },
            summaries: summaries.map { .init(id: $0.id.rawValue, createdAt: $0.createdAt,
                window: $0.window, segmentIDs: intelligence.summarySourceIDs?[$0.id.rawValue],
                sourceStatus: intelligence.summarySourceIDs?[$0.id.rawValue] == nil ? "notRecorded" : "recorded") })
        var sourceLabels: [SourceReference: String] = [:]
        for source in notes.map(\.source) + decisions.map(\.source) + todos.map(\.source) {
            if let label = sourceDescription(source) { sourceLabels[source] = label }
        }
        let minutesInput = MeetingMinutesInput(
            title: meeting.title, segments: transcript, speakers: speakers,
            notes: notes, todos: todos, decisions: decisions, summaries: summaries,
            personalNotes: personalText ?? "",
            headings: .init(
                personalNotes: t("个人笔记", "Personal notes"),
                summary: t("AI 纪要", "AI minutes"),
                decisions: t("结论", "Decisions"),
                todos: t("跟进事项", "Follow-ups"),
                notes: t("会议速记", "Meeting notes"),
                transcript: t("逐字稿", "Transcript")),
            sourceLabels: sourceLabels)
        // Still in the same synchronous MainActor read as the snapshot fields
        // above, so the stamp cannot drift from the content written to disk.
        let stamp = MeetingExportContentStamp(meetingDigest: computeExportMeetingDigest(),
                                              notebookID: saved?.id, notebookRevision: saved?.revision)
        return MeetingDocumentSnapshot(title: meeting.title, paragraphs: paragraphs,
                                        minutesInput: minutesInput, transcriptCueCount: cues.count,
                                        index: index, notebook: saved, stamp: stamp)
    }
    func startDocumentExport(_ format: MeetingDocumentFormat) {
        guard documentExportTask == nil, !isStoppingForFileAction else { return }
        _ = beginDocumentExport(format, checkedNote: nil)
    }

    /// The UI and assistant share a single cancellable writer, including the
    /// deletion fence. Only the UI may open or create the notebook.
    @discardableResult
    func exportDocumentAndWait(_ format: MeetingDocumentFormat, checkedNote: CheckedMeetingNote? = nil) async throws -> URL {
        try Task.checkCancellation()
        guard documentExportTask == nil, !isStoppingForFileAction else { throw PersonalFileActionError.busy }
        let task = beginDocumentExport(format, checkedNote: checkedNote)
        return try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    /// Backward-compatible transcript/caption entry routed through the same
    /// staged, verified export pipeline as full meeting documents.
    func exportTranscript(_ format: MeetingExportFormat) async {
        _ = try? await exportDocumentAndWait(.transcript(format))
    }

    private func beginDocumentExport(_ format: MeetingDocumentFormat, checkedNote: CheckedMeetingNote?) -> Task<URL, Error> {
        let cancellation = CancellationToken()
        let attempt = UUID()
        let previousReceipt = lastExportReceipt
        exportAttemptID = attempt
        documentExportCancellation = cancellation
        isExportingDocument = true; diagnostic = nil
        // Hide any previous ShareLink as soon as a new export starts; a failed
        // or cancelled attempt must never leave the old file looking current.
        exportPresentation = .exporting(format)
        let task = Task { @MainActor [self] in
            defer {
                if exportAttemptID == attempt {
                    documentExportTask = nil; documentExportCancellation = nil; isExportingDocument = false
                }
            }
            do {
                if checkedNote == nil, format.requiresNotebook {
                    while !isRecording, intelligence.automaticSummary,
                          drainingCaptureSession != nil || liveTranscription?.isWorking == true || rollingSummaryTask != nil {
                        try await Task.sleep(for: .milliseconds(100))
                    }
                }
                try Task.checkCancellation()
                let snapshot = try await documentSnapshot(checkedNote: checkedNote, includeNotebook: format.requiresNotebook)
                #if DEBUG
                if let onDidSnapshotExportForTesting { try await onDidSnapshotExportForTesting(format) }
                #endif
                try Task.checkCancellation(); try cancellation.throwIfCancelled()
                let result = try await writeDocument(snapshot, format: format, cancellation: cancellation, checkedNote: checkedNote)
                try Task.checkCancellation(); try cancellation.throwIfCancelled()
                guard exportAttemptID == attempt, !isStoppingForFileAction else { throw CancellationError() }
                export = result.file; exportSourceIndex = result.index
                exportVerification = result.verification
                let receipt = MeetingExportReceipt(id: attempt, format: format, file: result.file,
                    sourceIndex: result.index, verification: result.verification,
                    exportedAt: Date(), stamp: snapshot.stamp)
                lastExportReceipt = receipt
                // Concurrent edits while writing make this a historical file,
                // preserved on disk but never offered as the current export.
                exportPresentation = isExportStampCurrent(receipt.stamp)
                    ? .current(receipt)
                    : .historical(receipt, .contentChanged)
                return result.file
            } catch {
                let cancelled = error is CancellationError || cancellation.isCancelled || Task.isCancelled
                if exportAttemptID == attempt {
                    if !cancelled, checkedNote == nil { diagnostic = error.localizedDescription }
                    exportPresentation = MeetingExportPresentation.settledAfterUnsuccessfulExport(
                        previous: previousReceipt, notice: cancelled ? .cancelled : .failed) { [self] receipt in
                            isExportStampCurrent(receipt.stamp)
                        }
                }
                throw error
            }
        }
        documentExportTask = task
        return task
    }

    func cancelDocumentExport() { documentExportCancellation?.cancel(); documentExportTask?.cancel() }
    func cancelDocumentExportAndWait() async {
        let task = documentExportTask
        cancelDocumentExport()
        _ = try? await task?.value
    }

    /// Re-opens the exact bytes written to staging and proves they match the
    /// requested format before any file becomes visible in `Exports`.
    private func verifyStagedOutput(_ output: URL, format: MeetingDocumentFormat,
                                    snapshot: MeetingDocumentSnapshot) throws -> MeetingExportVerification {
        let data = try Data(contentsOf: output, options: [.mappedIfSafe])
        let cueCount = snapshot.transcriptCueCount
        switch format {
        case .word:
            let verified = try MeetingExportVerifier.verifyDOCX(data: data)
            return MeetingExportVerification(byteCount: verified.byteCount, sha256: verified.sha256,
                                             itemCount: snapshot.paragraphs.count, method: verified.method)
        case .pdf, .notebookPDF:
            let verified = try MeetingExportVerifier.verifyPDF(data: data)
            guard let document = CGPDFDocument(output as CFURL), document.numberOfPages > 0 else {
                throw MeetingExportError.verificationFailed("pdfReopenFailed")
            }
            return MeetingExportVerification(byteCount: verified.byteCount, sha256: verified.sha256,
                                             itemCount: document.numberOfPages, method: "pdf-reopen-verified")
        case .minutesMarkdown:
            return try MeetingExportVerifier.verify(data: data, format: .markdown, expectedCues: cueCount)
        case .minutesText:
            return try MeetingExportVerifier.verify(data: data, format: .txt, expectedCues: cueCount)
        case .transcriptMarkdown:
            return try MeetingExportVerifier.verify(data: data, format: .markdown, expectedCues: cueCount)
        case .transcriptText:
            return try MeetingExportVerifier.verify(data: data, format: .txt, expectedCues: cueCount)
        case .captionsSRT:
            return try MeetingExportVerifier.verify(data: data, format: .srt, expectedCues: cueCount)
        case .captionsVTT:
            return try MeetingExportVerifier.verify(data: data, format: .vtt, expectedCues: cueCount)
        case .sources:
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let decoded = try decoder.decode(MeetingSourceIndex.self, from: data)
            guard decoded.meetingID == snapshot.index.meetingID else {
                throw MeetingExportError.verificationFailed("sourceIndexMismatch")
            }
            return MeetingExportVerification(byteCount: data.count, sha256: MeetingExportVerifier.sha256Hex(data),
                                             itemCount: decoded.segments.count, method: "json-readback")
        }
    }

    private func writeDocument(_ snapshot: MeetingDocumentSnapshot, format: MeetingDocumentFormat,
                               cancellation: CancellationToken, checkedNote: CheckedMeetingNote?) async throws -> (file: URL, index: URL, verification: MeetingExportVerification?) {
        let parent = root.appendingPathComponent("Exports", isDirectory: true)
        let name = "meeting-" + UUID().uuidString.lowercased()
        let staging = parent.appendingPathComponent("." + name + ".partial", isDirectory: true)
        let final = parent.appendingPathComponent(name, isDirectory: true)
        guard parent.standardizedFileURL.resolvingSymlinksInPath().path == parent.standardizedFileURL.path else {
            throw PersonalContentError.invalidProject
        }
        guard FileManager.default.fileExists(atPath: root.appendingPathComponent("meeting.sqlite").path) else { throw PersonalContentError.missingDocument }
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        do {
            var index = snapshot.index
            let stem = NotesExport.fileName(snapshot.title)
            let output: URL
            switch format {
            case .word, .pdf:
                let word = staging.appendingPathComponent(stem).appendingPathExtension("docx")
                let writer = Task.detached(priority: .userInitiated) {
                    try Task.checkCancellation()
                    try OfficeDocumentBuilder.createWord(at: word, title: snapshot.title, paragraphs: snapshot.paragraphs)
                    try Task.checkCancellation()
                }
                try await withTaskCancellationHandler { try await writer.value } onCancel: { writer.cancel() }
                try cancellation.throwIfCancelled()
                if format == .word { output = word }
                else {
                    #if canImport(FloeOfficeNative) && canImport(WebKit)
                    let hash = try FloeDigest.sha256Hex(ofFileAt: word)
                    let pdf = try await OfficePDFExportService.export(.init(sourceURL: word, sourceSHA256: hash,
                        formatExtension: "docx", plan: .init(), ownedDirectory: staging, cancellation: cancellation))
                    output = staging.appendingPathComponent(stem).appendingPathExtension("pdf")
                    try FileManager.default.copyItem(at: pdf.pdfURL, to: output)
                    #else
                    throw NoteError.invalidOperation(IDELanguageRunText.t("此安装暂不能生成会议 PDF，请导出 Word。", "This installation cannot generate a meeting PDF. Export Word instead."))
                    #endif
                }
            case .notebookPDF:
                guard let notebook = snapshot.notebook else { throw NoteError.conflict }
                let store = try await NotesRepository.shared.store()
                let artifact = try await NotesExport.pdf(document: notebook, store: store) { _, _ in }
                defer { artifact.lease?.release() }
                try cancellation.throwIfCancelled()
                output = staging.appendingPathComponent(stem + "-notes").appendingPathExtension("pdf")
                try FileManager.default.copyItem(at: artifact.url, to: output)
            case .minutesMarkdown, .minutesText:
                let minutesFormat: MeetingExportFormat = format == .minutesMarkdown ? .markdown : .txt
                let data = try MeetingExport.minutesData(input: snapshot.minutesInput, format: minutesFormat)
                output = staging.appendingPathComponent(stem + "-minutes").appendingPathExtension(minutesFormat.fileExtension)
                try data.write(to: output, options: .atomic)
            case .transcriptMarkdown, .transcriptText:
                guard let transcriptFormat = format.transcriptFormat else { throw PersonalContentError.invalidProject }
                let data = try MeetingExport.documentData(segments: snapshot.minutesInput.segments,
                    speakers: snapshot.minutesInput.speakers, title: snapshot.title, format: transcriptFormat)
                output = staging.appendingPathComponent(stem).appendingPathExtension(transcriptFormat.fileExtension)
                try data.write(to: output, options: .atomic)
            case .captionsSRT, .captionsVTT:
                guard let captionFormat = format.transcriptFormat else { throw PersonalContentError.invalidProject }
                let data = try MeetingExport.captionData(cues: MeetingExport.cues(segments: snapshot.minutesInput.segments), format: captionFormat)
                output = staging.appendingPathComponent(stem).appendingPathExtension(captionFormat.fileExtension)
                try data.write(to: output, options: .atomic)
            case .sources:
                output = staging.appendingPathComponent(stem + ".sources.json")
            }
            try Task.checkCancellation(); try cancellation.throwIfCancelled()
            if format != .sources {
                let values = try output.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard values.isRegularFile == true, let bytes = values.fileSize, bytes > 0, bytes <= 64 * 1_024 * 1_024 else { throw PersonalContentError.invalidProject }
                let verification = try verifyStagedOutput(output, format: format, snapshot: snapshot)
                index.exportedFileName = output.lastPathComponent
                index.exportedSHA256 = verification.sha256
                index.exportedByteCount = verification.byteCount
                index.verification = verification
            }
            let indexURL = format == .sources ? output : staging.appendingPathComponent(stem + ".sources.json")
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(index)
            guard data.count <= 16 * 1_024 * 1_024 else { throw PersonalContentError.invalidProject }
            try data.write(to: indexURL, options: .atomic)
            if format == .sources {
                index.verification = try verifyStagedOutput(indexURL, format: .sources, snapshot: snapshot)
                let verifiedData = try encoder.encode(index)
                try verifiedData.write(to: indexURL, options: .atomic)
            }
            if let checkedNote {
                guard let expected = snapshot.notebook, try await checkedNote() == expected else { throw PersonalContentError.changedDocument }
            }
            try Task.checkCancellation(); try cancellation.throwIfCancelled()
            guard FileManager.default.fileExists(atPath: root.appendingPathComponent("meeting.sqlite").path) else { throw PersonalContentError.missingDocument }
            try FileManager.default.moveItem(at: staging, to: final)
            return (final.appendingPathComponent(output.lastPathComponent), final.appendingPathComponent(indexURL.lastPathComponent), index.verification)
        } catch {
            #if canImport(FloeOfficeNative)
            if await OfficeAutomaticExecutionGate.shared.isQuarantined { throw error }
            #endif
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
    }
}
#endif
