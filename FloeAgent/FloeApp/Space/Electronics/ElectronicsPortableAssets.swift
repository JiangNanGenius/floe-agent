// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import FloeCore
import FloeTools
import FloeSkills
import FloeElectronicsCore
import FloeElectronicsUI

/// App-owned bridge between portable `.floeeda` model payloads and the
/// existing verified remote cache/library installation. Model-supplied paths
/// are never accepted; the cache root is always App-derived.
nonisolated enum ElectronicsProjectSnapshot {
    static func cacheRoot() throws -> URL {
        try FloeArtifactStore.root().appendingPathComponent("ElectronicsRemote", isDirectory: true)
    }

    /// Exact helper for `WorkspaceProfessionalProject.projectSnapshot` and
    /// in-editor `.floeeda` export. Verified cached 3D models and their
    /// license attribution are embedded into the backward-compatible v1 JSON.
    static func portableData(for project: EDAProject,
                             options: EDAPortableAssets.Options = .workspace) async throws -> Data {
        let collected = try await embeddedAssets(for: project, options: options)
        guard let data = try EDAExchange.export(project, format: .project, assets: collected.assets).files.first?.data else {
            throw PersonalContentError.invalidProject
        }
        return data
    }

    static func embeddedAssets(for project: EDAProject,
                               options: EDAPortableAssets.Options = .workspace,
                               extraEmbedded: [EDAProjectAsset] = []) async throws
        -> (assets: [EDAProjectAsset], report: EDAProjectAssetReport) {
        let root = try cacheRoot()
        let store = ElectronicsRemoteStore(root: root)
        let licenses = licenseIndex(for: project)
        var resolved: [String: EDAPortableAssets.LoadedModel] = [:]
        for reference in EDAPortableAssets.allReferences(in: project) {
            if let embedded = extraEmbedded.first(where: { $0.matches(reference) && (try? $0.validate()) != nil }) {
                resolved[reference.renderKey] = EDAPortableAssets.LoadedModel(
                    data: embedded.data, licenseID: embedded.licenseID,
                    licenseAttribution: embedded.licenseAttribution, licenseURL: embedded.licenseURL,
                    modifications: embedded.modifications)
            } else if let cached = await store.verifiedPortableModel(reference: reference) {
                let license = licenses[reference.licenseSourceID ?? ""]
                resolved[reference.renderKey] = EDAPortableAssets.LoadedModel(
                    data: cached.data, licenseID: cached.licenseID ?? license?.id,
                    licenseAttribution: cached.licenseAttribution ?? license?.attribution ?? reference.licenseAttribution,
                    licenseURL: cached.licenseID == nil ? license?.url : cached.licenseURL,
                    modifications: cached.modifications)
            }
        }
        return EDAPortableAssets.collect(project: project, options: options) { resolved[$0.renderKey] }
    }

    /// Reuses the existing verified cache and library store when a portable
    /// original is opened. Corrupt/missing cached models are repaired from
    /// verified embedded bytes; exact single-part library snapshots become
    /// installed packages without changing the user's active version choice.
    @MainActor @discardableResult
    static func installEmbeddedContent(_ assets: [EDAProjectAsset], project: EDAProject) async throws -> Int {
        let verified = try EDAPortableAssets.validate(assets)
        if !verified.isEmpty {
            let store = ElectronicsRemoteStore(root: try cacheRoot())
            for asset in verified {
                guard project.references(asset) else { throw PersonalContentError.invalidProject }
                try await store.installEmbeddedAsset(asset)
            }
        }
        let packages = EDALibraryProject.restorablePackages(in: project)
        if !packages.isEmpty {
            let library = try ElectronicsLibraryService.shared()
            for package in packages {
                do {
                    let revision = try await library.store.inventory().revision
                    _ = try await library.store.install(package, expectedInventoryRevision: revision, activate: false)
                } catch let error as EDAError {
                    if case .duplicate = error { continue }
                    throw error
                }
            }
            try? await library.refresh()
        }
        return verified.count
    }

    nonisolated enum EmbeddedOriginalContent: Sendable, Equatable {
        case absent
        case verified([EDAProjectAsset])
        case invalid(String)

        var assets: [EDAProjectAsset] {
            if case .verified(let assets) = self { return assets }
            return []
        }
    }

    /// Reads embedded model payloads retained with an imported `.floeeda`.
    /// Import assigns a fresh project UUID, so authenticity is bound to the
    /// import receipt: new project ID, exact original file SHA-256, and the
    /// original source project ID must all agree.
    static func embeddedAssetsFromOriginal(directory: URL, projectID: UUID) -> [EDAProjectAsset] {
        embeddedContentFromOriginal(directory: directory, projectID: projectID).assets
    }

    /// Same receipt verification as `embeddedAssetsFromOriginal`, keeping the
    /// difference between "no embedded original" and "retained original failed
    /// verification" so delivery review never treats tampered bytes as absent.
    nonisolated static func embeddedContentFromOriginal(directory: URL, projectID: UUID) -> EmbeddedOriginalContent {
        struct ImportReceipt: Decodable {
            let sourceProjectID: UUID
            let importedProjectID: UUID
            let sourceSHA256: String
        }
        let base = directory.standardizedFileURL
        let imported = base.appendingPathComponent("Electronics/Imported", isDirectory: true)
        let receiptURL = imported.appendingPathComponent("Import.json")
        let originalURL = imported.appendingPathComponent("Original.floeeda")
        let receiptExists = FileManager.default.fileExists(atPath: receiptURL.path)
        let originalExists = FileManager.default.fileExists(atPath: originalURL.path)
        guard receiptExists || originalExists else { return .absent }
        do {
            guard base.resolvingSymlinksInPath() == base else { throw PersonalContentError.changedDocument }
            let receiptFile = try PersonalPreviewFile(root: base, url: receiptURL, maximumBytes: 65_536)
            let receipt = try JSONDecoder().decode(ImportReceipt.self, from: receiptFile.data())
            guard receipt.importedProjectID == projectID,
                  ElectronicsRemoteDigest.isSHA256(receipt.sourceSHA256),
                  receipt.sourceSHA256 == receipt.sourceSHA256.lowercased() else {
                throw PersonalContentError.invalidProject
            }
            let originalFile = try PersonalPreviewFile(root: base, url: originalURL,
                                                       maximumBytes: EDAPortableAssets.maximumEnvelopeBytes)
            let data = try originalFile.data(expectedSHA256: receipt.sourceSHA256)
            let decoded = try EDAExchange.decodeEnvelope(data)
            guard decoded.project.id == receipt.sourceProjectID else { throw PersonalContentError.invalidProject }
            return .verified(decoded.assets)
        } catch {
            return .invalid(error.localizedDescription)
        }
    }

    nonisolated enum ModelCacheState: Sendable, Equatable {
        case cached
        case restorable(sha256: String)
        case missingRemote
        case unpinned
        case occupiedCache
        case ambiguousEmbedded
    }

    nonisolated struct ModelCacheItem: Sendable {
        let reference: EDAFootprintModelReference
        let state: ModelCacheState
        let footprintIDs: [UUID]
        let componentIDs: [UUID]
        let labels: [String]
    }

    /// Exact App-owned cache location for a pinned reference. Never derived
    /// from a model-supplied host path.
    nonisolated static func cacheDestination(for reference: EDAFootprintModelReference, root: URL) -> URL? {
        let directoryName: String
        if let blob = reference.gitBlobSHA1, ElectronicsRemoteDigest.isGitObjectHash(blob) {
            directoryName = blob
        } else if let digest = reference.sha256, ElectronicsRemoteDigest.isSHA256(digest) {
            directoryName = "sha256-" + digest
        } else { return nil }
        guard ElectronicsRemoteValidation.safeAssetName(reference.fileName) else { return nil }
        return root.appendingPathComponent("Models", isDirectory: true)
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(reference.fileName)
    }

    /// Classifies every referenced 3D model against verified embedded payloads
    /// and the App-owned verified cache without mutating either.
    static func inspectModelCaches(project: EDAProject, embedded: [EDAProjectAsset],
                                   root: URL? = nil) async -> [ModelCacheItem] {
        let resolvedRoot = root ?? (try? cacheRoot())
        let store = resolvedRoot.map { ElectronicsRemoteStore(root: $0) }
        let validEmbedded = (try? EDAPortableAssets.validate(embedded)) ?? []
        let components = Dictionary(project.components.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var result: [ModelCacheItem] = []
        for reference in EDAPortableAssets.allReferences(in: project) {
            let matches = validEmbedded.filter { $0.matches(reference) }
            let placed = project.boards.flatMap(\.footprints).filter { instance in
                guard let definition = project.footprints.first(where: { $0.id == instance.definitionID }) else { return false }
                return definition.modelReferences?.contains(where: { $0.renderKey == reference.renderKey }) == true
            }
            let logical = project.components.filter { component in
                guard let footprintID = component.footprintID,
                      let definition = project.footprints.first(where: { $0.id == footprintID }) else { return false }
                return definition.modelReferences?.contains(where: { $0.renderKey == reference.renderKey }) == true
            }
            var labels = placed.map { instance in
                instance.componentID.flatMap { components[$0]?.reference }
                    ?? (instance.reference.isEmpty ? reference.fileName : instance.reference)
            }
            for component in logical where !labels.contains(component.reference) { labels.append(component.reference) }
            if labels.isEmpty { labels = [reference.fileName] }
            let state: ModelCacheState
            if matches.count > 1 {
                state = .ambiguousEmbedded
            } else if let store, await store.cachedModel(reference: reference) != nil {
                state = .cached
            } else if reference.gitBlobSHA1 == nil && reference.sha256 == nil {
                state = .unpinned
            } else if let asset = matches.first, let resolvedRoot {
                let destination = cacheDestination(for: reference, root: resolvedRoot)
                if let destination, cacheSlotIsVacant(destination: destination, root: resolvedRoot) {
                    state = .restorable(sha256: asset.sha256)
                } else {
                    state = .occupiedCache
                }
            } else {
                state = .missingRemote
            }
            result.append(.init(reference: reference, state: state,
                                footprintIDs: Array(Set(placed.map(\.id))).sorted { $0.uuidString < $1.uuidString },
                                componentIDs: Array(Set(logical.map(\.id) + placed.compactMap(\.componentID))).sorted { $0.uuidString < $1.uuidString },
                                labels: labels))
        }
        return result
    }

    /// Restores only missing cache slots from verified embedded bytes. Existing
    /// files (including corrupt or foreign entries) are never overwritten or
    /// deleted, no network fetch is performed, and the design is untouched.
    @discardableResult
    static func restoreMissingModels(project: EDAProject, embedded: [EDAProjectAsset],
                                     root: URL? = nil,
                                     validateSource: @Sendable () throws -> Void = {}) async throws -> Int {
        let resolvedRoot = try root ?? cacheRoot()
        let canonical = resolvedRoot.standardizedFileURL
        guard canonical.resolvingSymlinksInPath().path == canonical.path else { throw PersonalContentError.changedDocument }
        let validEmbedded = try EDAPortableAssets.validate(embedded)
        guard !validEmbedded.isEmpty else { return 0 }
        let store = ElectronicsRemoteStore(root: canonical)
        let items = await inspectModelCaches(project: project, embedded: validEmbedded, root: canonical)
        var restored = 0
        for item in items {
            try Task.checkCancellation()
            try validateSource()
            guard case .restorable(let sha256) = item.state,
                  await store.cachedModel(reference: item.reference) == nil,
                  let asset = validEmbedded.first(where: { $0.sha256 == sha256 && $0.matches(item.reference) }),
                  let destination = cacheDestination(for: item.reference, root: canonical),
                  cacheSlotIsVacant(destination: destination, root: canonical) else { continue }
            // Stage the model and its attribution together. Publish a new
            // digest directory only, never repair over another writer's data.
            let parent = destination.deletingLastPathComponent()
            let models = parent.deletingLastPathComponent()
            let manager = FileManager.default
            try manager.createDirectory(at: models, withIntermediateDirectories: true)
            guard models.resolvingSymlinksInPath().path == models.path else { throw PersonalContentError.changedDocument }
            let stage = models.appendingPathComponent(".restore-" + UUID().uuidString, isDirectory: true)
            try manager.createDirectory(at: stage, withIntermediateDirectories: false)
            defer { try? manager.removeItem(at: stage) }
            let staged = try await ElectronicsRemoteStore(root: stage).installEmbeddedAsset(asset)
            try Task.checkCancellation()
            try validateSource()
            guard cacheSlotIsVacant(destination: destination, root: canonical) else { continue }
            try manager.moveItem(at: staged.deletingLastPathComponent(), to: parent)
            try validateSource()
            guard await store.cachedModel(reference: item.reference) != nil,
                  await store.verifiedModelData(reference: item.reference) == asset.data else {
                throw EDBoard3DModelLoadError.integrity
            }
            restored += 1
        }
        return restored
    }

    /// The shared Models folder can exist. The digest directory must be new.
    nonisolated static func cacheSlotIsVacant(destination: URL, root: URL) -> Bool {
        let base = root.standardizedFileURL.path
        let target = destination.standardizedFileURL.path
        guard target.hasPrefix(base + "/Models/") else { return false }
        let relative = String(target.dropFirst(base.count + 1))
        var current = base
        for part in relative.split(separator: "/", omittingEmptySubsequences: false) {
            guard !part.isEmpty, part != ".", part != ".." else { return false }
            current += "/" + part
            var info = stat()
            if lstat(current, &info) == 0 {
                guard current == base + "/Models", (info.st_mode & S_IFMT) == S_IFDIR else { return false }
                continue
            }
            guard errno == ENOENT else { return false }
        }
        return true
    }

    static func inspect(project: EDAProject, embedded: [EDAProjectAsset] = []) async -> EDAProjectAssetReport {
        let references = EDAPortableAssets.allReferences(in: project)
        var cachedKeys = Set<String>()
        if let root = try? cacheRoot() {
            let store = ElectronicsRemoteStore(root: root)
            for reference in references where await store.cachedModel(reference: reference) != nil {
                cachedKeys.insert(reference.renderKey)
            }
        }
        return EDAPortableAssets.inspect(project: project, embedded: embedded) {
            cachedKeys.contains($0.renderKey)
        }
    }

    /// Re-downloads one pinned model through the existing verified remote
    /// service when local bytes are missing or corrupt, then verifies cache.
    static func repair(reference: EDAFootprintModelReference, embedded: [EDAProjectAsset] = []) async throws {
        try reference.validate()
        let root = try cacheRoot()
        let store = ElectronicsRemoteStore(root: root)
        if let embedded = embedded.first(where: { embedded in embedded.matches(reference) }) {
            try await store.installEmbeddedAsset(embedded)
            if await store.cachedModel(reference: reference) != nil { return }
        }
        guard reference.isExactRenderable, reference.gitBlobSHA1 != nil else {
            throw EDBoard3DModelLoadError.notDownloaded
        }
        let service = ElectronicsRemoteService(store: store, network: ElectronicsRemoteTool.network(
            policy: .bundled, cacheRoot: root, archiveReader: ElectronicsRemoteTool.readArchiveEntry))
        if !(try await service.status()).installed { _ = try await service.refresh() }
        let record: ElectronicsRemoteModelRecord
        if let id = reference.modelID {
            record = try await service.readModel(id: id)
        } else {
            let page = try await service.searchModels(.init(text: reference.fileName, sourceID: reference.sourceID,
                                                            format: reference.format, limit: 50))
            let matches = page.models.filter { candidate in
                candidate.displayName == reference.fileName && candidate.format == reference.format.lowercased()
                    && (reference.gitBlobSHA1 == nil || candidate.gitBlobSHA1 == reference.gitBlobSHA1)
                    && (reference.revision == nil || candidate.revision == reference.revision)
            }
            guard matches.count == 1, let unique = matches.first else {
                throw EDBoard3DModelLoadError.notDownloaded
            }
            record = unique
        }
        guard record.gitBlobSHA1 == reference.gitBlobSHA1,
              record.sourceID == reference.sourceID,
              record.revision == reference.revision,
              record.repository == reference.repository,
              record.displayName == reference.fileName,
              record.format.lowercased() == reference.format.lowercased() else {
            throw EDBoard3DModelLoadError.integrity
        }
        _ = try await service.downloadModel(id: record.id, expectedBlob: reference.gitBlobSHA1)
        guard await store.cachedModel(reference: reference) != nil else { throw EDBoard3DModelLoadError.integrity }
    }

    private static func licenseIndex(for project: EDAProject) -> [String: EDALibraryLicense] {
        var result: [String: EDALibraryLicense] = [:]
        for package in EDALibraryProject.restorablePackages(in: project) {
            for license in package.licenses where result[license.id] == nil { result[license.id] = license }
        }
        return result
    }
}

private extension EDAProject {
    func references(_ asset: EDAProjectAsset) -> Bool {
        EDAPortableAssets.allReferences(in: self).contains { asset.matches($0) }
    }
}
#endif
