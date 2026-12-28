// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeInteriorCore
import FloeBuildingAssets
import FloeBuildingResources

struct BuildingFurniturePanel: View {
    @Bindable var workspace:BuildingFurnitureWorkspace
    @Environment(\.locale) private var locale
    @State private var browsing = false
    @State private var builtIn: BuildingBuiltInChoice?
    @State private var builtInID: UUID?
    @State private var category = ""
    @State private var expanded = false
    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }

    private func builtInLabel(_ choice: BuildingBuiltInChoice) -> some View {
        HStack(spacing: 12) {
            if case .fixture(let model) = choice.item, let image = BuildingResourceCatalog.fixturePreview(model.id) {
                Image(uiImage: image).resizable().scaledToFit().frame(width: 64, height: 56).accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(choice.item.name(chinese))
                let size = choice.item.dimensions
                Text("\(Int(size.x)) × \(Int(size.y)) × \(Int(size.z)) mm")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var builtInList: some View {
        let matches = BuildingBuiltInChoice.matching(workspace.search, category: category)
        return DisclosureGroup(isExpanded: $expanded) {
            Picker(copy("内置分类", "Built-in category"), selection: $category) {
                ForEach([""] + BuildingBuiltInChoice.categories, id: \.self) { key in
                    Text(BuildingBuiltInChoice.title(key, chinese: chinese)).tag(key)
                }
            }.accessibilityIdentifier("building.furniture.builtin.category")
            ForEach(matches) { choice in
                Button {
                    builtInID = nil
                    builtIn = choice
                } label: { builtInLabel(choice) }
                .disabled(workspace.busy)
                .accessibilityIdentifier("building.furniture.builtin." + choice.id)
            }
            if matches.isEmpty {
                Text(copy("没有匹配的内置家具", "No matching built-in furniture")).foregroundStyle(.secondary)
            }
        } label: {
            Text(copy("内置 · 离线可用", "Built in · Offline") + " (\(matches.count))")
        }
        .accessibilityIdentifier("building.furniture.builtin")
        .onChange(of: workspace.search, initial: true) { _, text in
            if !text.isEmpty { expanded = true }
        }
    }

    private func copy(_ zh:String,_ en:String)->String {locale.language.languageCode?.identifier=="zh" ? zh:en}
    private func position(_ label: String, _ value: Binding<String>, _ key: String) -> some View {
        LabeledContent(label) {
            TextField(label, text: value).keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing).monospacedDigit()
                .accessibilityIdentifier("building.furniture." + key)
        }
    }

    private var availableModels: [BuildingOpenAsset] {
        BuildingOpenAsset.allCases.filter { item in
            item.isModel && !workspace.hasProjectCopy(item) && item.matches(workspace.search) &&
            !workspace.rows.contains { $0.assetID == item.assetID && $0.version == item.version }
        }
    }

    @ViewBuilder private var projectCollection: some View {
        ForEach(workspace.visibleProjectCollection) { entry in
            Button {
                workspace.selectCollectionItem(entry.item, expected: entry.pin)
            } label: {
                HStack {
                    Image(systemName: "cube")
                    VStack(alignment: .leading, spacing: 4) {
                        Text(copy(entry.item.zh, entry.item.en))
                        Text(entry.location.label(chinese: chinese) + " · " + entry.item.collection)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if workspace.isSelectedProjectCopy(entry.pin) { Image(systemName: "checkmark") }
                }
            }
            .disabled(workspace.busy)
            .accessibilityIdentifier("building.furniture.project." + entry.item.id)
        }
    }

    @ViewBuilder private var librarySections: some View {
        Group {
            Section(copy("家具库","Furniture library")) {
                Button { browsing = true } label: {
                    Label(copy("浏览家具与陈设", "Browse furniture and decor"), systemImage: "square.grid.2x2")
                }.disabled(workspace.busy).accessibilityIdentifier("building.furniture.collection")
                TextField(copy("搜索名称或分类","Search names or categories"),text:$workspace.search)
                    .accessibilityIdentifier("building.furniture.search")
                builtInList
                projectCollection
                ForEach(workspace.visibleProjectModels) { item in
                    Button { workspace.selectProjectEdition(item) } label: {
                        HStack {
                            Image(systemName: "cube")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name(chinese: locale.language.languageCode?.identifier == "zh"))
                                let label = item.textured ? copy("本工程 · 含贴图 · ", "In project · Textured · ")
                                                          : copy("本工程 · ", "In this project · ")
                                Text(label + item.version)
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if workspace.selectedBundle?.manifest.assetID == item.assetID,
                               workspace.selectedBundle?.manifest.version == item.version {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    .disabled(workspace.busy)
                    .accessibilityIdentifier("building.furniture.project." + item.id)
                }
                if workspace.projectCopyUnavailable {
                    Label(copy("无法核验家具副本。请恢复工程附件后重新选择。",
                               "Couldn’t verify this furniture. Restore the project files and select it again."),
                          systemImage: "exclamationmark.circle")
                        .foregroundStyle(.secondary)
                }
                if !workspace.rows.contains(where: { $0.assetID == "floe.starter.absfrm.armchair" && $0.version == "1.9.3" }) {
                    Button(copy("添加基础扶手椅","Add starter armchair")){workspace.importStarter()}
                        .disabled(workspace.busy).accessibilityIdentifier("building.furniture.starter")
                }
                ForEach(workspace.visibleRows,id:\.buildingViewID) { row in
                    Button {workspace.select(row)} label:{
                        HStack {
                            VStack(alignment:.leading,spacing:4){
                                let model = BuildingFurnitureCollection.bundled?.items.first {
                                    $0.assetID == row.assetID && $0.version == row.version
                                }
                                if let edition = BuildingOpenModel.installed(row), edition.asset.baseColor != nil {
                                    Text(edition.name(chinese: chinese))
                                    Text(edition.textured ? copy("Poly Haven · 含贴图", "Poly Haven · Textured")
                                                          : copy("Poly Haven · 仅几何", "Poly Haven · Geometry only"))
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if let model {
                                    Text(copy(model.zh, model.en))
                                    let status = row.admission == .ready
                                        ? copy("已下载 · ", "Downloaded · ") : copy("待检查 · ", "Needs attention · ")
                                    Text(status + model.collection)
                                        .font(.caption).foregroundStyle(.secondary)
                                } else {
                                    Text(row.name)
                                    Text(row.assetID.hasPrefix("user.") ? copy("已导入 · ", "Imported · ") + row.version : row.version)
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if workspace.selection == BuildingFurnitureKey(row) {Image(systemName:"checkmark")}
                        }
                    }.disabled(workspace.busy)
                }
                Button(copy("刷新库","Refresh library")){workspace.reload()}.disabled(workspace.busy)
            }
            if !availableModels.isEmpty {
                Section {
                    ForEach(availableModels) { item in
                        Button {
                            workspace.importOpenModel(item, chinese: locale.language.languageCode?.identifier == "zh")
                        } label: {
                            BuildingOpenAssetRow(item: item, installed: false)
                        }
                        .disabled(workspace.busy)
                        .accessibilityIdentifier("building.furniture.open." + item.id)
                    }
                } header: { Text(copy("开放模型", "Open models")) }
                  footer: { Text(copy("Poly Haven · CC0。标有“含贴图”的模型会同时下载基色图。", "Poly Haven · CC0. Textured models include the base color image.")) }
            }
        }
    }

    var body: some View {
        Form {
            if let choice = builtIn {
                Section(copy("内置 · 离线可用", "Built in · Offline")) {
                    builtInLabel(choice)
                    Button(builtInID != nil && workspace.completedPlacementID == builtInID
                           ? copy("完成", "Done") : copy("取消", "Cancel")) {
                        builtIn = nil
                        builtInID = nil
                    }
                    .disabled(workspace.busy)
                    .accessibilityIdentifier("building.furniture.builtin.back")
                }
            } else {
                librarySections
            }
            if builtIn == nil, let bundle=workspace.selectedBundle {
                Section(copy("放置尺寸","Placement size")) {
                    Text(bundle.manifest.name).font(.headline)
                    Toggle(copy("按宽度等比缩放", "Scale proportionally by width"), isOn: $workspace.fitWidth)
                        .accessibilityIdentifier("building.furniture.fitWidth")
                    if workspace.fitWidth {
                        LabeledContent(copy("目标宽度 (mm)", "Target width (mm)")) {
                            TextField("mm", text: $workspace.widthText).multilineTextAlignment(.trailing)
                                .keyboardType(.numbersAndPunctuation).accessibilityIdentifier("building.furniture.width")
                        }
                    } else if let dimensions=bundle.manifest.declaredDimensions {
                        Toggle(copy("按标称尺寸放置","Use catalog dimensions"),isOn:$workspace.useCatalogDimensions)
                        if workspace.useCatalogDimensions {
                            Text("\(dimensions.width.formatted()) × \(dimensions.depth.formatted()) × \(dimensions.height.formatted()) \(dimensions.unit.rawValue)")
                            Toggle(copy("允许按各方向适配","Allow fitting each axis"),isOn:$workspace.allowNonUniformScaling)
                        }
                    }
                    if !workspace.fitWidth && (!workspace.useCatalogDimensions || bundle.manifest.declaredDimensions == nil) {
                        Picker(copy("源模型单位","Source model unit"),selection:$workspace.sourceUnit) {
                            Text(copy("请选择","Choose a unit")).tag(Optional<FurnitureLengthUnit>.none)
                            ForEach(FurnitureLengthUnit.allCases,id:\.self){Text($0.rawValue).tag(Optional($0))}
                        }
                    }
                    if let size = workspace.proposedSize {
                        LabeledContent(copy("宽 × 深 × 高", "Width × depth × height"),
                                       value: String(format: "%.1f × %.1f × %.1f mm", size.widthMM, size.depthMM, size.heightMM))
                            .font(.callout.monospacedDigit()).accessibilityIdentifier("building.furniture.size")
                    } else if workspace.fitWidth {
                        Text(copy("请输入大于零的宽度。", "Enter a width greater than zero.")).foregroundStyle(.secondary)
                    }
                }.disabled(workspace.busy)
            }
            if builtIn != nil || workspace.selectedBundle != nil {
                Section(copy("位置（毫米）","Position (mm)")) {
                    Text(copy("从平面原点量到定位点，X 向右、Y 向上。高度从楼面量到同一点。",
                              "Measure to the anchor from the plan origin, X right and Y up. Height runs from the floor to that anchor."))
                        .font(.footnote).foregroundStyle(.secondary)
                    position("X", $workspace.xText, "x")
                    position("Y", $workspace.yText, "y")
                    if builtIn == nil && workspace.ceilingEligible {
                        position(copy("距楼面高度", "Height above floor"), $workspace.panelLiftText, "elevation")
                        if workspace.manualLift {
                            Button(copy("恢复按房间净顶定位", "Use room ceiling again")) {
                                workspace.elevationText = "0"
                                workspace.manualLift = false
                            }
                        } else {
                            Text(copy("选定房间内的位置后自动贴顶。输入高度可手动调整。",
                                      "Choose a position within a room to mount at the ceiling. Type a height to override."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        position(copy("距楼面高度", "Height above floor"), $workspace.elevationText, "elevation")
                    }
                    position(copy("旋转角度", "Rotation (degrees)"), $workspace.yawText, "yaw")
                    Picker(copy("定位点","Anchor"),selection:$workspace.anchor) {
                        Text(copy("底面中心","Bottom center")).tag(FurnitureAnchor.bottomCenter)
                        Text(copy("底面左前角","Bottom front left")).tag(FurnitureAnchor.bottomFrontLeft)
                        Text(copy("几何中心","Geometric center")).tag(FurnitureAnchor.geometricCenter)
                    }
                    Button(copy("放入当前模型","Place in current model")) {
                        if let choice = builtIn {
                            let id = UUID()
                            builtInID = id
                            workspace.placeBuiltIn(choice, id: id, chinese: chinese)
                        } else { workspace.place() }
                    }
                    .disabled(builtIn == nil ? workspace.fitWidth && workspace.proposedSize == nil
                              : builtInID != nil && workspace.completedPlacementID == builtInID)
                    .accessibilityIdentifier("building.furniture.place")
                }.disabled(workspace.busy)
            }
            if builtIn == nil, let bundle = workspace.selectedBundle {
                DisclosureGroup(copy("来源与版本","Source and version")) {
                    LabeledContent(copy("来源","Source"),value:bundle.manifest.provenance.source)
                    LabeledContent(copy("许可","License"),value:bundle.manifest.provenance.license.identifier)
                    if let edition = BuildingOpenModel.installed(.init(manifest: bundle.manifest)), edition.textured {
                        LabeledContent(copy("版本", "Version"), value: edition.version)
                        if let author = bundle.manifest.provenance.attribution?.author {
                            LabeledContent(copy("作者", "Author"), value: author)
                        }
                        Text(edition.asset.source.absoluteString).font(.caption).textSelection(.enabled)
                        Text(edition.asset.colorURL.absoluteString).font(.caption).textSelection(.enabled)
                    }
                    Text(bundle.manifest.provenance.license.basis).font(.caption).textSelection(.enabled)
                }
            }
            if workspace.busy {
                Section {ProgressView(copy("正在处理家具…","Processing furniture…"));Button(copy("取消","Cancel")){workspace.cancel()}}
            }
            if workspace.completedPlacementID != nil, builtIn == nil || workspace.completedPlacementID == builtInID {Section {Label(copy("家具已放入模型","Furniture placed"),systemImage:"checkmark.circle")}}
            if let error=workspace.errorDetails, builtIn == nil || builtInID != nil {
                Section {Label(copy("操作未完成","Operation incomplete"),systemImage:"exclamationmark.circle")
                    DisclosureGroup(copy("详细信息","Details")){Text(error).font(.caption).textSelection(.enabled)}}
            }
        }.task {if workspace.rows.isEmpty{workspace.reload()}}
        .sheet(isPresented: $browsing) {
            PlanFurniturePicker(workspace: workspace, chinese: locale.language.languageCode?.identifier == "zh", libraryOnly: true) { selection in
                if case .collection(let item) = selection { workspace.selectCollectionItem(item) }
            }
        }
    }
}
private extension FurnitureAssetSummary {
    var buildingViewID:BuildingFurnitureKey {BuildingFurnitureKey(self)}
}
#endif
