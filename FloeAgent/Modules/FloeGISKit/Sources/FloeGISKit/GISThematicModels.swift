// SPDX-License-Identifier: MPL-2.0
import Foundation

/// Cross-platform request/result models for GIS batch attributes, spatial
/// filtering and thematic output. They carry no paths or authority; the host
/// controller still authorizes and commits every command against its original.
public enum GISScienceInputError: Error, LocalizedError, Equatable {
    case invalid(String)
    public var errorDescription: String? {
        if case .invalid(let message) = self { return message }
        return nil
    }
    static func text(_ zh: String, _ en: String) -> String {
        Locale.preferredLanguages.first?.hasPrefix("zh") == true ? zh : en
    }
}

public struct GISLayerBatchEdit: Sendable, Equatable {
    public enum Visibility: String, Sendable { case keep, show, hide }
    public enum LockState: String, Sendable { case keep, lock, unlock }

    public var layerIDs: [String]
    public var visible: Visibility = .keep
    public var locked: LockState = .keep
    public var opacity: Double?
    public var newGroup: String?
    public var styleMode: String?
    public var method: String?
    public var field: String?
    public var label: String?
    public var color: String?
    public var fill: String?
    public var fillOpacity: Double?
    public var width: Double?
    public var radius: Double?
    public var classes: Int?
    public var colors: [String]?

    public init(layerIDs: [String]) { self.layerIDs = layerIDs }

    private static func validHex(_ value: String) -> Bool {
        value.range(of: "^#[0-9a-fA-F]{6}$", options: .regularExpression) != nil
    }

    public func arguments() throws -> [String: Any] {
        var seen = Set<String>()
        let ids = layerIDs.filter { seen.insert($0).inserted }
        guard !ids.isEmpty, ids.count <= 256 else {
            throw GISScienceInputError.invalid(GISScienceInputError.text("请选择 1 至 256 个图层。", "Choose 1 to 256 layers."))
        }
        if let opacity, !(0...1).contains(opacity) || !opacity.isFinite {
            throw GISScienceInputError.invalid(GISScienceInputError.text("不透明度需在 0 到 1 之间。", "Opacity must be between 0 and 1."))
        }
        if let fillOpacity, !(0...1).contains(fillOpacity) || !fillOpacity.isFinite {
            throw GISScienceInputError.invalid(GISScienceInputError.text("填充不透明度需在 0 到 1 之间。", "Fill opacity must be between 0 and 1."))
        }
        if let width, !width.isFinite || !(0...1000).contains(width) {
            throw GISScienceInputError.invalid(GISScienceInputError.text("线宽需在 0 到 1000 之间。", "Line width must be between 0 and 1000."))
        }
        if let radius, !radius.isFinite || !(1...200).contains(radius) {
            throw GISScienceInputError.invalid(GISScienceInputError.text("点大小需在 1 到 200 之间。", "Point size must be between 1 and 200."))
        }
        if let classes, !(2...16).contains(classes) {
            throw GISScienceInputError.invalid(GISScienceInputError.text("级数需在 2 到 16 之间。", "Classes must be between 2 and 16."))
        }
        for hex in [color, fill].compactMap({ $0 }) where !Self.validHex(hex) {
            throw GISScienceInputError.invalid(GISScienceInputError.text("颜色需为 #RRGGBB 格式。", "Colors must use #RRGGBB format."))
        }
        if let colors, !colors.isEmpty {
            guard (2...16).contains(colors.count), colors.allSatisfy(Self.validHex) else {
                throw GISScienceInputError.invalid(GISScienceInputError.text("专题色带需包含 2 至 16 个 #RRGGBB 颜色。", "A thematic ramp needs 2 to 16 #RRGGBB colors."))
            }
        }
        var result: [String: Any] = ["layers": ids, "visible": visible.rawValue, "locked": locked.rawValue]
        if let opacity { result["opacity"] = opacity }
        if let newGroup { result["setGroup"] = true; result["group"] = newGroup }
        if let styleMode { result["styleMode"] = styleMode }
        if let method { result["method"] = method }
        if let field, !field.isEmpty { result["field"] = field }
        if let label, !label.isEmpty { result["label"] = label }
        if let color { result["color"] = color }
        if let fill { result["fill"] = fill }
        if let fillOpacity { result["fillOpacity"] = fillOpacity }
        if let width { result["width"] = width }
        if let radius { result["radius"] = radius }
        if let classes { result["classes"] = classes }
        if let colors, !colors.isEmpty { result["colors"] = colors }
        return result
    }
}

public struct GISFeatureBatchEdit: Sendable, Equatable {
    public var layerID: String
    public var featureIDs: [String]
    public var field: String
    public var type: String
    public var value: String
    public var onlyMissing: Bool
    public var allFeatures: Bool

    public init(layerID: String, featureIDs: [String] = [], field: String, type: String = "string", value: String, onlyMissing: Bool = false, allFeatures: Bool = false) {
        self.layerID = layerID; self.featureIDs = featureIDs; self.field = field
        self.type = type; self.value = value; self.onlyMissing = onlyMissing; self.allFeatures = allFeatures
    }

    public func arguments() throws -> [String: Any] {
        let name = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, !["__proto__", "constructor", "prototype"].contains(name) else {
            throw GISScienceInputError.invalid(GISScienceInputError.text("请使用有效的字段名。", "Use a valid field name."))
        }
        guard ["string", "number", "boolean", "json"].contains(type) else {
            throw GISScienceInputError.invalid(GISScienceInputError.text("不支持的字段类型。", "Unsupported field type."))
        }
        if type == "number", Double(value) == nil {
            throw GISScienceInputError.invalid(GISScienceInputError.text("请输入数字。", "Enter a number."))
        }
        if type == "boolean", !["true", "false", "0", "1"].contains(value.lowercased()) {
            throw GISScienceInputError.invalid(GISScienceInputError.text("请输入 true 或 false。", "Enter true or false."))
        }
        if type == "json", (try? JSONSerialization.jsonObject(with: Data(value.utf8))) == nil {
            throw GISScienceInputError.invalid(GISScienceInputError.text("请输入有效的 JSON。", "Enter valid JSON."))
        }
        var result: [String: Any] = ["layer": layerID, "field": name, "type": type, "value": value, "onlyMissing": onlyMissing]
        if !featureIDs.isEmpty { result["features"] = featureIDs }
        if allFeatures { result["all"] = true }
        return result
    }
}

public struct GISSpatialFilterRequest: Sendable, Equatable {
    public var sourceLayerID: String
    public var referenceLayerID: String
    public var predicate: String = "intersects"
    public var selectedOnly = false
    public var attributeField = ""
    public var attributeOperator = "equals"
    public var attributeValue = ""

    public init(sourceLayerID: String, referenceLayerID: String) {
        self.sourceLayerID = sourceLayerID; self.referenceLayerID = referenceLayerID
    }

    public func arguments() throws -> [String: Any] {
        guard !sourceLayerID.isEmpty, !referenceLayerID.isEmpty, sourceLayerID != referenceLayerID else {
            throw GISScienceInputError.invalid(GISScienceInputError.text("请选择两个不同的矢量图层。", "Choose two different vector layers."))
        }
        guard ["intersects", "within", "contains", "disjoint"].contains(predicate) else {
            throw GISScienceInputError.invalid(GISScienceInputError.text("不支持的空间关系。", "Unsupported spatial relation."))
        }
        var result: [String: Any] = ["layer": sourceLayerID, "target": referenceLayerID, "predicate": predicate, "selectedOnly": selectedOnly]
        let name = attributeField.trimmingCharacters(in: .whitespacesAndNewlines)
        if !name.isEmpty {
            guard ["equals", "contains", "greater", "less", "notEqual", "isNull"].contains(attributeOperator) else {
                throw GISScienceInputError.invalid(GISScienceInputError.text("不支持的查询关系。", "Unsupported query operator."))
            }
            if ["greater", "less"].contains(attributeOperator), Double(attributeValue) == nil {
                throw GISScienceInputError.invalid(GISScienceInputError.text("这个关系需要数字值。", "This operator requires a numeric value."))
            }
            result["field"] = name; result["operator"] = attributeOperator; result["value"] = attributeValue
        }
        return result
    }
}

public struct GISThematicClass: Sendable, Equatable, Identifiable {
    public let index: Int
    public let label: String
    public let color: String
    public let count: Int
    public let min: Double?
    public let max: Double?
    public var id: Int { index }
}

public struct GISThematicSummary: Sendable, Equatable {
    public let field: String
    public let mode: String
    public let method: String
    public let total: Int
    public let classified: Int
    public let missing: Int
    public let classes: [GISThematicClass]
    public let min: Double?
    public let max: Double?
    public let mean: Double?

    public static func decode(_ object: [String: Any]) throws -> GISThematicSummary {
        guard let field = object["field"] as? String, let mode = object["mode"] as? String,
              let total = (object["total"] as? NSNumber)?.intValue,
              let rows = object["classes"] as? [[String: Any]] else {
            throw GISScienceInputError.invalid(GISScienceInputError.text("专题预览结果不完整。", "The thematic preview is incomplete."))
        }
        let classes = try rows.map { row -> GISThematicClass in
            guard let index = (row["index"] as? NSNumber)?.intValue,
                  let label = row["label"] as? String, let color = row["color"] as? String,
                  let count = (row["count"] as? NSNumber)?.intValue else {
                throw GISScienceInputError.invalid(GISScienceInputError.text("专题分级不完整。", "A thematic class is incomplete."))
            }
            return GISThematicClass(index: index, label: label, color: color, count: count,
                                    min: (row["min"] as? NSNumber)?.doubleValue, max: (row["max"] as? NSNumber)?.doubleValue)
        }
        return GISThematicSummary(field: field, mode: mode, method: object["method"] as? String ?? "equal",
            total: total, classified: (object["classified"] as? NSNumber)?.intValue ?? 0,
            missing: (object["missing"] as? NSNumber)?.intValue ?? 0, classes: classes,
            min: (object["min"] as? NSNumber)?.doubleValue, max: (object["max"] as? NSNumber)?.doubleValue,
            mean: (object["mean"] as? NSNumber)?.doubleValue)
    }
}

public struct GISThematicRequest: Sendable, Equatable {
    public var layerID: String
    public var field: String
    public var mode = "graduated"
    public var method = "equal"
    public var classes = 5
    public var colors: [String] = []
    public var title = ""
    public var paper = "A4"
    public var orientation = "landscape"
    public var extentMode = "layer"
    public var format = "both"

    public init(layerID: String, field: String) { self.layerID = layerID; self.field = field }

    public func previewArguments() throws -> [String: Any] {
        _ = try GISLayerBatchEdit(layerIDs: [layerID]).arguments()
        let name = field.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, (2...16).contains(classes), ["graduated", "categorical"].contains(mode) else {
            throw GISScienceInputError.invalid(GISScienceInputError.text("请填写专题字段和 2 至 16 级分级。", "Enter a thematic field and 2 to 16 classes."))
        }
        var result: [String: Any] = ["layer": layerID, "field": name, "mode": mode, "method": method, "classes": classes]
        if !colors.isEmpty { result["colors"] = colors }
        return result
    }

    public func exportArguments() throws -> [String: Any] {
        var result = try previewArguments()
        result["format"] = format
        if !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { result["title"] = title }
        result["paper"] = paper; result["orientation"] = orientation; result["extentMode"] = extentMode
        return result
    }
}
