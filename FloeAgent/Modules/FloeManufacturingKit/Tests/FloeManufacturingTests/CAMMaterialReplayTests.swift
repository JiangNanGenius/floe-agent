import XCTest
@testable import FloeManufacturingCore

final class CAMMaterialReplayTests:XCTestCase {
    func testTurningProgressiveRemovalAndRewindMatchTheExecutionResult() throws {
        let study = ManufacturingStudy.cuttingSpeedExample()
        let artifact = try NativeManufacturingEngine().compute(study,control:.init())
        let program = try CAMPreviewProgram(source:.study(study,artifact))
        let initial = try program.frame(at:0)
        let middle = try program.frame(at:program.extent*0.4)
        let later = try program.frame(at:program.extent*0.7)
        let end = try program.frame(at:program.extent)
        XCTAssertTrue(initial.progressiveMaterial)
        XCTAssertGreaterThan(try XCTUnwrap(initial.remainingMM3),try XCTUnwrap(middle.remainingMM3))
        XCTAssertGreaterThan(try XCTUnwrap(middle.remainingMM3),try XCTUnwrap(later.remainingMM3))
        XCTAssertEqual(try XCTUnwrap(end.remainingMM3),artifact.result.remainingMM3,accuracy:1e-8)
        let rewind = try program.frame(at:program.extent*0.4)
        XCTAssertEqual(rewind.remainingMM3,middle.remainingMM3)
        XCTAssertEqual(rewind.scene.bodies.first { $0.role == "stock" }?.shape.vertices,middle.scene.bodies.first { $0.role == "stock" }?.shape.vertices)
        XCTAssertEqual(middle.materialResolutionMM,study.stock.resolutionMM)
    }
    func testMillingAndTurnMillEndStatesMatchRealNativeOccupancy() throws {
        for study in [ManufacturingStudy.featureCAM(),.shaft(milled:true),.fiveAxis(),.selectedTurning(),.turnMillCAM()] {
            let artifact = try NativeManufacturingEngine().compute(study,control:.init())
            let program = try CAMPreviewProgram(source:.study(study,artifact))
            let frame = try program.frame(at:program.extent)
            XCTAssertTrue(frame.progressiveMaterial,study.name)
            XCTAssertEqual(try XCTUnwrap(frame.remainingMM3),artifact.result.remainingMM3,accuracy:1e-8,study.name)
        }
    }
    func testPartialCutMaterialAndTCPUseTheSameSourceSegment() throws {
        let study = ManufacturingStudy.featureCAM()
        let artifact = try NativeManufacturingEngine().compute(study,control:.init())
        let program = try CAMPreviewProgram(source:.study(study,artifact))
        let path = try XCTUnwrap(program.paths.first { $0.kind == "cam-cut" && ($0.end ?? 0)>($0.start ?? 0) })
        let a = try XCTUnwrap(path.start),b = try XCTUnwrap(path.end)
        let before = try program.frame(at:a),half = try program.frame(at:(a+b)/2),after = try program.frame(at:b)
        XCTAssertLessThanOrEqual(try XCTUnwrap(half.remainingMM3),try XCTUnwrap(before.remainingMM3))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(half.remainingMM3),try XCTUnwrap(after.remainingMM3))
        let timeline = try XCTUnwrap(artifact.result.cuttingTimeline)
        XCTAssertEqual(half.tools.first?.tipMM,try timeline.sample(atSeconds:(a+b)/2).pointMM)
        let cancelled = ComputationControl();cancelled.cancel()
        XCTAssertThrowsError(try program.frame(at:(a+b)/2,control:cancelled))
    }
    func testRoundAndRhombicInsertsRetainTheirGeometryAndFlatCaps() throws {
        var study = ManufacturingStudy.selectedTurning()
        for shape in ["R","D","C","V"] {
            study.turningSetup?.insertShape = shape
            study.turningSetup?.insertRotationDegrees = 23
            let artifact = try NativeManufacturingEngine().compute(study,control:.init())
            let receipt = try XCTUnwrap(artifact.result.turningSetupReceipt)
            let outline = receipt.toolProfile
            let mesh = try XCTUnwrap(ManufacturingDisplaySurface.extrudedOutline(outline,bottom:-1,top:0))
            XCTAssertTrue(mesh.vertices.allSatisfy { vertex in outline.contains { abs($0[0]-vertex[0])<1e-8 && abs($0[1]-vertex[2])<1e-8 } })
            let capNormals = zip(mesh.vertices,mesh.normals).filter { abs(abs($0.1[1])-1)<1e-9 }
            XCTAssertGreaterThan(capNormals.count,0)
            if shape == "R" {
                let a = 23*Double.pi/180,center = [-sin(a)*receipt.applied.insertEdgeLengthMM/2,cos(a)*receipt.applied.insertEdgeLengthMM/2]
                for point in outline { XCTAssertEqual(hypot(point[0]-center[0],point[1]-center[1]),receipt.applied.insertEdgeLengthMM/2,accuracy:1e-5) }
            } else { XCTAssertEqual(Set(outline.map { $0.map { String(format:"%.5f",$0) }.joined(separator:",") }).count,4) }
        }
    }
    func testSlowFramesRespectShortMovesAndStopAtSelectedLimit() throws {
        let study = ManufacturingStudy.featureCAM()
        let result = try NativeManufacturingEngine().compute(study,control:.init())
        let program = try CAMPreviewProgram(source:.study(study,result))
        let full = 0.0...program.extent
        XCTAssertLessThanOrEqual(program.playbackPosition(from:0,elapsed:1.84,speed:20,within:full),1)
        let retract = try XCTUnwrap(program.paths.first { $0.kind == "cam-retract" && ($0.end ?? 0) > ($0.start ?? 0) })
        let a = try XCTUnwrap(retract.start), b = try XCTUnwrap(retract.end)
        let middle = program.playbackPosition(from:a,elapsed:1.84,speed:20,within:full)
        XCTAssertGreaterThan(middle,a)
        XCTAssertLessThan(middle,b)
        let before = try program.frame(at:a), during = try program.frame(at:middle)
        XCTAssertEqual(before.remainingMM3,during.remainingMM3)
        XCTAssertEqual(before.scene.bodies.first { $0.role == "stock" }?.geometryKey,
                       during.scene.bodies.first { $0.role == "stock" }?.geometryKey)
        XCTAssertNotEqual(before.tools.first?.tipMM,during.tools.first?.tipMM)
        XCTAssertEqual(program.playbackPosition(from:a,elapsed:0,speed:20,within:full),a)
        XCTAssertEqual(program.playbackPosition(from:a,elapsed:1.8,speed:20,within:a...middle),middle)
    }

    func testSelectedPocketEndUsesOneSceneBeforeDrillChange() throws {
        let study = ManufacturingStudy.featureCAM()
        let artifact = try NativeManufacturingEngine().compute(study,control:.init())
        let program = try CAMPreviewProgram(source:.study(study,artifact))
        let pocket = try XCTUnwrap(program.chapters.first { $0.id == "study:pocket-1" })
        let end = try XCTUnwrap(pocket.end)
        let whole = try program.frame(at:end)
        let selected = try program.frame(at:end,endingChapterID:pocket.id)
        let left = try program.frame(at:end.nextDown)
        XCTAssertEqual(selected.position,end)
        XCTAssertEqual(selected.scene.seconds,end)
        XCTAssertEqual(selected.activeChapterIDs,[pocket.id])
        XCTAssertEqual(selected.tools.first?.definition?.id,"mill-4")
        XCTAssertEqual(whole.tools.first?.definition?.id,"drill-2")
        XCTAssertEqual(selected.tools.first?.tipMM,left.tools.first?.tipMM)
        XCTAssertEqual(selected.machine?.gaugeLengthMM,left.machine?.gaugeLengthMM)
        XCTAssertEqual(selected.collisions,left.collisions)
        XCTAssertEqual(selected.remainingMM3,left.remainingMM3)
        XCTAssertEqual(selected.scene.bodies.first { $0.role == "stock" }?.shape.vertices,
                       left.scene.bodies.first { $0.role == "stock" }?.shape.vertices)
    }

    func testRecordedACToolAndRotaryJointsDoNotLeadNativeStock() throws {
        let study = ManufacturingStudy.fiveAxis()
        let artifact = try NativeManufacturingEngine().compute(study,control:.init())
        let program = try CAMPreviewProgram(source:.study(study,artifact))
        let poses = try XCTUnwrap(artifact.result.acPoses)
        let second = try XCTUnwrap(program.boundaries.first { $0 > 0 })
        let initial = try program.frame(at:0)
        let before = try program.frame(at:second/2)
        let next = try program.frame(at:second)
        XCTAssertEqual(before.tools.first?.tipMM,poses[0].tipMM)
        XCTAssertEqual(before.tools.first?.axis,poses[0].axis)
        XCTAssertEqual(before.machine?.joints,poses[0].joints)
        XCTAssertEqual(before.remainingMM3,initial.remainingMM3)
        XCTAssertEqual(next.tools.first?.tipMM,poses[1].tipMM)
        XCTAssertEqual(next.machine?.joints,poses[1].joints)
    }

    func testHolderInterferenceSurvivesSeekingAndNeverBecomesCuttingContact() throws {
        let study = ManufacturingStudy.holderInterference()
        let artifact = try NativeManufacturingEngine().compute(study,control:.init())
        let program = try CAMPreviewProgram(source:.study(study,artifact))
        let end = try program.frame(at:program.extent)
        XCTAssertTrue(end.collisions.contains { $0.toolPart == "holder" && $0.state == "intersecting" })
        XCTAssertFalse(end.collisions.contains { $0.toolPart == "cutter" && $0.state == "intersecting" })
        let rewind = try program.frame(at:0)
        XCTAssertFalse(rewind.collisions.contains { $0.toolPart == "holder" && $0.state == "intersecting" })
        let replay = try program.frame(at:program.extent)
        XCTAssertEqual(replay.collisions,end.collisions)
        XCTAssertEqual(try XCTUnwrap(replay.remainingMM3),artifact.result.remainingMM3,accuracy:1e-8)
    }
}

extension CAMMaterialReplayTests {
    func testRapidAgainstStockReportsContactWithoutRemovingMaterial() throws {
        let study = ManufacturingStudy.featureCAM()
        let artifact = try NativeManufacturingEngine().compute(study,control:.init())
        // Synthetic test-only travel into the blank. The saved study, path
        // and NC are never mutated. Query the native prefix, not the end.
        func prefix(_ kind: String) throws -> CAMMaterialReplay.Reply {
            let path = ManufacturingResult.Path(kind:kind,points:[[0,0,11],[0,0,5]],
                toolID:"mill-4",toolAxes:[[0,0,1],[0,0,1]])
            let replay = CAMMaterialReplay(study:study,artifact:artifact,paths:[path],initialStock:nil)
            return try replay.snapshot(.init(pathIndex:0,pointIndex:0,fraction:0.8),control:.init())
        }
        let rapid = try prefix("cam-rapid")
        let plunge = try prefix("cam-plunge")
        XCTAssertEqual(rapid.stockState.occupiedIndices,rapid.checkpointState.occupiedIndices)
        XCTAssertTrue(rapid.collisions.contains {
            $0.toolPart == "cutter" && $0.targetKind == "stock" && $0.state == "intersecting"
        })
        XCTAssertLessThan(plunge.stockState.remainingMM3,rapid.stockState.remainingMM3)
        XCTAssertFalse(plunge.collisions.contains {
            $0.toolPart == "cutter" && $0.targetKind == "stock" && $0.state == "intersecting"
        })
    }
}

#if canImport(UIKit)
@testable import FloeManufacturingUI

@MainActor
final class CAMPlaybackRaceTests: XCTestCase {
    private enum WaitError: Error { case timedOut }
    private func waitFor(_ ready: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by:.seconds(15))
        while !ready() {
            guard clock.now < deadline else { throw WaitError.timedOut }
            try await clock.sleep(for:.milliseconds(2))
        }
    }
    private func movingPlayer() async throws -> CAMPreviewModel {
        var study = ManufacturingStudy.featureCAM()
        study.stock.resolutionMM = 0.5
        let source = study
        let artifact = try await Task.detached {
            try NativeManufacturingEngine().compute(source,control:.init())
        }.value
        let player = CAMPreviewModel(source:.study(source,artifact),
                                     directory:FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        player.requestInline(position:0.25,play:false,speed:20)
        do {
            try await waitFor { !player.preparing && !player.rendering && player.frame != nil }
            player.play()
            try await waitFor { player.playing && player.rendering }
            return player
        } catch {
            player.close(persistCursor:false)
            throw error
        }
    }
    func testPausingWhileNativeFrameIsRenderingKeepsLastDisplayedScene() async throws {
        let player = try await movingPlayer()
        defer { player.close(persistCursor:false) }
        XCTAssertTrue(player.rendering)
        let previous = try XCTUnwrap(player.frame)
        player.stop()
        try await waitFor { !player.rendering }
        try await Task.sleep(for:.milliseconds(100))
        XCTAssertFalse(player.playing)
        XCTAssertEqual(player.frame?.livePlayback,false)
        XCTAssertEqual(player.frame?.position,previous.position)
        XCTAssertEqual(player.settings.position,previous.position)
        XCTAssertEqual(player.frame?.remainingMM3,previous.remainingMM3)
        XCTAssertEqual(player.frame?.tools.first?.tipMM,previous.tools.first?.tipMM)
        XCTAssertEqual(player.frame?.collisions,previous.collisions)
    }
    func testDraggingBeatsPendingTickAndLastManualSeekWins() async throws {
        let player = try await movingPlayer()
        defer { player.close(persistCursor:false) }
        let program = try XCTUnwrap(player.program)
        let target = program.extent * 0.37
        player.scrub(program.extent * 0.92)
        player.scrub(program.extent * 0.08)
        player.scrub(target)
        try await waitFor { !player.rendering }
        try await Task.sleep(for:.milliseconds(100))
        let expected = try await Task.detached { try program.frame(at:target) }.value
        XCTAssertFalse(player.playing)
        XCTAssertEqual(player.settings.position,target)
        XCTAssertEqual(player.frame?.position,target)
        XCTAssertEqual(player.frame?.tools.first?.tipMM,expected.tools.first?.tipMM)
        XCTAssertEqual(player.frame?.remainingMM3,expected.remainingMM3)
        XCTAssertEqual(player.frame?.collisions,expected.collisions)
    }
}
#endif
