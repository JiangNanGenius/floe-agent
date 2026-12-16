// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCanvasCore
import FloeCanvasIntegration
import FloeMusicCore
import FloeLaTeXCore
import FloeGameCore
import FloeCAD
import FloePrintCore
import FloeBuildingProject

/// Export saved content only. Conversation history, task grants, runtime files,
/// caches and the private Space manifest never become part of an IDE document.
@MainActor enum PortableWorkOriginal {
    typealias Header = PortableWorkArchive.Header

    private struct GameInfo: Codable { let engine: GameEngineID? }
    private static var documentDigests: [UUID: (file: PersonalPreviewFile, sha256: String)] = [:]

    static func revision(_ record: PersonalContentRecord) async throws -> String {
        let location = try await PersonalContentService.shared.library().resolve(record.id)
        guard location.record.kind == record.kind else { throw PersonalContentError.changedDocument }
        let directory = location.url, id = record.id
        switch record.kind {
        case .image, .drawing, .video:
            return String(try await PortableMediaOriginal.revision(record: record, directory: directory))
        case .chemistry, .biology, .meeting:
            return try await PortableScienceOriginal.revision(record: record, directory: directory)
        case .canvas:
            return String(try await FileCanvasRepository(root: directory.appendingPathComponent("Canvas")).load(canvasID: id).revision)
        case .game:
            return try await SpaceGameOriginal.portableRevision(id: id, directory: directory)
        case .building:
            return try BuildingProjectSpaceOriginal.verify(spaceRecordID: id, title: record.title, directory: directory).generationID
        case .latex:
            return String(try await LaTeXProjectStore(root: directory.appendingPathComponent("LaTeX")).manifest().revision)
        case .music:
            let root = directory.appendingPathComponent("Music")
            let music = try await NativeMusicRepository(root: root).load(projectID: .init(rawValue: id.uuidString.lowercased()))
            let dj = try await personalPreviewOffMain { try digestIfPresent("dj-session.json", root: root) }
            return String(music.revision) + dj
        case .cad2D, .cad3D, .printing, .manufacturing:
            let cad = await FloeCADDocument.storedIdentity(at: directory.appendingPathComponent("Document.floecad"))
            let disk = PrintProjectDisk(root: directory.appendingPathComponent("Printing"))
            let printRevision = try await disk.hasManifest() ? String(try await disk.load().revision) : "-"
            let setup = try await personalPreviewOffMain {
                try ManufacturingSessions.portableSetupRevision(in: directory)
            }
            return (cad?.contentSHA256 ?? "-") + ":" + printRevision + setup
        case .document:
            let url = try await PersonalContentService.shared.originalFile(id)
            let cached = documentDigests[id]
            let result = try await personalPreviewOffMain {
                let file = try PersonalPreviewFile(root: directory, url: url, maximumBytes: PortableWorkArchive.limit)
                if let cached, cached.file.url == file.url, cached.file.identity == file.identity { return cached }
                return (file: file, sha256: try file.sha256())
            }
            if documentDigests.count >= 32, cached == nil { documentDigests.removeAll(keepingCapacity: true) }
            documentDigests[id] = result
            return result.sha256
        default: throw PersonalContentError.invalidProject
        }
    }

    private nonisolated static func digestIfPresent(_ path: String, root: URL) throws -> String {
        let url = root.appendingPathComponent(path)
        guard FileManager.default.fileExists(atPath: url.path) else { return "-" }
        return try PersonalPreviewFile(root: root, url: url, maximumBytes: PortableWorkArchive.limit).sha256()
    }

    static func export(_ record: PersonalContentRecord, sourceID: UUID, target: URL) async throws -> String {
        let library = try await PersonalContentService.shared.library()
        let location = try await library.resolve(record.id)
        guard location.record.kind == record.kind else { throw PersonalContentError.changedDocument }
        let record = location.record
        let before = try await revision(record)
        let directory = location.url
        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        let output = folder.appendingPathComponent("Content", isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let id = record.id
        var kind = record.kind
        var assets: [PortableWorkArchive.Asset] = []
        switch kind {
        case .image, .drawing, .video:
            assets = try await PortableMediaOriginal.export(record: record, directory: directory, to: output,
                                                            sourceID: sourceID, expectedRevision: before)
        case .chemistry, .biology, .meeting:
            try await PortableScienceOriginal.export(record: record, directory: directory, to: output)
        case .canvas:
            var document = try await FileCanvasRepository(root: directory.appendingPathComponent("Canvas")).load(canvasID: id)
            guard String(document.revision) == before else { throw PersonalContentError.changedDocument }
            document.id = sourceID
            try CanvasDocumentEditEngine.validateStoredIDs(document)
            assets = try await personalPreviewOffMain { [document] in
                try JSONEncoder().encode(document).write(to: output.appendingPathComponent("Canvas.json"))
                return try canvasAssets(from: directory, to: output)
            }
        case .building:
            _ = try BuildingProjectSpaceOriginal.exportPublishedPortable(directory: directory, to: output.appendingPathComponent("Project.floebuilding"))
        case .document:
            let file = try await PersonalContentService.shared.originalFile(id)
            let source = try PersonalPreviewFile(root: directory, url: file, maximumBytes: PortableWorkArchive.limit)
            assets = [.init(path: file.lastPathComponent, source: source, sha256: before)]
        case .cad2D, .cad3D, .printing, .manufacturing:
            try await PersonalLibraryFileActions.prepareCADCopy(record, from: directory, to: output, title: record.title, id: sourceID)
            if kind != .cad2D { kind = .cad3D }
        case .music:
            assets = try await exportMusic(record, directory: directory, output: output, sourceID: sourceID, expected: before)
        case .game:
            let saved = try await SpaceGameOriginal.read(id: id, directory: directory)
            let repository = try FileGameProjectRepository(directory: saved.paths.history)
            _ = try await repository.export(id, owner: .space(recordID: id), expectedRevision: saved.project.revision,
                                            to: output.appendingPathComponent("Files"))
            try JSONEncoder().encode(GameInfo(engine: saved.project.engine)).write(to: output.appendingPathComponent("Game.json"))
        case .latex:
            let store = try LaTeXProjectStore(root: directory.appendingPathComponent("LaTeX"))
            let snapshot = try await store.snapshot()
            do {
                guard String(snapshot.manifest.revision) == before else { throw PersonalContentError.changedDocument }
                try await personalPreviewOffMain {
                    try JSONEncoder().encode(snapshot.manifest).write(to: output.appendingPathComponent("LaTeX.json"))
                    try LaTeXProjectArchive.export(snapshot, to: output.appendingPathComponent("Sources.zip"))
                }
                try await store.releaseSnapshot(snapshot)
            } catch { try? await store.releaseSnapshot(snapshot); throw error }
        default: throw PersonalContentError.invalidProject
        }
        let header = Header(schema: 1, kind: kind, sourceID: sourceID, contentID: id, title: record.title)
        let candidate = folder.appendingPathComponent("Candidate.floework")
        try await personalPreviewOffMain { [assets] in
            try PortableWorkArchive.pack(header, folder: folder, target: candidate, assets: assets)
        }
        let after = try await revision(record)
        let current = try await library.resolve(id)
        guard current.url == directory, current.record.title == record.title, current.record.kind == record.kind
        else { throw PersonalContentError.changedDocument }
        return try PortableWorkArchive.publish(candidate, to: target, expected: before, current: after)
    }

    /// Only the explicit Space picker can supply this external file URL.
    static func importSelection(_ url: URL, folders: [String]) async throws -> PersonalContentRecord {
        let stage = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: stage) }
        let file = stage.appendingPathComponent("Picked")
        let format = ProfessionalFormat(path: url.lastPathComponent)
        guard format == .portable || format == .diagram else { throw PersonalContentError.invalidProject }
        try await personalPreviewOffMain {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            var error: NSError?
            var result: Result<String, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &error) { source in
                result = Result {
                    let root = source.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
                    let selected = root.appendingPathComponent(source.lastPathComponent)
                    return try PersonalPreviewFile(root: root, url: selected,
                        maximumBytes: format == .diagram ? 64 << 20 : PortableWorkArchive.limit + (128 << 20))
                        .copy(to: file) { try Task.checkCancellation() }
                }
            }
            if let error { throw error }
            guard let result else { throw PersonalContentError.invalidProject }
            _ = try result.get()
        }
        if format == .diagram {
            return try await PersonalContentService.shared.importWorkspaceDiagram(Data(contentsOf: file), folders: folders)
        }
        return try await restore(file: file, folders: folders).0
    }

    static func restore(file: URL, folders: [String] = []) async throws -> (PersonalContentRecord, UUID) {
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let header = try await personalPreviewOffMain { try PortableWorkArchive.unpack(file, to: root) }
        let input = root.appendingPathComponent("Content", isDirectory: true)
        let library = try await PersonalContentService.shared.library()
        let record = try await library.create(kind: header.kind, title: header.title, in: folders) { directory, id in
            try await restore(header, input: input, directory: directory, id: id)
        }
        try await PersonalContentService.shared.verify(record)
        return (record, header.sourceID)
    }

    private static func restore(_ header: Header, input: URL, directory: URL, id: UUID) async throws {
        let sourceID = header.sourceID
        switch header.kind {
        case .image, .drawing, .video:
            try await PortableMediaOriginal.restore(kind: header.kind, sourceID: sourceID, input: input, id: id, directory: directory)
        case .chemistry, .biology, .meeting:
            try await PortableScienceOriginal.restore(kind: header.kind, sourceID: header.contentID, input: input, id: id, directory: directory)
        case .canvas:
            var document = try decode(CanvasSnapshot.self, "Canvas.json", root: input)
            guard document.schemaVersion == CanvasSnapshot.currentSchemaVersion, document.id == sourceID,
                  document.pages.contains(where: { $0.id == document.selectedPageID }) else { throw PersonalContentError.invalidProject }
            try CanvasDocumentEditEngine.validateStoredIDs(document)
            document.id = id
            try await personalPreviewOffMain {
                for asset in try canvasAssets(from: input, to: directory) {
                    let target = directory.appendingPathComponent(asset.path)
                    guard !FileManager.default.fileExists(atPath: target.path),
                          try asset.source.copy(to: target, checkCancellation: { try Task.checkCancellation() }) == asset.sha256
                    else { throw PersonalContentError.invalidProject }
                }
            }
            try await FileCanvasRepository(root: directory.appendingPathComponent("Canvas")).create(canvasID: id, snapshot: document, requestID: UUID())
        case .building:
            _ = try BuildingProjectSpaceOriginal.importPortable(spaceRecordID: id, title: header.title,
                                                                from: input.appendingPathComponent("Project.floebuilding"), directory: directory)
        case .document:
            let files = try FileManager.default.contentsOfDirectory(atPath: input.path)
            guard files.count == 1, let name = files.first, !name.hasPrefix(".") else { throw PersonalContentError.invalidProject }
            let original = directory.appendingPathComponent("Original")
            try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
            let file = input.appendingPathComponent(name)
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw PersonalContentError.invalidProject }
            try FileManager.default.copyItem(at: file, to: original.appendingPathComponent(name))
        case .cad2D, .cad3D:
            let source = PersonalContentRecord(id: sourceID, kind: header.kind, title: header.title, createdAt: Date(),
                                               modifiedAt: Date(), folders: [], relativePath: "")
            try await PersonalLibraryFileActions.prepareCADCopy(source, from: input, to: directory, title: header.title, id: id)
        case .music:
            try await restoreMusic(input: input, directory: directory, id: id, sourceID: sourceID)
        case .game:
            let info = try decode(GameInfo.self, "Game.json", root: input)
            try await GameProjectLibraryRecord.create(id: id, title: header.title, engine: info.engine, directory: directory)
            let saved = try await SpaceGameOriginal.read(id: id, directory: directory)
            try await SpaceGameOriginal.restorePortableFiles(from: input.appendingPathComponent("Files"),
                                                            id: id, paths: saved.paths, expectedRevision: saved.project.revision)
        case .latex:
            let manifest = try decode(LaTeXProjectManifest.self, "LaTeX.json", root: input)
            let files = try LaTeXProjectArchive.inspect(input.appendingPathComponent("Sources.zip"))
            _ = try LaTeXProjectStore.create(root: directory.appendingPathComponent("LaTeX"), id: id, owner: .init(kind: .space, id: id),
                                             title: header.title, files: files, mainFile: manifest.mainFile, engine: manifest.engine)
        default: throw PersonalContentError.invalidProject
        }
    }

    private nonisolated static func decode<T: Decodable>(_ type: T.Type, _ name: String, root: URL) throws -> T {
        let bytes = try PersonalPreviewFile(root: root, url: root.appendingPathComponent(name), maximumBytes: 64 << 20).data()
        return try JSONDecoder().decode(type, from: bytes)
    }

    private nonisolated static func canvasAssets(from source: URL, to destination: URL) throws -> [PortableWorkArchive.Asset] {
        let root = source.appendingPathComponent("Assets")
        let target = destination.appendingPathComponent("Assets")
        let manager = FileManager.default
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        guard manager.fileExists(atPath: root.path) else { return [] }
        var assets: [PortableWorkArchive.Asset] = []
        for receipt in try manager.contentsOfDirectory(atPath: root.path) where receipt.hasSuffix(".locator.json") {
            try Task.checkCancellation()
            let locator = try decode(CanvasAssetLocator.self, receipt, root: root)
            let stem = locator.id.uuidString.lowercased()
            guard receipt == stem + ".locator.json", let path = locator.relativePath,
                  path.hasPrefix(stem + "."), path == (path as NSString).lastPathComponent,
                  let hash = locator.contentHash else { throw PersonalContentError.invalidProject }
            let file = try PersonalPreviewFile(root: root, url: root.appendingPathComponent(path), maximumBytes: PortableWorkArchive.limit)
            assets.append(.init(path: "Assets/" + path, source: file, sha256: hash))
            try JSONEncoder().encode(locator).write(to: target.appendingPathComponent(receipt), options: .withoutOverwriting)
        }
        return assets
    }

    private static func exportMusic(_ record: PersonalContentRecord, directory: URL, output: URL,
                                    sourceID: UUID, expected: String) async throws -> [PortableWorkArchive.Asset] {
        let root = directory.appendingPathComponent("Music")
        let store = try NativeMusicRepository(root: root)
        var music = try await store.load(projectID: .init(rawValue: record.id.uuidString.lowercased()))
        let originalID = music.id
        music.id = .init(rawValue: sourceID.uuidString.lowercased())
        return try await personalPreviewOffMain { [music] in
            try music.validate()
            var assets: [PortableWorkArchive.Asset] = []
            for (index, asset) in music.assets.enumerated() {
                try Task.checkCancellation()
                let url = try store.resolvedURL(for: asset)
                let file = try PersonalPreviewFile(root: root, url: url, maximumBytes: PortableWorkArchive.limit)
                assets.append(.init(path: "Asset-\(index)", source: file, sha256: asset.contentHash))
            }
            let dj = root.appendingPathComponent("dj-session.json")
            if FileManager.default.fileExists(atPath: dj.path) {
                let data = try PersonalPreviewFile(root: root, url: dj, maximumBytes: 64 << 20).data()
                guard String(music.revision) + previewHash(data) == expected else { throw PersonalContentError.changedDocument }
                let session = try MusicDJWorkspace.decodeSaved(data, projectID: originalID).session
                let workspace = try MusicDJWorkspace(projectID: music.id, revision: 1, session: session)
                try JSONEncoder().encode(workspace).write(to: output.appendingPathComponent("DJ.json"))
            } else if String(music.revision) + "-" != expected { throw PersonalContentError.changedDocument }
            try JSONEncoder().encode(music).write(to: output.appendingPathComponent("Music.json"))
            return assets
        }
    }

    private static func restoreMusic(input: URL, directory: URL, id: UUID, sourceID: UUID) async throws {
        let root = directory.appendingPathComponent("Music")
        let store = try NativeMusicRepository(root: root)
        var music = try decode(MusicDocument.self, "Music.json", root: input)
        let source = music.id
        guard source.rawValue == sourceID.uuidString.lowercased() else { throw PersonalContentError.invalidProject }
        music.id = .init(rawValue: id.uuidString.lowercased())
        music.revision = 0
        try music.validate()
        for (index, asset) in music.assets.enumerated() {
            let file = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.copyItem(at: input.appendingPathComponent("Asset-\(index)"), to: file)
            defer { try? FileManager.default.removeItem(at: file) }
            try await store.stageAssetFile(asset, source: file)
        }
        _ = try await store.save(document: music, expectedRevision: nil, fence: nil)
        let dj = input.appendingPathComponent("DJ.json")
        if FileManager.default.fileExists(atPath: dj.path) {
            let session = try MusicDJWorkspace.decodeSaved(PersonalPreviewFile(root: input, url: dj, maximumBytes: 64 << 20).data(), projectID: source).session
            _ = try store.saveDJWorkspace(.init(projectID: music.id, revision: 1, session: session), expectedSHA256: nil, expectedMusicRevision: music.revision)
        }
    }
}
#endif
