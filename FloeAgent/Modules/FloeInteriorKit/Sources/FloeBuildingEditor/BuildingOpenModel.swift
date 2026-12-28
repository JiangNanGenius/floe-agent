// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import FloeBuildingAssets
import FloeInteriorCore

extension BuildingOpenAsset {
    struct BaseColor: Sendable {
        let pin: BuildingFurnitureCollection.Pin
        let author: String
    }

    // The two reviewed JPEGs are the only additional network inputs.
    // Neither a USD material nor a project may supply a URL or path.
    var baseColor: BaseColor? {
        switch self {
        case .table:
            .init(pin: .init(size: 138301, hash: "ef587bffaf9f65ec81e0777fa6f25d835ed354cef055669c8a783086fd45b9dd"),
                  author: "Ulan Cabanilla")
        case .chair:
            .init(pin: .init(size: 91518, hash: "343990f764790da1149485a422dee2bc6797945a6af06a37d02d7a7de041acf5"),
                  author: "James Ray Cock")
        default: nil
        }
    }
    var colorFile: String { id + "_diff_1k.jpg" }
    var colorURL: URL {
        URL(string: "https://dl.polyhaven.org/file/ph-assets/Models/jpg/1k/\(id)/\(colorFile)")!
    }
    var materialData: Data {
        Data("newmtl wood_or_fabric\nKd 1 1 1\nmap_Kd \(colorFile)\n".utf8)
    }
    var downloadSize: Int { pin.size + (baseColor?.pin.size ?? 0) }
    var geometryVersion: String { "1-" + String(pin.hash.prefix(12)) }
    var version: String {
        guard let color = baseColor else { return geometryVersion }
        return "2-\(pin.hash.prefix(12))-\(color.pin.hash.prefix(12))"
    }
    var editions: [BuildingOpenModel] {
        guard isModel else { return [] }
        let current = BuildingOpenModel(self)
        return baseColor == nil ? [current] : [current, BuildingOpenModel(self, geometryOnly: true)]
    }
}

/// Freeze the user's choice before any asynchronous work. Old editions are
/// offered only when the exact project pin or installed version already exists.
struct BuildingOpenModel: Sendable, Identifiable {
    let asset: BuildingOpenAsset
    let legacy: Bool
    init(_ asset: BuildingOpenAsset, geometryOnly: Bool = false) {
        self.asset = asset
        legacy = geometryOnly && asset.baseColor != nil
    }

    static func installed(_ row: FurnitureAssetSummary) -> Self? {
        guard row.assetID.hasPrefix("floe.polyhaven."),
              let item = BuildingOpenAsset.allCases.first(where: { $0.assetID == row.assetID && $0.isModel })
        else { return nil }
        return item.editions.first { $0.version == row.version }
    }

    var assetID: String { asset.assetID }
    var version: String { legacy ? asset.geometryVersion : asset.version }
    var id: String { asset.id + (legacy ? ".geometry" : "") }
    var textured: Bool { !legacy && asset.baseColor != nil }

    func name(chinese: Bool) -> String {
        let label = asset.name(chinese: chinese)
        return legacy ? label + (chinese ? "（旧版无贴图）" : " (legacy, untextured)") : label
    }

    func provenance(mainSHA: String) -> FurnitureAssetProvenance {
        var origin = asset.geometryProvenance
        guard textured, let color = asset.baseColor else { return origin }
        origin.attribution = .init(author: color.author, title: asset.name(chinese: false),
            sourceURL: asset.source.absoluteString,
            notice: "USDC SHA-256 \(asset.pin.hash) · \(asset.colorURL.absoluteString) SHA-256 \(color.pin.hash) · Converted OBJ SHA-256 \(mainSHA)")
        return origin
    }

    /// Called only after library.open or FurnitureAssetOfflineCopy has verified
    /// the manifest and all files. The project pin binds the derived OBJ, not
    /// the source USDC. Dependency order is immaterial.
    func validate(_ bundle: FurnitureAssetBundle) throws {
        let file = bundle.manifest
        let extent = file.sourceBounds.extent
        let bad = BuildingFurnitureInputError.wrongOfflinePin
        guard asset.isModel, file.assetID == assetID, file.version == version,
              file.admission == .ready, file.sourceBoundsUnit == .metre,
              file.sourceOrientation == asset.modelOrientation,
              file.provenance == provenance(mainSHA: file.mainFile.sha256),
              file.format == .obj, file.mainFile.sourceRelativePath == asset.id + ".obj",
              file.declaredDimensions == nil, asset.matchesModelSize(.init(extent.x, extent.y, extent.z))
        else { throw bad }
        guard textured, let color = asset.baseColor else {
            guard file.dependencies.isEmpty else { throw bad }
            return
        }
        let material = asset.materialData
        guard file.thumbnail == nil, file.licenseFile == nil, file.dependencies.count == 2,
              file.dependencies.contains(where: {
                  $0.role == .materialLibrary && $0.sourceRelativePath == asset.id + ".mtl" &&
                  $0.byteCount == material.count && $0.sha256 == BuildingFurnitureCollection.digest(material)
              }),
              file.dependencies.contains(where: {
                  $0.role == .texture && $0.sourceRelativePath == asset.colorFile &&
                  $0.byteCount == color.pin.size && $0.sha256 == color.pin.hash
              }) else { throw bad }
    }
}
#endif
