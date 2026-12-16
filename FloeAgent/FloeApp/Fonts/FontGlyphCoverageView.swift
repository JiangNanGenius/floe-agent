// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeHeavyEditorSupport

/// Bulk glyph coverage panel for the font designer: checks the live design
/// across all masters, optionally compares every installed Floe font, renders
/// real missing-glyph preview pages, exports a verified report bundle, and can
/// add the missing characters straight into the font's character set.
struct FontGlyphCoverageView: View {
    @Bindable var session: FontDesignSession
    @EnvironmentObject private var environment: AppEnvironment
    @Environment(\.dismiss) private var dismiss

    @State private var preset: FontGlyphCoverage.Preset = .bilingual
    @State private var customText = ""
    @State private var compareInstalled = true
    @State private var report: FontGlyphCoverage.Report?
    @State private var bulk: FontGlyphCoverage.BulkSummary?
    @State private var previewPages: [UIImage] = []
    @State private var exported: FontGlyphCoverage.ExportedReport?
    @State private var shareItems: [ShareEntry] = []
    @State private var isChecking = false
    @State private var isExporting = false
    @State private var confirmingAdd = false
    @State private var failure: String?

    private struct ShareEntry: Identifiable {
        let id = UUID()
        let url: URL
        let title: String
    }

    private func t(_ zh: String, _ en: String) -> String { FontDesignText.t(zh, en) }

    private var sampleText: String {
        preset == .custom ? customText : FontGlyphCoverage.commonChineseSample + customText
    }

    var body: some View {
        NavigationStack {
            List {
                Section(t("检查范围", "Scope")) {
                    Picker(t("字符集", "Character set"), selection: $preset) {
                        ForEach(FontGlyphCoverage.Preset.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .accessibilityIdentifier("font.glyphCoverage.preset")
                    if preset == .custom {
                        TextEditor(text: $customText)
                            .frame(minHeight: 100)
                            .accessibilityIdentifier("font.glyphCoverage.customText")
                    } else {
                        TextField(t("附加打样文本（可选）", "Additional proof text (optional)"), text: $customText, axis: .vertical)
                            .lineLimit(2...5)
                    }
                    Toggle(t("同时批量检查本机已装字体", "Also bulk-check installed Floe fonts"), isOn: $compareInstalled)
                    Button {
                        runCheck()
                    } label: {
                        HStack {
                            if isChecking { ProgressView().controlSize(.small) }
                            Label(t("开始检查", "Run check"), systemImage: "text.magnifyingglass")
                        }
                        .frame(minHeight: 44)
                    }
                    .disabled(isChecking || session.controller.isWorking)
                    .accessibilityIdentifier("font.glyphCoverage.run")
                }

                if let report {
                    Section(t("当前字体结果", "Current font result")) {
                        Text(report.summary)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("font.glyphCoverage.summary")
                        HStack(spacing: 12) {
                            metric(t("已覆盖", "Covered"), "\(report.coveredCount)/\(report.requestedCount)", .green)
                            metric(t("缺字", "Missing"), "\(report.missing.count)", report.missing.isEmpty ? .green : .red)
                            metric(t("空字形", "Empty"), "\(report.emptyOutlines.count)", report.emptyOutlines.isEmpty ? .green : .orange)
                            metric(t("母版缺失", "Master gaps"), "\(report.masterGaps.count)", report.masterGaps.isEmpty ? .green : .purple)
                        }
                    }

                    if !report.missing.isEmpty || !report.emptyOutlines.isEmpty || !report.masterGaps.isEmpty {
                        Section(t("缺字与异常字形", "Missing & flagged glyphs")) {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 76, maximum: 96), spacing: 8)], spacing: 8) {
                                ForEach(Array((report.missing + report.emptyOutlines + report.masterGaps).prefix(240).enumerated()), id: \.element.id) { _, issue in
                                    glyphCell(issue)
                                }
                            }
                            .padding(.vertical, 4)
                            if report.missing.count + report.emptyOutlines.count + report.masterGaps.count > 240 {
                                Text(t("仅显示前 240 项；完整清单请导出报告。", "Showing the first 240 items; export the report for the full list."))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }

                    if !report.otherIssues.isEmpty {
                        Section(t("映射与参数问题", "Mapping & metric issues")) {
                            ForEach(report.otherIssues) { issue in
                                Button {
                                    if let name = issue.glyphName {
                                        session.controller.runCommand("font.ui.glyph", arguments: .object(["glyph": .string(name)]))
                                        dismiss()
                                    }
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("\(issue.kind.title) · \(issue.hex) \(issue.glyphName ?? "")")
                                            .font(.subheadline).foregroundStyle(.primary)
                                        Text(issue.message).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                    }

                    Section(t("缺字预览与导出", "Missing-glyph preview & export")) {
                        HStack(spacing: 12) {
                            Button {
                                renderPreview(report)
                            } label: {
                                Label(t("预览缺字", "Preview missing"), systemImage: "eye")
                                    .frame(minHeight: 44)
                            }
                            .accessibilityIdentifier("font.glyphCoverage.preview")

                            Button {
                                exportReport(report)
                            } label: {
                                HStack(spacing: 6) {
                                    if isExporting { ProgressView().controlSize(.small) }
                                    Label(t("导出报告与预览", "Export report & previews"), systemImage: "square.and.arrow.up")
                                }
                                .frame(minHeight: 44)
                            }
                            .disabled(isExporting)
                            .accessibilityIdentifier("font.glyphCoverage.export")
                        }
                        if !previewPages.isEmpty {
                            TabView {
                                ForEach(Array(previewPages.enumerated()), id: \.offset) { _, image in
                                    Image(uiImage: image)
                                        .resizable().scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 8))
                                        .padding(4)
                                }
                            }
                            .tabViewStyle(.page)
                            .frame(height: 360)
                            .accessibilityIdentifier("font.glyphCoverage.previewPages")
                        }
                        if !shareItems.isEmpty {
                            ForEach(shareItems) { entry in
                                ShareLink(item: entry.url) {
                                    Label(entry.title, systemImage: "doc")
                                        .frame(minHeight: 44)
                                }
                            }
                        }
                        if !report.missing.isEmpty {
                            Button(role: .none) {
                                confirmingAdd = true
                            } label: {
                                Label(t("将 \(report.missing.count) 个缺字补入字符集", "Add \(report.missing.count) missing glyphs to character set"),
                                      systemImage: "character.badge.plus")
                                    .frame(minHeight: 44)
                            }
                            .accessibilityIdentifier("font.glyphCoverage.addMissing")
                        }
                    }
                }

                if let bulk {
                    Section(t("本机已装字体批量对比", "Installed fonts bulk comparison")) {
                        Text(t("\(bulk.completeFonts)/\(bulk.totalFonts) 款字体完整覆盖；\(bulk.uncoveredEverywhere.count) 个字符在所有已装字体中都缺字。",
                               "\(bulk.completeFonts)/\(bulk.totalFonts) fonts fully cover the set; \(bulk.uncoveredEverywhere.count) characters are missing in every installed font."))
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                        ForEach(bulk.reports) { item in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(item.fontName).font(.subheadline).lineLimit(1)
                                    Spacer()
                                    Text("\(item.coveredCount)/\(item.requestedCount)")
                                        .font(.caption.monospacedDigit()).foregroundStyle(item.isComplete ? Color.green : Color.orange)
                                }
                                ProgressView(value: Double(item.coveredCount), total: Double(max(1, item.requestedCount)))
                                    .tint(item.isComplete ? .green : .orange)
                            }
                        }
                    }
                }

                if let failure {
                    Section { Text(failure).font(.callout).foregroundStyle(.red) }
                }
            }
            .navigationTitle(t("字形批量检查", "Bulk glyph check"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button(t("完成", "Done")) { dismiss() } } }
            .confirmationDialog(
                t("把缺字添加为空白字形？", "Add missing characters as empty glyphs?"),
                isPresented: $confirmingAdd, titleVisibility: .visible
            ) {
                Button(t("添加空白字形", "Add empty glyphs")) { addMissingGlyphs() }
                Button(t("取消", "Cancel"), role: .cancel) {}
            } message: {
                Text(t("会在所有母版中创建对应的空字形，方便随后逐个绘制轮廓；可随时撤销。",
                       "Creates matching empty glyphs in every master so you can draw outlines next. Undo is supported."))
            }
            .onDisappear {
                exported?.lease?.release()
                exported = nil
            }
        }
        .presentationDetents([.large])
        .accessibilityIdentifier("font.glyphCoverage.sheet")
    }

    private func metric(_ title: String, _ value: String, _ tint: Color) -> some View {
        VStack(spacing: 4) {
            Text(value).font(.headline.monospacedDigit()).foregroundStyle(tint)
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
        .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func tint(for kind: FontGlyphCoverage.IssueKind) -> Color {
        switch kind {
        case .missing: .red
        case .emptyOutline: .orange
        case .masterGap: .purple
        default: .secondary
        }
    }

    private func glyphCell(_ issue: FontGlyphCoverage.Issue) -> some View {
        let tint = tint(for: issue.kind)
        return Button {
            if let name = issue.glyphName {
                session.controller.runCommand("font.ui.glyph", arguments: .object(["glyph": .string(name)]))
                dismiss()
            }
        } label: {
            VStack(spacing: 4) {
                Text(issue.character).font(.system(size: 34)).foregroundStyle(tint)
                Text(issue.hex).font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                Text("×\(issue.frequency) · \(issue.kind.title)").font(.system(size: 9)).foregroundStyle(tint).lineLimit(1)
            }
            .frame(maxWidth: .infinity, minHeight: 84)
            .background(tint.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(tint.opacity(0.35), style: StrokeStyle(lineWidth: 1, dash: issue.kind == .missing ? [] : [4, 3]))
            }
        }
        .buttonStyle(.plain)
        .disabled(issue.glyphName == nil)
        .accessibilityLabel("\(issue.kind.title) \(issue.character) \(issue.hex)")
    }

    private func runCheck() {
        isChecking = true; failure = nil; exported?.lease?.release(); exported = nil; shareItems = []
        let required = FontGlyphCoverage.scalars(for: preset, customText: customText)
        let family = session.controller.presentation["info"]["familyName"].string ?? session.installFamily
        let content = session.controller.document.content
        let designID = session.id
        let shouldCompare = compareInstalled
        let fontStore = environment.fontStore
        Task {
            defer { isChecking = false }
            do {
                let designReport = await Task.detached(priority: .userInitiated) {
                    FontGlyphCoverage.checkDesign(content: content, fontID: designID.uuidString,
                                                  fontName: family, required: required.ordered, frequencies: required.frequencies)
                }.value
                var bulkSummary: FontGlyphCoverage.BulkSummary?
                if shouldCompare {
                    let records = await fontStore.list()
                    var fonts: [(id: String, name: String, data: Data)] = []
                    for record in records {
                        try Task.checkCancellation()
                        if let loaded = try? await fontStore.fontData(id: record.id) {
                            fonts.append((id: loaded.record.id, name: loaded.record.displayName, data: loaded.data))
                        }
                    }
                    bulkSummary = try await FontGlyphCoverage.checkBulk(fonts: fonts, required: required.ordered, frequencies: required.frequencies)
                }
                try Task.checkCancellation()
                report = designReport
                bulk = bulkSummary
                previewPages = []
            } catch is CancellationError {}
            catch { failure = error.localizedDescription }
        }
    }

    private func renderPreview(_ report: FontGlyphCoverage.Report) {
        previewPages = FontGlyphCoverage.renderPreviewPages(report: report, sampleText: sampleText).compactMap(UIImage.init(data:))
        if previewPages.isEmpty { failure = t("无法生成预览图。", "Could not render the preview images.") }
    }

    private func exportReport(_ report: FontGlyphCoverage.Report) {
        isExporting = true; failure = nil
        exported?.lease?.release(); exported = nil; shareItems = []
        Task {
            defer { isExporting = false }
            do {
                let artifact = try await FontGlyphCoverage.export(report: report, sampleText: sampleText)
                exported = artifact
                previewPages = artifact.previewURLs.compactMap { try? Data(contentsOf: $0) }.compactMap(UIImage.init(data:))
                var items = [
                    ShareEntry(url: artifact.markdownURL, title: t("检查报告（Markdown）", "Report (Markdown)")),
                    ShareEntry(url: artifact.jsonURL, title: t("检查数据（JSON）", "Report data (JSON)"))
                ]
                if !report.missing.isEmpty {
                    items.append(ShareEntry(url: artifact.missingCharactersURL, title: t("缺字字符列表（TXT）", "Missing characters (TXT)")))
                }
                for (index, url) in artifact.previewURLs.enumerated() {
                    items.append(ShareEntry(url: url, title: t("缺字预览图 \(index + 1)", "Missing preview \(index + 1)")))
                }
                shareItems = items
            } catch { failure = error.localizedDescription }
        }
    }

    private func addMissingGlyphs() {
        guard let report, !report.missing.isEmpty else { return }
        let characters = report.missingCharacters
        let advance = session.controller.presentation["glyph"]["advance"].number ?? 600
        Task {
            do {
                _ = try await session.controller.execute("glyph.charset", arguments: .object([
                    "characters": .string(characters), "advance": .number(advance)
                ]))
                runCheck()
            } catch { failure = error.localizedDescription }
        }
    }
}
#endif
