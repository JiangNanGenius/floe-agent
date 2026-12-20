// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import simd
import Testing
import FloeCore
import FloeManufacturingCore
import FloeNCProgram
@testable import FloeCAD
@testable import FloeManufacturingUI
@testable import FloeApp

@MainActor @Suite("Studio 435 CAD and CAM review & delivery", .serialized)
struct Studio435CADTests {
    private struct Fixture {
        let service: PersonalContentService
        let root: URL
    }

    private func withProject(kind: PersonalContentKind, title: String,
                             _ body: @MainActor (Fixture, PersonalContentRecord, URL, FloeCADDocument) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("studio435-cad-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let fixture = Fixture(service: PersonalContentService(root: root), root: root)
        let record = try await fixture.service.create(kind: kind, title: title)
        let directory = try await fixture.service.library().resolve(record.id).url
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        do {
            try await body(fixture, record, directory, document)
        } catch {
            await cleanup(fixture, record: record)
            throw error
        }
        await cleanup(fixture, record: record)
    }

    private func cleanup(_ fixture: Fixture, record: PersonalContentRecord) async {
        if let resolved = try? await fixture.service.library().resolve(record.id) {
            let document = try? await PersonalCADSessions.open(id: record.id, directory: resolved.url)
            document?.close()
            try? PersonalCADSessions.prepareForLibraryMove(id: record.id, directory: resolved.url)
        }
        try? FileManager.default.removeItem(at: fixture.root)
    }

    private func execute(_ document: FloeCADDocument, _ op: String, _ args: [String: Any]) async throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: ["op": op, "args": args])
        let outcome = await document.executeJSONAsync(data)
        guard outcome.isOK else { throw FloeError.validationFailed(outcome.message ?? "CAD command failed: \(op)") }
        return (try? JSONSerialization.jsonObject(with: outcome.payload) as? [String: Any]) ?? [:]
    }

    private func save(_ document: FloeCADDocument) async throws {
        let result = await document.save()
        #expect(result.succeeded)
        if !result.succeeded { throw FloeError.validationFailed(result.error ?? "CAD save failed") }
    }

    private func staging(_ fixture: Fixture, _ name: String = "stage") throws -> URL {
        let url = fixture.root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeExtrudedBlock(_ document: FloeCADDocument) async throws {
        let sketchID = try #require(try await execute(document, "sketch.create", [
            "name": "Base", "origin": [0, 0, 0], "xAxis": [1, 0, 0], "yAxis": [0, 1, 0],
        ])["sketchID"] as? String)
        _ = try await execute(document, "sketch.addEntities", [
            "sketchID": sketchID, "entities": [["kind": "rect", "min": [-10, -8], "max": [10, 8]]],
        ])
        _ = try await execute(document, "feature.extrude", ["sketchID": sketchID, "seedPoint": [0, 0], "distance": 8])
        try await save(document)
    }

    @Test func emptyUnsavedAndDegenerateCADAreBlockedBeforeExport() async throws {
        try await withProject(kind: .cad2D, title: "Plate") { fixture, record, directory, document in
            let empty = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cad")
            #expect(empty.contains { $0.code == "sketch.missing" && $0.severity == .blocker })
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad",
                                                       destination: staging(fixture, "empty"))
            }
            let emptyDraft = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad",
                                                                 destination: staging(fixture, "empty-draft"), draft: true)
            #expect(emptyDraft.isEmpty)

            // The command API rejects zero-length lines. Open a legacy
            // sketch containing one directly, as an imported file can.
            let sketch = Sketch(name: "Outline", plane: .worldXY, entities: [
                .line(id: UUID(), a: .zero, b: SIMD2(30, 0)),
                .line(id: UUID(), a: SIMD2(5, 5), b: SIMD2(5, 5))
            ])
            document.session.perform(AddSketchCommand(sketch: sketch))
            // Unsaved edits are never exported formally or silently saved.
            let unsaved = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cad")
            #expect(unsaved.contains { $0.code == "unsavedChanges" && $0.severity == .blocker })
            #expect(document.hasUnsavedChanges)
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad",
                                                       destination: staging(fixture, "unsaved"))
            }
            #expect(document.hasUnsavedChanges)

            // A draft still produces a readable, clearly prefixed standalone DXF
            // without saving or mutating the source editor.
            let draftFiles = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad",
                                                                 destination: staging(fixture, "unsaved-draft"), draft: true)
            #expect(draftFiles.map(\.lastPathComponent) == ["Draft-Sketch-1.dxf"])
            let draftDXF = try Data(contentsOf: try #require(draftFiles.first))
            #expect(DXFKit.importDXF(draftDXF).count == 1, "Readable line survives alongside the degenerate entity")
            #expect(try StudioDXFReadback.verify(draftDXF, strict: false).segmentCount == 1)
            #expect(document.hasUnsavedChanges)

            try await save(document)
            let degenerate = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cad")
            #expect(degenerate.contains { $0.code == "sketch.degenerate" && $0.severity == .blocker })
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad",
                                                       destination: staging(fixture, "degenerate"))
            }
        }
    }

    @Test func conflictingDrivingDimensionsReportTheBlamedDimension() async throws {
        try await withProject(kind: .cad2D, title: "Conflicting") { fixture, record, directory, document in
            let circleID = UUID()
            let firstID = UUID(), secondID = UUID()
            var sketch = Sketch(name: "Hole", plane: .worldXY, entities: [
                .circle(id: circleID, center: SIMD2(0, 0), radius: 5),
            ])
            sketch.dimensions = [
                SketchDimension(id: firstID, kind: .radius, refs: [ConstraintRef(entityID: circleID, role: .whole)], value: 5),
                SketchDimension(id: secondID, kind: .radius, refs: [ConstraintRef(entityID: circleID, role: .whole)], value: 9),
            ]
            document.session.perform(AddSketchCommand(sketch: sketch))
            try await save(document)

            let findings = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cad")
            let conflict = try #require(findings.first { $0.code == "sketch.conflicting" })
            #expect(conflict.severity == .blocker)
            #expect(conflict.objectID == firstID || conflict.objectID == secondID)
            #expect(!conflict.zh.isEmpty && !conflict.en.isEmpty)
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad",
                                                       destination: staging(fixture))
            }
            let draft = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad",
                                                            destination: staging(fixture, "conflict-draft"), draft: true)
            #expect(draft.map(\.lastPathComponent) == ["Draft-Sketch-1.dxf"])
        }
    }

    @Test func twoDSketchDXFExportReadsBackEntitiesAndBoundsAndRefusesOverwrite() async throws {
        try await withProject(kind: .cad2D, title: "Gasket") { fixture, record, directory, document in
            let sketchID = try #require(try await execute(document, "sketch.create", ["name": "Profile"])["sketchID"] as? String)
            _ = try await execute(document, "sketch.addEntities", [
                "sketchID": sketchID,
                "entities": [
                    ["kind": "line", "a": [-20, -10], "b": [20, -10]],
                    ["kind": "circle", "center": [0, 0], "radius": 4],
                    ["kind": "rect", "min": [-12, -6], "max": [12, 6]],
                    ["kind": "arc", "center": [10, 5], "radius": 3, "startAngle": 0, "endAngle": Double.pi / 2],
                ],
            ])
            try await save(document)

            let findings = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cad")
            #expect(!findings.contains { $0.severity == .blocker }, "Unexpected blockers: \(findings)")
            let token1 = try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: "cad")
            let token2 = try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: "cad")
            #expect(token1 == token2 && token1.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil)

            let output = try staging(fixture, "dxf-out")
            let files = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad", destination: output)
            #expect(files.map(\.lastPathComponent) == ["Sketch-1.dxf"])
            let bytes = try Data(contentsOf: try #require(files.first))
            // Actual DXF read-back: LINE + CIRCLE + POLYLINE(rect) + ARC, with exact extents.
            let parsed = DXFKit.importDXF(bytes)
            #expect(parsed.count == 7, "1 line + 1 circle + 4 rect segments + 1 arc")
            let report = try StudioDXFReadback.verify(bytes)
            #expect(report.lineCount == 1 && report.circleCount == 1 && report.arcCount == 1 && report.polylineCount == 1)
            #expect(abs(report.bounds.minX - (-20)) < 1e-6 && abs(report.bounds.maxX - 20) < 1e-6)
            #expect(abs(report.bounds.minY - (-10)) < 1e-6 && abs(report.bounds.maxY - 8) < 1e-6)

            // A non-empty staging directory or malformed DXF read-back is refused.
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad", destination: output)
            }
            #expect(throws: (any Error).self) { _ = try StudioDXFReadback.verify(Data("0\nSECTION\n2\nENTITIES\n0\nEOF\n".utf8)) }
            #expect(throws: (any Error).self) {
                _ = try StudioDXFReadback.verify(Data("0\nSECTION\n2\nENTITIES\n0\nLINE\n10\nnan\n20\n0\n11\n1\n21\n0\n0\nENDSEC\n0\nEOF\n".utf8))
            }

            // Editing geometry changes the fingerprint.
            _ = try await execute(document, "sketch.addEntities", [
                "sketchID": sketchID, "entities": [["kind": "circle", "center": [40, 0], "radius": 2]],
            ])
            try await save(document)
            let token3 = try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: "cad")
            #expect(token3 != token1)
        }
    }

    @Test func rotatedCurvesKeepTheirExportedExtents() async throws {
        try await withProject(kind: .cad2D, title: "Profile") { fixture, record, directory, document in
            let sketchID = try #require(document.session.document.sketches.first?.id.raw.uuidString)
            _ = try await execute(document, "sketch.addEntities", [
                "sketchID": sketchID,
                "entities": [
                    ["kind": "ellipse", "center": [-12, 0], "radiusX": 8, "radiusY": 3, "rotation": 0.37],
                    ["kind": "polygon", "center": [12, 0], "sides": 5, "radius": 5, "rotation": 0.42]
                ]
            ])
            try await save(document)
            let output = try staging(fixture, "profile")
            let files = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad", destination: output)
            let report = try StudioDXFReadback.verify(Data(contentsOf: try #require(files.first)))
            #expect(report.polylineCount == 2 && report.segmentCount == 69)
            #expect(report.bounds.minX > -20 && report.bounds.minX < -19)
            #expect(report.bounds.maxX < 17 && report.bounds.maxX > 16)
        }
    }

    @Test func threeDSolidSTLExportReadsBackExactTriangleCount() async throws {
        try await withProject(kind: .cad3D, title: "Block") { fixture, record, directory, document in
            let empty = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cad")
            #expect(empty.contains { $0.code == "geometry.noSolids" && $0.severity == .blocker })

            try await makeExtrudedBlock(document)
            let findings = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cad")
            #expect(!findings.contains { $0.severity == .blocker }, "Unexpected blockers: \(findings)")
            let output = try staging(fixture, "stl-out")
            let files = try await StudioCADDelivery.export(record: record, directory: directory, area: "cad", destination: output)
            #expect(files.map(\.lastPathComponent) == ["Model.stl"])
            let mesh = try ManufacturingMeshImport.read(try Data(contentsOf: try #require(files.first)), extension: "stl")
            #expect(mesh.mesh.triangles.count == 12, "A closed box has 12 triangles")
            let xs = mesh.mesh.vertices.map { $0[0] }, ys = mesh.mesh.vertices.map { $0[1] }, zs = mesh.mesh.vertices.map { $0[2] }
            #expect(abs((xs.min() ?? 0) - (-10)) < 1e-4 && abs((xs.max() ?? 0) - 10) < 1e-4)
            #expect(abs((ys.min() ?? 0) - (-8)) < 1e-4 && abs((ys.max() ?? 0) - 8) < 1e-4)
            #expect(abs((zs.min() ?? -1) - 0) < 1e-4 && abs((zs.max() ?? -1) - 8) < 1e-4)
        }
    }

    @Test func camMissingReorderedEditedAndCADChangedStayFencedToOneRevision() async throws {
        try await withProject(kind: .cad3D, title: "Machined block") { fixture, record, directory, document in
            try await makeExtrudedBlock(document)
            let missing = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cam")
            #expect(missing.contains { $0.code == "cam.missing" && $0.severity == .blocker })

            let manufacturing = directory.appendingPathComponent("Manufacturing", isDirectory: true)
            let model = try await ManufacturingSessions.openCAD(document: document, directory: manufacturing, ownerID: record.id)
            var study = model.study
            study.stock.shape = "box"
            study.stock.minMM = [-10, -8, 0]; study.stock.maxMM = [10, 8, 8]
            study.stock.zMinMM = 0; study.stock.zMaxMM = 8; study.stock.resolutionMM = 1
            let mill = ManufacturingCAM.Tool.researchExample(id: "mill-4")
            var face = ManufacturingCAM.Operation(id: "face-1", name: "面铣", strategy: "face", toolID: mill.id)
            face.frame = .init(originMM: [0, 0, 8])
            face.minUVMM = [-10, -8]; face.maxUVMM = [10, 8]
            face.depthMM = 1; face.stepDownMM = 0.5; face.stepOverMM = 2; face.clearanceMM = 3
            study.cam?.tools = [mill]; study.cam?.operations = [face]
            try model.replaceStudy(study, expectedFingerprint: model.study.fingerprint())

            let uncalculated = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cam")
            #expect(uncalculated.contains { $0.code == "cam.notCalculated" && $0.repair == "calculate" })
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam",
                                                       destination: staging(fixture, "cam-none"))
            }
            // Before any calculation, a draft still delivers the readable review report only.
            let draftNone = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam",
                                                                destination: staging(fixture, "cam-none-draft"), draft: true)
            #expect(draftNone.map(\.lastPathComponent) == ["Draft-CAM-Review.json", "Draft-CAM-Review.md"])

            let firstArtifact = try await model.calculateAndWait()
            let tokenV1 = try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: "cam")
            let outV1 = try staging(fixture, "cam-v1")
            let filesV1 = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam", destination: outV1)
            #expect(filesV1.map(\.lastPathComponent) == ["CAM-Review.json", "CAM-Review.md", "Toolpath.json", "Toolpath.nc"])
            let reviewV1 = try JSONDecoder().decode(CAMReviewReport.self, from: Data(contentsOf: outV1.appendingPathComponent("CAM-Review.json")))
            #expect(reviewV1.studyFingerprint == firstArtifact.inputSHA256 && reviewV1.result?.isCurrent == true)
            let ncText = try String(contentsOf: outV1.appendingPathComponent("Toolpath.nc"), encoding: .utf8)
            #expect(try NCVerification.roundTrip(NCCodec.decode(ncText)).passed)

            // Inserting a drill operation before face-1 invalidates old toolpaths immediately.
            let drillTool = ManufacturingCAM.Tool.researchExample(id: "drill-2", kind: "drill")
            var edited = model.study
            var drill = ManufacturingCAM.Operation(id: "drill-1", name: "钻孔", strategy: "drill", toolID: drillTool.id)
            drill.frame = .init(originMM: [0, 0, 8]); drill.holesUVMM = [[0, 0]]
            drill.depthMM = 2; drill.breakThroughMM = 0.5; drill.clearanceMM = 3
            edited.cam?.tools.append(drillTool)
            edited.cam?.operations.insert(drill, at: 0)
            let v2Fingerprint = try edited.fingerprint()
            #expect(v2Fingerprint != firstArtifact.inputSHA256)
            try model.replaceStudy(edited, expectedFingerprint: model.study.fingerprint())
            #expect(model.artifact == nil)
            let tokenV2Draft = try await StudioCADDelivery.fingerprint(record: record, directory: directory, area: "cam")
            #expect(tokenV2Draft != tokenV1)
            let stale = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cam")
            #expect(stale.contains { ($0.code == "cam.staleArtifact" || $0.code == "cam.notCalculated") && $0.severity == .blocker })
            #expect(stale.filter { $0.severity == .blocker }.allSatisfy { $0.repair == "calculate" })
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam",
                                                       destination: staging(fixture, "cam-stale"))
            }
            // Draft after reorder reports the stale state without exporting the old toolpath.
            let staleDraftDir = try staging(fixture, "cam-stale-draft")
            let staleDraft = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam",
                                                                 destination: staleDraftDir, draft: true)
            #expect(staleDraft.map(\.lastPathComponent) == ["Draft-CAM-Review.json", "Draft-CAM-Review.md"])
            let staleReport = try JSONDecoder().decode(CAMReviewReport.self, from: Data(contentsOf: staleDraftDir.appendingPathComponent("Draft-CAM-Review.json")))
            #expect(staleReport.studyFingerprint == v2Fingerprint && staleReport.validity.findings.contains { $0.code == "staleArtifact" })

            let secondArtifact = try await model.calculateAndWait()
            #expect(secondArtifact.result.camReport?.map(\.operationID) == ["drill-1", "face-1"])
            let outV2 = try staging(fixture, "cam-v2")
            _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam", destination: outV2)
            let reviewV2 = try JSONDecoder().decode(CAMReviewReport.self, from: Data(contentsOf: outV2.appendingPathComponent("CAM-Review.json")))
            #expect(reviewV2.studyFingerprint == secondArtifact.inputSHA256 && reviewV2.studyFingerprint != reviewV1.studyFingerprint)
            #expect(reviewV2.diff.orderChanged)
            let cold = ManufacturingModel(directory: model.directory)
            #expect(try cold.camReviewReport(baseline: cold.deliveryBaseline).diff.orderChanged)
            struct TimedPaths: Decodable { let paths: [ManufacturingResult.Path] }
            let toolpathV2 = try JSONDecoder().decode(TimedPaths.self, from: Data(contentsOf: outV2.appendingPathComponent("Toolpath.json")))
            let exportedOrder = toolpathV2.paths.filter { $0.kind.hasPrefix("cam-") }.compactMap(\.operationID)
            var seen = Set<String>()
            let uniqueOrder = exportedOrder.filter { seen.insert($0).inserted }
            #expect(uniqueOrder == ["drill-1", "face-1"])

            // A static parameter failure (depth beyond flute) blocks auto-recalculation.
            var invalid = model.study
            invalid.cam?.operations[1].depthMM = 50
            try model.replaceStudy(invalid, expectedFingerprint: model.study.fingerprint())
            let invalidFindings = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cam")
            #expect(invalidFindings.contains { $0.code == "cam.depthExceedsFlute" && $0.severity == .blocker && $0.repair == nil })
            #expect(!invalidFindings.filter { $0.severity == .blocker }.allSatisfy { $0.repair == "calculate" })
            try model.replaceStudy(edited, expectedFingerprint: model.study.fingerprint())
            _ = try await model.calculateAndWait()

            // Changing CAD geometry without confirming the update in Machining blocks
            // CAM export; StudioCADDelivery never synchronizes geometry implicitly.
            let bossID = try #require(try await execute(document, "sketch.create", [
                "name": "Boss", "origin": [0, 0, 0], "xAxis": [1, 0, 0], "yAxis": [0, 1, 0],
            ])["sketchID"] as? String)
            _ = try await execute(document, "sketch.addEntities", [
                "sketchID": bossID, "entities": [["kind": "circle", "center": [0, 0], "radius": 3]],
            ])
            _ = try await execute(document, "feature.extrude", ["sketchID": bossID, "seedPoint": [0, 0], "distance": 12])
            try await save(document)

            let changed = try await StudioCADDelivery.inspect(record: record, directory: directory, area: "cam")
            #expect(changed.contains { $0.code == "cam.sourceChanged" && $0.severity == .blocker && $0.repair == nil })
            #expect(model.requiresSourceUpdate)
            await #expect(throws: (any Error).self) {
                _ = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam",
                                                       destination: staging(fixture, "cam-cad-changed"))
            }
            let sourceDraftDir = try staging(fixture, "cam-source-draft")
            let sourceDraft = try await StudioCADDelivery.export(record: record, directory: directory, area: "cam",
                                                                  destination: sourceDraftDir, draft: true)
            #expect(sourceDraft.map(\.lastPathComponent) == ["Draft-CAM-Review.json", "Draft-CAM-Review.md"])
            let sourceReport = try JSONDecoder().decode(CAMReviewReport.self, from: Data(contentsOf: sourceDraftDir.appendingPathComponent("Draft-CAM-Review.json")))
            #expect(sourceReport.sourceNeedsUpdate)
        }
    }
}
#endif
