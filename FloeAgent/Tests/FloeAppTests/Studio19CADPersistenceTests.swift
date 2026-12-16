// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCAD
import FloeManufacturingCore
import FloeManufacturingUI
import FloePrintCore
@testable import FloeApp

@MainActor @Suite(.serialized)
struct Studio19CADPersistenceTests {
    @Test func researchOnlyChangesSurviveTwoPortableOwners() async throws {
        try await FloeAgentApp.liveEnvironment.ensureDurableAutomationReady()
        let service = PersonalContentService.shared
        let library = try await service.library()
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try await service.create(kind: .cad3D, title: "制造单元验证")
        var records = [original]
        func cleanup() async {
            for record in records {
                if let directory = try? await library.resolve(record.id).url {
                    try? PersonalCADSessions.prepareForLibraryMove(id: record.id, directory: directory)
                }
                _ = try? await library.softDelete(library.resolve(record.id).record)
            }
        }
        do {
            let directory = try await library.resolve(original.id).url
            try await configureBlock(original, directory: directory)
            var current = original
            for pass in 1...2 {
                let file = root.appendingPathComponent("Block-\(pass).floework")
                let revision = try await PortableWorkOriginal.export(current, sourceID: original.id, target: file)
                let unchanged = try await PortableWorkOriginal.revision(current)
                #expect(unchanged == revision)
                let (copy, source) = try await PortableWorkOriginal.restore(file: file)
                records.append(copy)
                #expect(source == original.id)
                #expect(copy.id != current.id)
                let target = try await library.resolve(copy.id).url
                try await verifyBlock(copy, directory: target)
                current = copy
            }
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    private func configureBlock(_ record: PersonalContentRecord, directory: URL) async throws {
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        defer { document.close() }
        let sketch = document.execute(["op": "sketch.create", "args": ["name": "Plate"]])
        try #require(sketch.isOK)
        let object = try #require(JSONSerialization.jsonObject(with: sketch.payload) as? [String: Any])
        let sketchID = try #require(object["sketchID"] as? String)
        for command: [String: Any] in [
            ["op": "sketch.addEntities", "args": ["sketchID": sketchID, "entities": [["kind": "rect", "min": [-4,-4], "max": [4,4]]]]],
            ["op": "feature.extrude", "args": ["sketchID": sketchID, "seedPoint": [0,0], "distance": 8]]
        ] {
            let result = document.execute(command)
            try #require(result.isOK)
        }
        let saved = await document.save()
        try #require(saved.succeeded)
        let printing = try await CADPrintAttachment.open(document: document, id: record.id,
                                                         directory: directory.appendingPathComponent("Printing"))
        try await printing.apply([.init(action: .settings, layerHeight: 0.25),
                                  .init(action: .addPlate, name: "第二盘"), .init(action: .addCube, sizeMM: 7)],
                                 expectedRevision: printing.document.revision)
        let machining = directory.appendingPathComponent("Manufacturing", isDirectory: true)
        let cam = try await ManufacturingSessions.openCAD(document: document, directory: machining, ownerID: record.id)
        var study = try cam.study.applyingMachineSetup(.init(kind: .milling3Axis, coordinateFrame: .init(originMM: [0,0,8])))
        let tool = ManufacturingCAM.Tool.researchExample(id: "plate-tool")
        var face = ManufacturingCAM.Operation(id: "plate-face", name: "Face", strategy: "face", toolID: tool.id)
        face.frame.originMM = [0,0,8]
        face.minUVMM = [-4,-4]
        face.maxUVMM = [4,4]
        study.cam?.tools = [tool]
        study.cam?.operations = [face]
        try cam.replaceStudy(study, expectedFingerprint: cam.study.fingerprint())
        try cam.saveDraft()
        let sessions = try ManufacturingSessions.researchSessions(document: document, directory: machining, ownerID: record.id)
        var cell = ManufacturingCellProject.demonstration()
        cell.cell.name = "夹具工作单元"
        var twin = VirtualMachineProject.demonstration()
        twin.traceSamples = 47
        var analysis = EngineeringAnalysisProject.demonstration(thermal: true)
        analysis.name = "温度变化 1"
        @MainActor func change(_ family: ManufacturingResearchFamily, _ bytes: Data) async throws {
            let before = try await PortableWorkOriginal.revision(record)
            let snapshot = try sessions.snapshot(family)
            _ = try sessions.configure(family, inputJSON: bytes, expectedFingerprint: snapshot.fingerprint)
            let after = try await PortableWorkOriginal.revision(record)
            #expect(after != before)
        }
        let encoder = ManufacturingStudy.encoder
        try await change(.manufacturingCell, encoder.encode(cell))
        try await change(.virtualMachine, encoder.encode(twin))
        try await change(.engineeringAnalysis, encoder.encode(analysis))
        analysis.name = "温度变化 2"
        try await change(.engineeringAnalysis, encoder.encode(analysis))
    }

    private func verifyBlock(_ record: PersonalContentRecord, directory: URL) async throws {
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        defer { document.close() }
        let inspected = try await CADPrintAttachment.inspect(document: document, id: record.id,
                                                             directory: directory.appendingPathComponent("Printing"))
        let printing = try #require(inspected)
        #expect(printing.document.sourceSnapshot?.sourceOwnerID == record.id.uuidString)
        #expect(printing.document.sourceSnapshot?.workspaceID == nil)
        #expect(printing.document.sourceSnapshot?.conversationID == nil)
        #expect(printing.document.layerHeight == 0.25)
        #expect(printing.document.plates?.last?.name == "第二盘")
        #expect(printing.document.objects?.count == 2)
        #expect(printing.document.resultAsset == nil)
        let machining = directory.appendingPathComponent("Manufacturing", isDirectory: true)
        let existing = try ManufacturingSessions.readExistingCAD(document: document, directory: machining, ownerID: record.id)
        let cam = try #require(existing)
        #expect(cam.study.cam?.operations.first?.id == "plate-face")
        #expect(cam.study.source.documentID == "cad:" + record.id.uuidString.lowercased())
        do {
            try await ManufacturingSessions.validateCADSource(document: document, model: cam, ownerID: record.id)
            Issue.record("A restored machining setup reused the old geometry confirmation")
        } catch ManufacturingError.stale {}
        for family in ManufacturingResearchFamily.allCases {
            let session = try await ManufacturingSessions.openResearch(document: document, directory: machining,
                                                                        ownerID: record.id, family: family)
            let snapshot = try session.snapshot(family)
            #expect(snapshot.inputSHA256 != nil)
            #expect(!snapshot.hasResult)
        }
        let cell = try ResearchArchive.openInput(machining.appendingPathComponent("cell/draft.json"), as: ManufacturingCellProject.self)
        let twin = try ResearchArchive.openInput(machining.appendingPathComponent("virtual/draft.json"), as: VirtualMachineProject.self)
        let thermal = try ResearchArchive.openInput(machining.appendingPathComponent("engineering/draft.json"), as: EngineeringAnalysisProject.self)
        #expect(cell.cell.name == "夹具工作单元")
        #expect(twin.traceSamples == 47)
        #expect(thermal.name == "温度变化 2")
    }

    @Test func archiveFallbackAndDraftPrecedence() async throws {
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        let folder = root.appendingPathComponent("Manufacturing/cell")
        let archive = folder.appendingPathComponent("latest.floecell")
        let draft = folder.appendingPathComponent("draft.json")
        let empty = try ManufacturingSessions.portableSetupRevision(in: root)
        var cell = ManufacturingCellProject.demonstration()
        cell.cell.name = "Archived"
        let artifact = try CellManufacturingEngine().compute(cell)
        try ManufacturingCellArchive.save(project: cell, artifact: artifact, to: archive)
        let archived = try ManufacturingSessions.portableSetupRevision(in: root)
        #expect(archived != empty)
        let destination = root.appendingPathComponent("Copy")
        try fm.createDirectory(at: destination, withIntermediateDirectories: false)
        try await ManufacturingSessions.copySetup(from: root, to: destination, newID: UUID())
        let output = destination.appendingPathComponent("Manufacturing/cell")
        let imported = try ResearchArchive.openInput(output.appendingPathComponent("draft.json"), as: ManufacturingCellProject.self)
        #expect(imported.cell.name == "Archived")
        #expect(imported.id != cell.id)
        #expect(try fm.contentsOfDirectory(atPath: output.path) == ["draft.json"])
        cell.cell.name = "Revised"
        try ResearchArchive.saveInput(cell, to: draft)
        let revised = try ManufacturingSessions.portableSetupRevision(in: root)
        #expect(revised != archived)
        try fm.removeItem(at: archive)
        #expect(try ManufacturingSessions.portableSetupRevision(in: root) == revised)
        try fm.removeItem(at: draft)
        #expect(try ManufacturingSessions.portableSetupRevision(in: root) == empty)
        try fm.createSymbolicLink(at: draft, withDestinationURL: output.appendingPathComponent("draft.json"))
        #expect(throws: (any Error).self) { try ManufacturingSessions.portableSetupRevision(in: root) }
    }
}
#endif
