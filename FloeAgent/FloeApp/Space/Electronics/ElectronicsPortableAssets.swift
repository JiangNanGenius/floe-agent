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

    /// Reads embedded model payloads retained with an imported `.floeeda`.
    /// Import assigns a fresh project UUID, so authenticity is bound to the
    /// import receipt: new project ID, exact original file SHA-256, and the
    /// original source project ID must all agree.
    static func embeddedAssetsFromOriginal(directory: URL, projectID: UUID) -> [EDAProjectAsset] {
        struct ImportReceipt: Decodable {
            let sourceProjectID: UUID
            let importedProjectID: UUID
            let sourceSHA256: String
        }
        let imported = directory.appendingPathComponent("Electronics/Imported", isDirectory: true)
        guard let receiptData = try? Data(contentsOf: imported.appendingPathComponent("Import.json")),
              let receipt = try? JSONDecoder().decode(ImportReceipt.self, from: receiptData),
              receipt.importedProjectID == projectID,
              receipt.sourceSHA256 == receipt.sourceSHA256.lowercased(),
              let data = try? Data(contentsOf: imported.appendingPathComponent("Original.floeeda"), options: [.mappedIfSafe]),
              previewHash(data) == receipt.sourceSHA256,
              let decoded = try? EDAExchange.decodeEnvelope(data),
              decoded.project.id == receipt.sourceProjectID else { return [] }
        return decoded.assets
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
