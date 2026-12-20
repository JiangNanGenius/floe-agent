// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import AVFoundation
import Foundation
import Observation
import FloeCore
import FloeMeetings
import FloeMeetingsAV
import FloeNotes
import FloeTools

@MainActor @Observable final class MeetingProjectSession {
    private static var sessions: [UUID: MeetingProjectSession] = [:]
    private static var opening: [UUID: (directory: URL, task: Task<MeetingProjectSession, Error>)] = [:]
    let id: UUID
    let root: URL
    let service: MeetingService
    private let backend = MeetingSharedPCMBackend()
    private let audio: NativeCreativeAudioSession
    let environment: AppEnvironment
    let notebook = NotesSession()
    var notebookOpenTask: Task<Void, Never>?
    var didLoadIntelligence = false
    var intelligence = MeetingIntelligenceState()
    var isAnalyzing = false
    var intelligenceTask: Task<Void, Never>?
    var summaryTimer: Task<Void, Never>?
    var lastSummaryTranscriptCount = 0
    var liveTranscription: MeetingLiveTranscription?
    var rollingSummaryTask: Task<Void, Never>?
    /// W7 continuous live recognition for the CURRENT recording. Created per
    /// recording start from the user's selected service; nil keeps the
    /// file-chunk queue as the only path.
    var continuousASR: MeetingContinuousASR?
    var speakerRecognition: MeetingSpeakerRecognition?
    var isStoppingForFileAction = false
    private var captureIntent = UUID()
    /// Session whose capture events may change the live/file queue state.
    /// A late stopped/cancelled callback from a previous recording must not
    /// clear the current recording's live state.
    var captureEventSession: CaptureSessionID?
    var drainingCaptureSession: CaptureSessionID?
    var isUpdatingMinutes = false
    var minutesRefreshPending = false
    var rollingSummaryGeneration = UUID()
    private var captureSettlement: Task<Void, Never>?
    private var audioHeld = false
    private var playbackHeld = false
    private(set) var meeting: MeetingSnapshot
    private(set) var recordings: [CaptureSessionSnapshot] = []
    private(set) var recordingTakes: [MeetingRecordingSnapshot] = []
    private(set) var transcript: [TranscriptSegment] = []
    private(set) var sourceReferences: [TranscriptSegmentID: TranscriptSegment] = [:]
    private(set) var transcriptPartials: [PartialTranscript] = []
    var translationWork: [UUID: MeetingTranslationBinding] = [:]
    var translationFailures: [UUID: MeetingTranslationBinding] = [:]
    private(set) var notes: [NoteEntry] = []
    private(set) var todos: [TodoItem] = []
    private(set) var decisions: [MeetingDecision] = []
    private(set) var speakers: [Speaker] = []
    private(set) var summaries: [SummaryRecord] = []
    private(set) var markers: [TimeMarker] = []
    private(set) var isRecording = false
    var isPaused = false
    private(set) var isProcessing = false
    private(set) var changingCapture = false
    private(set) var progress = 0.0
    private(set) var savedToNotes = false
    private var processing: Task<Void, Never>?
    private var generation = UUID()
    private var analysisSessions: [UUID: UUID] = [:]
    var diagnostic: String?
    var export: URL?
    var exportSourceIndex: URL?
    var exportVerification: MeetingExportVerification?
    /// Drives the meeting share UI so an export of an earlier state is never
    /// offered as the current export after later edits, cancellation or failure.
    var exportPresentation: MeetingExportPresentation = .idle
    var exportMeetingDigest = ""
    var lastExportReceipt: MeetingExportReceipt?
    var exportAttemptID: UUID?
    var isExportingDocument = false
    var documentExportTask: Task<URL, Error>?
    var documentExportCancellation: CancellationToken?
    #if DEBUG
    /// Deterministic test seam invoked after an export snapshot is captured
    /// and before staged writing starts, so tests can interleave real edits.
    var onDidSnapshotExportForTesting: (@MainActor (MeetingDocumentFormat) async throws -> Void)?
    #endif
    var followups: MeetingFollowupCenter?
    var player: AVPlayer?
    var playingSession: CaptureSessionID?
    private(set) var playingRecordingID: UUID?
    private(set) var preparingRecordingID: UUID?
    private(set) var playbackErrors: [UUID: String] = [:]
    private(set) var measuredRecordingDurations: [UUID: Double] = [:]
    /// Live transcript audio-navigation state, observed from the session's own
    /// `AVPlayer`. Never starts a second player or guesses word timings.
    private(set) var playbackTime: Double = 0
    private(set) var isPlaybackPlaying = false
    var activeTranscriptSegmentID: TranscriptSegmentID?
    @ObservationIgnored private var playbackTimeline: MeetingPlaybackTimeline?
    @ObservationIgnored private var playbackPreparation: Task<Void, Never>?
    @ObservationIgnored private var playbackTimeObserver: Any?
    @ObservationIgnored private var playbackEndObserver: NSObjectProtocol?
    @ObservationIgnored private var playbackRateObservation: NSKeyValueObservation?
    private var playbackIntent = UUID()
    private var pausedRecordingID: UUID? {
        let paused = recordingTakes.filter { $0.state == .paused }
        return paused.count == 1 ? paused.first?.id : nil
    }
    var recordingMaterials: [MeetingRecordingMaterial] {
        MeetingRecordingMaterial.project(takes: recordingTakes, visibleSources: visibleRecordings)
    }
    var currentRecordingMaterial: MeetingRecordingMaterial? {
        if let active = captureEventSession,
           let material = recordingMaterials.first(where: { $0.parts.contains(where: { $0.id == active }) }) { return material }
        if let paused = pausedRecordingID, let material = recordingMaterials.first(where: { $0.id == paused }) { return material }
        if let material = recordingMaterials.first(where: { $0.state == .recording && $0.isLive }) { return material }
        return recordingMaterials.first(where: \.isLive)
    }
    /// Internal live-recognition diagnostics (domain/reconnect/drop counts),
    /// surfaced only for explicit diagnostics; ordinary UI copy stays clean.
    var liveRecognitionDiagnostics = ""

    private init(id: UUID, root: URL, service: MeetingService, meeting: MeetingSnapshot, environment: AppEnvironment) {
        self.id = id; self.root = root; self.service = service; self.meeting = meeting
        self.environment = environment; audio = NativeCreativeAudioSession(environment: environment)
        do { followups = try MeetingFollowupCenter(root: root) }
        catch { diagnostic = error.localizedDescription }
        if let data = try? Data(contentsOf: root.appendingPathComponent("analysis-sessions.json")), data.count <= 1_024 * 1_024,
           let map = try? JSONDecoder().decode([UUID: UUID].self, from: data) { analysisSessions = map }
    }
    static func open(id: UUID, directory: URL, environment: AppEnvironment,
                     createNotebookIfMissing: Bool = true) async throws -> MeetingProjectSession {
        try Task.checkCancellation()
        let resolved = directory.standardizedFileURL.resolvingSymlinksInPath()
        if let owned = sessions[id]?.root ?? opening[id]?.directory, owned != resolved {
            throw PersonalContentError.changedDocument
        }
        let folder = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        let database = try directory.appendingPathComponent("meeting.sqlite").resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard folder.isDirectory == true, folder.isSymbolicLink != true,
              database.isRegularFile == true, database.isSymbolicLink != true else {
            throw PersonalContentError.invalidProject
        }
        let directory = resolved
        // Only one service may recover interrupted recordings. A concurrent
        // assistant read must never recover an active UI capture as abandoned.
        let value: MeetingProjectSession
        if let existing = sessions[id] {
            value = existing
        } else if let pending = opening[id] {
            guard pending.directory == directory else { throw PersonalContentError.changedDocument }
            value = try await pending.task.value
        } else {
            let task = Task { @MainActor in
                try await loadOriginal(id: id, directory: directory, environment: environment)
            }
            opening[id] = (directory, task)
            defer { opening[id] = nil }
            value = try await task.value
        }
        try Task.checkCancellation()
        guard sessions[id] === value, !value.isStoppingForFileAction, value.root == directory,
              value.meeting.id.rawValue == id else { throw PersonalContentError.changedDocument }
        // A read-only inspection never creates a notebook. A following UI open
        // still resolves its notebook even if the inspection opened first.
        if createNotebookIfMissing { await value.loadNotebook() }
        try Task.checkCancellation()
        guard sessions[id] === value, !value.isStoppingForFileAction else { throw PersonalContentError.changedDocument }
        return value
    }

    private static func loadOriginal(id: UUID, directory: URL, environment: AppEnvironment) async throws -> MeetingProjectSession {
        let file = directory.appendingPathComponent("meeting.sqlite")
        guard FileManager.default.fileExists(atPath: file.path) else { throw PersonalContentError.invalidProject }
        let service = MeetingService(database: try MeetingDatabase(path: file.path))
        let meeting = try await service.meeting(MeetingID(id))
        // A force-quit or process death leaves the capture row active even
        // though no microphone writer survived. Preserve every original and
        // turn those rows into ordinary stopped recordings so replay, full-file
        // transcription and chunk retry remain reachable.
        var recoveryFailure: String?
        var recoveredOriginals: [CaptureSessionID] = []
        do {
            let stale = try await service.sessions(meeting: MeetingID(id))
            for snapshot in stale where snapshot.kind == .liveRecording
                && [.pending, .capturing, .stopping].contains(snapshot.state) {
                let configuration = CaptureConfiguration(
                    directory: snapshot.directory ?? directory.appendingPathComponent("Recordings"))
                let original = snapshot.sourceFile.map { URL(fileURLWithPath: $0) }
                    ?? (try? MeetingPCMChunkRecorder.originalURL(
                        configuration: configuration, session: snapshot.id))
                let resolved = original?.standardizedFileURL.resolvingSymlinksInPath()
                let available: Bool
                if let resolved, resolved.path.hasPrefix(directory.path + "/") {
                    let values = try? resolved.resourceValues(
                        forKeys: [.isRegularFileKey, .fileSizeKey])
                    available = values?.isRegularFile == true
                        && (values?.fileSize ?? 0) > 0
                } else {
                    available = false
                }
                let recovered = try await service.recoverInterruptedLiveCapture(
                    snapshot.id, meeting: MeetingID(id), originalAvailable: available)
                if recovered, available { recoveredOriginals.append(snapshot.id) }
            }
        } catch { recoveryFailure = error.localizedDescription }
        let value = MeetingProjectSession(id: id, root: directory, service: service, meeting: meeting, environment: environment)
        if let recoveryFailure { value.diagnostic = recoveryFailure }
        value.liveTranscription = try MeetingLiveTranscription(meetingID: MeetingID(id), root: directory,
            service: service, audio: environment.assistantAudioService, onChange: { [weak value] in
                await value?.liveTranscriptDidChange()
            })
        value.liveTranscription?.liveGate = { [weak value] in
            guard let asr = value?.continuousASR, asr.isLiveActive,
                  let session = asr.liveCaptureSession else {
                return MeetingLiveCoverageGate(session: nil, active: false, coverage: [])
            }
            return MeetingLiveCoverageGate(
                session: session, active: true, coverage: asr.coveredSnapshot())
        }
        do {
            value.speakerRecognition = try MeetingSpeakerRecognition(meeting: MeetingID(id), root: directory, service: service,
                onChange: { [weak value] in await value?.liveTranscriptDidChange() })
        } catch { value.diagnostic = error.localizedDescription }
        await service.setCaptureEventHandler { [weak value] event in
            Task { @MainActor in await value?.receiveCaptureEvent(event) }
        }
        await value.refresh()
        for original in recoveredOriginals { await value.refreshCapturedDuration(original) }
        await value.speakerRecognition?.resumeSavedWork()
        sessions[id] = value
        return value
    }
    static func prepareForDeletion(id: UUID) async throws {
        guard opening[id] == nil else { throw PersonalFileActionError.busy }
        guard let value = sessions[id] else { return }
        guard value.notebookOpenTask == nil, !value.isStoppingForFileAction else { throw PersonalFileActionError.busy }
        value.isStoppingForFileAction = true
        guard await value.stopOwnedProcessing() else {
            value.isStoppingForFileAction = false
            throw PersonalFileActionError.busy
        }
        sessions.removeValue(forKey: id)
    }
    func refresh() async {
        do { try await refreshSavedState(forStudio: false) }
        catch { diagnostic = error.localizedDescription }
    }

    // A failed read cannot be used as an assistant revision or export source.
    func refreshSavedState(forStudio: Bool) async throws {
        if forStudio { try loadSavedIntelligence() }
        meeting = try await service.meeting(MeetingID(id))
        recordings = try await service.sessions(meeting: MeetingID(id))
        recordingTakes = try await service.recordingTakes(meeting: MeetingID(id))
        transcript = try await service.transcript(meeting: MeetingID(id))
        if !forStudio, !isStoppingForFileAction, try await speakerRecognition?.applyStored(rows: transcript.map { (originalCaptureSession(for: $0.sessionID), $0) }) == true {
            transcript = try await service.transcript(meeting: MeetingID(id))
        }
        transcriptPartials = await service.currentPartials(meeting: MeetingID(id))
        notes = try await service.notes(meeting: MeetingID(id))
        todos = try await service.todos(meeting: MeetingID(id))
        decisions = try await service.decisions(meeting: MeetingID(id))
        speakers = try await service.speakers(meeting: MeetingID(id))
        summaries = try await service.summaries(meeting: MeetingID(id))
        markers = try await service.markers(meeting: MeetingID(id))
        try await refreshSourceReferences()
        isRecording = await service.activeCaptureSession != nil
        isPaused = !isRecording && pausedRecordingID != nil
        if !isRecording { releaseAudio() }
        if let failure = await service.capturePersistenceFailure { diagnostic = failure.localizedDescription }
        exportMeetingDigest = computeExportMeetingDigest()
        refreshExportPresentation()
    }
    private func refreshSourceReferences() async throws {
        var sources = notes.map(\.source)
        sources.append(contentsOf: todos.map(\.source))
        sources.append(contentsOf: decisions.map(\.source))
        sources.append(contentsOf: markers.map(\.source))
        var ids = Set<TranscriptSegmentID>()
        for source in sources {
            if case .segment(let id) = source { ids.insert(id) }
        }
        if let summarySources = intelligence.summarySourceIDs {
            for values in summarySources.values {
                for value in values { ids.insert(TranscriptSegmentID(value)) }
            }
        }
        for answer in intelligence.answers {
            for value in answer.sourceIDs { ids.insert(TranscriptSegmentID(value)) }
        }
        ids.subtract(transcript.map(\.id))
        let retained = try await service.sourceSegments(meeting: MeetingID(id), ids: ids)
        sourceReferences = Dictionary(uniqueKeysWithValues: retained.map { ($0.id, $0) })
    }
    func sourceSegment(_ id: TranscriptSegmentID) -> TranscriptSegment? {
        transcript.first(where: { $0.id == id }) ?? sourceReferences[id]
    }
    func startRecording(continuing recordingID: UUID? = nil) async {
        guard !isStoppingForFileAction, !changingCapture, !isRecording else { return }
        // Any stopped/cancelled callback still queued for the previous
        // capture is stale once a new recording begins. The new .started
        // event installs its own session identity.
        captureEventSession = nil
        captureSettlement?.cancel(); captureSettlement = nil
        let continuation = recordingID ?? (isPaused ? pausedRecordingID : nil)
        let intent = UUID(); captureIntent = intent
        changingCapture = true; diagnostic = nil
        defer { changingCapture = false }
        do {
            stopPlayback()
            guard await AVAudioApplication.requestRecordPermission() else {
                throw MeetingError.captureBackendFailed(IDELanguageRunText.t("请在系统设置中允许 Floe 使用麦克风，再开始录音。", "Allow Floe to use the microphone in system settings, then start recording."))
            }
            guard !isStoppingForFileAction, captureIntent == intent else { throw CancellationError() }
            try Task.checkCancellation()
            try audio.acquireRecording(); audioHeld = true
            configureLiveTranscription()
            await prepareContinuousASR()
            #if canImport(WhisperKit)
            if continuousASR == nil {
                // The file fallback needs the shared local model. Warm the
                // same residency the first chunk will use; this is best
                // effort and never blocks recording or changes the route.
                Task { _ = await SpeechRecognitionRuntime.live.warmUp() }
            }
            #endif
            await speakerRecognition?.prepare()
            guard !isStoppingForFileAction, captureIntent == intent else { throw CancellationError() }
            try Task.checkCancellation()
            let directory = root.appendingPathComponent("Recordings")
            if let asr = continuousASR {
                await backend.setASRFeed { [weak asr] frame in asr?.offer(frame) }
            } else {
                await backend.setASRFeed(nil)
            }
            guard !isStoppingForFileAction, captureIntent == intent else { throw CancellationError() }
            liveTranscription?.liveCaptureFinished = false
            liveTranscription?.reevaluate()
            _ = try await service.startCapture(meeting: MeetingID(id), backend: backend,
                configuration: .init(directory: directory), continuingRecording: continuation)
            if isStoppingForFileAction || captureIntent != intent || Task.isCancelled {
                _ = try? await service.stopCapture()
                await refresh()
                throw CancellationError()
            }
            isPaused = false
            await refresh()
            synchronizeSummaryTimer()
        } catch is CancellationError { releaseAudio() }
        catch { releaseAudio(); diagnostic = error.localizedDescription }
    }

    /// Resolve the selected transcription service to a continuous live route.
    /// A nil route (local engine, no live support, no credential)
    /// keeps the existing file-chunk queue untouched; the user's selection is
    /// never switched or upgraded silently.
    private func prepareContinuousASR() async {
        continuousASR = nil
        guard intelligence.liveTranscription != false,
              let selected = intelligence.transcriptionServiceID, !selected.isEmpty else { return }
        let meetingID = MeetingID(id)
        let audio = environment.assistantAudioService
        guard let route = await audio.liveTranscriptionRoute(
            serviceID: selected) else { return }
        continuousASR = MeetingContinuousASR(
            meetingID: meetingID, service: service, route: route,
            onChange: { [weak self] in
                await self?.liveTranscriptDidChange()
            },
            onDiagnostic: { [weak self] message in
                guard let self else { return }
                self.diagnostic = message
            })
    }
    @discardableResult func stopRecording(pausing: Bool = false) async -> Bool {
        guard !changingCapture else { return false }
        changingCapture = true
        defer { changingCapture = false }
        var succeeded = false
        var finalizedSession: CaptureSessionID?
        do {
            let outcome: CaptureSessionOutcome
            if pausing { outcome = try await service.pauseCapture() }
            else { outcome = try await service.stopCapture() }
            succeeded = outcome.state == .stopped && outcome.stopReason != .timeout
            if succeeded { finalizedSession = outcome.session }
            if !succeeded { diagnostic = IDELanguageRunText.t("录音结束未完成，请稍后重试。原文件已保留。", "Recording did not finish cleanly. Try again shortly. The original is preserved.") }
        }
        catch { diagnostic = error.localizedDescription }
        await refresh()
        if let finalizedSession { await refreshCapturedDuration(finalizedSession) }
        captureSettlement?.cancel()
        let settlementIntent = captureIntent
        captureSettlement = Task { [weak self] in
            guard let self else { return }
            for _ in 0..<400 {
                if Task.isCancelled || self.captureIntent != settlementIntent { return }
                if await self.service.activeCaptureSession == nil {
                    guard self.captureIntent == settlementIntent else { return }
                    await self.refresh(); return
                }
                try? await Task.sleep(for: .milliseconds(25))
            }
            guard self.captureIntent == settlementIntent else { return }
            self.diagnostic = IDELanguageRunText.t("录音正在结束，原文件已保留。", "Recording is still finishing. Its original file was preserved.")
        }
        isPaused = !isRecording && pausedRecordingID != nil
        synchronizeSummaryTimer()
        if succeeded, !pausing, continuousASR?.isLiveActive != true, liveTranscription?.isWorking != true {
            updateRollingMinutes()
        }
        return succeeded
    }
    /// True navigation uses this completion boundary. A pending permission/
    /// launch is fenced before suspension; a live stop waits for the physical
    /// writer's finalized tail AND the persisted terminal capture row.
    func stopRecordingForDeparture(expectedIntent: UUID? = nil) async -> Bool {
        guard expectedIntent == nil || expectedIntent == captureIntent else { return false }
        captureIntent = UUID()
        for _ in 0..<400 where changingCapture {
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
        }
        guard !changingCapture else {
            diagnostic = IDELanguageRunText.t("录音仍在准备，请稍后重试离开。", "Recording is still preparing. Try leaving again shortly.")
            return false
        }
        if await service.activeCaptureSession != nil {
            guard await stopRecording() else { return false }
        }
        for _ in 0..<400 {
            if await service.activeCaptureSession == nil {
                await refresh()
                if let failure = await service.capturePersistenceFailure { diagnostic = failure.localizedDescription; return false }
                return true
            }
            do { try await Task.sleep(for: .milliseconds(25)) } catch { return false }
        }
        diagnostic = IDELanguageRunText.t("录音尚未结束，请稍后重试。原文件已保留。", "Recording has not finished yet. Try again shortly. The original is preserved.")
        return false
    }
    var hasRecordingToLeave: Bool { isRecording || changingCapture }
    var recordingDepartureIdentity: UUID { captureIntent }

    private func refreshCapturedDuration(_ sessionID: CaptureSessionID) async {
        guard let snapshot = recordings.first(where: { $0.id == sessionID && $0.state == .stopped }),
              snapshot.durationSeconds == nil else { return }
        do {
            let file = try mediaFile(for: snapshot)
            let range = try await AudioFileProbe.durationRange(file)
            guard recordings.contains(where: { $0.id == sessionID && $0.state == .stopped }) else { return }
            try await service.recordCapturedDuration(range.end - range.start, session: sessionID, meeting: MeetingID(id))
            await refresh()
        } catch {
            // A duration-probe error never changes a successful recording
            // into a failed capture or removes its original/part access.
            diagnostic = error.localizedDescription
        }
    }
    func pauseRecording() async {
        guard isRecording else { return }
        _ = await stopRecording(pausing: true)
    }
    func finishPausedRecording() async {
        guard !changingCapture, !isRecording, let recordingID = pausedRecordingID else { return }
        changingCapture = true
        defer { changingCapture = false }
        do {
            try await service.finishPausedRecording(recordingID, meeting: MeetingID(id))
            await refresh()
        } catch { diagnostic = error.localizedDescription }
    }
    private func releaseAudio() {
        guard audioHeld else { return }
        audioHeld = false; audio.releasePlayback()
    }
    func importFile(_ source: URL) async {
        do {
            let directory = root.appendingPathComponent("Media")
            let imported = try await Task.detached(priority: .userInitiated) {
                let access = source.startAccessingSecurityScopedResource()
                defer { if access { source.stopAccessingSecurityScopedResource() } }
                try Task.checkCancellation()
                let size = try source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? Int.max
                guard size <= 2_147_483_648 else { throw PersonalContentError.invalidProject }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let name = UUID().uuidString + "." + source.pathExtension.lowercased()
                let target = directory.appendingPathComponent(name)
                try FileManager.default.copyItem(at: source, to: target)
                var keep = false
                defer { if !keep { try? FileManager.default.removeItem(at: target) } }
                let info = try await AudioFileProbe.probe(target)
                try Task.checkCancellation()
                guard info.hasAudioTrack else { throw PersonalContentError.invalidProject }
                keep = true
                return target
            }.value
            try Task.checkCancellation()
            var committed = false
            defer { if !committed { try? FileManager.default.removeItem(at: imported) } }
            _ = try await service.importFile(meeting: MeetingID(id), file: imported,
                kind: ["mp4", "mov", "m4v"].contains(imported.pathExtension) ? .importedVideo : .importedAudio,
                displayName: source.lastPathComponent,
                duration: AudioFileProbe.durationRange)
            committed = true
            await refresh()
        } catch is CancellationError {} catch { diagnostic = error.localizedDescription }
    }
    func mediaFile(for session: CaptureSessionSnapshot) throws -> URL {
        let file: URL
        if let source = session.sourceFile { file = URL(fileURLWithPath: source) }
        else {
            let configuration = CaptureConfiguration(directory: root.appendingPathComponent("Recordings"))
            let pcm = try MeetingPCMChunkRecorder.originalURL(configuration: configuration, session: session.id)
            file = FileManager.default.fileExists(atPath: pcm.path) ? pcm
                : try AVAudioRecorderCaptureBackend.makeFileURL(configuration: configuration, session: session.id)
        }
        let resolved = file.standardizedFileURL.resolvingSymlinksInPath()
        guard resolved.path.hasPrefix(root.resolvingSymlinksInPath().path + "/"),
              FileManager.default.fileExists(atPath: resolved.path) else { throw PersonalContentError.missingDocument }
        return resolved
    }
    /// Polls RAM-only engine partials while the transcript UI is mounted.
    /// Cancelling this observer never stops capture, transcription or analysis.
    func observeTranscriptPartials() async {
        while !Task.isCancelled {
            let current = await service.currentPartials(meeting: MeetingID(id))
            guard !Task.isCancelled else { return }
            if transcriptPartials != current { transcriptPartials = current }
            await speakerRecognition?.refreshModelStatus()
            do { try await Task.sleep(for: .milliseconds(300)) }
            catch { return }
        }
    }

    func play(_ session: CaptureSessionSnapshot, at time: Double = 0, until end: Double? = nil) {
        guard session.meetingID.rawValue == id else { return }
        if let material = recordingMaterials.first(where: { $0.parts.contains(where: { $0.id == session.id }) }) {
            play(material, from: session.id, at: time, until: end)
        }
    }
    func play(_ material: MeetingRecordingMaterial, from source: CaptureSessionID? = nil,
              at time: Double = 0, until end: Double? = nil) {
        guard !isRecording, !changingCapture, !isStoppingForFileAction, material.canPlay,
              recordingMaterials.contains(material), material.parts.allSatisfy({ $0.meetingID.rawValue == id }),
              time.isFinite else { return }
        stopPlayback()
        let intent = UUID(); playbackIntent = intent
        preparingRecordingID = material.id; playbackErrors[material.id] = nil
        playbackPreparation = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.playbackIntent == intent { self.preparingRecordingID = nil; self.playbackPreparation = nil }
            }
            do {
                let sources = try material.parts.map {
                    MeetingRecordingPlayback.Source(session: $0.id, file: try self.mediaFile(for: $0))
                }
                let prepared = try await MeetingRecordingPlayback.prepare(sources: sources, root: self.root)
                try Task.checkCancellation()
                guard self.playbackIntent == intent, !self.isRecording, !self.changingCapture,
                      !self.isStoppingForFileAction, self.recordingMaterials.contains(material) else { return }
                let first = source ?? material.parts[0].id
                guard let start = prepared.timeline.time(session: first, localTime: time) else {
                    throw PersonalContentError.changedDocument
                }
                if let end, end.isFinite, end > time,
                   let limit = prepared.timeline.time(session: first, localTime: end), limit > start {
                    prepared.item.forwardPlaybackEndTime = CMTime(seconds: limit, preferredTimescale: 600)
                }
                let player = AVPlayer(playerItem: prepared.item)
                let didSeek = await player.seek(to: CMTime(seconds: start, preferredTimescale: 600),
                                                toleranceBefore: .zero, toleranceAfter: .zero)
                try Task.checkCancellation()
                guard self.playbackIntent == intent, !self.isRecording, !self.changingCapture,
                      !self.isStoppingForFileAction, self.recordingMaterials.contains(material) else { return }
                guard didSeek else { throw PersonalContentError.changedDocument }
                if !self.playbackHeld { try self.audio.acquirePlayback(); self.playbackHeld = true }
                self.playbackTimeline = prepared.timeline
                self.measuredRecordingDurations[material.id] = prepared.timeline.duration
                self.player = player; self.playingSession = first; self.playingRecordingID = material.id
                self.installPlaybackObservers(on: player)
                self.updateActiveTranscriptStop()
                player.play()
            } catch is CancellationError { }
            catch {
                guard self.playbackIntent == intent else { return }
                self.playbackErrors[material.id] = IDELanguageRunText.t(
                    "暂时无法播放整段录音。请重试，或展开查看原始片段。", "The full recording cannot be played right now. Retry or open its original parts.")
                self.diagnostic = error.localizedDescription
            }
        }
    }
    /// Explicit fallback plays ONE original with an honest single-part title.
    func playOriginalPart(_ source: CaptureSessionSnapshot) {
        guard visibleRecordings.contains(source), source.state == .stopped else { return }
        // A fallback is authorized by this exact persisted source, while the
        // normal grouped path continues to reject incomplete full recordings.
        playOriginalMaterial(source: source)
    }
    private func playOriginalMaterial(source: CaptureSessionSnapshot) {
        guard !isRecording, !changingCapture, !isStoppingForFileAction,
              source.meetingID.rawValue == id, visibleRecordings.contains(source) else { return }
        stopPlayback()
        do {
            let file = try mediaFile(for: source)
            if !playbackHeld { try audio.acquirePlayback(); playbackHeld = true }
            let player = AVPlayer(url: file)
            self.player = player; playingSession = source.id; playingRecordingID = nil
            installPlaybackObservers(on: player)
            updateActiveTranscriptStop()
            player.play()
        } catch { diagnostic = error.localizedDescription }
    }
    func stopPlayback() {
        playbackIntent = UUID(); playbackPreparation?.cancel(); playbackPreparation = nil
        preparingRecordingID = nil; playbackTimeline = nil
        removePlaybackObservers()
        player?.pause(); player = nil; playingSession = nil; playingRecordingID = nil
        playbackTime = 0; isPlaybackPlaying = false; activeTranscriptSegmentID = nil
        if playbackHeld { playbackHeld = false; audio.releasePlayback() }
    }

    // MARK: - Transcript audio navigation

    /// Ordered playable stops on the original recordings, with analysis chunk
    /// sessions mapped back to their original take.
    var playbackStops: [MeetingPlaybackStop] {
        let materials = recordingMaterials
        // recordingMaterials lists newest first; transcript navigation follows
        // the meeting's chronological recording order.
        let order = materials.reversed().flatMap { $0.parts.map(\.id) }
        let playable = Set(materials.filter(\.canPlay).flatMap(\.parts).map(\.id))
        return MeetingAudioNavigation.stops(
            segments: transcript,
            originalSession: { self.originalCaptureSession(for: $0) },
            sessionOrder: order,
            isPlayableSession: { playable.contains($0) })
    }

    var activePlaybackStop: MeetingPlaybackStop? {
        guard let activeTranscriptSegmentID else { return nil }
        return playbackStops.first { $0.segmentID == activeTranscriptSegmentID }
    }

    func canStepTranscript(_ direction: MeetingAudioNavigationDirection) -> Bool {
        MeetingAudioNavigation.canStep(in: playbackStops, from: activeTranscriptSegmentID, direction: direction)
    }

    /// Playhead mapped into `stop`'s original recording coordinates, even when
    /// a multi-part composition is playing.
    func playbackPosition(in stop: MeetingPlaybackStop) -> Double {
        guard let timeline = playbackTimeline, let session = playingSession,
              session != stop.originalSessionID,
              let globalStart = timeline.time(session: stop.originalSessionID, localTime: stop.start) else {
            return min(stop.end, max(stop.start, playbackTime))
        }
        return min(stop.end, max(stop.start, stop.start + (playbackTime - globalStart)))
    }

    /// Plays exactly one verified segment and pauses at its end.
    func playStop(_ stop: MeetingPlaybackStop) {
        guard let recording = recordings.first(where: { $0.id == stop.originalSessionID }) else { return }
        activeTranscriptSegmentID = stop.segmentID
        playbackTime = stop.start
        play(recording, at: stop.start, until: stop.end)
    }

    func playSegment(_ segment: TranscriptSegment) {
        guard let stop = playbackStops.first(where: { $0.segmentID == segment.id }) else {
            play(segment); return
        }
        playStop(stop)
    }

    func togglePlayStop(_ stop: MeetingPlaybackStop) {
        if activeTranscriptSegmentID == stop.segmentID, let player {
            if isPlaybackPlaying { player.pause() } else { player.play() }
            return
        }
        playStop(stop)
    }

    /// Steps to the previous/next verified segment and plays it to its end.
    @discardableResult
    func stepTranscript(_ direction: MeetingAudioNavigationDirection, from segmentID: TranscriptSegmentID? = nil) -> MeetingPlaybackStop? {
        let origin = segmentID ?? activeTranscriptSegmentID
        guard let next = MeetingAudioNavigation.adjacentStop(in: playbackStops, from: origin, direction: direction) else { return nil }
        playStop(next)
        return next
    }

    /// Starts transcript playback from the first verified segment (or resumes
    /// the paused segment if one is already selected).
    func playTranscriptFromStart() {
        if let active = activePlaybackStop, player != nil {
            togglePlayStop(active)
        } else if let first = playbackStops.first {
            playStop(first)
        }
    }

    func togglePlayback() {
        guard let player else { return }
        if isPlaybackPlaying { player.pause() } else { player.play() }
    }

    private func installPlaybackObservers(on player: AVPlayer) {
        removePlaybackObservers()
        playbackTime = max(0, player.currentTime().seconds)
        isPlaybackPlaying = player.timeControlStatus != .paused
        playbackTimeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.15, preferredTimescale: 600), queue: .main
        ) { [weak self, weak player] time in
            Task { @MainActor in
                guard let self, let player, self.player === player else { return }
                let seconds = time.seconds
                if seconds.isFinite, seconds >= 0 { self.playbackTime = seconds }
                self.updateActiveTranscriptStop()
            }
        }
        playbackRateObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self, weak player] observed, _ in
            Task { @MainActor in
                guard let self, let player, self.player === player else { return }
                self.isPlaybackPlaying = observed.timeControlStatus != .paused
            }
        }
        if let item = player.currentItem {
            playbackEndObserver = NotificationCenter.default.addObserver(
                forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
            ) { [weak self, weak player] _ in
                Task { @MainActor in
                    guard let self, let player, self.player === player else { return }
                    self.isPlaybackPlaying = false
                    self.updateActiveTranscriptStop()
                }
            }
        }
    }

    private func removePlaybackObservers() {
        if let playbackTimeObserver, let player { player.removeTimeObserver(playbackTimeObserver) }
        playbackTimeObserver = nil
        if let playbackEndObserver { NotificationCenter.default.removeObserver(playbackEndObserver) }
        playbackEndObserver = nil
        playbackRateObservation?.invalidate(); playbackRateObservation = nil
    }

    private func updateActiveTranscriptStop() {
        guard let session = playingSession else { activeTranscriptSegmentID = nil; return }
        let original = originalCaptureSession(for: session)
        let localTime: Double
        if let timeline = playbackTimeline {
            localTime = timeline.capture(at: playbackTime)?.time ?? playbackTime
        } else {
            localTime = playbackTime
        }
        let stops = playbackStops
        if let exact = MeetingAudioNavigation.activeStop(in: stops, session: original, at: localTime) {
            activeTranscriptSegmentID = exact.segmentID
        } else if let timeline = playbackTimeline {
            // Timeline positions in multi-part recordings map to each part's
            // own original capture session so the highlight follows the part.
            let match = stops.first { stop in
                guard let partTime = timeline.time(session: stop.originalSessionID, localTime: stop.start) else { return false }
                return playbackTime >= partTime && playbackTime < partTime + stop.range.duration
            }
            activeTranscriptSegmentID = match?.segmentID
        } else {
            activeTranscriptSegmentID = nil
        }
    }
    func stopPlaybackAndWait() async {
        let preparation = playbackPreparation
        stopPlayback()
        await preparation?.value
    }
    func isAnalysisCapture(_ candidate: CaptureSessionSnapshot) -> Bool {
        if let origin = candidate.originSessionID,
           recordings.contains(where: { $0.id == origin && $0.meetingID == candidate.meetingID }) { return true }
        if liveTranscription?.chunks.contains(where: { $0.analysisSessionID == candidate.id }) == true { return true }
        return analysisSessions.contains { original, analysis in
            analysis == candidate.id.rawValue && recordings.contains(where: { $0.id.rawValue == original })
        }
    }
    func originalCaptureSession(for session: CaptureSessionID) -> CaptureSessionID {
        if let origin = recordings.first(where: { $0.id == session })?.originSessionID,
           recordings.contains(where: { $0.id == origin && $0.meetingID.rawValue == id }) { return origin }
        if let original = liveTranscription?.originalSession(for: session), original != session { return original }
        if let original = analysisSessions.first(where: { $0.value == session.rawValue })?.key { return CaptureSessionID(original) }
        return session
    }
    func play(_ segment: TranscriptSegment) {
        let source = originalCaptureSession(for: segment.sessionID)
        guard let session = recordings.first(where: { $0.id == source }) else { return }
        activeTranscriptSegmentID = segment.id
        play(session, at: segment.range.start, until: segment.range.end)
    }
    func play(_ source: SourceReference) {
        if case .segment(let id) = source {
            guard let segment = sourceSegment(id) else { return }
            activeTranscriptSegmentID = id
            play(.recording(session: segment.sessionID, range: segment.range))
            return
        }
        if case .recording(let id, let range) = source,
           let recording = recordings.first(where: { $0.id == originalCaptureSession(for: id) }) {
            play(recording, at: range.start)
        }
    }
    func transcribe(_ source: CaptureSessionSnapshot) {
        guard !isStoppingForFileAction, !isProcessing, source.state == .stopped else { return }
        isProcessing = true; progress = 0; diagnostic = nil
        generation = UUID(); let token = generation
        processing = Task { [self] in
            defer { if generation == token { isProcessing = false; processing = nil } }
            do {
                let file = try mediaFile(for: source)
                await speakerRecognition?.prepare()
                do { try await speakerRecognition?.enqueueOriginal(source.id, file: file) }
                catch { speakerRecognition?.reportPreparationFailure() }
                try Task.checkCancellation()
                guard generation == token else { throw CancellationError() }
                let target: CaptureSessionID
                if source.kind != .liveRecording { target = source.id }
                else if let mapped = analysisSessions[source.id.rawValue],
                        recordings.contains(where: { $0.id.rawValue == mapped && $0.sourceFile == file.path }) {
                    target = CaptureSessionID(mapped)
                } else {
                    // A finalized original becomes an explicit file-analysis
                    // source, explicitly linked to its original so the whole
                    // lineage shares one duplicate-detection scope. Live
                    // ingestion fences remain unchanged.
                    target = try await service.importFile(meeting: MeetingID(id), file: file,
                        kind: .importedAudio, origin: source.id, duration: AudioFileProbe.durationRange)
                    analysisSessions[source.id.rawValue] = target.rawValue
                    try JSONEncoder().encode(analysisSessions).write(to: root.appendingPathComponent("analysis-sessions.json"), options: .atomic)
                }
                // A retry of the same source is a new provider request. Its
                // numeric speaker labels cannot reuse the earlier request's identities.
                let recognitionRequestID = UUID().uuidString
                let result = try await environment.assistantAudioService.transcribe(
                    fileURL: file, language: .automatic,
                    serviceID: intelligence.transcriptionServiceID ?? AssistantAudioService.ID.transcriptionEnhanced,
                    requiresTiming: true, enableSpeakerAttribution: true,
                    allowLocalFallback: false, progress: { [weak self] fraction in
                    Task { @MainActor in
                        guard let self, self.generation == token else { return }
                        self.progress = min(1, max(0, fraction))
                    }
                })
                // A text-only provider result is real text without segment
                // timing. Anchor it to the measured original interval; never
                // discard it merely because no word timestamps exist. A
                // provider can also place a plausible sentence in a silent
                // tail; the client's measured voice profile rejects only
                // those ranges and keeps real short/quiet speech.
                let voice = await MeetingAudioActivity.profile(file: file)
                var inputs: [CanonicalTranscriptInput] = []
                if result.segments.isEmpty {
                    let text = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { throw PersonalContentError.invalidProject }
                    let interval = try await AudioFileProbe.durationRange(file)
                    if let voice, !voice.hasVoice(
                        start: interval.start, end: interval.end, margin: 0.2) {
                        throw AssistantAudioError.noSpeechRecognized
                    }
                    inputs = [.init(startSeconds: interval.start, endSeconds: interval.end,
                                    text: text, speakerID: nil)]
                } else {
                    // The whole-original diarization is the canonical
                    // post-record view. Its labels bind in this recognition
                    // request's own domain (independent from every per-chunk
                    // request domain).
                    for segment in result.segments {
                        try Task.checkCancellation()
                        guard generation == token else { throw CancellationError() }
                        guard segment.start.isFinite, segment.end.isFinite,
                              segment.end > segment.start else { continue }
                        if let voice, !voice.hasVoice(
                            start: segment.start, end: segment.end, margin: 0.25) {
                            continue
                        }
                        let speaker = try await service.resolveEngineSpeaker(
                            meeting: MeetingID(id), scope: segment.recognitionRequestID?.uuidString ?? recognitionRequestID, label: segment.speaker)
                        inputs.append(CanonicalTranscriptInput(
                            startSeconds: segment.start, endSeconds: segment.end,
                            text: segment.text, speakerID: speaker))
                    }
                }
                // Reconcile against every analysis session that belongs to
                // this original recording (per-chunk sessions, any earlier
                // full-file run, and the original itself where continuous
                // live finals live), so the transcript stays single-copy and
                // the user corrections made on any of those rows survive.
                var relatedAnalysis: Set<CaptureSessionID> = [target, source.id]
                if let mapped = analysisSessions[source.id.rawValue] {
                    relatedAnalysis.insert(CaptureSessionID(mapped))
                }
                for chunk in (liveTranscription?.chunks ?? []) where chunk.originalSessionID == source.id {
                    guard let analysis = chunk.analysisSessionID else { continue }
                    relatedAnalysis.insert(analysis)
                }
                try Task.checkCancellation()
                guard generation == token else { throw CancellationError() }
                _ = try await service.reconcileCanonicalTranscription(
                    meeting: MeetingID(id),
                    analysisSessions: relatedAnalysis,
                    target: target,
                    inputs: inputs)
                progress = 1
                await refresh()
            } catch {
                if !Task.isCancelled { diagnostic = error.localizedDescription }
                await refresh()
            }
        }
    }
    /// Freeze only this session's analysis before returning its exact worker
    /// to the native stop path for joining. No detached cancellation claim.
    func cancelAnalysisForOwnedStop() -> Task<Void, Never>? {
        let previous = processing
        generation = UUID(); previous?.cancel(); processing = nil; isProcessing = false
        return previous
    }
    func cancelProcessing() {
        _ = cancelAnalysisForOwnedStop()
        liveTranscription?.cancel()
        if let asr = continuousASR {
            Task { await asr.cancelAndWait() }
        }
    }
    func addNote(_ text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128_000 else { return false }
        do {
            _ = try await service.addNote(meeting: MeetingID(id), body: trimmed, source: await currentSource())
            await refresh()
            savedToNotes = false
            return true
        } catch { diagnostic = error.localizedDescription; return false }
    }
    func updateNote(_ note: NoteEntry, body: String) async -> Bool {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128_000 else { return false }
        do {
            _ = try await service.updateNoteBody(note.id, meeting: MeetingID(id), body: trimmed, expectedRevision: note.revision)
            await refresh()
            savedToNotes = false
            return true
        } catch { diagnostic = error.localizedDescription; return false }
    }
    func addTodo(_ text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128_000 else { return false }
        let source = await currentSource()
        do {
            _ = try await service.addTodo(meeting: MeetingID(id), text: trimmed, source: source, origin: .user)
            await refresh(); savedToNotes = false; return true
        } catch { diagnostic = error.localizedDescription; return false }
    }
    func updateTodo(_ item: TodoItem, text: String) async -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 128_000 else { return false }
        do {
            _ = try await service.updateTodo(item.id, meeting: MeetingID(id), text: trimmed)
            await refresh(); savedToNotes = false; return true
        } catch { diagnostic = error.localizedDescription; return false }
    }
    func setTodoStatus(_ item: TodoItem, status: TodoStatus) async {
        do { _ = try await service.updateTodo(item.id, meeting: MeetingID(id), status: status); await refresh(); savedToNotes = false }
        catch { diagnostic = error.localizedDescription }
    }
    func setDone(_ item: TodoItem, done: Bool) async {
        await setTodoStatus(item, status: done ? .done : .open)
    }
    func addMarker() async {
        do {
            _ = try await service.addMarker(meeting: MeetingID(id), label: nil, source: await currentSource())
            await refresh()
        } catch { diagnostic = error.localizedDescription }
    }
    private func currentSource() async -> SourceReference {
        if let session = await service.activeCaptureSession, let time = await backend.currentTime(), time.isFinite,
           let range = try? MediaTimeRange(start: max(0, time), end: max(0, time) + 0.01) {
            return .recording(session: session, range: range)
        }
        if let session = playingSession, let time = player?.currentTime().seconds, time.isFinite {
            let location = playbackTimeline?.capture(at: time) ?? (session: session, time: max(0, time))
            if let range = try? MediaTimeRange(start: location.time, end: location.time + 0.01) {
                return .recording(session: location.session, range: range)
            }
        }
        return .none
    }
    func correct(_ segment: TranscriptSegment, text: String) async {
        do { _ = try await service.correctSegment(segment.id, meeting: MeetingID(id), newText: text); await refresh() }
        catch { diagnostic = error.localizedDescription }
    }
    func addSpeaker(_ label: String) async {
        do { _ = try await service.addSpeaker(meeting: MeetingID(id), label: label, userNamed: true); await refresh() }
        catch { diagnostic = error.localizedDescription }
    }
    /// User correction: move one segment to another (or no) speaker. Durable;
    /// retranscription never overwrites it because duplicate ranges are
    /// skipped on re-commit.
    func reassignSegment(_ segment: TranscriptSegment, to speaker: Speaker?) async {
        do {
            _ = try await service.reassignSegmentSpeaker(segment.id, meeting: MeetingID(id), speaker: speaker?.id)
            await refresh()
        } catch { diagnostic = error.localizedDescription }
    }

    /// Provider labels and the independent native engine are separate
    /// capabilities. Preparation/failure is reported honestly and never gates
    /// the transcription provider the user selected.
    var speakerAttributionCapability: FloeMeetings.CapabilityState {
        get async {
            // The selected provider's real capability is independent from the
            // optional on-device pack. A failed local preparation must not
            // label a cloud service that does return speaker labels as
            // unavailable or degraded.
            let serviceID = intelligence.transcriptionServiceID ?? AssistantAudioService.ID.transcriptionEnhanced
            let audio = environment.assistantAudioService
            let profile = serviceID == AssistantAudioService.ID.transcriptionCloud
                ? audio.cloudASRSettings.readyProfiles.first : audio.cloudASRSettings.profile(forServiceID: serviceID)
            if let profile, profile.fileCapabilities.supportsSpeakerAttribution
                || profile.liveCapabilities?.supportsSpeakerAttribution == true { return .available }
            if let diagnostic = speakerRecognition?.diagnostic { return .degraded(note: diagnostic) }
            let status = await MeetingSpeakerModelStore.shared.status()
            if status == .ready { return .available }
            switch status {
            case .downloading:
                return .degraded(note: IDELanguageRunText.t("正在准备本地说话人识别，录音与转写继续。", "Preparing local speaker recognition. Recording and transcription continue."))
            case .failed(let reason): return .degraded(note: reason)
            case .unsupported:
                return .unavailable(reason: IDELanguageRunText.t("当前构建未包含本地说话人识别。已配置服务返回的说话人仍会保留。", "Local speaker recognition is not included in this build. Speaker labels returned by your service are retained."))
            default:
                return .degraded(note: IDELanguageRunText.t("本地说话人识别尚未准备，可在会议设置中下载。录音与文字不受影响。", "Local speaker recognition is not ready. Download it in meeting settings. Audio and text are unaffected."))
            }
        }
    }
    func saveAsNote() async {
        do {
            let text = String(decoding: try MeetingExport.documentData(segments: transcript, speakers: speakers,
                title: meeting.title, format: .txt), as: UTF8.self)
                + "\n\n" + notes.map(\.body).joined(separator: "\n\n")
                + "\n\n" + summaries.map(\.text).joined(separator: "\n\n")
                + "\n\n" + todos.map { ($0.status == .done ? "[x] " : "[ ] ") + $0.text }.joined(separator: "\n")
                + "\n\n" + decisions.map(\.text).joined(separator: "\n")
            _ = try await FloeNoteIntentService.create(text: text, title: meeting.title, notebook: nil,
                store: try await NotesRepository.shared.store())
            savedToNotes = true
        } catch { diagnostic = error.localizedDescription }
    }
}
#endif
