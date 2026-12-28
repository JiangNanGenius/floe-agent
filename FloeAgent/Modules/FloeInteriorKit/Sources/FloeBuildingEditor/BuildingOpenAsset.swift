// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import CryptoKit
import Foundation
import ModelIO
import FloeBuildingAssets
import FloeInteriorCore

/// Only these reviewed, immutable CC0 originals can reach the importers.
/// Names, origins and file types are never supplied by a project.
enum BuildingOpenAsset: String, CaseIterable, Identifiable, Sendable {
    case table = "small_wooden_table_01"
    case chair = "dining_chair_02"
    case sofa = "Sofa_01"
    case gothicBed = "GothicBed_01"
    case nightstand = "ClassicNightstand_01"
    case woodenTable = "wooden_table_02"
    case tallShelf = "Shelf_01"
    case coffeeTable = "modern_coffee_table_01"
    case chineseSofa = "chinese_sofa"
    case dayBed = "vintage_day_bed"
    case woodenChair = "painted_wooden_chair_01"
    case stool = "wooden_stool_01"
    case rockingChair = "Rockingchair_01"
    case desk = "SchoolDesk_01"
    case chandelier = "chinese_chandelier"
    case pendant = "caged_hanging_light"
    case choppingBoard = "wooden_cutting_board"
    case pan = "brass_pan_01"
    case bowl = "wooden_bowl_01"
    case basket = "wicker_basket_01"
    case whiteTile = "long_white_tiles"
    case mosaic = "square_tiled_wall"
    case diagonal = "interior_tiles"
    case terazzo = "terrazzo_tiles"
    case granite = "granite_tile_02"
    case marble = "marble_01"
    case greyPlaster = "painted_plaster_wall"
    case linen = "rough_linen"
    case plank = "wooden_floor_02"
    case parquet = "herringbone_parquet"
    case brick = "red_brick_03"
    case plaster = "white_plaster_02"

    var id: String { rawValue }
    var isModel: Bool { triangles > 0 }
    var pin: (size: Int, hash: String) {
        switch self {
        case .table: (173908, "60c3b740077ddc1797ab46f47c6dcf988225d9b0341d4d1d2498f8b52d7fd15c")
        case .chair: (1578004, "aa091e82070c5679d22403212487675f940397a05ab2191879858457453f59df")
        case .sofa: (294048, "d165da153ba7ef6fd87752336f78427a91b82316a94524038138714c32a42f1f")
        case .gothicBed: (1309514, "0322d9f5149304ebd8705dbc363321b0036327f50084d64f648b7196ec0f7f57")
        case .nightstand: (146784, "da108234e1e5a6214aca7d4aedc24808c1c036ea8a4fd4eebc4514e73fd07174")
        case .woodenTable: (16081, "752be627b7b6f019b687db72edb31cd8ce699088bcf839764a392772dca1aeb5")
        case .tallShelf: (15471, "c31fdc0846ba6561a9afb62378c58522e4edad659c8090a512afcf2651aebc95")
        case .coffeeTable: (216458, "97b9d1feef9ec2bb6bc5b4548c1896e142a6ef8362312b064f9f358ced4114f1")
        case .chineseSofa: (44793, "fe22a3bfa80934d3362cff2f1ffc1ec1f1d2e8d314921343da08f7905804fbc3")
        case .dayBed: (157970, "5dd4d99e273cb96d8157589684bf7389d6bd6ecf1633f8452d289e04a97268ab")
        case .woodenChair: (41970, "229375fbadaffb29af679468386205d109aacfb5a59ac05c69cd5264fc6c71a2")
        case .stool: (531494, "6b2655df05fefb97643123afeb65335182f63c030a2ebfa691317b14093f7500")
        case .rockingChair: (578079, "f4c2abe12891e7a15e245772624be17bf1381b571d7541360ee0ea28fa2dca6e")
        case .desk: (210577, "55672eb31645eccd47035fa3ffc65c70472e48cec0d8f1158fe1712a4f8181ba")
        case .chandelier: (404548, "3ce203d67da262d41964613dc6e94c79740ab20a69131864edfd9a42144a3c67")
        case .pendant: (931044, "5919829d1629b6dc971ad4968edb990e913c25013a070b7dd96e30716efa7da6")
        case .choppingBoard: (176605, "8d29de5a163a47715b574cbd38f0aba5fe64b106a37e0c13b498e336648fa6a1")
        case .pan: (309908, "1fc0d3c87e5df9cc1e4b8e13a1ceba9449a3cb64ab76434aa7acee0cb69ec92e")
        case .bowl: (995915, "45848d8c23646137c569a42294e18d47bc52a252bbda2aa758af73c135c3e402")
        case .basket: (1047721, "823a2dd6d81f1234e5c7e51c58220df175531c560ea4386ba3b30fbf7964564c")
        case .whiteTile: (619644, "0aa70e14117e9b1fbf726868675f6afa8fd62a2691f7ba3964f47796df06cd9c")
        case .mosaic: (612989, "bfa0ca33f19bd896bd116a675839f459dcfcb1e53a79cb57d6da1073f2c3acd5")
        case .diagonal: (694562, "f267c4357e629f5ca2ab86f30da4fb0ae8c655a566cec6d81278df8d78dcca4a")
        case .terazzo: (1166107, "462e3e719cda0472a33152523cf5ca2fc660e1c5869348be1609ba3dca12a2ef")
        case .granite: (681382, "e1cfc5e6de6282f677cbffa736db8e56ea0983464599659164666d7900db7137")
        case .marble: (305029, "b10dabea976d68baa976a0d4e8dac58789df8d26a1b50697f320106f1b00a229")
        case .greyPlaster: (686726, "440310f05af089f2c93353167573403cbc3f805948203237b5d26431eeb9e19c")
        case .linen: (835801, "04897d7611d7390ddf5b2c6f7273f448dfc48341fdbd1f4f207fa30b331d7f57")
        case .plank: (729028, "82e56941b7554ad8069d3e5fffa149165b01f52bafa2f631f1618a6cf166fd88")
        case .parquet: (829046, "d6c66492a6c4cfd4e8ed18c9cdd4e0303f3de4e04613d2adca8bc2b8f2dd2350")
        case .brick: (694500, "9c58254c099b2d211478f50a427fcdde622af24249ff2e94da41fb836f8c857f")
        case .plaster: (527219, "a1ebbe091bd1ae93d2abd5de8d69f9003a8d0ee6532bcf9a87c2492c97051f23")
        }
    }
    var source: URL {
        let folder = isModel ? "Models/usd/1k" : "Textures/jpg/1k"
        let suffix = isModel ? "_1k.usdc" : "_diff_1k.jpg"
        return URL(string: "https://dl.polyhaven.org/file/ph-assets/\(folder)/\(id)/\(id)\(suffix)")!
    }
    var assetID: String { "floe.polyhaven." + id }
    var tileFile: String { "surface-" + pin.hash + ".jpg" }
    var dimensions: SIMD3<Double> {
        switch self {
        case .table: SIMD3(916.188, 439.962, 533.086)
        case .chair: SIMD3(433.570, 576.420, 973.378)
        case .sofa: SIMD3(1571.468, 658.015, 796.515)
        case .gothicBed: SIMD3(1493.751, 2040.005, 1533.84)
        case .nightstand: SIMD3(567.752, 424.192, 699.965)
        case .woodenTable: SIMD3(1134.416, 706.024, 799.543)
        case .tallShelf: SIMD3(1003.444, 256.979, 2080.31)
        case .coffeeTable: SIMD3(1201.83, 600.0, 390.0)
        case .chineseSofa: SIMD3(2285.43, 968.851, 860.019)
        case .dayBed: SIMD3(1972.555, 854.776, 1127.346)
        case .woodenChair: SIMD3(431.751, 539.824, 956.483)
        case .stool: SIMD3(425.356, 442.362, 437.352)
        case .rockingChair: SIMD3(708.128, 833.482, 994.931)
        case .desk: SIMD3(711.776, 545.968, 882.63)
        case .chandelier: SIMD3(878.393, 878.71, 748.21)
        case .pendant: SIMD3(1161.834, 314.896, 750.097)
        case .choppingBoard: SIMD3(449.889, 246.653, 41.253)
        case .pan: SIMD3(191.27, 449.664, 52.509)
        case .bowl: SIMD3(313.082, 309.143, 93.693)
        case .basket: SIMD3(383.224, 295.015, 117.423)
        case .whiteTile: SIMD3(1270.0, 1270.0, 0)
        case .mosaic: SIMD3(2000, 2000, 0)
        case .diagonal: SIMD3(1900.0, 1900.0, 0)
        case .terazzo: SIMD3(2000, 2000, 0)
        case .granite: SIMD3(1880.0, 1880.0, 0)
        case .marble: SIMD3(1500, 1500, 0)
        case .greyPlaster: SIMD3(2000, 2000, 0)
        case .linen: SIMD3(270.708, 271.3, 0)
        case .plank: SIMD3(1942.0, 1942.0, 0)
        case .parquet: SIMD3(3400.0, 3400.0, 0)
        case .brick, .plaster: SIMD3(1000, 1000, 0)
        }
    }
    func name(chinese: Bool) -> String {
        switch self {
        case .table: chinese ? "小木桌" : "Small wooden table"
        case .chair: chinese ? "餐椅" : "Dining chair"
        case .sofa: chinese ? "双人沙发" : "Two-seat sofa"
        case .gothicBed: chinese ? "哥特式木床" : "Gothic bed"
        case .nightstand: chinese ? "古典床头柜" : "Classic nightstand"
        case .woodenTable: chinese ? "长方桌" : "Rectangular wooden table"
        case .tallShelf: chinese ? "高书架" : "Tall shelf"
        case .coffeeTable: chinese ? "现代茶几" : "Modern coffee table"
        case .chineseSofa: chinese ? "中式围背沙发" : "Chinese sofa"
        case .dayBed: chinese ? "复古日床" : "Vintage daybed"
        case .woodenChair: chinese ? "木餐椅" : "Wooden dining chair"
        case .stool: chinese ? "圆木凳" : "Round wooden stool"
        case .rockingChair: chinese ? "木摇椅" : "Rocking chair"
        case .desk: chinese ? "单人课桌" : "School desk"
        case .chandelier: chinese ? "中式吊灯" : "Chinese pendant lantern"
        case .pendant: chinese ? "长条网罩吊灯" : "Caged pendant light"
        case .choppingBoard: chinese ? "砧板" : "Cutting board"
        case .pan: chinese ? "黄铜煎锅" : "Brass pan"
        case .bowl: chinese ? "自然边木碗" : "Live-edge wooden bowl"
        case .basket: chinese ? "藤编收纳篮" : "Wicker basket"
        case .whiteTile: chinese ? "长条白砖" : "White strip tiles"
        case .mosaic: chinese ? "条纹马赛克墙砖" : "Striped mosaic wall tiles"
        case .diagonal: chinese ? "斜铺地砖" : "Diagonal floor tiles"
        case .terazzo: chinese ? "水磨石砖" : "Terrazzo tiles"
        case .granite: chinese ? "拼花花岗岩砖" : "Patterned granite tiles"
        case .marble: chinese ? "米黄大理石" : "Beige marble"
        case .greyPlaster: chinese ? "灰色涂漆抹灰墙" : "Grey painted plaster"
        case .linen: chinese ? "浅蓝粗亚麻" : "Light blue linen"
        case .plank: chinese ? "拼板木地板" : "Wood plank flooring"
        case .parquet: chinese ? "人字拼木地板" : "Herringbone parquet"
        case .brick: chinese ? "红砖" : "Red brick"
        case .plaster: chinese ? "暖色抹灰" : "Warm plaster"
        }
    }
    var triangles: Int {
        switch self {
        case .chair: 22013
        case .table: 3410
        case .sofa: 4101
        case .gothicBed: 18741
        case .nightstand: 2002
        case .woodenTable: 196
        case .tallShelf: 182
        case .coffeeTable: 4504
        case .chineseSofa: 704
        case .dayBed: 2715
        case .woodenChair: 724
        case .stool: 10946
        case .rockingChair: 11866
        case .desk: 4162
        case .chandelier: 7828
        case .pendant: 22893
        case .choppingBoard: 3520
        case .pan: 4340
        case .bowl: 14122
        case .basket: 22276
        case .whiteTile: 0
        case .mosaic: 0
        case .diagonal: 0
        case .terazzo: 0
        case .granite: 0
        case .marble: 0
        case .greyPlaster: 0
        case .linen: 0
        case .plank: 0
        case .parquet: 0
        case .brick, .plaster: 0
        }
    }
    var category: String {
        switch self {
        case .chair: "seating"
        case .table: "table"
        case .sofa: "seating"
        case .gothicBed: "bed"
        case .nightstand: "storage"
        case .woodenTable: "table"
        case .tallShelf: "storage"
        case .coffeeTable: "table"
        case .chineseSofa: "seating"
        case .dayBed: "bed"
        case .woodenChair: "seating"
        case .stool: "seating"
        case .rockingChair: "seating"
        case .desk: "table"
        case .chandelier: "lighting"
        case .pendant: "lighting"
        case .choppingBoard: "kitchen"
        case .pan: "kitchen"
        case .bowl: "kitchen"
        case .basket: "storage"
        case .whiteTile: "wall"
        case .mosaic: "wall"
        case .diagonal: "tile"
        case .terazzo: "tile"
        case .granite: "stone"
        case .marble: "stone"
        case .greyPlaster: "paint"
        case .linen: "fabric"
        case .plank: "wood"
        case .parquet: "wood"
        case .brick, .plaster: "surface"
        }
    }
    func matches(_ input: String) -> Bool {
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || [id, name(chinese: true), name(chinese: false), category, "Poly Haven"]
            .contains { $0.localizedCaseInsensitiveContains(q) }
    }
    var modelOrientation: FurnitureSourceOrientation { .rotation3x3([1,0,0,0,0,-1,0,1,0]) }

    func matchesModelSize(_ metres: SIMD3<Double>) -> Bool {
        let measured = metres * 1000
        return isModel && (0..<3).allSatisfy { abs(measured[$0] - dimensions[$0]) < 0.1 }
    }

    var geometryProvenance: FurnitureAssetProvenance {
        FurnitureAssetProvenance(
            source: "Poly Haven", sourceReference: "https://polyhaven.com/a/" + id,
            license: .init(identifier: "CC0-1.0", evidence: .recordedStatement, mayHost: .allowed,
                           mayShareInProject: .allowed, basis: "https://polyhaven.com/license"),
            attribution: .init(title: name(chinese: false), sourceURL: source.absoluteString,
                               notice: "Geometry only · SHA-256 " + pin.hash))
    }

    func accepts(_ data: Data) -> Bool {
        data.count == pin.size && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == pin.hash
    }
}

/// Project operations own cancellation. Only verified bytes become reusable.
/// Independent of a view or the installed plugin catalog.
actor BuildingOpenAssetStore {
    static let shared = BuildingOpenAssetStore()
    private let directory: URL
    private let transport: BuildingAssetTransport
    private let offlineOnly: Bool
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Building/OpenAssets"),
         configuration: URLSessionConfiguration = .ephemeral, offlineOnly: Bool = false) {
        self.offlineOnly = offlineOnly
        self.directory = directory
        self.transport = BuildingAssetTransport(configuration: configuration)
    }

    private func read(_ item: BuildingOpenAsset, at url: URL) -> Data? {
        read(.init(size: item.pin.size, hash: item.pin.hash), at: url)
    }

    private func read(_ pin: BuildingFurnitureCollection.Pin, at url: URL) -> Data? {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == pin.size,
              let data = try? Data(contentsOf: url), pin.accepts(data) else { return nil }
        return data
    }

    // Write only into the unique checkpoint snapshot. Never overwrite
    // unfamiliar files, touch an earlier generation or go online on save.
    @discardableResult
    func includeSurfaces(ids: Set<String>, in snapshot: URL, resident: [String: Data] = [:],
                         previous: URL? = nil) throws -> Set<String> {
        var missing = Set<String>()
        for item in BuildingOpenAsset.allCases where !item.isModel && ids.contains(item.assetID) {
            try Task.checkCancellation()
            let dest = snapshot.appendingPathComponent(item.tileFile)
            if read(item, at: dest) != nil { continue }
            let retained = resident[item.assetID].flatMap { item.accepts($0) ? $0 : nil }
            guard let bytes = retained
                    ?? previous.flatMap({ read(item, at: $0.appendingPathComponent(item.tileFile)) })
                    ?? read(item, at: directory.appendingPathComponent(item.pin.hash)) else {
                missing.insert(item.assetID)
                continue
            }
            try Task.checkCancellation()
            try bytes.write(to: dest, options: .withoutOverwriting)
        }
        return missing
    }

    static func allowsFallback(_ missing: Set<String>, for current: [InteriorWallFinishAssignment],
                               from baseline: [InteriorWallFinishAssignment]) -> Bool {
        var old: [UUID: InteriorWallFinishAssignment] = [:]
        for row in baseline { guard old.updateValue(row, forKey: row.wallID) == nil else { return false } }
        for row in current {
            if let id = row.left, missing.contains(id), old[row.wallID]?.left != id { return false }
            if let id = row.right, missing.contains(id), old[row.wallID]?.right != id { return false }
        }
        return true
    }

    func load(_ item: BuildingOpenAsset, offline: Bool = false, project: URL? = nil,
              progress: (@MainActor @Sendable (Double) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        if !item.isModel, let project, let bytes = read(item, at: project.appendingPathComponent(item.tileFile)) {
            return bytes
        }
        return try await loadPinned(item.source, pin: .init(size: item.pin.size, hash: item.pin.hash),
                                    offline: offline, progress: progress)
    }

    private func loadPinned(_ url: URL, pin: BuildingFurnitureCollection.Pin, offline: Bool,
                            progress: (@MainActor @Sendable (Double) -> Void)?) async throws -> Data {
        try Task.checkCancellation()
        let file = directory.appendingPathComponent(pin.hash)
        if let data = read(pin, at: file) { return data }
        guard !offline, !offlineOnly else { throw CocoaError(.fileNoSuchFile) }
        let data = try await transport.download(url, size: pin.size, progress: progress)
        guard pin.accepts(data) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return data
    }

    func importModel(_ item: BuildingOpenAsset, into library: FurnitureAssetLibrary,
                     chinese: Bool, progress: (@MainActor @Sendable (Double) -> Void)? = nil)
        async throws -> FurnitureAssetBundle {
        guard item.isModel else { throw CocoaError(.fileReadUnsupportedScheme) }
        let edition = BuildingOpenModel(item)
        if try await library.versions(for: item.assetID).contains(where: { $0.version == item.version }) {
            let saved = try await library.open(assetID: item.assetID, version: item.version)
            try edition.validate(saved)
            return saved
        }
        let fraction = Double(item.pin.size) / Double(item.downloadSize)
        let data = try await load(item) { value in progress?(value * fraction) }
        var jpeg: Data?
        if let color = item.baseColor {
            await progress?(fraction)
            jpeg = try await loadPinned(item.colorURL, pin: color.pin, offline: false) { value in
                progress?(fraction + (1 - fraction) * value)
            }
        }
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (obj, mainSHA) = try Self.convert(item, data: data, jpeg: jpeg, in: folder)
        try Task.checkCancellation()
        let published = try await library.importOBJ(sourceRootURL: folder, relativePath: obj.lastPathComponent,
                                    assetID: item.assetID, version: item.version, name: item.name(chinese: chinese),
                                    category: item.category, provenance: edition.provenance(mainSHA: mainSHA),
                                    sourceBoundsUnit: .metre, sourceOrientation: item.modelOrientation)
        let bundle = try await library.open(assetID: item.assetID, version: item.version)
        guard bundle.manifestSHA256 == published.manifestSHA256,
              bundle.manifest.mainFile.sha256 == mainSHA else { throw CocoaError(.fileReadCorruptFile) }
        try edition.validate(bundle)
        try Task.checkCancellation()
        await progress?(1)
        return bundle
    }

    /// Only the reviewed single-mesh Z-up originals are admitted. Keep the
    /// source in metres. The existing placement planner converts units once.
    private static func convert(_ item: BuildingOpenAsset, data: Data, jpeg: Data?, in folder: URL) throws -> (URL, String) {
        let bad = CocoaError(.fileReadCorruptFile)
        guard item.isModel, item.accepts(data), MDLAsset.canImportFileExtension("usdc") else { throw bad }
        let input = folder.appendingPathComponent(item.id + "_1k.usdc")
        try data.write(to: input, options: .withoutOverwriting)
        let asset = MDLAsset(url: input)
        let faces = item.triangles
        let meshes = asset.childObjects(of: MDLMesh.self)
        guard meshes.count == 1, let mesh = meshes.first as? MDLMesh,
              let groups = mesh.submeshes as? [MDLSubmesh], groups.count == 1,
              groups[0].geometryType == .triangles, groups[0].indexCount == 3 * faces,
              mesh.vertexCount > 0, mesh.vertexCount <= 3 * faces else { throw bad }
        try Task.checkCancellation()
        if let color = item.baseColor {
            guard let jpeg, color.pin.accepts(jpeg) else { throw bad }
            let bytes = try BuildingOpenTextureOBJ.make(item, mesh: mesh, group: groups[0])
            try Task.checkCancellation()
            let output = folder.appendingPathComponent(item.id + ".obj")
            try jpeg.write(to: folder.appendingPathComponent(item.colorFile), options: .withoutOverwriting)
            try item.materialData.write(to: folder.appendingPathComponent(item.id + ".mtl"), options: .withoutOverwriting)
            try bytes.write(to: output, options: .withoutOverwriting)
            return (output, BuildingFurnitureCollection.digest(bytes))
        }
        guard jpeg == nil, MDLAsset.canExportFileExtension("obj") else { throw bad }
        let exported = folder.appendingPathComponent("mesh.obj")
        try asset.export(to: exported)
        guard let length = try exported.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...16_777_216).contains(length) else { throw bad }
        let raw = try String(contentsOf: exported, encoding: .utf8)
        var lo = SIMD3<Double>(repeating: .infinity), hi = -lo
        var vertices = 0, triangles = 0, obj = ""
        // No material file, texture reference or other OBJ directive escapes staging.
        for line in raw.split(whereSeparator: \.isNewline) {
            guard line.first == "v" || line.first == "f" else { continue }
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.first == "v" {
                let xyz = parts.dropFirst().compactMap { Double($0) }
                guard parts.count == 4, xyz.count == 3, xyz.allSatisfy({ $0.isFinite && abs($0) <= 5 }),
                      vertices < 3 * faces else { throw bad }
                for i in 0..<3 { lo[i] = min(lo[i], xyz[i]); hi[i] = max(hi[i], xyz[i]) }
                obj += "v " + parts.dropFirst().joined(separator: " ") + "\n"
                vertices += 1
            } else if parts.first == "f" {
                let indices = parts.dropFirst().compactMap { Int($0.prefix(while: { $0 != "/" })) }
                guard parts.count == 4, Set(indices).count == 3,
                      indices.allSatisfy({ $0 > 0 && $0 <= vertices }), triangles < faces else { throw bad }
                obj += "f " + indices.map(String.init).joined(separator: " ") + "\n"
                triangles += 1
            }
            if (vertices + triangles).isMultiple(of: 1024) { try Task.checkCancellation() }
        }
        guard triangles == faces, item.matchesModelSize(hi - lo)
        else { throw bad }
        let output = folder.appendingPathComponent(item.id + ".obj")
        let bytes = Data(obj.utf8)
        try bytes.write(to: output, options: .withoutOverwriting)
        return (output, BuildingFurnitureCollection.digest(bytes))
    }
}
#endif
