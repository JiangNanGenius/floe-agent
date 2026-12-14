// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import SwiftUI
import FloeCAD

struct PersonalCADSketchSource: Sendable {
    let record: PersonalContentRecord
    let directory: URL
    let native: CADLibrarySketchSource
}

enum PersonalCADSketchImportIssue: Error, LocalizedError {
    case saveSourceFirst
    var errorDescription: String? {
        IDELanguageRunText.t("请先保存二维项目，再导入草图。", "Save the 2D project before importing its sketch.")
    }
}

/// The same active library/usage authority as Files. A selection never opens,
/// closes, saves or changes another editor's live source session.
@MainActor enum PersonalCADSketchImport {
    static func projects(service: PersonalContentService = .shared) async throws -> [PersonalContentRecord] {
        let values = try await service.library().records()
        try Task.checkCancellation()
        return values.filter { $0.kind == .cad2D && !$0.needsRecovery && $0.deletedAt == nil }
    }

    static func load(projectID: UUID, service: PersonalContentService = .shared) async throws -> PersonalCADSketchSource {
        let library = try await service.library()
        let source = try await library.resolve(projectID)
        try require2D(source.record)
        let lease = try PersonalLibraryFileActions.acquireUse(id: projectID, directory: source.url, libraryRoot: library.root)
        defer { lease.release() }
        try PersonalCADSessions.requireSavedSketchSource(id: projectID, directory: source.url)
        let native = try await FloeCADDocument.readSketchLibrarySource(at: source.url.appendingPathComponent("Document.floecad"))
        try Task.checkCancellation()
        let current = try await library.resolve(projectID)
        try require2D(current.record)
        guard current.url == source.url else { throw CADSketchImportError.sourceChanged }
        try PersonalCADSessions.requireSavedSketchSource(id: projectID, directory: current.url,
            revision: native.revision, contentSHA256: native.contentSHA256)
        return PersonalCADSketchSource(record: current.record, directory: current.url, native: native)
    }

    static func promote(record: PersonalContentRecord, document: FloeCADDocument,
                        service: PersonalContentService = .shared) async throws -> PersonalContentRecord {
        try require2D(record)
        let library = try await service.library()
        let current = try await library.resolve(record.id)
        try require2D(current.record)
        guard !document.isClosed, !document.isReadOnly,
              current.url.appendingPathComponent("Document.floecad").standardizedFileURL == document.url.standardizedFileURL
        else { throw CADSketchImportError.sourceChanged }
        let lease = try PersonalLibraryFileActions.acquireUse(id: record.id, directory: current.url, libraryRoot: library.root)
        defer { lease.release() }
        try Task.checkCancellation()
        if document.hasUnsavedChanges {
            let result = await document.save()
            guard result.succeeded else { throw PersonalCADSketchImportIssue.saveSourceFirst }
        }
        let source = try await load(projectID: record.id, service: service)
        guard source.directory == current.url, !document.isClosed, !document.hasUnsavedChanges,
              source.native.revision == document.revision, source.native.contentSHA256 == document.contentSHA256 else {
            throw CADSketchImportError.sourceChanged
        }
        let title = String(source.record.title.prefix(40)) + " · 3D"
        return try await library.create(kind: .cad3D, title: title, in: source.record.folders) { directory, _ in
            try await FloeCADDocument.createModelCopy(from: source.native,
                at: directory.appendingPathComponent("Document.floecad"), name: title)
            let checked = try await load(projectID: record.id, service: service)
            guard checked.directory == source.directory, checked.native.revision == source.native.revision,
                  checked.native.contentSHA256 == source.native.contentSHA256 else { throw CADSketchImportError.sourceChanged }
            try Task.checkCancellation()
        }
    }

    static func append(_ source: PersonalCADSketchSource, sketchID: UUID,
                       to document: FloeCADDocument, context: CADSketchImportContext,
                       service: PersonalContentService = .shared) async throws -> CADSketchImportReceipt {
        let library = try await service.library()
        let current = try await library.resolve(source.record.id)
        try require2D(current.record)
        guard current.url == source.directory else { throw CADSketchImportError.sourceChanged }
        let lease = try PersonalLibraryFileActions.acquireUse(id: current.record.id, directory: current.url, libraryRoot: library.root)
        defer { lease.release() }
        try PersonalCADSessions.requireSavedSketchSource(id: current.record.id, directory: current.url)
        let verified = try await FloeCADDocument.readSketchLibrarySource(at: source.native.packageURL)
        guard verified.revision == source.native.revision,
              verified.contentSHA256 == source.native.contentSHA256,
              verified.schemaVersion == source.native.schemaVersion else { throw CADSketchImportError.sourceChanged }
        let latest = try await library.resolve(source.record.id)
        try require2D(latest.record)
        guard latest.url == source.directory else { throw CADSketchImportError.sourceChanged }
        try Task.checkCancellation()
        try PersonalCADSessions.requireSavedSketchSource(id: latest.record.id, directory: latest.url,
            revision: verified.revision, contentSHA256: verified.contentSHA256)
        // No await between the final live-owner check and native target CAS.
        return try document.appendLibrarySketch(verified, sketchID: sketchID, context: context)
    }

    private static func require2D(_ record: PersonalContentRecord) throws {
        try PersonalLibraryFileActions.requireAvailable(record.id)
        guard record.schemaVersion == 1, record.kind == .cad2D,
              !record.needsRecovery, record.deletedAt == nil else { throw PersonalContentError.invalidProject }
    }
}

@MainActor struct PersonalCADPromoteEntry: ViewModifier {
    let record: PersonalContentRecord
    let document: FloeCADDocument
    let onCreated: (PersonalContentRecord) -> Void
    @State private var confirming = false
    @State private var pending: Task<Void, Never>?
    @State private var failure: String?
    private var title: String { IDELanguageRunText.t("存为三维工程", "Save as 3D Project") }

    func body(content: Content) -> some View {
        content.toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { confirming = true } label: {
                    if pending != nil { ProgressView() }
                    else { Label(title, systemImage: "cube") }
                }
                .disabled(pending != nil || document.isReadOnly)
                .accessibilityLabel(title)
                .accessibilityIdentifier("cad.2d.create3D")
                .confirmationDialog(title, isPresented: $confirming, titleVisibility: .visible) {
                    Button(IDELanguageRunText.t("创建并打开", "Create and Open")) { create() }
                        .accessibilityIdentifier("cad.2d.confirm3D")
                } message: {
                    Text(IDELanguageRunText.t("保存当前图纸，在同一文件夹创建独立工程。草图、约束和尺寸可继续编辑。",
                                              "Save this drawing and create a separate project in the same folder. Sketches, constraints and dimensions stay editable."))
                }
            }
        }
        .alert(title, isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })) {
            Button(IDELanguageRunText.t("好", "OK"), role: .cancel) {}
        } message: { Text(failure ?? "") }
        .onDisappear { pending?.cancel(); pending = nil }
        .onChange(of: record.id) { _, _ in pending?.cancel(); pending = nil; failure = nil; confirming = false }
    }

    private func create() {
        guard pending == nil else { return }
        pending = Task { @MainActor in
            defer { if !Task.isCancelled { pending = nil } }
            do {
                let model = try await PersonalCADSketchImport.promote(record: record, document: document)
                guard !Task.isCancelled, !document.isClosed else { return }
                onCreated(model)
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
    }
}
#endif
