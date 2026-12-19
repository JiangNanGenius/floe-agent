// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeModels
import FloeTools
import FloePersistence
import FloeElectronicsCore
import FloeElectronicsUI
@testable import FloeApp

@Suite("Studio19 PCB offline assets & production review", .serialized)
@MainActor struct Studio19PCBTests {
    private final class FixtureBundleToken {}
    private func stepModel() throws -> (data: Data, reference: EDAFootprintModelReference, asset: EDAProjectAsset) {
        // Use the same solid, face-coloured KiCad fixture as the CAD import
        // suite. A legal STEP comment isolates this test's evicted Git blob
        // from any user-installed copy on the shared simulator.
        let bundle = Bundle(for: FixtureBundleToken.self)
        let url = try #require(bundle.url(forResource: "R_0603_1608Metric", withExtension: "step",
                                          subdirectory: "ElectronicsModels")
            ?? bundle.url(forResource: "R_0603_1608Metric", withExtension: "step"))
        var bytes = try Data(contentsOf: url)
        try #require(ElectronicsRemoteDigest.sha256(bytes) == "1875571c326d0d9e96f36b4efeb8094068ef7619f0a449c781caf0b49c2e5861")
        let header = try #require(bytes.range(of: Data("HEADER;".utf8)))
        bytes.insert(contentsOf: Data("\n/* Studio19 \(UUID().uuidString) */".utf8), at: header.upperBound)
        let blob = ElectronicsRemoteDigest.gitBlobSHA1(byteCount: bytes.count, data: bytes)
        let reference = EDAFootprintModelReference(
            modelID: "model:kicad-packages3d:Studio19/R_0603_1608Metric.step",
            sourceID: "kicad-packages3d", sourcePath: "Resistor_SMD.3dshapes/R_0603_1608Metric.step",
            fileName: "R_0603_1608Metric.step", format: "step",
            repository: "https://gitlab.com/kicad/libraries/kicad-packages3D",
            revision: String(repeating: "c", count: 40), gitBlobSHA1: blob,
            sha256: ElectronicsRemoteDigest.sha256(bytes), byteCount: bytes.count,
            licenseSourceID: "kicad-footprints", licenseAttribution: "KiCad library contributors")
        let asset = try EDAProjectAsset.make(from: reference, data: bytes, licenseID: "CC-BY-SA-4.0",
            licenseAttribution: "KiCad library contributors", licenseURL: "https://www.kicad.org/libraries/license/",
            modifications: "Test-only header comment. Original geometry unchanged.")
        return (bytes, reference, asset)
    }

    private func json(_ output: ToolExecutionOutput) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data((output.capturedOutput ?? output.summary).utf8)) as? [String: Any])
    }

    private func text(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }

    private func invoke(_ name: String, _ arguments: [String: Any], _ initial: ToolContext) async throws -> ToolExecutionOutput {
        var context = initial; context.executionToolName = name
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let data = try JSONSerialization.data(withJSONObject: arguments, options: .sortedKeys)
        try runner.validateArguments(data)
        return try await runner.execute(argumentsJSON: data, context: context)
    }

    @Test("Legacy .floeeda JSON stays unchanged while portable envelope installs and repairs offline 3D models")
    func portableEnvelopeOfflineInstallAndRepair() async throws {
        let model = try stepModel()
        var project = EDAProject(title: "Studio19 portable")
        var footprint = EDAFootprintDefinition(name: "0603", pads: [
            .init(number: "1", position: .init(-0.8, 0), size: .init(0.8, 0.9), layers: ["F.Cu", "F.Mask", "F.Paste"]),
            .init(number: "2", position: .init(0.8, 0), size: .init(0.8, 0.9), layers: ["F.Cu", "F.Mask", "F.Paste"])
        ])
        footprint.modelReferences = [model.reference]
        project.footprints = [footprint]

        let legacy = try EDAExchange.export(project, format: .project).files.first!.data
        let legacyObject = try #require(JSONSerialization.jsonObject(with: legacy) as? [String: Any])
        #expect(legacyObject["assets"] == nil)
        #expect(try EDAExchange.decodeEnvelope(legacy).assets.isEmpty)

        let portable = try EDAExchange.export(project, format: .project, assets: [model.asset]).files.first!.data
        let decoded = try EDAExchange.decodeEnvelope(portable)
        #expect(decoded.project == project && decoded.assets == [model.asset])

        var tampered = portable
        let marker = Data(model.data.base64EncodedString().prefix(12).utf8)
        let range = try #require(tampered.range(of: marker))
        tampered[range.lowerBound] = tampered[range.lowerBound] == 65 ? 66 : 65
        #expect(throws: (any Error).self) { try EDAExchange.decodeEnvelope(tampered) }

        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-cache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ElectronicsRemoteStore(root: root)
        try await store.installEmbeddedAsset(model.asset)
        #expect(await store.verifiedModelData(reference: model.reference) == model.data)
        let cachedURL = try #require(await store.cachedModel(reference: model.reference)?.url)
        try Data("broken".utf8).write(to: cachedURL)
        #expect(await store.cachedModel(reference: model.reference) == nil)
        try await store.installEmbeddedAsset(model.asset)
        #expect(await store.verifiedModelData(reference: model.reference) == model.data)
        var other = model.asset
        other.sourcePath = "other/0603.step"
        other.licenseID = "other-attribution"
        try await store.installEmbeddedAsset(other)
        let reloaded = try #require(await store.verifiedPortableModel(reference: model.reference))
        #expect(reloaded.licenseID == model.asset.licenseID && reloaded.licenseURL == model.asset.licenseURL)
        #expect(reloaded.modifications == model.asset.modifications)
        let isCached = await store.cachedModel(reference: model.reference) != nil
        let report = EDAPortableAssets.inspect(project: project, embedded: decoded.assets, isCached: { _ in isCached })
        #expect(report.canReopenOffline && report.availableCount == 1 && report.missingCount == 0)

        // App-level snapshot helper embeds the verified model from the App cache.
        _ = try await ElectronicsProjectSnapshot.installEmbeddedContent([model.asset], project: project)
        let appData = try await ElectronicsProjectSnapshot.portableData(for: project)
        #expect(try EDAExchange.decodeEnvelope(appData).assets == [model.asset])
        let appCache = ElectronicsRemoteStore(root: try ElectronicsProjectSnapshot.cacheRoot())
        if let cached = await appCache.cachedModel(reference: model.reference) {
            try? FileManager.default.removeItem(at: cached.url.deletingLastPathComponent())
        }
    }

    @Test("Imported original receipt binds the new project UUID, source UUID and exact file SHA-256")
    func importedOriginalReceiptBindsNewProjectIDSourceIDAndSHA() throws {
        let model = try stepModel()
        let sourceID = UUID(), newID = UUID()
        var project = EDAProject(id: sourceID, title: "Imported portable")
        var footprint = EDAFootprintDefinition(name: "0603")
        footprint.modelReferences = [model.reference]
        project.footprints = [footprint]
        let bytes = try EDAExchange.export(project, format: .project, assets: [model.asset]).files.first!.data

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-receipt-" + UUID().uuidString)
        let imported = directory.appendingPathComponent("Electronics/Imported", isDirectory: true)
        try FileManager.default.createDirectory(at: imported, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let originalURL = imported.appendingPathComponent("Original.floeeda")
        let receiptURL = imported.appendingPathComponent("Import.json")
        try bytes.write(to: originalURL)

        struct Receipt: Encodable { let sourceProjectID: UUID; let importedProjectID: UUID; let sourceRevision: UInt64; let sourceSHA256: String }
        try JSONEncoder().encode(Receipt(sourceProjectID: sourceID, importedProjectID: newID,
            sourceRevision: 0, sourceSHA256: previewHash(bytes))).write(to: receiptURL)

        #expect(ElectronicsProjectSnapshot.embeddedAssetsFromOriginal(directory: directory, projectID: newID) == [model.asset])
        #expect(ElectronicsProjectSnapshot.embeddedAssetsFromOriginal(directory: directory, projectID: sourceID).isEmpty)
        #expect(ElectronicsProjectSnapshot.embeddedAssetsFromOriginal(directory: directory, projectID: UUID()).isEmpty)

        var corrupted = bytes; corrupted[corrupted.count - 2] ^= 0x01
        try corrupted.write(to: originalURL)
        #expect(ElectronicsProjectSnapshot.embeddedAssetsFromOriginal(directory: directory, projectID: newID).isEmpty)

        try bytes.write(to: originalURL)
        try JSONEncoder().encode(Receipt(sourceProjectID: UUID(), importedProjectID: newID,
            sourceRevision: 0, sourceSHA256: previewHash(bytes))).write(to: receiptURL)
        #expect(ElectronicsProjectSnapshot.embeddedAssetsFromOriginal(directory: directory, projectID: newID).isEmpty)
    }

    @Test("Unassigned fill pieces share a zone, but separate unassigned zones still conflict")
    func copperFillIdentityPreservesRealShorts() throws {
        var design = EDAProject(title: "Two islands")
        let left: [EDAPoint] = [.init(2, 2), .init(5, 2), .init(5, 6), .init(2, 6)]
        let right: [EDAPoint] = [.init(5, 2), .init(9, 2), .init(9, 6), .init(5, 6)]
        var zone = EDACopperFill.newZone(netID: "", layer: "F.Cu",
            outline: [.init(2, 2), .init(9, 2), .init(9, 6), .init(2, 6)])
        zone.fillRevision = design.revision
        zone.fillState = .filled
        zone.filledPolygons = [left, right]
        let boardID = design.boards[0].id
        design.boards[0].zones = [zone]
        let joined = try EDADRC.check(design, boardID: boardID)
        #expect(!joined.hasErrors)
        var separate = zone
        separate.id = UUID()
        separate.outline = right
        separate.filledPolygons = [right]
        zone.outline = left
        zone.filledPolygons = [left]
        design.boards[0].zones = [zone, separate]
        let split = try EDADRC.check(design, boardID: boardID)
        #expect(split.issues.contains { $0.code == "copper_contact" && $0.netIDs.isEmpty
            && Set($0.objects.map(\.objectID)) == Set([zone.id, separate.id]) })
    }

    @Test("Non-empty project edited, reviewed, batch-replaced, exported offline and reopened")
    func nonEmptyProjectEditedAndReopened() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let conversation = UUID(), runID = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: conversation, title: "Studio19 PCB", createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: conversation, title: "Studio19 PCB")
        try await environment.conversationStore.setArchived(id: conversation, archived: true)
        try await environment.runStore.saveRun(.init(id: runID, conversationID: conversation, state: "executing", goal: "Studio19 PCB", startedAt: now))
        var context = ToolContext(runID: runID, toolCallID: "studio19-create", allowedToolNames: StudioCoordinator.names,
            cancellation: CancellationToken(), conversationID: conversation)
        context.frozenEffectiveCatalogNames = StudioCoordinator.names; context.approvalGrantID = UUID()

        var createdID: UUID?, importedID: UUID?, importedAssistant: UUID?, importedRun: UUID?
        let model = try stepModel()
        func cleanup() async {
            if let importedRun {
                try? await environment.runStore.updateRunState(id: importedRun, state: "completed", endedAt: Date())
            }
            for id in [createdID, importedID].compactMap({ $0 }) {
                if let location = try? await PersonalContentService.shared.library().resolve(id) {
                    if let session = try? ElectronicsProjectSession.existing(id: id, directory: location.url) { _ = await session.flushForClose() }
                    try? await PersonalLibraryFileActions.delete(location.record, environment: environment)
                }
            }
            if let cacheRoot = try? ElectronicsProjectSnapshot.cacheRoot() {
                if let cached = await ElectronicsRemoteStore(root: cacheRoot).cachedModel(reference: model.reference) {
                    try? FileManager.default.removeItem(at: cached.url.deletingLastPathComponent())
                }
            }
            if let importedAssistant {
                try? await environment.conversationStore.deleteConversation(id: importedAssistant)
            }
            try? await environment.conversationStore.deleteConversation(id: conversation)
        }

        do {
            let created = try json(try await invoke("studio.create", ["kind": "electronics", "title": "Studio19 QA \(UUID().uuidString.prefix(8))"], context))
            let id = try #require((created["record"] as? [String: Any]).flatMap { $0["id"] as? String }.flatMap(UUID.init(uuidString:)))
            createdID = id
            let location = try await PersonalContentService.shared.library().resolve(id)
            let initial = try ElectronicsSavedSnapshot(id: id, directory: location.url).project
            let sheetID = initial.sheets[0].id, boardID = initial.boards[0].id
            let resistor = try #require(initial.symbols.first { $0.referencePrefix == "R" })
            let r0603 = try #require(initial.footprints.first { $0.name == "0603" })
            let ic = try #require(initial.symbols.first { $0.name == "IC 8 pins" })
            let dip = try #require(initial.footprints.first { $0.name == "DIP-8" })

            let place: [[String: Any]] = [
                ["op": "component.place", "sheetID": sheetID.uuidString, "symbolID": resistor.id.uuidString,
                 "footprintID": r0603.id.uuidString, "reference": "R1", "value": "10k", "x": 20, "y": 20],
                ["op": "component.place", "sheetID": sheetID.uuidString, "symbolID": resistor.id.uuidString,
                 "footprintID": r0603.id.uuidString, "reference": "R2", "value": "10k", "x": 40, "y": 20],
                ["op": "component.place", "sheetID": sheetID.uuidString, "symbolID": ic.id.uuidString,
                 "footprintID": dip.id.uuidString, "reference": "U1", "value": "LM358", "x": 60, "y": 20]
            ]
            context.toolCallID = "place-components"
            _ = try await invoke("studio.edit", ["projectID": id.uuidString, "expectedRevision": "0", "operationsJSON": text(place)], context)
            _ = try await invoke("studio.run", ["projectID": id.uuidString, "action": "eda.forwardAnnotation",
                "inputJSON": text(["expectedRevision": "1", "boardID": boardID.uuidString])], context)

            var saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(saved.project.revision == 2 && saved.project.boards[0].footprints.count == 3)

            // Add an unfilled copper zone: production preflight must block it.
            let zone = EDACopperFill.newZone(netID: "", layer: "F.Cu",
                outline: [.init(2, 2), .init(95, 2), .init(95, 75), .init(2, 75)])
            context.toolCallID = "add-zone"
            _ = try await invoke("studio.edit", ["projectID": id.uuidString, "expectedRevision": "2",
                "operationsJSON": text([["op": "native.put", "kind": "zone", "boardID": boardID.uuidString,
                                         "value": JSONSerialization.jsonObject(with: JSONEncoder().encode(zone))]])], context)
            saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)

            let capabilities = try StudioElectronicsContract.capabilities(saved.project)
            for action in StudioElectronicsReviewContract.actions {
                #expect(capabilities.runActions.contains(action))
                #expect(capabilities.reviewFormats[action] != nil)
            }

            let blockedOutput = try await invoke("studio.run", ["projectID": id.uuidString,
                "action": "eda.production.review", "inputJSON": text(["expectedRevision": String(saved.project.revision), "boardID": boardID.uuidString])], context)
            let blockedReceipt = try json(blockedOutput)
            let blockedResult = try #require(blockedReceipt["result"] as? [String: Any])
            #expect(blockedResult["canExportProductionPackage"] as? Bool == false)
            let blockers = try #require(blockedResult["blockers"] as? [[String: Any]])
            #expect(blockers.contains { $0["code"] as? String == "zone_fill_not_current" })
            // Verify the exported file separately from the assistant's review response.
            let csv = try #require(EDAExchange.export(saved.project, format: .bom).files.first)
            let exportedBOM = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString + ".csv")
            defer { try? FileManager.default.removeItem(at: exportedBOM) }
            try csv.data.write(to: exportedBOM, options: .withoutOverwriting)
            let rows = try String(contentsOf: exportedBOM, encoding: .utf8)
                .replacingOccurrences(of: "\"", with: "")
                .split(whereSeparator: { $0.isNewline })
            #expect(rows.count == 4)
            #expect(rows.contains { $0.hasPrefix("R1,10k,0603,") })
            #expect(rows.contains { $0.hasPrefix("R2,10k,0603,") })
            #expect(rows.contains { $0.hasPrefix("U1,LM358,DIP-8,") })
            let bomLines = try #require(blockedResult["bomLines"] as? [[String: Any]])
            #expect(bomLines.contains { ($0["references"] as? [String]) == ["R1", "R2"] && $0["quantity"] as? Int == 2 })

            _ = try await invoke("studio.run", ["projectID": id.uuidString, "action": "eda.refillCopper",
                "inputJSON": text(["expectedRevision": String(saved.project.revision), "boardID": boardID.uuidString])], context)
            saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            let readyOutput = try await invoke("studio.run", ["projectID": id.uuidString,
                "action": "eda.production.review", "inputJSON": text(["expectedRevision": String(saved.project.revision), "boardID": boardID.uuidString])], context)
            let readyResult = try #require(json(readyOutput)["result"] as? [String: Any])
            #expect(readyResult["canExportProductionPackage"] as? Bool == true, "Blockers: \(readyResult["blockers"] ?? [])")

            // Install an exact single-part replacement package (inactive in user catalog) with a pinned 3D model.
            let library = try ElectronicsLibraryService.shared()
            _ = try await library.prepare()
            let replacement = try makeReplacementPackage(model: model.reference)
            let inventory = try await library.store.inventory()
            _ = try await library.store.install(replacement.package, expectedInventoryRevision: inventory.revision, activate: false)
            let reference = EDALibraryReference(packageID: replacement.package.id, version: replacement.package.version,
                packageSHA256: try EDALibraryDigest.sha256(EDALibraryDigest.encoded(replacement.package)), partID: replacement.partID)
            let referenceJSON = try JSONSerialization.jsonObject(with: JSONEncoder().encode(reference))
            let resistorIDs = saved.project.components.filter { $0.reference.hasPrefix("R") }.map(\.id.uuidString).sorted()
            try #require(resistorIDs.count == 2)

            let previewOutput = try await invoke("studio.run", ["projectID": id.uuidString,
                "action": "eda.library.previewBatchReplace",
                "inputJSON": text(["expectedRevision": String(saved.project.revision), "reference": referenceJSON, "componentIDs": resistorIDs])], context)
            let previewResult = try #require(json(previewOutput)["result"] as? [String: Any])
            #expect(previewResult["canApply"] as? Bool == true && previewResult["matchedComponents"] as? Int == 2)
            let codes = try #require(previewResult["requiredDifferenceCodes"] as? [String])
            #expect(codes.contains("device_identity"))
            let previewSHA = try #require(previewResult["previewSourceSHA256"] as? String)
            let snapshotSHA = try #require(previewResult["previewSnapshotSHA256"] as? String)
            let revisionBeforeBatch = saved.project.revision

            let batchOutput = try await invoke("studio.run", ["projectID": id.uuidString,
                "action": "eda.library.batchReplace",
                "inputJSON": text(["expectedRevision": String(saved.project.revision), "reference": referenceJSON, "componentIDs": resistorIDs,
                                 "previewSourceSHA256": previewSHA, "previewSnapshotSHA256": snapshotSHA, "acceptedDifferences": codes])], context)
            let batchResult = try #require(json(batchOutput)["result"] as? [String: Any])
            #expect(batchResult["changedComponents"] as? Int == 2)
            saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(saved.project.revision == revisionBeforeBatch + 1)
            #expect(saved.project.components.filter { $0.reference.hasPrefix("R") }.allSatisfy { $0.value == "4.7k" })

            // Live 3D selection + schematic/board cross-probe exposed to assistant inspection.
            let native = try await ElectronicsProjectSession.open(id: id, directory: location.url)
            let r1Footprint = try #require(saved.project.boards[0].footprints.first { $0.reference == "R1" })
            native.workbench.selection = .init(context: .board(boardID: boardID), objectIDs: [r1Footprint.id])
            native.workbench.board3DRenderer.select(footprintIDs: [r1Footprint.id])
            let inspectOutput = try await invoke("studio.run", ["projectID": id.uuidString,
                "action": "eda.inspect", "inputJSON": text(["expectedRevision": String(saved.project.revision), "boardID": boardID.uuidString])], context)
            let inspectResult = try #require(json(inspectOutput)["result"] as? [String: Any])
            let selection = try #require(inspectResult["selection"] as? [String: Any])
            let selected = try #require(selection["selectedComponents"] as? [[String: Any]])
            #expect(selected.contains { $0["reference"] as? String == "R1" })
            let targets = try #require(selection["crossProbeTargets"] as? [[String: Any]])
            #expect(targets.contains { $0["context"] as? String == "schematic" })
            #expect(await native.flushForClose())

            // Export portable envelope with verified model bytes, evict cache, reopen offline.
            _ = try await ElectronicsProjectSnapshot.installEmbeddedContent([model.asset], project: saved.project)
            let portableData = try await ElectronicsProjectSnapshot.portableData(for: saved.project)
            #expect(try EDAExchange.decodeEnvelope(portableData).assets == [model.asset])
            let appCache = ElectronicsRemoteStore(root: try ElectronicsProjectSnapshot.cacheRoot())
            if let cached = await appCache.cachedModel(reference: model.reference) {
                try FileManager.default.removeItem(at: cached.url.deletingLastPathComponent())
            }

            let importDir = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-import-" + UUID().uuidString)
            try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: importDir) }
            let fileURL = importDir.appendingPathComponent("Offline.floeeda")
            try portableData.write(to: fileURL)
            let imported = try await PersonalContentService.shared.importFile(fileURL, folders: [])
            importedID = imported.id
            let importedLocation = try await PersonalContentService.shared.library().resolve(imported.id)
            let importedProject = try ElectronicsSavedSnapshot(id: imported.id, directory: importedLocation.url).project
            #expect(importedProject.components.filter { $0.reference.hasPrefix("R") }.allSatisfy { $0.value == "4.7k" })
            #expect(await appCache.cachedModel(reference: model.reference) != nil)
            #expect(await appCache.verifiedModelData(reference: model.reference) == model.data)
            let roundTrip = try await ElectronicsProjectSnapshot.portableData(for: importedProject)
            #expect(try EDAExchange.decodeEnvelope(roundTrip).assets == [model.asset])

            // Import creates a different original. Its creator's old task
            // cannot edit it without an explicit binding to the new work.
            let rename: [String: Any] = ["projectID": imported.id.uuidString, "expectedRevision": "0",
                "operationsJSON": try text([["op": "rename", "title": "Studio19 Reopened Offline"]])]
            context.toolCallID = "studio19-unbound-import"
            await #expect(throws: FloeError.self) {
                _ = try await invoke("studio.edit", rename, context)
            }
            let unchanged = try ElectronicsSavedSnapshot(id: imported.id, directory: importedLocation.url)
            #expect(unchanged.project == importedProject)
            let owner = try await environment.studioCoordinator.assistant(for: imported)
            importedAssistant = owner
            try #require(owner != conversation)
            let run = UUID()
            importedRun = run
            try await environment.runStore.saveRun(.init(id: run, conversationID: owner, state: "executing",
                                                        goal: "Verify imported PCB ownership", startedAt: Date()))
            let owned = ToolContext(runID: run, toolCallID: "studio19-rename-imported", approvalGrantID: UUID(),
                allowedToolNames: StudioCoordinator.names, cancellation: CancellationToken(), conversationID: owner,
                frozenEffectiveCatalogNames: StudioCoordinator.names)
            _ = try await invoke("studio.edit", rename, owned)
            let renamed = try ElectronicsSavedSnapshot(id: imported.id, directory: importedLocation.url)
            #expect(renamed.project.revision == 1 && renamed.project.title == "Studio19 Reopened Offline")
            let original = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(original.project == saved.project)
            let reopenedSession = try await ElectronicsProjectSession.open(id: imported.id, directory: importedLocation.url)
            #expect(reopenedSession.workbench.project.title == "Studio19 Reopened Offline")
            #expect(reopenedSession.workbench.project.components.count == 3)
            #expect(await reopenedSession.flushForClose())
            let finalSession = try await ElectronicsProjectSession.open(id: imported.id, directory: importedLocation.url)
            #expect(finalSession.workbench.project.title == "Studio19 Reopened Offline")
            #expect(finalSession.workbench.project.boards[0].footprints.count == 3)
            #expect(await finalSession.flushForClose())
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    private func makeReplacementPackage(model: EDAFootprintModelReference) throws -> (package: EDALibraryPackage, partID: String) {
        let symbol = EDASymbolDefinition(name: "R", referencePrefix: "R", pins: [
            .init(number: "1", position: .init(-5.08, 0)), .init(number: "2", position: .init(5.08, 0))
        ], graphics: [.rectangle(.init(-2.54, -1.27), .init(2.54, 1.27), width: 0.25)])
        // Match the builtin 0603 symbol pin positions exactly so pin layout is compatible.
        let builtinSymbol = EDABuiltinLibrary.makeSymbols().first { $0.referencePrefix == "R" }!
        let builtinFootprint = EDABuiltinLibrary.makeFootprints().first { $0.name == "0603" }!
        var footprint = builtinFootprint
        footprint.name = "0603-4k7"
        footprint.modelReferences = [model]
        let raw = Data("(footprint \"0603-4k7\")".utf8)
        let part = EDALibraryPart(id: "device:studio19:R_0603_4k7", name: "R 4.7k 0603", kind: .device, category: "passives",
            manufacturer: "Yageo", parameters: ["Value": "4.7k", "PartNumber": "RC0603FR-074K7L"],
            symbol: builtinSymbol, footprint: footprint, pinMap: .init(pinToPads: ["1": ["1"], "2": ["2"]]),
            sources: [.init(path: "Resistor_SMD.pretty/R_0603.kicad_mod", data: raw)])
        _ = symbol
        let package = EDALibraryPackage(id: "floe.studio19.replacement." + UUID().uuidString.prefix(8).lowercased(),
            version: "1.0.0", title: "Studio19 4.7k", parts: [part],
            licenses: [.init(id: "CC-BY-SA-4.0", attribution: "KiCad contributors", text: "CC-BY-SA-4.0")],
            sourcePayloads: ["Resistor_SMD.pretty/R_0603.kicad_mod": raw])
        try package.validate()
        return (package, part.id)
    }
}
#endif
