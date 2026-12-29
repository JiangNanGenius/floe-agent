// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import XCTest
import FloeCAD
@testable import FloeBuildingEditor

// A small DXF plus its already decoded selection. File picking and the
// DWG/DXF decoder belong to the app, not this transaction test.
enum FloorTransferFixture {
    static func drawing() throws -> CADSketchTransferEnvelope {
        var dxf = "0\nSECTION\n2\nENTITIES\n"
        var curves: [[String: Any]] = []
        let ocs: [String: Any] = ["normal": [0,0,1], "elevation": 0]
        let corners = [[0,0],[400,0],[400,300],[0,300],[0,0]]
        for i in 0..<5 {
            let a = i == 4 ? [200,-10] : corners[i]
            let b = i == 4 ? [200,310] : corners[i+1]
            let layer = i == 4 ? "DIMS" : "WALLS"
            let handle = String(10+i)
            dxf += "0\nLINE\n5\n\(handle)\n8\n\(layer)\n10\n\(a[0])\n20\n\(a[1])\n11\n\(b[0])\n21\n\(b[1])\n"
            curves.append(["kind":"line","handle":handle,"layer":layer,"sourceEntityType":"Line",
                           "ocs":ocs,"start":a,"end":b])
        }
        dxf += "0\nCIRCLE\n5\n20\n8\nWALLS\n10\n20\n20\n20\n40\n10\n"
        dxf += "0\nTEXT\n5\n21\n8\nWALLS\n10\n5\n20\n5\n40\n3\n1\nNote\n0\nENDSEC\n0\nEOF\n"
        curves.append(["kind":"circle","handle":"20","layer":"WALLS","sourceEntityType":"Circle",
                       "ocs":ocs,"center":[20,20],"radius":10])
        let json: [String:Any] = [
            "schemaVersion":1, "format":"dxf", "drawingVersion":"AC1015", "draftRevision":0,
            "insertionUnits":0,"unitName":"Unitless","selectedHandles":["10","11","12","13","14","20","21"],
            "selectedLayers":["WALLS","DIMS"],"sourcePlane":["origin":[0,0,0],"xAxis":[1,0,0],"yAxis":[0,1,0]],
            "curves":curves,"omissions":[["handle":"21","layer":"WALLS","entityType":"TEXT","reason":"annotation"]]]
        let snapshot = try CADSketchTransferSnapshot.decodeValidated(JSONSerialization.data(withJSONObject:json))
        let bytes = Data(dxf.utf8)
        return try CADSketchTransferEnvelope(purpose:.buildingFloorplan,sourceName:"Plan.dxf",
            sourceSHA256:CADSketchTransferEnvelope.digest(bytes),sourceBytes:bytes,snapshot:snapshot)
    }

    static var accepted: CADFloorImportOptions {
        .init(unit:.cm, height:"2700", layer:"WALLS", acceptSkipped:true)
    }
}

@MainActor
final class BuildingCADFloorImportTests: XCTestCase {
    func testUnitsLayerAndUnsupportedEvidence() throws {
        let input = try FloorTransferFixture.drawing()
        var settings = CADFloorImportOptions(height:"2700", layer:"WALLS")
        let counts = settings.counts(input.snapshot)
        XCTAssertEqual([counts.lines,counts.skipped,counts.otherLayers],[4,2,1])
        XCTAssertThrowsError(try settings.prepare(input,storeyHeight:3000))
        settings.unit = .cm
        XCTAssertThrowsError(try settings.prepare(input,storeyHeight:3000))
        settings.acceptSkipped = true
        settings.multiplier = "2.5"
        let selected = try settings.prepare(input,storeyHeight:3000).source
        XCTAssertEqual(selected.placement?.unitScaleMM,25)
        XCTAssertEqual(selected.snapshot.selectedLayers,["WALLS"])
        XCTAssertEqual(selected.snapshot.selectedHandles,["10","11","12","13","20","21"])
        XCTAssertEqual(selected.snapshot.omissions,input.snapshot.omissions)
        XCTAssertEqual(selected.sourceBytes,input.sourceBytes)
        XCTAssertEqual(selected.sourceSHA256,input.sourceSHA256)
        var bad = input
        bad.sourceBytes.append(1)
        XCTAssertThrowsError(try settings.prepare(bad,storeyHeight:3000))
        bad = input
        bad.purpose = .modelSketch
        XCTAssertThrowsError(try settings.prepare(bad,storeyHeight:3000))
        bad = input
        bad.snapshot.curves = Array(repeating:input.snapshot.curves[0],count:257)
        XCTAssertThrowsError(try settings.prepare(bad,storeyHeight:3000))
        XCTAssertThrowsError(try settings.prepare(input,storeyHeight:2699))
        for scale in ["0","-1","inf","nan","1e999",""] {
            settings.multiplier = scale
            XCTAssertThrowsError(try settings.prepare(input,storeyHeight:3000))
        }
    }

    func testReversedDuplicateAndCrossingAreRejected() throws {
        let floor = UUID()
        let first = CADBuildingElement(storeyID:floor,kind:.wall,name:"A",a:[0,0],b:[4000,0])
        var second = CADBuildingElement(storeyID:floor,kind:.wall,name:"B",a:[4000,0],b:[0,0])
        XCTAssertThrowsError(try CADFloorWallBand.checked([first,second]))
        second.a = [2000,-500]; second.b = [2000,1500]
        XCTAssertThrowsError(try CADFloorWallBand.checked([first,second]))
        second.a = [2000,0]
        XCTAssertEqual(try CADFloorWallBand.checked([first,second]).count,2)
    }

    func testPreviewCancelStaleTargetSingleUndoRedoAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        let plan = root.appendingPathComponent("Plan"), library = root.appendingPathComponent("Assets")
        let project = try await BuildingEditorProjectSession.create(at:plan,name:"Import",assetLibraryDirectory:library)
        let input = try FloorTransferFixture.drawing(), token = try project.wallSnapshot()
        let mount = project.mountID, floor = try XCTUnwrap(token.storeys.first?.id)
        let native = try project.nativeDocument.building(), dirty = project.hasUnpublishedChanges
        let options = FloorTransferFixture.accepted
        var all = options
        all.layer = nil
        XCTAssertThrowsError(try project.previewCADFloor(input,options:all,snapshot:token,mount:mount,storeyID:floor))
        XCTAssertThrowsError(try project.previewCADFloor(input,options:options,snapshot:token,mount:UUID(),storeyID:floor))
        let candidate = try project.previewCADFloor(input,options:options,snapshot:token,mount:mount,storeyID:floor)
        XCTAssertEqual(candidate.walls.count,4)
        XCTAssertEqual(candidate.walls.first?.b,[4000,0])
        XCTAssertEqual(candidate.walls.map(\.sourceHandle),["10","11","12","13"])
        do { try await project.applyCADFloor(candidate,storeyID:UUID()); XCTFail("Wrong storey") }
        catch CADFloorImportIssue.target {}
        let cancelled = Task { @MainActor in try await project.applyCADFloor(candidate,storeyID:floor) }
        cancelled.cancel()
        do { try await cancelled.value; XCTFail("Cancelled") } catch is CancellationError {}
        XCTAssertEqual(try project.wallSnapshot(),token)
        XCTAssertEqual(try project.nativeDocument.building(),native)
        XCTAssertEqual(project.hasUnpublishedChanges,dirty)
        XCTAssertFalse(project.canUndoWallChange)
        try await project.applyCADFloor(candidate,storeyID:floor)
        let after = try project.wallSnapshot()
        let built = try XCTUnwrap(project.nativeDocument.building())
        XCTAssertEqual(built.elements,candidate.walls)
        XCTAssertEqual(built.sources.first?.sourceBytes,input.sourceBytes)
        XCTAssertEqual(after.wallRevision,token.wallRevision+1)
        XCTAssertThrowsError(try project.previewCADFloor(input,options:options,snapshot:after,mount:mount,storeyID:floor))
        do { try await project.applyCADFloor(candidate,storeyID:floor); XCTFail("Repeated commit") }
        catch CADFloorImportIssue.target {}
        _ = try project.undoWallChange(expectedChangeCount:after.changeCount,expectedWallRevision:after.wallRevision)
        let undone = try project.wallSnapshot()
        XCTAssertTrue(undone.walls.isEmpty)
        XCTAssertTrue(try XCTUnwrap(project.nativeDocument.building()).sources.isEmpty)
        XCTAssertFalse(project.canUndoWallChange)
        _ = try project.redoWallChange(expectedChangeCount:undone.changeCount,expectedWallRevision:undone.wallRevision)
        XCTAssertEqual(try project.nativeDocument.building(),built)
        try await project.checkpoint()
        try await project.close()
        let reopened = try await BuildingEditorProjectSession.open(at:plan,assetLibraryDirectory:root.appendingPathComponent("Empty"))
        XCTAssertEqual(try reopened.nativeDocument.building(),built)
        XCTAssertThrowsError(try reopened.previewCADFloor(input, options:options, snapshot:token, mount:mount, storeyID:floor))
        try await reopened.close()
        try FileManager.default.removeItem(at:root)
    }
}
#endif
