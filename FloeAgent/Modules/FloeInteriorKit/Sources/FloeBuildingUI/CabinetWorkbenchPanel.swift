// SPDX-License-Identifier: MPL-2.0
import SwiftUI
import FloeInteriorCore

// The standalone design workbench has no native document. A project host
// can supply the current binding without exposing CAD to the UI module.
private struct PlacedCabinetKey: EnvironmentKey {
    static let defaultValue: (@MainActor @Sendable (UUID) -> CabinetRecipe?)? = nil
}
private extension EnvironmentValues {
    var placedCabinetLookup: PlacedCabinetKey.Value {
        get { self[PlacedCabinetKey.self] }
        set { self[PlacedCabinetKey.self] = newValue }
    }
}
public extension View {
    func buildingPlacedCabinet(_ lookup: @escaping @MainActor @Sendable (UUID) -> CabinetRecipe?) -> some View {
        environment(\.placedCabinetLookup, lookup)
    }
}

struct CabinetWorkbenchPanel:BuildingLocalizedView {
    @Environment(\.locale) var buildingLocale
    @Environment(\.placedCabinetLookup) private var placedCabinet
    let session: BuildingWorkspaceSession
    @State private var selectedBay: UUID?
    @State private var requestedLayout: CabinetLayoutPreset?
    @State private var editWarning: String?

    private var recipe: CabinetRecipe { session.editors.cabinet.value.recipe }
    private var bayIndex: Int { recipe.bays.firstIndex { $0.id == selectedBay } ?? 0 }
    private var placed: CabinetRecipe? { placedCabinet?(recipe.id) }
    private var incompatible: Bool { placed.map { !recipe.preservesPanelLayout(of: $0) } ?? false }

    var body: some View {
        @Bindable var editor=session.editors.cabinet
        @Bindable var state=session
        ScrollView {
            VStack(alignment:.leading,spacing:18){
                if let model = placed {
                    Text(buildingText("柜体已放入模型。可改尺寸和板厚，不能增减列、层板或门板。",
                                      "Cabinet placed. Adjust size and thickness without adding or removing bays, shelves or doors."))
                        .font(.callout)
                    if incompatible {
                        Text(buildingText("方案和模型的板件不同。请先恢复模型布局，再保存工程。", "The panel layout differs from the model. Restore it before saving the project."))
                            .foregroundStyle(.orange)
                        Button(buildingText("恢复模型布局和尺寸", "Restore model layout and size")) {
                            guard placed == model else { return }
                            change { _ in model }
                        }.accessibilityIdentifier("building.cabinet.restoreLayout")
                    }
                } else {
                    layoutMenu
                }
                ViewThatFits(in:.horizontal){HStack{dimensions};VStack(alignment:.leading){dimensions}}
                configuration
                if let warning = editWarning { Text(warning).foregroundStyle(.orange) }
                if let error=session.panelErrors[.cabinet]{Text(error).foregroundStyle(.red)}
                if session.projectActions != nil {
                    Button(buildingText("保存入室方案","Save design for placement")) {
                        guard session.numberInputs.commit(prefix:"cabinet"), !incompatible, rebuild() else { return }
                        session.saveDesign(.cabinet)
                    }.disabled(incompatible).accessibilityIdentifier("building.cabinet.saveForPlan")
                    Text(buildingText("保存方案后，在二维平面选择楼层，打开“柜体定位”。修改尺寸后请更新模型，再保存工程。",
                                      "Save the design, select a floor in the plan and choose Position cabinet. Apply size changes before saving the project."))
                        .font(.footnote).foregroundStyle(.secondary)
                    if placed == nil {
                        Text(buildingText("请先定好列、层板和门板。放入后只能调整尺寸和板厚。",
                                          "Set bays, shelves and doors before placing. After placement you can change size and thickness only."))
                            .font(.footnote).foregroundStyle(.secondary)
                    }
                    Button {
                        guard session.numberInputs.commit(prefix:"cabinet"), !incompatible, rebuild() else { return }
                        session.applyCabinet()
                    } label: { Label(placed == nil ? buildingText("放在原点","Place at origin") : buildingText("更新模型","Update model"),systemImage:"cube") }
                    .disabled(incompatible).buttonStyle(.borderedProminent).accessibilityIdentifier("building.cabinet.apply")
                }
                if let assembly=session.editors.cabinetAssembly,assembly.recipe == recipe,
                   let sheet=session.editors.cabinetSheet {
                    Divider()
                    HStack(spacing:24){
                        LabeledContent(buildingText("板件","Panels"),value:String(assembly.panels.count))
                        LabeledContent(buildingText("视图","Views"),value:String(sheet.views.count))
                    }
                    Text(buildingText("组合页预览 · 示意","Combination sheet preview · Schematic")).font(.headline)
                    LazyVGrid(columns:[GridItem(.adaptive(minimum:200))],spacing:18){
                        ForEach(sheet.views){view in
                            VStack(alignment:.leading){
                                CabinetViewThumbnail(assembly:assembly,view:view).frame(height:170)
                                Text(viewTitle(view.kind)).font(.subheadline.bold())
                                Text("1:"+String(Int(view.scaleDenominator))).font(.caption).foregroundStyle(.secondary)
                            }.padding().background(.quaternary,in:RoundedRectangle(cornerRadius:12))
                        }
                    }
                    Text(buildingText("当前检查视图与尺寸关联；正式 CAD 投影、隐藏线和图纸文件另行验证。","This preview checks view and dimension associations. Final CAD projection, hidden lines and drawing files require separate verification."))
                        .font(.callout).foregroundStyle(.secondary)
                    Text(buildingText("关联尺寸（毫米）","Associated dimensions (mm)")).font(.headline)
                    ForEach(sheet.dimensions.filter{$0.role.hasPrefix("overall") || $0.role=="carcass-depth"}){dimension in
                        LabeledContent(dimensionTitle(dimension.role),value:dimension.valueMM.formatted(.number.precision(.fractionLength(1))))
                    }
                    HStack{
                        TextField(buildingText("图纸补充说明","Sheet note"),text:$state.cabinetNoteDraft)
                        Button(buildingText("添加说明","Add note")){
                            editor.value.manualNotes.append(.init(text:session.cabinetNoteDraft,positionMM:.init(20,280)))
                            session.cabinetNoteDraft=""
                        }.disabled(session.cabinetNoteDraft.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty
                                   || session.cabinetNoteDraft.utf8.count > 8192)
                    }
                    if session.cabinetNoteDraft.utf8.count > 8192 {
                        Text(buildingText("说明过长，请缩短。","Shorten the note to add it.")).foregroundStyle(.red)
                    }
                    ForEach(editor.value.manualNotes){Text($0.text).font(.callout)}
                    if !sheet.orphanedPresentation.isEmpty {
                        Text(buildingText("部分人工标注需要重新关联。","Some manual annotations need reassociation.")).foregroundStyle(.orange)
                    }
                }
            }.padding(16)
        }.disabled(session.busy)
        .onAppear{ _ = rebuild() }
        .onChange(of:editor.value){_,new in
            editWarning = nil
            if !new.recipe.bays.contains(where: { $0.id == selectedBay }) {
                selectedBay = new.recipe.bays.first?.id
            }
            _ = rebuild()
        }
    }

    private func title(_ layout: CabinetLayoutPreset) -> String {
        switch layout {
        case .wardrobe: buildingText("衣柜", "Wardrobe")
        case .sideboard: buildingText("餐边柜", "Sideboard")
        case .bookcase: buildingText("书柜", "Bookcase")
        case .shoeCabinet: buildingText("鞋柜", "Shoe cabinet")
        }
    }

    private var layoutMenu: some View {
        Menu {
            ForEach(CabinetLayoutPreset.allCases, id: \.self) { layout in
                let d = layout.dimensionsMM
                Button("\(title(layout)) · \(Int(d.width)) × \(Int(d.height)) × \(Int(d.depth)) mm") {
                    requestedLayout = layout
                }
                .accessibilityIdentifier("building.cabinet.preset." + layout.rawValue)
            }
        } label: {
            Label(buildingText("套用柜体布局", "Use a cabinet layout"), systemImage: "rectangle.split.3x1")
                .frame(minHeight:44)
        }
        .accessibilityIdentifier("building.cabinet.presets")
        .confirmationDialog(buildingText("替换当前布局？", "Replace this layout?"),
                            isPresented: Binding(get: { requestedLayout != nil },
                                                 set: { if !$0 { requestedLayout = nil } }),
                            titleVisibility: .visible, presenting: requestedLayout) { layout in
            Button(buildingText("使用\(title(layout))布局", "Use \(title(layout))")) {
                change { try $0.applying(layout) }
            }
            Button(buildingText("取消", "Cancel"), role:.cancel) {}
        } message: { layout in
            let count = layout.shelvesPerBay.count
            Text(buildingText("将替换宽高深、列数（\(count) 列）、层板和门板设置。保留图纸说明，部分尺寸标注可能需要重新关联。",
                              "Replaces dimensions, bays (\(count)), shelves and doors. Sheet notes stay. Some dimensions may need reassociation."))
        }
    }

    @ViewBuilder private var configuration: some View {
        Stepper(value: Binding(get: { recipe.bays.count }, set: { count in
            change { try $0.settingBayCount(count) }
        }), in: CabinetRecipe.bayRange) {
            Text(buildingText("等宽分列 · \(recipe.bays.count) 列", "Equal bays · \(recipe.bays.count)"))
        }.disabled(placed != nil).accessibilityIdentifier("building.cabinet.bays")
        if recipe.bays.indices.contains(bayIndex) {
            let bay = recipe.bays[bayIndex]
            if let assembly = session.editors.cabinetAssembly, assembly.recipe == recipe,
               let sheet = session.editors.cabinetSheet {
                CabinetInteriorPreview(assembly: assembly, sheet: sheet, selected: bay.id) { selectedBay = $0 }
            }
            Picker(buildingText("编辑列", "Edit bay"), selection: Binding(
                get: { bay.id }, set: { selectedBay = $0 })) {
                ForEach(recipe.bays.indices, id:\.self) { index in
                    Text(buildingText("第 \(index + 1) 列", "Bay \(index + 1)")).tag(recipe.bays[index].id)
                }
            }.pickerStyle(.menu).accessibilityIdentifier("building.cabinet.selectedBay")
            Stepper(value: Binding(get: { bay.shelfIDs.count }, set: { count in
                change { try $0.settingShelfCount(count, in: bay.id) }
            }), in: CabinetRecipe.shelfRange) {
                Text(buildingText("本列层板 · \(bay.shelfIDs.count) 块", "Shelves in bay · \(bay.shelfIDs.count)"))
            }.disabled(placed != nil).accessibilityIdentifier("building.cabinet.shelves")
        }
        Toggle(buildingText("每列一扇门板", "One door per bay"), isOn: Binding(
            get: { recipe.fronts != nil }, set: { enabled in
                change { try $0.includingFronts(enabled) }
            })).disabled(placed != nil).accessibilityIdentifier("building.cabinet.fronts")
        DisclosureGroup(buildingText("板材厚度", "Panel thickness")) {
            thickness("board", buildingText("柜身与层板", "Carcass and shelves"),
                      recipe.carcassMaterial.thicknessMM, [15,16,18,20,22,25]) { $0.carcassMaterial.thicknessMM = $1 }
            thickness("back", buildingText("背板", "Back"), recipe.backMaterial.thicknessMM,
                      [5,9,12,15,18]) { $0.backMaterial.thicknessMM = $1 }
            if let fronts = recipe.fronts {
                thickness("door", buildingText("门板", "Doors"), fronts.material.thicknessMM,
                          [16,18,20,22]) { $0.fronts?.material.thicknessMM = $1 }
            }
        }
    }

    private func thickness(_ id: String, _ label: String, _ value: Double, _ choices: [Double],
                           set: @escaping (inout CabinetRecipe, Double) -> Void) -> some View {
        // Keep an imported nonstandard thickness selectable. Do not round it on open.
        let options = choices.contains(value) ? choices : (choices + [value]).sorted()
        return LabeledContent(label) {
            Picker(label, selection: Binding(get: { value }, set: { amount in
                change { old in
                    var next = old
                    set(&next, amount)
                    return next
                }
            })) {
                ForEach(options, id:\.self) { option in Text("\(option.formatted()) mm").tag(option) }
            }.labelsHidden().pickerStyle(.menu).accessibilityIdentifier("building.cabinet.thickness." + id)
        }
    }

    private func change(_ transform: (CabinetRecipe) throws -> CabinetRecipe) {
        guard !session.busy, session.numberInputs.commit(prefix:"cabinet") else { return }
        do {
            var design = session.editors.cabinet.value
            design.recipe = try transform(design.recipe)
            try design.recipe.validate()
            if let model = placed, !design.recipe.preservesPanelLayout(of: model) {
                editWarning = buildingText("模型已有柜体，请保留原板件。", "Keep the existing panels of the placed cabinet.")
                return
            }
            session.editors.cabinet.value = design
            editWarning = nil
        } catch { editWarning = validationMessage(error) }
    }

    private func validationMessage(_ error: Error) -> String {
        switch error {
        case InteriorDesignError.insufficientInternalSpace:
            buildingText("净空不足。请增大柜体尺寸，或减少分列、层板或板厚。",
                         "Not enough clearance. Enlarge the cabinet or use fewer bays, fewer shelves or thinner panels.")
        case InteriorDesignError.invalidDimension(let field) where ["width","height","carcassDepth"].contains(field):
            buildingText("宽、高和柜身深度必须大于 0 毫米。", "Width, height and carcass depth must be positive.")
        case InteriorDesignError.researchBudgetExceeded:
            buildingText("单边尺寸最多 20,000 毫米，板件总数最多 512。", "Limit each dimension to 20,000 mm and the total to 512 panels.")
        default: buildingError(error)
        }
    }
    @ViewBuilder private var dimensions:some View {
        @Bindable var editor=session.editors.cabinet
        BuildingNumberField(title:buildingText("宽 mm","Width mm"),value:$editor.value.recipe.widthMM,inputs:session.numberInputs,id:"cabinet.width")
        BuildingNumberField(title:buildingText("高 mm","Height mm"),value:$editor.value.recipe.heightMM,inputs:session.numberInputs,id:"cabinet.height")
        BuildingNumberField(title:buildingText("柜身深 mm","Carcass depth mm"),value:$editor.value.recipe.carcassDepthMM,inputs:session.numberInputs,id:"cabinet.depth")
    }
    private func rebuild() -> Bool {
        do {
            let value=session.editors.cabinet.value
            let built=try CabinetBuilder.build(value.recipe)
            let existing=session.editors.cabinetSheet
            var previous=try (existing?.cabinetID == value.recipe.id ? existing : nil) ?? CabinetSheetPlanner.make(built)
            previous.manualNotes=value.manualNotes;previous.dimensionPresentation=value.dimensionPresentation;previous.orphanedPresentation=[]
            let sheet=try CabinetSheetPlanner.make(built,previous:previous)
            session.editors.cabinetAssembly=built;session.editors.cabinetSheet=sheet;session.panelErrors[.cabinet]=nil
            return true
        } catch {
            session.editors.cabinetAssembly=nil
            session.editors.cabinetSheet=nil
            session.panelErrors[.cabinet]=validationMessage(error)
            return false
        }
    }
    private func viewTitle(_ kind:CabinetTechnicalView)->String{switch kind {
        case .front:buildingText("正视图","Front");case .side:buildingText("侧视图","Side")
        case .top:buildingText("顶视图","Top");case .section:buildingText("剖视规划","Section plan")
        case .isometric:buildingText("斜视图","Isometric");case .internalElevation:buildingText("内部立面","Internal elevation")
    }}
    private func dimensionTitle(_ role:String)->String{switch role {
        case "overall-width":buildingText("整体宽度","Overall width")
        case "overall-height":buildingText("整体高度","Overall height")
        case "carcass-depth":buildingText("柜身深度","Carcass depth")
        default:buildingText("含门板总深度","Overall depth with fronts")
    }}
}

/// Front elevation in the builder's X/Z plane. Selection uses the generated
/// bay dimensions, so a partition never belongs to both neighbours.
private struct CabinetInteriorPreview: BuildingLocalizedView {
    @Environment(\.locale) var buildingLocale
    let assembly: CabinetAssembly
    let sheet: CabinetCombinationSheet
    let selected: UUID
    let select: (UUID) -> Void

    private var widths: [CabinetAssociativeDimension] {
        sheet.dimensions.filter { $0.role == "bay-clear-width" }
    }

    var body: some View {
        let recipe = assembly.recipe
        let key = selected.uuidString.lowercased()
        let bays = widths
        VStack(alignment:.leading, spacing:10) {
            Text(buildingText("内部正视图 · 点选一列", "Inside front view · Tap a bay")).font(.subheadline.bold())
            GeometryReader { proxy in
                let scale = min(proxy.size.width / recipe.widthMM, proxy.size.height / recipe.heightMM)
                let width = recipe.widthMM * scale
                let height = recipe.heightMM * scale
                ZStack(alignment:.topLeading) {
                    Canvas { context, _ in
                        for panel in assembly.panels where panel.role != .front && panel.role != .back {
                            let rect = CGRect(x:panel.originMM.x * scale,
                                              y:(recipe.heightMM - panel.originMM.z - panel.sizeMM.z) * scale,
                                              width:panel.sizeMM.x * scale, height:panel.sizeMM.z * scale)
                            context.fill(Path(rect), with:.color(.primary.opacity(0.72)))
                        }
                    }
                    ForEach(bays) { bay in
                        if let raw = bay.sourceObjectIDs.first, let id = UUID(uuidString:raw) {
                            let active = selected == id
                            let x = bay.firstInBuildingMM.x * scale
                            let t = recipe.carcassMaterial.thicknessMM * scale
                            Button { select(id) } label: {
                                Rectangle().fill(Color.accentColor.opacity(active ? 0.17 : 0))
                                    .overlay {
                                        if active { Rectangle().strokeBorder(Color.accentColor, lineWidth:2) }
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .frame(width:bay.valueMM * scale, height:max(0, height - 2*t))
                            .offset(x:x, y:t)
                        }
                    }
                }
                .frame(width:width, height:height)
                .position(x:proxy.size.width / 2, y:proxy.size.height / 2)
            }
            .frame(height:220)
            .accessibilityHidden(true) // The adjacent picker exposes all bays, including very narrow ones.
            if let width = bays.first(where: { $0.sourceObjectIDs.first == key }),
               let opening = sheet.dimensions.first(where: {
                   $0.role == "opening-clear-height" && $0.id.contains("/opening/" + key + "/")
               }) {
                let panel = assembly.panels.first { $0.role == .shelf && $0.bayID == selected }
                let depth = panel?.sizeMM.y ?? (recipe.carcassDepthMM - recipe.backMaterial.thicknessMM)
                let depthTitle = panel == nil ? buildingText("柜内净深","Inside depth") : buildingText("层板进深","Shelf depth")
                LazyVGrid(columns:[GridItem(.adaptive(minimum:112), alignment:.leading)], alignment:.leading, spacing:8) {
                    measure(buildingText("列净宽","Clear width"), width.valueMM)
                    measure(buildingText("每格净高","Clear height per opening"), opening.valueMM)
                    measure(depthTitle, depth)
                }.accessibilityIdentifier("building.cabinet.clearances")
            }
        }.padding(12).background(.quaternary,in:RoundedRectangle(cornerRadius:12))
    }

    private func measure(_ label: String, _ value: Double) -> some View {
        VStack(alignment:.leading, spacing:3) {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Text(value.formatted(.number.precision(.fractionLength(0...2))) + " mm")
                .font(.subheadline.bold()).monospacedDigit()
        }.accessibilityElement(children:.combine)
    }
}

/// An edge-only inspection thumbnail. It does not produce CAD geometry or claim
/// hidden-line removal/cutting. Sections are deliberately labelled as plans.
private struct CabinetViewThumbnail:BuildingLocalizedView {
    @Environment(\.locale) var buildingLocale
    let assembly: CabinetAssembly
    let view: CabinetSheetViewSpec
    var body: some View {
        Canvas { context, size in
            let panels = assembly.panels.filter { view.panelIDs.contains($0.id) }
            func dot(_ p: InteriorVector3, _ axis: InteriorVector3) -> Double { p.x * axis.x + p.y * axis.y + p.z * axis.z }
            let points = panels.flatMap { panel in
                [0.0, panel.sizeMM.x].flatMap { x in
                    [0.0, panel.sizeMM.y].flatMap { y in
                        [0.0, panel.sizeMM.z].map { z in InteriorVector3(panel.originMM.x + x, panel.originMM.y + y, panel.originMM.z + z) }
                    }
                }
            }
            let xs = points.map { dot($0, view.horizontalInBuilding) }, ys = points.map { dot($0, view.verticalInBuilding) }
            guard let minX = xs.min(), let maxX = xs.max(), let minY = ys.min(), let maxY = ys.max() else { return }
            let scale = min((size.width - 16) / max(1, maxX - minX), (size.height - 16) / max(1, maxY - minY))
            func projected(_ p: InteriorVector3) -> CGPoint {
                .init(x: (dot(p, view.horizontalInBuilding) - (minX + maxX) / 2) * scale + size.width / 2,
                      y: size.height / 2 - (dot(p, view.verticalInBuilding) - (minY + maxY) / 2) * scale)
            }
            for panel in panels {
                var path = Path()
                for axis in 0..<3 {
                    for a in [0.0, 1.0] { for b in [0.0, 1.0] {
                        var first = [panel.originMM.x, panel.originMM.y, panel.originMM.z]
                        let sizes = [panel.sizeMM.x, panel.sizeMM.y, panel.sizeMM.z]
                        first[(axis + 1) % 3] += a * sizes[(axis + 1) % 3]
                        first[(axis + 2) % 3] += b * sizes[(axis + 2) % 3]
                        var second = first; second[axis] += sizes[axis]
                        path.move(to: projected(.init(first[0], first[1], first[2])))
                        path.addLine(to: projected(.init(second[0], second[1], second[2])))
                    } }
                }
                context.stroke(path, with: .color(panel.role == .front ? .orange : .accentColor), lineWidth: 0.7)
            }
        }.accessibilityLabel(buildingText("柜体边线示意预览", "Cabinet edge schematic preview"))
    }
}
