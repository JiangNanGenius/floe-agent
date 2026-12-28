// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import FloeCAD
import FloeBuildingCAD
import FloeInteriorCore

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
    let insideSpan: BuildingInsideSpan?
    let mountID: UUID
    let model: CADBuildingDocument
    let rooms: [FloeBuildingCADRoomBinding]
    var adding: CADBuildingElement.Kind? = nil

    @MainActor func preview(_ draft: BuildingPlanLength, in project: BuildingEditorProjectSession) throws
        -> (motion: BuildingWallMotion, separates: Bool) {
        guard isCurrent(in: project), draft.span == insideSpan, insideSpan?.wall == wall else {
            throw BuildingPlanEdit.Problem.stale
        }
        let motion = try BuildingWallMotion(draft, in: model, rooms: rooms)
        let separates = try project.separatesPlanContents(motion.edit, in: model, after: motion.after,
                                                          verifyNative: false)
        return (motion, separates)
    }

    @MainActor func isCurrent(in project: BuildingEditorProjectSession) -> Bool {
        return !project.closed && project.mountID == mountID &&
            project.projectID == snapshot.recordsProjectID &&
            project.nativeDocument.buildingChangeCount == snapshot.changeCount &&
            project.state.wallRevision == snapshot.wallRevision &&
            (project.cad.manifest.building?.rooms ?? []) == rooms
    }
}

@MainActor
struct BuildingPlanInspector: View {
    let project: BuildingEditorProjectSession
    let selection: BuildingPlanSelection
    let completed: () -> Void
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var fields = Fields()
    @State private var length: BuildingPlanLength

    init(project: BuildingEditorProjectSession, selection: BuildingPlanSelection, completed: @escaping () -> Void) {
        self.project = project
        self.selection = selection
        self.completed = completed
        _length = State(initialValue: BuildingPlanLength(wall: selection.wall, span: selection.insideSpan))
    }

    @State private var saving = false
    @State private var confirmRemoval = false
    @State private var issue: String?
    private var wall: CADBuildingElement { selection.wall }
    private var chinese: Bool { locale.language.languageCode?.identifier == "zh" }
    private func copy(_ zh: String, _ en: String) -> String { chinese ? zh : en }

    private struct Fields {
        var kind: CADBuildingElement.Kind = .wall
        var id: UUID?
        var fromB = false
        var offset = ""
        var width = ""
        var height = ""
        var sill = ""
        var finish = ""
        var changedFinish = false

        static func number(_ text: String) -> Double? {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let n = Double(value.replacingOccurrences(of: ",", with: ".")), n.isFinite else { return nil }
            return n
        }
        static func text(_ value: Double) -> String {
            value.rounded() == value ? String(format: "%.0f", value) : String(value)
        }
    }

    var body: some View {
        let preview = lengthPreview
        NavigationStack {
            Form {
                Section {
                    if fields.kind == .wall {
                        wallLengthFields(preview)
                        switch preview {
                        case .invalid(let reason):
                            Label(reason, systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.secondary).accessibilityIdentifier("building.plan.previewIssue")
                        case .ready(let motion, let separates):
                            diagram(motion)
                            if separates {
                                Label(copy("家具和柜板会留在原位，与墙之间会出现间隙。确认后点“应用”。",
                                           "Furniture and cabinet panels stay in place. A gap will open at the wall. Tap Apply to continue."),
                                      systemImage: "info.circle")
                                    .font(.footnote).accessibilityIdentifier("building.plan.separation")
                            }
                            Text(length.fixedEnd == .start
                                 ? copy("门窗距各自墙起点不变。", "Openings keep their distance from each wall’s start.")
                                 : copy("平行墙的门窗留在原位，直角墙上的门窗随墙移动。",
                                        "Openings on parallel walls stay in place. The others follow their walls."))
                                .font(.footnote).foregroundStyle(.secondary)
                        case .unavailable:
                            Text(copy("固定 A，移动 B 和相连的直角墙。门窗距各自墙起点不变。",
                                      "A stays fixed. B moves with its return wall. Opening offsets from each wall’s start stay unchanged."))
                                .font(.footnote).foregroundStyle(.secondary)
                        }
                    } else {
                        openingFields
                    }
                    if let issue, !preview.blocked {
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
                    Button(copy("应用", "Apply")) { apply(preview) }
                        .disabled(preview.blocked)
                        .accessibilityIdentifier("building.plan.apply")
                }
            }
        }
        .disabled(saving).interactiveDismissDisabled(saving)
        .onAppear {
            guard fields.kind == .wall else { return }
            if let item = selection.selected { edit(item) }
            else if let kind = selection.adding { add(kind) }
        }
    }

    private enum LengthPreview {
        case unavailable
        case invalid(String)
        case ready(BuildingWallMotion, separates: Bool)

        var blocked: Bool {
            if case .invalid = self { return true }
            return false
        }
    }

    private var lengthPreview: LengthPreview {
        guard fields.kind == .wall, length.span != nil else { return .unavailable }
        guard selection.isCurrent(in: project) else { return .invalid(BuildingPlanEdit.Problem.stale.message(chinese: chinese)) }
        guard length.edit(wallID: wall.id) != nil else {
            return .invalid(copy("请填完墙长。", "Finish entering the length."))
        }
        do {
            let result = try selection.preview(length, in: project)
            return .ready(result.motion, separates: result.separates)
        } catch let problem as BuildingPlanEdit.Problem {
            return .invalid(problem.message(chinese: chinese))
        } catch {
            return .invalid(copy("无法安全调整这面墙。请检查房间和门窗。", "Check the room and its openings before resizing."))
        }
    }

    private func movement(_ motion: BuildingWallMotion) -> String {
        let side: String
        switch motion.side {
        case .left: side = copy("左墙", "Left wall")
        case .right: side = copy("右墙", "Right wall")
        case .top: side = copy("上墙", "Top wall")
        case .bottom: side = copy("下墙", "Bottom wall")
        }
        let fixed = motion.fixedEnd == .start ? "A" : "B"
        let prefix = copy("固定 \(fixed) · \(side)", "\(fixed) fixed · \(side)")
        if motion.distance == 0 { return prefix + copy("未移动", " unchanged") }
        let amount = motion.distance < 0.01 ? "< 0.01" : BuildingRoomOutline.mm(motion.distance)
        let direction = motion.outward ? copy("向外移", " moves out") : copy("向内移", " moves in")
        return "\(prefix)\(direction) \(amount) mm"
    }

    private func drawMotion(_ motion: BuildingWallMotion, context: inout GraphicsContext, size: CGSize) {
        guard let p = motion.projection(in: size) else { return }
        func segment(_ a: CGPoint, _ b: CGPoint) -> Path {
            var line = Path()
            line.move(to: a)
            line.addLine(to: b)
            return line
        }
        if motion.distance > 0 {
            for edge in motion.before {
                let old = segment(p.screen(edge.a), p.screen(edge.b))
                context.stroke(old, with: .color(.secondary), style: StrokeStyle(lineWidth: 2, dash: [4, 4]))
            }
        }
        for edge in motion.after {
            let line = segment(p.screen(edge.a), p.screen(edge.b))
            let moving = edge.id == motion.movingWall.id
            let width: CGFloat = moving ? 5 : (edge.id == motion.wall.id ? 3 : 1.5)
            context.stroke(line, with: .color(moving ? .accentColor : .primary), lineWidth: width)
        }
        let a = p.screen(motion.wall.a), b = p.screen(motion.wall.b)
        let keepA = motion.fixedEnd == .start
        let anchor = keepA ? a : b
        let start = p.screen(keepA ? motion.oldWall.b : motion.oldWall.a)
        let finish = keepA ? b : a
        let vector = CGVector(dx: finish.x - start.x, dy: finish.y - start.y)
        let length = hypot(vector.dx, vector.dy)
        if length >= 12 {
            let dx = vector.dx / length, dy = vector.dy / length
            let offset = motion.horizontal ? CGVector(dx: 0, dy: -12) : CGVector(dx: -12, dy: 0)
            let tail = CGPoint(x: start.x + offset.dx, y: start.y + offset.dy)
            let tip = CGPoint(x: finish.x + offset.dx, y: finish.y + offset.dy)
            var arrow = segment(tail, tip)
            for sign in [CGFloat(-1), CGFloat(1)] {
                arrow.move(to: tip)
                arrow.addLine(to: CGPoint(x: tip.x - dx * 6 + sign * dy * 4,
                                          y: tip.y - dy * 6 - sign * dx * 4))
            }
            context.stroke(arrow, with: .color(.primary), lineWidth: 1.5)
        }
        for (label, point, other) in [("A", a, b), ("B", b, a)] {
            let dx: CGFloat = motion.horizontal ? (point.x < other.x ? -17 : 17) : 0
            let dy: CGFloat = motion.horizontal ? 0 : (point.y < other.y ? -17 : 17)
            let centre = CGPoint(x: point.x + dx, y: point.y + dy)
            if point == anchor {
                let box = CGRect(x: centre.x - 10, y: centre.y - 10, width: 20, height: 20)
                context.stroke(Path(ellipseIn: box), with: .color(.primary), lineWidth: 1.5)
            }
            context.draw(Text(verbatim: label).font(.system(size: 13, weight: .bold)), at: centre)
        }
    }

    private func diagram(_ motion: BuildingWallMotion) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(movement(motion), systemImage: "lock.fill")
                .font(.subheadline.weight(.medium)).monospacedDigit()
            Canvas { context, size in
                drawMotion(motion, context: &context, size: size)
            }
            .frame(height: 164)
            .accessibilityHidden(true)
            Text(motion.distance == 0
                 ? copy("圆圈标出固定端，粗线标出随动墙。", "The circle marks the fixed end. The thick line marks the wall that will move.")
                 : copy("圆圈为固定端，虚线为原位，粗实线为随动墙的新位置。", "The circle marks the fixed end. The dashed line shows the original position and the thick line shows the new one."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("building.plan.motion")
    }

    @ViewBuilder private func wallLengthFields(_ preview: LengthPreview) -> some View {
        if length.span != nil {
            Picker(copy("长度基准", "Measure between"), selection: Binding(
                get: { length.inside },
                set: { inside in
                    if length.select(inside: inside) { issue = nil }
                    else { issue = copy("请先填完当前长度。", "Finish entering the length first.") }
                }
            )) {
                Text(copy("室内净尺寸", "Inside faces")).tag(true)
                Text(copy("中心线", "Centrelines")).tag(false)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("building.plan.reference")
            Picker(copy("固定端", "Fixed end"), selection: $length.fixedEnd) {
                Text(copy("固定 A", "Fix A")).tag(InteriorWallEndpoint.start)
                Text(copy("固定 B", "Fix B")).tag(InteriorWallEndpoint.end)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("building.plan.fixedEnd")
            .onChange(of: length.fixedEnd) { _, _ in issue = nil }
        }
        if length.inside {
            field(copy("室内净尺寸", "Inside length"), $length.text, "inside")
        } else {
            field(copy("中心线长度", "Centreline length"), $length.text, "length")
        }
        if !preview.blocked, let other = length.alternate {
            Text(length.inside ? copy("中心线长度 \(other)", "Centreline length \(other)")
                               : copy("室内净尺寸 \(other)", "Inside length \(other)"))
                .font(.footnote).foregroundStyle(.secondary)
                .accessibilityIdentifier("building.plan.equivalent")
        } else if length.span == nil {
            Text(copy("无法确定唯一可调整的室内边界。请用中心线修改墙长。",
                      "No single inside span can be adjusted here. Use the centreline length."))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private var limits: BuildingOpeningLimits {
        selection.insideSpan?.openingLimits ?? .init(start: 0, length: wall.lengthMM)
    }

    private func changeEnd(_ fromB: Bool) {
        guard fromB != fields.fromB else { return }
        guard let value = Fields.number(fields.offset), let width = Fields.number(fields.width) else {
            issue = copy("先填完距离和净宽。", "Enter the distance and opening width first.")
            return
        }
        fields.offset = Fields.text(limits.length - value - width)
        fields.fromB = fromB
        issue = nil
    }

    @ViewBuilder private var openingFields: some View {
        let inside = selection.insideSpan != nil
        Text(inside ? copy("从室内墙角量到门窗近边，底距从墙底量起。", "Measure to the nearest opening edge from the inside corner. Measure the sill from the wall base.")
                    : copy("从墙中心线端点量到门窗近边。", "Measure from the centreline endpoint to the nearest opening edge."))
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
        Picker(copy("定位基准", "Reference"), selection: Binding(get: { fields.fromB }, set: changeEnd)) {
            Text(inside ? copy("A 端墙角", "Corner A") : copy("A 端点", "End A")).tag(false)
            Text(inside ? copy("B 端墙角", "Corner B") : copy("B 端点", "End B")).tag(true)
        }
        .pickerStyle(.segmented)
        .accessibilityIdentifier("building.plan.openingEnd")
        field(fields.fromB ? copy("距 B 端", "From B") : copy("距 A 端", "From A"), $fields.offset, "offset")
        field(copy("净宽", "Width"), $fields.width, "width")
        field(copy("洞口高度", "Height"), $fields.height, "height")
        field(copy("底距", "Sill"), $fields.sill, "sill")
        if let w = Fields.number(fields.width), let d = Fields.number(fields.offset), w > 1 {
            let remaining = limits.length - d - w
            LabeledContent(fields.fromB ? copy("距 A 端", "To A") : copy("距 B 端", "To B"), value: String(format: "%.2f mm", remaining))
                .foregroundStyle(remaining < 0 ? Color.red : Color.secondary)
            Button(copy("沿墙居中", "Centre on wall")) {
                fields.offset = Fields.text((limits.length - w) / 2)
                issue = nil
            }.disabled(w > limits.length)
        }
    }

    private func field(_ label: String, _ text: Binding<String>, _ key: String) -> some View {
        LabeledContent(label) {
            TextField("mm", text: text).keyboardType(.numbersAndPunctuation)
                .onChange(of: text.wrappedValue) { _, _ in
                    if fields.kind != .wall { issue = nil }
                }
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
        fields.fromB = false
        fields.offset = Fields.text((item.offsetMM ?? 0) - limits.start)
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
        fields.fromB = false
        fields.offset = Fields.text(limits.proposedOffset(width: w, openings: selection.openings) - limits.start)
        fields.width = Fields.text(w)
        fields.height = kind == .door ? "2100" : "1200"
        fields.sill = kind == .door ? "0" : "900"
    }

    private func apply(_ preview: LengthPreview) {
        let invalid = copy("请填写完整的毫米数。", "Enter a number in millimetres for each field.")
        if fields.kind == .wall {
            switch preview {
            case .invalid: return
            case .ready(let motion, _): submit(motion.edit)
            case .unavailable:
                guard let change = length.edit(wallID: wall.id) else { issue = invalid; return }
                submit(change)
            }
        } else {
            guard let d = Fields.number(fields.offset), let w = Fields.number(fields.width),
                  let h = Fields.number(fields.height), let s = Fields.number(fields.sill) else { issue = invalid; return }
            var offset = limits.offset(distance: d, width: w, fromB: fields.fromB)
            // Preserve a legacy opening on finish-only edits, including the original precision.
            if let old = selection.openings.first(where: { $0.id == fields.id }),
               let prior = old.offsetMM, old.widthMM == w, abs(offset - prior) < 1e-7 {
                offset = prior
            } else if !limits.accepts(offset: offset, width: w) {
                issue = copy("门窗超出墙段，请减小距离或净宽。", "Reduce the offset or width to fit the opening on this wall.")
                return
            }
            submit(.opening(wall.id, id: fields.id, kind: fields.kind, offset: offset, width: w, height: h, sill: s))
        }
    }

    private func submit(_ edit: BuildingPlanEdit) {
        guard !saving else { return }
        saving = true
        Task { @MainActor in
            defer { saving = false }
            do {
                guard selection.isCurrent(in: project) else { throw BuildingPlanEdit.Problem.stale }
                try await project.applyPlanEdit(edit, snapshot: selection.snapshot,
                                                openingFinish: fields.changedFinish ? fields.finish : nil)
                completed()
                dismiss()
            } catch {
                issue = Self.submissionMessage(error, chinese: chinese)
            }
        }
    }

    static func submissionMessage(_ error: Error, chinese: Bool) -> String {
        if let problem = error as? BuildingPlanEdit.Problem { return problem.message(chinese: chinese) }
        if let projectError = error as? BuildingEditorProjectError, case .staleBuilding = projectError {
            return BuildingPlanEdit.Problem.stale.message(chinese: chinese)
        }
        if let gate = error as? BuildingPartitionGate.Issue {
            if gate == .cross {
                return chinese ? "墙体交叉，请先检查墙体连接。" : "Walls cross here. Check the wall joints first."
            }
            return gate.message(chinese)
        }
        if let reason = error as? BuildingRoomTopology.Issue {
            switch reason {
            case .opening:
                return chinese ? "请检查门窗是否在同一段房间边界内，调整位置或净宽。"
                    : "Keep the opening within one room boundary. Adjust its position or width."
            case .boundary:
                return chinese ? "无法确认房间边界。请检查墙体连接后重新选择。"
                    : "The room boundary is unclear. Check the wall joints and reselect the wall."
            default: return reason.message(chinese)
            }
        }
        return error.localizedDescription
    }
}
#endif
