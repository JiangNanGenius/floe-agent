// SPDX-License-Identifier: MPL-2.0
// FloeAppTests — Build 435 D05 meeting export & D06 media relink race guards.
//
// D05: Exporting A, editing to B, then cancelling/failing a newer export (or
// editing concurrently while an export is being written) must never leave A
// offered as the current share. Developer "Verified N items" copy is gone;
// earlier files stay preserved on disk under an explicit historical state.
// D06: Relinking a video/audio/image asset captures the exact asset value,
// per-asset generation and document revision before staging, re-checks both
// the live session and the durable store before atomic commit, and reloads +
// asks the user to re-select when an assistant or external writer wins.
//
// Target membership (Main-owned): add to `FloeAgent/project.yml` FloeAppTests
// sources and run `bash FloeAgent/scripts/gen_project.sh`:
//   - path: Tests/FloeAppTests/Studio435MediaTests.swift
#if canImport(UIKit)
import AVFoundation
import CoreGraphics
import Foundation
import SwiftUI
import Testing
import FloeCore
import FloeMeetings
import FloeNotes
import FloeWorkbench
@testable import FloeApp

@Suite("Studio435 meeting export and media relink race guards", .serialized)
@MainActor struct Studio435MediaTests {
    // MARK: - D05: Meeting export freshness & stale-share fencing

    @Test func meetingExportDigestTracksExportedContentOnly() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435-digest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let content = PersonalContentService(root: root)
        let record = try await content.create(kind: .meeting, title: "模板与转写")
        let directory = try await content.library().resolve(record.id).url.appendingPathComponent("Meeting")
        let session = try await MeetingProjectSession.open(id: record.id, directory: directory,
            environment: FloeAgentApp.liveEnvironment, createNotebookIfMissing: false)

        #expect(session.exportPresentation == .idle)
        #expect(session.exportPresentation.shareableCurrent == nil)
        let initialDigest = session.computeExportMeetingDigest()
        #expect(!initialDigest.isEmpty)
        #expect(session.exportMeetingDigest == initialDigest)

        // Live recognition/summary cadence settings never appear in exports.
        session.updateIntelligence { state in
            state.summaryInterval = 30
            state.liveTranscription = false
            state.transcriptionServiceID = "studio435-unconfigured"
        }
        #expect(session.exportMeetingDigest == initialDigest)

        // The selected minutes template is printed into full minutes.
        session.selectTemplate(.project)
        let templateDigest = session.exportMeetingDigest
        #expect(templateDigest != initialDigest)
        session.selectTemplate(.general)
        #expect(session.exportMeetingDigest == initialDigest)

        // Real durable edits (notes, transcript, speakers) change the digest.
        #expect(await session.addNote("决定：周五发布"))
        let noteDigest = session.exportMeetingDigest
        #expect(noteDigest != initialDigest)
        let note = try #require(session.notes.first)
        #expect(await session.updateNote(note, body: "决定：下周一发布"))
        #expect(session.exportMeetingDigest != noteDigest)
        #expect(session.diagnostic == nil)
        try await MeetingProjectSession.prepareForDeletion(id: record.id)
    }

    @Test(.timeLimit(.minutes(2)))
    func meetingExportAEditedToBCancelledOrFailedNeverSharesA() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435-export-\(UUID().uuidString)")
        let content = PersonalContentService(root: root)
        let record = try await content.create(kind: .meeting, title: "周会导出")
        let directory = try await content.library().resolve(record.id).url.appendingPathComponent("Meeting")
        let store = try NotesStore(root: root.appendingPathComponent("IsolatedNotes"))
        let previousStore = try await NotesRepository.shared.existingStore()
        await NotesRepository.shared.setStoreOverride(store)

        do {
            let session = try await MeetingProjectSession.open(id: record.id, directory: directory,
                environment: FloeAgentApp.liveEnvironment, createNotebookIfMissing: true)
            let wav = root.appendingPathComponent("voice.wav")
            try Self.writeTone(to: wav, frequency: 220, seconds: 1.5)
            await session.importFile(wav)
            let capture = try #require(session.recordingMaterials.first?.parts.first)
            let first = try await session.service.appendFinal(meeting: MeetingID(record.id), session: capture.id,
                text: "原始结论 A", range: try MediaTimeRange(start: 0, end: 0.8))
            _ = try await session.service.appendFinal(meeting: MeetingID(record.id), session: capture.id,
                text: "第二条待办", range: try MediaTimeRange(start: 1.0, end: 1.4))
            #expect(await session.addNote("速记甲"))
            try await session.appendToNotebook("个人笔记甲")
            await session.refresh()

            // 1. Export A succeeds and is shareable as the current export.
            let urlA = try await session.exportDocumentAndWait(.minutesMarkdown)
            let indexA = try #require(session.exportSourceIndex)
            #expect(session.export == urlA)
            #expect(session.exportPresentation.shareableCurrent?.file == urlA)
            #expect(String(decoding: try Data(contentsOf: urlA), as: UTF8.self).contains("原始结论 A"))

            // Construct the real SwiftUI surface against the current state.
            _ = MeetingProjectView(session: session, record: record, assistantRequested: .constant(false))

            // 2. Edit A -> B (transcript correction). A is now historical and
            //    must no longer be exposed as the current shareable export.
            try await session.correct(first, text: "更正结论 B")
            #expect(session.exportPresentation.shareableCurrent == nil)
            guard case .historical(let historicalA, .contentChanged) = session.exportPresentation else {
                Issue.record("Edited meeting still presented export A as current")
                throw PersonalContentError.changedDocument
            }
            #expect(historicalA.file == urlA)
            #expect(FileManager.default.fileExists(atPath: urlA.path))

            // 3. Start export B and cancel it mid-flight. A must stay historical,
            //    never reverting to the one-tap current share.
            session.onDidSnapshotExportForTesting = { _ in session.cancelDocumentExport() }
            do {
                _ = try await session.exportDocumentAndWait(.minutesMarkdown)
                Issue.record("Cancelled export unexpectedly succeeded")
            } catch is CancellationError {
            } catch {
                Issue.record("Expected CancellationError, got \(error)")
            }
            #expect(!session.isExportingDocument)
            #expect(session.exportPresentation.shareableCurrent == nil)
            guard case .historical(let afterCancel, .cancelled) = session.exportPresentation else {
                Issue.record("Cancelled newer export did not keep A historical")
                throw PersonalContentError.changedDocument
            }
            #expect(afterCancel.file == urlA)

            // 4. Retry export B and fail it before publishing. Still no current
            //    share of A, and no partial staging directory survives.
            session.onDidSnapshotExportForTesting = { _ in throw PersonalContentError.changedDocument }
            do {
                _ = try await session.exportDocumentAndWait(.minutesMarkdown)
                Issue.record("Failing export unexpectedly succeeded")
            } catch PersonalContentError.changedDocument {
            }
            #expect(session.exportPresentation.shareableCurrent == nil)
            guard case .historical(let afterFail, .failed) = session.exportPresentation else {
                Issue.record("Failed newer export did not keep A historical")
                throw PersonalContentError.changedDocument
            }
            #expect(afterFail.file == urlA)
            #expect(session.diagnostic != nil)
            let exportEntries = try FileManager.default.contentsOfDirectory(atPath: directory.appendingPathComponent("Exports").path)
            #expect(!exportEntries.contains { $0.hasPrefix(".") && $0.hasSuffix(".partial") })

            // 5. Export B successfully: only B becomes the current share, and
            //    the exported bytes actually contain B rather than A.
            session.onDidSnapshotExportForTesting = nil
            let urlB = try await session.exportDocumentAndWait(.minutesMarkdown)
            #expect(urlB != urlA)
            #expect(session.exportPresentation.shareableCurrent?.file == urlB)
            let textB = String(decoding: try Data(contentsOf: urlB), as: UTF8.self)
            #expect(textB.contains("更正结论 B"))
            #expect(!textB.contains("原始结论 A"))
            #expect(String(decoding: try Data(contentsOf: urlA), as: UTF8.self).contains("原始结论 A"))
            #expect(indexA != session.exportSourceIndex)

            try await MeetingProjectSession.prepareForDeletion(id: record.id)
            await NotesRepository.shared.setStoreOverride(previousStore)
        } catch {
            try? await MeetingProjectSession.prepareForDeletion(id: record.id)
            await NotesRepository.shared.setStoreOverride(previousStore)
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        try? FileManager.default.removeItem(at: root)
    }

    @Test(.timeLimit(.minutes(2)))
    func meetingConcurrentEditDuringWriteAndNotebookScope() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435-concurrent-export-\(UUID().uuidString)")
        let content = PersonalContentService(root: root)
        let record = try await content.create(kind: .meeting, title: "并发导出")
        let directory = try await content.library().resolve(record.id).url.appendingPathComponent("Meeting")
        let store = try NotesStore(root: root.appendingPathComponent("IsolatedNotes"))
        let previousStore = try await NotesRepository.shared.existingStore()
        await NotesRepository.shared.setStoreOverride(store)

        do {
            let session = try await MeetingProjectSession.open(id: record.id, directory: directory,
                environment: FloeAgentApp.liveEnvironment, createNotebookIfMissing: true)
            let wav = root.appendingPathComponent("tone.wav")
            try Self.writeTone(to: wav, frequency: 330, seconds: 1.0)
            await session.importFile(wav)
            let capture = try #require(session.recordingMaterials.first?.parts.first)
            _ = try await session.service.appendFinal(meeting: MeetingID(record.id), session: capture.id,
                text: "并发前逐字稿", range: try MediaTimeRange(start: 0, end: 0.8))
            #expect(await session.addNote("初始速记"))
            try await session.appendToNotebook("笔记本第一版")

            // 1. A real edit lands after the snapshot is captured but before
            //    staged bytes are published. The finished file is preserved,
            //    yet immediately classified as historical rather than current.
            session.onDidSnapshotExportForTesting = { format in
                #expect(format == .minutesMarkdown)
                #expect(await session.addNote("写入期间新增速记"))
            }
            let racedURL = try await session.exportDocumentAndWait(.minutesMarkdown)
            session.onDidSnapshotExportForTesting = nil
            #expect(FileManager.default.fileExists(atPath: racedURL.path))
            #expect(session.exportPresentation.shareableCurrent == nil)
            guard case .historical(_, .contentChanged) = session.exportPresentation else {
                Issue.record("Concurrent edit during export was presented as current")
                throw PersonalContentError.changedDocument
            }

            // 2. Full minutes embed the notebook: editing the notebook stales
            //    a minutes export, while a transcript-only export stays current.
            _ = try await session.exportDocumentAndWait(.minutesMarkdown)
            #expect(session.exportPresentation.shareableCurrent != nil)
            try await session.appendToNotebook("笔记本第二版")
            session.refreshExportPresentation()
            #expect(session.exportPresentation.shareableCurrent == nil)
            guard case .historical(_, .contentChanged) = session.exportPresentation else {
                Issue.record("Notebook edit did not stale notebook-bearing minutes export")
                throw PersonalContentError.changedDocument
            }

            let transcriptURL = try await session.exportDocumentAndWait(.transcriptMarkdown)
            #expect(session.exportPresentation.shareableCurrent?.file == transcriptURL)
            try await session.appendToNotebook("笔记本第三版")
            session.refreshExportPresentation()
            #expect(session.exportPresentation.shareableCurrent?.file == transcriptURL)

            // Changing exported settings stales the file; reverting to the
            // exact exported state restores current sharing.
            session.selectTemplate(.lecture)
            #expect(session.exportPresentation.shareableCurrent == nil)
            session.selectTemplate(.general)
            #expect(session.exportPresentation.shareableCurrent?.file == transcriptURL)

            try await MeetingProjectSession.prepareForDeletion(id: record.id)
            await NotesRepository.shared.setStoreOverride(previousStore)
        } catch {
            try? await MeetingProjectSession.prepareForDeletion(id: record.id)
            await NotesRepository.shared.setStoreOverride(previousStore)
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - D06: Media asset relink identity & revision fencing

    @Test func mediaRelinkExpectationRejectsSameIDReplacementAndRevisionDrift() async throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435-expectation-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await PersonalMediaFactory.create(kind: .video, title: "重连基准", id: id, directory: root)
        let mediaRoot = root.appendingPathComponent("Media")
        let originalURL = root.appendingPathComponent("original.png")
        try Self.solidPNG(width: 24, height: 16, red: 180, green: 40, blue: 30).write(to: originalURL)
        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        defer { session.stopPlayback() }
        let imported = try await session.importAuthorizedFile(originalURL, expectedRevision: session.document.revision)
        let asset = imported.asset

        let expectation = try MediaRelinkExpectation(asset: asset, in: session.document)
        #expect(expectation.expectedDocumentRevision == session.document.revision)
        #expect(expectation.expectedGeneration == (session.document.assetRevisions?[asset.id] ?? 0))

        // An unrelated track rename advances the revision even though the
        // asset reference itself is unchanged; the relink token must refuse.
        let track = try #require(session.document.trackGraph.tracks.first)
        _ = try await session.apply([.init(action: .updateTrackFlags(id: track.id, expectedRevision: track.revision,
            name: "Renamed video", isMuted: nil, isLocked: nil, volume: nil))],
            expectedRevision: session.document.revision)
        #expect(session.document.asset(asset.id) == asset)
        #expect(throws: MediaWorkbenchEngineError.staleAsset(asset.id)) {
            try expectation.validate(in: session.document)
        }

        // Removing the asset (e.g. assistant undo/remove) is also a changed base.
        var removedDraft = session.document
        removedDraft.assets.removeAll { $0.id == asset.id }
        #expect(throws: MediaWorkbenchEngineError.staleAsset(asset.id)) {
            _ = try MediaRelinkExpectation(asset: asset, in: removedDraft)
        }

        // Assistant replaces the SAME asset ID first: re-planning from the
        // user's earlier expectation must throw staleAsset, never re-base.
        let assistantURL = root.appendingPathComponent("assistant.png")
        try Self.solidPNG(width: 32, height: 20, red: 20, green: 170, blue: 80).write(to: assistantURL)
        let assistantScope = MediaV2ImportScope(token: nil)
        let (stagedAssistant, assistantRef) = try await MediaV2ImportIO.stage(assistantURL, root: mediaRoot, token: nil)
        assistantScope.add(stagedAssistant)
        let assistantReplacement = MediaAssetReference(id: asset.id, kind: assistantRef.kind,
            relativePath: assistantRef.relativePath, originalName: assistantRef.originalName,
            byteCount: assistantRef.byteCount, contentHash: assistantRef.contentHash, metadata: assistantRef.metadata)
        let assistantOps = try MediaWorkbenchAssetInspector.relinkOperations(
            assetID: asset.id, replacement: assistantReplacement, in: session.document)
        _ = try await session.apply(assistantOps, expectedRevision: session.document.revision,
                                    actor: .model, didCommit: { assistantScope.didCommit() })
        #expect(session.document.asset(asset.id)?.contentHash == assistantReplacement.contentHash)

        let userReplacement = MediaAssetReference(id: asset.id, kind: .image,
            relativePath: "Assets/user.png", originalName: "user.png", byteCount: 128, contentHash: String(repeating: "ab", count: 32))
        #expect(throws: MediaWorkbenchEngineError.staleAsset(asset.id)) {
            _ = try MediaWorkbenchAssetInspector.relinkOperations(
                expectation: expectation, replacement: userReplacement, in: session.document)
        }
        // Original error copy is bilingual and never leaks the raw asset UUID.
        let copy = try #require(MediaWorkbenchEngineError.staleAsset(asset.id).errorDescription)
        #expect(!copy.contains(asset.id.uuidString))
        #expect(!copy.isEmpty)
    }

    @Test(.timeLimit(.minutes(2)))
    func mediaControllerRelinkRaceReloadsAndPreservesAssistantReplacement() async throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435-relink-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await PersonalMediaFactory.create(kind: .video, title: "重连竞争", id: id, directory: root)
        let mediaRoot = root.appendingPathComponent("Media")
        let originalURL = root.appendingPathComponent("clip.png")
        let userURL = root.appendingPathComponent("user.png")
        let assistantURL = root.appendingPathComponent("assistant.png")
        try Self.solidPNG(width: 20, height: 12, red: 200, green: 30, blue: 30).write(to: originalURL)
        try Self.solidPNG(width: 40, height: 24, red: 30, green: 60, blue: 220).write(to: userURL)
        let assistantPNG = try Self.solidPNG(width: 40, height: 24, red: 30, green: 200, blue: 70)
        try assistantPNG.write(to: assistantURL)

        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        defer { session.stopPlayback() }
        let controller = MediaV2WorkbenchController(session: session)
        controller.start()
        let imported = try await session.importAuthorizedFile(originalURL, expectedRevision: session.document.revision)
        let target = imported.asset
        controller.refreshAssets()

        // Assistant wins the race while the user's picked file is staged.
        controller.onDidStageRelinkForTesting = {
            let scope = MediaV2ImportScope(token: nil)
            let (staged, reference) = try await MediaV2ImportIO.stage(assistantURL, root: mediaRoot, token: nil)
            scope.add(staged)
            let replacement = MediaAssetReference(id: target.id, kind: reference.kind,
                relativePath: reference.relativePath, originalName: reference.originalName,
                byteCount: reference.byteCount, contentHash: reference.contentHash, metadata: reference.metadata)
            let ops = try MediaWorkbenchAssetInspector.relinkOperations(assetID: target.id, replacement: replacement, in: session.document)
            _ = try await session.apply(ops, expectedRevision: session.document.revision,
                                        actor: .model, didCommit: { scope.didCommit() })
        }

        do {
            try await controller.relink(asset: target, to: userURL)
            Issue.record("Stale relink overwrote the assistant's same-ID replacement")
        } catch MediaWorkbenchEngineError.staleAsset(let staleID) {
            #expect(staleID == target.id)
        }
        controller.onDidStageRelinkForTesting = nil

        let assistantHash = try MediaWorkbenchAssetInspector.sha256File(assistantURL)
        #expect(session.document.asset(target.id)?.contentHash == assistantHash)
        #expect(!controller.isWorking)
        #expect(controller.relinkNotice == MediaWorkbenchEngineError.staleAsset(target.id).errorDescription)
        let assetsAfterRace = try FileManager.default.contentsOfDirectory(atPath: mediaRoot.appendingPathComponent("Assets").path)
        #expect(assetsAfterRace.count == 2, "Rejected relink must remove its staged copy, leaving only original + assistant asset")

        // Durable store also retains the assistant's replacement.
        let store = MediaProjectStore(directory: mediaRoot.appendingPathComponent("Projects"))
        let stored = try #require(try await store.loadProject(id: id))
        #expect(stored.prepared?.asset(target.id)?.contentHash == assistantHash)
        #expect(stored.prepared?.revision == session.document.revision)

        // Explicit re-read + re-select of the current asset succeeds cleanly.
        await controller.reloadAssets()
        let reselected = try #require(session.document.asset(target.id))
        let generationBefore = session.document.assetRevisions?[target.id] ?? 0
        try await controller.relink(asset: reselected, to: userURL)
        let userHash = try MediaWorkbenchAssetInspector.sha256File(userURL)
        #expect(session.document.asset(target.id)?.contentHash == userHash)
        #expect(controller.relinkNotice == nil)
        #expect((session.document.assetRevisions?[target.id] ?? 0) == generationBefore + 1)
        _ = MediaV2AssetPreflightSheet(session: session, controller: controller)
    }

    @Test(.timeLimit(.minutes(2)))
    func mediaControllerRelinkCatchesExternalStoreWriteBeforeCommit() async throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio435-external-relink-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try await PersonalMediaFactory.create(kind: .video, title: "外部写入竞争", id: id, directory: root)
        let mediaRoot = root.appendingPathComponent("Media")
        let originalURL = root.appendingPathComponent("old.png")
        let userURL = root.appendingPathComponent("user.png")
        let externalURL = root.appendingPathComponent("external.png")
        try Self.solidPNG(width: 16, height: 16, red: 120, green: 120, blue: 120).write(to: originalURL)
        try Self.solidPNG(width: 28, height: 28, red: 10, green: 90, blue: 240).write(to: userURL)
        try Self.solidPNG(width: 28, height: 28, red: 240, green: 180, blue: 10).write(to: externalURL)

        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        defer { session.stopPlayback() }
        let controller = MediaV2WorkbenchController(session: session)
        controller.start()
        let target = try await session.importAuthorizedFile(originalURL, expectedRevision: session.document.revision).asset

        // Write through an independent store actor WITHOUT updating the live
        // session first, mimicking an out-of-band writer before reload arrives.
        controller.onDidStageRelinkForTesting = {
            let externalStore = MediaProjectStore(directory: mediaRoot.appendingPathComponent("Projects"))
            guard var durable = try await externalStore.loadProject(id: id), var prepared = durable.prepared else {
                throw PersonalContentError.missingDocument
            }
            let (staged, reference) = try await MediaV2ImportIO.stage(externalURL, root: mediaRoot, token: nil)
            staged.keepCommitted()
            let replacement = MediaAssetReference(id: target.id, kind: reference.kind,
                relativePath: reference.relativePath, originalName: reference.originalName,
                byteCount: reference.byteCount, contentHash: reference.contentHash, metadata: reference.metadata)
            let ops = try MediaWorkbenchAssetInspector.relinkOperations(assetID: target.id, replacement: replacement, in: prepared)
            _ = try MediaPreparedEngine.apply(ops, to: &prepared)
            durable.prepared = prepared
            durable.revision = prepared.revision
            try await externalStore.save(durable, expectedRevision: session.document.revision)
        }

        do {
            try await controller.relink(asset: target, to: userURL)
            Issue.record("Relink overwrote an external store commit that the UI had not reloaded yet")
        } catch MediaWorkbenchEngineError.staleAsset(let staleID) {
            #expect(staleID == target.id)
        }
        controller.onDidStageRelinkForTesting = nil

        // handleRelinkFailure reloaded the session from disk, so both memory
        // and disk now hold the external writer's asset and no staged orphan.
        let externalHash = try MediaWorkbenchAssetInspector.sha256File(externalURL)
        #expect(session.document.asset(target.id)?.contentHash == externalHash)
        #expect(controller.relinkNotice != nil)
        let assets = try FileManager.default.contentsOfDirectory(atPath: mediaRoot.appendingPathComponent("Assets").path)
        #expect(assets.count == 2)
    }

    // MARK: - Fixtures

    private static func solidPNG(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> Data {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = red; bytes[index * 4 + 1] = green; bytes[index * 4 + 2] = blue
        }
        let image = try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
            bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil,
            shouldInterpolate: false, intent: .defaultIntent))
        return try #require(WorkbenchPNG.encode(image))
    }

    private static func writeTone(to url: URL, frequency: Double, seconds: Double) throws {
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let frames = AVAudioFrameCount(16_000 * seconds)
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<Int(frames) {
            samples[index] = Float(sin(Double(index) * 2 * .pi * frequency / 16_000)) * 0.08
        }
        try file.write(from: buffer)
    }
}
#endif
