// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import AVFoundation
import PencilKit
import CoreText
import PDFKit
import Testing
import FloeCore
import FloeDocuments
import FloeMeetings
import FloeNotes
import FloePersistence
import FloeTools
import FloeHeavyEditorSupport
import FloeFontKit
@testable import FloeApp

/// Non-empty behavioral coverage for Studio19 Meetings, Notes and Fonts:
/// transcript audio navigation, protected todos, unified verified export,
/// cross-page references/backlinks, attachment integrity/repair, assistant
/// modification location & forward history restore, and bulk font glyph
/// checks with missing-glyph preview/export.
@MainActor @Suite("Studio19 meeting, notes and font workflows", .serialized)
struct Studio19NotesTests {
    private typealias Object = [String: Any]

    // MARK: - Meetings: navigation, todos and verified export (edit + reopen)

    @Test func meetingAudioNavigationAndTodoProtectionSurviveReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio19MeetingCore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let dbURL = root.appendingPathComponent("meeting.sqlite")
        let wav = try Self.makeToneWAV(at: root.appendingPathComponent("sample.wav"), seconds: 0.5)
        let meetingID: MeetingID
        let original: CaptureSessionID, chunk: CaptureSessionID
        do {
            let service = MeetingService(database: try MeetingDatabase(path: dbURL.path))
            meetingID = try await service.createMeeting(title: "产品评审会")
            chunk = try await service.importFile(meeting: meetingID, file: wav, kind: .importedAudio,
                                                 duration: { _ in try MediaTimeRange(start: 0, end: 12) })
            original = try await service.importFile(meeting: meetingID, file: wav, kind: .importedAudio,
                                                    duration: { _ in try MediaTimeRange(start: 0, end: 12) })
            let alice = try await service.addSpeaker(meeting: meetingID, label: "Alice", userNamed: true)
            _ = try await service.appendFinal(meeting: meetingID, session: chunk,
                                              text: "第一段：确认发布范围", range: try MediaTimeRange(start: 0, end: 2.5),
                                              speaker: alice.id)
            _ = try await service.appendFinal(meeting: meetingID, session: chunk,
                                              text: "第二段：补齐缺字检查", range: try MediaTimeRange(start: 3.5, end: 6))
            _ = try await service.appendFinal(meeting: meetingID, session: chunk,
                                              text: "   ", range: try MediaTimeRange(start: 6.2, end: 6.4),
                                              speaker: alice.id)
            _ = try await service.appendFinal(meeting: meetingID, session: chunk,
                                              text: "Third: ship Friday", range: try MediaTimeRange(start: 8, end: 11))

            let source = SourceReference.recording(session: chunk, range: try MediaTimeRange(start: 3.5, end: 6))
            let todo = try await service.addTodo(meeting: meetingID, text: "整理会议纪要", source: source, origin: .aiProposed)
            _ = try await service.updateTodo(todo.id, meeting: meetingID, text: "整理并发送会议纪要", status: .done)
            let dismissed = try await service.addTodo(meeting: meetingID, text: "暂不处理的事项", origin: .user)
            _ = try await service.updateTodo(dismissed.id, meeting: meetingID, status: .dismissed)
        }

        // Reopen the same SQLite file with a fresh service instance.
        let reopened = MeetingService(database: try MeetingDatabase(path: dbURL.path))
        let segments = try await reopened.transcript(meeting: meetingID)
        #expect(segments.count == 4)
        let todos = try await reopened.todos(meeting: meetingID)
        #expect(todos.count == 2)
        let edited = try #require(todos.first { $0.text.contains("整理") })
        #expect(edited.normalizedText == "整理并发送会议纪要")
        #expect(edited.status == .done && edited.userModified)

        // A later AI proposal matching the EDITED text must dedup to the same
        // protected row without overwriting status or text.
        let proposal = try await reopened.addTodo(meeting: meetingID, text: "整理并发送  会议纪要", origin: .aiProposed)
        #expect(proposal.id == edited.id && proposal.status == .done && proposal.text == "整理并发送会议纪要")
        #expect(proposal.source == edited.source)
        #expect(try await reopened.todos(meeting: meetingID).count == 2)
        #expect(FloeMeetings.TodoItem.normalized("发  送  PDF") == "发送 pdf")
        #expect(FloeMeetings.TodoItem.normalized("re sign") != FloeMeetings.TodoItem.normalized("resign"))
        // A user re-add of a dismissed item reopens it with its new anchor.
        let reopenedTodo = try await reopened.addTodo(meeting: meetingID, text: "暂不处理的事项",
            source: .recording(session: original, range: try MediaTimeRange(start: 1, end: 2)), origin: .user)
        #expect(reopenedTodo.status == .open && reopenedTodo.source != .none)
        let repeated = try await reopened.addTodo(meeting: meetingID, text: reopenedTodo.text, origin: .user)
        #expect(repeated.source == reopenedTodo.source)

        // Audio navigation maps analysis chunks to the original take, drops
        // blank text, and resolves exact/gap/adjacent stops deterministically.
        let stops = MeetingAudioNavigation.stops(segments: segments, originalSession: { _ in original },
                                                 sessionOrder: [original], isPlayableSession: { $0 == original })
        #expect(stops.count == 3)
        #expect(stops.allSatisfy { $0.originalSessionID == original })
        #expect(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 4.0)?.text.contains("第二段") == true)
        // In the 6.0–8.0 gap, the preceding stop stays active.
        #expect(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 7.0)?.text.contains("第二段") == true)
        #expect(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 8)?.segmentID == stops[2].segmentID)
        #expect(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 11.5)?.segmentID == stops[2].segmentID)
        #expect(MeetingAudioNavigation.activeStop(in: stops, session: original, at: 0) == nil || stops.first?.start == 0)
        #expect(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[0].segmentID, direction: .previous) == nil)
        #expect(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[0].segmentID, direction: .next)?.segmentID == stops[1].segmentID)
        #expect(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[2].segmentID, direction: .next) == nil)
        #expect(MeetingAudioNavigation.adjacentStop(in: stops, from: stops[2].segmentID, direction: .next, wrap: true)?.segmentID == stops[0].segmentID)
        #expect(MeetingAudioNavigation.adjacentStop(in: stops, from: nil, direction: .next)?.segmentID == stops[0].segmentID)
        #expect(MeetingAudioNavigation.clampedSeekTime(99, in: stops[1]) == 6)
    }

    @Test func unifiedMeetingMinutesAndExportVerifierRejectTampering() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio19MeetingExport-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = MeetingService(database: try MeetingDatabase(path: root.appendingPathComponent("meeting.sqlite").path))
        let meeting = try await service.createMeeting(title: "Release Sync")
        let wav = try Self.makeToneWAV(at: root.appendingPathComponent("tone.wav"), seconds: 0.5)
        let capture = try await service.importFile(meeting: meeting, file: wav, kind: .importedAudio,
                                                   duration: { _ in try MediaTimeRange(start: 0, end: 5) })
        let s1 = try await service.appendFinal(meeting: meeting, session: capture, text: "Hello <world> & 你好",
                                               range: try MediaTimeRange(start: 0, end: 1.25))
        let s2 = try await service.appendFinal(meeting: meeting, session: capture, text: "Ship on Friday",
                                               range: try MediaTimeRange(start: 2, end: 4))
        let todo = try await service.addTodo(meeting: meeting, text: "Send recap", origin: .user)
        _ = try await service.updateTodo(todo.id, meeting: meeting, status: .done)
        _ = try await service.addTodo(meeting: meeting, text: "Book room", origin: .aiProposed)
        _ = try await service.recordDecision(meeting: meeting, text: "Keep original audio")
        _ = try await service.addNote(meeting: meeting, body: "Budget approved")
        _ = try await service.recordSummary(meeting: meeting, kind: .first, text: "Agreed to ship Friday.", window: nil)

        let input = MeetingMinutesInput(
            title: "Release Sync", segments: [s1, s2], speakers: [], notes: try await service.notes(meeting: meeting),
            todos: try await service.todos(meeting: meeting), decisions: try await service.decisions(meeting: meeting),
            summaries: try await service.summaries(meeting: meeting), personalNotes: "Personal notebook line",
            headings: .init(personalNotes: "个人笔记", summary: "AI 纪要", decisions: "结论", todos: "跟进事项", notes: "会议速记", transcript: "逐字稿"))
        let markdown = try MeetingExport.minutesData(input: input, format: .markdown)
        let mdText = String(decoding: markdown, as: UTF8.self)
        #expect(mdText.contains("# Release Sync"))
        #expect(mdText.contains("[x] Send recap") && mdText.contains("[ ] Book room"))
        #expect(mdText.contains("Personal notebook line") && mdText.contains("Keep original audio"))
        let mdProof = try MeetingExportVerifier.verify(data: markdown, format: .markdown, expectedCues: 2)
        #expect(mdProof.itemCount == 2 && mdProof.sha256.count == 64)

        let cues = try MeetingExport.cues(segments: [s1, s2])
        let srt = try MeetingExport.captionData(cues: cues, format: .srt)
        #expect(try MeetingExportVerifier.verify(data: srt, format: .srt, expectedCues: 2).itemCount == 2)
        let vtt = try MeetingExport.captionData(cues: cues, format: .vtt)
        #expect(try MeetingExportVerifier.verify(data: vtt, format: .vtt, expectedCues: 2).itemCount == 2)
        let unnumbered = "WEBVTT\n\n00:00:00.000 --> 00:00:01.250\nHello\n\n"
        #expect(try MeetingExportVerifier.verifyCaptions(unnumbered, format: .vtt) == 1)
        #expect(throws: MeetingExportError.self) {
            _ = try MeetingExportVerifier.verifyCaptions(unnumbered.replacingOccurrences(of: "01.250", with: "01,250"), format: .vtt)
        }
        // Wrong cue count and non-monotonic cues must fail closed.
        #expect(throws: MeetingExportError.self) {
            _ = try MeetingExportVerifier.verify(data: srt, format: .srt, expectedCues: 3)
        }
        let broken = Data("1\n00:00:05,000 --> 00:00:02,000\nbackwards\n\n".utf8)
        #expect(throws: MeetingExportError.self) { _ = try MeetingExportVerifier.verifyCaptions(String(decoding: broken, as: UTF8.self), format: .srt) }

        // Real DOCX and PDF reopen checks.
        let docxURL = root.appendingPathComponent("minutes.docx")
        try OfficeDocumentBuilder.createWord(at: docxURL, title: "Release Sync", paragraphs: ["Agreed to ship Friday."])
        let docxProof = try MeetingExportVerifier.verifyDOCX(data: Data(contentsOf: docxURL))
        #expect(docxProof.byteCount > 0)
        let pdfData = UIGraphicsPDFRenderer(bounds: CGRect(x: 0, y: 0, width: 300, height: 400)).pdfData { context in
            context.beginPage()
            ("Release Sync 会议纪要" as NSString).draw(at: CGPoint(x: 20, y: 20), withAttributes: [.font: UIFont.systemFont(ofSize: 14)])
        }
        #expect(try MeetingExportVerifier.verifyPDF(data: pdfData).itemCount == 1)
        #expect(throws: MeetingExportError.self) { _ = try MeetingExportVerifier.verifyPDF(data: Data("not a pdf".utf8)) }
    }

    @Test func meetingProjectSessionEditsTodosExportsVerifiedMinutesAndReopens() async throws {
        let environment = FloeAgentApp.liveEnvironment
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio19MeetingSession-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let content = PersonalContentService(root: root)
        let record = try await content.create(kind: .meeting, title: "周会纪要")
        let location = try await content.library().resolve(record.id)
        let directory = location.url.appendingPathComponent("Meeting")
        let notesRoot = root.appendingPathComponent("IsolatedNotes")
        let store = try NotesStore(root: notesRoot)
        let previousNotes = try await NotesRepository.shared.existingStore()
        await NotesRepository.shared.setStoreOverride(store)

        do {
            let session = try await MeetingProjectSession.open(id: record.id, directory: directory,
                                                               environment: environment, createNotebookIfMissing: true)
            // Real non-empty audio import + canonical transcript.
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
            let wav = root.appendingPathComponent("voice.wav")
            do {
                let audioFile = try AVAudioFile(forWriting: wav, settings: format.settings)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 32_000))
                buffer.frameLength = 32_000
                let samples = try #require(buffer.floatChannelData?[0])
                for index in 0..<32_000 { samples[index] = Float(sin(Double(index) * 2 * .pi * 220 / 16_000)) * 0.08 }
                try audioFile.write(from: buffer)
            }
            await session.importFile(wav)
            let capture = try #require(session.recordingMaterials.first?.parts.first)
            _ = try await session.service.appendFinal(meeting: MeetingID(record.id), session: capture.id,
                text: "第一项：确认设计稿", range: try MediaTimeRange(start: 0, end: 0.8))
            _ = try await session.service.appendFinal(meeting: MeetingID(record.id), session: capture.id,
                text: "Second: verify export", range: try MediaTimeRange(start: 1.0, end: 1.8))
            #expect(await session.addNote("会议要点：周五发布"))
            #expect(await session.addTodo("跟进设计稿"))
            let todo = try #require(session.todos.first { $0.text == "跟进设计稿" })
            #expect(await session.updateTodo(todo, text: "跟进设计稿并归档"))
            await session.setDone(todo, done: true)
            // An anchored follow-up keeps its original recording time range.
            let anchored = try await session.service.addTodo(
                meeting: MeetingID(record.id), text: "回听确认发布时间",
                source: .recording(session: capture.id, range: try MediaTimeRange(start: 1.0, end: 1.8)), origin: .aiProposed)
            await session.refresh()
            #expect(session.sourceDescription(anchored.source)?.contains("00:00:01.000") == true)
            #expect(session.playbackStops.count == 2)

            // Unified verified exports through the single staged writer.
            let minutesURL = try await session.exportDocumentAndWait(.minutesMarkdown)
            let minutesProof = try MeetingExportVerifier.verify(data: Data(contentsOf: minutesURL), format: .markdown, expectedCues: 2)
            #expect(session.exportVerification == minutesProof)
            // Each export publishes its own sidecar. Retain the minutes index
            // before the next export changes the session's latest result.
            let indexURL = try #require(session.exportSourceIndex)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let index = try decoder.decode(MeetingSourceIndex.self, from: Data(contentsOf: indexURL))
            #expect(index.verification?.itemCount == 2 && index.exportedSHA256 == minutesProof.sha256)
            #expect(index.exportedFileName == minutesURL.lastPathComponent)
            let srtURL = try await session.exportDocumentAndWait(.captionsSRT)
            let srtProof = try MeetingExportVerifier.verify(data: Data(contentsOf: srtURL), format: .srt, expectedCues: 2)
            #expect(srtProof.itemCount == 2)
            let srtIndexURL = try #require(session.exportSourceIndex)
            let srtIndex = try decoder.decode(MeetingSourceIndex.self, from: Data(contentsOf: srtIndexURL))
            #expect(srtIndexURL != indexURL)
            #expect(srtIndex.exportedFileName == srtURL.lastPathComponent)
            #expect(srtIndex.exportedSHA256 == srtProof.sha256)
            #expect(srtIndex.verification == srtProof && session.exportVerification == srtProof)
            #expect(!FileManager.default.fileExists(atPath: session.root.appendingPathComponent("Exports/.partial").path))

            // Close and reopen the non-empty meeting session from disk.
            try await MeetingProjectSession.prepareForDeletion(id: record.id)
            let reopened = try await MeetingProjectSession.open(id: record.id, directory: directory,
                                                                environment: environment, createNotebookIfMissing: true)
            #expect(reopened !== session)
            #expect(reopened.todos.first { $0.id == todo.id }?.text == "跟进设计稿并归档")
            #expect(reopened.todos.first { $0.id == todo.id }?.status == .done)
            #expect(reopened.notes.first?.body == "会议要点：周五发布")
            #expect(reopened.transcript.count == 2)
            #expect(reopened.playbackStops.count == 2)
            try await MeetingProjectSession.prepareForDeletion(id: record.id)
            await NotesRepository.shared.setStoreOverride(previousNotes)
        } catch {
            try? await MeetingProjectSession.prepareForDeletion(id: record.id)
            await NotesRepository.shared.setStoreOverride(previousNotes)
            throw error
        }
    }

    // MARK: - Notes: cross-page references, integrity and history restore

    @Test func notesCrossPageReferencesAttachmentRepairAndHistoryRestoreAcrossReopen() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio19Notes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // Indexing and change observers can outlive the last assertion.
        // Never unlink a live SQLite file, including on assertion failure.
        let stores = NSHashTable<NotesStore>.weakObjects()
        defer {
            Task { @MainActor in
                for _ in 0..<100 {
                    if stores.allObjects.isEmpty {
                        try? FileManager.default.removeItem(at: root)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }
        let store = try NotesStore(root: root.appendingPathComponent("NotesStore"))
        stores.add(store)
        let previous = try await NotesRepository.shared.existingStore()
        NotesProposalCenter.setStorageRootOverride(root.appendingPathComponent("Proposals"))
        defer { NotesProposalCenter.setStorageRootOverride(nil) }
        await NotesRepository.shared.setStoreOverride(store)
        let draft = NoteDocument(title: "产品手记")
        do {
            try await exerciseNotes(draft, store: store, root: root, stores: stores)
        } catch {
            await NotesRepository.shared.setStoreOverride(previous)
            try? await NotesAssistantHistoryStore.shared.removeAll(documentID: draft.id)
            throw error
        }
        await NotesRepository.shared.setStoreOverride(previous)
        try await NotesAssistantHistoryStore.shared.removeAll(documentID: draft.id)
    }

    private func exerciseNotes(_ draft: NoteDocument, store: NotesStore, root: URL, stores: NSHashTable<NotesStore>) async throws {
        let environment = FloeAgentApp.liveEnvironment
        let session = NotesSession(tabDefaults: nil)
        await session.open(using: store)
        let created = try await store.create(draft)
        try #require(await session.select(created))
        let base = try #require(session.document)
        #expect(base.id == created.id)
        let page1 = base.pages[0]
        let page2 = NotePage(elements: [NoteElement(frame: .init(x: 40, y: 50, width: 600, height: 120),
                                                    text: "第二章：字体缺字与批量检查")])
        let page3 = NotePage(elements: [NoteElement(frame: .init(x: 40, y: 50, width: 600, height: 120),
                                                    text: "第三章：发布检查清单")])
        let seeded = try await session.commit([.upsertElement(pageID: page1.id, element: NoteElement(
            frame: .init(x: 40, y: 50, width: 600, height: 120), text: "第一章：项目背景与目标")),
            .insertPage(page2, at: 1), .insertPage(page3, at: 2)], documentID: base.id, expectedRevision: base.revision)

        // Import a real PNG attachment onto page 2.
        let png = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 32)).image { ctx in
            UIColor.systemBlue.setFill(); ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
        }.pngData()!
        let pngURL = root.appendingPathComponent("pixel.png")
        try png.write(to: pngURL)
        let attachment = try await NoteFileImporter.attachment(pngURL, store: store)
        let imageElement = NoteElement(kind: .image, frame: .init(x: 60, y: 200, width: 160, height: 160),
                                       resourceID: attachment.resourceID)
        var current = try await store.document(seeded.id)
        let page2ID = current.pages[1].id, page3ID = current.pages[2].id
        current = try await session.commit([.upsertElement(pageID: page2ID, element: imageElement)],
                                           documentID: current.id, expectedRevision: current.revision)

        // 1. Cross-page reference Page 1 -> Page 3, plus cross-document link.
        let targets = NotesCrossPageReference.targets(in: [current], excludingDocumentID: current.id, excludingPageID: page1.id)
        let page3Target = try #require(targets.first { $0.pageID == page3ID })
        let refEdits = try NotesCrossPageReference.insertEdit(for: page3Target, on: page1.id, in: current)
        current = try await session.commit(refEdits, documentID: current.id, expectedRevision: current.revision)
        let backlinks = NotesCrossPageReference.backlinks(to: page3Target, in: [current])
        #expect(backlinks.count == 1 && backlinks.first?.pageID == page1.id)

        // Open the cross-page reference from Page 1 -> lands on Page 3.
        let refElement = try #require(current.pages[0].elements.first { $0.source != nil })
        let reference = try #require(refElement.source)
        #expect(reference.pageID == page3ID)
        #expect(await session.openSource(reference, excerpt: refElement.text))
        #expect(session.sourceFocus?.pageID == page3ID)
        session.clearSourceFocus()

        // Cross-document navigation from a second notebook into Page 2.
        var other = NoteDocument(title: "引用方笔记")
        let otherTarget = NotesCrossPageReference.Target(
            documentID: current.id, documentTitle: current.title, pageID: page2ID, pageIndex: 2,
            nodeID: nil, elementID: nil, excerpt: "第二章：字体缺字与批量检查", revision: current.revision, kind: .notebook)
        other.pages[0].elements = [NoteElement(frame: .init(x: 40, y: 50, width: 600, height: 100),
                                               text: "↗ 引用", source: otherTarget.source)]
        let otherSaved = try await store.create(other)
        try #require(await session.select(otherSaved))
        #expect(session.document?.id == otherSaved.id)
        #expect(await session.openSource(otherTarget.source, excerpt: otherTarget.excerpt))
        #expect(session.document?.id == current.id && session.sourceFocus?.pageID == page2ID)
        session.clearSourceFocus()
        #expect(otherSaved.id != current.id)

        // Deleted-page relocation: deleting Page 3 still finds the moved text on Page 2.
        current = try await store.document(current.id)
        var page2Edited = current.pages[1]
        page2Edited.elements.append(NoteElement(frame: .init(x: 40, y: 400, width: 600, height: 100),
                                                text: "第三章：发布检查清单（已合并到第二章）"))
        current = try await store.apply(.init(documentID: current.id, expectedRevision: current.revision,
                                              title: "合并页面", edits: [.updatePage(page2Edited), .deletePage(page3ID)]))
        let relocated = NotesCrossPageReference.resolve(reference, excerpt: refElement.text, in: current)
        guard case .relocated(let relocatedPage, let relocatedIndex) = relocated else {
            Issue.record("Expected deleted page reference to relocate to surviving excerpt")
            return
        }
        #expect(relocatedPage == page2ID && relocatedIndex == 2)
        #expect(await session.openSource(reference, excerpt: refElement.text))
        #expect(session.sourceFocus?.pageID == page2ID && session.sourceFocus?.notice != nil)
        session.clearSourceFocus()
        #expect(await session.openSource(otherTarget.source, excerpt: otherTarget.excerpt))
        #expect(session.sourceFocus?.pageID == page2ID && session.sourceFocus?.notice == nil)

        // 2. Attachment integrity: audit -> tamper CAS blob -> export fails closed -> exact-byte repair.
        let intact = try await NotesAttachmentIntegrity.audit(document: current, store: store)
        #expect(intact.isIntact && intact.verifiedCount >= 1)
        let casURL = try await store.resourceURL(attachment.resourceID)
        try Data("corrupted-bytes".utf8).write(to: casURL, options: .atomic)
        let damaged = try await NotesAttachmentIntegrity.audit(document: current, store: store)
        #expect(!damaged.isIntact && damaged.issues.first?.status == .digestMismatch)
        await #expect(throws: Error.self) {
            _ = try await NotesExport.pdf(document: current, store: store) { _, _ in }
        }
        try await NotesAttachmentIntegrity.restore(resourceID: attachment.resourceID, from: pngURL, store: store)
        let repaired = try await NotesAttachmentIntegrity.audit(document: current, store: store)
        #expect(repaired.isIntact)
        let pdfArtifact = try await NotesExport.pdf(document: current, store: store) { _, _ in }
        defer { pdfArtifact.lease?.release() }
        let reopenedPDF = try #require(CGPDFDocument(pdfArtifact.url as CFURL))
        #expect(reopenedPDF.numberOfPages == 2)

        // 3. Assistant modification location + forward history restore after reopen.
        NotesToolRegistration.register()
        let conversationID = UUID(), runID = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: conversationID, title: "Notes QA", createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: conversationID, title: "Notes QA")
        try await store.bindAssistant(conversationID: conversationID, documentID: current.id, canEdit: true)
        try await environment.runStore.saveRun(.init(id: runID, conversationID: conversationID, state: "executing",
                                                     goal: "Edit Notes and verify history", startedAt: now))
        defer {
            Task {
                _ = await RuntimeAuthorityStore.shared.revoke(runID: runID)
                try? await environment.runStore.updateRunState(id: runID, state: "completed", endedAt: Date())
                try? await environment.conversationStore.deleteConversation(id: conversationID)
            }
        }
        var context = ToolContext(runID: runID, toolCallID: "s19-notes-edit-1",
                                  allowedToolNames: NotesAssistantToolCatalog.toolNames,
                                  cancellation: CancellationToken(), conversationID: conversationID)
        context.frozenEffectiveCatalogNames = NotesAssistantToolCatalog.toolNames
        context.executionToolName = "notes.edit"
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: "notes.edit"))
        let args: Object = [
            "documentID": current.id.uuidString, "expectedRevision": current.revision,
            "title": "助手补充发布说明",
            "operations": [
                ["action": "updateText", "pageID": page1.id.uuidString,
                 "elementID": current.pages[0].elements[0].id.uuidString, "text": "第一章：已更新背景"],
                ["action": "addText", "pageID": page2ID.uuidString, "text": "助手新增：发布前检查字体缺字"]
            ]
        ]
        let arguments = try JSONSerialization.data(withJSONObject: args)
        try runner.validateArguments(arguments)
        let output = try await runner.execute(argumentsJSON: arguments, context: context)
        let payload = try #require(JSONSerialization.jsonObject(with: Data((output.capturedOutput ?? output.summary).utf8)) as? Object)
        #expect(payload["status"] as? String == "saved")
        let historyID = try #require(payload["historyID"] as? String)
        #expect((payload["changedPageNumbers"] as? [Int])?.contains(1) == true)
        #expect((payload["changes"] as? [Object])?.isEmpty == false)

        // Reopen the store from disk to prove non-empty persistence.
        let reopenedStore = try NotesStore(root: root.appendingPathComponent("NotesStore"))
        stores.add(reopenedStore)
        let afterAssistant = try await reopenedStore.document(current.id)
        #expect(afterAssistant.revision == current.revision + 1)
        #expect(NoteTextContent.reading(afterAssistant).text.contains("第一章：已更新背景"))
        #expect(NoteTextContent.reading(afterAssistant).text.contains("助手新增：发布前检查字体缺字"))

        let reopenedSession = NotesSession(tabDefaults: nil)
        await reopenedSession.open(using: reopenedStore)
        try #require(await reopenedSession.select(afterAssistant))
        let entryUUID = try #require(UUID(uuidString: historyID))
        let entry = try #require(try await NotesAssistantHistoryStore.shared.entry(id: entryUUID, documentID: current.id))
        #expect(entry.author == .assistant && entry.changes.count >= 2)
        #expect(await reopenedSession.restoreHistoryEntry(entry))
        let restored = try #require(reopenedSession.document)
        #expect(restored.revision > afterAssistant.revision, "Restore must advance revision monotonically")
        let restoredText = NoteTextContent.reading(restored).text
        #expect(restoredText.contains("第一章：项目背景与目标"))
        #expect(!restoredText.contains("第一章：已更新背景"))
        #expect(!restoredText.contains("助手新增：发布前检查字体缺字"))
        #expect(try await reopenedStore.historyState(restored.id).canUndo, "Forward restore must remain undoable")
        // Attachment repaired above survives history restore untouched.
        #expect(try await NotesAttachmentIntegrity.audit(document: restored, store: reopenedStore).isIntact)
        let stale = try await store.create(NoteDocument(title: "已删除手记"))
        _ = try await store.setTrashed(stale.id, expectedRevision: stale.revision, trashed: true)
        #expect(await session.select(stale) == false)
        #expect(session.document?.id == current.id)
    }

    // MARK: - Fonts: non-empty project edit + reopen, bulk checks, preview/export

    @Test func fontDesignBulkGlyphCheckPreviewAndExportAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio19Fonts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = FontDesignLibrary(rootURL: root.appendingPathComponent("FontLibrary"))
        let project = try await library.create()
        let directory = try await library.directory(for: project.id)
        let store = try HeavyEditorProjectStore(directory: directory, documentID: project.id, kind: .font)
        let initial = try await store.read()

        func glyph(_ name: String, _ codes: [UInt32], filled: Bool) -> EditorJSON {
            let contour: EditorJSON = filled ? .array([.array([
                .object(["id": .string("p1"), "x": .number(50), "y": .number(0), "type": .string("line")]),
                .object(["id": .string("p2"), "x": .number(400), "y": .number(0), "type": .string("line")]),
                .object(["id": .string("p3"), "x": .number(400), "y": .number(700), "type": .string("line")]),
                .object(["id": .string("p4"), "x": .number(50), "y": .number(700), "type": .string("line")])
            ])]) : .array([])
            return .object([
                "id": .string(UUID().uuidString), "name": .string(name),
                "unicodes": .array(codes.map { .number(Double($0)) }),
                "advance": .number(500), "contours": contour, "components": .array([]), "anchors": .array([])
            ])
        }
        let master = EditorJSON.object([
            "id": .string("m-bold"), "name": .string("Bold"), "location": .object(["wght": .number(700)]),
            "glyphs": .array([glyph(".notdef", [], filled: true), glyph("A", [65], filled: true), glyph("中", [0x4E2D], filled: true)])
        ])
        let editedContent = initial.content.fontDesignReplacing("glyphs", .array([
            glyph(".notdef", [], filled: true),
            glyph("A", [65], filled: true),
            glyph("B", [66], filled: true),
            glyph("space", [32], filled: false),
            glyph("C", [67], filled: false),
            glyph("中", [0x4E2D], filled: true)
        ])).fontDesignReplacing("axes", .array([.object(["tag": .string("wght"), "name": .string("Weight"),
                                                          "min": .number(400), "default": .number(400), "max": .number(700)])]))
            .fontDesignReplacing("masters", .array([master]))
        let saved = try await store.commit(content: editedContent, expectedRevision: initial.revision)
        #expect(saved.revision == initial.revision + 1)

        // Reopen the non-empty project from disk through the library.
        let reopenedProject = try await library.project(project.id)
        #expect(reopenedProject.revision == saved.revision)
        let reopenedDoc = try await HeavyEditorProjectStore(directory: directory, documentID: project.id, kind: .font).read()

        let sample = "ABC 中😀"
        let scalars = FontGlyphCoverage.scalars(for: .custom, customText: sample)
        let report = FontGlyphCoverage.checkDesign(content: reopenedDoc.content, fontID: project.id.uuidString,
                                                   fontName: "QA Typeface", required: scalars.ordered, frequencies: scalars.frequencies)
        #expect(report.requestedCount == 6 && report.coveredCount == 4) // A, B, space, 中
        let visible = scalars.ordered.filter { !FontGlyphCoverage.isWhitespace($0) }
        let outlines = FontGlyphCoverage.checkDesign(content: reopenedDoc.content, fontID: project.id.uuidString,
            fontName: "QA Typeface", required: visible, frequencies: scalars.frequencies)
        #expect(outlines.coveredCount == 3) // A, B, 中
        #expect(report.missing.map(\.character) == ["😀"])
        // 'C' is mapped but empty; space (0x20) must NOT be flagged as empty.
        #expect(report.emptyOutlines.map(\.character) == ["C"])
        // Bold master lacks 'B' (and C), so master gaps are reported.
        #expect(report.masterGaps.contains { $0.glyphName == "B" && $0.masterName == "Bold" })
        #expect(!report.isComplete)

        // Real preview PNG pages + exported bundle.
        let pages = FontGlyphCoverage.renderPreviewPages(report: report, sampleText: sample)
        #expect(pages.count == 1 && UIImage(data: pages[0]) != nil)
        let exported = try await FontGlyphCoverage.export(report: report, sampleText: sample)
        defer { exported.lease?.release() }
        #expect(FileManager.default.fileExists(atPath: exported.markdownURL.path))
        #expect(try Data(contentsOf: exported.missingCharactersURL) == Data("😀".utf8))
        let decoded = try JSONDecoder().decode(FontGlyphCoverage.Report.self, from: Data(contentsOf: exported.jsonURL))
        #expect(decoded == report)
        let markdown = String(decoding: try Data(contentsOf: exported.markdownURL), as: UTF8.self)
        #expect(markdown.contains("U+1F600") && markdown.contains("Bold"))

        // Bulk CoreText check against real system font bytes.
        let systemFont = CTFontCreateWithName("Helvetica" as CFString, 12, nil)
        let fontURL = try #require(CTFontCopyAttribute(systemFont, kCTFontURLAttribute) as? URL)
        let fontData = try Data(contentsOf: fontURL)
        let bulk = try await FontGlyphCoverage.checkBulk(
            fonts: [(id: "helvetica", name: "Helvetica", data: fontData)],
            required: scalars.ordered, frequencies: scalars.frequencies)
        #expect(bulk.totalFonts == 1)
        #expect(bulk.reports.first?.coveredCount ?? 0 >= 3, "Helvetica covers A, B and space")
        #expect(bulk.uncoveredEverywhere.contains(0x1F600), "Emoji is missing from Helvetica")
    }

    // MARK: - Fixtures

    private static func makeToneWAV(at url: URL, seconds: Double) throws -> URL {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(max(1, Int(seconds * 16_000)))
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) { samples[index] = Float(sin(Double(index) * 2 * .pi * 220 / 16_000)) * 0.06 }
        try file.write(from: buffer)
        return url
    }
}
#endif
