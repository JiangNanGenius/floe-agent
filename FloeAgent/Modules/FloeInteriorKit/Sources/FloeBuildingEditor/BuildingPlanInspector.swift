// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD

extension CADBuildingPalette.Opening {
    static func options(door: Bool) -> [Self] { door ? [.lightOak, .walnut, .ivory] : [.silver, .graphite, .champagne] }
    func name(_ zh: Bool) -> String {
        switch self {
        case .lightOak: zh ? "浅橡木" : "Light oak"
        case .walnut: zh ? "胡桃木" : "Walnut"
        case .ivory: zh ? "象牙白" : "Ivory"
        case .silver: zh ? "银灰金属" : "Silver metal"
        case .graphite: zh ? "石墨灰金属" : "Graphite metal"
        case .champagne: zh ? "香槟色金属" : "Champagne metal"
        }
    }
}

struct BuildingPlanSelection: Identifiable {
    let id = UUID()
    let wall: CADBuildingElement
    let openings: [CADBuildingElement]
    let snapshot: BuildingWallSnapshot
    let selected: CADBuildingElement?
}

@MainActor
struct BuildingPlanInspector: View {
    let project: BuildingEditorProjectSession
    let selection: BuildingPlanSelection
    let completed: () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var fields = Fields()
    @State private var saving = false
    @State private var confirmRemoval = false
    @State private var issue: String?
    private var wall: CADBuildingElement { selection.wall }
    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }
    private func copy(_ zh: String, _ en: String) -> String { chinese ? zh : en }

    private struct Fields {
        var kind: CADBuildingElement.Kind = .wall
        var id: UUID?
        var length = ""
        var offset = ""
        var width = ""
        var height = ""
        var sill = ""
        var finish = ""
        var changedFinish = false

        static func number(_ text: String) -> Double? {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let n = Double(value), n.isFinite else { return nil }
            return n
        }
        static func text(_ value: Double) -> String {
            value.rounded() == value ? String(format: "%.0f", value) : String(value)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if fields.kind == .wall {
                        field(copy("中心线长度", "Centreline length"), $fields.length, "length")
                        Text(copy("固定 A 点，沿原方向移动 B 点和相连的直角墙。门窗距各自墙起点不变。",
                                  "A stays fixed. B moves along the wall with connected perpendicular walls. Opening offsets stay measured from each wall’s start."))
                            .font(.footnote).foregroundStyle(.secondary)
                    } else {
                        openingFields
                    }
                    if let issue {
                        Label(issue, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red).accessibilityIdentifier("building.plan.issue")
                    }
                } header: {
                    Text(fields.kind == .wall ? copy("墙长 (mm)", "Wall length (mm)") :
                            (fields.kind == .door ? copy("门 (mm)", "Door (mm)") : copy("窗 (mm)", "Window (mm)")))
                }
                if fields.kind == .wall {
                    Section(copy("门窗", "Doors and windows")) {
                        ForEach(selection.openings) { opening in
                            Button { edit(opening) } label: {
                                Label {
                                    Text(opening.name)
                                    Text(copy("距 A 点 ", "From A ") + Fields.text(opening.offsetMM ?? 0)
                                        + " · " + Fields.text(opening.widthMM ?? 0) + " × "
                                        + Fields.text(opening.heightMM) + " mm")
                                        .font(.caption).foregroundStyle(.secondary)
                                } icon: { Image(systemName: opening.kind == .door ? "door.left.hand.open" : "window.vertical.closed") }
                            }
                        }
                        Button(copy("添加门", "Add door")) { add(.door) }.accessibilityIdentifier("building.plan.door")
                        Button(copy("添加窗", "Add window")) { add(.window) }.accessibilityIdentifier("building.plan.window")
                    }
                } else if fields.id != nil {
                    Button(copy("删除此门窗", "Remove opening"), role: .destructive) { confirmRemoval = true }
                        .confirmationDialog(copy("删除此门窗？", "Remove this opening?"), isPresented: $confirmRemoval, titleVisibility: .visible) {
                            Button(copy("删除", "Remove"), role: .destructive) {
                                if let id = fields.id { submit(.remove(wall.id, id: id)) }
                            }
                        }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle(wall.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(copy("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copy("应用", "Apply")) { apply() }.accessibilityIdentifier("building.plan.apply")
                }
            }
        }
        .disabled(saving).interactiveDismissDisabled(saving)
        .onAppear {
            if fields.length.isEmpty {
                fields.length = Fields.text(wall.lengthMM)
                if let item = selection.selected { edit(item) }
            }
        }
    }

    @ViewBuilder private var openingFields: some View {
        Text(copy("沿墙从 A 到 B，底距从墙底量起。", "Measure along A → B and up from the wall base."))
            .font(.footnote).foregroundStyle(.secondary)
        let door = fields.kind == .door
        Picker(door ? copy("门扇与门套", "Door and casing") : copy("窗框", "Window frame"),
               selection: Binding(get: { fields.finish }, set: { fields.finish = $0; fields.changedFinish = true })) {
            Text(door ? copy("默认 · 浅橡木", "Default · Light oak") : copy("默认 · 银灰金属", "Default · Silver metal")).tag("")
            ForEach(CADBuildingPalette.Opening.options(door: door).dropFirst(), id: \.rawValue) { style in
                Text(style.name(chinese)).tag(style.rawValue)
            }
            if !fields.finish.isEmpty, !CADBuildingPalette.Opening.options(door: door).dropFirst().contains(where: { $0.rawValue == fields.finish }) {
                Text(copy("原有材质", "Existing finish")).tag(fields.finish)
            }
        }
        .accessibilityIdentifier("building.plan.material")
        field(copy("距 A 点", "From A"), $fields.offset, "offset")
        field(copy("净宽", "Width"), $fields.width, "width")
        field(copy("洞口高度", "Height"), $fields.height, "height")
        field(copy("底距", "Sill"), $fields.sill, "sill")
        if let w = Fields.number(fields.width), let d = Fields.number(fields.offset), w > 1 {
            let remaining = wall.lengthMM - d - w
            LabeledContent(copy("距 B 点", "To B"), value: String(format: "%.2f mm", remaining))
                .foregroundStyle(remaining < 0 ? Color.red : Color.secondary)
            Button(copy("沿墙居中", "Centre on wall")) {
                fields.offset = Fields.text((wall.lengthMM - w) / 2)
                issue = nil
            }.disabled(w > wall.lengthMM)
        }
    }

    private func field(_ label: String, _ text: Binding<String>, _ key: String) -> some View {
        LabeledContent(label) {
            TextField("mm", text: text).keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing).monospacedDigit()
                .accessibilityLabel(label).accessibilityIdentifier("building.plan." + key)
        }
    }

    private func edit(_ item: CADBuildingElement) {
        issue = nil
        fields.kind = item.kind
        fields.id = item.id
        fields.finish = project.state.openingFinishes[item.id.uuidString] ?? ""
        fields.changedFinish = false
        fields.offset = Fields.text(item.offsetMM ?? 0)
        fields.width = Fields.text(item.widthMM ?? 0)
        fields.height = Fields.text(item.heightMM)
        fields.sill = Fields.text(item.baseOffsetMM)
    }

    private func add(_ kind: CADBuildingElement.Kind) {
        issue = nil
        fields.kind = kind
        fields.id = nil
        fields.finish = ""
        fields.changedFinish = false
        let w = kind == .door ? 900.0 : 1200.0
        var start = 0.0, best = 0.0, available = 0.0
        for item in selection.openings {
            let left = item.offsetMM ?? 0
            if left - start > available { available = left - start; best = start }
            start = max(start, left + (item.widthMM ?? 0))
        }
        if wall.lengthMM - start > available { available = wall.lengthMM - start; best = start }
        fields.offset = Fields.text(best + max(0, (available - w) / 2))
        fields.width = Fields.text(w)
        fields.height = kind == .door ? "2100" : "1200"
        fields.sill = kind == .door ? "0" : "900"
    }

    private func apply() {
        let invalid = copy("请填写完整的毫米数。", "Enter a number in millimetres for each field.")
        if fields.kind == .wall {
            guard let n = Fields.number(fields.length) else { issue = invalid; return }
            submit(.length(wall.id, n))
        } else {
            guard let d = Fields.number(fields.offset), let w = Fields.number(fields.width),
                  let h = Fields.number(fields.height), let s = Fields.number(fields.sill) else { issue = invalid; return }
            submit(.opening(wall.id, id: fields.id, kind: fields.kind, offset: d, width: w, height: h, sill: s))
        }
    }

    private func submit(_ edit: BuildingPlanEdit) {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                try await project.applyPlanEdit(edit, snapshot: selection.snapshot,
                                                openingFinish: fields.changedFinish ? fields.finish : nil)
                completed()
                dismiss()
            } catch let problem as BuildingPlanEdit.Problem {
                issue = problem.message(chinese: chinese)
            } catch BuildingEditorProjectError.staleBuilding {
                issue = BuildingPlanEdit.Problem.stale.message(chinese: chinese)
            } catch { issue = error.localizedDescription }
        }
    }
}
#endif
