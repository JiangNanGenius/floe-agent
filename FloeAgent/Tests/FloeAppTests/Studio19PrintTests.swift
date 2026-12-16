// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import CryptoKit
import Foundation
import Testing
import FloePrintCore
import FloeTools
@testable import FloeApp

@Suite("Studio19 multi-plate print review", .serialized)
@MainActor
struct Studio19PrintTests {
    private func makeProject(_ label: String) async throws -> (UUID, URL, PrintProjectSession) {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio19-\(label)-\(UUID().uuidString)")
        let disk = PrintProjectDisk(root: root)
        try await disk.create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: root)
        return (id, root, session)
    }

    @Test(.timeLimit(.minutes(2)))
    func nonEmptyEditedMultiPlateProjectArrangesAppliesTemplatesAndReopensWithDurableMetrics() async throws {
        let (id, root, session) = try await makeProject("reopen")
        defer { try? FileManager.default.removeItem(at: root) }
        var machine = session.machine
        machine.bedWidth = 100; machine.bedDepth = 100; machine.buildHeight = 80
        machine.tools.append(.init(id: 1))
        try await session.applyConfiguration(PrintSettingsFile(preset: .genericMarlinPLA, layerHeight: 0.2,
            processSettings: session.processSettings, machine: machine), expectedRevision: session.document.revision)
        let firstPlate = session.document.plateID
        try await session.apply([
            .init(action: .addCube, name: "Base", sizeMM: 60),
            .init(action: .addCube, name: "Tall", sizeMM: 60),
            .init(action: .addPlate, name: "Inserts"),
            .init(action: .addCube, name: "Insert", sizeMM: 40)
        ], expectedRevision: session.document.revision)
        let secondPlate = session.document.plateID
        let insertID = try #require(session.selectedObjectID)
        try await session.apply([.init(action: .assignTool, objectID: insertID, toolID: 1)], expectedRevision: session.document.revision)

        // A stock single-tool preset must not discard the insert's tool.
        let stock = PrintPresetTemplate.builtIns(for: .genericMarlinPLA)[0]
        let beforeTemplate = session.document.revision
        await #expect(throws: PrintError.self) {
            try await session.applyTemplate(stock, to: [secondPlate], expectedRevision: beforeTemplate)
        }
        #expect(try await session.disk.load().revision == beforeTemplate)
        // Reuse its process settings on the actual dual-tool machine.
        var fineSettings = stock.settings
        fineSettings.machine = machine
        let fine = PrintPresetTemplate(name: "Fine · 2 tools", settings: fineSettings)
        try await session.applyTemplate(fine, to: [secondPlate], expectedRevision: beforeTemplate)
        #expect(session.document.plates?.first(where: { $0.id == firstPlate })?.settings == nil)
        #expect(session.document.plates?.first(where: { $0.id == secondPlate })?.settings?.layerHeight == 0.12)
        #expect(session.document.plates?.first(where: { $0.id == secondPlate })?.settings?.machine == machine)
        #expect(session.document.layerHeight == 0.2)
        try await session.saveTemplate(PrintPresetTemplate(name: "Studio19 自定义", settings: session.draftSettings),
                                       expectedRevision: session.document.revision)
        #expect(session.document.presetTemplates?.count == 1)

        // Two existing plates cannot hold two 60 mm parts on a 100 mm bed plus a separate tool plate.
        let beforeFailedArrange = try await session.disk.load()
        await #expect(throws: PrintLayoutFailure.self) {
            try await session.apply([.init(action: .arrangeAll, allowNewPlates: false)], expectedRevision: session.document.revision)
        }
        #expect(try await session.disk.load().revision == beforeFailedArrange.revision)
        #expect(!session.locatedFailures.isEmpty)

        await session.arrangeAcrossPlates(allowNewPlates: true)
        #expect(session.diagnostic == nil && session.plates.count == 3)
        #expect(session.document.objects?.count == 3)
        let insert = try #require(session.document.objects?.first(where: { $0.id == insertID }))
        #expect(insert.toolID == 1 && insert.plateID == secondPlate)

        // Edit real geometry after packing so the reopened project proves edited state survives.
        try await session.apply([.init(action: .selectPlate, plateID: firstPlate)], expectedRevision: session.document.revision)
        let base = try #require(session.objects.first(where: { $0.name == "Base" }))
        try await session.apply([.init(action: .transform, objectID: base.id, scale: 0.5)], expectedRevision: session.document.revision)
        let editedBounds = PrintProjectSession.bounds(try await session.disk.meshAsset(try #require(session.document.objects?.first(where: { $0.id == base.id })?.meshAsset)))
        #expect(abs((editedBounds.high[0] - editedBounds.low[0]) - 30) < 1e-4)

        let output = try await session.sliceAndWait(allPlates: true)
        #expect(session.finishedPlates == 3 && session.completedSliceRevision == session.document.revision)
        #expect(output.pathExtension == "gcode")
        for plate in session.plates {
            #expect(session.plateSummaries[plate.id]?.resultIsCurrent == true)
            #expect(plate.resultAsset != nil && (plate.resultLayerCount ?? 0) > 0)
            #expect((plate.resultFilamentMM ?? 0) > 0 && (plate.resultEstimatedSeconds ?? 0) > 0)
            #expect(plate.resultSlicedAt != nil)
        }
        let liveReview = await session.buildReview()
        #expect(liveReview.totals.populatedCount == 3 && liveReview.totals.objectCount == 3)
        #expect(liveReview.totals.errorCount == 0 && liveReview.totals.filamentMM > 0 && liveReview.totals.estimatedSeconds > 0)
        #expect(liveReview.rows.allSatisfy { $0.resultState == .current && $0.metrics != nil })

        let savedRevision = session.document.revision
        try session.releaseSavedSession()
        let reopened = try await PrintProjectSession.open(id: id, directory: root)
        defer { try? reopened.releaseSavedSession() }
        #expect(reopened !== session && reopened.document.revision == savedRevision)
        #expect(reopened.plates.count == 3 && reopened.document.presetTemplates?.first?.name == "Studio19 自定义")
        #expect(reopened.document.plates?.first(where: { $0.id == secondPlate })?.settings?.layerHeight == 0.12)
        #expect(reopened.resultIsCurrent)
        let restoredReview = await reopened.buildReview()
        #expect(restoredReview.rows.allSatisfy { $0.resultState == .current })
        #expect(abs(restoredReview.totals.filamentMM - liveReview.totals.filamentMM) < 1e-6)
        #expect(abs(restoredReview.totals.estimatedSeconds - liveReview.totals.estimatedSeconds) < 1e-6)

        let inspection = try JSONSerialization.jsonObject(with: await reopened.inspectionData(cancellation: CancellationToken())) as? [String: Any]
        let platesJSON = try #require(inspection?["plates"] as? [[String: Any]])
        #expect(platesJSON.count == 3 && inspection?["resultIsCurrent"] as? Bool == true)
        #expect(platesJSON.contains { ($0["hasSettingsOverride"] as? Bool) == true && ($0["layerCount"] as? Int ?? 0) > 0 })

        // Undo is scoped to the open session. Remove the persisted override,
        // verify invalidation and undo this real change after reopening.
        let original = try #require(reopened.plates.first { $0.id == secondPlate })
        try await reopened.clearPlateSettings([secondPlate], expectedRevision: savedRevision)
        #expect(reopened.document.revision == savedRevision + 1 && reopened.canUndo)
        let cleared = try #require(reopened.plates.first { $0.id == secondPlate })
        #expect(cleared.settings == nil && cleared.resultAsset == nil)
        await reopened.undo()
        #expect(reopened.document.revision == savedRevision + 2 && reopened.canRedo)
        try await reopened.saveSettingsForClose()
        let restored = try await reopened.disk.load()
        let restoredPlate = try #require(restored.plates?.first { $0.id == secondPlate })
        #expect(restoredPlate.settings == original.settings && restoredPlate.resultAsset == original.resultAsset)
        #expect(reopened.plateSummaries[secondPlate]?.resultIsCurrent == true)
    }

    private func verifiedGCode(_ url: URL) throws -> (data: Data, commands: SHA256.Digest, metrics: PrintSliceMetrics) {
        let data = try Data(contentsOf: url)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        try #require(url.lastPathComponent == hash + ".gcode")
        // Kiri:Moto includes generation time in its comments. Check the exact
        // command stream separately from the full file's content address.
        let text = try #require(String(data: data, encoding: .utf8))
        let commands = text.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let command = line.prefix { $0 != ";" }.trimmingCharacters(in: .whitespaces)
            return command.isEmpty ? nil : command
        }.joined(separator: "\n")
        try #require(!commands.isEmpty)
        return (data, SHA256.hash(data: Data(commands.utf8)), try PrintSliceMetrics.measure(data: data, format: .gcode))
    }

    @Test(.timeLimit(.minutes(2)))
    func failuresLocateExactObjectsAndDamagedSliceStillReopensForReview() async throws {
        let (id, root, session) = try await makeProject("locate")
        defer { try? FileManager.default.removeItem(at: root) }
        try await session.apply([.init(action: .addCube, name: "Runaway", sizeMM: 20)], expectedRevision: session.document.revision)
        let runaway = try #require(session.selectedObject)
        try await session.apply([.init(action: .transform, objectID: runaway.id, x: 400)], expectedRevision: session.document.revision)
        #expect(session.plateSummaries[session.document.plateID]?.errorCount ?? 0 > 0)

        await #expect(throws: PrintError.outsideBed) { _ = try await session.sliceAndWait() }
        let failure = try #require(session.locatedFailures.first)
        #expect(failure.plateID == session.document.plateID && failure.objectIDs.contains(runaway.id))
        await session.focusOnFailure(failure)
        #expect(session.selectedObjectID == runaway.id)

        // Bring it back, drop to bed, slice, then simulate external loss of the slice file.
        try await session.apply([.init(action: .transform, objectID: runaway.id, x: -400)], expectedRevision: session.document.revision)
        let good = try await session.sliceAndWait()
        #expect(session.resultIsCurrent && session.plateSummaries[session.document.plateID]?.errorCount == 0)
        let original = try verifiedGCode(good)
        let fingerprint = try #require(session.document.resultFingerprint)
        try FileManager.default.removeItem(at: good)
        try session.releaseSavedSession()

        let reopened = try await PrintProjectSession.open(id: id, directory: root)
        defer { try? reopened.releaseSavedSession() }
        #expect(reopened.result == nil && reopened.resultAssetDamaged && !reopened.resultIsCurrent)
        let review = await reopened.buildReview()
        #expect(review.rows.first?.resultState == .damaged)
        // Re-slicing repairs the damaged reference through the normal verified path.
        let replacement = try await reopened.sliceAndWait()
        #expect(reopened.resultIsCurrent)
        #expect(!reopened.resultAssetDamaged)
        #expect(reopened.result == replacement)
        let persisted = try await reopened.disk.load()
        #expect(try await reopened.disk.resultURL(persisted) == replacement)
        #expect(persisted.resultFingerprint == fingerprint)
        #expect(persisted.plates?.first?.resultAsset == replacement.lastPathComponent)
        let repaired = try verifiedGCode(replacement)
        #expect((replacement == good) == (repaired.data == original.data))
        #expect(repaired.commands == original.commands)
        #expect(repaired.metrics == original.metrics)
        let repairedReview = await reopened.buildReview()
        #expect(repairedReview.rows.first?.resultState == .current)
    }

    @Test func mixedToolsAndPlateOverridesValidateBeforeCommitAndClearCleanly() async throws {
        let (_, root, session) = try await makeProject("batch")
        defer { try? FileManager.default.removeItem(at: root) }
        var machine = session.machine
        machine.tools.append(.init(id: 1))
        try await session.applyConfiguration(PrintSettingsFile(preset: .genericMarlinPLA, layerHeight: 0.2,
            processSettings: session.processSettings, machine: machine), expectedRevision: session.document.revision)
        try await session.apply([.init(action: .addCube, sizeMM: 10), .init(action: .addCube, sizeMM: 10)], expectedRevision: session.document.revision)
        let second = try #require(session.objects.last)
        try await session.apply([.init(action: .assignTool, objectID: second.id, toolID: 1)], expectedRevision: session.document.revision)
        #expect(session.plateSummaries[session.document.plateID]?.errorCount == 1)
        let before = try await session.disk.load()
        await #expect(throws: PrintError.self) { _ = try await session.sliceAndWait() }
        #expect(try await session.disk.load().resultAsset == before.resultAsset)
        #expect(session.locatedFailures.first?.plateID == session.document.plateID)

        // Applying a template that omits tool 1 to this plate is rejected atomically.
        let singleTool = PrintPresetTemplate.builtIns(for: .genericMarlinPLA)[1]
        await #expect(throws: PrintError.self) {
            try await session.applyTemplate(singleTool, to: [session.document.plateID], expectedRevision: session.document.revision)
        }
        #expect(session.document.plates?.first?.settings == nil)

        // Cross-plate arrange separates the two tools automatically.
        await session.arrangeAcrossPlates(allowNewPlates: true)
        #expect(session.plates.count == 2 && session.diagnostic == nil)
        let toolsPerPlate = Set(session.plates.map { plate in Set((session.document.objects ?? []).filter { $0.plateID == plate.id }.map(\.toolID)).count })
        #expect(toolsPerPlate == [1])
        #expect(session.locatedFailures.isEmpty)
    }

    @Test func deliveryRecoveryRestoresInterruptedReceiptsWithoutAuthorizingStaleSends() throws {
        let project = UUID(), plate = UUID(), otherPlate = UUID(), printer = UUID()
        func receipt(_ plate: UUID, _ digest: String, _ phase: PrinterReceipt.Phase, _ age: TimeInterval) -> PrinterReceipt {
            PrinterReceipt(id: UUID(), printer: printer, project: project, plate: plate, revision: 3,
                           digest: digest, byteCount: 128, created: Date(timeIntervalSinceNow: -age), phase: phase)
        }
        let interrupted = receipt(plate, "aaa", .sending, 10)
        let confirmed = receipt(plate, "bbb", .received, 5)
        let older = receipt(plate, "ccc", .finished, 50)
        let other = receipt(otherPlate, "ddd", .sending, 1)
        let restored = PrintDeliveryRecovery.restoredJobs([confirmed, interrupted, older, other])
        #expect(restored.map(\.phase) == [.received, .uncertain, .finished, .uncertain])

        let current = PrintDeliveryRecovery.summarize(plateID: plate, plateResultAsset: "bbb.gcode", receipts: restored)
        #expect(current.latest?.id == confirmed.id && current.latestMatchesCurrentSlice && current.activeCount == 2 && current.totalCount == 3)
        let stale = PrintDeliveryRecovery.summarize(plateID: plate, plateResultAsset: "new.gcode", receipts: restored)
        #expect(!stale.latestMatchesCurrentSlice)
        let empty = PrintDeliveryRecovery.summarize(plateID: UUID(), plateResultAsset: nil, receipts: restored)
        #expect(empty.latest == nil && empty.totalCount == 0 && !empty.latestMatchesCurrentSlice)

        // Existing LAN destination restrictions remain intact.
        #expect(throws: PrinterIssue.address) {
            try PrinterDestination(id: printer, name: "Public", kind: .moonraker, address: "http://8.8.8.8", needsKey: false).baseURL()
        }
    }

    @Test func sharedPrinterSnapshotNeverCopiesAnotherFilesCompletionAcrossPlates() throws {
        let project = UUID(), printer = UUID(), plateA = UUID(), plateB = UUID(), plateC = UUID()
        func receipt(_ plate: UUID, _ digest: String, _ phase: PrinterReceipt.Phase, running: Bool = false) -> PrinterReceipt {
            PrinterReceipt(id: UUID(), printer: printer, project: project, plate: plate, revision: 1,
                           digest: digest, byteCount: 100, created: Date(), phase: phase, observedRunning: running)
        }
        let a = receipt(plateA, "aaa", .received)
        let b = receipt(plateB, "bbb", .received)
        let c = receipt(plateC, "ccc", .printing, running: true)
        let live = PrinterLiveStatus(filename: a.filename, state: "complete", fraction: 1.0)

        let updatedA = PrintDeliveryRecovery.reconcile(a, with: live, kind: .moonraker)
        #expect(updatedA.phase == .finished && updatedA.fraction == 1.0)

        // Another plate on the same printer must not adopt plate A's completion or progress.
        let updatedB = PrintDeliveryRecovery.reconcile(b, with: live, kind: .moonraker)
        #expect(updatedB.phase == .other && updatedB.fraction == nil && !updatedB.observedRunning)

        // A plate that was previously running but no longer owns the active job
        // becomes unknown rather than borrowing plate A's completion.
        let updatedC = PrintDeliveryRecovery.reconcile(c, with: live, kind: .octoPrint)
        #expect(updatedC.phase == .unknown && updatedC.fraction == nil)

        // Idle printer: unobserved receipt stays received without borrowing progress.
        let idle = PrinterLiveStatus(filename: nil, state: "operational", fraction: 0.8)
        let idleB = PrintDeliveryRecovery.reconcile(b, with: idle, kind: .moonraker)
        #expect(idleB.phase == .received && idleB.fraction == nil)

        // Exact filename match adopts live progress and running state.
        let printing = PrinterLiveStatus(filename: b.filename, state: "printing", fraction: 0.42)
        let printingB = PrintDeliveryRecovery.reconcile(b, with: printing, kind: .moonraker)
        #expect(printingB.phase == .printing && printingB.observedRunning && printingB.fraction == 0.42)
    }

    @Test func legacyManifestWithoutPlateMetricsOrOverridesDecodesAndMeasuresVerifiedSlices() async throws {
        let (id, root, session) = try await makeProject("legacy")
        defer { try? FileManager.default.removeItem(at: root) }
        try await session.apply([.init(action: .addCube, sizeMM: 6)], expectedRevision: session.document.revision)
        _ = try await session.sliceAndWait()
        try session.releaseSavedSession()

        // Strip every Studio19 key from print.json to reproduce a pre-Studio19 manifest.
        let manifest = root.appendingPathComponent("print.json")
        var json = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: manifest)) as? [String: Any])
        json.removeValue(forKey: "presetTemplates")
        if var plates = json["plates"] as? [[String: Any]] {
            for index in plates.indices {
                for key in ["resultFilamentMM", "resultMotionSeconds", "resultHasUnknownFeed", "resultEstimatedSeconds", "resultSlicedAt", "settings"] {
                    plates[index].removeValue(forKey: key)
                }
            }
            json["plates"] = plates
        }
        try JSONSerialization.data(withJSONObject: json).write(to: manifest)
        let disk = PrintProjectDisk(root: root)
        let decoded = try await disk.load()
        #expect(decoded.presetTemplates == nil && decoded.plates?.first?.settings == nil && decoded.plates?.first?.resultFilamentMM == nil)

        let reopened = try await PrintProjectSession.open(id: id, directory: root)
        defer { try? reopened.releaseSavedSession() }
        #expect(reopened.resultIsCurrent)
        let review = await reopened.buildReview()
        #expect(review.rows.first?.resultState == .current)
        #expect((review.rows.first?.metrics?.filamentMM ?? 0) > 0 && (review.rows.first?.metrics?.estimatedSeconds ?? 0) > 0)
    }
}
#endif
