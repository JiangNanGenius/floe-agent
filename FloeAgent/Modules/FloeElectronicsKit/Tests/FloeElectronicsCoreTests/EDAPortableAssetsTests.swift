// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
@testable import FloeElectronicsCore

@Suite("FloeElectronicsCore.PortableAssetsAndProduction")
struct EDAPortableAssetsTests {
    private func modelFixture() -> (data: Data, reference: EDAFootprintModelReference, asset: EDAProjectAsset) {
        let bytes = Data("ISO-10303-21;\nHEADER;\nFILE_SCHEMA(('CONFIG_CONTROL_DESIGN'));\nENDSEC;\nDATA;\n#1=APPLICATION_CONTEXT('floe');\nENDSEC;\nEND-ISO-10303-21;\n".utf8)
        let blob = ElectronicsRemoteDigest.gitBlobSHA1(byteCount: bytes.count, data: bytes)
        let reference = EDAFootprintModelReference(
            modelID: "model:kicad-packages3d:Resistor_SMD.3dshapes/R_0603_1608Metric.step",
            sourceID: "kicad-packages3d", sourcePath: "Resistor_SMD.3dshapes/R_0603_1608Metric.step",
            fileName: "R_0603_1608Metric.step", format: "step",
            repository: "https://gitlab.com/kicad/libraries/kicad-packages3D",
            revision: String(repeating: "b", count: 40), gitBlobSHA1: blob,
            sha256: ElectronicsRemoteDigest.sha256(bytes), byteCount: bytes.count,
            licenseSourceID: "kicad-footprints", licenseAttribution: "KiCad library contributors")
        let asset = try! EDAProjectAsset.make(from: reference, data: bytes, licenseID: "CC-BY-SA-4.0",
            licenseAttribution: "KiCad library contributors", licenseURL: "https://www.kicad.org/libraries/license/")
        return (bytes, reference, asset)
    }

    private func projectWithModel() -> EDAProject {
        let fixture = modelFixture()
        var project = EDAProject(title: "Portable offline board")
        var footprint = EDAFootprintDefinition(name: "R_0603", pads: [
            .init(number: "1", position: .init(-0.8, 0), size: .init(0.8, 0.9), shape: .rectangle, layers: ["F.Cu", "F.Mask", "F.Paste"]),
            .init(number: "2", position: .init(0.8, 0), size: .init(0.8, 0.9), shape: .rectangle, layers: ["F.Cu", "F.Mask", "F.Paste"])
        ])
        footprint.modelReferences = [fixture.reference]
        let symbol = EDASymbolDefinition(name: "R", referencePrefix: "R", pins: [
            .init(number: "1", position: .init(-5.08, 0)), .init(number: "2", position: .init(5.08, 0))
        ])
        project.symbols = [symbol]; project.footprints = [footprint]
        project.components = [EDAComponent(symbolID: symbol.id, footprintID: footprint.id, reference: "R1", value: "10k",
            fields: ["Manufacturer": "Yageo", "PartNumber": "RC0603FR-0710KL"])]
        project.sheets[0].symbols = [EDASymbolPlacement(componentID: project.components[0].id, position: .init(20, 20))]
        project.boards[0].footprints = [EDAFootprint(definitionID: footprint.id, componentID: project.components[0].id,
            reference: "R1", value: "10k", position: .init(30, 30))]
        return project
    }

    @Test("Legacy v1 project JSON stays byte-exact and decodes without assets")
    func legacyEnvelopeRemainsCompatible() throws {
        let project = projectWithModel()
        let exported = try EDAExchange.export(project, format: .project).files.first!.data
        let object = try #require(JSONSerialization.jsonObject(with: exported) as? [String: Any])
        #expect(object["assets"] == nil)
        #expect(object["format"] as? String == "org.floe.electronics.project")
        #expect(object["version"] as? Int == 1)
        let envelope = try EDAExchange.decodeEnvelope(exported)
        #expect(envelope.assets.isEmpty && envelope.project == project)
        #expect(try EDAExchange.decodeProject(exported) == project)

        let legacyBytes = Data("{\"format\":\"org.floe.electronics.project\",\"version\":1,\"project\":\(String(decoding: try JSONEncoder().encode(project), as: UTF8.self))}".utf8)
        #expect(try EDAExchange.decodeEnvelope(legacyBytes).project == project)
    }

    @Test("Portable envelope verifies SHA, Git blob, license, bounds and referenced ownership")
    func portableEnvelopeRoundTripAndTamperRejection() throws {
        let project = projectWithModel()
        let fixture = modelFixture()
        let data = try EDAExchange.export(project, format: .project, assets: [fixture.asset]).files.first!.data
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect((object["assets"] as? [[String: Any]])?.count == 1)
        let decoded = try EDAExchange.decodeEnvelope(data)
        #expect(decoded.project == project && decoded.assets == [fixture.asset])

        var tamperedAsset = fixture.asset
        tamperedAsset.data = Data("corrupted model payload with different hash".utf8)
        #expect(throws: EDAError.self) { try EDAExchange.export(project, format: .project, assets: [tamperedAsset]) }

        var unlicensed = fixture.asset; unlicensed.licenseAttribution = ""
        #expect(throws: EDAError.self) { try EDAExchange.export(project, format: .project, assets: [unlicensed]) }

        var orphan = project; orphan.footprints[0].modelReferences = nil
        #expect(throws: EDAError.self) { try EDAExchange.export(orphan, format: .project, assets: [fixture.asset]) }

        var unknown = object
        var rawAssets = try #require(object["assets"] as? [[String: Any]])
        rawAssets[0]["unexpected"] = true
        unknown["assets"] = rawAssets
        let unknownData = try JSONSerialization.data(withJSONObject: unknown)
        #expect(throws: EDAError.self) { try EDAExchange.decodeEnvelope(unknownData) }

        #expect(throws: EDAError.self) {
            try EDAPortableAssets.validate([fixture.asset], options: .init(maximumAssets: 1, maximumTotalBytes: fixture.asset.byteCount - 1))
        }
    }

    @Test("Embedded assets install into the verified cache offline and repair corrupt bytes")
    func offlineInstallationAndRepair() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floe-portable-cache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = projectWithModel()
        let fixture = modelFixture()
        let store = ElectronicsRemoteStore(root: root)
        let reference = project.footprints[0].modelReferences![0]
        #expect(await store.cachedModel(reference: reference) == nil)

        let missing = EDAPortableAssets.inspect(project: project)
        #expect(missing.missingCount == 1 && !missing.canReopenOffline)

        try await store.installEmbeddedAsset(fixture.asset)
        #expect(await store.verifiedModelData(reference: reference) == fixture.data)
        let isCached = await store.cachedModel(reference: reference) != nil
        let ready = EDAPortableAssets.inspect(project: project, embedded: [fixture.asset], isCached: { _ in isCached })
        #expect(ready.canReopenOffline && ready.availableCount == 1 && ready.embeddedCount == 1 && ready.cachedCount == 1)

        try Data("corrupt cache bytes".utf8).write(to: try #require(await store.cachedModel(reference: reference)?.url))
        #expect(await store.cachedModel(reference: reference) == nil)
        try await store.installEmbeddedAsset(fixture.asset)
        #expect(await store.verifiedModelData(reference: reference) == fixture.data)
    }

    @Test("Grouped BOM and production preflight surface real sync, plating, zone and metadata findings")
    func productionReviewFindings() throws {
        var project = projectWithModel()
        let symbol = project.symbols[0], footprint = project.footprints[0]
        project.components.append(.init(symbolID: symbol.id, footprintID: footprint.id, reference: "R10", value: "10k",
            fields: ["Manufacturer": "Yageo", "PartNumber": "RC0603FR-0710KL"]))
        project.components.append(.init(symbolID: symbol.id, footprintID: footprint.id, reference: "R2", value: "10k"))
        project.components.append(.init(symbolID: symbol.id, footprintID: footprint.id, reference: "C1", value: "100n",
            excludedVariants: ["Default"]))
        project.sheets[0].symbols.append(.init(componentID: project.components[1].id, position: .init(40, 20)))
        project.sheets[0].symbols.append(.init(componentID: project.components[2].id, position: .init(60, 20)))
        project.sheets[0].wires = [
            .init(points: [.init(14.92, 20), .init(34.92, 20)]),
            .init(points: [.init(25.08, 20), .init(25.08, 35), .init(54.92, 35), .init(54.92, 20)])
        ]
        project.sheets[0].junctions = [.init(position: .init(25.08, 20))]
        project.sheets[0].labels = [.init(name: "SIG", position: .init(25.08, 20), scope: .global)]
        var board = project.boards[0]
        board.outline = [.init(0, 0), .init(120, 0), .init(120, 90), .init(0, 90)]
        board.holes = [.init(position: .init(5, 5), diameter: 1.0, plated: false)]
        board.zones = [.init(netID: "", outline: [.init(2, 2), .init(110, 2), .init(110, 80), .init(2, 80)], thermal: false)]
        project.boards[0] = board

        let lines = try EDAProductionReview.groupedBOM(project: project, variant: "Default")
        #expect(lines.count == 2)
        let rGroup = try #require(lines.first { $0.partNumber == "RC0603FR-0710KL" })
        #expect(rGroup.quantity == 2 && rGroup.references == ["R1", "R10"])

        let report = try EDAProductionReview.review(project: project, boardID: board.id)
        #expect(!report.canExportProductionPackage)
        #expect(report.excludedParts == 1)
        #expect(report.blockers.contains { $0.code == "zone_fill_not_current" })
        #expect(report.blockers.contains { $0.code == "not_on_board" && ($0.reference == "R10" || $0.reference == "R2") })
        #expect(report.warnings.contains { $0.code == "missing_part_number" && $0.reference == "R2" })
        #expect(report.formatReadiness.first { $0.format == "gerber" }?.ready == false)
        #expect(report.formatReadiness.first { $0.format == "bom" }?.ready == true)

        var editor = try EDAEditingSession(project: project)
        let forward = try EDAForwardAnnotation.plan(editor.project, boardID: board.id)
        #expect(forward.canApply)
        try EDAForwardAnnotation.apply(forward, to: &editor)
        var synced = editor.project
        for index in synced.boards[0].footprints.indices {
            synced.boards[0].footprints[index].position = .init(30 + Double(index) * 15, 40)
        }
        let net = try #require(EDAConnectivity.derive(synced).nets.first { $0.name == "SIG" })
        synced.boards[0].zones[0].netID = net.id
        try editor.apply([.putBoard(synced.boards[0])], expectedRevision: editor.project.revision)
        _ = try editor.refillCopper(boardID: board.id, expectedRevision: editor.project.revision)
        let clean = try EDAProductionReview.review(project: editor.project, boardID: board.id)
        #expect(clean.blockers.isEmpty, "Unexpected blockers: \(clean.blockers)")
        #expect(clean.canExportProductionPackage)
    }

    @Test("Batch replacement commits atomically, undoes together and restores single-part library packages")
    func atomicBatchReplacementAndLibraryReuse() async throws {
        var project = EDAProject(title: "Batch replacement")
        let oldSymbol = EDASymbolDefinition(name: "R-old", referencePrefix: "R", pins: [
            .init(number: "1", position: .init(-5.08, 0)), .init(number: "2", position: .init(5.08, 0))
        ])
        let oldFootprint = EDAFootprintDefinition(name: "0603", pads: [
            .init(number: "1", position: .init(-0.8, 0)), .init(number: "2", position: .init(0.8, 0))
        ])
        let sourceBytes = Data("(footprint \"0805\")".utf8)
        let license = EDALibraryLicense(id: "CC-BY-SA-4.0", attribution: "KiCad contributors", text: "License text")
        let newSymbol = EDASymbolDefinition(id: oldSymbol.id, name: "R-new", referencePrefix: "R", pins: oldSymbol.pins)
        let newFootprint = EDAFootprintDefinition(id: oldFootprint.id, name: "0805", pads: oldFootprint.pads)
        let source = EDALibrarySource(path: "Resistor_SMD.pretty/R_0805.kicad_mod", data: sourceBytes)
        let part = EDALibraryPart(id: "footprint:Resistor_SMD:R_0805", name: "0805", kind: .footprint, category: "passive",
            manufacturer: "Yageo", parameters: ["Value": "4.7k", "PartNumber": "RC0805FR-074K7L"],
            symbol: newSymbol, footprint: newFootprint,
            pinMap: .init(pinToPads: ["1": ["1"], "2": ["2"]]), sources: [source])
        let package = EDALibraryPackage(id: "floe.remote.kicad-footprints.footprint.0123456789abcdef", version: "1.0.0",
            title: "0805", parts: [part], licenses: [license],
            sourcePayloads: ["Resistor_SMD.pretty/R_0805.kicad_mod": sourceBytes])
        let snapshot = try EDALibrarySnapshot(package: package, partID: part.id)

        let adopted = try EDALibraryProject.adopt(snapshot, into: &project)
        let oldAdopted = try EDALibraryProject.adopt(snapshot, into: &project)
        #expect(adopted == oldAdopted)
        for index in 0..<2 {
            let component = EDAComponent(symbolID: adopted.symbolID!, footprintID: adopted.footprintID,
                reference: "R\(index + 1)", value: "10k", fields: [EDALibraryProject.snapshotField: adopted.snapshotSHA256])
            project.components.append(component)
            project.sheets[0].symbols.append(.init(componentID: component.id, position: .init(Double(index) * 20, 10)))
            project.boards[0].footprints.append(.init(definitionID: adopted.footprintID!, componentID: component.id,
                reference: component.reference, value: "10k", position: .init(Double(index) * 20, 20)))
        }
        let storeRoot = FileManager.default.temporaryDirectory.appendingPathComponent("floe-batch-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: storeRoot) }
        let store = try await EDAProjectStore.create(root: storeRoot, project: project)
        let loaded = try await store.load()
        var editor = try EDAEditingSession(project: loaded.project, savedDigest: loaded.digest)

        let plan = try EDALibraryBatchReplacement.preview(snapshot: snapshot, componentIDs: project.components.map(\.id), project: editor.project)
        #expect(plan.canApply && plan.items.count == 2)
        #expect(plan.requiredDifferenceCodes.contains("device_identity"))
        var unaccepted = editor.project
        #expect(throws: EDAError.self) {
            try EDALibraryBatchReplacement.apply(plan, acceptedDifferences: [], in: &unaccepted)
        }
        try editor.transaction(expectedRevision: loaded.project.revision) { value in
            _ = try EDALibraryBatchReplacement.apply(plan, acceptedDifferences: Set(plan.requiredDifferenceCodes), in: &value)
        }
        let saved = try await store.save(editor.project, expectedRevision: loaded.project.revision, expectedDigest: loaded.digest)
        #expect(saved.project.revision == loaded.project.revision + 1)
        #expect(saved.project.components.allSatisfy { $0.value == "4.7k" && $0.fields["PartNumber"] == "RC0805FR-074K7L" })
        #expect(saved.project.boards[0].footprints.allSatisfy { $0.value == "4.7k" })
        let reopened = try await store.load()
        #expect(reopened == saved)
        try editor.undo(expectedRevision: saved.project.revision)
        #expect(editor.project.components.allSatisfy { $0.value == "10k" })

        let restored = EDALibraryProject.restorablePackages(in: project)
        #expect(restored.count == 1 && restored.first?.id == package.id)
        #expect(try EDALibraryDigest.sha256(EDALibraryDigest.encoded(restored[0])) == snapshot.packageSHA256)

        var locked = project
        locked.boards[0].footprints[0].locked = true
        let blocked = try EDALibraryBatchReplacement.preview(snapshot: snapshot, filter: .init(referencePrefix: "R"), project: locked)
        #expect(!blocked.canApply && blocked.blockingReasons.contains { $0.contains("locked") })
        _ = store
    }
}
