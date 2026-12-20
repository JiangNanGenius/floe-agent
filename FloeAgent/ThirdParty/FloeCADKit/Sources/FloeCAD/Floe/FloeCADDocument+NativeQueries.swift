//
//  FloeCADDocument+NativeQueries.swift
//  FloeCADKit
//
//  Public read/check/export surface for the unified `cad.document` actions on
//  a native `.floecad` document: scoped queries over the real model graph,
//  handle location, structural checks and exact export bytes. Everything here
//  reads the live session graph (never a render image) and returns JSON-shaped
//  payloads through `CADCommandOutcome`, matching the rest of the facade.
//
//  SPDX-License-Identifier: MPL-2.0
//

import Foundation
import simd

public extension FloeCADDocument {

    /// Kernel build string (OCCT version) for capability discovery.
    static var kernelVersion: String { OCCTKernel.version }

    /// Public undo/redo availability for host tool discovery. The command
    /// stack itself stays private to the native session.
    var nativeCanUndo: Bool { session.undoStack.canUndo }
    var nativeCanRedo: Bool { session.undoStack.canRedo }

    /// The typed native operation vocabulary this build advertises as
    /// executable. Guaranteed-refusal operations are not part of this list.
    static var nativeOperationNames: [String] { AgentExec.opNames }

    /// Guaranteed-refusal operations that remain parseable for historical
    /// callers. Capability discovery reports them as unavailable instead of
    /// advertising them as executable, while the executor keeps returning the
    /// original stable refusal. `available` is a real JSON boolean.
    static var unavailableNativeOperations: [[String: Any]] {
        AgentExec.unavailableOps.map { $0.jsonObject }
    }

    // MARK: Query

    /// One native read scope. Scopes handled here are model scopes; the host
    /// composes `assembly`/`drawings` from their services (the services own
    /// those JSON blobs and their report semantics).
    func nativeQueryJSON(_ payload: [String: Any]) -> CADCommandOutcome {
        let scope = payload["scope"] as? String ?? "snapshot"
        let document = session.document
        let limit = min(max(payload["limit"] as? Int ?? 200, 1), 500)
        let offset = max(payload["offset"] as? Int ?? 0, 0)
        // Sketch/entity reads are independently pageable so a large drawing
        // never has to be assembled into one model-visible JSON object.
        let sketchOffset = max(payload["sketchOffset"] as? Int ?? 0, 0)
        let sketchLimit = min(max(payload["sketchLimit"] as? Int ?? Int.max, 1), 4_096)
        let entityOffset = max(payload["entityOffset"] as? Int ?? 0, 0)
        let entityLimit = min(max(payload["entityLimit"] as? Int ?? 512, 1), 512)
        let sketchFilter = (payload["sketchID"] as? String)
            .flatMap { UUID(uuidString: $0) }

        func gatedDiscovery(_ value: Any) -> Any {
            if let fields = value as? [String: Any] {
                var result: [String: Any] = [:]
                for (key, child) in fields {
                    if key == "actions" || key.hasSuffix("_action") || key.hasSuffix("_actions") { continue }
                    result[key] = key == "editable" ? false : gatedDiscovery(child)
                }
                return result
            }
            if let rows = value as? [Any] { return rows.map(gatedDiscovery) }
            return value
        }
        func ok(_ object: [String: Any]) -> CADCommandOutcome {
            guard let block = session.writeBlock else { return Self.jsonOutcome(status: 200, object: object) }
            var gated = gatedDiscovery(object) as? [String: Any] ?? object
            gated["write_block"] = ["code": block.code, "message": block.message]
            return Self.jsonOutcome(status: 200, object: gated)
        }
        func fail(_ code: String, _ message: String) -> CADCommandOutcome {
            Self.jsonOutcome(status: 400, object: ["ok": false, "error": code, "message": message])
        }
        func window<T>(_ rows: [T]) -> [T] {
            guard offset < rows.count else { return [] }
            return Array(rows[offset..<min(offset + limit, rows.count)])
        }

        switch scope {
        case "snapshot":
            return CADCommandOutcome(status: 200, payload: snapshotJSON(),
                                     errorCode: nil, message: nil)

        case "scene":
            return ok(["ok": true, "scope": scope, "summary": sceneSummaryJSON()])

        case "camera":
            // Read-only: the selected projection/framing a scene was authored
            // with, plus every saved view. Selecting or saving a view is an
            // ordinary document edit, never a query side effect.
            return ok(["ok": true, "scope": scope, "camera": cameraSummaryJSON()])

        case "bodies":
            let rows: [[String: Any]] = document.bodies.map { body in
                var row: [String: Any] = [
                    "id": body.id.raw.uuidString,
                    "name": body.name,
                    "hidden": body.isHidden,
                    "analyticBRep": body.brep != nil,
                    "openSurfaceBRep": body.surfaceBRep != nil,
                    "volumeApplicable": body.brep?.containsSolid == true || (body.brep == nil && body.surfaceBRep == nil),
                    "triangles": body.render.indices.count / 3,
                    "volumeMM3": MeasureKit.volume(of: body),
                    "edgeSegments": body.edges.segments.count / 2,
                ]
                if let bounds = MeasureKit.boundingBox(bodies: [body]) {
                    row["bounds"] = [Self.vector(bounds.min), Self.vector(bounds.max)]
                }
                if let brep = body.brep {
                    let faces = OCCTKernel.faceInfo(brep)
                    row["faceCount"] = faces.count
                    row["planarFaces"] = faces.filter { $0.signature?.kind == .planar }.count
                }
                let generation = CADGeometryQueryGeneration(
                    scope: "faces", bodyID: body.id.raw,
                    documentRevision: revision, changeCount: session.changeCount,
                    meshRevision: body.meshRevision)
                row["query_token"] = generation.token
                row["generation"] = generation.jsonObject
                if let material = body.material {
                    row["material"] = material.summaryJSON
                }
                if !body.materialFaceBindings.isEmpty {
                    let assessment = CADFaceMaterialResolver.assessGroups(in: body,
                        table: session.faceRangeTable(for: body), tableRevision: body.meshRevision)
                    let resolved = assessment.groups.map { group -> [String: Any] in
                        ["face_index": group.faceIndex,
                         "material_name": group.material.materialName ?? "Material",
                         "material_id": group.material.materialID ?? ""]
                    }
                    row["face_material_bindings"] = [
                        "count": body.materialFaceBindings.count,
                        "resolved": resolved,
                        "unresolved_count": assessment.issues.count,
                    ]
                }
                return row
            }
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows)])

        case "sketches":
            // Entity detail is what makes an existing hole edit addressable:
            // the cut profile's diameter lives on its circle, so a caller must
            // be able to read that circle's stable entity id and CURRENT radius
            // (then atomically edit it through parameters updateSketchEntity).
            // `entities` stays the historical COUNT for compatibility; the
            // typed rows are `entityRows`.
            var usedBySketch: [SketchID: [String]] = [:]
            for node in document.features.nodes {
                for sketchID in node.referencedSketchIDs {
                    usedBySketch[sketchID, default: []].append(node.id.raw.uuidString)
                }
            }
            let allSketches = document.sketches.filter {
                sketchFilter == nil || $0.id.raw == sketchFilter
            }
            let sketchStart = min(sketchOffset, allSketches.count)
            let sketchEnd = min(sketchStart + min(sketchLimit, allSketches.count - sketchStart), allSketches.count)
            let entityRowLimit = entityLimit
            let rows: [[String: Any]] = allSketches[sketchStart..<sketchEnd].map { sketch in
                let entityStart = min(entityOffset, sketch.entities.count)
                let entityEnd = min(entityStart + min(entityLimit, sketch.entities.count - entityStart), sketch.entities.count)
                let entityRows: [[String: Any]] = sketch.entities[entityStart..<entityEnd].map { entity in
                    var row: [String: Any] = [
                        "id": entity.id.uuidString,
                        "construction": sketch.constructionEntityIDs.contains(entity.id),
                    ]
                    switch entity {
                    case let .line(_, a, b):
                        row["kind"] = "line"
                        row["a"] = [a.x, a.y]
                        row["b"] = [b.x, b.y]
                        row["lengthMM"] = simd_length(b - a)
                        row["editable"] = true
                        row["update_action"] = "updateSketchEntity"
                        row["update_fields"] = ["a", "b"]
                    case let .rect(_, low, high):
                        row["kind"] = "rect"
                        row["min"] = [low.x, low.y]
                        row["max"] = [high.x, high.y]
                        row["widthMM"] = abs(high.x - low.x)
                        row["heightMM"] = abs(high.y - low.y)
                        row["editable"] = true
                        row["update_action"] = "updateSketchEntity"
                        row["update_fields"] = ["min", "max", "center", "width", "height"]
                    case let .circle(_, center, radius):
                        row["kind"] = "circle"
                        row["center"] = [center.x, center.y]
                        row["radius"] = radius
                        row["diameterMM"] = radius * 2
                        row["parameter"] = "radius"
                        row["editable"] = true
                        row["update_action"] = "updateSketchEntity"
                        row["update_fields"] = ["center", "radius", "diameter"]
                    case let .arc(_, center, radius, startAngle, endAngle):
                        row["kind"] = "arc"
                        row["center"] = [center.x, center.y]
                        row["radius"] = radius
                        row["diameterMM"] = radius * 2
                        row["startAngleRadians"] = startAngle
                        row["endAngleRadians"] = endAngle
                        row["startAngleDegrees"] = startAngle * 180 / .pi
                        row["endAngleDegrees"] = endAngle * 180 / .pi
                        row["sweepAngleDegrees"] = SketchEntity.arcSweep(
                            startAngle: startAngle, endAngle: endAngle) * 180 / .pi
                        row["editable"] = true
                        row["update_action"] = "updateSketchEntity"
                        row["update_fields"] = ["center", "radius", "diameter",
                                               "start_angle_deg", "end_angle_deg",
                                               "sweep_angle_deg"]
                    case let .ellipse(_, center, radiusX, radiusY, rotation):
                        row["kind"] = "ellipse"
                        row["center"] = [center.x, center.y]
                        row["radiusX"] = radiusX
                        row["radiusY"] = radiusY
                        row["rotationRadians"] = rotation
                        row["rotationDegrees"] = rotation * 180 / .pi
                        row["editable"] = true
                        row["update_action"] = "updateSketchEntity"
                        row["update_fields"] = ["center", "radius_x", "radius_y",
                                               "rotation_deg"]
                    case let .polygon(_, center, radius, sides, rotation):
                        row["kind"] = "polygon"
                        row["center"] = [center.x, center.y]
                        row["radius"] = radius
                        row["sides"] = sides
                        row["rotationRadians"] = rotation
                        row["rotationDegrees"] = rotation * 180 / .pi
                        // Polygon remains query-only; its side/rotation edit
                        // has not been promoted with the M01 evidence.
                        row["editable"] = false
                    case let .spline(_, points, closed):
                        row["kind"] = "spline"
                        row["closed"] = closed
                        row["pointCount"] = points.count
                        row["points"] = points.map { [$0.x, $0.y] }
                        row["point_identity"] = "zero-based index in points"
                        // A legacy/degenerate spline with fewer than two fit
                        // points cannot be meaningfully edited or solved.
                        if points.count >= 2 {
                            row["editable"] = true
                            row["update_action"] = "updateSketchEntity"
                            row["update_fields"] = ["points", "point_index", "point"]
                        } else {
                            row["editable"] = false
                        }
                    case let .exactCurve(_, definition):
                        row["kind"] = definition.sourceKind.rawValue
                        row["exactCurve"] = true
                        row["closed"] = definition.interval.periodic
                        row["interval"] = ["lower": definition.interval.lower,
                                           "upper": definition.interval.upper,
                                           "periodic": definition.interval.periodic]
                        row["derivedNormalOffset"] = definition.isDerivedNormalOffset
                        row["editable"] = false
                        if let data = try? JSONEncoder().encode(definition),
                           let object = try? JSONSerialization.jsonObject(with: data) {
                            row["definition"] = object
                        }
                    }
                    row["constraint_count"] = sketch.constraints.filter {
                        $0.refs.contains(where: { $0.entityID == entity.id })
                    }.count
                    row["dimension_ids"] = sketch.dimensions.filter {
                        $0.refs.contains(where: { $0.entityID == entity.id })
                    }.map { $0.id.uuidString }
                    // M05: a linked projection is source-driven — the row is
                    // honest that direct geometry edit is refused until the
                    // caller detaches (the detach action is advertised on the
                    // row), and reports the per-entity broken-reference state
                    // after a source change/delete.
                    if let reference = sketch.externalReference(forEntityID: entity.id) {
                        row["external"] = true
                        row["external_body_id"] = reference.source.body.bodyID.raw.uuidString
                        // Source-driven geometry: the typed geometry edit is
                        // refused until detached (the service answers
                        // `external_reference` otherwise) — the catalog only
                        // advertises what actually executes.
                        row["editable"] = false
                        row.removeValue(forKey: "update_action")
                        row.removeValue(forKey: "update_fields")
                        if let error = session.lastReferenceErrors[.external(sketch.id, entity.id)] {
                            row["external_status"] = "broken"
                            row["external_error"] = error.message
                        } else {
                            row["external_status"] = "linked"
                        }
                        if session.writeBlock == nil {
                            row["detach_action"] = "detachExternalReferences"
                        }
                    }
                    // Explicit one-entity deletion is discoverable from the row
                    // itself. Reference ownership (shared refs / pattern links)
                    // is enforced by the service, not by dropping the action.
                    row["delete_action"] = "deleteSketchEntity"
                    if let definition = try? SketchCurveDefinition(entity) {
                        row["exact_curve_editable"] = definition.canMaterializeInterval
                        row["curve_trim_action"] = definition.canMaterializeInterval ? ("trimSketchCurve" as Any) : NSNull()
                        row["curve_extend_action"] = definition.canMaterializeInterval && !definition.interval.periodic ? ("extendSketchCurve" as Any) : NSNull()
                        row["curve_offset_action"] = definition.canMaterializeInterval ? ("offsetSketchCurve" as Any) : NSNull()
                    }
                    if sketch.externalReference(forEntityID: entity.id) != nil {
                        row["exact_curve_editable"] = false
                        row["curve_trim_action"] = NSNull(); row["curve_extend_action"] = NSNull(); row["curve_offset_action"] = NSNull()
                    }
                    if sketch.curveOffsetLinks.contains(where: { $0.targetID == entity.id }) {
                        row["editable"] = false
                        row["update_action"] = NSNull(); row["delete_action"] = NSNull()
                        row["curve_trim_action"] = NSNull(); row["curve_extend_action"] = NSNull()
                    }
                    row["curve_offset_links"] = sketch.curveOffsetLinks.filter { $0.sourceID == entity.id || $0.targetID == entity.id }.map {
                        ["id": $0.id.uuidString, "source_id": $0.sourceID.uuidString, "target_id": $0.targetID.uuidString,
                         "distance_mm": $0.distance, "normal_convention": $0.convention,
                         "unlink_action": "unlinkSketchOffset"] as [String: Any]
                    }
                    return row
                }
                var row: [String: Any] = [
                    "id": sketch.id.raw.uuidString,
                    "name": sketch.name,
                    "hidden": sketch.isHidden,
                    "entities": sketch.entities.count,
                    "entityRows": entityRows,
                    "entityTotal": sketch.entities.count,
                    "entityOffset": entityStart,
                    "entityRowLimit": entityRowLimit,
                    "entityRowsTruncated": entityEnd < sketch.entities.count,
                    "entityRowsComplete": entityEnd >= sketch.entities.count,
                    "nextEntityOffset": entityEnd < sketch.entities.count ? entityEnd : NSNull(),
                    "constructionEntities": sketch.constructionEntityIDs.count,
                    "constraints": sketch.constraints.count,
                    "dimensions": sketch.dimensions.count,
                    "plane": [
                        "origin": Self.vector(sketch.plane.origin),
                        "xAxis": Self.vector(sketch.plane.xAxis),
                        "yAxis": Self.vector(sketch.plane.yAxis),
                        "normal": Self.vector(sketch.plane.normal),
                    ],
                    "planeNormal": Self.vector(sketch.plane.normal),
                ]
                row["support"] = CADDatumService.supportJSON(sketch)
                // M05: linked-projection summary at the sketch level, so the
                // model can tell "this sketch follows another body's edges"
                // without walking every entity row.
                if let references = sketch.externalReferences, !references.isEmpty {
                    row["externalReferences"] = references.count
                    let broken = references.filter {
                        session.lastReferenceErrors[.external(sketch.id, $0.entity)] != nil
                    }.count
                    row["externalBroken"] = broken
                    row["external_status"] = broken == 0 ? "linked" : "broken"
                }
                if session.writeBlock == nil {
                    row["set_support_action"] = "sketch.setSupport"
                    // M05 review (R2): the sketch row advertises the typed
                    // creation action; its inputs are the body rows from
                    // query kind=edges (index + query_token/midpoints).
                    row["project_edges_action"] = "projectExternalEdges"
                }
                if isReadOnly {
                    row["support_status"] = "read_only"
                    row["support_frame_status"] = "cached"
                    if project.hasOpaqueAssociations { row["support"] = ["kind": "unsupported", "semantics": "opaque"] }
                    else if var support = row["support"] as? [String: Any] {
                        support.removeValue(forKey: "clear_action"); row["support"] = support
                    }
                } else if let block = session.writeBlock {
                    row["support_status"] = block.code
                    row["support_frame_status"] = "cached"
                    if var support = row["support"] as? [String: Any] {
                        support.removeValue(forKey: "clear_action"); row["support"] = support
                    }
                } else if let error = session.lastReferenceErrors[.sketch(sketch.id)] {
                    row["support_status"] = "error"
                    row["support_error"] = error.message
                } else { row["support_status"] = sketch.support == nil ? "explicit" : "resolved" }
                if let featureIDs = usedBySketch[sketch.id] {
                    row["usedByFeatureIDs"] = featureIDs.sorted()
                }
                return row
            }
            return ok(["ok": true, "scope": scope, "total": allSketches.count,
                       "offset": sketchStart, "limit": sketchLimit,
                       "rows": rows, "sketchesComplete": sketchEnd >= allSketches.count,
                       "nextSketchOffset": sketchEnd < allSketches.count ? sketchEnd : NSNull(),
                       "revision": revision, "change_count": session.changeCount])

        case "planes":
            let rows = CADDatumService.planeRows(document: self)
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows),
                       "actions": session.writeBlock == nil ? CADDatumService.actions : [], "revision": revision, "change_count": session.changeCount])

        case "axes":
            // M08 associative construction axes: the persisted definition plus
            // its last resolved line, the current consumers (patterns, datum
            // points) and the exact update/delete actions.
            let rows = CADDatumService.axisRows(document: self)
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows),
                       "actions": session.writeBlock == nil ? CADDatumService.actions : [], "revision": revision, "change_count": session.changeCount])

        case "datumPoints":
            let rows = CADDatumService.datumPointRows(document: self)
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows),
                       "actions": session.writeBlock == nil ? CADDatumService.actions : [], "revision": revision, "change_count": session.changeCount])

        case "constraints":
            // Only rows with a real typed mutation carry `editable: true`:
            // the geometric constraints are read-only here, while a driving
            // dimension can be changed/removed through the parameter actions
            // this same service advertises.
            var rows: [[String: Any]] = []
            for sketch in document.sketches where sketchFilter == nil || sketch.id.raw == sketchFilter {
                let definition = SketchSolverBridge.definitionReport(sketch)
                let blame = definition.conflicting
                    ? SketchSolverBridge.conflictAttribution(sketch) : nil
                let sketchSolverState = !definition.converged ? "nonconverged"
                    : definition.conflicting ? "conflicting"
                    : !definition.unsupportedRelationIDs.isEmpty ? "unsupported" : "satisfied"
                func decorate(_ row: inout [String: Any], id: UUID, conflicted: Bool) {
                    row["sketch_solver_state"] = sketchSolverState
                    row["relation_state"] = definition.unsupportedRelationIDs.contains(id)
                        ? "unsupported" : conflicted ? "conflicting"
                        : !definition.converged ? "nonconverged" : "satisfied"
                    row["sketch_dof"] = definition.dof
                    row["sketch_fully_defined"] = definition.isFullyDefined
                }
                for constraint in sketch.constraints {
                    var row = Self.encodedObject(constraint) ?? ["kind": String(describing: constraint.kind)]
                    row["sketchID"] = sketch.id.raw.uuidString
                    row["sketchName"] = sketch.name
                    row["row_kind"] = "constraint"
                    row["editable"] = false
                    decorate(&row, id: constraint.id,
                             conflicted: blame?.constraintIDs.contains(constraint.id) == true)
                    rows.append(row)
                }
                for dimension in sketch.dimensions {
                    guard rows.count < 50_000 else {
                        return fail("constraint_budget",
                                    "This sketch exceeds the bounded 50,000 constraint/dimension read budget. "
                                    + "Measure a smaller sketch or page the model query by sketchID.")
                    }
                    var row = Self.encodedObject(dimension) ?? [:]
                    row["sketchID"] = sketch.id.raw.uuidString
                    row["sketchName"] = sketch.name
                    row["isDimension"] = true
                    row["row_kind"] = "dimension"
                    row["editable"] = true
                    row["update_action"] = "setSketchDimension"
                    row["remove_action"] = "removeSketchDimension"
                    row["unit"] = dimension.kind == .angle ? "deg" : "mm"
                    row["display_value"] = dimension.kind == .angle
                        ? dimension.value * 180 / .pi
                        : dimension.value
                    row["stored_unit"] = dimension.kind == .angle ? "rad" : "mm"
                    // The formula source is authored in the DISPLAY unit
                    // (degrees for an angle) while value is stored in the
                    // stored unit. Variable fan-out applies that conversion;
                    // expose both sides so a caller never conflates them.
                    row["formula"] = dimension.formula ?? NSNull()
                    row["formula_unit"] = dimension.kind == .angle ? "deg" : "mm"
                    row["formula_reference_names"] = dimension.formula.map {
                        ExpressionEvaluator.identifiers(in: $0).sorted()
                    } ?? []
                    decorate(&row, id: dimension.id,
                             conflicted: blame?.dimensionIDs.contains(dimension.id) == true)
                    rows.append(row)
                }
            }
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows),
                       "offset": offset, "limit": limit,
                       "complete": offset >= rows.count || offset + window(rows).count >= rows.count,
                       "editable_count": rows.filter { $0["editable"] as? Bool == true }.count,
                       "revision": revision, "change_count": session.changeCount])

        case "features":
            let rows: [[String: Any]] = document.features.nodes.map { node in
                var row = CADParameterService.describe(node, document: document)
                row["referencedSketches"] = node.referencedSketchIDs.map { $0.raw.uuidString }
                return row
            }
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows)])

        case "edges":
            let rows: [[String: Any]] = document.bodies.map { body in
                var row: [String: Any] = [
                    "bodyID": body.id.raw.uuidString,
                    "name": body.name,
                    "segments": body.edges.segments.count / 2,
                ]
                let generation = CADGeometryQueryGeneration(
                    scope: "edges", bodyID: body.id.raw,
                    documentRevision: revision, changeCount: session.changeCount,
                    meshRevision: body.meshRevision)
                row["query_token"] = generation.token
                row["generation"] = generation.jsonObject
                if let brep = body.brep {
                    let midpoints = OCCTKernel.edgeMidpoints(brep)
                    row["kernelEdges"] = midpoints.count
                    // M05 review (R2): the selected-edge projection identity
                    // path. Each row carries the curve classification, the
                    // exact endpoints and — while the applied rebuild's
                    // naming is fresh — the stable crease name a projection
                    // binds. `projectable` is honest: named + exactly
                    // straight + finite. A stale naming generation reports
                    // `naming_stale` instead of handing out unusable tokens.
                    let curves = OCCTKernel.edgeCurves(brep)
                    let namingFresh = session.lastNamingRevisions[body.id] == body.meshRevision
                        && !(session.lastKernelNames[body.id] ?? [:]).isEmpty
                    var names: [Int: EdgeName] = [:]
                    if namingFresh {
                        names = ElementNaming.edgeNames(
                            adjacency: OCCTKernel.edgeFaceAdjacency(brep),
                            names: session.lastKernelNames[body.id] ?? [:])
                    }
                    row["naming_stale"] = !namingFresh
                    row["edges"] = Array(midpoints.keys.sorted().prefix(512)).map { index in
                        var edgeRow: [String: Any] = [
                            "index": index,
                            "midpoint": Self.vector(midpoints[index] ?? .zero),
                        ]
                        if let curve = curves[index] {
                            edgeRow["curve"] = curve.isLine ? "line" : "curve"
                            edgeRow["endpoints"] = [Self.vector(curve.start),
                                                    Self.vector(curve.end)]
                            let finite = curve.start.x.isFinite && curve.start.y.isFinite
                                && curve.start.z.isFinite && curve.end.x.isFinite
                                && curve.end.y.isFinite && curve.end.z.isFinite
                            edgeRow["finite"] = finite
                            edgeRow["projectable"] = curve.isLine && finite
                                && names[index] != nil
                        } else {
                            edgeRow["curve"] = "degenerate"
                            edgeRow["projectable"] = false
                        }
                        if let name = names[index],
                           let data = try? JSONEncoder().encode(name),
                           let object = try? JSONSerialization.jsonObject(with: data) {
                            edgeRow["edge_name"] = object
                        }
                        return edgeRow
                    }
                }
                return row
            }
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows)])

        case "faces":
            var rows: [[String: Any]] = []
            let sourceBodyIDs = Set(document.bodies.filter {
                $0.brep != nil && session.lastNamingRevisions[$0.id] == $0.meshRevision
                    && !(session.lastKernelNames[$0.id] ?? [:]).isEmpty
            }.map(\.id))
            let sources = session.associativeSources(for: sourceBodyIDs)
            for body in document.bodies {
                guard let brep = body.brep else { continue }
                let generation = CADGeometryQueryGeneration(
                    scope: "faces", bodyID: body.id.raw,
                    documentRevision: revision, changeCount: session.changeCount,
                    meshRevision: body.meshRevision)
                let faces = OCCTKernel.faceInfo(brep)
                let planarIndices = Set(faces.filter { $0.signature?.kind == .planar }.map(\.index))
                var cylindricalIndices: Set<Int> = []
                for face in faces {
                    if case .cylindrical = face.signature?.kind { cylindricalIndices.insert(face.index) }
                }
                let descriptors = CADDatumService.sourceDescriptors(document: self, body: body,
                    planarIndices: planarIndices, cylindricalIndices: cylindricalIndices,
                    acquired: sources[body.id])
                for face in faces {
                    var row: [String: Any] = [
                        "bodyID": body.id.raw.uuidString,
                        "body": body.name,
                        "index": face.index,
                        "areaMM2": face.area,
                        "centroid": Self.vector(face.centroid),
                        "normal": Self.vector(face.normal),
                        "signature": face.signature.map { String(describing: $0) } ?? "unsupported_surface",
                    ]
                    // Typed surface identity for discovery. A cylindrical row's
                    // radiusMM is the actual kernel radius; pair it with the
                    // query_token below (a generation proof, never permission).
                    switch face.signature?.kind {
                    case .planar:
                        row["kind"] = "planar"
                    case let .cylindrical(radius):
                        row["kind"] = "cylindrical"
                        row["radiusMM"] = radius
                    case let .nativeSurface(type):
                        row["kind"] = "native_surface"
                        row["surfaceType"] = type
                    case nil:
                        row["kind"] = "other"
                        row["referenceable"] = false
                    }
                    row["signature_text"] = row["signature"]
                    row.merge(face.stableFaceJSON) { _, new in new }
                    row.merge(descriptors[face.index] ?? ["datum_source_supported": false]) { _, new in new }
                    row["face_index_space"] = "occt_kernel_1_based"
                    row["query_token"] = generation.token
                    row["generation"] = generation.jsonObject
                    rows.append(row)
                }
            }
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows)])

        case "variables":
            // Shared with the variable service, so a discovered id/action and
            // the executable add/edit/delete contract cannot disagree. Rows
            // carry the exact expression source, the resolved scalar, the unit
            // contract (variables are unitless scalars) and both directions of
            // the reference set deletion/rename must respect.
            let rows = CADParameterService.variableRows(in: document)
            return ok(["ok": true, "scope": scope, "total": rows.count, "rows": window(rows),
                       "revision": revision, "change_count": session.changeCount])

        case "materials":
            let library = CADMaterialLibraryCodec.decode(document.materialLibraryData)
            var applied: [String: Set<String>] = [:]
            for body in document.bodies {
                if let id = body.material?.materialID {
                    applied[id, default: []].insert(body.id.raw.uuidString)
                }
                for binding in body.materialFaceBindings {
                    if let id = binding.material.materialID {
                        applied[id, default: []].insert(body.id.raw.uuidString)
                    }
                }
            }
            let rows = library.entries.map { entry -> [String: Any] in
                var row = entry.summaryJSON
                row["applied_body_ids"] = (applied[entry.id.raw.uuidString] ?? []).sorted()
                return row
            }
            return ok(["ok": true, "scope": scope, "total": rows.count,
                       "schema_version": library.schemaVersion, "rows": window(rows)])

        case "detail":
            var detail: [String: Any] = [
                "ok": true,
                "scope": scope,
                "name": name,
                "revision": revision,
                "contentSHA256": contentSHA256,
                "bodies": document.bodies.count,
                "sketches": document.sketches.count,
                "planes": document.planes.count,
                "axes": document.axes.count,
                "datumPoints": document.datumPoints.count,
                "features": document.features.nodes.count,
                "variables": document.variables.count,
                "material_library_entries": CADMaterialLibraryCodec.decode(document.materialLibraryData).entries.count,
                "face_material_bindings": document.bodies.reduce(0) { $0 + $1.materialFaceBindings.count },
            ]
            if let rollback = document.features.rollbackIndex {
                detail["rollbackIndex"] = rollback
            }
            return ok(detail)

        case "measure":
            return nativeMeasureJSON(payload, offset: offset, limit: limit)

        case "check":
            return nativeCheckJSON(payload)

        default:
            return fail("unsupported_scope",
                        "Scope '\(scope)' is not served by the model query; use bodies, sketches, "
                        + "planes, axes, datumPoints, constraints, features, edges, faces, variables, "
                        + "materials, assembly, drawings, measure, check, detail or snapshot.")
        }
    }

    // MARK: Measure

    /// Deterministic measurements over the ACTUAL document graph. Body,
    /// point-distance and bounds requests share `measureJSON`; entity, angle,
    /// area and geometric check requests add the sketch-level exact values the
    /// UI reads. Nothing here consults a rendered image, selection or cache.
    func nativeMeasureJSON(_ payload: [String: Any], offset: Int, limit: Int) -> CADCommandOutcome {
        let document = session.document
        let kind = (payload["kind"] as? String ?? "body").lowercased()
        func fail(_ code: String, _ message: String) -> CADCommandOutcome {
            Self.jsonOutcome(status: 400,
                             object: ["ok": false, "error": code, "message": message])
        }
        func uuid(_ keys: [String]) -> UUID? {
            for key in keys {
                if let raw = payload[key] as? String, let value = UUID(uuidString: raw) { return value }
            }
            return nil
        }
        func sketch() -> Sketch? {
            guard let id = uuid(["sketchID", "sketch_id", "sketch"]) else { return nil }
            return document.sketches.first { $0.id.raw == id }
        }
        func number(_ value: Any?) -> Double? {
            guard let number = value as? NSNumber,
                  CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite else { return nil }
            return number.doubleValue
        }
        func point(_ value: [Double]) -> SIMD2<Double>? {
            guard value.count == 2, value.allSatisfy(\.isFinite) else { return nil }
            return SIMD2(value[0], value[1])
        }
        func polygonArea(_ points: [SIMD2<Double>]) -> Double {
            guard points.count >= 3 else { return 0 }
            var sum = 0.0
            for index in points.indices {
                let a = points[index], b = points[(index + 1) % points.count]
                sum += a.x * b.y - b.x * a.y
            }
            return abs(sum) / 2
        }
        func entityArea(_ entity: SketchEntity) -> Double? {
            switch entity {
            case let .circle(_, _, radius): return .pi * radius * radius
            case let .rect(_, low, high): return abs(high.x - low.x) * abs(high.y - low.y)
            case let .polygon(_, _, radius, sides, _):
                return 0.5 * Double(sides) * radius * radius * sin(2 * .pi / Double(sides))
            case let .ellipse(_, _, radiusX, radiusY, _): return .pi * radiusX * radiusY
            case let .spline(_, points, closed):
                return closed ? polygonArea(SketchEntity.splinePoints(points, closed: true)) : nil
            case let .exactCurve(_, definition):
                guard definition.interval.periodic else { return nil }
                return polygonArea((try? definition.tessellatedPoints()) ?? [])
            case .line, .arc: return nil
            }
        }
        func entityRow(_ entity: SketchEntity, sketch: Sketch) -> [String: Any] {
            var row: [String: Any] = [
                "kind": "entity",
                "sketchID": sketch.id.raw.uuidString,
                "entityID": entity.id.uuidString,
                "construction": sketch.constructionEntityIDs.contains(entity.id),
                "lengthMM": MeasureKit.length(of: entity),
            ]
            if let area = entityArea(entity) { row["areaMM2"] = area }
            switch entity {
            case let .line(_, a, b):
                row["entityKind"] = "line"
                row["start"] = [a.x, a.y]; row["end"] = [b.x, b.y]
                row["bounds"] = [[min(a.x, b.x), min(a.y, b.y)], [max(a.x, b.x), max(a.y, b.y)]]
            case let .rect(_, low, high):
                row["entityKind"] = "rect"
                row["min"] = [low.x, low.y]; row["max"] = [high.x, high.y]
                row["widthMM"] = abs(high.x - low.x); row["heightMM"] = abs(high.y - low.y)
                row["bounds"] = [[low.x, low.y], [high.x, high.y]]
            case let .circle(_, center, radius):
                row["entityKind"] = "circle"
                row["center"] = [center.x, center.y]; row["radiusMM"] = radius; row["diameterMM"] = radius * 2
                row["bounds"] = [[center.x - radius, center.y - radius], [center.x + radius, center.y + radius]]
            case let .arc(_, center, radius, startAngle, endAngle):
                row["entityKind"] = "arc"
                row["center"] = [center.x, center.y]; row["radiusMM"] = radius; row["diameterMM"] = radius * 2
                row["startAngleDegrees"] = startAngle * 180 / .pi
                row["endAngleDegrees"] = endAngle * 180 / .pi
                row["sweepAngleDegrees"] = SketchEntity.arcSweep(startAngle: startAngle, endAngle: endAngle) * 180 / .pi
                row["sectorAreaMM2"] = 0.5 * radius * radius
                    * SketchEntity.arcSweep(startAngle: startAngle, endAngle: endAngle)
            case let .ellipse(_, center, radiusX, radiusY, rotation):
                row["entityKind"] = "ellipse"
                row["center"] = [center.x, center.y]; row["radiusXMM"] = radiusX; row["radiusYMM"] = radiusY
                row["rotationDegrees"] = rotation * 180 / .pi
            case let .polygon(_, center, radius, sides, rotation):
                row["entityKind"] = "polygon"
                row["center"] = [center.x, center.y]; row["radiusMM"] = radius
                row["sides"] = sides; row["rotationDegrees"] = rotation * 180 / .pi
            case let .spline(_, points, closed):
                row["entityKind"] = "spline"
                row["closed"] = closed; row["pointCount"] = points.count
            case let .exactCurve(_, definition):
                row["entityKind"] = definition.sourceKind.rawValue
                row["closed"] = definition.interval.periodic
            }
            return row
        }

        switch kind {
        case "body", "distance", "bounds":
            return measureJSON(payload)
        case "check":
            return nativeCheckJSON(payload)
        case "entity":
            guard let sketch = sketch(),
                  let entityID = uuid(["entityID", "entity_id", "id"]),
                  let entity = sketch.entities.first(where: { $0.id == entityID }) else {
                return fail("unknown_entity",
                            "measure kind=entity needs sketchID and entityID from query kind=sketches.")
            }
            return Self.jsonOutcome(status: 200, object: {
                var object = entityRow(entity, sketch: sketch)
                object["ok"] = true
                return object
            }())
        case "angle":
            if let rows = payload["points"] as? [[Double]] {
                let values: [SIMD2<Double>]
                if rows.count == 3 {
                    guard let a = point(rows[0]), let b = point(rows[1]), let c = point(rows[2]) else {
                        return fail("bad_points", "points must be three finite [x,y] rows; the second is the vertex.")
                    }
                    values = [a, b, c]
                } else if rows.count == 2 {
                    guard let a = point(rows[0]), let b = point(rows[1]) else {
                        return fail("bad_points", "points must be two finite [x,y] rows.")
                    }
                    values = [a, .zero, b]
                } else {
                    return fail("bad_points", "points must be two [x,y] rows or three with the vertex second.")
                }
                let first = values[0] - values[1], second = values[2] - values[1]
                let lengths = simd_length(first) * simd_length(second)
                guard lengths > 1e-12 else { return fail("degenerate_angle", "The measured points are coincident.") }
                let cosine = min(max(simd_dot(first, second) / lengths, -1), 1)
                let degrees = acos(cosine) * 180 / .pi
                return Self.jsonOutcome(status: 200, object: [
                    "ok": true, "kind": "angle", "angleDegrees": degrees,
                    "acuteAngleDegrees": min(degrees, 180 - degrees),
                    "vertex": [values[1].x, values[1].y],
                ])
            }
            guard let sketch = sketch() else {
                return fail("missing_sketch", "measure kind=angle needs sketchID and entityIDs for two lines.")
            }
            let ids = (payload["entityIDs"] as? [String] ?? payload["entity_ids"] as? [String] ?? [])
                .compactMap { UUID(uuidString: $0) }
            guard ids.count == 2 else {
                return fail("bad_entities", "measure kind=angle needs two line entity IDs from query kind=sketches.")
            }
            let lines = ids.compactMap { id in
                sketch.entities.first { $0.id == id }
            }
            guard lines.count == 2 else { return fail("unknown_entity", "Both angle entities must exist in this sketch.") }
            func direction(_ entity: SketchEntity) -> SIMD2<Double>? {
                guard case let .line(_, a, b) = entity else { return nil }
                let value = b - a
                return simd_length(value) > 1e-12 ? value : nil
            }
            guard let first = direction(lines[0]), let second = direction(lines[1]) else {
                return fail("unsupported_entity", "measure kind=angle supports two line entities.")
            }
            let denominator = simd_length(first) * simd_length(second)
            let cosine = min(max(simd_dot(first, second) / denominator, -1), 1)
            let degrees = acos(cosine) * 180 / .pi
            return Self.jsonOutcome(status: 200, object: [
                "ok": true, "kind": "angle", "entityIDs": ids.map(\.uuidString),
                "angleDegrees": degrees, "acuteAngleDegrees": min(degrees, 180 - degrees),
            ])
        case "area":
            guard let sketch = sketch() else {
                return fail("missing_sketch", "measure kind=area needs sketchID from query kind=sketches.")
            }
            let selected = Set((payload["entityIDs"] as? [String]
                ?? payload["entity_ids"] as? [String] ?? []).compactMap { UUID(uuidString: $0) })
            let profiles = ProfileDetector.detectProfiles(in: sketch)
            guard profiles.count <= 512 else {
                return fail("area_too_large", "This sketch has more than 512 closed profiles; measure a selected profile.")
            }
            var rows: [[String: Any]] = []
            for profile in profiles {
                guard selected.isEmpty || selected.isSubset(of: profile.sourceEntityIDs)
                        || profile.sourceEntityIDs.isSubset(of: selected) else { continue }
                var row: [String: Any] = [
                    "centroid": [profile.centroid.x, profile.centroid.y],
                    "sourceEntityIDs": profile.sourceEntityIDs.map(\.uuidString).sorted(),
                ]
                // A single primitive has an exact area; a connected loop is
                // bounded by its current tessellated boundary, not a guessed
                // analytic shape. Report which one the caller received.
                if profile.sourceEntityIDs.count == 1,
                   let entityID = profile.sourceEntityIDs.first,
                   let entity = sketch.entities.first(where: { $0.id == entityID }),
                   let exact = entityArea(entity) {
                    row["areaMM2"] = exact
                    row["areaMethod"] = "exact_primitive"
                } else {
                    row["areaMM2"] = abs(profile.area)
                    row["areaMethod"] = "tessellated_boundary"
                }
                switch profile.kind {
                case .polygonal: row["profileKind"] = "polygonal"
                case let .circle(center, radius):
                    row["profileKind"] = "circle"
                    row["center"] = [center.x, center.y]; row["radiusMM"] = radius
                case let .ellipse(center, radiusX, radiusY, rotation):
                    row["profileKind"] = "ellipse"
                    row["center"] = [center.x, center.y]
                    row["radiusXMM"] = radiusX; row["radiusYMM"] = radiusY
                    row["rotationDegrees"] = rotation * 180 / .pi
                }
                rows.append(row)
            }
            guard !rows.isEmpty else {
                return fail("no_closed_profile",
                            "No closed profile in this sketch matches the requested entities. Select a closed boundary.")
            }
            let page = Array(rows[offset..<min(offset + limit, rows.count)])
            return Self.jsonOutcome(status: 200, object: [
                "ok": true, "kind": "area", "total": rows.count,
                "offset": offset, "limit": limit, "rows": page,
                "complete": offset + page.count >= rows.count,
            ])
        default:
            return fail("unsupported_measure",
                        "kind must be body, distance, bounds, entity, angle, area or check.")
        }
    }

    // MARK: Locate

    /// Locate one `body:<uuid>`, `face:<uuid>:<index>` or `edge:<uuid>:<index>`
    /// handle. Face/edge indices are the 1-based kernel indices the snapshot
    /// and History panels use.
    func nativeLocateJSON(_ payload: [String: Any]) -> CADCommandOutcome {
        let handle = (payload["handle"] as? String) ?? ""
        let parts = handle.split(separator: ":", maxSplits: 2).map(String.init)
        guard parts.count >= 2, let uuid = UUID(uuidString: parts[1]),
              let body = session.document.bodies.first(where: { $0.id.raw == uuid }) else {
            return Self.jsonOutcome(status: 404, object: [
                "ok": false, "error": "unknown_handle",
                "message": "No body matches '\(handle)'. Use body:<uuid>, face:<uuid>:<index> or edge:<uuid>:<index>.",
            ])
        }
        func ok(_ object: [String: Any]) -> CADCommandOutcome {
            Self.jsonOutcome(status: 200, object: object)
        }
        switch parts[0] {
        case "body":
            var object: [String: Any] = [
                "ok": true,
                "kind": "body",
                "bodyID": body.id.raw.uuidString,
                "name": body.name,
                "analyticBRep": body.brep != nil,
                "openSurfaceBRep": body.surfaceBRep != nil,
                "volumeApplicable": body.brep?.containsSolid == true || (body.brep == nil && body.surfaceBRep == nil),
                "volumeMM3": MeasureKit.volume(of: body),
                "triangles": body.render.indices.count / 3,
            ]
            if let bounds = MeasureKit.boundingBox(bodies: [body]) {
                object["bounds"] = [Self.vector(bounds.min), Self.vector(bounds.max)]
            }
            return ok(object)
        case "face":
            guard parts.count == 3, let index = Int(parts[2]), index >= 1, let brep = body.brep else {
                return Self.jsonOutcome(status: 400, object: ["ok": false, "error": "bad_handle",
                                                               "message": "A face handle is face:<uuid>:<1-based index>."])
            }
            let faces = OCCTKernel.faceInfo(brep)
            guard let face = faces.first(where: { $0.index == index }) else {
                return Self.jsonOutcome(status: 404, object: ["ok": false, "error": "unknown_face",
                                                               "message": "Body '\(body.name)' has no face \(index)."])
            }
            return ok(["ok": true, "kind": "face", "bodyID": body.id.raw.uuidString,
                       "index": face.index, "areaMM2": face.area,
                       "centroid": Self.vector(face.centroid), "normal": Self.vector(face.normal)])
        case "edge":
            guard parts.count == 3, let index = Int(parts[2]), index >= 1, let brep = body.brep else {
                return Self.jsonOutcome(status: 400, object: ["ok": false, "error": "bad_handle",
                                                               "message": "An edge handle is edge:<uuid>:<1-based index>."])
            }
            let midpoints = OCCTKernel.edgeMidpoints(brep)
            guard let midpoint = midpoints[index] else {
                return Self.jsonOutcome(status: 404, object: ["ok": false, "error": "unknown_edge",
                                                               "message": "Body '\(body.name)' has no kernel edge \(index)."])
            }
            return ok(["ok": true, "kind": "edge", "bodyID": body.id.raw.uuidString,
                       "index": index, "midpoint": Self.vector(midpoint)])
        default:
            return Self.jsonOutcome(status: 400, object: [
                "ok": false, "error": "bad_handle",
                "message": "Handle prefix must be body, face or edge.",
            ])
        }
    }

    // MARK: Check

    /// Structural model check: rebuild errors, empty meshes, non-finite
    /// vertices (bounded scan) and per-body topology counts. Deterministic and
    /// read-only; no rendered pixel is inspected.
    func nativeCheckJSON(_ payload: [String: Any]) -> CADCommandOutcome {
        let tolerance = payload["tolerance"] as? Double ?? 1e-3
        let document = session.document
        var issues: [[String: Any]] = []
        var bodyRows: [[String: Any]] = []
        for body in document.bodies {
            let triangles = body.render.indices.count / 3
            var row: [String: Any] = [
                "id": body.id.raw.uuidString,
                "name": body.name,
                "triangles": triangles,
                "analyticBRep": body.brep != nil,
                "openSurfaceBRep": body.surfaceBRep != nil,
            ]
            if triangles == 0 {
                issues.append(["kind": "empty_mesh", "bodyID": body.id.raw.uuidString, "body": body.name])
            }
            let vertexCount = body.render.positions.count
            var nonFinite = 0
            if vertexCount <= 200_000 {
                for position in body.render.positions where !(position.x.isFinite && position.y.isFinite && position.z.isFinite) {
                    nonFinite += 1
                }
            } else {
                row["nonFiniteScan"] = "skipped_large"
            }
            if nonFinite > 0 {
                row["nonFiniteVertices"] = nonFinite
                issues.append(["kind": "non_finite_vertices", "bodyID": body.id.raw.uuidString,
                               "body": body.name, "count": nonFinite])
            }
            bodyRows.append(row)
        }
        let evalErrors = session.lastEvalErrors.map { id, error -> [String: Any] in
            [
                "featureID": id.raw.uuidString,
                "feature": document.features.node(id)?.name ?? id.raw.uuidString,
                "error": String(describing: error),
            ]
        }
        if !evalErrors.isEmpty {
            for entry in evalErrors { issues.append(["kind": "feature_rebuild", "detail": entry]) }
        }
        let object: [String: Any] = [
            "ok": true,
            "model": [
                "bodies": bodyRows,
                "rebuildErrors": evalErrors,
                "unit": project.unitRaw ?? "mm",
                "toleranceMM": tolerance,
                "canUndo": session.undoStack.canUndo,
                "canRedo": session.undoStack.canRedo,
            ],
            "issues": issues,
            "issueCount": issues.count,
        ]
        return Self.jsonOutcome(status: 200, object: object)
    }

    // MARK: Import

    /// Import exact STEP bytes, IGES bytes, or mesh STL/OBJ as undoable body
    /// adds. IGES is read honestly: closed solids become exact `Body.brep`
    /// bodies while shells/faces become exact `Body.surfaceBRep` bodies —
    /// reported as surfaces, never as solids, and never flattened to a
    /// render-only mesh.
    func nativeImportData(_ data: Data,
                          format rawFormat: String,
                          fileName: String?,
                          unitScale: Double?,
                          limits: MeshImportLimits = .standard,
                          cancellation: (any MeshImportCancellationChecking)? = nil)
        -> CADCommandOutcome {
        let budget = MeshImportBudget(limits: limits, cancellation: cancellation,
                                      fileName: fileName ?? "import")
        if let block = session.writeBlock {
            return Self.jsonOutcome(status: 409, object: ["ok": false, "error": block.code,
                "message": block.message, "mutated": false])
        }
        guard !isClosed else {
            return Self.jsonOutcome(status: 409, object: ["ok": false, "error": "read_only",
                "message": "The CAD document is closed.", "mutated": false])
        }
        let format = rawFormat.lowercased()
        let baseName = (fileName?.trimmingCharacters(in: .whitespacesAndNewlines))
            .flatMap { $0.isEmpty ? nil : $0 } ?? "Imported"
        var imported: [(id: BodyID, name: String, analytic: Bool)] = []
        func fail(_ code: String, _ message: String) -> CADCommandOutcome {
            Self.jsonOutcome(status: 422, object: ["ok": false, "error": code, "message": message])
        }
        func fail(_ error: MeshImportError) -> CADCommandOutcome {
            switch error {
            case .cancelled:
                return fail("cancelled", "Import cancelled; nothing was imported.")
            case .overBudget(let detail):
                return fail("import_over_budget",
                            "The import exceeds the import budget: \(detail). Nothing was imported; "
                            + "the source and document are unchanged.")
            case .unsupportedFormat(let what):
                return fail("unsupported_format", "The \(what) format is not supported by this import.")
            case .empty:
                return fail("empty_mesh", "The file produced no triangle meshes; nothing was imported.")
            case .malformed(let what):
                return fail("mesh_parse_failed", "The file could not be parsed: \(what)")
            }
        }
        /// No mutation may be performed once the owner cancelled: STEP builds
        /// every body first and commits them together, so a cancel during
        /// tessellation (or between solids) leaves the document untouched.
        func cancelled() -> CADCommandOutcome {
            fail("cancelled", "Import cancelled; nothing was imported.")
        }
        do {
            try budget.checkCancellation()
        } catch let error as MeshImportError {
            return fail(error)
        } catch {
            return fail("cancelled", "Import cancelled; nothing was imported.")
        }
        switch format {
        case "step", "stp", "iges", "igs":
            // E31-R2: the STEP/IGES parse is one shared implementation with
            // `CADExactImportService`; the synchronous legacy entry keeps the
            // historical per-body undo granularity. The App/tool paths call
            // `parseOffMain` + `.singleStep` instead, so a user-facing import
            // never reads/tessellates on the MainActor.
            return CADExactImportService.importSync(
                data, format: format, fileName: fileName, unitScale: unitScale,
                limits: limits, cancellation: cancellation, to: self)
        case "stl", "obj":
            let render: RenderMesh
            do {
                if format == "stl" {
                    render = try STLImporter.importSTL(data, unitScale: unitScale ?? 1,
                                                       budget: budget)
                } else {
                    render = try OBJImporter.importSingleMesh(data, unitScale: unitScale ?? 1,
                                                              budget: budget)
                }
            } catch let error as MeshImportError {
                return fail(error)
            } catch {
                return fail("mesh_parse_failed",
                            "The \(format.uppercased()) mesh could not be parsed: \(error.localizedDescription)")
            }
            guard !render.indices.isEmpty else {
                return fail("empty_mesh", "The \(format.uppercased()) file produced no triangles.")
            }
            do { try budget.addPart(baseName); try budget.checkCancellation() }
            catch let error as MeshImportError { return fail(error) }
            catch { return cancelled() }
            var localDocument = session.document
            var body = Body(id: BodyID(),
                            name: localDocument.uniqueBodyName(base: baseName),
                            transform: .identity,
                            primitive: nil,
                            render: render,
                            revision: localDocument.nextRevision())
            body.euclid = EuclidBridge.euclidMesh(from: render)
            session.perform(AddBodyCommand(body: body, title: "Import \(body.name)"))
            imported.append((body.id, body.name, false))
        default:
            return fail("unsupported_format",
                        "Native import supports STEP (.step/.stp), IGES (.igs/.iges) "
                        + "and mesh STL/OBJ; got '\(format)'.")
        }
        return Self.jsonOutcome(status: 200, object: [
            "ok": true,
            "imported": imported.map { ["bodyID": $0.id.raw.uuidString, "name": $0.name, "analyticBRep": $0.analytic] },
            "count": imported.count,
            "mutated": true,
        ])
    }

    // MARK: Export

    /// The same native sketch writer used by the 2D editor. A standalone
    /// sketch is not an empty 3D engineering page and needs no B-rep body.
    /// Hosts keep their saved-identity and publication fences around this read.
    func nativeSketchDXFData(sketchID: UUID)
        -> Result<(data: Data, note: String), CADDocumentError> {
        nativeSketchDXFData(sketchID: sketchID, readableDraft: false)
    }

    /// A review copy may omit zero-length lines from legacy imports. Keep
    /// the source untouched and preserve the normal editor export otherwise.
    func nativeSketchDXFData(sketchID: UUID, readableDraft: Bool)
        -> Result<(data: Data, note: String), CADDocumentError> {
        guard !isClosed,
              let sketch = session.document.sketches.first(where: { $0.id.raw == sketchID }) else {
            return .failure(CADDocumentError(code: "sketch_not_found",
                message: "Choose an existing sketch ID from this original."))
        }
        let entities = readableDraft ? sketch.entities.filter { entity in
            if case let .line(_, a, b) = entity { return simd_length(b - a) > 1e-9 }
            return true
        } : sketch.entities
        guard !entities.isEmpty else {
            return .failure(CADDocumentError(code: "empty_sketch",
                message: "The selected sketch has no geometry to export."))
        }
        let bytes = Data(DXFKit.exportSketch(entities: entities, plane: sketch.plane).utf8)
        return .success((bytes, "Standalone 2D sketch (DXF, mm)"))
    }

    /// Exact/format export bytes for the native document. STEP writes exact
    /// closed solids only; IGES writes exact closed solids AND open surface
    /// bodies (`Body.surfaceBRep`); mesh-only bodies are skipped and reported
    /// in both cases. Mesh formats use the tessellation; drawing formats
    /// render real projected geometry for the requested page.
    ///
    /// This is the RAW writer. Callers that claim export completeness go
    /// through `nativePartExport`, which gates these bytes on a truthful
    /// coverage receipt.
    /// Async drawing front door; every OCCT projection is prepared off-main.
    /// Other writer formats keep their existing exchange/coverage contract.
    func nativeExportDataAsync(format rawFormat: String, pageID: UUID? = nil)
        async -> Result<(data: Data, note: String), CADDocumentError> {
        let format = rawFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["pdf", "svg", "dxf", "dwg", "png", "csv"].contains(format) else {
            return nativeExportData(format: rawFormat, pageID: pageID)
        }
        do {
            let resolvedID: UUID
            if let pageID { resolvedID = pageID }
            else if format == "png", let first = try CADDrawingSet.decode(from: session.document.drawingsData).pages.first {
                resolvedID = first.id
            } else {
                return .failure(CADDocumentError(code: "page_required", message: "Choose a drawing page to export."))
            }
            let data = try await CADDrawingService(document: self).exportDataAsync(pageID: resolvedID, format: format)
            return .success((data, "Projected drawing (\(format.uppercased()))"))
        } catch let error as CADDocumentError { return .failure(error) }
        catch { return .failure(CADDocumentError(code: "drawing_export_failed", message: error.localizedDescription)) }
    }

    func nativeExportData(format rawFormat: String,
                          pageID: UUID?) -> Result<(data: Data, note: String), CADDocumentError> {
        nativeExportData(format: rawFormat, pageID: pageID,
                         bodies: session.document.bodies)
    }

    /// The same writers over an explicit body set. `nativePartExport` passes
    /// exactly the bodies its receipt included; drawing-format calls ignore
    /// the supplied bodies and keep their own page-scoped path.
    internal func nativeExportData(format rawFormat: String,
                                   pageID: UUID?,
                                   bodies: [Body]) -> Result<(data: Data, note: String), CADDocumentError> {
        var format = rawFormat.lowercased()
        if format == "igs" { format = "iges" }
        func failure(_ code: String, _ message: String) -> Result<(data: Data, note: String), CADDocumentError> {
            .failure(CADDocumentError(code: code, message: message))
        }
        switch format {
        case "iges":
            switch IGESKit.export(bodies: bodies) {
            case .success(let data, let skipped):
                let note = skipped.isEmpty
                    ? "exact OCCT B-rep IGES (closed solids and open surfaces), \(bodies.count) body/bodies, millimetres; no history, PMI, materials or assembly metadata"
                    : "exact OCCT B-rep IGES; bodies without an exact B-rep skipped: \(skipped.joined(separator: ", "))"
                return .success((data, note))
            case .nothingAnalytic(let skipped):
                return failure("no_analytic_geometry",
                               "No exact B-rep body (closed solid or open surface) to export; "
                               + "mesh-only: \(skipped.joined(separator: ", ")). "
                               + "No mesh was substituted for an IGES export.")
            case .failed:
                return failure("iges_export_failed",
                               "The IGES writer refused the export; nothing was written.")
            }
        case "step":
            switch STEPKit.export(bodies: bodies) {
            case .success(let data, let skipped):
                let note = skipped.isEmpty
                    ? "exact OCCT B-rep STEP AP214, \(bodies.count) body/bodies"
                    : "exact OCCT B-rep STEP AP214; mesh-only bodies skipped: \(skipped.joined(separator: ", "))"
                return .success((data, note))
            case .nothingAnalytic(let skipped):
                return failure("no_analytic_geometry",
                               "No analytic B-rep body to export; mesh-only: \(skipped.joined(separator: ", ")). "
                               + "No mesh was substituted for a STEP export.")
            case .failed:
                return failure("step_export_failed", "The STEP writer refused the export; nothing was written.")
            }
        case "stl":
            return .success((STLExporter.binarySTL(bodies: bodies),
                             "binary STL tessellation (mesh representation)"))
        case "obj":
            guard let data = OBJExporter.obj(bodies: bodies).data(using: .utf8) else {
                return failure("encode_failed", "The OBJ writer produced no bytes.")
            }
            return .success((data, "Wavefront OBJ tessellation with UVs (mesh representation); "
                + OBJExporter.materialLimitationNote))
        case "obj_bundle":
            // A true self-contained OBJ appearance: model.obj + model.mtl +
            // relative texture resources in one ZIP. Face-material ranges use
            // the session's one prepared tables/revisions exactly like GLB, so
            // a stale table falls back and is reported instead of painting a
            // guessed range. The host still owns atomic promotion.
            let faceRanges = session.faceRangeTables(for: bodies)
            let report = OBJBundleExporter.export(
                bodies: bodies,
                faceTables: faceRanges.tables,
                faceTableRevisions: faceRanges.revisions)
            if let data = report.data, report.diagnostics.isEmpty {
                return .success((data, report.receipt?.noteText
                    ?? "OBJ bundle (ZIP) with materials and relative textures"))
            }
            guard let first = report.diagnostics.first else {
                return failure("obj_bundle_export_failed",
                               "The OBJ bundle writer produced no bytes; nothing was written.")
            }
            let details = report.diagnostics.prefix(4).map { diagnostic -> String in
                var text = "\(diagnostic.code): \(diagnostic.message)"
                if let bodyID = diagnostic.bodyID {
                    text += " (body \(bodyID.uuidString))"
                }
                if let slot = diagnostic.textureSlot {
                    text += " [texture \(slot.rawValue)]"
                }
                return text
            }.joined(separator: "; ")
            return failure(first.code, details)
        case "3mf":
            return .success((ThreeMFExporter.threeMF(bodies: bodies),
                             "3MF tessellation (mesh representation)"))
        case "glb":
            // Pass the session's prepared face tables (an applied rebuild's
            // table when current, otherwise one derived from the restored
            // render); the exporter uses them for resolved per-face materials
            // and reports stale/missing mappings in glTF extras instead of
            // silently painting the whole body.
            let faceRanges = session.faceRangeTables(for: bodies)
            return .success((GLBExporter.glb(bodies: bodies,
                                             faceTables: faceRanges.tables,
                                             faceTableRevisions: faceRanges.revisions),
                             "binary glTF tessellation with applied PBR/UV/textures (mesh representation)"))
        case "usdz":
            // The exporter reports WHY a body/material/resource could not be
            // packaged instead of returning nil. A material or texture refusal
            // is therefore surfaced with its real code (never disguised as
            // "USDZ unavailable"); only an actually unsupported platform keeps
            // the stable usdz_unavailable contract.
            let report = USDZExporter.export(bodies: bodies)
            if let data = report.data, report.diagnostics.isEmpty {
                return .success((data, "USDZ tessellation (presentation mesh)"))
            }
            if !USDZExporter.isSupported {
                return failure("usdz_unavailable",
                               "USDZ export is not available on this platform/build.")
            }
            guard let first = report.diagnostics.first else {
                return failure("usdz_export_failed",
                               "The USDZ writer produced no bytes; nothing was written.")
            }
            let details = report.diagnostics.prefix(4).map { diagnostic -> String in
                var text = "\(diagnostic.code): \(diagnostic.message)"
                if let bodyID = diagnostic.bodyID {
                    text += " (body \(bodyID.uuidString))"
                }
                if let slot = diagnostic.textureSlot {
                    text += " [texture \(slot.rawValue)]"
                }
                return text
            }.joined(separator: "; ")
            return failure(first.code, details)
        case "dwg":
            return failure("async_required", "Use asynchronous drawing export for DWG.")
        case "pdf", "svg", "dxf", "csv":
            guard let pageID else {
                return failure("page_required",
                               "A \(format.uppercased()) drawing export needs a drawing page id.")
            }
            do {
                let data = try CADDrawingService(document: self).exportData(pageID: pageID, format: format)
                let note = format == "csv"
                    ? "complete BOM table as UTF-8 CSV (RFC 4180), all rows and columns"
                    : "real projected 2D drawing geometry (\(format.uppercased()))"
                return .success((data, note))
            } catch let error as CADDocumentError {
                // Preserve the service's exact refusal (for example
                // `bom_output_incomplete` with actualRows/capacity/nextAction)
                // instead of flattening every drawing failure into one code.
                return .failure(error)
            } catch {
                return failure("drawing_export_failed",
                               "The \(format.uppercased()) drawing export failed: \(error.localizedDescription)")
            }
        case "png":
            // Canvas-presentable raster of the SAME real projected geometry
            // the vector exports use (offscreen CoreGraphics, never a live
            // viewport capture). Without an explicit page the first drawing
            // page of the set is used; an empty set asks the caller to create
            // a sheet first instead of inventing one.
            let set: CADDrawingSet
            do {
                set = try CADDrawingSet.decode(from: session.document.drawingsData)
            } catch {
                return failure("corrupt_drawings",
                               "The stored drawing set JSON could not be read; it was left untouched.")
            }
            let page = pageID.flatMap { id in set.pages.first(where: { $0.id == id }) }
                ?? set.pages.first
            guard let page else {
                return failure("no_drawing_page",
                               "The native document has no drawing page to rasterize yet; "
                               + "create one in the Drawings panel (Standard sheet) first.")
            }
            do {
                let data = try CADDrawingService(document: self).exportData(pageID: page.id, format: "png")
                return .success((data, "offscreen raster of the projected drawing page (PNG, 1024pt)"))
            } catch let error as CADDocumentError {
                return .failure(error)
            } catch {
                return failure("drawing_export_failed",
                               "The PNG drawing export failed: \(error.localizedDescription)")
            }
        default:
            return failure("unsupported_format",
                           "Native export supports step, iges, stl, obj, obj_bundle, 3mf, glb, usdz "
                           + "and drawing pdf/svg/dxf/csv/png.")
        }
    }

    // MARK: Helpers

    static func jsonOutcome(status: Int, object: [String: Any]) -> CADCommandOutcome {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data("{}".utf8)
        let error = object["error"] as? String
        let message = object["message"] as? String
        return CADCommandOutcome(status: status, payload: data, errorCode: error, message: message)
    }

    static func vector(_ value: SIMD3<Double>) -> [Double] {
        [value.x, value.y, value.z]
    }

    static func encodedObject<T: Encodable>(_ value: T) -> [String: Any]? {
        guard let data = try? JSONEncoder().encode(value),
              let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        return object
    }
}
