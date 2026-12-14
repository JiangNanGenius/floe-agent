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
