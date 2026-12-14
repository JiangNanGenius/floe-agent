// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import XCTest
import FloeCAD
import FloeManufacturingCore
import FloeWorkspace
@testable import FloeApp

@MainActor
final class CADManufacturingIntegrationTests: XCTestCase {
    private func addBox(_ document: FloeCADDocument, min: [Double], max: [Double], height: Double) throws {
        let sketch = document.execute(["op":"sketch.create", "args":["name":"Machining source"]])
        XCTAssertTrue(sketch.isOK, sketch.message ?? "")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: sketch.payload) as? [String:Any])
        let id = try XCTUnwrap(object["sketchID"] as? String)
        for command: [String:Any] in [
            ["op":"sketch.addEntities", "args":["sketchID":id,"entities":[["kind":"rect","min":min,"max":max]]]],
            ["op":"feature.extrude", "args":["sketchID":id,"seedPoint":[(min[0]+max[0])/2,(min[1]+max[1])/2],"distance":height]]
        ] {
            let result = document.execute(command)
            XCTAssertTrue(result.isOK, result.message ?? "")
        }
    }

    func testCADGeometryChangeRequiresConfirmationAndRetainsOperations() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let directory = root.appendingPathComponent("Manufacturing"), owner = UUID()
        defer { try? ManufacturingSessions.prepareForCADMove(directory:directory); try? FileManager.default.removeItem(at:root) }
        let document = try await FloeCADDocument.create(at:root.appendingPathComponent("Document.floecad"),name:"Mounting block")
        defer { document.close() }
        try addBox(document,min:[-4,-4],max:[4,4],height:8)
        let model = try await ManufacturingSessions.openCAD(document:document,directory:directory,ownerID:owner)
        var configured = try model.study.applyingMachineSetup(.init(kind:.milling3Axis,coordinateFrame:.init(originMM:[0,0,8])))
        let tool = ManufacturingCAM.Tool.researchExample(id:"retained-tool")
        var op = ManufacturingCAM.Operation(id:"retained-face",name:"Face",strategy:"face",toolID:tool.id)
        op.frame.originMM = [0,0,8]; op.minUVMM = [-4,-4]; op.maxUVMM = [4,4]
        configured.cam?.tools = [tool]; configured.cam?.operations = [op]
        try model.replaceStudy(configured,expectedFingerprint:model.study.fingerprint())
        _ = try await model.calculateAndWait()
        let draft = directory.appendingPathComponent("draft.json")
        let originalDraft = try Data(contentsOf:draft), archive = try Data(contentsOf:model.archiveURL)
        try addBox(document,min:[6,6],max:[8,8],height:2)
        XCTAssertTrue(model.requiresSourceUpdate)
        XCTAssertThrowsError(try model.export(stl:true))
        let pending = try await ManufacturingSessions.pendingCADUpdate(document:document,model:model,ownerID:owner)
        let first = try XCTUnwrap(pending)
        XCTAssertEqual(model.study,configured)
        XCTAssertNil(model.artifact)
        XCTAssertEqual(try Data(contentsOf:draft),originalDraft)
        XCTAssertThrowsError(try model.export(stl:false))
        try addBox(document,min:[10,10],max:[11,11],height:3)
        XCTAssertThrowsError(try ManufacturingSessions.confirmCADUpdate(first,document:document,model:model))
        let second = try await ManufacturingSessions.pendingCADUpdate(document:document,model:model,ownerID:owner)
        var edit = model.study
        edit.name = "Revised setup"
        try model.replaceStudy(edit,expectedFingerprint:model.study.fingerprint())
        let prior = try XCTUnwrap(second)
        XCTAssertThrowsError(try ManufacturingSessions.confirmCADUpdate(prior,document:document,model:model))
        let latest = try await ManufacturingSessions.pendingCADUpdate(document:document,model:model,ownerID:owner)
        try ManufacturingSessions.confirmCADUpdate(XCTUnwrap(latest),document:document,model:model)
        XCTAssertFalse(model.requiresSourceUpdate)
        XCTAssertNotEqual(model.study.source.contentSHA256,configured.source.contentSHA256)
        XCTAssertEqual(model.study.cam?.operations,configured.cam?.operations)
        XCTAssertEqual(model.study.cam?.tools,configured.cam?.tools)
        XCTAssertEqual(model.study.stock,configured.stock)
        XCTAssertEqual(model.study.machineSetup,configured.machineSetup)
        XCTAssertEqual(model.study.name,edit.name)
        model.reopen()
        XCTAssertNil(model.artifact)
        XCTAssertEqual(try Data(contentsOf:model.archiveURL),archive)
        XCTAssertEqual(try JSONDecoder().decode(ManufacturingStudy.self,from:Data(contentsOf:draft)),model.study)
    }

    func testCopyLegacyCAMSetupIntoEmptyCADLeavesOriginalAndRequiresGeometryUpdate() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Old"), target = root.appendingPathComponent("CAD")
        let directory = target.appendingPathComponent("Manufacturing"), owner = UUID()
        defer { try? ManufacturingSessions.prepareForCADMove(directory:directory); try? FileManager.default.removeItem(at:root) }
        let document = try await FloeCADDocument.create(at:target.appendingPathComponent("Document.floecad"),name:"Converted CAM")
        defer { document.close() }
        let original = source.appendingPathComponent("Manufacturing")
        let block = ManufacturingStudy.featureCAM()
        let old = ManufacturingSessions.open(id:UUID(),directory:original)
        try old.replaceStudy(block,expectedFingerprint:old.study.fingerprint())
        _ = try await old.calculateAndWait()
        let saved = try Data(contentsOf:old.archiveURL)
        try await ManufacturingSessions.copySetup(from:source,to:target,newID:owner)
        let copy = try await ManufacturingSessions.openCAD(document:document,directory:directory,ownerID:owner)
        XCTAssertTrue(copy.requiresSourceUpdate)
        XCTAssertEqual(copy.study.source.documentID,"cad:"+owner.uuidString.lowercased())
        XCTAssertEqual(copy.study.cam?.operations,block.cam?.operations)
        XCTAssertEqual(copy.study.cam?.tools,block.cam?.tools)
        XCTAssertNil(copy.artifact)
        XCTAssertFalse(FileManager.default.fileExists(atPath:copy.archiveURL.path))
        XCTAssertThrowsError(try copy.exportStudy())
        try addBox(document,min:[-4,-4],max:[4,4],height:8)
        let update = try await ManufacturingSessions.pendingCADUpdate(document:document,model:copy,ownerID:owner)
        try ManufacturingSessions.confirmCADUpdate(XCTUnwrap(update),document:document,model:copy)
        XCTAssertFalse(copy.requiresSourceUpdate)
        XCTAssertEqual(copy.study.cam?.operations,block.cam?.operations)
        XCTAssertEqual(try Data(contentsOf:old.archiveURL),saved)
        do {
            try await ManufacturingSessions.copySetup(from:source,to:target,newID:UUID())
            XCTFail("Overwrote an existing CAD machining project")
        } catch ManufacturingError.stale {}
    }

    func testCADCopyWithIdenticalGeometryRequiresExplicitBinding() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Source"), target = root.appendingPathComponent("Target")
        let oldCAM = source.appendingPathComponent("Manufacturing"), newCAM = target.appendingPathComponent("Manufacturing")
        let oldID = UUID(), newID = UUID()
        defer {
            try? ManufacturingSessions.prepareForCADMove(directory:oldCAM)
            try? ManufacturingSessions.prepareForCADMove(directory:newCAM)
            try? FileManager.default.removeItem(at:root)
        }
        let originalURL = source.appendingPathComponent("Document.floecad")
        let original = try await FloeCADDocument.create(at:originalURL,name:"Fixture")
        defer { original.close() }
        try addBox(original,min:[-4,-4],max:[4,4],height:8)
        let saved = await original.save()
        XCTAssertTrue(saved.succeeded)
        let model = try await ManufacturingSessions.openCAD(document:original,directory:oldCAM,ownerID:oldID)
        try model.saveDraft()
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:true)
        let targetURL = target.appendingPathComponent("Document.floecad")
        try FileManager.default.copyItem(at:originalURL,to:targetURL)
        try await ManufacturingSessions.copySetup(from:source,to:target,newID:newID)
        let clone = try await FloeCADDocument.open(at:targetURL)
        defer { clone.close() }
        let copy = try await ManufacturingSessions.openCAD(document:clone,directory:newCAM,ownerID:newID)
        XCTAssertEqual(model.study.source.contentSHA256,copy.study.source.contentSHA256)
        do {
            try await ManufacturingSessions.validateCADSource(document:clone,model:copy,ownerID:newID)
            XCTFail("A new owner was implicitly authorized by a matching mesh hash")
        } catch ManufacturingError.stale {}
        let update = try await ManufacturingSessions.pendingCADUpdate(document:clone,model:copy,ownerID:newID)
        try ManufacturingSessions.confirmCADUpdate(XCTUnwrap(update),document:clone,model:copy)
        let second = try await ManufacturingSessions.openCAD(document:clone,directory:URL(fileURLWithPath:newCAM.path,isDirectory:true),ownerID:newID)
        XCTAssertTrue(second === copy)
        try await ManufacturingSessions.validateCADSource(document:clone,model:second,ownerID:newID)
        XCTAssertFalse(second.requiresSourceUpdate)
    }

    func testEmptyWorkspaceCanRecoverIndependentAnalysisBeforeAddingASolid() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let url = root.appendingPathComponent("Workspace.floecad")
        let directory = CADMachiningCompanion.directory(forCADURL:url)
        defer { try? ManufacturingSessions.prepareForCADMove(directory:directory); try? FileManager.default.removeItem(at:root) }
        let document = try await FloeCADDocument.create(at:url,name:"Empty CAD")
        defer { document.close() }
        let sessions = try await ManufacturingSessions.openResearch(document:document,directory:directory,ownerID:nil,family:.engineeringAnalysis)
        let empty = try sessions.snapshot(.engineeringAnalysis)
        var input = EngineeringAnalysisProject.demonstration()
        input.name = "Bridge loads"
        let ready = try sessions.configure(.engineeringAnalysis,inputJSON:ManufacturingStudy.encoder.encode(input),expectedFingerprint:empty.fingerprint)
        _ = try await sessions.calculateAndSave(.engineeringAnalysis,expectedFingerprint:ready.fingerprint) {}
        try sessions.saveForExit(.engineeringAnalysis)
        try ManufacturingSessions.prepareForCADMove(directory:directory)
        let restored = try await ManufacturingSessions.openResearch(document:document,directory:directory,ownerID:nil,family:.engineeringAnalysis)
        let first = try restored.snapshot(.engineeringAnalysis)
        XCTAssertTrue(first.hasResult)
        input.name = "Revised bridge loads"
        let revised = try restored.configure(.engineeringAnalysis,inputJSON:ManufacturingStudy.encoder.encode(input),expectedFingerprint:first.fingerprint)
        try ManufacturingSessions.prepareForCADMove(directory:directory)
        let newest = try await ManufacturingSessions.openResearch(document:document,directory:directory,ownerID:nil,family:.engineeringAnalysis)
        let current = try newest.snapshot(.engineeringAnalysis)
        XCTAssertFalse(current.hasResult)
        XCTAssertEqual(current.inputSHA256,revised.inputSHA256)
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.appendingPathComponent("draft.json").path))
        try addBox(document,min:[-4,-4],max:[4,4],height:8)
        let model = try await ManufacturingSessions.openCAD(document:document,directory:directory)
        XCTAssertTrue(model.researchSessions === newest)
    }

    func testActualCADMeshSurvivesSaveAndRejectsChangedGeometry() async throws {
        var stage = "create CAD source"
        do {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cad-machining-\(UUID().uuidString)")
        let directory = root.appendingPathComponent("Manufacturing"), owner = UUID()
        defer { try? ManufacturingSessions.prepareForCADMove(directory:directory); try? FileManager.default.removeItem(at:root) }
        let document = try await FloeCADDocument.create(at: root.appendingPathComponent("Document.floecad"), name: "20 mm cube")
        defer { document.close() }
        XCTAssertNil(try ManufacturingSessions.readExistingCAD(document:document,directory:directory,ownerID:owner))
        XCTAssertFalse(FileManager.default.fileExists(atPath:directory.path), "Read-only discovery must not create a draft or sample.")
        try addBox(document,min:[-10,-10],max:[10,10],height:20)
        stage = "capture actual CAD mesh"
        let model = try await ManufacturingSessions.openCAD(document:document,directory:directory,ownerID:owner)
        // Native ground is XZ, normal +Y (SketchTypes.swift). Manufacturing
        // keeps that actual world frame; only printing performs a frame change.
        XCTAssertEqual(model.study.stock.bounds.min,[-10,0,-10])
        XCTAssertEqual(model.study.stock.bounds.max,[10,20,10])
        XCTAssertEqual(model.study.source.documentID,"cad:"+owner.uuidString.lowercased())
        XCTAssertFalse(try XCTUnwrap(model.study.cam?.partMesh).triangles.isEmpty)
        XCTAssertFalse(model.study.turning.enabled)
        XCTAssertTrue(model.study.cam?.operations.isEmpty == true)
        stage = "save machining draft"
        try model.saveDraft()
        let before = model.study.source.contentSHA256
        stage = "save CAD document"
        let save = await document.save()
        XCTAssertTrue(save.succeeded,save.error ?? "")
        stage = "validate unchanged geometry after save"
        try await ManufacturingSessions.validateCADSource(document:document,model:model,ownerID:owner)
        XCTAssertEqual(model.study.source.contentSHA256,before)
        let validateSource = try XCTUnwrap(model.validateLiveSource)
        try await validateSource()
        stage = "reject detached reference mesh even if source metadata is unchanged"
        let original = model.study
        model.study.cam?.partMesh = nil
        do {
            try await validateSource()
            XCTFail("A detached CAD mesh was accepted.")
        } catch ManufacturingError.stale {}
        model.study = original
        stage = "change CAD geometry"
        try addBox(document,min:[20,20],max:[24,24],height:3)
        do {
            try await ManufacturingSessions.validateCADSource(document:document,model:model,ownerID:owner)
            XCTFail("Changed CAD geometry was accepted as the calculated source.")
        } catch ManufacturingError.stale {}
        do {
            try await validateSource()
            XCTFail("The workbench reused a stale CAD source.")
        } catch ManufacturingError.stale {}
        } catch { XCTFail("CAD source stage [\(stage)]: \(String(reflecting:type(of:error))) — \(error)") }
    }

    func testPersonalCADMoveKeepsStableOwnerAndSavedMachiningDraft() async throws {
        var stage = "create personal CAD"
        do {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("cad-machining-move-\(UUID().uuidString)")
        let original = root.appendingPathComponent("Original"), moved = root.appendingPathComponent("Moved"), owner = UUID()
        let originalCAM = original.appendingPathComponent("Manufacturing"), movedCAM = moved.appendingPathComponent("Manufacturing")
        defer {
            try? ManufacturingSessions.prepareForCADMove(directory:originalCAM)
            try? ManufacturingSessions.prepareForCADMove(directory:movedCAM)
            try? FileManager.default.removeItem(at:root)
        }
        let document = try await FloeCADDocument.create(at:original.appendingPathComponent("Document.floecad"),name:"Moved part")
        try addBox(document,min:[-4,-4],max:[4,4],height:8)
        stage = "capture personal CAD"
        let model = try await ManufacturingSessions.openCAD(document:document,directory:originalCAM,ownerID:owner)
        stage = "configure personal machining"
        let configured = try model.study.applyingMachineSetup(.init(kind:.milling3Axis,coordinateFrame:.init(originMM:[0,0,8])))
        try model.replaceStudy(configured,expectedFingerprint:model.study.fingerprint())
        let save = await document.save(); XCTAssertTrue(save.succeeded,save.error ?? "")
        document.close()
        try ManufacturingSessions.prepareForCADMove(directory:originalCAM)
        stage = "move personal project"
        try FileManager.default.moveItem(at:original,to:moved)
        let reopened = try await FloeCADDocument.open(at:moved.appendingPathComponent("Document.floecad"))
        defer { reopened.close() }
        stage = "restore moved machining"
        let restored = try XCTUnwrap(ManufacturingSessions.readExistingCAD(document:reopened,directory:movedCAM,ownerID:owner))
        XCTAssertEqual(restored.study.machineSetup,configured.machineSetup)
        XCTAssertEqual(restored.study.source.documentID,"cad:"+owner.uuidString.lowercased())
        try await ManufacturingSessions.validateCADSource(document:reopened,model:restored,ownerID:owner)
        XCTAssertThrowsError(try ManufacturingSessions.readExistingCAD(document:reopened,directory:movedCAM,ownerID:UUID()))
        } catch { XCTFail("Personal CAD move stage [\(stage)]: \(String(reflecting:type(of:error))) — \(error)") }
    }

    func testGuardedWorkspaceMoveAndCopyCarryMachiningWithoutReusingOldResults() async throws {
        var stage = "create workspace CAD"
        do {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("workspace-cad-machining-\(UUID().uuidString)")
        let original = root.appendingPathComponent("Original/Part.floecad"), moved = root.appendingPathComponent("Moved/Renamed.floecad"), copied = root.appendingPathComponent("Copies/Copy.floecad")
        let originalCAM = CADMachiningCompanion.directory(forCADURL:original), movedCAM = CADMachiningCompanion.directory(forCADURL:moved), copiedCAM = CADMachiningCompanion.directory(forCADURL:copied)
        defer {
            for directory in [originalCAM,movedCAM,copiedCAM] { try? ManufacturingSessions.prepareForCADMove(directory:directory) }
            try? FileManager.default.removeItem(at:root)
        }
        let document = try await FloeCADDocument.create(at:original,name:"Workspace part")
        try addBox(document,min:[-4,-4],max:[4,4],height:8)
        let save = await document.save(); XCTAssertTrue(save.succeeded,save.error ?? "")
        stage = "capture workspace CAD"
        let model = try await ManufacturingSessions.openCAD(document:document,directory:originalCAM)
        var configured = try model.study.applyingMachineSetup(.init(kind:.milling3Axis,coordinateFrame:.init(originMM:[0,0,8])))
        let tool = ManufacturingCAM.Tool.researchExample(id:"workspace-mill")
        var operation = ManufacturingCAM.Operation(id:"workspace-face",name:"Face",strategy:"face",toolID:tool.id)
        operation.frame.originMM = [0,0,8]; operation.minUVMM = [-4,-4]; operation.maxUVMM = [4,4]
        configured.cam?.tools = [tool]; configured.cam?.operations = [operation]
        try model.replaceStudy(configured,expectedFingerprint:model.study.fingerprint())
        stage = "calculate native machining"
        _ = try await model.calculateAndWait()
        let archiveBytes = try Data(contentsOf:model.archiveURL)
        let service = WorkspaceFileService(guard:WorkspacePathGuard(rootURL:root))
        var activeLease:AnyObject? = try CADMachiningCompanion.storageLease(cadURL:original,directory:originalCAM)
        stage = "reject move during held workbench lease"
        try withExtendedLifetime(activeLease) {
            XCTAssertThrowsError(try service.move("Original/Part.floecad",to:"Moved/Renamed.floecad"))
        }
        activeLease = nil
        document.close()
        stage = "move workspace CAD and machining"
        try service.move("Original/Part.floecad",to:"Moved/Renamed.floecad")
        XCTAssertFalse(FileManager.default.fileExists(atPath:original.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath:originalCAM.path))
        XCTAssertEqual(try Data(contentsOf:movedCAM.appendingPathComponent("latest.floemanufacturing")),archiveBytes)
        XCTAssertThrowsError(try model.saveDraft(),"An old cached owner must not recreate its moved directory.")
        let reopened = try await FloeCADDocument.open(at:moved)
        defer { reopened.close() }
        let restored = try XCTUnwrap(ManufacturingSessions.readExistingCAD(document:reopened,directory:movedCAM))
        XCTAssertEqual(restored.study.id,configured.id)
        XCTAssertNotNil(restored.artifact)
        try await ManufacturingSessions.validateCADSource(document:reopened,model:restored)
        stage = "copy workspace CAD and machining"
        try service.copy("Moved/Renamed.floecad",to:"Copies/Copy.floecad")
        let copyDocument = try await FloeCADDocument.open(at:copied)
        defer { copyDocument.close() }
        let clone = try XCTUnwrap(ManufacturingSessions.readExistingCAD(document:copyDocument,directory:copiedCAM))
        XCTAssertNotEqual(clone.study.id,restored.study.id)
        XCTAssertNotEqual(clone.study.source.documentID,restored.study.source.documentID)
        XCTAssertEqual(clone.study.source.contentSHA256,restored.study.source.contentSHA256)
        XCTAssertNil(clone.artifact,"The prior identity's toolpath must not become a new identity's calculated result.")
        XCTAssertEqual(try Data(contentsOf:copiedCAM.appendingPathComponent("recovery/original-job/latest.floemanufacturing")),archiveBytes)
        try await ManufacturingSessions.validateCADSource(document:copyDocument,model:clone)
        var updated = restored.study; updated.name = "Latest settings after move"
        try restored.replaceStudy(updated,expectedFingerprint:restored.study.fingerprint())
        reopened.close()
        stage = "move back without reviving cached writer"
        try service.move("Moved/Renamed.floecad",to:"Original/Part.floecad")
        let returnedDocument = try await FloeCADDocument.open(at:original)
        defer { returnedDocument.close() }
        let returned = try XCTUnwrap(ManufacturingSessions.readExistingCAD(document:returnedDocument,directory:originalCAM))
        XCTAssertEqual(returned.study.name,"Latest settings after move")
        XCTAssertThrowsError(try model.saveDraft(),"A rename back must not revive the old cached writer.")
        } catch { XCTFail("Workspace CAD transfer stage [\(stage)]: \(String(reflecting:type(of:error))) — \(error)") }
    }

    func testOrdinaryModelFileOpensAsActualCADBeforeManufacturing() async throws {
        var stage = "create import source"
        do {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("file-to-cad-\(UUID().uuidString)")
        var machiningDirectory:URL?
        defer {
            if let machiningDirectory { try? ManufacturingSessions.prepareForCADMove(directory:machiningDirectory) }
            try? FileManager.default.removeItem(at:root)
        }
        let sourceCAD = try await FloeCADDocument.create(at:root.appendingPathComponent("Source.floecad"),name:"Native source")
        defer { sourceCAD.close() }
        try addBox(sourceCAD,min:[-3,-3],max:[3,3],height:6)
        let bytes:Data
        switch sourceCAD.nativePrintGeometrySnapshot(expectedRevision:sourceCAD.revision,expectedChangeCount:sourceCAD.exchangeChangeCount,expectedContentSHA256:sourceCAD.contentSHA256) {
        case .success(let data,_,_): bytes = data
        default: throw PersonalContentError.invalidProject
        }
        let sourceFile = root.appendingPathComponent("Cube.stl")
        try bytes.write(to:sourceFile)
        let service = PersonalContentService(root:root.appendingPathComponent("Library"))
        stage = "import original into personal files"
        let original = try await service.importFile(sourceFile,folders:[])
        stage = "convert original into native CAD"
        let copy = try await PersonalCADImport.open(record:original,title:"Editable cube",unitScale:1,cancellation:.init(),service:service)
        XCTAssertEqual(copy.kind,.cad3D)
        XCTAssertNotEqual(copy.id,original.id)
        let retainedOriginal = try await service.originalFile(original.id)
        XCTAssertEqual(try Data(contentsOf:retainedOriginal),bytes)
        let location = try await service.library().resolve(copy.id)
        let document = try await FloeCADDocument.open(at:location.url.appendingPathComponent("Document.floecad"))
        defer { document.close() }
        XCTAssertEqual(document.summary().bodyCount,1)
        let directory = location.url.appendingPathComponent("Manufacturing")
        machiningDirectory = directory
        stage = "capture imported CAD for machining"
        let model = try await ManufacturingSessions.openCAD(document:document,directory:directory,ownerID:copy.id)
        // This STL was exported from the same Y-up CAD world. Import must
        // retain its actual coordinates, rather than silently rotate to Z-up.
        XCTAssertEqual(model.study.stock.bounds.min,[-3,0,-3])
        XCTAssertEqual(model.study.stock.bounds.max,[3,6,3])
        } catch { XCTFail("File-to-CAD stage [\(stage)]: \(String(reflecting:type(of:error))) — \(error)") }
    }

}
#endif
