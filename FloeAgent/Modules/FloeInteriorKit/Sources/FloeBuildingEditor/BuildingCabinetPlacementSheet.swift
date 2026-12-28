// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingUI
import FloeBuildingCAD
import FloeInteriorCore

struct BuildingCabinetTarget: Identifiable {
    let id = UUID()
    let mount: UUID
    let snapshot: BuildingWallSnapshot
    let level: CADBuildingStorey
    let rooms: [CADBuildingElement]
    let selected: UUID?
}

@MainActor struct BuildingCabinetPlacementSheet: View {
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
    @State private var saving = false
    @State private var submitted = false
    @State private var transfer: CabinetReinstallation?
    @State private var confirmed: CabinetReinstallation?

    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private var existing: FloeBuildingCADCabinetBinding? {
        input.flatMap { project.state.native.cabinet(id: $0.cabinetRecipe.id) }
    }
    private var room: CADBuildingElement? { target.rooms.first { $0.id == selected } }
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
        if let pose = existing?.placement, pose.roomID == item.id, pose.storeyID == target.level.id {
            x = String(pose.xMM)
            y = String(pose.yMM)
        } else {
            x = String((item.a[0] + item.b[0]) / 2)
            y = String((item.a[1] + item.b[1]) / 2)
        }
        message = nil
    }

    var body: some View {
        NavigationStack {
            Form {
                if let model = chosen?.cabinetRecipe {
                    Section(target.level.name) {
                        Text(model.name)
                        Text([model.widthMM, model.carcassDepthMM, model.heightMM].map { BuildingRoomOutline.mm($0) }
                            .joined(separator: " × ") + " mm")
                        if let existing, existing.recipe != input?.cabinetRecipe {
                            Toggle(t("同时应用已保存的方案尺寸","Apply saved design dimensions too"), isOn: $useDraft)
                        }
                        Picker(t("房间", "Room"), selection: Binding(get: { selected }, set: { id in
                            if let item = target.rooms.first(where: { $0.id == id }) { select(item) }
                        })) {
                            ForEach(target.rooms) { item in Text(item.name).tag(Optional(item.id)) }
                        }
                        if let room {
                            let h = room.clearHeight(on: target.level)
                            LabeledContent(t("净高", "Clear height"), value: BuildingRoomOutline.mm(h) + " mm")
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
                                transfer = .init(source: prior, destination: pose, request: request, roomName: room.name)
                            }.accessibilityIdentifier("building.cabinet.reinstall")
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
                if let message { Text(message).foregroundStyle(.red) }
            }
            .disabled(saving)
            .navigationTitle(t("柜体定位","Position cabinet"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("取消","Cancel")) { dismiss() }.disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("应用","Apply")) { saving = true; submitted = true }
                        .disabled(saving || room == nil || input == nil)
                        .accessibilityIdentifier("building.cabinet.position.apply")
                }
            }
            .interactiveDismissDisabled(saving)
            .task {
                do {
                    let value = try await project.cabinetInput()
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

    private func enteredPose() -> FloeBuildingCADCabinetPlacement? {
        func number(_ value: String) -> Double? {
            Double(value.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
        }
        guard let room, let x = number(x), let y = number(y), let lift = number(lift), let yaw = number(yaw),
              lift >= 0, [x,y,lift,yaw].allSatisfy({ $0.isFinite }) else {
            message = t("请填写有效数值，离地不能为负。","Enter valid numbers and a nonnegative lift.")
            return nil
        }
        return .init(storeyID: target.level.id, roomID: room.id,
                     floorMM: target.level.elevationMM + room.baseOffsetMM, xMM: x, yMM: y, liftMM: lift, yawDegrees: yaw)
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
                .keyboardType(.numbersAndPunctuation).accessibilityIdentifier("building.cabinet.position." + key)
        }
    }
}
#endif
