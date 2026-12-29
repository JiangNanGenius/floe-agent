// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingUI
import FloeBuildingWorkspace
import FloeBuildingCAD
import FloeInteriorCore

struct BuildingCabinetTarget: Identifiable {
    let id = UUID()
    let mount: UUID
    let snapshot: BuildingWallSnapshot
    let level: CADBuildingStorey
    let rooms: [CADBuildingElement]
    let selected: UUID?
    var designInput: BuildingWorkbenchCheckpoint?
    var levels: [CADBuildingStorey] = []

    static func design(_ request: BuildingWorkbenchCheckpoint, mount: UUID, snapshot: BuildingWallSnapshot,
                       model: CADBuildingDocument, preferred: UUID?) -> Self? {
        let rooms = model.elements.filter { item in
            item.kind == .space && model.storeys.contains { $0.id == item.storeyID }
        }
        guard let first = rooms.first(where: { $0.id == preferred }) ?? rooms.first,
              let level = model.storeys.first(where: { $0.id == first.storeyID }) else { return nil }
        return .init(mount: mount, snapshot: snapshot, level: level, rooms: rooms, selected: first.id,
                     designInput: request, levels: model.storeys)
    }
}

// Sheet-local geometry. Never read meshes or rebuild the board schedule on
// each finger sample. The commit still validates against the live document.
struct CabinetRoomPreview {
    typealias Pose = FloeBuildingCADCabinetPlacement
    typealias Part = BuildingRoomClearance.Part
    let model: CADBuildingDocument
    let policy: BuildingRoomPolicy
    let assembly: CabinetAssembly
    let source: FloeBuildingCADCabinetBinding?
    let obstacles: [Part]

    @MainActor init(project: BuildingEditorProjectSession, target: BuildingCabinetTarget,
                    recipe: CabinetRecipe, floor: UUID) throws {
        guard project.mountID == target.mount, !project.closed, !project.busy,
              try project.wallSnapshot() == target.snapshot,
              let building = try project.nativeDocument.building() else { throw BuildingEditorProjectError.staleBuilding }
        let prior = project.cad.manifest.cabinet(id: recipe.id)
        if let prior, !recipe.preservesPanelLayout(of: prior.recipe) { throw CabinetPositionError.missingDesign }
        model = building
        source = prior
        assembly = try CabinetBuilder.build(recipe)
        let rules = try project.roomPolicy(floor: floor, snapshot: target.snapshot, building: building,
                                           excludingCabinet: recipe.id)
        policy = rules
        obstacles = rules.cabinetObstacles
    }

    struct Result {
        let parts: [Part]
        let destinationError: Error?
        let pathError: Error?
        var issue: Error? { destinationError ?? pathError }
    }

    func evaluate(_ pose: Pose) throws -> Result {
        let corners = try pose.panelCorners(assembly)
        let parts = try BuildingRoomClearance.parts(corners.flatMap { $0 })
        do {
            try policy.validateCabinet(pose, corners: corners, in: model)
        } catch { return .init(parts: parts, destinationError: error, pathError: nil) }
        do {
            if let source, let prior = source.placement {
                if source.recipe != assembly.recipe, prior.roomID != pose.roomID || prior.storeyID != pose.storeyID {
                    throw BuildingRoomClearance.Conflict.crossing
                }
                try policy.validateCabinet(pose, corners: corners, in: model, from: source)
            }
            return .init(parts: parts, destinationError: nil, pathError: nil)
        } catch { return .init(parts: parts, destinationError: nil, pathError: error) }
    }

    static func projection(_ room: CADBuildingElement, size: CGSize) -> WallPlanProjection {
        let width = abs(room.b[0] - room.a[0]), depth = abs(room.b[1] - room.a[1])
        return .init(size: size, centre: [(room.a[0]+room.b[0])/2, (room.a[1]+room.b[1])/2],
                     mmPerPoint: max(0.01, width / max(1, size.width-36), depth / max(1, size.height-36)))
    }

    // Use the entire rotated board set including projecting fronts.
    static func aligned(_ pose: Pose, parts: [Part], room: CADBuildingElement,
                        axis: Int, high: Bool) -> Double? {
        guard axis == 0 || axis == 1 else { return nil }
        let values = parts.flatMap { $0.points.map { $0[axis] } }
        guard let edge = high ? values.max() : values.min() else { return nil }
        let side = high ? max(room.a[axis],room.b[axis]) : min(room.a[axis],room.b[axis])
        return (axis == 0 ? pose.xMM : pose.yMM) + (side - edge)
    }
}

struct CabinetPositionNumbers {
    let x, y, lift, yaw: Double

    init?(_ x: String, _ y: String, _ lift: String, _ yaw: String, locale: Locale) {
        func number(_ text: String) -> Double? {
            try? BuildingNumericInput.parse(text, decimalSeparator: locale.decimalSeparator ?? ".")
        }
        guard let x = number(x), let y = number(y), let lift = number(lift), let yaw = number(yaw),
              lift >= 0, [x, y, lift, yaw].allSatisfy({ abs($0) <= 1e9 }) else { return nil }
        self.x = x
        self.y = y
        self.lift = lift
        self.yaw = yaw
    }
}

@MainActor struct BuildingCabinetPlacementSheet: View {
    @Environment(\.locale) private var locale
    let project: BuildingEditorProjectSession
    let target: BuildingCabinetTarget
    let chinese: Bool
    @Environment(\.dismiss) private var dismiss
    @State private var input: BuildingWorkbenchCheckpoint?
    @State private var useDraft = false
    @State private var selected: UUID?
    @State private var x = ""
    @State private var y = ""
    @State private var lift = "0"
    @State private var yaw = "0"
    @State private var message: String?
    @State private var scene: CabinetRoomPreview?
    @FocusState private var editing: String?
    @State private var saving = false
    @State private var submitted = false
    @State private var transfer: CabinetReinstallation?
    @State private var confirmed: CabinetReinstallation?

    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private var existing: FloeBuildingCADCabinetBinding? {
        input.flatMap { project.state.native.cabinet(id: $0.cabinetRecipe.id) }
    }
    private var room: CADBuildingElement? { target.rooms.first { $0.id == selected } }
    private var level: CADBuildingStorey {
        target.levels.first { $0.id == room?.storeyID } ?? target.level
    }
    private func roomTitle(_ item: CADBuildingElement) -> String {
        guard target.levels.count > 1, let floor = target.levels.first(where: { $0.id == item.storeyID }) else { return item.name }
        return floor.name + " · " + item.name
    }
    private var chosen: BuildingWorkbenchCheckpoint? {
        guard var value = input else { return nil }
        if !useDraft, let existing {
            value.cabinetRecipe = existing.recipe
            value.cabinetNotes = project.state.native.sheet(cabinetID: existing.cabinetID)?.manualNotes ?? value.cabinetNotes
        }
        return value
    }

    private func select(_ item: CADBuildingElement) {
        selected = item.id
        if let pose = existing?.placement, pose.roomID == item.id, pose.storeyID == item.storeyID {
            x = String(pose.xMM)
            y = String(pose.yMM)
        } else {
            x = String((item.a[0] + item.b[0]) / 2)
            y = String((item.a[1] + item.b[1]) / 2)
        }
        prepare()
    }

    private func prepare() {
        message = nil
        scene = nil
        guard let recipe = chosen?.cabinetRecipe, let room else { return }
        do {
            scene = try CabinetRoomPreview(project: project, target: target, recipe: recipe, floor: room.storeyID)
        } catch {
            message = t("请检查柜体方案和房间是否有效，关闭后重新定位。", "Check the design and room, then reopen positioning.")
        }
    }

    private var stale: Bool {
        let s = target.snapshot
        return project.closed || project.mountID != target.mount || project.recordsRevision != s.recordsRevision ||
            project.published?.generationID != s.generationID || project.state.wallRevision != s.wallRevision ||
            project.nativeDocument.buildingChangeCount != s.changeCount
    }

    var body: some View {
        let pose = enteredPose()
        let result: CabinetRoomPreview.Result? = pose.flatMap { try? scene?.evaluate($0) }
        let blocked = stale || result == nil || project.busy || project.furniture?.busy == true
        return NavigationStack {
            Form {
                if let model = chosen?.cabinetRecipe {
                    Section(level.name) {
                        Text(model.name)
                        if existing?.placement != nil {
                            Text(t("调整已放柜体，不新增副本。", "Repositions the existing cabinet without adding a copy."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                        let dimensions = [
                            t("宽", "Width") + " " + BuildingRoomOutline.mm(model.widthMM),
                            t("高", "Height") + " " + BuildingRoomOutline.mm(model.heightMM),
                            t("柜身深", "Body depth") + " " + BuildingRoomOutline.mm(model.carcassDepthMM)
                        ]
                        Text(dimensions.joined(separator: " · ") + " mm")
                            .fixedSize(horizontal: false, vertical: true)
                        if target.designInput == nil, let existing, existing.recipe != input?.cabinetRecipe {
                            Toggle(t("同时应用已保存的方案尺寸","Apply saved design dimensions too"), isOn: $useDraft)
                        }
                        Picker(t("房间", "Room"), selection: Binding(get: { selected }, set: { id in
                            if let item = target.rooms.first(where: { $0.id == id }) { select(item) }
                        })) {
                            ForEach(target.rooms) { item in Text(roomTitle(item)).tag(Optional(item.id)) }
                        }
                        if let room {
                            let h = room.clearHeight(on: level)
                            LabeledContent(t("净高", "Clear height"), value: BuildingRoomOutline.mm(h) + " mm")
                        }
                    }
                    if let scene, let room {
                        Section {
                            preview(scene, room: room, pose: pose, result: result)
                        }
                    }
                    Section {
                        field(t("中心 X（毫米）","Centre X (mm)"), $x, "x")
                        field(t("中心 Y（毫米）","Centre Y (mm)"), $y, "y")
                        field(t("离地（毫米）","Lift (mm)"), $lift, "lift")
                        field(t("朝向（度）","Rotation (°)"), $yaw, "yaw")
                    } footer: {
                        Text(t("以柜身底面中心定位，不含门板。0° 正面朝 −Y，90° 朝 +X。换房后默认取房间中心。",
                               "Use the bottom centre of the cabinet without doors. The front faces −Y at 0° and +X at 90°. A new room starts at its centre."))
                    }
                    if let prior = existing?.placement, let room, prior.roomID != room.id {
                        Section {
                            Button(t("在所选房间重新安放…","Reinstall in selected room…")) {
                                guard let request = chosen, let pose = enteredPose() else { return }
                                transfer = .init(source: prior, destination: pose, request: request, roomName: roomTitle(room))
                            }.disabled(blocked || result?.destinationError != nil)
                            .accessibilityIdentifier("building.cabinet.reinstall")
                        } footer: {
                            Text(t("“应用”检查直线搬运路径。跨层或无法通过门洞时，可另行确认重新安放。",
                                   "Apply checks a straight move. To change floors or bypass a narrow doorway, confirm reinstallation separately."))
                        }
                    }
                    if project.state.schemaVersion == 1 {
                        Text(t("定位后保存的工程需要新版打开。若要兼容旧版，请先另存原工程。",
                               "Saving this placement requires a newer editor. Keep a copy first for older versions."))
                            .foregroundStyle(.secondary)
                    }
                } else if message == nil { ProgressView() }
                if let message, scene == nil { Text(message).foregroundStyle(.red) }
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: useDraft) { _, _ in if target.designInput == nil, selected != nil { prepare() } }
            .onChange(of: [x,y,lift,yaw]) { _, _ in if scene != nil { message = nil } }
            .disabled(saving)
            .navigationTitle(t("柜体定位","Position cabinet"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .keyboard) {
                    if editing != nil { Spacer(); Button(t("完成", "Done")) { editing = nil } }
                }
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("取消","Cancel")) { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("应用","Apply")) { saving = true; submitted = true }
                        .disabled(saving || blocked || result?.issue != nil)
                        .accessibilityIdentifier("building.cabinet.position.apply")
                }
            }
            .interactiveDismissDisabled(saving)
            .task {
                do {
                    let value: BuildingWorkbenchCheckpoint
                    if let design = target.designInput { value = design; useDraft = true }
                    else { value = try await project.cabinetInput() }
                    guard !Task.isCancelled, project.mountID == target.mount else { return }
                    input = value
                    let pose = existing?.placement
                    lift = String(pose?.liftMM ?? 0)
                    yaw = String(pose?.yawDegrees ?? 0)
                    let preferred = target.selected ?? pose?.roomID
                    if let first = target.rooms.first(where: { $0.id == preferred }) ?? target.rooms.first {
                        select(first)
                    }
                } catch { message = error.localizedDescription }
            }
            .alert(t("重新安放柜体？", "Reinstall cabinet?"),
                   isPresented: Binding(get: { transfer != nil }, set: { if !$0 { transfer = nil } }),
                   presenting: transfer) { action in
                Button(t("重新安放", "Reinstall")) { confirmed = action; saving = true; submitted = true }
                Button(t("取消", "Cancel"), role: .cancel) {}
            } message: { action in
                Text(t("柜体将从原房间移出，在「\(action.roomName)」重新安装。只检查新位置，不检查搬运路径。",
                       "Remove the cabinet from its room and reinstall in \(action.roomName). Only the new position is checked, not the route."))
            }
            .task(id: submitted) {
                guard submitted else { return }
                defer { confirmed = nil; saving = false; submitted = false }
                if let confirmed {
                    await apply(confirmed.request, at: confirmed.destination, reinstall: confirmed)
                } else if let request = chosen, let pose = enteredPose() {
                    await apply(request, at: pose, reinstall: nil)
                }
            }
        }
    }

    private func placeCentre(_ centre: [Double]) {
        editing = nil
        x = String(centre[0])
        y = String(centre[1])
    }

    private func preview(_ scene: CabinetRoomPreview, room: CADBuildingElement,
                         pose: CabinetRoomPreview.Pose?, result: CabinetRoomPreview.Result?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { proxy in
                let projection = CabinetRoomPreview.projection(room, size: proxy.size)
                Canvas { context, _ in
                    drawPlan(scene, room: room, pose: pose, result: result, projection: projection, context: &context)
                }
                .clipped().contentShape(Rectangle())
                .gesture(SpatialTapGesture().onEnded { value in placeCentre(projection.plan(value.location).map { $0.rounded() }) })
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(t("柜体位置预览", "Cabinet placement preview"))
                .accessibilityValue("X \(x) · Y \(y) mm · \(yaw)°")
                .accessibilityIdentifier("building.cabinet.position.plan")
            }.frame(height: 190)
            HStack {
                Button {
                    placeCentre([(room.a[0]+room.b[0])/2, (room.a[1]+room.b[1])/2])
                } label: {
                    Label(t("居中", "Centre"), systemImage: "scope").frame(minWidth: 44, minHeight: 44)
                }.accessibilityIdentifier("building.cabinet.position.center")
                Spacer()
                Button {
                    if let pose { editing = nil; yaw = String((pose.yawDegrees + 90).truncatingRemainder(dividingBy: 360)) }
                } label: {
                    Label(t("旋转 90°", "Turn 90°"), systemImage: "rotate.left").frame(minWidth: 44, minHeight: 44)
                }.disabled(pose == nil).accessibilityIdentifier("building.cabinet.position.turn")
                Spacer()
                Menu {
                    align(t("左边", "Left"), 0, false, pose, room, result)
                    align(t("右边", "Right"), 0, true, pose, room, result)
                    align(t("上边", "Top"), 1, true, pose, room, result)
                    align(t("下边", "Bottom"), 1, false, pose, room, result)
                } label: {
                    Label(t("贴边", "Align"), systemImage: "align.horizontal.left").frame(minWidth: 44, minHeight: 44)
                }.disabled(result == nil).accessibilityIdentifier("building.cabinet.position.align")
            }
            .labelStyle(.titleOnly).buttonStyle(.borderless)
            if stale && !saving {
                Text(t("工程已变化，请关闭后重新定位。", "The plan changed. Close and reopen positioning.")).foregroundStyle(.red)
            } else if let message {
                Text(message).foregroundStyle(.red)
            } else if let issue = result?.issue {
                Text(explain(issue)).foregroundStyle(.red).accessibilityIdentifier("building.cabinet.position.conflict")
            } else if result == nil {
                Text(t("请输入数字，不带单位或千位分隔符，离地不能为负。", "Omit units and grouping separators. Lift must be zero or greater.")).foregroundStyle(.red)
            } else {
                Text(t("点图移动柜体中心。箭头朝向正面，橙线为门洞。", "Tap to move the centre. The arrow faces front. Orange marks doorways."))
                    .foregroundStyle(.secondary)
            }
        }.font(.callout)
    }

    private func explain(_ issue: Error) -> String {
        if let error = issue as? BuildingRoomClearance.Conflict {
            switch error {
            case .outside, .wall: return t("柜体或门板越过墙面，请向内移或旋转。", "Move or turn the cabinet to keep its panels inside the walls.")
            case .occupied: return t("与其他家具重叠，请换位置或调整离地高度。", "Another item overlaps. Move the cabinet or adjust its lift.")
            default: return error.message(chinese)
            }
        }
        if let error = issue as? BuildingRoomTopology.Issue, error == .contents {
            return t("超过净高，请降低离地高度或返回修改柜高。", "Above the clear height. Reduce the lift or go back and shorten the cabinet.")
        }
        return t("无法核对位置，请重新选择房间。", "Reselect the room to check the position.")
    }

    private func align(_ title: String, _ axis: Int, _ high: Bool, _ pose: CabinetRoomPreview.Pose?,
                       _ room: CADBuildingElement, _ result: CabinetRoomPreview.Result?) -> some View {
        Button(title) {
            guard let pose, let result, let value = CabinetRoomPreview.aligned(pose, parts: result.parts,
                room: room, axis: axis, high: high) else { return }
            editing = nil
            if axis == 0 { x = String(value) } else { y = String(value) }
        }
    }

    private func drawPlan(_ scene: CabinetRoomPreview, room: CADBuildingElement, pose: CabinetRoomPreview.Pose?,
                          result: CabinetRoomPreview.Result?, projection p: WallPlanProjection,
                          context: inout GraphicsContext) {
        func point(_ v: SIMD2<Double>) -> CGPoint { p.screen([v.x, v.y]) }
        func stroke(_ a: CGPoint, _ b: CGPoint, _ ink: Color, _ width: CGFloat) {
            var line = Path()
            line.move(to: a); line.addLine(to: b)
            context.stroke(line, with: .color(ink), lineWidth: width)
        }
        func draw(_ part: CabinetRoomPreview.Part, _ color: Color) {
            var shape = Path()
            shape.addLines(part.points.map(point))
            shape.closeSubpath()
            context.fill(shape, with: .color(color.opacity(0.28)))
            context.stroke(shape, with: .color(color), lineWidth: 1)
        }
        let a = p.screen(room.a), b = p.screen(room.b)
        let box = CGRect(x: min(a.x,b.x), y: min(a.y,b.y), width: abs(b.x-a.x), height: abs(b.y-a.y))
        context.fill(Path(box), with: .color(.secondary.opacity(0.06)))
        context.stroke(Path(box), with: .color(.secondary), lineWidth: 1)
        for (_, wall) in scene.policy.barriers {
            let width = max(2, wall.width / p.mmPerPoint)
            stroke(point(wall.a), point(wall.b), .secondary, width)
            let delta = wall.b - wall.a
            let distance = hypot(delta.x,delta.y)
            guard distance > 0 else { continue }
            for door in wall.doors {
                let start = wall.a + delta * (door.offset / distance)
                stroke(point(start), point(start + delta * (door.width / distance)), .orange, width + 1)
            }
        }
        for other in scene.obstacles { draw(other, .secondary) }
        guard let pose, let result else { return }
        let ink = result.issue == nil ? Color.accentColor : Color.red
        for part in result.parts { draw(part, ink) }
        let centre = p.screen([pose.xMM,pose.yMM])
        let angle = pose.yawDegrees * .pi / 180
        let front = CGPoint(x: centre.x + 15*sin(angle), y: centre.y + 15*cos(angle))
        stroke(centre,front,ink,3)
        for side in [-1.0,1.0] {
            let dx = 5*side*cos(angle) - 6*sin(angle)
            let dy = -5*side*sin(angle) - 6*cos(angle)
            stroke(front, CGPoint(x: front.x+dx, y: front.y+dy), ink, 2)
        }
    }

    private func enteredPose() -> FloeBuildingCADCabinetPlacement? {
        guard let room, let values = CabinetPositionNumbers(x, y, lift, yaw, locale: locale) else { return nil }
        return .init(storeyID: level.id, roomID: room.id, floorMM: level.elevationMM + room.baseOffsetMM,
                     xMM: values.x, yMM: values.y, liftMM: values.lift, yawDegrees: values.yaw)
    }

    private func apply(_ request: BuildingWorkbenchCheckpoint, at pose: FloeBuildingCADCabinetPlacement,
                       reinstall: CabinetReinstallation?) async {
        do {
            try await project.applyCabinet(request, placement: pose, mount: target.mount,
                                           snapshot: target.snapshot, reinstall: reinstall)
            dismiss()
        } catch let problem as BuildingRoomClearance.Conflict { message = problem.message(chinese) }
        catch let problem as BuildingRoomTopology.Issue { message = problem.message(chinese) }
        catch { message = t("未能定位。请重新打开平面并核对柜体方案。","Reopen the plan and check the cabinet design.") }
    }

    private func field(_ name: String, _ value: Binding<String>, _ key: String) -> some View {
        LabeledContent(name) {
            TextField(name, text: value).multilineTextAlignment(.trailing)
                .focused($editing, equals: key).keyboardType(.numbersAndPunctuation).accessibilityIdentifier("building.cabinet.position." + key)
        }
    }
}
#endif
