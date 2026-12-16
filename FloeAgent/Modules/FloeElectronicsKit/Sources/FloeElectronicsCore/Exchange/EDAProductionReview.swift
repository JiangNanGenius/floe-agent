// SPDX-License-Identifier: MPL-2.0
import Foundation

public struct EDABOMLine: Codable, Hashable, Sendable, Identifiable {
    public let references: [String]
    public let quantity: Int
    public let value: String
    public let footprint: String
    public let footprintID: UUID?
    public let manufacturer: String
    public let partNumber: String
    public let libraryPackageID: String?
    public let componentIDs: [UUID]
    public let issues: [String]
    public var id: String { componentIDs.map(\.uuidString).joined(separator: ":") }
}

public struct EDAProductionFinding: Codable, Hashable, Sendable {
    public let code: String
    public let severity: EDALibraryNotice.Severity
    public let path: String
    public let objectID: UUID?
    public let reference: String?
    public let messageZH: String
    public let messageEN: String
    public var localizedMessage: String { edaProductionText(messageZH, messageEN) }
}

public struct EDAProductionFormatStatus: Codable, Hashable, Sendable {
    public let format: String
    public let ready: Bool
    public let fileCount: Int
    public let totalBytes: Int
    public let issueCodes: [String]
}

public struct EDAProductionReviewReport: Codable, Hashable, Sendable {
    public let projectID: UUID
    public let revision: UInt64
    public let boardID: UUID?
    public let boardName: String?
    public let variant: String
    public let bomLines: [EDABOMLine]
    public let totalActiveParts: Int
    public let excludedParts: Int
    public let blockers: [EDAProductionFinding]
    public let warnings: [EDAProductionFinding]
    public let formatReadiness: [EDAProductionFormatStatus]
    public let drcIssueCount: Int?
    public let drcErrorCount: Int?
    public let drcCompleteForSupportedChecks: Bool?
    public let assets: EDAProjectAssetReport
    public let canExportProductionPackage: Bool
    public let limitations: [String]
}

public func edaProductionText(_ zh: String, _ en: String) -> String {
    Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
}

/// Read-only bill-of-materials and production-package preflight. It runs the
/// real exporters as dry runs and reports their actual blockers instead of
/// emitting partial artwork or declaring a partial subset factory-ready.
public enum EDAProductionReview {
    public static let maximumReviewParts = 10_000

    public static func groupedBOM(project: EDAProject, variant: String = "Default",
                                  cancelled: @Sendable () -> Bool = { false }) throws -> [EDABOMLine] {
        guard project.variants.contains(variant) else { throw EDAError.missing("assembly variant") }
        let active = project.components.filter { !$0.excludedVariants.contains(variant) }
        guard active.count <= maximumReviewParts else { throw EDAError.invalid("BOM review part limit") }
        let footprints = Dictionary(project.footprints.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let placed = Set(project.boards.flatMap(\.footprints).compactMap(\.componentID))
        var groups: [String: [EDAComponent]] = [:]
        for component in active.sorted(by: { referenceLess($0.reference, $0.id, $1.reference, $1.id) }) {
            if cancelled() { throw EDAError.cancelled }
            let key = [component.value, component.footprintID?.uuidString ?? "",
                       component.fields["Manufacturer"] ?? "", component.fields["PartNumber"] ?? ""]
                .map { "\($0.utf8.count):\($0)" }.joined(separator: "|")
            groups[key, default: []].append(component)
        }
        return groups.values.map { members in
            let first = members[0]
            let footprint = first.footprintID.flatMap { footprints[$0] }
            var issues: [String] = []
            if first.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { issues.append("missing_value") }
            if footprint == nil { issues.append("missing_footprint") }
            if (first.fields["PartNumber"] ?? "").isEmpty { issues.append("missing_part_number") }
            if (first.fields["Manufacturer"] ?? "").isEmpty { issues.append("missing_manufacturer") }
            if members.contains(where: { !placed.contains($0.id) }) { issues.append("not_on_board") }
            return EDABOMLine(references: members.map(\.reference), quantity: members.count,
                value: first.value, footprint: footprint?.name ?? "", footprintID: footprint?.id,
                manufacturer: first.fields["Manufacturer"] ?? "", partNumber: first.fields["PartNumber"] ?? "",
                libraryPackageID: first.fields["FloeLibraryPackage"],
                componentIDs: members.map(\.id), issues: issues)
        }.sorted { lhs, rhs in
            referenceLess(lhs.references.first ?? "", lhs.componentIDs[0], rhs.references.first ?? "", rhs.componentIDs[0])
        }
    }

    public static func review(project: EDAProject, boardID: UUID? = nil, variant: String = "Default",
                              embeddedAssets: [EDAProjectAsset] = [],
                              cachedModel: (EDAFootprintModelReference) -> Bool = { _ in false },
                              assetReport: EDAProjectAssetReport? = nil,
                              cancelled: @escaping @Sendable () -> Bool = { false }) throws -> EDAProductionReviewReport {
        try EDAValidation.validate(project)
        guard project.variants.contains(variant) else { throw EDAError.missing("assembly variant") }
        let board: EDABoard?
        if let boardID {
            guard let found = project.boards.first(where: { $0.id == boardID }) else { throw EDAError.missing("board") }
            board = found
        } else { board = project.boards.first }
        let bom = try groupedBOM(project: project, variant: variant, cancelled: cancelled)
        var blockers: [EDAProductionFinding] = [], warnings: [EDAProductionFinding] = []
        let active = project.components.filter { !$0.excludedVariants.contains(variant) }
        let excluded = project.components.count - active.count

        var seenReferences: [String: UUID] = [:]
        for component in active {
            let trimmed = component.reference.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                blockers.append(.init(code: "unannotated_component", severity: .blocking, path: "component.reference",
                    objectID: component.id, reference: component.reference,
                    messageZH: "存在尚未编号的元件。", messageEN: "A component has no reference designator."))
            } else if let previous = seenReferences[trimmed], previous != component.id {
                blockers.append(.init(code: "duplicate_reference", severity: .blocking, path: "component.reference",
                    objectID: component.id, reference: trimmed,
                    messageZH: "元件编号 \(trimmed) 重复。", messageEN: "Duplicate component reference \(trimmed)."))
            } else { seenReferences[trimmed] = component.id }
        }

        for line in bom {
            let ref = line.references.joined(separator: ", ")
            for issue in line.issues {
                switch issue {
                case "missing_value":
                    blockers.append(.init(code: issue, severity: .blocking, path: "component.value",
                        objectID: line.componentIDs.first, reference: ref,
                        messageZH: "\(ref) 缺少元件值。", messageEN: "\(ref) is missing its value."))
                case "missing_footprint":
                    blockers.append(.init(code: issue, severity: .blocking, path: "component.footprintID",
                        objectID: line.componentIDs.first, reference: ref,
                        messageZH: "\(ref) 尚未分配封装，无法同步到 PCB。", messageEN: "\(ref) has no footprint assigned for PCB synchronization."))
                case "not_on_board":
                    if let board {
                        blockers.append(.init(code: issue, severity: .blocking, path: "board.footprints",
                            objectID: line.componentIDs.first, reference: ref,
                            messageZH: "\(ref) 尚未放置到 \(board.name)，请先更新 PCB。", messageEN: "\(ref) is not placed on \(board.name); update the PCB first."))
                    }
                case "missing_part_number":
                    warnings.append(.init(code: issue, severity: .warning, path: "component.fields.PartNumber",
                        objectID: line.componentIDs.first, reference: ref,
                        messageZH: "\(ref) 缺少厂商料号，BOM 采购信息不完整。", messageEN: "\(ref) has no part number; purchasing BOM data is incomplete."))
                case "missing_manufacturer":
                    warnings.append(.init(code: issue, severity: .warning, path: "component.fields.Manufacturer",
                        objectID: line.componentIDs.first, reference: ref,
                        messageZH: "\(ref) 缺少厂商名称。", messageEN: "\(ref) has no manufacturer specified."))
                default: break
                }
            }
        }

        var readiness: [EDAProductionFormatStatus] = []
        if let board {
            let components = Dictionary(project.components.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let definitions = Dictionary(project.footprints.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for footprint in board.footprints {
                if cancelled() { throw EDAError.cancelled }
                guard let componentID = footprint.componentID, let component = components[componentID] else {
                    blockers.append(.init(code: "orphan_board_footprint", severity: .blocking, path: "board.footprints.componentID",
                        objectID: footprint.id, reference: footprint.reference,
                        messageZH: "PCB 封装 \(footprint.reference) 未关联原理图元件。", messageEN: "PCB footprint \(footprint.reference) is not linked to a schematic component."))
                    continue
                }
                guard component.footprintID == footprint.definitionID else {
                    blockers.append(.init(code: "footprint_assignment_mismatch", severity: .blocking, path: "board.footprints.definitionID",
                        objectID: footprint.id, reference: footprint.reference,
                        messageZH: "\(footprint.reference) 的原理图与 PCB 封装不一致。", messageEN: "\(footprint.reference) has different schematic and PCB footprint assignments."))
                    continue
                }
                if let definition = definitions[footprint.definitionID] {
                    for pad in definition.pads where pad.drill != nil && pad.drillPlated == nil {
                        blockers.append(.init(code: "pad_drill_plating_unspecified", severity: .blocking,
                            path: "footprintDefinition.pads.drillPlated", objectID: footprint.id, reference: footprint.reference,
                            messageZH: "\(footprint.reference) 的钻孔焊盘未指定孔壁电镀。", messageEN: "\(footprint.reference) has a drilled pad with unspecified hole plating."))
                    }
                }
            }
            if board.outline.count < 3 {
                blockers.append(.init(code: "missing_board_outline", severity: .blocking, path: "board.outline",
                    objectID: board.id, reference: nil,
                    messageZH: "PCB 缺少有效板框。", messageEN: "The PCB has no valid board outline."))
            }
            for zone in board.zones where zone.fillRevision != project.revision {
                blockers.append(.init(code: "zone_fill_not_current", severity: .blocking, path: "zone.filledPolygons",
                    objectID: zone.id, reference: nil,
                    messageZH: "铜区填充已过期或尚未填充，请先重填铜区。", messageEN: "A copper zone has a missing or stale fill; refill copper zones first."))
            }
            for format in [EDAExportFormat.bom, .positions, .gerber, .excellon, .gerberTechnical] {
                do {
                    let bundle = try EDAExchange.export(project, format: format, boardID: board.id, variant: variant, cancelled: cancelled)
                    readiness.append(.init(format: format.rawValue, ready: true, fileCount: bundle.files.count,
                        totalBytes: bundle.files.reduce(0) { $0 + $1.data.count }, issueCodes: []))
                } catch let failure as EDAManufacturingFailure {
                    for issue in failure.issues {
                        blockers.append(manufacturingFinding(issue))
                    }
                    readiness.append(.init(format: format.rawValue, ready: false, fileCount: 0, totalBytes: 0,
                        issueCodes: Array(Set(failure.issues.map(\.code))).sorted()))
                } catch {
                    let code = String(describing: error)
                    blockers.append(.init(code: "export_preflight_failed", severity: .blocking, path: "eda.export.\(format.rawValue)",
                        objectID: board.id, reference: nil,
                        messageZH: "\(format.rawValue) 预检未通过：\(code)", messageEN: "\(format.rawValue) preflight failed: \(code)"))
                    readiness.append(.init(format: format.rawValue, ready: false, fileCount: 0, totalBytes: 0, issueCodes: [code]))
                }
            }
        } else {
            blockers.append(.init(code: "missing_board", severity: .blocking, path: "project.boards",
                objectID: nil, reference: nil,
                messageZH: "此工程没有 PCB 板。", messageEN: "This project has no PCB board."))
            readiness.append(.init(format: EDAExportFormat.bom.rawValue, ready: !bom.isEmpty,
                fileCount: bom.isEmpty ? 0 : 1, totalBytes: 0, issueCodes: []))
        }

        var drcCount: Int?, drcErrors: Int?, drcComplete: Bool?
        if let board {
            let drc = try EDADRC.check(project, boardID: board.id, cancelled: cancelled)
            drcCount = drc.issues.count
            let errors = drc.issues.filter { $0.severity == .error }
            drcErrors = errors.count
            drcComplete = drc.isCompleteForSupportedChecks
            for issue in errors.prefix(50) {
                blockers.append(.init(code: "drc_" + issue.rule.rawValue, severity: .blocking,
                    path: "eda.drc.\(issue.rule.rawValue)", objectID: issue.objects.first?.objectID, reference: nil,
                    messageZH: "PCB 规则检查未通过：\(issue.rule.rawValue)。",
                    messageEN: "PCB rule check failed: \(issue.rule.rawValue)."))
            }
        }

        let assets = assetReport ?? EDAPortableAssets.inspect(project: project, embedded: embeddedAssets, isCached: cachedModel)
        for issue in assets.issues where issue.severity != .information {
            warnings.append(.init(code: issue.code, severity: .warning, path: "footprint.modelReferences",
                objectID: issue.footprintID, reference: issue.usedByLabel,
                messageZH: "三维模型 \(issue.fileName) 未离线就绪：\(issue.detail)",
                messageEN: "3D model \(issue.fileName) is not ready offline: \(issue.detail)"))
        }

        var uniqueBlockers: [EDAProductionFinding] = [], seenBlockers = Set<String>()
        for item in blockers {
            let key = [item.code, item.path, item.objectID?.uuidString ?? "", item.reference ?? ""].joined(separator: "|")
            if seenBlockers.insert(key).inserted { uniqueBlockers.append(item) }
        }
        let limitations = [
            "Production review checks the native BOM, forward-annotation sync, supported DRC rules, explicit mask/paste/silk and copper/drill exporter preflights.",
            "It is not factory process qualification, panelization, impedance/stackup sign-off or a complete assembly drawing package."
        ]
        return EDAProductionReviewReport(projectID: project.id, revision: project.revision,
            boardID: board?.id, boardName: board?.name, variant: variant, bomLines: bom,
            totalActiveParts: active.count, excludedParts: excluded, blockers: uniqueBlockers,
            warnings: warnings, formatReadiness: readiness, drcIssueCount: drcCount,
            drcErrorCount: drcErrors, drcCompleteForSupportedChecks: drcComplete, assets: assets,
            canExportProductionPackage: uniqueBlockers.isEmpty, limitations: limitations)
    }

    private static func manufacturingFinding(_ issue: EDAManufacturingIssue) -> EDAProductionFinding {
        let pair: (String, String)
        switch issue.code {
        case "zone_fill_not_current": pair = ("铜区尚无当前有效填充，请先重填铜区。", "A copper zone needs a current fill before export.")
        case "pad_drill_plating_unspecified": pair = ("钻孔焊盘尚未指定孔壁电镀。", "A drilled pad has unspecified hole plating.")
        case "via_mask_unspecified": pair = ("表层过孔尚未指定盖油或阻焊开窗。", "A surface via has no explicit tenting or mask opening choice.")
        case "graphic_text_geometry_unspecified": pair = ("所选制造层包含尚无字形轮廓的文字。", "Text on a selected manufacturing layer has no glyph outlines.")
        case "graphic_layer_unspecified": pair = ("图形尚未指定制造层。", "A graphic has no assigned manufacturing layer.")
        case "unmapped_preserved_source": pair = ("工程保留了尚未映射到制造输出的原始数据。", "The project retains preserved source data not mapped to manufacturing output.")
        case "no_drilling_geometry": pair = ("此板没有可导出的钻孔或槽孔。", "The board has no drill or slot geometry to export.")
        case "round_rectangle_radius_missing": pair = ("圆角焊盘缺少圆角半径。", "A round-rectangle pad is missing its corner radius.")
        default: pair = ("制造导出预检未通过：\(issue.code)。", "Manufacturing export preflight failed: \(issue.code).")
        }
        return .init(code: issue.code, severity: .blocking, path: issue.path,
            objectID: issue.objectID, reference: nil, messageZH: pair.0, messageEN: pair.1)
    }

    private static func referenceLess(_ a: String, _ aID: UUID, _ b: String, _ bID: UUID) -> Bool {
        let order = a.compare(b, options: [.numeric, .caseInsensitive], range: nil, locale: Locale(identifier: "en_US_POSIX"))
        if order != .orderedSame { return order == .orderedAscending }
        if a != b { return a < b }
        return aID.uuidString < bID.uuidString
    }
}

private extension EDAProjectAssetIssue {
    var usedByLabel: String? { modelID }
}
