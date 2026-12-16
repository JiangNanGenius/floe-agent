// SPDX-License-Identifier: MPL-2.0
import Foundation

/// One verified 3D model payload carried inside the optional v1 `.floeeda`
/// envelope extension. The content hash, Git object identity, byte count and
/// license attribution travel with the bytes; no host path is ever stored.
public struct EDAProjectAsset: Codable, Hashable, Sendable, Identifiable {
    public var sha256: String
    public var gitBlobSHA1: String?
    public var byteCount: Int
    public var fileName: String
    public var format: String
    public var sourcePath: String
    public var repository: String?
    public var revision: String?
    public var modelID: String?
    public var sourceID: String?
    public var licenseID: String
    public var licenseAttribution: String
    public var licenseURL: String?
    public var modifications: String?
    public var data: Data

    public var id: String { sha256 }

    public init(sha256: String, gitBlobSHA1: String? = nil, byteCount: Int, fileName: String,
                format: String, sourcePath: String, repository: String? = nil, revision: String? = nil,
                modelID: String? = nil, sourceID: String? = nil, licenseID: String,
                licenseAttribution: String, licenseURL: String? = nil, modifications: String? = nil,
                data: Data) {
        self.sha256 = sha256; self.gitBlobSHA1 = gitBlobSHA1; self.byteCount = byteCount
        self.fileName = fileName; self.format = format; self.sourcePath = sourcePath
        self.repository = repository; self.revision = revision; self.modelID = modelID
        self.sourceID = sourceID; self.licenseID = licenseID; self.licenseAttribution = licenseAttribution
        self.licenseURL = licenseURL; self.modifications = modifications; self.data = data
    }

    private enum CodingKeys: String, CodingKey {
        case sha256, gitBlobSHA1, byteCount, fileName, format, sourcePath, repository, revision
        case modelID, sourceID, licenseID, licenseAttribution, licenseURL, modifications, data
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(sha256, forKey: .sha256)
        try values.encodeIfPresent(gitBlobSHA1, forKey: .gitBlobSHA1)
        try values.encode(byteCount, forKey: .byteCount)
        try values.encode(fileName, forKey: .fileName)
        try values.encode(format, forKey: .format)
        try values.encode(sourcePath, forKey: .sourcePath)
        try values.encodeIfPresent(repository, forKey: .repository)
        try values.encodeIfPresent(revision, forKey: .revision)
        try values.encodeIfPresent(modelID, forKey: .modelID)
        try values.encodeIfPresent(sourceID, forKey: .sourceID)
        try values.encode(licenseID, forKey: .licenseID)
        try values.encode(licenseAttribution, forKey: .licenseAttribution)
        try values.encodeIfPresent(licenseURL, forKey: .licenseURL)
        try values.encodeIfPresent(modifications, forKey: .modifications)
        try values.encode(data, forKey: .data)
    }

    public func validate() throws {
        guard EDALibraryDigest.validSHA256(sha256),
              (1...ElectronicsRemoteLimits.modelBytes).contains(byteCount),
              byteCount == data.count,
              ElectronicsRemoteDigest.sha256(data) == sha256 else {
            throw EDAError.invalid("portable asset checksum or byte count")
        }
        if let gitBlobSHA1 {
            guard ElectronicsRemoteDigest.isGitObjectHash(gitBlobSHA1),
                  ElectronicsRemoteDigest.gitBlobSHA1(byteCount: byteCount, data: data) == gitBlobSHA1 else {
                throw EDAError.invalid("portable asset Git object")
            }
        }
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard ElectronicsRemoteValidation.safeAssetName(fileName),
              EDAPortableAssets.supportedFormats.contains(format),
              format == ext,
              ElectronicsRemoteValidation.safeRelativePath(sourcePath),
              !licenseID.isEmpty, licenseID.utf8.count <= 256,
              !licenseAttribution.isEmpty, licenseAttribution.utf8.count <= 16_384,
              (modifications?.utf8.count ?? 0) <= 65_536,
              (modelID?.utf8.count ?? 0) <= 1_024,
              sourceID.map(ElectronicsRemoteValidation.safeSourceID) ?? true else {
            throw EDAError.invalid("portable asset identity, format or license")
        }
        if let licenseURL {
            guard licenseURL.utf8.count <= 2_048,
                  let parts = URLComponents(string: licenseURL),
                  parts.scheme == "https" || parts.scheme == "http",
                  parts.user == nil, parts.password == nil, parts.host != nil else {
                throw EDAError.invalid("portable asset license URL")
            }
        }
        if let repository {
            guard let revision, ElectronicsRemoteDigest.isGitObjectHash(revision),
                  (try? ElectronicsRemoteValidation.normalizeRepository(repository)) != nil else {
                throw EDAError.invalid("portable asset source repository")
            }
        } else if revision != nil {
            throw EDAError.invalid("portable asset revision without repository")
        }
    }

    /// Every immutable identity field present on the footprint reference must
    /// agree with the embedded payload; at least one cryptographic hash must
    /// be pinned by the reference.
    public func matches(_ reference: EDAFootprintModelReference) -> Bool {
        guard reference.fileName == fileName, reference.format.lowercased() == format,
              reference.gitBlobSHA1 != nil || reference.sha256 != nil else { return false }
        if let expected = reference.gitBlobSHA1, expected != gitBlobSHA1 { return false }
        if let expected = reference.sha256, expected != sha256 { return false }
        if let expected = reference.byteCount, expected != byteCount { return false }
        if let expected = reference.revision, expected != revision { return false }
        if let expected = reference.repository, let actual = repository {
            let lhs = try? ElectronicsRemoteValidation.normalizeRepository(expected)
            let rhs = try? ElectronicsRemoteValidation.normalizeRepository(actual)
            guard lhs != nil, lhs == rhs else { return false }
        }
        return true
    }

    public static func make(from reference: EDAFootprintModelReference, data: Data,
                             licenseID: String, licenseAttribution: String,
                             licenseURL: String? = nil, modifications: String? = nil) throws -> EDAProjectAsset {
        let value = EDAProjectAsset(sha256: ElectronicsRemoteDigest.sha256(data),
            gitBlobSHA1: reference.gitBlobSHA1, byteCount: data.count, fileName: reference.fileName,
            format: reference.format.lowercased(), sourcePath: reference.sourcePath,
            repository: reference.repository, revision: reference.revision,
            modelID: reference.modelID, sourceID: reference.sourceID,
            licenseID: licenseID, licenseAttribution: licenseAttribution,
            licenseURL: licenseURL, modifications: modifications, data: data)
        try value.validate()
        return value
    }
}

public struct EDAProjectAssetSummary: Codable, Hashable, Sendable {
    public let sha256: String?
    public let gitBlobSHA1: String?
    public let fileName: String
    public let format: String
    public let byteCount: Int?
    public let sourcePath: String
    public let repository: String?
    public let revision: String?
    public let modelID: String?
    public let licenseID: String?
    public let licenseAttribution: String?
    public let state: String
    public let usedBy: [String]
    public init(sha256: String?, gitBlobSHA1: String?, fileName: String, format: String,
                byteCount: Int?, sourcePath: String, repository: String?, revision: String?,
                modelID: String?, licenseID: String?, licenseAttribution: String?,
                state: String, usedBy: [String]) {
        self.sha256 = sha256; self.gitBlobSHA1 = gitBlobSHA1; self.fileName = fileName
        self.format = format; self.byteCount = byteCount; self.sourcePath = sourcePath
        self.repository = repository; self.revision = revision; self.modelID = modelID
        self.licenseID = licenseID; self.licenseAttribution = licenseAttribution
        self.state = state; self.usedBy = usedBy
    }
}

public struct EDAProjectAssetIssue: Codable, Hashable, Sendable {
    public let code: String
    public let severity: EDALibraryNotice.Severity
    public let footprintID: UUID?
    public let modelID: String?
    public let fileName: String
    public let detail: String
    public init(code: String, severity: EDALibraryNotice.Severity, footprintID: UUID?,
                modelID: String?, fileName: String, detail: String) {
        self.code = code; self.severity = severity; self.footprintID = footprintID
        self.modelID = modelID; self.fileName = fileName; self.detail = detail
    }
}

public struct EDAProjectAssetReport: Codable, Hashable, Sendable {
    public let referencedCount: Int
    public let availableCount: Int
    public let embeddedCount: Int
    public let cachedCount: Int
    public let missingCount: Int
    public let embeddedBytes: Int
    public let canReopenOffline: Bool
    public let assets: [EDAProjectAssetSummary]
    public let issues: [EDAProjectAssetIssue]
    public init(referencedCount: Int, availableCount: Int, embeddedCount: Int, cachedCount: Int,
                missingCount: Int, embeddedBytes: Int, canReopenOffline: Bool,
                assets: [EDAProjectAssetSummary], issues: [EDAProjectAssetIssue]) {
        self.referencedCount = referencedCount; self.availableCount = availableCount
        self.embeddedCount = embeddedCount; self.cachedCount = cachedCount
        self.missingCount = missingCount; self.embeddedBytes = embeddedBytes
        self.canReopenOffline = canReopenOffline; self.assets = assets; self.issues = issues
    }
    public static let empty = EDAProjectAssetReport(referencedCount: 0, availableCount: 0,
        embeddedCount: 0, cachedCount: 0, missingCount: 0, embeddedBytes: 0,
        canReopenOffline: true, assets: [], issues: [])
}

/// Pure verification and collection rules for portable `.floeeda` 3D assets.
/// Missing or unverifiable models are reported explicitly; they are never
/// replaced with guessed geometry or silently marked as available.
public enum EDAPortableAssets {
    public static let maximumAssets = EDBoard3DModelBudget.uniqueModels
    public static let maximumTotalBytes = 128 * 1_024 * 1_024
    /// Base64 expands raw bytes by 4/3; 40 MiB keeps workspace `.floeeda`
    /// snapshots below the 64 MiB workspace binary file limit with headroom.
    public static let workspaceMaximumTotalBytes = 40 * 1_024 * 1_024
    public static let maximumEnvelopeBytes = 192 * 1_024 * 1_024
    public static let supportedFormats: Set<String> = [
        "step", "stp", "stpz", "wrl", "wrz", "glb", "gltf", "obj", "stl", "iges", "igs"
    ]

    public struct Options: Sendable {
        public var maximumAssets: Int
        public var maximumTotalBytes: Int
        public init(maximumAssets: Int = EDAPortableAssets.maximumAssets,
                    maximumTotalBytes: Int = EDAPortableAssets.maximumTotalBytes) {
            self.maximumAssets = maximumAssets; self.maximumTotalBytes = maximumTotalBytes
        }
        public static let workspace = Options(maximumTotalBytes: workspaceMaximumTotalBytes)
    }

    public struct LoadedModel: Sendable {
        public let data: Data
        public let licenseID: String?
        public let licenseAttribution: String?
        public let licenseURL: String?
        public let modifications: String?
        public init(data: Data, licenseID: String? = nil, licenseAttribution: String? = nil,
                    licenseURL: String? = nil, modifications: String? = nil) {
            self.data = data; self.licenseID = licenseID; self.licenseAttribution = licenseAttribution
            self.licenseURL = licenseURL; self.modifications = modifications
        }
    }

    /// All model references reachable from placed definitions and embedded
    /// library snapshots, deduplicated by exact content/source identity.
    public static func allReferences(in project: EDAProject) -> [EDAFootprintModelReference] {
        var definitions = project.footprints
        for (key, text) in project.preservedSource.sorted(by: { $0.key < $1.key })
        where key.hasPrefix("library/snapshots/") {
            guard let data = text.data(using: .utf8),
                  let snapshot = try? JSONDecoder().decode(EDALibrarySnapshot.self, from: data),
                  (try? snapshot.validate()) != nil,
                  let footprint = snapshot.part.footprint else { continue }
            definitions.append(footprint)
        }
        var seen = Set<String>()
        var result: [EDAFootprintModelReference] = []
        for definition in definitions.sorted(by: { $0.id.uuidString < $1.id.uuidString }) {
            for reference in definition.modelReferences ?? [] where seen.insert(reference.renderKey).inserted {
                result.append(reference)
            }
        }
        return result
    }

    public static func validate(_ assets: [EDAProjectAsset],
                                options: Options = Options()) throws -> [EDAProjectAsset] {
        guard assets.count <= options.maximumAssets else {
            throw EDAError.invalid("portable asset count limit")
        }
        var total = 0, seenSHA = Set<String>(), seenRender = Set<String>()
        var ordered: [EDAProjectAsset] = []
        for asset in assets {
            try asset.validate()
            guard seenSHA.insert(asset.sha256).inserted else {
                throw EDAError.duplicate("portable asset digest")
            }
            let identity = (asset.gitBlobSHA1 ?? asset.sha256) + "/" + asset.fileName
            guard seenRender.insert(identity).inserted else {
                throw EDAError.duplicate("portable asset file identity")
            }
            guard asset.byteCount <= options.maximumTotalBytes - total else {
                throw EDAError.invalid("portable asset total byte limit")
            }
            total += asset.byteCount
            ordered.append(asset)
        }
        return ordered.sorted { $0.sha256 < $1.sha256 }
    }

    /// Builds the optional envelope asset list from verified local bytes.
    /// References whose bytes cannot be verified or exceed the budget remain
    /// in the project as metadata and produce explicit report issues.
    public static func collect(project: EDAProject, options: Options = Options(),
                               load: (EDAFootprintModelReference) throws -> LoadedModel?) -> (assets: [EDAProjectAsset], report: EDAProjectAssetReport) {
        let references = allReferences(in: project)
        var assets: [EDAProjectAsset] = [], issues: [EDAProjectAssetIssue] = []
        var summaries: [EDAProjectAssetSummary] = []
        var total = 0, available = 0
        let usage = usageByRenderKey(project)
        for reference in references {
            let users = usage[reference.renderKey] ?? []
            guard !users.isEmpty else { continue }
            guard reference.gitBlobSHA1 != nil || reference.sha256 != nil else {
                issues.append(.init(code: "unverified_model_reference", severity: .warning, footprintID: nil,
                    modelID: reference.modelID, fileName: reference.fileName,
                    detail: "The footprint reference has no pinned Git object or SHA-256; it cannot be embedded as verified offline content."))
                summaries.append(summary(reference, state: "unverified", users: users))
                continue
            }
            do {
                guard let loaded = try load(reference), !loaded.data.isEmpty else {
                    issues.append(.init(code: "missing_model", severity: .warning, footprintID: nil,
                        modelID: reference.modelID, fileName: reference.fileName,
                        detail: "No verified local model bytes are available; the model remains a lazy remote reference."))
                    summaries.append(summary(reference, state: "missing", users: users))
                    continue
                }
                if let declared = reference.byteCount, declared != loaded.data.count {
                    throw EDAError.invalid("model byte count differs from its reference")
                }
                let attribution = loaded.licenseAttribution ?? reference.licenseAttribution ?? ""
                let licenseID = loaded.licenseID ?? reference.licenseSourceID ?? "source-license"
                let asset = try EDAProjectAsset.make(from: reference, data: loaded.data,
                    licenseID: licenseID, licenseAttribution: attribution,
                    licenseURL: loaded.licenseURL, modifications: loaded.modifications)
                guard asset.matches(reference) else {
                    throw EDAError.invalid("model bytes do not match the footprint reference identity")
                }
                guard assets.count < options.maximumAssets, asset.byteCount <= options.maximumTotalBytes - total else {
                    issues.append(.init(code: "asset_budget_exceeded", severity: .warning, footprintID: nil,
                        modelID: reference.modelID, fileName: reference.fileName,
                        detail: "Verified model bytes exceed the portable envelope budget; the reference remains lazy."))
                    summaries.append(summary(reference, state: "notEmbeddedBudget", users: users))
                    continue
                }
                assets.append(asset); total += asset.byteCount; available += 1
                summaries.append(summary(reference, state: "embedded", users: users, byteCount: asset.byteCount, sha256: asset.sha256))
            } catch {
                issues.append(.init(code: "asset_verification_failed", severity: .warning, footprintID: nil,
                    modelID: reference.modelID, fileName: reference.fileName,
                    detail: String(describing: error)))
                summaries.append(summary(reference, state: "invalid", users: users))
            }
        }
        let report = EDAProjectAssetReport(referencedCount: summaries.count,
            availableCount: available, embeddedCount: assets.count, cachedCount: 0,
            missingCount: issues.filter { $0.code == "missing_model" || $0.code == "asset_verification_failed" }.count,
            embeddedBytes: total, canReopenOffline: issues.isEmpty, assets: summaries, issues: issues)
        return (assets.sorted { $0.sha256 < $1.sha256 }, report)
    }

    /// Inspects a reopened project against its embedded envelope assets and an
    /// optional already-installed local cache lookup.
    public static func inspect(project: EDAProject, embedded: [EDAProjectAsset] = [],
                               isCached: (EDAFootprintModelReference) -> Bool = { _ in false }) -> EDAProjectAssetReport {
        let references = allReferences(in: project)
        let usage = usageByRenderKey(project)
        var issues: [EDAProjectAssetIssue] = [], summaries: [EDAProjectAssetSummary] = []
        var embeddedCount = 0, cachedCount = 0, available = 0, missing = 0, embeddedBytes = 0
        let validEmbedded = (try? validate(embedded)) ?? []
        for reference in references {
            let users = usage[reference.renderKey] ?? []
            guard !users.isEmpty else { continue }
            let matched = validEmbedded.filter { $0.matches(reference) }
            let cached = isCached(reference)
            if matched.count > 1 {
                issues.append(.init(code: "ambiguous_embedded_asset", severity: .blocking, footprintID: nil,
                    modelID: reference.modelID, fileName: reference.fileName,
                    detail: "Multiple embedded payloads match one footprint model reference."))
                summaries.append(summary(reference, state: "ambiguous", users: users))
                continue
            }
            if let asset = matched.first {
                embeddedCount += 1; embeddedBytes += asset.byteCount; available += 1
                if cached { cachedCount += 1 }
                summaries.append(summary(reference, state: cached ? "embeddedAndCached" : "embedded",
                                         users: users, byteCount: asset.byteCount, sha256: asset.sha256))
            } else if cached {
                cachedCount += 1; available += 1
                summaries.append(summary(reference, state: "cached", users: users))
            } else {
                missing += 1
                let unpinned = reference.gitBlobSHA1 == nil && reference.sha256 == nil
                issues.append(.init(code: unpinned ? "unverified_model_reference" : "missing_model",
                    severity: unpinned ? .information : .warning, footprintID: nil,
                    modelID: reference.modelID, fileName: reference.fileName,
                    detail: unpinned
                        ? "The footprint model reference is not pinned to a verified Git object or SHA-256."
                        : "The verified model is neither embedded in this file nor installed in the local cache."))
                summaries.append(summary(reference, state: unpinned ? "unverified" : "missing", users: users))
            }
        }
        return EDAProjectAssetReport(referencedCount: available + missing,
            availableCount: available, embeddedCount: embeddedCount, cachedCount: cachedCount,
            missingCount: missing, embeddedBytes: embeddedBytes,
            canReopenOffline: missing == 0 && !issues.contains { $0.severity == .blocking },
            assets: summaries, issues: issues)
    }

    private static func usageByRenderKey(_ project: EDAProject) -> [String: [String]] {
        var result: [String: [String]] = [:]
        let components = Dictionary(project.components.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for footprint in project.footprints {
            let placed = project.boards.flatMap(\.footprints).filter { $0.definitionID == footprint.id }
            let logical = project.components.filter { $0.footprintID == footprint.id }
            var labels = placed.map { instance -> String in
                if let component = instance.componentID.flatMap({ components[$0] }) { return component.reference }
                return instance.reference.isEmpty ? footprint.name : instance.reference
            }
            for component in logical where !labels.contains(component.reference) { labels.append(component.reference) }
            if labels.isEmpty { labels = [footprint.name] }
            for reference in footprint.modelReferences ?? [] {
                result[reference.renderKey, default: []].append(contentsOf: labels)
            }
        }
        return result
    }

    private static func summary(_ reference: EDAFootprintModelReference, state: String,
                                users: [String], byteCount: Int? = nil, sha256: String? = nil) -> EDAProjectAssetSummary {
        .init(sha256: sha256 ?? reference.sha256, gitBlobSHA1: reference.gitBlobSHA1,
              fileName: reference.fileName, format: reference.format, byteCount: byteCount ?? reference.byteCount,
              sourcePath: reference.sourcePath, repository: reference.repository, revision: reference.revision,
              modelID: reference.modelID, licenseID: reference.licenseSourceID,
              licenseAttribution: reference.licenseAttribution, state: state,
              usedBy: Array(Set(users)).sorted())
    }
}

/// Shared budget constant kept in Core so the envelope limit matches the UI
/// scene budget without importing UI into Core.
public enum EDBoard3DModelBudget {
    public static let uniqueModels = 48
}
