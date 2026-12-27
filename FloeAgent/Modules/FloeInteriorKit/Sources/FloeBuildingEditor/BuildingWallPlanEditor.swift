// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingCAD
import FloeInteriorCore
import FloeBuildingRecords
import FloeBuildingResources

/// Direct plan editing for real native walls: continuous point-to-point
/// drawing, one explicit finish action, exact length + angle, selection,
/// endpoint dragging, thickness/height and the two face finishes. The viewport
/// is fitted once per floor (or by Fit) and then stays stable while walls are
/// added or edited, so the next tap lands on the point the user saw.
@MainActor
struct BuildingWallPlanEditor: View {
    @Bindable var project: BuildingEditorProjectSession
    @Environment(\.locale) private var locale
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var furnitureSelection: BuildingFurnitureSelection?
    @State private var furnitureChoices: [BuildingFurnitureSelection]?
    private struct NewRoomTarget: Identifiable {
        let id = UUID()
        let floor: UUID
        var rectangle: BuildingRoomRectangle? = nil
        let mount: UUID
        let snapshot: BuildingWallSnapshot
    }
    @State private var newRoom: NewRoomTarget?
    @State private var showingLibrary = false
    @State private var drop: PlanDrop?
    @State private var dropHeight = "0"
    @State private var placingID: UUID?
    @State private var planSelection: BuildingPlanSelection?
    @State private var building: CADBuildingDocument?
    @State private var floorTargets: [CADBuildingElement] = []
    @State private var measuredRooms: [BuildingRoomOutline] = []
    @State private var showInsideSizes = true
    @State private var snapshot: BuildingWallSnapshot?
    @Binding var storeyID: UUID?
    @Binding var viewport: WallViewport?
    @Binding var editingPlan: Bool
    @State private var repeatPlacement = false
    @State private var picked: BuildingFurnitureSelection?
    @State private var confirmingRemoval = false
    @State private var showingWallProperties = false
    @State private var rectangleMode = false
    @State private var rectangleStart: [Double]?
    @State private var chainOrigin: [Double]?
    @State private var chainCount = 0
    @FocusState private var numericFocus: Bool
    @State private var selectedWallID: UUID?
    @State private var textureTarget: BuildingWallTextureTarget?
    @State private var activeSide: InteriorWallSide?
    @State private var drawing = false
    @State private var panning = false
    @GestureState private var canvasDrag: DragGesture.Value?
    @State private var ignoreTouchUntil: ContinuousClock.Instant = .now
    @GestureState private var pinch: MagnifyGesture.Value?
    @State private var pendingStart: [Double]?
    @State private var snapEnabled = true
    @State private var lengthText = "3000"
    @State private var angleText = "0"
    @State private var thicknessText = "200"
    @State private var heightText = "2700"
    @State private var defaultedHeightStoreyID: UUID?
    @State private var drag: WallHandleDrag?
    @State private var operation: Task<Void, Never>?
    @State private var failure: String?
    @State private var confirmingDelete = false
    @State private var planSize: CGSize = .zero

    private struct WallHandleDrag: Equatable {
        let wallID: UUID
        let end: InteriorWallEndpoint
        var point: [Double]
    }

    private func copy(_ zh: String, _ en: String) -> String {
        locale.language.languageCode?.identifier == "zh" ? zh : en
    }

    private var canStartRoom: Bool {
        !rectangleMode && drop == nil && !drawing && !panning && operation == nil && snapshot != nil && (building?.elements.isEmpty ?? true)
            && project.cad.manifest.furniture.isEmpty && project.cad.manifest.cabinets.isEmpty
    }

    private var floorWalls: [BuildingWallSnapshot.Wall] {
        (snapshot?.walls ?? []).filter { $0.storeyID == storeyID }
    }

    private var selectedWall: BuildingWallSnapshot.Wall? {
        selectedWallID.flatMap { id in snapshot?.walls.first { $0.id == id } }
    }

    private var currentStorey: BuildingWallSnapshot.Storey? {
        snapshot?.storeys.first { $0.id == storeyID } ?? snapshot?.storeys.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if drop == nil {
                toolbar
                    .disabled(operation != nil || project.busy)
                Divider()
            }
            if snapshot != nil {
                GeometryReader { geometry in
                    let base = viewport ?? .fit(size: geometry.size, walls: floorWalls, surfaces: surfaces)
                    let visible = visibleViewport(base: base, size: geometry.size)
                    let current = WallPlanProjection(size: geometry.size, centre: visible.centre,
                                                     mmPerPoint: visible.mmPerPoint)
                    ZStack(alignment: .topLeading) {
                        planCanvas(projection: current)
                            .contentShape(Rectangle())
                            .gesture(canvasGesture(base: base, projection: current).exclusively(before:
                                SpatialTapGesture().onEnded { value in
                                guard !panning, pinch == nil, .now >= ignoreTouchUntil else { return }
                                if drop != nil {
                                    if placingID == nil { drop?.point = current.plan(value.location) }
                                } else { tap(current.plan(value.location), projection: current) }
                            }))
                        if rectangleMode {
                            rectangleOverlay(current)
                        } else if canStartRoom {
                            VStack(spacing: 12) {
                                Button {
                                    if let snapshot, let currentStorey {
                                        newRoom = NewRoomTarget(floor: currentStorey.id, mount: project.mountID,
                                                                snapshot: snapshot)
                                    }
                                } label: {
                                    Label(copy("快速建房", "Quick room"), systemImage: "square.grid.2x2")
                                        .frame(minHeight: 32)
                                }
                                .buttonStyle(.borderedProminent)
                                .accessibilityIdentifier("building.preset.open")
                                Button {
                                    rectangleMode = true
                                } label: {
                                    Label(copy("画矩形房间", "Draw a rectangle"), systemImage: "rectangle.dashed")
                                        .frame(minHeight: 44)
                                }
                                .accessibilityIdentifier("building.rectangle.start")
                                Text(copy("输入净宽和净深，或点「画墙」自由绘制。",
                                          "Enter inside dimensions or choose Draw walls."))
                                    .font(.callout).multilineTextAlignment(.center)
                            }
                            .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if let draft = drop {
                            if let point = canvasDrag.map({ current.plan($0.location) }) ?? draft.point {
                                draft.render(at: point, projection: current)
                            }
                        } else if !panning { handleOverlay(projection: current) }
                    }
                    .coordinateSpace(name: "building.wall.viewport")
                    .clipped()
                    .onAppear {
                        planSize = geometry.size
                        if viewport == nil { viewport = .fit(size: geometry.size, walls: floorWalls, surfaces: surfaces) }
                    }
                    .onChange(of: geometry.size) { _, size in
                        planSize = size
                        if viewport == nil { viewport = .fit(size: size, walls: floorWalls, surfaces: surfaces) }
                    }
                    .simultaneousGesture(MagnifyGesture()
                        .updating($pinch) { value, state, _ in state = value }
                        .onEnded { value in
                            ignoreTouchUntil = .now.advanced(by: .milliseconds(180))
                            viewport = base.zoomed(by: value.magnification, size: geometry.size, anchor: value.startAnchor)
                        })
                }
                .frame(minHeight: 80, maxHeight: .infinity)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("building.walls.plan")
                .accessibilityValue(planAccessibilityValue)
                .accessibilityLabel(copy("墙体平面", "Wall plan"))
                .confirmationDialog(copy("选择家具", "Choose furniture"), isPresented: Binding(
                    get: { furnitureChoices != nil },
                    set: { if !$0 { furnitureChoices = nil } }
                ), titleVisibility: .visible, presenting: furnitureChoices) { choices in
                    furnitureButtons(choices)
                    Button(copy("取消", "Cancel"), role: .cancel) {}
                }
                if let draft = drop { dropBar(draft) }
                else { inspector }
            } else {
                ProgressView(copy("正在读取墙体…", "Reading walls…"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let message = failure {
                HStack(alignment: .top, spacing: 8) {
                    Text(message).font(.callout).textSelection(.enabled)
                    Spacer()
                    Button(copy("关闭", "Dismiss")) { failure = nil }
                }
                .padding(10)
                .background(.bar)
            }
        }
        .task { reload() }
        .onChange(of: drawing || rectangleMode || drop != nil || operation != nil, initial: true) { _, editing in
            editingPlan = editing
        }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                if numericFocus {
                    Spacer()
                    Button(copy("完成", "Done")) { numericFocus = false }
                }
            }
        }
        .confirmationDialog(copy("移除选中的家具？", "Remove the selected item?"),
                            isPresented: $confirmingRemoval, titleVisibility: .visible,
                            presenting: picked) { item in
            Button(copy("移除", "Remove"), role: .destructive) {
                changeFurniture(item) { try project.removeFurniture(selection: item) }
            }
            Button(copy("取消", "Cancel"), role: .cancel) {}
        }
        .sheet(isPresented: $showingLibrary) {
            if let workspace = project.furniture {
                PlanFurniturePicker(workspace: workspace, chinese: chinese, choose: beginDrop)
            }
        }
        .sheet(item: $newRoom) { target in
            let zh = locale.language.languageCode?.identifier == "zh"
            QuickRoomForm(chinese: zh, rectangle: target.rectangle) { preset, title, finish in
                run {
                    try await project.createPresetRoom(preset, floor: target.floor, name: title, finish: finish,
                        chinese: zh, mount: target.mount, snapshot: target.snapshot)
                    viewport = nil
                    rectangleMode = false
                    rectangleStart = nil
                    selectedWallID = nil
                    showInsideSizes = true
                }
            }
        }
        .sheet(item: $textureTarget, onDismiss: reload) { target in
            if let workspace = project.furniture {
                BuildingWallTexturePicker(target: target, project: project, workspace: workspace)
            }
        }
        .sheet(item: $furnitureSelection) { selection in
            BuildingFurnitureInspector(project: project, selection: selection, completed: reload) {
                guard selection.isCurrent(in: project, on: currentStorey?.id) else { return }
                beginDrop(.duplicate(selection.item.placementInput, selection.item.actualDimensionsMM))
            }
        }
        .sheet(item: $planSelection) { selection in
            BuildingPlanInspector(project: project, selection: selection, completed: reload)
        }
        .onChange(of: project.mountID) { _, _ in
            cancelDrop()
            finishDrawing()
            picked = nil
            rectangleMode = false
            rectangleStart = nil
            newRoom = nil
            selectedWallID = nil
            showingLibrary = false
            showingWallProperties = false
            viewport = nil
            reload()
        }
        .onChange(of: project.state.wallRevision) { _, value in
            if operation == nil, snapshot?.wallRevision != value { reload() }
        }
        .onChange(of: project.nativeDocument.buildingChangeCount) { _, _ in
            if operation == nil { reload() }
        }
        .onDisappear {
            if drop != nil { cancelDrop() }
            furnitureChoices = nil
            operation?.cancel()
            operation = nil
            editingPlan = false
        }
        .confirmationDialog(copy("删除这面墙？", "Delete this wall?"),
                            isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button(copy("删除墙体及其门窗", "Delete wall and hosted openings"), role: .destructive) {
                guard let wall = selectedWall else { return }
                run {
                    let state = try currentWallState()
                    try await project.applyWallCommand(.deleteWall(wallID: wall.id),
                        expectedChangeCount: state.changeCount, expectedWallRevision: state.wallRevision)
                }
                selectedWallID = nil
                activeSide = nil
            }
            Button(copy("取消", "Cancel"), role: .cancel) {}
        }
    }

    private var planAccessibilityValue: String {
        let floor = currentStorey?.name ?? copy("楼层", "Floor")
        let wallCount = floorWalls.count
        let base = copy("\(floor)，\(wallCount) 面墙", "\(floor), \(wallCount) walls")
        let counts = copy("，\(openings.filter { $0.kind == .door }.count) 扇门，\(openings.filter { $0.kind == .window }.count) 扇窗",
                          ", \(openings.filter { $0.kind == .door }.count) doors, \(openings.filter { $0.kind == .window }.count) windows")
            + copy("，\(placements.count) 件家具", ", \(placements.count) furniture items")
        let roomSize = displayingSizes && floorRooms.count == 1
            ? copy("，净尺寸 ", ", Inside dimensions ") + (floorRooms.first?.sizeText ?? "") : ""
        guard let wall = selectedWall else { return base + counts + roomSize }
        let side = activeSide == nil ? "" : (activeSide == .left
            ? copy("，已选左饰面", ", left face selected")
            : copy("，已选右饰面", ", right face selected"))
        return base + copy("，已选 \(wall.name)", ", selected \(wall.name)") + side + counts + roomSize
    }

    private var floorRooms: [BuildingRoomOutline] {
        measuredRooms.filter { $0.storeyID == storeyID }
    }

    private var displayingSizes: Bool {
        showInsideSizes && !drawing && drag == nil && !floorRooms.isEmpty
    }

    private var surfaces: [CADBuildingElement] {
        floorTargets.filter { $0.storeyID == storeyID }
    }

    private func roomMenu(_ outline: BuildingRoomOutline, mount: UUID, snapshot: BuildingWallSnapshot) -> some View {
        let zh = locale.language.languageCode?.identifier == "zh"
        let size = outline.sizeText
        return Menu {
            Section(copy("净尺寸 \(size) · 选择地面并建房", "Inside \(size) · Choose a finish to create the room")) {
                ForEach(BuildingFloorChoices.ids, id: \.self) { key in
                    Button(BuildingFloorChoices.title(key, zh: zh)) {
                        run {
                            try await project.createRoomFromWalls(outline, name: copy("房间", "Room"),
                                                                  finish: key, mount: mount, snapshot: snapshot)
                        }
                    }
                }
            }
        } label: {
            Label(copy("按四墙建房间", "Room from walls"), systemImage: "square.dashed.inset.filled")
        }
        .lineLimit(1)
        .disabled(operation != nil || project.busy)
        .accessibilityIdentifier("building.floor.fromWalls")
        .accessibilityHint(copy("沿墙内侧创建房间并铺地，不添加楼板。",
                                "Create a room and floor finish inside the walls, without adding a slab."))
    }


    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }

    private func beginDrop(_ item: BuildingPlanItem) {
        repeatPlacement = false
        picked = nil
        guard let workspace = project.furniture, !workspace.busy, !project.busy,
              let floor = currentStorey, let snapshot, operation == nil,
              !project.closed, !drawing, (try? project.wallSnapshot()) == snapshot else {
            failure = copy("图纸已变更，请重新选择家具。", "The plan changed. Select the furniture again.")
            return
        }
        var room: UUID?
        var yaw = 0.0, height = 0.0
        switch item {
        case .catalog(let model):
            if model.category == "lighting" { height = max(0, min(floor.heightMM, floorWalls.map(\.heightMM).min() ?? floor.heightMM) - model.dimensions.z) }
            if model.category == "kitchen" { height = 750 }
        case .duplicate(let input, let size):
            guard placements.contains(where: { $0.item.placementInput == input }) else {
                failure = copy("家具已变更，请重新选择。", "The furniture changed. Select it again.")
                return
            }
            room = input.roomID
            yaw = input.pose.yawDegrees
            height = input.pose.elevationAboveFloorMM - (input.pose.anchor == .geometricCenter ? size.heightMM / 2 : 0)
        case .basic, .fixture: break
        }
        if room == nil && snapshot.storeys.filter({ $0.elevationMM == floor.elevationMM }).count != 1 {
            failure = copy("多个楼层标高相同，请从家具面板指定房间。",
                           "Several floors have this elevation. Choose a room in the furniture panel.")
            return
        }
        panning = false
        failure = nil
        selectedWallID = nil
        activeSide = nil
        furnitureChoices = nil
        drop = PlanDrop(item: item, mount: project.mountID, snapshot: snapshot, floor: floor,
                        room: room, yaw: yaw, height: height)
        dropHeight = String(format: "%.3f", height)
    }

    private func cancelDrop() {
        if let id = placingID { project.furniture?.cancelPlan(id) }
        placingID = nil
        repeatPlacement = false
        drop = nil
        failure = nil
    }

    private func confirmDrop(_ draft: PlanDrop) {
        guard let workspace = project.furniture, !workspace.busy, !project.busy,
              placingID == nil, drop?.id == draft.id, let point = draft.point, draft.fits else { return }
        failure = nil
        numericFocus = false
        if let original = draft.moving {
            guard let pose = original.planMove(center: point, yaw: draft.yaw) else {
                failure = copy("无法定位这件家具。", "Unable to position this item.")
                return
            }
            changeFurniture(original) {
                try project.applyFurnitureMove(pose, selection: original)
                drop = nil
            }
            return
        }
        let id = UUID()
        placingID = id
        let pose = FurniturePose(planXMM: point[0], planYMM: point[1], floorElevationMM: draft.floor.elevationMM,
                                 elevationAboveFloorMM: draft.height, yawDegrees: draft.yaw, anchor: .bottomCenter)
        workspace.confirmPlan(draft.item, id: id, pose: pose, room: draft.room, chinese: chinese) {
            guard placingID == id, drop?.id == draft.id, project.furniture === workspace,
                  currentStorey == draft.floor, project.mountID == draft.mount,
                  try project.wallSnapshot() == draft.snapshot else { throw BuildingEditorProjectError.staleBuilding }
            if case .duplicate(let input, _) = draft.item,
               !placements.contains(where: { $0.item.placementInput == input }) {
                throw BuildingEditorProjectError.staleBuilding
            }
        }
        Task { @MainActor in
            await workspace.waitForIdle()
            guard placingID == id, project.furniture === workspace else { return }
            placingID = nil
            if workspace.completedPlacementID == id {
                drop = nil
                reload()
                // Never reuse a point, request ID, or pre-commit snapshot.
                if repeatPlacement, let fresh = snapshot, project.mountID == draft.mount,
                   currentStorey == draft.floor, !project.closed, !drawing,
                   (try? project.wallSnapshot()) == fresh {
                    drop = PlanDrop(item: draft.item, mount: draft.mount, snapshot: fresh,
                                    floor: draft.floor, room: draft.room, yaw: draft.yaw, height: draft.height)
                }
            } else if workspace.projectCopyUnavailable {
                failure = copy("无法核对工程内的家具，请恢复完整工程后重试。",
                               "Restore the complete project and try again. Its furniture could not be verified.")
            } else {
                failure = copy("没有放入家具，请检查网络和可用空间后重试。",
                               "Furniture was not placed. Check the connection and storage, then retry.")
            }
        }
    }

    private func dropBar(_ draft: PlanDrop) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            if placingID != nil {
                if let value = project.furniture?.planProgress, value < 1 {
                    ProgressView(copy("正在下载模型…","Downloading model…"), value: value)
                } else {
                    ProgressView(copy("正在核对并放置…","Checking and placing…"))
                }
            } else {
                if !draft.fits {
                    Text(copy("请检查家具高度和楼层净高。","Check the item height and floor clearance."))
                        .foregroundStyle(.orange)
                } else if repeatPlacement && draft.point == nil {
                    Text(copy("点下一个位置，或点完成退出连续摆放。", "Tap the next spot, or tap Done to finish."))
                } else if let point = draft.point {
                    Text(String(format: "X %.0f   Y %.0f mm   %.0f°", point[0], point[1], draft.yaw))
                        .monospacedDigit()
                } else {
                    Text(copy("轻点或拖动画布选位置，再确认放置。", "Tap or drag on the plan, then confirm."))
                }
                HStack {
                    if draft.moving == nil {
                        Toggle(copy("连续", "Repeat"), isOn: $repeatPlacement)
                            .toggleStyle(.button)
                            .accessibilityIdentifier("building.plan.repeat")
                        Text(copy("离地 mm", "Lift mm"))
                    TextField("mm", text: $dropHeight)
                        .focused($numericFocus).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(maxWidth: 74)
                        .onChange(of: dropHeight) { _, value in
                            drop?.height = Double(value.replacingOccurrences(of: ",", with: ".")) ?? .nan
                        }
                    } else {
                        Label(copy("移动家具", "Move item"), systemImage: "arrow.up.and.down.and.arrow.left.and.right")
                    }
                    Spacer()
                    Button {
                        drop?.yaw = (draft.yaw + 90).truncatingRemainder(dividingBy: 360)
                    } label: { Label("90°", systemImage: "rotate.left").frame(minHeight: 44) }
                    .accessibilityIdentifier("building.plan.rotate")
                }
            }
            HStack {
                Button(repeatPlacement && draft.point == nil && placingID == nil
                        ? copy("完成", "Done") : copy("取消", "Cancel"), role: .cancel, action: cancelDrop)
                    .frame(minHeight: 44).accessibilityIdentifier("building.plan.cancel")
                Spacer()
                Text(draft.item.name(chinese)).lineLimit(1)
                Button(draft.moving == nil ? copy("放置", "Place") : copy("应用", "Apply")) { confirmDrop(draft) }
                    .buttonStyle(.borderedProminent)
                    .disabled(draft.point == nil || placingID != nil || !draft.fits || project.busy || project.furniture?.busy != false)
                    .accessibilityIdentifier("building.plan.confirm")
            }
        }
        .font(.callout).padding(.horizontal).background(.bar)
    }

    private var toolbar: some View {
        HStack(spacing: 4) {
            if rectangleMode {
                Label(rectangleStart == nil ? copy("指定第一个角", "First corner") : copy("指定对角", "Opposite corner"),
                      systemImage: "rectangle.dashed")
                Spacer()
                Button(copy("取消", "Cancel")) { rectangleMode = false; rectangleStart = nil }
                    .accessibilityIdentifier("building.rectangle.cancel")
            } else {
                ViewThatFits(in: .horizontal) {
                    mainTools.fixedSize(horizontal: true, vertical: false)
                    mainTools.labelStyle(.iconOnly).fixedSize(horizontal: true, vertical: false)
                }
                Spacer(minLength: 0)
                viewTools
                historyTools
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 6)
        .frame(minHeight: 48)
    }

    private var mainTools: some View {
        HStack(spacing: 6) {
            if drawing {
                Button { finishDrawing() } label: {
                    Label(copy("完成画墙", "Finish walls"), systemImage: "checkmark")
                }
                    .buttonStyle(.borderedProminent)
                    .accessibilityIdentifier("building.walls.finish")
                    .accessibilityHint(copy("结束本次连续画墙，已经放置的墙保留。",
                                             "Ends this continuous run; walls already placed are kept."))
            } else {
                Button {
                    picked = nil
                    drawing = true
                    panning = false
                    pendingStart = nil
                    selectedWallID = nil
                    activeSide = nil
                } label: {
                    Label(copy("画墙", "Draw walls"), systemImage: "pencil.and.outline")
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("building.walls.draw")
            }

            if !drawing, let workspace = project.furniture {
                Button { showingLibrary = true } label: {
                    Label(copy("摆家具", "Furniture"), systemImage: "sofa").frame(minHeight: 44)
                }
                .disabled(workspace.busy || operation != nil || project.busy || snapshot == nil)
                .accessibilityIdentifier("building.plan.furniture")
            }
        }
    }

    private var viewTools: some View {
        HStack(spacing: 2) {
            Toggle(isOn: $panning) { Image(systemName: "hand.draw") }
                .toggleStyle(.button)
                .accessibilityLabel(copy("平移视图", "Pan view"))
                .accessibilityIdentifier("building.walls.pan")

            if sizeClass != .compact {
                fitButton
            }

            Menu {
                if sizeClass == .compact { fitButton }
                viewOptions
            } label: {
                Label(copy("图层和显示", "Plan options"), systemImage: "slider.horizontal.3")
                    .labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
            }
            .accessibilityIdentifier("building.plan.options")
        }
    }

    private var fitButton: some View {
        Button { fitToWindow() } label: {
            Label(copy("适合窗口", "Fit to window"), systemImage: "arrow.up.left.and.arrow.down.right")
                .labelStyle(.iconOnly).frame(width: 44, height: 44)
        }
        .accessibilityIdentifier("building.walls.fit")
    }

    @ViewBuilder private var viewOptions: some View {
        Group {
            Picker(copy("楼层", "Floor"), selection: Binding(
                get: { storeyID ?? snapshot?.storeys.first?.id },
                set: { value in
                    furnitureChoices = nil
                    picked = nil
                    storeyID = value
                    pendingStart = nil
                    selectedWallID = nil
                    activeSide = nil
                    viewport = nil
                    panning = false
                }
            )) {
                ForEach(snapshot?.storeys ?? []) { storey in
                    Text(storey.name).tag(Optional(storey.id))
                }
            }
            .pickerStyle(.menu)
            .disabled(operation != nil || drawing)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityIdentifier("building.walls.floor")

            if !drawing, !placements.isEmpty {
                Menu {
                    furnitureButtons(placements)
                } label: {
                    Image(systemName: "chair.lounge")
                }
                .accessibilityLabel(copy("已放家具", "Placed furniture"))
                .accessibilityIdentifier("building.move.choose")
                .disabled(operation != nil || project.busy)
            }
            if !drawing, !floorRooms.isEmpty {
                Toggle(isOn: $showInsideSizes) {
                    Label(copy("室内净尺寸", "Inside dimensions"), systemImage: "ruler")
                }
                .accessibilityLabel(copy("室内净尺寸", "Inside dimensions"))
                .accessibilityValue(showInsideSizes ? copy("开", "On") : copy("关", "Off"))
                .accessibilityIdentifier("building.walls.insideSizes")
            }

            Toggle(isOn: $snapEnabled) {
                Label(copy("吸附", "Snap"), systemImage: "dot.squareshape.split.2x2")
            }
            .accessibilityLabel(copy("吸附", "Snap"))
            .accessibilityValue(snapEnabled ? copy("开", "On") : copy("关", "Off"))
            .accessibilityIdentifier("building.walls.snap")

            Button { zoom(by: 1.25) } label: { Label(copy("放大", "Zoom in"), systemImage: "plus.magnifyingglass") }
                .accessibilityLabel(copy("放大", "Zoom in"))
                .accessibilityIdentifier("building.walls.zoom.in")
            Button { zoom(by: 0.8) } label: { Label(copy("缩小", "Zoom out"), systemImage: "minus.magnifyingglass") }
                .accessibilityLabel(copy("缩小", "Zoom out"))
                .accessibilityIdentifier("building.walls.zoom.out")

        }
    }

    private var historyTools: some View {
        HStack(spacing: 0) {
            Button {
                run {
                    let state = try currentWallState()
                    _ = try project.undoWallChange(expectedChangeCount: state.changeCount,
                        expectedWallRevision: state.wallRevision)
                    resetChain()
                }
            } label: {
                Image(systemName: "arrow.uturn.backward").frame(width: 44, height: 44)
            }
            .disabled(project.busy || !project.canUndoWallChange)
            .accessibilityLabel(copy("撤销", "Undo"))
            .accessibilityIdentifier("building.walls.undo")
            Button {
                run {
                    let state = try currentWallState()
                    _ = try project.redoWallChange(expectedChangeCount: state.changeCount,
                        expectedWallRevision: state.wallRevision)
                    resetChain()
                }
            } label: {
                Image(systemName: "arrow.uturn.forward").frame(width: 44, height: 44)
            }
            .disabled(project.busy || !project.canRedoWallChange)
            .accessibilityLabel(copy("重做", "Redo"))
            .accessibilityIdentifier("building.walls.redo")
        }
    }

    private func planCanvas(projection: WallPlanProjection) -> some View {
        Canvas { context, size in
            drawGrid(projection: projection, context: &context)
            for surface in surfaces {
                let a = projection.screen(surface.a), b = projection.screen(surface.b)
                let path = Path(CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                       width: abs(a.x - b.x), height: abs(a.y - b.y)))
                if let key = project.state.floorFinishes?[surface.id.uuidString],
                   BuildingFloorChoices.ids.contains(key), let finish = InteriorWallFinishCatalog.finish(id: key) {
                    context.fill(path, with: .color(Color(hex: finish.colorHex).opacity(0.32)))
                }
                if surface.kind == .slab {
                    context.stroke(path, with: .color(.secondary.opacity(0.70)), lineWidth: 1)
                }
            }
            let furnitureBounds = drawFurniture(projection, context: &context)
            if displayingSizes {
                drawRoomSizes(projection, avoiding: furnitureBounds, context: &context)
            }
            for wall in floorWalls {
                let a = projection.screen(wall.a), b = projection.screen(wall.b)
                var path = Path()
                path.move(to: a)
                path.addLine(to: b)
                let lineWidth = max(3, min(28, wall.thicknessMM / projection.mmPerPoint))
                let opacity = drag?.wallID == wall.id ? 0.28 : (wall.id == selectedWallID ? 1.0 : 0.82)
                context.stroke(path, with: .color(.primary.opacity(opacity)),
                               style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                drawFinish(wall, side: .left, projection: projection, context: &context)
                drawFinish(wall, side: .right, projection: projection, context: &context)
                if wall.id == selectedWallID {
                    drawActiveSide(wall, projection: projection, context: &context)
                    drawDimension(wall, projection: projection, context: &context)
                }
            }
            for mark in marks { drawOpening(mark, projection, context: &context) }
            if let drag, let wall = floorWalls.first(where: { $0.id == drag.wallID }) {
                let a = drag.end == .start ? drag.point : wall.a
                let b = drag.end == .start ? wall.b : drag.point
                var path = Path()
                path.move(to: projection.screen(a))
                path.addLine(to: projection.screen(b))
                context.stroke(path, with: .color(.accentColor),
                               style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
            }
            let previewStart = pendingStart ?? canvasDrag.map {
                snapped(projection.plan($0.startLocation), scale: projection.mmPerPoint)
            }
            if drawing, !panning, let previewStart {
                let start = projection.screen(previewStart)
                context.fill(Path(ellipseIn: CGRect(x: start.x - 7, y: start.y - 7, width: 14, height: 14)),
                             with: .color(.accentColor))
                let liveEnd = canvasDrag.map {
                    snapped(projection.plan($0.location), scale: projection.mmPerPoint, from: previewStart)
                }
                if let preview = liveEnd ?? exactPreview() {
                    var path = Path()
                    path.move(to: start)
                    path.addLine(to: projection.screen(preview))
                    context.stroke(path, with: .color(.accentColor.opacity(0.6)),
                                   style: StrokeStyle(lineWidth: 2, dash: [8, 4]))
                    drawText(String(format: "%.0f mm", hypot(preview[0] - previewStart[0], preview[1] - previewStart[1])),
                             at: CGPoint(x: (start.x + projection.screen(preview).x) / 2,
                                         y: (start.y + projection.screen(preview).y) / 2 - 14),
                             context: &context)
                }
            }
            drawScaleRuler(size: size, projection: projection, context: &context)
        }
        .background(Color(uiColor: .systemBackground))
        .overlay {
            if floorWalls.isEmpty && surfaces.isEmpty && placements.isEmpty && !drawing && !canStartRoom {
                Text(copy("点「画墙」开始。", "Choose Draw walls to start."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(20)
                    .allowsHitTesting(false)
            }
        }
    }

    private var openings: [CADBuildingElement] {
        building?.elements.filter { $0.storeyID == storeyID && ($0.kind == .door || $0.kind == .window) } ?? []
    }

    private struct Mark {
        let item: CADBuildingElement
        let a, b: [Double]
        let thickness: Double
    }

    private var marks: [Mark] {
        let hosts = Dictionary(uniqueKeysWithValues: (building?.elements ?? []).filter { $0.kind == .wall }.map { ($0.id, $0) })
        return openings.compactMap { item in
            guard let host = item.hostID, let wall = hosts[host],
                  let offset = item.offsetMM, let width = item.widthMM,
                  let span = try? BuildingPlanEdit.span(wall, offset: offset, width: width) else { return nil }
            return Mark(item: item, a: span.0, b: span.1, thickness: wall.thicknessMM)
        }
    }

    private func insideSpan(_ id: UUID) -> BuildingInsideSpan? {
        guard let building, let wall = building.elements.first(where: { $0.id == id && $0.kind == .wall }) else { return nil }
        return BuildingInsideSpan(wall, in: building, rooms: project.cad.manifest.building?.rooms ?? [])
    }

    private func inspect(_ id: UUID, selected: CADBuildingElement? = nil,
                         adding: CADBuildingElement.Kind? = nil) {
        guard let snapshot, let building,
              let wall = building.elements.first(where: { $0.id == id && $0.kind == .wall }) else { return }
        let items = openings.filter { $0.hostID == id }.sorted { ($0.offsetMM ?? 0) < ($1.offsetMM ?? 0) }
        let rooms = project.cad.manifest.building?.rooms ?? []
        planSelection = .init(wall: wall, openings: items, snapshot: snapshot, selected: selected,
                              insideSpan: BuildingInsideSpan(wall, in: building, rooms: rooms),
                              mountID: project.mountID, model: building, rooms: rooms, adding: adding)
    }

    private func drawOpening(_ mark: Mark, _ projection: WallPlanProjection, context: inout GraphicsContext) {
        let a = projection.screen(mark.a), b = projection.screen(mark.b)
        let dx = b.x - a.x, dy = b.y - a.y, length = hypot(dx, dy)
        let line = max(6, min(28, mark.thickness / projection.mmPerPoint))
        var local = context
        local.translateBy(x: a.x, y: a.y)
        local.rotate(by: .radians(atan2(dy, dx)))
        let box = CGRect(x: 0, y: -line/2, width: length, height: line)
        local.fill(Path(box), with: .color(Color(uiColor: .systemBackground)))
        let door = mark.item.kind == .door
        let ink = GraphicsContext.Shading.color(door ? Color.orange : Color.blue)
        var symbol = Path()
        for x in [0.0, length] {
            symbol.move(to: CGPoint(x: x, y: -line/2 - 2))
            symbol.addLine(to: CGPoint(x: x, y: line/2 + 2))
        }
        if door {
            // A break with a dashed threshold, not an invented swing side.
            var threshold = Path()
            threshold.move(to: .zero)
            threshold.addLine(to: CGPoint(x: length, y: 0))
            local.stroke(threshold, with: ink, style: StrokeStyle(lineWidth: 2, dash: [4, 3]))
        } else {
            for y in [-line/4, line/4] {
                symbol.move(to: CGPoint(x: 0, y: y))
                symbol.addLine(to: CGPoint(x: length, y: y))
            }
        }
        local.stroke(symbol, with: ink, lineWidth: 2)
        if length > 44 {
            let label = door ? copy("门", "Door") : copy("窗", "Window")
            drawText(label, at: CGPoint(x: (a.x+b.x)/2, y: (a.y+b.y)/2 + line/2 + 10), context: &context)
        }
    }

    private var placements: [BuildingFurnitureSelection] {
        guard let snapshot, let floor = currentStorey else { return [] }
        return project.cad.manifest.furniture.enumerated().compactMap { index, item in
            guard item.onFloor(floor.id, in: building, snapshot: snapshot) else { return nil }
            return BuildingFurnitureSelection(item: item, number: index + 1, floor: floor.id, snapshot: snapshot,
                mount: project.mountID, preferredWall: selectedWall?.id)
        }
    }

    private func furnitureButtons(_ items: [BuildingFurnitureSelection]) -> some View {
        ForEach(items) { placed in
            Button(placementName(placed)) { inspectFurniture(placed) }
                .accessibilityIdentifier("building.move.item.\(placed.number)")
        }
    }

    private func inspectFurniture(_ placement: BuildingFurnitureSelection) {
        guard operation == nil, !drawing, placement.isCurrent(in: project, on: storeyID) else {
            failure = copy("请在当前楼层重新选择家具。", "Select the furniture again on the current floor.")
            return
        }
        furnitureSelection = placement
    }

    private func changeFurniture(_ selection: BuildingFurnitureSelection, apply: () throws -> Void) {
        guard operation == nil, selection.isCurrent(in: project, on: storeyID) else {
            cancelDrop()
            picked = nil
            failure = copy("家具已变更，请重新选择。", "The item changed. Select it again.")
            reload()
            return
        }
        do {
            try apply()
            failure = nil
            reload()
            picked = placements.first { $0.id == selection.id }
        } catch let problem as BuildingFurnitureMove.Problem {
            failure = problem.message(chinese)
        } catch {
            failure = copy("无法完成操作，请检查家具位置和约束。", "Check the position and constraints of this item.")
        }
    }

    private func pickedBar(_ selection: BuildingFurnitureSelection) -> some View {
        let input = selection.item.placementInput
        let size = selection.item.actualDimensionsMM
        let item = BuildingPlanItem.duplicate(input, size)
        return HStack(spacing: 4) {
            Button { picked = nil } label: {
                Label(copy("取消选中", "Deselect"), systemImage: "xmark").labelStyle(.iconOnly)
                    .frame(width: 44, height: 44)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    Button {
                        guard selection.isCurrent(in: project, on: storeyID) else { return }
                        beginDrop(item)
                        drop?.moving = selection
                    } label: { Label(copy("移动", "Move"), systemImage: "arrow.up.and.down.and.arrow.left.and.right") }
                    .accessibilityIdentifier("building.pick.move")
                    Button {
                        let pose = input.pose
                        let yaw = (pose.yawDegrees + 90).truncatingRemainder(dividingBy: 360)
                        changeFurniture(selection) {
                            try project.applyFurnitureMove(.absolute(x: pose.planXMM, y: pose.planYMM, yaw: yaw),
                                                           selection: selection)
                        }
                    } label: { Label("90°", systemImage: "rotate.left") }
                    .accessibilityIdentifier("building.pick.rotate")
                    Button { beginDrop(item) } label: {
                        Label(copy("复制", "Copy"), systemImage: "plus.square.on.square")
                    }.accessibilityIdentifier("building.pick.copy")
                    Button { inspectFurniture(selection) } label: {
                        Label(copy("精确定位", "Position"), systemImage: "ruler")
                    }.accessibilityIdentifier("building.pick.details")
                    Button(role: .destructive) { confirmingRemoval = true } label: {
                        Label(copy("移除", "Remove"), systemImage: "trash")
                    }.accessibilityIdentifier("building.pick.remove")
                }
                .buttonStyle(.bordered)
                .frame(minHeight: 50)
            }
        }
        .padding(.horizontal, 8)
    }

    private func placementName(_ placement: BuildingFurnitureSelection) -> String {
        let item = placement.item, pose = item.placementInput.pose
        let name = item.assetID == "floe.starter.absfrm.armchair" ? copy("扶手椅", "Armchair") : project.furniture?.rows.first {
            $0.assetID == item.assetID && $0.version == item.assetVersion
        }?.name ?? copy("家具", "Furniture")
        return "#\(placement.number)  \(name) · " + String(format: "X %.1f  Y %.1f", pose.planXMM, pose.planYMM)
    }

    private func drawRoomSizes(_ projection: WallPlanProjection, avoiding furniture: [CGRect],
                               context: inout GraphicsContext) {
        var occupied = furniture
        for wall in floorWalls {
            let a = projection.screen(wall.a), b = projection.screen(wall.b)
            let pad = max(wall.id == selectedWallID ? 38 : 9, wall.thicknessMM / projection.mmPerPoint / 2 + 6)
            occupied.append(CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                   width: abs(b.x - a.x), height: abs(b.y - a.y)).insetBy(dx: -pad, dy: -pad))
        }
        for mark in marks {
            let a = projection.screen(mark.a), b = projection.screen(mark.b)
            let middle = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
            occupied.append(CGRect(x: middle.x - 34, y: middle.y - 6, width: 68, height: 48))
        }
        for room in floorRooms {
            let a = projection.screen(room.minimum), b = projection.screen(room.maximum)
            let bounds = CGRect(x: a.x, y: b.y, width: b.x - a.x, height: a.y - b.y)
            let title = copy("净尺寸 ", "Inside ") + room.sizeText
            let label = context.resolve(Text(title).font(.caption.weight(.medium)).foregroundColor(.primary))
            let textSize = label.measure(in: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
            let size = CGSize(width: ceil(textSize.width) + 16, height: ceil(textSize.height) + 8)
            guard let box = BuildingRoomLabel.frame(size: size, inside: bounds, viewport: projection.size,
                                                     avoiding: occupied) else { continue }
            context.fill(Path(roundedRect: box, cornerRadius: 6),
                         with: .color(Color(uiColor: .systemBackground).opacity(0.92)))
            context.draw(label, at: CGPoint(x: box.midX, y: box.midY))
            occupied.append(box.insetBy(dx: -6, dy: -6))
        }
    }

    /// Recognition cue from the bundled OBJ's high seat and armrest bands.
    /// This stays inside the footprint and never participates in selection.
    static func armchairMark(_ item: FloeBuildingCADFurnitureBinding, at center: CGPoint,
                             width: CGFloat, depth: CGFloat) -> Path? {
        guard width.isFinite, depth.isFinite, min(width, depth) >= 14 else { return nil }
        let input = item.placementInput
        guard item.schemaVersion == 1, item.nativeImportVerified, item.instanceID == input.instanceID,
              item.assetID == "floe.starter.absfrm.armchair", input.assetID == item.assetID,
              item.assetVersion == "1.9.3", input.assetVersion == item.assetVersion,
              item.sourceSHA256 == "4da2ca4ee1b573dfd5feaee4b689794a362f8da6df2f89adb79886c4ab8cd0ce",
              input.sourceSHA256 == item.sourceSHA256, input.orientation == .cadYUp,
              input.pose.yawDegrees.isFinite else { return nil }

        // The front (+Z) is down in local screen coordinates. Leave it open.
        var mark = Path()
        mark.move(to: CGPoint(x: -0.41 * width, y: -0.41 * depth))
        mark.addLine(to: CGPoint(x: 0.39 * width, y: -0.41 * depth))
        for x in [-0.42 * width, 0.42 * width] {
            mark.move(to: CGPoint(x: x, y: -0.21 * depth))
            mark.addLine(to: CGPoint(x: x, y: 0.28 * depth))
        }
        let yaw = input.pose.yawDegrees.truncatingRemainder(dividingBy: 360)
        return mark.applying(CGAffineTransform(translationX: center.x, y: center.y)
            .rotated(by: -yaw * .pi / 180))
    }

    private func drawFurniture(_ projection: WallPlanProjection, context: inout GraphicsContext) -> [CGRect] {
        let reserve = displayingSizes
        var occupied: [CGRect] = []
        var marks = Path()
        var captions = Path()
        func caption(_ text: String, at point: CGPoint) {
            let label = context.resolve(Text(text).font(.caption2).foregroundStyle(.secondary))
            let size = label.measure(in: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
            captions.addRect(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                    width: size.width, height: size.height).insetBy(dx: -2, dy: -2))
            context.draw(label, at: point)
        }
        for placed in placements {
            let item = placed.item, input = item.placementInput
            guard let footprint = BuildingFurnitureFootprint(item) else { continue }
            let middle = projection.screen([footprint.center.x, footprint.center.y])
            let size = item.actualDimensionsMM
            let w = size.widthMM / projection.mmPerPoint, d = size.depthMM / projection.mmPerPoint
            if reserve {
                // Reserve the projected, rotated frame and its existing horizontal size label.
                let width = abs(footprint.right.x) * w + abs(footprint.up.x) * d
                let height = abs(footprint.right.y) * w + abs(footprint.up.y) * d
                let halfX = max(width / 2, min(w, d) > 32 ? 58 : 0) + 5
                let halfY = max(height / 2, min(w, d) > 52 ? 26 : 0) + 5
                occupied.append(CGRect(x: middle.x - halfX, y: middle.y - halfY,
                                       width: halfX * 2, height: halfY * 2))
            }
            var local = context
            local.translateBy(x: middle.x, y: middle.y)
            local.rotate(by: .degrees(-input.pose.yawDegrees))
            let frame = Path(roundedRect: CGRect(x: -w/2, y: -d/2, width: w, height: d), cornerRadius: 2)
            local.fill(frame, with: .color(.teal.opacity(0.13)))
            if placed.id == picked?.id {
                local.stroke(frame, with: .color(.accentColor), lineWidth: 3)
                local.fill(Path(ellipseIn: CGRect(x: -5, y: d / 2 - 5, width: 10, height: 10)), with: .color(.accentColor))
            } else {
                local.stroke(frame, with: .color(.teal), style: StrokeStyle(lineWidth: 1, dash: [4, 2]))
            }
            if let mark = Self.armchairMark(item, at: middle, width: w, depth: d) {
                marks.addPath(mark)
            }
            if min(w,d) > 32 {
                let text = String(format: "%.0f × %.0f", size.widthMM, size.depthMM)
                caption(text, at: middle)
                if min(w,d) > 52 {
                    caption("#\(placed.number)", at: CGPoint(x: middle.x, y: middle.y - 16))
                }
            }
        }
        if !marks.isEmpty {
            // Protect horizontal dimensions and numbers, including adjacent chairs.
            var detail = context
            if !captions.isEmpty { detail.clip(to: captions, options: .inverse) }
            detail.stroke(marks, with: .color(.primary.opacity(0.68)),
                          style: StrokeStyle(lineWidth: 1.4, lineCap: .round))
        }
        return occupied
    }

    @ViewBuilder
    private func handleOverlay(projection: WallPlanProjection) -> some View {
        if let wall = selectedWall, wall.storeyID == storeyID, !drawing {
            let a = drag.flatMap { $0.wallID == wall.id && $0.end == .start ? $0.point : nil } ?? wall.a
            let b = drag.flatMap { $0.wallID == wall.id && $0.end == .end ? $0.point : nil } ?? wall.b
            if drag == nil, pinch == nil, operation == nil,
               CGRect(origin: .zero, size: projection.size).contains(projection.screen([(a[0]+b[0])/2, (a[1]+b[1])/2])) {
                measureButton(wall, projection)
            }
            handle(at: projection.screen(a), end: .start, wall: wall, projection: projection)
            handle(at: projection.screen(b), end: .end, wall: wall, projection: projection)
        }
    }

    private func handle(at point: CGPoint, end: InteriorWallEndpoint, wall: BuildingWallSnapshot.Wall,
                        projection: WallPlanProjection) -> some View {
        let origin = end == .start ? wall.a : wall.b
        return Circle()
            .fill(Color(uiColor: .systemBackground))
            .overlay(Circle().stroke(Color.accentColor, lineWidth: 2))
            .frame(width: 19, height: 19)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .position(point)
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("building.wall.viewport")).onChanged { value in
                let point = draggedEndpoint(origin, translation: value.translation, excluding: wall.id, projection: projection)
                drag = WallHandleDrag(wallID: wall.id, end: end, point: point)
            }.onEnded { value in
                guard pinch == nil, .now >= ignoreTouchUntil else { drag = nil; return }
                guard drag?.wallID == wall.id, drag?.end == end else { return }
                self.drag = nil
                let point = draggedEndpoint(origin, translation: value.translation, excluding: wall.id, projection: projection)
                guard point != origin else { return }
                run {
                    let state = try currentWallState()
                    try await project.applyWallCommand(
                        .moveEndpoint(wallID: wall.id, end: end, point: point),
                        expectedChangeCount: state.changeCount,
                        expectedWallRevision: state.wallRevision
                    )
                }
            })
            .accessibilityLabel(end == .start ? copy("起点", "Start point") : copy("终点", "End point"))
            .accessibilityIdentifier("building.walls.handle." + end.rawValue)
    }

    @ViewBuilder
    private var inspector: some View {
        VStack(spacing: 0) {
            if drawing {
                drawingInspector
                Divider()
            } else if let picked {
                pickedBar(picked)
            } else if let wall = selectedWall {
                wallInspector(wall)
            } else {
                if rectangleMode {
                    Text(copy("点两个对角或沿对角线拖动，再确认净尺寸。", "Tap two opposite corners or drag diagonally, then confirm dimensions."))
                        .font(.callout).padding(10)
                } else if let building, let storeyID, let snapshot,
                          let outline = BuildingRoomOutline(building, storeyID: storeyID) {
                    roomMenu(outline, mount: project.mountID, snapshot: snapshot)
                        .buttonStyle(.borderedProminent).padding(6)
                } else if !surfaces.isEmpty, let snapshot {
                    HStack {
                        BuildingFloorMenu(surfaces: surfaces, values: project.state.floorFinishes ?? [:],
                            chooseTexture: { textureTarget = .init(floor: $0, snapshot: snapshot, mount: project.mountID) }) {
                            target, value in
                            let mount = project.mountID
                            run { try await project.applyFloorFinish(value, to: target, mount: mount, snapshot: snapshot) }
                        }
                        .lineLimit(1).frame(minHeight: 44)
                        Spacer()
                        Text(copy("点墙改尺寸或加门窗", "Select a wall to edit"))
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal, 10)
                } else if !canStartRoom {
                Text(placements.isEmpty && floorWalls.isEmpty && !surfaces.isEmpty
                    ? copy("点「地面」更换饰面。", "Choose Floor finish to change the surface.")
                    : placements.isEmpty
                    ? copy("点墙改尺寸和饰面，点门窗调整洞口。",
                           "Tap a wall for dimensions and finishes, or tap a door or window to edit it.")
                    : copy("点墙改尺寸和饰面，点门窗调整洞口，点家具移动或旋转。",
                           "Tap a wall for dimensions and finishes, an opening to edit it, or furniture to move or rotate it."))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(.bar)
    }

    private var drawingInspector: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                Label(pendingStart == nil ? copy("点取起点", "Tap the start") : copy("点取下一点", "Tap the next point"),
                      systemImage: "pencil.tip")
                    .font(.callout)
                if chainCount >= 2, let start = pendingStart, let origin = chainOrigin {
                    Button(copy("闭合到起点", "Close loop")) { addWall(from: start, to: origin) }
                        .buttonStyle(.borderedProminent)
                        .disabled(operation != nil || project.busy)
                        .accessibilityIdentifier("building.walls.closeLoop")
                }
                numericField(copy("长度 mm", "Length mm"), text: $lengthText, id: "building.walls.length")
                numericField(copy("角度°", "Angle°"), text: $angleText, id: "building.walls.angle")
                Button(copy("按长度放置", "Place exact length")) {
                    guard let start = pendingStart else { return }
                    guard let length = Double(lengthText), let angle = Double(angleText),
                          let endpoint = InteriorWallPlanGeometry.exactEndpoint(
                            start: start, lengthMM: length, angleDegrees: angle) else {
                        failure = copy("请输入有效长度和角度。", "Enter a valid length and angle.")
                        return
                    }
                    addWall(from: start, to: endpoint)
                }
                .disabled(pendingStart == nil)
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("building.walls.placeExact")
                numericField(copy("墙厚", "Thickness"), text: $thicknessText, id: "building.walls.new.thickness")
                numericField(copy("墙高", "Height"), text: $heightText, id: "building.walls.new.height")
                Text(copy("继续点取会从当前端点续画；“完成画墙”结束本次绘制。",
                          "Each further tap continues from the last point. Finish walls ends this run."))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(10)
        }
        .accessibilityIdentifier("building.walls.drawing.panel")
    }

    private func wallInspector(_ wall: BuildingWallSnapshot.Wall) -> some View {
        HStack(spacing: 0) {
            Button { selectedWallID = nil; activeSide = nil } label: {
                Label(copy("完成", "Done"), systemImage: "xmark")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
            .accessibilityIdentifier("building.walls.deselect")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 14) {
                    Button { inspect(wall.id) } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Label(copy("改尺寸", "Dimensions"), systemImage: "ruler")
                            let inside = insideSpan(wall.id)
                            let mm = BuildingRoomOutline.mm(inside?.millimetres ?? hypot(wall.b[0] - wall.a[0], wall.b[1] - wall.a[1]))
                            Text(inside == nil ? copy("中心线 \(mm) mm", "Centreline \(mm) mm")
                                               : copy("净尺寸 \(mm) mm", "Inside \(mm) mm"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(project.busy || operation != nil)
                    .accessibilityIdentifier("building.walls.openings")
                    Button { inspect(wall.id, adding: .door) } label: {
                        Label(copy("加门", "Door"), systemImage: "door.left.hand.open")
                    }.accessibilityIdentifier("building.wall.addDoor")
                    Button { inspect(wall.id, adding: .window) } label: {
                        Label(copy("加窗", "Window"), systemImage: "window.vertical.closed")
                    }.accessibilityIdentifier("building.wall.addWindow")
                    Menu {
                        sideButton(wall, side: .left)
                        sideButton(wall, side: .right)
                        swapSides(wall)
                    } label: {
                        Label(copy("墙面", "Finishes"), systemImage: "paintbrush")
                    }
                    .accessibilityIdentifier("building.wall.finishes")
                }
                .padding(.horizontal, 6).frame(minHeight: 52)
            }
            Button { showingWallProperties = true } label: {
                Label(copy("墙体属性", "Wall properties"), systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }
            .accessibilityIdentifier("building.wall.properties")
            .popover(isPresented: $showingWallProperties) {
                VStack(alignment: .leading, spacing: 18) {
                    HStack {
                        Text(copy("墙体属性", "Wall properties")).font(.headline)
                        Spacer()
                        Button(copy("完成", "Done")) { showingWallProperties = false }
                    }
                    numericField(copy("墙厚", "Thickness"), text: $thicknessText, id: "building.walls.thickness", commit: { value in
                        updateWall(wall, thickness: value, height: nil, name: nil)
                    })
                    numericField(copy("墙高", "Height"), text: $heightText, id: "building.walls.height", commit: { value in
                        updateWall(wall, thickness: nil, height: value, name: nil)
                    })
                    Button(role: .destructive) {
                        showingWallProperties = false
                        confirmingDelete = true
                    } label: {
                        Label(copy("删除墙体", "Delete wall"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("building.walls.delete")
                }
                .padding().frame(idealWidth: 310)
                .presentationDetents([.medium, .large])
            }
        }
        .disabled(operation != nil || project.busy)
        .accessibilityIdentifier("building.walls.properties")
        .onAppear {
            thicknessText = String(format: "%.0f", wall.thicknessMM)
            heightText = String(format: "%.0f", wall.heightMM)
        }
        .onChange(of: wall) { _, value in
            thicknessText = String(format: "%.0f", value.thicknessMM)
            heightText = String(format: "%.0f", value.heightMM)
        }
    }

    private func swapSides(_ wall: BuildingWallSnapshot.Wall) -> some View {
        Button {
            run {
                let state = try currentWallState()
                try await project.applyWallCommand(.swapFinishes(wallID: wall.id),
                    expectedChangeCount: state.changeCount,
                    expectedWallRevision: state.wallRevision)
            }
        } label: {
            Label(copy("对调饰面", "Swap finishes"), systemImage: "arrow.left.arrow.right")
        }
        .disabled(project.busy)
        .accessibilityIdentifier("building.walls.swapFinishes")
    }

    private func sideButton(_ wall: BuildingWallSnapshot.Wall, side: InteriorWallSide) -> some View {
        let selected = activeSide == side
        let finishID = side == .left ? wall.leftFinishID : wall.rightFinishID
        return Menu {
            Button(copy("查看这一面", "Show this face")) { activeSide = side }
            Divider()
            Button(copy("默认暖白哑光", "Default matte white")) { setFinish(wall, side: side, id: nil) }
            if let snapshot, let workspace = project.furniture {
                Button {
                    textureTarget = .init(wall: wall, side: side, snapshot: snapshot, mount: project.mountID)
                } label: {
                    Label(copy("浏览墙面贴图…", "Browse wall textures…"), systemImage: "square.grid.2x2")
                }.disabled(workspace.busy)
            }
            ForEach(snapshot?.finishCatalog ?? []) { finish in
                Button {
                    setFinish(wall, side: side, id: finish.id)
                } label: {
                    Label(finish.name(chinese: locale.language.languageCode?.identifier == "zh"),
                          systemImage: finishID == finish.id ? "checkmark" : "square")
                }
            }
        } label: {
            Label((side == .left ? copy("左饰面", "Left face") : copy("右饰面", "Right face"))
                    + ": " + finishMenuSummary(finishID),
                  systemImage: selected ? "rectangle.lefthalf.inset.filled" : "rectangle.split.2x1")
        }
        .buttonStyle(.bordered)
        .tint(selected ? .accentColor : nil)
        .disabled(project.busy)
        .accessibilityIdentifier("building.walls.finish." + side.rawValue)
        .accessibilityValue(selected ? copy("已选", "Selected") : copy("未选", "Not selected"))
    }

    private func numericField(_ title: String, text: Binding<String>, id: String,
                              commit: ((Double) -> Void)? = nil) -> some View {
        HStack(spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            TextField(title, text: text)
                .focused($numericFocus)
                .keyboardType(.decimalPad)
                .multilineTextAlignment(.trailing)
                .frame(width: 72)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier(id)
                .onSubmit {
                    guard let value = Double(text.wrappedValue) else { return }
                    commit?(value)
                }
            if let commit {
                Button {
                    guard let value = Double(text.wrappedValue) else { return }
                    commit(value)
                } label: {
                    Image(systemName: "checkmark.circle")
                }
                .buttonStyle(.plain)
                .accessibilityLabel(copy("应用", "Apply"))
                .accessibilityIdentifier(id + ".apply")
            }
        }
    }

    private func finishMenuSummary(_ id: String?) -> String {
        guard let id, let finish = InteriorWallFinishCatalog.finish(id: id) else {
            return copy("暖白哑光", "Warm matte white")
        }
        return finish.name(chinese: locale.language.languageCode?.identifier == "zh")
    }

    private func drawFinish(_ wall: BuildingWallSnapshot.Wall, side: InteriorWallSide,
                            projection: WallPlanProjection, context: inout GraphicsContext) {
        guard let hex = side == .left ? wall.leftFinishColorHex : wall.rightFinishColorHex else { return }
        drawStripe(wall, side: side, hex: hex, width: 5, projection: projection, context: &context)
    }

    /// The selected face is shown as a wider translucent stripe even when it
    /// has no finish yet. This is the only persistent visual cue that the
    /// left/right assignment the menu will change is the side the user meant.
    private func drawActiveSide(_ wall: BuildingWallSnapshot.Wall,
                                projection: WallPlanProjection, context: inout GraphicsContext) {
        guard let activeSide else { return }
        drawStripe(wall, side: activeSide, hex: "007AFF", width: 14, opacity: 0.35,
                   projection: projection, context: &context)
        let midpoint = projection.screen([
            (wall.a[0] + wall.b[0]) / 2,
            (wall.a[1] + wall.b[1]) / 2,
        ])
        drawText(activeSide == .left ? copy("左饰面", "Left face") : copy("右饰面", "Right face"),
                 at: CGPoint(x: midpoint.x, y: midpoint.y + 30), context: &context)
    }

    private func drawStripe(_ wall: BuildingWallSnapshot.Wall, side: InteriorWallSide, hex: String,
                            width: CGFloat, opacity: Double = 1,
                            projection: WallPlanProjection, context: inout GraphicsContext) {
        let segment = InteriorWallPlanSegment(a: wall.a, b: wall.b, thicknessMM: wall.thicknessMM)
        let offset = (wall.thicknessMM / 2 + 35) * (side == .left ? 1 : -1)
        guard let stripe = InteriorWallPlanGeometry.offsetSegment(segment, by: offset) else { return }
        var path = Path()
        path.move(to: projection.screen(stripe.a))
        path.addLine(to: projection.screen(stripe.b))
        context.stroke(path, with: .color(Color(hex: hex).opacity(opacity)),
                       style: StrokeStyle(lineWidth: width, lineCap: .round, dash: width > 8 ? [] : [7, 4]))
    }

    private func drawDimension(_ wall: BuildingWallSnapshot.Wall, projection: WallPlanProjection,
                               context: inout GraphicsContext) {
        let a = projection.screen(wall.a), b = projection.screen(wall.b)
        drawText("A", at: CGPoint(x: a.x, y: a.y - 24), context: &context)
        drawText("B", at: CGPoint(x: b.x, y: b.y - 24), context: &context)
    }

    private func measureButton(_ wall: BuildingWallSnapshot.Wall, _ projection: WallPlanProjection) -> some View {
        let a = projection.screen(wall.a), b = projection.screen(wall.b)
        let mid = CGPoint(x: (a.x + b.x) / 2, y: (a.y + b.y) / 2)
        let isHorizontal = abs(a.x - b.x) >= abs(a.y - b.y)
        let span = insideSpan(wall.id)
        let length = span?.millimetres ?? hypot(wall.b[0] - wall.a[0], wall.b[1] - wall.a[1])
        let kind = span == nil ? copy("轴线", "Axis") : copy("净长", "Inside")
        let x = mid.x + (isHorizontal ? 0 : (mid.x < projection.size.width / 2 ? 84 : -84))
        let y = mid.y + (isHorizontal ? (mid.y < projection.size.height / 2 ? 44 : -44) : 0)
        return Button { inspect(wall.id) } label: {
            Label(kind + " " + BuildingRoomOutline.mm(length) + " mm", systemImage: "pencil")
                .font(.caption.bold().monospacedDigit()).padding(8)
                .background(.regularMaterial, in: Capsule()).frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .accessibilityIdentifier("building.walls.measure")
        .position(x: max(72, min(x, projection.size.width - 72)), y: max(22, min(y, projection.size.height - 22)))
    }

    private func drawText(_ value: String, at point: CGPoint, context: inout GraphicsContext) {
        context.draw(Text(value).font(.caption2).foregroundStyle(.secondary), at: point)
    }

    private func fitToWindow() {
        viewport = .fit(size: planSize, walls: floorWalls, surfaces: surfaces)
    }

    private func zoom(by factor: Double) {
        let base = viewport ?? .fit(size: planSize, walls: floorWalls, surfaces: surfaces)
        viewport = base.zoomed(by: factor)
    }

    @ViewBuilder
    private func rectangleOverlay(_ projection: WallPlanProjection) -> some View {
        if let first = rectangleStart ?? canvasDrag.map({ projection.plan($0.startLocation) }) {
            let a = projection.screen(first)
            Group {
                Circle().fill(.tint).frame(width: 12, height: 12).position(a)
                if let last = canvasDrag?.location {
                    let box = CGRect(x: min(a.x, last.x), y: min(a.y, last.y),
                                     width: abs(a.x - last.x), height: abs(a.y - last.y))
                    Rectangle().fill(Color.accentColor.opacity(0.08))
                        .overlay(Rectangle().stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4])))
                        .frame(width: box.width, height: box.height).position(x: box.midX, y: box.midY)
                    if let room = BuildingRoomRectangle(first, projection.plan(last)) {
                        Text("\(Int(room.width)) × \(Int(room.depth)) mm")
                            .font(.caption.monospacedDigit()).padding(6).background(.regularMaterial, in: Capsule())
                            .position(x: box.midX, y: box.midY)
                    }
                }
            }
            .allowsHitTesting(false)
        }
    }

    private func openRectangle(_ a: [Double], _ b: [Double]) {
        guard !project.busy, operation == nil, let snapshot, let currentStorey, newRoom == nil else { return }
        guard let rectangle = BuildingRoomRectangle(a, b) else {
            failure = copy("请重新指定对角，净宽和净深须在 300 至 100000 毫米内。",
                           "Choose another corner. Each side must be 300–100,000 mm.")
            return
        }
        failure = nil
        rectangleMode = false
        rectangleStart = nil
        newRoom = NewRoomTarget(floor: currentStorey.id, rectangle: rectangle,
                                mount: project.mountID, snapshot: snapshot)
    }

    private func tap(_ point: [Double], projection: WallPlanProjection) {
        guard !project.busy, operation == nil else { return }
        if rectangleMode {
            if let first = rectangleStart { openRectangle(first, point) }
            else { rectangleStart = point }
            return
        }
        if drawing {
            let snappedPoint = snapped(point, scale: projection.mmPerPoint, from: pendingStart)
            guard let start = pendingStart else {
                pendingStart = snappedPoint
                return
            }
            guard hypot(snappedPoint[0] - start[0], snappedPoint[1] - start[1]) >= 1 else { return }
            addWall(from: start, to: snappedPoint)
            return
        }
        picked = nil
        if let wall = hitWall(point, scale: projection.mmPerPoint) {
            let mark = marks.first { target in
                guard target.item.hostID == wall.id else { return false }
                let ax = point[0] - target.a[0], ay = point[1] - target.a[1]
                let dx = target.b[0] - target.a[0], dy = target.b[1] - target.a[1]
                let t = (ax * dx + ay * dy) / (dx * dx + dy * dy)
                return (0...1).contains(t)
            }
            if let mark { inspect(wall.id, selected: mark.item) }
            selectedWallID = wall.id
            activeSide = side(of: point, wall: wall)
            thicknessText = String(format: "%.0f", wall.thicknessMM)
            heightText = String(format: "%.0f", wall.heightMM)
        } else {
            let hits = BuildingFurnitureSelection.hits(at: point, on: storeyID, in: placements)
            if hits.count > 1 {
                furnitureChoices = hits
            } else if let placed = hits.first {
                selectedWallID = nil
                activeSide = nil
                picked = placed
            } else {
                selectedWallID = nil
                activeSide = nil
            }
        }
    }

    /// Which face the tap was nearest. The authored direction a→b defines the
    /// left normal; a tap exactly on the centre line leaves the side unset.
    private func side(of point: [Double], wall: BuildingWallSnapshot.Wall) -> InteriorWallSide? {
        let dx = wall.b[0] - wall.a[0], dy = wall.b[1] - wall.a[1]
        let cross = dx * (point[1] - wall.a[1]) - dy * (point[0] - wall.a[0])
        let length = hypot(dx, dy)
        guard length > 0.000_001, abs(cross) / length > 20 else { return nil }
        return cross > 0 ? .left : .right
    }

    private func hitWall(_ point: [Double], scale: Double) -> BuildingWallSnapshot.Wall? {
        let segments = floorWalls.map {
            InteriorWallPlanSegment(a: $0.a, b: $0.b, thicknessMM: $0.thicknessMM)
        }
        guard let index = InteriorWallPlanGeometry.hitTest(point, segments: segments,
                                                           minimumToleranceMM: 12 * scale) else { return nil }
        return floorWalls[index]
    }

    private func snapped(_ point: [Double], scale: Double, from start: [Double]? = nil,
                         excluding wallID: UUID? = nil) -> [Double] {
        guard snapEnabled else { return InteriorWallPlanGeometry.chainPoint(point) }
        let segments = floorWalls.filter { $0.id != wallID }.map {
            InteriorWallPlanSegment(a: $0.a, b: $0.b, thicknessMM: $0.thicknessMM)
        }
        // Existing corners and walls win over grid and orthogonal guides.
        let target = InteriorWallPlanGeometry.snapped(point, segments: segments, gridMM: 0,
            endpointToleranceMM: min(450, 14 * scale), axisToleranceMM: min(300, 9 * scale))
        if target != point { return target }
        var grid = InteriorWallPlanGeometry.snapped(point, segments: [], gridMM: 50)
        if let start {
            let dx = abs(point[0] - start[0]), dy = abs(point[1] - start[1])
            let tolerance = min(250, 9 * scale)
            if dy <= tolerance, dx > tolerance { grid[1] = start[1] }
            if dx <= tolerance, dy > tolerance { grid[0] = start[0] }
        }
        return grid
    }

    private func draggedEndpoint(_ origin: [Double], translation: CGSize, excluding wallID: UUID,
                                 projection: WallPlanProjection) -> [Double] {
        let point = [origin[0] + translation.width * projection.mmPerPoint,
                     origin[1] - translation.height * projection.mmPerPoint]
        return snapped(point, scale: projection.mmPerPoint, excluding: wallID)
    }

    private func visibleViewport(base: WallViewport, size: CGSize) -> WallViewport {
        if let pinch { return base.zoomed(by: pinch.magnification, size: size, anchor: pinch.startAnchor) }
        if (panning || (!drawing && drop == nil && !rectangleMode)), let canvasDrag { return base.panned(by: canvasDrag.translation) }
        return base
    }

    private func canvasGesture(base: WallViewport, projection: WallPlanProjection) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("building.wall.viewport"))
            .updating($canvasDrag) { value, state, _ in
                if placingID == nil { state = value }
            }
            .onEnded { value in
                guard pinch == nil, .now >= ignoreTouchUntil else { return }
                if rectangleMode {
                    openRectangle(rectangleStart ?? projection.plan(value.startLocation), projection.plan(value.location))
                } else if drop != nil {
                    if placingID == nil { drop?.point = projection.plan(value.location) }
                } else if panning || !drawing {
                    viewport = base.panned(by: value.translation)
                } else if drawing, operation == nil, !project.busy {
                    let start = pendingStart ?? snapped(projection.plan(value.startLocation), scale: projection.mmPerPoint)
                    let end = snapped(projection.plan(value.location), scale: projection.mmPerPoint, from: start)
                    guard hypot(end[0] - start[0], end[1] - start[1]) >= 1 else { return }
                    addWall(from: start, to: end)
                }
            }
    }

    private func gridInterval(at scale: Double) -> Double {
        let target = scale * 36
        let magnitude = pow(10, floor(log10(target)))
        return [magnitude, 2 * magnitude, 5 * magnitude, 10 * magnitude].first { $0 >= target } ?? target
    }

    private func drawScaleRuler(size: CGSize, projection: WallPlanProjection, context: inout GraphicsContext) {
        let distance = gridInterval(at: projection.mmPerPoint)
        let width = distance / projection.mmPerPoint
        let right = size.width - 18
        let left = right - width
        let y = size.height - 16
        var ruler = Path()
        ruler.move(to: CGPoint(x: left, y: y - 3))
        ruler.addLine(to: CGPoint(x: left, y: y))
        ruler.addLine(to: CGPoint(x: right, y: y))
        ruler.addLine(to: CGPoint(x: right, y: y - 3))
        context.stroke(ruler, with: .color(.secondary), lineWidth: 1)
        let title = distance >= 1_000 ? String(format: "%g m", distance / 1_000) : String(format: "%g mm", distance)
        drawText(title, at: CGPoint(x: (left + right) / 2, y: y - 10), context: &context)
    }

    private func drawGrid(projection: WallPlanProjection, context: inout GraphicsContext) {
        let interval = gridInterval(at: projection.mmPerPoint)
        let topLeft = projection.plan(.zero)
        let bottomRight = projection.plan(CGPoint(x: projection.size.width, y: projection.size.height))
        var grid = Path()
        for x in stride(from: ceil(topLeft[0] / interval) * interval, through: bottomRight[0], by: interval) {
            let x = projection.screen([x, 0]).x
            grid.move(to: CGPoint(x: x, y: 0))
            grid.addLine(to: CGPoint(x: x, y: projection.size.height))
        }
        for y in stride(from: ceil(bottomRight[1] / interval) * interval, through: topLeft[1], by: interval) {
            let y = projection.screen([0, y]).y
            grid.move(to: CGPoint(x: 0, y: y))
            grid.addLine(to: CGPoint(x: projection.size.width, y: y))
        }
        context.stroke(grid, with: .color(.secondary.opacity(0.17)), lineWidth: 0.5)
    }

    private func exactPreview() -> [Double]? {
        guard let start = pendingStart, let length = Double(lengthText), let angle = Double(angleText) else { return nil }
        return InteriorWallPlanGeometry.exactEndpoint(start: start, lengthMM: length, angleDegrees: angle)
    }

    private func addWall(from start: [Double], to end: [Double]) {
        guard let thickness = Double(thicknessText), let height = Double(heightText) else {
            failure = copy("请输入有效墙厚和墙高。", "Enter a valid wall thickness and height.")
            return
        }
        let floor = currentStorey
        run {
            let state = try currentWallState()
            _ = try await project.applyWallCommand(
                .addWall(storeyID: floor?.id, a: start, b: end,
                         thicknessMM: thickness, heightMM: height, name: nil),
                expectedChangeCount: state.changeCount,
                expectedWallRevision: state.wallRevision
            )
            if drawing, storeyID == floor?.id {
                let origin = chainOrigin ?? start
                chainOrigin = origin
                chainCount += 1
                pendingStart = end
                if chainCount >= 3, hypot(end[0] - origin[0], end[1] - origin[1]) < 0.1 {
                    finishDrawing()
                }
            }
            reload()
        }
    }

    private func updateWall(_ wall: BuildingWallSnapshot.Wall, thickness: Double?, height: Double?, name: String?) {
        run {
            let state = try currentWallState()
            _ = try await project.applyWallCommand(
                .updateWall(wallID: wall.id, thicknessMM: thickness, heightMM: height, name: name),
                expectedChangeCount: state.changeCount,
                expectedWallRevision: state.wallRevision
            )
            reload()
        }
    }

    private func setFinish(_ wall: BuildingWallSnapshot.Wall, side: InteriorWallSide, id: String?) {
        activeSide = side
        run {
            let state = try currentWallState()
            _ = try await project.applyWallCommand(
                .setFinish(wallID: wall.id, side: side, finishID: id),
                expectedChangeCount: state.changeCount,
                expectedWallRevision: state.wallRevision
            )
            reload()
        }
    }

    private func finishDrawing() {
        drawing = false
        panning = false
        numericFocus = false
        resetChain()
    }

    private func resetChain() {
        chainOrigin = nil
        chainCount = 0
        pendingStart = nil
        drag = nil
    }

    private func currentWallState() throws -> (changeCount: Int, wallRevision: Int) {
        guard let snapshot else { throw BuildingEditorProjectError.closed }
        return (snapshot.changeCount, snapshot.wallRevision)
    }

    private func reload() {
        furnitureChoices = nil
        do {
            let value = try project.wallSnapshot()
            if let draft = drop, draft.snapshot != value, placingID == nil {
                cancelDrop()
                failure = copy("图纸已变更，请重新选择家具。", "The plan changed. Select the furniture again.")
            }
            building = try project.nativeDocument.building()
            floorTargets = building.map { CADBuildingPalette.floorSurfaces(in: $0) } ?? []
            measuredRooms = building.map {
                BuildingRoomOutline.measured(in: $0, rooms: project.cad.manifest.building?.rooms ?? [])
            } ?? []
            snapshot = value
            if let picked, !picked.isCurrent(in: project, on: storeyID) {
                self.picked = nil
            }
            if storeyID == nil || !value.storeys.contains(where: { $0.id == storeyID }) {
                storeyID = value.storeys.first?.id
                viewport = nil
            }
            if let selectedWallID, !value.walls.contains(where: { $0.id == selectedWallID }) {
                self.selectedWallID = nil
                activeSide = nil
            }
            if let floor = value.storeys.first(where: { $0.id == storeyID }),
               defaultedHeightStoreyID != floor.id {
                heightText = String(format: "%.0f", floor.heightMM)
                defaultedHeightStoreyID = floor.id
            }
            if viewport == nil, planSize.width > 0, planSize.height > 0 {
                viewport = .fit(size: planSize, walls: value.walls.filter { $0.storeyID == storeyID }, surfaces: surfaces)
            }
        } catch {
            failure = error.localizedDescription
        }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        guard operation == nil else { return }
        failure = nil
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                try await work()
                reload()
            } catch is CancellationError {
            } catch let problem as BuildingPlanEdit.Problem {
                failure = problem.message(chinese: locale.language.languageCode?.identifier == "zh")
                reload()
            } catch {
                failure = error.localizedDescription
                reload()
            }
        }
    }
}

/// Stable viewport: only the centre and scale are stored. Adding a wall never
/// changes them; Fit (or a floor change) recomputes them deliberately.
struct WallViewport: Equatable {
    var centre: [Double]
    var mmPerPoint: Double

    static func fit(size: CGSize, walls: [BuildingWallSnapshot.Wall], surfaces: [CADBuildingElement]) -> WallViewport {
        let points = walls.flatMap { [$0.a, $0.b] } + surfaces.flatMap { [$0.a, $0.b] }
        let xs = points.map { $0[0] }, ys = points.map { $0[1] }
        let minX = xs.min() ?? -5000, maxX = xs.max() ?? 5000
        let minY = ys.min() ?? -4000, maxY = ys.max() ?? 4000
        let width = max(size.width, 1), height = max(size.height, 1)
        let scale = max(4, max((maxX - minX + 3000) / max(1, width - 48),
                               (maxY - minY + 3000) / max(1, height - 48)))
        return WallViewport(centre: [(minX + maxX) / 2, (minY + maxY) / 2], mmPerPoint: scale)
    }

    func panned(by translation: CGSize) -> WallViewport {
        WallViewport(centre: [centre[0] - translation.width * mmPerPoint,
                              centre[1] + translation.height * mmPerPoint], mmPerPoint: mmPerPoint)
    }

    func zoomed(by factor: Double, size: CGSize = .zero, anchor: UnitPoint = .center) -> WallViewport {
        let next = max(1, min(2000, mmPerPoint / max(0.2, min(5, factor.isFinite ? factor : 1))))
        let delta = mmPerPoint - next
        return WallViewport(centre: [centre[0] + (anchor.x - 0.5) * size.width * delta,
                                     centre[1] - (anchor.y - 0.5) * size.height * delta], mmPerPoint: next)
    }
}

private extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        var value: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&value)
        if cleaned.count == 6 {
            self.init(.sRGB,
                      red: Double((value >> 16) & 0xff) / 255,
                      green: Double((value >> 8) & 0xff) / 255,
                      blue: Double(value & 0xff) / 255,
                      opacity: 1)
        } else {
            self = .gray
        }
    }
}

@MainActor
private struct QuickRoomForm: View {
    let chinese: Bool
    let apply: (BuildingRoomPreset, String, String) -> Void
    let rectangle: BuildingRoomRectangle?

    init(chinese: Bool, rectangle: BuildingRoomRectangle?, apply: @escaping (BuildingRoomPreset, String, String) -> Void) {
        self.chinese = chinese
        self.rectangle = rectangle
        self.apply = apply
        if let rectangle {
            _width = State(initialValue: String(Int(rectangle.width)))
            _depth = State(initialValue: String(Int(rectangle.depth)))
            _openings = State(initialValue: false)
        }
    }

    @Environment(\.dismiss) private var dismiss
    @State private var width = "4000"
    @State private var depth = "3000"
    @State private var height = "2700"
    @State private var thickness = "200"
    @State private var openings = true
    @State private var finish = "wood-oak"
    @State private var title = ""

    private func tr(_ cn: String, _ en: String) -> String { chinese ? cn : en }
    private func field(_ label: String, _ value: Binding<String>, _ key: String) -> some View {
        LabeledContent(label) {
            TextField("mm", text: value).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                .accessibilityLabel(label).accessibilityIdentifier("building.preset." + key)
        }
    }

    private var preset: BuildingRoomPreset? {
        let input = [width, depth, height, thickness].compactMap {
            Double($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        }
        guard input.count == 4, input.allSatisfy({ $0.isFinite && (1...100_000).contains($0) }),
              !openings || (input[0] >= 1800 && input[2] >= 2200) else { return nil }
        return .init(width: input[0], depth: input[1], height: input[2], thickness: input[3], openings: openings,
                     origin: rectangle?.minimum ?? [0, 0])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(tr("房间净尺寸（毫米）", "Inside dimensions (mm)")) {
                    HStack {
                        Button("4000 × 3000") { width = "4000"; depth = "3000" }
                        Button("4200 × 3600") { width = "4200"; depth = "3600" }
                            .accessibilityIdentifier("building.preset.4200")
                    }.buttonStyle(.bordered)
                    TextField(tr("房间名称", "Room name"), text: $title)
                    field(tr("净宽", "Width"), $width, "width")
                    field(tr("净深", "Depth"), $depth, "depth")
                    field(tr("墙高", "Wall height"), $height, "height")
                    field(tr("墙厚", "Wall thickness"), $thickness, "wall")
                }
                Section {
                    Toggle(tr("带门窗", "Include door and window"), isOn: $openings)
                        .accessibilityIdentifier("building.preset.openings")
                    Picker(tr("地面", "Floor finish"), selection: $finish) {
                        ForEach(BuildingFloorChoices.ids, id: \.self) { key in
                            Text(BuildingFloorChoices.title(key, zh: chinese)).tag(key)
                        }
                    }
                } footer: {
                    if preset == nil {
                        Text(tr("各尺寸须在 1 至 100000 毫米内。带门窗时净宽至少 1800，墙高至少 2200。",
                                "Enter 1–100,000 mm. Openings need 1,800 mm width and 2,200 mm wall height."))
                    } else if openings {
                        Text(tr("下侧设 900 毫米门，对侧居中设 1500 毫米窗。点门窗可调整位置。",
                                "A 900 mm door faces a centered 1,500 mm window. Tap either to adjust its position."))
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(tr("快速建房", "Quick room"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(tr("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("创建", "Create")) {
                        guard let preset else { return }
                        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
                        apply(preset, name.isEmpty ? tr("房间", "Room") : name, finish)
                        dismiss()
                    }.disabled(preset == nil || title.utf8.count > 1024)
                    .accessibilityIdentifier("building.preset.create")
                }
            }
        }
    }
}

// A position only exists after a deliberate tap or drag on the visible plan.
private struct PlanDrop {
    let id = UUID()
    let item: BuildingPlanItem
    let mount: UUID
    let snapshot: BuildingWallSnapshot
    let floor: BuildingWallSnapshot.Storey
    let room: UUID?
    var moving: BuildingFurnitureSelection? = nil
    var point: [Double]?
    var yaw: Double
    var height: Double

    var fits: Bool {
        moving != nil || (height.isFinite && height >= 0 && height + item.dimensions.z <= floor.heightMM + 0.1)
    }

    func render(at point: [Double], projection: WallPlanProjection) -> some View {
        let center = projection.screen(point)
        let w = item.dimensions.x / projection.mmPerPoint
        let d = item.dimensions.y / projection.mmPerPoint
        return ZStack {
            Rectangle().fill(Color.accentColor.opacity(0.23))
            Rectangle().strokeBorder(Color.accentColor, style: .init(lineWidth: 2, dash: [5, 3]))
            Image(systemName: "arrowtriangle.down.fill").font(.caption)
                .foregroundStyle(Color.accentColor).offset(y: d / 2)
            Image(systemName: "plus").imageScale(.small)
        }
        .frame(width: w, height: d).rotationEffect(.degrees(-yaw))
        .position(center).allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct PlanFurniturePicker: View {
    let workspace: BuildingFurnitureWorkspace
    let chinese: Bool
    let choose: (BuildingPlanItem) -> Void
    @State private var query = ""
    @State private var filter = ""
    @Environment(\.dismiss) private var dismiss

    private func label(_ category: String) -> String {
        switch category {
        case "bed": chinese ? "床" : "Beds"
        case "seating": chinese ? "座椅和沙发" : "Seating"
        case "table": chinese ? "桌几" : "Tables"
        case "storage": chinese ? "收纳" : "Storage"
        case "bathroom": chinese ? "卫浴" : "Bathroom"
        case "lighting": chinese ? "吊灯" : "Lighting"
        case "kitchen": chinese ? "厨具" : "Kitchen"
        default: chinese ? "全部" : "All"
        }
    }
    private var basics: [BuildingEssential] {
        BuildingEssential.allCases.filter { basic in
            (filter.isEmpty || basic.category == filter) && (query.isEmpty ||
                [basic.name(chinese: true), basic.name(chinese: false), label(basic.category)]
                    .contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
    private var fixtures: [BuildingLocalModel] {
        BuildingLocalModel.all.filter { item in
            (filter.isEmpty || item.category == filter) && (query.isEmpty ||
                [item.zh, item.en, label(item.category)].contains { $0.localizedCaseInsensitiveContains(query) })
        }
    }
    private var models: [BuildingOpenAsset] {
        BuildingOpenAsset.allCases.filter {
            $0.isModel && (filter.isEmpty || filter == $0.category) &&
            ($0.matches(query) || label($0.category).localizedCaseInsensitiveContains(query))
        }
    }
    var body: some View {
        NavigationStack {
            List {
                Picker(chinese ? "类别" : "Category", selection: $filter) {
                    ForEach(["", "bed", "seating", "table", "storage", "bathroom", "lighting", "kitchen"], id: \.self) { key in
                        Text(label(key)).tag(key)
                    }
                }
                if !basics.isEmpty || !fixtures.isEmpty {
                    Section(chinese ? "内置 · 离线可用" : "Built in · Offline") {
                        ForEach(basics) { item in
                            Button { choose(.basic(item)); dismiss() } label: {
                                HStack(spacing: 12) {
                                    BasicPreview(item: item).frame(width: 64, height: 56)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(item.name(chinese: chinese))
                                        let size = item.dimensions
                                        Text("\(Int(size.x)) × \(Int(size.y)) × \(Int(size.z)) mm")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }.accessibilityIdentifier("building.plan.basic." + item.id)
                        }
                        ForEach(fixtures) { item in
                            Button { choose(.fixture(item)); dismiss() } label: {
                                HStack(spacing: 12) {
                                    if let image = BuildingResourceCatalog.fixturePreview(item.id) {
                                        Image(uiImage: image).resizable().scaledToFit()
                                            .frame(width: 64, height: 56).accessibilityHidden(true)
                                    }
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(chinese ? item.zh : item.en)
                                        let size = item.dimensions
                                        Text("\(Int(size.x)) × \(Int(size.y)) × \(Int(size.z)) mm")
                                            .font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }.accessibilityIdentifier("building.plan.fixture." + item.id)
                        }
                    }
                }
                if !models.isEmpty {
                    Section {
                        ForEach(models) { model in
                            Button { choose(.catalog(model)); dismiss() } label: {
                                BuildingOpenAssetRow(item: model, installed: workspace.hasProjectCopy(model) ||
                                    workspace.rows.contains { $0.assetID == model.assetID && $0.version == model.version })
                            }.accessibilityIdentifier("building.plan.model." + model.id)
                        }
                    } header: { Text("Poly Haven · CC0") }
                      footer: {
                        Text(chinese ? "确认放置时按需下载模型几何。已保存到工程的模型可离线再用。"
                                     : "Geometry downloads on confirmation. Saved models can be reused offline.")
                    }
                }
                if models.isEmpty && basics.isEmpty && fixtures.isEmpty { Text(chinese ? "没有匹配的家具" : "No matching furniture") }
            }
            .navigationTitle(chinese ? "摆放家具" : "Place furniture")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: chinese ? "搜索家具" : "Search furniture")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(chinese ? "取消" : "Cancel") { dismiss() }
                }
            }
        }
    }
}

private struct BasicPreview: View {
    let item: BuildingEssential
    var body: some View {
        Canvas { context, size in
            let bounds = item.dimensions
            let w = bounds.x + 0.45 * bounds.y
            let h = bounds.z + 0.3 * bounds.y + 0.12 * bounds.x
            let scale = min((size.width - 4) / w, (size.height - 4) / h)
            func project(_ x: Int, _ y: Int, _ z: Int) -> CGPoint {
                CGPoint(x: size.width/2 + (Double(x) - 0.45*Double(z) + 0.45*bounds.y - w/2) * scale,
                        y: size.height/2 + (0.12*Double(x) + 0.3*Double(z) - Double(y) + bounds.z - h/2) * scale)
            }
            for b in item.boxes.sorted(by: { ($0.y,$0.z,$0.x) < ($1.y,$1.z,$1.x) }) {
                let r=b.x+b.w, t=b.y+b.h, f=b.z+b.d
                let a=project(b.x,t,b.z), c=project(r,t,b.z), e=project(b.x,t,f), g=project(r,t,f)
                func face(_ corners: [CGPoint], _ shade: Double) {
                    var path = Path()
                    path.addLines(corners)
                    path.closeSubpath()
                    context.fill(path, with: .color(Color(red: shade, green: shade*0.79, blue: shade*0.55)))
                    context.stroke(path, with: .color(.primary.opacity(0.36)), lineWidth: 0.55)
                }
                face([g,c,project(r,b.y,b.z),project(r,b.y,f)],0.59)
                face([e,g,project(r,b.y,f),project(b.x,b.y,f)],0.76)
                face([a,c,g,e],0.95)
            }
        }.accessibilityHidden(true)
    }
}
#endif
