// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers
import FloeCAD
import FloeBuildingProject

struct BuildingFloorImportTarget: Identifiable {
    let id = UUID()
    let mount: UUID
    let snapshot: BuildingWallSnapshot
    let floor: BuildingWallSnapshot.Storey
    let previous: BuildingPlanUnderlay?
    let locked: Bool
}

struct BuildingFloorImportSheet: View {
    let project: BuildingEditorProjectSession
    let target: BuildingFloorImportTarget
    let selectedFloor: UUID?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var choosing = false
    @State private var transfer: CADSketchTransferEnvelope?
    @State private var pdf: Data?
    @State private var total = 1
    @State private var page: BuildingPlanUnderlay?
    @State private var bytes: Data?
    @State private var preview: CGImage?
    @State private var scaling = ""
    @State private var x = "0"
    @State private var y = "0"
    @State private var endpoint = 0
    @State private var removing = false
    @State private var work: Task<Void, Never>?
    @State private var issue: String?
    @State private var started = false
    @State private var storing = false

    private func t(_ zh: String, _ en: String) -> String { locale.language.languageCode?.identifier == "zh" ? zh : en }
    private var allowCAD: Bool { project.decodePlan != nil && !target.locked }
    private var types: [UTType] {
        var result: [UTType] = project.renderPlan == nil ? [] : [.pdf]
        if allowCAD {
            for ext in ["dwg", "dxf"] {
                if let type = UTType(filenameExtension: ext), !type.isDynamic { result.append(type) }
                else if !result.contains(.data) { result.append(.data) }
            }
        }
        return result
    }
    private var calibrated: BuildingPlanUnderlay? {
        func number(_ s: String) -> Double? {
            guard s.utf8.count <= 24 else { return nil }
            return Double(s.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: ",", with: "."))
        }
        guard var p = page, let length = number(scaling), let ox = number(x), let oy = number(y) else { return nil }
        p.origin = CGPoint(x: ox, y: oy)
        p.distanceMM = length
        return p.isValid ? p : nil
    }

    var body: some View {
        Group {
            if let transfer, let selectedFloor {
                BuildingCADFloorImport(project: project, snapshot: target.snapshot, storeyID: selectedFloor, transfer: transfer)
            } else { panel }
        }
        .onDisappear { work?.cancel() }
    }

    private var panel: some View {
        NavigationStack {
            Form {
                Section {
                    Button { choosing = true } label: {
                        Label(t("选择户型图", "Choose floor plan"), systemImage: "folder")
                    }
                    .accessibilityIdentifier("building.plan.choose")
                } header: { Text(target.floor.name) } footer: {
                    if project.renderPlan != nil {
                        Text(t("PDF 最多 32 MB，仅保存所选页作为描墙底图。", "PDF up to 32 MB. Only the selected page is saved for tracing."))
                    }
                    if allowCAD {
                        Text(t("DWG、DXF 最多 10 MB，可预览并选择墙体中心线。", "DWG or DXF up to 10 MB. Preview and select wall centerlines."))
                    } else if target.locked {
                        Text(t("请先解锁墙体再导入 CAD。", "Unlock walls to import CAD."))
                    }
                }
                if let issue { Text(issue).foregroundStyle(.red) }
                if let page, let preview { calibration(page, image: preview) }
                if target.previous != nil {
                    Button(t("移除本层底图", "Remove floor underlay"), role: .destructive) { removing = true }
                        .confirmationDialog(t("移除底图并保留已画的墙？", "Remove the underlay and keep the walls?"), isPresented: $removing, titleVisibility: .visible) {
                            Button(t("移除", "Remove"), role: .destructive) { save(nil) }
                        }
                }
            }
            .disabled(work != nil)
            .overlay {
                if work != nil { ProgressView().padding().background(.regularMaterial, in: Circle()) }
            }
            .navigationTitle(t("导入户型图", "Import floor plan"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("取消", "Cancel")) { work?.cancel(); dismiss() }.disabled(storing)
                }
                if page != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(t("应用", "Apply")) { if let p = calibrated { save(p) } }
                            .disabled(work != nil || calibrated == nil)
                            .accessibilityIdentifier("building.plan.apply")
                    }
                }
            }
        }
        .interactiveDismissDisabled(storing)
        .fileImporter(isPresented: $choosing, allowedContentTypes: types) { result in
            switch result {
            case .success(let url): open(url)
            case .failure: issue = t("无法打开文件，请重新选择。", "Unable to open the file. Choose another.")
            }
        }
        .onAppear {
            guard !started else { return }
            started = true
            guard let p = target.previous else { return }
            let root = project.workingCopy.assetResourcesDirectoryURL
            run {
                let image = try await Task.detached { try p.load(at: root) }.value
                try check()
                preview = image
                page = p
                scaling = String(p.distanceMM)
                x = String(Double(p.origin.x))
                y = String(Double(p.origin.y))
            }
        }
    }

    @ViewBuilder private func calibration(_ p: BuildingPlanUnderlay, image: CGImage) -> some View {
        Section {
            if let pdf, total > 1 {
                Picker(t("页码", "Page"), selection: Binding(get: { p.page }, set: { index in
                    run { try await show(pdf, index: index) }
                })) {
                    ForEach(1...total, id: \.self) { i in Text("\(i) / \(total)").tag(i) }
                }
            } else { Text(t("第 \(p.page) 页", "Page \(p.page)")) }
            Picker(t("定标点", "Scale point"), selection: $endpoint) {
                Text(t("起点 A", "Start A")).tag(0)
                Text(t("终点 B", "End B")).tag(1)
            }.pickerStyle(.segmented)
            PlanScalePicker(image: image, a: p.a, b: p.b, endpoint: $endpoint) { index, point in
                if index == 0 { page?.a = point } else { page?.b = point }
            }
            .frame(height: 280)
            .listRowInsets(EdgeInsets())
            DisclosureGroup(t("微调定标点", "Fine-tune points")) {
                Text(t("每次移动一个原图像素", "Move one image pixel at a time"))
                    .font(.caption).foregroundStyle(.secondary)
                nudges(p)
            }
            LabeledContent(t("实际长度（毫米）", "Length (mm)")) {
                TextField("3000", text: $scaling).keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("building.plan.length")
            }
            if let c = calibrated {
                Text(t("底图尺寸", "Page size") + String(format: "  %.0f × %.0f mm", c.width, c.height))
                    .monospacedDigit().font(.callout)
            } else if !scaling.isEmpty {
                Text(t("请拉开两点，检查长度和坐标。", "Separate the points and check the length and coordinates."))
                    .foregroundStyle(.orange)
            }
        } header: { Text(t("在已知长度的两端点按或拖动 A、B", "Tap or drag A and B to mark a known length")) }
        Section {
            DisclosureGroup(t("起点 A 在平面的位置（毫米）", "Start A in the plan (mm)")) {
                LabeledContent("X") { TextField("X", text: $x).multilineTextAlignment(.trailing) }
                LabeledContent("Y") { TextField("Y", text: $y).multilineTextAlignment(.trailing) }
            }
            Toggle(t("显示底图", "Show underlay"), isOn: Binding(get: { p.visible }, set: { page?.visible = $0 }))
            LabeledContent(t("不透明度", "Opacity")) {
                Slider(value: Binding(get: { p.opacity }, set: { page?.opacity = $0 }), in: 0.1...1)
            }
        } footer: { Text(t("应用后用「画墙」沿底图描画。调整底图不会移动现有墙体。", "Apply, then use Draw walls to trace. Adjusting the underlay keeps existing walls in place.")) }
    }

    private func nudges(_ p: BuildingPlanUnderlay) -> some View {
        let point = endpoint == 0 ? p.a : p.b
        return HStack(spacing: 4) {
            Text(endpoint == 0 ? "A" : "B").font(.headline.monospaced())
            Spacer()
            nudge(t("左移", "Left"), "arrow.left", point, dx: -1 / Double(p.pixelsWide))
            nudge(t("上移", "Up"), "arrow.up", point, dy: -1 / Double(p.pixelsHigh))
            nudge(t("下移", "Down"), "arrow.down", point, dy: 1 / Double(p.pixelsHigh))
            nudge(t("右移", "Right"), "arrow.right", point, dx: 1 / Double(p.pixelsWide))
        }
        .buttonStyle(.borderless)
    }

    private func nudge(_ title: String, _ symbol: String, _ p: CGPoint, dx: Double = 0, dy: Double = 0) -> some View {
        let next = CGPoint(x: min(1, max(0, p.x + dx)), y: min(1, max(0, p.y + dy)))
        return Button {
            if endpoint == 0 { page?.a = next } else { page?.b = next }
        } label: {
            Image(systemName: symbol).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .accessibilityLabel(title)
        .disabled(next == p)
    }

    private func check() throws {
        try Task.checkCancellation()
        guard selectedFloor == target.floor.id, target.mount == project.mountID, !project.closed,
              !project.nativeDocument.isClosed, !project.nativeDocument.isReadOnly,
              project.state.planUnderlays?[target.floor.id.uuidString] == target.previous,
              try project.wallSnapshot() == target.snapshot else { throw BuildingEditorProjectError.staleBuilding }
    }

    private func run(_ block: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        issue = nil
        work = Task { @MainActor in
            defer { storing = false; work = nil }
            do { try check(); try await block() }
            catch is CancellationError {}
            catch {
                guard !Task.isCancelled else { return }
                if let message = (error as? LocalizedError)?.errorDescription { issue = message }
                else { issue = t("无法读取或保存户型图，请检查文件格式和大小后重试。", "Check the file format and size, then retry.") }
            }
        }
    }

    private func open(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        let isPDF = ext == "pdf"
        guard (isPDF && project.renderPlan != nil) || (allowCAD && ["dwg","dxf"].contains(ext)) else {
            issue = t("请选择支持的户型图文件。", "Choose a supported floor plan file.")
            return
        }
        run {
            let bytes = try await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                return try BuildingPlanUnderlay.read(url, limit: (isPDF ? 32 : 10) * 1024 * 1024)
            }.value
            try check()
            if isPDF { try await show(bytes, index: 1) }
            else if let decode = project.decodePlan {
                let result = try await decode(bytes, url.lastPathComponent)
                try check()
                transfer = result
            }
        }
    }

    private func show(_ data: Data, index: Int) async throws {
        guard let render = project.renderPlan else { return }
        let result = try await render(data, index)
        try check()
        let (p, image) = try await Task.detached { try BuildingPlanUnderlay.decode(result.image, page: index) }.value
        try check()
        total = result.pages
        pdf = data
        bytes = result.image
        page = p
        preview = image
        scaling = ""
        endpoint = 0
        x = "0"
        y = "0"
    }

    private func save(_ p: BuildingPlanUnderlay?) {
        run {
            storing = true
            try await project.setPlanUnderlay(p, bytes: bytes, for: target.floor.id, mount: target.mount,
                                               snapshot: target.snapshot, previous: target.previous)
            dismiss()
        }
    }
}

private struct PlanScalePicker: View {
    let image: CGImage
    let a: CGPoint
    let b: CGPoint
    @Binding var endpoint: Int
    let move: (Int, CGPoint) -> Void
    @State private var dragging: Int?

    var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            let scale = max(0.001, min((size.width - 32) / CGFloat(image.width), (size.height - 32) / CGFloat(image.height)))
            let w = CGFloat(image.width) * scale, h = CGFloat(image.height) * scale
            let rect = CGRect(x: (size.width - w) / 2, y: (size.height - h) / 2, width: w, height: h)
            let points = [a,b].map { CGPoint(x: rect.minX + $0.x * w, y: rect.minY + $0.y * h) }
            ZStack {
                Image(decorative: image, scale: 1).resizable().frame(width: w, height: h)
                    .position(x: rect.midX, y: rect.midY)
                Path { path in path.move(to: points[0]); path.addLine(to: points[1]) }
                    .stroke(.blue, style: StrokeStyle(lineWidth: 2, dash: [5,3]))
                ForEach(0..<2, id: \.self) { index in
                    let center = points[index]
                    Circle().stroke(.white, lineWidth: 4).frame(width: 16, height: 16)
                        .overlay(Circle().stroke(Color.blue, lineWidth: 2))
                        .overlay(Circle().fill(Color.blue).frame(width: 3, height: 3))
                        .position(center)
                    Text(index == 0 ? "A" : "B").font(.caption.bold()).foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(index == endpoint ? Color.blue : .black, in: Circle())
                        .position(x: center.x, y: center.y + (center.y >= 36 ? -22 : 22))
                }
                if let dragging {
                    let center = points[dragging]
                    Image(decorative: image, scale: 1).resizable()
                        .frame(width: w * 3, height: h * 3)
                        .offset(x: (rect.midX - center.x) * 3, y: (rect.midY - center.y) * 3)
                        .frame(width: 94, height: 94).background(.white).clipShape(Circle())
                        .overlay(Circle().stroke(.blue, lineWidth: 2))
                        .overlay(Image(systemName: "plus").foregroundStyle(.blue))
                        .position(x: center.x < size.width / 2 ? size.width - 53 : 53, y: 54)
                        .accessibilityHidden(true)
                }
            }
            .frame(width: size.width, height: size.height)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { gesture in
                if dragging == nil {
                    let d = points.map { hypot($0.x - gesture.startLocation.x, $0.y - gesture.startLocation.y) }
                    dragging = min(d[0], d[1]) < 22 && d[0] != d[1] ? (d[0] < d[1] ? 0 : 1) : endpoint
                }
                guard let dragging else { return }
                move(dragging, CGPoint(x: max(0, min(1, (gesture.location.x - rect.minX) / w)),
                                       y: max(0, min(1, (gesture.location.y - rect.minY) / h))))
            }.onEnded { _ in
                if let dragging { endpoint = 1 - dragging }
                dragging = nil
            })
        }
    }
}
#endif
