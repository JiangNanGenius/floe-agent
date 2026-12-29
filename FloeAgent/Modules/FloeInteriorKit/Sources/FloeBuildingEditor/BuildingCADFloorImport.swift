// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import SwiftUI
import FloeCAD

enum CADFloorImportIssue: Error {
    case target, occupied, legacy, invalid, lines, skipped, overlap, evidence
    func message(_ zh: Bool) -> String {
        switch self {
        case .target: zh ? "工程或楼层已变更，请重新导入。" : "The project or floor changed. Reopen the drawing."
        case .occupied: zh ? "请选择没有建筑构件的楼层。新墙不能与其他楼层重叠。" : "Choose an empty floor with no overlapping storeys."
        case .legacy: zh ? "请先在副本中更新旧墙角，再导入。" : "Update the wall corners in a copy before importing."
        case .invalid: zh ? "请核对图纸单位、比例、墙厚和墙高。墙高不能超过层高。" : "Check units, scale, thickness and height. Walls must fit the storey."
        case .lines: zh ? "请选择 1 至 256 条直墙中心线，每段至少 1 毫米。" : "Select 1–256 straight wall centre lines at least 1 mm long."
        case .skipped: zh ? "请确认略过曲线及不支持的图元。" : "Confirm skipping curves and unsupported objects."
        case .overlap: zh ? "墙线重叠或间距过小，请保留单条中心线或调整墙厚。" : "Walls overlap. Keep one centre line per wall or reduce the thickness."
        case .evidence: zh ? "图元编号与工程中另一份源图冲突，无法可靠区分来源。" : "Entity IDs overlap another source drawing. The source cannot be identified reliably."
        }
    }
}

struct CADFloorImportOptions: Equatable {
    enum Unit: String, CaseIterable {
        case source, mm, cm, m, inch = "in", foot = "ft"
        func millimetres(_ source: Double?) -> Double? {
            switch self {
            case .source: source
            case .mm: 1
            case .cm: 10
            case .m: 1000
            case .inch: 25.4
            case .foot: 304.8
            }
        }
    }

    var unit: Unit = .source
    var multiplier = "1"
    var thickness = "200"
    var height: String
    var layer: String?
    var acceptSkipped = false

    static func number(_ text: String) -> Double? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let n = Double(raw.replacingOccurrences(of: ",", with: ".")), n.isFinite, n > 0 else { return nil }
        return n
    }

    func scale(_ input: CADSketchTransferEnvelope) -> Double? {
        guard let mm = unit.millimetres(input.placement?.unitScaleMM ?? input.snapshot.unitScaleMM),
              let ratio = Self.number(multiplier), (mm * ratio).isFinite, mm * ratio > 0 else { return nil }
        return mm * ratio
    }

    struct Counts {
        let lines: Int
        let skipped: Int
        let otherLayers: Int
    }

    func counts(_ snapshot: CADSketchTransferSnapshot) -> Counts {
        var lines = 0, skipped = 0, others = 0
        for curve in snapshot.curves {
            if let layer, curve.layer != layer { others += 1 }
            else if curve.kind == .line { lines += 1 }
            else { skipped += 1 }
        }
        for item in snapshot.omissions {
            if let layer, item.layer != layer { others += 1 } else { skipped += 1 }
        }
        return Counts(lines: lines, skipped: skipped, otherLayers: others)
    }

    // Validate the whole input before narrowing it. The original bytes, checksum,
    // handles and plane stay in the CAD source record, never a regenerated DXF.
    func prepare(_ input: CADSketchTransferEnvelope, storeyHeight: Double) throws
        -> (source: CADSketchTransferEnvelope, thickness: Double, height: Double) {
        try input.validate()
        guard input.purpose == .buildingFloorplan,
              let factor = scale(input), let width = Self.number(thickness), (1...100_000).contains(width),
              let h = Self.number(height), h >= 1, h <= storeyHeight else { throw CADFloorImportIssue.invalid }
        let summary = counts(input.snapshot)
        guard (1...256).contains(summary.lines) else { throw CADFloorImportIssue.lines }
        guard summary.skipped == 0 || acceptSkipped else { throw CADFloorImportIssue.skipped }
        var source = input
        if let layer {
            source.snapshot.curves.removeAll { $0.layer != layer }
            source.snapshot.omissions.removeAll { $0.layer != layer }
            let included = Set(source.snapshot.curves.map(\.handle) + source.snapshot.omissions.map(\.handle))
            source.snapshot.selectedHandles.removeAll { !included.contains($0) }
            source.snapshot.selectedLayers = [layer]
        }
        var placement = input.placement ?? CADSketchTransferPlacement(target: .top)
        placement.target = .top
        placement.unitScaleMM = factor
        placement.acceptOmissions = acceptSkipped
        source.placement = placement
        try source.validate()
        return (source, width, h)
    }
}

struct CADFloorWallBand {
    let corners: [SIMD2<Double>]
    let axis: SIMD2<Double>

    init(_ wall: CADBuildingElement, joints: CADWallJoints) throws {
        guard wall.lengthMM >= 1 else { throw CADFloorImportIssue.lines }
        let a = joints.runs[wall.id]?.a ?? wall.a
        let b = joints.runs[wall.id]?.b ?? wall.b
        let start = SIMD2(a[0],a[1]), end = SIMD2(b[0],b[1])
        let direction = (end-start) / hypot(end.x-start.x, end.y-start.y)
        let normal = SIMD2(-direction.y,direction.x) * (wall.thicknessMM / 2)
        axis = direction
        corners = [start+normal,end+normal,end-normal,start-normal]
    }

    static func checked(_ walls: [CADBuildingElement]) throws -> [Self] {
        let joints = CADWallJoints(walls)
        var bands: [Self] = []
        for wall in walls {
            try BuildingPartitionGate.validate(wall, against: walls)
            let band = try Self(wall, joints: joints)
            for other in bands where abs(band.axis.x * other.axis.y - band.axis.y * other.axis.x) < 1e-9 {
                if BuildingRoomClearance.Part(band.corners, 0, 1).overlaps(.init(other.corners, 0, 1)) {
                    throw CADFloorImportIssue.overlap
                }
            }
            bands.append(band)
        }
        return bands
    }
}

struct BuildingCADFloorImport: View {
    let project: BuildingEditorProjectSession
    let snapshot: BuildingWallSnapshot
    let storeyID: UUID
    let transfer: CADSketchTransferEnvelope

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var mount: UUID
    @State private var originalFloor: UUID
    @State private var options: CADFloorImportOptions
    @State private var preview: CADFloorPreview?
    @State private var failure: String?
    @State private var operation: Task<Void, Never>?

    init(project: BuildingEditorProjectSession, snapshot: BuildingWallSnapshot, storeyID: UUID,
         transfer: CADSketchTransferEnvelope) {
        self.project = project
        self.snapshot = snapshot
        self.storeyID = storeyID
        self.transfer = transfer
        _mount = State(initialValue: project.mountID)
        _originalFloor = State(initialValue: storeyID)
        let level = snapshot.storeys.first { $0.id == storeyID }
        _options = State(initialValue: CADFloorImportOptions(height: String(level?.heightMM ?? 0)))
    }

    private var zh: Bool { locale.language.languageCode?.identifier == "zh" }
    private func copy(_ cn: String, _ en: String) -> String { zh ? cn : en }
    private var current: Bool {
        project.mountID == mount && !project.closed && storeyID == originalFloor
    }

    var body: some View {
        let snapshotData = transfer.snapshot
        let counts = options.counts(snapshotData)
        let layers = Set(snapshotData.curves.filter { $0.kind == .line }.map(\.layer)).sorted()
        NavigationStack {
            Form {
                Section {
                    Text(transfer.sourceName).font(.headline)
                    LabeledContent(copy("目标楼层", "Target floor"),
                                   value: snapshot.storeys.first { $0.id == storeyID }?.name ?? "—")
                    if layers.count > 1 {
                        Picker(copy("图层", "Layer"), selection: $options.layer) {
                            Text(copy("全部图层", "All layers")).tag(String?.none)
                            ForEach(layers, id: \.self) { layer in
                                Text(layer.isEmpty ? copy("未命名", "Unnamed") : layer).tag(Optional(layer))
                            }
                        }.accessibilityIdentifier("building.import.layer")
                    } else if let layer = layers.first {
                        LabeledContent(copy("直线图层", "Line layer"), value: layer)
                    }
                    LabeledContent(copy("直线", "Straight lines"), value: String(counts.lines))
                    if counts.otherLayers > 0 {
                        LabeledContent(copy("不导入的其他图层图元", "Excluded on other layers"), value: String(counts.otherLayers))
                    }
                    if counts.skipped > 0 {
                        LabeledContent(copy("曲线及不支持的图元", "Curves and unsupported objects"), value: String(counts.skipped))
                        Toggle(copy("确认略过这些图元", "Skip these objects"), isOn: $options.acceptSkipped)
                            .accessibilityIdentifier("building.import.skip")
                    }
                } footer: {
                    Text(copy("仅在空白层生成直墙，每条直线作为一条墙中心线。请避开双线墙、标注和家具。完整源图会保存在工程中。",
                              "Use an empty floor. Each straight line becomes a wall centre line. Exclude double outlines, dimensions and furniture. The full source drawing stays in the project."))
                }
                Section {
                    Picker(copy("图纸单位", "Drawing units"), selection: $options.unit) {
                        Text(transfer.placement?.unitScaleMM == nil && snapshotData.unitScaleMM == nil
                             ? copy("请选择", "Choose units") : copy("沿用图纸", "From drawing") + " · " + snapshotData.unitName)
                            .tag(CADFloorImportOptions.Unit.source)
                        ForEach(CADFloorImportOptions.Unit.allCases.dropFirst(), id: \.self) { unit in
                            Text(unit.rawValue).tag(unit)
                        }
                    }.accessibilityIdentifier("building.import.units")
                    field(copy("比例倍数", "Scale multiplier"), $options.multiplier, "scale")
                    if let mm = options.scale(transfer) {
                        LabeledContent(copy("每图纸单位", "Per drawing unit"), value: mm.formatted() + " mm")
                    }
                    field(copy("墙厚 (mm)", "Wall thickness (mm)"), $options.thickness, "thickness")
                    field(copy("墙高 (mm)", "Wall height (mm)"), $options.height, "height")
                } footer: {
                    Text(copy("实际尺寸图用 1。若图中长度是实际的 1/100，请填 100。",
                              "Use 1 for actual size. If drawn at one hundredth of actual size, enter 100."))
                }
                Section {
                    if !(1...256).contains(counts.lines) {
                        Text(CADFloorImportIssue.lines.message(zh)).foregroundStyle(.secondary)
                    }
                    Button(copy("预览直墙", "Preview walls")) { makePreview() }
                        .disabled(!current || project.busy || options.scale(transfer) == nil ||
                            !(1...256).contains(counts.lines) || (counts.skipped > 0 && !options.acceptSkipped))
                        .accessibilityIdentifier("building.import.preview")
                    if let failure { Text(failure).foregroundStyle(.red).textSelection(.enabled) }
                    if let preview, preview.options == options {
                        CADFloorPreviewDrawing(bands: preview.bands)
                        Text(copy("生成 \(preview.walls.count) 段直墙，可一次撤销。", "Create \(preview.walls.count) walls in one undo step."))
                            .font(.footnote)
                    }
                }
            }
            .disabled(operation != nil)
            .navigationTitle(copy("导入 CAD 户型图", "Import CAD floor plan"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(copy("取消", "Cancel")) { operation?.cancel(); dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(copy("生成墙体", "Create walls")) { commit() }
                        .disabled(!current || preview?.options != options || project.busy || operation != nil)
                        .accessibilityIdentifier("building.import.generate")
                }
            }
        }
        .onChange(of: options.layer) { _,_ in options.acceptSkipped = false }
        .onChange(of: options) { _,_ in preview = nil; failure = nil }
        .onChange(of: snapshot) { _,_ in operation?.cancel(); dismiss() }
        .onChange(of: transfer) { _,_ in operation?.cancel(); dismiss() }
        .onChange(of: current) { _, ok in if !ok { operation?.cancel(); dismiss() } }
        .onDisappear { operation?.cancel() }
    }

    private func field(_ title: String, _ value: Binding<String>, _ id: String) -> some View {
        LabeledContent(title) {
            TextField(title, text: value).multilineTextAlignment(.trailing).keyboardType(.decimalPad)
                .accessibilityIdentifier("building.import." + id)
        }
    }
    private func makePreview() {
        do {
            preview = try project.previewCADFloor(transfer, options: options, snapshot: snapshot, mount: mount, storeyID: originalFloor)
            failure = nil
        } catch { report(error) }
    }
    private func commit() {
        guard operation == nil, current, let preview, preview.options == options, preview.snapshot == snapshot else { return }
        operation = Task { @MainActor in
            defer { operation = nil }
            do {
                try Task.checkCancellation()
                guard current, options == preview.options else { throw CADFloorImportIssue.target }
                try await project.applyCADFloor(preview, storeyID: storeyID)
                dismiss()
            } catch is CancellationError { return }
            catch { report(error) }
        }
    }
    private func report(_ error: Error) {
        preview = nil
        switch error {
        case let issue as CADFloorImportIssue: failure = issue.message(zh)
        case let issue as BuildingPartitionGate.Issue: failure = issue.message(zh)
        case let issue as BuildingRoomTopology.Issue: failure = issue.message(zh)
        default: failure = copy("无法生成墙体。请检查图层、尺寸和工程状态。", "Could not create walls. Check the layer, dimensions and project state.")
        }
    }
}

private struct CADFloorPreviewDrawing: View {
    let bands: [CADFloorWallBand]
    var body: some View {
        let points = bands.flatMap(\.corners)
        let xs = points.map(\.x), ys = points.map(\.y)
        let left = xs.min() ?? 0, bottom = ys.min() ?? 0
        let width = (xs.max() ?? 0) - left, depth = (ys.max() ?? 0) - bottom
        VStack {
            Canvas { context, size in
                let ratio = max(width / max(Double(size.width) - 24, 1), depth / max(Double(size.height) - 24, 1), 0.0001)
                let view = WallPlanProjection(size: size, centre: [left + width/2, bottom + depth/2], mmPerPoint: ratio)
                for band in bands {
                    var path = Path()
                    path.addLines(band.corners.map { view.screen([$0.x,$0.y]) })
                    path.closeSubpath()
                    context.fill(path, with: .color(.accentColor))
                    context.stroke(path, with: .color(.primary), lineWidth: 0.5)
                }
            }.frame(height: 230).accessibilityHidden(true)
            Text(width.formatted() + " × " + depth.formatted() + " mm").monospacedDigit().font(.caption)
        }
    }
}
#endif
