// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import UniformTypeIdentifiers
import FloeWorkbench

/// A Space original contains the editable document and the exact bytes it uses.
/// Do not archive the whole Media directory: previous exports, caches and the
/// local edit journal can include assets removed from the current document.
@MainActor enum PortableMediaOriginal {
    /// Revision probes often observe the exact same committed file. Keep only
    /// validated metadata, never project bytes, decoded layers or user assets.
    private struct Probe: Sendable {
        let file: PersonalPreviewFile
        let kind: PersonalContentKind
        let revision: UInt64
    }
    private static var probes: [UUID: Probe] = [:]
    /// A last brush stroke or inspector edit can still be queued when Done
    /// is tapped. Do not publish the preceding on-disk revision in its place.
    static func flush(record: PersonalContentRecord, directory: URL) async throws {
        let root = PersonalMediaFactory.mediaRoot(directory: directory)
        if let session = try MediaV2Session.existingForAudioObservation(id: record.id, root: root) {
            await session.submissionTail?.value
            if let reason = session.unappliedImageWarpReason {
                throw MediaPreparedCoreError.conflict(reason)
            }
            guard !session.canvasLayoutInProgress, session.compoundEditorRoute == nil else {
                throw PersonalFileActionError.busy
            }
        }
        try Task.checkCancellation()
        try MediaV2Session.requireIdleForDeletion(id: record.id)
    }

    static func revision(record: PersonalContentRecord, directory: URL) async throws -> UInt64 {
        try await flush(record: record, directory: directory)
        let cached = probes[record.id]
        let probe = try await personalPreviewOffMain {
            if let cached, cached.kind == record.kind, cached.file.root == directory.standardizedFileURL,
               (try? cached.file.validate()) != nil { return cached }
            let original = try local(record, directory: directory)
            return Probe(file: original.file, kind: record.kind, revision: UInt64(original.project.revision))
        }
        if probes.count >= 32, probes[record.id] == nil { probes.removeAll(keepingCapacity: true) }
        probes[record.id] = probe
        return probe.revision
    }

    static func export(record: PersonalContentRecord, directory: URL, to output: URL,
                       sourceID: UUID, expectedRevision: String) async throws -> [PortableWorkArchive.Asset] {
        try await flush(record: record, directory: directory)
        return try await personalPreviewOffMain {
            let original = try local(record, directory: directory)
            guard String(original.project.revision) == expectedRevision else { throw PersonalContentError.changedDocument }
            let project = try rebound(original.project, id: sourceID, portable: true)
            let files = try assets(project, from: directory.appendingPathComponent("Media", isDirectory: true), to: output)
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            encoder.outputFormatting = [.sortedKeys]
            let bytes = try encoder.encode(project)
            guard bytes.count <= MediaProjectStore.Limits().maximumDocumentBytes else {
                throw PersonalContentPreviewError.tooLarge
            }
            try bytes.write(to: output.appendingPathComponent("Media.json"), options: .withoutOverwriting)
            try original.file.validate()
            return files
        }
    }

    static func restore(kind: PersonalContentKind, sourceID: UUID, input: URL,
                        id: UUID, directory: URL) async throws {
        // PersonalContentLibrary still owns an unpublished, private staging
        // directory here. Never create a store at an archive-supplied path.
        let root = directory.appendingPathComponent("Media", isDirectory: true)
        let project = try await personalPreviewOffMain {
            let source = try read(root: input, file: input.appendingPathComponent("Media.json"), kind: kind, id: sourceID)
            guard source.project.ownerKind == "portable", source.project.ownerID == nil,
                  source.project.taskWorkspacePath == nil, source.project.environmentID == nil else {
                throw PersonalContentError.invalidProject
            }
            let result = try rebound(source.project, id: id, portable: false)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
            for asset in try assets(result, from: input, to: root) {
                let hash = try asset.source.copy(to: root.appendingPathComponent(asset.path)) { try Task.checkCancellation() }
                guard hash == asset.sha256 else { throw PersonalContentError.invalidProject }
            }
            try source.file.validate()
            return result
        }
        try Task.checkCancellation()
        let store = MediaProjectStore(directory: root.appendingPathComponent("Projects"))
        try await store.save(project)
        try await PersonalMediaFactory.verify(kind: kind, id: id, directory: directory)
    }

    private nonisolated static func local(_ record: PersonalContentRecord, directory: URL) throws
        -> (project: MediaProject, file: PersonalPreviewFile) {
        let file = directory.appendingPathComponent("Media/Projects")
            .appendingPathComponent(MediaProjectStore.projectFileName(id: record.id))
        let value = try read(root: directory, file: file, kind: record.kind, id: record.id)
        guard value.project.ownerKind == "files", value.project.ownerID == record.id else {
            throw PersonalContentError.changedDocument
        }
        return value
    }

    private nonisolated static func read(root: URL, file: URL, kind: PersonalContentKind, id: UUID) throws
        -> (project: MediaProject, file: PersonalPreviewFile) {
        let source = try PersonalPreviewFile(root: root, url: file, maximumBytes: MediaProjectStore.Limits().maximumDocumentBytes)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let project = try decoder.decode(MediaProject.self, from: source.data())
        guard [.drawing, .image, .video].contains(kind), project.id == id,
              project.schemaVersion <= MediaProject.currentSchemaVersion, project.prepared != nil,
              project.kind == (kind == .video ? .video : .image), project.revision >= 0,
              project.revision < Int64.max, let canvas = project.canvas else { throw PersonalContentError.invalidProject }
        try MediaCanvasLayout.validate(canvas)
        try MediaPreparedIntegrity.validateEnvelope(project)
        return (project, source)
    }

    private nonisolated static func rebound(_ project: MediaProject, id: UUID, portable: Bool) throws -> MediaProject {
        guard var prepared = project.prepared else { throw PersonalContentError.invalidProject }
        var result = project
        result.id = id
        result.ownerID = portable ? nil : id
        result.ownerKind = portable ? "portable" : "files"
        // PersonalContentLibrary moves its staging directory on publication.
        // MediaV2Session receives the actual root from the resolved Space record.
        result.taskWorkspacePath = nil
        result.environmentID = nil
        result.parentProjectID = nil
        result.recoveryWarnings = []
        result.undoHistory = []
        result.redoHistory = []
        result.preparedJournal = MediaPreparedJournal()
        let original = prepared
        prepared.id = id
        for trackIndex in prepared.trackGraph.tracks.indices {
            for clipIndex in prepared.trackGraph.tracks[trackIndex].clips.indices {
                guard var compound = prepared.trackGraph.tracks[trackIndex].clips[clipIndex].compound else { continue }
                // The compound's saved source may precede a relink. Resolve it
                // against the same revision and preserve the original proxy fence.
                let anchor = compound.anchorClipID
                var source = try MediaPreparedCompounds.source(clipID: anchor, in: original)
                let valid = try MediaPreparedCompounds.isProxyCurrent(clipID: anchor, in: original)
                source.id = id
                compound.source = source
                if valid {
                    let previous = compound.proxy.sourceSHA256
                    let hash = try MediaPreparedCompounds.sourceSignature(source)
                    if compound.proxy.settingsIdentity.hasSuffix(":" + previous) {
                        compound.proxy.settingsIdentity = String(compound.proxy.settingsIdentity.dropLast(previous.count)) + hash
                    }
                    compound.proxy.sourceSHA256 = hash
                } else { compound.needsRender = true }
                prepared.trackGraph.tracks[trackIndex].clips[clipIndex].compound = compound
            }
        }
        result.prepared = prepared
        try MediaPreparedIntegrity.validateEnvelope(result)
        return result
    }

    /// Apply the same type boundary as the native media picker. A file
    /// advertising a playlist extension is not accepted as a movie.
    private nonisolated static func accepts(_ asset: MediaAssetReference) -> Bool {
        let suffix = (asset.relativePath as NSString).pathExtension.lowercased()
        if asset.kind == .image && ["psd", "ora"].contains(suffix) { return true }
        guard let type = UTType(filenameExtension: suffix) else { return false }
        switch asset.kind {
        case .image: return type.conforms(to: .image)
        case .audio: return type.conforms(to: .audio)
        case .video: return type.conforms(to: .video) || type.conforms(to: .movie)
        }
    }

    private nonisolated static func assets(_ project: MediaProject, from root: URL, to output: URL) throws -> [PortableWorkArchive.Asset] {
        let files = FileManager.default
        try files.createDirectory(at: output.appendingPathComponent("Assets"), withIntermediateDirectories: false)
        var remaining = Int64(PortableWorkArchive.limit)
        var assets: [PortableWorkArchive.Asset] = []
        var uniquePaths = Set<String>()
        var copied: [String: (size: Int64, hash: String)] = [:]
        for asset in MediaPreparedAssets.retainedAssets(in: project) {
            try Task.checkCancellation()
            let path = asset.relativePath
            // Ordinary imports are Assets/<name>. Compound proxies have a
            // dedicated subdirectory. Refuse links, external and hidden files.
            let components = path.split(separator: "/", omittingEmptySubsequences: false)
            guard accepts(asset), (2...3).contains(components.count), components.first == "Assets",
                  !asset.originalName.contains("/"), !asset.originalName.contains("\0"),
                  components.allSatisfy({ !$0.isEmpty && !$0.hasPrefix(".") && $0.utf8.count <= 255 }),
                  path.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "\\:"))) == nil,
                  let size = asset.byteCount, size > 0, let digest = asset.contentHash?.lowercased() else {
                throw PersonalContentError.invalidProject
            }
            if let previous = copied[path] {
                guard previous.size == size, previous.hash == digest else { throw PersonalContentError.invalidProject }
                continue
            }
            guard uniquePaths.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted
            else { throw PersonalContentError.invalidProject }
            guard size <= remaining, assets.count < PortableWorkArchive.maximumEntries else { throw PersonalContentPreviewError.tooLarge }
            let source = try PersonalPreviewFile(root: root, url: root.appendingPathComponent(path), maximumBytes: Int(size))
            let target = output.appendingPathComponent(path)
            guard source.identity.size == size, !files.fileExists(atPath: target.path) else {
                throw PersonalContentError.invalidProject
            }
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            assets.append(.init(path: path, source: source, sha256: digest))
            remaining -= size
            copied[path] = (size, digest)
        }
        return assets
    }
}
#endif
