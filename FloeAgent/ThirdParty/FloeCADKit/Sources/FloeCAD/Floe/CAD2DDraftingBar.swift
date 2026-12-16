// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import simd

/// A small drafting context over the existing viewport and command bars.
/// Geometry, revisions, undo and native source files keep their current owner.
struct CAD2DDraftingBar: View {
    let document: FloeCADDocument
    @Bindable private var settings = CADPreferences.shared
    @State private var showSketches = false
    @State private var showCurve = false
    @State private var showBatch = false
    @State private var layerBatchMode = false
    @State private var checkedLayerIDs = Set<UUID>()
    @State private var confirmLayerDelete = false
    @State private var layerError: String?
    @State private var availableWidth: CGFloat = 0
    private var model: EditorViewModel { document.viewModel() }
    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            toolbarGroups
        }
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { availableWidth = $0 }
        .background(.bar)
        .sheet(isPresented: $showSketches, onDismiss: {
            layerBatchMode = false
            checkedLayerIDs.removeAll()
            layerError = nil
        }) { sketchSheet }
        .sheet(isPresented: $showCurve) { CAD2DFitSplineSheet(document: document) }
        .sheet(isPresented: $showBatch) { CAD2DBatchEditPanel(document: document) }
        .accessibilityIdentifier("CAD2DDraftingBar")
    }
    private var toolbarGroups: some View {
        HStack(spacing: 12) {
            CAD2DToolbarGroup {
                Button { document.activate2DWorkspace() } label: {
                    Label(text("平面", "Plan"), systemImage: "square.grid.3x3")
                        .padding(.horizontal, 10).frame(minHeight: 44)
                }
                if model.buildingDraftingOwner == nil {
                    Button { showSketches = true } label: {
                        Label(text("草图", "Sketches"), systemImage: "square.3.layers.3d")
                            .padding(.horizontal, 10).frame(minHeight: 44)
                    }
                }
            }
            Divider().frame(height: 28)
            CAD2DToolbarGroup(emphasized: true) {
                drawMenu
                modifyMenu
                Button { model.beginDimensionForSelection() } label: {
                    Label(text("尺寸", "Dimension"), systemImage: "ruler")
                        .padding(.horizontal, 10).frame(minHeight: 44)
                }.disabled(document.isReadOnly || !model.canDimensionSelection)
                Button { showBatch = true } label: {
                    Label(text("批量", "Batch"), systemImage: "square.stack.3d.down.right")
                        .padding(.horizontal, 10).frame(minHeight: 44)
                }
                .disabled(document.isReadOnly)
                .accessibilityIdentifier("CAD2DBatchButton")
            }
            Spacer(minLength: 12)
            CAD2DToolbarGroup {
                snapMenu
                Menu {
                    Picker(text("图纸单位", "Drawing units"), selection: $settings.unit) {
                        ForEach(DisplayUnit.allCases, id: \.self) { unit in Text(unit.symbol).tag(unit) }
                    }
                } label: {
                    HStack(spacing: 5) { Text(settings.unit.symbol).monospacedDigit(); Image(systemName: "chevron.down").font(.caption2) }
                        .padding(.horizontal, 8).frame(minWidth: 44, minHeight: 44)
                }.accessibilityLabel(text("图纸单位", "Drawing units"))
                Button { model.fitView() } label: { Image(systemName: "arrow.up.left.and.arrow.down.right").frame(width: 44, height: 44) }
                    .accessibilityLabel(text("适应图纸", "Fit drawing"))
            }
        }.font(.callout).buttonStyle(.borderless).foregroundStyle(.primary).lineLimit(1)
            .frame(minWidth: max(0, availableWidth - 24), alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 6)
    }
    private var drawMenu: some View {
        Menu {
            draw(text("直线", "Line"), .line)
            draw(text("矩形", "Rectangle"), .rect)
            draw(text("圆", "Circle"), .circle)
            draw(text("圆弧", "Arc"), .arc)
            draw(text("椭圆", "Ellipse"), .ellipse)
            draw(text("多边形", "Polygon"), .polygon)
            Button(text("拟合曲线", "Fit spline")) { if ensureSketch() { showCurve = true } }
            draw(text("文字", "Text"), .text)
        } label: { menuLabel(text("绘制", "Draw"), icon: "pencil.tip") }.disabled(document.isReadOnly)
    }
    private var modifyMenu: some View {
        Menu {
            Button(text("修剪", "Trim")) { edit(.trim) }
            Button(text("延伸", "Extend")) { edit(.extend) }
            Button(text("偏移", "Offset")) { if ensureSketch() { model.startSketch(tool: .offset) } }
            Button(text("移动/旋转", "Move/Rotate")) { guard ensureSketch() else { return }; model.deselectSketchTool(); model.sketchCopyOnDrag = false; model.sketchTransformActive = true }
            Button(text("复制", "Copy")) { guard ensureSketch() else { return }; model.deselectSketchTool(); model.sketchTransformActive = true; model.sketchCopyOnDrag = true }
        } label: { menuLabel(text("修改", "Modify"), icon: "scissors") }.disabled(document.isReadOnly)
    }
    private var snapMenu: some View {
        Menu {
            Toggle(text("网格捕捉", "Grid snap"), isOn: $settings.snapToGrid)
            Toggle(text("端点/圆心捕捉", "Sketch point snap"), isOn: $settings.snapToSketchGuidepoints)
            Toggle(text("参考线", "Guide lines"), isOn: $settings.snapToSketchGuidelines)
            Toggle(text("捕捉提示", "Snap hints"), isOn: $settings.showSnapHints)
        } label: { menuLabel(text("捕捉", "Snap"), icon: "scope") }
    }
    private func menuLabel(_ title: String, icon: String) -> some View {
        HStack(spacing: 5) { Label(title, systemImage: icon); Image(systemName: "chevron.down").font(.caption2) }
            .padding(.horizontal, 10).frame(minHeight: 44)
    }
    @discardableResult private func ensureSketch() -> Bool {
        if let owner = model.buildingDraftingOwner {
            do { try owner.ensureActiveSketch() }
            catch { model.errorMessage = error.localizedDescription; return false }
        } else if model.activeSketch == nil { document.activate2DWorkspace() }
        return model.activeSketch != nil
    }
    private func draw(_ title: String, _ tool: SketchTool) -> some View {
        Button { if ensureSketch() { model.startSketch(tool: tool) } } label: {
            HStack {
                Text(title)
                if case .sketching(_, let current) = model.mode, current == tool {
                    Image(systemName: "checkmark")
                }
            }
        }.disabled(document.isReadOnly)
    }
    private func edit(_ kind: SketchCurveEditKind) {
        guard ensureSketch() else { return }
        model.sketchCurveEditKind = kind; model.startSketch(tool: .trim)
    }
    private var sketchSheet: some View {
        NavigationStack {
            List {
                if let layerError {
                    Section {
                        Label(layerError, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Section(layerBatchMode
                        ? text("选择要批量管理的图层", "Select layers to manage")
                        : text("草图图层", "Sketch layers")) {
                    ForEach(document.session.document.sketches, id: \.id) { sketch in
                        sketchLayerRow(sketch)
                    }
                }
                if !layerBatchMode {
                    Section {
                        Button(text("新建草图", "New sketch"), systemImage: "plus") {
                            let sketch = Sketch(name: text("草图", "Sketch") + " \(document.session.document.sketches.count + 1)", plane: model.activeSketch?.plane ?? .worldXY)
                            document.session.perform(AddSketchCommand(sketch: sketch, title: text("新建草图", "New sketch")))
                            model.openItemSketch(sketch.id); model.requestDraftingCamera(for: sketch.plane); showSketches = false
                        }.disabled(document.isReadOnly).frame(minHeight: 44)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if layerBatchMode { layerBatchBar }
            }
            .navigationTitle(text("草图", "Sketches")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(layerBatchMode ? text("取消选择", "Cancel Selection") : text("批量管理", "Manage Layers")) {
                        layerBatchMode.toggle()
                        checkedLayerIDs.removeAll()
                        layerError = nil
                    }
                    .accessibilityIdentifier("CAD2DLayerBatchModeButton")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(text("完成", "Done")) { showSketches = false }
                }
            }
            .confirmationDialog(
                text("删除所选草图图层？", "Delete Selected Sketch Layers?"),
                isPresented: $confirmLayerDelete,
                titleVisibility: .visible
            ) {
                Button(text("删除所选图层", "Delete Selected Layers"), role: .destructive) {
                    runLayerBatch(delete: true)
                }
                .accessibilityIdentifier("CAD2DLayerBatchDeleteConfirm")
                Button(text("取消", "Cancel"), role: .cancel) {}
            } message: {
                Text(layerDeleteMessage)
            }
        }.presentationDetents([.medium, .large])
    }
    private var layerDeleteMessage: String {
        text(
            "将删除 \(checkedLayerIDs.count) 个草图图层及其图元、尺寸，可通过一次撤销恢复。仍被 3D 特征引用的草图会被拒绝删除。",
            "This deletes \(checkedLayerIDs.count) sketch layers with their entities and dimensions. One Undo restores them; layers consumed by 3D features are refused.")
    }
    private func sketchLayerRow(_ sketch: Sketch) -> some View {
        let checked = checkedLayerIDs.contains(sketch.id.raw)
        return HStack {
            Button {
                if layerBatchMode {
                    if checked { checkedLayerIDs.remove(sketch.id.raw) }
                    else { checkedLayerIDs.insert(sketch.id.raw) }
                } else {
                    model.openItemSketch(sketch.id)
                    model.requestDraftingCamera(for: sketch.plane)
                    showSketches = false
                }
            } label: {
                HStack {
                    if layerBatchMode {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(checked ? Color.accentColor : Color.secondary)
                    }
                    Text(sketch.name)
                    Spacer()
                    if !layerBatchMode, model.activeSketch?.id == sketch.id {
                        Image(systemName: "checkmark")
                    }
                }.frame(minHeight: 44)
            }
            .accessibilityIdentifier("CAD2DLayerRow-\(sketch.id.raw.uuidString)")
            Button {
                let outcome = document.apply2DLayerBatch(CAD2DLayerBatchRequest(
                    sketchIDs: [sketch.id.raw],
                    expectedChangeCount: document.session.changeCount,
                    hidden: !sketch.isHidden))
                layerError = outcome.isOK ? nil : outcome.message
            } label: {
                Image(systemName: sketch.isHidden ? "eye.slash" : "eye")
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(.borderless)
            .disabled(document.isReadOnly)
            .accessibilityLabel(sketch.isHidden ? text("显示草图", "Show sketch") : text("隐藏草图", "Hide sketch"))
        }
    }
    private var layerBatchBar: some View {
        HStack(spacing: 10) {
            Button(text("显示", "Show")) { runLayerBatch(hidden: false) }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(checkedLayerIDs.isEmpty || document.isReadOnly)
                .accessibilityIdentifier("CAD2DLayerBatchShow")
            Button(text("隐藏", "Hide")) { runLayerBatch(hidden: true) }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(checkedLayerIDs.isEmpty || document.isReadOnly)
                .accessibilityIdentifier("CAD2DLayerBatchHide")
            Button(text("删除", "Delete"), role: .destructive) { confirmLayerDelete = true }
                .buttonStyle(.bordered)
                .frame(maxWidth: .infinity, minHeight: 44)
                .disabled(checkedLayerIDs.isEmpty || document.isReadOnly)
                .accessibilityIdentifier("CAD2DLayerBatchDelete")
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .background(.bar)
    }
    private func runLayerBatch(hidden: Bool? = nil, delete: Bool = false) {
        let outcome = document.apply2DLayerBatch(CAD2DLayerBatchRequest(
            sketchIDs: checkedLayerIDs,
            expectedChangeCount: document.session.changeCount,
            hidden: hidden, delete: delete))
        if outcome.isOK {
            layerError = nil
            checkedLayerIDs.removeAll()
            if delete { layerBatchMode = false }
        } else {
            layerError = outcome.message
        }
    }
    private func text(_ zh: String, _ en: String) -> String { CAD2DDraftingText.text(zh, en) }
}

private struct CAD2DToolbarGroup<Content: View>: View {
    var emphasized = false
    let content: Content
    init(emphasized: Bool = false, @ViewBuilder content: () -> Content) {
        self.emphasized = emphasized
        self.content = content()
    }
    var body: some View {
        controls.background {
            if emphasized {
                RoundedRectangle(cornerRadius: 10).fill(Color(uiColor: .secondarySystemFill))
            }
        }
    }
    private var controls: some View {
        HStack(spacing: 0) { content }.padding(.horizontal, 5)
            .fixedSize(horizontal: true, vertical: false)
    }
}

private struct CAD2DFitSplineSheet: View {
    let document: FloeCADDocument
    @Environment(\.dismiss) private var dismiss
    private struct PointDraft: Identifiable { let id = UUID(); var x: Double; var y: Double }
    @State private var points = [PointDraft(x: 0, y: 0), PointDraft(x: 10, y: 10), PointDraft(x: 20, y: 0)]
    @State private var closed = false
    @State private var base: Int?
    @State private var unit = DisplayUnit.millimeters
    @State private var diagnostic: String?
    var body: some View {
        NavigationStack {
            Form {
                Section(text("通过点", "Fit points") + " · " + unit.symbol) {
                    ForEach($points) { $point in
                        HStack {
                            Text("X").font(.caption)
                            TextField("X", value: $point.x, format: .number).keyboardType(.numbersAndPunctuation)
                            Text("Y").font(.caption)
                            TextField("Y", value: $point.y, format: .number).keyboardType(.numbersAndPunctuation)
                        }
                    }.onDelete { offsets in if points.count - offsets.count >= 2 { points.remove(atOffsets: offsets) } }
                    Button(text("添加点", "Add point"), systemImage: "plus") { let last = points.last!; points.append(.init(x: last.x + 10, y: last.y)) }.disabled(points.count >= 256)
                    Toggle(text("闭合曲线", "Closed spline"), isOn: $closed)
                }
                if let diagnostic { Text(diagnostic).font(.caption).foregroundStyle(.orange) }
            }
            .navigationTitle(text("拟合曲线", "Fit spline")).navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(text("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button(text("应用", "Apply")) { apply() }.disabled(document.isReadOnly) }
            }
            .onAppear { if base == nil { base = document.session.changeCount; unit = CADPreferences.shared.unit } }
        }
    }
    private func apply() {
        let session = document.session, model = document.viewModel()
        guard let sketch = model.activeSketch, base == session.changeCount,
              points.allSatisfy({ $0.x.isFinite && $0.y.isFinite }) else { diagnostic = text("图纸或参数已改变，请重新打开。", "The drawing or parameters changed. Open this panel again."); return }
        let entity = SketchEntity.spline(id: UUID(), points: points.map { SIMD2(unit.mm(fromDisplay: $0.x), unit.mm(fromDisplay: $0.y)) }, closed: closed)
        do {
            _ = try SketchCurveDefinition(entity)
            let command = AddSketchEntitiesCommand(sketchID: sketch.id, entities: [entity], title: text("拟合曲线", "Fit spline"))
            guard session.performWithSketchRebuild(command, sketchID: sketch.id) else { diagnostic = text("曲线未能提交，原图保持不变。", "The spline could not be committed. The drawing is unchanged."); return }
            dismiss()
        } catch { diagnostic = text("请检查通过点的位置。", "Check the fit point positions.") }
    }
    private func text(_ zh: String, _ en: String) -> String { CAD2DDraftingText.text(zh, en) }
}

enum CAD2DDraftingText {
    static func text(_ zh: String, _ en: String) -> String {
        // Use the host's resolved language, including its in-App override.
        let marker = FloeCADStrings.text("cad.ui.common.done", "Done")
        let chinese = marker.unicodeScalars.contains { (0x3400...0x9FFF).contains(Int($0.value)) }
        return chinese ? zh : en
    }
}
