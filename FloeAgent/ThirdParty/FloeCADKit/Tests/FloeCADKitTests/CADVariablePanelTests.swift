import Foundation
import XCTest
@testable import FloeCAD

@MainActor
final class CADVariablePanelTests: XCTestCase {
    private var directory: URL!
    private var documents: [FloeCADDocument] = []

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("VariablePanel-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        for document in documents where !document.isClosed { document.close() }
        documents.removeAll()
        if let directory { try? FileManager.default.removeItem(at: directory) }
        directory = nil
    }

    private func makeDocument() async throws -> FloeCADDocument {
        let document = try await FloeCADDocument.create(at: directory.appendingPathComponent("\(UUID().uuidString).floecad"), name: "Panel")
        documents.append(document)
        return document
    }

    private func run(_ document: FloeCADDocument, op: String, args: [String: Any]) throws -> [String: Any] {
        let result = document.executeJSON(try JSONSerialization.data(withJSONObject: ["op": op, "args": args]))
        XCTAssertTrue(result.isOK, result.message ?? "command failed")
        return try XCTUnwrap(JSONSerialization.jsonObject(with: result.payload) as? [String: Any])
    }

    private func box(_ document: FloeCADDocument) throws -> FeatureID {
        let sketch = try run(document, op: "sketch.create", args: ["name": "Plate"])
        let id = try XCTUnwrap(sketch["sketchID"] as? String)
        _ = try run(document, op: "sketch.addEntities", args: ["sketchID": id,
            "entities": [["kind": "rect", "min": [0, 0], "max": [40, 20]]]])
        _ = try run(document, op: "feature.extrude", args: ["sketchID": id, "seedPoint": [5, 5], "distance": 10])
        return try XCTUnwrap(document.session.document.features.nodes.last?.id)
    }

    private func bind(_ document: FloeCADDocument, feature: FeatureID, expression: String) {
        let reply = CADParameterService(document: document).handle(action: "feature.setExpression", args: [
            "feature_id": feature.raw.uuidString, "parameter": "distance", "expression": expression])
        XCTAssertEqual(reply["ok"] as? Bool, true, "\(reply)")
    }

    private func variable(_ document: FloeCADDocument, named name: String) throws -> Variable {
        try XCTUnwrap(document.session.document.variables.first { $0.name == name })
    }

    private func queryRows(_ document: FloeCADDocument, _ scope: String) throws -> [[String: Any]] {
        let outcome = document.nativeQueryJSON(["scope": scope, "limit": 500])
        XCTAssertTrue(outcome.isOK, outcome.message ?? "query failed")
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: outcome.payload) as? [String: Any])
        return try XCTUnwrap(object["rows"] as? [[String: Any]])
    }

    private func service(_ document: FloeCADDocument) -> CADParameterService {
        CADParameterService(document: document)
    }

    private func volume(_ document: FloeCADDocument) throws -> Double {
        OCCTKernel.volume(try XCTUnwrap(document.session.document.bodies.first?.brep))
    }

    private func encoded<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    func testPanelUpdateAndDependentGeometryAreOneUndoStep() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        XCTAssertEqual(model.createVariable(holding: "10", preferredName: "height"), "height")
        bind(document, feature: feature, expression: "height")
        let height = try variable(document, named: "height")
        let count = document.session.undoStack.undoCommands.count
        model.setVariable(height.id, name: "height", expression: "20")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(document.session.undoStack.undoCommands.count, count + 1)
        XCTAssertEqual(try volume(document), 16_000, accuracy: 1e-3)
        model.undo()
        XCTAssertEqual(try variable(document, named: "height").expression, "10")
        XCTAssertEqual(try volume(document), 8_000, accuracy: 1e-3)
        model.redo()
        XCTAssertEqual(try variable(document, named: "height").expression, "20")
        XCTAssertEqual(try volume(document), 16_000, accuracy: 1e-3)
    }

    func testPanelRenameRewritesReferenceTokensThroughTheSharedService() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        XCTAssertEqual(model.createVariable(holding: "10", preferredName: "w"), "w")
        XCTAssertEqual(model.createVariable(holding: "3", preferredName: "w2"), "w2")
        XCTAssertEqual(model.createVariable(holding: "2", preferredName: "width"), "width")
        XCTAssertEqual(model.createVariable(holding: "max(w,w2)+width", preferredName: "derived"), "derived")
        bind(document, feature: feature, expression: "w + w2 + width")
        let w = try variable(document, named: "w")
        model.setVariable(w.id, name: "thickness", expression: "10")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try variable(document, named: "derived").expression, "max(thickness,w2)+width")
        XCTAssertEqual(try variable(document, named: "w2").value, 3)
        XCTAssertEqual(try variable(document, named: "width").value, 2)
        let node = try XCTUnwrap(document.session.document.features.node(feature))
        guard case let .extrude(_, _, distance, _, _, _, _) = node.kind else { return XCTFail("expected extrude") }
        XCTAssertEqual(distance.formula, "thickness + w2 + width")
        XCTAssertEqual(try volume(document), 12_000, accuracy: 1e-3)
        model.undo()
        XCTAssertEqual(try variable(document, named: "w").value, 10)
        XCTAssertEqual(try variable(document, named: "derived").expression, "max(w,w2)+width")
    }

    func testPanelReferencedDeleteRefusesWithoutChangingHistoryOrGeometry() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        _ = model.createVariable(holding: "10", preferredName: "height")
        bind(document, feature: feature, expression: "height")
        let height = try variable(document, named: "height")
        let beforeVariables = try encoded(document.session.document.variables)
        let beforeGraph = try encoded(document.session.document.features)
        let beforeShape = try XCTUnwrap(OCCTKernel.serialize(try XCTUnwrap(document.session.document.bodies.first?.brep)))
        let beforeUndo = document.session.undoStack.undoCommands.map(\.title)
        let generation = document.liveChangeCount
        model.deleteVariable(height.id)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try encoded(document.session.document.variables), beforeVariables)
        XCTAssertEqual(try encoded(document.session.document.features), beforeGraph)
        XCTAssertEqual(OCCTKernel.serialize(try XCTUnwrap(document.session.document.bodies.first?.brep)), beforeShape)
        XCTAssertEqual(document.session.undoStack.undoCommands.map(\.title), beforeUndo)
        XCTAssertEqual(document.liveChangeCount, generation)
    }

    func testPanelInvalidFormulaAndFailedRebuildPreservePreexistingRedo() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        _ = model.createVariable(holding: "10", preferredName: "height")
        bind(document, feature: feature, expression: "height")
        let height = try variable(document, named: "height")
        model.setVariable(height.id, name: "height", expression: "20")
        model.undo()
        let variables = try encoded(document.session.document.variables)
        let graph = try encoded(document.session.document.features)
        let shape = try XCTUnwrap(OCCTKernel.serialize(try XCTUnwrap(document.session.document.bodies.first?.brep)))
        let undo = document.session.undoStack.undoCommands.map(\.title)
        let redo = document.session.undoStack.redoCommands.map(\.title)
        XCTAssertFalse(redo.isEmpty)
        for expression in ["missing + 1", "1/0", "0"] {
            model.setVariable(height.id, name: "height", expression: expression)
            XCTAssertNotNil(model.errorMessage)
            XCTAssertEqual(try encoded(document.session.document.variables), variables)
            XCTAssertEqual(try encoded(document.session.document.features), graph)
            XCTAssertEqual(OCCTKernel.serialize(try XCTUnwrap(document.session.document.bodies.first?.brep)), shape)
            XCTAssertEqual(document.session.undoStack.undoCommands.map(\.title), undo)
            XCTAssertEqual(document.session.undoStack.redoCommands.map(\.title), redo)
            XCTAssertTrue(document.session.lastEvalErrors.isEmpty)
        }
        model.redo()
        XCTAssertEqual(try variable(document, named: "height").expression, "20")
        XCTAssertEqual(try volume(document), 16_000, accuracy: 1e-3)
        XCTAssertFalse(document.session.undoStack.canRedo)
    }

    func testPanelSaveReopenKeepsFormulaAndBindsTheNewEditor() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        _ = model.createVariable(holding: "10", preferredName: "height")
        bind(document, feature: feature, expression: "height")
        let height = try variable(document, named: "height")
        model.setVariable(height.id, name: "height", expression: "15")
        let saved = await document.save()
        XCTAssertTrue(saved.succeeded, saved.error ?? "")
        let url = document.url
        document.close()
        let reopened = try await FloeCADDocument.open(at: url)
        documents.append(reopened)
        XCTAssertEqual(try variable(reopened, named: "height").expression, "15")
        XCTAssertEqual(try volume(reopened), 12_000, accuracy: 1e-3)
        let reopenedVariable = try variable(reopened, named: "height")
        reopened.viewModel().setVariable(reopenedVariable.id, name: "height", expression: "25")
        XCTAssertNil(reopened.viewModel().errorMessage)
        XCTAssertEqual(try volume(reopened), 20_000, accuracy: 1e-3)
        reopened.viewModel().undo()
        XCTAssertEqual(try volume(reopened), 12_000, accuracy: 1e-3)
    }

    func testPanelDefaultsAreCaseInsensitiveAndUnboundEditorRefuses() async throws {
        let document = try await makeDocument()
        let model = document.viewModel()
        XCTAssertEqual(model.createVariable(holding: "1", preferredName: "VAR1"), "VAR1")
        model.addVariable()
        XCTAssertEqual(try variable(document, named: "var2").expression, "0")
        XCTAssertEqual(model.createVariable(holding: "2", preferredName: "1 invalid name"), "var3")
        let longName = String(repeating: "a", count: 100)
        XCTAssertEqual(model.createVariable(holding: "3", preferredName: longName), longName)
        let suffixed = try XCTUnwrap(model.createVariable(holding: "4", preferredName: longName))
        XCTAssertEqual(suffixed.count, 100)
        XCTAssertNotEqual(suffixed, longName)
        let disposable = try variable(document, named: "var2")
        let count = document.session.undoStack.undoCommands.count
        model.deleteVariable(disposable.id)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(document.session.document.variables.contains { $0.id == disposable.id })
        XCTAssertEqual(document.session.undoStack.undoCommands.count, count + 1)
        model.undo()
        XCTAssertEqual(try variable(document, named: "var2").expression, "0")
        let before = try encoded(document.session.document.variables)
        let undo = document.session.undoStack.undoCommands.map(\.title)
        let generation = document.liveChangeCount
        model.variableActionHandler = nil
        XCTAssertNil(model.createVariable(holding: "9", preferredName: "unbound"))
        model.addVariable()
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(try encoded(document.session.document.variables), before)
        XCTAssertEqual(document.session.undoStack.undoCommands.map(\.title), undo)
        XCTAssertEqual(document.liveChangeCount, generation)
    }

    func testPanelRefusesAllActionsDuringRealRotatePreviewWithoutCancellingIt() async throws {
        let document = try await makeDocument()
        _ = try box(document)
        let model = document.viewModel()
        _ = model.createVariable(holding: "10", preferredName: "height")
        let height = try variable(document, named: "height")
        let body = try XCTUnwrap(document.session.document.bodies.first)
        model.selection = [body.id]
        model.beginRotateAxisPick()
        model.setRotateWorldAxis(.z)
        model.setRotateAngle(30)
        XCTAssertEqual(model.rotateAxisState?.angleDegrees, 30)
        let previewTransform = try XCTUnwrap(document.session.document.body(with: body.id)?.transform)
        XCTAssertNotEqual(previewTransform, body.transform, "fixture must install a real uncommitted rotate preview")
        let variables = try encoded(document.session.document.variables)
        let undo = document.session.undoStack.undoCommands.map(\.title)
        let redo = document.session.undoStack.redoCommands.map(\.title)
        let generation = document.liveChangeCount
        XCTAssertNil(model.createVariable(holding: "1", preferredName: "blocked"))
        model.addVariable()
        model.setVariable(height.id, name: "height", expression: "20")
        model.deleteVariable(height.id)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.rotateAxisState?.angleDegrees, 30)
        XCTAssertEqual(document.session.document.body(with: body.id)?.transform, previewTransform)
        XCTAssertEqual(try encoded(document.session.document.variables), variables)
        XCTAssertEqual(document.session.undoStack.undoCommands.map(\.title), undo)
        XCTAssertEqual(document.session.undoStack.redoCommands.map(\.title), redo)
        XCTAssertEqual(document.liveChangeCount, generation)
        model.cancelRotateAxis()
        XCTAssertEqual(document.session.document.body(with: body.id)?.transform, body.transform)
    }

    // MARK: - Dependents, search filter and impact preview (parameter management)

    /// One of each dependent kind references `base`: another variable, an
    /// extrude distance, a driving sketch dimension and an offset plane. The
    /// panel's typed rows must surface all four with the exact identities
    /// navigation needs — and stay empty for a leaf variable.
    func testPanelDependentsCoverVariablesFeaturesSketchDimensionsAndPlanes() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        XCTAssertEqual(model.createVariable(holding: "10", preferredName: "base"), "base")
        XCTAssertEqual(model.createVariable(holding: "base * 2", preferredName: "derived"), "derived")
        bind(document, feature: feature, expression: "base")

        // A driving length dimension on a fresh sketch, authored in `base`.
        let sketch = try run(document, op: "sketch.create", args: ["name": "Rod"])
        let sketchID = try XCTUnwrap(sketch["sketchID"] as? String)
        _ = try run(document, op: "sketch.addEntities", args: ["sketchID": sketchID,
            "entities": [["kind": "line", "a": [0, 0], "b": [30, 0]]]])
        let sketchRow = try XCTUnwrap(queryRows(document, "sketches")
            .first { ($0["id"] as? String) == sketchID })
        let entityRows = try XCTUnwrap(sketchRow["entityRows"] as? [[String: Any]])
        let entityID = try XCTUnwrap(entityRows.first?["id"] as? String)
        let dimension = service(document).handle(action: "setSketchDimension", args: [
            "sketch_id": sketchID, "entity_id": entityID, "kind": "length",
            "expression": "base * 3"])
        XCTAssertEqual(dimension["ok"] as? Bool, true, "\(dimension)")
        let dimensionID = try XCTUnwrap(
            (dimension["dimension"] as? [String: Any])?["id"] as? String)

        // An offset plane off the box top face, offset authored in `base`.
        let bodyID = try XCTUnwrap(document.session.document.bodies.first?.id)
        let topFace = try XCTUnwrap(queryRows(document, "faces").first {
            ($0["bodyID"] as? String) == bodyID.raw.uuidString
                && (($0["normal"] as? [Double])?[1] ?? 0) > 0.99
        })
        let plane = service(document).handle(action: "datum.offsetPlane.create", args: [
            "body_id": bodyID.raw.uuidString,
            "face_index": try XCTUnwrap(topFace["index"]),
            "query_token": try XCTUnwrap(topFace["query_token"]),
            "expression": "base"])
        XCTAssertEqual(plane["ok"] as? Bool, true, "\(plane)")
        let planeID = try XCTUnwrap(plane["plane_id"] as? String)
        let sketchUUID = try XCTUnwrap(UUID(uuidString: sketchID))

        let base = try variable(document, named: "base")
        let rows = model.variableDependents(of: base.id)
        XCTAssertEqual(rows.count, 4)
        XCTAssertEqual(Set(rows.map(\.kind)), [.variable, .feature, .sketchDimension, .plane])

        let variableRow = try XCTUnwrap(rows.first { $0.kind == .variable })
        XCTAssertEqual(variableRow.variableID, try variable(document, named: "derived").id)
        XCTAssertEqual(variableRow.label, "derived")
        XCTAssertEqual(variableRow.detail, "base * 2")

        let featureRow = try XCTUnwrap(rows.first { $0.kind == .feature })
        XCTAssertEqual(featureRow.featureID, feature)
        XCTAssertEqual(featureRow.detail, "distance = base")

        let dimensionRow = try XCTUnwrap(rows.first { $0.kind == .sketchDimension })
        XCTAssertEqual(dimensionRow.sketchID?.raw, sketchUUID)
        XCTAssertEqual(dimensionRow.dimensionID?.uuidString, dimensionID)

        let planeRow = try XCTUnwrap(rows.first { $0.kind == .plane })
        XCTAssertEqual(planeRow.planeID?.raw.uuidString, planeID)

        // The assistant-facing dictionary stays the same single authority.
        let dictionary = CADParameterService.variableDependents(
            of: "base", in: document.session.document)
        XCTAssertEqual(dictionary["count"] as? Int, 4)
        XCTAssertEqual(dictionary["plane_ids"] as? [String], [planeID])

        // A leaf variable has no dependents.
        let derived = try variable(document, named: "derived")
        XCTAssertTrue(model.variableDependents(of: derived.id).isEmpty)
    }

    /// The before/after hint re-resolves the ordered list with the draft
    /// expression substituted: it reports the edited value and every dependent
    /// variable's old → new value, and never mutates the document, the undo
    /// stacks or the live generation.
    func testPanelImpactPreviewReportsEditedAndDependentValuesWithoutMutation() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        XCTAssertEqual(model.createVariable(holding: "10", preferredName: "base"), "base")
        XCTAssertEqual(model.createVariable(holding: "base * 2", preferredName: "derived"), "derived")
        XCTAssertEqual(model.createVariable(holding: "derived + 1", preferredName: "far"), "far")
        bind(document, feature: feature, expression: "base")

        let beforeVariables = try encoded(document.session.document.variables)
        let beforeGraph = try encoded(document.session.document.features)
        let beforeShape = try XCTUnwrap(OCCTKernel.serialize(try XCTUnwrap(document.session.document.bodies.first?.brep)))
        let undoCount = document.session.undoStack.undoCommands.count
        let redoCount = document.session.undoStack.redoCommands.count
        let generation = document.liveChangeCount

        let base = try variable(document, named: "base")
        let preview = model.variableImpactPreview(of: base.id, expression: "20")
        XCTAssertEqual(preview.editedValue, 20)
        XCTAssertNil(preview.editedError)
        XCTAssertTrue(preview.hasChanges)
        let changes = Dictionary(uniqueKeysWithValues: preview.dependentChanges.map { ($0.name, $0) })
        XCTAssertEqual(changes.count, 2)
        XCTAssertEqual(changes["derived"]?.oldValue, 20)
        XCTAssertEqual(changes["derived"]?.newValue, 40)
        XCTAssertEqual(changes["far"]?.oldValue, 21)
        XCTAssertEqual(changes["far"]?.newValue, 41)

        // A value-preserving edit previews as no change.
        let unchanged = model.variableImpactPreview(of: base.id, expression: "5 + 5")
        XCTAssertEqual(unchanged.editedValue, 10)
        XCTAssertFalse(unchanged.hasChanges)
        XCTAssertTrue(unchanged.dependentChanges.isEmpty)

        // Nothing was written.
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try encoded(document.session.document.variables), beforeVariables)
        XCTAssertEqual(try encoded(document.session.document.features), beforeGraph)
        XCTAssertEqual(OCCTKernel.serialize(try XCTUnwrap(document.session.document.bodies.first?.brep)), beforeShape)
        XCTAssertEqual(document.session.undoStack.undoCommands.count, undoCount)
        XCTAssertEqual(document.session.undoStack.redoCommands.count, redoCount)
        XCTAssertEqual(document.liveChangeCount, generation)
        XCTAssertEqual(try volume(document), 8_000, accuracy: 1e-3)
    }

    /// An unresolvable draft surfaces the resolver's error with no edited
    /// value; downstream variables fall to 0 in the preview arithmetic only.
    /// The committed document is untouched.
    func testPanelImpactPreviewSurfacesDraftErrorWithoutMutation() async throws {
        let document = try await makeDocument()
        _ = try box(document)
        let model = document.viewModel()
        XCTAssertEqual(model.createVariable(holding: "10", preferredName: "base"), "base")
        XCTAssertEqual(model.createVariable(holding: "base * 2", preferredName: "derived"), "derived")

        let beforeVariables = try encoded(document.session.document.variables)
        let undoCount = document.session.undoStack.undoCommands.count
        let generation = document.liveChangeCount

        let base = try variable(document, named: "base")
        let preview = model.variableImpactPreview(of: base.id, expression: "missing + 1")
        XCTAssertNil(preview.editedValue)
        XCTAssertNotNil(preview.editedError)
        XCTAssertEqual(try variable(document, named: "base").value, 10)
        let changes = Dictionary(uniqueKeysWithValues: preview.dependentChanges.map { ($0.name, $0) })
        XCTAssertEqual(changes["derived"]?.newValue, 0)

        XCTAssertEqual(try encoded(document.session.document.variables), beforeVariables)
        XCTAssertEqual(document.session.undoStack.undoCommands.count, undoCount)
        XCTAssertEqual(document.liveChangeCount, generation)
    }

    /// The panel's search filter matches name, expression source, formatted
    /// value and error text, case-insensitively; an empty query keeps every row.
    func testPanelVariableRowSearchFilterMatchesNameExpressionValueAndError() {
        let id = VariableID()
        let row = EditorViewModel.VariableRow(
            id: id, name: "Width", expression: "base * 2", value: 40,
            hasError: false, errorText: nil)
        XCTAssertTrue(row.matches(query: ""))
        XCTAssertTrue(row.matches(query: "   "))
        XCTAssertTrue(row.matches(query: "width"), "name match is case-insensitive")
        XCTAssertTrue(row.matches(query: "BASE"), "expression match is case-insensitive")
        XCTAssertTrue(row.matches(query: "40"), "formatted value matches")
        XCTAssertFalse(row.matches(query: "height"))

        let failing = EditorViewModel.VariableRow(
            id: id, name: "width", expression: "missing + 1", value: 0,
            hasError: true, errorText: "Unknown or forward reference 'missing'")
        XCTAssertTrue(failing.matches(query: "unknown"), "error text matches")
        XCTAssertTrue(failing.matches(query: "missing + 1"))
        XCTAssertFalse(failing.matches(query: "40"))
    }

    /// Reveal routes each dependent kind to its native destination: features
    /// select in History, sketches open for editing, planes highlight in
    /// Items and variables drive the panel filter. Stale identities no-op.
    func testPanelRevealDependentNavigatesToEachSourceAndIgnoresStaleRows() async throws {
        let document = try await makeDocument()
        let feature = try box(document)
        let model = document.viewModel()
        XCTAssertEqual(model.createVariable(holding: "10", preferredName: "base"), "base")
        XCTAssertEqual(model.createVariable(holding: "base * 2", preferredName: "derived"), "derived")
        bind(document, feature: feature, expression: "base")

        let sketch = try run(document, op: "sketch.create", args: ["name": "Rod"])
        let sketchID = try XCTUnwrap(sketch["sketchID"] as? String)
        _ = try run(document, op: "sketch.addEntities", args: ["sketchID": sketchID,
            "entities": [["kind": "line", "a": [0, 0], "b": [30, 0]]]])
        let sketchRow = try XCTUnwrap(queryRows(document, "sketches")
            .first { ($0["id"] as? String) == sketchID })
        let entityID = try XCTUnwrap((sketchRow["entityRows"] as? [[String: Any]])?.first?["id"] as? String)
        let dimension = service(document).handle(action: "setSketchDimension", args: [
            "sketch_id": sketchID, "entity_id": entityID, "kind": "length", "expression": "base"])
        XCTAssertEqual(dimension["ok"] as? Bool, true, "\(dimension)")

        let bodyID = try XCTUnwrap(document.session.document.bodies.first?.id)
        let topFace = try XCTUnwrap(queryRows(document, "faces").first {
            ($0["bodyID"] as? String) == bodyID.raw.uuidString
                && (($0["normal"] as? [Double])?[1] ?? 0) > 0.99
        })
        let plane = service(document).handle(action: "datum.offsetPlane.create", args: [
            "body_id": bodyID.raw.uuidString,
            "face_index": try XCTUnwrap(topFace["index"]),
            "query_token": try XCTUnwrap(topFace["query_token"]),
            "expression": "base"])
        XCTAssertEqual(plane["ok"] as? Bool, true, "\(plane)")

        let base = try variable(document, named: "base")
        let rows = model.variableDependents(of: base.id)
        let featureRow = try XCTUnwrap(rows.first { $0.kind == .feature })
        let sketchRowTyped = try XCTUnwrap(rows.first { $0.kind == .sketchDimension })
        let planeRow = try XCTUnwrap(rows.first { $0.kind == .plane })
        let variableRow = try XCTUnwrap(rows.first { $0.kind == .variable })

        model.revealVariableDependent(featureRow)
        XCTAssertEqual(model.selectedHistoryFeatureIDs, [feature])
        XCTAssertEqual(model.selection, [bodyID])
        guard case .selected(bodyID) = model.mode else {
            return XCTFail("expected selected body mode, got \(model.mode)")
        }

        model.revealVariableDependent(sketchRowTyped)
        guard case .sketching = model.mode else {
            return XCTFail("expected sketch edit mode, got \(model.mode)")
        }
        XCTAssertEqual(model.activeSketch?.id.raw, sketchRowTyped.sketchID?.raw)

        model.revealVariableDependent(planeRow)
        XCTAssertEqual(model.selectedPlaneID?.raw.uuidString, plane["plane_id"] as? String)

        model.variablePanelSearchText = ""
        model.revealVariableDependent(variableRow)
        XCTAssertEqual(model.variablePanelSearchText, "derived")

        // Stale identities are no-ops.
        model.variablePanelSearchText = ""
        let stale = EditorViewModel.VariableDependentRow(
            dependency: .init(kind: .feature, variableID: nil, variableName: nil,
                              featureID: FeatureID(raw: UUID()), featureName: "Ghost",
                              parameter: "distance", unit: "mm", sketchID: nil, sketchName: nil,
                              dimensionID: nil, dimensionKind: nil, planeID: nil, formula: "base"))
        let selectionBefore = model.selection
        model.revealVariableDependent(stale)
        XCTAssertEqual(model.selection, selectionBefore)
        XCTAssertEqual(model.variablePanelSearchText, "")
    }
}
