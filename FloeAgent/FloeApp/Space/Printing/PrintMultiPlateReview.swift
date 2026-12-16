// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloePrintCore

nonisolated enum PrintPlateResultState: String, Sendable, Equatable {
    case unsliced, current, stale, damaged

    var label: String {
        switch self {
        case .unsliced: IDELanguageRunText.t("未切片", "Not sliced")
        case .current: IDELanguageRunText.t("当前结果", "Up to date")
        case .stale: IDELanguageRunText.t("需重新切片", "Needs re-slicing")
        case .damaged: IDELanguageRunText.t("切片文件缺失或损坏", "Slice file missing or damaged")
        }
    }
}

nonisolated struct PrintPlateReviewData: Identifiable, Sendable {
    let plate: PrintPlateDocument
    let objects: [PrintObjectDocument]
    let settings: PrintSettingsFile
    let validity: PrintPlateValidity
    let resultState: PrintPlateResultState
    let resultURL: URL?
    /// Measured from hash-verified result bytes (also covers older slices that
    /// predate persisted metrics).
    let metrics: PrintSliceMetrics?
    let delivery: PrintPlateDeliverySummary

    var id: UUID { plate.id }
}

nonisolated struct PrintProjectReviewTotals: Sendable, Equatable {
    let plateCount: Int
    let populatedCount: Int
    let objectCount: Int
    let triangleCount: Int
    let filamentMM: Double
    let estimatedSeconds: Double
    let hasUnknownFeed: Bool
    let errorCount: Int
    let warningCount: Int
}

extension PrintGeometryIssue {
    var title: String {
        let base: String
        switch kind {
        case .unreadableMesh: base = IDELanguageRunText.t("网格缺失或损坏", "Mesh missing or damaged")
        case .outsideBed: base = IDELanguageRunText.t("超出构建空间", "Outside the build volume")
        case .belowBed: base = IDELanguageRunText.t("低于平台表面", "Below the bed surface")
        case .floating: base = IDELanguageRunText.t("未接触平台", "Above the bed")
        case .overlap: base = IDELanguageRunText.t("包围盒重叠，请确认间距", "Bounding boxes overlap; check spacing")
        case .mixedTools: base = IDELanguageRunText.t("同盘混用多个工具，请分盘", "Multiple tools on one plate; separate them")
        case .openEdges: base = IDELanguageRunText.t("开放边", "Open edges")
        case .nonManifoldEdges: base = IDELanguageRunText.t("非流形边", "Non-manifold edges")
        case .inconsistentEdges: base = IDELanguageRunText.t("方向不一致的边", "Inconsistent edge winding")
        case .removableFaces: base = IDELanguageRunText.t("可移除的重复或退化面", "Removable duplicate or degenerate faces")
        }
        return count > 0 ? "\(base) (\(count))" : base
    }
}

extension PrintPresetTemplate {
    var localizedName: String {
        switch builtInKey {
        case "fdm-fine": IDELanguageRunText.t("精细 0.12 mm", "Fine 0.12 mm")
        case "fdm-standard": IDELanguageRunText.t("标准 0.20 mm", "Standard 0.20 mm")
        case "fdm-fast": IDELanguageRunText.t("快速 0.28 mm", "Fast 0.28 mm")
        case "fdm-strong": IDELanguageRunText.t("高强度（4 外壁 · 40% 填充）", "Strong (4 walls · 40% infill)")
        case "fdm-supports": IDELanguageRunText.t("支撑（0.20 mm）", "Supports (0.20 mm)")
        case "sla-fine": IDELanguageRunText.t("精细 0.03 mm", "Fine 0.03 mm")
        case "sla-standard": IDELanguageRunText.t("标准 0.05 mm", "Standard 0.05 mm")
        case "sla-fast": IDELanguageRunText.t("快速 0.10 mm", "Fast 0.10 mm")
        case "sla-supports": IDELanguageRunText.t("支撑（0.05 mm）", "Supports (0.05 mm)")
        default: name
        }
    }
}

extension PrintProjectDisk {
    func reviewPlate(_ plate: PrintPlateDocument, objects: [PrintObjectDocument],
                     settings: PrintSettingsFile, project: UUID, isCurrent: Bool,
                     receipts: [PrinterReceipt]) -> PrintPlateReviewData {
        let validity = validity(plateID: plate.id, objects: objects, machine: settings.machine)
        var url: URL?
        var damaged = false
        if plate.resultAsset != nil {
            do {
                url = try resultURL(.init(projectID: project, plateID: plate.id, resultAsset: plate.resultAsset))
            } catch { damaged = true }
        }
        var metrics: PrintSliceMetrics?
        if let url, let asset = plate.resultAsset, let data = try? Data(contentsOf: url, options: .mappedIfSafe) {
            let format: PrintFormat = asset.hasSuffix(".ctb") ? .ctbV3 : .gcode
            metrics = try? PrintSliceMetrics.measure(data: data, format: format)
        }
        let state: PrintPlateResultState
        if damaged { state = .damaged }
        else if url == nil { state = .unsliced }
        else if isCurrent { state = .current }
        else { state = .stale }
        return PrintPlateReviewData(plate: plate, objects: objects, settings: settings, validity: validity,
                                    resultState: state, resultURL: url, metrics: metrics,
                                    delivery: PrintDeliveryRecovery.summarize(plateID: plate.id, plateResultAsset: plate.resultAsset,
                                                                              receipts: receipts))
    }
}

extension PrintProjectSession {
    func buildReview() async -> (rows: [PrintPlateReviewData], totals: PrintProjectReviewTotals) {
        let frozen = document
        let projectID = id
        let disk = self.disk
        let receipts = PrintDeliveryStore.shared.history(projectID)
        let summaries = plateSummaries
        let rows = await Task.detached(priority: .userInitiated) { () -> [PrintPlateReviewData] in
            var output: [PrintPlateReviewData] = []
            for plate in frozen.plates ?? [] {
                let objects = (frozen.objects ?? []).filter { $0.plateID == plate.id }
                let settings = plate.settings ?? PrintSettingsFile(
                    preset: frozen.preset, layerHeight: frozen.layerHeight,
                    processSettings: PrintSettingsFile.resolvedProcessSettings(frozen.processSettings, preset: frozen.preset),
                    machine: frozen.machine ?? .generic(for: frozen.preset))
                let summary = summaries[plate.id]
                let row = await disk.reviewPlate(plate, objects: objects, settings: settings,
                                                 project: projectID, isCurrent: summary?.resultIsCurrent ?? false,
                                                 receipts: receipts)
                output.append(row)
            }
            return output
        }.value
        let populated = rows.filter { !$0.objects.isEmpty }
        let measured = rows.compactMap(\.metrics)
        let totals = PrintProjectReviewTotals(
            plateCount: rows.count, populatedCount: populated.count,
            objectCount: rows.reduce(0) { $0 + $1.objects.count },
            triangleCount: rows.reduce(0) { $0 + $1.validity.triangleCount },
            filamentMM: measured.compactMap(\.filamentMM).reduce(0, +),
            estimatedSeconds: measured.compactMap(\.estimatedSeconds).reduce(0, +),
            hasUnknownFeed: measured.contains(where: \.hasUnknownFeed),
            errorCount: rows.reduce(0) { $0 + $1.validity.errors.count },
            warningCount: rows.reduce(0) { $0 + $1.validity.warnings.count })
        return (rows, totals)
    }
}

private func reviewText(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

private func formatSeconds(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: .hourMinuteSecond))
}

private func formatFilament(_ mm: Double) -> String {
    mm >= 1000 ? String(format: "%.2f m", mm / 1000) : String(format: "%.0f mm", mm)
}

/// Durable multi-plate review: quantities, times, geometry validity, slice
/// freshness and restored delivery status, with cross-plate arrange and
/// batch preset templates. Slicing and delivery keep their existing guards.
struct PrintMultiPlateReview: View {
    let session: PrintProjectSession
    var onSelectPlate: (UUID) -> Void
    var onLocate: (UUID, UUID?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var rows: [PrintPlateReviewData] = []
    @State private var totals: PrintProjectReviewTotals?
    @State private var selection = Set<UUID>()
    @State private var loading = true
    @State private var arrangePrompt = false
    @State private var showingBatchSettings = false
    @State private var actionError: String?
    private let deliveryStore = PrintDeliveryStore.shared

    private func t(_ zh: String, _ en: String) -> String { reviewText(zh, en) }
    private var disabled: Bool { session.isBusy || session.isEditing }

    var body: some View {
        NavigationStack {
            List {
                if let totals { overview(totals) }
                if !session.locatedFailures.isEmpty { failuresSection }
                batchSection
                ForEach(rows) { row in plateCard(row) }
                if let actionError {
                    Section { Label(actionError, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled) }
                }
                if let diagnostic = session.diagnostic, session.locatedFailures.isEmpty {
                    Section { Label(diagnostic, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled) }
                }
            }
            .navigationTitle(t("多盘切片复核", "Multi-plate review"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) { sliceBar }
            .task(id: session.document.revision) { await reload() }
            .task(id: session.id) {
                // Read-only status restore for receipts saved before relaunch.
                await deliveryStore.refreshProject(session.id)
            }
            .confirmationDialog(t("跨盘自动排版", "Auto-arrange across plates"), isPresented: $arrangePrompt, titleVisibility: .visible) {
                Button(t("自动新增打印盘", "Add plates as needed")) { runArrange(allowNew: true) }
                Button(t("仅使用现有打印盘", "Use existing plates only")) { runArrange(allowNew: false) }
                Button(t("取消", "Cancel"), role: .cancel) {}
            } message: {
                Text(t("按工具分组并以 2 mm 间距装箱，保留模型方向、缩放和 CAD 关联；仅平移位置。",
                       "Packs per tool with 2 mm spacing, keeping orientation, scale and CAD links; only translation changes."))
            }
            .sheet(isPresented: $showingBatchSettings) {
                PrintBatchSettingsSheet(session: session, selectedPlates: Array(selection).sorted { $0.uuidString < $1.uuidString }) {
                    Task { await reload() }
                }
            }
        }
    }

    private func reload() async {
        loading = true
        let result = await session.buildReview()
        guard !Task.isCancelled else { return }
        rows = result.rows; totals = result.totals; loading = false
        selection = selection.filter { id in rows.contains(where: { $0.id == id }) }
    }

    private func overview(_ totals: PrintProjectReviewTotals) -> some View {
        Section {
            if session.hasUnsavedSettings {
                Label(t("项目有未保存的设置，切片时会应用到未独立配置的打印盘。", "Project settings have unsaved changes; slicing applies them to plates without overrides."),
                      systemImage: "exclamationmark.circle").font(.caption).foregroundStyle(.orange)
            }
            LabeledContent(t("打印盘", "Plates"), value: "\(totals.populatedCount) / \(totals.plateCount)")
            LabeledContent(t("模型与三角面", "Objects & triangles"), value: "\(totals.objectCount) · \(totals.triangleCount.formatted())")
            if totals.filamentMM > 0 {
                LabeledContent(t("FDM 耗材", "FDM filament"), value: formatFilament(totals.filamentMM))
            }
            if totals.estimatedSeconds > 0 {
                LabeledContent(t("预计时间合计", "Total estimated time"), value: formatSeconds(totals.estimatedSeconds))
                Text(session.preset == .genericMarlinPLA
                     ? t("FDM 为已知进给速度的移动时间，不含预热和停顿；光固化为曝光时间，不含升降。",
                         "FDM shows motion at known feed rates, excluding warmup and pauses; resin shows exposure time, excluding lift.")
                     : t("光固化预计时间为曝光时间，不含升降与回落。", "Resin estimate covers exposure only, excluding lift and retract."))
                    .font(.caption).foregroundStyle(.secondary)
                if totals.hasUnknownFeed {
                    Text(t("部分 G-code 缺少进给速度，未计入完整估时。", "Some G-code lacks feed rates and is excluded from the full estimate."))
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            HStack {
                Label(t("阻断问题", "Blocking issues"), systemImage: totals.errorCount > 0 ? "xmark.octagon" : "checkmark.circle")
                    .foregroundStyle(totals.errorCount > 0 ? .red : .green)
                Spacer()
                Text(totals.errorCount.formatted()).monospacedDigit()
            }
            if totals.warningCount > 0 {
                Label(t("提醒", "Warnings") + " \(totals.warningCount)", systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            }
        } header: {
            Text(t("全项目汇总", "Project totals"))
        }
    }

    private var failuresSection: some View {
        Section(t("本次失败定位", "Located failures")) {
            ForEach(session.locatedFailures) { failure in
                let plateName = rows.first(where: { $0.id == failure.plateID })?.plate.name ?? t("打印盘", "Plate")
                VStack(alignment: .leading, spacing: 6) {
                    Text(plateName).font(.subheadline.weight(.semibold))
                    Text(failure.message).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    Button(t("定位到模型", "Locate object"), systemImage: "scope") {
                        onLocate(failure.plateID, failure.objectIDs.first)
                    }.frame(minHeight: 44).accessibilityIdentifier("printing.review.locateFailure")
                }
            }
        }
    }

    private var batchSection: some View {
        Section {
            Button(t("跨盘自动排版", "Auto-arrange across plates"), systemImage: "square.grid.2x2") {
                arrangePrompt = true
            }.disabled(disabled || session.document.objects?.isEmpty != false)
                .accessibilityIdentifier("printing.review.arrangeAll")
            Button(t("批量模板与设置", "Batch templates & settings") + (selection.isEmpty ? "" : " (\(selection.count))"),
                   systemImage: "slider.horizontal.3") {
                showingBatchSettings = true
            }.disabled(disabled)
                .accessibilityIdentifier("printing.review.batchSettings")
            Text(t("勾选打印盘可批量应用模板或恢复项目默认；不勾选时模板应用于整个项目。",
                   "Select plates to apply a template or restore project defaults; with none selected, templates apply project-wide."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func plateCard(_ row: PrintPlateReviewData) -> some View {
        let selected = selection.contains(row.id)
        return Section {
            HStack(spacing: 10) {
                Button {
                    if !selection.insert(row.id).inserted { selection.remove(row.id) }
                } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle").frame(width: 32, height: 44)
                }.buttonStyle(.plain).accessibilityLabel(t("选择打印盘", "Select plate"))
                Button {
                    onSelectPlate(row.id)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.plate.name).font(.headline).foregroundStyle(.primary)
                            Text("\(row.objects.count) " + t("个模型", "objects") + " · " + row.validity.triangleCount.formatted() + " " + t("三角面", "triangles"))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        if session.document.plateID == row.id {
                            Text(t("当前盘", "Current")).font(.caption2).padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                    }
                }.buttonStyle(.plain)
            }
            HStack(spacing: 8) {
                Label(row.resultState.label, systemImage: row.resultState == .current ? "checkmark.seal" : "square.stack.3d.up")
                    .foregroundStyle(row.resultState == .current ? .green : row.resultState == .damaged ? .red : .secondary)
                if row.plate.settings != nil {
                    Text(t("独立配置", "Custom settings")).font(.caption2).padding(.horizontal, 6).padding(.vertical, 3)
                        .background(Color.purple.opacity(0.12), in: Capsule())
                }
                Spacer()
                Text("T\(row.settings.machine.selectedTool) · " + (row.settings.preset == .genericMarlinPLA ? "FDM" : "CTB"))
                    .font(.caption).foregroundStyle(.secondary)
            }.font(.caption)
            if let metrics = row.metrics {
                if let filament = metrics.filamentMM {
                    LabeledContent(t("耗材", "Filament"), value: formatFilament(filament))
                }
                LabeledContent(t("层数", "Layers"), value: metrics.layerCount.formatted())
                if let seconds = metrics.estimatedSeconds {
                    LabeledContent(row.settings.preset == .genericMarlinPLA ? t("预计移动时间", "Est. motion time") : t("预计曝光时间", "Est. exposure time"),
                                   value: formatSeconds(seconds))
                } else if metrics.hasUnknownFeed {
                    Text(t("缺少进给速度，无法完整估时。", "No feed rates available for a complete time estimate."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if let layers = row.plate.resultLayerCount, row.resultState != .unsliced {
                LabeledContent(t("上次结果层数", "Previous layers"), value: layers.formatted())
            }
            if row.validity.issues.isEmpty, !row.objects.isEmpty {
                Label(t("几何检查通过", "Geometry checks passed"), systemImage: "checkmark.circle").font(.caption).foregroundStyle(.green)
            }
            ForEach(row.validity.issues) { issue in
                HStack(spacing: 8) {
                    Label(issue.title, systemImage: issue.severity == .error ? "xmark.octagon" : "exclamationmark.triangle")
                        .font(.caption).foregroundStyle(issue.severity == .error ? .red : .orange)
                    Spacer(minLength: 4)
                    if !issue.objectIDs.isEmpty {
                        Button(t("定位", "Locate")) { onLocate(row.id, issue.objectIDs.first) }
                            .font(.caption).frame(minHeight: 44)
                            .accessibilityIdentifier("printing.review.locateIssue")
                    }
                }
            }
            deliveryRow(row.delivery)
        }
    }

    @ViewBuilder private func deliveryRow(_ summary: PrintPlateDeliverySummary) -> some View {
        if let job = summary.latest {
            let printer = deliveryStore.printers.first(where: { $0.id == job.printer })?.name ?? t("打印服务", "Print service")
            HStack(spacing: 8) {
                Label(printer + " · " + job.phase.label, systemImage: "printer")
                    .font(.caption).foregroundStyle(.secondary)
                if !summary.latestMatchesCurrentSlice {
                    Text(t("较早切片", "Earlier slice")).font(.caption2).foregroundStyle(.orange)
                }
                Spacer(minLength: 4)
                if !job.phase.terminal && job.phase != .sending {
                    Button(t("刷新", "Refresh")) { Task { await deliveryStore.refresh(job.id); await reload() } }
                        .font(.caption).disabled(deliveryStore.refreshing.contains(job.id)).frame(minHeight: 44)
                }
            }
            if let message = deliveryStore.messages[job.id] {
                Text(message).font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private var sliceBar: some View {
        VStack(spacing: 8) {
            if session.isBusy {
                ProgressView(value: session.progress) {
                    Text(session.plateProgress + " · " + (session.isCancelling ? t("正在停止", "Stopping") : session.progressTitle)).font(.caption).lineLimit(1)
                }
                Button(t("停止切片", "Stop slicing"), role: .destructive) { session.cancel() }
                    .buttonStyle(.bordered).disabled(session.isCancelling).frame(minHeight: 44)
            } else {
                Button {
                    session.slice(allPlates: true)
                } label: {
                    Label(t("切片所有非空盘", "Slice all populated plates"), systemImage: "square.stack.3d.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent)
                    .disabled(disabled || session.cadSourceNeedsUpdate || session.populatedPlates.isEmpty)
                    .accessibilityIdentifier("printing.review.sliceAll")
            }
        }.padding(.horizontal).padding(.vertical, 8).background(.bar)
    }

    private func runArrange(allowNew: Bool) {
        Task {
            await session.arrangeAcrossPlates(allowNewPlates: allowNew)
            actionError = session.diagnostic
            if session.diagnostic == nil { selection.removeAll() }
            await reload()
        }
    }
}

/// Applies built-in or saved custom templates to selected plates (or the whole
/// project), saves new templates, and restores project defaults.
private struct PrintBatchSettingsSheet: View {
    let session: PrintProjectSession
    let selectedPlates: [UUID]
    var onApplied: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var preset: PrintPreset
    @State private var templateName = ""
    @State private var pendingTemplate: PrintPresetTemplate?
    @State private var failure: String?
    @State private var saving = false

    init(session: PrintProjectSession, selectedPlates: [UUID], onApplied: @escaping () -> Void) {
        self.session = session; self.selectedPlates = selectedPlates; self.onApplied = onApplied
        _preset = State(initialValue: session.preset)
    }

    private func t(_ zh: String, _ en: String) -> String { reviewText(zh, en) }
    private var builtIns: [PrintPresetTemplate] { PrintPresetTemplate.builtIns(for: preset) }
    private var custom: [PrintPresetTemplate] { (session.document.presetTemplates ?? []).filter { $0.settings.preset == preset } }
    private var hasCustomScripts: Bool {
        guard let scripts = pendingTemplate?.settings.machine.scripts else { return false }
        let defaults = PrintGCodeScripts()
        return scripts.start != defaults.start || scripts.end != defaults.end || scripts.toolChange != defaults.toolChange ||
            scripts.beforeLayer != defaults.beforeLayer || scripts.afterLayer != defaults.afterLayer || scripts.pause != defaults.pause
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(t("打印方式", "Method"), selection: $preset) {
                        Text("FDM").tag(PrintPreset.genericMarlinPLA)
                        Text(t("光固化", "Resin")).tag(PrintPreset.genericCTBV3)
                    }.pickerStyle(.segmented)
                    Text(selectedPlates.isEmpty
                         ? t("将替换项目默认配置，并清除各盘的独立配置。", "Replaces project defaults and clears per-plate overrides.")
                         : t("将为所选 \(selectedPlates.count) 个打印盘设置独立配置，不影响其他盘。", "Sets an independent configuration on \(selectedPlates.count) selected plates; other plates are unchanged."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Section(t("内置模板", "Built-in templates")) {
                    ForEach(builtIns) { template in templateRow(template) }
                }
                if !custom.isEmpty {
                    Section(t("项目模板", "Project templates")) {
                        ForEach(custom) { template in
                            templateRow(template)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(t("删除", "Delete"), systemImage: "trash", role: .destructive) {
                                        Task { await delete(template) }
                                    }.disabled(saving)
                                }
                                .contextMenu {
                                    Button(t("删除模板", "Delete template"), systemImage: "trash", role: .destructive) {
                                        Task { await delete(template) }
                                    }.disabled(saving)
                                }
                        }
                    }
                }
                Section(t("保存当前配置为模板", "Save current settings as template")) {
                    TextField(t("模板名称", "Template name"), text: $templateName)
                    Button(t("保存模板", "Save template"), systemImage: "square.and.arrow.down") { Task { await saveCurrent() } }
                        .disabled(saving || templateName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("printing.template.save")
                }
                if !selectedPlates.isEmpty {
                    Section {
                        Button(t("恢复项目默认配置", "Use project settings")) {
                            Task {
                                do {
                                    try await session.clearPlateSettings(selectedPlates, expectedRevision: session.document.revision)
                                    onApplied(); dismiss()
                                } catch { failure = error.localizedDescription }
                            }
                        }.disabled(saving)
                    }
                }
                if let failure { Section { Text(failure).foregroundStyle(.red) } }
            }
            .navigationTitle(t("批量模板与设置", "Batch templates"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(t("取消", "Cancel")) { dismiss() }.disabled(saving) }
            }
            .confirmationDialog(t("应用包含自定义 G-code 的模板？", "Apply template with custom G-code?"), isPresented: Binding(
                get: { pendingTemplate != nil && hasCustomScripts },
                set: { if !$0 { pendingTemplate = nil } }), titleVisibility: .visible) {
                Button(t("核对并应用", "Review and apply")) {
                    if let template = pendingTemplate { pendingTemplate = nil; Task { await apply(template) } }
                }
                Button(t("取消", "Cancel"), role: .cancel) { pendingTemplate = nil }
            } message: {
                Text(t("该模板含自定义起止或换层指令，请确认来源可信且坐标适合当前机器。",
                       "This template contains custom start/end or layer commands. Confirm it is trusted and matches this machine."))
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func templateRow(_ template: PrintPresetTemplate) -> some View {
        Button {
            if hasScripts(template) { pendingTemplate = template }
            else { Task { await apply(template) } }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(template.localizedName).foregroundStyle(.primary)
                    Text(String(format: "%.2f mm", template.settings.layerHeight) + " · " + template.settings.machine.name)
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                if saving { ProgressView() }
            }.frame(minHeight: 44)
        }.disabled(saving)
    }

    private func hasScripts(_ template: PrintPresetTemplate) -> Bool {
        let s = template.settings.machine.scripts, d = PrintGCodeScripts()
        return s.start != d.start || s.end != d.end || s.toolChange != d.toolChange ||
            s.beforeLayer != d.beforeLayer || s.afterLayer != d.afterLayer || s.pause != d.pause
    }

    private func apply(_ template: PrintPresetTemplate) async {
        saving = true; defer { saving = false }
        do {
            try await session.applyTemplate(template, to: selectedPlates.isEmpty ? nil : selectedPlates,
                                            expectedRevision: session.document.revision)
            onApplied(); dismiss()
        } catch { failure = error.localizedDescription }
    }

    private func saveCurrent() async {
        saving = true; defer { saving = false }
        do {
            let template = PrintPresetTemplate(name: templateName, settings: session.draftSettings)
            try await session.saveTemplate(template, expectedRevision: session.document.revision)
            templateName = ""
            onApplied()
        } catch { failure = error.localizedDescription }
    }

    private func delete(_ template: PrintPresetTemplate) async {
        saving = true; defer { saving = false }
        do {
            try await session.deleteTemplate(id: template.id, expectedRevision: session.document.revision)
            onApplied()
        } catch { failure = error.localizedDescription }
    }
}
#endif
