// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import SwiftUI
import QuickLook
import PencilKit
import FloeCanvasCore
import FloeCanvasExchange
import FloeCanvasUI

/// Capture a revision and exact IDs before rendering. A deleted selection must
/// never broaden to a whole page or to a different page in another window.
struct CanvasSectionExport: Sendable, Equatable {
    enum Format: String, Sendable { case pdf = "PDF", png = "PNG" }
    enum Scope: Sendable, Equatable {
        case pages(Set<UUID>)
        case selection(page: UUID, nodes: Set<UUID>)
        case region(page: UUID, id: UUID)
    }
    enum Failure: LocalizedError, Equatable {
        case changed, empty, singlePage, unreadable

        var errorDescription: String? {
            switch self {
            case .changed: IDELanguageRunText.t("画布或选区已更改。请关闭导出窗口，重新选择范围。",
                                                  "The canvas or selection changed. Close export and select the range again.")
            case .empty: IDELanguageRunText.t("所选范围包含空白页或没有可导出的内容，请调整范围。",
                                                "The range includes a blank page or has no visible content. Adjust the range.")
            case .singlePage: IDELanguageRunText.t("PNG 只能导出一页。多页请选择 PDF。",
                                                     "Choose one page for PNG or use PDF for multiple pages.")
            case .unreadable: IDELanguageRunText.t("无法验证导出文件。请检查剩余空间后重试。",
                                                     "Couldn’t verify the exported file. Check available storage and try again.")
            }
        }
    }
    struct Receipt: Sendable {
        let file: URL
        let bytes: Int
        let pageCount: Int
        let issues: [CanvasExchangeIssue]
        let hasFlows: Bool
    }

    let id: UUID
    let revision: Int64
    let format: Format
    let scope: Scope

    @MainActor func projection(_ source: CanvasSnapshot) throws -> CanvasSnapshot {
        guard source.id == id, source.revision == revision else { throw Failure.changed }
        var result = source
        switch scope {
        case .pages(let ids):
            guard !ids.isEmpty else { throw Failure.empty }
            result.pages = source.pages.filter { ids.contains($0.id) }
            guard result.pages.count == ids.count, Set(result.pages.map(\.id)) == ids else { throw Failure.changed }
        case .selection(let pageID, let ids):
            guard !ids.isEmpty else { throw Failure.empty }
            guard var page = source.pages.first(where: { $0.id == pageID }) else { throw Failure.changed }
            page.nodes.removeAll { !ids.contains($0.id) }
            guard page.nodes.count == ids.count, Set(page.nodes.map(\.id)) == ids else { throw Failure.changed }
            // The renderer draws all page ink even for .selection. Exclude
            // unrelated strokes, region names and crossing links beforehand.
            page.regions = []
            page.strokes = []
            page.pencilDrawingData = nil
            result.pages = [focused(page)]
        case .region(let pageID, let regionID):
            guard var page = source.pages.first(where: { $0.id == pageID }),
                  let region = page.regions.first(where: { $0.id == regionID }) else { throw Failure.changed }
            page.regions = [region]
            page.nodes.removeAll { !CanvasPageRenderer.nodeContainsInRegion($0, region: region) }
            let rect = CGRect(x: region.frame.minX, y: region.frame.minY,
                              width: region.frame.size.width, height: region.frame.size.height)
            page.strokes.removeAll { stroke in
                let inset = rect.insetBy(dx: stroke.width / 2, dy: stroke.width / 2)
                return stroke.points.isEmpty || !stroke.points.allSatisfy { inset.contains(CGPoint(x: $0.x, y: $0.y)) }
            }
            if let ink = page.pencilDrawingData {
                let strokes = try PKDrawing(data: ink).strokes.filter { rect.contains($0.renderBounds) }
                page.pencilDrawingData = strokes.isEmpty ? nil : PKDrawing(strokes: strokes).dataRepresentation()
            }
            result.pages = [focused(page)]
        }
        guard let first = result.pages.first else { throw Failure.empty }
        guard result.pages.count == 1 || format == .pdf else { throw Failure.singlePage }
        result.selectedPageID = first.id
        for page in result.pages {
            guard !page.nodes.isEmpty || page.strokes.contains(where: { !$0.isEraser && $0.points.count > 1 })
                    || page.pencilDrawingData?.isEmpty == false || !page.regions.isEmpty else { throw Failure.empty }
        }
        return result
    }

    private func focused(_ original: CanvasPageSnapshot) -> CanvasPageSnapshot {
        var page = original
        let ids = Set(page.nodes.map(\.id))
        page.connections.removeAll { !ids.contains($0.sourceNodeID) || !ids.contains($0.destinationNodeID) }
        page.groups = []
        page.scenes = []
        page.flowGraphs = []
        return page
    }

    @MainActor func deliver(_ source: CanvasSnapshot, resolver: (any CanvasAssetResolver)? = nil,
                            root: URL, check: @MainActor () async throws -> Void) async throws -> Receipt {
        try Task.checkCancellation()
        try await check()
        let projected = try projection(source)
        let output = try await CanvasExchange.export(projected, format: format == .pdf ? .pdf : .png,
            options: .init(pageID: format == .png ? projected.selectedPageID : nil,
                           assetResolver: resolver, scope: .wholePage, regionPresentation: .expandedContents))
        try Task.checkCancellation()
        guard output.files.count == 1, let single = output.files.first, !single.data.isEmpty else { throw Failure.unreadable }
        let exports = root.appendingPathComponent("Exports", isDirectory: true)
        let directory = exports.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let files = FileManager.default
        guard root.isFileURL, try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
            throw Failure.changed
        }
        if !files.fileExists(atPath: exports.path) {
            try files.createDirectory(at: exports, withIntermediateDirectories: false)
        }
        let info = try exports.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink != true else { throw Failure.unreadable }
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        do {
            let count = projected.pages.count
            let file = try await personalPreviewOffMain {
                try CanvasExchange.save(output, to: directory)
                let url = directory.appendingPathComponent(single.name)
                let bytes = try Data(contentsOf: url, options: .mappedIfSafe)
                guard bytes == single.data else { throw Failure.unreadable }
                try Self.verify(bytes, format: format, count: count)
                return url
            }
            try await check()
            try Task.checkCancellation()
            return Receipt(file: file, bytes: single.data.count, pageCount: count, issues: output.issues,
                           hasFlows: projected.pages.contains { !$0.flowGraphs.isEmpty })
        } catch {
            try? files.removeItem(at: directory)
            throw error
        }
    }

    /// Only verify the bytes generated here, after comparing the disk copy.
    nonisolated static func verify(_ bytes: Data, format: Format, count: Int) throws {
        switch format {
        case .pdf:
            guard let provider = CGDataProvider(data: bytes as CFData),
                  let document = CGPDFDocument(provider), count > 0, document.numberOfPages == count else {
                throw Failure.unreadable
            }
            for index in 1...count {
                guard let page = document.page(at: index), !page.getBoxRect(.mediaBox).isEmpty else {
                    throw Failure.unreadable
                }
            }
        case .png:
            guard count == 1, let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  CGImageSourceGetType(source) as String? == UTType.png.identifier,
                  CGImageSourceGetStatus(source) == .statusComplete,
                  CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 256
                  ] as CFDictionary) != nil else { throw Failure.unreadable }
        }
    }
}

@MainActor struct CanvasSectionExportRequest: Identifiable {
    let id = UUID()
    let snapshot: CanvasSnapshot
    let page: UUID
    let selection: Set<UUID>
    let format: CanvasSectionExport.Format
    let session: CanvasHostSession
}

@MainActor struct CanvasSectionExportSheet: View {
    private enum Mode: Hashable { case pages, selection, region }
    let request: CanvasSectionExportRequest
    @ObservedObject var store: CanvasEditorStore
    @Environment(\.dismiss) private var dismiss
    @State private var pages: Set<UUID>
    @State private var region: CanvasSectionExport.Scope?
    @State private var mode: Mode
    @State private var receipt: CanvasSectionExport.Receipt?
    @State private var preview: URL?
    @State private var problem: String?
    @State private var job: Task<Void, Never>?

    init(request: CanvasSectionExportRequest, store: CanvasEditorStore) {
        self.request = request
        self.store = store
        _pages = State(initialValue: [request.page])
        _mode = State(initialValue: request.selection.isEmpty ? .pages : .selection)
    }

    private var plan: CanvasSectionExport? {
        let scope: CanvasSectionExport.Scope
        switch mode {
        case .pages:
            guard !pages.isEmpty else { return nil }
            scope = .pages(pages)
        case .selection:
            guard !request.selection.isEmpty else { return nil }
            scope = .selection(page: request.page, nodes: request.selection)
        case .region:
            guard let region else { return nil }
            scope = region
        }
        return .init(id: request.snapshot.id, revision: request.snapshot.revision, format: request.format, scope: scope)
    }

    var body: some View {
        NavigationStack {
            Form {
                Group {
                    let hasRegions = request.snapshot.pages.contains { !$0.regions.isEmpty }
                    if hasRegions || !request.selection.isEmpty {
                        Picker(IDELanguageRunText.t("范围", "Range"), selection: $mode) {
                            Text(IDELanguageRunText.t("页面", "Pages")).tag(Mode.pages)
                            if !request.selection.isEmpty {
                                Text(IDELanguageRunText.t("选区", "Selection")).tag(Mode.selection)
                            }
                            if hasRegions {
                                Text(IDELanguageRunText.t("分区", "Region")).tag(Mode.region)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("canvas.export.scope")
                    }
                    scopeControls
                }
                .disabled(job != nil)
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.secondary)
                }
                if job != nil {
                    ProgressView(IDELanguageRunText.t("正在生成并验证文件…", "Creating and checking file…"))
                } else if let receipt {
                    resultSection(receipt)
                } else {
                    Button(IDELanguageRunText.t("生成", "Create") + " " + request.format.rawValue, systemImage: "doc.badge.plus") {
                        if let plan { run(plan) }
                    }
                    .disabled(plan == nil)
                    .accessibilityIdentifier("canvas.export.create")
                }
            }
            .navigationTitle(IDELanguageRunText.t("导出", "Export") + " " + request.format.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(receipt == nil ? IDELanguageRunText.t("取消", "Cancel") : IDELanguageRunText.t("完成", "Done")) {
                        job?.cancel()
                        dismiss()
                    }
                }
            }
            .onChange(of: plan) { _, _ in receipt = nil; problem = nil }
            .onDisappear { job?.cancel() }
            .quickLookPreview($preview)
        }
    }

    @ViewBuilder private var scopeControls: some View {
        switch mode {
        case .pages:
            Section {
                if request.format == .pdf && request.snapshot.pages.count > 1 {
                    Button(pages.count == request.snapshot.pages.count
                        ? IDELanguageRunText.t("取消全选", "Deselect all") : IDELanguageRunText.t("全选", "Select all")) {
                        pages = pages.count == request.snapshot.pages.count ? [] : Set(request.snapshot.pages.map(\.id))
                    }
                    .accessibilityIdentifier("canvas.export.pages.all")
                }
                ForEach(request.snapshot.pages) { page in
                    choice(page.name, selected: pages.contains(page.id)) {
                        if request.format == .png { pages = [page.id] }
                        else if pages.contains(page.id) { pages.remove(page.id) }
                        else { pages.insert(page.id) }
                    }
                }
            } header: {
                Text(IDELanguageRunText.t("已选 \(pages.count) 页", pages.count == 1 ? "1 page selected" : "\(pages.count) pages selected"))
            } footer: {
                Text(request.format == .pdf
                    ? IDELanguageRunText.t("按画布页序合并为一个 PDF，展开折叠分区。", "Combines pages in canvas order and expands collapsed regions.")
                    : IDELanguageRunText.t("每次导出一页，展开折叠分区。", "Exports one page with collapsed regions expanded."))
            }
        case .selection:
            if let page = request.snapshot.pages.first(where: { $0.id == request.page }) {
                Section {
                    LabeledContent(page.name, value: IDELanguageRunText.t("\(request.selection.count) 个对象",
                        request.selection.count == 1 ? "1 object" : "\(request.selection.count) objects"))
                } footer: {
                    Text(IDELanguageRunText.t("仅包含所选对象和它们之间的连线，排除页面笔迹。",
                                              "Includes only selected objects and links between them. Page ink is excluded."))
                }
            }
        case .region:
            ForEach(request.snapshot.pages) { page in
                if !page.regions.isEmpty {
                    Section(page.name) {
                        ForEach(page.regions) { item in
                            let candidate = CanvasSectionExport.Scope.region(page: page.id, id: item.id)
                            choice(item.name.isEmpty ? IDELanguageRunText.t("未命名分区", "Untitled region") : item.name,
                                   selected: region == candidate) { region = candidate }
                        }
                    }
                }
            }
            Text(IDELanguageRunText.t("包含中心在分区内的对象、它们之间的连线和完全位于分区内的笔迹。",
                                      "Includes objects centered in the region, links between them and strokes fully inside."))
                .font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func choice(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title).foregroundStyle(.primary)
                Spacer()
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
            }
            .contentShape(Rectangle())
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func resultSection(_ result: CanvasSectionExport.Receipt) -> some View {
        Section(IDELanguageRunText.t("文件已验证", "File verified")) {
            LabeledContent(result.file.lastPathComponent, value: ByteCountFormatter.string(fromByteCount: Int64(result.bytes), countStyle: .file))
            if result.hasFlows || !result.issues.isEmpty {
                let incomplete = result.hasFlows || result.issues.contains { $0.severity != .preserved }
                Label(incomplete
                      ? IDELanguageRunText.t("部分素材或流程未完整呈现，请预览后再分享。", "Some assets or workflows may be incomplete. Preview before sharing.")
                      : IDELanguageRunText.t("部分内容已转换，请预览效果。", "Some content was converted. Check the preview."),
                      systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
            }
            Button(IDELanguageRunText.t("预览文件", "Preview file"), systemImage: "eye") { preview = result.file }
                .accessibilityIdentifier("canvas.export.preview")
            ShareLink(item: result.file) {
                Label(IDELanguageRunText.t("分享或存储到文件", "Share or save to Files"), systemImage: "square.and.arrow.up")
            }
            .accessibilityIdentifier("canvas.export.share")
        }
    }

    private func run(_ plan: CanvasSectionExport) {
        guard job == nil else { return }
        problem = nil
        job = Task { @MainActor in
            defer { job = nil }
            do {
                let session = request.session
                receipt = try await plan.deliver(request.snapshot, resolver: CanvasHostExchangeAssets(assets: session.assets),
                                                 root: session.root) {
                    let current = try await session.repository.load(canvasID: plan.id)
                    guard current.id == plan.id, current.revision == plan.revision,
                          store.canvasID == plan.id, store.revision == plan.revision, !store.isMutating,
                          store.selectedPageID == request.page, store.selection == request.selection else {
                        throw CanvasSectionExport.Failure.changed
                    }
                }
            } catch is CancellationError {
                return
            } catch let failure as CanvasSectionExport.Failure {
                problem = failure.localizedDescription
            } catch {
                problem = IDELanguageRunText.t("导出失败。请检查画布素材和可用空间后重试。",
                                                "Couldn’t export. Check canvas assets and available storage, then retry.")
            }
        }
    }
}
#endif
