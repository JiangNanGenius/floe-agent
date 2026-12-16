// SPDX-License-Identifier: MPL-2.0
//
//  CAD2DBatchEditPanel.swift
//  FloeCADKit
//
//  Native iPad-first 2D batch panel: sketch-layer visibility, selected-object
//  or whole-layer construction/transform edits, DXF/DWG source-layer scope,
//  batch parameter preview with dimension-association checks, and one-step
//  Undo apply through `CAD2DBatchEditService`.
//

#if canImport(SwiftUI) && canImport(UIKit)
import SwiftUI
import simd

struct CAD2DBatchEditPanel: View {
    private enum Scope: String, CaseIterable, Identifiable {
        case selection
        case sketch
        case sourceLayer
        var id: String { rawValue }
    }

    private enum ParameterChoice: String, CaseIterable, Identifiable {
        case none, radius, diameter, width, height, lineLength, polygonSides
        var id: String { rawValue }

        var title: String {
            switch self {
            case .none: return CADStudioText.text("无", "None")
            case .radius: return CADStudioText.text("半径", "Radius")
            case .diameter: return CADStudioText.text("直径", "Diameter")
            case .width: return CADStudioText.text("矩形宽度", "Rectangle width")
            case .height: return CADStudioText.text("矩形高度", "Rectangle height")
            case .lineLength: return CADStudioText.text("直线长度", "Line length")
            case .polygonSides: return CADStudioText.text("多边形边数", "Polygon sides")
            }
        }
    }

    let document: FloeCADDocument
    @Environment(\.dismiss) private var dismiss
    @Bindable private var settings = CADPreferences.shared

    @State private var scope: Scope = .sketch
    @State private var selectedLayer: String = ""
    @State private var constructionChoice: Int = 0 // 0 keep, 1 construction, 2 regular
    @State private var deltaX: Double?
    @State private var deltaY: Double?
    @State private var rotationDegrees: Double?
    @State private var scalePercent: Double?
    @State private var parameterChoice: ParameterChoice = .none
    @State private var parameterValue: Double?

    @State private var baseChangeCount: Int = 0
    @State private var preview: CAD2DBatchEditPreview?
    @State private var previewStale = false
    @State private var outcomeMessage: String?
    @State private var errorMessage: String?
    @State private var confirmDelete = false
    @State private var lastAppliedUndoAvailable = false

    private var model: EditorViewModel { document.viewModel() }
    private var sketch: Sketch? {
        if let active = model.activeSketch { return active }
        return document.session.document.sketches.first
    }
    private var sourceLayers: [String] {
        guard let source = sketch?.drawingSource else { return [] }
        var seen = Set<String>()
        return source.snapshot.selectedLayers.filter { seen.insert($0).inserted }
    }
    private var selectionCount: Int {
        guard let sketch else { return 0 }
        return sketch.entities.filter { model.selectedSketchEntityIDs.contains($0.id) }.count
    }

    private var inputFingerprint: String {
        let ids = model.selectedSketchEntityIDs.map(\.uuidString).sorted().joined(separator: ",")
        return [
            scope.rawValue, selectedLayer, "\(constructionChoice)",
            "\(deltaX ?? .nan)", "\(deltaY ?? .nan)", "\(rotationDegrees ?? .nan)",
            "\(scalePercent ?? .nan)", parameterChoice.rawValue,
            "\(parameterValue ?? .nan)", ids,
        ].joined(separator: "|")
    }

    private var deleteConfirmationMessage: Text {
        guard let preview else {
            return Text(CADStudioText.text(
                "将删除目标图元及其关联尺寸。",
                "Target entities and their linked dimensions will be deleted."))
        }
        let message = CADStudioText.format(
            "将删除 %d 个图元，同时移除 %d 个关联尺寸和 %d 个约束。此操作可通过一次撤销恢复。",
            "This deletes %d entities and removes %d linked dimensions and %d constraints. One Undo restores everything.",
            preview.targetCount, preview.removedDimensionCount,
            preview.removedConstraintCount)
        return Text(message)
    }

    @ViewBuilder
    private var deleteConfirmationActions: some View {
        Button(CADStudioText.text("删除并移除关联尺寸", "Delete and Remove Linked Dimensions"),
               role: .destructive) {
            applyDelete()
        }
        .accessibilityIdentifier("CAD2DBatchDeleteConfirm")
        Button(CADStudioText.text("取消", "Cancel"), role: .cancel) {}
    }

    @ViewBuilder
    private func editorSections(for sketch: Sketch) -> some View {
        scopeSection(sketch)
        layerSection(sketch)
        constructionSection
        transformSection
        parameterSection
        actionSection
    }

    @ViewBuilder
    private var emptySketchView: some View {
        ContentUnavailableView {
            Label(CADStudioText.text("没有 2D 草图", "No 2D Sketch"),
                  systemImage: "square.dashed")
        } description: {
            Text(CADStudioText.text(
                "请先在 2D 工作区创建一个草图。",
                "Create a sketch in the 2D workspace first."))
        }
    }

    @ViewBuilder
    private func outcomeSection(_ message: String) -> some View {
        Section {
            Label(message, systemImage: "checkmark.circle")
                .font(.callout)
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("CAD2DBatchOutcome")
            if lastAppliedUndoAvailable {
                Button(action: undoLastBatch) {
                    Label(CADStudioText.text("撤销批量编辑", "Undo Batch Edit"),
                          systemImage: "arrow.uturn.backward")
                }
                .accessibilityIdentifier("CAD2DBatchUndoButton")
            }
        }
    }

    @ViewBuilder
    private func errorSection(_ message: String) -> some View {
        Section {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.callout)
                .foregroundStyle(.red)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
                .accessibilityIdentifier("CAD2DBatchError")
        }
    }

    @ViewBuilder
    private var statusSections: some View {
        if let preview {
            previewSection(preview)
        }
        if let outcomeMessage {
            outcomeSection(outcomeMessage)
        }
        if let errorMessage {
            errorSection(errorMessage)
        }
    }

    @ViewBuilder
    private var formContent: some View {
        Form {
            if let sketch {
                editorSections(for: sketch)
            } else {
                emptySketchView
            }
            statusSections
        }
    }

    var body: some View {
        NavigationStack {
            formContent
                .navigationTitle(CADStudioText.text("2D 批量编辑", "2D Batch Edit"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(CADStudioText.text("完成", "Done")) { dismiss() }
                            .accessibilityIdentifier("CAD2DBatchCloseButton")
                    }
                }
                .onAppear(perform: handleAppear)
                .onChange(of: inputFingerprint) { _, _ in
                    markEdited()
                }
                .confirmationDialog(
                    CADStudioText.text("删除目标图元？", "Delete Target Entities?"),
                    isPresented: $confirmDelete,
                    titleVisibility: .visible,
                    actions: { deleteConfirmationActions },
                    message: { deleteConfirmationMessage }
                )
        }
        .accessibilityIdentifier("CAD2DBatchEditPanel")
    }

    private func handleAppear() {
        baseChangeCount = document.session.changeCount
        if selectionCount > 0 { scope = .selection }
        if let first = sourceLayers.first, selectedLayer.isEmpty {
            selectedLayer = first
        }
    }

    private func undoLastBatch() {
        document.undo()
        lastAppliedUndoAvailable = document.canUndo
        outcomeMessage = CADStudioText.text(
            "已撤销上一步批量编辑。",
            "Undid the last batch edit.")
        refreshPreview()
    }

    // MARK: - Sections

    @ViewBuilder
    private func scopeSection(_ sketch: Sketch) -> some View {
        Section {
            Picker(CADStudioText.text("编辑范围", "Edit scope"), selection: $scope) {
                if selectionCount > 0 {
                    Text(CADStudioText.format(
                        "选中的图元（%d）", "Selected entities (%d)", selectionCount))
                        .tag(Scope.selection)
                }
                Text(CADStudioText.format(
                    "整个草图（%d）", "Entire sketch (%d)", sketch.entities.count))
                    .tag(Scope.sketch)
                if !sourceLayers.isEmpty {
                    Text(CADStudioText.text("导入图纸图层", "Drawing source layer"))
                        .tag(Scope.sourceLayer)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("CAD2DBatchScopePicker")

            if scope == .sourceLayer {
                Picker(CADStudioText.text("图纸图层", "Source layer"),
                       selection: $selectedLayer) {
                    ForEach(sourceLayers, id: \.self) { layer in
                        Text(layer).tag(layer)
                    }
                }
                .accessibilityIdentifier("CAD2DBatchLayerPicker")
            }
        } header: {
            Text(CADStudioText.format("目标：%@", "Target: %@", sketch.name))
        } footer: {
            Text(CADStudioText.text(
                "留空的变换或参数字段不会修改。锁定的图元、外部投影关联或不兼容的图元类型会在预览中单独列出并跳过。",
                "Blank transform or parameter fields are left unchanged. Locked, projected or incompatible entities are listed and skipped in the preview."))
        }
    }

    @ViewBuilder
    private func layerSection(_ sketch: Sketch) -> some View {
        Section(CADStudioText.text("2D 图层可见性", "2D Layer Visibility")) {
            HStack(spacing: 8) {
                Button {
                    applyLayerVisibility(sketch, hidden: !sketch.isHidden)
                } label: {
                    Label(sketch.isHidden
                          ? CADStudioText.text("显示此草图", "Show Sketch")
                          : CADStudioText.text("隐藏此草图", "Hide Sketch"),
                          systemImage: sketch.isHidden ? "eye" : "eye.slash")
                }
                .buttonStyle(.bordered)
                .disabled(document.isReadOnly)
                .accessibilityIdentifier("CAD2DBatchToggleLayerVisibility")

                Spacer()
                Button(CADStudioText.text("全部显示", "Show All")) {
                    applyAllLayers(hidden: false)
                }
                .buttonStyle(.bordered)
                .disabled(document.isReadOnly)
                .accessibilityIdentifier("CAD2DBatchShowAllLayers")
                Button(CADStudioText.text("全部隐藏", "Hide All")) {
                    applyAllLayers(hidden: true)
                }
                .buttonStyle(.bordered)
                .disabled(document.isReadOnly)
                .accessibilityIdentifier("CAD2DBatchHideAllLayers")
            }
            .frame(minHeight: 44)
        }
    }

    @ViewBuilder
    private var constructionSection: some View {
        Section(CADStudioText.text("构造属性", "Construction")) {
            Picker(CADStudioText.text("图元属性", "Entity role"),
                   selection: $constructionChoice) {
                Text(CADStudioText.text("保持不变", "Keep")).tag(0)
                Text(CADStudioText.text("构造线", "Construction")).tag(1)
                Text(CADStudioText.text("普通图元", "Regular")).tag(2)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("CAD2DBatchConstructionPicker")
        }
    }

    @ViewBuilder
    private var transformSection: some View {
        let unit = settings.unit
        Section(CADStudioText.format("变换（%@，留空不修改）",
                                     "Transform (%@, blank = unchanged)", unit.symbol)) {
            HStack {
                Text("ΔX")
                Spacer()
                TextField("ΔX", value: $deltaX, format: .number.precision(.fractionLength(0...4)))
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("CAD2DBatchDeltaX")
            }
            HStack {
                Text("ΔY")
                Spacer()
                TextField("ΔY", value: $deltaY, format: .number.precision(.fractionLength(0...4)))
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("CAD2DBatchDeltaY")
            }
            HStack {
                Text(CADStudioText.text("旋转角度（°）", "Rotation (°)"))
                Spacer()
                TextField("0", value: $rotationDegrees, format: .number.precision(.fractionLength(0...3)))
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("CAD2DBatchRotation")
            }
            HStack {
                Text(CADStudioText.text("缩放比例（%）", "Scale (%)"))
                Spacer()
                TextField("100", value: $scalePercent, format: .number.precision(.fractionLength(0...2)))
                    .keyboardType(.numbersAndPunctuation)
                    .multilineTextAlignment(.trailing)
                    .accessibilityIdentifier("CAD2DBatchScale")
            }
        }
    }

    @ViewBuilder
    private var parameterSection: some View {
        Section(CADStudioText.text("批量参数", "Batch Parameter")) {
            Picker(CADStudioText.text("参数类型", "Parameter"),
                   selection: $parameterChoice) {
                ForEach(ParameterChoice.allCases) { choice in
                    Text(choice.title).tag(choice)
                }
            }
            .accessibilityIdentifier("CAD2DBatchParameterPicker")

            if parameterChoice != .none {
                HStack {
                    Text(parameterChoice == .polygonSides
                         ? CADStudioText.text("边数", "Sides")
                         : settings.unit.symbol)
                    Spacer()
                    if parameterChoice == .polygonSides {
                        TextField("6", value: $parameterValue,
                                  format: .number.precision(.fractionLength(0)))
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("CAD2DBatchParameterValue")
                    } else {
                        TextField("0", value: $parameterValue,
                                  format: .number.precision(.fractionLength(0...4)))
                            .keyboardType(.numbersAndPunctuation)
                            .multilineTextAlignment(.trailing)
                            .accessibilityIdentifier("CAD2DBatchParameterValue")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var actionSection: some View {
        Section {
            HStack(spacing: 10) {
                Button {
                    runPreview()
                } label: {
                    Label(CADStudioText.text("预览更改", "Preview Changes"),
                          systemImage: "eye")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("CAD2DBatchPreviewButton")

                Button {
                    applyBatch()
                } label: {
                    Label(CADStudioText.text("应用", "Apply"),
                          systemImage: "checkmark")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .buttonStyle(.borderedProminent)
                .disabled(document.isReadOnly || preview?.canApply != true || previewStale)
                .accessibilityIdentifier("CAD2DBatchApplyButton")
            }
            Button(role: .destructive) {
                if preview == nil || previewStale { runPreview() }
                confirmDelete = true
            } label: {
                Label(CADStudioText.text("删除目标图元…", "Delete Target Entities…"),
                      systemImage: "trash")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.bordered)
            .disabled(document.isReadOnly || (preview?.targetCount ?? 0) == 0)
            .accessibilityIdentifier("CAD2DBatchDeleteButton")
        } footer: {
            Text(CADStudioText.text(
                "“应用”将几何、驱动尺寸和关联特征重建合并为一步撤销。",
                "Apply commits geometry, driving dimensions and dependent feature rebuilds as one Undo step."))
        }
    }

    @ViewBuilder
    private func previewSection(_ preview: CAD2DBatchEditPreview) -> some View {
        Section(CADStudioText.text("预览与关联检查", "Preview & Association Check")) {
            Text(preview.summaryText)
                .font(.callout.weight(.medium))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("CAD2DBatchPreviewSummary")

            if previewStale {
                Label(CADStudioText.text(
                    "图纸或输入已更改，请重新预览。",
                    "The drawing or inputs changed. Preview again."),
                      systemImage: "arrow.clockwise")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            ForEach(Array(preview.changes.prefix(40))) { change in
                previewChangeRow(change)
            }
            if preview.changes.count > 40 {
                Text(CADStudioText.format(
                    "仅显示前 40 项，共 %d 项。",
                    "Showing first 40 of %d items.", preview.changes.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            ForEach(preview.issues.prefix(8), id: \.self) { issue in
                Label(issue, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            associationCheckView(preview.associationIssuesAfter)
        }
    }

    @ViewBuilder
    private func previewChangeRow(_ change: CAD2DBatchEntityChange) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(change.kind)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(String(change.entityID.uuidString.prefix(8)))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                if change.isSkipped {
                    PanelBadge(text: CADStudioText.text("已跳过", "Skipped"), tint: .orange)
                }
            }
            Text(change.before)
                .font(.caption)
                .foregroundStyle(.secondary)
            if !change.isSkipped {
                Text("→ \(change.after)")
                    .font(.caption.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
            } else if let reason = change.skippedReason {
                Text(reason)
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func associationCheckView(_ issues: [CADWorkbenchReferenceIssue]) -> some View {
        let dimensionIssues = issues.filter { $0.kind.contains("dimension") }
        if dimensionIssues.isEmpty {
            Label(CADStudioText.text(
                "尺寸关联检查通过，无悬空或失配尺寸。",
                "Dimension association check passed: no dangling or mismatched dimensions."),
                  systemImage: "checkmark.shield")
                .font(.caption)
                .foregroundStyle(.green)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("CAD2DBatchAssociationOK")
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Label(CADStudioText.format(
                    "尺寸关联检查发现 %d 个问题",
                    "Dimension association check found %d issue(s)", dimensionIssues.count),
                      systemImage: "exclamationmark.triangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                ForEach(dimensionIssues.prefix(6)) { issue in
                    Text(issue.message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityIdentifier("CAD2DBatchAssociationIssues")
        }
    }

    // MARK: - Actions

    private func markEdited() {
        if preview != nil { previewStale = true }
        outcomeMessage = nil
    }

    private func refreshPreview() {
        markEdited()
    }

    private func buildRequest(delete: Bool = false) -> CAD2DBatchEditRequest {
        let unit = settings.unit
        var ids: Set<UUID> = []
        var layer: String?
        switch scope {
        case .selection:
            ids = model.selectedSketchEntityIDs
        case .sketch:
            ids = []
        case .sourceLayer:
            layer = selectedLayer
        }
        let construction: Bool?
        switch constructionChoice {
        case 1: construction = true
        case 2: construction = false
        default: construction = nil
        }
        let dx = deltaX.map { unit.mm(fromDisplay: $0) }
        let dy = deltaY.map { unit.mm(fromDisplay: $0) }
        let translation: SIMD2<Double>?
        if dx != nil || dy != nil {
            translation = SIMD2(dx ?? 0, dy ?? 0)
        } else {
            translation = nil
        }
        let scale: Double?
        if let scalePercent {
            scale = scalePercent / 100
        } else {
            scale = nil
        }
        var parameter: CAD2DBatchParameter?
        if let parameterValue {
            switch parameterChoice {
            case .none: parameter = nil
            case .radius: parameter = .radius(mm: unit.mm(fromDisplay: parameterValue))
            case .diameter: parameter = .diameter(mm: unit.mm(fromDisplay: parameterValue))
            case .width: parameter = .width(mm: unit.mm(fromDisplay: parameterValue))
            case .height: parameter = .height(mm: unit.mm(fromDisplay: parameterValue))
            case .lineLength: parameter = .lineLength(mm: unit.mm(fromDisplay: parameterValue))
            case .polygonSides: parameter = .polygonSides(Int(parameterValue.rounded()))
            }
        }
        return CAD2DBatchEditRequest(
            sketchID: sketch?.id.raw,
            entityIDs: ids,
            sourceLayer: layer,
            expectedChangeCount: baseChangeCount,
            setConstruction: construction,
            deleteEntities: delete,
            translateMM: translation,
            rotateDegrees: rotationDegrees,
            scaleFactor: scale,
            parameter: parameter)
    }

    private func runPreview() {
        errorMessage = nil
        outcomeMessage = nil
        if document.session.changeCount != baseChangeCount {
            baseChangeCount = document.session.changeCount
        }
        let result = document.preview2DBatchEdit(buildRequest(delete: false))
        preview = result
        previewStale = false
        if !result.canApply, let first = result.issues.first {
            errorMessage = first
        }
    }

    private func applyBatch() {
        errorMessage = nil
        outcomeMessage = nil
        let outcome = document.apply2DBatchEdit(buildRequest(delete: false))
        if outcome.isOK {
            outcomeMessage = CADStudioText.format(
                "已应用批量编辑（%@），可使用一次撤销恢复。",
                "Batch edit applied (%@). One Undo restores the previous state.",
                preview?.summaryText ?? "")
            lastAppliedUndoAvailable = document.canUndo
            baseChangeCount = document.session.changeCount
            preview = nil
            previewStale = false
        } else {
            errorMessage = outcome.message
                ?? CADStudioText.text("批量编辑未应用。", "The batch edit was not applied.")
        }
    }

    private func applyDelete() {
        errorMessage = nil
        outcomeMessage = nil
        let outcome = document.apply2DBatchEdit(buildRequest(delete: true))
        if outcome.isOK {
            outcomeMessage = CADStudioText.text(
                "已删除目标图元及其关联尺寸，可使用一次撤销恢复。",
                "Deleted the target entities and their linked dimensions. One Undo restores them.")
            lastAppliedUndoAvailable = document.canUndo
            baseChangeCount = document.session.changeCount
            preview = nil
            previewStale = false
        } else {
            errorMessage = outcome.message
        }
    }

    private func applyLayerVisibility(_ sketch: Sketch, hidden: Bool) {
        errorMessage = nil
        outcomeMessage = nil
        baseChangeCount = document.session.changeCount
        let outcome = document.apply2DLayerBatch(CAD2DLayerBatchRequest(
            sketchIDs: [sketch.id.raw], expectedChangeCount: baseChangeCount, hidden: hidden))
        if outcome.isOK {
            outcomeMessage = hidden
                ? CADStudioText.text("已隐藏草图图层。", "Sketch layer hidden.")
                : CADStudioText.text("已显示草图图层。", "Sketch layer shown.")
            lastAppliedUndoAvailable = document.canUndo
            baseChangeCount = document.session.changeCount
            previewStale = preview != nil
        } else {
            errorMessage = outcome.message
        }
    }

    private func applyAllLayers(hidden: Bool) {
        errorMessage = nil
        outcomeMessage = nil
        baseChangeCount = document.session.changeCount
        let ids = Set(document.session.document.sketches.map(\.id.raw))
        let outcome = document.apply2DLayerBatch(CAD2DLayerBatchRequest(
            sketchIDs: ids, expectedChangeCount: baseChangeCount, hidden: hidden))
        if outcome.isOK {
            outcomeMessage = hidden
                ? CADStudioText.text("已隐藏全部 2D 草图图层。", "All 2D sketch layers hidden.")
                : CADStudioText.text("已显示全部 2D 草图图层。", "All 2D sketch layers shown.")
            lastAppliedUndoAvailable = document.canUndo
            baseChangeCount = document.session.changeCount
            previewStale = preview != nil
        } else {
            errorMessage = outcome.message
        }
    }
}
#endif
