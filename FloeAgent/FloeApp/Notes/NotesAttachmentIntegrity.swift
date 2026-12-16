// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CryptoKit
import Darwin
import FloeNotes
import FloeCore

/// Content-addressed attachment verification, audit and repair for Notes.
/// `NotesStore` names every CAS blob by its lowercase SHA-256; this service
/// streams the actual file back and proves its digest before a reader,
/// exporter, assistant stage or preview trusts those bytes.
enum NotesAttachmentIntegrity {
    enum Status: String, Codable, Sendable, Equatable {
        case verified
        case missing
        case digestMismatch
        case unreadable

        var title: String {
            switch self {
            case .verified: IDELanguageRunText.t("完整", "Verified")
            case .missing: IDELanguageRunText.t("文件缺失", "Missing file")
            case .digestMismatch: IDELanguageRunText.t("内容已损坏", "Content damaged")
            case .unreadable: IDELanguageRunText.t("无法读取", "Unreadable")
            }
        }
    }

    struct Item: Identifiable, Codable, Sendable, Equatable {
        let resourceID: UUID
        let role: String
        let expectedSHA256: String
        let actualBytes: Int64
        let status: Status
        var id: UUID { resourceID }
    }

    struct Report: Codable, Sendable, Equatable {
        let documentID: UUID
        let revision: Int
        let checkedAt: Date
        let items: [Item]

        var verifiedCount: Int { items.filter { $0.status == .verified }.count }
        var issues: [Item] { items.filter { $0.status != .verified } }
        var isIntact: Bool { issues.isEmpty }

        var summary: String {
            if items.isEmpty {
                return IDELanguageRunText.t("此文档没有二进制附件。", "This document has no binary attachments.")
            }
            if isIntact {
                return IDELanguageRunText.t("已验证全部 \(items.count) 个附件，内容完整。",
                                            "All \(items.count) attachments verified intact.")
            }
            return IDELanguageRunText.t("\(items.count) 个附件中有 \(issues.count) 个缺失或损坏。",
                                        "\(issues.count) of \(items.count) attachments are missing or damaged.")
        }
    }

    enum IntegrityError: LocalizedError {
        case damaged(resourceID: UUID, role: String)
        case sourceDoesNotMatch

        var errorDescription: String? {
            switch self {
            case .damaged(let id, let role):
                let label = role.isEmpty ? id.uuidString : role
                return IDELanguageRunText.t(
                    "“\(label)”的内容与保存时的校验值不一致，已停止读取或导出。请在文档菜单的“检查附件”中修复。",
                    "“\(label)” no longer matches its saved checksum, so reading or export stopped. Repair it from Check Attachments in the document menu.")
            case .sourceDoesNotMatch:
                return IDELanguageRunText.t(
                    "所选文件的校验值与原附件不一致，不能用于原样修复。如需替换内容，请使用“重新链接附件”。",
                    "The selected file's checksum does not match the original attachment. Use Relink Attachment to replace its content instead.")
            }
        }
    }

    /// Streams a file in bounded 1 MiB chunks so even a 512 MB video never
    /// loads whole into memory during an audit.
    static func digest(ofFileAt url: URL) async throws -> (sha256: String, byteCount: Int64) {
        let resolved = url.standardizedFileURL.resolvingSymlinksInPath()
        let values = try resolved.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw NoteError.resourceUnavailable }
        return try await Task.detached(priority: .userInitiated) {
            let handle = try FileHandle(forReadingFrom: resolved)
            defer { try? handle.close() }
            var hasher = SHA256()
            var total: Int64 = 0
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                total += Int64(chunk.count)
                hasher.update(data: chunk)
            }
            let hex = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            return (hex, total)
        }.value
    }

    /// The expected SHA-256 recorded by `NotesStore.importResource` (the CAS
    /// filename). Never trusts a model-supplied hash.
    static func expectedDigest(of resourceID: UUID, store: NotesStore) async throws -> String {
        let url = try await store.resourceURL(resourceID)
        return url.lastPathComponent.lowercased()
    }

    static func verify(resourceID: UUID, role: String = "", store: NotesStore) async throws -> Item {
        let url: URL
        do {
            url = try await store.resourceURL(resourceID)
        } catch {
            return Item(resourceID: resourceID, role: role, expectedSHA256: "",
                        actualBytes: 0, status: .missing)
        }
        let expected = url.lastPathComponent.lowercased()
        do {
            let actual = try await digest(ofFileAt: url)
            return Item(resourceID: resourceID, role: role, expectedSHA256: expected,
                        actualBytes: actual.byteCount,
                        status: actual.sha256 == expected ? .verified : .digestMismatch)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize.map(Int64.init) ?? 0
            return Item(resourceID: resourceID, role: role, expectedSHA256: expected,
                        actualBytes: size, status: .unreadable)
        }
    }

    /// Fails closed before any renderer, Office reader or workspace copy
    /// touches unverified bytes.
    static func verifiedResourceURL(_ id: UUID, role: String = "", store: NotesStore) async throws -> URL {
        let item = try await verify(resourceID: id, role: role, store: store)
        guard item.status == .verified else { throw IntegrityError.damaged(resourceID: id, role: role) }
        return try await store.resourceURL(id)
    }

    /// Audits every resource referenced by `document` (pages, ink, images,
    /// mind-map covers/attachments, Office/engineering originals and covers).
    static func audit(document: NoteDocument, store: NotesStore) async throws -> Report {
        var roles: [UUID: [String]] = [:]
        func register(_ id: UUID?, _ role: String) {
            guard let id else { return }
            roles[id, default: []].append(role)
        }
        for (index, page) in document.pages.enumerated() {
            let pageLabel = IDELanguageRunText.t("第 \(index + 1) 页", "Page \(index + 1)")
            register(page.backgroundResourceID, "\(pageLabel) · \(IDELanguageRunText.t("背景", "Background"))")
            register(page.drawingResourceID, "\(pageLabel) · \(IDELanguageRunText.t("手写笔迹", "Ink"))")
            for element in page.elements where element.kind == .image {
                register(element.resourceID, "\(pageLabel) · \(IDELanguageRunText.t("图片", "Image"))")
            }
        }
        for node in document.nodes {
            register(node.imageResourceID, "\(IDELanguageRunText.t("主题", "Topic"))「\(node.title)」 · \(IDELanguageRunText.t("图片", "Image"))")
            for attachment in node.attachments ?? [] {
                register(attachment.resourceID, "\(IDELanguageRunText.t("主题", "Topic"))「\(node.title)」 · \(attachment.fileName)")
            }
        }
        register(document.officeResourceID, IDELanguageRunText.t("Office 原件", "Office original"))
        register(document.engineeringResourceID, IDELanguageRunText.t("工程图纸原件", "Engineering original"))
        register(document.coverResourceID, IDELanguageRunText.t("自定义封面", "Custom cover"))
        register(document.matchingOfficePreviewResourceID, IDELanguageRunText.t("Office 封面预览", "Office cover preview"))

        var items: [Item] = []
        for (id, labels) in roles.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            try Task.checkCancellation()
            items.append(try await verify(resourceID: id, role: labels.joined(separator: "、"), store: store))
            await Task.yield()
        }
        return Report(documentID: document.id, revision: document.revision, checkedAt: Date(), items: items)
    }

    /// Restores the EXACT original bytes of a missing or damaged CAS blob from
    /// a user-authorized file (for example from a `.floenote` archive or a
    /// backup). The candidate must hash to the resource's recorded SHA-256;
    /// installation uses an atomic same-directory `rename` so readers never
    /// observe a partially written CAS file.
    @discardableResult
    static func restore(resourceID: UUID, from sourceURL: URL, store: NotesStore) async throws -> UUID {
        let access = sourceURL.startAccessingSecurityScopedResource()
        defer { if access { sourceURL.stopAccessingSecurityScopedResource() } }
        let candidate = try await digest(ofFileAt: sourceURL)
        let destination: URL
        let expected: String
        do {
            destination = try await store.resourceURL(resourceID)
            expected = destination.lastPathComponent.lowercased()
        } catch {
            throw IntegrityError.sourceDoesNotMatch
        }
        guard candidate.sha256 == expected else { throw IntegrityError.sourceDoesNotMatch }

        let directory = destination.deletingLastPathComponent()
        let directoryValues = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard directoryValues.isDirectory == true, directoryValues.isSymbolicLink != true else { throw NoteError.resourceUnavailable }
        let staged = directory.appendingPathComponent(".repair-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: staged) }
        try await Task.detached(priority: .userInitiated) {
            try FileManager.default.copyItem(at: sourceURL, to: staged)
        }.value
        let stagedDigest = try await digest(ofFileAt: staged)
        guard stagedDigest.sha256 == expected, stagedDigest.byteCount == candidate.byteCount else {
            throw IntegrityError.sourceDoesNotMatch
        }
        try Task.checkCancellation()
        if Darwin.rename(staged.path, destination.path) != 0 {
            throw NoteError.storageUnavailable(String(cString: strerror(errno)))
        }
        let readback = try await digest(ofFileAt: destination)
        guard readback.sha256 == expected else { throw IntegrityError.damaged(resourceID: resourceID, role: "") }
        return resourceID
    }

    /// Builds an undoable edit that points the damaged attachment/element/page
    /// at a newly imported verified replacement, preserving the item's caption
    /// and position. Used when the user intentionally relinks different bytes.
    static func relink(_ item: Item, to replacement: UUID, in document: NoteDocument) throws -> [NoteEdit] {
        try document.validate()
        for page in document.pages {
            if page.backgroundResourceID == item.resourceID {
                var updated = page; updated.backgroundResourceID = replacement; updated.pdfPageIndex = nil
                return [.updatePage(updated)]
            }
            if page.drawingResourceID == item.resourceID {
                return [.drawing(pageID: page.id, resourceID: replacement)]
            }
            if let element = page.elements.first(where: { $0.resourceID == item.resourceID }) {
                var updated = element; updated.resourceID = replacement
                return [.upsertElement(pageID: page.id, element: updated)]
            }
        }
        for node in document.nodes {
            if node.imageResourceID == item.resourceID {
                var updated = node; updated.imageResourceID = replacement
                return [.upsertNode(updated)]
            }
            if let index = node.attachments?.firstIndex(where: { $0.resourceID == item.resourceID }) {
                var updated = node
                updated.attachments?[index].resourceID = replacement
                if node.imageResourceID == item.resourceID { updated.imageResourceID = replacement }
                return [.upsertNode(updated)]
            }
        }
        if document.officeResourceID == item.resourceID, document.kind == .office {
            return [.replaceOfficeResource(replacement)]
        }
        throw NoteError.notFound
    }
}
#endif
