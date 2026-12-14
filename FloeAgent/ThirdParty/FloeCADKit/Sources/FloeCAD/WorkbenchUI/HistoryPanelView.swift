//
//  HistoryPanelView.swift
//  openshape3d
//
//  Feature history / timeline panel (Phase D, Task C3): a leading sidebar
//  listing the parametric feature nodes in creation order (top = oldest) with
//  rename, suppress, delete, Zoom to, tap-to-select, an error badge, and an
//  inline distance editor for extrude / push-pull nodes. Mirrors the structure
//  and style of ItemsPanelView; consumes the C2 VM panel API.
//

import SwiftUI

struct HistoryPanelView: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        let rows = viewModel.historyRows
        let rejected = viewModel.rejectedHistoryIDs
        let issues = rows.filter { $0.hasError || rejected.contains($0.id) }
        let selected = rows.first { viewModel.selectedHistoryFeatureIDs.contains($0.id) }
        return ScrollViewReader { proxy in
            VStack(spacing: 0) {
                HStack {
                    sectionHeader(FloeCADStrings.text("cad.toolbar.history", "Feature Tree"))
                    Spacer()
                    if !issues.isEmpty {
                        Menu {
                            ForEach(issues) { row in
                                Button(row.name) {
                                    viewModel.selectFeature(row.id)
                                    viewModel.zoomToFeature(row.id)
                                    proxy.scrollTo(row.id, anchor: .center)
                                }
                            }
                        } label: {
                            Label(String(issues.count), systemImage: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                        }
                        .accessibilityLabel(CAD2DDraftingText.text("定位重建问题", "Locate rebuild issues"))
                        .accessibilityIdentifier("HistoryIssues")
                    }
                    if let selected {
                        Button {
                            proxy.scrollTo(selected.id, anchor: .center)
                            viewModel.zoomToFeature(selected.id)
                        } label: { Image(systemName: "scope").frame(width: 36, height: 36) }
                        .accessibilityLabel(CAD2DDraftingText.text("定位所选特征", "Locate selected feature"))
                        .accessibilityIdentifier("HistoryLocateSelected")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.top, 4)
                Divider()
                timeline(rows, rejected: rejected)
            }
        }
        .frame(width: 290)
        .frame(maxHeight: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .accessibilityIdentifier("HistoryPanel")
    }

    private func timeline(_ rows: [EditorViewModel.FeatureRow], rejected: Set<FeatureID>) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                if !viewModel.historyConstructionPlanes.isEmpty {
                    sectionHeader(FloeCADStrings.text("cad.ui.items.planes", "Planes"))
                    ForEach(viewModel.historyConstructionPlanes, id: \.id) { plane in
                        let selected = viewModel.selectedPlane?.id == plane.id
                        let planeName = CADSelectionContext.constructionPlaneName(plane.id, in: viewModel.session.document.planes)
                        Button { viewModel.selectHistoryPlane(plane.id) } label: {
                            Label(planeName, systemImage: "square.3.layers.3d")
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(8)
                                .background(selected ? Color.accentColor.opacity(0.16) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("HistoryPlane-" + planeName)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
                if rows.isEmpty {
                    emptyRow(FloeCADStrings.text("cad.ui.history.noFeatures", "No features yet"))
                }
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    // Subtle divider marking where rollback begins: the first
                    // rolled-back row (the one whose predecessor is still active).
                    if row.isRolledBack,
                       index == 0 || rows[index - 1].isRolledBack == false {
                        rollbackDivider
                    }
                    HistoryRowView(
                        inputReset: viewModel.historyInputReset,
                        wasRejected: rejected.contains(row.id),
                        icon: iconName(for: row.id),
                        row: row,
                        isSelected: viewModel.selectedHistoryFeatureIDs.contains(row.id),
                        onSelect: { viewModel.selectFeature(row.id) },
                        onRename: { viewModel.renameFeature(row.id, to: $0) },
                        onToggleSuppressed: {
                            viewModel.setFeatureSuppressed(row.id, !row.suppressed)
                        },
                        onZoom: { viewModel.zoomToFeature(row.id) },
                        onDelete: { viewModel.deleteFeature(row.id) },
                        onRollbackHere: { viewModel.rollbackToFeature(row.id) },
                        onEditReferences: viewModel.referenceEditLabel(row.id).map { label in
                            (label: label, action: { viewModel.beginReferenceEdit(row.id) })
                        },
                        onEditScalar: { viewModel.editFeatureScalar(row.id, key: $0, value: $1) },
                        onSetOptionToggle: { viewModel.setFeatureOption(row.id, key: $0, toggle: $1) },
                        onSetOptionChoice: { viewModel.setFeatureOption(row.id, key: $0, choice: $1) },
                        onEditPatternCount: { viewModel.editPatternCount(row.id, $0) },
                        onEditPatternSpacing: { viewModel.editPatternSpacing(row.id, $0) },
                        onEditPatternAngle: { viewModel.editPatternAngle(row.id, $0) },
                        axisChoices: viewModel.featureAxisChoices,
                        onEditAxis: { viewModel.setFeatureConstructionAxis(row.id, axis: $0) }
                    )
                    .id(row.id)
                    // Drag-to-reorder: the payload is the node's UUID; dropping it
                    // onto another row moves it to that row's position. Replaying
                    // out of dependency order surfaces a broken-ref badge (handled
                    // by the feature graph), so the reorder is never forbidden.
                    .draggable(AppDragPayload(kind: "feature", id: row.id.raw.uuidString)) {
                        Label(row.name, systemImage: "line.3.horizontal")
                            .font(.caption).padding(6)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                    }
                    // Typed payload (`AppDragPayload`): a String here was
                    // pasted into the row's Distance field by the text
                    // field's own drop handling.
                    .dropDestination(for: AppDragPayload.self) { items, _ in
                        reorder(droppedIDs: items.filter { $0.kind == "feature" }.map(\.id), onto: index)
                    }
                }
            }
            .padding(12)
        }
    }

    /// Move the dragged feature (by UUID payload) to the drop row's index.
    private func reorder(droppedIDs: [String], onto index: Int) -> Bool {
        guard let str = droppedIDs.first, let uuid = UUID(uuidString: str) else { return false }
        viewModel.moveFeature(FeatureID(raw: uuid), to: index)
        return true
    }

    private func sectionHeader(_ title: String) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.barLabel)
            Spacer(minLength: 4)
            // When the timeline is rolled back, offer a one-tap return to the
            // full (latest) history. Hidden when rollbackIndex is nil.
            if viewModel.rollbackIndex != nil {
                Button {
                    viewModel.clearRollback()
                } label: {
                    Label(FloeCADStrings.label("cad.ui.history.returnToLatest", "Return to Latest"),
                          systemImage: "arrow.uturn.forward")
                        .font(.caption2.weight(.semibold))
                        .labelStyle(.titleAndIcon)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .accessibilityIdentifier("ReturnToLatest")
            }
        }
        .padding(.top, 10)
        .padding(.bottom, 2)
    }

    /// A thin dashed rule drawn just above the first rolled-back row to mark the
    /// boundary between the active (evaluated) prefix and the rolled-back tail.
    private var rollbackDivider: some View {
        HStack(spacing: 6) {
            Image(systemName: "arrow.uturn.backward.circle")
                .font(.system(size: 11))
            Text(FloeCADStrings.label("cad.ui.history.rolledBack", "Rolled back"))
                .font(.caption2.weight(.semibold))
            VStack { Divider() }
        }
        .foregroundStyle(.tint)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .accessibilityIdentifier("RollbackDivider")
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.barLabelDim)
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
    }

    /// SF Symbol for a node kind (read directly from the graph node).
    private func iconName(for id: FeatureID) -> String {
        guard let node = viewModel.session.document.features.node(id) else { return "gearshape" }
        switch node.kind {
        case .primitive, .baseSolid, .polygonCage, .voxelRemesh, .hybrid: return "cube"
        case .mechanical: return "square.stack.3d.up"
        case .extrude: return "square.stack.3d.up"
        case .draftExtrude: return "square.stack.3d.up.trianglebadge.exclamationmark"
        case .boolean: return "circle.lefthalf.filled"
        case .split: return "rectangle.split.2x1"
        case .pushPull: return "hand.draw"
        case .moveFace: return "arrow.up.and.down.and.arrow.left.and.right"
        case .scaleFace: return "arrow.down.left.and.arrow.up.right"
        case .rotateFace: return "rotate.3d"
        case .draftFace: return "triangle.righthalf.filled"
        case .revolve: return "arrow.triangle.2.circlepath"
        case .hole: return "circle.dashed"
        case .thread: return "bolt.horizontal"
        case .sweep: return "scribble.variable"
        case .loft: return "square.on.square.dashed"
        case .surface: return "square.3.layers.3d"
        case .transform: return "move.3d"
        case .mirror: return "flip.horizontal"
        case .pattern: return "square.grid.3x3"
        case .chamfer: return "square.on.circle"
        case .fillet: return "circle.circle"
        case let .advancedBlend(_, _, law): return law.mode.isFillet ? "circle.circle" : "square.on.circle"
        case .shell, .regionShell: return "cube.transparent"
        case .deleteFace: return "square.slash"
        case .replaceFace: return "arrow.up.and.down.square"
        }
    }

}

/// One history row: a type icon, an editable name with the kind label beneath,
/// an inline labelled field per editable scalar (`row.scalars`: distance,
/// angle, radius, setback, thickness, factor, draft), a suppress toggle; tap
/// selects, an error badge surfaces the last eval error, and a context menu
/// offers Zoom to / Delete.
nonisolated enum HistoryParameterInput {
    static func number(_ raw: String, unit: String = "") -> Double? {
        guard raw.utf8.count <= 256 else { return nil }
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !unit.isEmpty, text.hasSuffix(unit) { text.removeLast(unit.count) }
        guard let value = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
                ?? ExpressionEvaluator.evaluateStrict(text, variables: [:]),
              value.isFinite else { return nil }
        return value
    }

    static func count(_ text: String) -> Int? {
        guard let value = number(text), let count = Int(exactly: value),
              PatternSpec.allowedCounts.contains(count) else { return nil }
        return count
    }
}

private struct HistoryRowView: View {
    let inputReset: Int
    let wasRejected: Bool
    @State private var inputError: String?
    let icon: String
    let row: EditorViewModel.FeatureRow
    let isSelected: Bool
    let onSelect: () -> Void
    let onRename: (String) -> Void
    let onToggleSuppressed: () -> Void
    let onZoom: () -> Void
    let onDelete: () -> Void
    let onRollbackHere: () -> Void
    /// Non-nil when the kind re-picks references: "Edit Edges" (chamfer /
    /// fillet) or "Edit Faces" (shell / delete face) with the action.
    let onEditReferences: (label: String, action: () -> Void)?
    let onEditScalar: (EditorViewModel.FeatureScalarKey, Double) -> Void
    let onSetOptionToggle: (EditorViewModel.FeatureOptionKey, Bool) -> Void
    let onSetOptionChoice: (EditorViewModel.FeatureOptionKey, String) -> Void
    let onEditPatternCount: (Int) -> Void
    let onEditPatternSpacing: (Double) -> Void
    let onEditPatternAngle: (Double) -> Void
    /// M08 R2: the construction axes a pattern/revolve row may follow, and the
    /// callback that persists the choice (nil detaches at the current line).
    let axisChoices: [EditorViewModel.FeatureAxisChoice]
    let onEditAxis: (ConstructionAxisID?) -> Void

    @State private var draft = ""
    @State private var scalarTexts: [EditorViewModel.FeatureScalarKey: String] = [:]
    @State private var countText = ""
    @State private var spacingText = ""
    @State private var angleText = ""
    /// Which scalar's number pad is open, if any (the scalars are a ForEach,
    /// so a single flag would open every row's pad at once).
    @State private var padScalarKey: EditorViewModel.FeatureScalarKey?
    @State private var padCount = false
    @State private var padAngle = false
    @State private var padSpacing = false

    /// A row is visually de-emphasized when the node is suppressed OR sits at/
    /// after the rollback marker (its bodies are absent either way).
    private var dimmed: Bool { row.suppressed || row.isRolledBack }

    /// Drag-to-reorder handle: the one part of the row with no context
    /// menu, so a press here always lifts a drag. Same payload as the
    /// row-level draggable (the node's UUID); rows are the drop targets.
    private var reorderGrip: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.barLabelDim)
            .frame(width: 16, height: 30)
            .contentShape(Rectangle())
            .draggable(AppDragPayload(kind: "feature", id: row.id.raw.uuidString)) {
                Label(row.name, systemImage: "line.3.horizontal")
                    .font(.caption).padding(6)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
            }
            .accessibilityLabel(FloeCADStrings.label("cad.ui.history.reorder", "Reorder"))
            .accessibilityIdentifier("HistoryDragHandle-\(row.name)")
    }

    var body: some View {
        // The reorder grip sits OUTSIDE the content that carries the context
        // menu: on one view a long press opens the menu before a drag can
        // lift, which is what made press-and-drag reordering unreliable
        // (and left XCUITest facing a menu — "Not hittable", 2026-09-03).
        HStack(alignment: .center, spacing: 6) {
        reorderGrip
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button(action: onSelect) {
                    Image(systemName: icon)
                        .font(.system(size: 15))
                        .frame(width: 24)
                        .foregroundStyle(dimmed ? Color.barLabelDim : Color.barLabel)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(row.name)
                .accessibilityIdentifier("HistorySelect-\(row.id.raw.uuidString)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                VStack(alignment: .leading, spacing: 1) {
                    TextField(FloeCADStrings.text("cad.ui.common.name", "Name"), text: $draft)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled()
                        .onSubmit { onRename(draft) }
                        .foregroundStyle(dimmed ? Color.barLabel : Color.primary)
                        .accessibilityIdentifier("HistoryName-\(row.name)")
                    HStack(spacing: 4) {
                        Text(row.kindLabel)
                            .font(.caption2)
                            .foregroundStyle(.barLabelDim)
                        if row.isRolledBack {
                            Text(FloeCADStrings.label("cad.ui.history.rolledBackInline", "· rolled back"))
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tint)
                                .accessibilityIdentifier("HistoryRolledBack-\(row.name)")
                        }
                    }
                }
                Spacer(minLength: 4)
                if row.hasError {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 14))
                        .foregroundStyle(.orange)
                        .help(row.errorText ?? FloeCADStrings.text("cad.ui.common.error", "Error"))
                        .accessibilityIdentifier("HistoryError-\(row.name)")
                }
                Button(action: onToggleSuppressed) {
                    Image(systemName: row.suppressed ? "eye.slash" : "eye")
                        .font(.system(size: 14))
                        .foregroundStyle(dimmed ? Color.barLabel : Color.primary)
                }
                .buttonStyle(.plain)
                .disabled(row.isRolledBack)
                .accessibilityIdentifier("HistorySuppress-\(row.name)")
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundStyle(.barLabel)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("HistoryDelete-\(row.name)")
            }

            if let inputError {
                Text(inputError)
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("HistoryInputError")
            } else if wasRejected {
                Label(CAD2DDraftingText.text("上次重建失败，已保留原值。请检查参数或引用。",
                                             "The last rebuild failed. Previous values kept. Check parameters or references."),
                      systemImage: "arrow.uturn.backward.circle")
                    .font(.caption).foregroundStyle(.orange)
                    .accessibilityIdentifier("HistoryRejected")
            }
            if row.hasError, let text = row.errorText {
                Text(text)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                // The repair, right where the failure is reported (spec §18):
                // a stale reference is fixed by re-picking it, so the row's
                // reference edit doubles as the error's action.
                if let onEditReferences {
                    Button {
                        onEditReferences.action()
                    } label: {
                        Label(onEditReferences.label, systemImage: "wrench.and.screwdriver")
                            .font(.caption2.weight(.semibold))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .tint(.orange)
                    .padding(.leading, 32)
                    .accessibilityIdentifier("HistoryRepair-\(row.name)")
                }
            }

            if !row.scalars.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(row.scalars) { scalar in
                        // The primary field keeps the identifier the History
                        // UI tests address; secondary scalars are keyed.
                        let primary = scalar.key == .primary
                        HStack(spacing: 4) {
                            Text(scalar.label)
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            TextField("", text: scalarBinding(scalar.key))
                                .textFieldStyle(.plain)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .frame(width: 64)
                                .onSubmit { commitScalar(scalar.key) }
                                .accessibilityIdentifier(
                                    primary ? "HistoryDistanceField"
                                            : "HistoryScalarField-\(scalar.key.rawValue)-\(row.name)")
                                .allowsHitTesting(false)
                                .contentShape(Rectangle())
                                .onTapGesture { padScalarKey = scalar.key }
                                .numericKeypad(
                                    isPresented: Binding(
                                        get: { padScalarKey == scalar.key },
                                        set: { if !$0 { padScalarKey = nil } }),
                                    text: scalarBinding(scalar.key),
                                    onCommit: {
                                        padScalarKey = nil
                                        commitScalar(scalar.key)
                                    })
                            Text(scalar.unit)
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                                // The unit is part of the parameter's meaning
                                // (not decoration): expose it so the native UI
                                // can verify degrees survive save/reopen instead
                                // of inferring it from a merged row label.
                                .accessibilityIdentifier(
                                    primary ? "HistoryDistanceUnit-\(row.name)"
                                            : "HistoryScalarUnit-\(scalar.key.rawValue)-\(row.name)")
                            Button { commitScalar(scalar.key) } label: {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 14))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier(
                                primary ? "HistoryDistanceCommit-\(row.name)"
                                        : "HistoryScalarCommit-\(scalar.key.rawValue)-\(row.name)")
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, 32)
                // Editing a rolled-back node is a silent no-op; block the fields.
                .disabled(row.isRolledBack)
            }

            if !row.options.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(row.options) { option in
                        switch option.value {
                        case let .toggle(isOn):
                            // A Button-backed checkbox, not `.switch`: the
                            // row's whole-area tap gesture (select) beats a
                            // UISwitch, but Buttons win — as the eye/trash do.
                            Toggle(option.label, isOn: Binding(
                                get: { isOn },
                                set: { onSetOptionToggle(option.key, $0) }))
                            .toggleStyle(HistoryCheckboxToggleStyle())
                            .accessibilityIdentifier("HistoryOption-\(option.key.rawValue)-\(row.name)")
                            .accessibilityValue(isOn ? "on" : "off")
                        case let .choice(selected, choices):
                            HStack(spacing: 4) {
                                Text(option.label)
                                    .font(.caption2)
                                    .foregroundStyle(.barLabel)
                                Picker(option.label, selection: Binding(
                                    get: { selected },
                                    set: { onSetOptionChoice(option.key, $0) })) {
                                    ForEach(choices, id: \.self) { Text($0).tag($0) }
                                }
                                .pickerStyle(.menu)
                                .labelsHidden()
                                .fixedSize() // one line: "Subtract", never "Sub-/tract"
                                .accessibilityIdentifier("HistoryOption-\(option.key.rawValue)-\(row.name)")
                            }
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, 32)
                .disabled(row.isRolledBack)
            }

            if row.supportsAxisAssociation {
                HStack(spacing: 4) {
                    Text(FloeCADStrings.label("cad.ui.history.axis", "Axis"))
                        .font(.caption2)
                        .foregroundStyle(.barLabel)
                    Picker(FloeCADStrings.label("cad.ui.history.axis", "Axis"), selection: Binding(
                        get: { row.constructionAxisRef },
                        set: { onEditAxis($0) })) {
                        Text(row.axisSourceLabel
                             ?? FloeCADStrings.text("cad.feature.axisFixed", "Fixed axis"))
                            .tag(ConstructionAxisID?.none)
                        Divider()
                        ForEach(axisChoices) { choice in
                            Text(choice.label).tag(Optional(choice.id))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .fixedSize()
                    .help(FloeCADStrings.text("cad.feature.axisMenuHelp",
                        "Follow a construction axis, or detach at its current line."))
                    .accessibilityIdentifier("HistoryAxisMenu-\(row.name)")
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, 32)
                .disabled(row.isRolledBack)
            }

            if row.isPattern {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 4) {
                        Text(FloeCADStrings.label("cad.ui.common.count", "Count"))
                            .font(.caption2)
                            .foregroundStyle(.barLabel)
                        TextField("", text: $countText)
                            .textFieldStyle(.plain)
                            .keyboardType(.numberPad)
                            .autocorrectionDisabled()
                            .submitLabel(.done)
                            .frame(width: 44)
                            .onSubmit(commitCount)
                            .accessibilityIdentifier("PatternCountField-\(row.name)")
                            .allowsHitTesting(false)
                            .contentShape(Rectangle())
                            .onTapGesture { padCount = true }
                            .numericKeypad(
                                isPresented: $padCount,
                                text: $countText,
                                onCommit: {
                                    padCount = false
                                    commitCount()
                                })
                        Stepper(
                            "",
                            value: Binding(
                                get: { HistoryParameterInput.count(countText) ?? row.patternCount ?? 1 },
                                set: { countText = String($0); commitCount() }
                            ),
                            in: PatternSpec.allowedCounts
                        )
                        .labelsHidden()
                        .accessibilityIdentifier("PatternCountStepper-\(row.name)")
                        Button(action: commitCount) {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 14))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("PatternCountCommit-\(row.name)")
                    }

                    if row.patternIsCircular == true {
                        HStack(spacing: 4) {
                            Text(FloeCADStrings.label("cad.ui.common.angle", "Angle"))
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            TextField("", text: $angleText)
                                .textFieldStyle(.plain)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .frame(width: 60)
                                .onSubmit(commitAngle)
                                .accessibilityIdentifier("PatternAngleField-\(row.name)")
                                .allowsHitTesting(false)
                                .contentShape(Rectangle())
                                .onTapGesture { padAngle = true }
                                .numericKeypad(
                                    isPresented: $padAngle,
                                    text: $angleText,
                                    onCommit: {
                                        padAngle = false
                                        commitAngle()
                                    })
                            Text("°")
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            Button(action: commitAngle) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 14))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("PatternAngleCommit-\(row.name)")
                        }
                    } else {
                        HStack(spacing: 4) {
                            Text(FloeCADStrings.label("cad.ui.common.spacing", "Spacing"))
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            TextField("", text: $spacingText)
                                .textFieldStyle(.plain)
                                .keyboardType(.numbersAndPunctuation)
                                .autocorrectionDisabled()
                                .submitLabel(.done)
                                .frame(width: 60)
                                .onSubmit(commitSpacing)
                                .accessibilityIdentifier("PatternSpacingField-\(row.name)")
                                .allowsHitTesting(false)
                                .contentShape(Rectangle())
                                .onTapGesture { padSpacing = true }
                                .numericKeypad(
                                    isPresented: $padSpacing,
                                    text: $spacingText,
                                    onCommit: {
                                        padSpacing = false
                                        commitSpacing()
                                    })
                            Text("mm")
                                .font(.caption2)
                                .foregroundStyle(.barLabel)
                            Button(action: commitSpacing) {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 14))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("PatternSpacingCommit-\(row.name)")
                        }
                    }
                }
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(.leading, 32)
                // Editing a rolled-back node is a silent no-op; block the fields.
                .disabled(row.isRolledBack)
            }
        }
        .background(isSelected ? Color.accentColor.opacity(0.12) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 8))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contentShape(Rectangle())
        .onTapGesture(perform: onSelect)
        .contextMenu {
            Button {
                onZoom()
            } label: {
                Label(FloeCADStrings.label("cad.ui.items.zoomTo", "Zoom to"),
                      systemImage: "arrow.up.left.and.arrow.down.right")
            }
            Button {
                onRollbackHere()
            } label: {
                Label(FloeCADStrings.label("cad.ui.history.rollBackHere", "Roll Back to Here"),
                      systemImage: "arrow.uturn.backward")
            }
            .accessibilityIdentifier("RollbackHere-\(row.name)")
            if let onEditReferences {
                Button {
                    onEditReferences.action()
                } label: {
                    Label(onEditReferences.label, systemImage: "scribble")
                }
                // "EditEdges-…" / "EditFaces-…" — the blend UI tests address the first.
                .accessibilityIdentifier(
                    "\(onEditReferences.label.replacingOccurrences(of: " ", with: ""))-\(row.name)")
            }
            Button(role: .destructive) {
                onDelete()
            } label: {
                Label(FloeCADStrings.label("cad.ui.common.delete", "Delete"), systemImage: "trash")
            }
        }
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("HistoryRow-\(row.name)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onAppear {
            draft = row.name
            seedScalarText()
            seedPatternText()
        }
        .onChange(of: inputReset) { _, _ in
            seedScalarText()
            seedPatternText()
            inputError = nil
        }
        .onChange(of: row.name) { _, updated in draft = updated }
        .onChange(of: row.scalars) { _, _ in seedScalarText() }
        .onChange(of: row.patternCount) { _, updated in
            countText = updated.map { String($0) } ?? ""
        }
        .onChange(of: row.patternSpacing) { _, updated in
            spacingText = updated.map(Self.fmt) ?? ""
        }
        .onChange(of: row.patternAngleDegrees) { _, updated in
            angleText = updated.map(Self.fmt) ?? ""
        }
    }

    private func seedPatternText() {
        countText = row.patternCount.map { String($0) } ?? ""
        spacingText = row.patternSpacing.map(Self.fmt) ?? ""
        angleText = row.patternAngleDegrees.map(Self.fmt) ?? ""
    }

    private func seedScalarText() {
        var texts: [EditorViewModel.FeatureScalarKey: String] = [:]
        for scalar in row.scalars { texts[scalar.key] = Self.fmt(scalar.value) }
        scalarTexts = texts
    }

    private func scalarBinding(_ key: EditorViewModel.FeatureScalarKey) -> Binding<String> {
        Binding(
            get: { scalarTexts[key] ?? "" },
            set: { scalarTexts[key] = $0 }
        )
    }

    private func invalidInput(count: Bool = false) {
        inputError = count
            ? CAD2DDraftingText.text("数量须为 1 到 10000 的整数。", "Enter a whole number from 1 to 10,000.")
            : CAD2DDraftingText.text("请输入数值或算式，并检查单位。", "Enter a number or expression and check the unit.")
        seedScalarText()
        seedPatternText()
    }

    private func commitScalar(_ key: EditorViewModel.FeatureScalarKey) {
        guard let field = row.scalars.first(where: { $0.key == key }),
              let value = HistoryParameterInput.number(scalarTexts[key] ?? "", unit: field.unit)
        else { invalidInput(); return }
        inputError = nil
        onEditScalar(key, value)
    }

    private func commitCount() {
        guard let count = HistoryParameterInput.count(countText) else { invalidInput(count: true); return }
        inputError = nil
        onEditPatternCount(count)
    }

    private func commitSpacing() {
        guard let value = HistoryParameterInput.number(spacingText, unit: "mm") else { invalidInput(); return }
        inputError = nil
        onEditPatternSpacing(value)
    }

    private func commitAngle() {
        guard let value = HistoryParameterInput.number(angleText, unit: "°") else { invalidInput(); return }
        inputError = nil
        onEditPatternAngle(value)
    }

    private nonisolated static func fmt(_ v: Double) -> String {
        // Suppress roundoff from the radians-to-degrees conversion without
        // truncating a user's precise dimension to three decimal places.
        let rounded = v.rounded()
        let text = String(abs(rounded - v) <= 4 * v.ulp ? rounded : v)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }
}

/// A checkbox drawn as a plain Button: the History row selects on a
/// whole-area tap gesture, which swallows a `.switch` toggle's touch but not
/// a Button's.
private struct HistoryCheckboxToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 6) {
                configuration.label
                    .font(.caption2)
                    .foregroundStyle(.barLabel)
                Spacer(minLength: 4)
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square")
                    .font(.system(size: 15))
                    .foregroundStyle(configuration.isOn ? Color.accentColor : Color.barLabel)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
