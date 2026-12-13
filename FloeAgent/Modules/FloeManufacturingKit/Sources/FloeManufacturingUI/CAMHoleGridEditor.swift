// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeManufacturingCore

/// Keep the tentative pattern local until the user explicitly replaces the list.
struct CAMHoleGridEditor: View {
    @Binding private var positions: [[Double]]
    @Environment(\.dismiss) private var dismiss
    @State private var firstU: String
    @State private var firstV: String
    @State private var columns = 1
    @State private var rows = 1
    @State private var pitchU = ""
    @State private var pitchV = ""
    @State private var confirming = false

    init(positions: Binding<[[Double]]>) {
        _positions = positions
        let first = positions.wrappedValue.first ?? []
        _firstU = State(initialValue: String(first.first ?? 0))
        _firstV = State(initialValue: String(first.dropFirst().first ?? 0))
    }

    private func number(_ text: String) -> Double? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let separator = Locale.current.decimalSeparator ?? "."
        return Double(value.replacingOccurrences(of: separator, with: "."))
    }

    private var points: [[Double]]? {
        guard let u = number(firstU), let v = number(firstV),
              let du = columns == 1 ? 0 : number(pitchU),
              let dv = rows == 1 ? 0 : number(pitchV) else { return nil }
        return try? ManufacturingCAM.holeGrid(firstU: u, firstV: v, columns: columns, rows: rows,
                                               pitchU: du, pitchV: dv)
    }

    var body: some View {
        Form {
            Section(L("首孔位置 · mm", "First hole · mm")) {
                field("U", value: $firstU, id: "firstU")
                field("V", value: $firstV, id: "firstV")
            }
            Section {
                Stepper(L("列数", "Columns") + " · \(columns)", value: $columns, in: 1...256)
                    .accessibilityIdentifier("cam.grid.columns")
                if columns > 1 { field(L("列距 U · mm", "Pitch U · mm"), value: $pitchU, id: "pitchU") }
                Stepper(L("行数", "Rows") + " · \(rows)", value: $rows, in: 1...256)
                    .accessibilityIdentifier("cam.grid.rows")
                if rows > 1 { field(L("行距 V · mm", "Pitch V · mm"), value: $pitchV, id: "pitchV") }
            } footer: {
                Text(L("负间距沿反方向排列。每行按列顺序加工，最多 256 个孔。", "Use negative pitch to reverse direction. Holes run across each row, up to 256 in total."))
            }
            Section(L("孔位预览", "Hole preview")) {
                if let points, let first = points.first, let last = points.last {
                    preview(points, first: first, last: last)
                    LabeledContent(L("孔数", "Holes"), value: points.count.formatted())
                    LabeledContent(L("末孔 U, V · mm", "Last U, V · mm"),
                                   value: last.map { $0.formatted(.number.precision(.fractionLength(0...6))) }.joined(separator: " / "))
                    Button(L("应用孔位", "Apply positions")) {
                        if positions.isEmpty { replace(with: points) }
                        else { confirming = true }
                    }
                    .disabled(points == positions)
                    .accessibilityIdentifier("cam.grid.apply")
                    .confirmationDialog(
                        L("替换现有孔位？", "Replace existing hole positions?"),
                        isPresented: $confirming, titleVisibility: .visible
                    ) {
                        Button(L("替换", "Replace"), role: .destructive) { replace(with: points) }
                    } message: { Text("\(positions.count) → \(points.count)") }
                } else {
                    Label(columns * rows > 256
                          ? L("行数与列数的乘积不能超过 256。", "Rows × columns must be at most 256.")
                          : L("检查首孔位置和间距。多行或多列的间距不能为零。", "Check the first hole and pitches. Multiple rows or columns need nonzero pitch."),
                          systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(L("规则孔阵列", "Hole grid"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func field(_ label: String, value: Binding<String>, id: String) -> some View {
        LabeledContent(label) {
            TextField(label, text: value).keyboardType(.numbersAndPunctuation)
                .multilineTextAlignment(.trailing).monospacedDigit()
                .accessibilityIdentifier("cam.grid." + id)
        }
    }

    private func replace(with points: [[Double]]) {
        positions = points
        dismiss()
    }

    private func preview(_ points: [[Double]], first: [Double], last: [Double]) -> some View {
        Canvas { context, size in
            let width = abs(last[0] - first[0]), height = abs(last[1] - first[1])
            let scaleX = width > 0 ? max(0, size.width - 16) / width : .infinity
            let scaleY = height > 0 ? max(0, size.height - 16) / height : .infinity
            let scale = min(scaleX, scaleY)
            let factor = scale.isFinite ? scale : 1
            for (index, point) in points.enumerated() {
                let x = size.width / 2 + (point[0] - (first[0] + last[0]) / 2) * factor
                let y = size.height / 2 - (point[1] - (first[1] + last[1]) / 2) * factor
                let radius: CGFloat = index == 0 ? 5 : 3
                let circle = CGRect(x: x - radius, y: y - radius, width: 2 * radius, height: 2 * radius)
                context.fill(Path(ellipseIn: circle), with: .color(index == 0 ? .accentColor : .secondary))
            }
        }
        .frame(height: 132)
        .accessibilityHidden(true)
    }
}
#endif
