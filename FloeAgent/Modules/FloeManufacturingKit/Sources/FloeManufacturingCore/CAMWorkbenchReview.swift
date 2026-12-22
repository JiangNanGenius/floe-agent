// SPDX-License-Identifier: MPL-2.0
import Foundation
import CoreFoundation
import FloeManufacturingParameters

// MARK: - Operation and setup comparison

public enum CAMChangeKind: String, Codable, Equatable, Sendable {
    case added, removed, modified, reordered, unchanged
}

public struct CAMFieldChange: Codable, Equatable, Sendable, Identifiable {
    public var id: String { path }
    public var path: String
    public var before: String?
    public var after: String?
    public init(path: String, before: String?, after: String?) {
        self.path = path; self.before = before; self.after = after
    }
}

public struct CAMOperationDiff: Codable, Equatable, Sendable, Identifiable {
    public var id: String { operationID }
    public var operationID: String
    public var name: String
    public var kind: CAMChangeKind
    public var baselineIndex: Int?
    public var currentIndex: Int?
    public var changes: [CAMFieldChange]
}

public struct CAMToolDiff: Codable, Equatable, Sendable, Identifiable {
    public var id: String { toolID }
    public var toolID: String
    public var name: String
    public var kind: CAMChangeKind
    public var changes: [CAMFieldChange]
}

public struct CAMStudyDiff: Codable, Equatable, Sendable {
    public var hasBaseline: Bool
    public var baselineFingerprint: String?
    public var currentFingerprint: String
    public var orderChanged: Bool
    public var setupChanges: [CAMFieldChange]
    public var toolDiffs: [CAMToolDiff]
    public var operationDiffs: [CAMOperationDiff]

    public var isEmpty: Bool {
        hasBaseline && !orderChanged && setupChanges.isEmpty && changedToolCount == 0 && changedOperationCount == 0
    }
    public var changedOperationCount: Int { operationDiffs.filter { $0.kind != .unchanged }.count }
    public var changedToolCount: Int { toolDiffs.filter { $0.kind != .unchanged }.count }

    /// Compares two explicit revisions. A missing baseline describes a new,
    /// not-yet-saved setup rather than pretending an empty archive existed.
    public static func compare(baseline: ManufacturingStudy?, current: ManufacturingStudy) throws -> CAMStudyDiff {
        let currentFingerprint = try current.fingerprint()
        guard let baseline else {
            return CAMStudyDiff(
                hasBaseline: false, baselineFingerprint: nil, currentFingerprint: currentFingerprint,
                orderChanged: false, setupChanges: [],
                toolDiffs: (current.cam?.tools ?? []).map {
                    CAMToolDiff(toolID: $0.id, name: $0.name, kind: .added, changes: [])
                },
                operationDiffs: (current.cam?.operations ?? []).enumerated().map { index, op in
                    CAMOperationDiff(operationID: op.id, name: op.name, kind: .added,
                                     baselineIndex: nil, currentIndex: index, changes: [])
                }
            )
        }
        let baselineFingerprint = try baseline.fingerprint()
        let baseTools = baseline.cam?.tools ?? [], nextTools = current.cam?.tools ?? []
        let toolDiffs = try diffItems(baseTools, nextTools, id: \.id, name: \.name) { tool in
            var copy = tool; copy.parameters = nil
            var fields = flatten(try jsonObject(copy), prefix: "")
            if let parameters = tool.parameters {
                fields.merge(flatten(parameters: parameters, prefix: "parameters")) { _, new in new }
            }
            return fields
        }.map { CAMToolDiff(toolID: $0.id, name: $0.name, kind: $0.kind, changes: $0.changes) }

        let baseOps = baseline.cam?.operations ?? [], nextOps = current.cam?.operations ?? []
        var orderChanged = false
        let operationDiffs = try diffItems(baseOps, nextOps, id: \.id, name: \.name) { op in
            var copy = op; copy.parameters = nil
            var fields = flatten(try jsonObject(copy), prefix: "")
            if let parameters = op.parameters {
                fields.merge(flatten(parameters: parameters, prefix: "parameters")) { _, new in new }
            }
            return fields
        }.map { item -> CAMOperationDiff in
            let moved = item.baselineIndex != item.currentIndex
            if moved, item.kind == .unchanged || item.kind == .modified { orderChanged = true }
            let kind: CAMChangeKind = moved && item.kind == .unchanged ? .reordered : item.kind
            return CAMOperationDiff(operationID: item.id, name: item.name, kind: kind,
                                    baselineIndex: item.baselineIndex, currentIndex: item.currentIndex, changes: item.changes)
        }

        var baseSetup = try jsonObject(baseline)
        var nextSetup = try jsonObject(current)
        for key in ["cam", "id"] { baseSetup.removeValue(forKey: key); nextSetup.removeValue(forKey: key) }
        let setupChanges = changes(between: flatten(baseSetup, prefix: ""), and: flatten(nextSetup, prefix: ""))
        if baselineFingerprint != currentFingerprint, !orderChanged,
           baseOps.map(\.id) != nextOps.map(\.id) {
            orderChanged = true
        }
        return CAMStudyDiff(hasBaseline: true, baselineFingerprint: baselineFingerprint,
                            currentFingerprint: currentFingerprint, orderChanged: orderChanged,
                            setupChanges: setupChanges, toolDiffs: toolDiffs, operationDiffs: operationDiffs)
    }

    private struct ItemDiff {
        var id: String, name: String, kind: CAMChangeKind
        var baselineIndex: Int?, currentIndex: Int?
        var changes: [CAMFieldChange]
    }
    private static func diffItems<T>(_ base: [T], _ next: [T], id: KeyPath<T, String>, name: KeyPath<T, String>,
                                     fields: (T) throws -> [String: String]) throws -> [ItemDiff] {
        let baseIndex = Dictionary(uniqueKeysWithValues: base.enumerated().map { ($0.element[keyPath: id], $0.offset) })
        let nextIndex = Dictionary(uniqueKeysWithValues: next.enumerated().map { ($0.element[keyPath: id], $0.offset) })
        let baseFields = Dictionary(uniqueKeysWithValues: try base.map { ($0[keyPath: id], try fields($0)) })
        let nextFields = Dictionary(uniqueKeysWithValues: try next.map { ($0[keyPath: id], try fields($0)) })
        var result: [ItemDiff] = []
        for item in next {
            let key = item[keyPath: id]
            guard let old = baseFields[key] else {
                result.append(ItemDiff(id: key, name: item[keyPath: name], kind: .added,
                                       baselineIndex: nil, currentIndex: nextIndex[key], changes: []))
                continue
            }
            let updated = nextFields[key] ?? [:]
            let delta = changes(between: old, and: updated)
            result.append(ItemDiff(id: key, name: item[keyPath: name], kind: delta.isEmpty ? .unchanged : .modified,
                                   baselineIndex: baseIndex[key], currentIndex: nextIndex[key], changes: delta))
        }
        for item in base where nextIndex[item[keyPath: id]] == nil {
            result.append(ItemDiff(id: item[keyPath: id], name: item[keyPath: name], kind: .removed,
                                   baselineIndex: baseIndex[item[keyPath: id]], currentIndex: nil, changes: []))
        }
        return result
    }

    private static func changes(between before: [String: String], and after: [String: String]) -> [CAMFieldChange] {
        let keys = Set(before.keys).union(after.keys).sorted { rank($0) < rank($1) || (rank($0) == rank($1) && $0 < $1) }
        return keys.compactMap { key in
            let a = before[key], b = after[key]
            return a == b ? nil : CAMFieldChange(path: key, before: a, after: b)
        }
    }
    private static func rank(_ path: String) -> Int {
        switch path {
        case "name": return 0
        case "enabled": return 1
        case "strategy": return 2
        case "toolID": return 3
        default: return 10
        }
    }

    private static func jsonObject<T: Encodable>(_ value: T) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: ManufacturingStudy.encoder.encode(value)) as? [String: Any] else {
            throw ManufacturingError.invalid("CAM review encoding")
        }
        return object
    }
    private static func flatten(_ object: [String: Any], prefix: String) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in object {
            let path = prefix.isEmpty ? key : prefix + "." + key
            if let nested = value as? [String: Any] {
                result.merge(flatten(nested, prefix: path)) { _, new in new }
            } else if let array = value as? [Any] {
                if array.count <= 8, array.allSatisfy({ !($0 is [Any]) && !($0 is [String: Any]) }) {
                    result[path] = "[" + array.map(describe).joined(separator: ", ") + "]"
                } else {
                    let data = (try? JSONSerialization.data(withJSONObject: array, options: [.sortedKeys])) ?? Data()
                    result[path] = "\(array.count) · #\(ManufacturingStudy.digest(data).prefix(8))"
                }
            } else {
                result[path] = describe(value)
            }
        }
        return result
    }
    private static func flatten(parameters: ManufacturingParameterSet, prefix: String) -> [String: String] {
        Dictionary(uniqueKeysWithValues: parameters.values.map { ($0.key.isEmpty ? prefix : prefix + "." + $0.key, describe($0.value)) })
    }
    private static func describe(_ value: ManufacturingParameterValue) -> String {
        switch value {
        case .null: return "null"
        case .boolean(let flag): return flag ? "true" : "false"
        case .integer(let integer): return String(integer)
        case .number(let double): return describe(NSNumber(value: double))
        case .string(let string): return string.isEmpty ? "\"\"" : string
        case .array(let items):
            if items.count <= 8 { return "[" + items.map(describe).joined(separator: ", ") + "]" }
            let data = (try? ManufacturingStudy.encoder.encode(items)) ?? Data()
            return "\(items.count) · #\(ManufacturingStudy.digest(data).prefix(8))"
        case .object:
            let data = (try? ManufacturingStudy.encoder.encode(value)) ?? Data()
            return "#\(ManufacturingStudy.digest(data).prefix(8))"
        }
    }
    private static func describe(_ value: Any) -> String {
        if value is NSNull { return "null" }
        if let number = value as? NSNumber {
            // JSONSerialization bridges 0/1 as NSNumber, which also casts to
            // Bool in Swift. Check the CoreFoundation type before formatting.
            if CFGetTypeID(number) == CFBooleanGetTypeID() { return number.boolValue ? "true" : "false" }
            let double = number.doubleValue
            if double == 0 { return "0" }
            if double.rounded() == double, abs(double) < 1e15 { return String(format: "%.0f", double) }
            var text = String(format: "%.6f", double)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text
        }
        if let string = value as? String { return string.isEmpty ? "\"\"" : string }
        return String(describing: value)
    }
}

/// Bilingual labels for known typed CAM fields; unknown/vendor keys stay visible.
public enum CAMFieldLabels {
    public static func title(for path: String) -> (zh: String, en: String) {
        if path.hasPrefix("parameters.") {
            let id = String(path.dropFirst("parameters.".count))
            if let descriptor = ManufacturingParameterCatalog.standard.lookup(id) {
                return (descriptor.nameZH, descriptor.nameEN)
            }
            return ("扩展参数 \(id)", "Extension \(id)")
        }
        if path.hasPrefix("stock.") { return ("毛坯 · " + path.dropFirst(6), "Stock · " + path.dropFirst(6)) }
        if path.hasPrefix("fixtures") { return ("夹具", "Fixtures") }
        if path.hasPrefix("source.") { return ("来源 · " + path.dropFirst(7), "Source · " + path.dropFirst(7)) }
        if path.hasPrefix("turning") { return ("车削 · " + path, "Turning · " + path) }
        if path.hasPrefix("milling") { return ("动力铣槽 · " + path, "Live-tool milling · " + path) }
        if path.hasPrefix("machineSetup") { return ("机床与坐标系", "Machine setup") }
        switch path {
        case "name": return ("名称", "Name")
        case "enabled": return ("启用状态", "Enabled")
        case "strategy": return ("加工策略", "Strategy")
        case "toolID": return ("刀具", "Tool")
        case "kind": return ("刀形", "Tool shape")
        case "diameterMM": return ("直径", "Diameter")
        case "cuttingLengthMM": return ("有效刃长", "Cutting length")
        case "tipAngleDegrees": return ("钻尖夹角", "Tip angle")
        case "gaugeLengthMM": return ("量规长度", "Gauge length")
        case "flutes": return ("刃数", "Flutes")
        case "assembly": return ("刀杆与刀柄总成", "Shank and holder assembly")
        case "frame.originMM": return ("表面原点 XYZ", "Surface origin XYZ")
        case "frame.axis": return ("单位刀轴", "Unit tool axis")
        case "frame.xDirection": return ("单位 U 方向", "Unit U direction")
        case "minUVMM": return ("UV 下界", "UV minimum")
        case "maxUVMM": return ("UV 上界", "UV maximum")
        case "centerUVMM": return ("圆心 UV", "Center UV")
        case "radiusMM": return ("圆半径", "Circle radius")
        case "contourUVMM": return ("轮廓顶点", "Contour vertices")
        case "holesUVMM": return ("孔位列表", "Hole positions")
        case "depthMM": return ("加工深度", "Depth")
        case "stepDownMM": return ("轴向切深", "Step down")
        case "stepOverMM": return ("横向步距", "Step over")
        case "wallStockMM": return ("侧壁留量", "Wall stock")
        case "floorStockMM": return ("底面留量", "Floor stock")
        case "breakThroughMM": return ("突破量", "Breakthrough")
        case "clearanceMM": return ("安全高度", "Clearance")
        case "feedMMPerMinute": return ("切削进给", "Cut feed")
        case "plungeFeedMMPerMinute": return ("下刀进给", "Plunge feed")
        case "rapidMMPerMinute": return ("快移速度", "Rapid speed")
        case "dwellSeconds": return ("停留时间", "Dwell")
        case "cycle": return ("孔循环", "Hole cycle")
        case "peckDepthMM": return ("分层深度", "Peck depth")
        case "chipBreakRetractMM": return ("短退量", "Chip-break retract")
        case "climb": return ("顺铣", "Climb cutting")
        case "springPasses": return ("重复精修", "Spring passes")
        case "acSeed": return ("A/C 初始关节", "A/C joint seed")
        case "cutting.mode": return ("进给方式", "Feed mode")
        case "cutting.toolSpindleRPM": return ("刀具主轴转速", "Tool spindle RPM")
        case "cutting.feedPerToothMM": return ("每齿进给", "Feed per tooth")
        case "cutting.feedPerRevolutionMM": return ("每转进给", "Feed per revolution")
        case "acMotion": return ("五轴运动", "Five-axis motion")
        case "processRequirements", "processAssessmentEnabled": return ("工艺要求", "Process requirements")
        default: return (path, path)
        }
    }
}

// MARK: - Toolpath and geometry validity

public enum CAMValiditySeverity: String, Codable, Equatable, Sendable, Comparable {
    case info, warning, error
    public static func < (lhs: Self, rhs: Self) -> Bool {
        let order: [Self] = [.info, .warning, .error]
        return order.firstIndex(of: lhs)! < order.firstIndex(of: rhs)!
    }
}

public struct CAMValidityFinding: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var code: String
    public var severity: CAMValiditySeverity
    public var operationID: String?
    public var operationName: String?
    public var toolID: String?
    public var messageZH: String
    public var messageEN: String
    public var measuredMM: Double?
    public var limitMM: Double?
}

public struct CAMGeometryValidityReport: Codable, Equatable, Sendable {
    public var studyFingerprint: String
    public var artifactFingerprint: String?
    public var hasCurrentArtifact: Bool
    public var checkedOperationCount: Int
    public var checkedPathCount: Int
    public var findings: [CAMValidityFinding]

    public var hasErrors: Bool { findings.contains { $0.severity == .error } }
    public var hasWarnings: Bool { findings.contains { $0.severity == .warning } }
    public var errorCount: Int { findings.filter { $0.severity == .error }.count }
    public var warningCount: Int { findings.filter { $0.severity == .warning }.count }

    /// Static setup checks always run. When an artifact is supplied, its
    /// source fingerprint and actual cam-* paths/collisions are checked too.
    public static func evaluate(study: ManufacturingStudy, artifact: ManufacturingArtifact? = nil) throws -> CAMGeometryValidityReport {
        let fingerprint = try study.fingerprint()
        var findings: [CAMValidityFinding] = []
        var checkedPaths = 0
        let enabled = study.cam?.enabledOperations ?? []
        let tools = study.cam?.tools ?? []
        let stock = study.stock
        let bounds = stock.bounds
        let tolerance = 1e-6

        func add(_ code: String, _ severity: CAMValiditySeverity, _ op: ManufacturingCAM.Operation?,
                 _ zh: String, _ en: String, measured: Double? = nil, limit: Double? = nil) {
            let key = code + ":" + (op?.id ?? "study") + ":" + (findings.count.description)
            findings.append(CAMValidityFinding(id: key, code: code, severity: severity,
                                               operationID: op?.id, operationName: op?.name, toolID: op?.toolID,
                                               messageZH: zh, messageEN: en, measuredMM: measured, limitMM: limit))
        }
        func radiusLimit(atZ z: Double) -> Double {
            guard !stock.isBox else { return 0 }
            guard study.turning.enabled, let first = study.profile.first, let last = study.profile.last,
                  z >= first.zMM - tolerance, z <= last.zMM + tolerance else { return stock.radiusMM }
            for (a, b) in zip(study.profile, study.profile.dropFirst()) where z >= a.zMM - tolerance && z <= b.zMM + tolerance {
                let span = b.zMM - a.zMM
                return span > tolerance ? a.radiusMM + (b.radiusMM - a.radiusMM) * ((z - a.zMM) / span) : max(a.radiusMM, b.radiusMM)
            }
            return stock.radiusMM
        }
        func insideStock(_ p: [Double]) -> Bool {
            guard p.count == 3 else { return false }
            if p[2] < bounds.min[2] - tolerance || p[2] > bounds.max[2] + tolerance { return false }
            if stock.isBox {
                return p[0] >= bounds.min[0] - tolerance && p[0] <= bounds.max[0] + tolerance &&
                       p[1] >= bounds.min[1] - tolerance && p[1] <= bounds.max[1] + tolerance
            }
            return hypot(p[0], p[1]) <= radiusLimit(atZ: p[2]) + tolerance
        }
        func cross(_ a: [Double], _ b: [Double]) -> [Double] {
            [a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]]
        }
        func world(_ op: ManufacturingCAM.Operation, _ uv: [Double]) -> [Double]? {
            let u = op.frame.xDirection, o = op.frame.originMM
            guard u.count == 3, o.count == 3, op.frame.axis.count == 3, uv.count == 2 else { return nil }
            let v = cross(op.frame.axis, u)
            return (0..<3).map { o[$0] + uv[0]*u[$0] + uv[1]*v[$0] }
        }

        for op in enabled {
            guard let tool = tools.first(where: { $0.id == op.toolID }) else {
                add("missingTool", .error, op, "未找到引用刀具。", "Referenced tool is missing.")
                continue
            }
            if !tool.supports(strategy: op.strategy) {
                add("incompatibleTool", .error, op,
                    "\(tool.name)（\(tool.kind)）不适用于 \(op.strategy)。",
                    "\(tool.name) (\(tool.kind)) cannot run \(op.strategy).")
            }
            do { try op.validate(tool: tool, hasMesh: study.cam?.partMesh != nil) }
            catch { add("invalidParameters", .error, op, "工序参数无效：\(error.localizedDescription)", "Invalid operation parameters: \(error.localizedDescription)") }

            if op.strategy != "surfaceRaster", op.depthMM > tool.cuttingLengthMM + tolerance {
                add("depthExceedsFlute", .error, op,
                    String(format: "加工深度 %.3f mm 超过有效刃长 %.3f mm。", op.depthMM, tool.cuttingLengthMM),
                    String(format: "Depth %.3f mm exceeds cutting length %.3f mm.", op.depthMM, tool.cuttingLengthMM),
                    measured: op.depthMM, limit: tool.cuttingLengthMM)
            }
            if op.strategy != "drill", op.strategy != "surfaceRaster", op.stepDownMM > tool.cuttingLengthMM + tolerance {
                add("stepDownExceedsFlute", .warning, op,
                    String(format: "轴向切深 %.3f mm 超过有效刃长 %.3f mm。", op.stepDownMM, tool.cuttingLengthMM),
                    String(format: "Step down %.3f mm exceeds cutting length %.3f mm.", op.stepDownMM, tool.cuttingLengthMM),
                    measured: op.stepDownMM, limit: tool.cuttingLengthMM)
            }
            if ["face", "pocket", "surfaceRaster"].contains(op.strategy), op.stepOverMM > tool.diameterMM + tolerance {
                add("stepOverExceedsDiameter", .warning, op,
                    String(format: "横向步距 %.3f mm 大于刀具直径 %.3f mm，会留下未切削脊。", op.stepOverMM, tool.diameterMM),
                    String(format: "Step over %.3f mm exceeds cutter diameter %.3f mm and leaves uncut ridges.", op.stepOverMM, tool.diameterMM),
                    measured: op.stepOverMM, limit: tool.diameterMM)
            }
            if ["pocket", "contour"].contains(op.strategy), op.contourUVMM.isEmpty, op.radiusMM <= tool.diameterMM / 2 + tolerance {
                add("pocketSmallerThanTool", .error, op,
                    String(format: "圆特征半径 %.3f mm 不大于刀具半径 %.3f mm。", op.radiusMM, tool.diameterMM / 2),
                    String(format: "Circle radius %.3f mm is not larger than cutter radius %.3f mm.", op.radiusMM, tool.diameterMM / 2),
                    measured: op.radiusMM, limit: tool.diameterMM / 2)
            }
            if op.acSeed != nil, tool.gaugeLengthMM == nil {
                add("missingGaugeLength", .error, op, "A/C 五轴求解需要先在刀具库填写量规长度。", "A/C solving requires a tool gauge length.")
            }

            let origin = op.frame.originMM
            if !["surfaceRaster", "swarf"].contains(op.strategy), origin.count == 3, origin[2] - op.depthMM < bounds.min[2] - tolerance {
                let bottom = origin[2] - op.depthMM
                add("depthBelowStockBottom", .warning, op,
                    String(format: "切削底面 Z %.3f mm 低于毛坯下界 %.3f mm，请确认装夹与穿出意图。", bottom, bounds.min[2]),
                    String(format: "Cut bottom Z %.3f mm is below stock bottom %.3f mm; check fixturing and intent.", bottom, bounds.min[2]),
                    measured: bottom, limit: bounds.min[2])
            }

            func checkPlanarBounds() {
                guard op.minUVMM.count == 2, op.maxUVMM.count == 2 else { return }
                let corners = [[op.minUVMM[0], op.minUVMM[1]], [op.maxUVMM[0], op.minUVMM[1]],
                               [op.maxUVMM[0], op.maxUVMM[1]], [op.minUVMM[0], op.maxUVMM[1]]].compactMap { world(op, $0) }
                if !corners.isEmpty, !corners.contains(where: insideStock) {
                    add("featureOutsideStock", .warning, op, "加工区域完全位于毛坯之外，不会去除材料。", "The machining region lies completely outside stock and removes no material.")
                } else if !corners.isEmpty, !corners.allSatisfy(insideStock) {
                    add("featureOverhangsStock", .info, op, "加工区域部分伸出毛坯边界（面铣/曲面边界常见）。", "Part of the region extends beyond stock (common for facing and surface boundaries).")
                }
            }
            switch op.strategy {
            case "face": checkPlanarBounds()
            case "pocket", "contour":
                if op.centerUVMM.count == 2 {
                    let center = world(op, op.centerUVMM)
                    let samples = (0..<8).compactMap { i -> [Double]? in
                        let angle = Double(i) * .pi / 4
                        return world(op, [op.centerUVMM[0] + op.radiusMM * cos(angle), op.centerUVMM[1] + op.radiusMM * sin(angle)])
                    }
                    if center.map({ !insideStock($0) }) == true, !samples.contains(where: insideStock) {
                        add("featureOutsideStock", .warning, op, "圆特征完全位于毛坯之外，不会去除材料。", "The circular feature lies completely outside stock and removes no material.")
                    } else if !samples.isEmpty, !samples.allSatisfy(insideStock) {
                        add("featureOverhangsStock", .info, op, "圆特征部分伸出毛坯边界，请核对是否意图开放轮廓。", "Part of the circle extends beyond stock; check whether an open boundary is intended.")
                    }
                }
            case "drill":
                let tipHeight = tool.kind == "drill" ? (tool.diameterMM / 2) / tan((tool.tipAngleDegrees ?? 118) * .pi / 360) : 0
                let axial = op.depthMM + op.breakThroughMM + tipHeight
                if axial > tool.cuttingLengthMM + tolerance {
                    add("drillTipExceedsFlute", .error, op,
                        String(format: "孔深、突破量与钻尖高度合计 %.3f mm，超过有效刃长 %.3f mm。", axial, tool.cuttingLengthMM),
                        String(format: "Depth, breakthrough and drill tip total %.3f mm, exceeding cutting length %.3f mm.", axial, tool.cuttingLengthMM),
                        measured: axial, limit: tool.cuttingLengthMM)
                }
                let outside = op.holesUVMM.compactMap { world(op, $0) }.filter { !insideStock($0) }
                if !outside.isEmpty {
                    add("holeOutsideStock", .error, op,
                        "\(outside.count) 个孔位中心位于毛坯之外。", "\(outside.count) hole center(s) lie outside stock.")
                }
            case "surfaceRaster", "swarf":
                if op.strategy == "surfaceRaster" { checkPlanarBounds() }
                guard let mesh = study.cam?.partMesh else {
                    add("missingReferenceMesh", .error, op, "缺少曲面参考网格。", "Reference mesh is missing.")
                    continue
                }
                let valid = mesh.vertices.filter { $0.count == 3 }
                if let first = valid.first, op.minUVMM.count == 2, op.maxUVMM.count == 2 {
                    var low = first, high = first
                    for p in valid { for i in 0..<3 { low[i] = min(low[i], p[i]); high[i] = max(high[i], p[i]) } }
                    let corners = [[op.minUVMM[0], op.minUVMM[1]], [op.maxUVMM[0], op.minUVMM[1]],
                                   [op.maxUVMM[0], op.maxUVMM[1]], [op.minUVMM[0], op.maxUVMM[1]]].compactMap { world(op, $0) }
                    let overlaps = corners.contains { p in
                        p[0] >= low[0] - op.clearanceMM && p[0] <= high[0] + op.clearanceMM &&
                        p[1] >= low[1] - op.clearanceMM && p[1] <= high[1] + op.clearanceMM
                    }
                    if !overlaps {
                        add("meshBoundsMismatch", .warning, op, "工序 UV 范围与参考网格 XY 包围盒不重叠。", "Operation UV bounds do not overlap the reference mesh XY bounds.")
                    }
                }
            default: break
            }
        }

        var artifactFingerprint: String?
        var hasCurrentArtifact = false
        if let artifact {
            artifactFingerprint = artifact.inputSHA256
            hasCurrentArtifact = artifact.studyID == study.id && artifact.inputSHA256 == fingerprint
            if !hasCurrentArtifact {
                add("staleArtifact", .error, nil,
                    "现有刀路对应旧版工序或几何，已失效；请重新生成后再仿真或导出刀路。",
                    "The existing toolpaths belong to an older setup or geometry and are stale. Regenerate before simulation or toolpath export.")
            } else {
                do {
                    try artifact.result.validate(for: study)
                    let camPaths = artifact.result.paths.filter { $0.kind.hasPrefix("cam-") }
                    checkedPaths = camPaths.count
                    for op in enabled {
                        let own = camPaths.filter { $0.operationID == op.id }
                        if own.isEmpty {
                            add("missingToolpath", .error, op, "已启用工序没有生成刀路。", "The enabled operation produced no toolpaths.")
                        }
                        if let tool = tools.first(where: { $0.id == op.toolID }), op.frame.axis.count == 3, op.frame.originMM.count == 3 {
                            let axis = op.frame.axis, origin = op.frame.originMM
                            let deepest = own.filter { $0.moveType == "cut" || $0.moveType == "plunge" }
                                .flatMap(\.points).filter { $0.count == 3 }.map { p in
                                    zip(origin, p).enumerated().reduce(0.0) { $0 + ($1.element.0 - $1.element.1) * axis[$1.offset] }
                                }.max() ?? 0
                            if deepest > tool.cuttingLengthMM + 0.05 {
                                add("toolpathExceedsFlute", .error, op,
                                    String(format: "实际刀路轴向深入 %.3f mm，超过刀具有效刃长 %.3f mm。", deepest, tool.cuttingLengthMM),
                                    String(format: "Actual toolpath reaches %.3f mm axially, beyond the %.3f mm cutting length.", deepest, tool.cuttingLengthMM),
                                    measured: deepest, limit: tool.cuttingLengthMM)
                            }
                        }
                    }
                    for collision in artifact.result.collisions {
                        let op = enabled.first { $0.id == collision.operation || collision.operation == "cam:" + $0.id }
                        let target = collision.targetKind == "stock" ? "剩余材料" : collision.component
                        let targetEN = collision.targetKind == "stock" ? "remaining stock" : collision.component
                        switch collision.state {
                        case "intersecting":
                            add("collisionIntersecting", .error, op,
                                "刀路采样与\(target)相交：\(collision.message)",
                                "Sampled toolpath intersects \(targetEN): \(collision.message)")
                        case "clearance":
                            add("collisionClearance", .warning, op,
                                "刀路与\(target)间隙不足：\(collision.message)",
                                "Insufficient clearance to \(targetEN): \(collision.message)")
                        case "clear": break
                        default:
                            add("collisionUnresolved", .warning, op,
                                "与\(target)的查询未决：\(collision.message)",
                                "Unresolved query against \(targetEN): \(collision.message)")
                        }
                    }
                    if let reports = artifact.result.camReport {
                        for report in reports where report.removedMM3 <= 1e-6 {
                            let op = enabled.first { $0.id == report.operationID }
                            add("noMaterialRemoved", .warning, op,
                                "该工序仿真去除量为 0 mm³，请核对刀路是否落在余料上。",
                                "This operation removed 0 mm³; check whether the toolpath meets remaining stock.")
                        }
                    }
                } catch {
                    add("invalidArtifact", .error, nil,
                        "刀路结果未通过一致性校验：\(error.localizedDescription)",
                        "Toolpath result failed consistency validation: \(error.localizedDescription)")
                }
            }
        }
        return CAMGeometryValidityReport(studyFingerprint: fingerprint, artifactFingerprint: artifactFingerprint,
                                         hasCurrentArtifact: hasCurrentArtifact, checkedOperationCount: enabled.count,
                                         checkedPathCount: checkedPaths, findings: findings)
    }
}

// MARK: - Reusable operation templates

public struct CAMOperationTemplate: Codable, Equatable, Sendable, Identifiable {
    public var formatVersion = 1
    public var id: String
    public var name: String
    public var notes: String
    public var strategy: String
    public var requiredToolKind: String?
    public var nominalToolDiameterMM: Double?
    public var requiresGaugeLength: Bool
    public var operation: ManufacturingCAM.Operation
    public var createdAt: Date
    public var updatedAt: Date

    public init(id: String = UUID().uuidString.lowercased(), name: String, notes: String = "",
                operation: ManufacturingCAM.Operation, tool: ManufacturingCAM.Tool? = nil, now: Date = Date()) {
        self.id = id; self.name = name; self.notes = notes
        self.strategy = operation.strategy
        self.requiredToolKind = tool?.kind
        self.nominalToolDiameterMM = tool?.diameterMM
        self.requiresGaugeLength = operation.acSeed != nil
        var captured = operation
        captured.name = name; captured.enabled = true
        self.operation = captured
        self.createdAt = now; self.updatedAt = now
    }
    private enum CodingKeys: String, CodingKey {
        case formatVersion, id, name, notes, strategy, requiredToolKind, nominalToolDiameterMM, requiresGaugeLength, operation, createdAt, updatedAt
    }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.defaulted(Int.self, forKey: .formatVersion, to: 1)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        notes = try c.defaulted(String.self, forKey: .notes, to: "")
        strategy = try c.decode(String.self, forKey: .strategy)
        requiredToolKind = try c.decodeIfPresent(String.self, forKey: .requiredToolKind)
        nominalToolDiameterMM = try c.decodeIfPresent(Double.self, forKey: .nominalToolDiameterMM)
        requiresGaugeLength = try c.defaulted(Bool.self, forKey: .requiresGaugeLength, to: false)
        operation = try c.decode(ManufacturingCAM.Operation.self, forKey: .operation)
        createdAt = try c.decode(Date.self, forKey: .createdAt)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }
    public func validate() throws {
        try CAMCheck.require(formatVersion == 1 && CAMCheck.id(id) && !name.isEmpty && name.utf8.count <= 512 && notes.utf8.count <= 4096, "template identity")
        try CAMCheck.require(["face", "pocket", "contour", "drill", "surfaceRaster", "swarf"].contains(strategy) && operation.strategy == strategy, "template strategy")
        if let diameter = nominalToolDiameterMM { try CAMCheck.positive(diameter, max: 1000, name: "template nominal diameter") }
        try CAMCheck.require(operation.toolID.utf8.count <= 96, "template tool reference")
    }
    public func isCompatible(with tool: ManufacturingCAM.Tool) -> Bool {
        tool.supports(strategy: strategy) && (!requiresGaugeLength || tool.gaugeLengthMM != nil)
    }
    /// Instantiates an independent operation with a fresh identity. The
    /// caller chooses an explicit compatible tool in the target project.
    public func instantiate(tool: ManufacturingCAM.Tool, frame: ManufacturingCAM.Frame? = nil, name: String? = nil) throws -> ManufacturingCAM.Operation {
        try validate()
        try tool.validate()
        guard tool.supports(strategy: strategy) else {
            throw ManufacturingError.invalid("CAM template: tool \(tool.name) does not support \(strategy)")
        }
        if requiresGaugeLength, tool.gaugeLengthMM == nil {
            throw ManufacturingError.invalid("CAM template: five-axis template requires a tool gauge length")
        }
        var copy = operation
        copy.id = UUID().uuidString.lowercased()
        copy.name = name ?? self.name
        copy.enabled = true
        copy.toolID = tool.id
        if let frame { copy.frame = frame }
        if let parameters = copy.parameters {
            copy.parameters = try synchronize(parameters: parameters, of: copy)
        }
        return copy
    }

    /// Built-in editable starting points; never presented as cutting recommendations.
    public static var builtIns: [CAMOperationTemplate] {
        let stamp = Date(timeIntervalSince1970: 0)
        var face = ManufacturingCAM.Operation(name: "标准面铣", strategy: "face", toolID: "")
        face.minUVMM = [-10, -8]; face.maxUVMM = [10, 8]; face.depthMM = 0.5; face.stepDownMM = 0.5; face.stepOverMM = 2
        var pocket = ManufacturingCAM.Operation(name: "圆形型腔", strategy: "pocket", toolID: "")
        pocket.centerUVMM = [0, 0]; pocket.radiusMM = 5; pocket.depthMM = 2; pocket.stepDownMM = 0.5; pocket.stepOverMM = 1.5
        var peck = ManufacturingCAM.Operation(name: "啄钻深孔", strategy: "drill", toolID: "")
        peck.holesUVMM = [[0, 0]]; peck.depthMM = 4; peck.cycle = "peck"; peck.peckDepthMM = 1
        return [
            CAMOperationTemplate(id: "builtin-face", name: "标准面铣", notes: "可编辑示例：按毛坯范围调整 UV 与切深。",
                                 operation: face, tool: .researchExample(kind: "flatEndMill"), now: stamp),
            CAMOperationTemplate(id: "builtin-pocket", name: "圆形型腔", notes: "可编辑示例：设置圆心、半径与分层切深。",
                                 operation: pocket, tool: .researchExample(kind: "flatEndMill"), now: stamp),
            CAMOperationTemplate(id: "builtin-peck-drill", name: "啄钻深孔", notes: "可编辑示例：全退啄钻，按钻头与孔深调整。",
                                 operation: peck, tool: .researchExample(kind: "drill"), now: stamp)
        ]
    }
}

public struct CAMOperationTemplateLibrary: Codable, Equatable, Sendable {
    public static let byteLimit = 2_000_000
    public static let capacity = 64
    public var formatVersion = 1
    public var templates: [CAMOperationTemplate]
    public init(templates: [CAMOperationTemplate] = []) { self.templates = templates }
    private enum CodingKeys: String, CodingKey { case formatVersion, templates }
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        formatVersion = try c.defaulted(Int.self, forKey: .formatVersion, to: 1)
        templates = try c.defaulted([CAMOperationTemplate].self, forKey: .templates, to: [])
    }
    public func validate() throws {
        try CAMCheck.require(formatVersion == 1 && templates.count <= Self.capacity && Set(templates.map(\.id)).count == templates.count, "template library budget/identity")
        for template in templates { try template.validate() }
    }
    public mutating func upsert(_ template: CAMOperationTemplate, now: Date = Date()) throws {
        var value = template; value.updatedAt = now
        try value.validate()
        if let index = templates.firstIndex(where: { $0.id == value.id }) { templates[index] = value }
        else {
            try CAMCheck.require(templates.count < Self.capacity, "template library capacity")
            templates.append(value)
        }
    }
    public mutating func remove(id: String) { templates.removeAll { $0.id == id } }

    public static func fileURL(in directory: URL) -> URL { directory.appendingPathComponent("cam-templates.json") }
    public static func load(from url: URL) throws -> Self {
        guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let size = values.fileSize, size <= byteLimit else { throw ManufacturingError.archive("template library file budget") }
        let data = try Data(contentsOf: url)
        guard data.count <= byteLimit else { throw ManufacturingError.archive("template library file budget") }
        let library = try JSONDecoder().decode(Self.self, from: data)
        try library.validate()
        return library
    }
    public func save(to url: URL) throws {
        try validate()
        let data = try ManufacturingStudy.encoder.encode(self)
        guard data.count <= Self.byteLimit else { throw ManufacturingError.archive("template library file budget") }
        try ManufacturingArchive.writeVerified(data, to: url, limit: Self.byteLimit)
    }
}

// MARK: - Batch edits and sequence reordering

public struct CAMBatchEdit: Equatable, Sendable {
    public var enabled: Bool?
    public var toolID: String?
    public var clearanceMM: Double?
    public var depthMM: Double?
    public var stepDownMM: Double?
    public var stepOverMM: Double?
    public var feedMMPerMinute: Double?
    public var plungeFeedMMPerMinute: Double?
    public var feedScale: Double?
    public var spindleRPM: Double?

    public init(enabled: Bool? = nil, toolID: String? = nil, clearanceMM: Double? = nil,
                depthMM: Double? = nil, stepDownMM: Double? = nil, stepOverMM: Double? = nil,
                feedMMPerMinute: Double? = nil, plungeFeedMMPerMinute: Double? = nil,
                feedScale: Double? = nil, spindleRPM: Double? = nil) {
        self.enabled = enabled; self.toolID = toolID; self.clearanceMM = clearanceMM
        self.depthMM = depthMM; self.stepDownMM = stepDownMM; self.stepOverMM = stepOverMM
        self.feedMMPerMinute = feedMMPerMinute; self.plungeFeedMMPerMinute = plungeFeedMMPerMinute
        self.feedScale = feedScale; self.spindleRPM = spindleRPM
    }
    public var isEmpty: Bool {
        enabled == nil && toolID == nil && clearanceMM == nil && depthMM == nil && stepDownMM == nil &&
        stepOverMM == nil && feedMMPerMinute == nil && plungeFeedMMPerMinute == nil && feedScale == nil && spindleRPM == nil
    }
    public struct Result: Equatable, Sendable {
        public var study: ManufacturingStudy
        public var changedOperationIDs: [String]
        public var skipped: [String]
    }

    /// Applies one atomic edit to an explicit set of operations. Bound
    /// parameter snapshots are updated in lockstep so validation never sees
    /// conflicting typed fields and stored parameters.
    public func apply(to study: ManufacturingStudy, operationIDs: Set<String>) throws -> Result {
        guard !isEmpty else { throw ManufacturingError.invalid("CAM batch edit: no fields selected") }
        guard !operationIDs.isEmpty, let cam = study.cam,
              operationIDs.allSatisfy({ id in cam.operations.contains { $0.id == id } }) else {
            throw ManufacturingError.invalid("CAM batch edit: operation selection changed")
        }
        if let toolID {
            guard let tool = cam.tools.first(where: { $0.id == toolID }) else {
                throw ManufacturingError.invalid("CAM batch edit: target tool is missing")
            }
            for op in cam.operations where operationIDs.contains(op.id) && op.enabled && !tool.supports(strategy: op.strategy) {
                throw ManufacturingError.invalid("CAM batch edit: \(tool.name) does not support \(op.name) (\(op.strategy))")
            }
        }
        for (value, name, limit) in [(clearanceMM, "clearance", 100_000.0), (depthMM, "depth", 100_000.0),
                                     (stepDownMM, "step down", 100_000.0), (stepOverMM, "step over", 100_000.0),
                                     (feedMMPerMinute, "feed", 1_000_000.0), (plungeFeedMMPerMinute, "plunge feed", 1_000_000.0),
                                     (feedScale, "feed scale", 100.0), (spindleRPM, "spindle RPM", 100_000.0)] {
            if let value { try CAMCheck.positive(value, max: limit, name: "batch " + name) }
        }
        var draft = study, changed: [String] = [], skipped: [String] = []
        for index in draft.cam!.operations.indices where operationIDs.contains(draft.cam!.operations[index].id) {
            var op = draft.cam!.operations[index]
            let before = op
            if let enabled { op.enabled = enabled }
            if let toolID { op.toolID = toolID }
            if let clearanceMM { op.clearanceMM = clearanceMM }
            if let depthMM { op.depthMM = depthMM }
            if let stepDownMM { op.stepDownMM = stepDownMM }
            if let stepOverMM { op.stepOverMM = stepOverMM }
            if let feedMMPerMinute { op.feedMMPerMinute = feedMMPerMinute }
            if let plungeFeedMMPerMinute { op.plungeFeedMMPerMinute = plungeFeedMMPerMinute }
            if let feedScale {
                if op.cutting == nil || op.cutting?.mode == "perMinute" { op.feedMMPerMinute *= feedScale }
                else if var cutting = op.cutting {
                    switch cutting.mode {
                    case "perTooth": cutting.feedPerToothMM *= feedScale
                    case "perRevolution": cutting.feedPerRevolutionMM *= feedScale
                    default: break
                    }
                    op.cutting = cutting
                }
                op.plungeFeedMMPerMinute *= feedScale
            }
            if let spindleRPM {
                if var cutting = op.cutting { cutting.toolSpindleRPM = spindleRPM; op.cutting = cutting }
                else { skipped.append(op.name) }
            }
            if op != before {
                if let parameters = op.parameters { op.parameters = try synchronize(parameters: parameters, of: op) }
                draft.cam!.operations[index] = op
                changed.append(op.id)
            }
        }
        guard !changed.isEmpty else { throw ManufacturingError.invalid("CAM batch edit: no effective changes") }
        try draft.validate(requireOperations: false)
        return Result(study: draft, changedOperationIDs: changed, skipped: skipped)
    }
}

func synchronize(parameters: ManufacturingParameterSet, of operation: ManufacturingCAM.Operation) throws -> ManufacturingParameterSet {
    var stored = parameters
    for descriptor in ManufacturingParameterCatalog.standard.parameters {
        guard let binding = descriptor.binding, binding.hasPrefix("camOperation."),
              stored.value(descriptor.id) != nil,
              let actual = ParameterProjection.get(operation, path: String(binding.dropFirst("camOperation.".count))) else { continue }
        stored.set(descriptor.id, actual)
    }
    return stored
}

public extension ManufacturingStudy {
    /// Instantiates a template against an explicit tool in this study.
    /// Replacing keeps the original list position; appending uses the default
    /// machine surface frame so a template never inherits another part's origin.
    func applyingCAMTemplate(_ template: CAMOperationTemplate, toolID: String,
                             replacingOperationID: String? = nil, frame: ManufacturingCAM.Frame? = nil) throws -> ManufacturingStudy {
        guard var cam else { throw ManufacturingError.invalid("CAM template: no CAM setup") }
        guard let tool = cam.tools.first(where: { $0.id == toolID }) else {
            throw ManufacturingError.invalid("CAM template: tool is missing")
        }
        try CAMCheck.require(cam.operations.count < 12 || replacingOperationID != nil, "operation budget")
        let surface = frame ?? machineSetup?.coordinateFrame ?? .init(originMM: [0, 0, stock.zMaxMM])
        let op = try template.instantiate(tool: tool, frame: surface)
        if let replacingOperationID {
            guard let index = cam.operations.firstIndex(where: { $0.id == replacingOperationID }) else {
                throw ManufacturingError.invalid("CAM template: replaced operation no longer exists")
            }
            cam.operations[index] = op
        } else {
            cam.operations.append(op)
        }
        var draft = self; draft.cam = cam
        try draft.validate(requireOperations: false)
        return draft
    }
}

public enum CAMSequenceEdit {
    public static func moving(_ study: ManufacturingStudy, from: IndexSet, to: Int) throws -> ManufacturingStudy {
        guard var cam = study.cam else { throw ManufacturingError.invalid("CAM sequence: no CAM setup") }
        let count = cam.operations.count
        guard from.allSatisfy({ cam.operations.indices.contains($0) }), (0...count).contains(to) else {
            throw ManufacturingError.invalid("CAM sequence: move indices out of range")
        }
        let moving = from.sorted().map { cam.operations[$0] }
        let movingSet = Set(moving.map(\.id))
        var remaining = cam.operations.filter { !movingSet.contains($0.id) }
        let removedBefore = from.filter { $0 < to }.count
        let destination = to - removedBefore
        remaining.insert(contentsOf: moving, at: destination)
        guard remaining.map(\.id) != cam.operations.map(\.id) else { return study }
        cam.operations = remaining
        var draft = study; draft.cam = cam
        try draft.validate(requireOperations: false)
        return draft
    }
    public static func moving(_ study: ManufacturingStudy, operationID: String, by offset: Int) throws -> ManufacturingStudy {
        guard let operations = study.cam?.operations, let index = operations.firstIndex(where: { $0.id == operationID }) else {
            throw ManufacturingError.invalid("CAM sequence: operation no longer exists")
        }
        let target = index + offset
        guard operations.indices.contains(target) else { return study }
        return try moving(study, from: IndexSet(integer: index), to: offset > 0 ? target + 1 : target)
    }

    /// Moves the selected operations as one ordered block: the whole selection
    /// steps past the nearest unselected neighbour, keeping its internal order.
    /// `offset` counts whole slots, so `by: -1` is "one step earlier". A block
    /// already at the boundary is a no-op; an empty or stale selection throws.
    public static func moving(_ study: ManufacturingStudy, operationIDs: Set<String>, by offset: Int) throws -> ManufacturingStudy {
        guard offset != 0 else { return study }
        var draft = study
        for _ in 0..<offset.magnitude {
            let moved = try moveOneSlot(draft, operationIDs: operationIDs, forward: offset > 0)
            if moved == draft { break }
            draft = moved
        }
        return draft
    }

    public struct DuplicateResult: Equatable, Sendable {
        public var study: ManufacturingStudy
        public var newOperationIDs: [String]
    }

    /// Duplicates the selected operations into one adjacent block placed right
    /// after the last selected operation, in the original selection order. Each
    /// copy receives a fresh identity while every stored configuration —
    /// frame, cutting record, bound parameters and tool assignment — is carried
    /// over verbatim, so validation never sees conflicting owned fields. The
    /// twelve-operation budget is enforced before anything is inserted.
    public static func duplicating(_ study: ManufacturingStudy, operationIDs: Set<String>) throws -> DuplicateResult {
        guard var cam = study.cam else { throw ManufacturingError.invalid("CAM sequence: no CAM setup") }
        guard !operationIDs.isEmpty else { throw ManufacturingError.invalid("CAM sequence: no operations selected") }
        let originals = cam.operations.filter { operationIDs.contains($0.id) }
        guard originals.count == operationIDs.count else {
            throw ManufacturingError.invalid("CAM sequence: operation selection changed")
        }
        try CAMCheck.require(cam.operations.count + originals.count <= 12, "operation budget")
        var taken = Set(cam.operations.map(\.id))
        var copies: [ManufacturingCAM.Operation] = []
        var newIDs: [String] = []
        for original in originals {
            var copy = original
            var freshID = UUID().uuidString.lowercased()
            while taken.contains(freshID) { freshID = UUID().uuidString.lowercased() }
            taken.insert(freshID)
            copy.id = freshID
            copies.append(copy)
            newIDs.append(freshID)
        }
        let anchor = cam.operations.enumerated().filter { operationIDs.contains($1.id) }.map(\.offset).last ?? -1
        cam.operations.insert(contentsOf: copies, at: anchor + 1)
        var draft = study; draft.cam = cam
        try draft.validate(requireOperations: false)
        return DuplicateResult(study: draft, newOperationIDs: newIDs)
    }

    private static func moveOneSlot(_ study: ManufacturingStudy, operationIDs: Set<String>, forward: Bool) throws -> ManufacturingStudy {
        guard let cam = study.cam else { throw ManufacturingError.invalid("CAM sequence: no CAM setup") }
        guard !operationIDs.isEmpty else { throw ManufacturingError.invalid("CAM sequence: no operations selected") }
        let picked = cam.operations.enumerated().filter { operationIDs.contains($0.element.id) }.map(\.offset)
        guard picked.count == operationIDs.count else {
            throw ManufacturingError.invalid("CAM sequence: operation selection changed")
        }
        guard let first = picked.first, let last = picked.last,
              forward ? last + 1 < cam.operations.count : first > 0 else { return study }
        let destination = forward ? last + 2 : first - 1
        return try moving(study, from: IndexSet(picked), to: destination)
    }
}

// MARK: - Exportable review report

public enum CAMReviewReportFormat: String, Codable, Equatable, Sendable, CaseIterable {
    case markdown, json
    public var fileExtension: String { self == .json ? "json" : "md" }
}

public struct CAMReviewOperationSummary: Codable, Equatable, Sendable, Identifiable {
    public var id: String { operationID }
    public var operationID: String
    public var order: Int
    public var name: String
    public var strategy: String
    public var toolName: String
    public var enabled: Bool
    public var pathCount: Int
    public var pointCount: Int
    public var removedMM3: Double?
    public var remainingMM3: Double?
}

public struct CAMReviewResultSummary: Codable, Equatable, Sendable {
    public var isCurrent: Bool
    public var removedMM3: Double
    public var remainingMM3: Double
    public var pathCount: Int
    public var nominalSeconds: Double?
    public var intersectingCollisions: Int
    public var clearanceCollisions: Int
    public var unresolvedCollisions: Int
}

public struct CAMReviewReport: Codable, Equatable, Sendable {
    public static let scopeIdentifier = "preview-review-export-only"
    public var formatVersion = 1
    public var generatedAt: Date
    public var studyID: UUID
    public var studyName: String
    public var sourceDocumentID: String
    public var sourceRevision: Int
    public var sourceNeedsUpdate: Bool
    public var scope: String
    public var studyFingerprint: String
    public var diff: CAMStudyDiff
    public var validity: CAMGeometryValidityReport
    public var operations: [CAMReviewOperationSummary]
    public var result: CAMReviewResultSummary?
    public var limitations: [String]
    public var reportDigest: String

    private enum CodingKeys: String, CodingKey {
        case formatVersion, generatedAt, studyID, studyName, sourceDocumentID, sourceRevision, sourceNeedsUpdate
        case scope, studyFingerprint, diff, validity, operations, result, limitations, reportDigest
    }
    private struct Payload: Encodable {
        var formatVersion: Int, generatedAt: Date, studyID: UUID, studyName: String
        var sourceDocumentID: String, sourceRevision: Int, sourceNeedsUpdate: Bool, scope: String
        var studyFingerprint: String, diff: CAMStudyDiff, validity: CAMGeometryValidityReport
        var operations: [CAMReviewOperationSummary], result: CAMReviewResultSummary?, limitations: [String]
    }
    private var payload: Payload {
        Payload(formatVersion: formatVersion, generatedAt: generatedAt, studyID: studyID, studyName: studyName,
                sourceDocumentID: sourceDocumentID, sourceRevision: sourceRevision, sourceNeedsUpdate: sourceNeedsUpdate,
                scope: scope, studyFingerprint: studyFingerprint, diff: diff, validity: validity,
                operations: operations, result: result, limitations: limitations)
    }
    public func payloadEncoded() throws -> Data { try ManufacturingStudy.encoder.encode(payload) }
    public func encoded() throws -> Data { try ManufacturingStudy.encoder.encode(self) }

    public static func build(study: ManufacturingStudy, baseline: ManufacturingStudy?, artifact: ManufacturingArtifact?,
                             sourceNeedsUpdate: Bool, generatedAt: Date = Date()) throws -> CAMReviewReport {
        let diff = try CAMStudyDiff.compare(baseline: baseline, current: study)
        var validity = try CAMGeometryValidityReport.evaluate(study: study, artifact: artifact)
        // Editing a study clears the live artifact immediately, and a live CAD
        // change fences outputs before `source` is rewritten. Surface that
        // saved-result staleness explicitly even when no artifact is attached.
        if !validity.findings.contains(where: { $0.code == "staleArtifact" }),
           sourceNeedsUpdate || (artifact == nil && diff.hasBaseline && !diff.isEmpty) {
            let zh = sourceNeedsUpdate
                ? "CAD 模型已更改，需同步模型并重新生成刀路后才能仿真或导出。"
                : "已保存的刀路对应上次计算的工序版本，当前更改尚未生成；请重新生成后再仿真或导出刀路。"
            let en = sourceNeedsUpdate
                ? "The CAD model changed. Update the model and regenerate toolpaths before simulation or export."
                : "The saved toolpaths belong to the last calculated revision. Regenerate after the current changes before simulation or toolpath export."
            validity.findings.append(CAMValidityFinding(id: "staleArtifact:study:baseline", code: "staleArtifact",
                                                        severity: .error, operationID: nil, operationName: nil, toolID: nil,
                                                        messageZH: zh, messageEN: en, measuredMM: nil, limitMM: nil))
        }
        let tools = study.cam?.tools ?? []
        let camPaths = validity.hasCurrentArtifact ? (artifact?.result.paths.filter { $0.kind.hasPrefix("cam-") } ?? []) : []
        let reports = validity.hasCurrentArtifact ? (artifact?.result.camReport ?? []) : []
        let operations = (study.cam?.operations ?? []).enumerated().map { index, op -> CAMReviewOperationSummary in
            let own = camPaths.filter { $0.operationID == op.id }
            let report = reports.first { $0.operationID == op.id }
            return CAMReviewOperationSummary(
                operationID: op.id, order: index + 1, name: op.name, strategy: op.strategy,
                toolName: tools.first { $0.id == op.toolID }?.name ?? op.toolID, enabled: op.enabled,
                pathCount: own.count, pointCount: own.reduce(0) { $0 + $1.points.count },
                removedMM3: report?.removedMM3, remainingMM3: report?.remainingMM3)
        }
        let summary: CAMReviewResultSummary? = artifact.map { value in
            let current = validity.hasCurrentArtifact
            let collisions = current ? value.result.collisions : []
            return CAMReviewResultSummary(
                isCurrent: current, removedMM3: value.result.removedMM3, remainingMM3: value.result.remainingMM3,
                pathCount: value.result.paths.count, nominalSeconds: current ? value.result.cuttingTimeline?.totalSeconds : nil,
                intersectingCollisions: collisions.filter { $0.state == "intersecting" }.count,
                clearanceCollisions: collisions.filter { $0.state == "clearance" }.count,
                unresolvedCollisions: collisions.filter { !["intersecting", "clearance", "clear"].contains($0.state) }.count)
        }
        var report = CAMReviewReport(
            generatedAt: generatedAt, studyID: study.id, studyName: study.name,
            sourceDocumentID: study.source.documentID, sourceRevision: study.source.revision,
            sourceNeedsUpdate: sourceNeedsUpdate, scope: scopeIdentifier,
            studyFingerprint: diff.currentFingerprint, diff: diff, validity: validity,
            operations: operations, result: summary,
            limitations: [
                "Preview, review and local export only; never sends motion or device commands.",
                "Static geometry checks use declared stock/profile bounds and do not replace native sampling.",
                "Collision findings cover sampled poses and configured fixtures/assembly bodies only.",
                "Nominal time excludes missing links, acceleration, spindle transients, tool changes and rotary-axis time."
            ], reportDigest: "")
        report.reportDigest = ManufacturingStudy.digest(try report.payloadEncoded())
        return report
    }

    public func markdown(zh: Bool) -> String {
        func text(_ zhText: String, _ enText: String) -> String { zh ? zhText : enText }
        func value(_ raw: String?) -> String { raw ?? text("（无）", "(none)") }
        func number(_ x: Double?) -> String { x.map { String(format: "%.3f", $0) } ?? "—" }
        var lines: [String] = []
        lines.append("# " + text("CAM 工序复核报告", "CAM Operation Review Report"))
        lines.append("")
        lines.append("- **" + text("项目", "Study") + "**: \(studyName) (`\(studyID.uuidString.lowercased())`)")
        lines.append("- **" + text("来源", "Source") + "**: `\(sourceDocumentID)` @ \(sourceRevision)" + (sourceNeedsUpdate ? " · ⚠️ " + text("需要同步 CAD 模型", "CAD update required") : ""))
        lines.append("- **" + text("生成时间", "Generated") + "**: \(ISO8601DateFormatter().string(from: generatedAt))")
        lines.append("- **" + text("当前指纹", "Current fingerprint") + "**: `\(studyFingerprint)`")
        lines.append("- **" + text("基线指纹", "Baseline fingerprint") + "**: `\(diff.baselineFingerprint ?? text("无已保存基线", "none"))`")
        lines.append("- **" + text("报告摘要 SHA-256", "Report digest SHA-256") + "**: `\(reportDigest)`")
        lines.append("- **" + text("范围", "Scope") + "**: `\(scope)` — " + text("仅供预览、复核与本地导出，不控制任何机床或设备。", "Preview, review and local export only; no machine or device control."))
        lines.append("")
        lines.append("## 1. " + text("差异对比", "Operation comparison"))
        if !diff.hasBaseline {
            lines.append(text("尚无已保存的计算结果作为基线；当前工序均视为新增。", "No saved result exists as a baseline; current operations are treated as added."))
        } else if diff.isEmpty {
            lines.append(text("当前设置与已保存基线一致，无差异。", "Current setup matches the saved baseline; no differences."))
        } else {
            if !diff.setupChanges.isEmpty {
                lines.append("### " + text("工件与装夹设置", "Setup changes"))
                for change in diff.setupChanges {
                    let label = CAMFieldLabels.title(for: change.path)
                    lines.append("- `\(change.path)` (\(text(label.zh, label.en))): `\(value(change.before))` → `\(value(change.after))`")
                }
            }
            if !diff.toolDiffs.isEmpty {
                lines.append("### " + text("刀具变化", "Tool changes"))
                for item in diff.toolDiffs {
                    lines.append("- **\(item.name)** (`\(item.id)`): \(item.kind.rawValue)")
                    for change in item.changes {
                        let label = CAMFieldLabels.title(for: change.path)
                        lines.append("  - \(text(label.zh, label.en)) (`\(change.path)`): `\(value(change.before))` → `\(value(change.after))`")
                    }
                }
            }
            if diff.orderChanged { lines.append("- ⚠️ " + text("工序执行顺序已调整，原刀路材料顺序失效。", "Operation order changed; prior material chronology is stale.")) }
            for item in diff.operationDiffs where item.kind != .unchanged {
                let position = item.currentIndex.map { "#\($0 + 1)" } ?? item.baselineIndex.map { "#\($0 + 1) " + text("（原）", "(was)") } ?? ""
                lines.append("- **\(item.name)** \(position) (`\(item.operationID)`): \(item.kind.rawValue)")
                for change in item.changes {
                    let label = CAMFieldLabels.title(for: change.path)
                    lines.append("  - \(text(label.zh, label.en)) (`\(change.path)`): `\(value(change.before))` → `\(value(change.after))`")
                }
            }
        }
        lines.append("")
        lines.append("## 2. " + text("刀路与几何有效性", "Toolpath and geometry validity"))
        if validity.findings.isEmpty {
            lines.append("✅ " + text("未发现静态几何或已核对刀路问题。", "No static geometry or verified toolpath issues found."))
        } else {
            for finding in validity.findings {
                let icon = finding.severity == .error ? "❌" : finding.severity == .warning ? "⚠️" : "ℹ️"
                let prefix = finding.operationName.map { "**\($0)** · " } ?? ""
                lines.append("- \(icon) [\(finding.code)] \(prefix)\(text(finding.messageZH, finding.messageEN))")
            }
        }
        lines.append("")
        lines.append("## 3. " + text("工序摘要", "Operation summary"))
        lines.append("| # | " + text("工序", "Operation") + " | " + text("策略", "Strategy") + " | " + text("刀具", "Tool") + " | " + text("状态", "State") + " | " + text("路径/点", "Paths/pts") + " | " + text("去除 mm³", "Removed mm³") + " |")
        lines.append("| --- | --- | --- | --- | --- | --- | --- |")
        for op in operations {
            let state = op.enabled ? text("启用", "enabled") : text("停用", "disabled")
            lines.append("| \(op.order) | \(op.name) | \(op.strategy) | \(op.toolName) | \(state) | \(op.pathCount)/\(op.pointCount) | \(number(op.removedMM3)) |")
        }
        if let result {
            lines.append("")
            lines.append("## 4. " + text("计算结果", "Computed result"))
            lines.append("- " + text("与当前设置一致", "Matches current setup") + ": \(result.isCurrent ? "true" : "false (stale)")")
            lines.append("- " + text("去除 / 剩余", "Removed / remaining") + ": \(number(result.removedMM3)) / \(number(result.remainingMM3)) mm³")
            if let seconds = result.nominalSeconds {
                lines.append("- " + text("名义动作时间", "Nominal motion time") + ": \(String(format: "%.2f", seconds)) s")
            }
            lines.append("- " + text("干涉 / 间隙不足 / 未决", "Intersections / low clearance / unresolved") + ": \(result.intersectingCollisions) / \(result.clearanceCollisions) / \(result.unresolvedCollisions)")
        }
        lines.append("")
        lines.append("## 5. " + text("复核边界", "Review limitations"))
        for limit in limitations { lines.append("- \(limit)") }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
