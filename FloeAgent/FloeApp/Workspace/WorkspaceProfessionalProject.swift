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
            let embedded = try original.map { try EDAExchange.decodeEnvelope($0).assets } ?? []
            let payload = try await ElectronicsProjectSnapshot.embeddedAssets(for: project, extraEmbedded: embedded)
            guard let data = try EDAExchange.export(project, format: .project, assets: payload.assets).files.first?.data else {
                throw PersonalContentError.invalidProject
            }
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

@MainActor final class WorkspaceProfessionalProject {
    struct Binding: Codable, Sendable {
        let recordID: UUID
        let digest: String
        let revision: String
        let sourceID: UUID
    }
    let record: PersonalContentRecord
    private(set) var request: WorkspaceFileDeletionRequest
    private(set) var binding: Binding
    private var key: String
    private var remote: StudioRemoteFile?
    var isRemote: Bool { remote != nil }
    var openedWithConflict: Bool { request.metadata.sha256 != binding.digest }
    private(set) var recoveredChanges = false
    private(set) var saving = false

    private init(record: PersonalContentRecord, request: WorkspaceFileDeletionRequest, binding: Binding,
                 key: String, remote: StudioRemoteFile? = nil) {
        self.record = record
        self.request = request
        self.binding = binding
        self.key = key
        self.remote = remote
    }

    // Index only known bindings. The original v1 values remain valid for an
    // upgrade, even before their first open in this version.
    private static func index(_ scope: WorkspaceFileActionScope) -> String {
        "workspace.studio.paths." + scope.workspaceID.uuidString
    }
    static func track(_ path: String, scope: WorkspaceFileActionScope) {
        let key = index(scope)
        var paths = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !paths.contains(path) else { return }
        paths.append(path)
        UserDefaults.standard.set(paths, forKey: key)
    }
    static func forget(_ path: String, scope: WorkspaceFileActionScope) {
        let defaults = UserDefaults.standard
        let index = index(scope)
        var paths = Set(defaults.stringArray(forKey: index) ?? [])
        for old in paths.filter({ $0 == path || $0.hasPrefix(path + "/") }).union([path]) {
            defaults.removeObject(forKey: storageKey(scope, path: old))
            paths.remove(old)
        }
        defaults.set(Array(paths), forKey: index)
    }

    static func moved(from: String, to: String, scope: WorkspaceFileActionScope) {
        let defaults = UserDefaults.standard
        let index = index(scope)
        var paths = Set(defaults.stringArray(forKey: index) ?? [])
        let affected = paths.filter { $0 == from || $0.hasPrefix(from + "/") }.union([from])
        for old in affected {
            let new = to + old.dropFirst(from.count)
            let source = storageKey(scope, path: old)
            let target = storageKey(scope, path: new)
            guard source != target else { continue }
            let value = defaults.data(forKey: source)
            defaults.removeObject(forKey: source)
            defaults.set(value, forKey: target)
            paths.remove(old)
            if value != nil { paths.insert(new) }
        }
        defaults.set(Array(paths), forKey: index)
    }

    func relocate(to path: String) {
        let old = request
        request = WorkspaceFileDeletionRequest(scope: old.scope, relativePath: path, metadata: old.metadata,
                                              resolvedURL: old.scope.root.appendingPathComponent(path))
        key = Self.storageKey(old.scope, path: path)
    }

    private static let limit = 64 << 20
    private static func storageKey(_ scope: WorkspaceFileActionScope, path: String) -> String {
        "workspace.studio.v1." + scope.workspaceID.uuidString + "." + previewHash(Data(path.utf8))
    }
    static func previewRecord(_ scope: WorkspaceFileActionScope, path: String) async -> PersonalContentRecord? {
        guard let data = UserDefaults.standard.data(forKey: storageKey(scope, path: path)),
              let link = try? JSONDecoder().decode(Binding.self, from: data) else { return nil }
        do {
            try await personalPreviewOffMain {
                let file = try PersonalPreviewFile(root: scope.root, url: scope.root.appendingPathComponent(path), maximumBytes: 64 << 20)
                try file.verifyHash(link.digest)
            }
            return try await PersonalContentService.shared.library().resolve(link.recordID).record
        } catch { return nil }
    }

    private static func pending(_ key: String) -> Binding? {
        guard let data = UserDefaults.standard.data(forKey: key + ".upload") else { return nil }
        return try? JSONDecoder().decode(Binding.self, from: data)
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
        if bindOriginal { try remember(binding, key: key); track(path, scope: scope) }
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

    static func open(_ path: String, center: WorkspaceCenter, scope: WorkspaceFileActionScope,
                     reloadOriginal: Bool = false) async throws -> WorkspaceProfessionalProject {
        guard let format = ProfessionalFormat(path: path) else { throw PersonalContentError.invalidProject }
        let remote: StudioRemoteFile?
        let request: WorkspaceFileDeletionRequest
        var key = storageKey(scope, path: path)
        if center.isNetworkWorkspacePath(path) || center.isCloudWorkspacePath(path) {
            guard format != .building else { throw WorkspaceFileDeletionError.external }
            let file = try await center.studioRead(path, scope: scope)
            guard file.version != nil else { throw StudioSyncError.copyRequired }
            remote = file
            request = remoteRequest(scope, path: path, file: file)
            key += "." + file.mountID.uuidString
            if let sent = pending(key), sent.digest == file.digest,
               let active = center.studioSessions[path]?.project, active.key == key, active.record.id == sent.recordID {
                guard !active.saving else { throw PersonalFileActionError.busy }
                return active
            }
            if let sent = pending(key), sent.digest == file.digest {
                try remember(sent, key: key)
                UserDefaults.standard.removeObject(forKey: key + ".upload")
            }
        } else {
            remote = nil
            _ = try service(center, scope: scope, path: path)
            request = try await WorkspaceFileDeletion.prepare(path: path, scope: scope, center: center)
            guard request.isDirectory == (format == .building) else { throw PersonalContentError.invalidProject }
            track(path, scope: scope)
        }
        let library = try await PersonalContentService.shared.library()
        try scope.validate(center)
        if let saved = UserDefaults.standard.data(forKey: key),
           let binding = try? JSONDecoder().decode(Binding.self, from: saved),
           let existing = try? await library.resolve(binding.recordID).record,
           format.kind == nil || format.kind == existing.kind {
            try scope.validate(center)
            let previous = Self(record: existing, request: request, binding: binding, key: key, remote: remote)
            if !reloadOriginal || !previous.openedWithConflict {
                // The previous writer may have been interrupted, or a bound
                // assistant may have committed after this workspace closed.
                // If both sides changed, keep the old identity for comparison.
                let revision = try? await previous.revision()
                try scope.validate(center)
                previous.recoveredChanges = revision != nil && revision != binding.revision
                if !previous.openedWithConflict || previous.recoveredChanges || revision == nil || pending(key) != nil {
                    return previous
                }
            }
        }
        let record: PersonalContentRecord
        let binding: Binding
        if format == .portable {
            let stage = try PortableWorkArchive.staging()
            defer { try? FileManager.default.removeItem(at: stage) }
            let file = stage.appendingPathComponent("Import.floework")
            try await personalPreviewOffMain {
                if let remote { try remote.data.write(to: file, options: .withoutOverwriting); return }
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
                let data: Data
                if let remote { data = remote.data } else { data = try await bytes(request, limit: limit) }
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
        if remote != nil { UserDefaults.standard.removeObject(forKey: key + ".upload") }
        return Self(record: record, request: request, binding: binding, key: key, remote: remote)
    }

    private static func remoteRequest(_ scope: WorkspaceFileActionScope, path: String, file: StudioRemoteFile) -> WorkspaceFileDeletionRequest {
        let meta = WorkspaceFileMetadata(relativePath: path, size: Int64(file.data.count), mtime: 0, uti: "",
                                         sha256: file.digest, isSymlink: false, isDirectory: false)
        return WorkspaceFileDeletionRequest(scope: scope, relativePath: path, metadata: meta,
                                            resolvedURL: scope.root.appendingPathComponent(path))
    }

    static func importCopy(_ path: String, scope: WorkspaceFileActionScope, center: WorkspaceCenter) async throws -> PersonalContentRecord {
        let file = try await center.studioRead(path, scope: scope)
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let temp = root.appendingPathComponent((path as NSString).lastPathComponent)
        try file.data.write(to: temp, options: .withoutOverwriting)
        try scope.validate(center)
        switch ProfessionalFormat(path: path) {
        case .portable: return try await PortableWorkOriginal.restore(file: temp).0
        case .diagram: return try await PersonalContentService.shared.importWorkspaceDiagram(file.data)
        case .electronics, .geography: return try await PersonalContentService.shared.importFile(temp, folders: [])
        default: throw PersonalContentError.invalidProject
        }
    }

    /// Capture a detached, checked snapshot for explicit export or comparison.
    /// No share sheet receives a live mutable working directory.
    func snapshotCopy(center: WorkspaceCenter) async throws -> URL {
        let original = request
        try original.scope.validate(center)
        let folder = try PortableWorkArchive.staging()
        do {
            let file = folder.appendingPathComponent(original.name)
            if ProfessionalFormat(path: original.name) == .portable {
                _ = try await PortableWorkOriginal.export(record, sourceID: binding.sourceID, target: file)
            } else {
                let data = try await PersonalContentService.shared.projectSnapshot(record).data
                try await personalPreviewOffMain { try data.write(to: file, options: .withoutOverwriting) }
            }
            try original.scope.validate(center)
            try Task.checkCancellation()
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func inspect(center: WorkspaceCenter) async throws -> String {
        try request.scope.validate(center)
        try await PersonalContentService.shared.verify(record)
        if record.kind == .electronics {
            let original: Data
            if let remote { original = remote.data }
            else { original = try await Self.bytes(request, limit: Self.limit) }
            let envelope = try EDAExchange.decodeEnvelope(original)
            let report = await ElectronicsProjectSnapshot.inspect(project: envelope.project, embedded: envelope.assets)
            try request.scope.validate(center)
            return IDELanguageRunText.t("三维模型 · 已嵌入 \(report.embeddedCount) / \(report.referencedCount)，缺少 \(report.missingCount)",
                                        "3D models · \(report.embeddedCount) of \(report.referencedCount) embedded, \(report.missingCount) missing")
        }
        let file = try await snapshotCopy(center: center)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw PersonalContentError.invalidProject }
        return IDELanguageRunText.t("工程可读取，已核验导出 · ", "Project readable, export checked · ") + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
    }

    func revision() async throws -> String {
        switch ProfessionalFormat(path: request.relativePath) {
        case .building: return "0"
        case .portable: return try await PortableWorkOriginal.revision(record)
        case .electronics, .geography, .diagram:
            let root = try await PersonalContentService.shared.library().resolve(record.id).url
            let id = record.id
            switch record.kind {
            case .electronics:
                let store = try EDAProjectStore(root: root.appendingPathComponent("Electronics"), projectID: id, readOnly: true)
                return String(try await store.load().project.revision)
            case .diagram:
                let store = try FileDiagramRepository(directory: root.appendingPathComponent("Diagram"))
                return String(try await store.load(id).revision)
            case .geography:
                return try await personalPreviewOffMain {
                    String(try GISProjectOriginal.read(id: id, directory: root, maximumBytes: 64 << 20).document.revision)
                }
            default: throw PersonalContentError.invalidProject
            }
        case nil: throw PersonalContentError.invalidProject
        }
    }

    func save(center: WorkspaceCenter) async throws {
        guard !saving else { throw PersonalFileActionError.busy }
        guard !openedWithConflict else { throw StudioSyncError.conflict }
        saving = true
        defer { saving = false }
        let path = request.relativePath, scope = request.scope
        guard let format = ProfessionalFormat(path: path), format != .building else { return }
        try scope.validate(center)
        let current = try await PersonalContentService.shared.library().resolve(record.id).record
        guard current.kind == record.kind else { throw PersonalContentError.changedDocument }
        let updated: Binding
        if var remote {
            if let sent = Self.pending(key), sent.recordID == current.id {
                let live = try await center.studioRead(path, scope: scope)
                guard live.mountID == remote.mountID else { throw StudioSyncError.conflict }
                if live.digest == sent.digest {
                    try Self.remember(sent, key: key)
                    binding = sent
                    remote = live
                    self.remote = live
                    request = Self.remoteRequest(scope, path: path, file: live)
                } else if live.digest != remote.digest || live.version != remote.version {
                    throw StudioSyncError.conflict
                }
                UserDefaults.standard.removeObject(forKey: key + ".upload")
            }
            let data: Data, revision: String
            if format == .portable {
                guard try await PortableWorkOriginal.revision(current) != binding.revision else { return }
                let root = try PortableWorkArchive.staging()
                defer { try? FileManager.default.removeItem(at: root) }
                let file = root.appendingPathComponent("Project.floework")
                revision = try await PortableWorkOriginal.export(current, sourceID: binding.sourceID, target: file)
                data = try await personalPreviewOffMain { try PersonalPreviewFile(root: root, url: file, maximumBytes: 32 << 20).data() }
            } else {
                guard try await self.revision() != binding.revision else { return }
                let snapshot = try await PersonalContentService.shared.projectSnapshot(current, original: remote.data)
                revision = String(snapshot.revision)
                guard revision != binding.revision else { return }
                data = snapshot.data
            }
            try scope.validate(center)
            let sent = Binding(recordID: current.id, digest: previewHash(data), revision: revision, sourceID: binding.sourceID)
            try Self.remember(sent, key: key + ".upload")
            let verified = try await center.studioReplace(path, scope: scope, previous: remote, data: data)
            self.remote = verified
            request = Self.remoteRequest(scope, path: path, file: verified)
            updated = Binding(recordID: current.id, digest: verified.digest, revision: revision, sourceID: binding.sourceID)
        } else {
            let before = try await WorkspaceFileDeletion.prepare(path: path, scope: scope, center: center)
            guard before.metadata.sha256 == binding.digest, before.resolvedURL == request.resolvedURL else { throw StudioSyncError.conflict }
            if format == .portable {
                guard try await PortableWorkOriginal.revision(current) != binding.revision else { return }
                try? await personalPreviewOffMain { try StudioProjectHistory.capture(before, owner: current.id) }
                updated = try await Self.publish(current, sourceID: binding.sourceID, path: path,
                                                 scope: scope, center: center, expected: before.metadata)
            } else {
                guard try await revision() != binding.revision else { return }
                let original = try await Self.bytes(before, limit: Self.limit)
                let snapshot = try await PersonalContentService.shared.projectSnapshot(current, original: original)
                guard String(snapshot.revision) != binding.revision else { return }
                try? await personalPreviewOffMain { try StudioProjectHistory.capture(before, owner: current.id) }
                let service = try Self.service(center, scope: scope, path: path)
                let result = try service.createBinaryFile(path, data: snapshot.data, overwrite: true, replacing: before.metadata)
                updated = Binding(recordID: current.id, digest: result.sha256, revision: String(snapshot.revision), sourceID: binding.sourceID)
            }
            let after = try await WorkspaceFileDeletion.prepare(path: path, scope: scope, center: center)
            guard after.metadata.sha256 == updated.digest else { throw StudioSyncError.conflict }
            request = after
        }
        try scope.validate(center)
        try Self.remember(updated, key: key)
        binding = updated
        if isRemote { UserDefaults.standard.removeObject(forKey: key + ".upload") }
    }
}
#endif
