// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import SwiftUI
import FloeCore
import FloeCanvasCore
import FloeCanvasIntegration
import FloeCanvasLayout
import FloeCanvasUI
import FloeDiagramCore

extension Notification.Name {
    /// Optional host bridge for the gesture board camera (`WorkspaceCanvasView`).
    /// userInfo: canvasID: UUID, pageID: UUID, nodeIDs: Set<UUID>.
    /// Posting this grants no edit authority; the board re-validates live nodes.
    static let floeCanvasFocusNodesRequested = Notification.Name("floe.canvas.focusNodes.requested")
}

/// Read-only resolution of a `StudioChangeFocus` against a live `CanvasSnapshot`.
enum StudioCanvasFocus: Equatable, Sendable {
    struct Plan: Equatable, Sendable {
        let pageID: UUID
        let nodeIDs: Set<UUID>
        let frame: CanvasGeometry.Frame?
        let fitPage: Bool
    }

    enum Resolution: Equatable, Sendable {
        case locate(Plan)
        case deleted
        case mismatch
        case summaryOnly
    }

    static func resolve(focus: StudioChangeFocus, projectID: UUID,
                        in snapshot: CanvasSnapshot) -> Resolution {
        guard focus.projectID == projectID, snapshot.id == projectID else { return .mismatch }
        guard !focus.targets.isEmpty else { return focus.deletedCount > 0 ? .deleted : .summaryOnly }
        for target in focus.targets {
            if let plan = plan(for: target, in: snapshot) { return .locate(plan) }
        }
        return .deleted
    }

    private static func plan(for target: StudioChangeFocus.Target,
                             in snapshot: CanvasSnapshot) -> Plan? {
        func unionFrame(_ nodes: [CanvasNodeSnapshot]) -> CanvasGeometry.Frame? {
            let boxes = nodes.map(\.frame.bounds)
            guard let first = boxes.first else { return nil }
            let merged = boxes.dropFirst().reduce(first) { $0.union($1) }
            return CanvasGeometry.Frame(
                center: .init(x: merged.center.x, y: merged.center.y),
                size: .init(width: max(1, merged.max.x - merged.min.x), height: max(1, merged.max.y - merged.min.y)))
        }
        let pages: [CanvasPageSnapshot]
        if let owner = target.containerID {
            pages = snapshot.pages.filter { $0.id == owner }
        } else {
            pages = snapshot.pages
        }
        switch target.role {
        case .canvasNode:
            for page in pages {
                if let node = page.nodes.first(where: { $0.id == target.id }) {
                    return Plan(pageID: page.id, nodeIDs: [node.id], frame: node.frame, fitPage: false)
                }
            }
            return nil
        case .canvasConnection:
            for page in pages {
                guard let edge = page.connections.first(where: { $0.id == target.id }) else { continue }
                let endpoints = page.nodes.filter { $0.id == edge.sourceNodeID || $0.id == edge.destinationNodeID }
                guard !endpoints.isEmpty else { continue }
                return Plan(pageID: page.id, nodeIDs: Set(endpoints.map(\.id)),
                            frame: unionFrame(endpoints), fitPage: false)
            }
            return nil
        case .canvasRegion:
            guard let location = CanvasObjectLocator.locate(regionID: target.id, in: snapshot) else { return nil }
            let nodes = snapshot.pages.first { $0.id == location.pageID }?.nodes.filter {
                location.nodeIDs.contains($0.id)
            } ?? []
            return Plan(pageID: location.pageID, nodeIDs: Set(location.nodeIDs),
                        frame: nodes.isEmpty ? location.region.frame : unionFrame(nodes), fitPage: false)
        case .canvasGroup:
            guard let location = CanvasObjectLocator.locate(groupID: target.id, in: snapshot) else { return nil }
            let nodes = snapshot.pages.first { $0.id == location.pageID }?.nodes.filter {
                location.group.memberNodeIDs.contains($0.id)
            } ?? []
            return Plan(pageID: location.pageID, nodeIDs: Set(location.group.memberNodeIDs),
                        frame: unionFrame(nodes), fitPage: false)
        case .canvasStroke:
            for page in pages {
                guard let stroke = page.strokes.first(where: { $0.id == target.id }),
                      let box = StudioChangeFocus.Bounds.around(
                        stroke.points.map { StudioChangeFocus.Point(x: $0.x, y: $0.y) },
                        minimumHalfExtent: 16) else { continue }
                let frame = CanvasGeometry.Frame(
                    center: .init(x: box.center.x, y: box.center.y),
                    size: .init(width: box.max.x - box.min.x, height: box.max.y - box.min.y))
                return Plan(pageID: page.id, nodeIDs: [], frame: frame, fitPage: false)
            }
            return nil
        case .canvasPage:
            if let page = snapshot.pages.first(where: { $0.id == target.id }) {
                return Plan(pageID: page.id, nodeIDs: [], frame: nil, fitPage: true)
            }
            return nil
        default:
            return nil
        }
    }
}

private extension CanvasGeometry.Frame {
    var bounds: StudioChangeFocus.Bounds {
        StudioChangeFocus.Bounds(
            min: .init(x: center.x - size.width * 0.5, y: center.y - size.height * 0.5),
            max: .init(x: center.x + size.width * 0.5, y: center.y + size.height * 0.5))
    }
}

private struct CanvasFocusNotice: Identifiable, Equatable {
    let id = UUID()
    var text: String
    var isDeletion: Bool
}

/// Hosts the original `CreativeCanvasSurface` without owning a second board.
/// It refreshes the shared `CanvasEditorStore`, verifies project + live node
/// existence, then selects/centres surviving targets or shows a refresh hint.
@MainActor struct CreativeCanvasFocusHost: View {
    let record: PersonalContentRecord
    @ObservedObject var store: CanvasEditorStore
    var focus: StudioChangeFocus? = nil
    var onClose: (() -> Void)? = nil

    @State private var notice: CanvasFocusNotice?
    @State private var appliedFocusID: String?

    var body: some View {
        CreativeCanvasSurface(record: record, store: store, onClose: onClose)
            .overlay(alignment: .topTrailing) {
                if let notice { banner(notice) }
            }
            .task(id: "\(record.id.uuidString):\(focus?.id ?? "")") {
                await applyFocus()
            }
            .onChange(of: store.revision) { _, _ in
                guard let focus, appliedFocusID == focus.id, notice?.isDeletion == false else { return }
                if case .deleted = StudioCanvasFocus.resolve(focus: focus, projectID: record.id, in: store.snapshot) {
                    notice = CanvasFocusNotice(
                        text: StudioChangeFocus.deletedRefreshText(chinese: IDELanguageRunText.isChinese),
                        isDeletion: true)
                }
            }
    }

    @ViewBuilder private func banner(_ value: CanvasFocusNotice) -> some View {
        HStack(spacing: 6) {
            Image(systemName: value.isDeletion ? "info.circle" : "scope")
                .foregroundStyle(value.isDeletion ? Color.secondary : Color.accentColor)
            Text(value.text).font(.caption).lineLimit(2)
            if value.isDeletion {
                Button(IDELanguageRunText.t("刷新", "Refresh")) {
                    Task { await refreshAndReapply() }
                }
                .font(.caption).buttonStyle(.borderless)
                .accessibilityIdentifier("canvas.changeFocus.refresh")
            } else if focus?.primaryTarget != nil {
                Button(IDELanguageRunText.t("居中", "Center")) {
                    Task { await applyFocus() }
                }
                .font(.caption).buttonStyle(.borderless)
                .accessibilityIdentifier("canvas.changeFocus.recenter")
            }
            Button { notice = nil } label: {
                Image(systemName: "xmark").frame(width: 26, height: 26)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(IDELanguageRunText.t("关闭提示", "Dismiss"))
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .padding(8)
        .accessibilityIdentifier("canvas.changeFocus.banner")
    }

    private func refreshAndReapply() async {
        await store.refreshFromHost()
        await applyFocus()
    }

    @MainActor private func applyFocus() async {
        appliedFocusID = focus?.id
        guard let focus, focus.matches(projectID: record.id), store.canvasID == record.id else {
            notice = nil
            return
        }
        if store.isLoaded { await store.refreshFromHost() }
        guard !Task.isCancelled, store.canvasID == record.id, store.isLoaded else { return }
        switch StudioCanvasFocus.resolve(focus: focus, projectID: record.id, in: store.snapshot) {
        case .locate(let plan):
            if store.selectedPageID != plan.pageID {
                await store.selectPage(plan.pageID)
            }
            guard !Task.isCancelled, store.selectedPageID == plan.pageID else { return }
            if plan.fitPage {
                store.fitToContent()
            } else if !plan.nodeIDs.isEmpty {
                store.select(plan.nodeIDs)
                centre(plan.frame)
                NotificationCenter.default.post(
                    name: .floeCanvasFocusNodesRequested, object: nil,
                    userInfo: ["canvasID": record.id, "pageID": plan.pageID, "nodeIDs": plan.nodeIDs])
            } else {
                centre(plan.frame)
            }
            notice = CanvasFocusNotice(text: focus.summaryText, isDeletion: false)
        case .deleted:
            store.clearSelection()
            notice = CanvasFocusNotice(
                text: StudioChangeFocus.deletedRefreshText(chinese: IDELanguageRunText.isChinese),
                isDeletion: true)
        case .summaryOnly:
            notice = CanvasFocusNotice(text: focus.summaryText, isDeletion: false)
        case .mismatch:
            notice = nil
        }
    }

    private func centre(_ frame: CanvasGeometry.Frame?) {
        guard let frame else { return }
        let rect = DiagramRect(x: frame.minX, y: frame.minY,
                               width: max(1, frame.size.width), height: max(1, frame.size.height))
        if let fitted = store.viewport.fitting(rect, padding: 56) {
            store.setViewport(fitted)
        }
    }
}

extension CreativeCanvasSurface {
    /// Existing callers without a focus keep the exact original surface.
    func withChangeFocus(_ focus: StudioChangeFocus?) -> CreativeCanvasFocusHost {
        CreativeCanvasFocusHost(record: record, store: store, focus: focus, onClose: onClose)
    }
}
#endif
