// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingRecords
import FloeInteriorCore
import FloeBuildingResources

extension BuildingEditorProjectSession {
    var viewportFinishes: CADBuildingPalette {
        var palette = CADBuildingPalette()
        palette.whiteWallTile = BuildingResourceCatalog.whiteWallTile
        func rgb(_ id: String?) -> UInt32? {
            guard let id, let finish = InteriorWallFinishCatalog.finish(id: id) else { return nil }
            return UInt32(finish.colorHex, radix: 16)
        }
        let sizes = Dictionary(uniqueKeysWithValues: BuildingOpenAsset.allCases.filter { !$0.isModel }.map {
            ($0.assetID, SIMD2($0.dimensions.x, $0.dimensions.y))
        })
        for row in state.wallFinishes {
            palette.leftRepeatMM[row.wallID] = row.left.flatMap { sizes[$0] }
            palette.rightRepeatMM[row.wallID] = row.right.flatMap { sizes[$0] }
            if let id = row.left { palette.leftTiles[row.wallID] = furniture?.surfaceTiles[id] }
            if let id = row.right { palette.rightTiles[row.wallID] = furniture?.surfaceTiles[id] }
            palette.left[row.wallID] = rgb(row.left)
            palette.right[row.wallID] = rgb(row.right)
        }
        for (key, value) in state.openingFinishes {
            if let id = UUID(uuidString: key) { palette.openings[id] = CADBuildingPalette.Opening(rawValue: value) }
        }
        for (key, value) in state.floorFinishes ?? [:] {
            if let id = UUID(uuidString: key), BuildingFloorChoices.supports(value) {
                palette.floorTiles[id] = furniture?.surfaceTiles[value]
                palette.floorRepeatMM[id] = sizes[value]
                palette.floors[id] = rgb(value)
            }
        }
        return palette
    }
}

enum BuildingFloorChoices {
    static let ids = ["wood-oak", "wood-walnut", "tile-porcelain", "stone-marble"]
    static func supports(_ key: String) -> Bool {
        ids.contains(key) || BuildingOpenAsset.allCases.contains { !$0.isModel && $0.assetID == key }
    }
    static func title(_ key: String?, zh: Bool) -> String {
        guard let key else { return zh ? "无饰面" : "No finish" }
        guard let choice = InteriorWallFinishCatalog.finish(id: key) else { return zh ? "已有饰面" : "Existing finish" }
        return zh ? choice.nameZH : choice.nameEN
    }
}

struct BuildingFloorMenu: View {
    @Environment(\.locale) private var locale
    let surfaces: [CADBuildingElement]
    let values: [String:String]
    var chooseTexture: ((CADBuildingElement) -> Void)? = nil
    let apply: (CADBuildingElement, String?) -> Void
    private var zh: Bool { locale.language.languageCode?.identifier == "zh" }

    var body: some View {
        Menu {
            ForEach(Array(surfaces.enumerated()), id: \.element.id) { index, surface in
                let type = surface.kind == .space ? (zh ? "房间" : "Room") : (zh ? "楼板" : "Slab")
                let name = "\(type) \(index + 1) · \(surface.name)"
                if surfaces.count == 1 {
                    Section(name) { choices(surface) }
                } else {
                    Menu(name) { choices(surface) }
                }
            }
        } label: {
            let name = zh ? "地面" : "Floor finish"
            if surfaces.count == 1, let item = surfaces.first, let value = values[item.id.uuidString] {
                Label(name + " · " + BuildingFloorChoices.title(value, zh: zh), systemImage: "square.grid.3x3")
            } else {
                Label(name, systemImage: "square.grid.3x3")
            }
        }
        .lineLimit(1)
        .accessibilityIdentifier("building.floor.finish")
    }

    @ViewBuilder private func choices(_ surface: CADBuildingElement) -> some View {
        if let chooseTexture {
            Button { chooseTexture(surface) } label: {
                Label(zh ? "选地面贴图" : "Choose floor texture", systemImage: "square.grid.3x3")
            }.accessibilityIdentifier("building.floor.texture")
        }
        Picker(zh ? "地面饰面" : "Floor finish", selection: Binding(
            get: { values[surface.id.uuidString] ?? "" },
            set: { apply(surface, $0.isEmpty ? nil : $0) }
        )) {
            if let current = values[surface.id.uuidString], !BuildingFloorChoices.ids.contains(current) {
                Text(BuildingFloorChoices.title(current, zh: zh)).tag(current)
            }
            Text(zh ? "无饰面" : "No finish").tag("")
            ForEach(BuildingFloorChoices.ids, id: \.self) { id in
                Text(BuildingFloorChoices.title(id, zh: zh)).tag(id)
            }
        }.pickerStyle(.inline)
    }
}

struct BuildingNativeRoomOption:Identifiable,Equatable {
    let id:UUID
    let name:String
    let storeyID:UUID
    let storeyName:String
}

struct BuildingNativeModelPanel:View {
    private enum Mode: String { case plan, model }
    @Bindable var project:BuildingEditorProjectSession
    @Environment(\.locale) private var locale
    @State private var choosingRooms=false
    @State private var advancedTools = false
    @State private var visitedModel = false
    @State private var overview = false
    // Preserve the plan camera and floor when visiting the live CAD view.
    @State private var planViewport: WallViewport?
    @State private var planFloor: UUID?
    @State private var editingPlan = false
    @State private var selectedFurniture: UUID?
    @SceneStorage private var mode: Mode

    init(project: BuildingEditorProjectSession) {
        self.project = project
        _mode = SceneStorage(wrappedValue: .plan, "building.viewport.mode.\(project.projectID)")
    }
    private func copy(_ zh:String,_ en:String)->String {locale.language.languageCode?.identifier=="zh" ? zh:en}
    var body:some View {
        VStack(spacing:0) {
            HStack(spacing:10) {
                Picker(copy("模型工作台","Model workspace"),selection:$mode) {
                    Text(copy("二维平面", "2D Plan")).tag(Mode.plan)
                    Text(copy("三维模型", "3D Model")).tag(Mode.model)
                }.pickerStyle(.segmented).frame(maxWidth:380)
                .disabled(editingPlan || project.busy || project.furniture?.busy == true)
                .accessibilityIdentifier("building.model.mode")
                Spacer()
                Menu {
                    Button { choosingRooms = true } label: {
                        Label(copy("关联房间资料","Link room records"), systemImage: "link")
                    }.accessibilityIdentifier("building.rooms.link")
                    Button { advancedTools = true } label: {
                        Label(copy("高级建筑工具","Advanced building tools"), systemImage: "wrench.and.screwdriver")
                    }.accessibilityIdentifier("building.model.advanced")
                } label: {
                    Label(copy("更多建筑操作","More building actions"), systemImage: "ellipsis.circle")
                        .labelStyle(.iconOnly).frame(width: 44, height: 44)
                }
                .disabled(editingPlan || project.busy || project.furniture?.busy == true)
                .disabled(overview && mode == .model)
                .accessibilityIdentifier("building.model.more")
            }.padding(.horizontal,12)
            Divider()
            ZStack {
                // Mount on first visit. Preserve the renderer's camera across plan edits.
                if visitedModel || mode == .model {
                    let visible = mode == .model && !advancedTools
                    BuildingRoomView(project: project, storeyID: $planFloor,
                                     selectedID: $selectedFurniture, active: visible, overview: $overview)
                        .accessibilityIdentifier("building.model.3d")
                        .opacity(visible ? 1 : 0).allowsHitTesting(visible).accessibilityHidden(!visible)
                }
                if mode == .plan {
                    BuildingWallPlanEditor(project: project, storeyID: $planFloor,
                                           viewport: $planViewport, editingPlan: $editingPlan, selectedFurniture: $selectedFurniture)
                }
            }
            .onChange(of: mode, initial: true) { _, value in
                if value == .model { visitedModel = true } else { overview = false }
            }
            .disabled(project.busy)
        }
        .task(id: project.mountID) { await project.furniture?.restoreTiles() }
        .fullScreenCover(isPresented: $advancedTools) {
            // The cover owns its navigation bar. Keep the same workbench when width changes.
            NavigationStack {
                FloeBuildingWorkbenchView(document: project.nativeDocument, hostOwnsProjectSave: true, offersModelView: false)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarLeading) {
                            Button { advancedTools = false } label: {
                                Label(copy("返回建筑设计", "Back to building design"), systemImage: "chevron.backward")
                            }
                            .disabled(project.busy)
                        }
                    }
            }
        }
        .sheet(isPresented:$choosingRooms){BuildingRoomLinkSheet(project:project)}
    }
}

private struct BuildingRoomLinkSheet:View {
    @Bindable var project:BuildingEditorProjectSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var recordsID:RoomID?
    @State private var nativeID:UUID?
    @State private var width = "4000"
    @State private var depth = "3000"
    @State private var height = "2700"
    @State private var wall = "200"
    @State private var operation:Task<Void,Never>?
    @State private var failure:String?
    private func copy(_ zh:String,_ en:String)->String {locale.language.languageCode?.identifier=="zh" ? zh:en}
    var body:some View {
        let building = try? project.nativeDocument.building()
        let available = building.map { CADBuildingPalette.floorSurfaces(in: $0) } ?? []
        NavigationStack {
            Form {
                Section(copy("房间资料","Room records")) {
                    if project.roomOptions.isEmpty {
                        Text(copy("先在“工程与房间”中创建房间资料。","Create a room record in Project & rooms first."))
                    } else {
                        Picker(copy("资料中的房间","Recorded room"),selection:$recordsID) {
                            Text(copy("请选择","Choose a room")).tag(Optional<RoomID>.none)
                            ForEach(project.roomOptions){Text($0.name).tag(Optional($0.id))}
                        }
                    }
                }
                Section(copy("模型中的房间","Model room")) {
                    Picker(copy("选择房间","Choose a room"),selection:$nativeID) {
                        Text(copy("请选择","Choose a room")).tag(Optional<UUID>.none)
                        ForEach(project.nativeRoomOptions){Text($0.storeyName+" · "+$0.name).tag(Optional($0.id))}
                    }
                    Button(copy("建立关联","Link rooms")) {
                        guard let recordsID,let nativeID else{return}
                        run{try await project.linkRoom(recordsRoomID:recordsID,nativeRoomID:nativeID)}
                    }.disabled(recordsID==nil || nativeID==nil)
                }
                if (try? project.cad.building()) == nil {
                    Section(copy("创建初始矩形房间（毫米）","Create initial rectangular room (mm)")) {
                        TextField(copy("宽度","Width"),text:$width).keyboardType(.decimalPad)
                        TextField(copy("进深","Depth"),text:$depth).keyboardType(.decimalPad)
                        TextField(copy("层高","Height"),text:$height).keyboardType(.decimalPad)
                        TextField(copy("墙厚","Wall thickness"),text:$wall).keyboardType(.decimalPad)
                        Button(copy("从所选资料创建房间","Create room from selected record")) {
                            guard let recordsID,let w=Double(width),let d=Double(depth),let h=Double(height),let t=Double(wall) else {
                                failure=copy("请填写完整尺寸并选择房间。","Choose a room and complete all dimensions.");return
                            }
                            run{try await project.createInitialRoom(recordsRoomID:recordsID,widthMM:w,depthMM:d,heightMM:h,wallThicknessMM:t)}
                        }.disabled(recordsID==nil)
                    }
                }
                Section(copy("已有关联","Linked rooms")) {
                    ForEach(project.state.roomLinks,id:\.recordsRoomID) { link in
                        VStack(alignment:.leading,spacing:8) {
                            Text(project.roomOptions.first{$0.id==link.recordsRoomID}?.name ?? link.lastSyncedName)
                            if let native=project.nativeRoomOptions.first(where:{$0.id==link.nativeRoomID}) {
                                Text(native.storeyName+" · "+native.name).font(.caption).foregroundStyle(.secondary)
                                if let space = available.first(where: { $0.kind == .space && $0.id == native.id }) {
                                    let mount = project.mountID
                                    BuildingFloorMenu(surfaces: [space], values: project.state.floorFinishes ?? [:], chooseTexture: nil) { target, value in
                                        run {
                                            try await project.applyFloorFinish(value, to: target, mount: mount,
                                                                               snapshot: project.wallSnapshot())
                                        }
                                    }
                                    .buttonStyle(.borderless)
                                } else if building?.elements.contains(where: { $0.kind == .space && $0.id == native.id }) == true {
                                    Text(copy("此处已有楼板，请在二维平面的“地面”中选择楼板饰面。",
                                              "A slab overlaps this room. Choose its finish in 2D Plan under Floor finish."))
                                        .font(.caption).foregroundStyle(.secondary)
                                }
                                Button(copy("采用模型房间名称","Use model room name")){run{try await project.useNativeRoomName(link.recordsRoomID)}}
                                Button(copy("采用资料房间名称","Use recorded room name")){run{try await project.useRecordedRoomName(link.recordsRoomID)}}
                            } else {Text(copy("模型房间已不存在，请重新关联。","This model room is missing. Link it again."))}
                            Button(copy("解除关联","Unlink"),role:.destructive){run{try project.unlinkRoom(link.recordsRoomID)}}
                        }
                    }
                }
                if let failure {Section {Text(failure).font(.caption).textSelection(.enabled)}}
            }.disabled(project.busy || operation != nil)
            .navigationTitle(copy("房间关联","Room links")).navigationBarTitleDisplayMode(.inline)
            .toolbar {ToolbarItem(placement:.confirmationAction){Button(copy("完成","Done")){dismiss()}.disabled(operation != nil)}}
        }.task {do {try await project.refreshRoomOptions()} catch {failure=error.localizedDescription}}
        .interactiveDismissDisabled(operation != nil)
    }
    private func run(_ work:@escaping @MainActor () async throws -> Void) {
        guard operation==nil else{return};failure=nil
        operation=Task {@MainActor in
            defer{operation=nil}
            do{try await work()}catch{failure=error.localizedDescription}
        }
    }
}
#endif
