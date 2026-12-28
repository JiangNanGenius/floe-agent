// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import CryptoKit
import FloeInteriorCore
import FloeBuildingAssets
import FloeBuildingResources

/// A small real source package, not a pre-admitted native model. The same
/// asset library and native admission path used for user imports must process
/// it before it can be placed in a project.
struct BuildingStarterFurniture {
    let directory: URL
    let assetID = "floe.starter.absfrm.armchair"
    let version = "1.9.3"
    let primaryRelativePath = "armchair.obj"
    let licenseRelativePath = "BLENDSWAP_LICENSE.txt"
    let dimensions = FurnitureDeclaredDimensions(width: 594, depth: 627, height: 1050, unit: .millimetre)
    let orientation: FurnitureSourceOrientation = .cadYUp

    var provenance: FurnitureAssetProvenance {
        .init(source: "Sweet Home 3D BlendSwap CC0 subset 1.9.3",
              sourceReference: "http://www.blendswap.com/blends/view/54641",
              license: .init(identifier: "CC0-1.0", evidence: .licenseFile,
                             mayHost: .allowed, mayShareInProject: .allowed,
                             basis: "Original Blend Swap CC0 notice retained with the source files."),
              attribution: .init(author: "absfrm", title: "chair",
                                 sourceURL: "http://www.blendswap.com/blends/view/54641"))
    }

    func importInto(_ library: FurnitureAssetLibrary) async throws -> FurnitureAssetVersion {
        try await library.importOBJ(sourceRootURL: directory, relativePath: primaryRelativePath,
                                    assetID: assetID, version: version, name: "Armchair", category: "seating",
                                    provenance: provenance, declaredDimensions: dimensions,
                                    sourceBoundsUnit: nil, sourceOrientation: orientation,
                                    licenseFileRelativePath: licenseRelativePath)
    }

    static func armchair() throws -> Self {
        let directory=try BuildingResourceCatalog.starterArmchairDirectory()
        let expected = [
            "armchair.obj": "4da2ca4ee1b573dfd5feaee4b689794a362f8da6df2f89adb79886c4ab8cd0ce",
            "armchair.mtl": "84bc77ecd7fff853255c51c5022707814e8a588dc53cb22be5db63b74e445223"
        ]
        for (name, hash) in expected {
            let url = directory.appendingPathComponent(name)
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= 512 * 1024 else {
                throw CocoaError(.fileReadCorruptFile)
            }
            let actual = SHA256.hash(data: try Data(contentsOf: url)).map {String(format: "%02x", $0)}.joined()
            guard actual == hash else {throw CocoaError(.fileReadCorruptFile)}
        }
        let notice = try String(contentsOf: directory.appendingPathComponent("BLENDSWAP_LICENSE.txt"), encoding: .utf8)
        guard notice.contains("Creative Commons Zero (Public Domain)") else {throw CocoaError(.fileReadCorruptFile)}
        return .init(directory: directory)
    }
}

/// Original, self-contained furniture. Coordinates are millimetres, with
/// +Y up. The chooser and the imported mesh share these exact solids.
enum BuildingEssential: String, CaseIterable, Identifiable, Sendable {
    case bed, sofa, sideboard, table, chair
    var id: String { rawValue }
    var assetID: String { "floe.basic." + rawValue }
    var version: String { "1" }
    var category: String {
        switch self {
        case .bed: "bed"
        case .sofa, .chair: "seating"
        case .sideboard: "storage"
        case .table: "table"
        }
    }
    func name(chinese: Bool) -> String {
        switch self {
        case .bed: chinese ? "双人床" : "Double bed"
        case .sofa: chinese ? "双座布艺沙发" : "Loveseat"
        case .sideboard: chinese ? "双门餐边柜" : "Sideboard"
        case .table: chinese ? "餐桌" : "Dining table"
        case .chair: chinese ? "靠背椅" : "Side chair"
        }
    }

    struct Box: Sendable {
        let x, y, z, w, h, d: Int
        init(_ x: Int, _ y: Int, _ z: Int, _ w: Int, _ h: Int, _ d: Int) {
            self.x=x; self.y=y; self.z=z; self.w=w; self.h=h; self.d=d
        }
    }
    var boxes: [Box] {
        func legs(_ width: Int, _ depth: Int, _ height: Int, _ size: Int) -> [Box] {
            [18, width-18-size].flatMap { x in
                [18, depth-18-size].map { z in Box(x,0,z,size,height,size) }
            }
        }
        switch self {
        case .bed:
            return legs(1600,2100,135,70) + [
                Box(0,135,0,1600,180,2100), Box(0,315,0,1600,685,80),
                Box(30,315,80,1540,210,2000), Box(80,525,140,680,90,350),
                Box(840,525,140,680,90,350), Box(20,525,600,1560,60,1480)]
        case .sofa:
            return legs(1800,820,120,75) + [
                Box(0,120,0,1800,170,820), Box(0,290,0,155,330,820),
                Box(1645,290,0,155,330,820), Box(155,290,0,1490,530,160),
                Box(155,290,160,740,155,660), Box(905,290,160,740,155,660),
                Box(155,445,160,740,410,125), Box(905,445,160,740,410,125)]
        case .sideboard:
            return [Box(40,0,30,820,80,350),Box(0,80,0,900,820,400),
                    Box(0,80,400,448,820,20),Box(452,80,400,448,820,20),
                    Box(395,590,420,18,180,30),Box(487,590,420,18,180,30)]
        case .table:
            return legs(1400,800,705,65) + [Box(0,705,0,1400,45,800)]
        case .chair:
            return legs(460,500,410,38) + [
                Box(0,410,0,460,45,500),Box(18,455,18,38,245,38),
                Box(404,455,18,38,245,38),Box(0,700,18,460,155,38)]
        }
    }

    var dimensions: SIMD3<Double> {
        var bounds = SIMD3<Double>(repeating: 0)
        for box in boxes {
            bounds.x = max(bounds.x, Double(box.x + box.w))
            bounds.y = max(bounds.y, Double(box.z + box.d))
            bounds.z = max(bounds.z, Double(box.y + box.h))
        }
        return bounds
    }

    var geometry: Data {
        var text = ""
        for (index, b) in boxes.enumerated() {
            let points = [(0,0,0),(1,0,0),(1,1,0),(0,1,0),(0,0,1),(1,0,1),(1,1,1),(0,1,1)]
            for (x,y,z) in points {
                text += "v \(b.x + x*b.w) \(b.y + y*b.h) \(b.z + z*b.d)\n"
            }
            let base = 8 * index
            for (a,b,c,d) in [(1,4,3,2),(5,6,7,8),(1,2,6,5),(4,8,7,3),(1,5,8,4),(2,3,7,6)] {
                text += "f \(base+a) \(base+b) \(base+c)\nf \(base+a) \(base+c) \(base+d)\n"
            }
        }
        return Data(text.utf8)
    }

    var provenance: FurnitureAssetProvenance {
        .init(source: "Floe", license: .init(identifier: "LicenseRef-Floe-Basic",
            evidence: .recordedStatement, mayHost: .unknown, mayShareInProject: .allowed,
            basis: "Original generated geometry for use in Floe projects. Project sharing allowed."))
    }

    func validate(_ bundle: FurnitureAssetBundle) throws {
        let file = bundle.manifest
        let digest = SHA256.hash(data: geometry).map { String(format: "%02x", $0) }.joined()
        guard file.assetID == assetID, file.version == version, file.mainFile.sha256 == digest,
              file.dependencies.isEmpty, file.provenance == provenance,
              file.sourceOrientation == .cadYUp, file.sourceBoundsUnit == .millimetre else {
            throw CocoaError(.fileReadCorruptFile)
        }
    }

    func open(in library: FurnitureAssetLibrary) async throws -> FurnitureAssetBundle {
        try Task.checkCancellation()
        let versions = try await library.versions(for: assetID)
        if !versions.contains(where: { $0.version == version }) {
            try Task.checkCancellation()
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            defer { try? FileManager.default.removeItem(at: folder) }
            let file = rawValue + ".obj"
            try geometry.write(to: folder.appendingPathComponent(file), options: .withoutOverwriting)
            try Task.checkCancellation()
            _ = try await library.importOBJ(sourceRootURL: folder, relativePath: file,
                assetID: assetID, version: version, name: name(chinese: false), category: category,
                provenance: provenance, declaredDimensions: nil, sourceBoundsUnit: .millimetre,
                sourceOrientation: .cadYUp)
        }
        let bundle = try await library.open(assetID: assetID, version: version)
        try validate(bundle)
        return bundle
    }
}

// Original prebuilt fixtures use the same local units and library as the
// starter armchair. These are layout objects, with no manufacturing data.
struct BuildingLocalModel: Identifiable, Sendable {
    let id, assetID, zh, en, category, digest: String
    let size: Int
    let dimensions: SIMD3<Double>
    let version = "1.0.0"

    static let all: [Self] = [
        .init(id: "toilet_380", assetID: "floe.starter.original.toilet-380", zh: "连体坐便器", en: "Close-coupled toilet",
              category: "bathroom", digest: "acb92412cb4c1ec39dbbbce9dbfb319a9ea090a9398b9a35ff8ec8c3e611bda2",
              size: 98547, dimensions: .init(380, 690, 780)),
        .init(id: "vanity_800", assetID: "floe.starter.original.vanity-800", zh: "一体盆浴室柜", en: "Vanity with basin",
              category: "bathroom", digest: "bbcd0819c3a6740718be41425008bf609a896fa9970e21d5007bb97d666e48b9",
              size: 72109, dimensions: .init(800, 500, 1000)),
        .init(id: "bathtub_1700", assetID: "floe.starter.original.bathtub-1700", zh: "独立式浴缸", en: "Freestanding bathtub",
              category: "bathroom", digest: "7c3af0f3d2fcc93f6c0c6c54d46ff3dc24af6cf2be12d68a2b5cca3de847bccc",
              size: 62518, dimensions: .init(1700, 750, 580)),
        .init(id: "wardrobe_1200", assetID: "floe.starter.original.wardrobe-1200", zh: "双门衣柜", en: "Two-door wardrobe",
              category: "storage", digest: "001b35c4d5c916dfcb252edf89a043d0789e7af8b4c84207c64774e4c3605275",
              size: 24042, dimensions: .init(1200, 600, 2200)),
        .init(id: "base_cabinet_800", assetID: "floe.starter.original.base-cabinet-800", zh: "厨房地柜", en: "Kitchen base cabinet",
              category: "kitchen", digest: "947f7abab0f4839be35fa184788fd8366bcd7f20f3c931325a3d8980c1ea9ddd",
              size: 38949, dimensions: .init(800, 600, 900)),
        .init(id: "writing_desk_1200", assetID: "floe.starter.original.writing-desk-1200", zh: "三抽书桌", en: "Three-drawer writing desk",
              category: "table", digest: "76afdf4b5cb0f9e9ea1ac44b746ba3ed043e95b9f0b27810fd833feae7dfa00d",
              size: 51425, dimensions: .init(1200, 600, 750)),
        .init(id: "nightstand_450", assetID: "floe.starter.original.nightstand-450", zh: "单抽床头柜", en: "One-drawer nightstand",
              category: "storage", digest: "b6ec34c0060debbfc7ddc1e5f6c4b708efc8cca466ec1f5d6c38081b81ed44f9",
              size: 40328, dimensions: .init(450, 400, 500)),
        .init(id: "coffee_table_900", assetID: "floe.starter.original.coffee-table-900", zh: "双层茶几", en: "Two-tier coffee table",
              category: "table", digest: "eddf5c505e37d1d5785e9154e578a0f57f25affa30c6ccaf6b2a4e07b5e66b0c",
              size: 37093, dimensions: .init(900, 500, 400)),
        .init(id: "bookcase_800", assetID: "floe.starter.original.bookcase-800", zh: "五层书架", en: "Five-tier bookcase",
              category: "storage", digest: "9753143939c90eddb4f8a579b194090cc70102bfc8d4ba4b0d58a7fa0293d0b2",
              size: 38118, dimensions: .init(800, 300, 1800)),
    ]

    var provenance: FurnitureAssetProvenance {
        .init(source: "Floe original concept model", sourceReference: id,
              license: .init(identifier: "LicenseRef-Floe-Original", evidence: .recordedStatement,
                             mayHost: .unknown, mayShareInProject: .unknown,
                             basis: "Original local geometry. No public hosting decision recorded."))
    }
    var declared: FurnitureDeclaredDimensions {
        .init(width: dimensions.x, depth: dimensions.y, height: dimensions.z, unit: .millimetre)
    }

    func validate(_ bundle: FurnitureAssetBundle) throws {
        let m = bundle.manifest
        guard m.assetID == assetID, m.version == version, m.provenance == provenance,
              m.mainFile.sha256 == digest, m.mainFile.byteCount == size,
              m.sourceOrientation == .cadYUp, m.sourceBoundsUnit == .millimetre,
              m.dependencies.isEmpty, m.declaredDimensions == declared, m.format == .obj
        else { throw CocoaError(.fileReadCorruptFile) }
    }

    func open(in library: FurnitureAssetLibrary) async throws -> FurnitureAssetBundle {
        let versions = try await library.versions(for: assetID)
        try Task.checkCancellation()
        if !versions.contains(where: { $0.version == version }) {
            let url = try BuildingResourceCatalog.fixture(id)
            let info = try url.resourceValues(forKeys: [.isSymbolicLinkKey, .isRegularFileKey, .fileSizeKey])
            guard info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == size,
                  SHA256.hash(data: try Data(contentsOf: url)).map({ String(format: "%02x", $0) }).joined() == digest
            else { throw CocoaError(.fileReadCorruptFile) }
            try Task.checkCancellation()
            _ = try await library.importOBJ(sourceRootURL: url.deletingLastPathComponent(),
                relativePath: url.lastPathComponent, assetID: assetID, version: version, name: en,
                category: category, provenance: provenance, declaredDimensions: declared,
                sourceBoundsUnit: .millimetre, sourceOrientation: .cadYUp)
        }
        let bundle = try await library.open(assetID: assetID, version: version)
        try validate(bundle)
        return bundle
    }
}
#endif
