// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeNotes
import FloeCore

/// Cross-page and cross-notebook references inside Notes.
/// References are value-only `NoteSourceReference` anchors stored on existing
/// `NoteElement.source` / `MindMapNode.source` fields, so older builds decode
/// them safely and no parallel link database is needed.
@MainActor enum NotesCrossPageReference {
    struct Target: Identifiable, Hashable, Sendable {
        let documentID: UUID
        let documentTitle: String
        let pageID: UUID?
        let pageIndex: Int?
        let nodeID: UUID?
        let elementID: UUID?
        let excerpt: String
        let revision: Int
        let kind: NoteDocument.Kind

        var id: String {
            "\(documentID.uuidString):\(pageID?.uuidString ?? ""):\(nodeID?.uuidString ?? ""):\(elementID?.uuidString ?? "")"
        }

        var source: NoteSourceReference {
            NoteSourceReference(space: .notes, documentID: documentID, revision: revision,
                                pageID: pageID, nodeID: nodeID)
        }

        var locationLabel: String {
            if let pageIndex {
                return IDELanguageRunText.t("第 \(pageIndex) 页", "Page \(pageIndex)")
            }
            if nodeID != nil {
                return IDELanguageRunText.t("思维导图主题", "Mind map topic")
            }
            return IDELanguageRunText.t("整篇文档", "Whole document")
        }
    }

    struct Backlink: Identifiable, Hashable, Sendable {
        let sourceDocumentID: UUID
        let sourceDocumentTitle: String
        let pageID: UUID?
        let pageIndex: Int?
        let elementID: UUID?
        let nodeID: UUID?
        let excerpt: String
        let revision: Int

        var id: String {
            "\(sourceDocumentID.uuidString):\(pageID?.uuidString ?? ""):\(elementID?.uuidString ?? ""):\(nodeID?.uuidString ?? "")"
        }

        var source: NoteSourceReference {
            NoteSourceReference(space: .notes, documentID: sourceDocumentID, revision: revision,
                                pageID: pageID, nodeID: nodeID)
        }

        var locationLabel: String {
            if let pageIndex {
                return IDELanguageRunText.t("第 \(pageIndex) 页", "Page \(pageIndex)")
            }
            return IDELanguageRunText.t("思维导图主题", "Mind map topic")
        }
    }

    enum Resolution: Equatable, Sendable {
        case exact(pageID: UUID?, elementID: UUID?, nodeID: UUID?, region: NoteRect?)
        /// Original page was removed; the referenced excerpt was found on a surviving page.
        case relocated(pageID: UUID, pageIndex: Int)
        /// Original page was removed and no excerpt survives; opens the document's first page honestly.
        case documentOnly(pageID: UUID?)
    }

    /// Lists referenceable targets across the library (excluding trash and the
    /// current page so a page cannot reference itself).
    static func targets(in documents: [NoteDocument], excludingDocumentID: UUID? = nil,
                        excludingPageID: UUID? = nil) -> [Target] {
        var result: [Target] = []
        for document in documents where document.deletedAt == nil {
            switch document.kind {
            case .notebook:
                for (index, page) in document.pages.enumerated() {
                    if document.id == excludingDocumentID, page.id == excludingPageID { continue }
                    let text = pageText(page, textSources: document.textSources ?? [:])
                    result.append(Target(
                        documentID: document.id, documentTitle: document.title,
                        pageID: page.id, pageIndex: index + 1, nodeID: nil, elementID: nil,
                        excerpt: excerpt(of: text, fallback: IDELanguageRunText.t("空白页", "Blank page")),
                        revision: document.revision, kind: .notebook))
                }
            case .mindMap:
                for node in document.nodes where node.parentID != nil {
                    let body = [node.title, node.note].filter { !$0.isEmpty }.joined(separator: " — ")
                    result.append(Target(
                        documentID: document.id, documentTitle: document.title,
                        pageID: nil, pageIndex: nil, nodeID: node.id, elementID: nil,
                        excerpt: excerpt(of: body, fallback: node.title),
                        revision: document.revision, kind: .mindMap))
                }
            case .office, .engineering:
                guard document.id != excludingDocumentID else { continue }
                result.append(Target(
                    documentID: document.id, documentTitle: document.title,
                    pageID: nil, pageIndex: nil, nodeID: nil, elementID: nil,
                    excerpt: excerpt(of: document.officeExtractedText ?? document.engineeringFileName ?? document.title,
                                     fallback: document.title),
                    revision: document.revision, kind: document.kind))
            }
        }
        return result
    }

    /// Finds every element, mind-map topic, attachment or linked-map entry
    /// across `documents` that cites `target`.
    static func backlinks(to target: Target, in documents: [NoteDocument]) -> [Backlink] {
        var result: [Backlink] = []
        for document in documents where document.deletedAt == nil {
            for (index, page) in document.pages.enumerated() {
                for element in page.elements {
                    guard let source = element.source, source.space == .notes,
                          source.documentID == target.documentID else { continue }
                    if let pageID = target.pageID, source.pageID != pageID { continue }
                    if let nodeID = target.nodeID, source.nodeID != nodeID { continue }
                    let text = element.textSourceID.flatMap { document.textSources?[$0.uuidString] } ?? element.text
                    result.append(Backlink(
                        sourceDocumentID: document.id, sourceDocumentTitle: document.title,
                        pageID: page.id, pageIndex: index + 1, elementID: element.id, nodeID: nil,
                        excerpt: excerpt(of: text, fallback: element.kind.rawValue), revision: document.revision))
                }
            }
            for node in document.nodes {
                if let source = node.source, source.space == .notes, source.documentID == target.documentID,
                   target.pageID == nil || source.pageID == target.pageID {
                    result.append(Backlink(
                        sourceDocumentID: document.id, sourceDocumentTitle: document.title,
                        pageID: nil, pageIndex: nil, elementID: nil, nodeID: node.id,
                        excerpt: excerpt(of: node.title, fallback: node.title), revision: document.revision))
                }
                for attachment in node.attachments ?? [] {
                    guard let source = attachment.source, source.space == .notes,
                          source.documentID == target.documentID,
                          target.pageID == nil || source.pageID == target.pageID else { continue }
                    result.append(Backlink(
                        sourceDocumentID: document.id, sourceDocumentTitle: document.title,
                        pageID: nil, pageIndex: nil, elementID: nil, nodeID: node.id,
                        excerpt: excerpt(of: attachment.fileName, fallback: attachment.fileName), revision: document.revision))
                }
            }
            for link in document.linkedMindMaps ?? [] where link.documentID == target.documentID {
                guard target.kind == .mindMap || target.pageID == nil || link.pageID == target.pageID else { continue }
                result.append(Backlink(
                    sourceDocumentID: document.id, sourceDocumentTitle: document.title,
                    pageID: nil, pageIndex: nil, elementID: nil, nodeID: nil,
                    excerpt: IDELanguageRunText.t("关联思维导图", "Linked mind map"), revision: document.revision))
            }
        }
        return result
    }

    /// Creates the undoable `.upsertElement` edit that places a visible,
    /// tappable reference block on `pageID` of `document`.
    static func insertEdit(for target: Target, on pageID: UUID, in document: NoteDocument) throws -> [NoteEdit] {
        guard let page = document.pages.first(where: { $0.id == pageID }) else { throw NoteError.notFound }
        let header: String
        if let pageIndex = target.pageIndex {
            header = IDELanguageRunText.t(
                "↗ 引用：《\(target.documentTitle)》第 \(pageIndex) 页",
                "↗ Reference: “\(target.documentTitle)”, p. \(pageIndex)")
        } else if target.nodeID != nil {
            header = IDELanguageRunText.t(
                "↗ 引用：《\(target.documentTitle)》主题",
                "↗ Reference: “\(target.documentTitle)” topic")
        } else {
            header = IDELanguageRunText.t("↗ 引用：《\(target.documentTitle)》", "↗ Reference: “\(target.documentTitle)”")
        }
        let body = target.excerpt.isEmpty ? header : "\(header)\n\(target.excerpt)"
        let occupied = page.elements.map(\.frame).sorted { $0.y < $1.y }
        var y = 60.0
        for frame in occupied where y < frame.y + frame.height + 12 {
            y = frame.y + frame.height + 12
        }
        let height = min(180.0, max(72.0, page.height - y - 24))
        let element = NoteElement(
            kind: .text,
            frame: NoteRect(x: 40, y: max(24, min(y, page.height - height - 16)),
                            width: max(120, page.width - 80), height: height),
            text: body, color: "#1565C0", fontSize: 18,
            source: target.source, isAIGenerated: false)
        return [.upsertElement(pageID: pageID, element: element)]
    }

    /// Resolves a stored reference against the live document. A deleted page
    /// never strands the user on an error when its content moved or the
    /// document still exists.
    static func resolve(_ source: NoteSourceReference, excerpt hint: String? = nil,
                        in document: NoteDocument) -> Resolution {
        guard source.space == .notes, source.documentID == document.id else {
            return .documentOnly(pageID: document.pages.first?.id)
        }
        if let pageID = source.pageID, document.pages.contains(where: { $0.id == pageID }) {
            return .exact(pageID: pageID, elementID: nil, nodeID: source.nodeID, region: source.region)
        }
        if let nodeID = source.nodeID, document.nodes.contains(where: { $0.id == nodeID }) {
            return .exact(pageID: nil, elementID: nil, nodeID: nodeID, region: nil)
        }
        // A tapped reference carries a localized heading and a text excerpt.
        // Search the original content, never the reference card itself.
        let raw = (hint ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let body = raw.hasPrefix("↗ ") ? String(raw.drop(while: { !$0.isNewline })) : raw
        let needle = body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if needle.count >= 6 {
            let prefix = String(needle.prefix(80))
            for (index, page) in document.pages.enumerated() {
                var content = page
                content.elements.removeAll { $0.source != nil }
                let text = pageText(content, textSources: document.textSources ?? [:])
                if text.split(whereSeparator: \.isWhitespace).joined(separator: " ").contains(prefix) {
                    return .relocated(pageID: page.id, pageIndex: index + 1)
                }
            }
        }
        return .documentOnly(pageID: document.pages.first?.id)
    }

    static func pageText(_ page: NotePage, textSources: [String: String]) -> String {
        let elements = page.elements.map { element -> String in
            if let id = element.textSourceID, let full = textSources[id.uuidString], let slice = element.textSlice {
                let lines = NotesMarkdownLayout.lines(full, width: element.frame.width,
                                                      fontSize: element.fontSize, color: .black)
                let end = min(lines.count, slice.start + slice.count)
                if slice.start < end { return lines[slice.start..<end].map(\.plainText).joined(separator: "\n") }
            }
            return element.text
        }.filter { !$0.isEmpty }
        if !elements.isEmpty { return elements.joined(separator: "\n") }
        return [page.extractedText, page.indexedVisualText].compactMap { $0 }.joined(separator: "\n")
    }

    private static func excerpt(of text: String, fallback: String, limit: Int = 140) -> String {
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
        let value = collapsed.isEmpty ? fallback : collapsed
        return value.count <= limit ? value : String(value.prefix(limit)) + "…"
    }
}
#endif
