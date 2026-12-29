// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import XCTest
import FloeCAD
import FloeInteriorCore
import FloeBuildingUI
import FloeBuildingWorkspace
import FloeBuildingCAD
@testable import FloeBuildingEditor

final class CabinetPositionNumberTests: XCTestCase {
    func testLiftUsesWorkbenchDecimalSeparatorWithoutGrouping() throws {
        for identifier in ["zh_CN", "en_US"] {
            let locale = Locale(identifier: identifier)
            XCTAssertNil(CabinetPositionNumbers("0", "0", "1,200", "90", locale: locale))
            XCTAssertNil(CabinetPositionNumbers("2,000", "0", "0", "90", locale: locale))
            XCTAssertNil(CabinetPositionNumbers("0", "0", "-1", "90", locale: locale))
            XCTAssertNil(CabinetPositionNumbers("0", "0", "0", "90°", locale: locale))
            let pose = try XCTUnwrap(CabinetPositionNumbers("-10", "20", "1200.5", "90", locale: locale))
            XCTAssertEqual(pose.lift, 1200.5)
            XCTAssertGreaterThan(pose.lift + 2000, 2700)
        }
        let decimalComma = Locale(identifier: "de_DE")
        let pose = try XCTUnwrap(CabinetPositionNumbers("-0,5", "25.5", "12,5", "90", locale: decimalComma))
        XCTAssertEqual([pose.x, pose.y, pose.lift, pose.yaw], [-0.5, 25.5, 12.5, 90])
        XCTAssertNil(CabinetPositionNumbers("0", "0", "1.200,5", "90", locale: decimalComma))
    }
}

@MainActor final class BuildingCabinetPositionTests: XCTestCase {
    typealias Pose = FloeBuildingCADCabinetPlacement
    typealias Project = BuildingEditorProjectSession

    private func room(openings: Bool = true, _ work: (Project, BuildingWorkbenchCheckpoint, Pose) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let p = try await Project.create(at: root.appendingPathComponent("Plan"), name: "Cabinet",
                                         assetLibraryDirectory: root.appendingPathComponent("Library"))
        do {
            let token = try p.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
            try await p.createPresetRoom(.init(openings: openings), floor: floor, name: "Room", finish: "wood-oak",
                                         chinese: false, mount: p.mountID, snapshot: token)
            let native = try XCTUnwrap(p.nativeDocument.building())
            let room = try XCTUnwrap(native.elements.first { $0.kind == .space })
            let note = CabinetManualSheetNote(text: "Keep this note", positionMM: .init(32, 30))
            let design = BuildingCabinetDesign(recipe: InteriorResearchSamples.cabinet(), manualNotes: [note])
            _ = try await p.workspace.saveComponent(.cabinet, payload: JSONEncoder().encode(design),
                                                    projectID: p.projectID, expectedRevision: p.recordsRevision)
            _ = try await p.recordsSnapshot()
            let saved = try await p.cabinetInput()
            XCTAssertEqual(saved.cabinetRecipe, design.recipe)
            try await work(p, saved, Pose(storeyID: floor, roomID: room.id, floorMM: 0,
                                          xMM: 2000, yMM: 1500, liftMM: 50, yawDegrees: 90))
            if !p.closed { try await p.close() }
            try FileManager.default.removeItem(at: root)
        } catch {
            if !p.closed { try? await p.close(discardWorkingCopy: false) }
            throw error
        }
    }

    private func target(_ project: Project, _ input: BuildingWorkbenchCheckpoint, _ pose: Pose) throws -> BuildingCabinetTarget {
        try XCTUnwrap(BuildingCabinetTarget.design(input, mount: project.mountID, snapshot: project.wallSnapshot(),
            model: XCTUnwrap(project.nativeDocument.building()), preferred: pose.roomID))
    }

    func testDesignPreviewAlignsFrontRejectsLowCeilingAndReusesExistingBoards() async throws {
        try await room(openings: false) { p, input, pose in
            var draft = input
            draft.cabinetRecipe.widthMM = 2200
            let selected = try self.target(p, draft, pose)
            let scene = try CabinetRoomPreview(project: p, target: selected, recipe: draft.cabinetRecipe, floor: pose.storeyID)
            XCTAssertEqual(scene.assembly.recipe.widthMM, 2200)
            let room = try XCTUnwrap(selected.rooms.first)
            let projection = CabinetRoomPreview.projection(room, size: CGSize(width: 300, height: 190))
            XCTAssertEqual(projection.plan(projection.screen([2000, 1500])), [2000, 1500])
            func at(_ y: Double, _ lift: Double, _ yaw: Double) -> Pose {
                Pose(storeyID: pose.storeyID, roomID: pose.roomID, floorMM: 0,
                     xMM: 2000, yMM: y, liftMM: lift, yawDegrees: yaw)
            }
            let bad = at(319, 0, 0)
            let overrun = try scene.evaluate(bad)
            XCTAssertEqual(overrun.destinationError as? BuildingRoomClearance.Conflict, .outside)
            let y = try XCTUnwrap(CabinetRoomPreview.aligned(bad, parts: overrun.parts, room: room, axis: 1, high: false))
            XCTAssertEqual(y, 320, accuracy: 0.001)
            XCTAssertNil(try scene.evaluate(at(y, 0, 0)).issue)
            let turned = try scene.evaluate(pose)
            XCTAssertEqual(try XCTUnwrap(CabinetRoomPreview.aligned(pose, parts: turned.parts, room: room,
                axis: 0, high: true)), 3680, accuracy: 0.001)
            XCTAssertEqual(try scene.evaluate(at(1500, 301, 90)).issue as? BuildingRoomTopology.Issue, .contents)
            XCTAssertNil(try scene.evaluate(at(1500, 300, 90)).issue)
            XCTAssertTrue(p.cad.manifest.cabinets.isEmpty)
            XCTAssertEqual(try p.wallSnapshot(), selected.snapshot)
            try await p.applyCabinet(draft, placement: pose, mount: selected.mount, snapshot: selected.snapshot)
            XCTAssertThrowsError(try CabinetRoomPreview(project: p, target: selected, recipe: draft.cabinetRecipe, floor: pose.storeyID))
            let next = try self.target(p, draft, pose)
            let moved = at(1400, 50, 90)
            let update = try CabinetRoomPreview(project: p, target: next, recipe: draft.cabinetRecipe, floor: pose.storeyID)
            let original = try XCTUnwrap(update.source)
            XCTAssertNil(try update.evaluate(moved).issue)
            try await p.applyCabinet(draft, placement: moved, mount: next.mount, snapshot: next.snapshot)
            XCTAssertEqual(p.cad.manifest.cabinets.count, 1)
            let placed = try XCTUnwrap(p.cad.manifest.cabinets.first)
            XCTAssertEqual(placed.panelBindings.map(\.instanceID), original.panelBindings.map(\.instanceID))
            XCTAssertEqual(placed.placement, moved)
        }
    }

    func testFirstPlacementResizeUndoSheetAndPublishedReopen() async throws {
        try await room { p, input, pose in
            let id = input.cabinetRecipe.id
            let token = try p.wallSnapshot()
            try await p.applyCabinet(input, placement: pose, mount: p.mountID, snapshot: token)
            let first = try XCTUnwrap(p.cad.manifest.cabinet(id: id))
            XCTAssertEqual(first.panelBindings.count, 19)
            XCTAssertEqual(p.state.schemaVersion, 2)
            XCTAssertThrowsError(try p.cornerPreview(.previousVersion))
            var invalid = p.state
            invalid.schemaVersion = 1
            XCTAssertThrowsError(try invalid.encoded())
            let next = try p.wallSnapshot()
            _ = try p.undoWallChange(expectedChangeCount: next.changeCount, expectedWallRevision: next.wallRevision)
            XCTAssertNil(p.cad.manifest.cabinet(id: id))
            XCTAssertEqual(p.state.schemaVersion, 1)
            let back = try p.wallSnapshot()
            _ = try p.redoWallChange(expectedChangeCount: back.changeCount, expectedWallRevision: back.wallRevision)
            XCTAssertEqual(p.cad.manifest.cabinet(id: id), first)
            try await p.makeSheets(cabinetID: id)
            let sheet = try XCTUnwrap(p.cad.manifest.sheet(cabinetID: id))
            XCTAssertEqual(sheet.manualNotes, input.cabinetNotes)
            var resized = input
            resized.cabinetRecipe.widthMM = 2200
            try await p.applyCabinet(resized)
            let revised = try XCTUnwrap(p.cad.manifest.cabinet(id: id))
            XCTAssertEqual(revised.placement, pose)
            XCTAssertEqual(revised.panelBindings.map(\.bodyID), first.panelBindings.map(\.bodyID))
            XCTAssertEqual(revised.panelBindings.map(\.instanceID), first.panelBindings.map(\.instanceID))
            XCTAssertEqual(revised.panelBindings.map(\.sketchID), first.panelBindings.map(\.sketchID))
            let changed = try p.wallSnapshot()
            try await p.checkedPlanHistory(undo: true, expectedChangeCount: changed.changeCount, expectedWallRevision: changed.wallRevision)
            XCTAssertEqual(p.cad.manifest.cabinet(id: id), first)
            XCTAssertEqual(p.cad.manifest.sheet(cabinetID: id), sheet)
            try await p.checkpoint(resized)
            let url = p.projectDirectory
            try await p.close()
            let fresh = try await Project.open(at: url, assetLibraryDirectory: url.deletingLastPathComponent().appendingPathComponent("Empty"))
            do {
                XCTAssertEqual(fresh.cad.manifest.cabinet(id: id), first)
                XCTAssertEqual(fresh.cad.manifest.sheet(cabinetID: id), sheet)
                try fresh.cad.validateCabinetBinding(first)
                let drawing = try await fresh.cad.openSheetSnapshot(sheet)
                drawing.close()
                try await fresh.close()
            } catch { try? await fresh.close(discardWorkingCopy: false); throw error }
        }
    }

    func testReverseSizeCeilingFrontOverrunAndExpiredPlanLeaveLastFit() async throws {
        try await room { p, input, pose in
            let token = try p.wallSnapshot()
            let front = Pose(storeyID: pose.storeyID, roomID: pose.roomID, floorMM: 0,
                             xMM: 2000, yMM: 319, liftMM: 0, yawDegrees: 0)
            do {
                try await p.applyCabinet(input, placement: front, mount: p.mountID, snapshot: token)
                XCTFail("Door crossed the wall by 1 mm")
            } catch BuildingRoomClearance.Conflict.outside {}
            XCTAssertEqual(try p.wallSnapshot(), token)
            try await p.applyCabinet(input, placement: pose, mount: p.mountID, snapshot: token)
            let placed = try p.wallSnapshot(), state = p.state
            do {
                try await p.applyCabinet(input, placement: front, mount: p.mountID, snapshot: token)
                XCTFail("Stale plan")
            } catch BuildingEditorProjectError.staleBuilding {}
            do {
                try await p.adjustRoomHeight(pose.roomID, height: 2700, drop: 251,
                                             mount: p.mountID, snapshot: placed)
                XCTFail("Ceiling through the cabinet")
            } catch BuildingRoomTopology.Issue.reducedClearance {}
            var larger = input
            larger.cabinetRecipe.widthMM = 3002
            do { try await p.applyCabinet(larger); XCTFail("Width crossed both walls") }
            catch BuildingRoomClearance.Conflict.outside {}
            larger = input
            larger.cabinetRecipe.heightMM = 2651
            do { try await p.applyCabinet(larger); XCTFail("Height exceeded the room by 1 mm") }
            catch BuildingRoomTopology.Issue.contents {}
            XCTAssertEqual(try p.wallSnapshot(), placed)
            XCTAssertEqual(p.state, state)
            XCTAssertEqual(p.cad.manifest, state.native)
            try p.cad.validateCabinetBinding(try XCTUnwrap(p.cad.manifest.cabinets.first))
        }
    }

    func testRoomMoveKeepsPanelIDsAndRejectsDifferentMountOrRoom() async throws {
        try await room { p, input, first in
            try await p.applyCabinet(input, placement: first, mount: p.mountID, snapshot: p.wallSnapshot())
            let token = try p.wallSnapshot()
            let prior = try XCTUnwrap(p.cad.manifest.cabinets.first)
            let new = Pose(storeyID: first.storeyID, roomID: first.roomID, floorMM: 0,
                           xMM: 1740, yMM: 1580, liftMM: 0, yawDegrees: 30)
            do {
                try await p.applyCabinet(input, placement: new, mount: UUID(), snapshot: token)
                XCTFail("Stale mount")
            } catch BuildingEditorProjectError.staleBuilding {}
            let missing = Pose(storeyID: first.storeyID, roomID: UUID(), floorMM: 0,
                               xMM: 1740, yMM: 1580, liftMM: 0, yawDegrees: 30)
            do {
                try await p.applyCabinet(input, placement: missing, mount: p.mountID, snapshot: token)
                XCTFail("Unknown room")
            } catch BuildingRoomClearance.Conflict.geometry {}
            XCTAssertEqual(try p.wallSnapshot(), token)
            try await p.applyCabinet(input, placement: new, mount: p.mountID, snapshot: token)
            let moved = try XCTUnwrap(p.cad.manifest.cabinets.first)
            XCTAssertEqual(moved.placement, new)
            XCTAssertEqual(moved.panelBindings, prior.panelBindings)
            try p.cad.validateCabinetBinding(moved)
            let next = try p.wallSnapshot()
            _ = try p.undoWallChange(expectedChangeCount: next.changeCount, expectedWallRevision: next.wallRevision)
            XCTAssertEqual(p.cad.manifest.cabinets, [prior])
            try p.cad.validateCabinetBinding(prior)
        }
    }

    func testSamePanelBlocksChairAndChairBlocksCabinet() async throws {
        try await room { p, input, pose in
            let library = try XCTUnwrap(p.furniture)
            @MainActor func chair() async -> UUID {
                let id = UUID()
                library.confirmPlan(.basic(.chair), id: id, pose: .init(planXMM: 2000, planYMM: 1500,
                    floorElevationMM: 0, elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter),
                    room: nil, chinese: false, validate: {})
                await library.waitForIdle()
                return id
            }
            let id = await chair()
            XCTAssertEqual(library.completedPlacementID, id)
            let token = try p.wallSnapshot()
            let preview = try CabinetRoomPreview(project: p, target: self.target(p, input, pose),
                recipe: input.cabinetRecipe, floor: pose.storeyID)
            XCTAssertEqual(try preview.evaluate(pose).issue as? BuildingRoomClearance.Conflict, .occupied)
            do { try await p.applyCabinet(input, placement: pose, mount: p.mountID, snapshot: token)
                XCTFail("Cabinet intersected chair")
            } catch BuildingRoomClearance.Conflict.occupied {}
            XCTAssertEqual(try p.wallSnapshot(), token)
            _ = try p.undoWallChange(expectedChangeCount: token.changeCount, expectedWallRevision: token.wallRevision)
            try await p.applyCabinet(input, placement: pose, mount: p.mountID, snapshot: p.wallSnapshot())
            let before = p.state
            let failed = await chair()
            XCTAssertNotEqual(library.completedPlacementID, failed)
            XCTAssertEqual(before, p.state)
            XCTAssertTrue(p.cad.manifest.furniture.isEmpty)
        }
    }

    func testElevatedRoomExactClearanceAndMisassignedLevel() throws {
        var model = CADBuildingDocument(name: "Upper level")
        let level = CADBuildingStorey(name: "Upper", elevationMM: 3000, heightMM: 3000)
        model.storeys.append(level)
        var room = CADBuildingElement(storeyID: level.id, kind: .space, name: "Room",
            a: [0,0], b: [4000,3000], heightMM: 2700, baseOffsetMM: 100)
        room.ceilingDropMM = 250
        model.elements = [room]
        let assembly = try CabinetBuilder.build(InteriorResearchSamples.cabinet())
        let pose = Pose(storeyID: level.id, roomID: room.id, floorMM: 3100, xMM: 2000, yMM: 1500,
                        liftMM: 50, yawDegrees: 0)
        let corners = try pose.panelCorners(assembly)
        let parts = try BuildingRoomPolicy.containedPanels(pose, corners: corners, in: model)
        XCTAssertEqual(try XCTUnwrap(parts.map(\.upper).max()), 5550, accuracy: 0.0001)
        model.elements[0].ceilingDropMM = 251
        XCTAssertThrowsError(try BuildingRoomPolicy.containedPanels(pose, corners: corners, in: model))
        model.elements[0].ceilingDropMM = 250
        model.elements[0].storeyID = model.storeys[0].id
        XCTAssertThrowsError(try BuildingRoomPolicy.containedPanels(pose, corners: corners, in: model))
    }

    func testPartitionCannotBeBypassedByRoomPickerOrReplayingTransfer() async throws {
        try await room(openings: false) { p, request, initial in
            let floor = initial.storeyID
            try await p.drawWall(.addWall(storeyID: floor, a: [2000,3100], b: [2000,-100],
                                         thicknessMM: 200, heightMM: 2700, name: nil),
                                 snapshot: p.wallSnapshot(), chinese: false)
            let rooms = try XCTUnwrap(p.cad.manifest.building?.rooms)
            XCTAssertEqual(rooms.count, 2)
            let other = try XCTUnwrap(rooms.first { $0.roomID != initial.roomID })
            let a = Pose(storeyID: floor, roomID: initial.roomID, floorMM: 0,
                         xMM: 1000, yMM: 1500, liftMM: 50, yawDegrees: 90)
            func right(_ x: Double, _ lift: Double = 50) -> Pose {
                Pose(storeyID: floor, roomID: other.roomID, floorMM: 0,
                     xMM: x, yMM: 1500, liftMM: lift, yawDegrees: 90)
            }
            try await p.applyCabinet(request, placement: a, mount: p.mountID, snapshot: p.wallSnapshot())
            let start = try p.wallSnapshot(), before = p.state
            let destination = right(3000)
            let preview = try CabinetRoomPreview(project: p, target: self.target(p, request, a),
                recipe: request.cabinetRecipe, floor: floor)
            let route = try preview.evaluate(destination)
            XCTAssertNil(route.destinationError)
            XCTAssertEqual(route.pathError as? BuildingRoomClearance.Conflict, .crossing)
            let approval = CabinetReinstallation(source: a, destination: destination, request: request, roomName: other.name)
            for pose in [destination, right(3000, 51)] {
                do {
                    try await p.applyCabinet(request, placement: pose, mount: p.mountID, snapshot: start)
                    XCTFail("An ordinary edit crossed a closed partition")
                } catch BuildingRoomClearance.Conflict.crossing {}
            }
            do {
                try await p.applyCabinet(request, placement: right(3010), mount: p.mountID,
                                         snapshot: start, reinstall: approval)
                XCTFail("Confirmation followed a changed target")
            } catch BuildingEditorProjectError.staleBuilding {}
            let bad = CabinetReinstallation(source: a, destination: right(2399), request: request, roomName: other.name)
            do {
                try await p.applyCabinet(request, placement: bad.destination, mount: p.mountID,
                                         snapshot: start, reinstall: bad)
                XCTFail("Reinstallation must not waive destination bounds")
            } catch BuildingRoomClearance.Conflict.outside {}
            XCTAssertEqual(try p.wallSnapshot(), start)
            XCTAssertEqual(p.state, before)
            try await p.applyCabinet(request, placement: destination, mount: p.mountID, snapshot: start, reinstall: approval)
            XCTAssertEqual(p.state.native.cabinets.first?.placement, destination)
            XCTAssertEqual(p.state.native.cabinets.first?.panelBindings, before.native.cabinets.first?.panelBindings)
            let changed = try p.wallSnapshot()
            try await p.checkedPlanHistory(undo: true, expectedChangeCount: changed.changeCount,
                                           expectedWallRevision: changed.wallRevision)
            XCTAssertEqual(p.state.native.cabinets, before.native.cabinets)
            do {
                try await p.applyCabinet(request, placement: destination, mount: p.mountID,
                                         snapshot: start, reinstall: approval)
                XCTFail("An old confirmation survived undo")
            } catch BuildingEditorProjectError.staleBuilding {}
        }
    }

    func testFifthPositionRetainsFourStepsAndRefusesMissingOrSwappedSheet() async throws {
        try await room { p, request, initial in
            let id = request.cabinetRecipe.id
            var cabinets = [FloeBuildingCADCabinetBinding]()
            var sheets = [FloeBuildingCADSheetBinding]()
            for i in 0...4 {
                let pose = Pose(storeyID: initial.storeyID, roomID: initial.roomID, floorMM: 0,
                                xMM: 1600 + 100 * Double(i), yMM: 1500, liftMM: 50, yawDegrees: 90)
                try await p.applyCabinet(request, placement: pose, mount: p.mountID, snapshot: p.wallSnapshot())
                if i == 0 { try await p.makeSheets(cabinetID: id) }
                cabinets.append(try XCTUnwrap(p.cad.manifest.cabinet(id: id)))
                sheets.append(try XCTUnwrap(p.cad.manifest.sheet(cabinetID: id)))
            }
            XCTAssertEqual(p.wallUndoRecords.count, 4)
            let stable = try p.wallSnapshot(), original = p.state
            let undo = p.wallUndoRecords
            let target = try p.cad.snapshotURL(for: XCTUnwrap(sheets[3].snapshotRelativePath))
            let other = try p.cad.snapshotURL(for: XCTUnwrap(sheets[2].snapshotRelativePath))
            // Only this test's temporary project. Keep both original packages.
            let saved = target.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
            let fm = FileManager.default
            try fm.moveItem(at: target, to: saved)
            for swap in [false, true] {
                if swap { try fm.moveItem(at: other, to: target) }
                do {
                    try await p.checkedPlanHistory(undo: true, expectedChangeCount: stable.changeCount,
                                                   expectedWallRevision: stable.wallRevision)
                    XCTFail("A missing or substituted drawing must not change the live cabinet")
                } catch CabinetPositionError.drawingChanged {}
                if swap { try fm.moveItem(at: target, to: other) }
                XCTAssertEqual(try p.wallSnapshot(), stable)
                XCTAssertEqual(p.state, original)
                XCTAssertEqual(p.wallUndoRecords, undo)
                XCTAssertFalse(p.canRedoWallChange)
            }
            try fm.moveItem(at: saved, to: target)
            for backwards in [true, false] {
                for i in (backwards ? [3,2,1,0] : [1,2,3,4]) {
                    let token = try p.wallSnapshot()
                    try await p.checkedPlanHistory(undo: backwards, expectedChangeCount: token.changeCount,
                                                   expectedWallRevision: token.wallRevision)
                    XCTAssertEqual(p.cad.manifest.cabinets, [cabinets[i]])
                    XCTAssertEqual(p.cad.manifest.sheets, [sheets[i]])
                    XCTAssertEqual(p.cad.manifest.building?.rooms, original.native.building?.rooms)
                    XCTAssertEqual(p.wallUndoRecords.count + p.wallRedoRecords.count, 4)
                    try p.cad.validateCabinetBinding(cabinets[i])
                }
                XCTAssertEqual(p.canUndoWallChange, !backwards)
                XCTAssertEqual(p.canRedoWallChange, backwards)
            }
        }
    }


    func testShoeCabinetSweepsOriginalBoardsEvenWithSimultaneousEdits() async throws {
        try await room(openings: false) { p, input, initial in
            let floor = initial.storeyID
            try await p.drawWall(.addWall(storeyID: floor, a: [2000,600], b: [2000,2400],
                                         thicknessMM: 200, heightMM: 2700, name: nil),
                                 snapshot: p.wallSnapshot(), chinese: false)
            XCTAssertEqual(p.cad.manifest.building?.rooms.map(\.roomID), [initial.roomID])
            var shoe = input
            shoe.cabinetRecipe = try input.cabinetRecipe.applying(.shoeCabinet)
            func at(_ x: Double, _ y: Double, _ yaw: Double, lift: Double = 0) -> Pose {
                Pose(storeyID: floor, roomID: initial.roomID, floorMM: 0, xMM: x, yMM: y,
                     liftMM: lift, yawDegrees: yaw)
            }
            try await p.applyCabinet(shoe, placement: at(1000,1500,0), mount: p.mountID, snapshot: p.wallSnapshot())
            let valid = try p.wallSnapshot(), original = p.state, history = p.wallUndoRecords
            var thicker = shoe, narrower = shoe
            thicker.cabinetRecipe.carcassMaterial.thicknessMM += 1
            narrower.cabinetRecipe.widthMM -= 100
            let blocked = [(shoe, at(3000,1500,360)), (shoe, at(3000,1500,-720)),
                           (shoe, at(3000,1500,0.001)), (shoe, at(3000,1500,0,lift: 1)),
                           (thicker, at(3000,1500,0)), (narrower, at(3000,1500,0.001))]
            for (request, pose) in blocked {
                do {
                    try await p.applyCabinet(request, placement: pose, mount: p.mountID, snapshot: valid)
                    XCTFail("The original panels crossed a solid wall")
                } catch BuildingRoomClearance.Conflict.crossing {}
                XCTAssertEqual(try p.wallSnapshot(), valid)
                XCTAssertEqual(p.state, original)
                XCTAssertEqual(p.wallUndoRecords, history)
            }
            // A real path around the short wall must stay usable.
            try await p.applyCabinet(shoe, placement: at(1000,300,0), mount: p.mountID, snapshot: valid)
            let end = at(3000,300,360)
            try await p.applyCabinet(narrower, placement: end, mount: p.mountID, snapshot: p.wallSnapshot())
            let moved = try XCTUnwrap(p.cad.manifest.cabinets.first)
            XCTAssertEqual(moved.placement, end)
            XCTAssertEqual(moved.recipe, narrower.cabinetRecipe)
            XCTAssertEqual(moved.panelBindings.map(\.instanceID),
                           original.native.cabinets.first?.panelBindings.map(\.instanceID))
            try p.cad.validateCabinetBinding(moved)
        }
    }

}
#endif
