// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingCAD
import FloeInteriorCore

/// Keep all actions in reach on a phone, even in an iPad split view.
struct BuildingActionLabel: LabelStyle {
    let compact: Bool

    func makeBody(configuration: Configuration) -> some View {
        if compact {
            VStack(spacing: 3) {
                configuration.icon
                configuration.title.font(.caption2).lineLimit(1).minimumScaleFactor(0.75)
            }
            .frame(width: 48, height: 46)
            .contentShape(Rectangle())
        } else {
            HStack(spacing: 5) { configuration.icon; configuration.title }
                .frame(minHeight: 44).padding(.horizontal, 8)
                .contentShape(Rectangle())
        }
    }
}

/// Both canvases use plan axes. Changing the camera never changes the meaning of X and Y.
@MainActor
struct BuildingFineControls: View {
    let chinese: Bool
    let apply: (Double, Double, Double) -> Void
    let close: () -> Void
    @State private var millimetres = 10
    @State private var degrees = 15

    private func control(_ title: String, _ icon: String, _ id: String,
                         _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon)
                Text(title).font(.caption2.monospacedDigit())
            }.frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("building.adjust." + id)
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: close) {
                Image(systemName: "chevron.backward").frame(width: 44, height: 44)
            }.accessibilityLabel(chinese ? "返回家具操作" : "Back to furniture")
            Menu {
                Button { apply(0, 0, Double(degrees)) } label: {
                    Label(chinese ? "逆时针 \(degrees)°" : "Counterclockwise \(degrees)°", systemImage: "rotate.left")
                }
                Button { apply(0, 0, -Double(degrees)) } label: {
                    Label(chinese ? "顺时针 \(degrees)°" : "Clockwise \(degrees)°", systemImage: "rotate.right")
                }
                Divider()
                Picker(chinese ? "移动距离" : "Distance", selection: $millimetres) {
                    ForEach([1, 10, 50, 100], id: \.self) { Text("\($0) mm").tag($0) }
                }
                Picker(chinese ? "旋转角度" : "Rotation", selection: $degrees) {
                    ForEach([1, 5, 15, 45, 90], id: \.self) { Text("\($0)°").tag($0) }
                }
            } label: {
                VStack {
                    Text("\(millimetres) mm")
                    Text("\(degrees)° ▾")
                }.font(.caption.monospacedDigit()).frame(minWidth: 52, minHeight: 44)
            }
            .accessibilityLabel(chinese ? "移动距离与角度" : "Distance and angle")
            .accessibilityValue("\(millimetres) mm, \(degrees)°")
            GeometryReader { space in
                ScrollView(.horizontal) {
                    HStack(spacing: 4) {
                        control("−X", "arrow.left", "left") { apply(-Double(millimetres), 0, 0) }
                        control("+X", "arrow.right", "right") { apply(Double(millimetres), 0, 0) }
                        control("+Y", "arrow.up", "up") { apply(0, Double(millimetres), 0) }
                        control("−Y", "arrow.down", "down") { apply(0, -Double(millimetres), 0) }
                        if space.size.width >= 284 {
                            control("+\(degrees)°", "rotate.left", "ccw") { apply(0, 0, Double(degrees)) }
                            control("−\(degrees)°", "rotate.right", "cw") { apply(0, 0, -Double(degrees)) }
                        }
                    }
                }
            }.frame(height: 46)
        }.buttonStyle(.borderless).padding(.horizontal, 4)
    }
}

@MainActor struct BuildingRoomView: View {
    @Bindable var project: BuildingEditorProjectSession
    @Binding var storeyID: UUID?
    @Binding var selectedID: UUID?
    let active: Bool
    @Binding var overview: Bool
    @State private var scopeVersion: UInt = 0
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var phase
    @State private var scene: RoomState?
    @State private var message: String?
    @State private var adjusting = false
    @State private var introducedMove = false
    @State private var placedCopyID: UUID?
    @State private var reset = 0
    @State private var camera = CADRoomCameraControls()
    @State private var cameraOnly = false
    @State private var floorViews: [CADRoomCameraControls.Bookmark] = []
    @State private var overviewViews: [CADRoomCameraControls.Bookmark] = []
    private enum WallChoice: Hashable {
        case all(CADRoomVisibility)
        case near(CADRoomNearWall.Style)
    }
    @State private var nearStyle: CADRoomNearWall.Style?
    @State private var wallMode = CADRoomVisibility.automatic
    @State private var ceilingMode = CADRoomVisibility.automatic
    @State private var inspector: BuildingFurniturePrompt?
    @State private var deletion: BuildingFurniturePrompt?
    @State private var confirmingRemoval = false
    @State private var copying: BuildingFurnitureSelection?
    @State private var target: SIMD2<Double>?
    @State private var pending: UUID?
    @State private var advanced = false
    private struct BackupWindow: Identifiable { let id: UUID }
    @State private var backupWindow: BackupWindow?
    @State private var conversion: BuildingCornerPreview?

    private func preview(_ mode: CADBuildingCornerCopy.Mode) {
        placedCopyID = nil
        do {
            conversion = try project.cornerPreview(mode)
            if conversion == nil {
                message = mode == .join
                    ? t("没有可更新的墙角。请在二维平面检查墙端，缝隙不会自动补齐。",
                        "No wall corners to update. Check wall ends in 2D Plan. Gaps won’t close automatically.")
                    : t("当前工程无需这项转换。", "No changes needed for this project.")
            }
        } catch {
            message = t("无法预览墙体转换，未生成副本。请先另存当前工程，再检查墙体。", "Could not preview the wall conversion. No copy was created. Save the current project separately before checking the walls.")
        }
    }

    private struct RoomState {
        let mount: UUID
        let snapshot: BuildingWallSnapshot
        let floor: UUID
        let items: [CADRoomItem]
        let picks: [UUID: BuildingFurnitureSelection]
        let policy: BuildingRoomPolicy
    }

    private var zh: Bool { locale.language.languageCode?.identifier == "zh" }
    private func t(_ a: String, _ b: String) -> String { zh ? a : b }
    private var selected: BuildingFurnitureSelection? { selectedID.flatMap { scene?.picks[$0] } }
    private var busy: Bool { project.busy || project.furniture?.busy == true || pending != nil }

    private func dropPrompts() {
        deletion = nil
        confirmingRemoval = false
        inspector = nil
    }

    private func permits(_ prompt: BuildingFurniturePrompt, currentPrompt: BuildingFurniturePrompt?) -> Bool {
        guard let scene, current(scene), copying == nil, selectedID == prompt.selection.id,
              scene.picks[prompt.selection.id]?.item == prompt.selection.item else { return false }
        return prompt.permits(currentPrompt, in: project, on: storeyID)
    }

    private func refresh() {
        guard active, !project.closed, !project.busy, pending == nil else { return }
        copying = nil
        target = nil
        do {
            let snapshot = try project.wallSnapshot()
            let building = try project.cad.building()
            guard let floor = snapshot.storeys.first(where: { $0.id == storeyID }) ?? snapshot.storeys.first else {
                throw BuildingEditorProjectError.staleBuilding
            }
            let policy = try project.roomPolicy(floor: floor.id, snapshot: snapshot, building: building)
            var picks = [UUID: BuildingFurnitureSelection]()
            var items = [CADRoomItem]()
            for (n, item) in project.cad.manifest.furniture.enumerated() {
                let rendered = item.roomItem(on: floor.id, in: building, snapshot: snapshot)
                if rendered.selectable {
                    guard picks[item.instanceID] == nil else { throw BuildingEditorProjectError.staleBuilding }
                    picks[item.instanceID] = .init(item: item, number: n + 1, floor: floor.id,
                        snapshot: snapshot, mount: project.mountID, preferredWall: nil)
                }
                items.append(rendered)
            }
            // Pair every panel with its occurrence so that room filtering
            // removes source geometry and never exposes a single draggable board.
            for cabinet in project.cad.manifest.cabinets {
                guard let pose = cabinet.placement else { continue }
                items.append(CADRoomItem(id: cabinet.cabinetID, sources: cabinet.panelBindings.map(\.bodyID),
                                         occurrences: cabinet.panelBindings.map(\.instanceID),
                                         selectable: false, storeyID: pose.storeyID))
            }
            if snapshot.storeys.count < 2 { overview = false }
            storeyID = floor.id
            if let selectedID, picks[selectedID] == nil { self.selectedID = nil }
            scene = .init(mount: project.mountID, snapshot: snapshot, floor: floor.id,
                          items: items, picks: picks, policy: policy)
        } catch {
            scene = nil
            message = t("无法核对当前楼层，请返回平面检查。", "Check this floor in the plan.")
        }
    }

    private func current(_ state: RoomState) -> Bool {
        active && !overview && !busy && !project.closed && state.mount == project.mountID && phase == .active
            && state.floor == storeyID && state.snapshot.changeCount == project.nativeDocument.buildingChangeCount
            && state.snapshot.wallRevision == project.state.wallRevision
    }

    private func report(_ error: Error) {
        if let problem = error as? BuildingPlanEdit.Problem { message = problem.message(chinese: zh) }
        else if let problem = error as? CabinetPositionError { message = problem.localizedDescription }
        else if error is BuildingRoomTopology.Issue { message = t("家具超过房间净高。","This item is taller than the clear height.") }
        else if let conflict = error as? BuildingRoomClearance.Conflict { message = conflict.message(zh) }
        else if let problem = error as? BuildingFurnitureMove.Problem { message = problem.message(zh) }
        else { message = t("未更改，请重新选择家具。", "No change. Select the item again.") }
    }

    private func respond(_ event: CADBuildingRoomViewport.Event, in state: RoomState) -> SIMD2<Double>? {
        guard current(state) else { return nil }
        placedCopyID = nil
        do {
            switch event {
            case .select(let id):
                selectedID = id
                message = nil
            case .cancel:
                message = nil
                target = nil
            case .copyTarget(let point):
                target = nil
                guard let original = copying, original.id == selectedID,
                      let move = original.planMove(center: [point.x,point.y], yaw: original.item.placementInput.pose.yawDegrees)
                else { throw BuildingEditorProjectError.staleBuilding }
                _ = try state.policy.resolve(move, for: original, copying: true)
                message = nil
                target = point
            case .preview(let id, let delta), .finish(let id, let delta):
                guard copying == nil, let item = state.picks[id], selectedID == id else { return nil }
                let (offset, edit, snapped) = try state.policy.drag(item, delta: delta)
                if case .finish = event {
                    try project.applyFurnitureMove(edit, selection: item)
                    introducedMove = true
                    refresh()
                    message = snapped ? t("已贴墙 · 0 mm", "Against wall · 0 mm") : nil
                } else {
                    if offset.x != 0 || offset.y != 0 { introducedMove = true }
                    let delta = String(format: "ΔX %+.0f   ΔY %+.0f mm", offset.x, offset.y)
                    message = snapped ? t("贴墙 · ", "Snap · ") + delta : delta
                }
                return offset
            }
        } catch { report(error) }
        return nil
    }

    private func adjust(_ item: BuildingFurnitureSelection, x: Double, y: Double, turn: Double) {
        guard let scene, current(scene), item.id == selectedID, copying == nil,
              item.isCurrent(in: project, on: storeyID) else { return }
        placedCopyID = nil
        guard !cameraOnly, inspector == nil, !confirmingRemoval, !advanced else { return }
        do {
            let edit = try item.adjusted(x: x, y: y, turn: turn)
            try project.applyFurnitureMove(edit, selection: item)
            refresh()
            message = nil
        }
        catch { report(error) }
    }

    private func history(_ undo: Bool) {
        placedCopyID = nil
        guard let scene, current(scene), copying == nil else { return }
        let s = scene.snapshot
        Task { @MainActor in
            do {
                try await project.checkedPlanHistory(undo: undo, expectedChangeCount: s.changeCount,
                    expectedWallRevision: s.wallRevision, active: { current(scene) && copying == nil })
                message = nil
                refresh()
            } catch {
                if active, scene.mount == project.mountID, scene.floor == storeyID { report(error) }
            }
        }
    }

    private func cancelCopy() {
        placedCopyID = nil
        if let pending { project.furniture?.cancelPlan(pending) }
        pending = nil
        copying = nil
        target = nil
        message = nil
    }

    private func confirmCopy() {
        guard let state = scene, current(state), let original = copying, original.id == selectedID,
              original.isCurrent(in: project, on: storeyID), let workspace = project.furniture,
              let target, let edit = original.planMove(center: [target.x,target.y],
                  yaw: original.item.placementInput.pose.yawDegrees) else { return }
        do {
            let binding = try state.policy.resolve(edit, for: original, copying: true)
            let id = UUID()
            let input = original.item.placementInput
            pending = id
            workspace.confirmPlan(.duplicate(input, original.item.actualDimensionsMM), id: id,
                pose: binding.placementInput.pose, room: input.roomID, chinese: zh) {
                guard active, pending == id, phase == .active, project.furniture === workspace,
                      project.mountID == state.mount, storeyID == state.floor, selectedID == original.id,
                      project.cad.manifest.furniture.contains(original.item),
                      try project.wallSnapshot() == state.snapshot else { throw BuildingEditorProjectError.staleBuilding }
            }
            Task { @MainActor in
                await workspace.waitForIdle()
                guard active, pending == id, project.mountID == state.mount, project.furniture === workspace else { return }
                let complete = workspace.completedPlacementID == id
                cancelCopy()
                if complete { selectedID = id }
                else { message = workspace.roomConflict?.message(zh) ?? t("未复制，请核对工程素材。", "Check the project assets and try again.") }
                refresh()
                if complete, message == nil, let updated = scene, current(updated),
                   updated.mount == state.mount, updated.floor == state.floor,
                   selectedID == id, state.picks[id] == nil, updated.picks[id] != nil,
                   updated.picks[original.id] != nil {
                    placedCopyID = id
                }
            }
        } catch { report(error) }
    }

    var body: some View {
        VStack(spacing: 0) {
            actions
            if let scene {
                let presentedReset = reset
                let presentedScope = scopeVersion
                let presentedWalls = wallChoice.wrappedValue
                let presentedCeiling = ceilingMode
                CADBuildingRoomViewport(document: project.nativeDocument, generation: scene.snapshot.changeCount,
                    revision: scene.snapshot.wallRevision, palette: project.viewportFinishes, items: scene.items,
                    selected: selectedID, reset: reset, wallMode: wallMode, ceilingMode: ceilingMode,
                    nearWall: nearStyle.map { CADRoomNearWall(storeyID: scene.floor, style: $0) },
                    acceptsTouches: active && !busy && phase == .active && inspector == nil && !advanced && !confirmingRemoval && conversion == nil && backupWindow == nil,
                    copyFloor: copying?.item.placementInput.pose.floorElevationMM, copyTarget: target,
                    scope: overview ? .overview : .editing(scene.floor), camera: camera,
                    cameraOnly: cameraOnly || project.nativeDocument.isReadOnly) {
                        // A Fit tap can precede the representable update.
                        guard !overview, !cameraOnly, !project.nativeDocument.isReadOnly, presentedScope == scopeVersion, presentedReset == reset,
                              presentedWalls == wallChoice.wrappedValue,
                              presentedCeiling == ceilingMode else { return nil }
                        return respond($0, in: scene)
                    }
                    .id(scene.mount)
                    .allowsHitTesting(!busy && phase == .active)
                    .overlay(alignment: .top) {
                        if let message {
                            Text(message).font(.callout).padding(10).background(.regularMaterial, in: Capsule())
                                .padding(6).allowsHitTesting(false)
                        } else if copying != nil, pending == nil {
                            notice(target == nil
                                ? t("轻点可见的空地", "Tap a clear spot on the floor")
                                : t("位置已选，尚未复制", "Position selected. Copy not placed yet."))
                                .accessibilityIdentifier("building.room.copyStatus")
                        } else if let id = placedCopyID, selectedID == id,
                                  let item = scene.picks[id], current(scene), copying == nil {
                            notice(t("已放置副本 #\(item.number)", "Placed copy #\(item.number)"))
                                .accessibilityIdentifier("building.room.copyReceipt")
                                .task(id: id) {
                                    try? await Task.sleep(for: .seconds(5))
                                    if !Task.isCancelled, placedCopyID == id { placedCopyID = nil }
                                }
                        } else if active, adjusting, let item = selected, !overview, !cameraOnly, copying == nil {
                            let pose = item.item.placementInput.pose
                            notice(t("按平面坐标", "Plan axes") + String(format: " · X %.1f  Y %.1f mm  %.1f°",
                                      pose.planXMM, pose.planYMM, pose.yawDegrees))
                        } else if active, !overview, !cameraOnly, !introducedMove, copying == nil, !scene.picks.isEmpty,
                                  !project.nativeDocument.isReadOnly,
                                  !busy, inspector == nil, !advanced, !confirmingRemoval,
                                  conversion == nil, backupWindow == nil {
                            notice(t("拖家具移动，松手生效。拖空白处转视角。",
                                     "Drag furniture and release to move it. Drag empty space to orbit."))
                                .accessibilityIdentifier("building.room.gestures")
                        }
                    }
            } else {
                ContentUnavailableView(message ?? t("正在读取模型", "Opening model"), systemImage: "cube")
            }
            bottom.frame(height: 58)
        }
        .task(id: project.mountID) {
            clearViews()
            dropPrompts(); overview = false; refresh()
        }
        .onChange(of: overview) { _, _ in overviewViews.removeAll() }
        .onChange(of: active) { _, visible in
            scopeVersion &+= 1
            dropPrompts()
            if visible { refresh() } else { overview = false; nearStyle = nil; cancelCopy() }
        }
        .onChange(of: storeyID) { old, next in
            if old != nil, old != next { clearViews(); scopeVersion &+= 1; dropPrompts(); overview = false; placedCopyID = nil; nearStyle = nil; reset += 1; refresh() }
        }
        .onChange(of: project.nativeDocument.buildingChangeCount) { _,_ in refresh() }
        .onChange(of: selectedID) { _, id in
            adjusting = false
            if deletion?.selection.id != id { deletion = nil; confirmingRemoval = false }
            if inspector?.selection.id != id { inspector = nil }
            if placedCopyID != id { placedCopyID = nil }
        }
        .onChange(of: confirmingRemoval) { _, open in if !open { deletion = nil } }
        .onChange(of: ceilingMode) { _, _ in placedCopyID = nil }
        .onChange(of: project.state.wallRevision) { _,_ in refresh() }
        .onChange(of: project.busy) { _,busy in if !busy { refresh() } }
        .onChange(of: phase) { _,value in if value != .active { cancelCopy() } }
        .onDisappear { overview = false; nearStyle = nil; cancelCopy() }
        .sheet(item: $inspector) { prompt in
            BuildingFurnitureInspector(project: project, selection: prompt.selection, completed: refresh,
                                       canCommit: { permits(prompt, currentPrompt: inspector) })
        }
        .sheet(item: $backupWindow) { window in
            BuildingRecoveryCopiesSheet(project: project, mount: window.id, chinese: zh)
        }
        .sheet(item: $conversion) { value in
            BuildingCornerSheet(project: project, preview: value, chinese: zh)
        }
        .sheet(isPresented: $advanced) {
            NavigationStack {
                BuildingDeliveryPanel(project: project, previewFile: nil)
                    .navigationTitle(t("导出独立 CAD 副本", "Export a CAD copy"))
                    .toolbar { Button(t("完成", "Done")) { advanced = false } }
            }
        }
        .confirmationDialog(t("移除这件家具？", "Remove this item?"), isPresented: $confirmingRemoval,
                            presenting: deletion) { prompt in
                Button(t("移除", "Remove"), role: .destructive) {
                    guard permits(prompt, currentPrompt: deletion) else { return }
                    deletion = nil
                    do { try project.removeFurniture(selection: prompt.selection); selectedID = nil; message = nil; refresh() }
                    catch { report(error) }
                }
            }
    }

    private var wallChoice: Binding<WallChoice> {
        Binding(get: { nearStyle.map(WallChoice.near) ?? .all(wallMode) }, set: { choice in
            guard copying == nil, !busy else { return }
            target = nil
            placedCopyID = nil
            switch choice {
            case .all(let mode):
                wallMode = mode
                nearStyle = nil
            case .near(let style):
                nearStyle = style
            }
        })
    }

    private var wallPicker: some View {
        Picker(t("墙体与门窗", "Walls and openings"), selection: wallChoice) {
            Text(t("自动", "Automatic")).tag(WallChoice.all(.automatic))
            Text(t("仅近墙半透明", "Fade nearest wall")).tag(WallChoice.near(.fade))
            Text(t("仅隐藏近墙", "Hide nearest wall")).tag(WallChoice.near(.hide))
            Text(t("完整", "Solid")).tag(WallChoice.all(.solid))
            Text(t("半透明", "Translucent")).tag(WallChoice.all(.translucent))
            Text(t("隐藏", "Hidden")).tag(WallChoice.all(.hidden))
        }.pickerStyle(.menu)
    }

    private func visibility(_ title: String, _ value: Binding<CADRoomVisibility>) -> some View {
        Picker(title, selection: value) {
            Text(t("自动","Automatic")).tag(CADRoomVisibility.automatic)
            Text(t("完整","Solid")).tag(CADRoomVisibility.solid)
            Text(t("半透明","Translucent")).tag(CADRoomVisibility.translucent)
            Text(t("隐藏","Hidden")).tag(CADRoomVisibility.hidden)
        }.pickerStyle(.menu)
    }

    @ViewBuilder private var visibilityIcon: some View {
        if let nearStyle {
            VStack(spacing: 0) {
                Image(systemName: nearStyle == .hide ? "eye.slash" : "circle.lefthalf.filled")
                    .font(.system(size: 16, weight: .medium))
                    .frame(height: 20)
                Text(t("近墙", "Near"))
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1).minimumScaleFactor(0.65)
                    .frame(height: 18)
            }
        } else {
            Image(systemName: wallMode == .hidden ? "eye.slash" : "eye")
        }
    }

    private var visibilityValue: String {
        func name(_ mode: CADRoomVisibility) -> String {
            switch mode {
            case .automatic: return t("自动", "Automatic")
            case .solid: return t("完整", "Solid")
            case .translucent: return t("半透明", "Translucent")
            case .hidden: return t("隐藏", "Hidden")
            }
        }
        let walls: String
        if let nearStyle {
            walls = nearStyle == .hide ? t("仅隐藏近墙", "Hide nearest wall") : t("仅近墙半透明", "Fade nearest wall")
        } else {
            walls = t("全部墙体", "All walls, ") + name(wallMode)
        }
        let ceiling = name(ceilingMode)
        let value = t("\(walls)，顶面与吊顶\(ceiling)", "\(walls). Ceilings, \(ceiling)")
        guard let scene, scene.snapshot.storeys.count > 1 else { return value }
        let floorTitle = scene.snapshot.storeys.first { $0.id == scene.floor }?.name ?? ""
        return (overview ? t("全楼预览，", "All floors preview. ") : t("当前楼层 \(floorTitle)，", "Current floor \(floorTitle). ")) + value
    }

    private func setOverview(_ show: Bool) {
        guard show != overview, active, !busy, copying == nil, inspector == nil,
              !confirmingRemoval, !advanced, conversion == nil, backupWindow == nil else { return }
        scopeVersion &+= 1
        dropPrompts()
        message = nil
        target = nil
        placedCopyID = nil
        overview = show
    }

    private func clearViews() {
        floorViews.removeAll()
        overviewViews.removeAll()
        cameraOnly = false
    }

    private var lastView: CADRoomCameraControls.Bookmark? {
        overview ? overviewViews.last : floorViews.last
    }

    private func changeCamera(_ shot: CADRoomCameraControls.Shot) {
        guard let scene, scene.floor == storeyID, scene.mount == project.mountID,
              active, !busy, phase == .active, !project.closed,
              scene.snapshot.wallRevision == project.state.wallRevision else { return }
        guard let previous = camera.change(shot, in: overview ? .overview : .editing(scene.floor),
                generation: scene.snapshot.changeCount, revision: scene.snapshot.wallRevision) else {
            if case .interior = shot {
                message = t("请先建好房间，并留出观察位置。", "Create a room with space for an indoor view.")
            } else {
                message = t("暂时无法切换视角，请重新选择。", "View unavailable. Select again.")
            }
            return
        }
        // Invalidate an in-flight drag and any floor point from the old ray.
        scopeVersion &+= 1
        target = nil
        placedCopyID = nil
        message = nil
        if case .fit = shot { nearStyle = nil }
        var history = overview ? overviewViews : floorViews
        if case .restore = shot {
            _ = history.popLast()
        } else if previous.changed {
            history.append(previous)
            if history.count > 8 { history.removeFirst() }
        }
        if overview { overviewViews = history } else { floorViews = history }
    }

    private var orbitButton: some View {
        let title = t("只转镜头", "Camera only")
        return Button {
            guard !overview, !busy, copying == nil else { return }
            scopeVersion &+= 1
            target = nil
            message = nil
            placedCopyID = nil
            cameraOnly.toggle()
        } label: {
            Label(title, systemImage: cameraOnly ? "lock.fill" : "lock.open")
                .frame(minWidth: 44, minHeight: 44)
                .background(cameraOnly ? Color.accentColor.opacity(0.16) : .clear, in: Capsule())
        }
        .accessibilityLabel(title)
        .accessibilityValue(cameraOnly ? t("已开启", "On") : t("已关闭", "Off"))
        .accessibilityHint(t("切换单指拖动家具或只转镜头。", "Switch between moving furniture and orbiting anywhere."))
        .accessibilityIdentifier("building.room.cameraOnly")
        .disabled(overview || copying != nil || project.nativeDocument.isReadOnly)
        .help(title)
    }

    private func shotButton(_ title: String, _ image: String, _ id: String,
                            _ shot: CADRoomCameraControls.Shot?) -> some View {
        Button { if let shot { changeCamera(shot) } } label: {
            Label(title, systemImage: image).frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityLabel(title)
        .accessibilityIdentifier("building.room." + id)
        .help(title)
        .disabled(shot == nil || scene == nil)
    }

    @ViewBuilder private var viewpoints: some View {
        shotButton(t("上一视角", "Previous view"), "arrow.uturn.backward.circle", "previousView",
                   lastView.map { .restore($0) })
        shotButton(t("正俯视", "Top view"), "square.grid.2x2", "top", .top)
        shotButton(t("斜视", "Angled view"), "cube", "oblique", .oblique)
        if !overview {
            shotButton(t("室内视角", "Indoor view"), "eye", "interior", .interior(selectedID))
            shotButton(t("聚焦选中家具", "Frame selected furniture"), "scope", "focus",
                       selected.map { .focus($0.id) })
        }
    }

    private var actions: some View {
        GeometryReader { bounds in
            cameraBar(width: bounds.size.width)
        }.frame(height: 46)
    }

    private func cameraBar(width: CGFloat) -> some View {
        HStack(spacing: width >= 364 ? 3 : 0) {
            Button { history(true) } label: { Image(systemName: "arrow.uturn.backward").frame(width: 44,height: 44) }
                .accessibilityLabel(t("撤销", "Undo")).accessibilityIdentifier("building.room.undo").disabled(overview || !project.canUndoWallChange || copying != nil)
            Button { history(false) } label: { Image(systemName: "arrow.uturn.forward").frame(width: 44,height: 44) }
                .accessibilityLabel(t("重做", "Redo")).accessibilityIdentifier("building.room.redo").disabled(overview || !project.canRedoWallChange || copying != nil)
            Spacer(minLength: 0)
            if width >= 540 {
                viewpoints.labelStyle(.iconOnly)
            } else {
                Menu {
                    viewpoints
                    if width < 316, !overview { orbitButton }
                } label: {
                    Image(systemName: cameraOnly && !overview ? "lock.fill" : "camera")
                        .frame(width: 44, height: 44)
                }
                .accessibilityLabel(t("切换视角", "Camera views"))
                .accessibilityIdentifier("building.room.views")
            }
            shotButton(t("复位视角","Fit view"), "viewfinder", "fit", .fit).labelStyle(.iconOnly)
            if width >= 316, !overview {
                if width >= 700 {
                    ViewThatFits(in: .horizontal) {
                        orbitButton.fixedSize()
                        orbitButton.labelStyle(.iconOnly)
                    }
                } else { orbitButton.labelStyle(.iconOnly) }
            }
            Spacer(minLength: 0)
            Menu {
                if let scene, scene.snapshot.storeys.count > 1 {
                    Toggle(isOn: Binding(get: { overview }, set: { setOverview($0) })) {
                        Label(t("全楼预览（只看）", "Preview all floors (view only)"), systemImage: "building.2")
                    }
                    .accessibilityIdentifier("building.room.overview")
                    Divider()
                }
                wallPicker
                visibility(t("顶面与吊顶","Ceilings"), $ceilingMode)
            } label: {
                visibilityIcon.frame(width: 44, height: 44)
            }.accessibilityLabel(t("墙体和顶面显示","Wall and ceiling visibility"))
                .accessibilityValue(Text(verbatim: visibilityValue))
                .disabled(copying != nil)
            Menu {
                if let scene {
                    ForEach(scene.picks.values.sorted(by: { $0.number < $1.number })) { item in
                        Button("#\(item.number) · \(BuildingRoomOutline.mm(item.item.actualDimensionsMM.widthMM)) × \(BuildingRoomOutline.mm(item.item.actualDimensionsMM.depthMM)) mm") {
                            placedCopyID = nil
                            selectedID = item.id
                            message = nil
                        }
                    }
                }
                Button(t("工程备份与副本…","Backups & Copies…")) { placedCopyID = nil; backupWindow = BackupWindow(id: project.mountID) }
                    .accessibilityIdentifier("building.backups.open")
                Button(t("更新墙角…","Update wall corners…")) { preview(.join) }
                    .accessibilityIdentifier("building.corners.review")
                Button(t("另存旧版副本…","Save a previous-version copy…")) { preview(.previousVersion) }
                    .accessibilityIdentifier("building.corners.previous")
                Button(t("高级 · 导出独立 CAD 副本","Advanced · Export a CAD copy")) { placedCopyID = nil; advanced = true }
            } label: { Image(systemName: "ellipsis.circle").frame(width: 44,height: 44) }
            .accessibilityLabel(t("更多操作", "More actions"))
            .accessibilityIdentifier("building.room.more")
            .disabled(overview || copying != nil)
        }.padding(.horizontal, 4).disabled(busy)
    }

    private func notice(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 12).padding(.top, 6)
            .allowsHitTesting(false)
    }

    private func copyLabel(_ title: String, icon: String) -> some View {
        ViewThatFits {
            Text(title).fixedSize()
            Image(systemName: icon).font(.system(size: 22)).accessibilityHidden(true)
        }
        .frame(minWidth: 44, minHeight: 44)
    }

    @ViewBuilder private var bottom: some View {
        if overview {
            HStack {
                Text(t("全楼预览", "All floors")).font(.footnote).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Button { setOverview(false) } label: {
                    Label(t("返回本层", "Back to floor"), systemImage: "square.stack.3d.up")
                        .frame(minHeight: 44)
                }
                .accessibilityIdentifier("building.room.backToFloor")
                .disabled(busy)
            }.padding(.horizontal, 12)
        } else if copying != nil {
            let cancel = t("取消", "Cancel")
            let place = t("放置副本", "Place copy")
            HStack(spacing: 8) {
                Button(role: .cancel, action: cancelCopy) { copyLabel(cancel, icon: "xmark") }
                    .accessibilityLabel(Text(cancel))
                Spacer(minLength: 0)
                if pending != nil { ProgressView().accessibilityLabel(t("正在复制", "Copying")) }
                Spacer(minLength: 0)
                Button(action: confirmCopy) { copyLabel(place, icon: "plus.square.on.square") }
                    .buttonStyle(.borderedProminent).disabled(target == nil || busy)
                    .accessibilityLabel(Text(place))
                    .accessibilityIdentifier("building.room.placeCopy")
            }.padding(.horizontal, 12)
        } else if cameraOnly || project.nativeDocument.isReadOnly {
            HStack(spacing: 8) {
                let hint = t("拖动任意位置转动镜头，双指平移或缩放。", "Drag anywhere to look around. Use two fingers to pan or zoom.")
                ViewThatFits {
                    Text(hint).font(.footnote).fixedSize(horizontal: false, vertical: true)
                    Text(t("只转镜头", "Camera only")).font(.footnote).lineLimit(1)
                }
                .foregroundStyle(.secondary)
                .accessibilityLabel(hint)
                if cameraOnly && !project.nativeDocument.isReadOnly {
                    let edit = t("恢复编辑", "Edit")
                    Button {
                        cameraOnly = false
                        scopeVersion &+= 1
                    } label: { copyLabel(edit, icon: "lock.open") }
                    .accessibilityLabel(edit)
                    .layoutPriority(1).disabled(busy)
                    .accessibilityIdentifier("building.room.edit")
                }
            }.padding(.horizontal, 8)
        } else if let item = selected {
            if adjusting {
                BuildingFineControls(chinese: zh, apply: { x, y, angle in
                    adjust(item, x: x, y: y, turn: angle)
                }, close: { adjusting = false; message = nil })
                .disabled(busy || project.nativeDocument.isReadOnly)
            } else {
                GeometryReader { geometry in
                    let compact = geometry.size.width < 680
                    ScrollView(.horizontal) {
                        HStack(spacing: compact ? 1 : 8) {
                            Button { selectedID = nil; message = nil } label: { VStack(spacing: 3) {
                                    Image(systemName: "xmark")
                                    Text("#\(item.number)").monospacedDigit().font(.caption2)
                                }.frame(minWidth: 44, minHeight: 44) }
                                .accessibilityLabel(t("取消选中", "Deselect"))
                            Button { adjusting = true; message = nil; placedCopyID = nil } label: {
                                Label(t("微调", "Nudge"), systemImage: "move.3d")
                            }.accessibilityIdentifier("building.room.adjust")
                            Button { adjust(item, x: 0, y: 0, turn: 90) } label: { Label("90°", systemImage: "rotate.left") }
                            Button { placedCopyID = nil; inspector = .init(selection: item) } label: { Label(compact ? t("定位", "Place") : t("贴墙与定位","Wall & position"), systemImage: "ruler") }
                                .accessibilityLabel(t("贴墙与定位", "Wall & position"))
                            Button { placedCopyID = nil; copying = item; target = nil; message = nil } label: {
                                Label(t("复制","Copy"), systemImage: "plus.square.on.square")
                            }.accessibilityIdentifier("building.room.copy")
                            Button(role: .destructive) { placedCopyID = nil; deletion = .init(selection: item); confirmingRemoval = true } label: { Label(t("移除","Remove"), systemImage: "trash") }
                        }
                        .labelStyle(BuildingActionLabel(compact: compact))
                        .buttonStyle(.borderless)
                        .frame(minWidth: geometry.size.width, minHeight: 54)
                    }
                }.disabled(busy || project.nativeDocument.isReadOnly)
            }
        } else if message == nil, !busy, let scene {
            let hasTip = !introducedMove && !project.nativeDocument.isReadOnly && !scene.picks.isEmpty
            Text(hasTip ? t("双指平移或缩放。", "Use two fingers to pan or zoom.")
                 : t("拖空白处转视角，双指平移或缩放。", "Drag empty space to orbit. Pinch to zoom or pan with two fingers."))
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center).padding(.horizontal)
        }
    }
}
#endif
