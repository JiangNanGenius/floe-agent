// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeManufacturingCore

// MARK: - Diff and geometry/toolpath review

struct CAMReviewView: View {
    let study: ManufacturingStudy
    let baseline: ManufacturingStudy?
    let artifact: ManufacturingArtifact?
    let sourceNeedsUpdate: Bool
    let onExport: (CAMReviewReportFormat) throws -> URL
    @Environment(\.dismiss) private var dismiss
    @State private var report: CAMReviewReport?
    @State private var problem = ""
    @State private var exportItem: ExportItem?
    @State private var expanded: Set<String> = []

    /// Reviews the live model study, or an unapplied editor draft when given.
    init(model: ManufacturingModel, draft: ManufacturingStudy? = nil) {
        let candidate = draft ?? model.study
        self.study = candidate; self.baseline = model.lastSavedStudy
        self.artifact = candidate.id == model.study.id ? model.artifact : nil
        self.sourceNeedsUpdate = model.requiresSourceUpdate
        self.onExport = { try model.exportCAMReviewReport(format: $0, for: draft) }
    }
    init(study: ManufacturingStudy, baseline: ManufacturingStudy?, artifact: ManufacturingArtifact?,
         sourceNeedsUpdate: Bool, onExport: @escaping (CAMReviewReportFormat) throws -> URL) {
        self.study = study; self.baseline = baseline; self.artifact = artifact
        self.sourceNeedsUpdate = sourceNeedsUpdate; self.onExport = onExport
    }
    private static func artifactMatches(_ artifact: ManufacturingArtifact?, _ study: ManufacturingStudy) -> Bool {
        guard let artifact else { return false }
        return artifact.studyID == study.id && artifact.inputSHA256 == (try? study.fingerprint())
    }

    private var revisionKey: String {
        let fingerprint = (try? study.fingerprint()) ?? ""
        return fingerprint + ":" + (artifact?.inputSHA256 ?? "none") + ":" + (sourceNeedsUpdate ? "stale" : "live")
    }
    var body: some View {
        NavigationStack {
            List {
                if !problem.isEmpty {
                    Section { Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange).textSelection(.enabled) }
                }
                if let report {
                    statusSection(report)
                    diffSection(report.diff)
                    validitySection(report.validity)
                    summarySection(report)
                    exportSection
                } else {
                    ProgressView(L("正在核对工序与几何…", "Reviewing operations and geometry…"))
                }
            }
            .navigationTitle(L("工序差异与复核", "Operation diff and review"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("完成", "Done")) { dismiss() }.accessibilityIdentifier("cam.review.done")
                }
            }
            .sheet(item: $exportItem) { MachiningExportReview(url: $0.url) }
            .task(id: revisionKey) { reload() }
        }
        .presentationDetents([.large])
        .accessibilityIdentifier("cam.review")
    }

    private func reload() {
        do {
            let current = Self.artifactMatches(artifact, study) ? artifact : nil
            report = try CAMReviewReport.build(study: study, baseline: baseline, artifact: current,
                                               sourceNeedsUpdate: sourceNeedsUpdate)
            problem = ""
        } catch { problem = error.localizedDescription }
    }

    @ViewBuilder private func statusSection(_ report: CAMReviewReport) -> some View {
        Section {
            if report.sourceNeedsUpdate {
                Label(L("需要同步 CAD 模型。当前保留工序与上次保存结果对比，原刀路不可导出。",
                        "CAD update required. Comparing retained operations with the last saved result; old toolpaths cannot be exported."),
                      systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
            } else if !report.diff.hasBaseline {
                Label(L("尚无已保存的计算结果，当前工序均视为新增。",
                        "No saved result yet; all current operations are treated as added."), systemImage: "doc.badge.plus")
            } else if report.diff.isEmpty {
                Label(L("当前工序与已保存结果一致。", "Current operations match the saved result."),
                      systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Label(L("工序或设置已更改，原刀路已失效，需重新生成。",
                        "Operations or setup changed. Previous toolpaths are stale; regenerate to apply."),
                      systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.orange)
            }
            DisclosureGroup(L("指纹与复核范围", "Fingerprints and scope")) {
                LabeledContent(L("当前指纹", "Current"), value: String(report.studyFingerprint.prefix(12)))
                LabeledContent(L("基线指纹", "Baseline"), value: report.diff.baselineFingerprint.map { String($0.prefix(12)) } ?? L("无", "None"))
                LabeledContent(L("报告摘要", "Report digest"), value: String(report.reportDigest.prefix(12)))
                Text(L("仅供预览、复核与本地导出，不发送任何机床或设备指令。",
                       "Preview, review and local export only. No machine or device commands are sent."))
                    .font(.caption).foregroundStyle(.secondary)
            }.font(.caption).monospacedDigit()
        }
    }

    @ViewBuilder private func diffSection(_ diff: CAMStudyDiff) -> some View {
        Section(L("差异对比", "Comparison")) {
            if diff.hasBaseline && diff.isEmpty {
                Text(L("无差异", "No differences")).foregroundStyle(.secondary)
            } else {
                if diff.orderChanged {
                    Label(L("工序执行顺序已调整，材料去除先后随之改变。",
                            "Execution order changed, altering the material removal sequence."),
                          systemImage: "list.number").font(.callout).foregroundStyle(.orange)
                }
                if !diff.setupChanges.isEmpty {
                    DisclosureGroup(L("工件、装夹或机床设置（\(diff.setupChanges.count)）",
                                      "Workpiece, fixtures or machine (\(diff.setupChanges.count))")) {
                        ForEach(diff.setupChanges) { changeRow($0) }
                    }.accessibilityIdentifier("cam.review.setupChanges")
                }
                ForEach(diff.toolDiffs.filter { $0.kind != .unchanged }) { item in
                    DisclosureGroup {
                        ForEach(item.changes) { changeRow($0) }
                    } label: {
                        HStack {
                            Text(item.name)
                            Spacer()
                            kindBadge(item.kind)
                        }
                    }.accessibilityIdentifier("cam.review.tool." + item.toolID)
                }
                ForEach(diff.operationDiffs.filter { $0.kind != .unchanged }) { item in
                    DisclosureGroup(isExpanded: binding(for: "op:" + item.operationID)) {
                        if item.changes.isEmpty {
                            Text(L("无字段变化", "No field changes")).font(.caption).foregroundStyle(.secondary)
                        } else {
                            ForEach(item.changes) { changeRow($0) }
                        }
                    } label: {
                        HStack(spacing: 8) {
                            if let index = item.currentIndex ?? item.baselineIndex {
                                Text("#\(index + 1)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            }
                            Text(item.name).lineLimit(2)
                            Spacer(minLength: 4)
                            kindBadge(item.kind)
                        }
                    }.accessibilityIdentifier("cam.review.operation." + item.operationID)
                }
            }
        }
    }

    private func binding(for key: String) -> Binding<Bool> {
        Binding(get: { expanded.contains(key) }, set: { isOpen in
            if isOpen { expanded.insert(key) } else { expanded.remove(key) }
        })
    }
    private func kindBadge(_ kind: CAMChangeKind) -> some View {
        let (zh, en, color): (String, String, Color) = switch kind {
        case .added: ("新增", "Added", .green)
        case .removed: ("已删除", "Removed", .red)
        case .modified: ("已修改", "Modified", .orange)
        case .reordered: ("已调序", "Reordered", .blue)
        case .unchanged: ("未变", "Unchanged", .secondary)
        }
        return Text(L(zh, en)).font(.caption2.weight(.semibold)).padding(.horizontal, 6).padding(.vertical, 3)
            .background(color.opacity(0.14), in: Capsule()).foregroundStyle(color)
    }
    private func changeRow(_ change: CAMFieldChange) -> some View {
        let label = CAMFieldLabels.title(for: change.path)
        return VStack(alignment: .leading, spacing: 3) {
            Text(L(label.zh, label.en)).font(.caption.weight(.medium))
            HStack(alignment: .firstTextBaseline) {
                Text(change.before ?? L("（无）", "(none)")).foregroundStyle(.secondary).strikethrough(change.before != nil)
                Image(systemName: "arrow.right").font(.caption2).foregroundStyle(.secondary)
                Text(change.after ?? L("（无）", "(none)")).textSelection(.enabled)
            }.font(.caption.monospacedDigit())
        }.padding(.vertical, 2).accessibilityIdentifier("cam.review.field." + change.path)
    }

    @ViewBuilder private func validitySection(_ validity: CAMGeometryValidityReport) -> some View {
        Section {
            if validity.findings.isEmpty {
                Label(L("未发现静态几何或已核对刀路问题。", "No static geometry or verified toolpath issues found."),
                      systemImage: "checkmark.shield").foregroundStyle(.green)
            } else {
                ForEach(validity.findings) { finding in
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: icon(for: finding.severity))
                            .foregroundStyle(color(for: finding.severity)).frame(width: 20, height: 24)
                        VStack(alignment: .leading, spacing: 3) {
                            if let name = finding.operationName { Text(name).font(.caption.weight(.semibold)) }
                            Text(L(finding.messageZH, finding.messageEN)).font(.callout).fixedSize(horizontal: false, vertical: true)
                        }
                    }.frame(minHeight: 32).accessibilityIdentifier("cam.review.finding." + finding.code)
                }
            }
        } header: {
            HStack {
                Text(L("刀路与几何有效性", "Toolpath and geometry validity"))
                Spacer()
                if validity.hasErrors {
                    Text(L("\(validity.errorCount) 项错误", "\(validity.errorCount) errors")).foregroundStyle(.red)
                } else if validity.hasWarnings {
                    Text(L("\(validity.warningCount) 项提醒", "\(validity.warningCount) warnings")).foregroundStyle(.orange)
                }
            }
        } footer: {
            Text(L("静态检查核对工序范围、刃长、孔位与毛坯/参考网格；生成后还会核对实际刀路、碰撞与去料量。",
                   "Static checks cover feature bounds, flute length, holes and stock/mesh. After calculation, actual paths, collisions and removal are also checked."))
        }
    }
    private func icon(for severity: CAMValiditySeverity) -> String {
        switch severity { case .error: "xmark.octagon.fill"; case .warning: "exclamationmark.triangle.fill"; case .info: "info.circle" }
    }
    private func color(for severity: CAMValiditySeverity) -> Color {
        switch severity { case .error: .red; case .warning: .orange; case .info: .blue }
    }

    @ViewBuilder private func summarySection(_ report: CAMReviewReport) -> some View {
        Section(L("工序摘要", "Operation summary")) {
            ForEach(report.operations) { op in
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text("#\(op.order) \(op.name)").strikethrough(!op.enabled)
                        Spacer()
                        Text(op.enabled ? strategyName(op.strategy) : L("已停用", "Disabled")).font(.caption).foregroundStyle(.secondary)
                    }
                    Text(op.toolName + (op.pathCount > 0 ? String(format: L(" · %d 条路径 / %d 点", " · %d paths / %d pts"), op.pathCount, op.pointCount) : ""))
                        .font(.caption).foregroundStyle(.secondary)
                    if let removed = op.removedMM3 {
                        Text(String(format: L("去除 %.2f mm³ · 剩余 %.2f mm³", "Removed %.2f mm³ · remaining %.2f mm³"), removed, op.remainingMM3 ?? 0))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }.frame(minHeight: 32)
            }
            if let result = report.result {
                LabeledContent(L("总去除 / 剩余", "Removed / remaining"),
                               value: String(format: "%.1f / %.1f mm³", result.removedMM3, result.remainingMM3)).monospacedDigit()
                if let seconds = result.nominalSeconds {
                    LabeledContent(L("名义动作时间", "Nominal motion time"), value: String(format: "%.2f s", seconds)).monospacedDigit()
                }
            }
        }
    }

    private var exportSection: some View {
        Section {
            Button { export(.markdown) } label: {
                Label(L("导出复核报告（Markdown）", "Export review report (Markdown)"), systemImage: "doc.text")
                    .frame(minHeight: 32)
            }.accessibilityIdentifier("cam.review.exportMarkdown")
            Button { export(.json) } label: {
                Label(L("导出复核报告（JSON）", "Export review report (JSON)"), systemImage: "curlybraces")
                    .frame(minHeight: 32)
            }.accessibilityIdentifier("cam.review.exportJSON")
        } footer: {
            Text(L("报告包含差异、有效性检查与工序摘要，可在复核后保存或分享。",
                   "The report records differences, validity findings and operation summaries for saving or sharing."))
        }
    }
    private func export(_ format: CAMReviewReportFormat) {
        do { exportItem = .init(url: try onExport(format)) }
        catch { problem = error.localizedDescription }
    }
}

// MARK: - Batch operation editing

struct CAMBatchEditSheet: View {
    let study: ManufacturingStudy
    let selectedIDs: Set<String>
    let apply: (CAMBatchEdit) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var edit = CAMBatchEdit()
    @State private var useEnabled = false
    @State private var enabled = true
    @State private var useTool = false
    @State private var toolID = ""
    @State private var useClearance = false
    @State private var useDepth = false
    @State private var useStepDown = false
    @State private var useStepOver = false
    @State private var useFeed = false
    @State private var usePlunge = false
    @State private var useFeedScale = false
    @State private var feedScale = 1.0
    @State private var useRPM = false

    private var targets: [ManufacturingCAM.Operation] {
        (study.cam?.operations ?? []).filter { selectedIDs.contains($0.id) }
    }
    private var representative: ManufacturingCAM.Operation? { targets.first }
    private var hasLiveToolRPM: Bool { targets.contains { $0.cutting != nil } }
    private var hasSelection: Bool {
        useEnabled || useTool || useClearance || useDepth || useStepDown || useStepOver || useFeed || usePlunge || useFeedScale || useRPM
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent(L("目标工序", "Target operations"), value: "\(targets.count)")
                    Text(targets.map(\.name).joined(separator: "、")).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                }
                Section(L("启用与刀具", "State and tool")) {
                    Toggle(L("设置启用状态", "Set enabled state"), isOn: $useEnabled)
                    if useEnabled { Toggle(L("执行工序", "Execute operations"), isOn: $enabled) }
                    Toggle(L("更换刀具", "Reassign tool"), isOn: $useTool)
                    if useTool {
                        Picker(L("刀具", "Tool"), selection: $toolID) {
                            ForEach(study.cam?.tools ?? []) { tool in Text(tool.name + " · " + toolKind(tool.kind)).tag(tool.id) }
                        }
                    }
                }
                Section(L("切深与步距 · mm", "Depths and step · mm")) {
                    optionalNumber(L("加工深度", "Depth"), active: $useDepth, value: value(\.depthMM), keyPath: \.depthMM)
                    optionalNumber(L("轴向切深", "Step down"), active: $useStepDown, value: value(\.stepDownMM), keyPath: \.stepDownMM)
                    optionalNumber(L("横向步距", "Step over"), active: $useStepOver, value: value(\.stepOverMM), keyPath: \.stepOverMM)
                    optionalNumber(L("安全高度", "Clearance"), active: $useClearance, value: value(\.clearanceMM), keyPath: \.clearanceMM)
                }
                Section(L("进给与转速", "Feeds and spindle")) {
                    optionalNumber(L("切削进给 · mm/min", "Cut feed · mm/min"), active: $useFeed, value: value(\.feedMMPerMinute), keyPath: \.feedMMPerMinute)
                    optionalNumber(L("下刀进给 · mm/min", "Plunge feed · mm/min"), active: $usePlunge, value: value(\.plungeFeedMMPerMinute), keyPath: \.plungeFeedMMPerMinute)
                    Toggle(L("按比例调整进给", "Scale feeds"), isOn: $useFeedScale)
                    if useFeedScale {
                        TextField(L("进给倍率", "Feed multiplier"), value: $feedScale, format: .number)
                            .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                    }
                    if hasLiveToolRPM {
                        Toggle(L("设置动力刀具主轴转速", "Set live-tool spindle RPM"), isOn: $useRPM)
                        if useRPM {
                            TextField("rpm", value: Binding(get: { edit.spindleRPM ?? representative?.cutting?.toolSpindleRPM ?? 2000 },
                                                           set: { edit.spindleRPM = $0 }), format: .number)
                                .keyboardType(.decimalPad).multilineTextAlignment(.trailing)
                        }
                    }
                }
                Section {
                    Text(L("应用后会返回工序列表统一核对；点按“应用”保存时才会写入并使旧刀路失效。",
                           "Changes return to the operation list for review. Tap Apply there to save and invalidate old toolpaths."))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .navigationTitle(L("批量修改工序", "Batch edit operations"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("应用更改", "Apply changes")) { submit() }
                        .disabled(!hasSelection).accessibilityIdentifier("cam.batch.apply")
                }
            }
            .onAppear {
                if toolID.isEmpty { toolID = representative?.toolID ?? study.cam?.tools.first?.id ?? "" }
            }
        }
        .presentationDetents([.large])
    }

    private func value(_ keyPath: KeyPath<ManufacturingCAM.Operation, Double>) -> Double {
        representative?[keyPath: keyPath] ?? 0
    }
    private func optionalNumber(_ label: String, active: Binding<Bool>, value: Double,
                                keyPath: WritableKeyPath<CAMBatchEdit, Double?>) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(label, isOn: active)
            if active.wrappedValue {
                TextField(label, value: Binding(get: { edit[keyPath: keyPath] ?? value }, set: { edit[keyPath: keyPath] = $0 }), format: .number)
                    .keyboardType(.numbersAndPunctuation).multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
            }
        }.frame(minHeight: 44)
    }
    private func submit() {
        var proposed = edit
        proposed.enabled = useEnabled ? enabled : nil
        proposed.toolID = useTool ? toolID : nil
        proposed.clearanceMM = useClearance ? (edit.clearanceMM ?? representative?.clearanceMM ?? 3) : nil
        proposed.depthMM = useDepth ? (edit.depthMM ?? representative?.depthMM ?? 1) : nil
        proposed.stepDownMM = useStepDown ? (edit.stepDownMM ?? representative?.stepDownMM ?? 1) : nil
        proposed.stepOverMM = useStepOver ? (edit.stepOverMM ?? representative?.stepOverMM ?? 1) : nil
        proposed.feedMMPerMinute = useFeed ? (edit.feedMMPerMinute ?? representative?.feedMMPerMinute ?? 200) : nil
        proposed.plungeFeedMMPerMinute = usePlunge ? (edit.plungeFeedMMPerMinute ?? representative?.plungeFeedMMPerMinute ?? 80) : nil
        proposed.feedScale = useFeedScale ? feedScale : nil
        proposed.spindleRPM = useRPM ? (edit.spindleRPM ?? representative?.cutting?.toolSpindleRPM ?? 2000) : nil
        apply(proposed)
        dismiss()
    }
}

// MARK: - Reusable operation templates

struct CAMTemplateLibrarySheet: View {
    let directory: URL
    var model: ManufacturingModel? = nil
    let study: ManufacturingStudy
    var replacingOperationID: String? = nil
    let apply: (ManufacturingStudy) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var library = CAMOperationTemplateLibrary()
    @State private var selectedTools: [String: String] = [:]
    @State private var problem = ""

    var body: some View {
        NavigationStack {
            List {
                if !problem.isEmpty {
                    Section { Text(problem).font(.callout).foregroundStyle(.orange).textSelection(.enabled) }
                }
                Section {
                    Text(replacingOperationID == nil
                         ? L("选择模板与当前项目中的兼容刀具，追加到工序末尾。模板不绑定原项目的刀具 ID 或坐标原点。",
                             "Choose a template and a compatible tool in this project to append. Templates do not carry over source tool IDs or origins.")
                         : L("选择模板与兼容刀具，替换当前工序并保留其列表位置。",
                             "Choose a template and compatible tool to replace the operation in place."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                templateSection(L("我的模板", "Saved templates"), templates: library.templates, deletable: true)
                templateSection(L("内置起点", "Built-in starting points"), templates: CAMOperationTemplate.builtIns, deletable: false)
            }
            .navigationTitle(L("工序模板", "Operation templates"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消", "Cancel")) { dismiss() } }
            }
            .onAppear {
                do { library = try loadLibrary(); problem = "" }
                catch { problem = error.localizedDescription }
            }
        }
        .presentationDetents([.large])
        .accessibilityIdentifier("cam.templates")
    }

    @ViewBuilder private func templateSection(_ title: String, templates: [CAMOperationTemplate], deletable: Bool) -> some View {
        if !templates.isEmpty {
            Section(title) {
                ForEach(templates) { template in
                    let compatible = (study.cam?.tools ?? []).filter { template.isCompatible(with: $0) }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(template.name).fontWeight(.medium)
                                Text(strategyName(template.strategy) + (template.nominalToolDiameterMM.map { String(format: " · Ø%.1f mm", $0) } ?? ""))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if template.requiresGaugeLength {
                                Text(L("需量规长", "Gauge length")).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        if !template.notes.isEmpty { Text(template.notes).font(.caption).foregroundStyle(.secondary) }
                        if compatible.isEmpty {
                            Label(template.requiresGaugeLength
                                  ? L("当前刀具库缺少兼容且填写量规长度的刀具。", "No compatible tool with a gauge length in the library.")
                                  : L("当前刀具库缺少兼容刀具。", "No compatible tool in the library."),
                                  systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                        } else {
                            HStack {
                                Picker(L("使用刀具", "Tool"), selection: toolBinding(for: template, compatible: compatible)) {
                                    ForEach(compatible) { tool in Text(tool.name).tag(tool.id) }
                                }.labelsHidden().frame(maxWidth: 180)
                                Spacer()
                                Button(replacingOperationID == nil ? L("添加", "Add") : L("替换", "Replace")) {
                                    instantiate(template)
                                }.buttonStyle(.borderedProminent).frame(minHeight: 32)
                                    .accessibilityIdentifier("cam.templates.apply." + template.id)
                            }
                        }
                    }.padding(.vertical, 4)
                }.onDelete { offsets in
                    guard deletable else { return }
                    for index in offsets {
                        let id = templates[index].id
                        do { library = try removeTemplate(id: id) } catch { problem = error.localizedDescription }
                    }
                }
            }
        }
    }
    private func toolBinding(for template: CAMOperationTemplate, compatible: [ManufacturingCAM.Tool]) -> Binding<String> {
        Binding(get: {
            if let chosen = selectedTools[template.id], compatible.contains(where: { $0.id == chosen }) { return chosen }
            let nominal = template.nominalToolDiameterMM
            return (compatible.first { nominal == nil || abs($0.diameterMM - nominal!) < 1e-6 } ?? compatible[0]).id
        }, set: { selectedTools[template.id] = $0 })
    }
    private func loadLibrary() throws -> CAMOperationTemplateLibrary {
        if let model { return try model.loadCAMTemplates() }
        return try CAMOperationTemplateLibrary.load(from: CAMOperationTemplateLibrary.fileURL(in: directory))
    }
    private func removeTemplate(id: String) throws -> CAMOperationTemplateLibrary {
        if let model { return try model.deleteCAMTemplate(id: id) }
        var value = try loadLibrary(); value.remove(id: id)
        try value.save(to: CAMOperationTemplateLibrary.fileURL(in: directory))
        return value
    }
    private func instantiate(_ template: CAMOperationTemplate) {
        do {
            let toolID = toolBinding(for: template, compatible: (study.cam?.tools ?? []).filter { template.isCompatible(with: $0) }).wrappedValue
            let edited = try study.applyingCAMTemplate(template, toolID: toolID, replacingOperationID: replacingOperationID)
            apply(edited)
            dismiss()
        } catch { problem = error.localizedDescription }
    }
}

struct CAMSaveTemplateSheet: View {
    let directory: URL
    var model: ManufacturingModel? = nil
    let operation: ManufacturingCAM.Operation
    let tool: ManufacturingCAM.Tool?
    let onSaved: (CAMOperationTemplateLibrary) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var notes = ""
    @State private var problem = ""

    init(directory: URL, model: ManufacturingModel? = nil, operation: ManufacturingCAM.Operation, tool: ManufacturingCAM.Tool?,
         onSaved: @escaping (CAMOperationTemplateLibrary) -> Void) {
        self.directory = directory; self.model = model; self.operation = operation; self.tool = tool; self.onSaved = onSaved
        _name = State(initialValue: operation.name)
    }
    var body: some View {
        NavigationStack {
            Form {
                Section(L("模板信息", "Template")) {
                    TextField(L("名称", "Name"), text: $name).accessibilityIdentifier("cam.template.name")
                    TextField(L("备注（可选）", "Notes (optional)"), text: $notes, axis: .vertical).lineLimit(2...4)
                }
                Section {
                    LabeledContent(L("策略", "Strategy"), value: strategyName(operation.strategy))
                    LabeledContent(L("来源刀具", "Source tool"), value: tool.map { "\($0.name) · Ø\($0.diameterMM)" } ?? L("未选择", "Unassigned"))
                    Text(L("保存加工策略、切深、步距、进给与孔循环等设置；不包含刀具 ID、零件网格或坐标原点。",
                           "Saves strategy, depths, step, feeds and cycle settings without tool IDs, part meshes or origins."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !problem.isEmpty { Section { Text(problem).foregroundStyle(.orange).font(.callout) } }
            }
            .navigationTitle(L("存为工序模板", "Save as operation template"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L("取消", "Cancel")) { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("保存", "Save")) {
                        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { problem = L("请填写模板名称。", "Enter a template name."); return }
                        do {
                            let template = CAMOperationTemplate(name: trimmed, notes: notes.trimmingCharacters(in: .whitespacesAndNewlines),
                                                                operation: operation, tool: tool)
                            let library: CAMOperationTemplateLibrary
                            if let model { library = try model.saveCAMTemplate(template) }
                            else {
                                var value = try CAMOperationTemplateLibrary.load(from: CAMOperationTemplateLibrary.fileURL(in: directory))
                                try value.upsert(template)
                                try value.save(to: CAMOperationTemplateLibrary.fileURL(in: directory))
                                library = value
                            }
                            onSaved(library); dismiss()
                        } catch { problem = error.localizedDescription }
                    }.accessibilityIdentifier("cam.template.save")
                }
            }
        }.presentationDetents([.medium])
    }
}
#endif
