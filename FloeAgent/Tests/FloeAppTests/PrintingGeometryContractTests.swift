// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeTools
import FloePrintCore
import FloePersistence
@testable import FloeApp

@Suite("Printing dimensions through actual native tools", .serialized)
@MainActor struct PrintingGeometryContractTests {
    private func invoke(_ name: String, _ arguments: [String: Any], _ context: ToolContext) async throws -> [String: Any] {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: arguments), context: context)
        return try #require(JSONSerialization.jsonObject(with: Data((output.capturedOutput ?? output.summary).utf8)) as? [String: Any])
    }
    private func read(_ id: UUID, _ context: ToolContext) async throws -> (revision: String, state: [String: Any]) {
        var offset = 0, content = "", revision: String?
        repeat {
            let page = try await invoke("studio.read", ["projectID": id.uuidString, "offset": offset, "limit": 1000], context)
            let current = try #require(page["revision"] as? String)
            if let revision { #expect(revision == current) } else { revision = current }
            content += try #require(page["contentJSON"] as? String)
            guard let next = page["nextOffset"] as? Int else { break }
            offset = next
        } while true
        let result = try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
        return (try #require(revision), result)
    }
    private func measured(_ state: [String: Any]) throws -> [PrintObjectGeometryInspection] {
        let geometry = try #require(state["geometry"] as? [String: Any])
        #expect(geometry["complete"] as? Bool == true)
        #expect(geometry["units"] as? String == "mm")
        let rows = try #require(geometry["objects"])
        return try JSONDecoder().decode([PrintObjectGeometryInspection].self, from: JSONSerialization.data(withJSONObject: rows))
    }

    @Test func aTenMillimetreCubeAndItsScaleLeaveTheOriginalTwentyMillimetresUntouched() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let projectID = UUID(), library = try await PersonalContentService.shared.library()
        let record = try await library.create(kind: .printing, title: "Contract print dimensions \(UUID().uuidString.prefix(8))", id: projectID) { directory, id in
            try await PrintProjectDisk(root: directory.appendingPathComponent("Printing")).create(PrintProjectDocument(projectID: id))
        }
        let location = try await library.resolve(projectID)
        let session = try await PrintProjectSession.open(id: projectID, directory: location.url.appendingPathComponent("Printing"))
        await session.addCube()
        #expect(session.objects.count == 1)
        let conversationID = try await environment.studioCoordinator.assistant(for: record), runID = UUID()
        try await environment.runStore.saveRun(.init(id: runID, conversationID: conversationID, state: "executing", goal: "Keep the original 20 mm cube and add a new 10 mm cube", startedAt: Date()))
        var context = ToolContext(runID: runID, toolCallID: "read-original-dimensions", allowedToolNames: StudioCoordinator.names,
            cancellation: CancellationToken(), conversationID: conversationID)
        context.frozenEffectiveCatalogNames = StudioCoordinator.names
        context.approvalGrantID = UUID() // Host-supplied test grant, never model-authored authority.
        do {
            let before = try await read(projectID, context), original = try #require(measured(before.state).first)
            #expect(original.sizeMM == [20, 20, 20] && original.triangleCount == 12)
            context.toolCallID = "add-exact-ten-millimetre-cube"
            _ = try await invoke("studio.edit", ["projectID": projectID.uuidString, "expectedRevision": before.revision,
                "operationsJSON": #"[{"action":"addCube","name":"New 10 mm cube","sizeMM":10}]"#], context)
            let added = try await read(projectID, context), objects = try measured(added.state)
            let second = try #require(objects.first { $0.objectID != original.objectID })
            #expect(objects.count == 2 && second.sizeMM == [10, 10, 10])
            #expect(objects.first { $0.objectID == original.objectID }?.meshSHA256 == original.meshSHA256)
            #expect(second.meshSHA256 != original.meshSHA256)
            context.toolCallID = "scale-only-the-new-object"
            let edit = "[{\"action\":\"transform\",\"objectID\":\"\(second.objectID.uuidString)\",\"scale\":0.5}]"
            _ = try await invoke("studio.edit", ["projectID": projectID.uuidString, "expectedRevision": added.revision, "operationsJSON": edit], context)
            let scaled = try await read(projectID, context), actual = try measured(scaled.state)
            #expect(actual.first { $0.objectID == second.objectID }?.sizeMM == [5, 5, 5])
            #expect(actual.first { $0.objectID == original.objectID }?.meshSHA256 == original.meshSHA256)
            #expect(actual.first { $0.objectID == original.objectID }?.sizeMM == [20, 20, 20])
            #expect(scaled.state["resultIsCurrent"] as? Bool == false)
            let bytes = try Data(contentsOf: location.url.appendingPathComponent("Printing/print.json"))
            context.toolCallID = "reject-invalid-new-cube-size"
            do {
                _ = try await invoke("studio.edit", ["projectID": projectID.uuidString, "expectedRevision": scaled.revision,
                    "operationsJSON": #"[{"action":"addCube","sizeMM":0}]"#], context)
                Issue.record("Invalid cube size was silently accepted")
            } catch PrintError.invalidSetting {}
            #expect(try Data(contentsOf: location.url.appendingPathComponent("Printing/print.json")) == bytes)
            let saved = try await session.disk.load()
            let old = try #require(saved.objects?.first { $0.id == original.objectID })
            #expect(try await session.disk.meshAsset(old.meshAsset).sha256 == original.meshSHA256)
            try await environment.conversationStore.deleteConversation(id: conversationID)
        } catch {
            try? await environment.conversationStore.deleteConversation(id: conversationID)
            throw error
        }
    }

    private func makeSession(_ label: String) async throws -> (UUID, URL, PrintProjectSession) {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("printing-slice-selection-\(label)-\(UUID().uuidString)")
        try await PrintProjectDisk(root: root).create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: root)
        return (id, root, session)
    }

    private func waitForSliceIdle(_ session: PrintProjectSession) async throws {
        for _ in 0..<400 where session.isBusy {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(!session.isBusy)
    }

    @Test(.timeLimit(.minutes(2)))
    func selectionScopedSlicingOnlyUpdatesSelectedPlatesAndPreservesTheRest() async throws {
        let (_, root, session) = try await makeSession("scoped")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10),
            .init(action: .addPlate, name: "C"),
            .init(action: .addCube, name: "C", sizeMM: 6)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id, plateC = session.plates[2].id
        // Plate C carries an independent override; selection slicing must preserve it.
        let override = PrintPresetTemplate(name: "C standard", settings: PrintPresetTemplate.builtIns(for: .genericMarlinPLA)[1].settings)
        try await session.applyTemplate(override, to: [plateC], expectedRevision: session.document.revision)
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        _ = try await session.sliceAndWait(allPlates: true)
        #expect(session.outdatedPopulatedPlates.isEmpty)
        let digestA = try #require(session.plates[0].resultAsset)
        let digestC = try #require(session.plates[2].resultAsset)

        // Stale only plate B, then update just the outdated plates within a selection.
        let objectB = try #require(session.document.objects?.first(where: { $0.plateID == plateB }))
        try await session.apply([.init(action: .transform, objectID: objectB.id, x: 2)], expectedRevision: session.document.revision)
        // A Set never changes the processing order: the plan follows the document.
        let plan = session.slicePlan(for: [plateC, plateB])
        #expect(plan.populated.map(\.id) == [plateB, plateC])
        #expect(plan.outdated.map(\.id) == [plateB])
        #expect(plan.skipped == 0)
        let resultB = try await session.sliceAndWait(allPlates: true, onlyOutdated: true, requestedPlates: [plateB, plateC])
        #expect(resultB.lastPathComponent == session.plates[1].resultAsset)
        #expect(session.document.plateID == plateA)
        #expect(session.finishedPlates == 1)
        #expect(session.diagnostic == nil && session.locatedFailures.isEmpty)
        #expect(session.plateSummaries[plateA]?.resultIsCurrent == true)
        #expect(session.plateSummaries[plateB]?.resultIsCurrent == true)
        #expect(session.plateSummaries[plateC]?.resultIsCurrent == true)
        // The unselected plate and the already-current selection keep their results and settings.
        #expect(session.plates[0].resultAsset == digestA)
        #expect(session.plates[2].resultAsset == digestC)
        #expect(session.plates[2].settings?.layerHeight == override.settings.layerHeight)

        // Re-slicing one selected plate touches nothing else.
        _ = try await session.sliceAndWait(allPlates: true, requestedPlates: [plateC])
        #expect(session.finishedPlates == 1)
        #expect(session.plateSummaries[plateC]?.resultIsCurrent == true)
        #expect(session.plates[0].resultAsset == digestA)
        #expect(session.plates[1].resultAsset != nil)
        #expect(session.plates[2].settings?.layerHeight == override.settings.layerHeight)
    }

    @Test(.timeLimit(.minutes(2)))
    func slicePlanSkipsEmptyAndRemovedPlatesAndFollowsDocumentOrder() async throws {
        let (_, root, session) = try await makeSession("plan")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10),
            .init(action: .addPlate, name: "Empty")
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id, plateEmpty = session.plates[2].id
        let missing = UUID()
        var plan = session.slicePlan(for: [plateB, plateEmpty, missing, plateA])
        #expect(plan.populated.map(\.id) == [plateA, plateB])
        #expect(plan.outdated.map(\.id) == [plateA, plateB])
        #expect(plan.skipped == 2)

        // Removing a selected plate invalidates it: the id is no longer queued.
        try await session.apply([.init(action: .removePlate, plateID: plateB)], expectedRevision: session.document.revision)
        plan = session.slicePlan(for: [plateA, plateB, plateEmpty])
        #expect(plan.populated.map(\.id) == [plateA])
        #expect(plan.skipped == 2)

        // After slicing, only the empty and vanished ids remain skipped.
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        _ = try await session.sliceAndWait(allPlates: true)
        plan = session.slicePlan(for: [plateA, plateB, plateEmpty])
        #expect(plan.populated.map(\.id) == [plateA])
        #expect(plan.outdated.isEmpty)
        #expect(plan.skipped == 2)
    }

    @Test(.timeLimit(.minutes(2)))
    func selectionSliceCancellationDropsTheBatchAndKeepsTheSessionResumable() async throws {
        let (_, root, session) = try await makeSession("cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        session.slice(allPlates: true, requestedPlates: [plateA, plateB])
        session.cancel()
        try await waitForSliceIdle(session)
        #expect(!session.isBusy && !session.isCancelling)
        #expect(session.finishedPlates == 0)
        #expect(session.diagnostic == nil)
        #expect(session.plateSummaries[plateA]?.resultIsCurrent != true)
        // The same selection still slices afterwards, one plate at a time.
        _ = try await session.sliceAndWait(allPlates: true, requestedPlates: [plateA])
        #expect(session.finishedPlates == 1)
        #expect(session.plateSummaries[plateA]?.resultIsCurrent == true)
        #expect(session.plateSummaries[plateB]?.resultIsCurrent != true)
    }

    @Test(.timeLimit(.minutes(2)))
    func selectionSliceFailureStillCompletesOtherSelectedPlates() async throws {
        let (_, root, session) = try await makeSession("failure")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        let objectB = try #require(session.document.objects?.first(where: { $0.plateID == plateB }))
        try await session.apply([.init(action: .transform, objectID: objectB.id, x: 400)], expectedRevision: session.document.revision)
        await #expect(throws: PrintError.outsideBed) {
            _ = try await session.sliceAndWait(allPlates: true, requestedPlates: [plateA, plateB])
        }
        #expect(session.finishedPlates == 1)
        #expect(session.plateSummaries[plateA]?.resultIsCurrent == true)
        #expect(session.plateSummaries[plateB]?.resultIsCurrent != true)
        #expect(session.locatedFailures.allSatisfy { $0.plateID == plateB })
        #expect(session.diagnostic?.contains(session.plates[1].name) == true)
    }

    @Test(.timeLimit(.minutes(2)))
    func singlePlateAssistantSliceVerifiesResultAndNeverMovesTheVisiblePlate() async throws {
        let (_, root, session) = try await makeSession("assistant-single")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10),
            .init(action: .addPlate, name: "C"),
            .init(action: .addCube, name: "C", sizeMM: 6)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id, plateC = session.plates[2].id
        // Keep the visible plate without a result: an assistant slice of
        // another plate must not select it or produce results for it.
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)

        let file = try await session.slicePlateAndWait(plateB, onlyOutdated: false)
        #expect(session.document.plateID == plateA)
        #expect(file.lastPathComponent == session.plates[1].resultAsset)
        #expect(session.plates[0].resultAsset == nil && session.plates[2].resultAsset == nil)
        #expect(session.plateSummaries[plateB]?.resultIsCurrent == true)
        #expect(session.plateSummaries[plateA]?.resultIsCurrent != true)
        #expect(session.plateSummaries[plateC]?.resultIsCurrent != true)

        // The produced file verifies against its plate and current revision.
        let revision = session.document.revision
        try await session.verifyPlateResult(file, plateID: plateB, revision: revision)

        // A different existing plate has no recorded result, an unknown plate
        // is rejected outright, a moved-on revision is stale, and a foreign
        // file is never accepted as this plate's result.
        await #expect(throws: PrintError.invalidArtifact) {
            try await session.verifyPlateResult(file, plateID: plateA, revision: revision)
        }
        await #expect(throws: PrintError.invalidSetting("plate")) {
            try await session.verifyPlateResult(file, plateID: UUID(), revision: revision)
        }
        await #expect(throws: PrintError.staleResult) {
            try await session.verifyPlateResult(file, plateID: plateB, revision: revision + 1)
        }
        let foreign = root.appendingPathComponent("foreign.gcode")
        try Data("G28\n".utf8).write(to: foreign)
        await #expect(throws: PrintError.invalidArtifact) {
            try await session.verifyPlateResult(foreign, plateID: plateB, revision: revision)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func singlePlateAssistantOnlyOutdatedReusesCurrentResultAndRejectsStaleFiles() async throws {
        let (_, root, session) = try await makeSession("assistant-outdated")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        _ = try await session.sliceAndWait(allPlates: true)
        let digestB = try #require(session.plates[1].resultAsset)

        // Already current: the verified bytes are reused without re-slicing.
        let reused = try await session.slicePlateAndWait(plateB, onlyOutdated: true)
        #expect(reused.lastPathComponent == digestB)
        #expect(session.plates[1].resultAsset == digestB)
        #expect(session.document.plateID == plateA)

        // Any committed edit moves the revision: the old file must not verify.
        let objectB = try #require(session.document.objects?.first(where: { $0.plateID == plateB }))
        let currentRevision = session.document.revision
        try await session.apply([.init(action: .transform, objectID: objectB.id, x: 1)], expectedRevision: currentRevision)
        await #expect(throws: PrintError.staleResult) {
            try await session.verifyPlateResult(reused, plateID: plateB, revision: currentRevision)
        }

        // Re-slicing only the outdated plate publishes new bytes; the orphaned
        // previous file fails verification even at the new revision.
        let replacement = try await session.slicePlateAndWait(plateB, onlyOutdated: true)
        #expect(replacement.standardizedFileURL != reused.standardizedFileURL)
        #expect(session.plates[1].resultAsset != digestB)
        #expect(session.plates[0].resultAsset != nil)
        let newRevision = session.document.revision
        try await session.verifyPlateResult(replacement, plateID: plateB, revision: newRevision)
        await #expect(throws: PrintError.invalidArtifact) {
            try await session.verifyPlateResult(reused, plateID: plateB, revision: newRevision)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func singlePlateAssistantSliceRejectsUnknownAndEmptyPlatesWithoutSideEffects() async throws {
        let (_, root, session) = try await makeSession("assistant-invalid")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "Empty")
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateEmpty = session.plates[1].id
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        await #expect(throws: PrintError.invalidSetting("plate")) {
            _ = try await session.slicePlateAndWait(UUID(), onlyOutdated: false)
        }
        await #expect(throws: PrintError.invalidMesh) {
            _ = try await session.slicePlateAndWait(plateEmpty, onlyOutdated: false)
        }
        // Rejections change nothing and surface no diagnostic in the throwing API.
        #expect(session.document.plateID == plateA)
        #expect(session.plates[0].resultAsset == nil && session.plates[1].resultAsset == nil)
        #expect(session.diagnostic == nil)
        await #expect(throws: PrintError.invalidSetting("plate")) {
            try await session.verifyPlateResult(root.appendingPathComponent("x.gcode"), plateID: UUID(),
                                                revision: session.document.revision)
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func singlePlateAssistantSliceCancellationThrowsWithoutReturningAFileAndStaysResumable() async throws {
        let (_, root, session) = try await makeSession("assistant-cancel")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        // Cancellation is requested before the child task starts, so no slice
        // can commit and no result URL may escape the call.
        let task = Task { try await session.slicePlateAndWait(plateB, onlyOutdated: false) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await waitForSliceIdle(session)
        #expect(!session.isBusy && !session.isCancelling)
        #expect(session.plates[1].resultAsset == nil)
        #expect(session.document.plateID == plateA)
        // The same plate still slices afterwards and verifies normally.
        let file = try await session.slicePlateAndWait(plateB, onlyOutdated: false)
        #expect(file.lastPathComponent == session.plates[1].resultAsset)
        try await session.verifyPlateResult(file, plateID: plateB, revision: session.document.revision)
    }
}
#endif
