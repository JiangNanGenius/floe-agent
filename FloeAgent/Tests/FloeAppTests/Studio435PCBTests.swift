// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeTools
import FloeElectronicsCore
import FloeElectronicsUI
@testable import FloeApp

@MainActor @Suite("Studio435 PCB production delivery", .serialized)
struct Studio435PCBTests {
    private func scratch(_ label: String) throws -> URL {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Studio435PCB-" + label + "-" + UUID().uuidString, isDirectory: true)
            .standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func record(for project: EDAProject) -> PersonalContentRecord {
        .init(id: project.id, kind: .electronics, title: project.title,
              createdAt: project.createdAt, modifiedAt: project.modifiedAt,
              folders: [], relativePath: project.title)
    }

    func stepModel() -> (data: Data, reference: EDAFootprintModelReference, asset: EDAProjectAsset) {
        // A legal minimal STEP payload with unique bytes per call so the shared
        // simulator cache never collides with another owner's fixture.
        let bytes = Data("""
        ISO-10303-21;
        HEADER;
        FILE_DESCRIPTION(('Studio435 \(UUID().uuidString)'),'2;1');
        FILE_NAME('R_0603.step','2026-12-20T00:00:00',(''),(''),'','','');
        FILE_SCHEMA(('CONFIG_CONTROL_DESIGN'));
        ENDSEC;
        DATA;
        #1=APPLICATION_CONTEXT('core data for automotive mechanical design processes');
        ENDSEC;
        END-ISO-10303-21;
        """.utf8)
        let blob = ElectronicsRemoteDigest.gitBlobSHA1(byteCount: bytes.count, data: bytes)
        let reference = EDAFootprintModelReference(
            modelID: "model:kicad-packages3d:Studio435/R_0603_\(UUID().uuidString.prefix(8)).step",
            sourceID: "kicad-packages3d", sourcePath: "Resistor_SMD.3dshapes/R_0603_1608Metric.step",
            fileName: "R_0603_1608Metric.step", format: "step",
            repository: "https://gitlab.com/kicad/libraries/kicad-packages3D",
            revision: String(repeating: "c", count: 40), gitBlobSHA1: blob,
            sha256: ElectronicsRemoteDigest.sha256(bytes), byteCount: bytes.count,
            licenseSourceID: "kicad-footprints", licenseAttribution: "KiCad library contributors")
        let asset = try! EDAProjectAsset.make(from: reference, data: bytes, licenseID: "CC-BY-SA-4.0",
            licenseAttribution: "KiCad library contributors", licenseURL: "https://www.kicad.org/libraries/license/",
            modifications: "Test fixture comment only.")
        return (bytes, reference, asset)
    }

    /// Two-layer board with one linked R1 (plated THT pad + mask/paste + silk),
    /// a bottom track, and one NPTH mounting hole. Passes all five exporters.
    func productionProject(model: EDAFootprintModelReference? = nil) -> EDAProject {
        var project = EDAProject(title: "Studio435 production")
        project.revision = 4
        let symbol = EDASymbolDefinition(name: "R", referencePrefix: "R", pins: [
            .init(number: "1", position: .init(-5.08, 0), type: .passive),
            .init(number: "2", position: .init(5.08, 0), type: .passive)
        ])
        var footprint = EDAFootprintDefinition(name: "THT-0603", pads: [
            .init(number: "1", position: .init(-1, 0), size: .init(1.8, 1.8), drill: 0.8,
                  layers: ["F.Cu", "B.Cu", "F.Mask"], drillPlated: true),
            .init(number: "2", position: .init(1, 0), size: .init(1.8, 1.8),
                  layers: ["F.Cu", "F.Mask", "F.Paste"])
        ], graphics: [.rectangle(.init(-1.6, -1), .init(1.6, 1), width: 0.12)])
        footprint.graphicLayers = [.init(layerID: "F.SilkS", kind: .silkscreen)]
        footprint.modelReferences = model.map { [$0] }
        project.symbols = [symbol]
        project.footprints = [footprint]
        let component = EDAComponent(symbolID: symbol.id, footprintID: footprint.id,
                                     reference: "R1", value: "10k",
                                     fields: ["Manufacturer": "Yageo", "PartNumber": "RC0603FR-0710KL"])
        project.components = [component]
        project.sheets[0].symbols = [.init(componentID: component.id, position: .init(20, 20))]
        var board = EDABoard(outline: [.init(0, 0), .init(40, 0), .init(40, 30), .init(0, 30)])
        board.edgePlated = false
        board.footprints = [.init(definitionID: footprint.id, componentID: component.id,
                                  reference: "R1", value: "10k", position: .init(10, 10))]
        board.drcConstraints = .init(minimumCopperClearance: 0.2, minimumTrackWidth: 0.2,
                                     minimumViaDiameter: 0.5, minimumViaDrill: 0.25, minimumViaAnnularWidth: 0.1)
        board.holes = [.init(position: .init(35, 25), diameter: 1.2, plated: false)]
        board.graphics = [.line(.init(2, 2), .init(12, 2), width: 0.15)]
        board.graphicLayers = [.init(layerID: "F.SilkS", kind: .silkscreen)]
        project.boards = [board]
        return project
    }

    func writeImportedOriginal(_ project: EDAProject, assets: [EDAProjectAsset],
                                       directory: URL) throws {
        let imported = directory.appendingPathComponent("Electronics/Imported", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        let data = try EDAExchange.export(project, format: .project, assets: assets).files.first!.data
        try data.write(to: imported.appendingPathComponent("Original.floeeda"), options: .withoutOverwriting)
        struct Receipt: Encodable {
            let sourceProjectID: UUID
            let importedProjectID: UUID
            let sourceRevision: UInt64
            let sourceSHA256: String
        }
        try JSONEncoder().encode(Receipt(sourceProjectID: project.id, importedProjectID: project.id,
            sourceRevision: project.revision, sourceSHA256: previewHash(data)))
            .write(to: imported.appendingPathComponent("Import.json"), options: .withoutOverwriting)
    }

    @Test("Production review runs real ERC, DRC and library snapshot integrity checks")
    func coreReviewRunsERCAndDRCAndLibraryChecks() throws {
        var project = productionProject()
        let boardID = project.boards[0].id
        let clean = try EDAProductionReview.review(project: project, boardID: boardID)
        #expect(clean.canExportProductionPackage, "Unexpected blockers: \(clean.blockers)")
        #expect(clean.ercErrorCount == 0 && clean.drcErrorCount == 0)
        #expect(clean.formatReadiness.allSatisfy { $0.ready })

        // ERC error: two output pins wired together with a no-connect marker.
        var ercProject = productionProject()
        let outputSymbol = EDASymbolDefinition(name: "Driver", referencePrefix: "U", pins: [
            .init(number: "1", position: .zero, type: .output)
        ])
        ercProject.symbols.append(outputSymbol)
        let driver = EDAComponent(symbolID: outputSymbol.id, reference: "U1", value: "BUF")
        let driver2 = EDAComponent(symbolID: outputSymbol.id, reference: "U2", value: "BUF")
        ercProject.components.append(contentsOf: [driver, driver2])
        ercProject.sheets[0].symbols.append(.init(componentID: driver.id, position: .init(50, 20)))
        ercProject.sheets[0].symbols.append(.init(componentID: driver2.id, position: .init(60, 20)))
        ercProject.sheets[0].wires.append(.init(points: [.init(50, 20), .init(60, 20)]))
        ercProject.sheets[0].noConnects = [.init(position: .init(50, 20))]
        let ercReport = try EDAProductionReview.review(project: ercProject, boardID: ercProject.boards[0].id)
        #expect(ercReport.canExportProductionPackage == false)
        #expect(ercReport.blockers.contains { $0.code == "connected_no_connect" && $0.objectID == driver.id })
        #expect(ercReport.blockers.contains { $0.code == "conflicting_outputs" })
        #expect(ercReport.ercErrorCount ?? 0 > 0)

        // DRC error: two tracks on different nets overlap on F.Cu.
        var drcProject = productionProject()
        drcProject.boards[0].tracks = [
            .init(netID: "A", width: 0.4, points: [.init(5, 20), .init(20, 20)]),
            .init(netID: "B", width: 0.4, points: [.init(10, 20), .init(25, 20)])
        ]
        let drcReport = try EDAProductionReview.review(project: drcProject, boardID: drcProject.boards[0].id)
        #expect(drcReport.canExportProductionPackage == false)
        #expect(drcReport.blockers.contains { $0.code == "drc_copperClearance" })
        #expect(drcReport.drcErrorCount ?? 0 > 0)

        // Dangling library snapshot on a bound symbol/footprint blocks delivery.
        var libraryProject = productionProject()
        libraryProject.symbols[0].fields[EDALibraryProject.snapshotField] = String(repeating: "a", count: 64)
        libraryProject.footprints[0].fields[EDALibraryProject.snapshotField] = String(repeating: "b", count: 64)
        let libraryReport = try EDAProductionReview.review(project: libraryProject, boardID: libraryProject.boards[0].id)
        #expect(libraryReport.blockers.contains { $0.code == "library_snapshot_invalid" })
    }

    @Test("Embedded original receipt distinguishes absent, verified and tampered content")
    func embeddedReceiptDetectsTampering() throws {
        let directory = try scratch("receipt")
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = stepModel()
        let project = productionProject(model: model.reference)
        #expect(ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: project.id) == .absent)
        try writeImportedOriginal(project, assets: [model.asset], directory: directory)
        #expect(ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: project.id) == .verified([model.asset]))
        #expect(ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: UUID()) != .absent)

        let originalURL = directory.appendingPathComponent("Electronics/Imported/Original.floeeda")
        var bytes = try Data(contentsOf: originalURL)
        bytes[bytes.count - 2] ^= 0x01
        try bytes.write(to: originalURL)
        if case .invalid = ElectronicsProjectSnapshot.embeddedContentFromOriginal(directory: directory, projectID: project.id) {
            // Expected: tampered original must never be treated as "no embedded assets".
        } else {
            Issue.record("Tampered Original.floeeda was not classified as invalid")
        }
    }

    @Test("Model restore fills only missing cache slots and never overwrites existing files or edits design")
    func restoreModelsIsNonOverwritingAndOffline() async throws {
        let directory = try scratch("restore")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheRoot = directory.appendingPathComponent("Cache", isDirectory: true)
        let store = ElectronicsRemoteStore(root: cacheRoot)
        let model = stepModel()
        var project = productionProject(model: model.reference)
        project.revision = 9
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let before = try encoder.encode(project)

        try FileManager.default.createDirectory(at: cacheRoot.appendingPathComponent("Models"), withIntermediateDirectories: true)
        let first = try await ElectronicsProjectSnapshot.restoreMissingModels(project: project, embedded: [model.asset], root: cacheRoot)
        #expect(first == 1)
        #expect(await store.verifiedModelData(reference: model.reference) == model.data)
        #expect(await store.verifiedPortableModel(reference: model.reference)?.licenseAttribution == "KiCad library contributors")
        #expect(try encoder.encode(project) == before)

        let second = try await ElectronicsProjectSnapshot.restoreMissingModels(project: project, embedded: [model.asset], root: cacheRoot)
        #expect(second == 0)

        // A corrupt existing cache entry is reported as occupied, never overwritten.
        let cachedURL = try #require(await store.cachedModel(reference: model.reference)?.url)
        try Data("foreign-existing-bytes".utf8).write(to: cachedURL)
        let items = await ElectronicsProjectSnapshot.inspectModelCaches(project: project, embedded: [model.asset], root: cacheRoot)
        #expect(items.first?.state == .occupiedCache)
        let third = try await ElectronicsProjectSnapshot.restoreMissingModels(project: project, embedded: [model.asset], root: cacheRoot)
        #expect(third == 0)
        #expect(try Data(contentsOf: cachedURL) == Data("foreign-existing-bytes".utf8))
        #expect(try encoder.encode(project) == before)
    }

    @Test("Delivery fingerprint, inspect and formal export are bound to the exact saved revision")
    func formalDeliveryIsCompleteAndRevisionBound() async throws {
        let directory = try scratch("formal")
        defer { try? FileManager.default.removeItem(at: directory) }
        let project = productionProject()
        _ = try await EDAProjectStore.create(root: directory.appendingPathComponent("Electronics"), project: project)
        let item = record(for: project)
        let saved = try ElectronicsSavedSnapshot(id: project.id, directory: directory)

        let token = try await StudioPCBDelivery.fingerprint(record: item, directory: directory)
        #expect(token.count == 64)
        #expect(try await StudioPCBDelivery.fingerprint(record: item, directory: directory) == token)

        let findings = try await StudioPCBDelivery.inspect(record: item, directory: directory, boardID: nil, variant: nil)
        #expect(!findings.contains { $0.severity == .blocker }, "Unexpected blockers: \(findings)")
        #expect(findings.allSatisfy { $0.area == "pcb" })

        let output = try scratch("formal-out")
        defer { try? FileManager.default.removeItem(at: output) }
        let files = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: nil,
                                                       variant: nil, destination: output, draft: false)
        let names = Set(files.map(\.lastPathComponent))
        #expect(names.contains("Copper-L01.gbr"))
        #expect(names.contains("Outline.gbr"))
        #expect(names.contains("Gerber-manifest.json"))
        #expect(names.contains("Drill-PTH-L01-L02.drl"))
        #expect(names.contains("Drill-NPTH-L01-L02.drl"))
        #expect(names.contains("Excellon-manifest.json"))
        #expect(names.contains("Mask-Top.gbr"))
        #expect(names.contains("Paste-Top.gbr"))
        #expect(names.contains("Legend-Top.gbr"))
        #expect(names.contains("BOM.csv"))
        #expect(names.contains("Positions.csv"))
        #expect(names.contains("PCBProduction.json"))
        #expect(!names.contains { $0.hasPrefix("Draft-") })

        let manifest = try JSONDecoder().decode(StudioPCBDelivery.Manifest.self,
            from: Data(contentsOf: output.appendingPathComponent("PCBProduction.json")))
        #expect(manifest.projectID == project.id && manifest.revision == project.revision)
        #expect(manifest.sourceSHA256 == saved.digest && manifest.draft == false)
        for entry in manifest.files {
            let data = try Data(contentsOf: output.appendingPathComponent(entry.name))
            #expect(data.count == entry.bytes && previewHash(data) == entry.sha256)
        }
        #expect(try await ElectronicsSavedSnapshot(id: project.id, directory: directory).bytes == saved.bytes)

        // A non-empty destination is refused rather than overwritten.
        await #expect(throws: StudioPCBDeliveryError.self) {
            _ = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: nil,
                                                   variant: nil, destination: output, draft: false)
        }

        // Any later edit changes the fingerprint and invalidates the old review.
        var edited = project
        edited.revision = 5
        edited.components[0].reference = ""
        let store = try EDAProjectStore(root: directory.appendingPathComponent("Electronics"), projectID: project.id)
        _ = try await store.save(edited, expectedRevision: 4, expectedDigest: saved.digest)
        let nextToken = try await StudioPCBDelivery.fingerprint(record: item, directory: directory)
        #expect(nextToken != token)
        let nextFindings = try await StudioPCBDelivery.inspect(record: item, directory: directory, boardID: nil, variant: nil)
        #expect(nextFindings.contains { $0.severity == .blocker && $0.code == "unannotated_component" })
        let fresh = try scratch("formal-blocked")
        defer { try? FileManager.default.removeItem(at: fresh) }
        await #expect(throws: StudioPCBDeliveryError.self) {
            _ = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: nil,
                                                   variant: nil, destination: fresh, draft: false)
        }
    }

    @Test("Draft export keeps readable BOM, positions and ERC/DRC reports while copper is blocked")
    func draftExportRetainsReadableResults() async throws {
        let directory = try scratch("draft")
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = productionProject()
        var zone = EDACopperFill.newZone(netID: "", layer: "F.Cu",
            outline: [.init(2, 2), .init(30, 2), .init(30, 25), .init(2, 25)])
        zone.fillRevision = nil
        zone.filledPolygons = []
        project.boards[0].zones = [zone]
        _ = try await EDAProjectStore.create(root: directory.appendingPathComponent("Electronics"), project: project)
        let item = record(for: project)

        let findings = try await StudioPCBDelivery.inspect(record: item, directory: directory, boardID: nil, variant: nil)
        #expect(findings.contains { $0.code == "zone_fill_not_current" && $0.severity == .blocker })

        let blockedOut = try scratch("draft-formal-blocked")
        defer { try? FileManager.default.removeItem(at: blockedOut) }
        await #expect(throws: StudioPCBDeliveryError.self) {
            _ = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: nil,
                                                   variant: nil, destination: blockedOut, draft: false)
        }

        let draftOut = try scratch("draft-out")
        defer { try? FileManager.default.removeItem(at: draftOut) }
        let files = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: nil,
                                                       variant: nil, destination: draftOut, draft: true)
        let names = Set(files.map(\.lastPathComponent))
        #expect(names.contains("Draft-BOM.csv"))
        #expect(names.contains("Draft-Positions.csv"))
        #expect(names.contains("Draft-ERC.json"))
        #expect(names.contains("Draft-DRC.json"))
        #expect(names.contains("Draft-Manifest.json"))
        #expect(!names.contains("Draft-Copper-L01.gbr"))
        let manifest = try JSONDecoder().decode(StudioPCBDelivery.Manifest.self,
            from: Data(contentsOf: draftOut.appendingPathComponent("Draft-Manifest.json")))
        #expect(manifest.draft && manifest.skipped.contains { $0.format == "gerber" && $0.reason.contains("zone_fill_not_current") })
    }

    @Test("Restore and delivery check surface embedded models through inspect and restoreModels")
    func deliveryInspectAndRestoreModelsEndToEnd() async throws {
        let directory = try scratch("e2e-model")
        defer { try? FileManager.default.removeItem(at: directory) }
        let cacheRoot = try ElectronicsProjectSnapshot.cacheRoot()
        let model = stepModel()
        defer {
            if let cached = ElectronicsProjectSnapshot.cacheDestination(for: model.reference, root: cacheRoot) {
                try? FileManager.default.removeItem(at: cached.deletingLastPathComponent())
            }
        }
        var project = productionProject(model: model.reference)
        project.revision = 2
        _ = try await EDAProjectStore.create(root: directory.appendingPathComponent("Electronics"), project: project)
        try writeImportedOriginal(project, assets: [model.asset], directory: directory)
        let item = record(for: project)

        let before = try await StudioPCBDelivery.inspect(record: item, directory: directory, boardID: nil, variant: nil)
        let restorable = try #require(before.first { $0.repair == "restoreModel" })
        #expect(restorable.severity == .warning)
        #expect(restorable.code == "model_cache_missing")

        let restored = try await StudioPCBDelivery.restoreModels(record: item, directory: directory)
        #expect(restored == 1)
        #expect(try await StudioPCBDelivery.restoreModels(record: item, directory: directory) == 0)
        let after = try await StudioPCBDelivery.inspect(record: item, directory: directory, boardID: nil, variant: nil)
        #expect(!after.contains { $0.repair == "restoreModel" })
        #expect(try ElectronicsSavedSnapshot(id: project.id, directory: directory).project == project)
    }

    @Test("Unsaved or conflicted live editor state fences fingerprint and restore")
    func liveSessionConflictFencesDelivery() async throws {
        let directory = try scratch("session")
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = productionProject()
        let model = stepModel()
        project.footprints[0].modelReferences = [model.reference]
        let store = try await EDAProjectStore.create(root: directory.appendingPathComponent("Electronics"), project: project)
        try writeImportedOriginal(project, assets: [model.asset], directory: directory)
        let item = record(for: project)
        let session = try await ElectronicsProjectSession.open(id: project.id, directory: directory)
        defer { Task { _ = await session.flushForClose() } }

        _ = try await StudioPCBDelivery.fingerprint(record: item, directory: directory)
        let external = try await store.load()
        var bumped = project
        bumped.revision = 5
        bumped.title = "External update"
        _ = try await store.save(bumped, expectedRevision: external.project.revision, expectedDigest: external.digest)
        // A local edit against the stale revision is retained as a conflict.
        try? await session.workbench.apply([.rename("Local pending")], expectedRevision: 4)
        #expect(session.workbench.isDirty || session.workbench.conflictWithOriginal)
        await #expect(throws: (any Error).self) {
            _ = try await StudioPCBDelivery.fingerprint(record: item, directory: directory)
        }
        await #expect(throws: (any Error).self) {
            _ = try await StudioPCBDelivery.restoreModels(record: item, directory: directory)
        }
        try? await session.workbench.refresh(discardChanges: true)
        #expect(await session.flushForClose())
    }

    @Test("Deleted or unspecified multi-board targets refuse both formal and draft export")
    func multiBoardAndDeletedTargetsRequireReselection() async throws {
        let directory = try scratch("multi-board")
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = productionProject()
        var second = project.boards[0]
        second.id = UUID()
        second.name = "Board 2"
        second.footprints[0].id = UUID()
        project.boards.append(second)
        _ = try await EDAProjectStore.create(root: directory.appendingPathComponent("Electronics"), project: project)
        let item = record(for: project)

        let unselected = try await StudioPCBDelivery.inspect(record: item, directory: directory, boardID: nil, variant: nil)
        #expect(unselected.contains { $0.code == "boardSelectionRequired" && $0.severity == .blocker })
        for draft in [false, true] {
            let out = try scratch("multi-out-\(draft)")
            defer { try? FileManager.default.removeItem(at: out) }
            await #expect(throws: StudioPCBDeliveryError.boardSelectionRequired) {
                _ = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: nil,
                                                       variant: nil, destination: out, draft: draft)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: out.path).isEmpty)

            let missing = UUID()
            let deletedFindings = try await StudioPCBDelivery.inspect(record: item, directory: directory, boardID: missing, variant: nil)
            #expect(deletedFindings.contains { $0.code == "boardMissing" && $0.severity == .blocker })
            let deletedOut = try scratch("deleted-out-\(draft)")
            defer { try? FileManager.default.removeItem(at: deletedOut) }
            await #expect(throws: StudioPCBDeliveryError.boardSelectionRequired) {
                _ = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: missing,
                                                       variant: nil, destination: deletedOut, draft: draft)
            }
            #expect(try FileManager.default.contentsOfDirectory(atPath: deletedOut.path).isEmpty)
        }

        let explicit = try scratch("board2-out")
        defer { try? FileManager.default.removeItem(at: explicit) }
        let files = try await StudioPCBDelivery.export(record: item, directory: directory, boardID: second.id,
                                                       variant: nil, destination: explicit, draft: false)
        let manifest = try JSONDecoder().decode(StudioPCBDelivery.Manifest.self,
            from: Data(contentsOf: try #require(files.first { $0.lastPathComponent == "PCBProduction.json" })))
        #expect(manifest.boardID == second.id && manifest.boardName == "Board 2")
    }

    @Test("Sheet commands pair ports in a single reversible edit and never replace unrelated contents")
    func sheetAssistantTransactions() throws {
        let source = productionProject()
        let parent = source.sheets[0].id, child = UUID()
        typealias Op = [String:Any]
        func edits(_ commands: [Op], in project: EDAProject) throws -> [EDAEdit] {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: commands), as: UTF8.self)
            guard case let .edits(batch) = try StudioElectronicsContract.decode(text, project: project) else {
                throw EDAError.invalid("batch")
            }
            return batch
        }
        let pair: Op = ["op":"sheet.connect", "sheetID":child.uuidString, "parentSheetID":parent.uuidString,
                        "name":"EN", "x":40, "y":30, "childX":5, "childY":6]
        let create: Op = ["op":"sheet.create","parentSheetID":parent.uuidString,"id":child.uuidString,"name":"Driver"]
        var work = try EDAEditingSession(project: source)
        let batch = try edits([create, pair], in: source)
        try work.apply(batch, expectedRevision: source.revision)
        let paired = work.project
        #expect(paired.revision == source.revision + 1)
        #expect(paired.sheets[0].symbols == source.sheets[0].symbols)
        #expect(try StudioSheetInspection.page(in: paired, id: nil, offset: 0).sheets.last?.parentSheetID == parent)
        let pin = try #require(StudioSheetInspection.page(in: paired, id: parent, offset: 0).signals.first { $0.scope == "pin" })
        #expect(pin.paired == true)
        let changes: [Op] = [
            ["op":"sheet.rename","sheetID":child.uuidString,"name":"Motor"],
            ["op":"sheet.renamePort","sheetID":child.uuidString,"name":"EN","newName":"PWM"]
        ]
        try work.apply(edits(changes, in: paired), expectedRevision: paired.revision)
        let updated = work.project
        let link = try #require(updated.sheets[0].children.first)
        #expect(link.name == "Motor" && link.ports.first?.name == "PWM" && link.ports.first?.id == pin.id)
        let label = try #require(StudioSheetInspection.page(in: updated, id: child, offset: 0).signals.first)
        #expect(label.paired == true && label.name == "PWM" && label.relatedSheetID == parent)
        let directory = try scratch("sheets")
        defer { try? FileManager.default.removeItem(at: directory) }
        let drawings = try EDAExchange.export(updated, format: .schematicSVG)
        try #require(drawings.files.count == 2)
        #expect(drawings.files[0].name.hasPrefix("Sheet-001-"))
        #expect(drawings.files[1].name == "Sheet-002-Motor.svg")
        for (index, drawing) in drawings.files.enumerated() {
            let url = directory.appendingPathComponent(drawing.name)
            try drawing.data.write(to: url, options: .withoutOverwriting)
            let bytes = try Data(contentsOf: url)
            #expect(XMLParser(data: bytes).parse())
            let text = try #require(String(data: bytes, encoding: .utf8))
            #expect(text.contains(updated.sheets[index].name))
            #expect(text.contains("PWM"))
        }
        #expect(throws: (any Error).self) { try work.apply(batch, expectedRevision: source.revision) }
        #expect(throws: (any Error).self) { try edits([pair], in: paired) }
        #expect(throws: (any Error).self) { try edits([create, pair, pair], in: source) }
        #expect(throws: (any Error).self) { try edits([["op":"sheet.rename","sheetID":child.uuidString,"name":source.sheets[0].name]], in: paired) }
        #expect(throws: (any Error).self) { try StudioSheetInspection.page(in: updated, id: UUID(), offset: 0) }
        #expect(throws: (any Error).self) { try StudioSheetInspection.page(in: updated, id: nil, offset: Int.max) }
        try work.undo(expectedRevision: updated.revision)
        #expect(work.project.sheets == paired.sheets)
        let undoRevision = work.project.revision
        try work.undo(expectedRevision: undoRevision)
        #expect(work.project.sheets == source.sheets)
        let beforeRedo = work.project.revision
        try work.redo(expectedRevision: beforeRedo)
        #expect(work.project.sheets == paired.sheets)
    }

    @Test("Delivery issues reopen the exact sheet and distinguish pins on the same link")
    func missingPortsResolveToSchematicPositions() async throws {
        let directory = try scratch("ports")
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = productionProject()
        let signal = EDANetLabel(name: "PWM", position: .init(45, 30), scope: .hierarchical)
        let child = EDASheet(name: "Motor", labels: [signal])
        let pins = [EDASheetPort(name: "EN", position: .init(30, 45)),
                    EDASheetPort(name: "DIR", position: .init(30, 55))]
        let link = EDASheetLink(childSheetID: child.id, name: child.name, ports: pins)
        project.sheets.append(child)
        project.sheets[0].children.append(link)
        _ = try await EDAProjectStore.create(root: directory.appendingPathComponent("Electronics"), project: project)
        let findings = try await StudioPCBDelivery.inspect(record: record(for: project), directory: directory,
                                                           boardID: nil, variant: nil)
        let review = StudioDeliveryReview(request: .init(projectID: project.id, area: .pcb),
                                          revision: String(project.revision), findings: findings)
        func locate(_ id: UUID) throws -> EDAFocusRequest {
            let issue = try #require(findings.first { $0.objectID == id })
            let focus = try #require(StudioChangeFocus.delivery(issue: issue, review: review))
            guard case .focus(let request) = ElectronicsEditorSurface.resolveStudioFocus(
                focus, projectID: project.id, in: project) else { throw EDAError.missing("focus") }
            return request
        }
        let labelFocus = try locate(signal.id)
        #expect(labelFocus.context == .schematic(sheetID: child.id))
        #expect(labelFocus.objectIDs == [signal.id])
        for pin in pins {
            let focus = try locate(pin.id)
            #expect(focus.context == .schematic(sheetID: project.sheets[0].id))
            #expect(focus.objectIDs == [link.id])
            #expect(focus.positionMillimetres == pin.position)
        }
    }

    @Test("Focus resolution locates schematic-only components and board objects from delivery findings")
    func focusResolutionCoversSchematicAndBoardObjects() {
        var project = productionProject()
        let boardID = project.boards[0].id
        let sheetID = project.sheets[0].id
        let zone = EDACopperFill.newZone(netID: "", layer: "F.Cu",
            outline: [.init(2, 2), .init(8, 2), .init(8, 8), .init(2, 8)])
        project.boards[0].zones = [zone]
        let track = EDATrack(netID: "T1", width: 0.3, points: [.init(20, 20), .init(30, 20)])
        project.boards[0].tracks = [track]
        let padID = project.footprints[0].pads[0].id

        func resolved(_ id: UUID) -> EDAFocusRequest? {
            let focus = StudioChangeFocus(projectID: project.id, surface: .electronics, changedCount: 1,
                targets: [.init(id: id, role: .component, change: .changed)])
            if case .focus(let request) = ElectronicsEditorSurface.resolveStudioFocus(focus, projectID: project.id, in: project) {
                return request
            }
            return nil
        }

        // R1 resolves to its placed PCB footprint.
        #expect(resolved(project.components[0].id)?.context == .board(boardID: boardID))
        #expect(resolved(zone.id)?.context == .board(boardID: boardID))
        #expect(resolved(track.id)?.objectIDs.contains(track.id) == true)
        #expect(resolved(padID)?.context == .board(boardID: boardID))
        #expect(resolved(boardID)?.context == .board(boardID: boardID))
        #expect(resolved(sheetID)?.context == .schematic(sheetID: sheetID))

        // A schematic-only component with no board footprint resolves to its sheet.
        let extra = EDAComponent(symbolID: project.symbols[0].id, reference: "R9", value: "1k")
        project.components.append(extra)
        let placement = EDASymbolPlacement(componentID: extra.id, position: .init(70, 20))
        project.sheets[0].symbols.append(placement)
        let request = resolved(extra.id)
        #expect(request?.context == .schematic(sheetID: sheetID))
        #expect(request?.objectIDs.contains(placement.id) == true)
    }
}
#endif
