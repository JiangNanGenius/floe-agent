// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloePrintCore
import FloeTools
import FloePersistence
import Testing
@testable import FloeApp

@Suite("Native printing runtime", .serialized)
@MainActor
struct NativePrintingIntegrationTests {
    @Test
    func importedPlainProgramsUseImmutableSnapshotsAndKeepCNCReadOnly() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("program-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("sample.GCODE")
        let printData = Data("N1g90\nn2m83\nn3g1z.2f600\nn4g1x10e.5\nn5g1z.4\nn6g1x0e.5\n".utf8)
        let cnc = "G21 G90\nG0 X0 Y0 Z2\nG1 X10 Y0 F120 (E9)\nM30\n"
        try Data(cnc.utf8).write(to: file)
        #expect(WorkspacePreviewContentProbe.containsExtruderMotion(printData))
        #expect(!WorkspacePreviewContentProbe.containsExtruderMotion(Data(cnc.utf8)))
        guard case .printing(let bytes) = try CADProgramPreview.load(url: file, sourceData: printData) else {
            Issue.record("Workspace snapshot was replaced by the live file")
            return
        }
        let preview = try PrintGCodePreview.read(bytes)
        #expect(preview.layers.map(\.z) == [0.2, 0.4])
        #expect(preview.summary.filamentMM == 1 && preview.summary.extrusionMoves == 2)
        #expect(abs(preview.movementSeconds - 2.04) < 1e-6)
        guard case .machining(let source) = try CADProgramPreview.load(url: file) else {
            Issue.record("Milling source was misrouted to extrusion preview")
            return
        }
        #expect(source == cnc)
        let plain = root.appendingPathComponent("print.gco")
        try printData.write(to: plain)
        guard case .printing(let imported) = try CADProgramPreview.load(url: plain) else {
            Issue.record("Imported plain print program was not previewable")
            return
        }
        #expect(imported == printData)
        #expect(try String(contentsOf: file, encoding: .utf8) == cnc)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted() == ["print.gco", "sample.GCODE"])
        #expect(throws: PrintError.self) { try CADProgramPreview.load(url: file, sourceData: Data()) }
    }

    @Test
    func configurationRoundTripAndRejectedEditPreserveTheProject() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plate-profile-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), disk = PrintProjectDisk(root: root)
        try await disk.create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: root)
        session.layerHeight = 0.3
        session.machine.name = "Fixture"
        session.machine.scripts.beforeLayer = "; layer {layer}"
        let exported = await session.exportConfiguration()
        let url = try #require(exported)
        let bytes = try await PrintProjectHandoff.selectedFile(url, limit: 512 * 1024)
        let profile = try JSONDecoder().decode(PrintSettingsFile.self, from: bytes).validated()
        #expect(profile == session.draftSettings)
        session.discardUnsavedSettings()
        #expect(!session.hasUnsavedSettings && session.layerHeight == 0.2)
        session.processSettings["outputTemp"] = 212
        try await session.saveSettingsForClose()
        #expect(!session.hasUnsavedSettings)
        try await session.applyConfiguration(profile, expectedRevision: session.document.revision)
        #expect(session.draftSettings == profile)
        #expect(session.processSettings["outputTemp"] == nil)
        await session.undo()
        #expect(session.processSettings["outputTemp"] == 212)
        let before = session.document.revision
        var invalid = profile
        invalid.machine.scripts.end = "{unknown}"
        await #expect(throws: PrintError.self) {
            try await session.applyConfiguration(invalid, expectedRevision: before)
        }
        await #expect(throws: PrintError.self) {
            try await session.apply([.init(action: .addCube), .init(action: .moveObject, plateID: UUID())], expectedRevision: before)
        }
        let saved = try await disk.load()
        #expect(saved.revision == before)
        #expect(session.selectedObjectID == nil && session.objects.isEmpty)
    }

    @Test
    func duplicateFaceRepairIsUndoableAndStaleRequestsCannotOverwriteEdits() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plate-repair-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), disk = PrintProjectDisk(root: root)
        let face: [Float] = [0,0,0, 1,0,0, 0,1,0]
        var document = PrintProjectDocument(projectID: id)
        document.meshAsset = try await disk.storeMesh(PrintMesh(positions: face + face))
        try await disk.create(document)
        let session = try await PrintProjectSession.open(id: id, directory: root)
        let checks = try await disk.inspect(session.objects)
        let row = try #require(checks.first)
        #expect(row.geometry.duplicateFaces == 1 && row.geometry.boundaryEdges == 3)
        let revision = session.document.revision
        try await session.repairObject(row.id, expectedRevision: revision)
        #expect(session.triangleCount == 1)
        await #expect(throws: PersonalContentError.self) {
            try await session.repairObject(row.id, expectedRevision: revision)
        }
        await session.undo()
        #expect(session.triangleCount == 2 && session.document.meshAsset == document.meshAsset)
    }

    @Test(.timeLimit(.minutes(2)))
    func slicesPopulatedPlatesWithoutChangingTheSelectionAndRetainsCompletedWorkOnFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plate-batch-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), disk = PrintProjectDisk(root: root)
        try await disk.create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: root)
        let first = session.document.plateID
        try await session.apply([
            .init(action: .addCube, sizeMM: 4),
            .init(action: .addPlate, name: "Empty"),
            .init(action: .addPlate, name: "Second"),
            .init(action: .addCube, sizeMM: 6)
        ], expectedRevision: session.document.revision)
        let second = session.document.plateID
        let secondObject = try #require(session.selectedObjectID)
        let secondURL = try await session.sliceAndWait(allPlates: true)
        let saved = try await disk.load()
        #expect(session.finishedPlates == 2 && session.progress == 1)
        #expect(saved.plateID == second && session.selectedObjectID == secondObject)
        #expect(saved.plates?[1].resultAsset == nil)
        #expect(saved.plates?[2].resultAsset == secondURL.lastPathComponent)
        try await session.apply([.init(action: .selectPlate, plateID: first)], expectedRevision: saved.revision)
        #expect(session.resultIsCurrent && session.result != secondURL)
        let previousFirst = try #require(session.result)
        try await session.apply([.init(action: .transform, objectID: secondObject, x: 300)], expectedRevision: session.document.revision)
        #expect(session.resultIsCurrent)
        await #expect(throws: PrintError.outsideBed) { _ = try await session.sliceAndWait(allPlates: true) }
        #expect(session.finishedPlates == 1 && session.resultIsCurrent)
        #expect(session.document.plateID == first)
        #expect(FileManager.default.fileExists(atPath: previousFirst.path))
        try await session.apply([.init(action: .selectPlate, plateID: second)], expectedRevision: session.document.revision)
        #expect(!session.resultIsCurrent && session.result == secondURL)
    }

    @Test(.timeLimit(.minutes(2)))
    func printAssistantEditsAnExistingWorkAndPublishesAReopenableSlice() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let library = try await PersonalContentService.shared.library()
        let id = UUID()
        let record = try await library.create(kind: .printing, title: "QA print assistant \(id.uuidString.prefix(8))", id: id) { directory, projectID in
            try await PrintProjectDisk(root: directory.appendingPathComponent("Printing"))
                .create(PrintProjectDocument(projectID: projectID))
        }
        let root = try await library.resolve(id).url.appendingPathComponent("Printing")
        let seed = try await PrintProjectSession.open(id: id, directory: root)
        try await seed.apply([.init(action: .addCube, name: "Spacer", sizeMM: 8)], expectedRevision: seed.document.revision)
        let part = try #require(seed.selectedObject)
        try seed.releaseSavedSession()

        let conversation = try await environment.studioCoordinator.assistant(for: record)
        do {
            let run = UUID()
            try await environment.runStore.saveRun(.init(id: run, conversationID: conversation, state: "executing",
                goal: "Scale the spacer to 4 mm and prepare a local slice", startedAt: Date()))
            @MainActor func invoke(_ name: String, _ arguments: [String: Any]) async throws -> ToolExecutionOutput {
                let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
                // The host supplies the same project-scoped grant used by the other native Studio tests.
                var context = ToolContext(runID: run, toolCallID: UUID().uuidString, allowedToolNames: StudioCoordinator.names,
                    cancellation: CancellationToken(), conversationID: conversation)
                context.frozenEffectiveCatalogNames = StudioCoordinator.names
                context.approvalGrantID = UUID()
                return try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: arguments), context: context)
            }
            @MainActor func json(_ output: ToolExecutionOutput) throws -> [String: Any] {
                try #require(JSONSerialization.jsonObject(with: Data((output.capturedOutput ?? output.summary).utf8)) as? [String: Any])
            }
            let read: [String: Any] = ["projectID": id.uuidString, "offset": 0, "limit": 12000]
            let original = try json(try await invoke("studio.read", read))
            let revision = try #require(original["revision"] as? String)
            let edits = """
                [{"action":"transform","objectID":"\(part.id.uuidString)","scale":0.5},
                 {"action":"settings","layerHeight":0.25,"processSettings":{"sliceFillSparse":0.35}}]
                """
            let edited = try json(try await invoke("studio.edit", ["projectID": id.uuidString,
                "expectedRevision": revision, "operationsJSON": edits]))
            let disk = PrintProjectDisk(root: root)
            let saved = try await disk.load()
            #expect(edited["revision"] as? String == String(saved.revision))
            #expect(saved.revision == seed.document.revision + 1 && saved.layerHeight == 0.25)
            #expect(saved.processSettings?["sliceFillSparse"] == 0.35)
            let changed = try #require(saved.objects?.first)
            #expect(changed.id == part.id && changed.meshAsset != part.meshAsset)
            let bounds = PrintProjectSession.bounds(try await disk.mesh(saved))
            #expect(bounds.high[2] - bounds.low[2] == 4)

            let output = try await invoke("studio.run", ["projectID": id.uuidString, "action": "slice"])
            let receipt = try json(output)
            let artifact = try #require(output.outputFiles.first)
            guard case .verified(let snapshot) = RunOutputSnapshotStore.verify(artifact) else {
                throw PrintError.invalidArtifact
            }
            let originalSession = try await PrintProjectSession.open(id: id, directory: root)
            try originalSession.releaseSavedSession()
            let reopened = try await PrintProjectSession.open(id: id, directory: root)
            #expect(reopened !== originalSession && reopened.resultIsCurrent)
            #expect(reopened.document.resultLayerCount == 16)
            let file = try #require(reopened.result)
            let bytes = try Data(contentsOf: file)
            #expect(try Data(contentsOf: snapshot) == bytes)
            #expect(artifact.byteCount == bytes.count && artifact.sha256 == StudioToolOutput.hash(bytes))
            #expect(receipt["sha256"] as? String == artifact.sha256)
            #expect(receipt["fileName"] as? String == file.lastPathComponent)
            #expect(String(decoding: bytes, as: UTF8.self).contains("; sliceFillSparse = 0.35"))
            let preview = try PrintGCodePreview.read(bytes)
            #expect(!preview.layers.isEmpty && preview.summary.filamentMM > 0)
            let final = try json(try await invoke("studio.read", read))
            #expect(final["revision"] as? String == String(reopened.document.revision))
            let content = try #require(final["contentJSON"] as? String)
            let state = try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
            #expect(state["resultIsCurrent"] as? Bool == true)
            #expect(state["needsSlicing"] as? Bool == false)
            try reopened.releaseSavedSession()
        } catch {
            try? await environment.conversationStore.deleteConversation(id: conversation)
            throw error
        }
        try await environment.conversationStore.deleteConversation(id: conversation)
        let finished = try await library.resolve(id)
        _ = try await library.softDelete(finished.record)
    }

    @Test
    func plateEditsDoNotPersistInvalidLayerDrafts() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plate-draft-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), disk = PrintProjectDisk(root: root)
        try await disk.create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: root)
        let revision = session.document.revision
        session.layerHeight = 0
        await #expect(throws: PrintError.invalidSetting("layer height")) {
            try await session.apply([.init(action: .addCube)], expectedRevision: revision)
        }
        let saved = try await disk.load()
        #expect(saved.revision == revision && saved.layerHeight > 0)
        #expect(session.selectedObject == nil && session.objects.isEmpty)
        try await session.apply([.init(action: .settings, layerHeight: 0.2),
                                 .init(action: .addCube)], expectedRevision: revision)
        #expect(session.objects.count == 1)
    }

    @Test(.timeLimit(.minutes(2)))
    func failedResliceKeepsThePreviousFileAndChecksItsSettingsBeforeExport() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("print-reslice-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), disk = PrintProjectDisk(root: root)
        try await disk.create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: root)
        try await session.apply([.init(action: .addCube, sizeMM: 4)], expectedRevision: session.document.revision)
        session.machine.tools.append(.init(id: 1))
        let objectID = try #require(session.selectedObject?.id)
        try await session.apply([.init(action: .assignTool, objectID: objectID, toolID: 1)], expectedRevision: session.document.revision)
        #expect(session.machine.selectedTool == 0)
        let previousFile = try await session.sliceAndWait()
        let originalBytes = try Data(contentsOf: previousFile)
        let original = try await disk.load()
        let originalMachine = session.machine
        #expect(original.machine?.selectedTool == 1)
        #expect(String(decoding: originalBytes, as: UTF8.self).contains("kinematics=cartesian; tool=1"))
        #expect(session.resultIsCurrent)

        session.machine.bedWidth = 1
        await #expect(throws: PrintError.outsideBed) { _ = try await session.sliceAndWait() }
        let afterInvalid = try await disk.load()
        #expect(afterInvalid.revision == original.revision)
        #expect(afterInvalid.machine == original.machine)
        #expect(!session.resultIsCurrent)
        session.machine = originalMachine
        #expect(session.resultIsCurrent)

        // The editor permits a custom end block. The actual generated file inspector rejects inch-mode output.
        session.machine.scripts.end += "\nG20"
        session.layerHeight = 0.3
        await #expect(throws: PrintError.unsupportedFormat) { _ = try await session.sliceAndWait() }
        let afterFailure = try await disk.load()
        #expect(afterFailure.layerHeight == 0.3 && afterFailure.machine == session.machine)
        #expect(afterFailure.resultAsset == original.resultAsset)
        #expect(!session.hasUnsavedSettings && !session.resultIsCurrent)
        #expect(session.result == previousFile)
        #expect(try Data(contentsOf: previousFile) == originalBytes)

        session.machine = originalMachine
        let replacement = try await session.sliceAndWait()
        #expect(session.resultIsCurrent && session.result == replacement)
        #expect(replacement != previousFile)
    }

    @Test(.timeLimit(.minutes(2)))
    func visibleDefaultsReachRealGCodeAndRepeatedSlicesPublishNewCompletion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("print-defaults-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = PrintProjectDisk(root: root), id = UUID()
        let vertices: [[Float]] = [[0,0,0],[20,0,0],[20,20,0],[0,20,0],
                                   [0,0,20],[20,0,20],[20,20,20],[0,20,20]]
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],
                     [1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        let asset = try await disk.storeMesh(PrintMesh(positions: faces.flatMap { $0.flatMap { vertices[$0] } }))
        var original = PrintProjectDocument(projectID: id)
        original.meshAsset = asset; original.meshName = "20 mm cube"
        // Existing documents omitted processSettings; the displayed defaults
        // must now reach the engine rather than its different fallback values.
        try await disk.create(original)
        let session = try await PrintProjectSession.open(id: id, directory: root)
        #expect(!session.hasUnsavedSettings)
        for _ in 0..<2 {
            let previousCompletion = session.completedSliceRevision
            let file = try await session.sliceAndWait()
            let bytes = try Data(contentsOf: file), text = String(decoding: bytes, as: UTF8.self)
            #expect(text.contains("; sliceFillSparse = 0.15"))
            #expect(text.contains("; sliceTopLayers = 4"))
            #expect(text.contains("; sliceBottomLayers = 4"))
            #expect(try GCodeInspector.inspect(bytes).layerCount == 100)
            #expect(session.completedSliceRevision != previousCompletion)
            #expect(session.completedSliceRevision == session.document.revision)
            #expect(session.resultIsCurrent)
            let saved = try await disk.load()
            #expect(saved.processSettings?["sliceFillSparse"] == 0.15)
            #expect(saved.processSettings?["sliceTopLayers"] == 4)
            #expect(saved.processSettings?["sliceBottomLayers"] == 4)
        }
        let beforeRejected = try await disk.load()
        await #expect(throws: PrintError.invalidSetting("unknownSetting")) {
            try await session.apply([.init(action: .settings, processSettings: ["unknownSetting": 3])], expectedRevision: session.document.revision)
        }
        #expect(try await disk.load().revision == beforeRejected.revision)
        // Reproduce the actual QA spelling with a valid centred cube. Those
        // accepted settings must reach both the saved original and G-code.
        try await session.apply([.init(action: .settings, processSettings: ["infillPercent": 35, "topLayers": 5, "bottomLayers": 5])], expectedRevision: session.document.revision)
        let migrated = try await disk.load()
        #expect(migrated.processSettings?["sliceFillSparse"] == 0.35)
        #expect(migrated.processSettings?["infillPercent"] == nil)
        let output = String(decoding: try Data(contentsOf: await session.sliceAndWait()), as: UTF8.self)
        #expect(output.contains("; sliceFillSparse = 0.35"))
        #expect(output.contains("; sliceTopLayers = 5"))
        #expect(output.contains("; sliceBottomLayers = 5"))
        let historicalDisk = PrintProjectDisk(root: root.appendingPathComponent("historical-result"))
        let historicalID = UUID()
        var historical = PrintProjectDocument(projectID: historicalID)
        historical.meshAsset = try await historicalDisk.storeMesh(PrintMesh(positions: faces.flatMap { $0.flatMap { vertices[$0] } }))
        historical.resultFingerprint = String(repeating: "0", count: 64)
        historical.resultLayerCount = 100
        try await historicalDisk.create(historical)
        _ = try await historicalDisk.commit(historical, expectedRevision: 0, asset: Data(output.utf8), fileExtension: "gcode")
        let restored = try await PrintProjectSession.open(id: historicalID, directory: root.appendingPathComponent("historical-result"))
        #expect(restored.result != nil)
        #expect(!restored.resultIsCurrent, "An older adapter/settings fingerprint cannot certify a current result.")
        _ = try await restored.sliceAndWait()
        #expect(restored.resultIsCurrent)
        // A real saved legacy project lets the UI verify compatibility and
        // automatic Preview without restoring a removed standalone New menu.
        let fixtureID = UUID(uuidString: "B9827A3B-1D6A-496D-9591-DF33605FA9B7")!
        let library = try await PersonalContentService.shared.library()
        _ = try await library.create(kind: .printing, title: "QA-Closure-Print-Preview", id: fixtureID) { directory, projectID in
            let seed = PrintProjectDisk(root: directory.appendingPathComponent("Printing"))
            var document = PrintProjectDocument(projectID: projectID)
            document.meshAsset = try await seed.storeMesh(PrintMesh(positions: faces.flatMap { $0.flatMap { vertices[$0] } }))
            document.meshName = "20 mm cube"
            try await seed.create(document)
        }
    }
    @Test(.timeLimit(.minutes(2)))
    func bundledWebKitEngineProducesValidatedFDMAndResinBytes() async throws {
        let vertices: [[Float]] = [[-2,-2,0],[2,-2,0],[2,2,0],[-2,2,0],
                                   [-2,-2,1],[2,-2,1],[2,2,1],[-2,2,1]]
        let faces = [[0,2,1],[0,3,2],[4,5,6],[4,6,7],[0,1,5],[0,5,4],
                     [1,2,6],[1,6,5],[2,3,7],[2,7,6],[3,0,4],[3,4,7]]
        let mesh = try PrintMesh(positions: faces.flatMap { $0.flatMap { vertices[$0] } })
        let backend = NativePrintBackend()
        let service = PrintSlicingService(backend: backend)
        for preset in [PrintPreset.genericMarlinPLA, .genericCTBV3] {
            let input = try PrintInput(mesh: mesh, preset: preset)
            let request = PrintRequest(identity: .init(projectID: UUID(), plateID: UUID(), revision: 1), input: input)
            let result = try await service.slice(request)
            #expect(result.identity == request.identity)
            #expect(result.inputFingerprint == input.fingerprint)
            #expect(!result.data.isEmpty)
            #expect(result.layerCount > 0)
            switch preset {
            case .genericMarlinPLA:
                #expect(try GCodeInspector.inspect(result.data).layerCount == result.layerCount)
            case .genericCTBV3:
                #expect(try CTBHeader.inspect(result.data).layerCount == result.layerCount)
            }
        }
    }
}
#endif
