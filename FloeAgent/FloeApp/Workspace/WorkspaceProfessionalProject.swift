// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import UIKit
import Combine
import FloeTools
import FloeModels
import FloePersistence
import FloeWorkspace
import FloeDiagramCore
import FloeDiagramIntegration
import FloeDiagramExchange
import FloeElectronicsCore
import ZIPFoundation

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
    /// Set when the Space working copy exists but its saved revision cannot be
    /// verified. Never silently treated as clean or overwritten.
    private(set) var recoveryError: String?
    /// Result of the most recent automatic recovery-point attempt during save.
    private(set) var lastHistoryCapture: StudioHistoryCaptureStatus = .unchanged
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
            let key = storageKey(scope, path: old)
            if let data = defaults.data(forKey: key),
               let link = try? JSONDecoder().decode(Binding.self, from: data),
               defaults.string(forKey: ownerKey(link.recordID)) == scope.workspaceID.uuidString {
                defaults.removeObject(forKey: ownerKey(link.recordID))
            }
            defaults.removeObject(forKey: key)
            defaults.removeObject(forKey: key + ".upload")
            paths.remove(old)
        }
        defaults.set(Array(paths), forKey: index)
    }

    static func moved(from: String, to: String, scope: WorkspaceFileActionScope) {
        moved(from: from, to: to, workspaceID: scope.workspaceID, root: scope.root)
    }

    /// Updates the device-local path index only. The file service already
    /// committed the move under the original workspace's mutation lock.
    /// When `root` is supplied, v1 sub-projects inside a renamed parent folder
    /// that were never opened (and therefore never entered the path index) are
    /// discovered at their post-move URLs and re-keyed from their pre-move paths.
    static func moved(from: String, to: String, workspaceID: UUID, root: URL? = nil) {
        let defaults = UserDefaults.standard
        let index = "workspace.studio.paths." + workspaceID.uuidString
        var paths = Set(defaults.stringArray(forKey: index) ?? [])
        let affected = paths.filter { $0 == from || $0.hasPrefix(from + "/") }.union([from])
        for old in affected {
            let new = to + old.dropFirst(from.count)
            migrateBinding(workspaceID: workspaceID, from: old, to: new, defaults: defaults, paths: &paths)
        }
        if let root {
            for (old, new) in unindexedProjectMoves(from: from, to: to, root: root, indexed: paths) {
                migrateBinding(workspaceID: workspaceID, from: old, to: new, defaults: defaults, paths: &paths)
            }
        }
        defaults.set(Array(paths), forKey: index)
    }

    private static func migrateBinding(workspaceID: UUID, from old: String, to new: String,
                                       defaults: UserDefaults, paths: inout Set<String>) {
        let source = storageKey(workspaceID, path: old)
        let target = storageKey(workspaceID, path: new)
        guard source != target else { return }
        let value = defaults.data(forKey: source)
        defaults.removeObject(forKey: source)
        if let value { defaults.set(value, forKey: target) }
        let pendingSource = source + ".upload"
        if let upload = defaults.data(forKey: pendingSource) {
            defaults.removeObject(forKey: pendingSource)
            defaults.set(upload, forKey: target + ".upload")
        }
        paths.remove(old)
        if value != nil { paths.insert(new) }
    }

    /// Metadata-only scan of a just-moved directory. Never follows symlinks or
    /// descends into native packages, mounts, or cloud/network placeholders.
    private static func unindexedProjectMoves(from: String, to: String, root: URL,
                                              indexed: Set<String>) -> [(String, String)] {
        guard !from.isEmpty, !to.isEmpty, from != to,
              to.split(separator: "/").first.map({ !["Mounts", "Network", "Cloud"].contains(String($0)) }) == true
        else { return [] }
        let base = root.standardizedFileURL.resolvingSymlinksInPath()
        let start = base.appendingPathComponent(to, isDirectory: true)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: start.path, isDirectory: &isDirectory), isDirectory.boolValue,
              start.resolvingSymlinksInPath() == start else { return [] }
        var pending = [(url: start, relative: to, depth: 0)]
        var moves: [(String, String)] = []
        while let (directory, relative, depth) = pending.popLast() {
            guard depth <= 24, moves.count < 512,
                  let children = try? FileManager.default.contentsOfDirectory(
                      at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                      options: [.skipsHiddenFiles]) else { continue }
            for child in children {
                guard let info = try? child.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                      info.isSymbolicLink != true else { continue }
                let childRelative = relative + "/" + child.lastPathComponent
                if info.isDirectory == true {
                    let ext = child.pathExtension.lowercased()
                    guard !["floecad", "floeproject", "floebuilding", "photoslibrary"].contains(ext) else { continue }
                    pending.append((child, childRelative, depth + 1))
                } else if ProfessionalFormat(path: childRelative) != nil, !indexed.contains(childRelative) {
                    let old = from + childRelative.dropFirst(to.count)
                    moves.append((old, childRelative))
                }
            }
        }
        return moves
    }

    func relocate(to path: String) {
        let old = request
        request = WorkspaceFileDeletionRequest(scope: old.scope, relativePath: path, metadata: old.metadata,
                                              resolvedURL: old.scope.root.appendingPathComponent(path))
        key = Self.storageKey(old.scope, path: path)
    }

    private static let limit = 64 << 20
    private static func storageKey(_ scope: WorkspaceFileActionScope, path: String) -> String {
        storageKey(scope.workspaceID, path: path)
    }
    private static func storageKey(_ workspaceID: UUID, path: String) -> String {
        "workspace.studio.v1." + workspaceID.uuidString + "." + previewHash(Data(path.utf8))
    }
    // The reverse index is a hint only. Resolve the path through the original
    // device-local binding on every use, including after a directory move.
    private static func ownerKey(_ id: UUID) -> String { "workspace.studio.owner." + id.uuidString }
    private static func rememberOwner(_ id: UUID, scope: WorkspaceFileActionScope) {
        UserDefaults.standard.set(scope.workspaceID.uuidString, forKey: ownerKey(id))
    }
    struct Origin: Equatable {
        let workspaceID: UUID
        let path: String
    }
    static func origin(_ id: UUID) -> Origin? {
        let defaults = UserDefaults.standard
        guard let raw = defaults.string(forKey: ownerKey(id)), let workspace = UUID(uuidString: raw) else { return nil }
        for path in defaults.stringArray(forKey: "workspace.studio.paths." + raw) ?? [] {
            let key = storageKey(workspace, path: path)
            if let data = defaults.data(forKey: key),
               let link = try? JSONDecoder().decode(Binding.self, from: data), link.recordID == id {
                return Origin(workspaceID: workspace, path: path)
            }
        }
        return nil
    }
    private static var creating: Set<UUID> = []
    private static var savingRecords: Set<UUID> = []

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
        if bindOriginal {
            guard origin(record.id) == nil else { throw StudioDeliveryError.alreadyLinked }
            guard creating.insert(record.id).inserted else { throw PersonalFileActionError.busy }
        }
        defer { if bindOriginal { creating.remove(record.id) } }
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
        if bindOriginal {
            try remember(binding, key: key)
            track(path, scope: scope)
            rememberOwner(record.id, scope: scope)
        }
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

    static func bytes(_ request: WorkspaceFileDeletionRequest, limit: Int) async throws -> Data {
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
            if remote == nil && format != .building { rememberOwner(existing.id, scope: scope) }
            let previous = Self(record: existing, request: request, binding: binding, key: key, remote: remote)
            if !reloadOriginal || !previous.openedWithConflict {
                // The previous writer may have been interrupted, or a bound
                // assistant may have committed after this workspace closed.
                // If both sides changed, keep the old identity for comparison.
                do {
                    let revision = try await previous.revision()
                    try scope.validate(center)
                    previous.recoveredChanges = revision != binding.revision
                    if !previous.openedWithConflict || previous.recoveredChanges || pending(key) != nil {
                        return previous
                    }
                } catch {
                    try Task.checkCancellation()
                    try scope.validate(center)
                    previous.recoveryError = StudioHistoryCaptureStatus.describe(error)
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
        if remote == nil && format != .building { rememberOwner(record.id, scope: scope) }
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
        let expected = try await revision()
        let folder = try PortableWorkArchive.staging()
        do {
            let file = folder.appendingPathComponent(original.name)
            if ProfessionalFormat(path: original.name) == .portable {
                _ = try await PortableWorkOriginal.export(record, sourceID: binding.sourceID, target: file)
            } else {
                let data = try await PersonalContentService.shared.projectSnapshot(record).data
                try await personalPreviewOffMain { try data.write(to: file, options: .withoutOverwriting) }
            }
            guard try await revision() == expected, original.relativePath == request.relativePath else {
                throw PersonalContentError.changedDocument
            }
            try original.scope.validate(center)
            try Task.checkCancellation()
            return file
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    /// Compare detached versions. Never install either version into the library.
    /// Throws for unreadable/oversized payloads in itemized formats so legacy
    /// callers keep their fail-closed behavior; `comparison` surfaces the
    /// structured reason and unsupported-section notes for the UI.
    nonisolated static func differences(original: Data, working: URL, kind: PersonalContentKind) throws -> [String] {
        let report = try StudioConflictComparator.compare(original: original, working: working, kind: kind)
        if case .unsupported = report.availability {
            switch kind {
            case .electronics, .diagram, .geography, .cad2D, .cad3D, .printing, .manufacturing,
                 .document, .image, .drawing, .video, .music, .canvas, .game, .latex, .chemistry, .biology, .meeting:
                throw PersonalContentError.invalidProject
            default:
                return []
            }
        }
        return report.lines
    }

    nonisolated static func comparison(original: Data, working: URL, kind: PersonalContentKind) throws -> StudioConflictComparison {
        try StudioConflictComparator.compare(original: original, working: working, kind: kind)
    }

    private func captureRecoveryPoint(_ before: WorkspaceFileDeletionRequest, owner: UUID,
                                      revision: String, workspaceID: UUID) async -> StudioHistoryCaptureStatus {
        do {
            let result = try await StudioProjectHistory.capture(
                before, owner: owner, revision: revision, workspaceID: workspaceID, source: .automatic)
            switch result {
            case .captured: return .captured
            case .alreadySaved: return .unchanged
            case .overLimit(let size, let limit): return .overLimit(size: size, limit: limit)
            }
        } catch {
            return .failed(StudioHistoryCaptureStatus.describe(error))
        }
    }

    struct ModelCheck {
        let message: String
        let missing: [EDAFootprintModelReference]
        let revision: String
        let assets: [EDAProjectAsset]
    }

    func checkModels(center: WorkspaceCenter) async throws -> ModelCheck {
        let base = request
        try base.scope.validate(center)
        let root = try await PersonalContentService.shared.library().resolve(record.id).url
        let id = record.id
        let current = try await personalPreviewOffMain { try ElectronicsSavedSnapshot(id: id, directory: root) }
        let original: Data?
        if let remote { original = remote.data }
        else { original = try? await Self.bytes(base, limit: Self.limit) }
        let envelope = original.flatMap { try? EDAExchange.decodeEnvelope($0) }
        let assets = envelope?.assets ?? ElectronicsProjectSnapshot.embeddedAssetsFromOriginal(directory: root, projectID: id)
        let report = await ElectronicsProjectSnapshot.inspect(project: current.project, embedded: assets)
        let references = EDAPortableAssets.allReferences(in: current.project)
        var missing: [EDAFootprintModelReference] = []
        var lines = [IDELanguageRunText.t("当前设计 · 可用模型 \(report.availableCount) / \(report.referencedCount)",
                                          "Current design · \(report.availableCount) of \(report.referencedCount) models available")]
        if let envelope {
            let originalCount = EDAPortableAssets.allReferences(in: envelope.project).count
            lines.append(IDELanguageRunText.t("原文件 · 内含模型 \(envelope.assets.count) / \(originalCount)",
                                               "Original file · \(envelope.assets.count) of \(originalCount) models embedded"))
        } else {
            lines.append(IDELanguageRunText.t("原文件已更改或无法读取", "The original changed or cannot be read"))
        }
        for (reference, item) in zip(references, report.assets) where ["missing", "unverified", "ambiguous"].contains(item.state) {
            if item.state == "missing" { missing.append(reference) }
            lines.append((item.usedBy.isEmpty ? "" : item.usedBy.joined(separator: ", ") + " · ") + item.fileName
                         + (item.state == "missing" ? IDELanguageRunText.t(" · 缺失", " · Missing") : IDELanguageRunText.t(" · 请重新选择模型", " · Choose the model again")))
        }
        try current.validate()
        try base.scope.validate(center)
        guard request.relativePath == base.relativePath else { throw PersonalContentError.changedDocument }
        return ModelCheck(message: lines.joined(separator: "\n"), missing: missing,
                          revision: String(current.project.revision), assets: assets)
    }

    func repairModels(_ check: ModelCheck, center: WorkspaceCenter) async throws -> ModelCheck {
        for reference in check.missing {
            try Task.checkCancellation()
            try request.scope.validate(center)
            guard try await revision() == check.revision else { throw PersonalContentError.changedDocument }
            try await ElectronicsProjectSnapshot.repair(reference: reference, embedded: check.assets)
        }
        return try await checkModels(center: center)
    }

    func inspect(center: WorkspaceCenter) async throws -> String {
        try request.scope.validate(center)
        try await PersonalContentService.shared.verify(record)
        if record.kind == .electronics { return try await checkModels(center: center).message }
        let file = try await snapshotCopy(center: center)
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0 else { throw PersonalContentError.invalidProject }
        return IDELanguageRunText.t("工程大小 · ", "Project size · ") + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)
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
        guard !openedWithConflict else { throw StudioSyncError.conflict }
        guard !saving, Self.savingRecords.insert(record.id).inserted else { throw PersonalFileActionError.busy }
        defer { Self.savingRecords.remove(record.id) }
        saving = true
        lastHistoryCapture = .unchanged
        defer { saving = false }
        let path = request.relativePath, scope = request.scope
        guard let format = ProfessionalFormat(path: path) else { throw PersonalContentError.invalidProject }
        guard format != .building else { return }
        if !isRemote {
            guard Self.origin(record.id) == Origin(workspaceID: scope.workspaceID, path: path) else {
                throw StudioSyncError.conflict
            }
        }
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
                lastHistoryCapture = await captureRecoveryPoint(
                    before, owner: current.id, revision: binding.revision, workspaceID: scope.workspaceID)
                updated = try await Self.publish(current, sourceID: binding.sourceID, path: path,
                                                 scope: scope, center: center, expected: before.metadata)
            } else {
                guard try await revision() != binding.revision else { return }
                let original = try await Self.bytes(before, limit: Self.limit)
                let snapshot = try await PersonalContentService.shared.projectSnapshot(current, original: original)
                guard String(snapshot.revision) != binding.revision else { return }
                lastHistoryCapture = await captureRecoveryPoint(
                    before, owner: current.id, revision: binding.revision, workspaceID: scope.workspaceID)
                let service = try Self.service(center, scope: scope, path: path)
                let result = try service.createBinaryFile(path, data: snapshot.data, overwrite: true, replacing: before.metadata)
                updated = Binding(recordID: current.id, digest: result.sha256, revision: String(snapshot.revision), sourceID: binding.sourceID)
            }
            let after = try await WorkspaceFileDeletion.prepare(path: path, scope: scope, center: center)
            guard after.metadata.sha256 == updated.digest else { throw StudioSyncError.conflict }
            request = after
        }
        try scope.validate(center)
        guard path == request.relativePath else { throw StudioSyncError.conflict }
        try Self.remember(updated, key: key)
        binding = updated
        if isRemote { UserDefaults.standard.removeObject(forKey: key + ".upload") }
    }
}

enum StudioDeliveryError: LocalizedError {
    case alreadyLinked, unavailable
    var errorDescription: String? {
        switch self {
        case .alreadyLinked: IDELanguageRunText.t("原件已加入项目。要在其他位置编辑，请另存副本。", "This work already has an original. Save a copy to edit it elsewhere.")
        case .unavailable: IDELanguageRunText.t("原件暂时无法写入，修改已保留在空间。", "The original is unavailable. Your edits are in Space.")
        }
    }
}

extension WorkspaceProfessionalProject {
    /// Background delivery must never import a replacement file into Space.
    static func bound(_ id: UUID, origin: Origin, center: WorkspaceCenter) async throws -> WorkspaceProfessionalProject {
        let scope = try WorkspaceFileActionScope(center: center)
        guard scope.workspaceID == origin.workspaceID, Self.origin(id) == origin else { throw StudioSyncError.conflict }
        _ = try service(center, scope: scope, path: origin.path)
        let request = try await WorkspaceFileDeletion.prepare(path: origin.path, scope: scope, center: center)
        let key = storageKey(scope, path: origin.path)
        let record = try await PersonalContentService.shared.library().resolve(id).record
        try scope.validate(center)
        guard let data = UserDefaults.standard.data(forKey: key),
              let link = try? JSONDecoder().decode(Binding.self, from: data),
              link.recordID == id, link.digest == request.metadata.sha256,
              ProfessionalFormat(path: origin.path) == ProfessionalFormat.output(record.kind) else {
            throw StudioSyncError.conflict
        }
        return Self(record: record, request: request, binding: link, key: key)
    }
}

/// A work belongs to one editable original. Copies don't register as writers.
/// This owner survives the editor and only reacquires an existing local binding.
@MainActor final class StudioDelivery {
    typealias Project = WorkspaceProfessionalProject
    private weak var environment: AppEnvironment?
    private var observations = Set<AnyCancellable>()
    private var delays: [UUID: Task<Void, Never>] = [:]
    private var writers: [UUID: Task<Outcome, Never>] = [:]
    private let pendingKey = "workspace.studio.pendingLocal.v1"
    enum Outcome: String, Codable {
        case space, saved, pending, conflict
        var title: String {
            switch self {
            case .space: IDELanguageRunText.t("已保存到空间", "Saved in Space")
            case .saved: IDELanguageRunText.t("已写回工程", "Project saved")
            case .pending: IDELanguageRunText.t("修改已保留，待写回工程", "Edits kept. Project sync pending.")
            case .conflict: IDELanguageRunText.t("原件有变化，两个版本均已保留", "Original changed. Both versions kept.")
            }
        }
    }
    init(environment: AppEnvironment) {
        self.environment = environment
        for name in [Notification.Name.floeStudioDocumentDidChange, .init("FloeStudioWorkCommitted")] {
            NotificationCenter.default.publisher(for: name).sink { @Sendable [weak self] note in
                guard let id = note.object as? UUID else { return }
                Task { @MainActor in self?.schedule(id) }
            }.store(in: &observations)
        }
        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { @Sendable [weak self] _ in Task { @MainActor in
                guard let self else { return }
                for id in Array(self.delays.keys) { _ = await self.flush(id) }
            } }.store(in: &observations)
    }

    private var pending: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: pendingKey) ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: pendingKey) }
    }
    func resume() {
        for id in pending.compactMap(UUID.init(uuidString:)) { schedule(id) }
    }
    private func schedule(_ id: UUID) {
        guard Project.origin(id) != nil else { pending.remove(id.uuidString); return }
        pending.insert(id.uuidString)
        delays[id]?.cancel()
        delays[id] = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(2)) } catch { return }
            _ = await self?.flush(id)
        }
    }

    func flush(_ id: UUID) async -> Outcome {
        delays.removeValue(forKey: id)?.cancel()
        if let active = writers[id] {
            _ = await active.value
            // The original writer removes itself before it returns.
            return await flush(id)
        }
        guard let origin = Project.origin(id) else { pending.remove(id.uuidString); return .space }
        pending.insert(id.uuidString)
        let writer = Task { @MainActor in
            defer { self.writers[id] = nil }
            let result = await self.write(id, origin: origin)
            if self.delays[id] == nil && (result == .saved || result == .space) {
                self.pending.remove(id.uuidString)
            }
            return result
        }
        writers[id] = writer
        return await writer.value
    }

    private func write(_ id: UUID, origin: Project.Origin) async -> Outcome {
        guard let environment else { return .pending }
        do {
            let store = SQLiteWorkspaceStore(database: environment.database)
            guard let owner = try await store.workspace(id: origin.workspaceID),
                  owner.kind == .project, owner.activeTarget == .local else { return .space }
            let active = environment.workspaceCenter
            if let session = StudioProjectSession.live(id: id),
               session.center?.currentWorkspace?.id == owner.id,
               session.project.request.relativePath == origin.path {
                await session.flush()
                guard session.center != nil else { throw StudioDeliveryError.unavailable }
                switch session.state {
                case .saved: return .saved
                case .conflict: return .conflict
                default: return .pending
                }
            }
            let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
            let lease = try await active.acquireDocumentRootOnly(owner)
            defer { lease.release() }
            try center.configureStudioRoot(owner, lease: lease)
            let project = try await Project.bound(id, origin: origin, center: center)
            if try await project.revision() != project.binding.revision {
                try await project.save(center: center)
            }
            return .saved
        } catch StudioSyncError.conflict { return .conflict }
        catch WorkspaceToolError.conflict { return .conflict }
        catch { return .pending }
    }

    func saveCreated(_ record: PersonalContentRecord, conversationID: UUID, context: ToolContext) async -> Outcome {
        if Project.origin(record.id) != nil { return await flush(record.id) }
        guard case .local = context.scope, context.childExecution == nil, !context.temporaryReadOnly,
              !context.publicWebOnly, context.approvalGrantID != nil, let environment,
              let root = context.workspaceRootURL,
              context.serviceStorePaths[TypedMutationContract.studioDeliveryRootKey] == root.standardizedFileURL.resolvingSymlinksInPath().path
        else { return .space }
        do {
            let store = SQLiteWorkspaceStore(database: environment.database)
            guard let owner = try await store.ownedWorkspace(conversationID: conversationID),
                  owner.kind == .project, owner.activeTarget == .local else { return .space }
            let lease = try await environment.workspaceCenter.acquireDocumentRootOnly(owner)
            defer { lease.release() }
            guard root.standardizedFileURL.resolvingSymlinksInPath() == lease.url.standardizedFileURL.resolvingSymlinksInPath()
            else { return .space }
            let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
            try center.configureStudioRoot(owner, lease: lease)
            let scope = try WorkspaceFileActionScope(center: center)
            let format = ProfessionalFormat.output(record.kind)
            for n in 1...100 {
                let name = n == 1 ? record.title : record.title + " (\(n))"
                let path = try Project.destination(name: name, parent: "", format: format)
                try context.authorizeWorkspacePath(path)
                if FileManager.default.fileExists(atPath: scope.root.appendingPathComponent(path).path) { continue }
                try Project.preflight(name: name, parent: "", format: format, scope: scope, center: center)
                try context.cancellation.throwIfCancelled()
                try Task.checkCancellation()
                _ = try await Project.create(record, name: name, parent: "", scope: scope, center: center)
                _ = try await Project.bound(record.id, origin: .init(workspaceID: owner.id, path: path), center: center)
                return .saved
            }
        } catch { return Project.origin(record.id) == nil ? .space : .pending }
        return .space
    }
}
#endif
