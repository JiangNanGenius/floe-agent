// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeInteriorCore
import FloeBuildingCAD

/// Unsaved coordinates and wall measurements are two views of the same pose.
/// No model mutation occurs until the inspector's Apply action.
struct BuildingFurnitureDraft {
    private(set) var relative = false
    private(set) var wallID: UUID?
    var side: InteriorWallSide = .left
    var x: String
    var y: String
    var yaw: String
    var along = ""
    var gap = ""

    private struct Projection: Equatable {
        let side: InteriorWallSide
        let along: String
        let gap: String
        let yaw: String
    }
    private var projected: Projection?
    private var measurements: Projection {
        Projection(side: side, along: along, gap: gap, yaw: yaw)
    }

    init(_ selection: BuildingFurnitureSelection) {
        let pose = selection.item.placementInput.pose
        x = Self.number(pose.planXMM)
        y = Self.number(pose.planYMM)
        yaw = Self.number(pose.yawDegrees)
        wallID = selection.preferredWall ?? selection.walls.first?.id
    }

    private static func number(_ n: Double) -> String {
        n.rounded() == n ? String(format: "%.0f", n) : String(n)
    }

    func move() throws -> BuildingFurnitureMove {
        func value(_ text: String) throws -> Double {
            guard let result = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)), result.isFinite
            else { throw BuildingFurnitureMove.Problem.number }
            return result
        }
        if relative {
            guard let wallID else { throw BuildingFurnitureMove.Problem.wall }
            return try .against(wallID, side: side, along: value(along), gap: value(gap), yaw: value(yaw))
        }
        return try .absolute(x: value(x), y: value(y), yaw: value(yaw))
    }

    mutating func changeReference(to id: UUID?, in selection: BuildingFurnitureSelection) throws {
        // Keep the exact input when merely inspecting a wall (including a chair
        // beyond an endpoint). Apply still validates every relative placement.
        let unchanged = relative && projected == measurements
        var next = self
        if relative {
            if !unchanged {
                let pose = try move().resolve(selection)
                next.x = Self.number(pose.planXMM)
                next.y = Self.number(pose.planYMM)
            }
            next.relative = false
        }
        if let id {
            guard let wall = selection.walls.first(where: { $0.id == id }) else {
                throw BuildingFurnitureMove.Problem.wall
            }
            let pose = try next.move().resolve(selection)
            guard let item = try? selection.item.repositioned(x: pose.planXMM, y: pose.planYMM, yaw: pose.yawDegrees),
                  let frame = BuildingFurnitureFootprint(item) else { throw BuildingFurnitureMove.Problem.unsupported }
            let left = try frame.measure(wall, side: .left)
            let right = try frame.measure(wall, side: .right)
            next.wallID = id
            next.side = left.gap >= right.gap ? .left : .right
            let m = next.side == .left ? left : right
            next.along = Self.number(abs(m.along) < 1e-7 ? 0 : m.along)
            next.gap = Self.number(abs(m.gap) < 1e-7 ? 0 : m.gap)
            next.projected = next.measurements
            next.relative = true
        }
        self = next
    }
}

@MainActor
struct BuildingFurnitureInspector: View {
    let project: BuildingEditorProjectSession
    let selection: BuildingFurnitureSelection
    let completed: () -> Void
    let canCommit: () -> Bool
    let duplicate: (() -> Void)?
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var draft: BuildingFurnitureDraft
    @State private var issue: String?
    @State private var confirmingRemoval = false
    @FocusState private var focusedField: String?

    init(project: BuildingEditorProjectSession, selection: BuildingFurnitureSelection, completed: @escaping () -> Void,
         canCommit: @escaping () -> Bool, duplicate: (() -> Void)? = nil) {
        self.canCommit = canCommit
        self.duplicate = duplicate
        self.project = project
        self.selection = selection
        self.completed = completed
        _draft = State(initialValue: BuildingFurnitureDraft(selection))
    }

    private var zh: Bool { locale.language.languageCode?.identifier == "zh" }
    private func copy(_ cn: String, _ en: String) -> String { zh ? cn : en }
    private var wall: BuildingWallSnapshot.Wall? { selection.walls.first { $0.id == draft.wallID } }
    private var anchor: String {
        switch selection.item.placementInput.pose.anchor {
        case .bottomCenter: copy("底面中心", "Bottom center")
        case .geometricCenter: copy("几何中心", "Geometric center")
        case .bottomFrontLeft: copy("底面左前角", "Bottom front left")
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    let dims = selection.item.actualDimensionsMM
                    LabeledContent(copy("宽 × 深 × 高", "W × D × H"),
                        value: String(format: "%.1f × %.1f × %.1f mm", dims.widthMM, dims.depthMM, dims.heightMM))
                    LabeledContent(copy("定位点", "Anchor"), value: anchor)
                    if !selection.walls.isEmpty {
                        Picker(copy("定位方式", "Position"), selection: Binding(
                            get: { draft.relative },
                            set: { value in
                                if value != draft.relative { changeReference(value ? draft.wallID : nil) }
                            })) {
                            Text(copy("平面坐标", "Coordinates")).tag(false)
                            Text(copy("按墙面", "Wall face")).tag(true)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("building.move.mode")
                    }
                }
                Section {
                    if draft.relative {
                        wallFields
                    } else {
                        field("X (mm)", $draft.x, "x")
                        field("Y (mm)", $draft.y, "y")
                    }
                    field(copy("逆时针旋转 (°)", "Counterclockwise (°)"), $draft.yaw, "yaw")
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle").foregroundStyle(.red)
                            .accessibilityIdentifier("building.move.issue")
                    }
                } footer: {
                    Text(draft.relative
                        ? copy("从 A 沿墙量到家具最近端，净距从所选墙面量到旋转后的家具外框。仅移动一次，不随墙变化。",
                               "Measure along the wall from A to the nearest end, and from its face to the rotated outline. The furniture won’t follow later wall edits.")
                        : copy("从平面原点量到定位点。X 向右，Y 向上。", "Measure from the plan origin to the anchor. X runs right, Y runs up."))
                }
                Section {
                    if let duplicate {
                        Button {
                            focusedField = nil
                            duplicate()
                            dismiss()
                        } label: {
                            Label(copy("复制已放置的家具", "Duplicate placed item"), systemImage: "plus.square.on.square")
                        }
                        .accessibilityIdentifier("building.furniture.duplicate")
                    }
                    Button(role: .destructive) {
                        focusedField = nil
                        confirmingRemoval = true
                    } label: {
                        Label(copy("移除这件家具", "Remove this item"), systemImage: "trash")
                    }
                    .accessibilityIdentifier("building.furniture.remove")
                    .alert(copy("移除家具 #\(selection.number)？", "Remove item #\(selection.number)?"),
                           isPresented: $confirmingRemoval) {
                        Button(copy("取消", "Cancel"), role: .cancel) {}
                        Button(copy("移除", "Remove"), role: .destructive, action: removeSelectedItem)
                            .accessibilityIdentifier("building.furniture.confirmRemoval")
                    } message: {
                        let pose = selection.item.placementInput.pose
                        Text(String(format: "X %.1f · Y %.1f mm\n", pose.planXMM, pose.planYMM) +
                             copy("只移除原位置的这一件。素材库和其他家具会保留。",
                                  "Only this item at its original position will be removed. Your library and other items stay intact."))
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(copy("移动家具", "Move furniture") + " #\(selection.number)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(copy("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copy("应用", "Apply"), action: apply)
                        .accessibilityIdentifier("building.move.apply")
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button(copy("完成", "Done")) { focusedField = nil }
                }
            }
        }
    }

    @ViewBuilder private var wallFields: some View {
        Picker(copy("参考墙", "Reference wall"), selection: Binding(
            get: { draft.wallID },
            set: { id in
                if let id, id != draft.wallID { changeReference(id) }
            })) {
            ForEach(Array(selection.walls.enumerated()), id: \.element.id) { index, w in
                Text("#\(index + 1) · \(w.name)").tag(Optional(w.id))
            }
        }
        .accessibilityIdentifier("building.move.wall")
        if let wall, wall.a.count == 2, wall.b.count == 2 {
            Text(String(format: "A (%.1f, %.1f) → B (%.1f, %.1f) mm", wall.a[0], wall.a[1], wall.b[0], wall.b[1]))
                .font(.footnote).foregroundStyle(.secondary)
        }
        Picker(copy("从 A 看向 B", "Looking from A to B"), selection: $draft.side) {
            Text(copy("左侧", "Left")).tag(InteriorWallSide.left)
            Text(copy("右侧", "Right")).tag(InteriorWallSide.right)
        }
        .accessibilityIdentifier("building.move.side")
        field(copy("A 端边距 (mm)", "Offset from A (mm)"), $draft.along, "along")
        field(copy("墙面净距 (mm)", "Clearance (mm)"), $draft.gap, "gap")
    }

    private func field(_ title: String, _ text: Binding<String>, _ key: String) -> some View {
        LabeledContent(title) {
            TextField("0", text: text)
                .keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
                .monospacedDigit().focused($focusedField, equals: key)
                .accessibilityLabel(title).accessibilityIdentifier("building.move." + key)
        }
    }

    private func changeReference(_ id: UUID?) {
        do {
            try draft.changeReference(to: id, in: selection)
            focusedField = nil
            issue = nil
        } catch let error as BuildingFurnitureMove.Problem {
            issue = error.message(zh)
        } catch {
            issue = BuildingFurnitureMove.Problem.unsupported.message(zh)
        }
    }

    private func removeSelectedItem() {
        do {
            guard canCommit() else { throw BuildingEditorProjectError.staleBuilding }
            try project.removeFurniture(selection: selection)
            completed()
            dismiss()
        } catch BuildingEditorProjectError.staleBuilding {
            issue = copy("平面已更改，请重新选择家具。", "The plan changed. Select the furniture again.")
        } catch {
            issue = copy("未能安全移除。请检查图纸和装配引用后重试。",
                         "Couldn’t safely remove this item. Check drawing and assembly references and try again.")
        }
    }

    private func apply() {
        focusedField = nil
        do {
            guard canCommit() else { throw BuildingEditorProjectError.staleBuilding }
            try project.applyFurnitureMove(draft.move(), selection: selection)
            completed()
            dismiss()
        } catch let conflict as BuildingRoomClearance.Conflict {
            issue = conflict.message(zh)
        } catch let error as BuildingFurnitureMove.Problem {
            issue = error.message(zh)
        } catch BuildingEditorProjectError.staleBuilding {
            issue = copy("平面已更改，请重新选择家具。", "The plan changed. Select the furniture again.")
        } catch {
            issue = copy("未能移动。请检查原件和装配约束后重试。", "Couldn’t move this item. Check the original and its assembly constraints.")
        }
    }
}
#endif
