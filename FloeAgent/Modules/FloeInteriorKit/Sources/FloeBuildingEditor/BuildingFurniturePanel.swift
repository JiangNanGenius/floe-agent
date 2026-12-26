// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeInteriorCore
import FloeBuildingAssets

struct BuildingFurniturePanel: View {
    @Bindable var workspace:BuildingFurnitureWorkspace
    @Environment(\.locale) private var locale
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

    var body:some View {
        Form {
            Section(copy("家具库","Furniture library")) {
                TextField(copy("搜索名称或分类","Search names or categories"),text:$workspace.search)
                    .accessibilityIdentifier("building.furniture.search")
                ForEach(workspace.visibleProjectModels) { item in
                    Button { workspace.selectProjectModel(item) } label: {
                        HStack {
                            Image(systemName: "cube")
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.name(chinese: locale.language.languageCode?.identifier == "zh"))
                                Text(copy("本工程 · ", "In this project · ") + item.version)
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
                    if workspace.projectModels.isEmpty && workspace.rows.isEmpty {
                        Text(copy("导入家具模型包，或添加一把基础扶手椅开始布置。","Import a furniture package, or add the starter armchair."))
                            .foregroundStyle(.secondary)
                    }
                    Button(copy("添加基础扶手椅","Add starter armchair")){workspace.importStarter()}
                        .disabled(workspace.busy).accessibilityIdentifier("building.furniture.starter")
                }
                ForEach(workspace.visibleRows,id:\.buildingViewID) { row in
                    Button {workspace.select(row)} label:{
                        HStack {
                            VStack(alignment:.leading,spacing:4){Text(row.name);Text(row.version).font(.caption).foregroundStyle(.secondary)}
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
                  footer: { Text(copy("Poly Haven · CC0。点按下载模型，仅导入几何。", "Poly Haven · CC0. Tap to download geometry only.")) }
            }
            if let bundle=workspace.selectedBundle {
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
                Section(copy("位置（毫米）","Position (mm)")) {
                    Text(copy("从平面原点量到定位点，X 向右、Y 向上。高度从楼面量到同一点。",
                              "Measure to the anchor from the plan origin, X right and Y up. Height runs from the floor to that anchor."))
                        .font(.footnote).foregroundStyle(.secondary)
                    position("X", $workspace.xText, "x")
                    position("Y", $workspace.yText, "y")
                    position(copy("距楼面高度", "Height above floor"), $workspace.elevationText, "elevation")
                    position(copy("旋转角度", "Rotation (degrees)"), $workspace.yawText, "yaw")
                    Picker(copy("定位点","Anchor"),selection:$workspace.anchor) {
                        Text(copy("底面中心","Bottom center")).tag(FurnitureAnchor.bottomCenter)
                        Text(copy("底面左前角","Bottom front left")).tag(FurnitureAnchor.bottomFrontLeft)
                        Text(copy("几何中心","Geometric center")).tag(FurnitureAnchor.geometricCenter)
                    }
                    Button(copy("放入当前模型","Place in current model")){workspace.place()}
                        .disabled(workspace.fitWidth && workspace.proposedSize == nil)
                        .accessibilityIdentifier("building.furniture.place")
                }.disabled(workspace.busy)
                DisclosureGroup(copy("来源与版本","Source and version")) {
                    LabeledContent(copy("来源","Source"),value:bundle.manifest.provenance.source)
                    LabeledContent(copy("许可","License"),value:bundle.manifest.provenance.license.identifier)
                    Text(bundle.manifest.provenance.license.basis).font(.caption).textSelection(.enabled)
                }
            }
            if workspace.busy {
                Section {ProgressView(copy("正在处理家具…","Processing furniture…"));Button(copy("取消","Cancel")){workspace.cancel()}}
            }
            if workspace.completedPlacementID != nil {Section {Label(copy("家具已放入模型","Furniture placed"),systemImage:"checkmark.circle")}}
            if let error=workspace.errorDetails {
                Section {Label(copy("操作未完成","Operation incomplete"),systemImage:"exclamationmark.circle")
                    DisclosureGroup(copy("详细信息","Details")){Text(error).font(.caption).textSelection(.enabled)}}
            }
        }.task {if workspace.rows.isEmpty{workspace.reload()}}
    }
}
private extension FurnitureAssetSummary {
    var buildingViewID:BuildingFurnitureKey {BuildingFurnitureKey(self)}
}
#endif
