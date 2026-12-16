// SPDX-License-Identifier: MPL-2.0
import Foundation

/// One actionable link, attachment or endpoint problem found on a diagram page.
/// Issues never mutate the document by themselves; repairs are explicit edits
/// that still pass through `DiagramEditEngine` scope/lock checks.
public struct DiagramAttachmentIssue: Codable, Hashable, Sendable, Identifiable {
    public enum Severity: String, Codable, Sendable { case error, warning }
    public enum Kind: String, Codable, Sendable {
        case brokenLink
        case missingAsset
        case missingAssetBytes
        case missingTask
        case missingSummaryMember
        case danglingConnection
        case selfConnection
        case collapsedEndpoint
        case staleWaypoints
        case emptyContainer
    }

    public var kind: Kind
    public var severity: Severity
    public var pageID: UUID
    public var elementID: UUID?
    public var connectionID: UUID?
    public var linkIndex: Int?
    public var blockIndex: Int?
    public var targetID: UUID?

    public var id: String {
        var parts = [kind.rawValue, pageID.uuidString]
        if let elementID { parts.append(elementID.uuidString) }
        if let connectionID { parts.append(connectionID.uuidString) }
        if let linkIndex { parts.append("l\(linkIndex)") }
        if let blockIndex { parts.append("b\(blockIndex)") }
        if let targetID { parts.append(targetID.uuidString) }
        return parts.joined(separator: ":")
    }

    public init(kind: Kind, severity: Severity, pageID: UUID, elementID: UUID? = nil,
                connectionID: UUID? = nil, linkIndex: Int? = nil, blockIndex: Int? = nil,
                targetID: UUID? = nil) {
        self.kind = kind; self.severity = severity; self.pageID = pageID
        self.elementID = elementID; self.connectionID = connectionID
        self.linkIndex = linkIndex; self.blockIndex = blockIndex; self.targetID = targetID
    }

    /// Focus target used by the native editor when the user taps an issue.
    public var focusElementID: UUID? { elementID ?? connectionID }

    public func title(chinese: Bool) -> String {
        switch kind {
        case .brokenLink: return chinese ? "链接目标已失效" : "Broken link target"
        case .missingAsset: return chinese ? "引用了不存在的附件" : "Missing attachment reference"
        case .missingAssetBytes: return chinese ? "附件文件内容缺失" : "Attachment file bytes missing"
        case .missingTask: return chinese ? "关联的任务已不存在" : "Linked task no longer exists"
        case .missingSummaryMember: return chinese ? "概要／边界包含无效成员" : "Summary or boundary has missing members"
        case .danglingConnection: return chinese ? "连线端点未连接" : "Connection endpoint is unattached"
        case .selfConnection: return chinese ? "连线起终点相同" : "Connection loops to itself"
        case .collapsedEndpoint: return chinese ? "连线端点位于折叠分支内" : "Connection endpoint is inside a folded branch"
        case .staleWaypoints: return chinese ? "手动拐点远离当前端点" : "Manual waypoints are far from current endpoints"
        case .emptyContainer: return chinese ? "分组或泳道为空" : "Empty group or swimlane"
        }
    }

    public func explanation(chinese: Bool) -> String {
        switch kind {
        case .brokenLink:
            return chinese ? "目标页面或主题已被删除。可移除该链接或重新选择目标。" : "The target page or topic was removed. Remove the link or choose a new target."
        case .missingAsset:
            return chinese ? "卡片引用的附件不在工程资源列表中。可移除无效引用后重新导入。" : "The referenced attachment is not in the project assets. Remove the stale block and import it again."
        case .missingAssetBytes:
            return chinese ? "资源描述存在，但本地文件缺失或校验失败。请重新导入原文件，不会自动删除卡片内容。" : "The descriptor exists, but its local bytes are missing or failed verification. Re-import the file; card content is never auto-deleted."
        case .missingTask:
            return chinese ? "主题绑定的任务 ID 已不在项目计划中。可解除任务关联。" : "The topic references a task that is no longer in the plan. Detach the task reference."
        case .missingSummaryMember:
            return chinese ? "概要或边界引用了已删除或跨页的主题。可清理无效成员。" : "The summary or boundary references deleted or cross-page topics. Clean up the stale members."
        case .danglingConnection:
            return chinese ? "连线的一端不在当前页面。可删除该悬空连线后重新连接。" : "One end of the connection is not on this page. Delete the dangling edge and reconnect."
        case .selfConnection:
            return chinese ? "连线的起点和终点是同一主题，请确认是否保留。" : "Both ends of this connection are the same topic. Confirm whether to keep it."
        case .collapsedEndpoint:
            return chinese ? "展开父级分支可查看实际连接位置。" : "Expand the parent branch to inspect the actual attachment."
        case .staleWaypoints:
            return chinese ? "端点移动后，手动拐点仍留在原处。可清除手动拐点恢复自动路由。" : "Manual waypoints stayed behind after the endpoints moved. Clear them to restore automatic routing."
        case .emptyContainer:
            return chinese ? "容器内没有成员主题，可拖入主题或手动删除。" : "This container has no member topics. Drag topics into it or delete it manually."
        }
    }

    public var isAutoRepairable: Bool {
        switch kind {
        case .brokenLink, .missingAsset, .missingTask, .missingSummaryMember,
             .danglingConnection, .staleWaypoints:
            return true
        case .missingAssetBytes, .selfConnection, .collapsedEndpoint, .emptyContainer:
            return false
        }
    }
}

public enum DiagramAttachmentChecker {
    /// Inspects every page (or one page) without requiring `document.validate()`
    /// to pass first, so partially edited or externally damaged attachments are
    /// reported instead of trapping. `availableAssetIDs`, when supplied, is the
    /// set of asset IDs whose bytes were actually verified in the asset store.
    public static func check(document: DiagramDocument, pageID: UUID? = nil,
                             availableAssetIDs: Set<UUID>? = nil,
                             frames: [UUID: DiagramRect]? = nil) -> [DiagramAttachmentIssue] {
        let declaredAssets = Set(document.assets.map(\.id))
        let tasks = Set(document.tasks.map(\.id))
        let pages = pageID.map { id in document.pages.filter { $0.id == id } } ?? document.pages
        var issues: [DiagramAttachmentIssue] = []
        for page in pages {
            let index = DiagramPageIndex(page)
            for element in page.elements {
                for (offset, link) in element.links.enumerated() {
                    if document.isBroken(link, sourcePageID: page.id) {
                        issues.append(.init(kind: .brokenLink, severity: .error, pageID: page.id,
                                            elementID: element.id, linkIndex: offset))
                    }
                }
                for (offset, block) in element.content.enumerated() {
                    guard let assetID = block.assetID else { continue }
                    if !declaredAssets.contains(assetID) {
                        issues.append(.init(kind: .missingAsset, severity: .error, pageID: page.id,
                                            elementID: element.id, blockIndex: offset, targetID: assetID))
                    } else if let availableAssetIDs, !availableAssetIDs.contains(assetID) {
                        issues.append(.init(kind: .missingAssetBytes, severity: .error, pageID: page.id,
                                            elementID: element.id, blockIndex: offset, targetID: assetID))
                    }
                }
                if let taskID = element.taskID, !tasks.contains(taskID) {
                    issues.append(.init(kind: .missingTask, severity: .error, pageID: page.id,
                                        elementID: element.id, targetID: taskID))
                }
                if !element.memberIDs.isEmpty {
                    let invalid = element.memberIDs.contains { $0 == element.id || index.elements[$0] == nil }
                    if invalid {
                        issues.append(.init(kind: .missingSummaryMember, severity: .warning, pageID: page.id,
                                            elementID: element.id))
                    }
                }
                if element.kind.isContainer, (index.members[element.id] ?? []).isEmpty {
                    issues.append(.init(kind: .emptyContainer, severity: .warning, pageID: page.id,
                                        elementID: element.id))
                }
            }
            for edge in page.connections {
                let source = index.elements[edge.from], target = index.elements[edge.to]
                guard source != nil, target != nil else {
                    issues.append(.init(kind: .danglingConnection, severity: .error, pageID: page.id,
                                        connectionID: edge.id))
                    continue
                }
                if edge.from == edge.to {
                    issues.append(.init(kind: .selfConnection, severity: .warning, pageID: page.id,
                                        elementID: edge.from, connectionID: edge.id))
                }
                if index.visibleAncestor(of: edge.from) != edge.from || index.visibleAncestor(of: edge.to) != edge.to {
                    issues.append(.init(kind: .collapsedEndpoint, severity: .warning, pageID: page.id,
                                        elementID: index.visibleAncestor(of: edge.from) != edge.from ? edge.from : edge.to,
                                        connectionID: edge.id))
                }
                if !edge.waypoints.isEmpty, let frames,
                   let a = frames[edge.from], let b = frames[edge.to], a.isValid, b.isValid {
                    let mid = DiagramPoint(x: (a.center.x + b.center.x) / 2, y: (a.center.y + b.center.y) / 2)
                    let span = max(a.width, a.height, b.width, b.height, abs(a.center.x - b.center.x), abs(a.center.y - b.center.y))
                    let limit = max(600, span * 3)
                    if edge.waypoints.contains(where: { !$0.isFinite || abs($0.x - mid.x) > limit || abs($0.y - mid.y) > limit }) {
                        issues.append(.init(kind: .staleWaypoints, severity: .warning, pageID: page.id,
                                            connectionID: edge.id))
                    }
                }
            }
        }
        return issues.sorted { lhs, rhs in
            if lhs.severity != rhs.severity { return lhs.severity == .error }
            return lhs.id < rhs.id
        }
    }

    /// Builds the minimal explicit edits that repair auto-repairable issues.
    /// Locked elements/connections still reject the commit inside `DiagramEditEngine`.
    public static func repairEdits(for issues: [DiagramAttachmentIssue], in document: DiagramDocument) -> [DiagramEdit] {
        var edits: [DiagramEdit] = []
        var removedConnections = Set<UUID>()
        var clearedWaypoints = Set<UUID>()
        var elementRepairs: [String: (pageID: UUID, elementID: UUID, links: Set<Int>, blocks: Set<Int>, task: Bool, members: Bool)] = [:]
        for issue in issues where issue.isAutoRepairable {
            switch issue.kind {
            case .danglingConnection:
                if let id = issue.connectionID { removedConnections.insert(id) }
            case .staleWaypoints:
                if let id = issue.connectionID { clearedWaypoints.insert(id) }
            case .brokenLink, .missingAsset, .missingTask, .missingSummaryMember:
                guard let elementID = issue.elementID else { continue }
                let key = issue.pageID.uuidString + ":" + elementID.uuidString
                var entry = elementRepairs[key] ?? (issue.pageID, elementID, [], [], false, false)
                let currentNode = document.page(issue.pageID)?.elements.first(where: { $0.id == elementID })
                switch issue.kind {
                case .brokenLink:
                    if let offset = issue.linkIndex { entry.links.insert(offset) }
                    else if let currentNode {
                        for (offset, link) in currentNode.links.enumerated() where document.isBroken(link, sourcePageID: issue.pageID) {
                            entry.links.insert(offset)
                        }
                    }
                case .missingAsset: if let offset = issue.blockIndex { entry.blocks.insert(offset) }
                case .missingTask: entry.task = true
                case .missingSummaryMember: entry.members = true
                default: break
                }
                elementRepairs[key] = entry
            case .missingAssetBytes, .selfConnection, .collapsedEndpoint, .emptyContainer:
                continue
            }
        }
        for connectionID in removedConnections.sorted(by: { $0.uuidString < $1.uuidString }) {
            if let page = document.pages.first(where: { $0.connections.contains(where: { $0.id == connectionID }) }) {
                edits.append(.deleteConnection(pageID: page.id, id: connectionID))
            }
        }
        for connectionID in clearedWaypoints.subtracting(removedConnections).sorted(by: { $0.uuidString < $1.uuidString }) {
            if let page = document.pages.first(where: { $0.connections.contains(where: { $0.id == connectionID }) }),
               var edge = page.connections.first(where: { $0.id == connectionID }) {
                edge.waypoints = []
                edits.append(.upsertConnection(pageID: page.id, connection: edge))
            }
        }
        for entry in elementRepairs.values.sorted(by: { ($0.pageID.uuidString + $0.elementID.uuidString) < ($1.pageID.uuidString + $1.elementID.uuidString) }) {
            guard let page = document.page(entry.pageID),
                  var node = page.elements.first(where: { $0.id == entry.elementID }) else { continue }
            if !entry.links.isEmpty {
                node.links = node.links.enumerated().filter { !entry.links.contains($0.offset) }.map(\.element)
            }
            if !entry.blocks.isEmpty {
                node.content = node.content.enumerated().filter { !entry.blocks.contains($0.offset) }.map(\.element)
            }
            if entry.task { node.taskID = nil }
            if entry.members {
                let valid = Set(page.elements.map(\.id))
                node.memberIDs.removeAll { $0 == node.id || !valid.contains($0) }
            }
            edits.append(.upsertElement(pageID: entry.pageID, element: node))
        }
        return edits
    }
}
