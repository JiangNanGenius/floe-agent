// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreGraphics
import Testing
import FloeCore
import FloeTools
import FloeWorkbench
@testable import FloeApp

@Suite("Saved image canvas tools",.serialized)
@MainActor struct MediaCanvasSessionTests {
    @Test func resizeRebasesSelectionAndSubsequentPixelEditClearsTheOldLayoutSpace() async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("canvas-session-\(UUID())")
        defer { try? FileManager.default.removeItem(at:root) }
        try FileManager.default.createDirectory(at:root.appendingPathComponent("Assets"),withIntermediateDirectories:true)
        let store=MediaProjectStore(directory:root.appendingPathComponent("Projects")),coordinator=MediaPreparedCoordinator(store:store)
        let project=MediaProject(kind:.image,name:"Canvas tools",canvas:.init(width:64,height:48))
        try await store.save(project);_ = try await coordinator.upgradeDocument(id:project.id)
        let layer=MediaPreparedLayer(name:"Source",content:.raster(.init(source:.solidColor("#668844"))))
        _ = try await coordinator.applyUserOperations([.init(action:.insertLayer(layer:layer,parentID:nil,index:nil))],to:project.id)
        let session=try await MediaV2Session.open(projectID:project.id,root:root,store:store)
        defer { session.stopPlayback() }
        session.selectedLayerID=layer.id
        session.selection = .init(shapes:[.init(kind:.rectangle,points:[.init(x:0.1,y:0.1),.init(x:0.4,y:0.4)])])
        var dimensions=MediaV2ToolInput();dimensions.expectedRevision=session.document.revision;dimensions.number=128;dimensions.secondary=96;dimensions.points=[.init(x:0,y:0)]
        let canvas=try await session.performTool("image.canvas-size",input:dimensions)
        #expect(canvas.groupID != nil && session.document.canvas?.width==128 && session.document.layer(layer.id)?.canvasSpace != nil)
        let mask=try #require(session.selection?.bitmap)
        #expect(mask.alpha[10*128+10]>200 && mask.alpha[70*128+80]==0)
        var paint=MediaV2ToolInput();paint.objectID=layer.id;paint.expectedRevision=session.document.revision;paint.points=[.init(x:0,y:0),.init(x:1,y:1)];paint.color="#FF0000";paint.text="#0000FF";paint.number=1
        let result=try await session.performTool("image.gradient",input:paint)
        let edited=try #require(session.document.layer(layer.id))
        #expect(result.groupID != nil && edited.canvasSpace==nil && edited.transform == .init())
        let image=try await session.renderedLayerImage(edited,revision:session.document.revision)
        #expect(image.width==128 && image.height==96)
        let reopened=try #require(try await store.loadProject(id:project.id))
        #expect(reopened.prepared?.canvas?.width==128 && reopened.prepared?.layer(layer.id)?.canvasSpace==nil)
    }

    private func solidImage(width: Int, height: Int, red: UInt8, green: UInt8, blue: UInt8) throws -> CGImage {
        var bytes = [UInt8](repeating: 255, count: width * height * 4)
        for index in 0..<(width * height) {
            bytes[index * 4] = red; bytes[index * 4 + 1] = green; bytes[index * 4 + 2] = blue
        }
        return try #require(CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: CGDataProvider(data: Data(bytes) as CFData)!, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    @Test func drawingAssistantStrokeWarpDraftProtectionAndRapidSubmissionsClosedLoop() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("drawing-loop-\(UUID())")
        let id = UUID()
        try await PersonalMediaFactory.create(kind: .drawing, title: "Drawing loop", id: id, directory: root)
        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        defer { session.discardImageWarpDraft(); session.stopPlayback(); try? FileManager.default.removeItem(at: root) }
        let drawing = try #require(session.document.layers.first { $0.contentKind == .strokes })
        let background = try #require(session.document.layers.first { $0.id != drawing.id })

        // 1. Real assistant tool call (same entry as studio.media) draws a stroke.
        var brush = MediaV2ToolInput()
        brush.objectID = drawing.id; brush.expectedRevision = session.document.revision
        brush.points = [.init(x: 0.15, y: 0.2), .init(x: 0.5, y: 0.5), .init(x: 0.8, y: 0.75)]
        brush.color = "#D02020"; brush.number = 8
        let strokeReceipt = try await PersonalMediaFactory.tool(id: id, directory: root, toolID: "image.brush", input: brush)
        #expect(strokeReceipt.groupID != nil && strokeReceipt.revision == session.document.revision)

        // 2. Add real text content, then start an interactive perspective draft.
        let caption = MediaPreparedLayer(name: "Caption", content: .text(.init(text: "Draft", fontSize: 48, colorHex: "#102040")))
        _ = try await session.apply([.init(action: .insertLayer(layer: caption, parentID: nil, index: nil))], expectedRevision: session.document.revision)
        // Applying a raw insert does not change the user's selection. A warp
        // rasterizes its target, so explicitly select the new text by ID.
        let textLayer = try #require(session.document.layer(caption.id))
        #expect(textLayer.contentKind == .text && textLayer.id != drawing.id)
        session.select(textLayer)
        session.tool = "image.perspective"
        try await session.prepareImageWarpDraft()
        let draft = try #require(session.imageWarpDraft)
        draft.beginDrag(); draft.moveCorner(0, to: .init(x: 0.28, y: 0.22)); draft.endDrag()
        #expect(draft.isDirty && session.hasUnappliedImageWarp)
        let movedQuad = draft.quad
        let savedBeforeDraft = try Data(contentsOf: session.store.projectURL(id: id))

        // 3. AI edits, local queued edits and exports must refuse rather than
        // silently discarding the draft or exporting pre-warp pixels.
        var exposure = MediaV2ToolInput()
        exposure.objectID = textLayer.id; exposure.expectedRevision = session.document.revision; exposure.number = 0.5
        await #expect(throws: MediaPreparedCoreError.self) {
            _ = try await PersonalMediaFactory.tool(id: id, directory: root, toolID: "image.exposure", input: exposure)
        }
        session.submit([.updateLayerFlags(id: background.id, expectedRevision: background.revision, name: nil, isVisible: false, isLocked: nil, opacity: nil)])
        if let tail = session.submissionTail { await tail.value }
        await #expect(throws: MediaPreparedCoreError.self) { _ = try await session.exportAndWait() }
        await #expect(throws: MediaPreparedCoreError.self) { _ = try await session.exportInterchange(.psd) }
        #expect(session.exportedFile == nil && session.imageWarpDraft?.quad == movedQuad)
        #expect(try Data(contentsOf: session.store.projectURL(id: id)) == savedBeforeDraft)

        // 4. Apply the real draft and verify only the caption was rasterized.
        var warp = MediaV2ToolInput()
        warp.objectID = textLayer.id; warp.expectedRevision = session.document.revision
        warp.selectionFence = try StudioMediaObservation.media(session).selectionFence
        warp.text = draft.sourceGeometry.pixelSHA256; warp.property = "apply"
        warp.points = movedQuad.points.map { .init(x: $0.x, y: $0.y) }
        let warped = try await session.performTool("image.perspective", input: warp, actor: .user)
        #expect(warped.groupID != nil && !session.hasUnappliedImageWarp && session.imageWarpDraft == nil)
        #expect(warped.imageWarp?.applied == true && warped.imageWarp?.destination == movedQuad)
        #expect(session.document.layer(textLayer.id)?.contentKind == .raster)
        guard case .strokes(let painted) = session.document.layer(drawing.id)?.content else {
            Issue.record("Warping a separate caption replaced the drawing"); return
        }
        #expect(painted.strokes.count == 1)

        // 5. Rapid back-to-back UI edits must serialize and re-read fresh object
        // revisions instead of dropping the second edit with documentChanged.
        session.diagnostic = nil
        session.select(try #require(session.document.layer(drawing.id)))
        session.toggleLayerVisibility(background)
        session.toggleLayerVisibility(drawing)
        session.updateLayer { $0.opacity = 0.5 }
        #expect(session.hasPendingSubmissions)
        if let tail = session.submissionTail { await tail.value }
        #expect(session.diagnostic == nil)
        #expect(session.document.layer(background.id)?.isVisible == false)
        #expect(session.document.layer(drawing.id)?.isVisible == false)
        #expect(session.document.layer(drawing.id)?.opacity == 0.5)

        // Consecutive strokes queued on the same drawing layer must both survive.
        session.toggleLayerVisibility(drawing)
        if let tail = session.submissionTail { await tail.value }
        let visible = try #require(session.document.layer(drawing.id))
        #expect(visible.isVisible && visible.opacity == 0.5)
        session.select(visible); session.tool = "image.brush"
        session.addStroke([.init(x: 0.2, y: 0.3), .init(x: 0.4, y: 0.4)])
        session.addStroke([.init(x: 0.5, y: 0.5), .init(x: 0.7, y: 0.6)])
        if let tail = session.submissionTail { await tail.value }
        if case .strokes(let content) = session.document.layer(drawing.id)?.content { #expect(content.strokes.count == 3) }
        else { Issue.record("Expected three strokes after rapid brush input") }

        // 6. Imported raster assets carry real dimensions so canvas drag-crop works.
        let pngURL = root.appendingPathComponent("import-32x24.png")
        let pngData = try #require(WorkbenchPNG.encode(solidImage(width: 32, height: 24, red: 30, green: 180, blue: 60)))
        try pngData.write(to: pngURL)
        let imported = try await session.importAuthorizedFile(pngURL, expectedRevision: session.document.revision)
        #expect(imported.asset.metadata?.width == 32 && imported.asset.metadata?.height == 24)
        #expect(imported.asset.metadata?.hasAlpha == true, "The source PNG carries an RGBA channel")
        let importedLayer = try #require(session.document.layers.first { if case .raster(let r) = $0.content { return r.source == .asset(imported.asset.id) } else { return false } })
        let crop = try session.sourceCrop(for: importedLayer, canvasPoints: [.init(x: 0.2, y: 0.2), .init(x: 0.7, y: 0.6)])
        #expect(crop.width > 0 && crop.height > 0 && crop.width <= 1 && crop.height <= 1)

        // 7. Assistant history undo/redo and cold reopen keep the saved drawing.
        let undo = try await StudioMediaHistory.perform(action: .undo, request: .init(expectedRevision: session.document.revision, groupID: nil, limit: 10),
            projectID: id, directory: root, expectedKind: .image, cancellation: CancellationToken(), validateOwner: {})
        #expect(undo.performedGroupID != nil && session.document.layer(importedLayer.id) == nil)
        let redo = try await StudioMediaHistory.perform(action: .redo, request: .init(expectedRevision: session.document.revision, groupID: undo.performedGroupID, limit: 10),
            projectID: id, directory: root, expectedKind: .image, cancellation: CancellationToken(), validateOwner: {})
        #expect(redo.performedGroupID == undo.performedGroupID && session.document.layer(importedLayer.id) != nil)
        let cold = try #require(try await MediaProjectStore(directory: session.root.appendingPathComponent("Projects")).loadProject(id: id))
        if case .strokes(let strokes) = cold.prepared?.layer(drawing.id)?.content { #expect(strokes.strokes.count == 3) }
        else { Issue.record("Saved drawing stroke was lost") }
        #expect(try Data(contentsOf: pngURL) == pngData)
    }
}
#endif
