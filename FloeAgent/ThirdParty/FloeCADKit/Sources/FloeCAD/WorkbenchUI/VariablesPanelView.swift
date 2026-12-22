//
//  VariablesPanelView.swift
//  openshape3d
//
//  Variables panel (Phase D, Task B3): a floating sidebar listing the
//  document's parametric variables in creation order, each with an editable
//  name and expression, its resolved value, a delete button, and an error
//  badge when the expression can't resolve. A footer button appends a new
//  variable. Mirrors the structure and style of HistoryPanelView; consumes
//  the B2 VM panel API (variableRows / addVariable / setVariable /
//  deleteVariable).
//
//  Parameter-management round (2026-12-22): a search field filters rows by
//  name/expression/value/error; each row shows how many items reference the
//  variable and a popover lists them with one-tap navigation to the feature,
//  sketch, plane or variable; and while an expression draft differs from the
//  committed value the row previews the edit's effect (new value plus every
//  dependent variable's before → after) before anything is committed.
//

import SwiftUI

struct VariablesPanelView: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                sectionHeader(FloeCADStrings.text("cad.toolbar.variables", "Variables"))
                searchField
                let allRows = viewModel.variableRows
                let dependencies = viewModel.variablePanelDependencies
                let rows = allRows.filter { $0.matches(query: viewModel.variablePanelSearchText) }
                if rows.isEmpty {
                    emptyRow(allRows.isEmpty
                             ? FloeCADStrings.text("cad.ui.variables.noVariables", "No variables yet")
                             : FloeCADStrings.text("cad.ui.variables.noSearchResults", "No variables match this search"))
                }
                ForEach(rows) { row in
                    VariableRowView(
                        row: row,
                        onCommit: { name, expression in
                            viewModel.setVariable(row.id, name: name, expression: expression)
                        },
                        onDelete: { viewModel.deleteVariable(row.id) },
                        dependents: dependencies[row.name.trimmingCharacters(in: .whitespaces)] ?? [],
                        previewProvider: { id, draft in
                            viewModel.variableImpactPreview(of: id, expression: draft)
                        },
                        revealHandler: { dependent in
                            viewModel.revealVariableDependent(dependent)
                        }
                    )
                }
                Button(action: viewModel.addVariable) {
                    Label(FloeCADStrings.label("cad.ui.variables.addVariable", "Add Variable"),
                          systemImage: "plus")
                        .font(.caption.weight(.semibold))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.tint)
                .padding(.top, 8)
                .padding(.horizontal, 8)
                .accessibilityIdentifier("AddVariableButton")
            }
            .padding(12)
        }
        .frame(width: 290)
        .frame(maxHeight: 520)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18))
        .shadow(color: .black.opacity(0.15), radius: 10, y: 3)
        .accessibilityIdentifier("VariablesPanel")
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12))
                .foregroundStyle(.barLabelDim)
            TextField(FloeCADStrings.text("cad.ui.variables.searchPlaceholder", "Search variables"),
                      text: $viewModel.variablePanelSearchText)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .font(.caption)
                .accessibilityIdentifier("VariableSearchField")
            if !viewModel.variablePanelSearchText.isEmpty {
                Button {
                    viewModel.variablePanelSearchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.barLabelDim)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("VariableSearchClear")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(uiColor: .tertiarySystemFill), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 8)
        .padding(.bottom, 4)
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.barLabel)
            .padding(.top, 10)
            .padding(.bottom, 2)
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(.barLabelDim)
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
    }
}

/// One variable row: an editable name field + "=" + an editable expression
/// field, the evaluated value ("= 40"), an error badge (with the resolver
/// message) when the expression can't resolve, a reference badge that opens
/// the dependents list, and a delete button. Editing either field commits
/// both current drafts through `onCommit`.
private struct VariableRowView: View {
    let row: EditorViewModel.VariableRow
    let onCommit: (_ name: String, _ expression: String) -> Void
    let onDelete: () -> Void

    @State private var nameDraft = ""
    @State private var exprDraft = ""
    @State private var showDependents = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                TextField(FloeCADStrings.text("cad.ui.variables.namePlaceholder", "name"), text: $nameDraft)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .frame(width: 72, alignment: .leading)
                    .onSubmit(commit)
                    .accessibilityIdentifier("VariableNameField-\(row.name)")
                Text("=")
                    .font(.caption)
                    .foregroundStyle(.barLabel)
                TextField(FloeCADStrings.text("cad.ui.variables.expressionPlaceholder", "expression"), text: $exprDraft)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .keyboardType(.numbersAndPunctuation)
                    .submitLabel(.done)
                    .onSubmit(commit)
                    .accessibilityIdentifier("VariableExprField-\(row.name)")
                Spacer(minLength: 4)
                if row.hasError {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 14))
                        .foregroundStyle(.orange)
                        .help(row.errorText ?? FloeCADStrings.text("cad.ui.common.error", "Error"))
                        .accessibilityIdentifier("VariableError-\(row.name)")
                }
                dependentsBadge
                Button(action: onDelete) {
                    Image(systemName: "trash")
                        .font(.system(size: 13))
                        .foregroundStyle(.barLabel)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("VariableDelete-\(row.name)")
            }

            HStack(spacing: 6) {
                Text("= \(Self.fmt(row.value))")
                    .font(.caption.weight(.semibold))
                    .monospacedDigit()
                    .foregroundStyle(row.hasError ? Color.orange : Color.barLabel)
                    .accessibilityIdentifier("VariableValue-\(row.name)")
                if row.hasError, let text = row.errorText {
                    Text(text)
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            impactPreview
        }
        .padding(.vertical, 7)
        .padding(.horizontal, 8)
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("VariableRow-\(row.name)")
        .onAppear {
            nameDraft = row.name
            exprDraft = row.expression
        }
        .onChange(of: row.name) { _, updated in nameDraft = updated }
        .onChange(of: row.expression) { _, updated in exprDraft = updated }
    }

    /// How many items reference this variable; tapping lists them with
    /// navigation to each source. Recomputed from the shared dependency list
    /// on every render — variables and formulas are small, and the panel is
    /// transient chrome.
    @ViewBuilder
    private var dependentsBadge: some View {
        let count = dependents.count
        if count > 0 {
            Button {
                showDependents = true
            } label: {
                HStack(spacing: 2) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11))
                    Text("\(count)")
                        .font(.caption2.weight(.semibold))
                        .monospacedDigit()
                }
                .foregroundStyle(.tint)
            }
            .buttonStyle(.plain)
            .help(FloeCADStrings.text("cad.ui.variables.referencedBy",
                                      "Show what references this variable"))
            .accessibilityIdentifier("VariableDependents-\(row.name)")
            .popover(isPresented: $showDependents, arrowEdge: .trailing) {
                VariableDependentsPopover(
                    title: row.name,
                    rows: dependents,
                    onSelect: { selected in
                        showDependents = false
                        revealHandler?(selected)
                    }
                )
            }
        }
    }

    /// Preview of the expression draft BEFORE it is committed: the edited
    /// value and every dependent variable's before → after. Shown only while
    /// the name draft is unchanged — a rename also rewrites tokens elsewhere,
    /// which the shared service owns.
    @ViewBuilder
    private var impactPreview: some View {
        let expressionChanged = exprDraft != row.expression
        let nameUnchanged = nameDraft == row.name
        if expressionChanged, nameUnchanged, let preview = preview {
            VStack(alignment: .leading, spacing: 2) {
                if let error = preview.editedError {
                    Text(FloeCADStrings.text("cad.ui.variables.previewError", error))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else if let value = preview.editedValue {
                    HStack(spacing: 4) {
                        Text(FloeCADStrings.text("cad.ui.variables.preview", "Preview"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.barLabelDim)
                        Text("→ \(Self.fmt(value))")
                            .font(.caption2.weight(.semibold))
                            .monospacedDigit()
                            // Color.accentColor, not .tint: bare Color.tint
                            // falls back to ShapeStyle.tint (TintShapeStyle)
                            // and breaks the ternary's type unification.
                            .foregroundStyle(value == row.value ? Color.barLabelDim : Color.accentColor)
                    }
                }
                ForEach(preview.dependentChanges) { change in
                    HStack(spacing: 4) {
                        Text(change.name)
                            .font(.caption2)
                            .foregroundStyle(.barLabel)
                        Text("\(Self.fmt(change.oldValue)) → \(Self.fmt(change.newValue))")
                            .font(.caption2)
                            .monospacedDigit()
                            .foregroundStyle(.tint)
                    }
                    .accessibilityIdentifier("VariablePreviewChange-\(row.name)-\(change.name)")
                }
            }
            .padding(.top, 2)
            .accessibilityIdentifier("VariablePreview-\(row.name)")
        }
    }

    /// The would-be resolution for the current expression draft; nil while
    /// the draft matches the committed expression.
    private var preview: VariableTable.ImpactPreview? {
        guard exprDraft != row.expression else { return nil }
        return previewProvider?(row.id, exprDraft)
    }

    // MARK: Wiring provided by the owning panel

    /// Resolved dependents of this row (set by the panel from the VM).
    var dependents: [EditorViewModel.VariableDependentRow] = []
    /// Computes the commit-free impact preview (set by the panel).
    var previewProvider: ((VariableID, String) -> VariableTable.ImpactPreview)?
    /// Reveals a dependent's source (set by the panel).
    var revealHandler: ((EditorViewModel.VariableDependentRow) -> Void)?

    private func commit() {
        onCommit(nameDraft, exprDraft)
    }

    private static func fmt(_ v: Double) -> String {
        String(format: "%g", (v * 1000).rounded() / 1000)
    }
}

/// The dependents list for one variable: grouped by kind with a one-tap
/// navigation row each. Native structured list (iPad-first), never raw JSON.
private struct VariableDependentsPopover: View {
    let title: String
    let rows: [EditorViewModel.VariableDependentRow]
    let onSelect: (EditorViewModel.VariableDependentRow) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                Text(FloeCADStrings.format("cad.ui.variables.referencedByTitle",
                                           "%@ is referenced by", title))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.barLabel)
                    .padding(.bottom, 2)
                if rows.isEmpty {
                    Text(FloeCADStrings.text("cad.ui.variables.noDependents", "Nothing references this variable"))
                        .font(.footnote)
                        .foregroundStyle(.barLabelDim)
                }
                section(.variable, header: FloeCADStrings.text("cad.ui.variables.dependentKind.variables", "Variables"))
                section(.feature, header: FloeCADStrings.text("cad.ui.variables.dependentKind.features", "Features"))
                section(.sketchDimension, header: FloeCADStrings.text("cad.ui.variables.dependentKind.sketchDimensions", "Sketch Dimensions"))
                section(.plane, header: FloeCADStrings.text("cad.ui.variables.dependentKind.planes", "Planes"))
            }
            .padding(12)
        }
        .frame(width: 280)
        .frame(maxHeight: 380)
        .accessibilityIdentifier("VariableDependentsPopover-\(title)")
    }

    @ViewBuilder
    private func section(_ kind: EditorViewModel.VariableDependentRow.Kind,
                         header: String) -> some View {
        let group = rows.filter { $0.kind == kind }
        if !group.isEmpty {
            Text(header)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.barLabelDim)
                .padding(.top, 4)
            ForEach(group) { row in
                Button {
                    onSelect(row)
                } label: {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.label)
                                .font(.caption)
                                .foregroundStyle(.barLabel)
                                .lineLimit(1)
                            Text(row.detail)
                                .font(.caption2)
                                .foregroundStyle(.barLabelDim)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.barLabelDim)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("VariableDependentRow-\(row.id)")
            }
        }
    }
}
