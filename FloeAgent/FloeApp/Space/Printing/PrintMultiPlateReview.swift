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
    var title: String { title { IDELanguageRunText.t($0, $1) } }

    func title(_ localized: (String, String) -> String) -> String {
        let base: String
        switch kind {
        case .unreadableMesh: base = localized("网格缺失或损坏", "Mesh missing or damaged")
        case .outsideBed: base = localized("超出构建空间", "Outside the build volume")
        case .belowBed: base = localized("低于平台表面", "Below the bed surface")
        case .floating: base = localized("未接触平台", "Above the bed")
        case .overlap: base = localized("包围盒重叠，请确认间距", "Bounding boxes overlap. Check spacing")
        case .mixedTools: base = localized("同盘混用多个工具，请分盘", "Multiple tools on one plate. Separate them")
        case .openEdges: base = localized("开放边", "Open edges")
        case .nonManifoldEdges: base = localized("非流形边", "Non-manifold edges")
        case .inconsistentEdges: base = localized("方向不一致的边", "Inconsistent edge winding")
        case .removableFaces: base = localized("可移除的重复或退化面", "Removable duplicate or degenerate faces")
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
                                                                              plateResultIsCurrent: state == .current,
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
        let canUseCachedSlices = !isBusy && !isEditing
        let inheritedSlicesStale = hasUnsavedSettings
        let rows = await Task.detached(priority: .userInitiated) { () -> [PrintPlateReviewData] in
            var output: [PrintPlateReviewData] = []
            for plate in frozen.plates ?? [] {
                let objects = (frozen.objects ?? []).filter { $0.plateID == plate.id }
                let settings = plate.settings ?? PrintSettingsFile(
                    preset: frozen.preset, layerHeight: frozen.layerHeight,
                    processSettings: PrintSettingsFile.resolvedProcessSettings(frozen.processSettings, preset: frozen.preset),
                    machine: frozen.machine ?? .generic(for: frozen.preset))
                let summary = summaries[plate.id]
                let isCurrent = canUseCachedSlices && !(inheritedSlicesStale && plate.settings == nil) &&
                    (summary?.resultIsCurrent ?? false)
                let row = await disk.reviewPlate(plate, objects: objects, settings: settings,
                                                 project: projectID, isCurrent: isCurrent,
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
    var onDeliver: ((UUID) -> Void)? = nil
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
        let revision = session.document.revision
        let result = await session.buildReview()
        guard !Task.isCancelled, revision == session.document.revision else { return }
        rows = result.rows; totals = result.totals; loading = false
        selection = selection.filter { id in rows.contains(where: { $0.id == id }) }
    }

    private func objectNames(_ ids: [UUID], in objects: [PrintObjectDocument]) -> String {
        let names = objects.filter { ids.contains($0.id) }.map(\.name)
        let shown = names.prefix(3).joined(separator: ", ")
        return names.count > 3 ? shown + " (+\(names.count - 3))" : shown
    }

    private func locateIssue(_ row: PrintPlateReviewData, _ issue: PrintGeometryIssue, next: Bool = false) {
        let ids = issue.objectIDs
        guard !ids.isEmpty else { return }
        var target = ids.first
        if next, let current = session.selectedObjectID, let index = ids.firstIndex(of: current) {
            target = ids[(index + 1) % ids.count]
        }
        Task {
            await session.locate(plateID: row.id, objectIDs: ids, selected: target)
            onLocate(row.id, target)
        }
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
                let plateRow = rows.first(where: { $0.id == failure.plateID })
                let plateName = plateRow?.plate.name ?? t("打印盘", "Plate")
                VStack(alignment: .leading, spacing: 6) {
                    Text(plateName).font(.subheadline.weight(.semibold))
                    Text(failure.message).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                    if let plateRow, !failure.objectIDs.isEmpty {
                        Text(objectNames(failure.objectIDs, in: plateRow.objects))
                            .font(.caption).foregroundStyle(.orange).lineLimit(2)
                    }
                    HStack(spacing: 12) {
                        Button(t("定位到模型", "Locate object"), systemImage: "scope") {
                            locateFailure(failure, next: false)
                        }.frame(minHeight: 44).accessibilityIdentifier("printing.review.locateFailure")
                        if failure.objectIDs.count > 1 {
                            Button(t("下一个", "Next")) { locateFailure(failure, next: true) }
                                .frame(minHeight: 44).accessibilityIdentifier("printing.review.locateFailureNext")
                        }
                    }
                }
            }
        }
    }

    private func locateFailure(_ failure: PrintLocatedFailure, next: Bool) {
        let ids = failure.objectIDs
        guard !ids.isEmpty else { return }
        var target = ids.first
        if next, let current = session.selectedObjectID, let index = ids.firstIndex(of: current) {
            target = ids[(index + 1) % ids.count]
        }
        Task {
            await session.locate(plateID: failure.plateID, objectIDs: ids, selected: target)
            onLocate(failure.plateID, target)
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
            Text(t("勾选打印盘可批量应用模板、恢复默认，或仅切片所选盘；不勾选时操作作用于整个项目。",
                   "Select plates to apply templates, restore defaults or slice just those plates; with none selected, actions apply project-wide."))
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
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 8) {
                        Label(issue.title, systemImage: issue.severity == .error ? "xmark.octagon" : "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(issue.severity == .error ? .red : .orange)
                        Spacer(minLength: 4)
                        if !issue.objectIDs.isEmpty {
                            Button(t("定位", "Locate")) { locateIssue(row, issue) }
                                .font(.caption).frame(minHeight: 44)
                                .accessibilityIdentifier("printing.review.locateIssue")
                            if issue.objectIDs.count > 1 {
                                Button(t("下一个", "Next")) { locateIssue(row, issue, next: true) }
                                    .font(.caption).frame(minHeight: 44)
                                    .accessibilityIdentifier("printing.review.locateIssueNext")
                            }
                        }
                    }
                    if !issue.objectIDs.isEmpty {
                        Text(objectNames(issue.objectIDs, in: row.objects))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                    }
                }
            }
            deliveryRow(row)
        }
    }

    @ViewBuilder private func deliveryRow(_ row: PrintPlateReviewData) -> some View {
        let jobs = Array(deliveryStore.history(session.id, plate: row.id).prefix(3))
        let canDeliver = row.resultState == .current && row.settings.preset == .genericMarlinPLA &&
            !session.cadSourceNeedsUpdate
        if !jobs.isEmpty || canDeliver {
            HStack(spacing: 8) {
                Text(t("局域网发送", "LAN delivery")).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if canDeliver, let onDeliver {
                    Button(t("发送…", "Send…")) { onDeliver(row.id) }
                        .font(.caption).frame(minHeight: 44)
                        .disabled(disabled || deliveryStore.printers.isEmpty)
                        .accessibilityIdentifier("printing.review.deliver")
                }
            }
            ForEach(jobs) { job in
                let printer = deliveryStore.printers.first(where: { $0.id == job.printer })?.name ?? t("打印服务", "Print service")
                let matches = row.resultState == .current && row.plate.resultAsset == job.digest + ".gcode"
                HStack(spacing: 8) {
                    Label(printer + " · " + job.phase.label, systemImage: "printer")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    if matches {
                        Text(t("当前切片", "Current")).font(.caption2).foregroundStyle(.green)
                    } else {
                        Text(t("较早切片", "Earlier slice")).font(.caption2).foregroundStyle(.orange)
                    }
                    if job.reusedFrom != nil {
                        Text(t("复用", "Reused")).font(.caption2).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if !job.phase.terminal && job.phase != .sending {
                        Button(t("刷新", "Refresh")) { Task { await deliveryStore.refresh(job.id); await reload() } }
                            .font(.caption).disabled(deliveryStore.refreshing.contains(job.id)).frame(minHeight: 44)
                            .accessibilityIdentifier("printing.review.refreshDelivery")
                    }
                }
                if let message = deliveryStore.messages[job.id] {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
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
            } else if selection.isEmpty {
                allPlatesSliceButtons
            } else {
                selectedSliceButtons
            }
        }.padding(.horizontal).padding(.vertical, 8).background(.bar)
    }

    private var allPlatesSliceButtons: some View {
        let outdated = session.outdatedPopulatedPlates.count
        let total = session.populatedPlates.count
        return Group {
            if outdated > 0 && outdated < total {
                Button {
                    session.slice(allPlates: true, onlyOutdated: true)
                } label: {
                    Label(t("切片需更新的盘", "Slice outdated plates") + " (\(outdated))", systemImage: "square.stack.3d.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent)
                    .disabled(disabled || session.cadSourceNeedsUpdate || invalidProjectLayer)
                    .accessibilityIdentifier("printing.review.sliceOutdated")
                Button(t("重新切片所有非空盘", "Re-slice all populated plates")) {
                    session.slice(allPlates: true)
                }.buttonStyle(.bordered)
                    .disabled(disabled || session.cadSourceNeedsUpdate || invalidProjectLayer)
                    .frame(minHeight: 44).accessibilityIdentifier("printing.review.sliceAll")
            } else {
                Button {
                    session.slice(allPlates: true)
                } label: {
                    Label(outdated == 0 && total > 0 ? t("重新切片所有非空盘", "Re-slice all populated plates") : t("切片所有非空盘", "Slice all populated plates"),
                          systemImage: "square.stack.3d.up")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }.buttonStyle(.borderedProminent)
                    .disabled(disabled || session.cadSourceNeedsUpdate || total == 0 || invalidProjectLayer)
                    .accessibilityIdentifier("printing.review.sliceAll")
            }
        }
    }

    /// Selection-scoped slicing: only the selected populated plates are queued,
    /// with counts matching the plan exactly. Unselected plates keep their
    /// settings and results; empty or removed selections surface as skipped.
    @ViewBuilder private var selectedSliceButtons: some View {
        let plan = session.slicePlan(for: selection)
        if plan.populated.isEmpty {
            Label(t("所选打印盘均为空或已失效，没有可切片的内容。", "Selected plates are empty or no longer available."),
                  systemImage: "info.circle")
                .font(.caption).foregroundStyle(.secondary).frame(maxWidth: .infinity, minHeight: 44)
        } else if plan.outdated.isEmpty {
            Button {
                session.slice(allPlates: true, requestedPlates: selection)
            } label: {
                Label(t("重新切片选中盘 (\(plan.populated.count))", "Re-slice selected plates (\(plan.populated.count))"),
                      systemImage: "square.stack.3d.up")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent)
                .disabled(disabled || session.cadSourceNeedsUpdate || invalidProjectLayer)
                .accessibilityIdentifier("printing.review.sliceSelected")
        } else {
            Button {
                session.slice(allPlates: true, onlyOutdated: true, requestedPlates: selection)
            } label: {
                Label(t("切片选中过期盘 (\(plan.outdated.count))", "Slice outdated selected plates (\(plan.outdated.count))"),
                      systemImage: "square.stack.3d.up")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }.buttonStyle(.borderedProminent)
                .disabled(disabled || session.cadSourceNeedsUpdate || invalidProjectLayer)
                .accessibilityIdentifier("printing.review.sliceSelectedOutdated")
            if plan.outdated.count < plan.populated.count {
                Button(t("重新切片所有选中盘 (\(plan.populated.count))", "Re-slice all selected plates (\(plan.populated.count))")) {
                    session.slice(allPlates: true, requestedPlates: selection)
                }.buttonStyle(.bordered)
                    .disabled(disabled || session.cadSourceNeedsUpdate || invalidProjectLayer)
                    .frame(minHeight: 44).accessibilityIdentifier("printing.review.sliceSelectedAll")
            }
        }
        HStack(spacing: 12) {
            Text(selectedSliceCaption(plan))
                .font(.caption).foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Button(t("清除选择", "Clear selection")) { selection.removeAll() }
                .font(.caption).frame(minHeight: 44)
                .accessibilityIdentifier("printing.review.clearSelection")
        }
    }

    private func selectedSliceCaption(_ plan: PrintSliceSelection) -> String {
        let scope = plan.populated.isEmpty ? ""
            : t("仅处理所选 \(plan.populated.count) 个非空盘；", "Only the \(plan.populated.count) selected populated plates are processed; ")
        let skipped = plan.skipped > 0
            ? t("已跳过 \(plan.skipped) 个空盘或失效盘；", "Skipped \(plan.skipped) empty or unavailable plates; ")
            : ""
        return scope + skipped + t("未选中盘的设置与结果保持不变。", "Unselected plates keep their settings and results.")
    }

    private var invalidProjectLayer: Bool { !session.preset.layerHeightRange.contains(session.layerHeight) }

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
    @State private var keepPlateMachine = true
    @State private var saveFromPlate = false
    @State private var renaming: PrintPresetTemplate?
    @State private var renameText = ""

    init(session: PrintProjectSession, selectedPlates: [UUID], onApplied: @escaping () -> Void) {
        self.session = session; self.selectedPlates = selectedPlates; self.onApplied = onApplied
        _preset = State(initialValue: session.preset)
        let hasCustomBed = selectedPlates.contains { id in
            session.plates.first(where: { $0.id == id })?.settings?.machine != nil
        }
        _keepPlateMachine = State(initialValue: hasCustomBed)
    }

    private func t(_ zh: String, _ en: String) -> String { reviewText(zh, en) }
    private var builtIns: [PrintPresetTemplate] { PrintPresetTemplate.builtIns(for: preset) }
    private var custom: [PrintPresetTemplate] { (session.document.presetTemplates ?? []).filter { $0.settings.preset == preset } }
    private var customCount: Int { session.document.presetTemplates?.count ?? 0 }
    private var singleSelectedPlate: PrintPlateDocument? {
        guard selectedPlates.count == 1, let id = selectedPlates.first else { return nil }
        return session.plates.first(where: { $0.id == id })
    }
    private var sourceSettings: PrintSettingsFile {
        if saveFromPlate, let plate = singleSelectedPlate { return session.effectiveSettings(for: plate) }
        return session.draftSettings
    }
    private var hasCustomScripts: Bool {
        guard let scripts = pendingTemplate?.settings.machine.scripts else { return false }
        return Self.hasCustomScripts(scripts)
    }
    private static func hasCustomScripts(_ scripts: PrintGCodeScripts) -> Bool {
        let d = PrintGCodeScripts()
        return scripts.start != d.start || scripts.end != d.end || scripts.toolChange != d.toolChange ||
            scripts.beforeLayer != d.beforeLayer || scripts.afterLayer != d.afterLayer || scripts.pause != d.pause
    }
    private func friendlyError(_ error: any Error) -> String {
        if let printError = error as? PrintError, case .sizeLimit = printError {
            return t("模板数量已达上限（最多 16 个，共 128 KB）。请先删除不用的模板。",
                     "Template limit reached (up to 16 templates, 128 KB). Delete an unused template first.")
        }
        return error.localizedDescription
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
                    if !selectedPlates.isEmpty {
                        Toggle(t("保留各盘机器与平台配置", "Keep each plate’s machine & bed"), isOn: $keepPlateMachine)
                            .accessibilityIdentifier("printing.template.keepMachine")
                        Text(keepPlateMachine
                             ? t("仅应用层高与工艺参数，各盘机器、平台尺寸和 G-code 脚本保持不变。",
                                 "Applies only layer height and process parameters; each plate keeps its machine, bed size and G-code scripts.")
                             : t("同时替换为模板中的机器与平台配置；放不下所选模型的模板会被拒绝。",
                                 "Also replaces machine and bed settings from the template; templates whose bed cannot fit the objects are rejected."))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section(t("内置模板", "Built-in templates")) {
                    ForEach(builtIns) { template in templateRow(template) }
                }
                if !custom.isEmpty {
                    Section(t("项目模板", "Project templates") + " (\(customCount)/16)") {
                        ForEach(custom) { template in
                            templateRow(template)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(t("删除", "Delete"), systemImage: "trash", role: .destructive) {
                                        Task { await delete(template) }
                                    }.disabled(saving)
                                    Button(t("重命名", "Rename"), systemImage: "pencil") {
                                        renaming = template; renameText = template.name
                                    }.disabled(saving)
                                }
                                .contextMenu {
                                    Button(t("重命名模板", "Rename template"), systemImage: "pencil") {
                                        renaming = template; renameText = template.name
                                    }.disabled(saving)
                                    Button(t("删除模板", "Delete template"), systemImage: "trash", role: .destructive) {
                                        Task { await delete(template) }
                                    }.disabled(saving)
                                }
                        }
                    }
                }
                Section(t("保存配置为模板", "Save settings as template")) {
                    if let plate = singleSelectedPlate {
                        Picker(t("配置来源", "Source"), selection: $saveFromPlate) {
                            Text(t("项目配置", "Project settings")).tag(false)
                            Text(plate.name).tag(true)
                        }.accessibilityIdentifier("printing.template.source")
                    }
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
                                } catch { failure = friendlyError(error) }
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
            .alert(t("重命名模板", "Rename template"), isPresented: Binding(
                get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { template in
                TextField(t("模板名称", "Template name"), text: $renameText)
                Button(t("保存", "Save")) { Task { await rename(template) } }
                    .disabled(renameText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(t("取消", "Cancel"), role: .cancel) { renaming = nil }
            }
        }
        .interactiveDismissDisabled(saving)
    }

    private func templateRow(_ template: PrintPresetTemplate) -> some View {
        Button {
            if Self.hasCustomScripts(template.settings.machine.scripts) { pendingTemplate = template }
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

    private func apply(_ template: PrintPresetTemplate) async {
        saving = true; defer { saving = false }
        do {
            try await session.applyTemplate(template, to: selectedPlates.isEmpty ? nil : selectedPlates,
                                            keepPlateMachine: !selectedPlates.isEmpty && keepPlateMachine,
                                            expectedRevision: session.document.revision)
            onApplied(); dismiss()
        } catch { failure = friendlyError(error) }
    }

    private func saveCurrent() async {
        saving = true; defer { saving = false }
        do {
            let settings = try sourceSettings.validated()
            let template = PrintPresetTemplate(name: templateName, settings: settings)
            try await session.saveTemplate(template, expectedRevision: session.document.revision)
            templateName = ""
            onApplied()
        } catch { failure = friendlyError(error) }
    }

    private func rename(_ template: PrintPresetTemplate) async {
        saving = true; defer { saving = false }
        do {
            let updated = PrintPresetTemplate(id: template.id, name: renameText, settings: template.settings)
            try await session.saveTemplate(updated, expectedRevision: session.document.revision)
            renaming = nil; renameText = ""
            onApplied()
        } catch { failure = friendlyError(error) }
    }

    private func delete(_ template: PrintPresetTemplate) async {
        saving = true; defer { saving = false }
        do {
            try await session.deleteTemplate(id: template.id, expectedRevision: session.document.revision)
            onApplied()
        } catch { failure = friendlyError(error) }
    }
}
#endif
