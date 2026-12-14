// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCAD
import FloePrintCore
@testable import FloeApp

@Suite("Print source placement", .serialized)
@MainActor struct PrintHandoffPlacementAppTests {
    private func box(low: [Float], high: [Float]) throws -> PrintMesh {
        let vertices = [[low[0],low[1],low[2]],[high[0],low[1],low[2]],
            [high[0],high[1],low[2]],[low[0],high[1],low[2]],
            [low[0],low[1],high[2]],[high[0],low[1],high[2]],
            [high[0],high[1],high[2]],[low[0],high[1],high[2]]]
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],
            [1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        return try PrintMesh(positions: faces.flatMap { $0.flatMap { vertices[$0] } })
    }
    @Test func sharedMeshIncludesEachInstanceInPlateOrderAndRechecksDiskOnNextRead() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let disk = PrintProjectDisk(root: folder)
        let first = try box(low: [0, 0, 0], high: [2, 2, 2])
        let second = try box(low: [3, 0, 0], high: [4, 1, 1])
        let a = try await disk.storeMesh(first)
        let b = try await disk.storeMesh(second)
        var document = PrintProjectDocument(projectID: UUID())
        document.objects = [
            .init(plateID: document.plateID, name: "A", meshAsset: a),
            .init(plateID: UUID(), name: "Other plate", meshAsset: "absent.mesh"),
            .init(plateID: document.plateID, name: "B", meshAsset: b),
            .init(plateID: document.plateID, name: "A2", meshAsset: a)
        ]
        let assembled = try await disk.mesh(document)
        #expect(assembled.positions == first.positions + second.positions + first.positions)
        try Data([0, 0, 0, 0]).write(to: folder.appendingPathComponent(a))
        await #expect(throws: PrintError.self) { try await disk.mesh(document) }
    }

    private func bounds(_ mesh: PrintMesh) -> (low: [Float], high: [Float]) {
        var low = [Float](repeating: .infinity,count:3), high = [Float](repeating: -.infinity,count:3)
        for i in stride(from:0,to:mesh.positions.count,by:3) {
            for axis in 0..<3 { low[axis] = min(low[axis],mesh.positions[i+axis]); high[axis] = max(high[axis],mesh.positions[i+axis]) }
        }
        return (low,high)
    }
    private func stl(_ mesh: PrintMesh) -> Data {
        var bytes = Data(count:80)
        func u32(_ value: UInt32) { var value = value.littleEndian; withUnsafeBytes(of:&value) { bytes.append(contentsOf:$0) } }
        u32(UInt32(mesh.triangleCount))
        for i in stride(from:0,to:mesh.positions.count,by:9) {
            for _ in 0..<3 { u32(0) }
            for k in 0..<9 { u32(mesh.positions[i+k].bitPattern) }
            bytes.append(contentsOf:[0,0])
        }
        return bytes
    }
    private func addBox(_ document: FloeCADDocument, offset: Double = 0) async throws {
        let made = document.execute(["op":"sketch.create","args":["name":"Placement source"]])
        try #require(made.isOK)
        let payload = try #require(JSONSerialization.jsonObject(with:made.payload) as? [String:Any])
        let id = try #require(payload["sketchID"] as? String)
        for command: [String:Any] in [
            ["op":"sketch.addEntities","args":["sketchID":id,"entities":[["kind":"rect","min":[offset,offset],"max":[offset+4,offset+6]]]]],
            ["op":"feature.extrude","args":["sketchID":id,"seedPoint":[offset+2,offset+3],"distance":2.0]]
        ] { let result = document.execute(command); try #require(result.isOK) }
        let saved = await document.save(); try #require(saved.succeeded)
    }

    @Test func blankCADAllowsManualModelsAndInspectionDoesNotCreateOrReplaceAPrint() async throws {
        let id = UUID(), root = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        let folder = root.appendingPathComponent("Printing")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cad = try await FloeCADDocument.create(at: root.appendingPathComponent("Document.floecad"), name: "Blank")
        defer { cad.close(); try? PrintProjectSession.prepareForCADMove(id: id) }
        let absent = try await CADPrintAttachment.inspect(document: cad, id: id, directory: folder)
        #expect(absent == nil && !FileManager.default.fileExists(atPath: folder.path))
        let session = try await CADPrintAttachment.open(document: cad, id: id, directory: folder)
        #expect(!session.cadSourceNeedsUpdate && session.objects.isEmpty)
        try await session.apply([.init(action: .addCube, sizeMM: 4)], expectedRevision: session.document.revision)
        let manual = try #require(session.objects.first)
        session.layerHeight = 0.16
        #expect(throws: PersonalContentError.self) { try PrintProjectSession.prepareForCADMove(id: id) }
        try await addBox(cad)
        let before = try Data(contentsOf: folder.appendingPathComponent("print.json"))
        let inspected = try await CADPrintAttachment.inspect(document: cad, id: id, directory: folder)
        #expect(inspected === session && session.cadSourceNeedsUpdate)
        #expect(try Data(contentsOf: folder.appendingPathComponent("print.json")) == before)
        let updated = try await CADPrintAttachment.open(document: cad, id: id, directory: folder, synchronize: true)
        #expect(updated === session && !updated.cadSourceNeedsUpdate && updated.document.layerHeight == 0.16)
        #expect(updated.objects.count == 2 && updated.objects.first?.id == manual.id)
        #expect(updated.objects.first?.meshAsset == manual.meshAsset && updated.objects.first?.cadPlacement == nil)
        #expect(updated.objects.last?.cadPlacement != nil)
        let revision = updated.document.revision
        try PrintProjectSession.prepareForCADMove(id: id)
        let reopened = try await CADPrintAttachment.open(document: cad, id: id, directory: folder, synchronize: true)
        #expect(reopened !== updated && reopened.document.revision == revision && !reopened.cadSourceNeedsUpdate)
        #expect(updated.cadSourceNeedsUpdate && updated.result == nil)
        await #expect(throws: PersonalContentError.self) {
            try await updated.apply([.init(action: .addCube)], expectedRevision: revision)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func cadSyncRetainsTransformedCopiesAndImportsAndFencesStaleDelivery() async throws {
        let id = UUID(), root = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        let folder = root.appendingPathComponent("Printing")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cad = try await FloeCADDocument.create(at: root.appendingPathComponent("Document.floecad"), name: "Bracket")
        defer { cad.close(); try? PrintProjectSession.prepareForCADMove(id: id) }
        try await addBox(cad)
        let session = try await CADPrintAttachment.open(document: cad, id: id, directory: folder)
        let linked = try #require(session.objects.first)
        let first = session.document.plateID
        let raw = try await session.disk.meshAsset(linked.meshAsset)
        let model = root.appendingPathComponent("Insert.stl")
        try stl(raw).write(to: model)
        try await session.apply([
            .init(action: .transform, objectID: linked.id, x: 15, y: -5, axis: 2, degrees: 90, scale: 1.5),
            .init(action: .duplicateObject, objectID: linked.id)
        ], expectedRevision: session.document.revision)
        let duplicate = try #require(session.selectedObjectID)
        try await session.apply([.init(action: .addPlate, name: "Second")], expectedRevision: session.document.revision)
        let second = session.document.plateID
        try await session.apply([.init(action: .moveObject, objectID: duplicate, plateID: second)],
                                expectedRevision: session.document.revision)
        try await session.importModel(model, expectedRevision: session.document.revision)
        let added = try #require(session.selectedObject)
        try await session.apply([
            .init(action: .arrange),
            .init(action: .selectPlate, plateID: first),
            .init(action: .settings, layerHeight: 0.2, processSettings: ["sliceShells": 3])
        ], expectedRevision: session.document.revision)
        let output = try await session.sliceAndWait()
        let receipt = PrinterReceipt(id: UUID(), printer: UUID(), project: id, plate: first, revision: session.document.revision,
            digest: output.deletingPathExtension().lastPathComponent, byteCount: try Data(contentsOf: output).count,
            created: Date(), phase: .sending)
        #expect(PrintDeliveryStore.current(receipt, session))
        let before = try await session.disk.load()
        let old = try #require(before.objects)
        try await addBox(cad, offset: 12)
        #expect(session.cadSourceNeedsUpdate && !session.resultIsCurrent && session.result == nil)
        #expect(!PrintDeliveryStore.current(receipt, session))
        await #expect(throws: CADPrintAttachmentError.self) { _ = try await session.sliceAndWait() }
        try session.releaseSavedSession()
        let stale = try await CADPrintAttachment.open(document: cad, id: id, directory: folder)
        #expect(stale.cadSourceNeedsUpdate && stale.document.revision == before.revision && stale.result == nil)
        let synced = try await CADPrintAttachment.open(document: cad, id: id, directory: folder, synchronize: true)
        let after = try await synced.disk.load()
        let current = try #require(after.objects)
        #expect(!synced.cadSourceNeedsUpdate && after.revision == before.revision + 1)
        #expect(after.plateID == first && after.plates?.map(\.id) == [first, second])
        #expect(after.resultAsset == nil && after.plates?.first?.resultAsset == nil)
        #expect(after.machine == before.machine && after.processSettings == before.processSettings)
        #expect(current.map(\.id) == old.map(\.id) && current.map(\.plateID) == old.map(\.plateID))
        #expect(current.filter { $0.cadPlacement != nil }.count == 2)
        let initial = try #require(after.sourceSnapshot?.initialPlacement)
        let updatedBounds = bounds(try await synced.disk.meshAsset(initial.geometryAsset))
        for (prior, now) in zip(old, current) {
            if now.id == added.id {
                #expect(now.cadPlacement == nil && now.meshAsset == prior.meshAsset)
                continue
            }
            #expect(now.cadPlacement?.sourceGeometrySHA256 == after.sourceSnapshot?.geometrySHA256)
            #expect(now.meshAsset != prior.meshAsset)
            let a = bounds(try await synced.disk.meshAsset(prior.meshAsset))
            let b = bounds(try await synced.disk.meshAsset(now.meshAsset))
            for axis in 0..<2 {
                #expect(abs(a.low[axis] + a.high[axis] - b.low[axis] - b.high[axis]) < 0.001)
                let expected = (updatedBounds.high[1-axis] - updatedBounds.low[1-axis]) * 1.5
                #expect(abs(b.high[axis] - b.low[axis] - expected) < 0.001)
            }
            #expect(abs(a.low[2] - b.low[2]) < 0.001)
        }
        await synced.undo()
        #expect(synced.cadSourceNeedsUpdate && synced.result == nil && synced.document.sourceSnapshot == before.sourceSnapshot)
        await synced.redo()
        #expect(!synced.cadSourceNeedsUpdate && synced.document.sourceSnapshot == after.sourceSnapshot)
    }

    @Test func missingLinkedObjectRejectsSyncAndCacheNeverChangesDirectoryWithDirtySettings() async throws {
        let id = UUID(), root = FileManager.default.temporaryDirectory.appendingPathComponent(id.uuidString)
        let folder = root.appendingPathComponent("Printing")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let cad = try await FloeCADDocument.create(at: root.appendingPathComponent("Document.floecad"), name: "Missing")
        defer { cad.close(); try? PrintProjectSession.prepareForCADMove(id: id) }
        try await addBox(cad)
        let session = try await CADPrintAttachment.open(document: cad, id: id, directory: folder)
        try await session.apply([.init(action: .removeObject), .init(action: .addCube)], expectedRevision: session.document.revision)
        let before = try Data(contentsOf: folder.appendingPathComponent("print.json"))
        try await addBox(cad, offset: 10)
        await #expect(throws: CADPrintAttachmentError.self) {
            _ = try await CADPrintAttachment.open(document: cad, id: id, directory: folder, synchronize: true)
        }
        #expect(try Data(contentsOf: folder.appendingPathComponent("print.json")) == before)
        let other = root.appendingPathComponent("Independent")
        try await PrintProjectDisk(root: other).create(.init(projectID: id))
        session.layerHeight = 0.18
        await #expect(throws: PersonalContentError.self) { _ = try await PrintProjectSession.open(id: id, directory: other) }
        session.discardUnsavedSettings()
        let independent = try await PrintProjectSession.open(id: id, directory: other)
        #expect(independent !== session && !independent.cadSourceNeedsUpdate && independent.objects.isEmpty)
    }

    @Test func exchangeFileKeepsItsZUpOrientationAndOriginalWhileBeingPlacedOnTheBed() async throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("print-placement-\(UUID())")
        try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:temporary) }
        // Unequal dimensions and nonzero height expose an accidental Y/Z swap.
        let original = try box(low:[10,20,30],high:[12,24,36]), bytes = stl(original)
        let sourceURL = temporary.appendingPathComponent("Contract Z-up \(UUID().uuidString.prefix(8)).stl"); try bytes.write(to:sourceURL)
        let service = PersonalContentService.shared
        let record = try await service.importFile(sourceURL,folders:[])
        let request = try await PrintProjectHandoff.personalRequest(record:record,document:nil)
        #expect(request.requiresMeshUnits)
        let child = try await request.prepare("Contract Z-up print \(UUID().uuidString.prefix(8))",1,nil)
        let location = try await service.library().resolve(child.id)
        let disk = PrintProjectDisk(root:location.url.appendingPathComponent("Printing")), saved = try await disk.load()
        let provenance = try #require(saved.sourceSnapshot), placement = try #require(provenance.initialPlacement)
        #expect(provenance.kind == .file && provenance.sourceContentSHA256 == StudioToolOutput.hash(bytes))
        #expect(placement.sourceFrame == .fileCoordinatesZUp)
        #expect(placement.rotationRows == [1,0,0,0,1,0,0,0,1])
        #expect(placement.translationMM == [-11,-22,-30])
        let sourceMesh = try await disk.meshAsset(provenance.geometryAsset), placed = try await disk.mesh(saved)
        #expect(sourceMesh.sha256 == provenance.geometrySHA256)
        #expect(sourceMesh.triangleCount == original.triangleCount && placed.triangleCount == original.triangleCount)
        #expect(bounds(sourceMesh).low == [10,20,30] && bounds(sourceMesh).high == [12,24,36])
        #expect(bounds(placed).low == [-1,-2,0] && bounds(placed).high == [1,2,6])
        #expect(placed == (try placement.applying(to:sourceMesh)))
        #expect(placed.sha256 == placement.geometrySHA256 && saved.meshAsset == placement.geometryAsset)
        _ = try PrintInput(mesh:placed,preset:saved.preset)
        let retained = try await service.originalFile(record.id)
        #expect(try Data(contentsOf:retained) == bytes)
        #expect(try await PrintProjectDisk(root:location.url.appendingPathComponent("Printing")).load().sourceSnapshot?.initialPlacement == placement)
    }

    @Test func initialPlacementNeverScalesOrClipsAnOversizedPartToBypassBedValidation() async throws {
        let source = try box(low:[-150,10,-10],high:[150,18,10]), originalHash = source.sha256
        let prepared = try await PrintInitialPlacement.prepare(source,sourceFrame:.cadWorldYUp)
        #expect(source.sha256 == originalHash)
        #expect(prepared.placement.rotationRows == [1,0,0,0,0,-1,0,1,0])
        #expect(prepared.placement.translationMM == [0,0,-10])
        #expect(bounds(prepared.mesh).low == [-150,-10,0] && bounds(prepared.mesh).high == [150,10,8])
        #expect(prepared.mesh.triangleCount == source.triangleCount)
        #expect(throws:PrintError.outsideBed) { try PrintInput(mesh:prepared.mesh,preset:.genericMarlinPLA) }
        let receipt = try JSONDecoder().decode(PrintInitialPlacement.self,from:JSONEncoder().encode(prepared.placement))
        #expect(receipt == prepared.placement)
        #expect(try receipt.applying(to:source).sha256 == prepared.mesh.sha256)
    }

    @Test func cancellationAndStaleCoverageCannotPublishAChangedCADAsANewPrintOriginal() async throws {
        let service = PersonalContentService.shared, library = try await service.library()
        let source = try await service.create(kind:.cad3D,title:"Contract fenced print source \(UUID().uuidString.prefix(8))")
        let location = try await library.resolve(source.id)
        let document = try await PersonalCADSessions.open(id:source.id,directory:location.url)
        defer { document.close() }
        try await addBox(document)
        let coverage: CADExchangeCoverage, original: Data
        switch document.nativePrintGeometrySnapshot(expectedRevision:document.revision,expectedChangeCount:document.exchangeChangeCount,
            expectedContentSHA256:document.contentSHA256) {
        case .success(let bytes,_,let receipt): original = bytes; coverage = receipt
        default: Issue.record("The actual CAD source has no complete geometry"); return
        }
        let cancelledID = UUID()
        let request = try await PrintProjectHandoff.personalRequest(record:source,document:document,projectID:cancelledID)
        let cancelled = Task { @MainActor in try await request.prepare("Cancelled print \(UUID().uuidString.prefix(8))",1,nil) }
        cancelled.cancel()
        do { _ = try await cancelled.value; Issue.record("Cancelled preparation published a print") }
        catch is CancellationError {}
        #expect(!(try await library.records()).contains { $0.id == cancelledID })
        switch document.nativePrintGeometrySnapshot(expectedRevision:document.revision,expectedChangeCount:document.exchangeChangeCount,
            expectedContentSHA256:document.contentSHA256) {
        case .success(let bytes,_,_): #expect(bytes == original)
        default: Issue.record("Cancellation changed the CAD source")
        }
        let staleID = UUID()
        let stale = try await PrintProjectHandoff.personalRequest(record:source,document:document,projectID:staleID)
        try await addBox(document,offset:20)
        do { _ = try await stale.prepare("Stale print \(UUID().uuidString.prefix(8))",1,coverage); Issue.record("Old source coverage was reused") }
        catch PrintHandoffError.sourceChanged {}
        #expect(!(try await library.records()).contains { $0.id == staleID })
    }
}
#endif
