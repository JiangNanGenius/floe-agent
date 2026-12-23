// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeWorkbench
@testable import FloeApp

@Suite("Native media export failures", .serialized)
@MainActor struct MediaV2ExportFailureTests {
    @Test func mutingSourceAudioDoesNotHideTheVideoFrames() throws {
        let range = try MediaV2Session.range(start: 0, duration: 1)
        let clip = MediaPreparedClip(assetID: UUID(), timelineRange: range, sourceRange: range, isMuted: true)
        let track = MediaPreparedTrack(kind: .visual, name: "Source audio extracted", clips: [clip])
        let graph = MediaPreparedTrackGraph(tracks: [track])
        #expect(MediaV2Session.hasVisibleClips(graph))
        var hidden = graph; hidden.tracks[0].isMuted = true
        #expect(!MediaV2Session.hasVisibleClips(hidden))
    }
    @Test func emptyVideoReturnsAndRetainsOriginalErrorWithActionableDiagnostic() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-empty-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MediaProjectStore(directory: root)
        let original = MediaProject(kind: .video, name: "Empty export contract", canvas: .init(width: 160, height: 90, frameRate: 30), videoTimeline: .init())
        try await store.save(original)
        let session = try await MediaV2Session.open(projectID: original.id, root: root, store: store, upgrade: true)
        let file = store.projectURL(id: original.id), bytes = try Data(contentsOf: file)
        do {
            _ = try await session.exportAndWait()
            Issue.record("An empty video was reported as exported")
        } catch { #expect(error as? PreparedVideoError == .emptyTimeline) }
        #expect(session.exportError as? PreparedVideoError == .emptyTimeline)
        #expect(session.exportedFile == nil && !session.rendering)
        let diagnostic = try #require(session.diagnostic)
        #expect(diagnostic.contains("视频或图片") || diagnostic.contains("video or image"))
        #expect(try Data(contentsOf: file) == bytes)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Exports").path))
    }

    @Test func failedReloadWithdrawsCaptionShareWithoutDeletingExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("caption-share-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = MediaProjectStore(directory: root.appendingPathComponent("Projects"))
        let project = MediaProject(kind: .video, name: "Captions", canvas: .init(width: 160, height: 90, frameRate: 30), videoTimeline: .init())
        try await store.save(project)
        let session = try await MediaV2Session.open(projectID: project.id, root: root, store: store, upgrade: true)
        defer { session.stopPlayback() }
        let actions = try session.captionImportActions("1\n00:00:00,500 --> 00:00:01,500\nA\n")
        _ = try await session.apply(actions.map { .init(action: $0) })
        let saved = try await session.exportCaptions(.srt)
        let original = try Data(contentsOf: saved)
        try await session.reload()
        #expect(session.exportedFile == saved)

        let file = store.projectURL(id: project.id), held = root.appendingPathComponent("held")
        try FileManager.default.moveItem(at: file, to: held)
        await #expect(throws: (any Error).self) { try await session.reload() }
        #expect(session.exportedFile == nil)
        try FileManager.default.moveItem(at: held, to: file)
        try await session.reload()
        #expect(session.exportedFile == nil)
        let fresh = try await session.exportCaptions(.vtt)
        #expect(session.exportedFile == fresh && fresh != saved)
        #expect(try Data(contentsOf: saved) == original)
        #expect(try MediaV2SubtitleCodec.parse(String(contentsOf: fresh, encoding: .utf8)).map(\.text) == ["A"])
    }

    @Test func assistantEditInvalidatesShareWithoutRemovingPreviouslySavedFile() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-revision-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        let store = MediaProjectStore(directory: root.appendingPathComponent("Projects"))
        let original = MediaProject(kind: .image, name: "Shared plate", canvas: .init(width: 32, height: 32))
        try await store.save(original)
        let session = try await MediaV2Session.open(projectID: original.id, root: root, store: store, upgrade: true)
        defer { session.stopPlayback() }
        let red = MediaPreparedLayer(name: "Background", content: .raster(.init(source: .solidColor("#FF0000"))))
        try await session.apply([.init(action: .insertLayer(layer: red, parentID: nil, index: nil))])
        let first = try await session.exportAndWait()
        let originalBytes = try Data(contentsOf: first)
        try await session.reload()
        #expect(session.exportedFile == first)
        let green = MediaPreparedLayer(name: "Assistant edit", content: .raster(.init(source: .solidColor("#00FF00"))))
        try await session.apply([.init(action: .insertLayer(layer: green, parentID: nil, index: nil))],
                                expectedRevision: session.document.revision, actor: .model)
        #expect(session.exportedFile == nil)
        #expect(try Data(contentsOf: first) == originalBytes)
        let latest = try await session.exportAndWait()
        #expect(session.exportedFile == latest && latest != first)
        #expect(try Data(contentsOf: latest) != originalBytes)
    }

    @Test func publicationRejectsConcurrentExportAndLateDurableEdit() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-publish-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        let directory = root.appendingPathComponent("Projects")
        let store = MediaProjectStore(directory: directory, acquireWritePermit: { _ in
            MediaProjectWritePermit(validate: {}, release: {})
        }, writePermitIdentity: UUID().uuidString)
        let original = MediaProject(kind: .image, name: "Late edit", canvas: .init(width: 32, height: 32))
        try await store.save(original)
        let session = try await MediaV2Session.open(projectID: original.id, root: root, store: store, upgrade: true)
        defer { session.stopPlayback(); session.publishWorkspaceExport = nil }
        let competing = MediaPreparedCoordinator(store: MediaProjectStore(directory: directory))
        session.publishWorkspaceExport = { [weak session] file, _ in
            let session = try #require(session)
            #expect(session.rendering)
            do {
                _ = try await session.exportAndWait()
                Issue.record("Accepted a competing render during interchange publication")
            } catch MediaV2CommandError.exportInProgress {}
            let layer = MediaPreparedLayer(name: "Changed during copy", content: .raster(.init(source: .solidColor("#00FF00"))))
            _ = try await competing.applyUserOperations([.init(action: .insertLayer(layer: layer, parentID: nil, index: nil))], to: original.id)
            return file
        }
        do {
            _ = try await session.exportInterchange(.original)
            Issue.record("Published stale interchange after the document changed")
        } catch MediaPreparedCoreError.documentChanged {}
        #expect(session.exportedFile == nil && !session.rendering)
        try await session.reload()
        #expect(session.document.layers.contains { $0.name == "Changed during copy" })
    }

    @Test func exportRefusesCompetingDurableWriteAndNormalizesStaleCanvasOptions() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-stale-export-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        let store = MediaProjectStore(directory: root.appendingPathComponent("Projects"))
        let coordinator = MediaPreparedCoordinator(store: store)
        let project = MediaProject(kind: .image, name: "Stale export guard", canvas: .init(width: 32, height: 32))
        try await store.save(project); _ = try await coordinator.upgradeDocument(id: project.id)
        let session = try await MediaV2Session.open(projectID: project.id, root: root, store: store)
        defer { session.stopPlayback() }
        _ = try await session.apply([.init(action: .insertLayer(layer: .init(name: "Base", content: .raster(.init(source: .solidColor("#FF0000")))), parentID: nil, index: nil))], expectedRevision: session.document.revision)
        // Another store instance advances the durable original without touching
        // this in-memory session's project.revision.
        let competing = MediaPreparedCoordinator(store: MediaProjectStore(directory: root.appendingPathComponent("Projects")))
        _ = try await competing.applyUserOperations([.init(action: .insertLayer(layer: .init(name: "Concurrent", content: .raster(.init(source: .solidColor("#00FF00")))), parentID: nil, index: nil))], to: project.id)
        do {
            _ = try await session.exportAndWait()
            Issue.record("Export published pre-edit pixels after a competing durable write")
        } catch MediaPreparedCoreError.documentChanged { }
        #expect(session.exportedFile == nil && session.diagnostic != nil)
        let exports = root.appendingPathComponent("Exports")
        let remainingExports = FileManager.default.fileExists(atPath: exports.path) ? try FileManager.default.contentsOfDirectory(atPath: exports.path) : []
        #expect(remainingExports.isEmpty)

        let square = MediaCanvas(width: 1000, height: 1000)
        let stale = ImageExportOptions(format: .png, width: 800, height: 600)
        let reset = MediaV2ImageExportSheet.normalizedOptions(stale, for: square)
        #expect(reset.width == nil && reset.height == nil)
        let matching = MediaV2ImageExportSheet.normalizedOptions(.init(format: .png, width: 500, height: 500), for: square)
        #expect(matching.width == 500 && matching.height == 500)
        let jpeg = MediaV2ImageExportSheet.normalizedOptions(.init(format: .jpeg, preserveTransparency: true), for: square)
        #expect(jpeg.preserveTransparency == false)
    }
}
#endif
