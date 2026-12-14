// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import FloeElectronicsCore
@testable import FloeElectronicsUI

@MainActor final class EDWorkbenchSessionTests:XCTestCase {
    private func temporary()->URL {FileManager.default.temporaryDirectory.appendingPathComponent("floe-eda-session-"+UUID().uuidString)}
    func testNativeLibraryAndHostIdentitySaveUndoReopen() async throws {
        let root=temporary();defer{try? FileManager.default.removeItem(at:root)}
        let id=UUID(),project=EDABuiltinLibrary.makeProject(id:id,title:"Owned design")
        try EDAValidation.validate(project)
        XCTAssertEqual(project.id,id);XCTAssertEqual(project.symbols.count,8);XCTAssertEqual(project.footprints.count,5)
        let store=try await EDAProjectStore.create(root:root,project:project),session=try await EDWorkbenchSession(store:store)
        var callbacks:[UInt64]=[];session.onSaved={callbacks.append($0.project.revision)}
        XCTAssertFalse(session.fingerDrawingEnabled)
        try await session.apply([.rename("Saved design")],expectedRevision:0)
        let saved=try await store.load();XCTAssertEqual(saved.project,session.project);XCTAssertFalse(session.isDirty)
        try await session.undo(expectedRevision:1);XCTAssertEqual(session.project.title,"Owned design")
        try await session.redo(expectedRevision:2);XCTAssertEqual(session.project.title,"Saved design")
        XCTAssertEqual(callbacks,[1,2,3]);let reopened=try await EDWorkbenchSession(store:store)
        XCTAssertEqual(reopened.project,session.project)
        let closed=await session.flushForClose();XCTAssertTrue(closed);XCTAssertTrue(session.isClosed)
        do{try await session.apply([.rename("Late write")]);XCTFail("Closed session accepted edit")}catch EDAError.cancelled{}
        let final=try await store.load();XCTAssertEqual(final.project.title,"Saved design")
    }
    func testExpectedRevisionAndConcurrentCASKeepUncommittedProposal() async throws {
        let root=temporary();defer{try? FileManager.default.removeItem(at:root)}
        let store=try await EDAProjectStore.create(root:root,project:EDABuiltinLibrary.makeProject(title:"Initial"))
        let first=try await EDWorkbenchSession(store:store),second=try await EDWorkbenchSession(store:store)
        do{try await first.apply([.rename("Rejected")],expectedRevision:4);XCTFail("Stale edit accepted")}catch EDAError.staleRevision{}
        XCTAssertEqual(first.revision,0);XCTAssertFalse(first.isDirty)
        try await first.apply([.rename("First writer")],expectedRevision:0)
        do{try await second.apply([.rename("Second proposal")],expectedRevision:0);XCTFail("Concurrent overwrite accepted")}catch EDAError.staleRevision{}
        XCTAssertEqual(second.project.title,"Second proposal");XCTAssertTrue(second.isDirty);XCTAssertTrue(second.conflictWithOriginal)
        let actual=try await store.load();XCTAssertEqual(actual.project.title,"First writer")
        do{try await second.refresh();XCTFail("Implicit refresh discarded pending edits")}catch EDAError.invalid{}
        let couldClose=await second.flushForClose();XCTAssertFalse(couldClose);XCTAssertFalse(second.isClosed)
        try await second.refresh(discardChanges:true);XCTAssertEqual(second.project.title,"First writer");XCTAssertFalse(second.isDirty)
    }
    func testServiceOwnedCheckEndsBeforeClose() async throws {
        let root=temporary();defer{try? FileManager.default.removeItem(at:root)}
        let store=try await EDAProjectStore.create(root:root,project:EDABuiltinLibrary.makeProject(title:"Check owner")),session=try await EDWorkbenchSession(store:store)
        let check=Task{@MainActor in await session.runCheck()}
        await Task.yield()
        let closed=await session.flushForClose();await check.value
        XCTAssertTrue(closed);XCTAssertTrue(session.isClosed);XCTAssertFalse(session.isChecking)
    }
    func testNativeExportRoundtripCSVAndActualDrawing() throws {
        var project=EDABuiltinLibrary.makeProject(title:"Board <owned>")
        let symbol=try XCTUnwrap(project.symbols.first),footprint=try XCTUnwrap(project.footprints.first)
        let part=EDAComponent(symbolID:symbol.id,footprintID:footprint.id,reference:"R1",value:"=SUM(1,2)")
        project.components=[part];project.sheets[0].symbols=[.init(componentID:part.id,position:.init(20,30),angle:90)]
        project.boards[0].footprints=[.init(definitionID:footprint.id,componentID:part.id,reference:"R1",value:part.value,position:.init(-25,35),angle:-90,side:"B.Cu")]
        project.boards[0].graphics=[.text("Rotated",position:.init(12,20),height:2,angle:90)]
        let native=try EDAExchange.export(project,format:.project)
        XCTAssertEqual(try EDAExchange.decodeProject(try XCTUnwrap(native.files.first).data),project)
        let bom=try EDAExchange.export(project,format:.bom),csv=String(decoding:try XCTUnwrap(bom.files.first).data,as:UTF8.self)
        XCTAssertTrue(csv.contains("'=SUM(1,2)"));XCTAssertTrue(csv.contains("R1"))
        let position=try EDAExchange.export(project,format:.positions),positions=String(decoding:try XCTUnwrap(position.files.first).data,as:UTF8.self)
        XCTAssertTrue(positions.contains("\"-25.000000\""));XCTAssertTrue(positions.contains("\"-90.000000\""));XCTAssertFalse(positions.contains("'-25"));XCTAssertTrue(positions.contains("35.000000"));XCTAssertTrue(positions.contains("bottom"))
        let drawing=try EDAExchange.export(project,format:.boardSVG),svg=String(decoding:try XCTUnwrap(drawing.files.first).data,as:UTF8.self)
        XCTAssertTrue(svg.contains("Board &lt;owned&gt;"));XCTAssertTrue(svg.contains("R1"));XCTAssertTrue(svg.contains("<polygon"))
        XCTAssertFalse(svg.contains("<owned>"));XCTAssertEqual(try EDAExchange.export(project,format:.schematicSVG).files.count,1)
        XCTAssertTrue(svg.contains("rotate(-90.000000)"))
        XCTAssertThrowsError(try EDAExchange.export(project,format:.netlist,cancelled:{true}))
    }
    func testRoutingUsesTouchedPadAndRejectsCrossNetAndClearance() throws {
        var project=EDABuiltinLibrary.makeProject(title:"Routing")
        project.sheets[0].labels=[.init(name:"A",position:.init(0,0),scope:.global),.init(name:"B",position:.init(10,0),scope:.global)]
        let nets=try EDAConnectivity.derive(project),a=try XCTUnwrap(nets.nets.first{$0.name=="A"}?.id),b=try XCTUnwrap(nets.nets.first{$0.name=="B"}?.id)
        let definition=EDAFootprintDefinition(name:"Two distinct nets",pads:[.init(number:"1",position:.init(0,0)),.init(number:"2",position:.init(4,0))])
        project.footprints.append(definition)
        let placed=EDAFootprint(definitionID:definition.id,position:.init(10,10),padNets:["1":a,"2":b])
        project.boards[0].footprints=[placed]
        let board=project.boards[0].id
        XCTAssertEqual(try EDAInteractiveRouting.anchor(project,boardID:board,at:.init(14,10),layer:"F.Cu")?.netID,b)
        XCTAssertNil(try EDAInteractiveRouting.anchor(project,boardID:board,at:.init(14,10),layer:"B.Cu"))
        XCTAssertThrowsError(try EDAInteractiveRouting.track(project,boardID:board,from:.init(10,10),to:.init(14,10),layer:"F.Cu",width:0.25))
        let track=try EDAInteractiveRouting.track(project,boardID:board,from:.init(10,10),to:.init(20,16),layer:"F.Cu",width:0.25)
        XCTAssertEqual(track.netID,a);XCTAssertEqual(track.points,[.init(10,10),.init(16,16),.init(20,16)])
        project.boards[0].tracks=[.init(netID:b,width:0.25,points:[.init(15,8),.init(15,16)])]
        XCTAssertThrowsError(try EDAInteractiveRouting.track(project,boardID:board,from:.init(10,10),to:.init(20,16),layer:"F.Cu",width:0.25))
        XCTAssertEqual(project.boards[0].tracks.count,1)
        var bottom=placed;bottom.side="B.Cu";bottom.angle=90;project.boards[0].footprints=[bottom]
        XCTAssertEqual(try EDAInteractiveRouting.anchor(project,boardID:board,at:bottom.point(.init(4,0)),layer:"B.Cu")?.netID,b)
    }
    func testBuiltinDIP8PlatedPadsBridgeFrontAndBottomCopperInDRC() async throws {
        let root=temporary();defer{try? FileManager.default.removeItem(at:root)}
        var project=EDABuiltinLibrary.makeProject(title:"DIP-8 plated linkage")
        let ic=try XCTUnwrap(project.symbols.first{$0.name=="IC 8 pins"}),dip=try XCTUnwrap(project.footprints.first{$0.name=="DIP-8"})
        let part=EDAComponent(symbolID:ic.id,footprintID:dip.id,reference:"U1",value:"LM358")
        project.components=[part]
        project.sheets[0].symbols=[.init(componentID:part.id,position:.init(20,20))]
        project.sheets[0].wires=[.init(points:[.init(12.38,23.81),.init(8,23.81)])]
        project.sheets[0].labels=[.init(name:"SIG",position:.init(8,23.81))]
        let store=try await EDAProjectStore.create(root:root,project:project),session=try await EDWorkbenchSession(store:store)
        let boardID=project.boards[0].id
        try await session.forwardAnnotation(boardID:boardID)
        XCTAssertTrue(session.notice?.contains("1") == true)
        var fp=try XCTUnwrap(session.project.boards[0].footprints.first)
        XCTAssertEqual(fp.padNets["1"],try EDAConnectivity.derive(session.project).nets.first{$0.name=="SIG"}?.id)
        fp.position = .init(30,30)
        let pad1=fp.point(.init(-3.81,0)),net=try XCTUnwrap(fp.padNets["1"])
        try await session.apply([.putFootprint(board:boardID,fp),
            .putTrack(board:boardID,.init(netID:net,layer:"F.Cu",width:0.25,points:[pad1,.init(20,pad1.y)])),
            .putTrack(board:boardID,.init(netID:net,layer:"B.Cu",width:0.25,points:[pad1,.init(20,pad1.y-2)]))],expectedRevision:session.revision)
        let report=try session.drc(boardID:boardID)
        XCTAssertFalse(report.issues.contains{$0.code=="pad_plating_unspecified"})
        let status=try XCTUnwrap(report.routing.first{$0.netID==net})
        XCTAssertEqual(status.copperComponents.count,1)
        XCTAssertTrue(status.remainingConnections.isEmpty)
        XCTAssertEqual(report.coverage.first{$0.rule == .unconnectedNet}?.isComplete,true)
        let closed=await session.flushForClose();XCTAssertTrue(closed)
    }
    func testForwardAnnotationBlockersNoOpNoticeAndCanvasInputMessages() async throws {
        let root=temporary();defer{try? FileManager.default.removeItem(at:root)}
        var project=EDABuiltinLibrary.makeProject(title:"Sync feedback")
        let symbol=try XCTUnwrap(project.symbols.first)
        var part=EDAComponent(symbolID:symbol.id,reference:"U1",value:"IC")
        project.components=[part];project.sheets[0].symbols=[.init(componentID:part.id,position:.init(20,20))]
        let store=try await EDAProjectStore.create(root:root,project:project),session=try await EDWorkbenchSession(store:store)
        let boardID=project.boards[0].id
        do{try await session.forwardAnnotation(boardID:boardID);XCTFail("Missing footprint sync succeeded")}catch{session.report(error)}
        XCTAssertTrue(session.lastError?.message.contains("U1") == true)
        XCTAssertNil(session.notice)
        part.footprintID=project.footprints.first{$0.name=="DIP-8"}?.id
        try await session.apply([.putComponent(part)],expectedRevision:session.revision)
        try await session.forwardAnnotation(boardID:boardID)
        XCTAssertTrue(session.notice?.contains("1") == true)
        let revision=session.revision
        try await session.forwardAnnotation(boardID:boardID)
        XCTAssertEqual(session.revision,revision)
        let noOp=session.notice
        XCTAssertTrue(noOp?.contains("up to date") == true || noOp?.contains("已是最新") == true)
        session.report(EDAError.invalid("net label"))
        let labelMessage=session.lastError?.message
        session.report(EDAError.invalid("hole diameter"))
        let holeMessage=session.lastError?.message
        XCTAssertNotNil(labelMessage);XCTAssertNotNil(holeMessage);XCTAssertNotEqual(labelMessage,holeMessage)
        let closed=await session.flushForClose();XCTAssertTrue(closed)
    }
}
