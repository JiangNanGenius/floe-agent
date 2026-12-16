// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Combine
import FloeTools
import FloeWorkspace
import FloeDiagramCore
import FloeDiagramIntegration
import FloeDiagramExchange
import FloeElectronicsCore

/// A file on disk is always self-contained. Local bindings only preserve editor continuity.
nonisolated enum ProfessionalFormat: String, CaseIterable, Sendable {
    case electronics = "floeeda", geography = "floegis", diagram = "floemap"
    case building = "floebuilding", portable = "floework"

    init?(path: String) { self.init(rawValue: (path as NSString).pathExtension.lowercased()) }
    var kind: PersonalContentKind? {
        switch self {
        case .electronics: .electronics
        case .geography: .geography
        case .diagram: .diagram
        case .building: .building
        case .portable: nil
        }
    }
    static func output(_ kind: PersonalContentKind) -> Self {
        switch kind {
        case .electronics: .electronics
        case .geography: .geography
        case .diagram: .diagram
        default: .portable
        }
    }
}

extension PersonalContentService {
    func importWorkspaceDiagram(_ data: Data, folders: [String] = []) async throws -> PersonalContentRecord {
        let source = try DiagramExchange.importData(data, format: .floemap)
        guard source.issues.isEmpty else { throw PersonalContentError.invalidProject }
        try source.document.validate()
        return try await library().create(kind: .diagram, title: source.document.title, in: folders) { directory, id in
            var document = source.document
            document.id = id
            let assets = try FileDiagramAssets(directory: directory.appendingPathComponent("Assets"))
            for asset in document.assets {
                guard let bytes = source.assets[asset.id] else { throw PersonalContentError.invalidProject }
                try await assets.importAsset(asset, data: bytes)
            }
            try await FileDiagramRepository(directory: directory.appendingPathComponent("Diagram")).create(document)
        }
    }

    /// An editor may normalize input while opening. Persist only a later edit,
    /// retaining the source identity rather than publishing the editor's private ID.
    func projectSnapshot(_ record: PersonalContentRecord, original: Data? = nil) async throws -> (data: Data, revision: UInt64) {
        let source = try await library().resolve(record.id)
        guard source.record.kind == record.kind else { throw PersonalContentError.changedDocument }
        switch record.kind {
        case .electronics:
            let store = try EDAProjectStore(root: source.url.appendingPathComponent("Electronics"), projectID: record.id, readOnly: true)
            var project = try await store.load().project
            let revision = project.revision
            if let original {
                let base = try EDAExchange.decodeProject(original)
                guard base.revision < UInt64.max else { throw PersonalContentError.invalidProject }
                project.id = base.id
                project.createdAt = base.createdAt
                project.revision = max(revision, base.revision + 1)
            }
            guard let data = try EDAExchange.export(project, format: .project).files.first?.data else { throw PersonalContentError.invalidProject }
            return (data, revision)
        case .diagram:
            let repository = try FileDiagramRepository(directory: source.url.appendingPathComponent("Diagram"))
            var document = try await repository.load(record.id)
            guard let revision = UInt64(exactly: document.revision) else { throw PersonalContentError.invalidProject }
            if let original { document.id = try DiagramExchange.importData(original, format: .floemap).document.id }
            let assets = try FileDiagramAssets(directory: source.url.appendingPathComponent("Assets"))
            let output = try await DiagramExchange.export(document, format: .floemap, assets: assets)
            guard output.issues.isEmpty, try await repository.load(record.id).revision == document.revision else {
                throw PersonalContentError.changedDocument
            }
            return (output.data, revision)
        case .geography:
            let saved = try GISProjectOriginal.read(id: record.id, directory: source.url, maximumBytes: 64 << 20)
            return (try GISProjectOriginal.projectData(saved), saved.document.revision)
        default: throw PersonalContentError.invalidProject
        }
    }
}

@MainActor struct WorkspaceProfessionalProject {
    struct Binding: Codable, Sendable {
        let recordID: UUID
        let digest: String
        let revision: String
        let sourceID: UUID
    }
    let record: PersonalContentRecord
    let request: WorkspaceFileDeletionRequest
    private let binding: Binding
    private let key: String

    private static let limit = 64 << 20
    private static func storageKey(_ scope: WorkspaceFileActionScope, path: String) -> String {
        "workspace.studio.v1." + scope.workspaceID.uuidString + "." + previewHash(Data(path.utf8))
    }
    private static func remember(_ binding: Binding, key: String) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(binding), forKey: key)
    }
    private static func service(_ center: WorkspaceCenter, scope: WorkspaceFileActionScope, path: String) throws -> WorkspaceFileService {
        try scope.validate(center)
        guard let service = center.fileService, !center.isCloudWorkspacePath(path), !center.isNetworkWorkspacePath(path),
              !WorkspaceFileRouter.isWorkspaceStudioPath(path),
              !path.split(separator: "/").dropLast().contains(where: {
                  ["floecad","floeproject","floebuilding"].contains((String($0) as NSString).pathExtension.lowercased())
              }) else { throw WorkspaceFileDeletionError.external }
        let url = try service.guardResolver.resolve(path)
        guard url.standardizedFileURL == scope.root.appendingPathComponent(path).standardizedFileURL,
              url.path.hasPrefix(scope.root.path + "/") else { throw WorkspaceFileDeletionError.external }
        return WorkspaceFileService(guard: service.guardResolver.withWriteLimit(limit), mutationGuard: service.mutationGuard)
    }

    static func create(_ record: PersonalContentRecord, name: String, parent: String,
                       scope: WorkspaceFileActionScope, center: WorkspaceCenter, bindOriginal: Bool = true) async throws -> String {
        let format = ProfessionalFormat.output(record.kind)
        let path = try destination(name: name, parent: parent, format: format)
        let key = storageKey(scope, path: path)
        let binding: Binding
        if format == .portable {
            binding = try await publish(record, sourceID: record.id, path: path, scope: scope, center: center, expected: nil)
        } else {
            let snapshot = try await PersonalContentService.shared.projectSnapshot(record)
            let service = try service(center, scope: scope, path: path)
            let result = try service.createBinaryFile(path, data: snapshot.data)
            binding = Binding(recordID: record.id, digest: result.sha256, revision: String(snapshot.revision), sourceID: record.id)
        }
        if bindOriginal { try remember(binding, key: key) }
        return path
    }

    private static func publish(_ record: PersonalContentRecord, sourceID: UUID, path: String, scope: WorkspaceFileActionScope,
                                center: WorkspaceCenter, expected: WorkspaceFileMetadata?) async throws -> Binding {
        let stage = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: stage) }
        let file = stage.appendingPathComponent("Project.floework")
        let revision = try await PortableWorkOriginal.export(record, sourceID: sourceID, target: file)
        let service = try service(center, scope: scope, path: path)
        let token = CancellationToken()
        let observation = center.$currentWorkspace.dropFirst().sink { _ in token.cancel() }
        defer { observation.cancel() }
        let result = try await personalPreviewOffMain {
            try service.importUserFile(from: file, to: path, expectedSHA256: nil, replacing: expected, cancellation: token)
        }
        return Binding(recordID: record.id, digest: result.sha256, revision: revision, sourceID: sourceID)
    }

    static func destination(name: String, parent: String, format: ProfessionalFormat) throws -> String {
        var stem = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if ProfessionalFormat(path: stem) == format { stem = (stem as NSString).deletingPathExtension }
        guard !stem.isEmpty, !stem.hasPrefix("."), stem.utf8.count <= 200,
              stem.rangeOfCharacter(from: .controlCharacters.union(CharacterSet(charactersIn: "/\\:"))) == nil
        else { throw PersonalContentError.invalidName }
        return (parent.isEmpty ? "" : parent + "/") + stem + "." + format.rawValue
    }

    static func preflight(name: String, parent: String, format: ProfessionalFormat, scope: WorkspaceFileActionScope,
                          center: WorkspaceCenter) throws {
        let path = try destination(name: name, parent: parent, format: format)
        let service = try service(center, scope: scope, path: path)
        let url = try service.guardResolver.resolve(path)
        try service.guardResolver.assertWritable(url)
        guard !FileManager.default.fileExists(atPath: url.path) else { throw CocoaError(.fileWriteFileExists) }
    }

    private static func bytes(_ request: WorkspaceFileDeletionRequest, limit: Int) async throws -> Data {
        try await personalPreviewOffMain {
            try PersonalPreviewFile(root: request.scope.root, url: request.resolvedURL, maximumBytes: limit)
                .data(expectedSHA256: request.metadata.sha256)
        }
    }

    static func open(_ path: String, center: WorkspaceCenter, scope: WorkspaceFileActionScope) async throws -> Self {
        guard let format = ProfessionalFormat(path: path) else { throw PersonalContentError.invalidProject }
        _ = try service(center, scope: scope, path: path)
        let request = try await WorkspaceFileDeletion.prepare(path: path, scope: scope, center: center)
        guard request.isDirectory == (format == .building) else { throw PersonalContentError.invalidProject }
        let key = storageKey(scope, path: path)
        let library = try await PersonalContentService.shared.library()
        try scope.validate(center)
        if let saved = UserDefaults.standard.data(forKey: key),
           let binding = try? JSONDecoder().decode(Binding.self, from: saved), binding.digest == request.metadata.sha256,
           let existing = try? await library.resolve(binding.recordID).record,
           format.kind == nil || format.kind == existing.kind {
            try scope.validate(center)
            return Self(record: existing, request: request, binding: binding, key: key)
        }
        let record: PersonalContentRecord
        let binding: Binding
        if format == .portable {
            let stage = try PortableWorkArchive.staging()
            defer { try? FileManager.default.removeItem(at: stage) }
            let file = stage.appendingPathComponent("Import.floework")
            try await personalPreviewOffMain {
                let reader = try PersonalPreviewFile(root: scope.root, url: request.resolvedURL,
                                                     maximumBytes: PortableWorkArchive.limit + (128 << 20))
                guard try reader.copy(to: file, checkCancellation: { try Task.checkCancellation() }) == request.metadata.sha256
                else { throw PersonalContentError.changedDocument }
            }
            try scope.validate(center)
            let restored = try await PortableWorkOriginal.restore(file: file)
            record = restored.0
            binding = Binding(recordID: record.id, digest: request.metadata.sha256,
                              revision: try await PortableWorkOriginal.revision(record), sourceID: restored.1)
        } else {
            if format == .building {
                record = try await PersonalContentService.shared.importBuilding(request.resolvedURL, folders: [])
            } else {
                let data = try await bytes(request, limit: limit)
                if format == .diagram {
                    record = try await PersonalContentService.shared.importWorkspaceDiagram(data)
                } else {
                    let directory = try PortableWorkArchive.staging()
                    defer { try? FileManager.default.removeItem(at: directory) }
                    let file = directory.appendingPathComponent(request.name)
                    try data.write(to: file, options: .withoutOverwriting)
                    record = try await PersonalContentService.shared.importFile(file, folders: [])
                }
            }
            let revision: UInt64 = format == .building ? 0 : try await PersonalContentService.shared.projectSnapshot(record).revision
            binding = Binding(recordID: record.id, digest: request.metadata.sha256, revision: String(revision), sourceID: record.id)
        }
        try scope.validate(center)
        try remember(binding, key: key)
        return Self(record: record, request: request, binding: binding, key: key)
    }

    func save(center: WorkspaceCenter) async throws {
        let format = ProfessionalFormat(path: request.relativePath)
        guard format != .building else { return }
        if format == .portable {
            try request.scope.validate(center)
            guard try await PortableWorkOriginal.revision(record) != binding.revision else { return }
            let updated = try await Self.publish(record, sourceID: binding.sourceID, path: request.relativePath,
                                                 scope: request.scope, center: center, expected: request.metadata)
            try Self.remember(updated, key: key)
            return
        }
        let original = try await Self.bytes(request, limit: Self.limit)
        let snapshot = try await PersonalContentService.shared.projectSnapshot(record, original: original)
        guard String(snapshot.revision) != binding.revision else { return }
        let service = try Self.service(center, scope: request.scope, path: request.relativePath)
        let result = try service.createBinaryFile(request.relativePath, data: snapshot.data, overwrite: true, replacing: request.metadata)
        try Self.remember(Binding(recordID: record.id, digest: result.sha256, revision: String(snapshot.revision), sourceID: binding.sourceID), key: key)
    }
}
#endif
