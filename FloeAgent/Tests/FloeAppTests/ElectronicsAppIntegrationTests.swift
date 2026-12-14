// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloePersistence
import FloeTools
import FloeElectronicsCore
@testable import FloeApp

@Suite("Electronics App contracts", .serialized)
@MainActor struct ElectronicsAppIntegrationTests {
    private func json(_ output: ToolExecutionOutput) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data((output.capturedOutput ?? output.summary).utf8)) as? [String: Any])
    }
    private func invoke(_ name: String, _ arguments: [String: Any], _ initial: ToolContext) async throws -> ToolExecutionOutput {
        var context = initial; context.executionToolName = name
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        return try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: arguments), context: context)
    }
    private func text(_ value: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self) }
    @Test func explicitCommandsValidateTheWholeBatchAndReturnFieldPaths() throws {
        var project = EDAProject(title: "Contract original")
        let symbol = EDASymbolDefinition(name: "Resistor", referencePrefix: "R", pins: [.init(number: "1", position: .init(0, 0))])
        project.symbols = [symbol]
        let commands: [[String: Any]] = [
            ["op": "component.place", "sheetID": project.sheets[0].id.uuidString, "symbolID": symbol.id.uuidString, "x": 10, "y": 10],
            ["op": "wire.put", "sheetID": project.sheets[0].id.uuidString, "points": [["x": 0, "y": 0], ["x": 10, "y": 10]]]
        ]
        guard case .edits(let edits) = try StudioElectronicsContract.decode(text(commands), project: project) else { Issue.record("Expected edits"); return }
        var session = try EDAEditingSession(project: project)
        try session.apply(edits, expectedRevision: 0)
        #expect(session.project.revision == 1 && session.project.components.count == 1 && session.project.sheets[0].wires.count == 1)
        var invalid = commands; invalid[1]["points"] = [["x": 0, "y": 0], ["x": "wrong", "y": 10]]
        do { _ = try StudioElectronicsContract.decode(text(invalid), project: project); Issue.record("Invalid batch accepted") }
        catch { #expect(error.localizedDescription.contains("$[1].points[1].x")) }
        #expect(project.revision == 0 && project.components.isEmpty && project.sheets[0].wires.isEmpty)
        var native = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(symbol)) as? [String: Any])
        native["guess"] = true
        do { _ = try StudioElectronicsContract.decode(text([["op": "native.put", "kind": "symbolDefinition", "value": native]]), project: project); Issue.record("Unknown native field accepted") }
        catch { #expect(error.localizedDescription.contains("$[0].value.guess")) }
        var missing = native; missing["guess"] = nil; missing["pins"] = nil
        do { _ = try StudioElectronicsContract.decode(text([["op": "native.put", "kind": "symbolDefinition", "value": missing]]), project: project); Issue.record("Incomplete native record accepted") }
        catch { #expect(error.localizedDescription.contains("$[0].value.pins")) }
        let nativeExport = try #require(try EDAExchange.export(project, format: .project).files.first)
        #expect(try EDAExchange.decodeProject(nativeExport.data) == project)
        var envelope = try #require(JSONSerialization.jsonObject(with: nativeExport.data) as? [String: Any])
        var unfamiliar = try #require(envelope["project"] as? [String: Any]); unfamiliar["futureNativeField"] = ["owned": "preserve"]
        envelope["project"] = unfamiliar
        do { _ = try EDAExchange.decodeProject(JSONSerialization.data(withJSONObject: envelope)); Issue.record("Unfamiliar native content was silently dropped") }
        catch { #expect(String(describing: error).contains("$.project.futureNativeField")) }
    }
    @Test func multiUnitSchematicCommandsValidateUnitsAndAvoidDuplicateComponents() throws {
        var project = EDAProject(title: "Dual unit original")
        let symbol = EDASymbolDefinition(name: "Dual op-amp", referencePrefix: "U", pins: [
            .init(number: "1", position: .init(5.08, 2.54), unit: 1),
            .init(number: "2", position: .init(-5.08, 3.81), unit: 1),
            .init(number: "3", position: .init(-5.08, 1.27), unit: 1),
            .init(number: "5", position: .init(-5.08, -1.27), unit: 2),
            .init(number: "6", position: .init(-5.08, -3.81), unit: 2),
            .init(number: "7", position: .init(5.08, -2.54), unit: 2)
        ])
        let footprint = EDAFootprintDefinition(name: "DIP-8", pads: (1...8).map { .init(number: String($0), position: .zero) })
        project.symbols = [symbol]; project.footprints = [footprint]
        let sheet = project.sheets[0].id.uuidString
        func apply(_ commands: [[String: Any]]) throws -> EDAProject {
            guard case .edits(let edits) = try StudioElectronicsContract.decode(text(commands), project: project) else { throw EDAError.invalid("expected edits") }
            var session = try EDAEditingSession(project: project)
            try session.apply(edits, expectedRevision: project.revision)
            project = session.project
            return project
        }
        func expectFailure(_ commands: [[String: Any]], _ path: String) {
            do { _ = try StudioElectronicsContract.decode(text(commands), project: project); Issue.record("Invalid command accepted: \(path)") }
            catch { #expect(error.localizedDescription.contains(path), "\(error)") }
        }
        _ = try apply([["op": "component.place", "sheetID": sheet, "symbolID": symbol.id.uuidString,
                    "footprintID": footprint.id.uuidString, "reference": "U1", "value": "LM358", "x": 25.4, "y": 25.4, "unit": 1]])
        let componentID = try #require(project.components.first?.id)
        let firstPlacement = try #require(project.sheets[0].symbols.first?.id)
        #expect(project.components.count == 1 && project.sheets[0].symbols.first?.unit == 1)
        _ = try apply([["op": "component.place", "sheetID": sheet, "symbolID": symbol.id.uuidString,
                    "existingComponentID": componentID.uuidString, "x": 50.8, "y": 25.4, "unit": 2]])
        #expect(project.revision == 2 && project.components.count == 1 && project.sheets[0].symbols.count == 2)
        #expect(project.sheets[0].symbols.map(\.unit).sorted() == [1, 2])
        expectFailure([["op": "component.place", "sheetID": sheet, "symbolID": symbol.id.uuidString,
                        "existingComponentID": componentID.uuidString, "x": 75, "y": 25.4, "unit": 2]], "$[0].unit")
        expectFailure([["op": "component.place", "sheetID": sheet, "symbolID": symbol.id.uuidString, "x": 75, "y": 25.4, "unit": 3]], "$[0].unit")
        expectFailure([["op": "component.place", "sheetID": sheet, "symbolID": symbol.id.uuidString, "x": 75, "y": 25.4, "unit": true]], "$[0].unit")
        expectFailure([["op": "component.place", "sheetID": sheet, "symbolID": symbol.id.uuidString,
                        "existingComponentID": componentID.uuidString, "reference": "U2", "x": 75, "y": 25.4, "unit": 2]], "$[0].existingComponentID")
        expectFailure([["op": "symbol.move", "sheetID": sheet, "objectID": firstPlacement.uuidString, "x": 25.4, "y": 25.4, "unit": 2]], "$[0].unit")
        expectFailure([["op": "component.place", "sheetID": sheet, "symbolID": symbol.id.uuidString, "footprintID": UUID().uuidString, "x": 10, "y": 10]], "$[0].footprintID")
        expectFailure([["op": "component.set", "componentID": componentID.uuidString, "footprintID": UUID().uuidString]], "$[0].footprintID")
        #expect(project.revision == 2 && project.components.count == 1)
        _ = try apply([["op": "symbol.move", "sheetID": sheet, "objectID": firstPlacement.uuidString, "x": 30.48, "y": 25.4, "unit": 1]])
        #expect(project.revision == 3 && project.components.count == 1)
    }

    @Test func realAssistantToolsCloseSchematicPcbCheckAndBomLoop() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let conversation = UUID(), runID = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: conversation, title: "Electronics closure loop", createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: conversation, title: "Electronics closure loop")
        try await environment.conversationStore.setArchived(id: conversation, archived: true)
        try await environment.runStore.saveRun(.init(id: runID, conversationID: conversation, state: "executing", goal: "Electronics closure loop", startedAt: now))
        var context = ToolContext(runID: runID, toolCallID: "create-electronics-loop", allowedToolNames: StudioCoordinator.names, cancellation: CancellationToken(), conversationID: conversation)
        context.frozenEffectiveCatalogNames = StudioCoordinator.names; context.approvalGrantID = UUID()
        var createdID: UUID?
        func cleanup() async {
            if let createdID, let location = try? await PersonalContentService.shared.library().resolve(createdID) {
                if let session = try? ElectronicsProjectSession.existing(id: createdID, directory: location.url) { _ = await session.flushForClose() }
                try? await PersonalLibraryFileActions.delete(location.record, environment: environment)
            }
            try? await environment.conversationStore.deleteConversation(id: conversation)
        }
        do {
            let created = try json(try await invoke("studio.create", ["kind": "electronics", "title": "QA Electronics loop \(UUID().uuidString.prefix(8))"], context))
            let id = try #require((created["record"] as? [String: Any]).flatMap { $0["id"] as? String }.flatMap(UUID.init(uuidString:)))
            createdID = id
            let location = try await PersonalContentService.shared.library().resolve(id)
            let initial = try ElectronicsSavedSnapshot(id: id, directory: location.url).project
            let sheetID = try #require(initial.sheets.first?.id), boardID = try #require(initial.boards.first?.id)
            let ic = try #require(initial.symbols.first { $0.name == "IC 8 pins" }), dip = try #require(initial.footprints.first { $0.name == "DIP-8" })
            let resistor = try #require(initial.symbols.first { $0.referencePrefix == "R" }), r0603 = try #require(initial.footprints.first { $0.name == "0603" })
            let place: [[String: Any]] = [
                ["op": "component.place", "sheetID": sheetID.uuidString, "symbolID": ic.id.uuidString, "footprintID": dip.id.uuidString, "reference": "U1", "value": "LM358", "x": 25.4, "y": 25.4],
                ["op": "wire.put", "sheetID": sheetID.uuidString, "points": [["x": 17.78, "y": 29.21], ["x": 12.7, "y": 29.21]]],
                ["op": "label.put", "sheetID": sheetID.uuidString, "name": "SIG", "x": 12.7, "y": 29.21],
                ["op": "component.place", "sheetID": sheetID.uuidString, "symbolID": resistor.id.uuidString, "footprintID": r0603.id.uuidString, "reference": "R1", "value": "10k", "x": 50.8, "y": 25.4],
                ["op": "wire.put", "sheetID": sheetID.uuidString, "points": [["x": 45.72, "y": 25.4], ["x": 38.1, "y": 25.4]]],
                ["op": "label.put", "sheetID": sheetID.uuidString, "name": "SIG", "x": 38.1, "y": 25.4]
            ]
            context.toolCallID = "edit-schematic-loop"
            _ = try await invoke("studio.edit", ["projectID": id.uuidString, "expectedRevision": "0", "operationsJSON": text(place)], context)
            var saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(saved.project.revision == 1 && saved.project.components.count == 2 && saved.project.sheets[0].wires.count == 2)

            context.toolCallID = "sync-pcb-loop"
            _ = try await invoke("studio.run", ["projectID": id.uuidString, "action": "eda.forwardAnnotation", "inputJSON": text(["expectedRevision": "1", "boardID": boardID.uuidString])], context)
            saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(saved.project.revision == 2 && saved.project.boards[0].footprints.count == 2)
            let u1Footprint = try #require(saved.project.boards[0].footprints.first { $0.reference == "U1" })
            let r1Footprint = try #require(saved.project.boards[0].footprints.first { $0.reference == "R1" })
            #expect(u1Footprint.padNets["1"] != nil && u1Footprint.padNets["1"] == r1Footprint.padNets["1"])

            var renamed = u1Footprint; renamed.value = "LM358N"
            let nativeFootprint = try JSONSerialization.jsonObject(with: JSONEncoder().encode(renamed))
            context.toolCallID = "rename-pcb-footprint-loop"
            _ = try await invoke("studio.edit", ["projectID": id.uuidString, "expectedRevision": "2",
                "operationsJSON": text([["op": "native.put", "kind": "footprint", "boardID": boardID.uuidString, "value": nativeFootprint]])], context)
            saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            let revision = String(saved.project.revision)
            context.toolCallID = "preview-back-annotation-loop"
            let preview = try json(try await invoke("studio.run", ["projectID": id.uuidString, "action": "eda.backAnnotation",
                "inputJSON": text(["expectedRevision": revision, "boardID": boardID.uuidString, "preview": true])], context))
            let pageJSON = try #require(preview["resultJSON"] as? String)
            let page = try #require(JSONSerialization.jsonObject(with: Data(pageJSON.utf8)) as? [String: Any])
            #expect(page["canApply"] as? Bool == true && page["totalChanges"] as? Int == 1)
            context.toolCallID = "apply-back-annotation-loop"
            _ = try await invoke("studio.run", ["projectID": id.uuidString, "action": "eda.backAnnotation",
                "inputJSON": text(["expectedRevision": revision, "boardID": boardID.uuidString, "preview": false, "previewSourceSHA256": saved.digest])], context)
            saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(saved.project.components.first { $0.reference == "U1" }?.value == "LM358N")
            let checkedRevision = String(saved.project.revision)

            context.toolCallID = "drc-plated-loop"
            let drc = try json(try await invoke("studio.run", ["projectID": id.uuidString, "action": "eda.drc",
                "inputJSON": text(["expectedRevision": checkedRevision, "boardID": boardID.uuidString])], context))
            let reportText = try #require(drc["resultJSON"] as? String)
            let report = try #require(JSONSerialization.jsonObject(with: Data(reportText.utf8)) as? [String: Any])
            let issues = try #require(report["issues"] as? [[String: Any]])
            #expect(!issues.contains { $0["code"] as? String == "pad_plating_unspecified" })

            context.toolCallID = "export-bom-loop"
            let bom = try await invoke("studio.run", ["projectID": id.uuidString, "action": "eda.export",
                "inputJSON": text(["expectedRevision": checkedRevision, "boardID": boardID.uuidString, "format": "bom"])], context)
            let bomReceipt = try json(bom), previewCSV = try #require(bomReceipt["textPreview"] as? String)
            #expect(previewCSV.contains("\"R1\"") && previewCSV.contains("\"U1\"") && previewCSV.contains("LM358N"))
            let r1Index = try #require(previewCSV.range(of: "\"R1\"")?.lowerBound)
            let u1Index = try #require(previewCSV.range(of: "\"U1\"")?.lowerBound)
            #expect(r1Index < u1Index)
            let bomFile = try #require(bom.outputFiles.first { $0.displayName == "BOM.csv" })
            let bomBytes = try Data(contentsOf: FloeArtifactStore.root().appendingPathComponent(bomFile.relativePath))
            #expect(String(decoding: bomBytes, as: UTF8.self) == previewCSV && StudioToolOutput.hash(bomBytes) == bomFile.sha256)

            let native = try await ElectronicsProjectSession.open(id: id, directory: location.url)
            #expect(native.workbench.project == saved.project)
            #expect(await native.flushForClose())
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test func registeredToolsSaveReopenSynchronizePreviewAndPublishActualFiles() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let conversation = UUID(), runID = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: conversation, title: "Electronics integration contract", createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: conversation, title: "Electronics integration contract")
        try await environment.conversationStore.setArchived(id: conversation, archived: true)
        try await environment.runStore.saveRun(.init(id: runID, conversationID: conversation, state: "executing", goal: "Electronics integration contract", startedAt: now))
        var context = ToolContext(runID: runID, toolCallID: "create-electronics-contract", allowedToolNames: StudioCoordinator.names, cancellation: CancellationToken(), conversationID: conversation)
        context.frozenEffectiveCatalogNames = StudioCoordinator.names; context.approvalGrantID = UUID()
        do {
            let created = try json(try await invoke("studio.create", ["kind": "electronics", "title": "QA Electronics \(UUID().uuidString.prefix(8))"], context))
            let record = try #require(created["record"] as? [String: Any]), raw = try #require(record["id"] as? String), id = try #require(UUID(uuidString: raw))
            FileHandle.standardOutput.write(Data("FLOE_ELECTRONICS_FIXTURE|\(id.uuidString)\n".utf8))
            let library = try await PersonalContentService.shared.library(), location = try await library.resolve(id)
            let original = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            let before = try json(try await invoke("studio.read", ["projectID": raw, "limit": 12_000], context))
            let capabilities = try #require(before["electronicsCapabilities"] as? [String: Any])
            #expect(before["revision"] as? String == "0")
            #expect((capabilities["exportFormats"] as? [String])?.contains("positions") == true)
            let sheet = try #require(original.project.sheets.first), symbol = try #require(original.project.symbols.first { $0.referencePrefix == "R" }), footprint = try #require(original.project.footprints.first)
            let commands: [[String: Any]] = [["op": "component.place", "sheetID": sheet.id.uuidString, "symbolID": symbol.id.uuidString, "footprintID": footprint.id.uuidString, "reference": "R1", "value": "10k", "x": 25.4, "y": 25.4]]
            context.toolCallID = "save-component-contract"
            _ = try await invoke("studio.edit", ["projectID": raw, "expectedRevision": "0", "operationsJSON": text(commands)], context)
            let saved = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(saved.project.revision == 1 && saved.project.components.first?.value == "10k")
            do { _ = try await invoke("studio.edit", ["projectID": raw, "expectedRevision": "0", "operationsJSON": text([["op": "rename", "title": "Stale"]])], context); Issue.record("Stale edit accepted") } catch { }
            #expect(try ElectronicsSavedSnapshot(id: id, directory: location.url).digest == saved.digest)
            context.toolCallID = "synchronize-board-contract"
            _ = try await invoke("studio.run", ["projectID": raw, "action": "eda.forwardAnnotation", "inputJSON": text(["expectedRevision": "1"])], context)
            var board = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            #expect(board.project.boards.first?.footprints.count == 1)
            var physical = try #require(board.project.boards.first)
            let net = try #require(physical.footprints.first?.padNets.values.sorted().first)
            physical.holes = [.init(position: .init(40, 40), diameter: 1.2, plated: false)]
            physical.zones = [.init(netID: net, outline: [.init(5, 5), .init(95, 5), .init(95, 75), .init(5, 75)], thermal: false)]
            let nativeBoard = try JSONSerialization.jsonObject(with: JSONEncoder().encode(physical))
            context.toolCallID = "save-real-copper-and-drill-contract"
            _ = try await invoke("studio.edit", ["projectID": raw, "expectedRevision": String(board.project.revision),
                "operationsJSON": text([["op": "native.put", "kind": "board", "value": nativeBoard]])], context)
            board = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            context.toolCallID = "refill-real-copper-contract"
            _ = try await invoke("studio.run", ["projectID": raw, "action": "eda.refillCopper",
                "inputJSON": text(["expectedRevision": String(board.project.revision), "boardID": physical.id.uuidString])], context)
            board = try ElectronicsSavedSnapshot(id: id, directory: location.url)
            let filled = try #require(board.project.boards.first?.zones.first), revision = String(board.project.revision)
            #expect(filled.fillState == .filled && filled.fillRevision == board.project.revision && !filled.filledPolygons.isEmpty)
            for format in ["gerber", "excellon"] {
                context.toolCallID = "publish-real-" + format
                let result = try await invoke("studio.run", ["projectID": raw, "action": "eda.export",
                    "inputJSON": text(["expectedRevision": revision, "boardID": physical.id.uuidString, "format": format])], context)
                #expect(result.outputFiles.contains { $0.displayName.lowercased().hasSuffix(format == "gerber" ? ".gbr" : ".drl") })
                for file in result.outputFiles {
                    let bytes = try Data(contentsOf: FloeArtifactStore.root().appendingPathComponent(file.relativePath))
                    #expect(bytes.count == file.byteCount && StudioToolOutput.hash(bytes) == file.sha256)
                    if file.mimeType == "application/json" {
                        let manifest = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
                        #expect(manifest["sourceRevision"] as? String == revision)
                        #expect((manifest["projectID"] as? String).flatMap(UUID.init(uuidString:)) == id)
                    }
                }
            }
            for action in ["eda.erc", "eda.drc", "eda.netlist", "eda.export"] {
                context.toolCallID = "run-" + action
                var options: [String: Any] = ["expectedRevision": revision]
                if action == "eda.export" { options["format"] = "project" }
                let output = try await invoke("studio.run", ["projectID": raw, "action": action, "inputJSON": text(options)], context)
                let file = try #require(output.outputFiles.first)
                let bytes = try Data(contentsOf: FloeArtifactStore.root().appendingPathComponent(file.relativePath))
                #expect(bytes.count == file.byteCount && StudioToolOutput.hash(bytes) == file.sha256)
                if action == "eda.export" { #expect(try EDAExchange.decodeProject(bytes) == board.project) }
            }
            context.toolCallID = "inspect-saved-electronics"
            let frame = try await invoke("studio.run", ["projectID": raw, "action": "inspectFrame", "inputJSON": text(["expectedRevision": revision, "maximumPixelSize": 320])], context)
            #expect(frame.artifacts.count == 1 && frame.artifacts[0].mimeType == "image/png" && frame.artifacts[0].byteCount > 0)
            let currentRecord = try await library.resolve(id).record
            let preview = try await PersonalContentPreviewService.shared.preview(PersonalContentPreviewService.shared.request(for: currentRecord))
            guard case .image(let pixels) = preview.content else { Issue.record("Expected actual drawing preview"); return }
            #expect(!pixels.isEmpty)
            let native = try await ElectronicsProjectSession.open(id: id, directory: location.url)
            #expect(native.workbench.project == board.project)
            #expect(await native.flushForClose())
            let reopened = try await ElectronicsProjectSession.open(id: id, directory: location.url)
            #expect(reopened.workbench.project == board.project)
            #expect(await reopened.flushForClose())
            let share = try await PersonalLibraryFileActions.share(try await library.resolve(id).record)
            defer { share.finish() }
            let imported = try await PersonalContentService.shared.importFile(share.url, folders: [])
            let importedLocation = try await library.resolve(imported.id)
            let importedProject = try ElectronicsSavedSnapshot(id: imported.id, directory: importedLocation.url).project
            #expect(imported.kind == .electronics && imported.id != id && importedProject.revision == 0)
            #expect(importedProject.components == board.project.components)
            #expect(importedProject.boards.flatMap(\.zones).allSatisfy { $0.fillState == nil && $0.fillRevision == nil && $0.filledPolygons.isEmpty })
            let copy = try await PersonalLibraryFileActions.duplicate(try await library.resolve(id).record, title: "QA Electronics copy \(UUID().uuidString.prefix(8))", to: [])
            let folderName = "QA Electronics folder " + String(UUID().uuidString.prefix(8))
            try await library.createFolder(String(folderName), in: [])
            let moved = try await PersonalLibraryFileActions.move(copy, to: [String(folderName)])
            #expect(moved.id == copy.id && moved.folders == [String(folderName)])
            let movedLocation = try await library.resolve(copy.id)
            let movedSession = try await ElectronicsProjectSession.open(id: copy.id, directory: movedLocation.url)
            #expect(movedSession.workbench.project.components == board.project.components)
            #expect(movedSession.workbench.project.boards.flatMap(\.zones).allSatisfy { $0.fillState == nil && $0.fillRevision == nil && $0.filledPolygons.isEmpty })
            #expect(await movedSession.flushForClose())
            try await PersonalLibraryFileActions.delete(try await library.resolve(imported.id).record, environment: environment)
            let folder = try #require(try await library.folderSnapshots(in: []).first { $0.components == [String(folderName)] })
            try await PersonalLibraryFileActions.deleteFolder(folder, environment: environment)
            // Keep only this self-authored original for the immediate UI pass;
            // the coordinator cleans it through the ordinary Files lifecycle.
        } catch {
            try? await environment.conversationStore.deleteConversation(id: conversation)
            throw error
        }
        try await environment.conversationStore.deleteConversation(id: conversation)
    }
}
#endif
