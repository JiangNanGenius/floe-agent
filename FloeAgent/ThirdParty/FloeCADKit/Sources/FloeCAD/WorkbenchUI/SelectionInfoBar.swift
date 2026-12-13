//
//  SelectionInfoBar.swift
//  openshape3d
//
//  Bottom selection info strip (spec §16.3): volume + bounds for a body,
//  area + perimeter for a face, length/radius for sketch entities. Body
//  actions reuse the editor's live selection and existing tools.
//

import SwiftUI

struct SelectionInfoBar: View {
    @Bindable var viewModel: EditorViewModel

    var body: some View {
        let rows = viewModel.selectionMeasurements
        if !rows.isEmpty {
            content(rows)
                .padding(.horizontal, 12)
                .padding(.vertical, showsBodyActions ? 4 : 8)
                .cadFloatingSurface(in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("SelectionInfoBar")
        }
    }

    private var showsBodyActions: Bool {
        guard case .selected = viewModel.mode, !viewModel.selection.isEmpty else { return false }
        return !viewModel.scaleEntryActive && viewModel.selectedPlane == nil
            && viewModel.selectedImage == nil
    }

    private var canModifyBodies: Bool {
        showsBodyActions && viewModel.session.writeBlock == nil
    }

    @ViewBuilder
    private func content(_ rows: [EditorViewModel.MeasurementRow]) -> some View {
        if showsBodyActions {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    measurements(rows)
                    Divider().frame(height: 24)
                    bodyActions
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                }
                .fixedSize(horizontal: true, vertical: false)
                HStack(spacing: 6) {
                    strip(rows)
                    Menu { bodyActions } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(FloeCADStrings.text("cad.ui.common.more", "More"))
                    .accessibilityIdentifier("CADSelectionMore")
                }
            }
        } else {
            strip(rows)
        }
    }

    @ViewBuilder
    private var bodyActions: some View {
        let zoom = FloeCADStrings.text("cad.cmd.view.zoomToSelection", "Zoom to Selection")
        let move = FloeCADStrings.text("cad.ui.tool.move", "Move")
        let material = FloeCADStrings.text("cad.ui.tool.material", "Material")
        Button {
            // Resolve again at tap time: the open menu may outlive a selection.
            guard showsBodyActions else { return }
            let bodies = viewModel.selection.compactMap { viewModel.session.document.body(with: $0) }
            guard let box = MeasureKit.boundingBox(bodies: bodies) else { return }
            viewModel.cameraControl?.fitTo(bounds: (SIMD3<Float>(box.min), SIMD3<Float>(box.max)))
        } label: {
            actionLabel(zoom, icon: "scope")
        }
        .help(zoom)
        .accessibilityIdentifier("CADSelectionZoom")
        if canModifyBodies {
            Button {
                guard canModifyBodies else { return }
                viewModel.runCommand("model.move", honoringSingleKeyAction: false)
            } label: {
                actionLabel(move, icon: "arrow.up.and.down.and.arrow.left.and.right")
            }
            .help(move)
            .accessibilityIdentifier("CADSelectionMove")
            Button {
                guard canModifyBodies else { return }
                viewModel.showMaterialSheet = true
            } label: {
                actionLabel(material, icon: "paintpalette")
            }
            .help(material)
            .accessibilityIdentifier("CADSelectionMaterial")
        }
    }

    private func actionLabel(_ title: String, icon: String) -> some View {
        Label(title, systemImage: icon)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func strip(_ rows: [EditorViewModel.MeasurementRow]) -> some View {
        ViewThatFits(in: .horizontal) {
            measurements(rows).fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading, spacing: 6) {
                ForEach(rows) { row in
                    ViewThatFits(in: .horizontal) {
                        measurement(row).fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 2) {
                            label(row)
                            value(row)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
            }
        }
    }

    private func measurements(_ rows: [EditorViewModel.MeasurementRow]) -> some View {
        HStack(spacing: 20) {
            ForEach(rows) { row in
                measurement(row)
            }
        }
    }

    private func measurement(_ row: EditorViewModel.MeasurementRow) -> some View {
        HStack(spacing: 6) { label(row); value(row) }.lineLimit(1)
    }

    private func label(_ row: EditorViewModel.MeasurementRow) -> some View {
        let title: String = switch row.label {
        case "Volume": FloeCADStrings.text("cad.ui.measure.volume", "Volume")
        case "Bounds": FloeCADStrings.text("cad.ui.measure.bounds", "Bounds")
        case "Area": FloeCADStrings.text("cad.ui.measure.area", "Area")
        case "Perimeter": FloeCADStrings.text("cad.ui.measure.perimeter", "Perimeter")
        case "Selected" where viewModel.selection.count > 1:
            FloeCADStrings.text("cad.ui.measure.selected", "Selected")
        default: row.label
        }
        return Text(title).font(.caption).foregroundStyle(.barLabel)
    }

    private func value(_ row: EditorViewModel.MeasurementRow) -> some View {
        let text = row.label == "Selected" && viewModel.selection.count > 1
            ? FloeCADStrings.format("cad.ui.measure.bodyCount", "%d bodies", viewModel.selection.count)
            : row.value
        return Text(text)
            .font(.callout.weight(.medium)).monospacedDigit()
            .accessibilityIdentifier("SelectionMeasurement-\(row.label)")
    }
}
