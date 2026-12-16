// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import AVFoundation
import CoreGraphics
import Foundation
import Testing
import FloeMusicCore
import FloeMusicNative
import FloeWorkbench
@testable import FloeApp

@Suite("Studio19 creative media and music workbench", .serialized)
@MainActor struct Studio19CreativeTests {
    @Test(.timeLimit(.minutes(2)))
    func drawingGroupMaskAndSelectionRestoreAfterUndoAndReopen() async throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-drawing-\(UUID())")
        try await PersonalMediaFactory.create(kind: .drawing, title: "绘图分组验证", id: id, directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        defer { session.stopPlayback() }
        let controller = MediaV2WorkbenchController(session: session)
        controller.start()

        let drawing = try #require(session.document.layers.first { $0.contentKind == .strokes })
        var brush = MediaV2ToolInput()
        brush.objectID = drawing.id; brush.expectedRevision = session.document.revision
        brush.points = [.init(x: 0.2, y: 0.2), .init(x: 0.6, y: 0.6)]; brush.color = "#2266CC"; brush.number = 6
        _ = try await session.performTool("image.brush", input: brush)

        let caption = MediaPreparedLayer(name: "标题", content: .text(.init(text: "Studio", fontSize: 48, colorHex: "#111111")))
        _ = try await session.apply([.init(action: .insertLayer(layer: caption, parentID: nil, index: nil))],
                                    expectedRevision: session.document.revision)
        let textLayer = try #require(session.document.layer(caption.id))
        session.multipleLayerSelection = true
        session.selectedLayerIDs = [drawing.id, textLayer.id]
        session.selectedLayerID = textLayer.id
        session.selection = .init(shapes: [.init(kind: .rectangle, points: [.init(x: 0.1, y: 0.1), .init(x: 0.8, y: 0.8)])], feather: 0.01)

        // Non-destructive mask keeps the text layer editable.
        try await session.apply(MediaWorkbenchMaskPlanner.applySelection(session.selection, to: textLayer.id, in: session.document),
                                 expectedRevision: session.document.revision)
        #expect(session.document.layer(textLayer.id)?.mask?.vector != nil)
        #expect(session.document.layer(textLayer.id)?.contentKind == .text)

        let originalOrder = session.document.layers.map(\.id)
        await controller.groupSelectedLayers()
        let group = try #require(session.selectedLayer)
        #expect(group.contentKind == .group)
        #expect(session.document.layers.filter { $0.parentID == group.id }.count == 2)
        let groupedOrder = session.document.layers.map(\.id)
        let groupEntry = try #require(session.project.preparedJournal?.nextUndo)
        var laterEdit = session.document
        let later = MediaPreparedLayer(name: "Later", content: .text(.init(text: "Keep me", fontSize: 22, colorHex: "#333333")))
        _ = try MediaPreparedEngine.apply([.init(action: .insertLayer(layer: later, parentID: group.id, index: nil))], to: &laterEdit)
        let beforeConflict = laterEdit
        #expect(throws: MediaPreparedCoreError.self) {
            try MediaPreparedEngine.undo(groupEntry, in: &laterEdit)
        }
        #expect(laterEdit == beforeConflict)

        // Undoing the group restores the prior child multi-selection instead of dropping it.
        await controller.undo()
        #expect(session.document.layer(group.id) == nil)
        #expect(session.selectedLayerIDs == [drawing.id, textLayer.id])
        #expect(session.selectedLayerID == textLayer.id)
        #expect(session.document.layers.map(\.id) == originalOrder)
        #expect(session.selection?.isEmpty == false)
        await controller.redo()
        #expect(session.document.layers.map(\.id) == groupedOrder)
        #expect(session.document.layers.filter { $0.parentID == group.id }.count == 2)
        await controller.undo()
        #expect(session.document.layers.map(\.id) == originalOrder)
        #expect(session.selectedLayerIDs == [drawing.id, textLayer.id])

        await controller.groupSelectedLayers()
        let regrouped = try #require(session.selectedLayer)
        controller.persistSelection()

        let storedProject = try await MediaProjectStore(directory: root.appendingPathComponent("Media/Projects")).loadProject(id: id)
        let saved = try #require(storedProject)
        let restored = MediaWorkbenchSelectionStore.restore(
            MediaWorkbenchSelectionStore.load(root: root.appendingPathComponent("Media"), projectID: id), in: saved.prepared!)
        #expect(restored.selectedID == regrouped.id)
        #expect(saved.prepared?.layers.first(where: { $0.id == textLayer.id })?.mask?.vector != nil)
        if case .strokes(let strokes) = saved.prepared?.layers.first(where: { $0.id == drawing.id })?.content {
            #expect(strokes.strokes.count == 1)
        } else { Issue.record("Drawing stroke missing after reopen") }
    }

    @Test(.timeLimit(.minutes(2)))
    func videoMissingAssetPreflightRelinkBatchClipsAndReopen() async throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-video-\(UUID())")
        try await PersonalMediaFactory.create(kind: .video, title: "视频预检", id: id, directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let mediaRoot = root.appendingPathComponent("Media")
        let sourceImage = try #require(solidImage(width: 32, height: 24, red: 200, green: 80, blue: 20))
        let png = try #require(WorkbenchPNG.encode(sourceImage))
        let sourceURL = root.appendingPathComponent("clip.png")
        try png.write(to: sourceURL)
        let store = MediaProjectStore(directory: mediaRoot.appendingPathComponent("Projects"))
        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        defer { session.stopPlayback() }
        let imported = try await session.importAuthorizedFile(sourceURL, expectedRevision: session.document.revision)
        let asset = imported.asset
        let assetURL = try #require(MediaWorkbenchAssetInspector.resolve(asset, root: mediaRoot).url)
        #expect(try Data(contentsOf: assetURL) == png)
        let clipID = try #require(session.selectedClipID)
        session.selectedClipIDs = [clipID]
        try await session.apply(MediaWorkbenchClipBatchPlanner.plan(.splitAtPlayhead(2.0), clipIDs: [clipID], in: session.document),
                                 expectedRevision: session.document.revision)
        #expect(session.document.trackGraph.tracks.flatMap(\.clips).count == 2)
        #expect(session.document.trackGraph.tracks.flatMap(\.clips).allSatisfy { $0.assetID == asset.id })

        // Losing the backing file is a blocking preflight issue with an exact asset ID.
        try FileManager.default.removeItem(at: assetURL)
        let broken = MediaWorkbenchExportPreflight.evaluate(project: session.project, root: mediaRoot,
            saving: false, pendingSubmissions: 0, processingTool: false, rendering: false, hasUnappliedWarp: false)
        #expect(!broken.canExport)
        #expect(broken.issues.contains { $0.assetID == asset.id && $0.severity == .blocking })

        let replacementURL = root.appendingPathComponent("replacement.png")
        let replacementImage = try #require(solidImage(width: 64, height: 48, red: 10, green: 160, blue: 90))
        let replacementPNG = try #require(WorkbenchPNG.encode(replacementImage))
        try replacementPNG.write(to: replacementURL)
        let staged = try await MediaV2ImportIO.stage(replacementURL, root: mediaRoot, token: nil)
        let scope = MediaV2ImportScope(token: nil); scope.add(staged.0)
        let replacement = MediaAssetReference(id: asset.id, kind: staged.1.kind, relativePath: staged.1.relativePath,
            originalName: staged.1.originalName, byteCount: staged.1.byteCount, contentHash: staged.1.contentHash, metadata: staged.1.metadata)
        let relinkOps = try MediaWorkbenchAssetInspector.relinkOperations(assetID: asset.id, replacement: replacement, in: session.document)
        _ = try await session.apply(relinkOps, expectedRevision: session.document.revision, didCommit: { scope.didCommit() })

        let healed = MediaWorkbenchExportPreflight.evaluate(project: session.project, root: mediaRoot,
            saving: false, pendingSubmissions: 0, processingTool: false, rendering: false, hasUnappliedWarp: false)
        #expect(healed.canExport)
        let exported = try await session.exportAndWait()
        #expect(exported.pathExtension == "mp4")
        let movie = AVURLAsset(url: exported)
        let videoTracks = try await movie.loadTracks(withMediaType: .video)
        #expect(!videoTracks.isEmpty)
        let duration = try await movie.load(.duration)
        #expect(abs(duration.seconds - 5) < 0.1)

        let allClipIDs = Set(session.document.trackGraph.tracks.flatMap(\.clips).map(\.id))
        #expect(allClipIDs.count == 2)
        let batchOps = try MediaWorkbenchClipBatchPlanner.plan(.setSpeed(2.0), clipIDs: allClipIDs, in: session.document)
        _ = try await session.apply(batchOps, expectedRevision: session.document.revision)
        await #expect(throws: MediaPreparedCoreError.self) {
            _ = try await session.apply(batchOps, expectedRevision: 0)
        }
        let storedReopened = try await store.loadProject(id: id)
        let reopened = try #require(storedReopened)
        let allSped = reopened.prepared?.trackGraph.tracks.flatMap(\.clips).allSatisfy { $0.speed == 2.0 }
        #expect(reopened.prepared?.trackGraph.tracks.flatMap(\.clips).count == 2)
        #expect(reopened.prepared?.asset(asset.id)?.contentHash == replacement.contentHash)
        #expect(allSped == true)
    }

    @Test func imageBeforeAfterBaselineRendersRealPixels() async throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-compare-\(UUID())")
        try await PersonalMediaFactory.create(kind: .image, title: "对比", id: id, directory: root)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        defer { session.stopPlayback() }
        let controller = MediaV2WorkbenchController(session: session)
        controller.start()
        try await session.apply([.init(action: .insertLayer(layer: .init(name: "红色", content: .raster(.init(source: .solidColor("#FF0000")))), parentID: nil, index: nil))],
                                expectedRevision: session.document.revision)
        controller.setComparisonMode(.split)
        await controller.renderBaseline()
        let before = try #require(controller.beforeImage)
        #expect(!controller.isRenderingBefore)
        let current = try await session.imageRenderer.render(project: session.project, canvas: .init(width: 1600, height: 1200), resolveAsset: { _ in nil })
        func pixel(_ image: CGImage) -> [UInt8] {
            var bytes = [UInt8](repeating: 0, count: 4)
            let ctx = CGContext(data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.draw(image.cropping(to: .init(x: 10, y: 10, width: 1, height: 1))!, in: .init(x: 0, y: 0, width: 1, height: 1))
            return bytes
        }
        let beforePixel = pixel(before), afterPixel = pixel(current)
        #expect(beforePixel[3] < 10 && afterPixel[0] > 240)
    }

    @Test(.timeLimit(.minutes(2)))
    func musicMultiTrackBatchRelinkAndSelectedStemExportReopen() async throws {
        try await FloeAgentApp.liveEnvironment.ensureDurableAutomationReady()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-music-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID()
        let repository = try NativeMusicRepository(root: root)
        let document = try MusicDocument(id: .init(rawValue: id.uuidString.lowercased()), name: "多轨分轨")
        _ = try await repository.save(document: document, expectedRevision: nil, fence: nil)
        let session = try await MusicProjectSession.open(id: id, directory: root, environment: FloeAgentApp.liveEnvironment)
        defer { session.stopLive(); session.stopPlayback(); session.cancelRender() }

        let wavA = root.appendingPathComponent("a.wav"), wavB = root.appendingPathComponent("b.wav")
        try writeTone(to: wavA, frequency: 220, seconds: 0.4)
        try writeTone(to: wavB, frequency: 440, seconds: 0.4)
        await session.importFile(wavA)
        await session.importFile(wavB)
        #expect(session.document.tracks.count == 2 && session.diagnostic == nil)

        session.selectAllTracks()
        #expect(session.batchTrackSet.count == 2)
        await session.applyBatchTrack(.setGain(0.5))
        #expect(session.document.tracks.allSatisfy { $0.strip.gain == 0.5 })
        // The toolbar's All action enters multi-selection. An ordinary tap in
        // that mode must not leave a deselected track as the primary track.
        session.selectTrack(session.document.tracks[1].id)
        #expect(session.selectedTrack == session.document.tracks[0].id)
        #expect(session.batchTrackSet == [session.document.tracks[0].id])
        session.clearTrackSelection()
        #expect(session.batchTrackSet.isEmpty)
        session.selectTrack(session.document.tracks[0].id)
        session.toggleTrackSelection(session.document.tracks[1].id)
        #expect(session.batchTrackSet.count == 2)
        #expect(session.selectedTrack == session.document.tracks[1].id)

        // Simulate a lost blob: relink replaces the asset slot and clip reference atomically.
        let firstAsset = try #require(session.document.assets.first)
        let oldURL = try repository.resolvedURL(for: firstAsset)
        try FileManager.default.removeItem(at: oldURL)
        let replacementURL = root.appendingPathComponent("relinked.wav")
        try writeTone(to: replacementURL, frequency: 330, seconds: 0.5)
        let replacement = try await session.relinkAsset(firstAsset.id, to: replacementURL)
        #expect(session.document.assets.contains(replacement))
        #expect(!session.document.assets.contains(firstAsset))
        let inspected = await session.inspectAssets(verifyHash: true)
        let allAvailable = inspected.allSatisfy { $0.isAvailable }
        #expect(allAvailable)

        let selectedID = session.document.tracks[0].id
        let stems = try await session.renderStemsAndWait(trackIDs: [selectedID])
        #expect(stems.count == 1)
        let stemBytes = try Data(contentsOf: stems[0])
        #expect(stemBytes.count > 44)

        let reopenedStore = try await MusicProjectStore.open(projectID: document.id, repository: NativeMusicRepository(root: root))
        let reopened = try await reopenedStore.currentSnapshot()
        #expect(reopened == session.document)
        #expect(reopened.tracks.allSatisfy { $0.strip.gain == 0.5 })
    }

    private func solidImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) -> CGImage? {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = red; bytes[index * 4 + 1] = green; bytes[index * 4 + 2] = blue
        }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    private func writeTone(to url: URL, frequency: Double, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let frames = AVAudioFrameCount(48_000 * seconds)
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
        buffer.frameLength = frames
        for index in 0..<Int(frames) {
            buffer.floatChannelData![0][index] = Float(0.25 * sin(2 * Double.pi * frequency * Double(index) / 48_000))
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }
}
#endif
