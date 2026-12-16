// SPDX-License-Identifier: MPL-2.0
//
//  CADWorkbenchReferenceCheck.swift
//  FloeCADKit
//
//  Read-only assembly reference and 2D dimension-association checks shared by
//  the Versions panel (snapshot / pre-restore verification) and the 2D batch
//  editor (pre/after association checks). Everything here is pure value work
//  over verified package records or a live in-memory snapshot; it never writes,
//  saves or mutates Undo.
//

import Foundation
import simd

/// Bilingual workbench copy for Studio CAD surfaces whose strings are newer
/// than the host's `Localizable.xcstrings`. Uses the host's resolved language
/// (including its in-App override) via the localized Done marker, matching
/// `CAD2DDraftingText`.
nonisolated enum CADStudioText {
    static func text(_ zh: String, _ en: String) -> String {
        let marker = FloeCADStrings.text("cad.ui.common.done", "Done")
        let chinese = marker.unicodeScalars.contains { (0x3400...0x9FFF).contains(Int($0.value)) }
        return chinese ? zh : en
    }

    /// Specifier-aware bilingual format using the shared `FloeCADStrings`
    /// formatter (the inline key is intentionally absent from host catalogs).
    static func format(_ zh: String, _ en: String, _ arguments: Any...) -> String {
        FloeCADStrings.formatTemplate(text(zh, en), arguments: arguments)
    }
}

public nonisolated enum CADReferenceSeverity: String, Codable, Sendable, Equatable {
    case error
    case warning
}

public nonisolated enum CADReferenceDomain: String, Codable, Sendable, Equatable {
    case assembly
    case sketch
    case drawing
}

public nonisolated struct CADWorkbenchReferenceIssue: Codable, Sendable, Equatable, Identifiable {
    public var id: String { "\(domain.rawValue):\(kind):\(identifier)" }
    public var severity: CADReferenceSeverity
    public var domain: CADReferenceDomain
    public var kind: String
    public var identifier: String
    public var name: String
    public var message: String

    public init(severity: CADReferenceSeverity, domain: CADReferenceDomain,
                kind: String, identifier: String, name: String, message: String) {
        self.severity = severity
        self.domain = domain
        self.kind = kind
        self.identifier = identifier
        self.name = name
        self.message = message
    }
}

public nonisolated struct CADWorkbenchReferenceReport: Codable, Sendable, Equatable {
    public var issues: [CADWorkbenchReferenceIssue] = []
    public var bodyCount = 0
    public var sketchCount = 0
    public var sketchDimensionCount = 0
    public var drawingDimensionCount = 0
    public var partReferenceCount = 0
    public var occurrenceCount = 0

    public var errorCount: Int { issues.filter { $0.severity == .error }.count }
    public var warningCount: Int { issues.filter { $0.severity == .warning }.count }
    public var isHealthy: Bool { errorCount == 0 }
    public var assemblyIssueCount: Int { issues.filter { $0.domain == .assembly }.count }
    public var dimensionIssueCount: Int { issues.filter { $0.kind.contains("dimension") }.count }

    public var summaryText: String {
        if issues.isEmpty {
            return CADStudioText.text(
                "未发现装配引用或尺寸关联问题。",
                "No assembly reference or dimension association issues found.")
        }
        if errorCount > 0 {
            return CADStudioText.text(
                "发现 \(errorCount) 个错误、\(warningCount) 个警告。",
                "\(errorCount) error(s), \(warningCount) warning(s) found.")
        }
        return CADStudioText.text(
            "发现 \(warningCount) 个需要注意的警告。",
            "\(warningCount) warning(s) need attention.")
    }
}

public nonisolated enum CADWorkbenchReferenceInspector {
    static func inspect(document: CADDocumentRecord,
                        blobs: [String: Data]) -> CADWorkbenchReferenceReport {
        var report = CADWorkbenchReferenceReport()
        report.bodyCount = document.bodies.count
        report.sketchCount = document.sketches.count

        let bodyIDs = Set(document.bodies.map(\.bodyID))
        let bodiesByID = Dictionary(document.bodies.map { ($0.bodyID, $0) },
                                    uniquingKeysWith: { first, _ in first })
        let planeIDs = Set(document.planes.map(\.blobID))
        let axisIDs = Set(document.axes.map(\.blobID))
        let sketchIDs = Set(document.sketches.map(\.blobID))

        var sketches: [UUID: Sketch] = [:]
        for record in document.sketches {
            guard let sketch = try? JSONDecoder().decode(Sketch.self, from: record.data) else {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .sketch, kind: "sketch_decode_failed",
                    identifier: record.blobID.uuidString, name: "Sketch",
                    message: CADStudioText.text(
                        "草图记录无法解码，尺寸关联无法验证。",
                        "A sketch record could not be decoded; its dimensions cannot be verified.")))
                continue
            }
            sketches[sketch.id.raw] = sketch
        }

        var assembly: CADAssembly?
        if let raw = document.assembly, !raw.isEmpty {
            assembly = (try? CADAssembly.decode(from: raw)) ?? nil
            if assembly == nil {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .assembly, kind: "assembly_decode_failed",
                    identifier: "assembly", name: "Assembly",
                    message: CADStudioText.text(
                        "装配记录无法解码，装配引用无法验证。",
                        "The assembly record could not be decoded; part references cannot be verified.")))
            }
        }

        if let assembly {
            inspectAssembly(assembly, bodyIDs: bodyIDs, bodiesByID: bodiesByID,
                            planeIDs: planeIDs, axisIDs: axisIDs, blobs: blobs,
                            into: &report)
        }
        for sketch in sketches.values {
            inspectSketch(sketch, bodyIDs: bodyIDs, planeIDs: planeIDs,
                          sketchIDs: sketchIDs, into: &report)
        }
        if let raw = document.drawings, !raw.isEmpty {
            if let set = try? CADDrawingSet.decode(from: raw) {
                inspectDrawings(set, bodyIDs: bodyIDs, sketchIDs: sketchIDs,
                                sketches: sketches, assembly: assembly, into: &report)
            } else {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .drawing, kind: "drawing_decode_failed",
                    identifier: "drawings", name: "Drawings",
                    message: CADStudioText.text(
                        "工程图记录无法解码，图纸尺寸关联无法验证。",
                        "The drawing record could not be decoded; drawing dimensions cannot be verified.")))
            }
        }

        report.issues.sort { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity == .error }
            if lhs.domain != rhs.domain { return lhs.domain.rawValue < rhs.domain.rawValue }
            if lhs.kind != rhs.kind { return lhs.kind < rhs.kind }
            return lhs.identifier < rhs.identifier
        }
        return report
    }

    // MARK: - Assembly

    private static func inspectAssembly(
        _ assembly: CADAssembly, bodyIDs: Set<UUID>,
        bodiesByID: [UUID: CADBodyRecord], planeIDs: Set<UUID>, axisIDs: Set<UUID>,
        blobs: [String: Data], into report: inout CADWorkbenchReferenceReport
    ) {
        report.partReferenceCount = assembly.partReferences.count
        let occurrences = assembly.occurrences(includeHidden: true)
        report.occurrenceCount = occurrences.count
        let occurrenceIDs = Set(occurrences.map(\.instance.id))

        for issue in assembly.integrityIssues(documentBodyIDs: bodyIDs) {
            let severity: CADReferenceSeverity = switch issue.kind {
            case "duplicate_part_metadata", "subassembly_body_placeholder": .warning
            default: .error
            }
            report.issues.append(CADWorkbenchReferenceIssue(
                severity: severity, domain: .assembly, kind: issue.kind,
                identifier: issue.referenceID?.uuidString ?? issue.instanceID?.uuidString ?? issue.id.uuidString,
                name: "Assembly",
                message: issue.message))
        }

        for reference in assembly.partReferences {
            let staged = bodiesByID[reference.stagedBodyID]
            if reference.missingReason != nil {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .assembly, kind: "reference_missing",
                    identifier: reference.id.uuidString, name: reference.name,
                    message: CADStudioText.format(
                        "参考零件“%@”的来源缺失：%@",
                        "Part reference “%@” has a missing source: %@",
                        reference.name, reference.missingReason ?? "")))
            }
            if let staged {
                let mesh = staged.meshBlob.flatMap { blobs[$0] }.flatMap { try? MeshBlob.decode($0) }
                let transform = try? JSONDecoder().decode(Transform3D.self, from: staged.transform)
                if let mesh, let transform {
                    let actual = CADAssemblyGeometryDigest.digest(transform: transform, mesh: mesh)
                    if actual != reference.stagedGeometryHash {
                        report.issues.append(CADWorkbenchReferenceIssue(
                            severity: .warning, domain: .assembly, kind: "staged_geometry_changed",
                            identifier: reference.id.uuidString, name: reference.name,
                            message: CADStudioText.format(
                                "参考零件“%@”的本地缓存几何与固定来源摘要不一致，恢复或更新前请核对。",
                                "Part reference “%@” has staged geometry that differs from its pinned source digest; review before restoring or updating.",
                                reference.name)))
                    }
                }
            }
            if reference.hasAvailableUpdate {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .warning, domain: .assembly, kind: "reference_update_available",
                    identifier: reference.id.uuidString, name: reference.name,
                    message: CADStudioText.format(
                        "参考零件“%@”有新版本可用（当前固定修订 %d）。",
                        "Part reference “%@” has a newer source revision available (pinned at %d).",
                        reference.name, reference.sourceRevision)))
            }
        }

        for occurrence in occurrences {
            let instance = occurrence.instance
            guard !instance.isSubassembly else { continue }
            let effective = instance.copiedBodyID ?? instance.bodyID
            if !bodyIDs.contains(effective) {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .assembly, kind: "missing_instance_body",
                    identifier: instance.id.uuidString,
                    name: occurrence.pathNames.joined(separator: " / "),
                    message: CADStudioText.format(
                        "装配实例“%@”引用的主体 %@ 不存在。",
                        "Assembly instance “%@” references missing body %@.",
                        instance.name, effective.uuidString)))
            }
        }

        for scoped in assembly.constraintsWithScope() {
            let constraint = scoped.constraint
            if !occurrenceIDs.contains(constraint.instanceA)
                || (constraint.instanceB.map { !occurrenceIDs.contains($0) } ?? false) {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .assembly, kind: "missing_constraint_target",
                    identifier: constraint.id.uuidString, name: "Constraint",
                    message: CADStudioText.text(
                        "装配约束引用的实例已不存在。",
                        "An assembly constraint targets an instance that no longer exists.")))
            }
            if let failure = constraint.referenceFailure, !failure.isEmpty {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .warning, domain: .assembly, kind: "constraint_reference_failure",
                    identifier: constraint.id.uuidString, name: "Constraint",
                    message: failure))
            }
            for binding in [constraint.bindingA, constraint.bindingB].compactMap({ $0 }) {
                if !binding.supported {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .warning, domain: .assembly, kind: "unsupported_geometry_binding",
                        identifier: constraint.id.uuidString, name: "Constraint",
                        message: CADStudioText.text(
                            "装配约束包含不受支持的几何绑定版本。",
                            "An assembly constraint carries an unsupported geometry binding.")))
                }
                if !bodyIDs.contains(binding.bodyID) {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .error, domain: .assembly, kind: "missing_binding_body",
                        identifier: constraint.id.uuidString, name: "Constraint",
                        message: CADStudioText.text(
                            "装配约束的几何绑定引用了不存在的主体。",
                            "An assembly constraint geometry binding references a missing body.")))
                }
                if let planeID = binding.planeID, !planeIDs.contains(planeID) {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .error, domain: .assembly, kind: "missing_binding_plane",
                        identifier: constraint.id.uuidString, name: "Constraint",
                        message: CADStudioText.text(
                            "装配约束的几何绑定引用了不存在的基准面。",
                            "An assembly constraint geometry binding references a missing plane.")))
                }
                if let axisID = binding.axisID, !axisIDs.contains(axisID) {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .error, domain: .assembly, kind: "missing_binding_axis",
                        identifier: constraint.id.uuidString, name: "Constraint",
                        message: CADStudioText.text(
                            "装配约束的几何绑定引用了不存在的基准轴。",
                            "An assembly constraint geometry binding references a missing axis.")))
                }
            }
        }
    }

    // MARK: - 2D sketch dimensions and associations

    private static func inspectSketch(
        _ sketch: Sketch, bodyIDs: Set<UUID>, planeIDs: Set<UUID>,
        sketchIDs: Set<UUID>, into report: inout CADWorkbenchReferenceReport
    ) {
        if let support = sketch.support {
            switch support.source {
            case .sketch(let id) where !sketchIDs.contains(id.raw):
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .sketch, kind: "missing_sketch_support",
                    identifier: sketch.id.raw.uuidString, name: sketch.name,
                    message: CADStudioText.format(
                        "草图“%@”依附的源草图已不存在。",
                        "Sketch “%@” is supported by a source sketch that no longer exists.",
                        sketch.name)))
            case .construction(let id) where !planeIDs.contains(id.raw):
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .sketch, kind: "missing_plane_support",
                    identifier: sketch.id.raw.uuidString, name: sketch.name,
                    message: CADStudioText.format(
                        "草图“%@”依附的基准面已不存在。",
                        "Sketch “%@” is supported by a construction plane that no longer exists.",
                        sketch.name)))
            default:
                break
            }
        }

        let entities = Dictionary(sketch.entities.map { ($0.id, $0) },
                                  uniquingKeysWith: { first, _ in first })
        for reference in sketch.externalReferences ?? [] {
            if entities[reference.entity] == nil {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .sketch, kind: "external_reference_missing_entity",
                    identifier: reference.entity.uuidString, name: sketch.name,
                    message: CADStudioText.format(
                        "草图“%@”的投影关联指向已删除的图元。",
                        "Sketch “%@” has an external projection bound to a deleted entity.",
                        sketch.name)))
            }
            if !bodyIDs.contains(reference.sourceVersion.bodyID.raw) {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .sketch, kind: "missing_external_source_body",
                    identifier: reference.entity.uuidString, name: sketch.name,
                    message: CADStudioText.format(
                        "草图“%@”的投影边源主体已不存在。",
                        "Sketch “%@” has a projected edge whose source body no longer exists.",
                        sketch.name)))
            }
        }

        for constraint in sketch.constraints {
            for ref in constraint.refs {
                guard let entity = entities[ref.entityID] else {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .error, domain: .sketch, kind: "constraint_dangling",
                        identifier: constraint.id.uuidString, name: sketch.name,
                        message: CADStudioText.format(
                            "草图“%@”的约束 %@ 引用了已删除的图元。",
                            "A %@ constraint in sketch “%@” references a deleted entity.",
                            sketch.name, constraint.kind.rawValue)))
                    break
                }
                if !isValidRole(ref.role, for: entity, in: sketch) {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .warning, domain: .sketch, kind: "constraint_invalid_role",
                        identifier: constraint.id.uuidString, name: sketch.name,
                        message: CADStudioText.format(
                            "草图“%@”的约束 %@ 使用了该图元不支持的点角色。",
                            "A %@ constraint in sketch “%@” uses a point role unsupported by its entity.",
                            sketch.name, constraint.kind.rawValue)))
                    break
                }
            }
        }

        var seenDrivers: [String: UUID] = [:]
        for dimension in sketch.dimensions {
            report.sketchDimensionCount += 1
            var dangling = false
            for ref in dimension.refs {
                guard let entity = entities[ref.entityID] else {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .error, domain: .sketch, kind: "dimension_dangling",
                        identifier: dimension.id.uuidString, name: sketch.name,
                        message: CADStudioText.format(
                            "草图“%@”的驱动尺寸 %@ 引用了已删除的图元。",
                            "Driving dimension %@ in sketch “%@” references a deleted entity.",
                            sketch.name, dimension.kind.rawValue)))
                    dangling = true
                    break
                }
                if !isValidRole(ref.role, for: entity, in: sketch) {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .error, domain: .sketch, kind: "dimension_invalid_role",
                        identifier: dimension.id.uuidString, name: sketch.name,
                        message: CADStudioText.format(
                            "草图“%@”的驱动尺寸 %@ 使用了该图元不支持的点角色。",
                            "Driving dimension %@ in sketch “%@” uses a point role unsupported by its entity.",
                            sketch.name, dimension.kind.rawValue)))
                    dangling = true
                    break
                }
            }
            guard !dangling else { continue }

            let key = dimension.kind.rawValue + "|" + dimension.refs
                .map { "\($0.entityID.uuidString):\($0.role.rawValue):\($0.rectangleEdge ?? -1)" }
                .sorted().joined(separator: ",")
            if let existing = seenDrivers[key] {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .warning, domain: .sketch, kind: "duplicate_dimension",
                    identifier: dimension.id.uuidString, name: sketch.name,
                    message: CADStudioText.format(
                        "草图“%@”对同一几何重复添加了 %@ 驱动尺寸（与 %@ 重复）。",
                        "Sketch “%@” has duplicate %@ driving dimensions over the same references (also %@).",
                        sketch.name, dimension.kind.rawValue, existing.uuidString)))
            } else {
                seenDrivers[key] = dimension.id
            }

            if dimension.formula == nil,
               let measured = measuredValue(of: dimension, in: sketch) {
                let tolerance = dimension.kind == .angle
                    ? 1e-3
                    : max(1e-3, abs(dimension.value) * 1e-4)
                if abs(measured - dimension.value) > tolerance {
                    let unit = dimension.kind == .angle ? "°" : "mm"
                    let shownMeasured = dimension.kind == .angle ? measured * 180 / .pi : measured
                    let shownStored = dimension.kind == .angle ? dimension.value * 180 / .pi : dimension.value
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .warning, domain: .sketch, kind: "dimension_value_mismatch",
                        identifier: dimension.id.uuidString, name: sketch.name,
                        message: CADStudioText.format(
                            "草图“%@”的 %@ 尺寸记录为 %.3f %@，但实际几何测量为 %.3f %@，求解可能未满足或已过期。",
                            "In sketch “%@”, dimension %@ stores %.3f %@ while the geometry measures %.3f %@; the solve may be unsatisfied or stale.",
                            sketch.name, dimension.kind.rawValue, shownStored, unit, shownMeasured, unit)))
                }
            }
        }
    }

    // MARK: - 2D drawing dimensions

    private static func inspectDrawings(
        _ set: CADDrawingSet, bodyIDs: Set<UUID>, sketchIDs: Set<UUID>,
        sketches: [UUID: Sketch], assembly: CADAssembly?,
        into report: inout CADWorkbenchReferenceReport
    ) {
        for page in set.pages {
            let viewIDs = Set(page.effectiveSheetViews.map(\.id))
            for bodyID in page.effectiveSourceBodyIDs where !bodyIDs.contains(bodyID) {
                report.issues.append(CADWorkbenchReferenceIssue(
                    severity: .error, domain: .drawing, kind: "drawing_missing_source_body",
                    identifier: page.id.uuidString, name: page.name,
                    message: CADStudioText.format(
                        "工程图“%@”的投影源主体 %@ 已不存在。",
                        "Drawing “%@” projects a source body %@ that no longer exists.",
                        page.name, bodyID.uuidString)))
            }
            for dimension in page.manualDimensions {
                report.drawingDimensionCount += 1
                if let viewID = dimension.viewID, page.isMultiViewSheet, !viewIDs.contains(viewID) {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .error, domain: .drawing, kind: "drawing_dimension_missing_view",
                        identifier: dimension.id.uuidString, name: page.name,
                        message: CADStudioText.format(
                            "工程图“%@”的尺寸标注所属视图已不存在。",
                            "A dimension on drawing “%@” belongs to a view that no longer exists.",
                            page.name)))
                }
                let requiredPoints = (dimension.kind == .radius || dimension.kind == .diameter) ? 1 : 2
                if dimension.feature == nil && dimension.drawingPoints.count < requiredPoints {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .warning, domain: .drawing, kind: "drawing_dimension_bad_points",
                        identifier: dimension.id.uuidString, name: page.name,
                        message: CADStudioText.format(
                            "工程图“%@”的 %@ 尺寸缺少足够的定位点。",
                            "A %@ dimension on drawing “%@” does not have enough reference points.",
                            page.name, dimension.kind.rawValue)))
                }
                if let feature = dimension.feature {
                    if !bodyIDs.contains(feature.bodyID) {
                        report.issues.append(CADWorkbenchReferenceIssue(
                            severity: .error, domain: .drawing, kind: "drawing_dimension_missing_body",
                            identifier: dimension.id.uuidString, name: page.name,
                            message: CADStudioText.format(
                                "工程图“%@”的关联尺寸所引用的主体已不存在。",
                                "A linked dimension on drawing “%@” references a body that no longer exists.",
                                page.name)))
                    }
                    if let instanceID = feature.instanceID,
                       assembly?.occurrence(instanceID) == nil {
                        report.issues.append(CADWorkbenchReferenceIssue(
                            severity: .error, domain: .drawing, kind: "drawing_dimension_missing_instance",
                            identifier: dimension.id.uuidString, name: page.name,
                            message: CADStudioText.format(
                                "工程图“%@”的关联尺寸所引用的装配实例已不存在。",
                                "A linked dimension on drawing “%@” references an assembly instance that no longer exists.",
                                page.name)))
                    }
                    if let sketchID = feature.sketchID {
                        if !sketchIDs.contains(sketchID) {
                            report.issues.append(CADWorkbenchReferenceIssue(
                                severity: .warning, domain: .drawing, kind: "drawing_dimension_missing_sketch",
                                identifier: dimension.id.uuidString, name: page.name,
                                message: CADStudioText.format(
                                    "工程图“%@”的关联尺寸来源草图已不存在。",
                                    "A linked dimension on drawing “%@” comes from a sketch that no longer exists.",
                                    page.name)))
                        } else if let entityID = feature.sketchEntityID,
                                  sketches[sketchID]?.entities.contains(where: { $0.id == entityID }) != true {
                            report.issues.append(CADWorkbenchReferenceIssue(
                                severity: .warning, domain: .drawing, kind: "drawing_dimension_missing_entity",
                                identifier: dimension.id.uuidString, name: page.name,
                                message: CADStudioText.format(
                                    "工程图“%@”的关联尺寸来源草图图元已不存在。",
                                    "A linked dimension on drawing “%@” comes from a sketch entity that no longer exists.",
                                    page.name)))
                        }
                    }
                }
                if let binding = dimension.binding {
                    if let bodyID = binding.bodyID, !bodyIDs.contains(bodyID) {
                        report.issues.append(CADWorkbenchReferenceIssue(
                            severity: .error, domain: .drawing, kind: "drawing_binding_missing_body",
                            identifier: dimension.id.uuidString, name: page.name,
                            message: CADStudioText.format(
                                "工程图“%@”的尺寸绑定引用了不存在的主体。",
                                "A dimension binding on drawing “%@” references a missing body.",
                                page.name)))
                    }
                    if let instanceID = binding.instanceID,
                       assembly?.occurrence(instanceID) == nil {
                        report.issues.append(CADWorkbenchReferenceIssue(
                            severity: .error, domain: .drawing, kind: "drawing_binding_missing_instance",
                            identifier: dimension.id.uuidString, name: page.name,
                            message: CADStudioText.format(
                                "工程图“%@”的尺寸绑定引用了不存在的装配实例。",
                                "A dimension binding on drawing “%@” references a missing assembly instance.",
                                page.name)))
                    }
                }
                if dimension.feature == nil && dimension.binding == nil {
                    report.issues.append(CADWorkbenchReferenceIssue(
                        severity: .warning, domain: .drawing, kind: "drawing_dimension_unbound",
                        identifier: dimension.id.uuidString, name: page.name,
                        message: CADStudioText.format(
                            "工程图“%@”有一个未关联模型的手动尺寸，模型修改后不会自动更新。",
                            "Drawing “%@” has a manual dimension not associated with model geometry; it will not update with model edits.",
                            page.name)))
                }
            }
        }
    }

    // MARK: - Geometry helpers

    static func isValidRole(_ role: PointRole, for entity: SketchEntity,
                            in sketch: Sketch) -> Bool {
        guard role.isPersistable else { return false }
        switch (entity, role) {
        case (.line, .endpointA), (.line, .endpointB), (.line, .whole):
            return true
        case (.rect, .endpointA), (.rect, .endpointB), (.rect, .center), (.rect, .whole):
            return true
        case (.arc, .endpointA), (.arc, .endpointB), (.arc, .center), (.arc, .whole):
            return true
        case (.circle, .center), (.circle, .whole),
             (.ellipse, .center), (.ellipse, .whole),
             (.polygon, .center), (.polygon, .whole):
            return true
        case (.spline(_, _, let closed), .endpointA),
             (.spline(_, _, let closed), .endpointB):
            return !closed
        case (.spline, .whole), (.exactCurve, .whole):
            return true
        default:
            if role == .center,
               RectangleConstruction.centerDiagonalReferences(entity.id, in: sketch) != nil {
                return true
            }
            return false
        }
    }

    /// Measured value in stored units (mm, or radians for `.angle`). Mirrors
    /// `EditorViewModel.measuredValue` without requiring a live view model.
    static func measuredValue(of dimension: SketchDimension,
                              in sketch: Sketch) -> Double? {
        func entity(_ id: UUID) -> SketchEntity? {
            sketch.entities.first { $0.id == id }
        }
        func point(_ ref: ConstraintRef) -> SIMD2<Double>? {
            if ref.role == .center,
               let (a, b) = RectangleConstruction.centerDiagonalReferences(ref.entityID, in: sketch) {
                return (point(a)! + point(b)!) / 2
            }
            guard let e = entity(ref.entityID) else { return nil }
            if ref.role == .whole, let index = ref.rectangleEdge,
               let edge = RectangleConstruction.axisEdge(e, index: index) {
                return (edge.a + edge.b) / 2
            }
            switch (e, ref.role) {
            case let (.line(_, a, _), .endpointA): return a
            case let (.line(_, _, b), .endpointB): return b
            case let (.rect(_, lo, _), .endpointA): return lo
            case let (.rect(_, _, hi), .endpointB): return hi
            case let (.rect(_, lo, hi), .center): return (lo + hi) / 2
            case let (.line(_, a, b), .whole): return (a + b) / 2
            case let (.circle(_, c, _), _), let (.arc(_, c, _, _, _), _),
                 let (.ellipse(_, c, _, _, _), _), let (.polygon(_, c, _, _, _), _):
                return c
            case let (.spline(_, pts, _), .endpointA): return pts.first
            case let (.spline(_, pts, _), .endpointB): return pts.last
            default: return nil
            }
        }
        switch dimension.kind {
        case .distance:
            guard dimension.refs.count == 2 else { return nil }
            let wholes = dimension.refs.filter { $0.role == .whole }
            if wholes.count == 1, let lineRef = wholes.first,
               let pointRef = dimension.refs.first(where: { $0.role != .whole }),
               let p = point(pointRef), case let .line(_, a, b)? = entity(lineRef.entityID) {
                let ab = b - a
                let len2 = simd_length_squared(ab)
                guard len2 > 1e-12 else { return simd_distance(p, a) }
                let t = min(max(simd_dot(p - a, ab) / len2, 0), 1)
                return simd_distance(p, a + ab * t)
            }
            guard let a = point(dimension.refs[0]), let b = point(dimension.refs[1]) else { return nil }
            return simd_distance(a, b)
        case .horizontal, .vertical:
            guard dimension.refs.count == 2,
                  let a = point(dimension.refs[0]), let b = point(dimension.refs[1]) else { return nil }
            return dimension.kind == .horizontal ? abs(b.x - a.x) : abs(b.y - a.y)
        case .radius, .diameter:
            guard let ref = dimension.refs.first, let e = entity(ref.entityID) else { return nil }
            let radius: Double
            switch e {
            case let .circle(_, _, r), let .arc(_, _, r, _, _), let .polygon(_, _, r, _, _):
                radius = r
            default:
                return nil
            }
            return dimension.kind == .diameter ? radius * 2 : radius
        case .angle:
            if dimension.refs.count == 1, let ref = dimension.refs.first,
               case let .arc(_, _, _, start, end)? = entity(ref.entityID) {
                return SketchEntity.arcSweep(startAngle: start, endAngle: end)
            }
            guard dimension.refs.count == 2,
                  case let .line(_, a1, b1)? = entity(dimension.refs[0].entityID),
                  case let .line(_, a2, b2)? = entity(dimension.refs[1].entityID) else { return nil }
            let d1 = b1 - a1, d2 = b2 - a2
            let n1 = simd_length(d1), n2 = simd_length(d2)
            guard n1 > 1e-9, n2 > 1e-9 else { return nil }
            return acos(min(max(simd_dot(d1, d2) / (n1 * n2), -1), 1))
        }
    }
}

@MainActor
public extension FloeCADDocument {
    /// Read-only assembly reference and 2D dimension-association check over the
    /// LIVE in-memory graph (including unsaved edits). Only staged reference
    /// meshes are encoded so the check stays cheap on large models.
    func checkWorkbenchReferences() -> CADWorkbenchReferenceReport {
        inspectWorkbenchReferences(replacing: nil)
    }
}

@MainActor
extension FloeCADDocument {
    /// Internal preview seam: inspect the live document with one prospective
    /// post-batch sketch substituted, without mutating the live session.
    func inspectWorkbenchReferences(replacing prospectiveSketch: Sketch?) -> CADWorkbenchReferenceReport {
        let live = session.document
        let encoder = JSONEncoder()
        var record = CADDocumentRecord(
            bodies: [], sketches: [], planes: [], axes: [], images: [],
            symbols: [], features: [], variables: [],
            rollbackIndex: live.features.rollbackIndex,
            folderID: nil,
            itemFolders: nil,
            assembly: live.assemblyData,
            drawings: live.drawingsData,
            scripts: live.scriptsData,
            sceneSettings: live.sceneSettingsData,
            materials: live.materialLibraryData,
            animation: live.animationData,
            datumPoints: nil,
            building: live.buildingData)
        for liveSketch in live.sketches {
            let sketch = liveSketch.id == prospectiveSketch?.id ? prospectiveSketch! : liveSketch
            if let data = try? encoder.encode(sketch) {
                record.sketches.append(CADBlobRecord(
                    blobID: sketch.id.raw, data: data, sha256: FileCADDocumentStore.sha256(data)))
            }
        }
        for plane in live.planes {
            if let data = try? encoder.encode(plane) {
                record.planes.append(CADBlobRecord(
                    blobID: plane.id.raw, data: data, sha256: FileCADDocumentStore.sha256(data)))
            }
        }
        for axis in live.axes {
            if let data = try? encoder.encode(axis) {
                record.axes.append(CADBlobRecord(
                    blobID: axis.id.raw, data: data, sha256: FileCADDocumentStore.sha256(data)))
            }
        }
        var blobs: [String: Data] = [:]
        let stagedIDs: Set<UUID>
        if let assembly = (try? CADAssembly.decode(from: live.assemblyData)) ?? nil {
            stagedIDs = Set(assembly.partReferences.map(\.stagedBodyID))
        } else {
            stagedIDs = []
        }
        for body in live.bodies {
            let meshBlob = "blobs/\(body.id.raw.uuidString).mesh"
            var meshSHA: String?
            if stagedIDs.contains(body.id.raw) {
                let data = MeshBlob.encode(body.render)
                blobs[meshBlob] = data
                meshSHA = FileCADDocumentStore.sha256(data)
            }
            record.bodies.append(CADBodyRecord(
                bodyID: body.id.raw, name: body.name,
                transform: (try? encoder.encode(body.transform)) ?? Data(),
                primitive: body.primitive.flatMap { try? encoder.encode($0) },
                meshBlob: stagedIDs.contains(body.id.raw) ? meshBlob : nil,
                meshSHA256: meshSHA, isHidden: body.isHidden,
                material: nil, faceMaterials: nil, faceNamingSnapshot: nil,
                brepBlob: nil, brepSHA256: nil))
        }
        return CADWorkbenchReferenceInspector.inspect(document: record, blobs: blobs)
    }
}
