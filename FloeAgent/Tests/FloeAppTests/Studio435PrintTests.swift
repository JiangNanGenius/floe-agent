// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import CryptoKit
import Foundation
import Testing
import FloePrintCore
@testable import FloeApp

@MainActor @Suite("Studio435 multi-plate slicing and reliable receipt", .serialized)
struct Studio435PrintTests {
    private func makeProject(_ label: String) async throws -> (UUID, URL, PrintProjectSession) {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("studio435-\(label)-\(UUID().uuidString)")
        try await PrintProjectDisk(root: root).create(PrintProjectDocument(projectID: id))
        let session = try await PrintProjectSession.open(id: id, directory: root)
        return (id, root, session)
    }

    private func digest(of url: URL) -> String { url.deletingPathExtension().lastPathComponent }

    private func receipt(for url: URL, project: UUID, plate: UUID, printer: UUID, revision: UInt64,
                         phase: PrinterReceipt.Phase, age: TimeInterval = 0,
                         remoteFilename: String? = nil, reusedFrom: UUID? = nil) throws -> PrinterReceipt {
        PrinterReceipt(id: UUID(), printer: printer, project: project, plate: plate, revision: revision,
                       digest: digest(of: url), byteCount: try Data(contentsOf: url).count,
                       created: Date(timeIntervalSinceNow: -age), phase: phase,
                       remoteFilename: remoteFilename, reusedFrom: reusedFrom)
    }

    @Test(.timeLimit(.minutes(2)))
    func perPlateReceiptFreshnessIgnoresSelectedPlateAndTracksSourceFreshness() async throws {
        let (id, root, session) = try await makeProject("freshness")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 10)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        let urlA = try await session.sliceAndWait(allPlates: true)
        try await session.apply([.init(action: .selectPlate, plateID: plateB)], expectedRevision: session.document.revision)
        let urlB = try #require(session.result)
        let printer = UUID()
        let jobA = try receipt(for: urlA, project: id, plate: plateA, printer: printer,
                               revision: session.document.revision, phase: .received)
        let jobB = try receipt(for: urlB, project: id, plate: plateB, printer: printer,
                               revision: session.document.revision, phase: .received)
        let store = PrintDeliveryStore.shared
        #expect(!store.summary(for: session.plates[0], in: session).latestMatchesCurrentSlice)
        try store.setHistoryForTesting([jobA, jobB], project: id)
        defer { try? store.setHistoryForTesting([], project: id) }
        // Plate B is selected, yet Plate A's receipt must still match Plate A's own slice.
        #expect(store.summary(for: session.plates[0], in: session).latestMatchesCurrentSlice)
        #expect(PrintDeliveryStore.isCurrent(jobA, in: session))
        #expect(PrintDeliveryStore.isCurrent(jobB, in: session))
        let review = await session.buildReview()
        #expect(review.rows.count == 2 && review.rows.allSatisfy { $0.resultState == .current && $0.delivery.latestMatchesCurrentSlice })

        // Editing Plate B makes only Plate B's receipt stale.
        let objectB = try #require(session.objects.first)
        try await session.apply([.init(action: .transform, objectID: objectB.id, x: 2)], expectedRevision: session.document.revision)
        #expect(PrintDeliveryStore.isCurrent(jobA, in: session))
        #expect(!PrintDeliveryStore.isCurrent(jobB, in: session))
        #expect(!store.summary(for: session.plates[1], in: session).latestMatchesCurrentSlice)
        let partial = await session.buildReview()
        #expect(partial.rows[0].delivery.latestMatchesCurrentSlice && !partial.rows[1].delivery.latestMatchesCurrentSlice)

        // An unsaved project draft also invalidates a plate that follows project settings.
        session.layerHeight = 0.28
        #expect(!PrintDeliveryStore.isCurrent(jobA, in: session))
        session.discardUnsavedSettings()
        #expect(PrintDeliveryStore.isCurrent(jobA, in: session))
        try session.releaseSavedSession()
    }

    @Test(.timeLimit(.minutes(2)))
    func identicalDigestAcrossPlatesAllowsExplicitChoiceAndReuseVerifiesRemoteBeforeRecording() async throws {
        let (id, root, session) = try await makeProject("identical")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "A", sizeMM: 8),
            .init(action: .addPlate, name: "B"),
            .init(action: .addCube, name: "B", sizeMM: 8)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        // Slice Plate A first (addPlate/addCube leave Plate B selected).
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        let urlA = try await session.sliceAndWait()
        let bytes = try Data(contentsOf: urlA)
        let metrics = try PrintSliceMetrics.measure(data: bytes, format: .gcode)

        // Give Plate B the exact same verified slice as Plate A for its identical mesh + settings.
        var jobB = try await session.disk.load()
        jobB.plateID = plateB
        let settingsB = session.effectiveSettings(for: try #require(session.plates.first(where: { $0.id == plateB })))
        jobB.preset = settingsB.preset; jobB.layerHeight = settingsB.layerHeight
        jobB.processSettings = settingsB.processSettings; jobB.machine = settingsB.machine
        let inputB = try await session.disk.slicingInput(jobB)
        let saved = try await session.disk.commit(jobB, expectedRevision: jobB.revision, asset: bytes,
            fileExtension: "gcode", plateResult: (plateB, inputB.fingerprint, metrics))
        try session.releaseSavedSession()
        let reopened = try await PrintProjectSession.open(id: id, directory: root)
        defer { try? reopened.releaseSavedSession() }
        #expect(reopened.plateSummaries[plateA]?.resultIsCurrent == true)
        #expect(reopened.plateSummaries[plateB]?.resultIsCurrent == true)
        #expect(reopened.plates[0].resultAsset == urlA.lastPathComponent && reopened.plates[1].resultAsset == urlA.lastPathComponent)

        let store = PrintDeliveryStore.shared
        let target = PrinterDestination(id: UUID(), name: "Studio435 fixture", kind: .moonraker,
                                        address: "http://127.0.0.1:1", needsKey: false)
        try store.add(target, key: "")
        defer {
            for job in store.history(id) { store.stop(job.id) }
        }
        let sourceA = try receipt(for: urlA, project: id, plate: plateA, printer: target.id,
                                  revision: saved.revision, phase: .received)
        try await reopened.apply([.init(action: .selectPlate, plateID: plateB)], expectedRevision: reopened.document.revision)
        let candidate = try receipt(for: urlA, project: id, plate: plateB, printer: target.id,
                                    revision: reopened.document.revision, phase: .sending)
        // Unreachable printer: reuse must fail closed without recording a delivered receipt.
        await #expect(throws: (any Error).self) {
            try await store.reuse(sourceA, for: candidate, session: reopened)
        }
        #expect(store.history(id, plate: plateB).isEmpty)

        // Start Plate A's transfer (loopback port 1 refuses asynchronously, leaving
        // a non-terminal .uncertain receipt with the shared digest).
        try await reopened.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: reopened.document.revision)
        let sendA = try receipt(for: urlA, project: id, plate: plateA, printer: target.id,
                                revision: reopened.document.revision, phase: .sending)
        try store.send(sendA, session: reopened)
        try await waitForTransferSettled(store, id: sendA.id)
        #expect(store.history(id, plate: plateA).first?.phase == .uncertain)

        // A same-digest non-terminal receipt on Plate A must NOT block Plate B.
        try await reopened.apply([.init(action: .selectPlate, plateID: plateB)], expectedRevision: reopened.document.revision)
        let uploadB = try receipt(for: urlA, project: id, plate: plateB, printer: target.id,
                                  revision: reopened.document.revision, phase: .sending)
        do {
            try store.send(uploadB, session: reopened)
        } catch PrinterIssue.conflict {
            Issue.record("A same-digest receipt on another plate incorrectly blocked this plate's upload")
        }
        try await waitForTransferSettled(store, id: uploadB.id)
        #expect(store.history(id, plate: plateB).count == 1)
        #expect(store.history(id, plate: plateB).first?.phase == .uncertain)

        // Re-sending the SAME plate and digest while non-terminal is still blocked.
        let duplicateB = try receipt(for: urlA, project: id, plate: plateB, printer: target.id,
                                     revision: reopened.document.revision, phase: .sending)
        #expect(throws: PrinterIssue.conflict) { try store.send(duplicateB, session: reopened) }

        for job in store.history(id) { store.stop(job.id) }
        try await waitForIdle(store, target: target.id)
        try store.remove(target)
        #expect(store.history(id).isEmpty)
    }

    @Test func reusedReceiptNeverInheritsPriorCompletionOrAnotherFilesProgressAndDecodesLegacyJSON() throws {
        let project = UUID(), printer = UUID(), plateA = UUID(), plateB = UUID()
        let sourceID = UUID(), reusedID = UUID()
        let source = PrinterReceipt(id: sourceID, printer: printer, project: project, plate: plateA, revision: 1,
                                    digest: String(repeating: "a", count: 64), byteCount: 120, created: Date(), phase: .finished)
        let reused = PrinterReceipt(id: reusedID, printer: printer, project: project, plate: plateB, revision: 2,
                                    digest: source.digest, byteCount: 120, created: Date(), phase: .received,
                                    remoteFilename: source.filename, reusedFrom: source.id)
        let independent = PrinterReceipt(id: UUID(), printer: printer, project: project, plate: plateB, revision: 2,
                                         digest: source.digest, byteCount: 120, created: Date(), phase: .received)

        // The printer still shows the previous completed run of the reused file.
        let staleComplete = PrinterLiveStatus(filename: source.filename, state: "complete", fraction: 1)
        let afterStaleComplete = PrintDeliveryRecovery.reconcile(reused, with: staleComplete, kind: .moonraker)
        #expect(afterStaleComplete.phase == .received && afterStaleComplete.fraction == nil && !afterStaleComplete.observedRunning)

        // An independent same-digest receipt for Plate B never adopts Plate A's live progress.
        let livePrinting = PrinterLiveStatus(filename: source.filename, state: "printing", fraction: 0.4)
        let independentState = PrintDeliveryRecovery.reconcile(independent, with: livePrinting, kind: .moonraker)
        #expect(independentState.phase == .other && independentState.fraction == nil)

        // Once the explicitly reused file is actually observed running, its own progress and completion apply.
        let running = PrintDeliveryRecovery.reconcile(reused, with: livePrinting, kind: .moonraker)
        #expect(running.phase == .printing && running.observedRunning && running.fraction == 0.4)
        let finished = PrintDeliveryRecovery.reconcile(running, with: staleComplete, kind: .moonraker)
        #expect(finished.phase == .finished && finished.fraction == 1)

        // Only confirmed uploads qualify as explicit reuse sources; stale/fresh source freshness is enforced.
        let uncertain = PrinterReceipt(id: UUID(), printer: printer, project: project, plate: plateA, revision: 1,
                                       digest: source.digest, byteCount: 120, created: Date(), phase: .uncertain)
        let candidates = PrintDeliveryRecovery.reusableSources(project: project, printer: printer, excludingPlate: plateB,
                                                               digest: source.digest, byteCount: 120,
                                                               receipts: [uncertain, source])
        #expect(candidates.map(\.id) == [source.id])
        let staleSummary = PrintDeliveryRecovery.summarize(plateID: plateA, plateResultAsset: source.digest + ".gcode",
                                                           plateResultIsCurrent: false, receipts: [source])
        #expect(!staleSummary.latestMatchesCurrentSlice && staleSummary.current == nil)

        // Legacy persisted receipts without reuse keys decode unchanged; hostile remote names are ignored.
        let legacyJSON = """
        {"id":"\(sourceID.uuidString)","printer":"\(printer.uuidString)","project":"\(project.uuidString)",
         "plate":"\(plateA.uuidString)","revision":1,"digest":"\(source.digest)","byteCount":120,
         "created":0,"phase":"received","observedRunning":false,
         "remoteFilename":"../../escape.gcode"}
        """
        let decoded = try JSONDecoder().decode(PrinterReceipt.self, from: Data(legacyJSON.utf8))
        #expect(decoded.remoteFilename == nil && decoded.reusedFrom == nil)
        #expect(decoded.filename == "Floe-" + sourceID.uuidString.lowercased() + ".gcode")
    }

    @Test(.timeLimit(.minutes(2)))
    func batchSlicingContinuesPastBadPlateAndOutdatedOnlySlicesRemainingPlate() async throws {
        let (_, root, session) = try await makeProject("batch")
        defer { try? FileManager.default.removeItem(at: root) }
        try await session.apply([
            .init(action: .addCube, name: "First", sizeMM: 6),
            .init(action: .addPlate, name: "Broken"),
            .init(action: .addCube, name: "Runaway", sizeMM: 6),
            .init(action: .addPlate, name: "Third"),
            .init(action: .addCube, name: "Third", sizeMM: 6)
        ], expectedRevision: session.document.revision)
        let plates = session.plates.map(\.id)
        let runaway = try #require(session.document.objects?.first(where: { $0.plateID == plates[1] }))
        try await session.apply([.init(action: .transform, objectID: runaway.id, x: 400)], expectedRevision: session.document.revision)
        try await session.apply([.init(action: .selectPlate, plateID: plates[0])], expectedRevision: session.document.revision)

        await #expect(throws: PrintError.outsideBed) { _ = try await session.sliceAndWait(allPlates: true) }
        #expect(session.finishedPlates == 2)
        #expect(session.plateSummaries[plates[0]]?.resultIsCurrent == true)
        #expect(session.plateSummaries[plates[1]]?.resultIsCurrent == false)
        #expect(session.plateSummaries[plates[2]]?.resultIsCurrent == true)
        #expect(!session.locatedFailures.isEmpty && session.locatedFailures.allSatisfy { $0.plateID == plates[1] })
        #expect(session.locatedFailures.flatMap(\.objectIDs) == [runaway.id])
        #expect(session.diagnostic?.contains("Broken") == true)
        let review = await session.buildReview()
        #expect(review.rows.map(\.resultState) == [.current, .unsliced, .current])

        // Fix the out-of-bed object and slice only the one outdated plate.
        try await session.apply([.init(action: .transform, objectID: runaway.id, x: -400)], expectedRevision: session.document.revision)
        #expect(session.outdatedPopulatedPlates.map(\.id) == [plates[1]])
        _ = try await session.sliceAndWait(allPlates: true, onlyOutdated: true)
        #expect(session.finishedPlates == 1 && session.locatedFailures.isEmpty && session.diagnostic == nil)
        #expect(session.completedSliceRevision == session.document.revision)
        #expect(session.outdatedPopulatedPlates.isEmpty)
    }

    @Test(.timeLimit(.minutes(1)))
    func crossPlateArrangeAndTemplatesHonourPerPlateMachineOverrides() async throws {
        let (_, root, session) = try await makeProject("machines")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        var projectMachine = session.machine
        projectMachine.tools.append(.init(id: 1))
        try await session.applyConfiguration(PrintSettingsFile(preset: .genericMarlinPLA, layerHeight: 0.2,
            processSettings: session.processSettings, machine: projectMachine), expectedRevision: session.document.revision)

        var small = projectMachine
        small.name = "Small 100"; small.bedWidth = 100; small.bedDepth = 100; small.buildHeight = 100; small.selectedTool = 1
        let plateA = session.document.plateID
        try await session.apply([
            .init(action: .addCube, name: "Base", sizeMM: 60),
            .init(action: .addPlate, name: "Small"),
            .init(action: .addCube, name: "FitsSmall", sizeMM: 80),
            .init(action: .addCube, name: "Overflow120", sizeMM: 120)
        ], expectedRevision: session.document.revision)
        let plateB = session.document.plateID
        let base = try #require(session.document.objects?.first(where: { $0.name == "Base" }))
        let fitsSmall = try #require(session.document.objects?.first(where: { $0.name == "FitsSmall" }))
        let overflow = try #require(session.document.objects?.first(where: { $0.name == "Overflow120" }))
        // Keep both plates single-tool (T1); Plate B's smaller bed still forces T1 overflow onto Plate A.
        try await session.apply([
            .init(action: .assignTool, objectID: base.id, toolID: 1),
            .init(action: .assignTool, objectID: fitsSmall.id, toolID: 1),
            .init(action: .assignTool, objectID: overflow.id, toolID: 1)
        ], expectedRevision: session.document.revision)
        var override = session.effectiveSettings(for: try #require(session.plates.first(where: { $0.id == plateB })))
        override.machine = small
        let smallTemplate = PrintPresetTemplate(name: "Small machine", settings: override)
        // Replacing Plate B's machine while Overflow120 is still on it is rejected.
        let beforeSmall = session.document.revision
        await #expect(throws: PrintError.self) {
            try await session.applyTemplate(smallTemplate, to: [plateB], expectedRevision: beforeSmall)
        }
        #expect(session.document.revision == beforeSmall)
        // Stage Overflow120 on Plate A while assigning Plate B's 100 mm override,
        // then return it so cross-plate packing must move it back to Plate A.
        try await session.apply([.init(action: .moveObject, objectID: overflow.id, plateID: plateA)],
                                expectedRevision: session.document.revision)
        try await session.applyTemplate(smallTemplate, to: [plateB], expectedRevision: session.document.revision)
        try await session.apply([.init(action: .moveObject, objectID: overflow.id, plateID: plateB)],
                                expectedRevision: session.document.revision)

        // Plate B's effective machine drives addCube's default tool; unknown tools are rejected.
        try await session.apply([.init(action: .selectPlate, plateID: plateB)], expectedRevision: session.document.revision)
        try await session.apply([.init(action: .addCube, name: "DefaultTool", sizeMM: 5)], expectedRevision: session.document.revision)
        let added = try #require(session.objects.first(where: { $0.name == "DefaultTool" }))
        #expect(added.toolID == 1)
        let beforeAssign = session.document.revision
        await #expect(throws: PrintError.self) {
            try await session.apply([.init(action: .assignTool, objectID: added.id, toolID: 9)], expectedRevision: beforeAssign)
        }
        #expect(session.document.revision == beforeAssign)

        // The 120 mm part cannot fit Plate B's 100 mm override bed, so it moves
        // to Plate A (220 mm) while the 80 mm part stays within Plate B.
        try await session.arrangeAcrossPlates(allowNewPlates: false)
        #expect(session.diagnostic == nil && session.plates.count == 2)
        let afterPack = try #require(session.document.objects)
        #expect(afterPack.first(where: { $0.id == overflow.id })?.plateID == plateA)
        #expect(afterPack.first(where: { $0.id == fitsSmall.id })?.plateID == plateB)
        let review = await session.buildReview()
        #expect(review.totals.errorCount == 0 && review.rows.allSatisfy { $0.validity.errors.isEmpty })

        // Applying a process-only template keeps Plate B's 100 mm bed; a 50 mm template machine is rejected.
        var fine = PrintPresetTemplate.builtIns(for: .genericMarlinPLA)[0].settings
        fine.machine = small
        try await session.applyTemplate(PrintPresetTemplate(name: "Fine keep bed", settings: fine),
                                        to: [plateB], keepPlateMachine: true, expectedRevision: session.document.revision)
        #expect(session.plates.first(where: { $0.id == plateB })?.settings?.machine.bedWidth == 100)
        #expect(session.plates.first(where: { $0.id == plateB })?.settings?.layerHeight == 0.12)

        var tiny = fine; tiny.machine.bedWidth = 50; tiny.machine.bedDepth = 50
        let before = session.document.revision
        await #expect(throws: PrintError.self) {
            try await session.applyTemplate(PrintPresetTemplate(name: "Tiny", settings: tiny),
                                            to: [plateB], keepPlateMachine: false, expectedRevision: before)
        }
        #expect(session.document.revision == before)
    }

    @Test func programEdgeClassificationAndCorrectablePreviewNeverTreatProgramsAsGeometry() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("studio435-programs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let gcode = Data("G21\nG90\nM83\nG1 Z0.2 F600\nG1 X10 E0.5 F1200\n".utf8)
        let cnc = Data("G21 G90\nG0 X0 Y0 Z2\nG1 X10 Y0 F120\nM30\n".utf8)

        // Misnamed .3mf plain G-code is classified by content and previewable as FDM.
        let misnamed = folder.appendingPathComponent("plain.3mf")
        try gcode.write(to: misnamed)
        let misnamedInfo = PrintProgramClassifier.inspect(data: gcode, fileExtension: "3mf")
        #expect(misnamedInfo.kind == .fdmGCode && misnamedInfo.detail != nil)
        guard case .printing = try CADProgramPreview.load(url: misnamed) else {
            Issue.record("Misnamed .3mf G-code did not preview as FDM"); return
        }
        #expect(throws: PrintError.unsupportedFormat) { _ = try PrintProjectSession.readImportedModel(gcode, fileExtension: "3mf") }
        #expect(throws: PrintError.unsupportedFormat) { _ = try PrintProjectSession.readImportedModel(gcode, fileExtension: "stl") }
        #expect(throws: PrintError.unsupportedFormat) { _ = try PrintProjectSession.readImportedModel(cnc, fileExtension: "obj") }

        // Binary STL with a G-code-looking header is still geometry, never a plain program.
        var stl = Data(repeating: 0, count: 84)
        stl.replaceSubrange(0..<4, with: Data("G1 X".utf8))
        var one = UInt32(1).littleEndian
        withUnsafeBytes(of: &one) { stl.replaceSubrange(80..<84, with: $0) }
        // One 50-byte binary STL facet: 12-byte normal, 36-byte vertices, 2-byte attribute count.
        stl.append(Data(repeating: 0, count: 12))
        let triangle: [Float] = [0,0,0, 10,0,0, 0,10,0]
        for value in triangle {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { stl.append(contentsOf: $0) }
        }
        stl.append(Data(repeating: 0, count: 2))
        #expect(stl.count == 134)
        #expect(!PrintProgramClassifier.containsPlainProgram(stl))
        #expect(try PrintProjectSession.readImportedModel(stl, fileExtension: "stl").triangleCount == 1)

        // Geometry-only 3MF previews as a model; embedded or non-standard G-code blocks geometry import.
        let modelXML = Data("""
        <?xml version="1.0"?><model xmlns="http://schemas.microsoft.com/3dmanufacturing/core/2015/02" unit="millimeter">
        <resources><object id="1" type="model"><mesh><vertices>
        <vertex x="0" y="0" z="0"/><vertex x="10" y="0" z="0"/><vertex x="0" y="10" z="0"/>
        </vertices><triangles><triangle v1="0" v2="1" v3="2"/></triangles></mesh></object></resources>
        <build><item objectid="1"/></build></model>
        """.utf8)
        let modelOnly = folder.appendingPathComponent("model.3mf")
        try makeZIP([(name: "3D/3dmodel.model", data: modelXML)]).write(to: modelOnly)
        #expect(PrintProgramClassifier.inspect(data: try Data(contentsOf: modelOnly), fileExtension: "3mf").kind == .model3MF)
        guard case .model = try CADProgramPreview.load(url: modelOnly) else {
            Issue.record("Geometry-only 3MF did not classify as model"); return
        }
        #expect(try PrintProjectSession.readImportedModel(Data(contentsOf: modelOnly), fileExtension: "3mf").triangleCount == 1)

        let sliced = folder.appendingPathComponent("sliced.3mf")
        try makeZIP([(name: "3D/3dmodel.model", data: modelXML), (name: "Metadata/plate_1.gcode", data: gcode)]).write(to: sliced)
        #expect(PrintProgramClassifier.inspect(data: try Data(contentsOf: sliced), fileExtension: "3mf").kind == .sliced3MF)
        guard case .printing = try CADProgramPreview.load(url: sliced) else {
            Issue.record("Sliced 3MF did not classify as printing"); return
        }
        #expect(throws: PrintError.unsupportedFormat) { _ = try PrintProjectSession.readImportedModel(Data(contentsOf: sliced), fileExtension: "3mf") }

        let oddEntry = folder.appendingPathComponent("odd.3mf")
        try makeZIP([(name: "3D/3dmodel.model", data: modelXML), (name: "Metadata/plate1.gcode", data: gcode)]).write(to: oddEntry)
        let oddInfo = PrintProgramClassifier.inspect(data: try Data(contentsOf: oddEntry), fileExtension: "3mf")
        #expect(oddInfo.kind == .unknown && oddInfo.detail != nil)
        guard case .unresolved = try CADProgramPreview.load(url: oddEntry) else {
            Issue.record("Non-standard G-code 3MF should require explicit preview correction"); return
        }
        #expect(throws: PrintError.unsupportedFormat) { _ = try PrintProjectSession.readImportedModel(Data(contentsOf: oddEntry), fileExtension: "3mf") }
        // Explicit user correction to 3MF geometry is honoured without re-slicing any program.
        guard case .model = try CADProgramPreview.load(url: oddEntry, as: .model3MF) else {
            Issue.record("Explicit geometry preview correction was not honoured"); return
        }
        #expect(throws: PrintError.self) { _ = try CADProgramPreview.load(url: modelOnly, as: .fdmGCode) }

        // Empty container is unresolved rather than mislabeled geometry.
        let empty = folder.appendingPathComponent("empty.3mf")
        try makeZIP([(name: "[Content_Types].xml", data: Data("<Types/>".utf8))]).write(to: empty)
        guard case .unresolved = try CADProgramPreview.load(url: empty) else {
            Issue.record("Empty 3MF container must not be labeled printable geometry"); return
        }
    }

    @Test(.timeLimit(.minutes(2)))
    func unsavedDraftInvalidatesOnlyInheritedPlatesInDeliveryAndReview() async throws {
        let (id, root, session) = try await makeProject("draft-override")
        defer { try? FileManager.default.removeItem(at: root) }
        defer { try? session.releaseSavedSession() }
        try await session.apply([
            .init(action: .addCube, name: "Inherited", sizeMM: 8),
            .init(action: .addPlate, name: "Custom"),
            .init(action: .addCube, name: "Custom", sizeMM: 8)
        ], expectedRevision: session.document.revision)
        let plateA = session.plates[0].id, plateB = session.plates[1].id
        // Plate B keeps its own 0.20 mm override; Plate A follows project settings.
        let overrideTemplate = PrintPresetTemplate(
            name: "Plate B standard",
            settings: PrintPresetTemplate.builtIns(for: .genericMarlinPLA)[1].settings)
        try await session.applyTemplate(overrideTemplate, to: [plateB], expectedRevision: session.document.revision)
        try await session.apply([.init(action: .selectPlate, plateID: plateA)], expectedRevision: session.document.revision)
        let urlA = try await session.sliceAndWait(allPlates: true)
        try await session.apply([.init(action: .selectPlate, plateID: plateB)], expectedRevision: session.document.revision)
        let urlB = try #require(session.result)

        let printer = UUID()
        let store = PrintDeliveryStore.shared
        let jobA = try receipt(for: urlA, project: id, plate: plateA, printer: printer,
                               revision: session.document.revision, phase: .received)
        let jobB = try receipt(for: urlB, project: id, plate: plateB, printer: printer,
                               revision: session.document.revision, phase: .received)
        try store.setHistoryForTesting([jobA, jobB], project: id)
        defer { try? store.setHistoryForTesting([], project: id) }
        #expect(PrintDeliveryStore.isCurrent(jobA, in: session))
        #expect(PrintDeliveryStore.isCurrent(jobB, in: session))

        // Editing the project draft without saving immediately stales inherited Plate A only.
        session.layerHeight = 0.28
        #expect(session.hasUnsavedSettings)
        #expect(!PrintDeliveryStore.isCurrent(jobA, in: session))
        #expect(PrintDeliveryStore.isCurrent(jobB, in: session))
        #expect(!store.summary(for: session.plates[0], in: session).latestMatchesCurrentSlice)
        #expect(store.summary(for: session.plates[1], in: session).latestMatchesCurrentSlice)
        let draftReview = await session.buildReview()
        #expect(draftReview.rows.map(\.resultState) == [.stale, .current])
        #expect(!draftReview.rows[0].delivery.latestMatchesCurrentSlice && draftReview.rows[1].delivery.latestMatchesCurrentSlice)
        #expect(draftReview.rows[0].resultURL != nil)

        // Saving the draft clears the inherited plate's slice reference but preserves the override plate.
        try await session.saveSettingsForClose()
        #expect(!session.hasUnsavedSettings && session.document.layerHeight == 0.28)
        #expect(session.plates[0].resultAsset == nil)
        #expect(session.plates[1].resultAsset == urlB.lastPathComponent)
        #expect(!PrintDeliveryStore.isCurrent(jobA, in: session))
        #expect(PrintDeliveryStore.isCurrent(jobB, in: session))
        let savedReview = await session.buildReview()
        #expect(savedReview.rows.map(\.resultState) == [.unsliced, .current])
        #expect(!savedReview.rows[0].delivery.latestMatchesCurrentSlice && savedReview.rows[1].delivery.latestMatchesCurrentSlice)
    }

    @Test func binarySTLExactLengthAndProgramHeaderStayGeometryOnly() throws {
        var stl = Data(repeating: 0, count: 84)
        let header = Data("G1 X10 E0.5 F1200".utf8)
        stl.replaceSubrange(0..<header.count, with: header)
        var count = UInt32(1).littleEndian
        withUnsafeBytes(of: &count) { stl.replaceSubrange(80..<84, with: $0) }
        stl.append(Data(repeating: 0, count: 12))
        for value in [Float](arrayLiteral: 0, 0, 0, 10, 0, 0, 0, 10, 0) {
            var bits = value.bitPattern.littleEndian
            withUnsafeBytes(of: &bits) { stl.append(contentsOf: $0) }
        }
        stl.append(Data(repeating: 0, count: 2))
        #expect(stl.count == 134)
        #expect(!PrintProgramClassifier.containsPlainProgram(stl))
        #expect(try PrintMesh(binarySTL: stl).triangleCount == 1)
        #expect(try PrintProjectSession.readImportedModel(stl, fileExtension: "stl").triangleCount == 1)

        // A length-mismatched binary STL fails closed instead of importing as geometry.
        var extended = stl
        extended.append(0)
        let truncated = stl.dropLast(3)
        #expect(throws: PrintError.self) { _ = try PrintMesh(binarySTL: extended) }
        #expect(throws: PrintError.self) { _ = try PrintMesh(binarySTL: truncated) }
        #expect(throws: (any Error).self) { _ = try PrintProjectSession.readImportedModel(extended, fileExtension: "stl") }
        #expect(throws: (any Error).self) { _ = try PrintProjectSession.readImportedModel(truncated, fileExtension: "stl") }

        // The same motion words in plain text are a program, never geometry.
        let plain = Data("G1 X10 E0.5 F1200\nG1 X20 E1.0 F1200\n".utf8)
        #expect(PrintProgramClassifier.containsPlainProgram(plain))
        #expect(throws: PrintError.unsupportedFormat) { _ = try PrintProjectSession.readImportedModel(plain, fileExtension: "stl") }
    }

    private func waitForTransferSettled(_ store: PrintDeliveryStore, id: UUID) async throws {
        for _ in 0..<100 {
            if store.progress[id] == nil { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitForIdle(_ store: PrintDeliveryStore, target: UUID) async throws {
        for _ in 0..<100 {
            if !store.inUse(target) { return }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func makeZIP(_ entries: [(name: String, data: Data)]) -> Data {
        var out = Data(), central = Data()
        for entry in entries {
            let name = Data(entry.name.utf8), crc = crc32(entry.data), size = UInt32(entry.data.count)
            let offset = UInt32(out.count)
            out.append(contentsOf: [0x50, 0x4B, 0x03, 0x04, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            appendLE(&out, crc); appendLE(&out, size); appendLE(&out, size)
            appendLE(&out, UInt16(name.count)); appendLE(&out, UInt16(0))
            out.append(name); out.append(entry.data)

            central.append(contentsOf: [0x50, 0x4B, 0x01, 0x02, 20, 0, 20, 0, 0, 0, 0, 0, 0, 0, 0, 0])
            appendLE(&central, crc); appendLE(&central, size); appendLE(&central, size)
            appendLE(&central, UInt16(name.count)); appendLE(&central, UInt16(0)); appendLE(&central, UInt16(0))
            appendLE(&central, UInt16(0)); appendLE(&central, UInt16(0)); appendLE(&central, UInt32(0))
            appendLE(&central, offset); central.append(name)
        }
        let cdOffset = UInt32(out.count), cdSize = UInt32(central.count), count = UInt16(entries.count)
        out.append(central)
        out.append(contentsOf: [0x50, 0x4B, 0x05, 0x06, 0, 0, 0, 0])
        appendLE(&out, count); appendLE(&out, count); appendLE(&out, cdSize); appendLE(&out, cdOffset)
        appendLE(&out, UInt16(0))
        return out
    }

    private func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
    }

    private func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            crc ^= UInt32(byte)
            for _ in 0..<8 { crc = (crc & 1) != 0 ? (crc >> 1) ^ 0xEDB8_8320 : (crc >> 1) }
        }
        return crc ^ 0xFFFF_FFFF
    }
}
#endif
