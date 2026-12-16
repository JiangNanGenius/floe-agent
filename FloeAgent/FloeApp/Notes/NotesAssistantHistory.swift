// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeNotes
import FloeCore

enum NotesModificationKind: String, Codable, Sendable, Equatable {
    case added, updated, deleted, moved

    var title: String {
        switch self {
        case .added: IDELanguageRunText.t("新增", "Added")
        case .updated: IDELanguageRunText.t("修改", "Updated")
        case .deleted: IDELanguageRunText.t("删除", "Deleted")
        case .moved: IDELanguageRunText.t("移动", "Moved")
        }
    }
}

/// Exact location of one assistant or user modification inside a Notes
/// document. Carries a native `NoteSourceReference` so tapping a change
/// navigates straight to the affected page, element or mind-map topic.
struct NotesModificationLocation: Codable, Sendable, Identifiable, Equatable {
    let id: UUID
    let kind: NotesModificationKind
    let target: String
    let documentID: UUID
    let pageID: UUID?
    let pageIndex: Int?
    let elementID: UUID?
    let nodeID: UUID?
    let detail: String

    init(kind: NotesModificationKind, target: String, documentID: UUID,
         pageID: UUID? = nil, pageIndex: Int? = nil, elementID: UUID? = nil,
         nodeID: UUID? = nil, detail: String) {
        self.id = UUID()
        self.kind = kind
        self.target = target
        self.documentID = documentID
        self.pageID = pageID
        self.pageIndex = pageIndex
        self.elementID = elementID
        self.nodeID = nodeID
        self.detail = detail
    }

    var summary: String {
        let place: String
        if let pageIndex {
            place = IDELanguageRunText.t("第 \(pageIndex) 页", "Page \(pageIndex)")
        } else if nodeID != nil {
            place = IDELanguageRunText.t("主题", "Topic")
        } else {
            place = IDELanguageRunText.t("文档", "Document")
        }
        let snippet = detail.isEmpty ? "" : "「\(String(detail.prefix(36)))」"
        return "\(kind.title) · \(place) · \(target)\(snippet)"
    }

    var source: NoteSourceReference {
        NoteSourceReference(space: .notes, documentID: documentID, revision: 0,
                            pageID: pageID, nodeID: nodeID)
    }
}

struct NotesHistoryEntry: Codable, Sendable, Identifiable, Equatable {
    enum Author: String, Codable, Sendable {
        case assistant, user, restore

        var title: String {
            switch self {
            case .assistant: IDELanguageRunText.t("助手", "Assistant")
            case .user: IDELanguageRunText.t("编辑", "Edit")
            case .restore: IDELanguageRunText.t("恢复", "Restore")
            }
        }
    }

    let id: UUID
    let documentID: UUID
    let revisionBefore: Int
    let revisionAfter: Int
    let title: String
    let author: Author
    let conversationID: UUID?
    let requestID: String?
    let createdAt: Date
    let changes: [NotesModificationLocation]
    let before: NoteDocument
    let after: NoteDocument
}

/// Computes exact changed pages/elements/topics between two document
/// snapshots, and builds the forward `NoteEdit` batch that restores an older
/// snapshot on top of the current revision (never rewinding revision numbers
/// or overwriting concurrent edits silently).
enum NotesChangeLocator {
    static func diff(before: NoteDocument, after: NoteDocument) -> [NotesModificationLocation] {
        var changes: [NotesModificationLocation] = []
        let documentID = after.id
        if before.title != after.title {
            changes.append(.init(kind: .updated, target: IDELanguageRunText.t("标题", "Title"),
                                 documentID: documentID, detail: after.title))
        }
        if before.tags != after.tags {
            changes.append(.init(kind: .updated, target: IDELanguageRunText.t("标签", "Tags"),
                                 documentID: documentID, detail: after.tags.joined(separator: ", ")))
        }
        if before.notebookID != after.notebookID {
            changes.append(.init(kind: .moved, target: IDELanguageRunText.t("所属笔记本", "Notebook"),
                                 documentID: documentID, detail: ""))
        }
        if before.officeResourceID != after.officeResourceID {
            changes.append(.init(kind: .updated, target: IDELanguageRunText.t("Office 正文", "Office body"),
                                 documentID: documentID, detail: after.officeFileName ?? ""))
        }

        let oldPages = Dictionary(uniqueKeysWithValues: before.pages.map { ($0.id, $0) })
        let newPages = Dictionary(uniqueKeysWithValues: after.pages.map { ($0.id, $0) })
        for (index, page) in after.pages.enumerated() {
            guard let old = oldPages[page.id] else {
                changes.append(.init(kind: .added, target: IDELanguageRunText.t("页面", "Page"),
                                     documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                     detail: pageSummary(page, textSources: after.textSources ?? [:])))
                continue
            }
            if old.paper != page.paper || old.isBookmarked != page.isBookmarked
                || old.backgroundResourceID != page.backgroundResourceID {
                changes.append(.init(kind: .updated, target: IDELanguageRunText.t("页面样式", "Page style"),
                                     documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                     detail: page.paper.rawValue))
            }
            if old.drawingResourceID != page.drawingResourceID {
                changes.append(.init(kind: .updated, target: IDELanguageRunText.t("手写笔迹", "Ink"),
                                     documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                     detail: page.drawingResourceID == nil
                                        ? IDELanguageRunText.t("清除笔迹", "Cleared ink")
                                        : IDELanguageRunText.t("更新笔迹", "Updated strokes")))
            }
            let oldElements = Dictionary(uniqueKeysWithValues: old.elements.map { ($0.id, $0) })
            let newElements = Dictionary(uniqueKeysWithValues: page.elements.map { ($0.id, $0) })
            for element in page.elements {
                guard let previous = oldElements[element.id] else {
                    changes.append(.init(kind: .added, target: elementTarget(element),
                                         documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                         elementID: element.id, detail: elementSummary(element, textSources: after.textSources ?? [:])))
                    continue
                }
                if previous != element {
                    let textChanged = previous.text != element.text
                        || previous.textSourceID != element.textSourceID
                        || previous.textSlice != element.textSlice
                    let moved = previous.frame != element.frame
                    let kind: NotesModificationKind = moved && !textChanged && previous.resourceID == element.resourceID ? .moved : .updated
                    changes.append(.init(kind: kind, target: elementTarget(element),
                                         documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                         elementID: element.id, detail: elementSummary(element, textSources: after.textSources ?? [:])))
                }
            }
            for element in old.elements where newElements[element.id] == nil {
                changes.append(.init(kind: .deleted, target: elementTarget(element),
                                     documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                     elementID: element.id, detail: elementSummary(element, textSources: before.textSources ?? [:])))
            }
        }
        for (index, page) in before.pages.enumerated() where newPages[page.id] == nil {
            changes.append(.init(kind: .deleted, target: IDELanguageRunText.t("页面", "Page"),
                                 documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                 detail: pageSummary(page, textSources: before.textSources ?? [:])))
        }
        // Detect page reordering when page IDs survived in a new order.
        let survivingBefore = before.pages.map(\.id).filter { newPages[$0] != nil }
        let survivingAfter = after.pages.map(\.id).filter { oldPages[$0] != nil }
        if survivingBefore != survivingAfter {
            for (index, page) in after.pages.enumerated() where oldPages[page.id] != nil {
                let oldIndex = before.pages.firstIndex(where: { $0.id == page.id }) ?? index
                if oldIndex != index {
                    changes.append(.init(kind: .moved, target: IDELanguageRunText.t("页面顺序", "Page order"),
                                         documentID: documentID, pageID: page.id, pageIndex: index + 1,
                                         detail: IDELanguageRunText.t("第 \(oldIndex + 1) 页 → 第 \(index + 1) 页",
                                                                      "Page \(oldIndex + 1) → Page \(index + 1)")))
                }
            }
        }

        let oldNodes = Dictionary(uniqueKeysWithValues: before.nodes.map { ($0.id, $0) })
        let newNodes = Dictionary(uniqueKeysWithValues: after.nodes.map { ($0.id, $0) })
        for node in after.nodes {
            guard let old = oldNodes[node.id] else {
                changes.append(.init(kind: .added, target: IDELanguageRunText.t("主题", "Topic"),
                                     documentID: documentID, nodeID: node.id, detail: node.title))
                continue
            }
            if old != node {
                let oldAttachments = Set((old.attachments ?? []).map(\.id))
                let newAttachments = Set((node.attachments ?? []).map(\.id))
                let target = oldAttachments != newAttachments
                    ? IDELanguageRunText.t("主题附件", "Topic attachments")
                    : IDELanguageRunText.t("主题", "Topic")
                changes.append(.init(kind: .updated, target: target,
                                     documentID: documentID, nodeID: node.id, detail: node.title))
            }
        }
        for node in before.nodes where newNodes[node.id] == nil {
            changes.append(.init(kind: .deleted, target: IDELanguageRunText.t("主题", "Topic"),
                                 documentID: documentID, nodeID: node.id, detail: node.title))
        }
        if before.connections != after.connections {
            changes.append(.init(kind: .updated, target: IDELanguageRunText.t("导图连线", "Map connections"),
                                 documentID: documentID, detail: "\(after.connections.count)"))
        }
        return changes
    }

    /// Builds a forward CAS batch transforming `current` into `target`'s
    /// content while keeping `current`'s identity, monotonic revision, custom
    /// cover and history chain intact. Cover metadata is presentation state
    /// and is deliberately not rewound, matching `NotesStore.undo`.
    static func restoreEdits(from current: NoteDocument, to target: NoteDocument) throws -> [NoteEdit] {
        guard current.id == target.id, current.kind == target.kind else { throw NoteError.conflict }
        var edits: [NoteEdit] = []
        if current.title != target.title { edits.append(.rename(target.title)) }
        if current.notebookID != target.notebookID { edits.append(.moveToNotebook(target.notebookID)) }
        if current.isFavorite != target.isFavorite { edits.append(.favorite(target.isFavorite)) }
        if current.tags != target.tags { edits.append(.tags(target.tags)) }

        for (key, text) in (target.textSources ?? [:]).sorted(by: { $0.key < $1.key }) {
            guard let id = UUID(uuidString: key) else { continue }
            if current.textSources?[key] != text { edits.append(.textSource(id: id, text: text)) }
        }

        switch target.kind {
        case .notebook:
            let targetIDs = Set(target.pages.map(\.id))
            var working = current.pages.map(\.id)
            for (index, page) in target.pages.enumerated() where !working.contains(page.id) {
                let position = min(index, working.count)
                edits.append(.insertPage(page, at: position))
                working.insert(page.id, at: position)
            }
            for page in target.pages {
                if let existing = current.pages.first(where: { $0.id == page.id }), existing != page {
                    edits.append(.updatePage(page))
                }
            }
            for (index, page) in target.pages.enumerated() where working.indices.contains(index) && working[index] != page.id {
                guard let from = working.firstIndex(of: page.id) else { continue }
                edits.append(.movePage(page.id, to: index))
                let moved = working.remove(at: from)
                working.insert(moved, at: index)
            }
            for page in current.pages where !targetIDs.contains(page.id) {
                edits.append(.deletePage(page.id))
            }
        case .mindMap:
            if current.nodes != target.nodes || current.connections != target.connections {
                edits.append(.replaceMindMap(nodes: target.nodes, connections: target.connections))
            }
            if current.mindMapDirection != target.mindMapDirection || current.summaries != target.summaries {
                edits.append(.mindMapLayout(direction: target.mindMapDirection ?? 0, summaries: target.summaries ?? []))
            }
        case .office:
            if let resource = target.officeResourceID, current.officeResourceID != resource {
                edits.append(.replaceOfficeResource(resource))
            }
        case .engineering:
            break
        }

        let currentLinks = current.linkedMindMaps ?? []
        let targetLinks = target.linkedMindMaps ?? []
        let targetLinkIDs = Set(targetLinks.map(\.id))
        for link in currentLinks where !targetLinkIDs.contains(link.id) {
            edits.append(.unlinkMindMap(link.id))
        }
        let currentLinkMap = Dictionary(uniqueKeysWithValues: currentLinks.map { ($0.id, $0) })
        for link in targetLinks where currentLinkMap[link.id] != link {
            edits.append(.linkMindMap(link))
        }
        return edits
    }

    private static func elementTarget(_ element: NoteElement) -> String {
        switch element.kind {
        case .text: IDELanguageRunText.t("文本", "Text")
        case .image: IDELanguageRunText.t("图片", "Image")
        case .rectangle, .ellipse, .line, .arrow: IDELanguageRunText.t("图形", "Shape")
        }
    }

    private static func elementSummary(_ element: NoteElement, textSources: [String: String]) -> String {
        if element.kind == .image { return element.resourceID?.uuidString.prefix(8).description ?? "" }
        let raw = element.textSourceID.flatMap { textSources[$0.uuidString] } ?? element.text
        return raw.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func pageSummary(_ page: NotePage, textSources: [String: String]) -> String {
        let text = page.elements.map { elementSummary($0, textSources: textSources) }.filter { !$0.isEmpty }.joined(separator: " ")
        return text.isEmpty ? IDELanguageRunText.t("空白页", "Blank page") : text
    }
}

/// Durable App-owned modification timeline for Notes. Each entry stores the
/// exact before/after document snapshots plus the resolved change locations,
/// so assistant and user edits can be inspected, located and restored after a
/// reopen or process restart without touching `FloeNotes`'s schema.
actor NotesAssistantHistoryStore {
    static let shared = NotesAssistantHistoryStore()
    static let maximumEntriesPerDocument = 40
    static let maximumEntryBytes = 16 * 1_024 * 1_024
    static let maximumDocumentBytes = 96 * 1_024 * 1_024

    private let rootOverride: URL?
    init(root: URL? = nil) { self.rootOverride = root }

    private func directory(for documentID: UUID) throws -> URL {
        let base: URL
        if let rootOverride {
            base = rootOverride
        } else {
            base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
                .appendingPathComponent("FloeAgent/Notes/History", isDirectory: true)
        }
        let folder = base.appendingPathComponent(documentID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let values = try folder.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else { throw NoteError.storageUnavailable(folder.path) }
        return folder
    }

    @discardableResult
    func record(documentID: UUID, before: NoteDocument, after: NoteDocument, title: String,
                author: NotesHistoryEntry.Author, conversationID: UUID? = nil,
                requestID: String? = nil) async throws -> NotesHistoryEntry? {
        guard before.id == documentID, after.id == documentID else { throw NoteError.conflict }
        let changes = NotesChangeLocator.diff(before: before, after: after)
        guard !changes.isEmpty else { return nil }
        let entry = NotesHistoryEntry(
            id: UUID(), documentID: documentID,
            revisionBefore: before.revision, revisionAfter: after.revision,
            title: title, author: author, conversationID: conversationID, requestID: requestID,
            createdAt: Date(), changes: changes, before: before, after: after)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(entry)
        guard data.count <= Self.maximumEntryBytes else { return nil }
        let folder = try directory(for: documentID)
        let url = folder.appendingPathComponent("\(String(format: "%012d", after.revision))-\(entry.id.uuidString).json")
        try data.write(to: url, options: .atomic)
        let readback = try JSONDecoder().decode(NotesHistoryEntry.self, from: Data(contentsOf: url))
        guard readback == entry else { throw NoteError.storageUnavailable(url.path) }
        try prune(documentID: documentID)
        return entry
    }

    func entries(documentID: UUID) throws -> [NotesHistoryEntry] {
        let folder = try directory(for: documentID)
        let urls = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])
        let decoder = JSONDecoder()
        var entries: [NotesHistoryEntry] = []
        for url in urls where url.pathExtension == "json" {
            guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= Self.maximumEntryBytes,
                  let data = try? Data(contentsOf: url), let entry = try? decoder.decode(NotesHistoryEntry.self, from: data),
                  entry.documentID == documentID else { continue }
            entries.append(entry)
        }
        return entries.sorted { lhs, rhs in
            if lhs.revisionAfter != rhs.revisionAfter { return lhs.revisionAfter > rhs.revisionAfter }
            return lhs.createdAt > rhs.createdAt
        }
    }

    func entry(id: UUID, documentID: UUID) throws -> NotesHistoryEntry? {
        try entries(documentID: documentID).first { $0.id == id }
    }

    func removeAll(documentID: UUID) throws {
        let folder = try directory(for: documentID)
        if FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    private func prune(documentID: UUID) throws {
        let all = try entries(documentID: documentID)
        let folder = try directory(for: documentID)
        var total = 0
        for (index, entry) in all.enumerated() {
            let size = ((try? folder.appendingPathComponent("\(String(format: "%012d", entry.revisionAfter))-\(entry.id.uuidString).json")
                .resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
            total += size
            if index >= Self.maximumEntriesPerDocument || total > Self.maximumDocumentBytes {
                try? FileManager.default.removeItem(at: folder.appendingPathComponent("\(String(format: "%012d", entry.revisionAfter))-\(entry.id.uuidString).json"))
            }
        }
    }

    /// Restores the snapshot captured BEFORE `entryID` as a new forward
    /// revision. Flushes live ink through `NotesSession` before calling, and
    /// verifies every restored resource's checksum before committing.
    @discardableResult
    func restore(entryID: UUID, documentID: UUID, expectedCurrentRevision: Int,
                 store: NotesStore, session: NotesSession? = nil) async throws -> NoteDocument {
        guard let entry = try entry(id: entryID, documentID: documentID) else { throw NoteError.notFound }
        if let session {
            try await session.flushForExternalAccess(documentID: documentID, store: store)
        }
        let current = try await store.document(documentID)
        guard current.deletedAt == nil, current.revision == expectedCurrentRevision else { throw NoteError.conflict }
        let target = entry.before
        let edits = try NotesChangeLocator.restoreEdits(from: current, to: target)
        guard !edits.isEmpty else { return current }
        var draft = current
        for edit in edits { try edit.apply(to: &draft) }
        try draft.validate()
        for resourceID in draft.resourceIDs {
            _ = try await NotesAttachmentIntegrity.verifiedResourceURL(resourceID, store: store)
        }
        let restored = try await store.apply(.init(
            documentID: documentID, expectedRevision: current.revision,
            title: IDELanguageRunText.t("恢复到修订 \(target.revision)", "Restore revision \(target.revision)"),
            edits: edits))
        _ = try? await record(documentID: documentID, before: current, after: restored,
                              title: IDELanguageRunText.t("恢复到修订 \(target.revision)", "Restore revision \(target.revision)"),
                              author: .restore)
        return restored
    }
}
#endif
