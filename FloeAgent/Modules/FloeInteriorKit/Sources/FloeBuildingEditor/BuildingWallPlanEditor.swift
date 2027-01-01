// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingCAD
import FloeBuildingAssets
import FloeInteriorCore
import FloeBuildingRecords
import FloeBuildingResources
import FloeBuildingProject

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

    @State private var furnitureSelection: BuildingFurniturePrompt?
    @State private var removalPrompt: BuildingFurniturePrompt?
    @State private var furnitureChoices: [BuildingFurnitureSelection]?
    private struct NewRoomTarget: Identifiable {
        let id = UUID()
        let floor: UUID
        var rectangle: BuildingRoomRectangle? = nil
        let mount: UUID
        let snapshot: BuildingWallSnapshot
    }
    @State private var newRoom: NewRoomTarget?
    @State private var adjustingRoom: HeightTarget?
    @State private var joined = CADWallJoints([])
    @State private var teeFaces: TeeFaces = [:]
    private struct HeightTarget: Identifiable {
        let room: CADBuildingElement
        let level: CADBuildingStorey
        let token: BuildingWallSnapshot
        let extended: Bool
        let mount: UUID
        var id: UUID { room.id }
    }
    private var heightTargets: [CADBuildingElement] {
        building?.elements.filter { $0.storeyID == storeyID && $0.kind == .space } ?? []
    }

    private func inspectRoom(_ room: CADBuildingElement) {
        guard let snapshot, let floor = building?.storeys.first(where: { $0.id == room.storeyID }) else { return }
        adjustingRoom = HeightTarget(room: room, level: floor, token: snapshot,
            extended: BuildingRoomTopology.hasHeightOptions(building?.elements ?? []), mount: project.mountID)
    }
    @State private var floorImport: BuildingFloorImportTarget?
    @State private var loadedPlan: (mount: UUID, digest: String, image: CGImage)?
    @State private var showingLibrary = false
    @State private var cabinetTarget: BuildingCabinetTarget?
    @State private var cabinetBoards: [UUID: [BuildingRoomClearance.Part]] = [:]
    @State private var drop: PlanDrop?
    @State private var dropHeight = "0"
    @State private var ceilings: BuildingCeilingPlacement?
    @State private var placingID: UUID?
    @State private var pickingOpening: CADBuildingElement.Kind?
    @State private var planSelection: BuildingPlanSelection?
    @State private var building: CADBuildingDocument?
    @State private var floorTargets: [CADBuildingElement] = []
    @State private var measuredRooms: [BuildingRoomOutline] = []
    @State private var showInsideSizes = true
    @State private var snapshot: BuildingWallSnapshot?
    @Binding var storeyID: UUID?
    @Binding var viewport: WallViewport?
    @Binding var editingPlan: Bool
    @Binding var selectedFurniture: UUID?
    @State private var repeatPlacement = false
    @State private var picked: BuildingFurnitureSelection?
    @State private var confirmingRemoval = false
    @State private var showingWallProperties = false
    @State private var adjusting = false
    @State private var rectangleMode = false
    @State private var rectangleStart: [Double]?
    @State private var chainOrigin: [Double]?
    @State private var chainCount = 0
    @FocusState private var numericFocus: Bool
    @State private var selectedWallID: UUID?
    @State private var selectedRoomID: UUID?
    private var selectedRoom: CADBuildingElement? {
        heightTargets.first { $0.id == selectedRoomID }
    }
    @State private var textureTarget: BuildingWallTextureTarget?
    @State private var activeSide: InteriorWallSide?
    @State private var drawing = false
    @State private var panning = false
    @State private var wallsLocked = false
    @State private var showFurniture = true
    @State private var navigation = WallPlanNavigation<SpatialEventCollection.Event.ID>()
    @GestureState private var trackingContacts = false
    @GestureState private var trackingDrag = false
    // Keep only identity through lift-off. GestureState can reset before onEnded.
    @State private var dragOrigin: PlanDragOrigin?
    @GestureState private var trackingEndpoint = false
    @GestureState private var stroke: BuildingPlanStroke<DragGesture.Value>?
    private var canvasDrag: DragGesture.Value? { navigation.navigating ? nil : stroke?.value }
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

    private var underlay: BuildingPlanUnderlay? {
        guard let id = currentStorey?.id else { return nil }
        return project.state.planUnderlays?[id.uuidString]
    }

    private var planCorners: [[Double]] {
        guard let page = underlay, page.visible else { return [] }
        return page.corners
    }

    @ViewBuilder private var importPlanButton: some View {
        if let floor = currentStorey, let snapshot,
           project.decodePlan != nil || project.renderPlan != nil || underlay != nil {
            Button {
                floorImport = .init(mount: project.mountID, snapshot: snapshot, floor: floor,
                                    previous: underlay, locked: wallsLocked)
            } label: {
                Label(underlay == nil ? copy("导入户型图", "Import floor plan") : copy("管理户型图", "Manage floor plan"),
                      systemImage: "square.and.arrow.down")
            }
            .disabled(operation != nil || project.busy || drawing || rectangleMode || drop != nil || pickingOpening != nil)
            .accessibilityIdentifier("building.plan.import")
        }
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

    private var planContent: some View {
        VStack(spacing: 0) {
            if drop == nil {
                toolbar
                    .disabled(operation != nil || project.busy)
                Divider()
            }
            if snapshot != nil {
                GeometryReader { geometry in
                    let base = viewport ?? .fit(size: geometry.size, walls: floorWalls, surfaces: surfaces, extra: planCorners)
                    let visible = visibleViewport(base: base, size: geometry.size)
                    let current = WallPlanProjection(size: geometry.size, centre: visible.centre,
                                                     mmPerPoint: visible.mmPerPoint)
                    let motion = canvasDrag.flatMap { movePreview($0, base: base, size: geometry.size, preview: stroke?.preview) }
                    ZStack(alignment: .topLeading) {
                        planCanvas(projection: current, movingID: motion?.moving?.id)
                            .contentShape(Rectangle())
                            .gesture(canvasGesture(base: base, projection: current).exclusively(before:
                                SpatialTapGesture().onEnded { value in
                                guard !panning, !navigation.navigating, pinch == nil, .now >= ignoreTouchUntil else { return }
                                if drop != nil {
                                    if placingID == nil { drop?.point = current.plan(value.location) }
                                } else { tap(current.plan(value.location), projection: current) }
                            }))
                        if rectangleMode {
                            rectangleOverlay(current)
                        } else if canStartRoom && planCorners.isEmpty {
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
                                importPlanButton.frame(minHeight: 44)
                                Text(copy("输入净宽和净深，或点「画墙」自由绘制。",
                                          "Enter inside dimensions or choose Draw walls."))
                                    .font(.callout).multilineTextAlignment(.center)
                            }
                            .padding(16).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if let draft = drop {
                            if let point = canvasDrag.map({ current.plan($0.location) }) ?? draft.point {
                                draft.render(at: point, projection: current, invalid: dropConflict(draft, at: point, preview: stroke?.preview) != nil)
                            }
                        } else if let motion, let point = motion.point {
                            motion.render(at: point, projection: current, invalid: dropConflict(motion, at: point, preview: stroke?.preview) != nil)
                        } else if !panning { handleOverlay(projection: current) }
                    }
                    .coordinateSpace(name: "building.wall.viewport")
                    .clipped()
                    .onAppear {
                        planSize = geometry.size
                        if viewport == nil { viewport = .fit(size: geometry.size, walls: floorWalls, surfaces: surfaces, extra: planCorners) }
                    }
                    .onChange(of: geometry.size) { _, size in
                        planSize = size
                        if viewport == nil { viewport = .fit(size: size, walls: floorWalls, surfaces: surfaces, extra: planCorners) }
                    }
                    .simultaneousGesture(navigationGesture(visible: visible, size: geometry.size))
                    .onChange(of: trackingDrag) { _, active in
                        if !active { dragOrigin = nil }
                    }
                    .onChange(of: trackingEndpoint) { _, active in
                        if !active { drag = nil }
                    }
                    .onChange(of: planGestureActive) { _, active in
                        if !active { endNavigation() }
                    }
                    // Keep indirect magnification (e.g. a trackpad) when no touch pair owns the view.
                    .simultaneousGesture(MagnifyGesture()
                        .updating($pinch) { value, state, _ in state = value }
                        .onEnded { value in
                            guard !navigation.navigating, .now >= ignoreTouchUntil else { return }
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
        .task {
            reload()
            picked = placements.first { $0.id == selectedFurniture }
            if picked != nil { showFurniture = true }
            selectedFurniture = picked?.id
        }
        .onChange(of: picked?.id) { _, id in
            adjusting = false
            if removalPrompt?.selection.id != id { confirmingRemoval = false; removalPrompt = nil }
            selectedFurniture = id
        }
        .onChange(of: storeyID) { _, _ in
            floorImport = nil
            invalidateFurniturePrompts()
        }
        .onChange(of: confirmingRemoval) { _, open in if !open { removalPrompt = nil } }
        .onChange(of: drawing || rectangleMode || pickingOpening != nil || drop != nil || operation != nil || furnitureSelection != nil || confirmingRemoval, initial: true) { _, editing in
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
                            presenting: removalPrompt) { prompt in
            Button(copy("移除", "Remove"), role: .destructive) {
                let item = prompt.selection
                guard picked?.id == item.id, prompt.permits(removalPrompt, in: project, on: storeyID) else { return }
                removalPrompt = nil
                changeFurniture(item) { try project.removeFurniture(selection: item) }
            }
            Button(copy("取消", "Cancel"), role: .cancel) {}
        }
    }

    private var planSheets: some View {
        planContent
        .task(id: project.mountID.uuidString + (underlay?.digest ?? "")) {
            loadedPlan = nil
            guard let page = underlay else { return }
            let mount = project.mountID, root = project.workingCopy.assetResourcesDirectoryURL
            let image = try? await Task.detached { try page.load(at: root) }.value
            guard !Task.isCancelled, mount == project.mountID, page.digest == underlay?.digest else { return }
            if let image { loadedPlan = (mount, page.digest, image) }
            else { failure = copy("无法读取底图，请在图层和显示中重新导入。", "Unable to load the underlay. Import it again in Plan options.") }
        }
        .sheet(item: $floorImport, onDismiss: {
            let prior = snapshot?.wallRevision
            reload()
            if prior != snapshot?.wallRevision { fitToWindow() }
        }) { target in
            BuildingFloorImportSheet(project: project, target: target, selectedFloor: storeyID)
        }
        .onChange(of: underlay) { before, after in
            if before?.visible != after?.visible || before?.corners != after?.corners { fitToWindow() }
        }
        .sheet(isPresented: $showingLibrary) {
            if let workspace = project.furniture {
                PlanFurniturePicker(workspace: workspace, chinese: chinese, choose: beginDrop)
            }
        }
        .sheet(item: $cabinetTarget, onDismiss: reload) { target in
            BuildingCabinetPlacementSheet(project: project, target: target, chinese: chinese)
        }
        .sheet(item: $adjustingRoom) { item in
            let zh = locale.language.languageCode?.identifier == "zh"
            RoomHeightSheet(room: item.room, floor: item.level, extended: item.extended, chinese: zh) { height, drop, confirmed in
                try await project.adjustRoomHeight(item.id, height: height, drop: drop, mount: item.mount,
                    snapshot: item.token, confirmUpgrade: confirmed, chinese: zh)
                reload()
            }
        }
        .sheet(item: $newRoom) { target in
            let zh = locale.language.languageCode?.identifier == "zh"
            QuickRoomForm(chinese: zh, rectangle: target.rectangle,
                          limit: target.snapshot.storeys.first(where: { $0.id == target.floor })?.heightMM ?? 0) { preset, title, finish in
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
        .sheet(item: $furnitureSelection) { prompt in
            let selection = prompt.selection
            BuildingFurnitureInspector(project: project, selection: selection, completed: reload,
                canCommit: { prompt.permits(furnitureSelection, in: project, on: storeyID) }, duplicate: {
                    guard prompt.permits(furnitureSelection, in: project, on: storeyID) else { return }
                    beginDrop(.duplicate(selection.item.placementInput, selection.item.actualDimensionsMM))
                })
        }
        .sheet(item: $planSelection) { selection in
            BuildingPlanInspector(project: project, selection: selection, completed: reload)
        }
    }

    var body: some View {
        planSheets
        .onChange(of: project.mountID) { _, _ in
            floorImport = nil
            endNavigation()
            dragOrigin = nil
            wallsLocked = false
            showFurniture = true
            invalidateFurniturePrompts()
            cancelDrop()
            finishDrawing()
            selectedRoomID = nil
            picked = nil
            rectangleMode = false
            rectangleStart = nil
            newRoom = nil
            pickingOpening = nil
            selectedWallID = nil
            showingLibrary = false
            cabinetTarget = nil
            showingWallProperties = false
            viewport = nil
            reload()
        }
        // Saving can publish a new generation without touching either edit counter.
        // Refresh the idle page, never a captured sheet, gesture or in-flight request.
        .onChange(of: pendingPublication) { _, generation in
            if let generation, generation == pendingPublication { reload() }
        }
        .onChange(of: project.state.wallRevision) { _, value in
            if operation == nil, snapshot?.wallRevision != value {
                reload()
                if floorImport != nil { fitToWindow() }
            }
        }
        .onChange(of: project.nativeDocument.buildingChangeCount) { _, _ in
            if operation == nil { reload() }
        }
        .onDisappear {
            endNavigation()
            dragOrigin = nil
            confirmingRemoval = false; removalPrompt = nil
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
            + (wallsLocked ? copy("，墙体已锁定", ", walls locked") : "")
            + (showFurniture ? "" : copy("，家具已隐藏", ", furniture hidden"))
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
        guard let workspace = project.furniture, !workspace.busy, !project.busy,
              let floor = currentStorey, let snapshot, operation == nil,
              !project.closed, !drawing, (try? project.wallSnapshot()) == snapshot else {
            failure = copy("图纸已变更，请重新选择家具。", "The plan changed. Select the furniture again.")
            return
        }
        var room: UUID?
        var yaw = 0.0, height = 0.0
        switch item {
        case .collection(let model):
            height = min(model.elevation, max(0, floor.heightMM - model.dimensions.z))
        case .openModel(let edition):
            let model = edition.asset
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
        showFurniture = true
        selectedRoomID = nil
        repeatPlacement = false
        picked = nil
        panning = false
        failure = nil
        selectedWallID = nil
        activeSide = nil
        furnitureChoices = nil
        drop = PlanDrop(item: item, mount: project.mountID, snapshot: snapshot, floor: floor,
                        room: room, yaw: yaw, height: height)
        if case .collection(let model) = item { drop?.followsCeiling = model.mountsOnCeiling }
        dropHeight = String(format: "%.3f", height)
    }

    private func cancelDrop() {
        if let item = drop?.moving, item.isCurrent(in: project, on: storeyID) { picked = item }
        numericFocus = false
        if let id = placingID { project.furniture?.cancelPlan(id) }
        placingID = nil
        repeatPlacement = false
        drop = nil
        failure = nil
    }

    private func dropConflict(_ pending: PlanDrop, at point: [Double],
                              preview: BuildingPlanDragPolicy? = nil) -> String? {
        let draft = pending.resolved(at: point, in: ceilings)
        do {
            let policy: BuildingRoomPolicy
            if let preview {
                // movePreview creates a transient PlanDrop for each redraw. A real
                // pending drop keeps its own identity, including a second drag.
                let target: BuildingPlanDragPolicy.Target
                if drop == nil, let item = draft.moving { target = .move(item.id) }
                else { target = .drop(draft.id) }
                policy = try preview.value(for: target, in: project, on: storeyID, snapshot: draft.snapshot)
            } else {
                policy = try project.roomPolicy(floor: draft.floor.id, snapshot: draft.snapshot, building: building)
            }
            if let item = draft.moving {
                guard let move = item.planMove(center: point, yaw: draft.yaw) else {
                    throw BuildingRoomClearance.Conflict.geometry
                }
                _ = try policy.resolve(move, for: item)
            } else if case .duplicate(let input, _) = draft.item {
                guard let source = placements.first(where: { $0.item.placementInput == input }),
                      let move = source.planMove(center: point, yaw: draft.yaw) else {
                    throw BuildingRoomClearance.Conflict.geometry
                }
                let exact = try move.resolve(source)
                let original = try source.item.repositioned(x: exact.planXMM, y: exact.planYMM, yaw: exact.yawDegrees)
                guard let corners = original.placedBodyCorners, let base = corners.map({ $0[1] }).min() else {
                    throw BuildingRoomClearance.Conflict.geometry
                }
                let shift = draft.floor.elevationMM + draft.height - base
                let parts = try BuildingRoomClearance.parts(corners.map { [$0[0], $0[1] + shift, $0[2]] })
                try policy.validateCopy(parts, center: .init(point[0], point[1]), target: original,
                                        lift: shift, from: source.item)
            } else {
                try policy.preview(draft.item, center: point, yaw: draft.yaw,
                                   bottom: draft.floor.elevationMM + draft.height)
            }
            return nil
        } catch is BuildingRoomTopology.Issue { return copy("家具超过房间净高。","This item is taller than the clear height.") }
        catch let conflict as BuildingRoomClearance.Conflict { return conflict.message(chinese) }
        catch { return copy("无法核对家具位置。", "Unable to verify this position.") }
    }

    static func placementFailure(_ item: BuildingPlanItem, id: UUID,
                                 download: (id: UUID, code: URLError.Code)?, chinese: Bool) -> String {
        switch item {
        case .basic, .fixture:
            return chinese ? "内置家具未能放置，请检查位置和可用空间后重试。"
                           : "Couldn’t place this built-in item. Check its position and available storage, then retry."
        case .duplicate:
            return chinese ? "未能复制家具，请检查位置和可用空间后重试。"
                           : "Couldn’t copy this item. Check its position and available storage, then retry."
        case .openModel(let edition) where edition.legacy:
            return chinese ? "未能放置旧版模型，请检查本地文件和摆放位置。"
                           : "Couldn’t place the legacy model. Check the local files and placement."
        case .openModel, .collection:
            if let download, download.id == id {
                switch download.code {
                case .notConnectedToInternet, .networkConnectionLost, .cannotFindHost, .cannotConnectToHost,
                     .timedOut, .dnsLookupFailed, .dataNotAllowed, .internationalRoamingOff:
                    return chinese ? "模型下载失败，请检查网络后重试。"
                                   : "Couldn’t download the model. Check your connection and retry."
                case .badServerResponse, .cannotParseResponse, .dataLengthExceedsMaximum, .secureConnectionFailed:
                    return chinese ? "模型下载失败，请稍后重试。" : "Couldn’t download the model. Try again later."
                default: break
                }
            }
            return chinese ? "未能放置模型，请检查位置和可用空间后重试。"
                           : "Couldn’t place the model. Check its position and available storage, then retry."
        }
    }

    private func confirmDrop(_ pending: PlanDrop) {
        let draft = pending.resolved(at: pending.point, in: ceilings)
        guard let workspace = project.furniture, !workspace.busy, !project.busy,
              placingID == nil, drop?.id == draft.id, draft.snapshot.generationID == project.published?.generationID,
              let point = draft.point, draft.fits else { return }
        failure = nil
        numericFocus = false
        if let issue = dropConflict(draft, at: point) { failure = issue; return }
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
                                    floor: draft.floor, room: draft.room, yaw: draft.yaw, height: pending.height,
                                    followsCeiling: pending.followsCeiling)
                }
                if !repeatPlacement { picked = placements.first { $0.id == id } }
            } else if let collision = workspace.roomConflict {
                reload()
                failure = collision.message(chinese)
            } else if workspace.projectCopyUnavailable {
                failure = copy("无法核对工程内的家具，请恢复完整工程后重试。",
                               "Restore the complete project and try again. Its furniture could not be verified.")
            } else {
                failure = Self.placementFailure(draft.item, id: id, download: workspace.planDownloadFailure,
                                                chinese: chinese)
            }
        }
    }

    private func dropBar(_ pending: PlanDrop) -> some View {
        let draft = pending.resolved(at: pending.point, in: ceilings)
        let issue = draft.point.flatMap { dropConflict(draft, at: $0, preview: stroke?.preview) }
        return VStack(alignment: .leading, spacing: 6) {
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
                } else if let issue {
                    Text(issue).foregroundStyle(.orange)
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
                        TextField("mm", text: Binding(get: {
                            draft.followsCeiling ? String(format: "%.3f", draft.height) : dropHeight
                        }, set: { value in
                            guard drop?.id == draft.id, placingID == nil else { return }
                            dropHeight = value
                            drop?.editLift(value)
                        }))
                        .focused($numericFocus).keyboardType(.decimalPad).textFieldStyle(.roundedBorder).frame(maxWidth: 74)
                        .accessibilityIdentifier("building.plan.lift")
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
                Button(draft.moving == nil ? copy("放置", "Place") : copy("应用", "Apply")) { confirmDrop(pending) }
                    .buttonStyle(.borderedProminent)
                    .disabled(issue != nil || draft.point == nil || placingID != nil || !draft.fits || project.busy || project.furniture?.busy != false)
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
                if let kind = pickingOpening {
                    Text(kind == .door ? copy("点墙加门", "Tap a wall for the door") : copy("点墙加窗", "Tap a wall for the window"))
                        .accessibilityIdentifier("building.opening.pickWall")
                    Spacer()
                    Button(copy("取消", "Cancel")) { pickingOpening = nil }
                        .frame(minHeight: 44).accessibilityIdentifier("building.opening.cancel")
                } else {
                    ViewThatFits(in: .horizontal) {
                        toolRow(condensed: false).fixedSize(horizontal: true, vertical: false)
                        toolRow(condensed: false).labelStyle(.iconOnly).fixedSize(horizontal: true, vertical: false)
                        toolRow(condensed: true).labelStyle(.iconOnly)
                    }
                }
            }
        }
        .font(.subheadline.weight(.medium))
        .padding(.horizontal, 6)
        .frame(minHeight: 48)
    }

    // Keep the primary actions and both history buttons on one line. On
    // narrow screens pan and fit remain in the existing view options.
    private func toolRow(condensed: Bool) -> some View {
        HStack(spacing: condensed ? 0 : 6) {
            mainTools
            if !condensed { panButton }
            if !condensed && sizeClass != .compact { fitButton }
            Menu {
                if condensed { panButton }
                if condensed || sizeClass == .compact { fitButton }
                viewOptions
            } label: {
                Image(systemName: panning && condensed ? "hand.draw.fill" : "slider.horizontal.3")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(copy("图层和显示", "Plan options"))
            .accessibilityIdentifier("building.plan.options")
            if !condensed { Divider().frame(height: 24).padding(.horizontal, 3) }
            historyTools
        }
        .buttonStyle(.borderless)
    }

    private var panButton: some View {
        Toggle(isOn: $panning) {
            Label(copy("平移视图", "Pan view"), systemImage: "hand.draw")
                .labelStyle(.iconOnly).frame(minWidth: 32, minHeight: 32)
        }
        .toggleStyle(.button)
        .accessibilityIdentifier("building.walls.pan")
    }

    @ViewBuilder private var mainTools: some View {
        if drawing {
            Button { finishDrawing() } label: {
                Label(copy("完成画墙", "Finish walls"), systemImage: "checkmark")
                    .frame(minWidth: 32, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("building.walls.finish")
            .accessibilityHint(copy("结束本次连续画墙，已经放置的墙保留。", "Finish drawing and keep placed walls."))
        } else {
            if wallsLocked {
                Button { wallsLocked = false } label: {
                    Label(copy("解锁墙体", "Unlock walls"), systemImage: "lock.fill")
                        .frame(minWidth: 44, minHeight: 44)
                }.accessibilityIdentifier("building.plan.unlockWalls")
            } else {
                Button {
                    selectedRoomID = nil
                    picked = nil
                    drawing = true
                    panning = false
                    pendingStart = nil
                    selectedWallID = nil
                    activeSide = nil
                } label: {
                    Label(copy("画墙", "Draw walls"), systemImage: "pencil.and.outline")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("building.walls.draw")
                Menu {
                    Button { addOpening(.door) } label: {
                        Label(copy("加门", "Add door"), systemImage: "door.left.hand.open")
                    }.accessibilityIdentifier("building.opening.door")
                    Button { addOpening(.window) } label: {
                        Label(copy("加窗", "Add window"), systemImage: "window.vertical.closed")
                    }.accessibilityIdentifier("building.opening.window")
                } label: {
                    Label(copy("门窗", "Openings"), systemImage: "door.left.hand.open")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .disabled(floorWalls.isEmpty)
                .accessibilityIdentifier("building.opening.menu")
            }

            if !showFurniture {
                Button { showFurniture = true } label: {
                    Label(copy("显示家具", "Show furniture"), systemImage: "eye.slash")
                        .frame(minWidth: 44, minHeight: 44)
                }
                .accessibilityIdentifier("building.plan.restoreFurniture")
            } else if let workspace = project.furniture {
                Button { showingLibrary = true } label: {
                    Label(copy("摆家具", "Furniture"), systemImage: "sofa").frame(minWidth: 44, minHeight: 44)
                }
                .disabled(workspace.busy || operation != nil || project.busy || snapshot == nil)
                .accessibilityIdentifier("building.plan.furniture")
            }

            Button {
                guard let snapshot, let level = building?.storeys.first(where: { $0.id == storeyID }) else { return }
                cabinetTarget = .init(mount: project.mountID, snapshot: snapshot, level: level,
                                      rooms: heightTargets, selected: selectedRoomID)
            } label: {
                Label(copy("定位定制柜", "Position custom cabinet"), systemImage: "scope")
                    .frame(minWidth: 44, minHeight: 44)
            }
            .help(copy("调整定制柜方案在房间中的位置", "Position the custom cabinet design in a room"))
            .accessibilityIdentifier("building.cabinet.position")
            .disabled(heightTargets.isEmpty || operation != nil || project.busy || drop != nil || project.furniture?.busy == true)
        }
    }

    private func addOpening(_ kind: CADBuildingElement.Kind) {
        guard !wallsLocked, !drawing, drop == nil, !project.busy, operation == nil else { return }
        panning = false
        if let wall = selectedWall, wall.storeyID == storeyID {
            inspect(wall.id, adding: kind)
        } else {
            selectedRoomID = nil
            picked = nil
            pickingOpening = kind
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
                    selectedRoomID = nil
                    picked = nil
                    storeyID = value
                    wallsLocked = false
                    showFurniture = true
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
            importPlanButton

            if !drawing, !floorWalls.isEmpty {
                Toggle(isOn: Binding(get: { wallsLocked }, set: { locked in
                    wallsLocked = locked
                    if locked {
                        selectedWallID = nil
                        activeSide = nil
                        drag = nil
                        showingWallProperties = false
                    }
                })) {
                    Label(copy("锁定墙体", "Lock walls"), systemImage: "lock")
                }
                .accessibilityIdentifier("building.plan.lockWalls")
            }
            if !placements.isEmpty || storeyID.flatMap({ cabinetBoards[$0] })?.isEmpty == false {
                Toggle(isOn: Binding(get: { showFurniture }, set: { visible in
                    showFurniture = visible
                    if !visible {
                        picked = nil
                        furnitureChoices = nil
                        selectedFurniture = nil
                    }
                })) {
                    Label(copy("显示家具", "Show furniture"), systemImage: "sofa")
                }
                .accessibilityIdentifier("building.plan.showFurniture")
            }
            if !drawing, showFurniture, !placements.isEmpty {
                Menu {
                    furnitureButtons(placements)
                } label: {
                    Image(systemName: "chair.lounge")
                }
                .accessibilityLabel(copy("已放家具", "Placed furniture"))
                .accessibilityIdentifier("building.move.choose")
                .disabled(operation != nil || project.busy)
            }
            if !drawing, !heightTargets.isEmpty {
                Menu {
                    ForEach(heightTargets) { room in
                        Button(room.name + " · " + BuildingRoomOutline.mm(room.areaM2) + " m²") { inspectRoom(room) }
                    }
                } label: {
                    Label(copy("房间高度","Room height"), systemImage: "arrow.up.and.down.square")
                }.accessibilityIdentifier("building.rooms.height")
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
                    let floor = storeyID
                    try await project.checkedPlanHistory(undo: true, expectedChangeCount: state.changeCount,
                        expectedWallRevision: state.wallRevision, active: { storeyID == floor })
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
                    let floor = storeyID
                    try await project.checkedPlanHistory(undo: false, expectedChangeCount: state.changeCount,
                        expectedWallRevision: state.wallRevision, active: { storeyID == floor })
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

    private func planCanvas(projection: WallPlanProjection, movingID: UUID?) -> some View {
        Canvas { context, size in
            if let page = underlay, page.visible, let loadedPlan, loadedPlan.mount == project.mountID,
               loadedPlan.digest == page.digest {
                let rect = CGRect(origin: projection.screen(page.corners[0]),
                                  size: CGSize(width: page.width / projection.mmPerPoint, height: page.height / projection.mmPerPoint))
                var backdrop = context
                backdrop.opacity = page.opacity
                backdrop.draw(Image(decorative: loadedPlan.image, scale: 1), in: rect)
            }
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
            if let room = selectedRoom {
                let a = projection.screen(room.a), b = projection.screen(room.b)
                let area = Path(CGRect(x: min(a.x, b.x), y: min(a.y, b.y),
                                      width: abs(a.x - b.x), height: abs(a.y - b.y)))
                context.fill(area, with: .color(Color.accentColor.opacity(0.10)))
                context.stroke(area, with: .color(Color.accentColor), style: .init(lineWidth: 3, dash: [7, 3]))
            }
            let furnitureBounds = showFurniture
                ? drawFurniture(projection, movingID: movingID, context: &context) : []
            if displayingSizes {
                drawRoomSizes(projection, avoiding: furnitureBounds, context: &context)
            }
            let openingMarks = marks
            let cuts = Dictionary(grouping: openingMarks.map(\.item), by: \.hostID)
            for wall in floorWalls {
                let run = joined.runs[wall.id]
                let a = projection.screen(run?.a ?? wall.a), b = projection.screen(run?.b ?? wall.b)
                var path = Path()
                path.move(to: a)
                path.addLine(to: b)
                let lineWidth = max(1, wall.thicknessMM / projection.mmPerPoint)
                let opacity = drag?.wallID == wall.id ? 0.28 : (wall.id == selectedWallID ? 1.0 : 0.82)
                context.stroke(path, with: .color(.primary.opacity(opacity)),
                               style: StrokeStyle(lineWidth: lineWidth, lineCap: .butt))
                let spans = Self.finishSpans(wall, run: run, openings: cuts[wall.id] ?? [],
                                             highlighted: wall.id == selectedWallID && activeSide != nil)
                let faces = Self.stripeFaces(wall, spans: spans, clipped: teeFaces[wall.id],
                                             active: wall.id == selectedWallID ? activeSide : nil)
                drawFinish(wall, spans: faces.left, side: .left, projection: projection, context: &context)
                drawFinish(wall, spans: faces.right, side: .right, projection: projection, context: &context)
                if wall.id == selectedWallID {
                    drawActiveSide(wall, spans: faces.highlight, projection: projection, context: &context)
                    drawDimension(wall, projection: projection, context: &context)
                }
            }
            for mark in openingMarks { drawOpening(mark, projection, context: &context) }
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
                if chainCount >= 2, let origin = chainOrigin {
                    let target = projection.screen(origin)
                    let closing = liveEnd == origin
                    let ring = Path(ellipseIn: CGRect(x: target.x - 10, y: target.y - 10, width: 20, height: 20))
                    context.fill(ring, with: .color(closing ? .accentColor : Color(uiColor: .systemBackground)))
                    context.stroke(ring, with: .color(.accentColor), lineWidth: 2)
                    let symbol = Text(Image(systemName: closing ? "checkmark" : "arrow.turn.up.left"))
                        .font(.caption2.bold()).foregroundStyle(closing ? Color.white : Color.accentColor)
                    context.draw(symbol, at: target)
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
            if floorWalls.isEmpty && surfaces.isEmpty && placements.isEmpty && !drawing && !canStartRoom && planCorners.isEmpty {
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

    private func invalidateFurniturePrompts() {
        confirmingRemoval = false
        removalPrompt = nil
        furnitureSelection = nil
    }

    private func inspectFurniture(_ placement: BuildingFurnitureSelection) {
        guard operation == nil, !drawing, placement.isCurrent(in: project, on: storeyID) else {
            failure = copy("请在当前楼层重新选择家具。", "Select the furniture again on the current floor.")
            return
        }
        furnitureSelection = .init(selection: placement)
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
        } catch let conflict as BuildingRoomClearance.Conflict {
            failure = conflict.message(chinese)
        } catch let problem as BuildingFurnitureMove.Problem {
            failure = problem.message(chinese)
        } catch {
            failure = copy("无法完成操作，请检查家具位置和约束。", "Check the position and constraints of this item.")
        }
    }

    // Use the project pin and the actual instance, never just a library key.
    private static func pinnedInput(_ item: FloeBuildingCADFurnitureBinding,
                                    pins: [FurnitureAssetPin]) -> FurniturePlacementInput? {
        let input = item.placementInput
        guard item.schemaVersion == 1, item.nativeImportVerified,
              item.instanceID == input.instanceID, item.assetID == input.assetID,
              item.assetVersion == input.assetVersion, item.sourceSHA256 == input.sourceSHA256,
              item.dependencySHA256 == input.dependencySHA256 else { return nil }
        var found = false
        for pin in pins where pin.assetID == item.assetID && pin.version == item.assetVersion {
            guard !found, pin.sourceSHA256 == item.sourceSHA256,
                  pin.dependencySHA256 == item.dependencySHA256 else { return nil }
            found = true
        }
        return found ? input : nil
    }

    static func builtInItem(_ input: FurniturePlacementInput) -> BuildingPlanItem? {
        guard input.orientation == .cadYUp, input.dependencySHA256.isEmpty,
              let model = BuildingFurnitureContact.library[input.assetID],
              model.version == input.assetVersion, model.digest == input.sourceSHA256 else { return nil }
        return BuildingBuiltInChoice.all.first { $0.id == input.assetID }?.item
    }

    static func showsBasicBed(_ item: FloeBuildingCADFurnitureBinding, pins: [FurnitureAssetPin]) -> Bool {
        guard item.assetID == BuildingEssential.bed.assetID, let input = pinnedInput(item, pins: pins) else { return false }
        return builtInItem(input) != nil
    }

    static func pickedSummary(_ item: FloeBuildingCADFurnitureBinding, number: Int,
                              pins: [FurnitureAssetPin], chinese: Bool) -> (text: String, spoken: String) {
        let name = pinnedInput(item, pins: pins).flatMap { builtInItem($0) }?.name(chinese)
            ?? (chinese ? "家具" : "Furniture")
        let height = item.actualDimensionsMM.heightMM
        let title = "#\(number) · \(name)"
        let spoken = chinese ? "已选中\(number)号，\(name)" : "Selected item \(number), \(name)"
        guard height.isFinite, height > 0 else { return (title, spoken) }
        let mm = BuildingRoomOutline.mm(height)
        return chinese ? ("\(title) · 高 \(mm) mm", "\(spoken)，高\(mm)毫米")
                       : ("\(title) · Height \(mm) mm", "\(spoken), height \(mm) millimeters")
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
            GeometryReader { geometry in
                let compact = geometry.size.width < 670
                ScrollView(.horizontal) {
                    HStack(spacing: compact ? 1 : 8) {
                        Button {
                            guard selection.isCurrent(in: project, on: storeyID) else { return }
                            beginDrop(item)
                            drop?.moving = selection
                        } label: { Label(copy("移动", "Move"), systemImage: "arrow.up.and.down.and.arrow.left.and.right") }
                        .accessibilityIdentifier("building.pick.move")
                        Button { adjusting = true } label: {
                            Label(copy("微调", "Nudge"), systemImage: "move.3d")
                        }.accessibilityIdentifier("building.pick.adjust")
                        Button {
                            changeFurniture(selection) {
                                try project.applyFurnitureMove(selection.adjusted(x: 0, y: 0, turn: 90), selection: selection)
                            }
                        } label: { Label("90°", systemImage: "rotate.left") }
                        .accessibilityIdentifier("building.pick.rotate")
                        Button { beginDrop(item) } label: {
                            Label(copy("复制", "Copy"), systemImage: "plus.square.on.square")
                        }.accessibilityIdentifier("building.pick.copy")
                        Button { inspectFurniture(selection) } label: {
                            Label(copy("精确定位", "Position"), systemImage: "ruler")
                        }.accessibilityIdentifier("building.pick.details")
                        Button(role: .destructive) { removalPrompt = .init(selection: selection); confirmingRemoval = true } label: {
                            Label(copy("移除", "Remove"), systemImage: "trash")
                        }.accessibilityIdentifier("building.pick.remove")
                    }
                    .labelStyle(BuildingActionLabel(compact: compact))
                    .buttonStyle(.borderless)
                    .frame(minHeight: 50)
                }
            }.frame(height: 52)
        }
        .padding(.horizontal, 8)
    }

    private func placementName(_ placement: BuildingFurnitureSelection) -> String {
        let item = placement.item, pose = item.placementInput.pose
        let name = Self.placementLabel(item, pins: project.state.assetPins,
                                       rows: project.furniture?.rows ?? [], chinese: chinese)
        return "#\(placement.number)  \(name) · " + String(format: "X %.1f  Y %.1f", pose.planXMM, pose.planYMM)
    }

    static func placementLabel(_ item: FloeBuildingCADFurnitureBinding, pins: [FurnitureAssetPin],
                               rows: [FurnitureAssetSummary], chinese: Bool) -> String {
        func fallback() -> String {
            let name = chinese ? "家具" : "Furniture"
            let size = item.actualDimensionsMM
            let values = [size.widthMM, size.depthMM, size.heightMM]
            guard values.allSatisfy({ $0.isFinite && $0 > 0 }) else { return name }
            return name + " · " + values.map { BuildingRoomOutline.mm($0) }.joined(separator: "×") + " mm"
        }
        guard let input = pinnedInput(item, pins: pins) else { return fallback() }
        if let local = builtInItem(input) { return local.name(chinese) }
        // Never borrow a row name for an unrecognised revision of a built-in model.
        guard !BuildingBuiltInChoice.all.contains(where: { $0.id == item.assetID }) else { return fallback() }
        if item.assetID == "floe.starter.absfrm.armchair" {
            guard isStarterArmchair(item) else { return fallback() }
            return chinese ? "扶手椅" : "Armchair"
        }
        // Summaries contain no hashes for dependent files.
        let matches = rows.filter { $0.assetID == item.assetID && $0.version == item.assetVersion }
        guard matches.count == 1, let row = matches.first, row.mainFileSHA256 == item.sourceSHA256,
              row.sourceBounds == input.sourceBounds, row.dependencyCount == 0,
              input.dependencySHA256.isEmpty else { return fallback() }
        return row.name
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

    private static func isStarterArmchair(_ item: FloeBuildingCADFurnitureBinding) -> Bool {
        let input = item.placementInput
        guard item.schemaVersion == 1, item.nativeImportVerified, item.instanceID == input.instanceID,
              item.assetID == "floe.starter.absfrm.armchair", input.assetID == item.assetID,
              item.assetVersion == "1.9.3", input.assetVersion == item.assetVersion,
              item.sourceSHA256 == "4da2ca4ee1b573dfd5feaee4b689794a362f8da6df2f89adb79886c4ab8cd0ce",
              input.sourceSHA256 == item.sourceSHA256, input.orientation == .cadYUp,
              input.pose.yawDegrees.isFinite else { return false }
        return true
    }

    /// Recognition cue from the bundled OBJ's high seat and armrest bands.
    /// This stays inside the footprint and never participates in selection.
    static func armchairMark(_ item: FloeBuildingCADFurnitureBinding, at center: CGPoint,
                             width: CGFloat, depth: CGFloat) -> Path? {
        guard width.isFinite, depth.isFinite, min(width, depth) >= 14 else { return nil }
        guard isStarterArmchair(item) else { return nil }
        let input = item.placementInput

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

    private func drawFurniture(_ projection: WallPlanProjection, movingID: UUID?, context: inout GraphicsContext) -> [CGRect] {
        let reserve = displayingSizes
        var occupied: [CGRect] = []
        if let floor = storeyID, let parts = cabinetBoards[floor] {
            var outline = Path()
            for board in parts {
                outline.addLines(board.points.map { projection.screen([$0.x, $0.y]) })
                outline.closeSubpath()
            }
            context.fill(outline, with: .color(.brown.opacity(0.22)))
            context.stroke(outline, with: .color(.brown), lineWidth: 1)
            if reserve { occupied.append(outline.boundingRect) }
        }
        var marks = Path()
        var captions = Path()
        func caption(_ text: String, at point: CGPoint) {
            let label = context.resolve(Text(text).font(.caption2).foregroundStyle(.secondary))
            let size = label.measure(in: CGSize(width: CGFloat.infinity, height: CGFloat.infinity))
            captions.addRect(CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                    width: size.width, height: size.height).insetBy(dx: -2, dy: -2))
            context.draw(label, at: point)
        }
        let bedPins = project.state.assetPins.filter {
            $0.assetID == BuildingEssential.bed.assetID && $0.version == BuildingEssential.bed.version
        }
        for placed in placements where placed.id != movingID && (placed.id != drop?.moving?.id || drop?.point == nil) {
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
            if min(w, d) > 18, Self.showsBasicBed(item, pins: bedPins) {
                // The headboard is the min-Z edge of the basic bed. Rotate
                // the mark with the footprint, never the dimension text.
                let head = -d / 2
                var mark = Path()
                mark.addRect(.init(x: -w / 2, y: head, width: w, height: max(1, d * 0.038)))
                for x in [-w * 0.45, w * 0.05] {
                    mark.addRoundedRect(in: .init(x: x, y: head + d * 0.07, width: w * 0.40, height: d * 0.16),
                                        cornerSize: .init(width: 2, height: 2))
                }
                mark.move(to: .init(x: -w / 2, y: head + d * 0.29))
                mark.addLine(to: .init(x: w / 2, y: head + d * 0.29))
                local.stroke(mark, with: .color(.teal), lineWidth: 1.4)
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
            if drag == nil, !navigation.navigating, pinch == nil, operation == nil,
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
            .gesture(DragGesture(minimumDistance: 4, coordinateSpace: .named("building.wall.viewport"))
                .updating($trackingEndpoint) { _, active, _ in active = true }
                .onChanged { value in
                    guard !panning, !wallsLocked, !navigation.navigating, pinch == nil, .now >= ignoreTouchUntil else { return }
                    let point = draggedEndpoint(origin, translation: value.translation, excluding: wall.id, projection: projection)
                    drag = WallHandleDrag(wallID: wall.id, end: end, point: point)
                }.onEnded { value in
                    guard !panning, !wallsLocked, !navigation.navigating, pinch == nil, .now >= ignoreTouchUntil else { drag = nil; return }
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
            } else if pickingOpening != nil {
                EmptyView()
            } else if let picked {
                let detail = Self.pickedSummary(picked.item, number: picked.number,
                                                pins: project.state.assetPins, chinese: chinese)
                Text(detail.text)
                    .font(.subheadline.weight(.medium)).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12).padding(.top, 4)
                    .accessibilityLabel(Text(detail.spoken))
                    .accessibilityIdentifier("building.pick.summary")
                if let input = Self.pinnedInput(picked.item, pins: project.state.assetPins),
                   case .fixture(let model) = Self.builtInItem(input), model.id == "bookcase_800" {
                    Text(copy("这款书架的层板固定。要自定层板，请点顶部的「定制柜」。",
                              "This bookcase has fixed shelves. Use Custom cabinets in the top toolbar to design your own."))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .accessibilityIdentifier("building.pick.fixedShelves")
                }
                if adjusting {
                    BuildingFineControls(chinese: chinese, apply: { x, y, angle in
                        guard self.picked?.id == picked.id, !confirmingRemoval, furnitureSelection == nil else { return }
                        changeFurniture(picked) {
                            try project.applyFurnitureMove(picked.adjusted(x: x, y: y, turn: angle), selection: picked)
                        }
                    }, close: { adjusting = false; failure = nil })
                } else {
                    pickedBar(picked)
                }
            } else if let wall = selectedWall {
                wallInspector(wall)
            } else if let room = selectedRoom, let snapshot {
                roomBar(room, snapshot: snapshot)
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
                        Text(wallsLocked ? lockedHint
                             : copy("点房间调高度，点墙改尺寸", "Tap a room for height or a wall for dimensions"))
                            .font(.caption).foregroundStyle(.secondary)
                    }.padding(.horizontal, 10)
                } else if !canStartRoom {
                Text(wallsLocked ? lockedHint : placements.isEmpty && floorWalls.isEmpty && !surfaces.isEmpty
                    ? copy("点「地面」更换饰面。", "Choose Floor finish to change the surface.")
                    : placements.isEmpty || !showFurniture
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

    private var lockedHint: String {
        if panning { return copy("平移中。关掉手形后可选择家具。", "Panning. Turn off Pan to select furniture.") }
        return showFurniture && !placements.isEmpty
            ? copy("墙体已锁定。拖家具调整位置，拖空白处平移。", "Walls locked. Drag furniture to move it or empty space to pan.")
            : copy("墙体已锁定，解锁后可编辑。", "Unlock walls to edit them.")
    }

    private var drawingInspector: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(panning ? copy("平移中", "Panning")
                         : pendingStart == nil ? copy("点起点或拖动画墙", "Tap the start or drag to draw")
                         : copy("点下一角续画", "Tap the next corner"))
                        .font(.callout)
                    Text(panning ? copy("关掉手形继续画", "Turn off Pan to draw")
                         : copy("双指平移或缩放", "Pan or zoom with two fingers"))
                        .font(.caption).foregroundStyle(.secondary)
                }
                .accessibilityIdentifier("building.walls.gestureHint")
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

    private func roomBar(_ room: CADBuildingElement, snapshot: BuildingWallSnapshot) -> some View {
        HStack(spacing: 4) {
            Button { selectedRoomID = nil } label: {
                Label(copy("取消选中", "Deselect"), systemImage: "xmark")
                    .labelStyle(.iconOnly).frame(width: 44, height: 44)
            }.accessibilityIdentifier("building.room.deselect")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    Button { inspectRoom(room) } label: {
                        Label(copy("房高与吊顶", "Height & ceiling"), systemImage: "arrow.up.and.down")
                            .frame(minHeight: 44)
                    }.accessibilityIdentifier("building.room.editHeight")
                    if let surface = surfaces.first(where: { $0.id == room.id }) {
                        BuildingFloorMenu(surfaces: [surface], values: project.state.floorFinishes ?? [:],
                            chooseTexture: { textureTarget = .init(floor: $0, snapshot: snapshot, mount: project.mountID) }) {
                            target, value in
                            let mount = project.mountID
                            run { try await project.applyFloorFinish(value, to: target, mount: mount, snapshot: snapshot) }
                        }.frame(minHeight: 44)
                    }
                    if let level = building?.storeys.first(where: { $0.id == room.storeyID }) {
                        VStack(alignment: .leading) {
                            Text(room.name + " · " + BuildingRoomOutline.mm(room.areaM2) + " m²")
                            Text(copy("净高 ", "Clear height ") + BuildingRoomOutline.mm(room.clearHeight(on: level)) + " mm")
                                .foregroundStyle(.secondary)
                        }.font(.caption).accessibilityElement(children: .combine)
                    }
                }.padding(.trailing, 12)
            }
        }.disabled(project.busy || operation != nil)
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
                        Label(copy("加门", "Add door"), systemImage: "door.left.hand.open")
                    }.accessibilityIdentifier("building.wall.addDoor")
                    Button { inspect(wall.id, adding: .window) } label: {
                        Label(copy("加窗", "Add window"), systemImage: "window.vertical.closed")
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

    // Only a face with a proven branch gets an override. An empty override
    // means that the whole face is hidden; absence keeps the normal spans.
    typealias TeeFaces = [UUID: [InteriorWallSide: [InteriorWallPlanSegment]]]
    private static let stripeGapMM = 35.0

    static func stripeFaces(_ wall: BuildingWallSnapshot.Wall, spans: [InteriorWallPlanSegment],
                            clipped: [InteriorWallSide: [InteriorWallPlanSegment]]?, active: InteriorWallSide?)
        -> (left: [InteriorWallPlanSegment], right: [InteriorWallPlanSegment], highlight: [InteriorWallPlanSegment]) {
        let left = clipped?[.left] ?? spans, right = clipped?[.right] ?? spans
        return (wall.leftFinishColorHex == nil ? [] : left, wall.rightFinishColorHex == nil ? [] : right,
                active.map { $0 == .left ? left : right } ?? [])
    }

    static func resolvedTeeFaces(_ walls: [BuildingWallSnapshot.Wall], joined: CADWallJoints,
                                 elements: [CADBuildingElement]) -> TeeFaces {
        guard !joined.runs.isEmpty else { return [:] }
        struct Line: Hashable {
            let floor: UUID
            let base: Double
            let axis: Int
            let constant: Double
        }
        // Bucket by the exact authored line used by CADWallJoints, once per reload.
        let resolved = walls.filter { joined.runs[$0.id] != nil }
        let hosts = Dictionary(grouping: resolved) { wall in
            let axis = wall.a[1] == wall.b[1] ? 0 : 1
            return Line(floor: wall.storeyID, base: wall.baseOffsetMM, axis: axis, constant: wall.a[1 - axis])
        }
        // Accept the same openings as plan marks, across all storeys.
        let byID = Dictionary(uniqueKeysWithValues: elements.filter { $0.kind == .wall }.map { ($0.id, $0) })
        let holes = Dictionary(grouping: elements.filter { item in
            guard item.kind == .door || item.kind == .window, let id = item.hostID,
                  let wall = byID[id], wall.storeyID == item.storeyID,
                  let offset = item.offsetMM, let width = item.widthMM else { return false }
            return (try? BuildingPlanEdit.span(wall, offset: offset, width: width)) != nil
        }, by: \.hostID)
        var masks: [UUID: [InteriorWallSide: [Range<Double>]]] = [:]
        for branch in resolved {
            guard let run = joined.runs[branch.id] else { continue }
            let normal = branch.a[1] == branch.b[1] ? 0 : 1
            let axis = 1 - normal
            let length = abs(branch.b[normal] - branch.a[normal])
            guard run.start > 0 || run.end < length else { continue }
            // A short return or an opening in the branch may leave the stripe exposed.
            let solid = finishSpans(branch, run: run, openings: holes[branch.id] ?? [], highlighted: true)
            for (tip, far, inset) in [(branch.a, branch.b, run.start), (branch.b, branch.a, length - run.end)] {
                guard inset > 0 else { continue }
                let line = Line(floor: branch.storeyID, base: branch.baseOffsetMM, axis: axis, constant: tip[normal])
                let outward = far[normal] > tip[normal] ? 1.0 : -1.0
                for host in hosts[line] ?? [] {
                    let delta = host.b[axis] - host.a[axis]
                    let along = delta > 0 ? 1.0 : -1.0
                    let centre = (tip[axis] - host.a[axis]) * along
                    let half = host.thicknessMM / 2
                    guard centre > 0, centre < abs(delta), abs(inset - half) < 1e-6 else { continue }
                    let stripe = tip[normal] + outward * (half + stripeGapMM)
                    guard solid.contains(where: {
                        stripe > min($0.a[normal], $0.b[normal]) && stripe < max($0.a[normal], $0.b[normal])
                    }) else { continue }
                    let cross = (axis == 0 ? along : -along) * outward
                    let side: InteriorWallSide = cross > 0 ? .left : .right
                    let radius = branch.thicknessMM / 2
                    guard radius.isFinite, radius > 0 else { continue }
                    masks[host.id, default: [:]][side, default: []].append((centre - radius)..<(centre + radius))
                }
            }
        }
        var result: TeeFaces = [:]
        for host in resolved {
            guard let sides = masks[host.id] else { continue }
            for (side, cuts) in sides {
                result[host.id, default: [:]][side] = finishSpans(host, run: joined.runs[host.id],
                    openings: holes[host.id] ?? [], highlighted: true, hidden: cuts)
            }
        }
        return result
    }

    // All distances are measured from the authored A, including a negative
    // start at a joined corner. A missing run keeps the original footprint.
    static func finishSpans(_ wall: BuildingWallSnapshot.Wall, run: CADWallJoints.Run?,
                            openings: [CADBuildingElement], highlighted: Bool,
                            hidden: [Range<Double>] = []) -> [InteriorWallPlanSegment] {
        guard highlighted || wall.leftFinishColorHex != nil || wall.rightFinishColorHex != nil else { return [] }
        let axis = InteriorWallPlanSegment(a: wall.a, b: wall.b, thicknessMM: wall.thicknessMM)
        let length = axis.lengthMM
        guard length.isFinite, length > 0 else { return [] }
        let start = run?.start ?? 0, end = run?.end ?? length
        let dx = (wall.b[0] - wall.a[0]) / length, dy = (wall.b[1] - wall.a[1]) / length
        func point(_ t: Double) -> [Double] {
            if t == start { return run?.a ?? wall.a }
            if t == end { return run?.b ?? wall.b }
            return [wall.a[0] + t * dx, wall.a[1] + t * dy]
        }
        var cursor = start
        var spans: [InteriorWallPlanSegment] = []
        func append(until limit: Double) {
            guard limit > cursor else { return }
            spans.append(.init(a: point(cursor), b: point(limit), thicknessMM: wall.thicknessMM))
        }
        var cuts = hidden
        for opening in openings {
            guard opening.hostID == wall.id, opening.kind == .door || opening.kind == .window,
                  let offset = opening.offsetMM, let width = opening.widthMM,
                  offset.isFinite, width.isFinite, width > 0 else { continue }
            cuts.append(offset..<(offset + width))
        }
        for cut in cuts.sorted(by: { $0.lowerBound < $1.lowerBound }) {
            guard cut.lowerBound < end, cut.upperBound > cursor else { continue }
            append(until: cut.lowerBound)
            cursor = min(end, cut.upperBound)
        }
        append(until: end)
        return spans
    }

    private func drawFinish(_ wall: BuildingWallSnapshot.Wall, spans: [InteriorWallPlanSegment], side: InteriorWallSide,
                            projection: WallPlanProjection, context: inout GraphicsContext) {
        guard let hex = side == .left ? wall.leftFinishColorHex : wall.rightFinishColorHex else { return }
        drawStripe(spans, side: side, hex: hex, width: 5, projection: projection, context: &context)
    }

    /// The selected face is shown as a wider translucent stripe even when it
    /// has no finish yet. This is the only persistent visual cue that the
    /// left/right assignment the menu will change is the side the user meant.
    private func drawActiveSide(_ wall: BuildingWallSnapshot.Wall, spans: [InteriorWallPlanSegment],
                                projection: WallPlanProjection, context: inout GraphicsContext) {
        guard let activeSide else { return }
        drawStripe(spans, side: activeSide, hex: "007AFF", width: 14, opacity: 0.35,
                   projection: projection, context: &context)
        let midpoint = projection.screen([
            (wall.a[0] + wall.b[0]) / 2,
            (wall.a[1] + wall.b[1]) / 2,
        ])
        drawText(activeSide == .left ? copy("左饰面", "Left face") : copy("右饰面", "Right face"),
                 at: CGPoint(x: midpoint.x, y: midpoint.y + 30), context: &context)
    }

    private func drawStripe(_ spans: [InteriorWallPlanSegment], side: InteriorWallSide, hex: String,
                            width: CGFloat, opacity: Double = 1,
                            projection: WallPlanProjection, context: inout GraphicsContext) {
        var path = Path()
        for segment in spans {
            let offset = (segment.thicknessMM / 2 + Self.stripeGapMM) * (side == .left ? 1 : -1)
            guard let stripe = InteriorWallPlanGeometry.offsetSegment(segment, by: offset) else { continue }
            path.move(to: projection.screen(stripe.a))
            path.addLine(to: projection.screen(stripe.b))
        }
        context.stroke(path, with: .color(Color(hex: hex).opacity(opacity)),
                       style: StrokeStyle(lineWidth: width, lineCap: .butt, dash: width > 8 ? [] : [7, 4]))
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
        viewport = .fit(size: planSize, walls: floorWalls, surfaces: surfaces, extra: planCorners)
    }

    private func zoom(by factor: Double) {
        let base = viewport ?? .fit(size: planSize, walls: floorWalls, surfaces: surfaces, extra: planCorners)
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
        if let kind = pickingOpening {
            guard !wallsLocked, let wall = hitWall(point, scale: projection.mmPerPoint) else { return }
            pickingOpening = nil
            selectedWallID = wall.id
            activeSide = side(of: point, wall: wall)
            thicknessText = String(format: "%.0f", wall.thicknessMM)
            heightText = String(format: "%.0f", wall.heightMM)
            inspect(wall.id, adding: kind)
            return
        }
        selectedRoomID = nil
        picked = nil
        if !wallsLocked, let wall = hitWall(point, scale: projection.mmPerPoint) {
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
            let hits = showFurniture ? BuildingFurnitureSelection.hits(at: point, on: storeyID, in: placements) : []
            if hits.count > 1 {
                furnitureChoices = hits
            } else if let placed = hits.first {
                selectedWallID = nil
                activeSide = nil
                picked = placed
            } else {
                selectedWallID = nil
                activeSide = nil
                let rooms = heightTargets.filter { room in
                    (0...1).allSatisfy { point[$0] > room.a[$0] && point[$0] < room.b[$0] }
                }
                if rooms.count == 1 { selectedRoomID = rooms[0].id }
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
        if target != point {
            // Retain the snapped wall coordinate while lining up the free
            // coordinate with the starting tee, never override a corner.
            if let start, !segments.contains(where: { $0.a == target || $0.b == target }) {
                let tolerance = min(250, 9 * scale)
                for i in 0...1 where abs(start[i] - target[i]) <= tolerance && abs(start[1-i] - target[1-i]) > tolerance {
                    if segments.contains(where: {
                        $0.a[1-i] == target[1-i] && $0.b[1-i] == target[1-i] &&
                        min($0.a[i],$0.b[i]) <= start[i] && max($0.a[i],$0.b[i]) >= start[i]
                    }) {
                        var aligned = target
                        aligned[i] = start[i]
                        return aligned
                    }
                }
            }
            return target
        }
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

    // With walls locked, furniture is the only draggable layer. Ambiguous
    // hits never move an item, and the hand tool always pans.
    private func grab(_ gesture: DragGesture.Value, base: WallViewport, size: CGSize) -> BuildingFurnitureSelection? {
        guard showFurniture, !navigation.navigating, !drawing, !rectangleMode, !panning, pickingOpening == nil,
              drop == nil, drag == nil, pinch == nil,
              operation == nil, !project.busy, project.furniture?.busy == false,
              wallsLocked || picked != nil, .now >= ignoreTouchUntil else { return nil }
        let projection = WallPlanProjection(size: size, centre: base.centre, mmPerPoint: base.mmPerPoint)
        let point = projection.plan(gesture.startLocation)
        let hits = BuildingFurnitureSelection.hits(at: point, on: storeyID, in: placements)
        guard hits.count == 1, let hit = hits.first,
              hit.mount == project.mountID, hit.snapshot == snapshot, hit.floor == storeyID else { return nil }
        if wallsLocked { return hit }
        guard let picked, picked.id == hit.id, picked.mount == hit.mount,
              picked.snapshot == hit.snapshot, picked.floor == hit.floor else { return nil }
        return picked
    }

    private func movePreview(_ gesture: DragGesture.Value, base: WallViewport, size: CGSize,
                             preview: BuildingPlanDragPolicy? = nil) -> PlanDrop? {
        guard let selection = grab(gesture, base: base, size: size),
              let frame = BuildingFurnitureFootprint(selection.item), let floor = currentStorey else { return nil }
        let input = selection.item.placementInput
        let current = PlanDragOrigin.move(selection.id, selection.mount, selection.floor, selection.snapshot,
                                          wallsLocked, base, size)
        guard let delta = dragOrigin?.travel(to: current, translation: gesture.translation) else { return nil }
        let policy: BuildingRoomPolicy?
        if let preview {
            policy = try? preview.value(for: .move(selection.id), in: project, on: storeyID, snapshot: selection.snapshot)
        } else {
            // At lift-off recalculate the draft against the current scene.
            policy = try? project.roomPolicy(floor: floor.id, snapshot: selection.snapshot, building: building)
        }
        let snapped = try? policy?.drag(selection, delta: delta)
        let center = frame.center + (snapped?.0 ?? delta)
        return PlanDrop(item: .duplicate(input, selection.item.actualDimensionsMM), mount: selection.mount,
                        snapshot: selection.snapshot, floor: floor, room: input.roomID, moving: selection,
                        point: [center.x, center.y], yaw: input.pose.yawDegrees, height: 0)
    }

    // SwiftUI can end its spatial, drag and magnification recognizers in a
    // different order. Release the edit gate only when all are idle.
    private var planGestureActive: Bool {
        trackingContacts || trackingDrag || trackingEndpoint || pinch != nil
    }

    private func navigationGesture(visible: WallViewport, size: CGSize) -> some Gesture {
        SpatialEventGesture(coordinateSpace: .local)
            .updating($trackingContacts) { _, active, _ in active = true }
            .onChanged { events in
                let fingers = events.filter { $0.kind == .touch }
                guard !fingers.isEmpty else { return }
                let takingOver = !navigation.navigating
                let view = navigation.update(fingers.map { ($0.id, $0.location, $0.phase == .active) },
                                             base: visible, size: size)
                guard navigation.navigating else { return }
                if takingOver {
                    // Preserve any one-finger pan already on screen. A wall
                    // or furniture preview hasn't moved the viewport.
                    dragOrigin = .cancelled
                    drag = nil
                    viewport = visible
                } else if let view {
                    viewport = view
                }
            }
            .onEnded { _ in
                if !trackingDrag, !trackingEndpoint, pinch == nil { endNavigation() }
            }
    }

    private func endNavigation() {
        if navigation.navigating { drag = nil; dragOrigin = nil }
        navigation = .init()
    }

    private func visibleViewport(base: WallViewport, size: CGSize) -> WallViewport {
        if navigation.navigating { return base }
        if let pinch { return base.zoomed(by: pinch.magnification, size: size, anchor: pinch.startAnchor) }
        // A lost or changed furniture hit cannot silently turn this stroke into a pan.
        if case .move? = dragOrigin { return base }
        if dragOrigin == .cancelled { return base }
        if dragOrigin == nil, let canvasDrag, grab(canvasDrag, base: base, size: size) != nil { return base }
        if (panning || (!drawing && drop == nil && !rectangleMode)), let canvasDrag { return base.panned(by: canvasDrag.translation) }
        return base
    }

    private func origin(_ value: DragGesture.Value, base: WallViewport, size: CGSize) -> PlanDragOrigin {
        guard !navigation.navigating, pinch == nil, .now >= ignoreTouchUntil,
              placingID == nil, operation == nil, !project.busy else { return .cancelled }
        if rectangleMode { return .rectangle }
        if let drop { return .drop(drop.id) }
        if panning { return .pan }
        if drawing { return .wall }
        guard let hit = grab(value, base: base, size: size) else { return .pan }
        return .move(hit.id, hit.mount, hit.floor, hit.snapshot, wallsLocked, base, size)
    }

    private func canvasGesture(base: WallViewport, projection: WallPlanProjection) -> some Gesture {
        DragGesture(minimumDistance: 8, coordinateSpace: .named("building.wall.viewport"))
            .updating($trackingDrag) { _, active, _ in active = true }
            .updating($stroke) { value, state, _ in
                guard placingID == nil, !navigation.navigating else { return }
                BuildingPlanStroke<DragGesture.Value>.update(&state, sample: value) {
                    if let draft = drop {
                        return BuildingPlanDragPolicy(.drop(draft.id), mount: draft.mount,
                            floor: draft.floor.id, snapshot: draft.snapshot) {
                            try project.roomPolicy(floor: draft.floor.id, snapshot: draft.snapshot, building: building)
                        }
                    }
                    guard let selection = grab(value, base: base, size: projection.size) else { return nil }
                    return BuildingPlanDragPolicy(.move(selection.id), mount: selection.mount,
                        floor: selection.floor, snapshot: selection.snapshot) {
                        try project.roomPolicy(floor: selection.floor, snapshot: selection.snapshot, building: building)
                    }
                }
            }
            .onChanged { value in
                if dragOrigin == nil { dragOrigin = origin(value, base: base, size: projection.size) }
            }
            .onEnded { value in
                defer { dragOrigin = nil }
                guard let start = dragOrigin,
                      start.permits(origin(value, base: base, size: projection.size)) else { return }
                if rectangleMode {
                    openRectangle(rectangleStart ?? projection.plan(value.startLocation), projection.plan(value.location))
                } else if drop != nil {
                    if placingID == nil { drop?.point = projection.plan(value.location) }
                } else if let motion = movePreview(value, base: base, size: projection.size),
                          let selection = motion.moving {
                    guard selection.isCurrent(in: project, on: storeyID) else { return }
                    picked = nil
                    selectedRoomID = nil
                    failure = nil
                    repeatPlacement = false
                    drop = motion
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
        guard let state = snapshot else { return }
        let mount = project.mountID
        let previousRooms = Set(heightTargets.map(\.id))
        run {
            guard mount == project.mountID else { throw BuildingEditorProjectError.staleBuilding }
            try await project.drawWall(
                .addWall(storeyID: floor?.id, a: start, b: end,
                         thicknessMM: thickness, heightMM: height, name: nil),
                snapshot: state, chinese: locale.language.languageCode?.identifier == "zh")
            reload()
            if drawing, storeyID == floor?.id {
                let origin = chainOrigin ?? start
                chainOrigin = origin
                chainCount += 1
                pendingStart = end
                if chainCount >= 3, hypot(end[0] - origin[0], end[1] - origin[1]) < 0.1 {
                    finishDrawing()
                    // Only the native topology result can confirm a room.
                    let created = heightTargets.filter { !previousRooms.contains($0.id) }
                    if created.count == 1 { selectedRoomID = created[0].id }
                }
            }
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

    private var pendingPublication: String? {
        guard operation == nil, placingID == nil, stroke == nil, drag == nil, !navigation.navigating else { return nil }
        return Self.publicationToRead(in: project, since: snapshot)
    }

    static func publicationToRead(in project: BuildingEditorProjectSession,
                                  since previous: BuildingWallSnapshot?) -> String? {
        guard let previous, !project.closed, !project.busy, project.furniture?.busy != true,
              previous.recordsProjectID == project.projectID,
              let generation = project.published?.generationID,
              generation != previous.generationID else { return nil }
        return generation
    }

    private func reload() {
        furnitureChoices = nil
        cabinetBoards = [:]
        do {
            let value = try project.wallSnapshot()
            if let draft = drop, draft.snapshot != value, placingID == nil {
                if draft.snapshot == snapshot,
                   let pending = draft.afterSave(value, in: project, on: storeyID) {
                    drop = pending
                } else {
                    cancelDrop()
                    failure = copy("图纸已变更，请重新选择家具。", "The plan changed. Select the furniture again.")
                }
            }
            building = try project.nativeDocument.building()
            var boards: [UUID: [BuildingRoomClearance.Part]] = [:]
            for item in project.state.native.cabinets {
                guard let pose = item.placement else { continue }
                let parts = try BuildingRoomClearance.parts(item.roomCorners().flatMap { $0 })
                boards[pose.storeyID, default: []].append(contentsOf: parts)
            }
            cabinetBoards = boards
            ceilings = building.map(BuildingCeilingPlacement.init)
            joined = try building.map { try project.nativeDocument.authoredBuildingJoints($0) } ?? CADWallJoints([])
            teeFaces = Self.resolvedTeeFaces(value.walls, joined: joined, elements: building?.elements ?? [])
            floorTargets = building.map { CADBuildingPalette.floorSurfaces(in: $0) } ?? []
            measuredRooms = building.map {
                BuildingRoomOutline.measured(in: $0, rooms: project.cad.manifest.building?.rooms ?? [])
            } ?? []
            snapshot = value
            if selectedRoom == nil { selectedRoomID = nil }
            if let picked, !picked.isCurrent(in: project, on: storeyID) {
                // Rebind on history changes only within this mount, by identity and floor.
                self.picked = placements.first { $0.id == picked.id && $0.mount == picked.mount && $0.floor == picked.floor }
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
                viewport = .fit(size: planSize, walls: value.walls.filter { $0.storeyID == storeyID }, surfaces: surfaces, extra: planCorners)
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
            } catch let problem as BuildingPartitionGate.Issue {
                failure = problem.message(locale.language.languageCode?.identifier == "zh")
                reload()
            } catch let problem as BuildingRoomTopology.Issue {
                failure = problem.message(locale.language.languageCode?.identifier == "zh")
                reload()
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

enum PlanDragOrigin: Equatable {
    case pan, wall, rectangle, cancelled
    case drop(UUID)
    case move(UUID, UUID, UUID, BuildingWallSnapshot, Bool, WallViewport, CGSize)

    func permits(_ end: Self) -> Bool { self != .cancelled && self == end }

    // Preview and lift-off must agree on the original hit, scale and viewport.
    func travel(to current: Self, translation: CGSize) -> SIMD2<Double>? {
        guard permits(current), case let .move(_, _, _, _, _, base, _) = self else { return nil }
        return base.planDelta(translation)
    }
}

/// Once a second finger joins, the rest of this contact sequence belongs to
/// the viewport. A surviving finger must never finish the interrupted edit.
struct WallPlanNavigation<ID: Hashable> {
    private var touches: [ID: CGPoint] = [:]
    private(set) var navigating = false
    private var anchor: (ids: Set<ID>, centre: CGPoint, span: CGFloat, size: CGSize, view: WallViewport)?

    mutating func update(_ changes: [(id: ID, point: CGPoint, active: Bool)],
                         base: WallViewport, size: CGSize) -> WallViewport? {
        var ids = Set(touches.keys)
        for change in changes {
            ids.insert(change.id)
            touches[change.id] = change.active ? change.point : nil
        }
        if ids.count > 1 { navigating = true }
        guard touches.count == 2, size.width > 0, size.height > 0 else {
            anchor = nil
            return nil
        }
        let points = Array(touches.values)
        let centre = CGPoint(x: (points[0].x + points[1].x) / 2, y: (points[0].y + points[1].y) / 2)
        let span = hypot(points[0].x - points[1].x, points[0].y - points[1].y)
        guard centre.x.isFinite, centre.y.isFinite, span.isFinite, span >= 1 else {
            anchor = nil
            return nil
        }
        // Re-anchor when the finger pair or visible area changes. Use the
        // original span throughout the gesture to avoid cumulative zoom drift.
        let pair = Set(touches.keys)
        guard let origin = anchor, origin.ids == pair, origin.size == size else {
            anchor = (pair, centre, span, size, base)
            return nil
        }
        return origin.view.zoomed(by: span / origin.span, size: size,
            anchor: UnitPoint(x: origin.centre.x / size.width, y: origin.centre.y / size.height))
            .panned(by: CGSize(width: centre.x - origin.centre.x, height: centre.y - origin.centre.y))
    }
}

/// Stable viewport: only the centre and scale are stored. Adding a wall never
/// changes them; Fit (or a floor change) recomputes them deliberately.
struct WallViewport: Equatable {
    var centre: [Double]
    var mmPerPoint: Double

    static func fit(size: CGSize, walls: [BuildingWallSnapshot.Wall], surfaces: [CADBuildingElement], extra: [[Double]] = []) -> WallViewport {
        let points = walls.flatMap { [$0.a, $0.b] } + surfaces.flatMap { [$0.a, $0.b] } + extra
        let xs = points.map { $0[0] }, ys = points.map { $0[1] }
        let minX = xs.min() ?? -5000, maxX = xs.max() ?? 5000
        let minY = ys.min() ?? -4000, maxY = ys.max() ?? 4000
        let width = max(size.width, 1), height = max(size.height, 1)
        let scale = max(4, max((maxX - minX + 3000) / max(1, width - 48),
                               (maxY - minY + 3000) / max(1, height - 48)))
        return WallViewport(centre: [(minX + maxX) / 2, (minY + maxY) / 2], mmPerPoint: scale)
    }

    func planDelta(_ translation: CGSize) -> SIMD2<Double> {
        SIMD2<Double>(translation.width, -translation.height) * mmPerPoint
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

    let limit: Double
    init(chinese: Bool, rectangle: BuildingRoomRectangle?, limit: Double, apply: @escaping (BuildingRoomPreset, String, String) -> Void) {
        self.chinese = chinese
        self.limit = limit
        _height = State(initialValue: String(limit))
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

    private func roomSize(_ name: String, _ w: String, _ d: String) -> some View {
        let selected = width == w && depth == d
        return Button {
            width = w
            depth = d
        } label: {
            VStack(spacing: 4) {
                HStack {
                    Text(name).font(.subheadline)
                    if selected { Image(systemName: "checkmark.circle.fill") }
                }
                Text(w + " × " + d).font(.caption.monospacedDigit())
            }.frame(maxWidth: .infinity, minHeight: 44)
        }
        .buttonStyle(.bordered)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("building.preset." + w)
    }

    private var preset: BuildingRoomPreset? {
        let input = [width, depth, height, thickness].compactMap {
            Double($0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: "."))
        }
        guard input.count == 4, input[2] <= limit, input.allSatisfy({ $0.isFinite && (1...100_000).contains($0) }),
              !openings || (input[0] >= 1800 && input[2] >= 2200) else { return nil }
        return .init(width: input[0], depth: input[1], height: input[2], thickness: input[3], openings: openings,
                     origin: rectangle?.minimum ?? [0, 0])
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(tr("房间净尺寸（毫米）", "Inside dimensions (mm)")) {
                    if rectangle == nil {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 126))], spacing: 8) {
                            roomSize(tr("卧室", "Bedroom"), "4000", "3000")
                            roomSize(tr("主卧", "Main bedroom"), "4200", "3600")
                            roomSize(tr("客厅", "Living room"), "5400", "4200")
                            roomSize(tr("书房", "Study"), "3000", "2700")
                        }
                    }
                    Button {
                        let old = width
                        width = depth
                        depth = old
                    } label: {
                        Label(tr("交换宽深", "Swap width and depth"), systemImage: "arrow.left.arrow.right")
                    }.accessibilityIdentifier("building.preset.swap")
                    TextField(tr("房间名称", "Room name"), text: $title)
                    field(tr("净宽", "Width"), $width, "width")
                    field(tr("净深", "Depth"), $depth, "depth")
                    LabeledContent(tr("楼层高度","Storey height"), value: BuildingRoomOutline.mm(limit) + " mm")
                    field(tr("房间高度", "Room height"), $height, "height")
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
                        Text(tr("房间高度不能超过层高。带门窗时净宽至少 1800 mm，房间高度至少 2200 mm。",
                                "Keep the room within the storey height. Openings need 1,800 mm width and 2,200 mm height."))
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
/// The sample changes on every event. Only the first event prepares obstacles.
/// GestureState resets the pair together on completion or cancellation.
struct BuildingPlanStroke<Sample> {
    private(set) var value: Sample
    let preview: BuildingPlanDragPolicy?

    @MainActor static func update(_ state: inout Self?, sample: Sample,
                                  prepare: () -> BuildingPlanDragPolicy?) {
        if state == nil { state = Self(value: sample, preview: prepare()) }
        else { state?.value = sample }
    }
}

/// Lives only in SwiftUI's gesture state. It never holds the project or a
/// pointer to live bodies. Building failures expire with the same stroke.
struct BuildingPlanDragPolicy {
    enum Target: Equatable { case move(UUID), drop(UUID) }
    private let target: Target
    private let mount: UUID
    private let floor: UUID
    private let snapshot: BuildingWallSnapshot
    private let result: Result<BuildingRoomPolicy, Error>

    init(_ target: Target, mount: UUID, floor: UUID, snapshot: BuildingWallSnapshot,
         build: () throws -> BuildingRoomPolicy) {
        self.target = target
        self.mount = mount
        self.floor = floor
        self.snapshot = snapshot
        result = Result(catching: build)
    }

    @MainActor func value(for current: Target, in project: BuildingEditorProjectSession,
                          on level: UUID?, snapshot live: BuildingWallSnapshot) throws -> BuildingRoomPolicy {
        guard current == target, mount == project.mountID, level == floor,
              !project.closed, !project.busy, project.furniture?.busy == false,
              snapshot == live, snapshot.recordsProjectID == project.projectID,
              snapshot.changeCount == project.nativeDocument.buildingChangeCount,
              snapshot.wallRevision == project.state.wallRevision,
              snapshot.recordsRevision == project.recordsRevision,
              snapshot.generationID == project.published?.generationID else {
            throw BuildingEditorProjectError.staleBuilding
        }
        return try result.get()
    }
}

struct PlanDrop {
    /// Only an unsubmitted draft may follow a save. Keep the input values but
    /// mint a new draft identity, so a deferred confirmation cannot submit it.
    @MainActor func afterSave(_ live: BuildingWallSnapshot, in project: BuildingEditorProjectSession,
                              on level: UUID?) -> Self? {
        guard mount == project.mountID, floor.id == level, live.storeys.contains(floor),
              let generation = BuildingWallPlanEditor.publicationToRead(in: project, since: snapshot),
              live.generationID == generation, live.recordsProjectID == snapshot.recordsProjectID,
              live.recordsRevision == snapshot.recordsRevision, live.changeCount == snapshot.changeCount,
              live.wallRevision == snapshot.wallRevision, live.walls == snapshot.walls,
              live.storeys == snapshot.storeys, live.finishCatalog == snapshot.finishCatalog else { return nil }
        var selection: BuildingFurnitureSelection?
        if let moving {
            guard moving.mount == mount, moving.snapshot == snapshot, moving.floor == level else { return nil }
            let current = BuildingFurnitureSelection(item: moving.item, number: moving.number, floor: moving.floor,
                snapshot: live, mount: mount, preferredWall: moving.preferredWall)
            guard current.isCurrent(in: project, on: level) else { return nil }
            selection = current
        }
        return Self(item: item, mount: mount, snapshot: live, floor: floor, room: room,
                    moving: selection, point: point, yaw: yaw, height: height, followsCeiling: followsCeiling)
    }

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
    var followsCeiling = false

    mutating func editLift(_ value: String) {
        followsCeiling = false
        height = Double(value.replacingOccurrences(of: ",", with: ".")) ?? .nan
    }

    /// Resolve a transient preview from the original draft. Never carry one
    /// room's computed lift into the next point or rewrite a saved instance.
    func resolved(at point: [Double]?, in ceilings: BuildingCeilingPlacement?) -> Self {
        guard followsCeiling, moving == nil, case .collection(let model) = item,
              model.mountsOnCeiling, let point, point.count == 2, let ceilings else { return self }
        let pose = FurniturePose(planXMM: point[0], planYMM: point[1], floorElevationMM: floor.elevationMM,
                                 elevationAboveFloorMM: height, yawDegrees: yaw, anchor: .bottomCenter)
        guard let lift = ceilings.lift(floorID: floor.id, roomID: room, pose: pose, size: model.dimensions)
        else { return self }
        var result = self
        result.height = lift
        return result
    }

    var fits: Bool {
        moving != nil || (height.isFinite && height >= 0 && height + item.dimensions.z <= floor.heightMM + 0.1)
    }

    func render(at point: [Double], projection: WallPlanProjection, invalid: Bool) -> some View {
        let center = projection.screen(point)
        let w = item.dimensions.x / projection.mmPerPoint
        let d = item.dimensions.y / projection.mmPerPoint
        return ZStack {
            Rectangle().fill((invalid ? Color.red : Color.accentColor).opacity(0.23))
            Rectangle().strokeBorder(Color.accentColor, style: .init(lineWidth: 2, dash: [5, 3]))
            Image(systemName: "arrowtriangle.down.fill").font(.caption)
                .foregroundStyle(Color.accentColor).offset(y: d / 2)
            Image(systemName: invalid ? "exclamationmark.triangle.fill" : (moving == nil ? "plus" : "arrow.up.and.down.and.arrow.left.and.right")).imageScale(.small)
        }
        .frame(width: w, height: d).rotationEffect(.degrees(-yaw))
        .position(center).allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct PlanFurniturePicker: View {
    let workspace: BuildingFurnitureWorkspace
    let chinese: Bool
    var libraryOnly = false
    let choose: (BuildingPlanItem) -> Void
    @State private var query = ""
    @State private var filter = ""
    @State private var source = ""
    @State private var localFavorites = false
    @State private var listedOwner: ObjectIdentifier?
    @State private var showCredits = false
    // Only IDs of the built-in catalogue are stored. Never persist project or user filenames here.
    @AppStorage("building.collection.favorites") private var saved = ""
    @Environment(\.dismiss) private var dismiss

    private var favorites: Set<String> { Set(saved.split(separator: ",").map(String.init)) }
    private func copy(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private static let categories = ["", "seating", "table", "bed", "storage", "bathroom", "kitchen",
                                     "lighting", "office", "decor", "equipment", "outdoor", "other"]
    private func label(_ category: String) -> String {
        switch category {
        case "bed": copy("床", "Beds")
        case "seating": copy("座椅和沙发", "Seating")
        case "table": copy("桌几", "Tables")
        case "storage": copy("柜架与收纳", "Storage")
        case "bathroom": copy("卫浴", "Bathroom")
        case "lighting": copy("灯具", "Lighting")
        case "kitchen": copy("厨房", "Kitchen")
        case "office": copy("办公", "Office")
        case "decor": copy("软装", "Decor")
        case "equipment": copy("设备", "Equipment")
        case "outdoor": copy("户外", "Outdoor")
        case "other": copy("其他", "Other")
        default: copy("全部", "All")
        }
    }

    private func sourceTitle(_ value: String) -> String {
        switch value {
        case "local": copy("本地可用", "On device")
        case "project": copy("本工程的目录款", "Catalog items in project")
        case "favorites": copy("收藏", "Favorites")
        case "basic": copy("基础模型", "Basics")
        case "poly": "Poly Haven"
        case "s": "Scopia"
        case "b": "Blend Swap"
        default: copy("全部来源", "All sources")
        }
    }

    private static let featured = ["s89", "b165", "s84", "s385", "s3", "s64", "s28", "s102", "s5", "b6"]
    private static let entries: [BuildingFurnitureCollection.Item] = {
        guard let all = BuildingFurnitureCollection.bundled?.items else { return [] }
        let priority = Set(featured)
        return featured.compactMap { id in all.first { $0.id == id } } + all.filter { !priority.contains($0.id) }
    }()

    private func results(_ inventory: BuildingCollectionInventory) -> [BuildingPlanItem] {
        let words = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let stars = favorites
        func matches(_ category: String, _ names: [String]) -> Bool {
            (filter.isEmpty || category == filter) && words.allSatisfy { word in
                (names + [category, label(category)]).contains { $0.localizedCaseInsensitiveContains(word) }
            }
        }
        var items: [BuildingPlanItem] = []
        if source != "basic" && source != "poly" {
            for x in Self.entries {
                guard inventory.location(x).includes(x, source: source, favorites: stars,
                                                     localFavorites: localFavorites) else { continue }
                if matches(x.category, [x.zh, x.en, x.sourceTitle, x.collection, x.artist]) { items.append(.collection(x)) }
            }
        }
        if !libraryOnly && !localFavorites && (source.isEmpty || source == "poly" || source == "local") {
            for x in BuildingOpenAsset.allCases where x.isModel && matches(x.category, [x.name(chinese: true), x.name(chinese: false), "Poly Haven"]) {
                for edition in x.editions {
                    if (source == "local" || edition.legacy) && !workspace.isAvailable(edition) { continue }
                    items.append(.openModel(edition))
                }
            }
        }
        if !libraryOnly && !localFavorites && (source.isEmpty || source == "basic" || source == "local") {
            for x in BuildingEssential.allCases where matches(x.category, [x.name(chinese: true), x.name(chinese: false)]) {
                items.append(.basic(x))
            }
            for x in BuildingLocalModel.all where matches(x.category, [x.zh, x.en]) { items.append(.fixture(x)) }
        }
        return items
    }

    private var filters: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Self.categories, id: \.self) { key in
                    Button { filter = key } label: {
                        Text(label(key)).font(.subheadline.weight(.medium)).padding(.horizontal, 13).frame(minHeight: 34)
                            .foregroundStyle(filter == key ? Color.white : Color.primary)
                            .background(filter == key ? Color.accentColor : Color.secondary.opacity(0.1), in: Capsule())
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(filter == key ? .isSelected : [])
                }
            }.padding(.horizontal)
        }
    }

    private func pick(_ item: BuildingPlanItem) { choose(item); dismiss() }

    @ViewBuilder private func card(_ item: BuildingPlanItem, inventory: BuildingCollectionInventory) -> some View {
        let size = item.dimensions
        let measure = [size.x, size.y, size.z].map { String(Int($0.rounded())) }.joined(separator: " × ") + " mm"
        let name = item.name(chinese)
        switch item {
        case .collection(let model):
            let location = inventory.location(model)
            VStack(alignment: .leading, spacing: 2) {
                Button { pick(item) } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        CollectionThumbnail(model: model, workspace: workspace, location: location,
                                            ready: listedOwner == ObjectIdentifier(workspace) || location.projectPin != nil)
                        Text(name).font(.subheadline.weight(.semibold)).lineLimit(2, reservesSpace: true)
                        Text(measure).font(.caption).monospacedDigit().foregroundStyle(.secondary).minimumScaleFactor(0.8)
                    }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
                }.disabled(location == .conflict)
                .accessibilityIdentifier("building.collection." + model.id)
                HStack(spacing: 2) {
                    let download = ByteCountFormatter.string(fromByteCount: Int64(model.model.size), countStyle: .file)
                    Label(location == .remote ? download : location.label(chinese: chinese),
                          systemImage: location == .conflict ? "exclamationmark.triangle" :
                            (location.local ? "checkmark.circle" : "arrow.down.circle"))
                        .font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(location.label(chinese: chinese))
                        .accessibilityIdentifier("building.collection.status." + model.id)
                    Spacer()
                    let starred = favorites.contains(model.id)
                    Button {
                        var ids = favorites
                        if starred { ids.remove(model.id) } else { ids.insert(model.id) }
                        saved = ids.sorted().joined(separator: ",")
                    } label: {
                        Image(systemName: starred ? "heart.fill" : "heart")
                            .foregroundStyle(starred ? Color.pink : Color.secondary)
                            .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                    }.accessibilityLabel((starred ? copy("取消收藏 ", "Remove favorite ") : copy("收藏 ", "Favorite ")) + name)
                    .accessibilityIdentifier("building.favorite." + model.id)
                }
            }
            .contextMenu {
                Button { pick(item) } label: { Label(name, systemImage: "plus") }
                    .disabled(location == .conflict)
                Text(model.artist + " · " + model.license)
            }
        case .basic(let basic):
            Button { pick(item) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    BasicPreview(item: basic).frame(maxWidth: .infinity).frame(height: 108)
                    Text(name).font(.headline)
                    Text(measure).font(.caption)
                    Text(copy("基础 · 离线", "Basic · Offline")).foregroundStyle(.secondary).font(.caption)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.accessibilityIdentifier("building.plan.basic." + basic.id)
        case .fixture(let fixture):
            Button { pick(item) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    if let image = BuildingResourceCatalog.fixturePreview(fixture.id) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity).frame(height: 108)
                    }
                    Text(name).font(.headline)
                    Text(measure).font(.caption)
                    Text(copy("基础 · 离线", "Basic · Offline")).foregroundStyle(.secondary).font(.caption)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.accessibilityIdentifier("building.plan.fixture." + fixture.id)
        case .openModel(let edition):
            let model = edition.asset
            Button { pick(item) } label: {
                VStack(alignment: .leading, spacing: 6) {
                    if let image = BuildingResourceCatalog.openAssetPreview(model.id) {
                        Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity).frame(height: 108)
                    }
                    Text(name).font(.headline)
                    Text(measure).font(.caption)
                    let available = workspace.isAvailable(edition)
                    Text(edition.textured ? copy("Poly Haven · 含贴图", "Poly Haven · Textured")
                                          : copy("Poly Haven · 仅几何", "Poly Haven · Geometry only"))
                        .font(.caption2).foregroundStyle(.secondary)
                    Label(available ? copy("已可用", "Available") : ByteCountFormatter.string(fromByteCount: Int64(model.downloadSize), countStyle: .file),
                          systemImage: available ? "checkmark.circle" : "arrow.down.circle").font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }.accessibilityIdentifier("building.plan.model." + edition.id)
        case .duplicate: EmptyView()
        }
    }

    var body: some View {
        let inventory = workspace.collectionInventory
        let items = results(inventory)
        let localSource = source == "local" || source == "project"
        NavigationStack {
            VStack(spacing: 0) {
                HStack {
                    Menu {
                        ForEach(libraryOnly ? ["", "local", "project", "s", "b", "favorites"] : ["", "local", "project", "s", "b", "poly", "basic", "favorites"], id: \.self) { id in
                            Button { source = id; localFavorites = false } label: {
                                if id == source { Label(sourceTitle(id), systemImage: "checkmark") }
                                else { Text(sourceTitle(id)) }
                            }.accessibilityIdentifier("building.library.source." + (id.isEmpty ? "all" : id))
                        }
                    } label: {
                        Label(sourceTitle(source), systemImage: "line.3.horizontal.decrease.circle")
                    }.accessibilityIdentifier("building.library.source")
                    Spacer()
                    Text(copy("\(items.count) 款", "\(items.count) items")).font(.subheadline).foregroundStyle(.secondary)
                    Button {
                        if localSource { localFavorites.toggle() }
                        else { source = source == "favorites" ? "" : "favorites" }
                    } label: {
                        Image(systemName: source == "favorites" || localFavorites ? "heart.fill" : "heart")
                            .frame(width: 44, height: 44)
                    }
                    .accessibilityLabel(localSource ? copy("仅看此处收藏", "Favorites in this list") : copy("收藏夹", "Favorites"))
                    .accessibilityValue(source == "favorites" || localFavorites ? copy("已开启", "On") : copy("已关闭", "Off"))
                }.padding(.horizontal)
                filters
                Divider()
                ScrollView {
                    if Self.entries.isEmpty {
                        Text(copy("家具目录无法读取。", "The furniture catalog could not be read.")).foregroundStyle(.secondary)
                    }
                    if source == "project" {
                        Text(copy("当前工程保存的 Scopia 和 Blend Swap 家具，移除最后一件后仍可再次摆放。",
                                  "Scopia and Blend Swap copies kept in this project can be placed again after removal."))
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    if source != "basic" && source != "poly" && !localSource && !Self.entries.isEmpty {
                        Text(libraryOnly
                             ? copy("选择后按需下载，放入工程后可离线使用。", "Select to download. Placed items stay with the project offline.")
                             : copy("确认放置时按需下载，已放家具随工程保存。", "Downloads on placement. Placed items stay with the project."))
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    if source == "poly" {
                        Text(copy("确认放置时按需下载。标有“含贴图”的模型包含基色图。", "Downloads on placement. Textured models include the base color image."))
                            .font(.footnote).foregroundStyle(.secondary).padding(.horizontal)
                    }
                    if items.isEmpty {
                        ContentUnavailableView {
                            Label(copy("暂无匹配的家具", "No matching furniture"), systemImage: "magnifyingglass")
                        } actions: {
                            Button(copy("查看全部", "Show all")) { filter = ""; source = ""; query = ""; localFavorites = false }
                        }
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 148), spacing: 12, alignment: .top)], spacing: 12) {
                            ForEach(items, id: \.catalogueKey) { item in
                                card(item, inventory: inventory).buttonStyle(.plain).padding(10)
                                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
                            }
                        }.padding(12)
                    }
                }
                .id([filter, source, query, String(localFavorites)])
                .background(Color(uiColor: .systemGroupedBackground))
            }
            .navigationTitle(copy("家具与陈设", "Furniture & decor"))
            .task(id: ObjectIdentifier(workspace)) {
                await workspace.refreshPickerRows()
                if !Task.isCancelled { listedOwner = ObjectIdentifier(workspace) }
            }
            .task {
                if let catalog = BuildingFurnitureCollection.bundled {
                    await BuildingAssetTransport.shared.refreshAddressesIfNeeded(for: catalog)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always),
                        prompt: copy("搜索家具、分类或来源", "Search items, categories or sources"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(copy("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button { showCredits = true } label: { Image(systemName: "info.circle") }
                        .accessibilityLabel(copy("素材来源与许可", "Sources and licenses"))
                }
            }
            .sheet(isPresented: $showCredits) {
                NavigationStack {
                    List {
                        Text(copy("预览来自原素材库，实际显示以工程渲染为准。尺寸为宽 × 深 × 高（毫米）。",
                                  "Source previews may differ from the rendered project. Sizes are width × depth × height in mm."))
                        Text("Scopia · © Space Mushrooms & Scopia Visual Interfaces Systems, s.l. · CC BY 3.0")
                        Text("Blend Swap · CC0 · Sweet Home 3D 1.9.3")
                        Text("Poly Haven · CC0")
                        ForEach(Self.entries) { model in Text(model.credits).font(.caption).textSelection(.enabled) }
                    }.navigationTitle(copy("素材来源与许可", "Sources and licenses"))
                    .toolbar { Button(copy("完成", "Done")) { showCredits = false } }
                }
            }
        }
    }
}

private extension BuildingPlanItem {
    var catalogueKey: String {
        if case .openModel(let edition) = self { return edition.assetID + "@" + edition.version }
        return key.assetID
    }
}

private struct CollectionThumbnail: View {
    let model: BuildingFurnitureCollection.Item
    let workspace: BuildingFurnitureWorkspace
    let location: BuildingCollectionInventory.Location
    let ready: Bool
    private struct Request: Equatable {
        let owner: ObjectIdentifier
        let id: String
        let version: String
        let location: BuildingCollectionInventory.Location
        let ready: Bool
    }
    @State private var loaded: (Request, UIImage)?
    var body: some View {
        let request = Request(owner: ObjectIdentifier(workspace), id: model.id, version: model.version,
                              location: location, ready: ready)
        Group {
            if let loaded, loaded.0 == request { Image(uiImage: loaded.1).resizable().scaledToFit() }
            else { Image(systemName: "cube").foregroundStyle(.secondary) }
        }
        .frame(maxWidth: .infinity).frame(height: 108)
        .accessibilityHidden(true)
        .task(id: request) {
            loaded = nil
            guard ready, let data = try? await workspace.collectionPreview(model, location: location),
                  !Task.isCancelled, let image = UIImage(data: data) else { return }
            loaded = (request, image)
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
