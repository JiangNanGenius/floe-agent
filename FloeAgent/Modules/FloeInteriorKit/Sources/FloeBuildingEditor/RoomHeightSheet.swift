// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD

@MainActor struct RoomHeightSheet: View {
    let room: CADBuildingElement
    let floor: CADBuildingStorey
    let chinese: Bool
    let extended: Bool
    @State private var confirming = false
    let save: @MainActor (Double?, Double, Bool) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var inherit: Bool
    @State private var height: String
    @State private var drop: String
    @State private var working = false
    @State private var error: String?

    init(room: CADBuildingElement, floor: CADBuildingStorey, extended: Bool, chinese: Bool,
         save: @escaping @MainActor (Double?, Double, Bool) async throws -> Void) {
        self.room = room
        self.floor = floor
        self.extended = extended
        self.chinese = chinese
        self.save = save
        _inherit = State(initialValue: room.followsStoreyHeight == true)
        _height = State(initialValue: String(room.heightMM))
        _drop = State(initialValue: String(room.ceilingDropMM ?? 0))
    }

    private func t(_ zh: String, _ en: String) -> String { chinese ? zh : en }
    private var values: (Double, Double)? {
        guard let h = inherit ? floor.heightMM : Double(height.replacingOccurrences(of: ",", with: ".")),
              let d = Double(drop.replacingOccurrences(of: ",", with: ".")), h.isFinite, d.isFinite,
              d >= 0, h <= floor.heightMM, h-d >= 1 else { return nil }
        return (h,d)
    }
    private func mm(_ x: Double) -> String { BuildingRoomOutline.mm(x) + " mm" }
    var body: some View {
        NavigationStack {
            Form {
                Section(room.name) {
                    LabeledContent(t("楼层高度", "Storey height"), value: mm(floor.heightMM))
                    Toggle(t("跟随层高", "Use storey height"), isOn: $inherit)
                    if !inherit {
                        LabeledContent(t("房间高度 (mm)", "Room height (mm)")) {
                            TextField("mm", text: $height).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                                .accessibilityIdentifier("building.room.height")
                        }
                    }
                    LabeledContent(t("吊顶下吊 (mm)", "Ceiling drop (mm)")) {
                        TextField("mm", text: $drop).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("building.room.drop")
                    }
                    if let (h,d) = values {
                        LabeledContent(t("室内净高", "Clear height"), value: mm(h-d))
                    } else {
                        Text(BuildingRoomTopology.Issue.height.message(chinese)).foregroundStyle(.red)
                    }
                }
                if inherit || (values?.1 ?? 0) > 0 {
                    Text(t("旧版无法打开。可在三维的更多菜单另存旧版副本，保留固定净高，不保留跟随层高和下吊设置。",
                           "Older versions cannot open this project. In 3D, More can save a copy with fixed clear heights, without linked heights or ceiling drops."))
                        .font(.footnote).foregroundStyle(.secondary)
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(t("房间高度", "Room height"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(t("取消","Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("应用","Apply")) {
                        guard let (_,d) = values, !working else { return }
                        if !extended && (inherit || d > 0) { confirming = true }
                        else { apply(confirmed: false) }
                    }.disabled(values == nil)
                }
            }
            .alert(t("启用新版房间高度？", "Enable new room height options?"), isPresented: $confirming) {
                Button(t("备份并应用", "Back Up and Apply")) { apply(confirmed: true) }
                Button(t("取消", "Cancel"), role: .cancel) {}
            } message: {
                Text(t("保存后 449 及更早版本无法打开。将先备份上次保存的版本，不含未保存的修改。可在三维 → 更多 → 工程备份与副本中找回。",
                       "Once saved, this project won't open in build 449 or earlier. Your last saved version will be backed up without unsaved edits. Find it in 3D → More → Backups & Copies."))
            }
            .disabled(working)
            .interactiveDismissDisabled(working)
        }
    }

    private func apply(confirmed: Bool) {
        guard !working, let (h,d) = values else { return }
        let target = inherit ? nil : h
        working = true
        error = nil
        Task { @MainActor in
            defer { working = false }
            do { try await save(target,d,confirmed); dismiss() }
            catch let reason as BuildingRoomTopology.Issue { self.error = reason.message(chinese) }
            catch BuildingRoomTopology.UpgradeIssue.backup {
                self.error = t("未能备份上次保存的工程，房间高度未改。请检查存储空间和工程副本。",
                               "Could not back up the last saved version. The height is unchanged. Check storage and project copies.")
            }
            catch { self.error = t("图纸已变更或无法保存，请重新选择房间。","Reopen the room to check the current plan.") }
        }
    }
}
#endif
