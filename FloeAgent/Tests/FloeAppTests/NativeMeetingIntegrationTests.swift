// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import AVFoundation
import FloeCore
import FloeMeetings
import FloeMeetingsAV
import FloeNotes
import FloePersistence
import FloeTools
@testable import FloeApp

@Suite("Personal meeting storage")
struct NativeMeetingIntegrationTests {
    @Test @MainActor func concurrentInspectionSharesOneMeetingAndDoesNotCreateANotebook() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-open-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let content = PersonalContentService(root: root)
        let record = try await content.create(kind: .meeting, title: "Shared meeting session")
        let library = try await content.library()
        let location = try await library.resolve(record.id)
        let directory = location.url.appendingPathComponent("Meeting")
        let readers = (0..<4).map { _ in
            Task { @MainActor in
                try await MeetingProjectSession.open(id: record.id, directory: directory,
                    environment: FloeAgentApp.liveEnvironment, createNotebookIfMissing: false)
            }
        }
        let owner = try await readers[0].value
        for reader in readers.dropFirst() {
            let opened = try await reader.value
            #expect(opened === owner)
            #expect(opened.service === owner.service)
        }
        let alias = root.appendingPathComponent("AliasedMeeting")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        do {
            _ = try await MeetingProjectSession.open(id: record.id, directory: alias,
                environment: FloeAgentApp.liveEnvironment, createNotebookIfMissing: false)
            Issue.record("Meeting inspection accepted an aliased project directory")
        } catch PersonalContentError.invalidProject {}
        #expect(owner.notebook.document == nil)
        #expect(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("personal-note.json").path))
        try await MeetingProjectSession.prepareForDeletion(id: record.id)
    }

    @Test func createdMeetingSurvivesTheStagingMoveAndReopensInTheNativeService() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-library-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let content = PersonalContentService(root: root)
        let record = try await content.create(kind: .meeting, title: "Meeting original")
        let library = try await content.library()
        let location = try await library.resolve(record.id)
        let database = try MeetingDatabase(path: location.url.appendingPathComponent("Meeting/meeting.sqlite").path)
        let service = MeetingService(database: database)
        let meeting = try await service.meeting(MeetingID(record.id))
        #expect(meeting.title == record.title)
        _ = try await service.addNote(meeting: meeting.id, body: "Original manual note")
        let todo = try await service.addTodo(meeting: meeting.id, text: "Review source", origin: .user)
        _ = try await service.updateTodo(todo.id, meeting: meeting.id, status: .done)
        let another = MeetingService(database: try MeetingDatabase(path: location.url.appendingPathComponent("Meeting/meeting.sqlite").path))
        #expect(try await another.notes(meeting: meeting.id).map(\.body) == ["Original manual note"])
        #expect(try await another.todos(meeting: meeting.id).first?.status == .done)
        #expect(try await another.meeting(meeting.id).id.rawValue == record.id)
    }
}

@Suite("Meeting live transcription recovery")
@MainActor
struct MeetingLiveTranscriptionRecoveryTests {
    private struct Fixture {
        let root: URL
        let service: MeetingService
        let meetingID: MeetingID
        let original: CaptureSessionID
        let chunks: [MeetingPCMChunk]
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-live-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let service = MeetingService(database: try MeetingDatabase(path: root.appendingPathComponent("meeting.sqlite").path))
        let meetingID = try await service.createMeeting(title: "Live recovery")
        let writer = try MeetingPCMChunkRecorder(configuration: .init(directory: root.appendingPathComponent("Recordings")),
            session: CaptureSessionID(), chunkSeconds: 3)
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 16_000))
        buffer.frameLength = 16_000
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<16_000 { samples[index] = Float(sin(Double(index) * .pi * 440 / 8_000)) * 0.05 }
        let frame = try MeetingPCMFrame(copying: buffer)
        var chunks: [MeetingPCMChunk] = []
        for _ in 0..<4 {
            if let chunk = try await writer.append(frame) { chunks.append(chunk) }
        }
        if let tail = try await writer.finish() { chunks.append(tail) }
        let originalURL = await writer.originalURL
        let original = try await service.importFile(meeting: meetingID, file: originalURL,
            kind: .importedAudio, duration: AudioFileProbe.durationRange)
        return Fixture(root: root, service: service, meetingID: meetingID, original: original, chunks: chunks)
    }

    @Test func busyDecoderWaitsThenCommitsTheActualOffsetAndDoesNotReplayAfterReopen() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var calls = 0
        let queue = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: fixture.service,
            transcribeChunk: { _, _ in
                calls += 1
                if calls == 1 { throw AssistantAudioError.transcriptionBusy }
                return .init(segments: [.init(start: 0, end: 0.5, text: "Actual source", words: [])], language: "en")
            }, retryDelay: { _ in }, onChange: {})
        let tail = try #require(fixture.chunks.last)
        #expect(tail.range.start == 3)
        queue.enqueue(session: fixture.original, file: tail.file, range: tail.range)
        await queue.waitUntilIdle()
        #expect(calls == 2 && !queue.requiresRetry && !queue.isWorking)
        #expect(queue.chunks.first?.state == .complete)
        let saved = try await fixture.service.transcript(meeting: fixture.meetingID)
        #expect(saved.count == 1 && saved.first?.range.start == 3 && saved.first?.range.end == 3.5)
        let segment = try #require(saved.first)
        _ = try await fixture.service.correctSegment(segment.id, meeting: fixture.meetingID, newText: "User correction")
        let reopenedService = MeetingService(database: try MeetingDatabase(path: fixture.root.appendingPathComponent("meeting.sqlite").path))
        let reopened = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: reopenedService,
            transcribeChunk: { _, _ in
                Issue.record("A completed chunk must not run again")
                return .init(segments: [], language: nil)
            }, onChange: {})
        reopened.retryUnfinished()
        await reopened.waitUntilIdle()
        let reread = try await reopenedService.transcript(meeting: fixture.meetingID)
        #expect(reread.count == 1 && reread.first?.text == "User correction")
    }

    @Test func unavailableServiceRetainsTheRemainingQueueUntilAnExplicitConfigurationChange() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var ready = false
        var calls = 0
        let queue = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: fixture.service,
            transcribeChunk: { _, _ in
                calls += 1
                guard ready else { throw AssistantAudioError.serviceUnavailable("fixture") }
                return .init(segments: [.init(start: 0, end: 0.5, text: "Recovered", words: [])], language: "en")
            }, onChange: {})
        for chunk in fixture.chunks { queue.enqueue(session: fixture.original, file: chunk.file, range: chunk.range) }
        await queue.waitUntilIdle()
        #expect(calls == 1 && queue.requiresRetry && queue.failedCount == 1 && queue.pendingCount == 1)
        #expect(try await fixture.service.transcript(meeting: fixture.meetingID).isEmpty)
        ready = true
        queue.configure(enabled: true, serviceID: "new-service", resumeUnfinished: true)
        await queue.waitUntilIdle()
        #expect(calls == 3 && queue.unfinishedCount == 0 && !queue.requiresRetry)
        #expect(try await fixture.service.transcript(meeting: fixture.meetingID).count == 2)
    }

    @Test func cancellationJoinsTheBusyWaitAndPreservesLaterAudioWithoutDecodingIt() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let (waiting, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        var calls = 0
        let queue = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: fixture.service,
            transcribeChunk: { _, _ in calls += 1; throw AssistantAudioError.transcriptionBusy },
            retryDelay: { _ in
                continuation.yield(())
                try await Task.sleep(for: .seconds(60))
            }, onChange: {})
        let first = try #require(fixture.chunks.first)
        queue.enqueue(session: fixture.original, file: first.file, range: first.range)
        var iterator = waiting.makeAsyncIterator()
        _ = await iterator.next()
        await queue.cancelAndWait()
        let tail = try #require(fixture.chunks.last)
        queue.enqueue(session: fixture.original, file: tail.file, range: tail.range)
        await queue.waitUntilIdle()
        #expect(calls == 1 && !queue.enabled && !queue.isWorking && queue.chunks.count == 2)
        #expect(try await fixture.service.transcript(meeting: fixture.meetingID).isEmpty)
        #expect(fixture.chunks.allSatisfy { FileManager.default.fileExists(atPath: $0.file.path) })
        continuation.finish()
    }

    @Test func silentChunkCompletesWithoutCreatingTranscriptText() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let queue = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: fixture.service,
            transcribeChunk: { _, _ in .init(segments: [], language: nil) }, onChange: {})
        let chunk = try #require(fixture.chunks.first)
        queue.enqueue(session: fixture.original, file: chunk.file, range: chunk.range)
        await queue.waitUntilIdle()
        #expect(queue.chunks.first?.state == .complete && queue.diagnostic == nil && !queue.requiresRetry)
        #expect(try await fixture.service.transcript(meeting: fixture.meetingID).isEmpty)
    }

    @Test func noSpeechChunkDoesNotBlockLaterSpeechOrReplayAfterReopen() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var calls = 0
        let queue = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: fixture.service,
            transcribeChunk: { _, _ in
                calls += 1
                if calls == 1 { return .init(segments: [], language: nil) }
                return .init(segments: [.init(start: 0, end: 0.5, text: "Speech after the pause", words: [])], language: "en")
            }, onChange: {})
        for chunk in fixture.chunks { queue.enqueue(session: fixture.original, file: chunk.file, range: chunk.range) }
        await queue.waitUntilIdle()
        #expect(calls == fixture.chunks.count && calls == 2)
        #expect(queue.unfinishedCount == 0 && !queue.requiresRetry && queue.diagnostic == nil)
        let rows = try await fixture.service.transcript(meeting: fixture.meetingID)
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.text == "Speech after the pause" && row.range.start == 3)
        var replayed = 0
        let reopened = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: fixture.service,
            transcribeChunk: { _, _ in replayed += 1; throw AssistantAudioError.transcriptionFailed }, onChange: {})
        reopened.configure(enabled: true, serviceID: nil, resumeUnfinished: true)
        await reopened.waitUntilIdle()
        #expect(replayed == 0 && !reopened.requiresRetry && reopened.unfinishedCount == 0)
        #expect(try await fixture.service.transcript(meeting: fixture.meetingID).count == 1)
        #expect(fixture.chunks.allSatisfy { FileManager.default.fileExists(atPath: $0.file.path) })
    }

    @Test func transcriptionFailuresKeepActionableCategoriesWithoutRawErrorText() {
        #expect(AssistantAudioService.mapFileTranscriptionError(FileSpeechError.empty, route: "enhanced") == .noSpeechRecognized)
        #expect(AssistantAudioService.mapFileTranscriptionError(FileSpeechError.unavailable, route: "enhanced") == .transcriptionUnavailable)
        #expect(AssistantAudioService.mapFileTranscriptionError(FileSpeechError.timedOut, route: "system") == .transcriptionTimedOut)
        #expect(AssistantAudioService.mapFileTranscriptionError(FileSpeechError.invalidAudio, route: "system") == .transcriptionAudioUnreadable)
        let raw = NSError(domain: "Synthetic", code: 12, userInfo: [NSLocalizedDescriptionKey: "private provider response"])
        let mapped = AssistantAudioService.mapFileTranscriptionError(raw, route: "enhanced")
        #expect(mapped == .transcriptionFailed)
        #expect(!mapped.localizedDescription.contains("private provider response"))
        #expect(AssistantAudioService.mapASRError(.authentication) == .transcriptionAuthenticationFailed)
        #expect(AssistantAudioService.mapASRError(.quotaOrRateLimited) == .transcriptionRateLimited)
        #expect(AssistantAudioService.mapASRError(.emptyResult) == .noSpeechRecognized)
        #expect(AssistantAudioService.mapASRError(.httpStatus(500)) == .transcriptionFailed)
    }

    /// A paused recording and its resumed successor both start their media
    /// timeline at zero. Coverage measured on the new capture must never make
    /// an older session's chunk look transcribed (or block it forever).
    @Test func liveCoverageOfAnotherCaptureNeverCoversAnOlderChunk() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        var calls = 0
        let queue = try MeetingLiveTranscription(meetingID: fixture.meetingID, root: fixture.root, service: fixture.service,
            transcribeChunk: { _, _ in
                calls += 1
                return .init(segments: [.init(start: 0, end: 0.5,
                    text: "older session", words: [])], language: "en")
            }, onChange: {})
        let chunk = try #require(fixture.chunks.first)
        queue.liveGate = {
            MeetingLiveCoverageGate(
                session: CaptureSessionID(), active: true, coverage: [chunk.range])
        }
        queue.enqueue(session: fixture.original, file: chunk.file, range: chunk.range)
        await queue.waitUntilIdle()
        #expect(calls == 1, "another capture's coverage must not be applied")
        #expect(queue.chunks.first?.state == .complete)
        #expect(try await fixture.service.transcript(meeting: fixture.meetingID).count == 1)
    }

    @Test func textOnlyCloudResultKeepsTextWithMeasuredSourceIntervalAndNoInventedWordTimes() async throws {
        let fixture = try await fixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let file = try #require(fixture.chunks.first?.file)
        let measured = try await AudioFileProbe.durationRange(file)
        let result = AssistantAudioTranscriptionResult(text: " Actual cloud text ", segments: [],
            service: .init(id: "fixture-cloud", capability: .transcription, title: "Fixture", provider: "fixture",
                local: false, ready: true, requiresCredential: false), engine: "cloud", language: "en")
        let decoded = try await MeetingLiveTranscription.transcript(result, from: file)
        #expect(decoded.segments.count == 1 && decoded.language == "en")
        let segment = try #require(decoded.segments.first)
        #expect(segment.text == "Actual cloud text" && segment.start == measured.start && segment.end == measured.end)
        #expect(segment.words.isEmpty && segment.speaker == nil)
        let empty = AssistantAudioTranscriptionResult(text: " \n ", segments: [], service: result.service, engine: "cloud", language: nil)
        let silent = try await MeetingLiveTranscription.transcript(empty, from: file)
        #expect(silent.segments.isEmpty)
    }
}

@Suite("Meeting project closed loop", .serialized)
@MainActor struct MeetingProjectClosedLoopTests {
    private func call(_ name: String, _ args: [String: Any], _ context: ToolContext) async throws -> [String: Any] {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: args), context: context)
        let data = Data((output.capturedOutput ?? output.summary).utf8)
        #expect(StudioToolOutput.hash(data) == output.fullOutputSHA256)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func readState(_ id: UUID, context: ToolContext) async throws -> (revision: String, state: [String: Any]) {
        var offset = 0, text = "", revision: String?
        for _ in 0..<64 {
            let page = try await call("studio.read", ["projectID": id.uuidString, "offset": offset, "limit": 1024], context)
            let current = try #require(page["revision"] as? String)
            if let revision { #expect(revision == current) } else { revision = current }
            text += try #require(page["contentJSON"] as? String)
            if let next = page["nextOffset"] as? Int {
                try #require(next > offset); offset = next; continue
            }
            let object = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
            return (revision: try #require(revision), state: object)
        }
        throw PersonalContentError.changedDocument
    }

    @Test func importedAudioTranscriptAssistantNoteAndWordExportSurviveReopen() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("meeting-closed-loop-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let previousStore = try await NotesRepository.shared.existingStore()
        let store = try NotesStore(root: temporary.appendingPathComponent("Notes"))
        await NotesRepository.shared.setStoreOverride(store)
        var record: PersonalContentRecord?
        var conversation: UUID?
        var run: UUID?
        @MainActor func cleanup() async {
            if let record { try? await MeetingProjectSession.prepareForDeletion(id: record.id) }
            if let run { try? await environment.runStore.updateRunState(id: run, state: "completed", endedAt: Date()) }
            if let conversation { try? await environment.conversationStore.deleteConversation(id: conversation) }
            await NotesRepository.shared.setStoreOverride(previousStore)
            try? FileManager.default.removeItem(at: temporary)
            if let record {
                if let location = try? await PersonalContentService.shared.library().resolve(record.id) {
                    try? FileManager.default.removeItem(at: location.url)
                }
            }
        }
        do {
            let created = try await PersonalContentService.shared.create(kind: .meeting, title: "Synthetic closed loop " + String(UUID().uuidString.prefix(8)))
            record = created
            let location = try await PersonalContentService.shared.library().resolve(created.id)
            let session = try await MeetingProjectSession.open(id: created.id,
                directory: location.url.appendingPathComponent("Meeting"), environment: environment, createNotebookIfMissing: false)

            // 1. Real import of a synthetic voiced 1.2 s PCM WAV.
            let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
            let sourceURL = temporary.appendingPathComponent("synthetic-voice.wav")
            do {
                let audioFile = try AVAudioFile(forWriting: sourceURL, settings: format.settings)
                let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 19_200))
                buffer.frameLength = 19_200
                let samples = try #require(buffer.floatChannelData?[0])
                for index in 0..<19_200 { samples[index] = Float(sin(Double(index) * 2 * .pi * 440 / 16_000)) * 0.08 }
                try audioFile.write(from: buffer)
            }
            await session.importFile(sourceURL)
            #expect(session.diagnostic == nil)
            let material = try #require(session.recordingMaterials.first)
            #expect(material.canPlay && material.parts.count == 1)
            let capture = material.parts[0]
            let prepared = try await MeetingRecordingPlayback.prepare(
                sources: [.init(session: capture.id, file: try session.mediaFile(for: capture))], root: session.root)
            #expect(prepared.timeline.duration > 1.1 && prepared.timeline.duration < 1.3)

            // A rejected non-audio import must not leave an orphan file in Media/.
            let badURL = temporary.appendingPathComponent("not-audio.txt")
            try Data("plain text".utf8).write(to: badURL)
            await session.importFile(badURL)
            #expect(session.diagnostic != nil)
            session.diagnostic = nil
            let mediaFiles = try FileManager.default.contentsOfDirectory(atPath: session.root.appendingPathComponent("Media").path)
            #expect(mediaFiles.count == 1)

            // 2. Real transcript commit + user correction (no external ASR service).
            let first = try await session.service.appendFinal(meeting: MeetingID(created.id), session: capture.id,
                text: "Draft launch date", range: try MediaTimeRange(start: 0.0, end: 0.5))
            _ = try await session.service.appendFinal(meeting: MeetingID(created.id), session: capture.id,
                text: "Owner is Li Si", range: try MediaTimeRange(start: 0.6, end: 1.1))
            await session.correct(first, text: "Confirmed launch date is Friday")
            #expect(session.transcript.first?.text == "Confirmed launch date is Friday")

            // 3. Concurrent first-open must create exactly ONE bound notebook.
            async let openA: Void = session.loadNotebook()
            async let openB: Void = session.loadNotebook()
            _ = await (openA, openB)
            #expect(try await store.documents(includeTrash: true).count == 1)
            let boundNote = try #require(session.notebook.document)

            // 4. Real assistant studio.read -> studio.edit(note) -> studio.read readback.
            let boundConversation = try await environment.studioCoordinator.assistant(for: created)
            conversation = boundConversation
            let runID = UUID(); run = runID
            try await environment.runStore.saveRun(.init(id: runID, conversationID: boundConversation,
                state: "executing", goal: "Append meeting minute", startedAt: Date()))
            var context = ToolContext(runID: runID, toolCallID: UUID().uuidString,
                allowedToolNames: StudioCoordinator.names, cancellation: CancellationToken(), conversationID: boundConversation)
            context.frozenEffectiveCatalogNames = StudioCoordinator.names
            context.approvalGrantID = UUID()
            let before = try await readState(created.id, context: context)
            let assistantText = "Assistant minute: ship Friday; owner Li Si."
            let command = try JSONSerialization.data(withJSONObject: ["action": "note", "text": assistantText])
            _ = try await call("studio.edit", ["projectID": created.id.uuidString, "expectedRevision": before.revision,
                "operationsJSON": String(decoding: command, as: UTF8.self)], context)
            let after = try await readState(created.id, context: context)
            let afterNote = try StudioMeetingNotesContract.expectedNotebook(inState: JSONSerialization.data(withJSONObject: after.state))
            let persistedNote = try await store.document(boundNote.id)
            #expect(persistedNote.revision == boundNote.revision + 1)
            #expect(NoteTextContent.reading(persistedNote).text.contains(assistantText))
            #expect(afterNote.id == boundNote.id && afterNote.revision == persistedNote.revision)
            #expect(NoteTextContent.reading(afterNote).text.contains(assistantText))
            #expect(session.notebook.document?.revision == persistedNote.revision)

            // 5. Timestamped quick notes with revision-guarded editing.
            #expect(await session.addNote("Check Q3 budget"))
            let quick = try #require(session.notes.first { $0.body == "Check Q3 budget" })
            _ = try await session.service.addNote(meeting: MeetingID(created.id), body: "Anchored decision",
                source: .recording(session: capture.id, range: try MediaTimeRange(start: 0.1, end: 0.6)))
            await session.refresh()
            #expect(session.notes.count == 2)
            #expect(session.notes.contains { session.sourceDescription($0.source) != nil })
            #expect(await session.updateNote(quick, body: "Check Q3 budget sheet"))
            #expect(await session.updateNote(quick, body: "Stale overwrite") == false)
            session.diagnostic = nil
            #expect(session.notes.first { $0.id == quick.id }?.body == "Check Q3 budget sheet")

            // 6. A stale assistant revision cannot trigger even a staged export.
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: "studio.run"))
            func wordArguments(_ revision: String) throws -> Data {
                let input = try JSONSerialization.data(withJSONObject: ["expectedRevision": revision])
                return try JSONSerialization.data(withJSONObject: ["projectID": created.id.uuidString,
                    "action": "exportMeetingWord", "inputJSON": String(decoding: input, as: UTF8.self)])
            }
            context.toolCallID = "stale-meeting-word"
            do {
                _ = try await runner.execute(argumentsJSON: wordArguments(after.revision), context: context)
                Issue.record("A stale meeting revision produced an export")
            } catch PersonalContentError.changedDocument {}
            #expect(session.export == nil && session.exportSourceIndex == nil)
            #expect(!session.isExportingDocument)

            // 7. Drop the UI session, then export through the real assistant on
            // a cold open. It must neither select a notebook nor start capture.
            try await MeetingProjectSession.prepareForDeletion(id: created.id)
            let saved = try await readState(created.id, context: context)
            context.toolCallID = "saved-meeting-word"
            let output = try await runner.execute(argumentsJSON: wordArguments(saved.revision), context: context)
            let receipt = try #require(output.outputFiles.first)
            #expect(output.outputFiles.count == 1 && receipt.taskID == boundConversation)
            #expect(receipt.runID == runID && receipt.producerTool == "studio.run")
            guard case .verified(let snapshot) = RunOutputSnapshotStore.verify(receipt) else {
                Issue.record("Missing task-owned meeting Word file")
                throw PersonalContentError.missingDocument
            }
            let cold = try await MeetingProjectSession.open(id: created.id, directory: session.root,
                environment: environment, createNotebookIfMissing: false)
            #expect(cold !== session && cold.notebook.document == nil)
            #expect(!cold.isRecording && !cold.isExportingDocument)
            #expect(try await store.documents(includeTrash: true).count == 1)
            #expect(try await readState(created.id, context: context).revision == saved.revision)
            let wordURL = try #require(cold.export)
            #expect(receipt.displayName == wordURL.lastPathComponent)
            #expect(try Data(contentsOf: snapshot) == Data(contentsOf: wordURL))
            #expect(wordURL.pathExtension == "docx" && FileManager.default.fileExists(atPath: wordURL.path))
            let indexURL = try #require(cold.exportSourceIndex)
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let index = try decoder.decode(MeetingSourceIndex.self, from: Data(contentsOf: indexURL))
            #expect(index.meetingID == created.id && index.personalNoteRevision == persistedNote.revision)
            #expect(index.exportedFileName == wordURL.lastPathComponent && index.exportedSHA256 == receipt.sha256)
            #expect(index.exportedSHA256 == (try FloeDigest.sha256Hex(ofFileAt: wordURL)))
            #expect(index.segments.contains { $0.text == "Confirmed launch date is Friday" })
            #expect(index.notes.contains { $0.text == "Check Q3 budget sheet" })

            let reopenedService = MeetingService(database: try MeetingDatabase(path: session.root.appendingPathComponent("meeting.sqlite").path))
            #expect(try await reopenedService.transcript(meeting: MeetingID(created.id)).first?.text == "Confirmed launch date is Friday")
            #expect(try await reopenedService.notes(meeting: MeetingID(created.id)).count == 2)
            let reopenedNotes = try NotesStore(root: temporary.appendingPathComponent("Notes"))
            #expect(NoteTextContent.reading(try await reopenedNotes.document(boundNote.id)).text.contains(assistantText))
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }
}
#endif
