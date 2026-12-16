// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import PencilKit
import FloeCore
import FloeCanvasCore
import FloeCanvasUI
import FloeCanvasIntegration

/// The host stores pan as a world-space origin. A scene, unlike pan, is
/// anchored at a world-space center so it also works on another screen.
struct BoardDestination: Equatable {
    let pageID: UUID
    let center: CGPoint
    let scale: Double
    var selection: Set<UUID> = []

    init(pageID: UUID, center: CGPoint, scale: Double, selection: Set<UUID> = []) {
        self.pageID = pageID
        self.center = center
        self.scale = scale
        self.selection = selection
    }

    init(pageID: UUID, size: CGSize, pan: CGSize, scale: Double, selection: Set<UUID>) {
        self.init(pageID: pageID, center: CGPoint(x: (size.width / 2 - pan.width) / scale,
                                                y: (size.height / 2 - pan.height) / scale),
                  scale: scale, selection: selection)
    }

    func transform(in size: CGSize) -> CanvasViewportTransform? {
        guard center.x.isFinite, center.y.isFinite, scale.isFinite, scale > 0,
              size.width > 0, size.height > 0 else { return nil }
        let zoom = min(3, max(0.3, scale))
        let pan = CGSize(width: size.width / 2 - center.x * zoom, height: size.height / 2 - center.y * zoom)
        guard pan.width.isFinite, pan.height.isFinite else { return nil }
        return .init(scale: zoom, pan: pan)
    }

    static func fit(_ page: FloeCore.CanvasDocument, ids: Set<UUID> = [], size: CGSize) -> Self? {
        var bounds = CGRect.null
        var visible = Set<UUID>()
        for node in page.nodes where ids.isEmpty || ids.contains(node.id) {
            let theta = node.rotation * .pi / 180
            let c = abs(cos(theta)), s = abs(sin(theta))
            let w = node.size.width * c + node.size.height * s
            let h = node.size.width * s + node.size.height * c
            guard w.isFinite, h.isFinite, w > 0, h > 0, node.position.x.isFinite, node.position.y.isFinite else { continue }
            bounds = bounds.union(CGRect(x: node.position.x - w / 2, y: node.position.y - h / 2, width: w, height: h))
            if !ids.isEmpty { visible.insert(node.id) }
        }
        if ids.isEmpty {
            for stroke in page.strokes where !stroke.isEraser {
                let radius = max(1, stroke.width / 2)
                for p in stroke.points where p.x.isFinite && p.y.isFinite {
                    bounds = bounds.union(CGRect(x: p.x - radius, y: p.y - radius, width: radius * 2, height: radius * 2))
                }
            }
            if let data = page.pencilDrawingData, let ink = try? PKDrawing(data: data), !ink.bounds.isEmpty {
                bounds = bounds.union(ink.bounds)
            }
        }
        guard !bounds.isNull, !bounds.isInfinite, size.width > 0, size.height > 0 else { return nil }
        let zoom = min(1.5, max(0.3, min(max(1, size.width - 64) / max(bounds.width, 1),
                                        max(1, size.height - 188) / max(bounds.height, 1))))
        return Self(pageID: page.id, center: CGPoint(x: bounds.midX, y: bounds.midY + min(36, size.height * 0.06) / zoom),
                    scale: zoom, selection: visible)
    }
}

struct BoardSceneStop: Identifiable {
    let name: String
    let id: UUID
    let destination: BoardDestination
    static func reordered(_ scenes: [CanvasSceneRecord], scene: CanvasSceneRecord, offset: Int) -> [CanvasSceneRecord]? {
        guard offset == -1 || offset == 1, let index = scenes.firstIndex(of: scene),
              scenes.indices.contains(index + offset) else { return nil }
        var result = scenes
        result.swapAt(index, index + offset)
        // Imported pages can have duplicate or sparse order values.
        for i in result.indices { result[i].order = i }
        return result
    }

    init(_ scene: CanvasSceneRecord, pageID: UUID) {
        name = scene.name
        id = scene.id
        destination = BoardDestination(pageID: pageID,
            center: CGPoint(x: scene.viewportCenter.x, y: scene.viewportCenter.y),
            scale: scene.viewportScale, selection: Set(scene.focusedNodeIDs))
    }
}

struct BoardNavigator: View {
    let project: FloeCore.CanvasProject
    let current: BoardDestination
    let size: CGSize
    let kitStore: CanvasEditorStore?
    let navigate: (BoardDestination) -> Void
    let present: ([BoardSceneStop]) -> Void
    let didChange: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var limit = 60
    @State private var name = ""
    @State private var naming = false
    @State private var renaming: CanvasSceneRecord?
    @State private var pendingDelete: CanvasSceneRecord?
    @State private var media: [BoardMedia] = []
    @State private var scenes: [CanvasSceneRecord] = []
    @State private var regions: [CanvasRegionRecord] = []
    @State private var namingRegion = false
    @State private var regionName = ""
    @State private var busy = false
    @State private var error: String?

    private var page: FloeCore.CanvasDocument? {
        project.documents.first { $0.id == current.pageID }
    }
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
    private func go(_ target: BoardDestination) { dismiss(); navigate(target) }

    var body: some View {
        NavigationStack {
            List {
                if let error { Text(error).foregroundStyle(.red) }
                if query.isEmpty {
                    if let page {
                        Section {
                            if !page.nodes.isEmpty || !page.strokes.isEmpty || page.pencilDrawingData != nil {
                                BoardOverview(page: page, camera: current, viewport: size, move: go)
                                    .frame(height: 160)
                                    .listRowInsets(EdgeInsets())
                            }
                            Button(t("查看整页", "Fit Page"), systemImage: "arrow.up.left.and.arrow.down.right") {
                                if let view = BoardDestination.fit(page, size: size) { go(view) }
                            }.disabled(page.nodes.isEmpty && page.strokes.isEmpty && page.pencilDrawingData == nil)
                            if !current.selection.isEmpty {
                                Button(t("聚焦所选对象", "Fit Selection"), systemImage: "scope") {
                                    if let view = BoardDestination.fit(page, ids: current.selection, size: size) { go(view) }
                                }
                            }
                        }
                    }
                    if kitStore != nil {
                        if !media.isEmpty {
                            Section {
                                NavigationLink {
                                    BoardMediaView(items: media, store: kitStore?.services.assetStore) { site in
                                        guard let doc = project.documents.first(where: { $0.id == site.page }) else { return }
                                        let ids: Set<UUID> = site.node.map { [$0] } ?? []
                                        if let place = BoardDestination.fit(doc, ids: ids, size: size) { go(place) }
                                        else if ids.isEmpty { go(.init(pageID: doc.id, center: .zero, scale: 1)) }
                                    }
                                } label: {
                                    Label(t("本画布素材", "Board Assets"), systemImage: "photo.stack")
                                    Spacer()
                                    Text(String(media.count)).foregroundStyle(.secondary)
                                }.accessibilityIdentifier("canvas.assets.navigator")
                            }
                        }
                        sceneSection
                        if !regions.isEmpty || !current.selection.isEmpty { regionSection }
                    }
                }
                searchSection
            }
            .navigationTitle(t("画布导航", "Canvas Navigator"))
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $query, prompt: t("查找页面、标题或文字", "Find a page, title or text"))
            .onChange(of: query) { _, _ in limit = 60 }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(t("完成", "Done")) { dismiss() }
                }
            }
            .disabled(busy)
            .interactiveDismissDisabled(busy)
            .task { await refresh() }
            .alert(renaming == nil ? t("保存当前视角", "Save Current View") : t("重命名场景", "Rename Scene"), isPresented: $naming) {
                TextField(t("场景名称", "Scene name"), text: $name)
                Button(t("取消", "Cancel"), role: .cancel) {}
                Button(t("保存", "Save")) { Task { await editScene(nil) } }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || name.utf8.count > 180)
            }
            .alert(t("将选区保存为分区", "Create Section from Selection"), isPresented: $namingRegion) {
                TextField(t("分区名称", "Section name"), text: $regionName)
                Button(t("取消", "Cancel"), role: .cancel) {}
                Button(t("保存", "Save")) { Task { await editRegion(nil) } }
                    .disabled(regionName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || regionName.utf8.count > 180)
            } message: {
                Text(t("分区按位置收录内容，可从导出菜单单独导出。", "A section includes content in its area. Export it separately from the Export menu."))
            }
            .confirmationDialog(t("移除这个场景？", "Remove this scene?"), isPresented: Binding(
                get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }
            ), presenting: pendingDelete) { item in
                Button(t("移除场景", "Remove Scene"), role: .destructive) { Task { await editScene(item) } }
            }
        }
    }

    private var sceneSection: some View {
        Section(t("本页场景", "Page Scenes")) {
            Button(t("保存当前视角", "Save Current View"), systemImage: "bookmark") {
                name = t("场景 ", "Scene ") + String(scenes.count + 1)
                renaming = nil
                naming = true
            }.accessibilityIdentifier("canvas.scene.capture")
            ForEach(Array(scenes.enumerated()), id: \.element.id) { index, scene in
                HStack {
                    Button {
                        go(BoardSceneStop(scene, pageID: current.pageID).destination)
                    } label: {
                        HStack {
                            Text(String(index + 1)).monospacedDigit().foregroundStyle(.secondary)
                            Text(scene.name).lineLimit(1)
                            Spacer()
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Menu {
                        Button(t("重命名", "Rename"), systemImage: "pencil") {
                            renaming = scene
                            name = scene.name
                            naming = true
                        }
                        Button(t("更新为当前视角", "Update to Current View"), systemImage: "scope") {
                            Task { await adjustScene(scene, action: .recapture) }
                        }
                        Button(t("上移", "Move Up"), systemImage: "arrow.up") {
                            Task { await adjustScene(scene, action: .shift(-1)) }
                        }.disabled(index == 0)
                        Button(t("下移", "Move Down"), systemImage: "arrow.down") {
                            Task { await adjustScene(scene, action: .shift(1)) }
                        }.disabled(index + 1 >= scenes.count)
                        Button(t("移除场景", "Remove Scene"), systemImage: "trash", role: .destructive) { pendingDelete = scene }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }.buttonStyle(.borderless)
                        .accessibilityLabel(t("编辑场景", "Edit Scene") + " " + scene.name)
                }
                .swipeActions(allowsFullSwipe: false) {
                    Button(t("移除", "Remove"), role: .destructive) { pendingDelete = scene }
                }
            }
            if !scenes.isEmpty {
                Button(t("按顺序演示", "Present Scenes"), systemImage: "play.rectangle") {
                    let stops = scenes.map { BoardSceneStop($0, pageID: current.pageID) }
                    dismiss()
                    present(stops)
                }.accessibilityIdentifier("canvas.scene.play")
            }
        }
    }

    private var regionSection: some View {
        Section(t("本页分区", "Page Sections")) {
            if !current.selection.isEmpty {
                Button(t("从选区创建分区", "Create Section from Selection"), systemImage: "rectangle.dashed") {
                    regionName = t("分区 ", "Section ") + String(regions.count + 1)
                    namingRegion = true
                }.accessibilityIdentifier("canvas.section.capture")
            }
            ForEach(regions) { region in
                Button {
                    let viewScale = min(1.5, max(0.3, min((size.width - 64) / max(1, region.frame.size.width),
                                                        (size.height - 188) / max(1, region.frame.size.height))))
                    go(BoardDestination(pageID: current.pageID, center: .init(x: region.frame.center.x, y: region.frame.center.y),
                                        scale: viewScale))
                } label: { Label(region.name, systemImage: "rectangle.inset.filled").lineLimit(1) }
                .contextMenu {
                    Button(t("移除分区，保留内容", "Remove Section and Keep Contents"), role: .destructive) {
                        Task { await editRegion(region) }
                    }
                }
            }
        }
    }

    private func editRegion(_ deleting: CanvasRegionRecord?) async {
        guard let kitStore, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let revision = kitStore.revision
            guard let page = kitStore.snapshot.pages.first(where: { $0.id == current.pageID }) else {
                throw PersonalContentError.changedDocument
            }
            let batch: CanvasDocumentBatch
            let id: UUID
            if let deleting {
                guard page.regions.contains(deleting) else { throw PersonalContentError.changedDocument }
                id = deleting.id
                batch = .init(scope: .wholeDocument, operations: [.removeRegion(regionID: id, deleteContents: false)])
            } else {
                let clean = regionName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !clean.isEmpty, clean.utf8.count <= 180,
                      !current.selection.isEmpty, current.selection.isSubset(of: Set(page.nodes.map(\.id))) else {
                    throw PersonalContentError.changedDocument
                }
                batch = try CanvasCommandBatchBuilder.makeBatch(.createRegionForSelection(name: clean),
                    in: kitStore.snapshot, pageID: current.pageID, selection: current.selection, configuration: kitStore.configuration)
                guard case .createRegion(_, let item)? = batch.operations.first else { throw PersonalContentError.changedDocument }
                id = item.id
            }
            await kitStore.commit(batch, undoLabel: t("编辑分区", "Edit Section"), expectedRevision: revision)
            await refresh()
            guard kitStore.revision > revision, regions.contains(where: { $0.id == id }) == (deleting == nil) else {
                throw PersonalContentError.changedDocument
            }
            error = nil
            didChange()
        } catch { self.error = error.localizedDescription }
    }

    @ViewBuilder private var searchSection: some View {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty {
            Section(t("全部页面", "All Pages")) {
                ForEach(project.documents) { doc in
                    Button {
                        go(BoardDestination.fit(doc, size: size) ?? .init(pageID: doc.id, center: .zero, scale: 1))
                    } label: {
                        HStack {
                            Label(doc.name, systemImage: doc.id == current.pageID ? "checkmark.circle.fill" : "rectangle")
                            Spacer()
                            Text(String(doc.nodes.count)).foregroundStyle(.secondary).monospacedDigit()
                        }
                    }
                }
            }
        } else {
            let results = BoardSearch.matches(project, term: term, limit: limit + 1)
            if results.isEmpty {
                ContentUnavailableView.search(text: term)
            }
            ForEach(results.prefix(limit)) { row in
                Button {
                    if let doc = project.documents.first(where: { $0.id == row.pageID }) {
                        if let target = BoardDestination.fit(doc, ids: row.nodes, size: size) { go(target) }
                        else if row.nodes.isEmpty { go(.init(pageID: doc.id, center: .zero, scale: 1)) }
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(row.title).lineLimit(2)
                        Text(row.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                .accessibilityIdentifier("canvas.navigator.result")
            }
            if results.count > limit { Button(t("显示更多", "Show More")) { limit += 60 } }
        }
    }

    private func refresh() async {
        guard let kitStore else { return }
        await kitStore.refreshFromHost()
        media = BoardMedia.index(project: project, usages: kitStore.assetUsages)
        regions = kitStore.snapshot.pages.first { $0.id == current.pageID }?.regions ?? []
        scenes = (kitStore.snapshot.pages.first { $0.id == current.pageID }?.scenes ?? []).sorted {
            if $0.order == $1.order { return $0.id.uuidString < $1.id.uuidString }
            return $0.order < $1.order
        }
    }

    private enum SceneChange { case rename(String), recapture, shift(Int) }

    private func adjustScene(_ scene: CanvasSceneRecord, action: SceneChange) async {
        guard let kitStore, !busy else { return }
        busy = true
        defer { busy = false }
        let revision = kitStore.revision
        guard let live = kitStore.snapshot.pages.first(where: { $0.id == current.pageID }),
              live.scenes.count == scenes.count, Set(live.scenes) == Set(scenes),
              let index = scenes.firstIndex(of: scene) else {
            error = t("场景已更改，请刷新后重试。", "Scene changed. Refresh and try again.")
            await refresh()
            return
        }
        var target = scenes
        switch action {
        case .rename(let value):
            let clean = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.utf8.count <= 180 else { return }
            target[index].name = clean
        case .recapture:
            target[index].viewportCenter = .init(x: current.center.x, y: current.center.y)
            target[index].viewportScale = current.scale
            target[index].focusedNodeIDs = live.nodes.filter { current.selection.contains($0.id) }.map(\.id)
            target[index].focusedRegionIDs = []
        case .shift(let delta):
            guard let moved = BoardSceneStop.reordered(scenes, scene: scene, offset: delta) else { return }
            target = moved
        }
        let edits = target.filter { !live.scenes.contains($0) }.map { CanvasDocumentOperation.updateScene($0) }
        guard !edits.isEmpty else { return }
        await kitStore.commit(.init(scope: .wholeDocument, operations: edits),
                              undoLabel: t("编辑场景", "Edit Scene"), expectedRevision: revision)
        await refresh()
        if kitStore.revision > revision && scenes == target {
            error = nil
            didChange()
        } else {
            error = t("未确认保存，请检查画布后重试。", "Save unconfirmed. Check the board and retry.")
        }
    }

    private func editScene(_ deleting: CanvasSceneRecord?) async {
        if deleting == nil, let renaming {
            await adjustScene(renaming, action: .rename(name))
            return
        }
        guard let kitStore, !busy else { return }
        busy = true
        defer { busy = false }
        let revision = kitStore.revision
        let batch: CanvasDocumentBatch
        let id: UUID
        if let deleting {
            id = deleting.id
            guard kitStore.snapshot.pages.first(where: { $0.id == current.pageID })?.scenes.contains(deleting) == true else {
                error = t("场景已更改，请刷新后重试。", "Scene changed. Refresh and try again.")
                await refresh()
                return
            }
            batch = .init(scope: .wholeDocument, operations: [.removeScene(sceneID: id)])
        } else {
            let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean.utf8.count <= 180, (scenes.last?.order ?? -1) < Int.max,
                  let livePage = kitStore.snapshot.pages.first(where: { $0.id == current.pageID }) else { return }
            let scene = CanvasSceneRecord(name: clean, viewportCenter: .init(x: current.center.x, y: current.center.y),
                viewportScale: current.scale, focusedNodeIDs: livePage.nodes.filter { current.selection.contains($0.id) }.map(\.id),
                order: (scenes.last?.order ?? -1) + 1)
            id = scene.id
            batch = .init(scope: .wholeDocument, operations: [.createScene(pageID: current.pageID, scene: scene)])
        }
        await kitStore.commit(batch, undoLabel: t("编辑场景", "Edit Scene"), expectedRevision: revision)
        await refresh()
        let exists = scenes.contains { $0.id == id }
        if kitStore.revision > revision && exists == (deleting == nil) {
            error = nil
            didChange()
        } else {
            error = t("未确认保存，请检查画布后重试。", "Save unconfirmed. Check the board and retry.")
        }
    }
}

/// A single vector surface keeps navigation usable with thousands of cards.
/// Tapping moves the camera without moving, selecting or rewriting objects.
private struct BoardOverview: View {
    let page: FloeCore.CanvasDocument
    let camera: BoardDestination
    let viewport: CGSize
    let move: (BoardDestination) -> Void
    @State private var inkOverview: (bounds: CGRect, image: UIImage)?

    private func overviewMap(center: FloeCore.CanvasPoint, extent: FloeCore.CanvasSize, size: CGSize) -> CanvasMiniMapGeometry {
        var bounds = CGRect(x: center.x - extent.width / 2, y: center.y - extent.height / 2,
                            width: extent.width, height: extent.height)
        if let inkOverview { bounds = bounds.union(inkOverview.bounds) }
        return CanvasMiniMapGeometry(document: page, viewportCenter: .init(x: bounds.midX, y: bounds.midY),
            viewportSize: .init(width: bounds.width, height: bounds.height),
            mapSize: .init(width: size.width, height: size.height))
    }

    var body: some View {
        GeometryReader { proxy in
            let extent = FloeCore.CanvasSize(width: viewport.width / camera.scale, height: viewport.height / camera.scale)
            let center = FloeCore.CanvasPoint(x: camera.center.x, y: camera.center.y)
            let map = overviewMap(center: center, extent: extent, size: proxy.size)
            SwiftUI.Canvas { context, _ in
                if let inkOverview {
                    let bounds = inkOverview.bounds
                    let origin = map.mapPoint(.init(x: bounds.minX, y: bounds.minY))
                    context.draw(Image(uiImage: inkOverview.image), in: CGRect(
                        x: origin.x, y: origin.y, width: bounds.width * map.scale, height: bounds.height * map.scale))
                }
                var objects = Path(), selected = Path(), lines = Path()
                for node in page.nodes {
                    let anchor = map.mapPoint(node.position)
                    let w = max(3, node.size.width * map.scale)
                    let h = max(3, node.size.height * map.scale)
                    let card = CGRect(x: anchor.x - w / 2, y: anchor.y - h / 2, width: w, height: h)
                    if camera.selection.contains(node.id) { selected.addRect(card) }
                    else { objects.addRect(card) }
                }
                for stroke in page.strokes where !stroke.isEraser {
                    for (index, point) in stroke.points.enumerated() {
                        let mapped = map.mapPoint(point)
                        let position = CGPoint(x: mapped.x, y: mapped.y)
                        if index == 0 { lines.move(to: position) } else { lines.addLine(to: position) }
                    }
                }
                context.fill(objects, with: .color(.secondary.opacity(0.42)))
                context.stroke(lines, with: .color(.secondary), lineWidth: 1)
                context.fill(selected, with: .color(.accentColor))
                let anchor = map.mapPoint(center), frame = map.mapSize(extent)
                let w = max(6, frame.width), h = max(6, frame.height)
                let live = Path(CGRect(x: anchor.x - w / 2, y: anchor.y - h / 2, width: w, height: h))
                context.fill(live, with: .color(.accentColor.opacity(0.08)))
                context.stroke(live, with: .color(.accentColor), lineWidth: 1.5)
            }
            .contentShape(Rectangle())
            .onTapGesture { location in
                let point = map.canvasPoint(.init(x: location.x, y: location.y))
                move(BoardDestination(pageID: camera.pageID, center: CGPoint(x: point.x, y: point.y),
                                      scale: camera.scale, selection: camera.selection))
            }
            .accessibilityLabel(IDELanguageRunText.t("画布概览，轻点跳转", "Board Overview, tap to navigate"))
            .accessibilityIdentifier("canvas.navigator.map")
            .task(id: page.id) {
                inkOverview = nil
                guard let data = page.pencilDrawingData, let drawing = try? PKDrawing(data: data) else { return }
                let bounds = drawing.bounds
                guard !bounds.isNull, !bounds.isInfinite, !bounds.isEmpty,
                      bounds.width.isFinite, bounds.height.isFinite else { return }
                // Bound the allocation even when marks are many screen widths apart.
                let scale = min(2, 768 / max(bounds.width, bounds.height))
                guard scale > 0, scale.isFinite, !Task.isCancelled else { return }
                inkOverview = (bounds, drawing.image(from: bounds, scale: scale))
            }
        }
    }
}

enum BoardSearch {
    struct Hit: Identifiable {
        let id: String
        let pageID: UUID
        let nodes: Set<UUID>
        let title: String
        let subtitle: String
    }
    static func matches(_ project: FloeCore.CanvasProject, term: String, limit: Int) -> [Hit] {
        var hits = [Hit]()
        guard limit > 0, !term.isEmpty else { return hits }
        for page in project.documents {
            if page.name.localizedStandardContains(term) {
                hits.append(.init(id: page.id.uuidString, pageID: page.id, nodes: [], title: page.name,
                                  subtitle: IDELanguageRunText.t("页面", "Page")))
                if hits.count == limit { break }
            }
            for node in page.nodes {
                let title = node.title ?? ""
                let text = node.text
                let matchTitle = title.localizedStandardContains(term)
                guard matchTitle || text.localizedStandardContains(term) else { continue }
                let label = matchTitle ? title : text
                hits.append(.init(id: page.id.uuidString + ":" + node.id.uuidString, pageID: page.id, nodes: [node.id],
                                  title: String(label.prefix(180)), subtitle: page.name))
                if hits.count == limit { return hits }
            }
        }
        return hits
    }
}

/// The native board and the template editor use different representations.
/// Keep projected cards as well as typed assets (PDFs, formulas and flows).
struct BoardMedia: Identifiable, Sendable {
    struct Site: Hashable, Sendable {
        let page: UUID
        let node: UUID?
        let name: String
    }
    let id: UUID
    var label: String
    var locator: CanvasAssetLocator
    var conflicting: Bool
    var sites: [Site]

    static func index(project: FloeCore.CanvasProject, usages: [CanvasAssetUsage]) -> [Self] {
        var rows = [UUID: Self]()
        var seen = [UUID: Set<Site>]()
        func add(_ site: Site, to id: UUID) {
            guard seen[id, default: []].insert(site).inserted else { return }
            rows[id]?.sites.append(site)
        }
        for item in usages {
            let locator = item.preferredLocator
            let name = locator.relativePath.map { ($0 as NSString).lastPathComponent } ?? ""
            rows[item.id] = Self(id: item.id, label: name, locator: locator, conflicting: item.hasConflictingLocators, sites: [])
            for ref in item.references {
                add(Site(page: ref.pageID, node: ref.nodeID, name: ref.pageName), to: item.id)
            }
        }
        for page in project.documents {
            for node in page.nodes {
                guard let ref = node.asset else { continue }
                let id = ref.id
                let label = (node.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let old = rows[id] {
                    if let hash = ref.contentHash, let known = old.locator.contentHash, hash != known {
                        rows[id]?.conflicting = true
                    }
                    if !label.isEmpty { rows[id]?.label = label }
                    if old.locator.contentHash == nil { rows[id]?.locator.contentHash = ref.contentHash }
                } else {
                    let locator = CanvasAssetLocator(id: id, contentHash: ref.contentHash, mimeType: ref.mimeType, byteCount: ref.byteCount)
                    rows[id] = Self(id: id, label: label, locator: locator, conflicting: false, sites: [])
                }
                add(Site(page: page.id, node: node.id, name: page.name), to: id)
            }
        }
        return rows.values.sorted { lhs, rhs in
            if lhs.conflicting != rhs.conflicting { return lhs.conflicting }
            if lhs.label == rhs.label { return lhs.id.uuidString < rhs.id.uuidString }
            return lhs.label.localizedStandardCompare(rhs.label) == .orderedAscending
        }
    }

    nonisolated static func check(_ row: Self, in store: any CanvasAssetStore) async throws -> Bool {
        try Task.checkCancellation()
        guard !row.conflicting else { return false }
        let data = try await store.bytes(for: row.locator)
        try Task.checkCancellation()
        if let count = row.locator.byteCount, count != Int64(data.count) { return false }
        if let hash = row.locator.contentHash, CanvasHostAssets.hash(data) != hash { return false }
        return true
    }
}

private struct BoardMediaView: View {
    let items: [BoardMedia]
    let store: (any CanvasAssetStore)?
    let jump: (BoardMedia.Site) -> Void
    @State private var checks = [UUID: Bool]()
    @State private var checking = false
    @State private var run = 0
    @State private var onlyIssues = false
    private func t(_ zh: String, _ en: String) -> String { IDELanguageRunText.t(zh, en) }
    private var issues: [BoardMedia] { items.filter { $0.conflicting || checks[$0.id] == false } }

    var body: some View {
        List {
            Section {
                if store != nil {
                    Button {
                        checking = true
                        run += 1
                    } label: {
                        if checking { ProgressView(value: Double(checks.count), total: Double(items.count)) }
                        else { Label(t("检查本地素材", "Check Local Assets"), systemImage: "checkmark.shield") }
                    }.disabled(checking)
                }
                Toggle(t("仅查看问题", "Show Issues Only") + " (\(issues.count))", isOn: $onlyIssues)
            }
            ForEach(onlyIssues ? issues : items) { item in
                Section {
                    ForEach(item.sites, id: \.self) { site in
                        Button { jump(site) } label: {
                            Label(site.name, systemImage: site.node == nil ? "doc" : "scope")
                        }
                    }
                } header: {
                    HStack {
                        Text(item.label.isEmpty ? t("素材", "Asset") + " " + item.id.uuidString.prefix(6) : item.label)
                            .lineLimit(1).truncationMode(.middle)
                        Spacer()
                        if item.conflicting {
                            Text(t("引用不一致", "Conflicting References")).foregroundStyle(.orange)
                        } else if let ok = checks[item.id] {
                            if ok { Label(t("可用", "Available"), systemImage: "checkmark.circle").foregroundStyle(.green) }
                            else { Text(t("缺失或已变更", "Missing or Changed")).foregroundStyle(.orange) }
                        }
                    }
                }
            }
        }
        .navigationTitle(t("本画布素材", "Board Assets"))
        .task(id: run) {
            guard run > 0, let store else { return }
            checks.removeAll()
            defer { checking = false }
            for item in items {
                let ok = (try? await BoardMedia.check(item, in: store)) ?? false
                if Task.isCancelled { return }
                checks[item.id] = ok
            }
        }
    }
}

#endif
