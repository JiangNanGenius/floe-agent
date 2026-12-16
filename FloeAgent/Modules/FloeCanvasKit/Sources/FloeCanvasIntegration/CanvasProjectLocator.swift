import Foundation
import FloeCanvasCore

/// Cross-page node hit. Navigation metadata only; never grants edit authority.
public struct CanvasNodeLocation: Hashable, Sendable, Identifiable {
    public var id: UUID { node.id }
    public var pageID: UUID
    public var pageIndex: Int
    public var pageName: String
    public var node: CanvasNodeSnapshot
    public var regionID: UUID?
    public var groupID: UUID?
    /// True when an ancestor region is collapsed and the board shows a chip instead.
    public var isInsideCollapsedRegion: Bool

    public init(pageID: UUID, pageIndex: Int, pageName: String, node: CanvasNodeSnapshot,
                regionID: UUID?, groupID: UUID?, isInsideCollapsedRegion: Bool) {
        self.pageID = pageID; self.pageIndex = pageIndex; self.pageName = pageName
        self.node = node; self.regionID = regionID; self.groupID = groupID
        self.isInsideCollapsedRegion = isInsideCollapsedRegion
    }
}

public struct CanvasProjectSearchHit: Hashable, Sendable, Identifiable {
    public enum Kind: Hashable, Sendable { case node, region, group, scene, page }
    public var id: String
    public var kind: Kind
    public var pageID: UUID
    public var pageIndex: Int
    public var pageName: String
    public var objectID: UUID
    public var title: String
    public var excerpt: String
    public var nodeIDs: [UUID]

    public init(kind: Kind, pageID: UUID, pageIndex: Int, pageName: String,
                objectID: UUID, title: String, excerpt: String, nodeIDs: [UUID]) {
        self.kind = kind; self.pageID = pageID; self.pageIndex = pageIndex; self.pageName = pageName
        self.objectID = objectID; self.title = title; self.excerpt = excerpt; self.nodeIDs = nodeIDs
        self.id = "\(kind)-\(pageID.uuidString)-\(objectID.uuidString)"
    }
}

public enum CanvasObjectLocator {
    public static func locate(nodeID: UUID, in snapshot: CanvasSnapshot) -> CanvasNodeLocation? {
        for (pageIndex, page) in snapshot.pages.enumerated() {
            guard let node = page.nodes.first(where: { $0.id == nodeID }) else { continue }
            let containing = page.regions
                .filter { contains(center: node.frame.center, in: $0.frame) }
                .sorted { lhs, rhs in
                    let a = lhs.frame.size.width * lhs.frame.size.height
                    let b = rhs.frame.size.width * rhs.frame.size.height
                    return a == b ? lhs.id.uuidString < rhs.id.uuidString : a < b
                }
            let innermost = containing.first
            let collapsed = containing.contains { $0.isCollapsed }
            let groupID = node.groupID ?? page.groups.first { $0.memberNodeIDs.contains(nodeID) }?.id
            return CanvasNodeLocation(pageID: page.id, pageIndex: pageIndex, pageName: page.name,
                                      node: node, regionID: innermost?.id, groupID: groupID,
                                      isInsideCollapsedRegion: collapsed)
        }
        return nil
    }

    public static func locate(regionID: UUID, in snapshot: CanvasSnapshot) -> (pageID: UUID, pageIndex: Int, region: CanvasRegionRecord, nodeIDs: [UUID])? {
        for (pageIndex, page) in snapshot.pages.enumerated() {
            guard let region = page.regions.first(where: { $0.id == regionID }) else { continue }
            let nodes = page.nodes.filter { contains(center: $0.frame.center, in: region.frame) }.map(\.id)
            return (page.id, pageIndex, region, nodes)
        }
        return nil
    }

    public static func locate(groupID: UUID, in snapshot: CanvasSnapshot) -> (pageID: UUID, pageIndex: Int, group: CanvasGroupRecord)? {
        for (pageIndex, page) in snapshot.pages.enumerated() {
            if let group = page.groups.first(where: { $0.id == groupID }) { return (page.id, pageIndex, group) }
        }
        return nil
    }

    public static func locate(sceneID: UUID, in snapshot: CanvasSnapshot) -> (pageID: UUID, pageIndex: Int, scene: CanvasSceneRecord)? {
        for (pageIndex, page) in snapshot.pages.enumerated() {
            if let scene = page.scenes.first(where: { $0.id == sceneID }) { return (page.id, pageIndex, scene) }
        }
        return nil
    }

    /// Searches every page (not just the active one) across node content,
    /// region names, group names, scene names and page titles.
    public static func search(_ query: String, in snapshot: CanvasSnapshot, limit: Int = 100) -> [CanvasProjectSearchHit] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty, limit > 0 else { return [] }
        var hits: [CanvasProjectSearchHit] = []
        for (pageIndex, page) in snapshot.pages.enumerated() {
            if hits.count >= limit { break }
            if page.name.lowercased().contains(needle) {
                hits.append(.init(kind: .page, pageID: page.id, pageIndex: pageIndex, pageName: page.name,
                                  objectID: page.id, title: page.name,
                                  excerpt: "\(page.nodes.count)", nodeIDs: []))
            }
            for region in page.regions where hits.count < limit {
                guard region.name.lowercased().contains(needle) else { continue }
                let members = page.nodes.filter { contains(center: $0.frame.center, in: region.frame) }.map(\.id)
                hits.append(.init(kind: .region, pageID: page.id, pageIndex: pageIndex, pageName: page.name,
                                  objectID: region.id, title: region.name, excerpt: region.name, nodeIDs: members))
            }
            for group in page.groups where hits.count < limit {
                guard group.name.lowercased().contains(needle) else { continue }
                hits.append(.init(kind: .group, pageID: page.id, pageIndex: pageIndex, pageName: page.name,
                                  objectID: group.id, title: group.name, excerpt: group.name,
                                  nodeIDs: group.memberNodeIDs))
            }
            for scene in page.scenes where hits.count < limit {
                guard scene.name.lowercased().contains(needle) else { continue }
                hits.append(.init(kind: .scene, pageID: page.id, pageIndex: pageIndex, pageName: page.name,
                                  objectID: scene.id, title: scene.name, excerpt: scene.name,
                                  nodeIDs: scene.focusedNodeIDs))
            }
            var titleHits: [CanvasProjectSearchHit] = [], contentHits: [CanvasProjectSearchHit] = []
            for node in page.nodes where hits.count + titleHits.count + contentHits.count < limit {
                let title = node.title ?? ""
                if title.lowercased().contains(needle) {
                    titleHits.append(.init(kind: .node, pageID: page.id, pageIndex: pageIndex, pageName: page.name,
                                           objectID: node.id, title: title, excerpt: title, nodeIDs: [node.id]))
                    continue
                }
                let text = plainText(of: node.content)
                guard let range = text.lowercased().range(of: needle) else { continue }
                let start = text.index(range.lowerBound, offsetBy: -24, limitedBy: text.startIndex) ?? text.startIndex
                let end = text.index(range.upperBound, offsetBy: 24, limitedBy: text.endIndex) ?? text.endIndex
                contentHits.append(.init(kind: .node, pageID: page.id, pageIndex: pageIndex, pageName: page.name,
                                         objectID: node.id, title: title, excerpt: String(text[start..<end]), nodeIDs: [node.id]))
            }
            hits.append(contentsOf: titleHits + contentHits)
        }
        return Array(hits.prefix(limit))
    }

    public static func contains(center: CanvasGeometry.Point, in frame: CanvasGeometry.Frame) -> Bool {
        center.x >= frame.minX && center.x <= frame.maxX
            && center.y >= frame.minY && center.y <= frame.maxY
    }

    public static func plainText(of content: CanvasContent) -> String {
        switch content {
        case .text(let value), .markdown(let value, _): return value
        case .richText(let document): return document.plainText
        case .shape(_, let text): return text
        case .code(_, let source), .formula(let source, _): return source
        case .table(let header, let rows): return (header + rows.flatMap { $0 }).joined(separator: " | ")
        case .media(let locator): return locator.relativePath ?? locator.sourceURL?.absoluteString ?? ""
        case .pdf: return "PDF"
        case .web(let url, let title): return title ?? url.absoluteString
        case .editor(let reference): return reference.editorKind
        case .unknown(let kind, _): return kind
        }
    }
}

public enum CanvasAssetRole: String, Codable, Hashable, Sendable {
    case media, pdfDocument, formulaPreview, nodeInk, flowValue
}

public struct CanvasAssetUsageSite: Hashable, Sendable, Identifiable {
    public var id: String { "\(pageID.uuidString):\(nodeID?.uuidString ?? "-"):\(role.rawValue)" }
    public var pageID: UUID
    public var pageIndex: Int
    public var pageName: String
    public var nodeID: UUID?
    public var role: CanvasAssetRole

    public init(pageID: UUID, pageIndex: Int, pageName: String, nodeID: UUID?, role: CanvasAssetRole) {
        self.pageID = pageID; self.pageIndex = pageIndex; self.pageName = pageName
        self.nodeID = nodeID; self.role = role
    }
}

public struct CanvasAssetUsage: Sendable, Identifiable {
    public var id: UUID { assetID }
    public var assetID: UUID
    /// Distinct locators seen across pages. More than one distinct non-nil
    /// hash/path/mime/size indicates a conflict that archiving rejects.
    public var locators: [CanvasAssetLocator]
    public var references: [CanvasAssetUsageSite]
    public var hasConflictingLocators: Bool

    public var pageIDs: [UUID] {
        var seen = Set<UUID>()
        return references.map(\.pageID).filter { seen.insert($0).inserted }
    }
    public var nodeIDs: [UUID] {
        var seen = Set<UUID>()
        return references.compactMap(\.nodeID).filter { seen.insert($0).inserted }
    }
    public var preferredLocator: CanvasAssetLocator {
        locators.max { lhs, rhs in completeness(lhs) < completeness(rhs) } ?? CanvasAssetLocator(id: assetID)
    }
    private func completeness(_ locator: CanvasAssetLocator) -> Int {
        [locator.contentHash != nil, locator.relativePath != nil, locator.mimeType != nil,
         locator.byteCount != nil, locator.license != nil].filter { $0 }.count
    }
}

public struct CanvasAssetAuditEntry: Sendable, Identifiable {
    public var id: UUID { usage.id }
    public var usage: CanvasAssetUsage
    /// Nil when no byte-availability probe was supplied.
    public var isAvailable: Bool?
}

public enum CanvasAssetIndex {
    /// Collects every typed asset reference across all pages (media, PDF,
    /// formula preview, node PencilKit data and typed Flow `.asset` values).
    /// Raw JSON parameters are intentionally not scanned as asset authority.
    public static func usages(in snapshot: CanvasSnapshot) -> [CanvasAssetUsage] {
        var locators: [UUID: [CanvasAssetLocator]] = [:]
        var references: [UUID: [CanvasAssetUsageSite]] = [:]
        func record(_ locator: CanvasAssetLocator, page: CanvasPageSnapshot, pageIndex: Int, nodeID: UUID?, role: CanvasAssetRole) {
            var list = locators[locator.id] ?? []
            if !list.contains(locator) { list.append(locator) }
            locators[locator.id] = list
            references[locator.id, default: []].append(.init(pageID: page.id, pageIndex: pageIndex,
                                                            pageName: page.name, nodeID: nodeID, role: role))
        }
        for (pageIndex, page) in snapshot.pages.enumerated() {
            for node in page.nodes {
                switch node.content {
                case .media(let locator): record(locator, page: page, pageIndex: pageIndex, nodeID: node.id, role: .media)
                case .pdf(let documentAssetID, _):
                    if let id = documentAssetID { record(.init(id: id), page: page, pageIndex: pageIndex, nodeID: node.id, role: .pdfDocument) }
                case .formula(_, let renderedAssetID):
                    if let id = renderedAssetID { record(.init(id: id), page: page, pageIndex: pageIndex, nodeID: node.id, role: .formulaPreview) }
                default: break
                }
                if let pencil = node.metadata["pencilKitDataID"].flatMap(UUID.init(uuidString:)) {
                    record(.init(id: pencil), page: page, pageIndex: pageIndex, nodeID: node.id, role: .nodeInk)
                }
            }
            for graph in page.flowGraphs {
                for variable in graph.variables {
                    for locator in flowAssets(in: variable.initial) {
                        record(locator, page: page, pageIndex: pageIndex, nodeID: nil, role: .flowValue)
                    }
                }
                for node in graph.nodes {
                    for branch in node.branches ?? [] {
                        for locator in flowAssets(in: branch.predicate) {
                            record(locator, page: page, pageIndex: pageIndex, nodeID: nil, role: .flowValue)
                        }
                    }
                }
            }
        }
        return locators.keys.sorted { $0.uuidString < $1.uuidString }.map { id in
            let list = locators[id] ?? []
            return CanvasAssetUsage(assetID: id, locators: list, references: references[id] ?? [],
                                    hasConflictingLocators: hasConflict(list))
        }
    }

    public static func audit(in snapshot: CanvasSnapshot,
                             isAvailable: (@Sendable (CanvasAssetLocator) async -> Bool)? = nil) async -> [CanvasAssetAuditEntry] {
        let all = usages(in: snapshot)
        var result: [CanvasAssetAuditEntry] = []
        for usage in all {
            var available: Bool? = nil
            if let isAvailable {
                available = await isAvailable(usage.preferredLocator)
            }
            result.append(.init(usage: usage, isAvailable: available))
        }
        return result
    }

    private static func hasConflict(_ locators: [CanvasAssetLocator]) -> Bool {
        func same<T: Equatable>(_ keyPath: KeyPath<CanvasAssetLocator, T?>) -> Bool {
            let values = locators.compactMap { $0[keyPath: keyPath] }
            guard let first = values.first else { return true }
            return values.allSatisfy { $0 == first }
        }
        return !(same(\.contentHash) && same(\.relativePath) && same(\.mimeType)
            && same(\.byteCount) && same(\.license))
    }

    private static func flowAssets(in value: FlowValue?) -> [CanvasAssetLocator] {
        guard let value else { return [] }
        switch value {
        case .asset(let locator): return [locator]
        case .list(let items): return items.flatMap { flowAssets(in: $0) }
        default: return []
        }
    }
    private static func flowAssets(in predicate: FlowPredicate?) -> [CanvasAssetLocator] {
        guard let predicate else { return [] }
        switch predicate {
        case .comparison(_, let lhs, let rhs): return flowAssets(in: lhs) + flowAssets(in: rhs)
        case .and(let children), .or(let children): return children.flatMap { flowAssets(in: $0) }
        case .not(let child): return flowAssets(in: child)
        }
    }
    private static func flowAssets(in operand: FlowOperand) -> [CanvasAssetLocator] {
        if case .literal(let value) = operand { return flowAssets(in: value) }
        return []
    }
}
