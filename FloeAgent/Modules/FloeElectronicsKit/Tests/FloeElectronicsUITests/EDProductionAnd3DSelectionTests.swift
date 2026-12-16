// SPDX-License-Identifier: MPL-2.0
import XCTest
import Foundation
import SceneKit
import simd
@testable import FloeElectronicsUI
import FloeElectronicsCore

private struct TriangleBoardModelLoader: EDBoard3DModelLoading {
    func loadModel(_ reference: EDAFootprintModelReference,
                   cancellation: EDBoard3DModelCancellation) async throws -> EDBoard3DModelGeometry {
        let part = EDBoard3DModelPart(name: "Body",
            positions: [SIMD3(0, 0, 0), SIMD3(1, 0, 0), SIMD3(0, 1, 0)],
            normals: [SIMD3(0, 0, 1), SIMD3(0, 0, 1), SIMD3(0, 0, 1)],
            indices: [0, 1, 2])
        return EDBoard3DModelGeometry(parts: [part], triangleCount: 1, bufferBytes: part.retainedBytes)
    }
}

@MainActor final class EDProductionAnd3DSelectionTests: XCTestCase {
    private func makeProject() -> (EDAProject, EDASymbolPlacement, EDAFootprint, EDAFootprintModelReference, EDAProjectAsset) {
        let bytes = Data("ISO-10303-21;\nDATA;\n#1=APPLICATION_CONTEXT('ui-test');\nENDSEC;\nEND-ISO-10303-21;\n".utf8)
        let blob = ElectronicsRemoteDigest.gitBlobSHA1(byteCount: bytes.count, data: bytes)
        let reference = EDAFootprintModelReference(modelID: "model:kicad-packages3d:R_0603.step",
            sourceID: "kicad-packages3d", sourcePath: "Resistor_SMD.3dshapes/R_0603.step",
            fileName: "R_0603.step", format: "step",
            repository: "https://gitlab.com/kicad/libraries/kicad-packages3D",
            revision: String(repeating: "a", count: 40), gitBlobSHA1: blob,
            sha256: ElectronicsRemoteDigest.sha256(bytes), byteCount: bytes.count,
            licenseSourceID: "kicad-footprints", licenseAttribution: "KiCad contributors")
        let asset = try! EDAProjectAsset.make(from: reference, data: bytes,
            licenseID: "CC-BY-SA-4.0", licenseAttribution: "KiCad contributors")
        let symbol = EDASymbolDefinition(name: "R", referencePrefix: "R", pins: [
            .init(number: "1", position: .init(-5.08, 0)), .init(number: "2", position: .init(5.08, 0))
        ], graphics: [.rectangle(.init(-2.54, -1.27), .init(2.54, 1.27), width: 0.2)])
        var footprint = EDAFootprintDefinition(name: "0603", pads: [
            .init(number: "1", position: .init(-0.8, 0), size: .init(0.8, 0.9), layers: ["F.Cu", "F.Mask", "F.Paste"]),
            .init(number: "2", position: .init(0.8, 0), size: .init(0.8, 0.9), layers: ["F.Cu", "F.Mask", "F.Paste"])
        ])
        footprint.modelReferences = [reference]
        var project = EDAProject(title: "3D selection & batch")
        project.symbols = [symbol]; project.footprints = [footprint]
        project.components = [EDAComponent(symbolID: symbol.id, footprintID: footprint.id, reference: "R1", value: "10k")]
        let placement = EDASymbolPlacement(componentID: project.components[0].id, position: .init(20, 20))
        let instance = EDAFootprint(definitionID: footprint.id, componentID: project.components[0].id,
            reference: "R1", value: "10k", position: .init(30, 30))
        project.sheets[0].symbols = [placement]
        project.boards[0].footprints = [instance]
        return (project, placement, instance, reference, asset)
    }

    func test3DSelectionHighlightNodeLookupAndCrossProbe() async throws {
        let (project, placement, instance, _, _) = makeProject()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floe-3d-probe-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await EDAProjectStore.create(root: root.appendingPathComponent("Electronics"), project: project)
        let session = try await EDWorkbenchSession(store: store)

        session.selection = .init(context: .schematic(sheetID: project.sheets[0].id), objectIDs: [placement.id])
        let toBoard = try session.makeCrossProbeRequest()
        let boardTarget = try await session.crossProbe(toBoard)
        XCTAssertEqual(boardTarget.objectID, instance.id)
        XCTAssertEqual(session.selection, .init(context: .board(boardID: project.boards[0].id), objectIDs: [instance.id]))

        await session.board3DRenderer.load(project: session.project, boardID: project.boards[0].id, loader: TriangleBoardModelLoader())
        await session.board3DRenderer.waitUntilIdle()
        XCTAssertEqual(session.board3DRenderer.renderedModelCount, 1)
        let modelNode = try XCTUnwrap(session.board3DRenderer.scene.rootNode.childNode(
            withName: "electronics.3d.model." + instance.id.uuidString, recursively: true))
        let mesh = try XCTUnwrap(modelNode.childNodes.first)
        XCTAssertEqual(EDBoard3DRenderer.footprintID(from: mesh), instance.id)

        session.board3DRenderer.select(footprintIDs: [instance.id])
        XCTAssertEqual(session.board3DRenderer.selectedFootprintIDs, [instance.id])
        XCTAssertNotNil(modelNode.childNode(withName: "electronics.3d.selectionMarker", recursively: false))
        session.board3DRenderer.select(footprintIDs: [])
        XCTAssertNil(modelNode.childNode(withName: "electronics.3d.selectionMarker", recursively: false))

        let toSchematic = try session.makeCrossProbeRequest()
        let schematicTarget = try await session.crossProbe(toSchematic)
        XCTAssertEqual(schematicTarget.objectID, placement.id)
        XCTAssertEqual(session.selection.context, .schematic(sheetID: project.sheets[0].id))
        await session.close()
    }

    func testSessionBatchReplacementUndoAndPortableExportEmbedding() async throws {
        var (project, _, instance, reference, asset) = makeProject()
        let second = EDAComponent(symbolID: project.components[0].symbolID, footprintID: project.components[0].footprintID,
            reference: "R2", value: "10k")
        project.components.append(second)
        project.sheets[0].symbols.append(.init(componentID: second.id, position: .init(40, 20)))
        project.boards[0].footprints.append(.init(definitionID: instance.definitionID, componentID: second.id,
            reference: "R2", value: "10k", position: .init(45, 30)))

        let newSymbol = EDASymbolDefinition(id: project.symbols[0].id, name: "R-new", referencePrefix: "R", pins: project.symbols[0].pins,
            graphics: project.symbols[0].graphics)
        let newFootprint = EDAFootprintDefinition(id: project.footprints[0].id, name: "0805", pads: project.footprints[0].pads)
        let raw = Data("(footprint \"0805\")".utf8)
        let part = EDALibraryPart(id: "footprint:Resistor_SMD:R_0805", name: "0805", kind: .footprint, category: "passive",
            parameters: ["Value": "4.7k", "PartNumber": "RC0805FR-074K7L"], symbol: newSymbol, footprint: newFootprint,
            pinMap: .init(pinToPads: ["1": ["1"], "2": ["2"]]),
            sources: [.init(path: "Resistor_SMD.pretty/R_0805.kicad_mod", data: raw)])
        let package = EDALibraryPackage(id: "floe.remote.kicad-footprints.footprint.batch01", version: "1.0.0",
            title: "0805", parts: [part], licenses: [.init(id: "CC-BY-SA-4.0", attribution: "KiCad", text: "License")],
            sourcePayloads: ["Resistor_SMD.pretty/R_0805.kicad_mod": raw])
        let snapshot = try EDALibrarySnapshot(package: package, partID: part.id)

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floe-session-batch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try await EDAProjectStore.create(root: root.appendingPathComponent("Electronics"), project: project)
        let session = try await EDWorkbenchSession(store: store)
        let embeddedAsset = asset
        session.portableAssetLoader = { _ in [embeddedAsset] }
        session.assetInspector = { project in
            EDAPortableAssets.inspect(project: project, embedded: [embeddedAsset], isCached: { _ in true })
        }

        let plan = try EDALibraryBatchReplacement.preview(snapshot: snapshot,
            componentIDs: session.project.components.map(\.id), project: session.project)
        XCTAssertTrue(plan.canApply)
        let changed = try await session.replaceBatchLibrary(plan, acceptedDifferences: Set(plan.requiredDifferenceCodes))
        XCTAssertEqual(changed.count, 2)
        XCTAssertEqual(session.revision, 1)
        XCTAssertTrue(session.canUndo)
        XCTAssertTrue(session.project.components.allSatisfy { $0.value == "4.7k" })

        let bundle = try await session.export(format: .project, boardID: nil, variant: "Default")
        let file = try XCTUnwrap(bundle.files.first)
        let decoded = try EDAExchange.decodeEnvelope(file.data)
        XCTAssertEqual(decoded.assets, [embeddedAsset])
        XCTAssertEqual(decoded.project.components.count, 2)

        try await session.undo(expectedRevision: 1)
        XCTAssertEqual(session.revision, 2)
        XCTAssertTrue(session.project.components.allSatisfy { $0.value == "10k" })
        let report = await session.assetInspector?(session.project)
        XCTAssertEqual(report?.canReopenOffline, true)
        _ = reference
        await session.close()
    }
}
