// SPDX-License-Identifier: MPL-2.0
//
//  CAD2DBatchEdit.swift
//  FloeCADKit
//
//  2D layer batch edits, selected-object batch edit, and batch parameter
//  preview/apply for the native iOS 2D CAD workbench.
//
//  Preview never mutates the document or Undo. Apply re-checks the edit
//  generation (CAS) and commits the whole batch — entity geometry, driving
//  dimensions, construction flags and every dependent feature rebuild — as
//  ONE native Undo step through `DocumentSession.performWithSketchRebuild`.
//  Solver conflicts or a newly broken rebuild leave the document untouched.
//

import Foundation
import simd

public nonisolated enum CAD2DBatchParameter: Codable, Equatable, Sendable {
    case radius(mm: Double)
    case diameter(mm: Double)
    case width(mm: Double)
    case height(mm: Double)
    case lineLength(mm: Double)
    case polygonSides(Int)
}

public nonisolated struct CAD2DBatchEditRequest: Sendable, Equatable {
    /// Target sketch (2D layer). Nil resolves to the active sketch, then the
    /// document's first sketch.
    public var sketchID: UUID?
    /// Explicitly selected objects. Empty selects every entity on the target
    /// sketch (or every entity on `sourceLayer` for an imported drawing).
    public var entityIDs: Set<UUID>
    /// Optional DXF/DWG source layer filter on an imported drawing sketch.
    public var sourceLayer: String?
    /// Optimistic concurrency fence captured when the preview was opened.
    public var expectedChangeCount: Int?
    /// Make Construction (`true`) / Make Regular (`false`).
    public var setConstruction: Bool?
    /// Delete the target entities and their owned constraints/dimensions.
    public var deleteEntities: Bool
    public var translateMM: SIMD2<Double>?
    public var rotateDegrees: Double?
    public var rotationPivot: SIMD2<Double>?
    public var scaleFactor: Double?
    public var scaleCenter: SIMD2<Double>?
    public var parameter: CAD2DBatchParameter?

    public init(sketchID: UUID? = nil, entityIDs: Set<UUID> = [],
                sourceLayer: String? = nil, expectedChangeCount: Int? = nil,
                setConstruction: Bool? = nil, deleteEntities: Bool = false,
                translateMM: SIMD2<Double>? = nil, rotateDegrees: Double? = nil,
                rotationPivot: SIMD2<Double>? = nil, scaleFactor: Double? = nil,
                scaleCenter: SIMD2<Double>? = nil,
                parameter: CAD2DBatchParameter? = nil) {
        self.sketchID = sketchID
        self.entityIDs = entityIDs
        self.sourceLayer = sourceLayer
        self.expectedChangeCount = expectedChangeCount
        self.setConstruction = setConstruction
        self.deleteEntities = deleteEntities
        self.translateMM = translateMM
        self.rotateDegrees = rotateDegrees
        self.rotationPivot = rotationPivot
        self.scaleFactor = scaleFactor
        self.scaleCenter = scaleCenter
        self.parameter = parameter
    }
}

public nonisolated struct CAD2DLayerBatchRequest: Sendable, Equatable {
    public var sketchIDs: Set<UUID>
    public var expectedChangeCount: Int?
    public var hidden: Bool?
    public var delete: Bool

    public init(sketchIDs: Set<UUID>, expectedChangeCount: Int? = nil,
                hidden: Bool? = nil, delete: Bool = false) {
        self.sketchIDs = sketchIDs
        self.expectedChangeCount = expectedChangeCount
        self.hidden = hidden
        self.delete = delete
    }
}

public nonisolated struct CAD2DBatchEntityChange: Identifiable, Equatable, Sendable {
    public var id: UUID { entityID }
    public var entityID: UUID
    public var kind: String
    public var before: String
    public var after: String
    public var skippedReason: String?

    public var isSkipped: Bool { skippedReason != nil }

    public init(entityID: UUID, kind: String, before: String, after: String,
                skippedReason: String? = nil) {
        self.entityID = entityID
        self.kind = kind
        self.before = before
        self.after = after
        self.skippedReason = skippedReason
    }
}

public nonisolated struct CAD2DBatchEditPreview: Sendable, Equatable {
    public var sketchID: UUID
    public var sketchName: String
    public var baseChangeCount: Int
    public var targetCount: Int
    public var changedCount: Int
    public var skippedCount: Int
    public var deletedEntityCount: Int
    public var removedDimensionCount: Int
    public var removedConstraintCount: Int
    public var updatedDimensionCount: Int
    public var dependentFeatureCount: Int
    public var changes: [CAD2DBatchEntityChange]
    public var issues: [String]
    public var associationIssuesAfter: [CADWorkbenchReferenceIssue]
    public var canApply: Bool
    public var summaryText: String

    public init(sketchID: UUID, sketchName: String, baseChangeCount: Int,
                targetCount: Int, changedCount: Int, skippedCount: Int,
                deletedEntityCount: Int, removedDimensionCount: Int,
                removedConstraintCount: Int, updatedDimensionCount: Int,
                dependentFeatureCount: Int, changes: [CAD2DBatchEntityChange],
                issues: [String], associationIssuesAfter: [CADWorkbenchReferenceIssue],
                canApply: Bool, summaryText: String) {
        self.sketchID = sketchID
        self.sketchName = sketchName
        self.baseChangeCount = baseChangeCount
        self.targetCount = targetCount
        self.changedCount = changedCount
        self.skippedCount = skippedCount
        self.deletedEntityCount = deletedEntityCount
        self.removedDimensionCount = removedDimensionCount
        self.removedConstraintCount = removedConstraintCount
        self.updatedDimensionCount = updatedDimensionCount
        self.dependentFeatureCount = dependentFeatureCount
        self.changes = changes
        self.issues = issues
        self.associationIssuesAfter = associationIssuesAfter
        self.canApply = canApply
        self.summaryText = summaryText
    }
}

public nonisolated enum CAD2DBatchEditError: Error, LocalizedError, Equatable, Sendable {
    case readOnly
    case stale
    case noSketch
    case noTargets
    case invalidInput(String)
    case refused(String)

    public var errorDescription: String? {
        switch self {
        case .readOnly:
            return CADStudioText.text(
                "当前图纸为只读或正在执行其他操作，无法批量编辑。",
                "This drawing is read-only or busy, so batch edit is unavailable.")
        case .stale:
            return CADStudioText.text(
                "图纸在预览后已更改，请重新预览后再应用。",
                "The drawing changed after this preview. Preview again before applying.")
        case .noSketch:
            return CADStudioText.text(
                "当前文档没有可编辑的 2D 草图。",
                "This document has no editable 2D sketch.")
        case .noTargets:
            return CADStudioText.text(
                "没有可批量编辑的目标图元或图层。",
                "No target entities or layers are available for batch edit.")
        case .invalidInput(let reason), .refused(let reason):
            return reason
        }
    }
}

struct CAD2DPreparedBatchEdit {
    var preview: CAD2DBatchEditPreview
    var command: DocumentCommand?
    var sketchID: SketchID
    var selectedAfter: Set<UUID>
    var title: String
}

@MainActor
public final class CAD2DBatchEditService {
    private let document: FloeCADDocument

    public init(document: FloeCADDocument) {
        self.document = document
    }

    /// Read-only preview. Never mutates the document, dirty state or Undo.
    public func preview(_ request: CAD2DBatchEditRequest) -> CAD2DBatchEditPreview {
        switch prepare(request) {
        case .success(let prepared):
            return prepared.preview
        case .failure(let error):
            let sketch = resolveSketch(request.sketchID)
            let count = document.session.changeCount
            return CAD2DBatchEditPreview(
                sketchID: sketch?.id.raw ?? UUID(),
                sketchName: sketch?.name ?? "—",
                baseChangeCount: count,
                targetCount: 0, changedCount: 0, skippedCount: 0,
                deletedEntityCount: 0, removedDimensionCount: 0,
                removedConstraintCount: 0, updatedDimensionCount: 0,
                dependentFeatureCount: 0, changes: [],
                issues: [error.localizedDescription],
                associationIssuesAfter: [],
                canApply: false,
                summaryText: error.localizedDescription ?? "")
        }
    }

    /// Commit one validated batch as ONE Undo step. Re-runs `prepare` against
    /// the live generation so a stale preview can never overwrite newer edits.
    @discardableResult
    public func apply(_ request: CAD2DBatchEditRequest) -> CADCommandOutcome {
        let prepared: CAD2DPreparedBatchEdit
        switch prepare(request) {
        case .success(let value): prepared = value
        case .failure(let error):
            return Self.failure(error)
        }
        guard prepared.preview.canApply, let command = prepared.command else {
            let reason = prepared.preview.issues.first
                ?? CADStudioText.text("批量编辑没有产生有效更改。",
                                      "The batch edit produced no applicable changes.")
            return Self.failure(.refused(reason))
        }
        if let expected = request.expectedChangeCount,
           expected != document.session.changeCount {
            return Self.failure(.stale)
        }

        let beforeErrors = document.session.lastEvalErrors
        let beforeChangeCount = document.session.changeCount
        let checkpoint = document.captureEditCheckpoint()
        guard document.session.performWithSketchRebuild(command, sketchID: prepared.sketchID) else {
            if document.session.changeCount != beforeChangeCount {
                document.restoreEditCheckpoint(checkpoint)
            }
            let detail = document.session.lastCurveEditFailure?.message
                ?? document.session.writeBlock?.message
                ?? CADStudioText.text("批量编辑未能提交，图纸保持不变。",
                                      "The batch edit could not be committed; the drawing is unchanged.")
            return Self.failure(.refused(detail))
        }
        if let failure = CADParameterService.rollbackBatchIfRebuildBroke(
            document: document, beforeErrors: beforeErrors,
            beforeChangeCount: beforeChangeCount, checkpoint: checkpoint) {
            return Self.failure(.refused(failure.message))
        }

        let model = document.viewModel()
        if model.activeSketch?.id == prepared.sketchID {
            model.selectedSketchEntityIDs = prepared.selectedAfter
        }
        var payload: [String: Any] = [
            "ok": true,
            "mutated": true,
            "sketch_id": prepared.sketchID.raw.uuidString,
            "changed_entities": prepared.preview.changedCount,
            "skipped_entities": prepared.preview.skippedCount,
            "updated_dimensions": prepared.preview.updatedDimensionCount,
            "removed_dimensions": prepared.preview.removedDimensionCount,
            "change_count": document.session.changeCount,
            "revision": document.revision,
            "can_undo": document.session.undoStack.canUndo,
            "undo_title": prepared.title,
            "summary": prepared.preview.summaryText,
        ]
        if !prepared.preview.issues.isEmpty {
            payload["warnings"] = prepared.preview.issues
        }
        return FloeCADDocument.jsonOutcome(status: 200, object: payload)
    }

    /// Batch show/hide or delete multiple 2D sketch layers in ONE Undo step.
    @discardableResult
    public func applyLayerBatch(_ request: CAD2DLayerBatchRequest) -> CADCommandOutcome {
        if let refusal = validateWritable(expected: request.expectedChangeCount) {
            return Self.failure(refusal)
        }
        guard !request.sketchIDs.isEmpty else { return Self.failure(.noTargets) }
        let live = document.session.document
        var commands: [DocumentCommand] = []
        var affected = 0
        if let hidden = request.hidden {
            for sketch in live.sketches where request.sketchIDs.contains(sketch.id.raw) {
                guard sketch.isHidden != hidden else { continue }
                commands.append(SetItemVisibilityCommand(item: .sketch(sketch.id), isHidden: hidden))
                affected += 1
            }
        }
        if request.delete {
            let targetSketchIDs = Set(request.sketchIDs.map { SketchID(raw: $0) })
            if let consumer = live.features.nodes.first(where: {
                !$0.referencedSketchIDs.isDisjoint(with: targetSketchIDs)
            }) {
                return Self.failure(.refused(CADStudioText.format(
                    "所选图层仍被特征“%@”引用，请先在历史记录中删除或调整该特征。",
                    "A selected layer is still consumed by feature “%@”; delete or adjust that feature in History first.",
                    consumer.name)))
            }
            for sketch in live.sketches where request.sketchIDs.contains(sketch.id.raw) {
                guard let command = DeleteSketchCommand(id: sketch.id, document: live) else { continue }
                commands.append(command)
                affected += 1
            }
        }
        guard !commands.isEmpty else {
            return Self.failure(.refused(CADStudioText.text(
                "所选图层已处于目标状态，无需更改。",
                "The selected layers are already in the requested state.")))
        }
        let title = request.delete
            ? CADStudioText.text("批量删除图层", "Batch Delete Layers")
            : CADStudioText.text("批量图层可见性", "Batch Layer Visibility")
        let needsAssociative = live.planes.contains(where: { $0.definition != nil })
            || live.sketches.contains(where: { $0.support != nil || $0.hasExternalReferences })
        if request.delete, needsAssociative {
            guard document.session.performAssociativeTransaction(commands, title: title) else {
                let detail = document.session.lastRebuildRejection.values.first?.message
                    ?? CADStudioText.text("删除图层会破坏关联特征，操作已取消。",
                                          "Deleting these layers would break associative features; nothing was changed.")
                return Self.failure(.refused(detail))
            }
        } else {
            let command = commands.count == 1 ? commands[0]
                : CompositeCommand(title: title, commands: commands)
            document.session.perform(command)
        }
        if request.delete {
            let model = document.viewModel()
            if let active = model.activeSketch, request.sketchIDs.contains(active.id.raw) {
                model.selectedSketchEntityIDs.removeAll()
            }
        }
        return FloeCADDocument.jsonOutcome(status: 200, object: [
            "ok": true,
            "mutated": true,
            "affected_layers": affected,
            "change_count": document.session.changeCount,
            "revision": document.revision,
            "can_undo": document.session.undoStack.canUndo,
            "undo_title": title,
        ])
    }

    // MARK: - Preparation (pure preview + command construction)

    func prepare(_ request: CAD2DBatchEditRequest) -> Result<CAD2DPreparedBatchEdit, CAD2DBatchEditError> {
        if let refusal = validateWritable(expected: request.expectedChangeCount) {
            return .failure(refusal)
        }
        guard let sketch = resolveSketch(request.sketchID) else { return .failure(.noSketch) }
        let targets = resolveTargets(request, in: sketch)
        guard !targets.isEmpty else { return .failure(.noTargets) }
        let targetIDs = Set(targets.map(\.id))
        let live = document.session.document
        let dependentFeatures = live.features.nodes.filter {
            !$0.referencedSketchIDs.isDisjoint(with: [sketch.id])
        }.count

        var issues: [String] = []
        var changes: [CAD2DBatchEntityChange] = []
        var commands: [DocumentCommand] = []
        var afterSketch = sketch
        var removedDimensions = 0
        var removedConstraints = 0
        var deletedCount = 0
        var updatedDimensions = 0
        var fatalIssue = false
        let title = CADStudioText.text("2D 批量编辑", "2D Batch Edit")

        if request.deleteEntities {
            let removal = RemoveSketchEntitiesCommand(ids: targetIDs, sketch: sketch)
            removal.apply(toSketch: &afterSketch)
            removedDimensions = removal.removedDimensions.count
            removedConstraints = removal.removedConstraints.count
            deletedCount = removal.removed.count
            for entity in targets {
                changes.append(CAD2DBatchEntityChange(
                    entityID: entity.id, kind: Self.kindName(entity),
                    before: Self.describe(entity),
                    after: CADStudioText.text("已删除", "Deleted")))
            }
            if !removal.removed.isEmpty { commands.append(removal) }
        } else {
            if let error = Self.validateInputs(request) {
                return .failure(.invalidInput(error))
            }
            let hasTransform = request.translateMM != nil || request.rotateDegrees != nil
                || request.scaleFactor != nil
            let centroid = Self.centroid(of: targets)
            let pivot = request.rotationPivot ?? centroid
            let scaleCenter = request.scaleCenter ?? centroid
            let angle = (request.rotateDegrees ?? 0) * .pi / 180
            let scale = request.scaleFactor ?? 1
            let translation = request.translateMM ?? .zero

            func mapPoint(_ p: SIMD2<Double>) -> SIMD2<Double> {
                var out = p
                if scale != 1 { out = scaleCenter + (out - scaleCenter) * scale }
                if angle != 0 {
                    let d = out - pivot
                    out = pivot + SIMD2(d.x * cos(angle) - d.y * sin(angle),
                                        d.x * sin(angle) + d.y * cos(angle))
                }
                return out + translation
            }

            var working = sketch
            var planned: [CADParameterService.BatchPlannedEdit] = []

            for entity in targets {
                var args: [String: Any] = [:]
                var skipReason: String?

                if hasTransform {
                    if sketch.externalReference(forEntityID: entity.id) != nil {
                        skipReason = CADStudioText.text(
                            "投影关联图元需先分离才能变换。",
                            "Detach this projected edge before transforming it.")
                    } else if let transformArgs = Self.transformArgs(
                        for: entity, mapPoint: mapPoint, angle: angle, scale: scale) {
                        for (key, value) in transformArgs { args[key] = value }
                    } else {
                        skipReason = CADStudioText.text(
                            "该图元类型不支持此批量变换（矩形仅支持 90° 整数倍旋转）。",
                            "This entity kind does not support this batch transform (rectangles require a multiple of 90°).")
                    }
                }

                if skipReason == nil, let parameter = request.parameter {
                    if case .polygonSides = parameter {
                        if case .polygon = entity {
                            // Handled together with the transform below.
                        } else {
                            skipReason = CADStudioText.text(
                                "边数仅适用于多边形。",
                                "Side count applies only to polygons.")
                        }
                    } else if let parameterArgs = Self.parameterArgs(for: entity, parameter: parameter) {
                        for (key, value) in parameterArgs { args[key] = value }
                    } else {
                        skipReason = Self.parameterSkipReason(parameter)
                    }
                }

                if let skipReason {
                    issues.append("\(Self.kindName(entity)) \(entity.id.uuidString.prefix(8)): \(skipReason)")
                    changes.append(CAD2DBatchEntityChange(
                        entityID: entity.id, kind: Self.kindName(entity),
                        before: Self.describe(entity), after: Self.describe(entity),
                        skippedReason: skipReason))
                    continue
                }

                if case let .polygon(id, center, radius, oldSides, rotation) = entity {
                    let newCenter = mapPoint(center)
                    let newRadius = radius * scale
                    let newRotation = rotation + angle
                    let newSides: Int
                    if case .polygonSides(let sides)? = request.parameter {
                        newSides = sides
                    } else {
                        newSides = oldSides
                    }
                    let changed = simd_distance(newCenter, center) > 1e-9
                        || abs(newRadius - radius) > 1e-9
                        || abs(newRotation - rotation) > 1e-9
                        || newSides != oldSides
                    guard changed else { continue }
                    let locked = working.constraints.contains { constraint in
                        constraint.kind == .fixed
                            && constraint.refs.contains { $0.entityID == id }
                    }
                    if locked {
                        let reason = CADStudioText.text(
                            "多边形已被固定约束锁定，请先移除锁定。",
                            "This polygon is locked by a fixed constraint; remove the Lock first.")
                        issues.append("Polygon \(id.uuidString.prefix(8)): \(reason)")
                        changes.append(CAD2DBatchEntityChange(
                            entityID: id, kind: Self.kindName(entity),
                            before: Self.describe(entity), after: Self.describe(entity),
                            skippedReason: reason))
                        continue
                    }
                    let after = SketchEntity.polygon(
                        id: id, center: newCenter, radius: newRadius,
                        sides: newSides, rotation: newRotation)
                    var dimUpdates: [(before: SketchDimension, after: SketchDimension)] = []
                    for dimension in working.dimensions
                    where dimension.formula == nil
                        && dimension.refs.contains(where: { $0.entityID == id }) {
                        var next = dimension
                        if next.kind == .radius { next.value = newRadius }
                        else if next.kind == .diameter { next.value = newRadius * 2 }
                        else { continue }
                        next.formula = nil
                        next.displayExpression = nil
                        if next != dimension { dimUpdates.append((dimension, next)) }
                    }
                    let held: [ConstraintRef] = [.init(entityID: id, role: .whole)]
                    planned.append(CADParameterService.BatchPlannedEdit(
                        before: entity, after: after, heldRefs: held,
                        heldSplinePointIndices: [], dimensionUpdates: dimUpdates,
                        title: title))
                    if let index = working.entities.firstIndex(where: { $0.id == id }) {
                        working.entities[index] = after
                    }
                    for (oldDim, newDim) in dimUpdates {
                        if let di = working.dimensions.firstIndex(where: { $0.id == oldDim.id }) {
                            working.dimensions[di] = newDim
                        }
                    }
                    continue
                }

                guard !args.isEmpty else {
                    if request.setConstruction == nil {
                        skipReason = CADStudioText.text("无需更改。", "No change needed.")
                        changes.append(CAD2DBatchEntityChange(
                            entityID: entity.id, kind: Self.kindName(entity),
                            before: Self.describe(entity), after: Self.describe(entity),
                            skippedReason: skipReason))
                    }
                    continue
                }

                switch CADParameterService.planBatchEntityEdit(entity, args: args, in: working) {
                case .success(let plan):
                    if let index = working.entities.firstIndex(where: { $0.id == entity.id }) {
                        working.entities[index] = plan.after
                    }
                    for (oldDim, newDim) in plan.dimensionUpdates {
                        if let di = working.dimensions.firstIndex(where: { $0.id == oldDim.id }) {
                            working.dimensions[di] = newDim
                        }
                    }
                    planned.append(plan)
                case .failure(let failure):
                    issues.append("\(Self.kindName(entity)) \(entity.id.uuidString.prefix(8)): \(failure.message)")
                    changes.append(CAD2DBatchEntityChange(
                        entityID: entity.id, kind: Self.kindName(entity),
                        before: Self.describe(entity), after: Self.describe(entity),
                        skippedReason: failure.message))
                }
            }

            if !planned.isEmpty {
                switch CADParameterService.solveBatchSketch(sketch, edits: planned) {
                case .failure(let failure):
                    issues.insert(failure.message, at: 0)
                    fatalIssue = true
                case .success(let solved):
                    afterSketch = solved
                    let beforeByID = Dictionary(sketch.entities.map { ($0.id, $0) },
                                                uniquingKeysWith: { first, _ in first })
                    var movedBefore: [SketchEntity] = []
                    var movedAfter: [SketchEntity] = []
                    for after in solved.entities {
                        guard let before = beforeByID[after.id], before != after else { continue }
                        movedBefore.append(before)
                        movedAfter.append(after)
                        let wasSkipped = changes.contains { $0.entityID == after.id && $0.isSkipped }
                        if !wasSkipped {
                            changes.append(CAD2DBatchEntityChange(
                                entityID: after.id, kind: Self.kindName(after),
                                before: Self.describe(before), after: Self.describe(after)))
                        }
                    }
                    if !movedBefore.isEmpty {
                        commands.append(UpdateSketchEntitiesCommand(
                            title: title, sketchID: sketch.id,
                            before: movedBefore, after: movedAfter))
                    }
                    let beforeDims = Dictionary(sketch.dimensions.map { ($0.id, $0) },
                                                uniquingKeysWith: { first, _ in first })
                    for afterDim in solved.dimensions {
                        guard let beforeDim = beforeDims[afterDim.id], beforeDim != afterDim else { continue }
                        commands.append(UpdateSketchDimensionCommand(
                            sketchID: sketch.id, before: beforeDim, after: afterDim))
                        updatedDimensions += 1
                    }
                }
            }
        }

        if !fatalIssue, let flag = request.setConstruction {
            let construction = SetConstructionCommand(
                sketchID: sketch.id, entityIDs: targetIDs,
                isConstruction: flag, sketch: afterSketch)
            if !construction.changedIDs.isEmpty {
                commands.append(construction)
                for id in construction.changedIDs {
                    if let entity = afterSketch.entities.first(where: { $0.id == id }),
                       !changes.contains(where: { $0.entityID == id && !$0.isSkipped }) {
                        changes.append(CAD2DBatchEntityChange(
                            entityID: id, kind: Self.kindName(entity),
                            before: Self.describe(entity),
                            after: flag
                                ? CADStudioText.text("已设为构造线", "Set as construction")
                                : CADStudioText.text("已设为普通图元", "Set as regular")))
                    }
                }
            }
        }

        let changedIDs = Set(changes.filter { !$0.isSkipped }.map(\.entityID))
        let skippedCount = changes.filter(\.isSkipped).count
        let changedCount = changedIDs.count
        let canApply = !fatalIssue && !commands.isEmpty && changedCount > 0
        let associationReport = document.inspectWorkbenchReferences(
            replacing: fatalIssue ? nil : afterSketch)
        let summary = Self.summary(
            changed: changedCount, skipped: skippedCount, deleted: deletedCount,
            updatedDimensions: updatedDimensions, removedDimensions: removedDimensions,
            dependentFeatures: dependentFeatures)

        let command: DocumentCommand?
        if commands.isEmpty {
            command = nil
        } else if commands.count == 1 {
            command = commands[0]
        } else {
            command = CompositeCommand(title: title, commands: commands)
        }
        let selectedAfter = request.deleteEntities
            ? Set<UUID>()
            : targetIDs.intersection(afterSketch.entities.map(\.id))
        return .success(CAD2DPreparedBatchEdit(
            preview: CAD2DBatchEditPreview(
                sketchID: sketch.id.raw, sketchName: sketch.name,
                baseChangeCount: document.session.changeCount,
                targetCount: targets.count, changedCount: changedCount,
                skippedCount: skippedCount, deletedEntityCount: deletedCount,
                removedDimensionCount: removedDimensions,
                removedConstraintCount: removedConstraints,
                updatedDimensionCount: updatedDimensions,
                dependentFeatureCount: dependentFeatures,
                changes: changes, issues: issues,
                associationIssuesAfter: associationReport.issues,
                canApply: canApply, summaryText: summary),
            command: command, sketchID: sketch.id,
            selectedAfter: selectedAfter, title: title))
    }

    // MARK: - Target & input helpers

    private func validateWritable(expected: Int?) -> CAD2DBatchEditError? {
        guard !document.isClosed, !document.isReadOnly,
              document.session.writeBlock == nil else { return .readOnly }
        if let expected, expected != document.session.changeCount { return .stale }
        return nil
    }

    private func resolveSketch(_ id: UUID?) -> Sketch? {
        let sketches = document.session.document.sketches
        if let id { return sketches.first { $0.id.raw == id } }
        if let active = document.viewModel().activeSketch { return active }
        return sketches.first
    }

    private func resolveTargets(_ request: CAD2DBatchEditRequest,
                                in sketch: Sketch) -> [SketchEntity] {
        if !request.entityIDs.isEmpty {
            return sketch.entities.filter { request.entityIDs.contains($0.id) }
        }
        if let layer = request.sourceLayer {
            return Self.entities(onLayer: layer, in: sketch)
        }
        return sketch.entities
    }

    /// Exact index mapping for an unmodified imported drawing sketch; if the
    /// sketch was structurally edited after import, match surviving entities
    /// against the placement-projected source curves rather than guessing.
    static func entities(onLayer layer: String, in sketch: Sketch) -> [SketchEntity] {
        guard let source = sketch.drawingSource else { return [] }
        let snapshot = source.snapshot
        if snapshot.curves.count == sketch.entities.count {
            let selected = Set(snapshot.curves.enumerated().compactMap { index, curve in
                curve.layer == layer ? sketch.entities[index].id : nil
            })
            return sketch.entities.filter { selected.contains($0.id) }
        }
        guard let placement = source.placement,
              let expected = try? placement.entities(snapshot: snapshot),
              expected.count == snapshot.curves.count else { return [] }
        let wanted = snapshot.curves.enumerated().compactMap { index, curve -> SketchEntity? in
            guard curve.layer == layer else { return nil }
            let target = expected[index]
            return sketch.entities.first(where: { sameGeometry($0, target) })
        }
        var seen = Set<UUID>()
        return wanted.filter { seen.insert($0.id).inserted }
    }

    private static func sameGeometry(_ lhs: SketchEntity, _ rhs: SketchEntity) -> Bool {
        func close(_ a: Double, _ b: Double) -> Bool { abs(a - b) <= 1e-6 }
        func pt(_ a: SIMD2<Double>, _ b: SIMD2<Double>) -> Bool {
            close(a.x, b.x) && close(a.y, b.y)
        }
        switch (lhs, rhs) {
        case let (.line(_, a1, b1), .line(_, a2, b2)):
            return (pt(a1, a2) && pt(b1, b2)) || (pt(a1, b2) && pt(b1, a2))
        case let (.circle(_, c1, r1), .circle(_, c2, r2)):
            return pt(c1, c2) && close(r1, r2)
        case let (.arc(_, c1, r1, s1, e1), .arc(_, c2, r2, s2, e2)):
            return pt(c1, c2) && close(r1, r2) && close(s1, s2) && close(e1, e2)
        case let (.spline(_, p1, cl1), .spline(_, p2, cl2)):
            return cl1 == cl2 && p1.count == p2.count && zip(p1, p2).allSatisfy(pt)
        default:
            return false
        }
    }

    private static func validateInputs(_ request: CAD2DBatchEditRequest) -> String? {
        if let t = request.translateMM, !t.x.isFinite || !t.y.isFinite {
            return CADStudioText.text("平移量必须是有限数值。",
                                      "Translation must be finite.")
        }
        if let r = request.rotateDegrees, !r.isFinite {
            return CADStudioText.text("旋转角度必须是有限数值。",
                                      "Rotation must be finite.")
        }
        if let p = request.rotationPivot, !p.x.isFinite || !p.y.isFinite {
            return CADStudioText.text("旋转中心必须是有限坐标。",
                                      "Rotation pivot must be finite.")
        }
        if let s = request.scaleFactor, !s.isFinite || s <= 0 {
            return CADStudioText.text("缩放比例必须是大于 0 的有限数值。",
                                      "Scale factor must be a positive finite value.")
        }
        if let c = request.scaleCenter, !c.x.isFinite || !c.y.isFinite {
            return CADStudioText.text("缩放中心必须是有限坐标。",
                                      "Scale center must be finite.")
        }
        switch request.parameter {
        case .radius(let mm), .diameter(let mm), .width(let mm),
             .height(let mm), .lineLength(let mm):
            guard mm.isFinite, mm > 1e-6 else {
                return CADStudioText.text("参数必须是大于 0 的有限毫米值。",
                                          "Parameter must be a finite value greater than 0 mm.")
            }
        case .polygonSides(let sides):
            guard (3...128).contains(sides) else {
                return CADStudioText.text("多边形边数必须在 3 到 128 之间。",
                                          "Polygon side count must be between 3 and 128.")
            }
        case nil:
            break
        }
        return nil
    }

    private static func transformArgs(
        for entity: SketchEntity,
        mapPoint: (SIMD2<Double>) -> SIMD2<Double>,
        angle: Double, scale: Double
    ) -> [String: Any]? {
        func pair(_ p: SIMD2<Double>) -> [Double] { [p.x, p.y] }
        switch entity {
        case let .line(_, a, b):
            return ["a": pair(mapPoint(a)), "b": pair(mapPoint(b))]
        case let .rect(_, lo, hi):
            let quarterTurns = angle / (.pi / 2)
            let rounded = quarterTurns.rounded()
            guard abs(quarterTurns - rounded) <= 1e-9 else { return nil }
            let center = mapPoint((lo + hi) / 2)
            var width = abs(hi.x - lo.x) * scale
            var height = abs(hi.y - lo.y) * scale
            if Int(abs(rounded)) % 2 == 1 { swap(&width, &height) }
            guard width > 1e-9, height > 1e-9 else { return nil }
            return ["center": pair(center), "width": width, "height": height]
        case let .circle(_, center, radius):
            return ["center": pair(mapPoint(center)), "radius": radius * scale]
        case let .arc(_, center, radius, startAngle, endAngle):
            let start = (startAngle + angle) * 180 / .pi
            let end = (endAngle + angle) * 180 / .pi
            return ["center": pair(mapPoint(center)), "radius": radius * scale,
                    "start_angle_deg": start, "end_angle_deg": end]
        case let .ellipse(_, center, rx, ry, rotation):
            return ["center": pair(mapPoint(center)), "radius_x": rx * scale,
                    "radius_y": ry * scale,
                    "rotation_deg": (rotation + angle) * 180 / .pi]
        case let .polygon(_, center, radius, _, rotation):
            let moved = mapPoint(center)
            return ["center": [moved.x, moved.y], "radius": radius * scale,
                    "rotation": (rotation + angle) * 180 / .pi]
        case let .spline(_, points, _):
            return ["points": points.map { pair(mapPoint($0)) }]
        case .exactCurve:
            return nil
        }
    }

    private static func parameterArgs(
        for entity: SketchEntity, parameter: CAD2DBatchParameter
    ) -> [String: Any]? {
        switch (parameter, entity) {
        case let (.radius(mm), .circle(_, _, radius)), let (.radius(mm), .arc(_, _, radius, _, _)):
            return abs(radius - mm) > 1e-9 ? ["radius": mm] : nil
        case let (.diameter(mm), .circle(_, _, radius)), let (.diameter(mm), .arc(_, _, radius, _, _)):
            return abs(radius * 2 - mm) > 1e-9 ? ["diameter": mm] : nil
        case let (.width(mm), .rect(_, lo, hi)):
            return abs(abs(hi.x - lo.x) - mm) > 1e-9 ? ["width": mm] : nil
        case let (.height(mm), .rect(_, lo, hi)):
            return abs(abs(hi.y - lo.y) - mm) > 1e-9 ? ["height": mm] : nil
        case let (.lineLength(mm), .line(_, a, b)):
            let delta = b - a
            let length = simd_length(delta)
            guard length > 1e-9, abs(length - mm) > 1e-9 else { return nil }
            let end = a + delta / length * mm
            return ["a": [a.x, a.y], "b": [end.x, end.y]]
        default:
            return nil
        }
    }

    private static func parameterSkipReason(_ parameter: CAD2DBatchParameter) -> String {
        switch parameter {
        case .radius, .diameter:
            return CADStudioText.text("半径/直径仅适用于圆或圆弧。",
                                      "Radius/diameter applies only to circles and arcs.")
        case .width, .height:
            return CADStudioText.text("宽度/高度仅适用于矩形。",
                                      "Width/height applies only to rectangles.")
        case .lineLength:
            return CADStudioText.text("长度仅适用于直线。",
                                      "Length applies only to lines.")
        case .polygonSides:
            return CADStudioText.text("边数仅适用于多边形。",
                                      "Side count applies only to polygons.")
        }
    }

    static func centroid(of entities: [SketchEntity]) -> SIMD2<Double> {
        guard !entities.isEmpty else { return .zero }
        return entities.reduce(SIMD2<Double>.zero) {
            $0 + EditorViewModel.entityCenter($1)
        } / Double(entities.count)
    }

    static func kindName(_ entity: SketchEntity) -> String {
        switch entity {
        case .line: return "Line"
        case .rect: return "Rectangle"
        case .circle: return "Circle"
        case .arc: return "Arc"
        case .ellipse: return "Ellipse"
        case .polygon: return "Polygon"
        case .spline: return "Spline"
        case .exactCurve: return "Exact Curve"
        }
    }

    static func describe(_ entity: SketchEntity) -> String {
        func n(_ value: Double) -> String {
            abs(value - value.rounded()) < 1e-6
                ? String(Int(value.rounded()))
                : String(format: "%.3f", value)
        }
        func pt(_ p: SIMD2<Double>) -> String { "(\(n(p.x)), \(n(p.y)))" }
        switch entity {
        case let .line(_, a, b):
            return "\(pt(a)) → \(pt(b)) · L=\(n(simd_length(b - a))) mm"
        case let .rect(_, lo, hi):
            return "\(n(abs(hi.x - lo.x))) × \(n(abs(hi.y - lo.y))) mm"
        case let .circle(_, c, r):
            return "\(pt(c)) · R=\(n(r)) mm"
        case let .arc(_, c, r, sa, ea):
            let sweep = SketchEntity.arcSweep(startAngle: sa, endAngle: ea) * 180 / .pi
            return "\(pt(c)) · R=\(n(r)) mm · \(n(sweep))°"
        case let .ellipse(_, c, rx, ry, rot):
            return "\(pt(c)) · \(n(rx))×\(n(ry)) mm · \(n(rot * 180 / .pi))°"
        case let .polygon(_, c, r, sides, _):
            return "\(pt(c)) · R=\(n(r)) mm · \(sides) sides"
        case let .spline(_, points, closed):
            return "\(points.count) pts\(closed ? " · closed" : "")"
        case .exactCurve:
            return "Exact"
        }
    }

    private static func summary(changed: Int, skipped: Int, deleted: Int,
                                updatedDimensions: Int, removedDimensions: Int,
                                dependentFeatures: Int) -> String {
        var parts = [CADStudioText.text("将更改 \(changed) 个图元", "\(changed) entity(ies) changed")]
        if deleted > 0 {
            parts.append(CADStudioText.text("删除 \(deleted) 个", "\(deleted) deleted"))
        }
        if skipped > 0 {
            parts.append(CADStudioText.text("跳过 \(skipped) 个", "\(skipped) skipped"))
        }
        if updatedDimensions > 0 {
            parts.append(CADStudioText.text("更新 \(updatedDimensions) 个尺寸",
                                            "\(updatedDimensions) dimension(s) updated"))
        }
        if removedDimensions > 0 {
            parts.append(CADStudioText.text("移除 \(removedDimensions) 个关联尺寸",
                                            "\(removedDimensions) dimension(s) removed"))
        }
        if dependentFeatures > 0 {
            parts.append(CADStudioText.text("重建 \(dependentFeatures) 个关联特征",
                                            "\(dependentFeatures) dependent feature(s) rebuilt"))
        }
        return parts.joined(separator: " · ")
    }

    private static func failure(_ error: CAD2DBatchEditError) -> CADCommandOutcome {
        let code: String
        let status: Int
        switch error {
        case .readOnly: code = "read_only"; status = 409
        case .stale: code = "concurrent_edit"; status = 409
        case .noSketch: code = "no_sketch"; status = 404
        case .noTargets: code = "no_targets"; status = 400
        case .invalidInput: code = "invalid_input"; status = 400
        case .refused: code = "batch_refused"; status = 409
        }
        return FloeCADDocument.jsonOutcome(status: status, object: [
            "ok": false, "mutated": false, "error": code,
            "message": error.localizedDescription ?? code,
        ])
    }
}

@MainActor
public extension FloeCADDocument {
    /// Preview a 2D layer / selected-object / batch-parameter edit without
    /// mutating the document or Undo history.
    func preview2DBatchEdit(_ request: CAD2DBatchEditRequest) -> CAD2DBatchEditPreview {
        CAD2DBatchEditService(document: self).preview(request)
    }

    /// Apply a 2D batch edit as ONE Undo step (CAS-fenced by
    /// `request.expectedChangeCount` when supplied).
    @discardableResult
    func apply2DBatchEdit(_ request: CAD2DBatchEditRequest) -> CADCommandOutcome {
        CAD2DBatchEditService(document: self).apply(request)
    }

    /// Show, hide or delete multiple 2D sketch layers as ONE Undo step.
    @discardableResult
    func apply2DLayerBatch(_ request: CAD2DLayerBatchRequest) -> CADCommandOutcome {
        CAD2DBatchEditService(document: self).applyLayerBatch(request)
    }
}
