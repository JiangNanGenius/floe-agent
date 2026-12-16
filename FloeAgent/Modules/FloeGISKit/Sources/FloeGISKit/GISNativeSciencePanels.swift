// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import FloeHeavyEditorSupport

private func scienceText(_ zh: String, _ en: String) -> String { EditorText.t(zh, en) }

@MainActor private func runGISCommand(_ controller: HeavyEditorController, _ name: String, _ arguments: [String: Any]) async throws -> EditorJSON {
    let data = try JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys])
    return try await controller.execute(name, arguments: try EditorJSON.decode(data), expectedRevision: controller.document.revision)
}

@MainActor private func jsonObject(_ value: EditorJSON) -> [String: Any] {
    (try? JSONSerialization.jsonObject(with: value.data())) as? [String: Any] ?? [:]
}

private struct GIScienceLayerOption: Identifiable {
    let id: String
    let name: String
    let kind: String
    let locked: Bool
    let count: Int
    let fields: [String]
}

@MainActor private func scienceLayers(_ controller: HeavyEditorController) -> [GIScienceLayerOption] {
    let snapshot = controller.presentation
    let selectedFields = snapshot["selectedLayer"]["fields"].array.compactMap { $0["name"].string }
    let selectedID = snapshot["selectedLayer"]["id"].string
    return snapshot["layers"].array.map { layer in
        let id = layer["id"].string ?? ""
        return GIScienceLayerOption(id: id, name: layer["name"].string ?? id, kind: layer["kind"].string ?? "",
            locked: layer["locked"].bool ?? false, count: Int(layer["count"].number ?? 0),
            fields: id == selectedID ? selectedFields : [])
    }
}

/// Batch visibility, lock, opacity, group and shared vector styling.
@MainActor struct GISBatchLayersSheet: View {
    let controller: HeavyEditorController
    let initialLayerID: String?
    @Environment(\.dismiss) private var dismiss
    @State private var selected = Set<String>()
    @State private var visible: GISLayerBatchEdit.Visibility = .keep
    @State private var locked: GISLayerBatchEdit.LockState = .keep
    @State private var setOpacity = false
    @State private var opacity = 1.0
    @State private var setGroup = false
    @State private var group = ""
    @State private var applyStyle = false
    @State private var styleMode = "single"
    @State private var method = "equal"
    @State private var classField = ""
    @State private var labelField = ""
    @State private var color = "#2879c7"
    @State private var fill = "#2879c7"
    @State private var width = 2.0
    @State private var radius = 5.0
    @State private var classes = 5.0
    @State private var busy = false
    @State private var error: String?

    private var layers: [GIScienceLayerOption] { scienceLayers(controller) }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Button(scienceText("全选", "Select all")) { selected = Set(layers.map(\.id)) }
                        Spacer()
                        Button(scienceText("仅矢量", "Vectors only")) { selected = Set(layers.filter { $0.kind == "vector" }.map(\.id)) }
                        Spacer()
                        Button(scienceText("清空", "Clear")) { selected.removeAll() }
                    }.font(.caption).buttonStyle(.borderless)
                    ForEach(layers) { layer in
                        Toggle(isOn: Binding(get: { selected.contains(layer.id) }, set: { on in
                            if on { selected.insert(layer.id) } else { selected.remove(layer.id) }
                        })) {
                            HStack {
                                Image(systemName: layer.kind == "vector" ? "point.3.connected.trianglepath.dotted" : layer.kind == "raster" ? "square.3.layers.3d" : "square.grid.3x3")
                                    .foregroundStyle(.secondary)
                                Text(layer.name).lineLimit(1)
                                Spacer()
                                Text("\(layer.count)").font(.caption).foregroundStyle(.secondary)
                                if layer.locked { Image(systemName: "lock.fill").font(.caption).foregroundStyle(.secondary) }
                            }
                        }.accessibilityIdentifier("gis.batch.layer.\(layer.id)")
                    }
                } header: { Text(scienceText("选择图层", "Choose layers")) }

                Section(scienceText("图层状态", "Layer state")) {
                    Picker(scienceText("显示", "Visibility"), selection: $visible) {
                        Text(scienceText("保持不变", "Keep")).tag(GISLayerBatchEdit.Visibility.keep)
                        Text(scienceText("显示", "Show")).tag(GISLayerBatchEdit.Visibility.show)
                        Text(scienceText("隐藏", "Hide")).tag(GISLayerBatchEdit.Visibility.hide)
                    }
                    Picker(scienceText("锁定", "Lock"), selection: $locked) {
                        Text(scienceText("保持不变", "Keep")).tag(GISLayerBatchEdit.LockState.keep)
                        Text(scienceText("锁定", "Lock")).tag(GISLayerBatchEdit.LockState.lock)
                        Text(scienceText("解锁", "Unlock")).tag(GISLayerBatchEdit.LockState.unlock)
                    }
                    Toggle(scienceText("设置不透明度", "Set opacity"), isOn: $setOpacity)
                    if setOpacity {
                        Slider(value: $opacity, in: 0...1) { Text(scienceText("不透明度", "Opacity")) }
                    }
                    Toggle(scienceText("设置分组", "Set group"), isOn: $setGroup)
                    if setGroup { TextField(scienceText("分组名称（留空取消分组）", "Group name (empty ungroups)"), text: $group) }
                }

                Section {
                    Toggle(scienceText("统一矢量样式", "Apply shared vector style"), isOn: $applyStyle)
                    if applyStyle {
                        Picker(scienceText("渲染", "Rendering"), selection: $styleMode) {
                            Text(scienceText("单色", "Single symbol")).tag("single")
                            Text(scienceText("分类", "Categories")).tag("categorical")
                            Text(scienceText("分级", "Graduated")).tag("graduated")
                        }
                        if styleMode == "graduated" {
                            Picker(scienceText("分级方法", "Method"), selection: $method) {
                                Text(scienceText("等间隔", "Equal interval")).tag("equal")
                                Text(scienceText("分位数", "Quantile")).tag("quantile")
                            }
                        }
                        if styleMode != "single" {
                            TextField(scienceText("分类字段", "Class field"), text: $classField)
                        }
                        TextField(scienceText("标签字段（可选）", "Label field (optional)"), text: $labelField)
                        TextField(scienceText("线／点颜色 #RRGGBB", "Line / point color #RRGGBB"), text: $color)
                        TextField(scienceText("填充颜色 #RRGGBB", "Fill color #RRGGBB"), text: $fill)
                        Stepper(scienceText("级数", "Classes") + ": \(Int(classes))", value: $classes, in: 2...16, step: 1)
                        Stepper(scienceText("线宽", "Line width") + ": \(Int(width))", value: $width, in: 0...32, step: 1)
                        Stepper(scienceText("点大小", "Point size") + ": \(Int(radius))", value: $radius, in: 1...40, step: 1)
                    }
                } footer: {
                    if applyStyle { Text(scienceText("统一样式仅应用于所选矢量图层；锁定的图层需先解锁。", "Shared styling applies to selected vector layers; unlock locked layers first.")) }
                }
                if let error { Section { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) } }
            }
            .navigationTitle(scienceText("批量图层属性", "Batch layer properties"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(scienceText("取消", "Cancel")) { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(scienceText("应用", "Apply")) { Task { await apply() } }
                        .disabled(busy || selected.isEmpty)
                        .accessibilityIdentifier("gis.batch.apply")
                }
            }
            .onAppear {
                if selected.isEmpty {
                    if let initialLayerID, layers.contains(where: { $0.id == initialLayerID }) { selected = [initialLayerID] }
                    else { selected = Set(layers.prefix(1).map(\.id)) }
                }
            }
            .interactiveDismissDisabled(busy)
        }
    }

    private func apply() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            var edit = GISLayerBatchEdit(layerIDs: Array(selected))
            edit.visible = visible; edit.locked = locked
            edit.opacity = setOpacity ? opacity : nil
            edit.newGroup = setGroup ? group : nil
            if applyStyle {
                edit.styleMode = styleMode; edit.method = method
                edit.field = classField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : classField
                edit.label = labelField.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : labelField
                edit.color = color; edit.fill = fill; edit.width = width; edit.radius = radius; edit.classes = Int(classes)
            }
            let arguments = try edit.arguments()
            _ = try await runGISCommand(controller, "layer.batchUpdate", arguments)
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

/// Combined spatial + attribute filter: preview matches, select them, or create an editable layer.
@MainActor struct GISSpatialFilterSheet: View {
    let controller: HeavyEditorController
    let initialLayerID: String?
    @Environment(\.dismiss) private var dismiss
    @State private var sourceID = ""
    @State private var targetID = ""
    @State private var predicate = "intersects"
    @State private var selectedOnly = false
    @State private var useAttribute = false
    @State private var attributeField = ""
    @State private var attributeOperator = "equals"
    @State private var attributeValue = ""
    @State private var outputName = ""
    @State private var previewCount: Int?
    @State private var busy = false
    @State private var error: String?

    private var vectors: [GIScienceLayerOption] { scienceLayers(controller).filter { $0.kind == "vector" } }

    var body: some View {
        NavigationStack {
            Form {
                Section(scienceText("图层与空间关系", "Layers & spatial relation")) {
                    Picker(scienceText("源图层", "Source layer"), selection: $sourceID) {
                        ForEach(vectors) { Text($0.name).tag($0.id) }
                    }
                    Picker(scienceText("参照图层", "Reference layer"), selection: $targetID) {
                        ForEach(vectors.filter { $0.id != sourceID }) { Text($0.name).tag($0.id) }
                    }
                    Picker(scienceText("空间关系", "Relation"), selection: $predicate) {
                        Text(scienceText("相交", "Intersects")).tag("intersects")
                        Text(scienceText("在内部", "Within")).tag("within")
                        Text(scienceText("包含", "Contains")).tag("contains")
                        Text(scienceText("不相交", "Disjoint")).tag("disjoint")
                    }
                    Toggle(scienceText("仅限当前选区", "Current selection only"), isOn: $selectedOnly)
                }
                Section(scienceText("附加属性条件", "Additional attribute condition")) {
                    Toggle(scienceText("同时使用属性条件", "Also filter by attribute"), isOn: $useAttribute)
                    if useAttribute {
                        TextField(scienceText("字段名", "Field name"), text: $attributeField)
                        Picker(scienceText("关系", "Operator"), selection: $attributeOperator) {
                            Text(scienceText("等于", "Equals")).tag("equals")
                            Text(scienceText("包含", "Contains")).tag("contains")
                            Text(scienceText("大于", "Greater than")).tag("greater")
                            Text(scienceText("小于", "Less than")).tag("less")
                            Text(scienceText("不等于", "Not equal")).tag("notEqual")
                            Text(scienceText("为空", "Is null")).tag("isNull")
                        }
                        if attributeOperator != "isNull" { TextField(scienceText("值", "Value"), text: $attributeValue) }
                    }
                }
                Section(scienceText("输出图层", "Output layer")) {
                    TextField(scienceText("名称（留空自动命名）", "Name (auto if empty)"), text: $outputName)
                }
                if let previewCount {
                    Section { Label(scienceText("匹配 \(previewCount) 个要素", "\(previewCount) matching features"), systemImage: "checkmark.circle").foregroundStyle(.tint) }
                }
                if let error { Section { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) } }
            }
            .navigationTitle(scienceText("空间筛选", "Spatial filter"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(scienceText("取消", "Cancel")) { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Menu(scienceText("执行", "Run")) {
                        Button(scienceText("预览数量", "Preview count")) { Task { await run(createLayer: false, select: false) } }
                        Button(scienceText("选中匹配要素", "Select matches")) { Task { await run(createLayer: false, select: true) } }
                        Button(scienceText("生成筛选图层", "Create filtered layer")) { Task { await run(createLayer: true, select: false) } }
                    }.disabled(busy || sourceID.isEmpty || targetID.isEmpty)
                    .accessibilityIdentifier("gis.spatialFilter.run")
                }
            }
            .onAppear {
                if sourceID.isEmpty { sourceID = initialLayerID.flatMap { id in vectors.first { $0.id == id }?.id } ?? vectors.first?.id ?? "" }
                if targetID.isEmpty || targetID == sourceID { targetID = vectors.first { $0.id != sourceID }?.id ?? "" }
            }
            .onChange(of: sourceID) { _, value in if targetID == value { targetID = vectors.first { $0.id != value }?.id ?? "" }; previewCount = nil }
            .interactiveDismissDisabled(busy)
        }
    }

    private func request() throws -> GISSpatialFilterRequest {
        var value = GISSpatialFilterRequest(sourceLayerID: sourceID, referenceLayerID: targetID)
        value.predicate = predicate; value.selectedOnly = selectedOnly
        if useAttribute { value.attributeField = attributeField; value.attributeOperator = attributeOperator; value.attributeValue = attributeValue }
        return value
    }

    private func run(createLayer: Bool, select: Bool) async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let query = try request().arguments()
            if createLayer {
                var args = query
                if !outputName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { args["name"] = outputName }
                _ = try await runGISCommand(controller, "vector.spatialFilter", args)
                dismiss()
            } else {
                let response = try await runGISCommand(controller, "query.spatialFilter", query)
                let object = jsonObject(response["result"])
                let ids = (object["featureIDs"] as? [Any])?.compactMap { "\($0)" } ?? []
                previewCount = (object["count"] as? NSNumber)?.intValue ?? ids.count
                if select {
                    let selection: [String: Any] = ["layer": sourceID, "features": ids]
                    _ = try await runGISCommand(controller, "gis.ui.selection", selection)
                    dismiss()
                }
            }
        } catch { self.error = error.localizedDescription }
    }
}

/// Thematic classification preview, style application and SVG/GeoJSON export.
@MainActor struct GISThematicOutputSheet: View {
    let controller: HeavyEditorController
    let initialLayerID: String?
    @Environment(\.dismiss) private var dismiss
    @State private var layerID = ""
    @State private var field = ""
    @State private var mode = "graduated"
    @State private var method = "equal"
    @State private var classes = 5.0
    @State private var format = "both"
    @State private var title = ""
    @State private var paper = "A4"
    @State private var orientation = "landscape"
    @State private var extentMode = "layer"
    @State private var applyStyle = true
    @State private var summary: GISThematicSummary?
    @State private var busy = false
    @State private var error: String?

    private var vectors: [GIScienceLayerOption] { scienceLayers(controller).filter { $0.kind == "vector" } }

    var body: some View {
        NavigationStack {
            Form {
                Section(scienceText("专题字段", "Thematic field")) {
                    Picker(scienceText("矢量图层", "Vector layer"), selection: $layerID) {
                        ForEach(vectors) { Text($0.name).tag($0.id) }
                    }
                    TextField(scienceText("字段名", "Field name"), text: $field)
                    Picker(scienceText("专题类型", "Type"), selection: $mode) {
                        Text(scienceText("数值分级", "Graduated")).tag("graduated")
                        Text(scienceText("分类", "Categorical")).tag("categorical")
                    }
                    if mode == "graduated" {
                        Picker(scienceText("分级方法", "Method"), selection: $method) {
                            Text(scienceText("等间隔", "Equal interval")).tag("equal")
                            Text(scienceText("分位数", "Quantile")).tag("quantile")
                        }
                        Stepper(scienceText("级数", "Classes") + ": \(Int(classes))", value: $classes, in: 2...16, step: 1)
                    }
                    Button(scienceText("预览分级", "Preview classes")) { Task { await preview() } }
                        .disabled(busy || layerID.isEmpty || field.isEmpty)
                        .accessibilityIdentifier("gis.thematic.preview")
                }
                if let summary {
                    Section(scienceText("分级图例", "Class legend")) {
                        LabeledContent(scienceText("已分类 / 总数", "Classified / total"), value: "\(summary.classified) / \(summary.total)")
                        if let min = summary.min, let max = summary.max {
                            LabeledContent(scienceText("范围", "Range"), value: "\(min.formatted(.number.precision(.fractionLength(0...3)))) – \(max.formatted(.number.precision(.fractionLength(0...3))))")
                        }
                        ForEach(summary.classes) { item in
                            HStack {
                                RoundedRectangle(cornerRadius: 2).fill(gisScienceColor(item.color)).frame(width: 22, height: 12)
                                Text(item.label).lineLimit(1)
                                Spacer()
                                Text("\(item.count)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Section(scienceText("成果输出", "Output")) {
                    Picker(scienceText("格式", "Format"), selection: $format) {
                        Text(scienceText("地图 SVG 与数据", "Map SVG & data")).tag("both")
                        Text(scienceText("仅地图 SVG", "Map SVG only")).tag("svg")
                        Text(scienceText("仅专题数据", "Thematic data only")).tag("geojson")
                    }
                    if format != "geojson" {
                        TextField(scienceText("地图标题（可选）", "Map title (optional)"), text: $title)
                        Picker(scienceText("纸张", "Paper"), selection: $paper) {
                            Text("A4").tag("A4"); Text("A3").tag("A3"); Text("Letter").tag("Letter")
                        }
                        Picker(scienceText("方向", "Orientation"), selection: $orientation) {
                            Text(scienceText("横向", "Landscape")).tag("landscape")
                            Text(scienceText("纵向", "Portrait")).tag("portrait")
                        }
                        Picker(scienceText("范围", "Extent"), selection: $extentMode) {
                            Text(scienceText("适配专题图层", "Fit thematic layer")).tag("layer")
                            Text(scienceText("当前地图视图", "Current map view")).tag("view")
                        }
                    }
                    Toggle(scienceText("同时应用专题样式到图层", "Also apply thematic style to layer"), isOn: $applyStyle)
                }
                if let error { Section { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) } }
            }
            .navigationTitle(scienceText("专题输出", "Thematic output"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(scienceText("取消", "Cancel")) { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(scienceText("导出", "Export")) { Task { await export() } }
                        .disabled(busy || layerID.isEmpty || field.isEmpty)
                        .accessibilityIdentifier("gis.thematic.export")
                }
            }
            .onAppear {
                if layerID.isEmpty { layerID = initialLayerID.flatMap { id in vectors.first { $0.id == id }?.id } ?? vectors.first?.id ?? "" }
            }
            .onChange(of: layerID) { _, _ in summary = nil }
            .interactiveDismissDisabled(busy)
        }
    }

    private func request() throws -> GISThematicRequest {
        var value = GISThematicRequest(layerID: layerID, field: field)
        value.mode = mode; value.method = method; value.classes = Int(classes)
        value.format = format; value.title = title; value.paper = paper; value.orientation = orientation; value.extentMode = extentMode
        return value
    }

    private func preview() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let response = try await runGISCommand(controller, "thematic.preview", try request().previewArguments())
            summary = try GISThematicSummary.decode(jsonObject(response["result"]))
        } catch { self.error = error.localizedDescription; summary = nil }
    }

    private func export() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let value = try request()
            if applyStyle {
                var styleArgs = try value.previewArguments()
                if controller.presentation["selectedLayer"]["id"].string == layerID {
                    styleArgs["label"] = controller.presentation["selectedLayer"]["style"]["label"].string ?? ""
                }
                _ = try await runGISCommand(controller, "thematic.apply", styleArgs)
            }
            _ = try await runGISCommand(controller, "thematic.export", try value.exportArguments())
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

/// Batch attribute editor for selected/explicit features of one vector layer.
@MainActor struct GISBatchFeaturesSheet: View {
    let controller: HeavyEditorController
    let layerID: String
    let layerName: String
    let selectedCount: Int
    @Environment(\.dismiss) private var dismiss
    @State private var field = ""
    @State private var type = "string"
    @State private var value = ""
    @State private var onlyMissing = false
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(scienceText("图层", "Layer"), value: layerName)
                    LabeledContent(scienceText("目标要素", "Target features"), value: selectedCount > 0
                        ? scienceText("当前选区（\(selectedCount) 个）", "Current selection (\(selectedCount))")
                        : scienceText("全部要素", "All features"))
                }
                Section(scienceText("批量赋值", "Batch value")) {
                    TextField(scienceText("字段名", "Field name"), text: $field)
                    Picker(scienceText("类型", "Type"), selection: $type) {
                        Text(scienceText("文本", "Text")).tag("string")
                        Text(scienceText("数字", "Number")).tag("number")
                        Text(scienceText("是／否", "Boolean")).tag("boolean")
                        Text("JSON").tag("json")
                    }
                    if type == "boolean" {
                        Picker(scienceText("值", "Value"), selection: $value) {
                            Text("true").tag("true"); Text("false").tag("false")
                        }
                    } else {
                        TextField(scienceText("值", "Value"), text: $value, axis: .vertical).lineLimit(1...4)
                    }
                    Toggle(scienceText("仅填充空值", "Only fill empty values"), isOn: $onlyMissing)
                }
                if let error { Section { Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled) } }
            }
            .navigationTitle(scienceText("批量修改属性", "Batch edit attributes"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(scienceText("取消", "Cancel")) { dismiss() }.disabled(busy) }
                ToolbarItem(placement: .confirmationAction) {
                    Button(scienceText("应用", "Apply")) { Task { await apply() } }
                        .disabled(busy || field.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("gis.batchFeatures.apply")
                }
            }
            .onAppear { if type == "boolean" && value.isEmpty { value = "true" } }
            .interactiveDismissDisabled(busy)
        }
    }

    private func apply() async {
        guard !busy else { return }
        busy = true; error = nil
        defer { busy = false }
        do {
            let edit = GISFeatureBatchEdit(layerID: layerID, field: field, type: type, value: value, onlyMissing: onlyMissing, allFeatures: selectedCount == 0)
            _ = try await runGISCommand(controller, "attribute.batchSet", try edit.arguments())
            dismiss()
        } catch { self.error = error.localizedDescription }
    }
}

private func gisScienceColor(_ hex: String) -> Color {
    let source = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
    guard source.count == 6, let value = UInt64(source, radix: 16) else { return .accentColor }
    return Color(red: Double((value >> 16) & 255) / 255, green: Double((value >> 8) & 255) / 255, blue: Double(value & 255) / 255)
}
