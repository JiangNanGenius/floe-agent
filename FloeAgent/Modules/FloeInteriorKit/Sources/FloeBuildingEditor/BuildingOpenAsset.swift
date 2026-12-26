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
    case brick = "red_brick_03"
    case plaster = "white_plaster_02"

    var id: String { rawValue }
    var isModel: Bool { self == .table || self == .chair }
    var pin: (size: Int, hash: String) {
        switch self {
        case .table: (173908, "60c3b740077ddc1797ab46f47c6dcf988225d9b0341d4d1d2498f8b52d7fd15c")
        case .chair: (1578004, "aa091e82070c5679d22403212487675f940397a05ab2191879858457453f59df")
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
    var version: String { "1-" + String(pin.hash.prefix(12)) }
    var tileFile: String { "surface-" + pin.hash + ".jpg" }
    var dimensions: SIMD3<Double> {
        switch self {
        case .table: SIMD3(916.188, 439.962, 533.086)
        case .chair: SIMD3(433.570, 576.420, 973.378)
        case .brick, .plaster: SIMD3(1000, 1000, 0)
        }
    }
    func name(chinese: Bool) -> String {
        switch self {
        case .table: chinese ? "小木桌" : "Small wooden table"
        case .chair: chinese ? "餐椅" : "Dining chair"
        case .brick: chinese ? "红砖" : "Red brick"
        case .plaster: chinese ? "暖色抹灰" : "Warm plaster"
        }
    }
    func matches(_ input: String) -> Bool {
        let q = input.trimmingCharacters(in: .whitespacesAndNewlines)
        return q.isEmpty || [id, name(chinese: true), name(chinese: false), "Poly Haven"]
            .contains { $0.localizedCaseInsensitiveContains(q) }
    }
    func accepts(_ data: Data) -> Bool {
        data.count == pin.size && SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() == pin.hash
    }
}

private final class BuildingAssetRequest: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) { completionHandler(nil) }
}

/// Project operations own cancellation. Only verified bytes become reusable.
/// Independent of a view or the installed plugin catalog.
actor BuildingOpenAssetStore {
    static let shared = BuildingOpenAssetStore()
    private let directory: URL
    private let configuration: URLSessionConfiguration
    init(directory: URL = URL.applicationSupportDirectory.appending(path: "Building/OpenAssets"),
         configuration: URLSessionConfiguration = .ephemeral) {
        self.directory = directory
        self.configuration = configuration
    }

    private func read(_ item: BuildingOpenAsset, at url: URL) -> Data? {
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, info.fileSize == item.pin.size,
              let data = try? Data(contentsOf: url), item.accepts(data) else { return nil }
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

    func load(_ item: BuildingOpenAsset, offline: Bool = false, project: URL? = nil) async throws -> Data {
        try Task.checkCancellation()
        if !item.isModel, let project, let bytes = read(item, at: project.appendingPathComponent(item.tileFile)) {
            return bytes
        }
        let file = directory.appendingPathComponent(item.pin.hash)
        if let data = read(item, at: file) { return data }
        guard !offline else { throw CocoaError(.fileNoSuchFile) }
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 25
        configuration.timeoutIntervalForResource = 90
        let session = URLSession(configuration: configuration, delegate: BuildingAssetRequest(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, result) = try await session.bytes(from: item.source)
        guard let response = result as? HTTPURLResponse, response.statusCode == 200,
              response.url == item.source,
              response.expectedContentLength < 0 || response.expectedContentLength == Int64(item.pin.size)
        else { throw URLError(.badServerResponse) }
        var data = Data()
        data.reserveCapacity(item.pin.size)
        for try await byte in stream {
            if data.count.isMultiple(of: 8192) { try Task.checkCancellation() }
            guard data.count < item.pin.size else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        guard item.accepts(data) else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        return data
    }

    func importModel(_ item: BuildingOpenAsset, into library: FurnitureAssetLibrary,
                     chinese: Bool) async throws -> FurnitureAssetBundle {
        guard item.isModel else { throw CocoaError(.fileReadUnsupportedScheme) }
        if try await library.list().contains(where: { $0.assetID == item.assetID && $0.version == item.version }) {
            return try await library.open(assetID: item.assetID, version: item.version)
        }
        let data = try await load(item)
        try Task.checkCancellation()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let obj = try Self.convert(item, data: data, in: folder)
        try Task.checkCancellation()
        let provenance = FurnitureAssetProvenance(
            source: "Poly Haven", sourceReference: "https://polyhaven.com/a/" + item.id,
            license: .init(identifier: "CC0-1.0", evidence: .recordedStatement, mayHost: .allowed,
                           mayShareInProject: .allowed, basis: "https://polyhaven.com/license"),
            attribution: .init(title: item.name(chinese: false), sourceURL: item.source.absoluteString,
                               notice: "Geometry only · SHA-256 " + item.pin.hash))
        _ = try await library.importOBJ(sourceRootURL: folder, relativePath: obj.lastPathComponent,
                                    assetID: item.assetID, version: item.version, name: item.name(chinese: chinese),
                                    category: item == .chair ? "seating" : "table", provenance: provenance,
                                    sourceBoundsUnit: .metre, sourceOrientation: .rotation3x3([1,0,0,0,0,-1,0,1,0]))
        return try await library.open(assetID: item.assetID, version: item.version)
    }

    /// Only the reviewed single-mesh Z-up originals are admitted. Keep the
    /// source in metres. The existing placement planner converts units once.
    private static func convert(_ item: BuildingOpenAsset, data: Data, in folder: URL) throws -> URL {
        let bad = CocoaError(.fileReadCorruptFile)
        guard item.isModel, item.accepts(data), MDLAsset.canImportFileExtension("usdc"),
              MDLAsset.canExportFileExtension("obj") else { throw bad }
        let input = folder.appendingPathComponent(item.id + "_1k.usdc")
        try data.write(to: input, options: .withoutOverwriting)
        let asset = MDLAsset(url: input)
        let faces = item == .table ? 3410 : 22013
        let meshes = asset.childObjects(of: MDLMesh.self)
        guard meshes.count == 1, let mesh = meshes.first as? MDLMesh,
              let groups = mesh.submeshes as? [MDLSubmesh], groups.count == 1,
              groups[0].geometryType == .triangles, groups[0].indexCount == 3 * faces,
              mesh.vertexCount > 0, mesh.vertexCount <= 3 * faces else { throw bad }
        try Task.checkCancellation()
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
        let measured = (hi - lo) * 1000
        guard triangles == faces, (0..<3).allSatisfy({ abs(measured[$0] - item.dimensions[$0]) < 0.1 })
        else { throw bad }
        let output = folder.appendingPathComponent(item.id + ".obj")
        try Data(obj.utf8).write(to: output, options: .withoutOverwriting)
        return output
    }
}
#endif
