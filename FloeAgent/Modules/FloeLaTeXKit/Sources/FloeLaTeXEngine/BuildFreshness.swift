// SPDX-License-Identifier: MPL-2.0
import Foundation
import FloeLaTeXCore

/// Whether a saved PDF build still represents the exact source manifest on
/// screen. Revision equality alone is insufficient: the manifest fingerprint
/// and archived SourceManifest.json are verified before export/publication.
public enum LaTeXBuildFreshness: Equatable, Sendable {
    case current
    case unsavedChanges
    case noSuccessfulBuild
    case revisionMismatch(built: Int64, current: Int64)
    case fingerprintMismatch
    case missingArtifact

    public var isCurrent: Bool { self == .current }

    public func message(chinese: Bool) -> String {
        switch self {
        case .current:
            return chinese ? "PDF 与当前源码一致" : "PDF matches the current source"
        case .unsavedChanges:
            return chinese ? "有尚未保存的修改，请保存并重新排版" : "You have unsaved edits. Save and typeset again."
        case .noSuccessfulBuild:
            return chinese ? "尚未生成 PDF，请先排版" : "No PDF yet. Typeset the document first."
        case .revisionMismatch(let built, let current):
            return chinese ? "源码已更新（当前 r\(current)，PDF 为 r\(built)），请重新排版" : "Source changed (current r\(current), PDF r\(built)). Typeset again."
        case .fingerprintMismatch:
            return chinese ? "源码指纹与 PDF 构建不一致，请重新排版" : "Source fingerprint differs from this PDF build. Typeset again."
        case .missingArtifact:
            return chinese ? "找不到该次排版的 PDF 文件，请重新排版" : "The PDF file for this build is missing. Typeset again."
        }
    }

    public static func evaluate(record: LaTeXBuildRecord?, manifest: LaTeXProjectManifest?, dirty: Bool,
                                artifactExists: (LaTeXBuildRecord) -> Bool = { _ in true }) -> Self {
        guard let record, record.succeeded, let manifest else { return .noSuccessfulBuild }
        if dirty { return .unsavedChanges }
        guard record.projectID == manifest.id, record.revision == manifest.revision else {
            return .revisionMismatch(built: record.revision, current: manifest.revision)
        }
        guard let fingerprint = try? LaTeXDigest.hash(LaTeXDigest.encode(manifest)),
              fingerprint == record.fingerprint else { return .fingerprintMismatch }
        guard let relative = record.pdfRelativePath, !relative.isEmpty, artifactExists(record) else { return .missingArtifact }
        return .current
    }
}

public extension LaTeXBuildService {
    /// Verifies revision, cryptographic manifest fingerprint, archived
    /// SourceManifest.json and PDF bytes before returning a shareable URL.
    func verifiedPDFURL(for record: LaTeXBuildRecord, store: LaTeXProjectStore,
                        expectedRevision: Int64? = nil) async throws -> URL {
        let manifest = try await store.manifest()
        let target = expectedRevision ?? manifest.revision
        guard manifest.id == record.projectID, record.succeeded, record.revision == target else {
            throw LaTeXError.revisionConflict(expected: target, actual: manifest.revision)
        }
        let currentFingerprint = try LaTeXDigest.hash(LaTeXDigest.encode(manifest))
        guard record.fingerprint == currentFingerprint else {
            throw LaTeXError.changedFile(manifest.mainFile)
        }
        let buildRoot = try LaTeXPath.child("Builds/" + record.id.uuidString, root: store.root)
        let archivedURL = buildRoot.appendingPathComponent("SourceManifest.json")
        guard let size = try? archivedURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 16 * 1024 * 1024,
              let archivedData = try? Data(contentsOf: archivedURL),
              let archived = try? JSONDecoder().decode(LaTeXProjectManifest.self, from: archivedData),
              archived.id == manifest.id, archived.revision == record.revision,
              try LaTeXDigest.hash(LaTeXDigest.encode(archived)) == record.fingerprint else {
            throw LaTeXError.changedFile("SourceManifest.json")
        }
        guard let relative = record.pdfRelativePath, !relative.isEmpty else { throw LaTeXError.missingFile("PDF") }
        let pdf = try LaTeXPath.child(relative, root: buildRoot)
        let canonical = pdf.standardizedFileURL.resolvingSymlinksInPath()
        guard canonical.path.hasPrefix(buildRoot.standardizedFileURL.resolvingSymlinksInPath().path + "/") else {
            throw LaTeXError.invalidPath(relative)
        }
        let values = try canonical.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true,
              let bytes = values.fileSize, bytes > 5, bytes <= 256 * 1024 * 1024 else {
            throw LaTeXError.missingFile(relative)
        }
        let handle = try FileHandle(forReadingFrom: canonical)
        defer { try? handle.close() }
        guard try handle.read(upToCount: 5) == Data("%PDF-".utf8) else { throw LaTeXError.invalidOperation("Invalid PDF header.") }
        return canonical
    }
}
