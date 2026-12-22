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
    public let ercIssueCount: Int?
    public let ercErrorCount: Int?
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

        reviewLibraryReferences(project: project, blockers: &blockers, warnings: &warnings)

        var ercCount: Int?, ercErrors: Int?
        do {
            let erc = try EDAERC.check(project, cancelled: cancelled)
            ercCount = erc.issues.count
            ercErrors = erc.issues.filter { $0.severity == .error }.count
            let placements = Dictionary(project.sheets.flatMap(\.symbols).map { ($0.id, $0.componentID) },
                                        uniquingKeysWith: { first, _ in first })
            let components = Dictionary(project.components.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for issue in erc.issues {
                if cancelled() { throw EDAError.cancelled }
                let sheetID = issue.details["sheetID"].flatMap(UUID.init(uuidString:))
                let objectID = issue.objectIDs.lazy.compactMap { placements[$0] }.first
                    ?? (sheetID.flatMap { id in issue.objectIDs.contains(id) ? id : nil } ?? issue.objectIDs.first)
                let reference = objectID.flatMap { components[$0]?.reference }
                if issue.code == "duplicate_reference", let objectID,
                   blockers.contains(where: { $0.code == "duplicate_reference" && $0.objectID == objectID }) { continue }
                if issue.code == "unannotated_component", let objectID,
                   blockers.contains(where: { $0.code == "unannotated_component" && $0.objectID == objectID }) { continue }
                let pair = ercMessage(issue, reference: reference, netNames: erc.netlist.nets)
                let finding = EDAProductionFinding(code: issue.code,
                    severity: issue.severity == .error ? .blocking : .warning,
                    path: "eda.erc.\(issue.code)", objectID: objectID, reference: reference,
                    messageZH: pair.0, messageEN: pair.1)
                if issue.severity == .error { blockers.append(finding) } else { warnings.append(finding) }
            }
        } catch let error as EDAError {
            if case .cancelled = error { throw error }
            blockers.append(.init(code: "erc_failed", severity: .blocking, path: "eda.erc",
                objectID: nil, reference: nil,
                messageZH: "原理图检查未完成，请核对元件和连线后重试。",
                messageEN: "Check the schematic components and wiring, then retry the review."))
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
                        messageZH: "无法生成 \(format.rawValue)，请检查板框、封装和图层。", messageEN: "Cannot generate \(format.rawValue). Check the board outline, footprints and layers."))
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
            let components = Dictionary(project.components.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let footprints = Dictionary(board.footprints.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for issue in drc.issues {
                if cancelled() { throw EDAError.cancelled }
                guard issue.severity != .information else { continue }
                let target = issue.objects.first
                let componentID = target.flatMap { obj -> UUID? in
                    if obj.kind == .component { return obj.objectID }
                    if let fp = obj.footprintID.flatMap({ footprints[$0] }) ?? footprints[obj.objectID] {
                        return fp.componentID
                    }
                    return nil
                }
                let reference = componentID.flatMap { components[$0]?.reference } ?? target.flatMap { footprints[$0.objectID]?.reference }
                let pair = drcMessage(issue, reference: reference)
                let finding = EDAProductionFinding(code: "drc_" + issue.rule.rawValue,
                    severity: issue.severity == .error ? .blocking : .warning,
                    path: "eda.drc.\(issue.rule.rawValue)", objectID: target?.objectID, reference: reference,
                    messageZH: pair.0, messageEN: pair.1)
                if issue.severity == .error {
                    if blockers.filter({ $0.path == finding.path && $0.objectID == finding.objectID }).count < 50 {
                        blockers.append(finding)
                    }
                } else {
                    warnings.append(finding)
                }
            }
            if !drc.isCompleteForSupportedChecks {
                let codes = Array(Set(drc.coverage.flatMap(\.limitationCodes))).sorted()
                warnings.append(.init(code: "drc_incomplete", severity: .warning, path: "eda.drc.coverage",
                    objectID: board.id, reference: nil,
                    messageZH: codes.contains("minimum_constraint_unset")
                        ? "部分最小尺寸或间距尚未设置，请补充设计规则后重新检查。"
                        : "部分 PCB 规则无法自动检查，请手动复核布线和间距。",
                    messageEN: codes.contains("minimum_constraint_unset")
                        ? "Some minimum sizes or clearances are missing. Set them in the design rules and check again."
                        : "Some PCB rules require manual review. Check routing and clearance."))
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
            warnings: warnings, formatReadiness: readiness,
            ercIssueCount: ercCount, ercErrorCount: ercErrors,
            drcIssueCount: drcCount, drcErrorCount: drcErrors,
            drcCompleteForSupportedChecks: drcComplete, assets: assets,
            canExportProductionPackage: uniqueBlockers.isEmpty, limitations: limitations)
    }

    private static func reviewLibraryReferences(project: EDAProject,
                                                blockers: inout [EDAProductionFinding],
                                                warnings: inout [EDAProductionFinding]) {
        var reported = Set<String>()
        func check(hash: String?, objectID: UUID, label: String, path: String,
                   bound: () throws -> Bool) {
            guard let hash, reported.insert(path + "/" + objectID.uuidString).inserted else { return }
            do {
                _ = try EDALibraryProject.snapshot(hash, in: project)
                if try !bound() {
                    warnings.append(.init(code: "library_definition_modified", severity: .warning, path: path,
                        objectID: objectID, reference: label,
                        messageZH: "\(label) 在绑定元件库快照后有过本地修改，请确认保留当前定义。",
                        messageEN: "\(label) was edited after binding its library snapshot; confirm the local definition."))
                }
            } catch {
                blockers.append(.init(code: "library_snapshot_invalid", severity: .blocking, path: path,
                    objectID: objectID, reference: label,
                    messageZH: "\(label) 引用的元件库快照缺失或校验失败。",
                    messageEN: "\(label) has a missing or unverified library snapshot."))
            }
        }
        for component in project.components {
            guard let hash = component.fields[EDALibraryProject.snapshotField] else { continue }
            let symbol = project.symbols.first { $0.id == component.symbolID }
            let footprint = component.footprintID.flatMap { id in project.footprints.first { $0.id == id } }
            if symbol?.fields[EDALibraryProject.snapshotField] != hash && footprint?.fields[EDALibraryProject.snapshotField] != hash {
                let bound = (try? EDALibraryProject.boundSnapshot(symbolID: component.symbolID, in: project)) != nil
                check(hash: hash, objectID: component.id, label: component.reference,
                      path: "component.librarySnapshot") { bound }
            }
        }
        for symbol in project.symbols {
            let label = project.components.first { $0.symbolID == symbol.id }?.reference ?? symbol.name
            check(hash: symbol.fields[EDALibraryProject.snapshotField], objectID: symbol.id,
                  label: label, path: "symbol.librarySnapshot") {
                try EDALibraryProject.boundSnapshot(symbolID: symbol.id, in: project) != nil
            }
        }
        for footprint in project.footprints {
            let label = project.components.first { $0.footprintID == footprint.id }?.reference ?? footprint.name
            check(hash: footprint.fields[EDALibraryProject.snapshotField], objectID: footprint.id,
                  label: label, path: "footprint.librarySnapshot") {
                try EDALibraryProject.boundSnapshot(footprintID: footprint.id, in: project) != nil
            }
        }
    }

    private static func ercMessage(_ issue: EDAIssue, reference: String?,
                                   netNames: [EDANet]) -> (String, String) {
        let ref = reference ?? "?"
        let pin = issue.details["pin"] ?? ""
        let net = netNames.first { $0.id == issue.netID }?.name ?? issue.netID ?? ""
        let port = issue.details["port"] ?? ""
        switch issue.code {
        case "subsheet_label_missing":
            return ("子图缺少层级端口「\(port)」。", "The subsheet is missing hierarchical port “\(port)”.")
        case "subsheet_pin_missing":
            return ("请在上级图页放置「\(port)」端口。", "Place the “\(port)” pin on the parent sheet.")
        case "duplicate_reference":
            let name = issue.details["reference"] ?? ref
            return ("元件编号 \(name) 重复。", "Duplicate component reference \(name).")
        case "unannotated_component":
            return ("存在尚未编号的元件。", "A component has no reference designator.")
        case "missing_symbol":
            return ("\(ref) 缺少原理图符号定义。", "\(ref) is missing its schematic symbol definition.")
        case "unplaced_component":
            return ("\(ref) 尚未放置到原理图。", "\(ref) is not placed on a schematic sheet.")
        case "duplicate_symbol_unit":
            return ("\(ref) 的同一符号单元重复放置。", "\(ref) has duplicate placements of the same symbol unit.")
        case "connected_no_connect":
            return ("\(ref) 的引脚 \(pin) 标为不连接，但已接入网络 \(net)。", "\(ref) pin \(pin) is marked no-connect but is connected to \(net).")
        case "unconnected_pin":
            return ("\(ref) 的引脚 \(pin) 未连接。", "\(ref) pin \(pin) is unconnected.")
        case "conflicting_outputs":
            return ("网络 \(net) 上多个输出引脚短接冲突。", "Multiple output pins conflict on net \(net).")
        case "undriven_power":
            return ("网络 \(net) 的电源输入没有电源输出驱动。", "Power inputs on net \(net) have no power output driver.")
        case "undriven_input":
            return ("网络 \(net) 的输入引脚没有驱动源。", "Inputs on net \(net) have no driver.")
        case "bus_members_missing":
            return ("总线未声明任何成员网络。", "The bus declares no member nets.")
        case "bus_members_invalid":
            return ("总线成员名称无效或重复。", "The bus has invalid or duplicate member names.")
        case "bus_entry_detached":
            return ("总线分支未接在总线上。", "A bus entry is detached from its bus.")
        case "bus_entry_no_wire":
            return ("总线分支未连接到导线。", "A bus entry is not connected to a wire.")
        case "bus_entry_ambiguous_nets":
            return ("总线分支接触了多个不同网络。", "A bus entry touches multiple different nets.")
        case "bus_entry_member_unidentified":
            return ("总线分支导线的标签不属于该总线成员。", "A bus entry wire label is not a declared member of the bus.")
        case "bus_member_short":
            return ("总线分支将多个成员短接在一起：\(issue.details["members"] ?? "")。", "A bus entry shorts multiple members together: \(issue.details["members"] ?? "").")
        default:
            return ("请检查原理图中的元件和连接。", "Review the schematic components and connections.")
        }
    }

    private static func drcMessage(_ issue: EDADRCIssue, reference: String?) -> (String, String) {
        let prefix = reference.map { $0 + " · " } ?? ""
        let measured = issue.measured.map { String(format: "%.3f", $0) }
        let required = issue.required.map { String(format: "%.3f", $0) }
        let detail: String
        if let measured, let required {
            detail = "（实测 \(measured) mm，要求 \(required) mm）"
        } else { detail = "" }
        let detailEN: String
        if let measured, let required {
            detailEN = " (measured \(measured) mm, required \(required) mm)"
        } else { detailEN = "" }
        switch issue.rule {
        case .geometry:
            return (prefix + "铜皮几何无效或自相交\(detail)。", prefix + "Invalid or self-intersecting copper geometry\(detailEN).")
        case .copperClearance:
            return (prefix + "铜皮间距不足\(detail)。", prefix + "Copper clearance violation\(detailEN).")
        case .trackWidth:
            return (prefix + "走线宽度小于规则要求\(detail)。", prefix + "Track width is below the rule\(detailEN).")
        case .viaDiameter:
            return (prefix + "过孔直径小于规则要求\(detail)。", prefix + "Via diameter is below the rule\(detailEN).")
        case .viaDrill:
            return (prefix + "过孔孔径小于规则要求\(detail)。", prefix + "Via drill is below the rule\(detailEN).")
        case .viaAnnularWidth:
            return (prefix + "过孔环宽不足\(detail)。", prefix + "Via annular width is below the rule\(detailEN).")
        case .boardEdge:
            return (prefix + "铜皮距板边过近\(detail)。", prefix + "Copper is too close to the board edge\(detailEN).")
        case .keepout:
            return (prefix + "铜皮进入禁布区\(detail)。", prefix + "Copper enters a keepout area\(detailEN).")
        case .unconnectedNet:
            return (prefix + "网络仍有未连通的铜皮\(detail)。", prefix + "A net still has unconnected copper\(detailEN).")
        }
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
        case "no_requested_layer_geometry": pair = ("所选图层没有可导出的开窗或图形，请检查封装和图层。", "The selected layers have no openings or graphics. Check the footprints and layers.")
        default: pair = ("制造文件无法生成，请检查板框、封装和图层。", "Cannot produce manufacturing files. Check the board outline, footprints and layers.")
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
