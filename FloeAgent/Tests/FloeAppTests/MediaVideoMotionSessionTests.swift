// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import AVFoundation
import CoreGraphics
import Testing
import FloeCore
import FloeMedia
import FloePersistence
import FloeTools
import FloeWorkbench
@testable import FloeApp

@Suite("M35 M36 native video tool transactions",.serialized)
@MainActor struct MediaVideoMotionSessionTests {
    @Test func actualSourceAnalysisUsesTheToolPathSavesReopensAndUndoesWithoutReplacingTheVideo() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("native-video-motion-\(UUID())")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Assets"),withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let width = 256,height = 192
        let pixels: [UInt8] = (0..<width*height).flatMap { index -> [UInt8] in
            let x = index%width,y = index/width
            if x>=48,x<104,y>=60,y<108 { return [255,UInt8((x*73+y*151)&127),40,255] }
            let v = UInt8((x*73+y*151+(x*y)%89)&127);return [v,v/2,v/3,255]
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        let image = try #require(CGImage(width: width,height: height,bitsPerComponent: 8,bitsPerPixel: 32,bytesPerRow: width*4,
            space: CGColorSpaceCreateDeviceRGB(),bitmapInfo: .init(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,decode: nil,shouldInterpolate: false,intent: .defaultIntent))
        let png = root.appendingPathComponent("Assets/source.png")
        try #require(WorkbenchPNG.encode(image)).write(to: png)
        let rate = try PreparedVideoFrameRate(numerator: 10,denominator: 1), imageID = UUID()
        let full = try PreparedVideoTimeRange(start: .init(seconds: 0,timescale: 90000),duration: .init(seconds: 0.4,timescale: 90000))
        let frame = try PreparedVideoTimeRange(start: .init(seconds: 0,timescale: 90000),duration: .init(seconds: 0.1,timescale: 90000))
        let clips = try [0,4,-3,2].enumerated().map { index,offset in
            PreparedVideoClip(id: UUID(),content: .image(assetID: imageID),
                timelineRange: try .init(start: .init(seconds: Double(index)/10,timescale: 90000),duration: frame.duration),
                sourceRange: frame,transform: .init(centerX: 0.5+Double(offset)/256))
        }
        let plan = try PreparedVideoPlan(id: .init(projectID: UUID(),revision: 0),timeScale: 90000,frameRate: rate,duration: full.duration,
            canvas: .init(width: width,height: height),assets: [.init(id: imageID,url: png,kind: .image)],
            visualTracks: [.init(id: UUID(),name: "Source fixture",clips: clips)])
        let source = root.appendingPathComponent("Assets/source.mp4")
        _ = try await PreparedVideoExporter().renderWindow(plan: plan,window: .init(range: full,frameRate: rate),
            settings: .init(width: width,height: height,frameRate: rate),destination: source,overwrite: false,cancellation: .none,progress: { _ in })
        let sourceBytes = try Data(contentsOf: source), hash = try await MediaVideoMotionService.shared.contentHash(source)
        let project = MediaProject(kind: .video,name: "Native motion",canvas: .init(width: width,height: height,frameRate: 10))
        let store = MediaProjectStore(directory: root.appendingPathComponent("Projects")), coordinator = MediaPreparedCoordinator(store: store)
        try await store.save(project);_ = try await coordinator.upgradeDocument(id: project.id)
        let asset = MediaAssetReference(kind: .video,relativePath: "Assets/source.mp4",originalName: "Original",contentHash: hash,
            metadata: .init(width: width,height: height,durationSeconds: 0.4,frameRate: 10,audioTracks: 0))
        let range = try MediaTimeRange(start: .seconds(0),duration: .seconds(0.4)), track = MediaPreparedTrack(kind: .visual,name: "Source")
        let clip = MediaPreparedClip(assetID: asset.id,timelineRange: range,sourceRange: range)
        _ = try await coordinator.applyUserOperations([.init(action: .insertAsset(asset)),.init(action: .insertTrack(track: track,index: nil)),
            .init(action: .insertClip(trackID: track.id,clip: clip,index: nil))],to: project.id)
        let session = try await MediaV2Session.open(projectID: project.id,root: root,store: store)
        defer { session.stopPlayback() }
        session.select(track,clip: clip)
        var input = MediaV2ToolInput();input.objectID = clip.id;input.expectedRevision = session.document.revision
        input.points = [.init(x: 48.0/256,y: 60.0/192),.init(x: 104.0/256,y: 108.0/192)];input.number = 0.3;input.secondary = 10
        let tracking = try await session.performTool("video.tracking",input: input,actor: .model)
        let trackingGroup = try #require(tracking.groupID)
        #expect(tracking.tracking?.samples.contains { $0.state == .tracked } == true)
        #expect(session.document.assets == [asset] && !session.processingTool)
        input.points = nil;input.expectedRevision = session.document.revision;input.number = 0.6;input.secondary = 1;input.flag = true
        let stabilized = try await session.performTool("video.stabilize",input: input,actor: .model)
        let stabilizationGroup = try #require(stabilized.groupID)
        let saved = try await store.loadProject(id: project.id)
        #expect(saved?.prepared?.trackGraph.clip(id: clip.id)?.clip.stabilization == stabilized.stabilization)
        #expect(saved?.prepared?.trackGraph.clip(id: clip.id)?.clip.videoTracking == tracking.tracking)
        #expect(try Data(contentsOf: source) == sourceBytes)
        let before = try Data(contentsOf: store.projectURL(id: project.id));input.expectedRevision = nil
        do { _ = try await session.performTool("video.stabilize",input: input,actor: .model);Issue.record("Model analysis omitted revision") }
        catch MediaPreparedCoreError.documentChanged { }
        #expect(try Data(contentsOf: store.projectURL(id: project.id)) == before)
        _ = try await session.coordinator.undoGroup(stabilizationGroup,in: project.id)
        _ = try await session.coordinator.undoGroup(trackingGroup,in: project.id)
        let undone = try await session.coordinator.loadDocument(id: project.id)
        #expect(undone.trackGraph.clip(id: clip.id)?.clip.videoTracking == nil && undone.trackGraph.clip(id: clip.id)?.clip.stabilization == nil)
        #expect(try Data(contentsOf: source) == sourceBytes)
    }
    @Test func sourceFrameContractRetainsLegacyDefaultAndAcceptsOnlyOpaqueClipIdentity() throws {
        let legacy = try StudioFrameInput.decode(#"{"expectedRevision":4,"seconds":0,"maximumPixelSize":256}"#)
        #expect(legacy.sourceClipID == nil)
        let clipID = UUID(), text = "{\"expectedRevision\":4,\"sourceClipID\":\"\(clipID)\",\"seconds\":0.25}"
        #expect(try StudioFrameInput.decode(text).sourceClipID == clipID)
        #expect(throws: (any Error).self) { try StudioFrameInput.decode(#"{"expectedRevision":4,"sourcePath":"/tmp/source.mp4"}"#) }
    }

    private func writeTone(_ url: URL, amplitude: Float, seconds: Double = 0.5) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let frames = AVAudioFrameCount(48_000 * seconds)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)); buffer.frameLength = frames
        let channels = try #require(buffer.floatChannelData)
        for index in 0..<Int(frames) { channels[0][index] = amplitude; channels[1][index] = -amplitude }
        let file = try AVAudioFile(forWriting: url, settings: format.settings); try file.write(from: buffer)
    }
    private func wavRMS(_ url: URL) throws -> Double {
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        let data = try #require(buffer.floatChannelData?[0])
        var sum = 0.0
        for index in 0..<Int(buffer.frameLength) { sum += Double(data[index] * data[index]) }
        return (sum / Double(max(1, buffer.frameLength))).squareRoot()
    }
    private func call(_ name: String, _ args: [String: Any], _ context: ToolContext) async throws -> [String: Any] {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: args), context: context)
        let bytes = Data((output.capturedOutput ?? output.summary).utf8)
        #expect(StudioToolOutput.hash(bytes) == output.fullOutputSHA256)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }
    private func encodeJSON(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self)
    }

    @Test func videoCompoundAndAudioAssistantClosedLoop() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let taskID = UUID(), runID = UUID(), now = Date()
        var lease: WorkspaceCenter.TaskRootLease?
        var workID: UUID?
        func cleanup() async {
            if let workID, let current = try? await PersonalContentService.shared.library().resolve(workID) {
                try? await PersonalLibraryFileActions.delete(current.record, environment: environment)
            }
            if let lease { lease.release(); try? FileManager.default.removeItem(at: lease.url) }
            if let root = try? FloeArtifactStore.root() {
                try? FileManager.default.removeItem(at: root.appendingPathComponent("RunOutputs/\(runID.uuidString)"))
            }
            try? await environment.conversationStore.deleteConversation(id: taskID)
        }
        do {
            try await environment.conversationStore.saveConversation(.init(id: taskID, title: "AV closed loop", createdAt: now, updatedAt: now))
            try await environment.conversationStore.setArchived(id: taskID, archived: true)
            let workspace = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: taskID, title: "AV closed loop")
            let rootLease = try await environment.workspaceCenter.acquireTaskRoot(workspace, conversationID: taskID); lease = rootLease
            try await environment.runStore.saveRun(.init(id: runID, conversationID: taskID, state: "executing", goal: "AV closed loop", startedAt: now))
            var context = ToolContext(runID: runID, toolCallID: "create-av", allowedToolNames: StudioCoordinator.names,
                workspaceRootURL: rootLease.url, cancellation: CancellationToken(), conversationID: taskID)
            context.frozenEffectiveCatalogNames = StudioCoordinator.names; context.approvalGrantID = UUID()
            let created = try await call("studio.create", ["kind": "video", "title": "Assistant AV \(UUID().uuidString.prefix(8))"], context)
            let createdRecord = try #require(created["record"] as? [String: Any])
            let createdID = try #require(createdRecord["id"] as? String)
            let id = try #require(UUID(uuidString: createdID))
            workID = id
            let location = try await PersonalContentService.shared.library().resolve(id)
            let session = try await PersonalMediaFactory.session(id: id, directory: location.url)
            defer { session.stopPlayback() }
            func revision() -> String { String(session.document.revision) }

            // 1. Import a real 2s 32x32 @ 4fps native frame sequence via the assistant tool.
            context.toolCallID = "import-frames"
            _ = try await call("studio.media", ["projectID": id.uuidString, "toolID": "video.importFrames",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "width": 32, "height": 32, "frameRate": 4, "frameCount": 8,
                    "pixelProgram": ["nodes": [["op": "x"], ["op": "y"], ["op": "time"]], "red": 0, "green": 1, "blue": 2]])], context)
            let videoClip = try #require(session.document.trackGraph.tracks.first { $0.kind == .visual }?.clips.first)

            // 2. Import real stereo music and narration WAVs via media.import.
            let musicURL = rootLease.url.appendingPathComponent("music.wav"), voiceURL = rootLease.url.appendingPathComponent("voice.wav")
            try writeTone(musicURL, amplitude: 0.5); try writeTone(voiceURL, amplitude: 0.25)
            let musicBytes = try Data(contentsOf: musicURL)
            context.toolCallID = "import-music"
            _ = try await call("studio.media", ["projectID": id.uuidString, "toolID": "media.import",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "source": ["workspacePath": "music.wav", "expectedSHA256": StudioToolOutput.hash(musicBytes)]])], context)
            let musicClip = try #require(session.document.trackGraph.tracks.filter { $0.kind == .audio }.flatMap(\.clips).first)
            context.toolCallID = "import-voice"
            _ = try await call("studio.media", ["projectID": id.uuidString, "toolID": "media.import",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "source": ["workspacePath": "voice.wav"]])], context)
            let voiceClip = try #require(session.document.trackGraph.tracks.filter { $0.kind == .audio }.flatMap(\.clips).first { $0.id != musicClip.id })

            // 3. Read-only assistant waveform observation of the actual decoded media asset.
            let sources = try await call("studio.run", ["projectID": id.uuidString, "action": "inspectAudio", "inputJSON": "{}"], context)
            #expect(sources["kind"] as? String == "sources")
            let rows = try #require(sources["sources"] as? [[String: Any]])
            let musicSource = try #require(rows.first { $0["title"] as? String == "music.wav" })
            let sourceID = try #require(musicSource["sourceID"] as? String)
            let observed = try await call("studio.run", ["projectID": id.uuidString, "action": "inspectAudio",
                "inputJSON": try encodeJSON(["sourceID": sourceID, "startSeconds": 0, "endSeconds": 0.4, "bins": 16])], context)
            let waveform = try #require(observed["audioObservation"] as? [String: Any])
            #expect(waveform["source"] is [String: Any])

            // 4. Assistant offline duck commits a real attenuated WAV product.
            context.toolCallID = "duck-music"
            let ducked = try await call("studio.media", ["projectID": id.uuidString, "toolID": "video.duck",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "objectID": musicClip.id.uuidString,
                    "property": voiceClip.id.uuidString, "dialogueDucking": ["reductionDB": 12, "thresholdDB": -38]])], context)
            let derivation = try #require(ducked["audioDerivation"] as? [String: Any])
            let outputAssetText = try #require(derivation["outputAssetID"] as? String)
            let outputAssetID = try #require(UUID(uuidString: outputAssetText))
            let duckedURL = try #require(session.resolvedAssets()[outputAssetID])
            let attenuated = try wavRMS(duckedURL)
            #expect(attenuated < 0.45 && attenuated > 0.05, "Ducked music should be measurably attenuated, got \(attenuated)")
            #expect(session.document.trackGraph.clip(id: musicClip.id)?.clip.assetID == outputAssetID)

            // 5. Assistant trim + managed undo/redo on the saved original.
            context.toolCallID = "trim-video"
            let trimmed = try await call("studio.media", ["projectID": id.uuidString, "toolID": "video.trim",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "objectID": videoClip.id.uuidString, "start": 0.25, "duration": 1.0])], context)
            let trimGroup = try #require(trimmed["groupID"] as? String)
            context.toolCallID = "undo-trim"
            _ = try await call("studio.run", ["projectID": id.uuidString, "action": "undo",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "groupID": trimGroup])], context)
            #expect(abs(session.document.trackGraph.clip(id: videoClip.id)!.clip.timelineRange.durationSeconds - 2.0) < 0.001)
            context.toolCallID = "redo-trim"
            _ = try await call("studio.run", ["projectID": id.uuidString, "action": "redo",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "groupID": trimGroup])], context)
            #expect(abs(session.document.trackGraph.clip(id: videoClip.id)!.clip.timelineRange.durationSeconds - 1.0) < 0.001)

            // 6. Multi-clip selection is fenced; compound-scoped speed edit with
            // expectedRevision succeeds (regression for scoped CAS rejection).
            let secondClip = try #require(session.document.trackGraph.clip(id: musicClip.id))
            session.toggleCompoundSelection(secondClip.clip, in: secondClip.track)
            let fenceOne = try StudioMediaObservation.media(session).selectionFence
            session.toggleCompoundSelection(videoClip, in: session.document.trackGraph.clip(id: videoClip.id)!.track)
            let fenceTwo = try StudioMediaObservation.media(session).selectionFence
            #expect(fenceOne != fenceTwo)
            context.toolCallID = "nest-video"
            let nested = try await call("studio.media", ["projectID": id.uuidString, "toolID": "video.nest",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "property": "create", "clipIDs": [videoClip.id.uuidString], "text": "Nested AV"])], context)
            let anchorID = try #require((nested["compound"] as? [String: Any])?["compoundID"] as? String)
            let anchorUUID = try #require(UUID(uuidString: anchorID))
            context.toolCallID = "compound-speed"
            _ = try await call("studio.media", ["projectID": id.uuidString, "toolID": "video.speed",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "compoundID": anchorID, "objectID": videoClip.id.uuidString, "number": 2])], context)
            #expect(try MediaPreparedCompounds.source(clipID: anchorUUID, in: session.document).trackGraph.clip(id: videoClip.id)?.clip.speed == 2)
            context.toolCallID = "refresh-compound"
            _ = try await call("studio.media", ["projectID": id.uuidString, "toolID": "video.nest",
                "inputJSON": try encodeJSON(["expectedRevision": revision(), "property": "refresh", "objectID": anchorID])], context)

            // 7. Cold reopen + real MP4 export read-back.
            let cold = try #require(try await MediaProjectStore(directory: session.root.appendingPathComponent("Projects")).loadProject(id: id))
            let prepared = try #require(cold.prepared)
            #expect(try MediaPreparedCompounds.source(clipID: anchorUUID, in: prepared).trackGraph.clip(id: videoClip.id)?.clip.speed == 2)
            #expect(try Data(contentsOf: musicURL) == musicBytes)
            context.toolCallID = "export-av"
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: "studio.run"))
            let exported = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: ["projectID": id.uuidString, "action": "exportMedia"]), context: context)
            let published = try #require(exported.outputFiles.first)
            guard case .verified(let mp4) = RunOutputSnapshotStore.verify(published) else { Issue.record("MP4 snapshot unverifiable"); return }
            let asset = AVURLAsset(url: mp4)
            let duration = try await asset.load(.duration).seconds
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            #expect(duration > 0.4 && !videoTracks.isEmpty)
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }
}
#endif
