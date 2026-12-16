// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeCore

@MainActor struct CanvasTidyPanel: View {
    let selection: CanvasTidySelection
    let apply: @MainActor (CanvasTidyPlan) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options = CanvasTidyOptions()
    @State private var plan: CanvasTidyPlan?
    @State private var showBefore = false
    @State private var problem: String?
    @State private var stale = false

    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    preview
                    controls
                    if let problem {
                        Label(problem, systemImage: "exclamationmark.triangle")
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("canvas.tidy.issue")
                    }
                }
                .padding()
                .frame(maxWidth: 620)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(t("整理所选对象", "Tidy Selection"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(t("取消", "Cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("应用", "Apply")) {
                        guard let plan, plan.options == options, !stale else { return }
                        do {
                            try apply(plan)
                            dismiss()
                        } catch {
                            stale = true
                            problem = error is CanvasTidyIssue
                                ? t("画布或选区已变化，请重新打开预览。", "The canvas or selection changed. Reopen the preview.")
                                : error.localizedDescription
                        }
                    }
                    .disabled(stale || plan?.options != options || plan?.positions.isEmpty != false)
                    .accessibilityIdentifier("canvas.tidy.apply")
                }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
        .task(id: options) {
            guard !stale else { return }
            let request = options
            do {
                if plan != nil { try await Task.sleep(for: .milliseconds(70)) }
                let updated = try await Self.prepare(selection, request)
                try Task.checkCancellation()
                guard request == options else { return }
                problem = nil
                plan = updated
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled, request == options else { return }
                plan = nil
                problem = (error as? CanvasTidyIssue) == .insufficient
                    ? t("请选择至少两个可移动对象。锁定对象和未完整选中的组会留在原处。",
                        "Select at least two movable items. Locked items and partially selected groups stay in place.")
                    : t("无法预览这次整理。请检查选区和对象尺寸。", "Check the selection and object sizes to preview this layout.")
            }
        }
    }

    @concurrent private static func prepare(_ selection: CanvasTidySelection, _ options: CanvasTidyOptions) async throws -> CanvasTidyPlan {
        try CanvasTidyPlan(selection: selection, options: options)
    }

    @ViewBuilder private var preview: some View {
        if let plan {
            HStack {
                Text(t("\(plan.unitCount) 个对象或组", "\(plan.unitCount) items or groups"))
                    .font(.headline)
                Spacer()
                Button(showBefore ? t("查看效果", "Show result") : t("对比原图", "Show original")) {
                    showBefore.toggle()
                }
                .buttonStyle(.bordered)
                .accessibilityIdentifier("canvas.tidy.compare")
            }
            let title = showBefore ? t("原布局", "Original")
                : t("\(plan.rows) 行 × \(plan.columns) 列", "\(plan.rows) rows × \(plan.columns) columns")
            CanvasTidyDiagram(model: showBefore ? plan.before : plan.after)
                .frame(height: 204)
                .overlay(alignment: .topLeading) {
                    Text(title).font(.caption.bold()).monospacedDigit()
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.regularMaterial, in: Capsule()).padding(8)
                }
                .overlay { if plan.options != options { ProgressView() } }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(title)
                .accessibilityIdentifier("canvas.tidy.preview")
            if plan.skippedCount > 0 {
                Label(t("\(plan.skippedCount) 个锁定对象或组内对象保持原位。",
                        "\(plan.skippedCount) locked or grouped items stay in place."), systemImage: "lock")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            if plan.positions.isEmpty && plan.options == options {
                Text(t("所选对象已按此方式排列。", "The selection already matches this layout."))
                    .font(.footnote).foregroundStyle(.secondary)
            }
        } else if problem == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 184)
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(t("布局", "Layout"), selection: $options.layout) {
                Text(t("网格", "Grid")).tag(CanvasTidyOptions.Layout.grid)
                Text(t("横排", "Row")).tag(CanvasTidyOptions.Layout.row)
                Text(t("竖排", "Column")).tag(CanvasTidyOptions.Layout.column)
            }
            .pickerStyle(.segmented).accessibilityIdentifier("canvas.tidy.layout")
            if options.layout == .grid, let plan {
                HStack {
                    Stepper(value: Binding(get: { options.columns == 0 ? plan.columns : options.columns },
                                           set: { options.columns = $0 }), in: 1...plan.unitCount) {
                        Text(options.columns == 0
                             ? t("自动 · \(plan.columns) 列", "Auto · \(plan.columns) columns")
                             : t("\(options.columns) 列", "\(options.columns) columns"))
                            .monospacedDigit()
                    }
                    .accessibilityIdentifier("canvas.tidy.columns")
                    if options.columns != 0 {
                        Button(t("自动", "Auto")) { options.columns = 0 }.buttonStyle(.bordered)
                    }
                }
            }
            LabeledContent(t("间距", "Spacing"), value: "\(Int(options.spacing)) pt")
                .monospacedDigit()
            Slider(value: $options.spacing, in: 0...160, step: 4)
                .accessibilityLabel(t("间距", "Spacing"))
                .accessibilityValue("\(Int(options.spacing)) pt")
                .accessibilityIdentifier("canvas.tidy.spacing")
            Text(t("整组一起移动，保留连线。布局会避开其他对象，可一次撤销。",
                   "Groups move together and connections stay intact. The layout avoids other items. Undo in one step."))
                .font(.footnote).foregroundStyle(.secondary)
        }
        .disabled(stale)
        .onChange(of: options) { _, _ in showBefore = false }
    }
}

private struct CanvasTidyDiagram: View {
    let model: CanvasTidyPlan.Preview
    var body: some View {
        SwiftUI.Canvas(rendersAsynchronously: true) { context, size in
            let bounds = model.bounds
            let scale = min(size.width / bounds.width, (size.height - 32) / bounds.height)
            guard scale > 0, scale.isFinite else { return }
            func point(_ p: CGPoint) -> CGPoint {
                CGPoint(x: (p.x - bounds.midX) * scale + size.width / 2,
                        y: (p.y - bounds.midY) * scale + size.height / 2 + 16)
            }
            func blocks(_ frames: [CGRect]) -> Path {
                var path = Path()
                for frame in frames {
                    let origin = point(frame.origin)
                    let rect = CGRect(origin: origin, size: CGSize(width: max(1, frame.width * scale),
                                                                  height: max(1, frame.height * scale)))
                    path.addRoundedRect(in: rect, cornerSize: CGSize(width: 3, height: 3))
                }
                return path
            }
            context.fill(blocks(model.fixed), with: .color(.secondary.opacity(0.18)))
            var links = Path()
            for (a, b) in model.links { links.move(to: point(a)); links.addLine(to: point(b)) }
            context.stroke(links, with: .color(.secondary.opacity(0.55)), lineWidth: 1)
            let items = blocks(model.blocks)
            context.fill(items, with: .color(.accentColor.opacity(0.25)))
            context.stroke(items, with: .color(.accentColor), lineWidth: 1)
        }
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}
#endif
