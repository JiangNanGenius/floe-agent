// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Combine
import SwiftUI
import FloeCore
import FloeTools
import FloeCanvasCore
import FloeCanvasIntegration

/// Post-commit UI hint only. No saved content, assistant messages or authorization.
/// Both sources can have the same UUID (e.g. during migration).
struct CanvasAssistantChange: Equatable, Sendable {
    struct Key: Hashable, Sendable {
        let canvasID: UUID
        let personal: Bool
    }

    let key: Key
    let pageID: UUID
    let previousRevision: Int64
    let revision: Int64
    let nodeIDs: Set<UUID>
    let removedNodeIDs: Set<UUID>
    let origin: ToolProgressOrigin?

    init(receipt: CanvasCommitReceipt, batch: CanvasEditBatch, before: CanvasSnapshot,
         origin: ToolProgressOrigin?) {
        key = Key(canvasID: receipt.canvasID, personal: true)
        pageID = batch.pageID
        previousRevision = receipt.previousRevision
        revision = receipt.revision
        self.origin = origin
        var changed = Set<UUID>(), deleted = Set<UUID>(), disconnected = Set<UUID>()
        for operation in batch.operations {
            switch operation {
            case .insertNode(let node):
                deleted.remove(node.id)
                changed.insert(node.id)
            case .updateTitle(let id, _), .updateContent(let id, _), .move(let id, _),
                 .resize(let id, _), .setLocked(let id, _):
                changed.insert(id)
            case .removeNode(let id): deleted.insert(id)
            case .insertConnection(let edge):
                changed.formUnion([edge.sourceNodeID, edge.destinationNodeID])
            case .removeConnection(let id): disconnected.insert(id)
            case .setRegionCollapsed, .setPencilDrawingData: break
            }
        }
        if !disconnected.isEmpty, let page = before.pages.first(where: { $0.id == batch.pageID }) {
            for edge in page.connections where disconnected.contains(edge.id) {
                changed.formUnion([edge.sourceNodeID, edge.destinationNodeID])
            }
        }
        nodeIDs = changed.subtracting(deleted)
        removedNodeIDs = deleted
    }

    init(result: CanvasOperationResult, before: FloeCore.CanvasProject, origin: ToolProgressOrigin?) {
        key = Key(canvasID: result.canvasID, personal: false)
        pageID = result.documentID
        // Native CAD routing may already have committed separate undo units.
        previousRevision = before.revision
        revision = result.revision
        self.origin = origin
        var changed = Set(result.changedNodeIDs)
        for edge in result.delta?.connections ?? [] {
            changed.formUnion([edge.sourceNodeID, edge.destinationNodeID])
        }
        let disconnected = Set(result.delta?.removedConnectionIDs ?? [])
        if !disconnected.isEmpty, let page = before.documents.first(where: { $0.id == result.documentID }) {
            for edge in page.connections where disconnected.contains(edge.id) {
                changed.formUnion([edge.sourceNodeID, edge.destinationNodeID])
            }
        }
        removedNodeIDs = Set(result.delta?.removedNodeIDs ?? [])
        nodeIDs = changed.subtracting(removedNodeIDs)
    }

    func matches(_ project: FloeCore.CanvasProject, personal: Bool) -> Bool {
        key.personal == personal && project.id == key.canvasID && project.revision == revision
            && project.documents.contains { $0.id == pageID }
    }

    func targets(in project: FloeCore.CanvasProject, personal: Bool) -> Set<UUID> {
        guard matches(project, personal: personal),
              let page = project.documents.first(where: { $0.id == pageID }) else { return [] }
        return nodeIDs.intersection(page.nodes.lazy.map(\.id))
    }

    func permitsUndo(in project: FloeCore.CanvasProject, personal: Bool) -> Bool {
        previousRevision < Int64.max && revision == previousRevision + 1 && matches(project, personal: personal)
    }
}

/// Keep only recent, process-local receipts for editors mounted after a background write.
/// Capture the task-local origin at the tool boundary, never inside a notification observer.
@MainActor enum CanvasAssistantChanges {
    private static var recent: [CanvasAssistantChange] = []
    static let events = PassthroughSubject<CanvasAssistantChange, Never>()

    static func latest(_ key: CanvasAssistantChange.Key) -> CanvasAssistantChange? {
        recent.last { $0.key == key }
    }

    static func publish(_ change: CanvasAssistantChange) {
        guard change.revision > change.previousRevision,
              latest(change.key).map({ $0.revision < change.revision }) ?? true else { return }
        recent.removeAll { $0.key == change.key }
        recent.append(change)
        if recent.count > 32 { recent.removeFirst() }
        events.send(change)
    }

    static func dismiss(_ change: CanvasAssistantChange) {
        recent.removeAll { $0 == change }
    }
}

/// Passive notice. Selection and the viewport change only on explicit Locate.
/// Undo uses the editor's existing revision-checked repository and redo stack.
@MainActor struct CanvasAssistantChangesBar: View {
    let project: FloeCore.CanvasProject
    let personal: Bool
    let busy: Bool
    let canUndo: Bool
    let reload: () -> Void
    let current: () -> FloeCore.CanvasProject
    let focus: (Set<UUID>, UUID) -> Void
    let undo: () -> Void
    @State private var change: CanvasAssistantChange?

    private var key: CanvasAssistantChange.Key { .init(canvasID: project.id, personal: personal) }

    var body: some View {
        ZStack {
            if let change, change.matches(project, personal: personal), !busy {
                HStack(spacing: 6) {
                    Image(systemName: "sparkles").foregroundStyle(.tint)
                    Text(change.removedNodeIDs.isEmpty
                         ? IDELanguageRunText.t("助手已更新画布", "Assistant edited canvas")
                         : IDELanguageRunText.t("助手已删除对象", "Assistant removed items"))
                        .lineLimit(1).minimumScaleFactor(0.8)
                    // Scanning every node during pan / zoom is unnecessary.
                    // Intersect with the fresh page only when Locate is tapped.
                    if !change.nodeIDs.isEmpty {
                        Button {
                            guard let live = verified(change) else { return }
                            let ids = change.targets(in: live, personal: personal)
                            if !ids.isEmpty { focus(ids, change.pageID) }
                        } label: {
                            Image(systemName: "scope").frame(width: 40, height: 44)
                        }
                        .accessibilityLabel(IDELanguageRunText.t("定位助手修改", "Locate assistant edits"))
                        .accessibilityIdentifier("canvas.assistant.locate")
                    }
                    if canUndo, change.permitsUndo(in: project, personal: personal) {
                        Button {
                            guard let live = verified(change), change.permitsUndo(in: live, personal: personal) else { return }
                            undo()
                        } label: {
                            Image(systemName: "arrow.uturn.backward").frame(width: 40, height: 44)
                        }
                        .accessibilityLabel(IDELanguageRunText.t("撤销助手修改", "Undo assistant edit"))
                        .accessibilityIdentifier("canvas.assistant.undo")
                    }
                    Button {
                        CanvasAssistantChanges.dismiss(change)
                        self.change = nil
                    } label: {
                        Image(systemName: "xmark").frame(width: 40, height: 44)
                    }
                    .accessibilityLabel(IDELanguageRunText.t("关闭提示", "Dismiss"))
                }
                .font(.subheadline.weight(.medium))
                .buttonStyle(.borderless)
                .padding(.leading, 12)
                .background(.regularMaterial, in: Capsule())
                .padding(8)
                .accessibilityIdentifier("canvas.assistant.changes")
            }
        }
        .onReceive(CanvasAssistantChanges.events) { event in
            if event.key == key { receive(event) }
        }
        .onChange(of: key, initial: true) { _, newKey in
            change = nil
            if let latest = CanvasAssistantChanges.latest(newKey) { receive(latest) }
        }
        .onChange(of: busy) { _, busy in
            if !busy, let latest = CanvasAssistantChanges.latest(key) { receive(latest) }
        }
        .onChange(of: project.revision) { _, revision in
            if let change, revision > change.revision { self.change = nil }
        }
    }

    private func receive(_ event: CanvasAssistantChange) {
        guard !busy, current().id == event.key.canvasID else { return }
        if current().revision < event.revision { reload() }
        change = event.matches(current(), personal: personal) ? event : nil
    }

    private func verified(_ event: CanvasAssistantChange) -> FloeCore.CanvasProject? {
        guard !busy, event.matches(current(), personal: personal) else { return nil }
        reload()
        let live = current()
        guard event.matches(live, personal: personal) else { return nil }
        return live
    }
}
#endif
