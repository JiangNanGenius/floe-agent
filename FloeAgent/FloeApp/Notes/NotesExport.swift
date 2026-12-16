// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import UIKit
import SwiftUI
import PencilKit
import FloeNotes

import FloeCore
@MainActor enum NotesExport {
    /// A delivered export. `lease` keeps the scratch directory alive while a
    /// consumer (share sheet) holds the URL; the consumer releases it on
    /// dismissal/completion.
    struct Artifact: Identifiable {
        let id = UUID()
        let url: URL
        var lease: ScratchLeaseToken? = nil
    }

    /// Pages are read and drawn one at a time. Cancelled/failed exports never
    /// expose a partial PDF. `pages` selects a subset (e.g. the current page);
    /// nil exports the whole document.
    static func pdf(document: NoteDocument, pages selectedPages: [NotePage]? = nil,
                    store: NotesStore, progress: (Int, Int) -> Void) async throws -> Artifact {
        guard document.kind == .notebook else { throw NoteError.invalidOperation(FloeL10n.l("notes.notes_export.export_the_office_pdf_from_the")) }
        try document.validate()
        // Owned scratch; a successful export is handed to the share sheet
        // with a lease that keeps it alive until the sheet is dismissed.
        let folder = try FloeScratch.makeDirectory(purpose: "notes")
        let lease = await StorageCleanupLeaseCenter.shared.acquireToken(path: folder.path)
        var success = false
        defer {
            if !success {
                try? FileManager.default.removeItem(at: folder)
                lease?.release()
            }
        }
        let temporary = folder.appendingPathComponent(".partial.pdf")
        guard let context = CGContext(temporary as CFURL, mediaBox: nil, [kCGPDFContextTitle: document.title] as CFDictionary) else {
            throw NoteError.invalidOperation(FloeL10n.l("notes.notes_export.could_not_create_the_pdf_check"))
        }
        var closed = false
        defer { if !closed { context.closePDF() } }
        let pages = selectedPages ?? document.pages
        guard !pages.isEmpty else { throw NoteError.invalidOperation(FloeL10n.l("notes.notes_export.no_pages_to_export")) }
        for (index, page) in pages.enumerated() {
            try Task.checkCancellation()
            let pageRole = IDELanguageRunText.t("第 \(index + 1) 页", "Page \(index + 1)")
            for resourceID in [page.backgroundResourceID, page.drawingResourceID].compactMap({ $0 })
                + page.elements.filter({ $0.kind == .image }).compactMap(\.resourceID) {
                _ = try await NotesAttachmentIntegrity.verifiedResourceURL(resourceID, role: pageRole, store: store)
            }
            let sourcePDF: CGPDFDocument?
            let sourcePage: CGPDFPage?
            let background: UIImage?
            if let index = page.pdfPageIndex, let resource = page.backgroundResourceID {
                let source = try await NotesAttachmentIntegrity.verifiedResourceURL(resource, role: pageRole, store: store)
                sourcePDF = CGPDFDocument(source as CFURL)
                guard let pdfPage = sourcePDF?.page(at: index + 1) else { throw NoteError.resourceUnavailable }
                sourcePage = pdfPage; background = nil
            } else {
                sourcePDF = nil; sourcePage = nil
                background = (try await NoteFileImporter.background(page: page, store: store)).flatMap { UIImage(data: $0) }
            }
            let images = try await NoteFileImporter.elementImages(page: page, store: store).compactMapValues { UIImage(data: $0) }
            let drawing: PKDrawing?
            if let id = page.drawingResourceID {
                let url = try await NotesAttachmentIntegrity.verifiedResourceURL(id, role: pageRole, store: store)
                let data = try await Task.detached { try Data(contentsOf: url) }.value
                drawing = try PKDrawing(data: data)
            } else { drawing = nil }
            try Task.checkCancellation()
            autoreleasepool {
                var box = CGRect(x: 0, y: 0, width: page.width, height: page.height)
                let boxData = Data(bytes: &box, count: MemoryLayout<CGRect>.size)
                context.beginPDFPage([kCGPDFContextMediaBox: boxData] as CFDictionary)
                context.saveGState()
                context.translateBy(x: 0, y: page.height); context.scaleBy(x: 1, y: -1)
                UIGraphicsPushContext(context)
                let drawPDF: (() -> Void)? = sourcePage.map { pdfPage in
                    return {
                        context.saveGState()
                        context.translateBy(x: 0, y: page.height); context.scaleBy(x: 1, y: -1)
                        context.concatenate(pdfPage.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
                        context.drawPDFPage(pdfPage)
                        context.restoreGState()
                    }
                }
                NotePageRenderer.draw(page, background: background, images: images, backgroundDrawing: drawPDF, textSources: document.textSources ?? [:])
                // Bound ink rasterization independently of page size; text remains PDF text.
                let scale = min(2, 4096 / max(page.width, page.height))
                drawing?.image(from: box, scale: scale).draw(in: box)
                UIGraphicsPopContext()
                context.restoreGState(); context.endPDFPage()
            }
            progress(index + 1, pages.count)
            await Task.yield()
        }
        context.closePDF(); closed = true
        try Task.checkCancellation()
        guard let pdf = CGPDFDocument(temporary as CFURL), pdf.numberOfPages == pages.count,
              (try temporary.resourceValues(forKeys: [.fileSizeKey])).fileSize ?? 0 > 0 else {
            throw NoteError.invalidDocument(FloeL10n.l("notes.notes_export.the_exported_pdf_could_not_be"))
        }
        var stem = fileName(document.title)
        if let firstPage = pages.first,
           let pageIndex = document.pages.firstIndex(where: { $0.id == firstPage.id }) {
            stem += pages.count == 1 ? "-p\(pageIndex + 1)" : "-p\(pageIndex + 1)-p\(pageIndex + pages.count)"
        }
        let final = folder.appendingPathComponent(stem).appendingPathExtension("pdf")
        try FileManager.default.moveItem(at: temporary, to: final)
        success = true
        return Artifact(url: final, lease: lease)
    }

    static func outline(document: NoteDocument) async throws -> Artifact {
        guard document.kind == .mindMap else { throw NoteError.invalidOperation(FloeL10n.l("notes.notes_agent_tools.this_content_is_not_a_mind")) }
        try document.validate()
        let children = Dictionary(grouping: document.nodes, by: \.parentID)
        var lines = ["# \(document.title)", ""]
        var stack = (children[nil] ?? []).map { ($0, 0) }
        while let (node, depth) = stack.popLast() {
            let indent = String(repeating: "  ", count: depth)
            lines.append(indent + "- " + node.title.replacingOccurrences(of: "\n", with: " "))
            if !node.note.isEmpty { lines.append(indent + "  " + node.note.replacingOccurrences(of: "\n", with: "\n" + indent + "  ")) }
            stack.append(contentsOf: (children[node.id] ?? []).sorted { $0.order < $1.order }.reversed().map { ($0, depth + 1) })
        }
        let folder = try FloeScratch.makeDirectory(purpose: "notes")
        let url = folder.appendingPathComponent(fileName(document.title)).appendingPathExtension("md")
        try Data(lines.joined(separator: "\n").utf8).write(to: url, options: .atomic)
        let lease = await StorageCleanupLeaseCenter.shared.acquireToken(path: folder.path)
        return Artifact(url: url, lease: lease)
    }

    static func fileName(_ name: String) -> String {
        let safe = name.components(separatedBy: CharacterSet(charactersIn: "/\\:\n\r\0")).joined(separator: "-")
        return String((safe.isEmpty ? FloeL10n.l("notes.notes_root_view.notes") : safe).prefix(100))
    }
}
struct NotesShareSheet: UIViewControllerRepresentable {
    let url: URL
    /// Scratch lease transferred from the export; released when the share
    /// interaction completes so cleanup can never reclaim a file the sheet
    /// (or the app it hands the file to) may still be reading.
    var lease: ScratchLeaseToken? = nil
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        controller.completionWithItemsHandler = { _, _, _, _ in
            lease?.release()
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
#endif
