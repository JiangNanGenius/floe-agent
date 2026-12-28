// SPDX-License-Identifier: MPL-2.0
import Foundation
import CryptoKit
import FloeInteriorCore
import FloeBuildingAssets
#if os(iOS)
import FloeBuildingResources
#endif

/// Only the address book is installed. The app never unpacks arbitrary ZIP
/// paths or follows links supplied by project files.
struct BuildingFurnitureCollection: Sendable {
    struct Pin: Decodable, Sendable {
        let size: Int
        let hash: String
        func accepts(_ data: Data) -> Bool { data.count == size && digest(data) == hash }
    }

    /// The offsets belong to the exact, digest-checked upstream ZIP. Read
    /// only approved, bounded entries and verify each uncompressed payload.
    struct Member: Decodable, Sendable {
        let name, source, sha: String
        let offset, length, bytes: Int
        let compressed: Bool

        func extract(_ archive: Data) throws -> Data {
            guard (1...2_000_000).contains(bytes), (1...1_300_000).contains(length),
                  offset >= 0, offset <= archive.count - length else { throw CocoaError(.fileReadCorruptFile) }
            let stored = archive.subdata(in: offset..<(offset + length))
            let result = compressed ? try (stored as NSData).decompressed(using: .zlib) as Data : stored
            guard result.count == bytes, digest(result) == sha else { throw CocoaError(.fileReadCorruptFile) }
            return result
        }
    }

    struct Item: Identifiable, Decodable, Sendable {
        let id, zh, en, category, artist, sourceTitle, sourceID: String
        let dimensions: SIMD3<Double>
        let elevation: Double
        let path, contentSHA: String
        let rotation: [Double]
        let icon, model: Pin
        let members: [Member]
        var source: URL {
            URL(string: "https://www.sweethome3d.com/wp-content/themes/sweet-home-3d/theme/assets/models" + path + ".zip")!
        }
        var thumbnail: URL { source.deletingPathExtension().appendingPathExtension("png") }
        var assetID: String { "floe.sh3d." + id }
        var version: String { "1.9.3.2" }
        var scopia: Bool { id.hasPrefix("s") }
        var collection: String { scopia ? "Scopia" : "Blend Swap" }
        var license: String { scopia ? "CC-BY-3.0" : "CC0-1.0" }
        var credits: String {
            let link = scopia ? "https://creativecommons.org/licenses/by/3.0/" : "https://creativecommons.org/publicdomain/zero/1.0/"
            return "\(sourceTitle) (\(sourceID)) — \(artist) · \(license) \(link) · Sweet Home 3D 1.9.3 · \(source.absoluteString) · Floe: aligned to catalogue dimensions in mm, triangulated and repacked with adapted materials."
        }
        var provenance: FurnitureAssetProvenance {
            .init(source: "Sweet Home 3D 1.9.3 / " + collection, sourceReference: sourceID,
                  license: .init(identifier: license, evidence: .licenseFile, mayHost: .allowed,
                                 mayShareInProject: .allowed, basis: credits),
                  attribution: .init(author: artist, title: sourceTitle, sourceURL: source.absoluteString,
                                     notice: credits))
        }
        var declared: FurnitureDeclaredDimensions {
            .init(width: dimensions.x, depth: dimensions.y, height: dimensions.z, unit: .millimetre)
        }

        func validate(_ bundle: FurnitureAssetBundle) throws {
            let m = bundle.manifest
            guard m.assetID == assetID, m.version == version, m.admission == .ready, m.format == .obj,
                  m.provenance == provenance, m.sourceOrientation == .cadYUp,
                  m.sourceBoundsUnit == .millimetre, m.declaredDimensions == declared,
                  m.thumbnail?.sha256 == icon.hash, m.licenseFile?.sha256 == digest(Data(credits.utf8)),
                  contentSHA == Self.fingerprint(([m.mainFile] + m.dependencies).map { ($0.sourceRelativePath, $0.sha256) })
            else { throw CocoaError(.fileReadCorruptFile) }
        }

        static func fingerprint(_ entries: [(String, String)]) -> String {
            digest(Data(entries.map { $0.0 + "=" + $0.1 }.sorted().joined(separator: "\n").utf8))
        }

        func open(in library: FurnitureAssetLibrary, store: BuildingAssetTransport = .shared,
                  progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> FurnitureAssetBundle {
            let versions = try await library.versions(for: assetID)
            try Task.checkCancellation()
            if !versions.contains(where: { $0.version == version }) {
                let image = try await store.preview(self)
                let data = try await store.fetch(self, preview: false, progress: progress)
                let files = try converted(data)
                guard contentSHA == Self.fingerprint(files.map { ($0.key, digest($0.value)) })
                else { throw CocoaError(.fileReadCorruptFile) }
                await progress?(1)
                try Task.checkCancellation()
                let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                defer { try? FileManager.default.removeItem(at: folder) }
                for (name, payload) in files {
                    try Task.checkCancellation()
                    try payload.write(to: folder.appendingPathComponent(name), options: .withoutOverwriting)
                }
                try image.write(to: folder.appendingPathComponent("preview.png"), options: .withoutOverwriting)
                try Data(credits.utf8).write(to: folder.appendingPathComponent("LICENSE.txt"), options: .withoutOverwriting)
                try Task.checkCancellation()
                _ = try await library.importOBJ(sourceRootURL: folder, relativePath: "model.obj", assetID: assetID,
                    version: version, name: en, category: category, provenance: provenance, declaredDimensions: declared,
                    sourceBoundsUnit: .millimetre, sourceOrientation: .cadYUp,
                    thumbnailRelativePath: "preview.png", licenseFileRelativePath: "LICENSE.txt")
            }
            let bundle = try await library.open(assetID: assetID, version: version)
            try validate(bundle)
            return bundle
        }
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static let catalogHash = "934fc907ef8d6a56cdbb7acda85416361e757d105f0387a2b7010ae8b151974e"

    struct Routes: Decodable, Sendable {
        let catalog: String
        let routes: [String: String]

        func alternative(for item: Item, preview: Bool) -> URL? {
            let suffix = preview ? ".png" : ".zip"
            guard catalog == BuildingFurnitureCollection.catalogHash,
                  let path = routes[item.id + suffix], path.utf8.count <= 220,
                  path.hasSuffix(item.path + suffix), !path.contains("//"),
                  path.range(of: #"^/[A-Za-z0-9_/-]+/(scopia|blendswap-cc-0)/[A-Za-z0-9_-]+\.(zip|png)$"#,
                             options: .regularExpression) != nil,
                  let url = URL(string: "https://www.sweethome3d.com" + path),
                  url != (preview ? item.thumbnail : item.source) else { return nil }
            return url
        }
    }

    static let routeLimit = 256_000

    /// A delta can relocate approved bytes, never introduce a new item, file name or host.
    func verifiedRoutes(_ data: Data) -> Routes? {
        guard data.count <= Self.routeLimit,
              let value = try? JSONDecoder().decode(Routes.self, from: data),
              value.catalog == Self.catalogHash, value.routes.count <= items.count * 2 else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        for key in value.routes.keys {
            guard key.hasSuffix(".png") || key.hasSuffix(".zip"),
                  let item = byID[String(key.dropLast(4))],
                  value.alternative(for: item, preview: key.hasSuffix(".png")) != nil else { return nil }
        }
        return value
    }

    static func readRoutes(in directory: URL) -> Routes? {
        let file = directory.appendingPathComponent("routes.json")
        guard let data = try? Data(contentsOf: file), data.count <= routeLimit else { return nil }
        return try? JSONDecoder().decode(Routes.self, from: data)
    }

    let items: [Item]
    init(directory: URL) throws {
        let data = try Data(contentsOf: directory.appendingPathComponent("collection.json"))
        guard Self.digest(data) == Self.catalogHash else { throw CocoaError(.fileReadCorruptFile) }
        items = try JSONDecoder().decode([Item].self, from: data)
        guard Set(items.map(\.id)).count == items.count,
              items.allSatisfy({
                  $0.path.range(of: #"^/(scopia|blendswap-cc-0)/[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil &&
                  (1...1_300_000).contains($0.model.size) && (1...80_000).contains($0.icon.size)
              }) else { throw CocoaError(.fileReadCorruptFile) }
    }

    #if os(iOS)
    static let bundled = try? BuildingFurnitureCollection(directory: BuildingResourceCatalog.collectionDirectory())
    #endif
}
