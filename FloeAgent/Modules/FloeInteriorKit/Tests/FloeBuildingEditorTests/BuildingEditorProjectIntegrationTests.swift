// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import SwiftUI
import XCTest
import FloeCAD
import FloeInteriorCore
import FloeBuildingRecords
import FloeBuildingProject
import FloeBuildingWorkspace
import FloeBuildingUI
import FloeBuildingAssets
import FloeBuildingCAD
@testable import FloeBuildingEditor

@MainActor
final class BuildingEditorProjectIntegrationTests:XCTestCase {
    private enum Injected:Error {case publication}
    private final class FaultSwitch:@unchecked Sendable {
        private let lock=NSLock()
        private var point:BuildingProjectFaultPoint?
        func set(_ value:BuildingProjectFaultPoint?) {lock.lock();point=value;lock.unlock()}
        func visit(_ value:BuildingProjectFaultPoint) throws {
            lock.lock();let fail=point==value;lock.unlock()
            if fail{throw Injected.publication}
        }
    }
    private func fixture(configuration:BuildingProjectConfiguration = .default,
                         _ work:(BuildingEditorProjectSession,URL,URL) async throws->Void) async throws {
        let root=FileManager.default.temporaryDirectory.appendingPathComponent("InteriorEditor-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        let project=root.appendingPathComponent("Project",isDirectory:true),library=root.appendingPathComponent("Library",isDirectory:true)
        let session=try await BuildingEditorProjectSession.create(at:project,name:"Interior qualification",assetLibraryDirectory:library,
            repositoryConfiguration:configuration)
        do {
            try await work(session,project,library)
            if !session.closed{try await session.close()}
            try FileManager.default.removeItem(at:root)
        } catch {
            if !session.closed{try? await session.close(discardWorkingCopy:false)}
            // Preserve the failed fixture for diagnosis; no retry-to-green.
            throw error
        }
    }

    func testLockedMoveRequiresOriginalViewAndSingleTargetUntilLift() async throws {
        try await fixture { project, _, _ in
            let snapshot = try project.wallSnapshot()
            let floor = try XCTUnwrap(snapshot.storeys.first?.id)
            let size = CGSize(width: 600, height: 400), id = UUID()
            let base = WallViewport(centre: [2000, 1500], mmPerPoint: 10)
            let origin = PlanDragOrigin.move(id, project.mountID, floor, snapshot, true, base, size)
            let shift = CGSize(width: -50, height: 45)
            XCTAssertEqual(origin.travel(to: origin, translation: shift), SIMD2(-500, -450))
            let changed: [PlanDragOrigin] = [.cancelled, .pan,
                .move(UUID(), project.mountID, floor, snapshot, true, base, size),
                .move(id, project.mountID, floor, snapshot, true, base.panned(by: shift), size),
                .move(id, project.mountID, floor, snapshot, true, base, CGSize(width: 400, height: 600))]
            for end in changed {
                XCTAssertNil(origin.travel(to: end, translation: shift))
                XCTAssertNil(end.travel(to: origin, translation: shift))
            }
        }
    }

    func testActualRoomSourcesAndNativeIdentityReopenTogether() async throws {
        try await fixture {session,project,library in
            let initial=try await session.recordsSnapshot()
            let roomID=try await session.createRoomRecord(name:"Living",expectedRevision:initial.project.revision)
            let bytes=Data("Measured wall 4012 mm; sketch retained".utf8)
            let source=try await session.importSource(.init(kind:.note,title:"Site note",originalName:"site.txt",mediaType:"text/plain",data:bytes,roomIDs:[roomID]),
                expectedRevision:session.recordsRevision)
            try await session.createInitialRoom(recordsRoomID:roomID,widthMM:4000,depthMM:3000,heightMM:2700,wallThicknessMM:200)
            let nativeRoomID=try XCTUnwrap(session.state.roomLinks.first?.nativeRoomID)
            try await session.checkpoint()
            let identity=try XCTUnwrap(session.published?.identity)
            let generation=try XCTUnwrap(session.published?.generationID)
            try await session.close()
            let reopened=try await BuildingEditorProjectSession.open(at:project,assetLibraryDirectory:library)
            do {
                let metadata=try await reopened.recordsSnapshot()
                XCTAssertEqual(metadata.rooms.map(\.id),[roomID])
                XCTAssertEqual(reopened.state.roomLinks.first?.nativeRoomID,nativeRoomID)
                XCTAssertEqual(reopened.published?.generationID,generation)
                XCTAssertEqual(reopened.nativeDocument.savedIdentity.modelSHA256,identity.cadModelSHA256)
                let content=try await reopened.workspace.sourceContent(source.version.id,projectID:reopened.projectID)
                XCTAssertEqual(content.data,bytes)
                let model=try XCTUnwrap(reopened.cad.building())
                XCTAssertTrue(model.elements.contains{$0.id==nativeRoomID && $0.kind == .space})
                XCTAssertFalse(reopened.hasUnpublishedChanges)
                try await reopened.close()
            } catch {try? await reopened.close(discardWorkingCopy:false);throw error}
        }
    }

    func testContinuousSaveKeepsSameMountAndRecordsActor() async throws {
        try await fixture {session,_,_ in
            let directory=session.workingCopy.directoryURL,actor=session.workspace
            for name in ["Living","Kitchen"] {
                _=try await session.createRoomRecord(name:name,expectedRevision:session.recordsRevision)
                XCTAssertTrue(session.hasUnpublishedChanges)
                try await session.checkpoint()
                XCTAssertEqual(session.workingCopy.directoryURL,directory)
                XCTAssertTrue(session.workspace === actor)
                XCTAssertEqual(session.workingCopy.baseGenerationID,session.published?.generationID)
                XCTAssertFalse(session.hasUnpublishedChanges)
            }
            let metadata=try await session.recordsSnapshot()
            XCTAssertEqual(Set(metadata.rooms.map(\.name)),["Living","Kitchen"])
        }
    }

    func testExplicitRecoveryRestoresUnpublishedWorkingCopyWithoutPublishingIt() async throws {
        try await fixture {session,project,library in
            let publishedID=try XCTUnwrap(session.published?.generationID)
            let room=try await session.createRoomRecord(name:"Unpublished bedroom",expectedRevision:session.recordsRevision)
            try await session.createInitialRoom(recordsRoomID:room,widthMM:3600,depthMM:3100,heightMM:2700,wallThicknessMM:200)
            let copyID=session.workingCopy.workingCopyID
            try await session.close(discardWorkingCopy:false)
            let options=try await BuildingEditorProjectSession.recoveryOptions(at:project)
            XCTAssertTrue(options.workingCopies.contains{$0.id==copyID})
            let repository=try BuildingProjectRepository.open(at:project)
            XCTAssertEqual(try repository.currentGeneration()?.generationID,publishedID)
            let restored=try await BuildingEditorProjectSession.open(at:project,assetLibraryDirectory:library,choice:.workingCopy(copyID))
            do {
                XCTAssertTrue(restored.hasUnpublishedChanges)
                XCTAssertEqual(restored.workingCopy.workingCopyID,copyID)
                let metadata=try await restored.recordsSnapshot()
                XCTAssertEqual(metadata.rooms.first?.id,room)
                XCTAssertEqual(try repository.currentGeneration()?.generationID,publishedID)
                try await restored.checkpoint()
                XCTAssertNotEqual(try repository.currentGeneration()?.generationID,publishedID)
                try await restored.close()
            } catch {try? await restored.close(discardWorkingCopy:false);throw error}
        }
    }

    func testFailureBeforeManifestRetainsOldGenerationAndRetryableWorkingEdits() async throws {
        let fault=FaultSwitch()
        try await fixture(configuration:.init(faultHooks:.init{try fault.visit($0)})) {session,_,_ in
            let previous=try XCTUnwrap(session.published?.generationID)
            let directory=session.workingCopy.directoryURL
            _=try await session.createRoomRecord(name:"Preserved after failure",expectedRevision:session.recordsRevision)
            fault.set(.beforeManifestPublish)
            do{try await session.checkpoint();XCTFail("An injected pre-publication failure must fail")}catch{}
            XCTAssertEqual(try session.repository.currentGeneration()?.generationID,previous)
            XCTAssertEqual(session.workingCopy.directoryURL,directory)
            XCTAssertTrue(session.hasUnpublishedChanges)
            let metadata=try await session.recordsSnapshot()
            XCTAssertEqual(metadata.rooms.first?.name,"Preserved after failure")
            fault.set(nil)
            try await session.checkpoint()
            XCTAssertNotEqual(session.published?.generationID,previous)
            XCTAssertFalse(session.hasUnpublishedChanges)
        }
    }

    func testFailureAfterManifestAcknowledgesActualDurableSave() async throws {
        let fault=FaultSwitch()
        try await fixture(configuration:.init(faultHooks:.init{try fault.visit($0)})) {session,_,_ in
            let previous=try XCTUnwrap(session.published?.generationID)
            _=try await session.createRoomRecord(name:"Durable room",expectedRevision:session.recordsRevision)
            fault.set(.afterManifestPublish)
            try await session.checkpoint()
            XCTAssertNotEqual(session.published?.generationID,previous)
            XCTAssertEqual(try session.repository.currentGeneration()?.generationID,session.published?.generationID)
            XCTAssertEqual(session.workingCopy.baseGenerationID,session.published?.generationID)
            XCTAssertNotNil(session.publicationWarning)
            XCTAssertFalse(session.hasUnpublishedChanges)
            fault.set(nil)
        }
    }

    func testChooseOverlappingFurnitureThenMoveOnlySecondAndReopen() async throws {
        try await fixture { session, project, library in
            let records = try await session.recordsSnapshot()
            let room = try await session.createRoomRecord(name: "Living", expectedRevision: records.project.revision)
            try await session.createInitialRoom(recordsRoomID: room, widthMM: 4000, depthMM: 3200,
                                                heightMM: 2700, wallThicknessMM: 200)
            let workspace = try XCTUnwrap(session.furniture)
            session.selectFurnitureRoom(room)
            workspace.importStarter()
            await workspace.waitForIdle()
            XCTAssertNil(workspace.errorDetails)
            workspace.fitWidth = true
            workspace.widthText = "720"
            workspace.anchor = .bottomCenter
            workspace.yText = "1500"
            workspace.yawText = "0"
            for x in ["1300", "1660"] {
                workspace.xText = x
                workspace.place()
                await workspace.waitForIdle()
                XCTAssertNil(workspace.errorDetails)
            }
            let old = session.cad.manifest.furniture
            let pins = session.state.assetPins
            XCTAssertEqual(old.count, 2)
            let one = try XCTUnwrap(old.first), two = try XCTUnwrap(old.last)
            XCTAssertEqual(one.assetID, two.assetID)
            XCTAssertNotEqual(one.instanceID, two.instanceID)
            let before = try session.wallSnapshot()
            let floor = try XCTUnwrap(before.storeys.first?.id)
            let other = UUID(), mount = session.mountID
            func entry(_ item: FloeBuildingCADFurnitureBinding, _ n: Int, _ level: UUID) -> BuildingFurnitureSelection {
                .init(item: item, number: n, floor: level, snapshot: before, mount: mount, preferredWall: nil)
            }
            let first = entry(one, 1, floor), second = entry(two, 2, floor)
            let a = try XCTUnwrap(BuildingFurnitureFootprint(one)).center
            let b = try XCTUnwrap(BuildingFurnitureFootprint(two)).center
            let middle = (a + b) / 2
            let point = [middle.x, middle.y]
            let choices = BuildingFurnitureSelection.hits(at: point, on: floor, in: [first, second])
            XCTAssertEqual(choices.map(\.number), [1, 2])
            XCTAssertEqual(choices.map(\.id), old.map(\.instanceID))
            XCTAssertEqual(BuildingFurnitureSelection.hits(at: [a.x - 100, a.y], on: floor,
                                                            in: [first, second]).map(\.id), [one.instanceID])
            XCTAssertTrue(BuildingFurnitureSelection.hits(at: [-9000, -9000], on: floor, in: choices).isEmpty)
            XCTAssertTrue(BuildingFurnitureSelection.hits(at: point, on: nil, in: choices).isEmpty)
            XCTAssertEqual(BuildingFurnitureSelection.hits(at: point, on: floor,
                                                            in: [entry(two, 2, other), first]).map(\.id), [one.instanceID])
            let stacked = try two.repositioned(x: 1300, y: 1500, yaw: 0)
            let both = BuildingFurnitureSelection.hits(at: [a.x, a.y], on: floor, in: [first, entry(stacked, 2, floor)])
            XCTAssertEqual(both.map(\.id), [one.instanceID, two.instanceID])
            let rotated = try two.repositioned(x: 1660, y: 1500, yaw: 45)
            let box = try XCTUnwrap(BuildingFurnitureFootprint(rotated))
            let span = (box.halfDepth + box.halfWidth) / sqrt(2.0)
            let corner = [box.center.x + span * 0.95, box.center.y + span * 0.95]
            XCTAssertTrue(BuildingFurnitureSelection.hits(at: corner, on: floor, in: [entry(rotated, 2, floor)]).isEmpty)
            XCTAssertTrue(first.isCurrent(in: session, on: floor))
            XCTAssertFalse(first.isCurrent(in: session, on: other))
            XCTAssertFalse(entry(stacked, 2, floor).isCurrent(in: session, on: floor))
            XCTAssertEqual(session.cad.manifest.furniture, old)
            XCTAssertEqual(try session.wallSnapshot(), before)

            let selected = try XCTUnwrap(choices.first { $0.id == two.instanceID })
            XCTAssertTrue(selected.isCurrent(in: session, on: floor))
            try session.applyFurnitureMove(.absolute(x: 2700, y: 1500, yaw: 30), selection: selected)
            let moved = try XCTUnwrap(session.cad.manifest.furniture.last)
            XCTAssertEqual(moved.instanceID, two.instanceID)
            XCTAssertEqual(moved.placementInput.pose.planXMM, 2700)
            XCTAssertEqual(moved.placementInput.pose.yawDegrees, 30)
            XCTAssertEqual(moved.placementInput.roomID, two.placementInput.roomID)
            XCTAssertEqual(session.cad.manifest.furniture, [one, moved])
            XCTAssertFalse(selected.isCurrent(in: session, on: floor))
            XCTAssertFalse(first.isCurrent(in: session, on: floor))
            let changed = try session.wallSnapshot()
            _ = try session.undoWallChange(expectedChangeCount: changed.changeCount, expectedWallRevision: changed.wallRevision)
            XCTAssertEqual(session.cad.manifest.furniture, old)
            XCTAssertFalse(selected.isCurrent(in: session, on: floor))
            let undone = try session.wallSnapshot()
            _ = try session.redoWallChange(expectedChangeCount: undone.changeCount, expectedWallRevision: undone.wallRevision)
            XCTAssertEqual(session.cad.manifest.furniture, [one, moved])
            try await session.checkpoint()
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: project, assetLibraryDirectory: library)
            do {
                XCTAssertFalse(selected.isCurrent(in: reopened, on: floor))
                XCTAssertEqual(reopened.cad.manifest.furniture, [one, moved])
                XCTAssertEqual(reopened.state.assetPins, pins)
                for item in reopened.cad.manifest.furniture { try reopened.cad.validateFurnitureBinding(item) }
                try await reopened.close()
            } catch {
                try? await reopened.close(discardWorkingCopy: false)
                throw error
            }
        }
    }

    func testArmchairPlanMarkFromPinnedResourceAfterReopen() async throws {
        try await fixture { session, project, library in
            let furniture = try XCTUnwrap(session.furniture)
            furniture.importStarter()
            await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
            furniture.fitWidth = true
            furniture.widthText = "720"
            furniture.place()
            await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
            let saved = try XCTUnwrap(session.cad.manifest.furniture.first)
            try await session.checkpoint()
            try await session.close()

            let empty = library.deletingLastPathComponent().appendingPathComponent("EmptyLibrary")
            let reopened = try await BuildingEditorProjectSession.open(at: project, assetLibraryDirectory: empty)
            do {
                let item = try XCTUnwrap(reopened.cad.manifest.furniture.first)
                XCTAssertEqual(item, saved)
                try reopened.cad.validateFurnitureBinding(item)
                let before = try reopened.wallSnapshot()
                let generation = reopened.published?.generationID
                let center = CGPoint(x: 107, y: 203)
                let angles: [(Double, CGFloat, CGFloat)] = [
                    (0, 0, 1), (90, 1, 0), (180, 0, -1), (270, -1, 0),
                    (30, 0.5, 0.8660254037844386), (-45, -0.7071067811865476, 0.7071067811865476)
                ]
                for (yaw, forwardX, forwardY) in angles {
                    let pose = item.placementInput.pose
                    let turn = try item.repositioned(x: pose.planXMM, y: pose.planYMM, yaw: yaw)
                    let mark = try XCTUnwrap(BuildingWallPlanEditor.armchairMark(
                        turn, at: center, width: 100, depth: 110))
                    var points = [CGPoint]()
                    mark.forEach { element in
                        switch element {
                        case .move(let p):
                            XCTAssertTrue(points.count.isMultiple(of: 2))
                            points.append(p)
                        case .line(let p):
                            XCTAssertFalse(points.count.isMultiple(of: 2))
                            points.append(p)
                        default: XCTFail("Unexpected chair detail")
                        }
                    }
                    // Back and both arms, with no stroke across the front.
                    let expected: [(CGFloat, CGFloat)] = [
                        (-41, -45.1), (39, -45.1), (-42, -23.1), (-42, 30.8), (42, -23.1), (42, 30.8)
                    ]
                    XCTAssertEqual(points.count, expected.count)
                    for (p, local) in zip(points, expected) {
                        let dx = p.x - center.x, dy = p.y - center.y
                        XCTAssertEqual(dx * forwardY - dy * forwardX, local.0, accuracy: 0.0001)
                        XCTAssertEqual(dx * forwardX + dy * forwardY, local.1, accuracy: 0.0001)
                    }
                }
                XCTAssertNotNil(BuildingWallPlanEditor.armchairMark(item, at: center, width: 14, depth: 14))
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(item, at: center, width: 13.9, depth: 20))
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(item, at: center, width: 20, depth: 13.9))
                var other = item
                other.nativeImportVerified = false
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(other, at: center, width: 80, depth: 90))
                other = item
                other.assetVersion = "1.9.2"
                other.placementInput.assetVersion = other.assetVersion
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(other, at: center, width: 80, depth: 90))
                other = item
                other.assetID = "example.armchair"
                other.placementInput.assetID = other.assetID
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(other, at: center, width: 80, depth: 90))
                other = item
                other.placementInput.sourceSHA256 = String(repeating: "0", count: 64)
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(other, at: center, width: 80, depth: 90))
                other.sourceSHA256 = other.placementInput.sourceSHA256
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(other, at: center, width: 80, depth: 90))
                other = item
                other.placementInput.orientation = .rotation3x3([1, 0, 0, 0, 1, 0, 0, 0, 1])
                XCTAssertNil(BuildingWallPlanEditor.armchairMark(other, at: center, width: 80, depth: 90))
                XCTAssertEqual(reopened.cad.manifest.furniture, [saved])
                XCTAssertEqual(try reopened.wallSnapshot(), before)
                XCTAssertEqual(reopened.published?.generationID, generation)
                XCTAssertFalse(reopened.canUndoWallChange)
                try await reopened.close()
            } catch {
                try? await reopened.close(discardWorkingCopy: false)
                throw error
            }
        }
    }

    func testTwoRealFurnitureInstancesReopenWithPinnedResourcesWithoutCatalog() async throws {
        try await fixture {session,project,library in
            let furniture=try XCTUnwrap(session.furniture)
            furniture.importStarter();await furniture.waitForIdle();XCTAssertNil(furniture.errorDetails)
            furniture.place();await furniture.waitForIdle();XCTAssertNil(furniture.errorDetails)
            furniture.xText="1200";furniture.place();await furniture.waitForIdle();XCTAssertNil(furniture.errorDetails)
            XCTAssertEqual(session.cad.manifest.furniture.count,2)
            XCTAssertEqual(session.state.assetPins.count,1)
            try await session.checkpoint();try await session.close()
            try FileManager.default.removeItem(at:library)
            let reopened=try await BuildingEditorProjectSession.open(at:project,assetLibraryDirectory:library)
            do {
                XCTAssertEqual(reopened.cad.manifest.furniture.count,2)
                for binding in reopened.cad.manifest.furniture {try reopened.cad.validateFurnitureBinding(binding)}
                XCTAssertEqual(reopened.state.assetPins.count,1)
                try await reopened.close()
            } catch {try? await reopened.close(discardWorkingCopy:false);throw error}
        }
    }

    func testReturnWallRejectsCabinetCrossingWithoutChangingDrawingBindings() async throws {
        try await fixture { session, project, library in
            let recipe = InteriorResearchSamples.cabinet(bayCount: 3, shelvesPerBay: 3, includeFronts: true)
            let note = CabinetManualSheetNote(text: "Verify site dimensions", positionMM: .init(30, 25))
            let design = BuildingCabinetDesign(recipe: recipe, manualNotes: [note])
            _ = try await session.workspace.saveComponent(.cabinet, payload: JSONEncoder().encode(design),
                projectID: session.projectID, expectedRevision: session.recordsRevision)
            _ = try await session.recordsSnapshot()
            try await session.applyCabinet(.init(projectID: session.projectID, recordsRevision: session.recordsRevision,
                                                 cabinetRecipe: recipe, cabinetNotes: [note]))
            try await session.makeSheets(cabinetID: recipe.id)
            let cabinet = try XCTUnwrap(session.cad.manifest.cabinet(id: recipe.id))
            let sheet = try XCTUnwrap(session.cad.manifest.sheet(cabinetID: recipe.id))
            XCTAssertEqual(sheet.manualNotes, [note])
            XCTAssertFalse(sheet.annotationBindings.isEmpty)
            XCTAssertFalse(sheet.dimensionBindings.isEmpty)
            let panels = cabinet.panelBindings
            let x0 = try XCTUnwrap(panels.map { $0.worldBoundsMin[0] }.min()) - 800
            let x1 = try XCTUnwrap(panels.map { $0.worldBoundsMax[0] }.max()) + 100
            let y0 = try XCTUnwrap(panels.map { -$0.worldBoundsMax[2] }.min()) - 400
            let y1 = try XCTUnwrap(panels.map { -$0.worldBoundsMin[2] }.max()) + 400
            let p = [[x0,y0], [x1,y0], [x1,y1], [x0,y1]]
            let floor = try XCTUnwrap(session.wallSnapshot().storeys.first?.id)
            for i in 0..<4 {
                let s = try session.wallSnapshot()
                _ = try await session.applyWallCommand(.addWall(storeyID: floor, a: p[i], b: p[(i+1)%4],
                    thicknessMM: 200, heightMM: 2700, name: nil), expectedChangeCount: s.changeCount,
                    expectedWallRevision: s.wallRevision)
            }
            let model = try XCTUnwrap(session.nativeDocument.building())
            let wall = try XCTUnwrap(model.elements.first { $0.a == p[0] && $0.b == p[1] })
            let span = try XCTUnwrap(BuildingInsideSpan(wall, in: model, rooms: []))
            let token = try session.wallSnapshot()
            let panel = BuildingPlanSelection(wall: wall, openings: [], snapshot: token, selected: nil,
                                              insideSpan: span, mountID: session.mountID, model: model, rooms: [])
            var draft = BuildingPlanLength(wall: wall, span: span)
            draft.text = String(span.millimetres - 10)
            let undo = session.wallUndoRecords.count
            do {
                _ = try panel.preview(draft, in: session)
                XCTFail("Moving ten millimetres into a panel must fail")
            } catch BuildingPlanEdit.Problem.panelClearance {}
            do {
                try await session.applyPlanEdit(try XCTUnwrap(draft.edit(wallID: wall.id)), snapshot: token)
                XCTFail("No command path through a cabinet")
            } catch BuildingPlanEdit.Problem.panelClearance {}
            XCTAssertEqual(try session.wallSnapshot(), token)
            XCTAssertEqual(session.wallUndoRecords.count, undo)
            @MainActor func verifyDrawing(_ owner: BuildingEditorProjectSession) throws {
                let restored = try XCTUnwrap(owner.cad.manifest.sheet(cabinetID: recipe.id))
                XCTAssertEqual(restored.pageID, sheet.pageID)
                XCTAssertEqual(restored.viewIDs, sheet.viewIDs)
                XCTAssertEqual(restored.dimensionBindings, sheet.dimensionBindings)
                XCTAssertEqual(restored.annotationBindings, sheet.annotationBindings)
                XCTAssertEqual(restored.manualNotes, [note])
                XCTAssertEqual(owner.cad.manifest.cabinet(id: recipe.id), cabinet)
                try owner.cad.validateCabinetBinding(cabinet)
            }
            try verifyDrawing(session)
            draft.text = String(span.millimetres + 100)
            let preview = try panel.preview(draft, in: session)
            XCTAssertTrue(preview.separates)
            try await session.applyPlanEdit(preview.motion.edit, snapshot: token)
            try verifyDrawing(session)
            try await session.checkpoint()
            try await session.close()
            let reopened = try await BuildingEditorProjectSession.open(at: project, assetLibraryDirectory: library)
            do {
                try verifyDrawing(reopened)
                try await reopened.close()
            } catch { try? await reopened.close(discardWorkingCopy: false); throw error }
        }
    }

    func testGeneratedFilesAndManualNoteSurviveWholeProjectReopen() async throws {
        try await fixture {session,project,library in
            let recipe=InteriorResearchSamples.cabinet(bayCount:3,shelvesPerBay:3,includeFronts:true)
            let note=CabinetManualSheetNote(text:"Verify site dimensions",positionMM:.init(30,25))
            let design=BuildingCabinetDesign(recipe:recipe,manualNotes:[note])
            _=try await session.workspace.saveComponent(.cabinet,payload:JSONEncoder().encode(design),projectID:session.projectID,
                expectedRevision:session.recordsRevision)
            _=try await session.recordsSnapshot()
            try await session.applyCabinet(.init(projectID:session.projectID,recordsRevision:session.recordsRevision,cabinetRecipe:recipe,cabinetNotes:[note]))
            let drawingWorkspace=try XCTUnwrap(session.deliveries)
            drawingWorkspace.selectedCabinetID=recipe.id
            drawingWorkspace.makeSheets();await drawingWorkspace.waitForIdle()
            XCTAssertNil(drawingWorkspace.errorDetails)
            XCTAssertEqual(drawingWorkspace.projectPages.count,1,
                           "Generated project pages must appear without a second manual refresh")
            let (directory,receipt)=try await session.exportCabinet(cabinetID:recipe.id)
            XCTAssertTrue(directory.pathComponents.contains("Deliverables"))
            XCTAssertTrue(receipt.files.contains{$0.format=="pdf" && $0.verified})
            XCTAssertEqual(receipt.pages?.count,4)
            XCTAssertEqual(Set(receipt.files.filter{$0.format=="floecad-package"}.map(\.role)),["native-2d","native-3d"])
            XCTAssertGreaterThan(receipt.native2D?.entityCount ?? 0,0)
            let svg=try String(contentsOf:directory.appendingPathComponent("CabinetCombination.svg"),encoding:.utf8)
            XCTAssertTrue(svg.contains("Verify site dimensions"))
            let originalRecord=BuildingDeliveryRecord(id:try XCTUnwrap(UUID(uuidString:directory.lastPathComponent)),
                                                      directory:directory,receipt:receipt)
            var originalKeys:[String:String]=[:]
            for file in receipt.files where BuildingIndependentCADHandoff.kind(for:file) != nil {
                let request=try await BuildingIndependentCADHandoff.prepare(record:originalRecord,file:file,projectID:session.projectID)
                originalKeys[file.role]=request.idempotencyKey
            }
            try await session.checkpoint();try await session.close()
            let reopened=try await BuildingEditorProjectSession.open(at:project,assetLibraryDirectory:library)
            do {
                let delivery=try XCTUnwrap(reopened.deliveries)
                delivery.reload();await delivery.waitForIdle();XCTAssertNil(delivery.errorDetails)
                XCTAssertEqual(delivery.records.count,1)
                XCTAssertEqual(try reopened.projectDrawingPages().count,1)
                let record=try XCTUnwrap(delivery.records.first)
                XCTAssertTrue(record.receipt.files.allSatisfy{record.fileURL($0) != nil})
                XCTAssertEqual(reopened.cad.manifest.sheet(cabinetID:recipe.id)?.manualNotes,[note])
                let space=project.deletingLastPathComponent().appendingPathComponent("registered-space",isDirectory:true)
                try FileManager.default.createDirectory(at:space,withIntermediateDirectories:true)
                var registered:[String:URL]=[:]
                var kinds=Set<BuildingIndependentCADKind>()
                let panelCount=try CabinetBuilder.build(recipe).panels.count
                let register:@MainActor (BuildingIndependentCADHandoff) async throws->Void = { request in
                    XCTAssertEqual(request.sourceProjectID,reopened.projectID)
                    kinds.insert(request.kind)
                    guard registered[request.idempotencyKey]==nil else{return}
                    let target=space.appendingPathComponent(UUID().uuidString+".floecad",isDirectory:true)
                    try FileManager.default.copyItem(at:request.packageURL,to:target)
                    let stored=await FloeCADDocument.storedIdentity(at:target)
                    let identity=try XCTUnwrap(stored)
                    XCTAssertEqual(identity.contentSHA256,request.packageIdentity.contentSHA256)
                    let document=try await FloeCADDocument.open(at:target)
                    let summary=document.summary();document.close()
                    if request.kind == .twoD {
                        XCTAssertEqual(summary.bodyCount,0);XCTAssertGreaterThan(summary.sketchCount,0)
                    } else {XCTAssertEqual(summary.bodyCount,panelCount)}
                    registered[request.idempotencyKey]=target
                }
                let nativeFiles=record.receipt.files.filter{BuildingIndependentCADHandoff.kind(for:$0) != nil}
                XCTAssertEqual(nativeFiles.count,2)
                for file in nativeFiles {
                    delivery.registerIndependentProject(record:record,file:file,projectID:reopened.projectID,using:register)
                    await delivery.waitForIdle();XCTAssertNil(delivery.errorDetails)
                    let request=try await BuildingIndependentCADHandoff.prepare(record:record,file:file,projectID:reopened.projectID)
                    XCTAssertEqual(request.idempotencyKey,originalKeys[file.role])
                    XCTAssertNotEqual(request.packageURL.standardizedFileURL,
                                      directory.appendingPathComponent(file.relativePath).standardizedFileURL,
                                      "A new working mount must retain the same handoff identity")
                    try await register(request)
                }
                XCTAssertEqual(kinds,[.twoD,.threeD]);XCTAssertEqual(registered.count,2)
                var staleFile=try XCTUnwrap(nativeFiles.first)
                staleFile.sha256=String(repeating:"0",count:64)
                var staleReceipt=record.receipt;staleReceipt.files=[staleFile]
                let stale=BuildingDeliveryRecord(id:record.id,directory:record.directory,receipt:staleReceipt)
                do {
                    _=try await BuildingIndependentCADHandoff.prepare(record:stale,file:staleFile,projectID:reopened.projectID)
                    XCTFail("A receipt with the wrong native content identity must not reach Space")
                } catch BuildingProjectStateError.identityOrSchema {}
                let pdf=try XCTUnwrap(record.receipt.files.first{$0.format=="pdf"})
                delivery.registerIndependentProject(record:record,file:pdf,projectID:reopened.projectID,using:register)
                await delivery.waitForIdle();XCTAssertNotNil(delivery.errorDetails)
                XCTAssertEqual(registered.count,2,"Drawing files must not be registered as CAD projects")
                try await reopened.close()
            } catch {try? await reopened.close(discardWorkingCopy:false);throw error}
        }
    }

    func testLateAssistantMutationAfterCloseCannotRecreateDiscardedWork() async throws {
        try await fixture {session,_,_ in
            let directory=session.workingCopy.directoryURL
            try await session.close()
            do{_=try await session.createRoomRecord(name:"Late",expectedRevision:session.recordsRevision);XCTFail("Closed mount accepted a mutation")}
            catch BuildingEditorProjectError.closed {}
            XCTAssertFalse(FileManager.default.fileExists(atPath:directory.path))
        }
    }
    func testLinkedRoomRenamesPropagateAtCheckpointAndConflictsPreserveBothValues() async throws {
        try await fixture {session,_,_ in
            let room=try await session.createRoomRecord(name:"Living",expectedRevision:session.recordsRevision)
            try await session.createInitialRoom(recordsRoomID:room,widthMM:4000,depthMM:3000,heightMM:2700,wallThicknessMM:200)
            let link=try XCTUnwrap(session.state.roomLinks.first)
            _=try await session.workspace.renameRoom(room,name:"Lounge",projectID:session.projectID,expectedRevision:session.recordsRevision)
            _=try await session.recordsSnapshot();try await session.checkpoint(expectedRecordsRevision:session.recordsRevision)
            var model=try XCTUnwrap(session.cad.building())
            let index=try XCTUnwrap(model.elements.firstIndex{$0.id==link.nativeRoomID})
            XCTAssertEqual(model.elements[index].name,"Lounge")
            model.elements[index].name="Family"
            _=try await session.cad.applyBuilding(model,expectedChangeCount:session.nativeDocument.buildingChangeCount)
            try await session.checkpoint(expectedRecordsRevision:session.recordsRevision)
            var metadata=try await session.recordsSnapshot()
            XCTAssertEqual(metadata.rooms.first?.name,"Family")
            _=try await session.workspace.renameRoom(room,name:"Record choice",projectID:session.projectID,expectedRevision:metadata.project.revision)
            model=try XCTUnwrap(session.cad.building());model.elements[index].name="Model choice"
            _=try await session.cad.applyBuilding(model,expectedChangeCount:session.nativeDocument.buildingChangeCount)
            _=try await session.recordsSnapshot()
            do{try await session.checkpoint(expectedRecordsRevision:session.recordsRevision);XCTFail("Divergent names must not overwrite one another")}
            catch BuildingEditorProjectError.roomNameConflict(let id){XCTAssertEqual(id,room)}
            metadata=try await session.recordsSnapshot()
            XCTAssertEqual(metadata.rooms.first?.name,"Record choice")
            XCTAssertEqual(try session.cad.building()?.elements[index].name,"Model choice")
            try await session.useRecordedRoomName(room)
            try await session.checkpoint()
            XCTAssertEqual(try session.cad.building()?.elements[index].name,"Record choice")
        }
    }

    // Start with a persisted instance. Its original placement must not be present
    // in either undo stack when testing later moves through the advanced editor.
    private func savedBed(_ p: BuildingEditorProjectSession) async throws -> UUID {
        let snapshot = try p.wallSnapshot()
        let floor = try XCTUnwrap(snapshot.storeys.first?.id)
        try await p.createPresetRoom(.init(), floor: floor, name: "Room", finish: "wood-oak",
                                     chinese: false, mount: p.mountID, snapshot: snapshot)
        let workspace = try XCTUnwrap(p.furniture)
        let id = UUID()
        workspace.confirmPlan(.basic(.bed), id: id,
            pose: .init(planXMM: 2000, planYMM: 1500, floorElevationMM: 0,
                        elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter),
            room: nil, chinese: false, validate: {})
        await workspace.waitForIdle()
        XCTAssertEqual(workspace.completedPlacementID, id)
        try await p.checkpoint()
        try await p.reopenSavedMount()
        XCTAssertFalse(p.canUndoWallChange)
        XCTAssertFalse(p.canRedoWallChange)
        try checkBed(p, id, x: 2000)
        return id
    }

    private func checkBed(_ p: BuildingEditorProjectSession, _ id: UUID, x: Double) throws {
        let items = p.cad.manifest.furniture
        XCTAssertEqual(items.map(\.instanceID), [id])
        let bed = try XCTUnwrap(items.first)
        XCTAssertEqual(p.state.native.furniture, items)
        XCTAssertEqual(bed.placementInput.pose.planXMM, x, accuracy: 1e-6)
        XCTAssertEqual(bed.placementInput.pose.planYMM, 1500, accuracy: 1e-6)
        let footprint = try XCTUnwrap(BuildingFurnitureFootprint(bed))
        XCTAssertEqual(footprint.center.x, x, accuracy: 0.05)
        XCTAssertEqual(footprint.center.y, 1500, accuracy: 0.05)
        // Read back actual assembly transforms and the measured native envelope.
        try p.cad.validateFurnitureBinding(bed)
    }

    private func selectedBed(_ p: BuildingEditorProjectSession) throws -> BuildingFurnitureSelection {
        let snapshot = try p.wallSnapshot()
        let item = try XCTUnwrap(p.cad.manifest.furniture.first)
        return BuildingFurnitureSelection(item: item, number: 1,
            floor: try XCTUnwrap(snapshot.storeys.first?.id), snapshot: snapshot,
            mount: p.mountID, preferredWall: nil)
    }

    private func moveBed(_ p: BuildingEditorProjectSession, x: Double) throws {
        try p.applyFurnitureMove(.absolute(x: x, y: 1500, yaw: 0), selection: selectedBed(p))
    }

    private func failSavedOpen(_ p: BuildingEditorProjectSession) async throws {
        // Match the workbench's temporary Records close. A foreign entry invalidates
        // only the disposable fixture's generation inventory, leaving every file intact.
        try await p.workspace.close()
        let saved = try XCTUnwrap(p.published)
        let unexpected = saved.directoryURL.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: unexpected, options: .withoutOverwriting)
        do {
            try await p.reopenSavedMount()
            XCTFail("A generation with an unexpected entry was opened")
        } catch BuildingProjectError.generationCorrupted(let id, _) {
            XCTAssertEqual(id, saved.generationID)
        }
        try FileManager.default.removeItem(at: unexpected)
    }

    func testFailedReopenKeepsBothPlanStacksUntilSuccessfulSwap() async throws {
        try await fixture { p, _, _ in
            let id = try await savedBed(p)
            try moveBed(p, x: 2300)
            try moveBed(p, x: 2600)
            let last = try p.wallSnapshot()
            _ = try p.undoWallChange(expectedChangeCount: last.changeCount, expectedWallRevision: last.wallRevision)
            let before = try p.wallSnapshot(), mount = p.mountID, document = p.nativeDocument
            let model = try document.building(), directory = p.workingCopy.directoryURL
            let undo = p.wallUndoRecords, redo = p.wallRedoRecords, observed = p.lastObservedWallChangeCount
            let prior = p.state, workspace = try XCTUnwrap(p.furniture)
            XCTAssertEqual(undo.count, 1)
            XCTAssertEqual(redo.count, 1)
            try await failSavedOpen(p)
            XCTAssertEqual(p.mountID, mount)
            XCTAssertTrue(document === p.nativeDocument)
            XCTAssertTrue(p.furniture === workspace)
            XCTAssertFalse(document.isClosed)
            XCTAssertEqual(p.workingCopy.directoryURL, directory)
            XCTAssertEqual(p.wallUndoRecords, undo)
            XCTAssertEqual(p.wallRedoRecords, redo)
            XCTAssertEqual(p.lastObservedWallChangeCount, observed)
            XCTAssertEqual(p.state, prior)
            XCTAssertEqual(try p.wallSnapshot(), before)
            XCTAssertEqual(try document.building(), model)
            try checkBed(p, id, x: 2300)
            let back = try p.undoWallChange(expectedChangeCount: before.changeCount, expectedWallRevision: before.wallRevision)
            try checkBed(p, id, x: 2000)
            let again = try p.redoWallChange(expectedChangeCount: back.changeCount, expectedWallRevision: back.wallRevision)
            try checkBed(p, id, x: 2300)
            _ = try p.redoWallChange(expectedChangeCount: again.changeCount, expectedWallRevision: again.wallRevision)
            try checkBed(p, id, x: 2600)
            try await p.reopenSavedMount()
            XCTAssertNotEqual(p.mountID, mount)
            XCTAssertTrue(document.isClosed)
            XCTAssertFalse(p.canUndoWallChange)
            XCTAssertFalse(p.canRedoWallChange)
            XCTAssertNil(p.lastObservedWallChangeCount)
            XCTAssertTrue(p.movedFurnitureIDs.isEmpty)
            try checkBed(p, id, x: 2000)
        }
    }

    func testNativeUndoAfterFailedReopenPublishesMatchingFurniturePose() async throws {
        try await fixture { p, _, _ in
            let id = try await savedBed(p)
            try moveBed(p, x: 2250)
            try moveBed(p, x: 2500)
            try await failSavedOpen(p)
            XCTAssertTrue(p.nativeDocument.canUndo)
            p.nativeDocument.undo()
            // No intermediate wallSnapshot. Checkpoint itself must reconcile the move.
            try await p.checkpoint()
            try checkBed(p, id, x: 2250)
            XCTAssertTrue(p.canRedoWallChange)
            try await p.reopenSavedMount()
            try checkBed(p, id, x: 2250)
        }
    }

    func testUnmatchedNativeMovesCannotPublishAfterPlanHistoryExpires() async throws {
        try await fixture { p, _, _ in
            let id = try await savedBed(p)
            let baseline = try XCTUnwrap(p.published)
            let original = try XCTUnwrap(p.cad.manifest.furniture.first)
            try moveBed(p, x: 2250)
            try moveBed(p, x: 2500)
            let moved = try XCTUnwrap(p.cad.manifest.furniture.first)
            p.nativeDocument.undo()
            p.nativeDocument.undo()
            try p.cad.validateFurnitureBinding(original)
            XCTAssertThrowsError(try p.cad.validateFurnitureBinding(moved))
            _ = try p.wallSnapshot()
            XCTAssertFalse(p.canUndoWallChange)
            XCTAssertFalse(p.canRedoWallChange)
            do {
                try await p.checkpoint()
                XCTFail("Saved a stale pose after two native undos")
            } catch BuildingEditorProjectError.furniturePoseConflict {}
            XCTAssertEqual(p.published?.generationID, baseline.generationID)
            XCTAssertEqual(try p.repository.currentGeneration()?.generationID, baseline.generationID)
            XCTAssertEqual(p.cad.manifest.furniture, [moved])
            XCTAssertTrue(p.hasUnpublishedChanges)
            XCTAssertTrue(p.nativeDocument.canRedo)
            p.nativeDocument.redo()
            p.nativeDocument.redo()
            try checkBed(p, id, x: 2500)
            try await p.checkpoint()
            try await p.reopenSavedMount()
            try checkBed(p, id, x: 2500)
        }
    }

    func testRemovedMovedFurnitureDoesNotBlockCheckpointOrLosePin() async throws {
        try await fixture { p, _, _ in
            let id = try await savedBed(p)
            let pins = p.state.assetPins
            XCTAssertFalse(pins.isEmpty)
            try moveBed(p, x: 2250)
            try p.removeFurniture(selection: selectedBed(p))
            XCTAssertTrue(p.movedFurnitureIDs.contains(id))
            XCTAssertTrue(p.cad.manifest.furniture.isEmpty)
            try await p.checkpoint()
            try await p.reopenSavedMount()
            XCTAssertTrue(p.cad.manifest.furniture.isEmpty)
            XCTAssertTrue(p.state.native.furniture.isEmpty)
            XCTAssertEqual(p.state.assetPins, pins)
        }
    }

    func testOldAssistantContextCannotFollowReopenedMountAndOldRevisionCannotHideDirtyWork() async throws {
        try await fixture {session,_,_ in
            let old=session.assistantContext(),oldDirectory=session.workingCopy.directoryURL
            let oldDocument=try old.nativeDocument
            let baseline=session.recordsRevision
            _=try await old.createRoomRecord(name:"Unpublished",expectedRevision:baseline)
            let currentRevision=session.recordsRevision
            session.noteRecordsRevision(projectID:session.projectID,revision:baseline)
            XCTAssertEqual(session.recordsRevision,currentRevision)
            XCTAssertTrue(session.hasUnpublishedChanges)
            try await session.reopenSavedMount()
            XCTAssertTrue(oldDocument.isClosed)
            XCTAssertFalse(FileManager.default.fileExists(atPath:oldDirectory.path))
            do{_=try await old.createRoomRecord(name:"Late old assistant",expectedRevision:baseline);XCTFail("Retired context followed a replacement mount")}
            catch BuildingEditorProjectError.closed {}
            do{_=try old.nativeDocument;XCTFail("Retired context exposed a replacement CAD document")}
            catch BuildingEditorProjectError.closed {}
            let fresh=session.assistantContext()
            let initial=try await fresh.recordsSnapshot()
            XCTAssertTrue(initial.rooms.isEmpty)
            _=try await fresh.createRoomRecord(name:"New mount",expectedRevision:initial.project.revision)
            let metadata=try await fresh.recordsSnapshot()
            XCTAssertEqual(metadata.rooms.map(\.name),["New mount"])
        }
    }
    func testOneApartmentWorkflowPublishesRoomsSourcesFurnitureCabinetAndDeliverablesTogether() async throws {
        try await fixture {session,project,library in
            let room=try await session.createRoomRecord(name:"Living",expectedRevision:session.recordsRevision)
            let original=Data("Site sketch: living room, measured wall 4012 mm".utf8)
            let imported=try await session.importSource(.init(kind:.sketch,title:"Site sketch notes",originalName:"site-sketch.txt",mediaType:"text/plain",data:original,roomIDs:[room]),expectedRevision:session.recordsRevision)
            try await session.createInitialRoom(recordsRoomID:room,widthMM:4000,depthMM:3000,heightMM:2700,wallThicknessMM:200)
            session.selectFurnitureRoom(room)
            let furniture=try XCTUnwrap(session.furniture)
            furniture.importStarter();await furniture.waitForIdle();XCTAssertNil(furniture.errorDetails)
            furniture.xText="1000";furniture.yText="1000";furniture.place();await furniture.waitForIdle()
            XCTAssertNil(furniture.errorDetails)
            let recipe=InteriorResearchSamples.cabinet(bayCount:3,shelvesPerBay:3,includeFronts:true)
            try await session.applyCabinet(.init(projectID:session.projectID,recordsRevision:session.recordsRevision,selectedRoomID:room,cabinetRecipe:recipe))
            try await session.makeSheets(cabinetID:recipe.id)
            let (_,receipt)=try await session.exportCabinet(cabinetID:recipe.id)
            XCTAssertEqual(receipt.pages?.count,4)
            XCTAssertEqual(receipt.files.count,14)
            XCTAssertGreaterThan(receipt.native2D?.entityCount ?? 0,0)
            try await session.checkpoint()
            let generation=try XCTUnwrap(session.published?.generationID)
            try await session.close()
            try FileManager.default.removeItem(at:library)
            let restored=try await BuildingEditorProjectSession.open(at:project,assetLibraryDirectory:library)
            do {
                XCTAssertEqual(restored.published?.generationID,generation)
                let records=try await restored.recordsSnapshot()
                XCTAssertEqual(records.rooms.map(\.id),[room])
                let content=try await restored.sourceContent(imported.version.id)
                XCTAssertEqual(content.data,original)
                XCTAssertEqual(restored.cad.manifest.cabinets.first?.panelBindings.count,19)
                XCTAssertEqual(restored.cad.manifest.sheets.first?.detailSheets?.count,3)
                let placed=try XCTUnwrap(restored.cad.manifest.furniture.first)
                XCTAssertEqual(placed.placementInput.roomID,restored.state.roomLinks.first?.nativeRoomID)
                try restored.cad.validateFurnitureBinding(placed)
                let outputs=try XCTUnwrap(restored.deliveries)
                outputs.reload();await outputs.waitForIdle();XCTAssertNil(outputs.errorDetails)
                XCTAssertEqual(outputs.records.first?.receipt.files.count,14)
                XCTAssertFalse(restored.hasUnpublishedChanges)
                try await restored.close()
            } catch {try? await restored.close(discardWorkingCopy:false);throw error}
        }
    }
}

final class WallPlanNavigationTests: XCTestCase {
    private let size = CGSize(width: 600, height: 400)
    private let base = WallViewport(centre: [1000, 2000], mmPerPoint: 10)

    func testOffCentreGrabKeepsOffsetUpToLiftAndSecondFingerTakesOver() {
        let view = WallViewport(centre: [2000, 1500], mmPerPoint: 10)
        let plan = WallPlanProjection(size: size, centre: view.centre, mmPerPoint: view.mmPerPoint)
        let centre = SIMD2<Double>(3200, 1950)
        for offset in [-600.0, 600.0] {
            let start = plan.screen([centre.x + offset, centre.y])
            let lift = plan.screen([2700 + offset, 1500])
            let shift = CGSize(width: lift.x - start.x, height: lift.y - start.y)
            XCTAssertEqual(centre + view.planDelta(shift), SIMD2(2700, 1500))
            var fingers = WallPlanNavigation<Int>()
            _ = fingers.update([(1, start, true)], base: view, size: size)
            XCTAssertFalse(fingers.navigating)
            _ = fingers.update([(1, lift, false), (2, start, true)], base: view, size: size)
            XCTAssertTrue(fingers.navigating)
            _ = fingers.update([(2, lift, false)], base: view, size: size)
            XCTAssertTrue(fingers.navigating)
        }
    }

    func testPanAndZoomKeepThePlanPointUnderTheMidpoint() throws {
        var contacts = WallPlanNavigation<Int>()
        XCTAssertNil(contacts.update([(1, .init(x: 80, y: 120), true)], base: base, size: size))
        XCTAssertFalse(contacts.navigating)
        XCTAssertNil(contacts.update([(2, .init(x: 280, y: 120), true)], base: base, size: size))
        XCTAssertTrue(contacts.navigating)
        let moved = try XCTUnwrap(contacts.update([(1, .init(x: 130, y: 100), true),
                                                   (2, .init(x: 330, y: 100), true)], base: base, size: size))
        XCTAssertEqual(moved, WallViewport(centre: [500, 1800], mmPerPoint: 10))
        let zoom = try XCTUnwrap(contacts.update([(2, .init(x: 430, y: 100), true),
                                                  (1, .init(x: 30, y: 100), true)], base: moved, size: size))
        XCTAssertEqual(zoom.mmPerPoint, 5)
        let before = WallPlanProjection(size: size, centre: base.centre, mmPerPoint: base.mmPerPoint)
        let after = WallPlanProjection(size: size, centre: zoom.centre, mmPerPoint: zoom.mmPerPoint)
        XCTAssertEqual(before.plan(.init(x: 180, y: 120)), after.plan(.init(x: 230, y: 100)))
        XCTAssertEqual(contacts.update([(1, .init(x: 80, y: 120), true),
                                        (2, .init(x: 280, y: 120), true)], base: zoom, size: size), base)
    }

    func testLastFingerCannotBecomeANewEdit() {
        var contacts = WallPlanNavigation<Int>()
        _ = contacts.update([(1, .zero, true), (2, .init(x: 80, y: 0), true)], base: base, size: size)
        XCTAssertNil(contacts.update([(2, .zero, false)], base: base, size: size))
        XCTAssertNil(contacts.update([(1, .init(x: 600, y: 50), true)], base: base, size: size))
        XCTAssertTrue(contacts.navigating)
        XCTAssertNil(contacts.update([(1, .zero, false)], base: base, size: size))
        XCTAssertTrue(contacts.navigating)
        contacts = .init()
        _ = contacts.update([(3, .zero, true)], base: base, size: size)
        XCTAssertFalse(contacts.navigating)
    }

    func testReanchorOnReplacementAndResize() {
        var contacts = WallPlanNavigation<Int>()
        _ = contacts.update([(1, .zero, true), (2, .init(x: 80, y: 0), true)], base: base, size: size)
        XCTAssertNil(contacts.update([(3, .init(x: 300, y: 0), true)], base: base, size: size))
        XCTAssertNil(contacts.update([(2, .zero, false)], base: base, size: size))
        XCTAssertNil(contacts.update([(1, .zero, true)], base: base, size: .zero))
        XCTAssertNil(contacts.update([(1, .zero, true)], base: base, size: size))
        XCTAssertNil(contacts.update([(1, .zero, true)], base: base, size: .init(width: 400, height: 600)))
        XCTAssertTrue(contacts.navigating)
    }
}
#endif
