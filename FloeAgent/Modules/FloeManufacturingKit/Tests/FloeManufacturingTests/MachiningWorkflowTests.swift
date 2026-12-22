// SPDX-License-Identifier: MPL-2.0
import XCTest
import FloeManufacturingCore
@testable import FloeManufacturingUI

@MainActor
final class MachiningWorkflowTests: XCTestCase {
    func testAssistantRevisionThroughCalculationReviewExportAndColdRestore() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = ManufacturingModel(directory:root)
        let old = try model.study.fingerprint()
        var block = ManufacturingStudy.featureCAM()
        block.name = "Mounting plate"
        // The editor and studio.edit both use replaceStudy with the revision they read.
        try model.replaceStudy(block,expectedFingerprint:old)
        XCTAssertThrowsError(try model.replaceStudy(.shaft(),expectedFingerprint:old))
        let result = try await model.calculateAndWait()
        XCTAssertFalse(result.result.paths.isEmpty)
        XCTAssertEqual(result.inputSHA256,try block.fingerprint())
        let preview = try CAMPreviewProgram(source:.study(block,result))
        let frame = try preview.frame(at:0.5)
        XCTAssertFalse(frame.tools.isEmpty)
        let archive = try model.exportResult()
        let archiveBytes = try Data(contentsOf:archive)
        XCTAssertEqual(try ManufacturingArchive.open(archive).0,block)
        XCTAssertEqual(try Data(contentsOf:model.exportStudy()),try block.encoded())
        let stl = try Data(contentsOf:model.export(stl:true))
        XCTAssertEqual(stl.count,84 + 50 * result.result.triangles.count)
        let imported = try ManufacturingMeshImport.read(stl,extension:"stl")
        XCTAssertEqual(imported.mesh.triangles.count,result.result.triangles.count)
        var collapsed = result.result
        collapsed.vertices = [[40,0,0],[40.0000001,0,0],[40,1,0]]
        collapsed.triangles = [[0,1,2]]
        XCTAssertThrowsError(try ManufacturingArchive.stl(collapsed))
        collapsed.vertices = [[0,0,0],[1,1,1],[2,2,2]]
        XCTAssertThrowsError(try ManufacturingArchive.stl(collapsed))
        let json = try JSONSerialization.jsonObject(with:Data(contentsOf:model.export(stl:false)))
        let paths = (json as? [String:Any])?["paths"] as? [Any] ?? (json as? [Any])
        XCTAssertEqual(paths?.count,result.result.paths.count)
        let program = try await model.exportGCode()
        XCTAssertTrue(try String(contentsOf:program,encoding:.utf8).contains("G1 X"))
        let reopened = ManufacturingModel(directory:root)
        XCTAssertEqual(reopened.study,block)
        XCTAssertEqual(reopened.artifact?.inputSHA256,result.inputSHA256)
        reopened.study.name = "Edited block"
        XCTAssertNil(reopened.artifact)
        XCTAssertThrowsError(try CAMPreviewProgram(source:.study(reopened.study,result)))
        XCTAssertThrowsError(try reopened.export(stl:true))
        try reopened.saveDraft()
        let edited = ManufacturingModel(directory:root)
        XCTAssertNil(edited.artifact)
        XCTAssertEqual(edited.study.name,"Edited block")
        edited.reopen()
        XCTAssertEqual(edited.study,block)
        XCTAssertEqual(edited.artifact?.inputSHA256,result.inputSHA256)

        // Simulate the host changing the CAD model during the native calculation.
        edited.study.name = "Obsolete"
        var checks = 0
        edited.validateLiveSource = { checks += 1; throw ManufacturingError.stale }
        do {
            _ = try await edited.calculateAndWait()
            XCTFail("Saved an obsolete result")
        } catch {}
        XCTAssertEqual(checks,1)
        XCTAssertEqual(edited.state,.failed)
        XCTAssertNil(edited.artifact)
        XCTAssertEqual(try Data(contentsOf:archive),archiveBytes)
    }

    func testAttachedCADRevisionFencesEveryOutputUntilGeometryIsVerified() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = ManufacturingModel(directory:root,initialStudy:.featureCAM())
        model.isLiveSourceCurrent = { true }
        let result = try await model.calculateAndWait()
        let archive = try Data(contentsOf:model.archiveURL)
        model.isLiveSourceCurrent = { false }
        XCTAssertTrue(model.requiresSourceUpdate)
        XCTAssertThrowsError(try model.export(stl:true))
        XCTAssertThrowsError(try model.export(stl:false))
        XCTAssertThrowsError(try model.exportStudy())
        XCTAssertThrowsError(try model.exportResult())
        do {
            _ = try await model.exportGCode()
            XCTFail("Stale G-code was exported")
        } catch ManufacturingError.stale {}
        XCTAssertFalse(FileManager.default.fileExists(atPath:root.appendingPathComponent("nc").path))
        model.save()
        XCTAssertFalse(model.diagnostic.isEmpty)
        XCTAssertEqual(try Data(contentsOf:model.archiveURL),archive)
        model.isLiveSourceCurrent = { true }
        XCTAssertEqual(try Data(contentsOf:model.export(stl:false)),try ManufacturingArchive.toolpath(result.result))
    }

    func testBatchMoveAndDuplicateInvalidateOutputsAndReopenRestoresSavedOrder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let model = ManufacturingModel(directory:root,initialStudy:.featureCAM())
        let saved = try await model.calculateAndWait()
        XCTAssertFalse(saved.result.paths.isEmpty)
        _ = try model.exportResult()
        XCTAssertNotNil(model.artifact)
        let originalOrder = model.study.cam!.operations.map(\.id)

        // A stale fingerprint is rejected and leaves the draft untouched.
        XCTAssertThrowsError(try model.moveCAMOperations(ids:["pocket-1","holes-1"],by:-1,expectedFingerprint:"stale")) { error in
            guard case ManufacturingError.stale = error else { return XCTFail("expected stale, got \(error)") }
        }

        // The selected block moves as one ordered unit; persisting the draft
        // synchronously invalidates the artifact and says so explicitly.
        let fingerprint = try model.study.fingerprint()
        XCTAssertTrue(try model.moveCAMOperations(ids:["pocket-1","holes-1"],by:-1,expectedFingerprint:fingerprint))
        XCTAssertEqual(model.study.cam!.operations.map(\.id),["pocket-1","holes-1","face-1"])
        XCTAssertNil(model.artifact)
        XCTAssertTrue(model.notice.contains("原刀路已失效"))
        let persisted = ManufacturingModel(directory:root)
        XCTAssertEqual(persisted.study.cam!.operations.map(\.id),["pocket-1","holes-1","face-1"])

        // Copies land in an adjacent block with fresh identities under the same
        // replace-and-invalidate boundary.
        let movedFingerprint = try model.study.fingerprint()
        let copies = try model.duplicateCAMOperations(ids:["pocket-1"],expectedFingerprint:movedFingerprint)
        XCTAssertEqual(copies.count,1)
        XCTAssertEqual(model.study.cam!.operations.count,4)
        XCTAssertEqual(model.study.cam!.operations[1].id,copies[0])
        XCTAssertEqual(Set(model.study.cam!.operations.map(\.id)).count,4)
        XCTAssertNil(model.artifact)
        XCTAssertFalse(model.notice.isEmpty)

        // Reopening the saved result undoes both draft changes and restores output.
        model.reopen()
        XCTAssertEqual(model.study.cam!.operations.map(\.id),originalOrder)
        XCTAssertNotNil(model.artifact)
    }

    func testAssistantCellTwinAndAnalysisCalculateSaveHydrateAndExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let cell = ManufacturingCellProject.demonstration()
        let twin = VirtualMachineProject.demonstration()
        let analysis = EngineeringAnalysisProject.demonstration()
        for family in ManufacturingResearchFamily.allCases {
            let sessions = ManufacturingResearchSessions(directory:root,ownerDocumentID:"cad:case")
            let data: Data
            switch family {
            case .manufacturingCell: data = try ManufacturingStudy.encoder.encode(cell)
            case .virtualMachine: data = try ManufacturingStudy.encoder.encode(twin)
            case .engineeringAnalysis: data = try ManufacturingStudy.encoder.encode(analysis)
            }
            let initial = try sessions.snapshot(family)
            let ready = try sessions.configure(family,inputJSON:data,expectedFingerprint:initial.fingerprint)
            XCTAssertThrowsError(try sessions.configure(family,inputJSON:data,expectedFingerprint:initial.fingerprint))
            var checks = 0
            let computed = try await sessions.calculateAndSave(family,expectedFingerprint:ready.fingerprint) { checks += 1 }
            XCTAssertTrue(computed.hasResult)
            try sessions.saveForExit(family)
            XCTAssertEqual(try sessions.snapshot(family).resultSHA256,computed.resultSHA256)
            XCTAssertEqual(checks,2)
            let file = root.appendingPathComponent(family.directoryName).appendingPathComponent(family.fileName)
            let bytes = try Data(contentsOf:file)
            let restored = ManufacturingResearchSessions(directory:root,ownerDocumentID:"cad:case")
            let empty = try restored.snapshot(family)
            let snapshot = try restored.adoptSaved(family,data:bytes,isArchive:true,expectedFingerprint:empty.fingerprint)
            XCTAssertEqual(snapshot.resultSHA256,computed.resultSHA256)
            let export: (Bool) throws -> URL
            switch family {
            case .manufacturingCell: export = restored.cell(project:cell).export
            case .virtualMachine: export = restored.virtual(project:twin).export
            case .engineeringAnalysis: export = restored.engineering().export
            }
            XCTAssertEqual(try Data(contentsOf:export(true)),data)
            let output = try export(false)
            let result = try Data(contentsOf:output)
            XCTAssertFalse(result.isEmpty)
            restored.storageLeaseProvider = { throw ManufacturingError.stale }
            XCTAssertThrowsError(try export(false))
            XCTAssertEqual(try Data(contentsOf:output),result)
            XCTAssertEqual(try Data(contentsOf:file),bytes)
            restored.release()
            sessions.release()
        }
    }
}
