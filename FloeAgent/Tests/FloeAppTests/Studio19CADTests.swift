//
//  Studio19CADTests.swift
//  FloeAppTests
//
//  Behavioral coverage for Studio 19 CAD history comparison & batch editing:
//  - 2D layer batch edits, selected-object batch edits, batch parameter
//    preview/apply as ONE Undo step, CAS fences, and cold save/reopen.
//  - DXF/DWG source-layer batch scoping on imported drawing sketches.
//  - Named version snapshots, real mesh geometry + parameter/feature diffs,
//    assembly reference checks, pre-restore impact preview, CAS restore, and
//    cold reopen.
//  - 2D sketch/drawing dimension association diagnostics and bilingual copy.
//
//  SPDX-License-Identifier: MPL-2.0
//

#if canImport(UIKit)
import XCTest
import simd
@testable import FloeCAD

@MainActor
final class Studio19CADTests: XCTestCase {
    private var workDir: URL!

    override func setUp() async throws {
        try await super.setUp()
        workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("Studio19CADTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        FloeCADStrings.localizer = nil
        if let workDir { try? FileManager.default.removeItem(at: workDir) }
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func makeDocument(_ name: String) async throws -> FloeCADDocument {
        let url = workDir.appendingPathComponent("\(name).floecad")
        return try await FloeCADDocument.create(at: url, name: name)
    }

    private func save(_ document: FloeCADDocument,
                      file: StaticString = #filePath, line: UInt = #line) async throws {
        let outcome = await document.save()
        XCTAssertTrue(outcome.succeeded, outcome.error ?? "save failed", file: file, line: line)
    }

    @discardableResult
    private func addMeshBody(_ document: FloeCADDocument, name: String,
                             size: Float = 10, offset: Float = 0) -> Body {
        let mesh = RenderMesh(
            positions: [
                SIMD3(offset, 0, 0),
                SIMD3(offset + size, 0, 0),
                SIMD3(offset, size, 0),
            ],
            normals: [SIMD3(0, 0, 1), SIMD3(0, 0, 1), SIMD3(0, 0, 1)],
            indices: [0, 1, 2])
        let body = Body(id: BodyID(), name: name, transform: .identity, primitive: nil,
                        render: mesh, revision: 1)
        document.session.perform(AddBodyCommand(body: body))
        return body
    }

    private func circle(_ id: UUID = UUID(), x: Double, y: Double,
                        radius: Double) -> SketchEntity {
        .circle(id: id, center: SIMD2(x, y), radius: radius)
    }

    private func line(_ id: UUID = UUID(), _ ax: Double, _ ay: Double,
                      _ bx: Double, _ by: Double) -> SketchEntity {
        .line(id: id, a: SIMD2(ax, ay), b: SIMD2(bx, by))
    }

    // MARK: - 1. Non-empty 2D project: preview, apply, single-step Undo, reopen

    func testNonEmpty2DProjectBatchPreviewApplyUndoAndColdReopen() async throws {
        let document = try await makeDocument("Batch2D")
        defer { document.close() }

        let c1 = UUID(), c2 = UUID(), rectID = UUID(), lineID = UUID()
        let sketchA = Sketch(name: "Layer A", plane: .worldXY, entities: [
            circle(c1, x: 0, y: 0, radius: 5),
            circle(c2, x: 30, y: 0, radius: 8),
            .rect(id: rectID, min: SIMD2(0, 20), max: SIMD2(10, 40)),
            line(lineID, 0, -10, 20, -10),
        ])
        let dimA = SketchDimension(
            kind: .radius, refs: [ConstraintRef(entityID: c1, role: .whole)], value: 5)
        var sketchAWithDim = sketchA
        sketchAWithDim.dimensions = [dimA]

        let polyID = UUID()
        let sketchB = Sketch(name: "Layer B", plane: .worldXY, entities: [
            .polygon(id: polyID, center: SIMD2(50, 50), radius: 12, sides: 6, rotation: 0),
        ])
        document.session.perform(AddSketchCommand(sketch: sketchAWithDim))
        document.session.perform(AddSketchCommand(sketch: sketchB))
        try await save(document)

        // Preview batch radius = 12 on Layer A: must NOT mutate generation.
        let generationBeforePreview = document.session.changeCount
        let radiusRequest = CAD2DBatchEditRequest(
            sketchID: sketchA.id.raw,
            entityIDs: [c1, c2],
            expectedChangeCount: generationBeforePreview,
            parameter: .radius(mm: 12))
        let preview = document.preview2DBatchEdit(radiusRequest)
        XCTAssertTrue(preview.canApply, preview.issues.joined(separator: "; "))
        XCTAssertEqual(preview.changedCount, 2)
        XCTAssertEqual(preview.updatedDimensionCount, 1)
        XCTAssertFalse(preview.associationIssuesAfter.contains { $0.kind == "dimension_dangling" })
        XCTAssertEqual(document.session.changeCount, generationBeforePreview,
                       "preview must never mutate the live document or Undo")

        // Apply → both circles R=12, driving dimension R=12, ONE Undo step.
        let applied = document.apply2DBatchEdit(radiusRequest)
        XCTAssertTrue(applied.isOK, applied.message ?? "")
        guard applied.isOK else { return } // Never undo the fixture after a refused edit.
        func radii() -> (Double, Double, Double) {
            let sketch = document.session.document.sketches.first { $0.id == sketchA.id }!
            let r1: Double = sketch.entities.first { $0.id == c1 }.flatMap {
                if case let .circle(_, _, r) = $0 { return r }; return nil
            } ?? -1
            let r2: Double = sketch.entities.first { $0.id == c2 }.flatMap {
                if case let .circle(_, _, r) = $0 { return r }; return nil
            } ?? -1
            let dim = sketch.dimensions.first?.value ?? -1
            return (r1, r2, dim)
        }
        var values = radii()
        XCTAssertEqual(values.0, 12, accuracy: 1e-6)
        XCTAssertEqual(values.1, 12, accuracy: 1e-6)
        XCTAssertEqual(values.2, 12, accuracy: 1e-6)
        XCTAssertTrue(document.canUndo)

        document.undo()
        values = radii()
        XCTAssertEqual(values.0, 5, accuracy: 1e-6, "one Undo must restore both circles")
        XCTAssertEqual(values.1, 8, accuracy: 1e-6)
        XCTAssertEqual(values.2, 5, accuracy: 1e-6, "one Undo must restore the driving dimension")

        // Selected-object batch edit: translate + Make Construction on rect+line.
        func applySelectionEdit() -> CADCommandOutcome {
            document.apply2DBatchEdit(CAD2DBatchEditRequest(
                sketchID: sketchA.id.raw, entityIDs: [rectID, lineID],
                expectedChangeCount: document.session.changeCount,
                setConstruction: true, translateMM: SIMD2(5, -3)))
        }
        let selectionOutcome = applySelectionEdit()
        XCTAssertTrue(selectionOutcome.isOK, selectionOutcome.message ?? "")
        var editedA = document.session.document.sketches.first { $0.id == sketchA.id }!
        XCTAssertTrue(editedA.isConstruction(rectID))
        XCTAssertTrue(editedA.isConstruction(lineID))
        guard case let .rect(_, lo, _) = editedA.entities.first(where: { $0.id == rectID }) else {
            return XCTFail("missing rectangle")
        }
        XCTAssertEqual(lo.x, 5, accuracy: 1e-6)
        XCTAssertEqual(lo.y, 17, accuracy: 1e-6)
        document.undo()
        editedA = document.session.document.sketches.first { $0.id == sketchA.id }!
        XCTAssertFalse(editedA.isConstruction(rectID), "one Undo restores construction flag")
        guard case let .rect(_, restoredLo, _) = editedA.entities.first(where: { $0.id == rectID }) else {
            return XCTFail("missing rectangle after undo")
        }
        XCTAssertEqual(restoredLo.x, 0, accuracy: 1e-6, "one Undo restores position")
        XCTAssertTrue(applySelectionEdit().isOK)

        // Polygon side-count batch edit on Layer B.
        let polygonOutcome = document.apply2DBatchEdit(CAD2DBatchEditRequest(
            sketchID: sketchB.id.raw, entityIDs: [polyID],
            expectedChangeCount: document.session.changeCount,
            parameter: .polygonSides(8)))
        XCTAssertTrue(polygonOutcome.isOK, polygonOutcome.message ?? "")

        // Batch delete circle c1: its owned driving dimension is removed in the
        // same Undo step and restored together.
        let deletePreview = document.preview2DBatchEdit(CAD2DBatchEditRequest(
            sketchID: sketchA.id.raw, entityIDs: [c1],
            expectedChangeCount: document.session.changeCount, deleteEntities: true))
        XCTAssertTrue(deletePreview.canApply)
        XCTAssertEqual(deletePreview.removedDimensionCount, 1)
        let deleted = document.apply2DBatchEdit(CAD2DBatchEditRequest(
            sketchID: sketchA.id.raw, entityIDs: [c1],
            expectedChangeCount: document.session.changeCount, deleteEntities: true))
        XCTAssertTrue(deleted.isOK, deleted.message ?? "")
        XCTAssertTrue(document.session.document.sketches.first { $0.id == sketchA.id }!
            .validateConstraintRefs())
        XCTAssertTrue(document.session.document.sketches.first { $0.id == sketchA.id }!.dimensions.isEmpty)
        document.undo()
        let restoredA = try XCTUnwrap(document.session.document.sketches.first { $0.id == sketchA.id })
        XCTAssertTrue(restoredA.entities.contains { $0.id == c1 })
        XCTAssertEqual(restoredA.dimensions.count, 1, "one Undo restores the deleted driving dimension")
        XCTAssertTrue(restoredA.validateConstraintRefs())

        // Apply the batch radius again (after the verified single-step Undo)
        // so the final persisted state carries every batch edit.
        let resized = document.apply2DBatchEdit(CAD2DBatchEditRequest(
            sketchID: sketchA.id.raw, entityIDs: [c1, c2],
            expectedChangeCount: document.session.changeCount,
            parameter: .radius(mm: 12)))
        XCTAssertTrue(resized.isOK, resized.message ?? "")
        XCTAssertEqual(radii().2, 12, accuracy: 1e-6)

        // Undo above restored c1. Explicitly delete it again so the cold
        // reopen verifies the final deletion and its dimension cleanup.
        let finalDelete = document.apply2DBatchEdit(CAD2DBatchEditRequest(
            sketchID: sketchA.id.raw, entityIDs: [c1],
            expectedChangeCount: document.session.changeCount, deleteEntities: true))
        XCTAssertTrue(finalDelete.isOK, finalDelete.message ?? "")
        let finalA = try XCTUnwrap(document.session.document.sketches.first { $0.id == sketchA.id })
        XCTAssertFalse(finalA.entities.contains { $0.id == c1 })
        XCTAssertTrue(finalA.dimensions.isEmpty)
        let hideOutcome = document.apply2DLayerBatch(CAD2DLayerBatchRequest(
            sketchIDs: [sketchA.id.raw, sketchB.id.raw],
            expectedChangeCount: document.session.changeCount, hidden: true))
        XCTAssertTrue(hideOutcome.isOK, hideOutcome.message ?? "")
        XCTAssertTrue(document.session.document.sketches.allSatisfy(\.isHidden))
        document.undo()
        XCTAssertFalse(document.session.document.sketches.contains(where: \.isHidden))
        XCTAssertTrue(document.apply2DLayerBatch(CAD2DLayerBatchRequest(
            sketchIDs: [sketchB.id.raw],
            expectedChangeCount: document.session.changeCount, hidden: true)).isOK)

        // Cold save + reopen: every batch edit survives in the package.
        let url = document.url
        try await save(document)
        document.close()
        let reopened = try await FloeCADDocument.open(at: url)
        defer { reopened.close() }
        let layers = reopened.session.document.sketches
        XCTAssertEqual(layers.count, 2)
        let reopenedA = try XCTUnwrap(layers.first { $0.name == "Layer A" })
        let reopenedB = try XCTUnwrap(layers.first { $0.name == "Layer B" })
        XCTAssertFalse(reopenedA.isHidden)
        XCTAssertTrue(reopenedB.isHidden)
        XCTAssertFalse(reopenedA.entities.contains { $0.id == c1 })
        XCTAssertTrue(reopenedA.dimensions.isEmpty)
        guard case let .circle(_, _, r2) = reopenedA.entities.first(where: { $0.id == c2 }) else {
            return XCTFail("missing second circle after reopen")
        }
        XCTAssertEqual(r2, 12, accuracy: 1e-6)
        XCTAssertTrue(reopenedA.isConstruction(rectID))
        guard case let .polygon(_, _, _, sides, _) = reopenedB.entities.first(where: { $0.id == polyID }) else {
            return XCTFail("missing polygon after reopen")
        }
        XCTAssertEqual(sides, 8)
        XCTAssertTrue(reopened.checkWorkbenchReferences().isHealthy,
                      reopened.checkWorkbenchReferences().summaryText)
    }

    // MARK: - 2. Conflict, stale CAS fence, and layer-consumed-by-feature guard

    func testBatchConflictStaleFenceAndLayerFeatureProtection() async throws {
        let document = try await makeDocument("BatchGuards")
        defer { document.close() }

        let lockedCircle = UUID()
        var sketch = Sketch(name: "Locked", plane: .worldXY,
                            entities: [circle(lockedCircle, x: 0, y: 0, radius: 5)])
        sketch.constraints = [SketchConstraint(
            kind: .fixed, refs: [ConstraintRef(entityID: lockedCircle, role: .whole)])]
        document.session.perform(AddSketchCommand(sketch: sketch))

        let lockedRequest = CAD2DBatchEditRequest(
            sketchID: sketch.id.raw, entityIDs: [lockedCircle],
            expectedChangeCount: document.session.changeCount,
            parameter: .radius(mm: 10))
        let preview = document.preview2DBatchEdit(lockedRequest)
        XCTAssertFalse(preview.canApply)
        XCTAssertTrue(preview.issues.contains { $0.contains("locked") || $0.contains("固定") })
        let generation = document.session.changeCount
        let refused = document.apply2DBatchEdit(lockedRequest)
        XCTAssertFalse(refused.isOK)
        XCTAssertEqual(document.session.changeCount, generation,
                       "a locked batch refusal must leave the document untouched")

        // Stale CAS fence: an intervening edit invalidates the captured generation.
        let staleRequest = CAD2DBatchEditRequest(
            sketchID: sketch.id.raw, entityIDs: [],
            expectedChangeCount: generation, setConstruction: true)
        let extra = Sketch(name: "Extra", plane: .worldXY)
        document.session.perform(AddSketchCommand(sketch: extra))
        let stale = document.apply2DBatchEdit(staleRequest)
        XCTAssertFalse(stale.isOK)
        XCTAssertEqual(stale.errorCode, "concurrent_edit")

        // A 2D layer consumed by a 3D feature cannot be silently deleted.
        let created = document.executeJSON(try JSONSerialization.data(withJSONObject: [
            "op": "sketch.create", "args": ["name": "ExtrudeSource"],
        ]))
        XCTAssertTrue(created.isOK, created.message ?? "")
        let sketchRows = document.session.document.sketches
        let sourceID = try XCTUnwrap(sketchRows.first { $0.name == "ExtrudeSource" }?.id.raw)
        let added = document.executeJSON(try JSONSerialization.data(withJSONObject: [
            "op": "sketch.addEntities",
            "args": ["sketchID": sourceID.uuidString,
                     "entities": [["kind": "rect", "min": [0, 0], "max": [10, 10]]]],
        ]))
        XCTAssertTrue(added.isOK, added.message ?? "")
        let extruded = document.executeJSON(try JSONSerialization.data(withJSONObject: [
            "op": "feature.extrude",
            "args": ["sketchID": sourceID.uuidString, "seedPoint": [5, 5], "distance": 6],
        ]))
        XCTAssertTrue(extruded.isOK, extruded.message ?? "")
        let deleteConsumed = document.apply2DLayerBatch(CAD2DLayerBatchRequest(
            sketchIDs: [sourceID], expectedChangeCount: document.session.changeCount, delete: true))
        XCTAssertFalse(deleteConsumed.isOK)
        XCTAssertTrue(document.session.document.sketches.contains { $0.id.raw == sourceID },
                      "deleting a consumed layer must be refused, not orphan the feature")
    }

    func testWeldedBatchPreviewsAndRejectsIncompatibleEndpointsAtomically() async throws {
        let document = try await makeDocument("WeldedBatch")
        defer { document.close() }
        let first = UUID(), second = UUID()
        var sketch = Sketch(name: "Corner", plane: .worldXY, entities: [
            line(first, 0, 0, 10, 0), line(second, 10, 0, 10, 10)
        ])
        sketch.constraints = [SketchConstraint(kind: .coincident, refs: [
            .init(entityID: first, role: .endpointB), .init(entityID: second, role: .endpointA)
        ])]
        document.session.perform(AddSketchCommand(sketch: sketch))
        let before = document.session.changeCount
        let conflict = CAD2DBatchEditRequest(sketchID: sketch.id.raw, entityIDs: [first, second],
                                              expectedChangeCount: before, parameter: .lineLength(mm: 25))
        XCTAssertFalse(document.preview2DBatchEdit(conflict).canApply)
        XCTAssertFalse(document.apply2DBatchEdit(conflict).isOK)
        XCTAssertEqual(document.session.changeCount, before)
        XCTAssertEqual(document.session.document.sketches.first?.entities, sketch.entities)

        let translation = CAD2DBatchEditRequest(sketchID: sketch.id.raw, entityIDs: [first, second],
                                                expectedChangeCount: before, translateMM: SIMD2(4, -2))
        let preview = document.preview2DBatchEdit(translation)
        XCTAssertTrue(preview.canApply, preview.issues.joined(separator: "; "))
        XCTAssertEqual(preview.changedCount, 2)
        let outcome = document.apply2DBatchEdit(translation)
        XCTAssertTrue(outcome.isOK, outcome.message ?? "")
        let moved = try XCTUnwrap(document.session.document.sketches.first)
        XCTAssertEqual(moved.entities, [line(first, 4, -2, 14, -2), line(second, 14, -2, 14, 8)])
        XCTAssertEqual(moved.constraints, sketch.constraints, "temporary holds must not become persistent locks")
        document.undo()
        XCTAssertEqual(document.session.document.sketches.first?.entities, sketch.entities)
    }

    // MARK: - 3. DXF/DWG source-layer batch scoping

    func testDXFSourceLayerBatchEditOnlyAffectsSelectedLayer() async throws {
        let document = try await makeDocument("DXFLayerBatch")
        defer { document.close() }

        let snapshot = CADSketchTransferSnapshot(
            schemaVersion: 1, format: "dxf", drawingVersion: "AC1032",
            draftRevision: 1, insertionUnits: 4, unitName: "mm", unitScaleMM: 1,
            selectedHandles: ["10", "11"], selectedLayers: ["Walls", "Dims"],
            sourcePlane: CADSketchTransferPlane(
                origin: [0, 0, 0], xAxis: [1, 0, 0], yAxis: [0, 1, 0]),
            curves: [
                CADSketchTransferCurve(
                    kind: .line, handle: "10", layer: "Walls", sourceEntityType: "LINE",
                    ocs: CADSketchTransferOCS(normal: [0, 0, 1], elevation: 0),
                    start: [0, 0], end: [20, 0], center: nil, radius: nil,
                    startAngle: nil, sweepAngle: nil),
                CADSketchTransferCurve(
                    kind: .line, handle: "11", layer: "Dims", sourceEntityType: "LINE",
                    ocs: CADSketchTransferOCS(normal: [0, 0, 1], elevation: 0),
                    start: [0, 50], end: [20, 50], center: nil, radius: nil,
                    startAngle: nil, sweepAngle: nil),
            ],
            omissions: [])
        let bytes = Data("0\nEOF\n".utf8)
        let envelope = try CADSketchTransferEnvelope(
            purpose: .modelSketch, sourceName: "plan.dxf",
            sourceSHA256: CADSketchTransferEnvelope.digest(bytes),
            sourceBytes: bytes, snapshot: snapshot,
            placement: CADSketchTransferPlacement(target: .front, unitScaleMM: 1))
        try document.viewModel().importDrawingTransfer(
            envelope, placement: CADSketchTransferPlacement(target: .front, unitScaleMM: 1))

        let sketch = try XCTUnwrap(document.session.document.sketches.first)
        let walls = CAD2DBatchEditService.entities(onLayer: "Walls", in: sketch)
        let dims = CAD2DBatchEditService.entities(onLayer: "Dims", in: sketch)
        XCTAssertEqual(walls.count, 1)
        XCTAssertEqual(dims.count, 1)

        let outcome = document.apply2DBatchEdit(CAD2DBatchEditRequest(
            sketchID: sketch.id.raw, sourceLayer: "Walls",
            expectedChangeCount: document.session.changeCount,
            translateMM: SIMD2(10, 0)))
        XCTAssertTrue(outcome.isOK, outcome.message ?? "")

        let updated = try XCTUnwrap(document.session.document.sketches.first)
        guard case let .line(_, wallA, _) = updated.entities.first(where: { $0.id == walls[0].id }),
              case let .line(_, dimA, _) = updated.entities.first(where: { $0.id == dims[0].id }) else {
            return XCTFail("expected imported lines")
        }
        XCTAssertEqual(wallA.x, 10, accuracy: 1e-6)
        XCTAssertEqual(dimA.x, 0, accuracy: 1e-6, "other source layers must stay untouched")
    }

    // MARK: - 4. Version snapshots, diffs, reference checks, restore & reopen

    func testVersionSnapshotsDiffsReferenceCheckRestorePreviewAndReopen() async throws {
        let document = try await makeDocument("VersionsStudio19")
        defer { document.close() }

        let bracket = addMeshBody(document, name: "Bracket", size: 10)
        let staged = addMeshBody(document, name: "RefPart", size: 4, offset: 50)
        let reference = CADPartReference(
            name: "RefPart", sourceDocumentID: UUID(), sourceBodyID: staged.id.raw,
            sourceDocumentName: "Source", sourceBodyName: "RefPart",
            verifierSchemaVersion: FloeCADDocument.supportedPackageSchemaVersion,
            sourceSchemaVersion: 1, sourceRevision: 1, sourceContentHash: "abc",
            stagedBodyID: staged.id.raw,
            stagedGeometryHash: CADAssemblyGeometryDigest.digest(of: staged))
        let instance = CADAssemblyInstance(
            name: "Placed Ref", bodyID: staged.id.raw,
            transform: CADTransform(position: SIMD3(100, 0, 0)),
            sourceReferenceID: reference.id)
        let assembly = CADAssembly(instances: [instance], partReferences: [reference])
        document.session.perform(SetAssemblyDataCommand(
            before: nil, after: try assembly.encoded()))

        // Real feature + sketch so parameter/feature/2D diffs are exercised.
        let sketchResult = document.executeJSON(try JSONSerialization.data(withJSONObject: [
            "op": "sketch.create", "args": ["name": "Hole Sketch"],
        ]))
        XCTAssertTrue(sketchResult.isOK)
        let sketchID = try XCTUnwrap(document.session.document.sketches.first?.id.raw)
        let added = document.executeJSON(try JSONSerialization.data(withJSONObject: [
            "op": "sketch.addEntities",
            "args": ["sketchID": sketchID.uuidString,
                     "entities": [["kind": "circle", "center": [5, 5], "radius": 2]]],
        ]))
        XCTAssertTrue(added.isOK, added.message ?? "")
        let baselineHealthy = document.checkWorkbenchReferences()
        XCTAssertTrue(baselineHealthy.isHealthy, baselineHealthy.summaryText)
        try await save(document)
        let baseline = try await document.createNamedVersion(name: "Baseline")

        // Edit geometry (mesh + placement), variables, 2D radius, and feature.
        let bigger = addMeshBody(document, name: "Temp", size: 20)
        document.session.perform(DeleteBodiesCommand(ids: [bigger.id], document: document.session.document))
        var movedBracket = bracket
        movedBracket.render = bigger.render
        movedBracket.transform = Transform3D(translation: SIMD3(15, 0, 0))
        document.session.perform(ReplaceBodyCommand(
            title: "Edit Bracket", before: bracket, after: movedBracket))
        document.session.perform(AddVariableCommand(
            variable: Variable(name: "clearance", expression: "3", value: 3)))
        let holeCircle = try XCTUnwrap(document.session.document.sketches.first?.entities.first?.id)
        let resize = document.apply2DBatchEdit(CAD2DBatchEditRequest(
            sketchID: sketchID, entityIDs: [holeCircle],
            expectedChangeCount: document.session.changeCount,
            parameter: .diameter(mm: 8)))
        XCTAssertTrue(resize.isOK, resize.message ?? "")
        func holeRadius(in file: FloeCADDocument) throws -> Double {
            let sketch = try XCTUnwrap(file.session.document.sketches.first { $0.id.raw == sketchID })
            let circle = try XCTUnwrap(sketch.entities.first { $0.id == holeCircle })
            guard case let .circle(_, _, radius) = circle else {
                XCTFail("Expected the original hole geometry")
                return .nan
            }
            return radius
        }
        XCTAssertEqual(try holeRadius(in: document), 4, accuracy: 1e-6)

        // Staged geometry diverges from its pinned digest.
        var editedStaged = staged
        editedStaged.render = RenderMesh(
            positions: [SIMD3(50, 0, 0), SIMD3(60, 0, 0), SIMD3(50, 10, 0)],
            normals: [SIMD3(0, 0, 1), SIMD3(0, 0, 1), SIMD3(0, 0, 1)],
            indices: [0, 1, 2])
        document.session.perform(ReplaceBodyCommand(
            title: "Edit Staged", before: staged, after: editedStaged))
        try await save(document)
        let revised = try await document.createNamedVersion(name: "Revised")

        // Version-to-version comparison.
        let pair = try await document.compareNamedVersion(revised.version.id, against: baseline.version.id)
        XCTAssertFalse(pair.identical)
        XCTAssertTrue(pair.changedSections.contains("geometry"))
        XCTAssertTrue(pair.changedSections.contains("variables"))
        XCTAssertTrue(pair.changedSections.contains("sketches"))

        // Version → current comparison after deleting the staged body.
        document.session.perform(DeleteBodiesCommand(
            ids: [staged.id], document: document.session.document))
        let liveReport = document.checkWorkbenchReferences()
        XCTAssertFalse(liveReport.isHealthy)
        XCTAssertTrue(liveReport.issues.contains {
            $0.kind == "missing_staged_body" || $0.kind == "missing_instance_body"
        })
        try await save(document)

        let currentDiff = try await document.compareNamedVersion(baseline.version.id)
        let geometryDiffs = currentDiff.differences.filter { $0.section == "geometry" }
        XCTAssertFalse(geometryDiffs.isEmpty)
        XCTAssertTrue(geometryDiffs.contains { $0.detail.contains("bounds") || $0.detail.contains("包围盒") },
                      "geometry diff should report real mesh bounds: \(geometryDiffs.map(\.detail))")

        // Snapshot reference checks: Baseline healthy, Revised flags staged change.
        let baselineRefs = try await document.inspectNamedVersionReferences(baseline.version.id)
        XCTAssertTrue(baselineRefs.isHealthy, baselineRefs.summaryText)
        let revisedRefs = try await document.inspectNamedVersionReferences(revised.version.id)
        XCTAssertTrue(revisedRefs.issues.contains { $0.kind == "staged_geometry_changed" })

        // Pre-restore impact preview catches current missing reference vs healthy target.
        let preview = try await document.previewNamedVersionRestore(baseline.version.id)
        XCTAssertFalse(preview.alreadyCurrent)
        XCTAssertTrue(preview.targetReferences.isHealthy)
        XCTAssertFalse(preview.currentReferences.isHealthy)
        XCTAssertGreaterThan(preview.geometryChangeCount + preview.assemblyChangeCount, 0)

        // CAS restore with branch + recovery checkpoint.
        let restored = try await document.restoreNamedVersion(
            baseline.version.id, expectedRevision: document.revision,
            expectedContentSHA256: document.contentSHA256, createBranch: true)
        XCTAssertFalse(restored.alreadyCurrent)
        XCTAssertTrue(restored.undoBoundaryReset)
        XCTAssertNotNil(restored.branchVersion)
        XCTAssertEqual(try holeRadius(in: document), 2, accuracy: 1e-6)
        XCTAssertTrue(document.checkWorkbenchReferences().isHealthy,
                      document.checkWorkbenchReferences().summaryText)
        try await save(document)

        let url = document.url
        document.close()
        let reopened = try await FloeCADDocument.open(at: url)
        defer { reopened.close() }
        XCTAssertTrue(reopened.session.document.bodies.contains { $0.name == "Bracket" })
        XCTAssertTrue(reopened.session.document.bodies.contains { $0.name == "RefPart" })
        XCTAssertEqual(try holeRadius(in: reopened), 2, accuracy: 1e-6)
        XCTAssertTrue(reopened.checkWorkbenchReferences().isHealthy)
        let names = try await reopened.namedVersions().map(\.name)
        XCTAssertTrue(names.contains("Baseline"))
        XCTAssertTrue(names.contains("Revised"))
    }

    // MARK: - 5. Dimension association diagnostics (sketch + drawing)

    func testDimensionAssociationChecksDetectMismatchDanglingAndUnboundDrawing() async throws {
        let document = try await makeDocument("DimensionChecks")
        defer { document.close() }

        let lineID = UUID()
        var sketch = Sketch(name: "Dim", plane: .worldXY,
                            entities: [line(lineID, 0, 0, 20, 0)])
        let dim = SketchDimension(
            kind: .distance,
            refs: [ConstraintRef(entityID: lineID, role: .endpointA),
                   ConstraintRef(entityID: lineID, role: .endpointB)],
            value: 20)
        sketch.dimensions = [dim]
        document.session.perform(AddSketchCommand(sketch: sketch))
        XCTAssertTrue(document.checkWorkbenchReferences().isHealthy)

        // Mismatched driving value (geometry moved without updating the driver).
        document.session.perform(UpdateSketchEntityCommand(
            sketchID: sketch.id, before: line(lineID, 0, 0, 20, 0),
            after: line(lineID, 0, 0, 35, 0)))
        let mismatch = document.checkWorkbenchReferences()
        XCTAssertTrue(mismatch.issues.contains { $0.kind == "dimension_value_mismatch" })

        // Dangling dimension (entity replaced without cleaning up refs).
        var broken = sketch
        broken.entities = []
        document.session.perform(ReplaceSketchGeometryCommand(
            title: "Break", before: sketch, after: broken))
        let dangling = document.checkWorkbenchReferences()
        XCTAssertFalse(dangling.isHealthy)
        XCTAssertTrue(dangling.issues.contains { $0.kind == "dimension_dangling" })

        // Drawing manual dimensions: unbound + linked to a missing body.
        let missingBody = UUID()
        let page = CADDrawingPage(
            name: "Sheet", kind: .front,
            manualDimensions: [
                CADDrawingManualDimension(
                    kind: .length, drawingPoints: [SIMD2(0, 0), SIMD2(10, 0)],
                    value: 10, textPosition: SIMD2(5, 2)),
                CADDrawingManualDimension(
                    kind: .diameter, drawingPoints: [SIMD2(5, 5)],
                    value: 8, textPosition: SIMD2(8, 8),
                    feature: CADDrawingFeatureReference(
                        bodyID: missingBody,
                        anchor: CADDrawingFeatureAnchor(
                            centroid: .zero, direction: SIMD3(0, 0, 1)))),
            ])
        let set = CADDrawingSet(pages: [page])
        document.session.perform(SetDrawingsDataCommand(
            before: nil, after: try set.encoded()))
        let drawingReport = document.checkWorkbenchReferences()
        XCTAssertTrue(drawingReport.issues.contains { $0.kind == "drawing_dimension_unbound" })
        XCTAssertTrue(drawingReport.issues.contains { $0.kind == "drawing_dimension_missing_body" })
    }

    // MARK: - 6. Bilingual copy follows host-resolved language

    func testBilingualStudioCopyFollowsHostLanguage() async throws {
        let previous = FloeCADStrings.localizer
        defer { FloeCADStrings.localizer = previous }

        FloeCADStrings.localizer = { key in
            key == "cad.ui.common.done" ? "完成" : nil
        }
        XCTAssertEqual(CADStudioText.text("批量编辑", "Batch Edit"), "批量编辑")
        let zhEmptyDoc = try await makeDocument("BilingualZH")
        defer { zhEmptyDoc.close() }
        let zhPreview = zhEmptyDoc.preview2DBatchEdit(CAD2DBatchEditRequest())
        XCTAssertTrue(zhPreview.summaryText.contains("没有") || zhPreview.summaryText.contains("草图")
                      || zhPreview.summaryText.contains("图元"))

        FloeCADStrings.localizer = { key in
            key == "cad.ui.common.done" ? "Done" : nil
        }
        XCTAssertEqual(CADStudioText.text("批量编辑", "Batch Edit"), "Batch Edit")
        let enDoc = try await makeDocument("BilingualEN")
        defer { enDoc.close() }
        _ = addMeshBody(enDoc, name: "Part", size: 5)
        try await save(enDoc)
        let v1 = try await enDoc.createNamedVersion(name: "V1")
        _ = addMeshBody(enDoc, name: "Part2", size: 8)
        try await save(enDoc)
        let diff = try await enDoc.compareNamedVersion(v1.version.id)
        XCTAssertTrue(diff.differences.contains { $0.detail.contains("Body added") },
                      diff.differences.map(\.detail).joined(separator: "|"))
    }
}
#endif
