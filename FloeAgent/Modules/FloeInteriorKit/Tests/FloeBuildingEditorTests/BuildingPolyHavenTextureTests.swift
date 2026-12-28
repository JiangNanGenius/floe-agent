// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import XCTest
import simd
import FloeBuildingAssets
import FloeBuildingProject
import FloeBuildingRecords
import FloeInteriorCore
@testable import FloeCAD
@testable import FloeBuildingCAD
@testable import FloeBuildingEditor

@MainActor
final class BuildingPolyHavenTextureTests: XCTestCase {
    private let items: [BuildingOpenAsset] = [.table, .chair]

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    /// Never download a fixture or request access to external files. A host
    /// may expose the existing read-only evidence root via this test variable.
    private func evidence() throws -> URL {
        guard let path = ProcessInfo.processInfo.environment["FLOE_PH_FIXTURES"], path.hasPrefix("/") else {
            throw XCTSkip("The original offline Poly Haven evidence directory is not mounted.")
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    func testOnlyTwoEditionsChangeAndMaterialIsExplicit() throws {
        XCTAssertEqual(BuildingOpenAsset.allCases.filter { $0.baseColor != nil }, items)
        for item in BuildingOpenAsset.allCases {
            if !items.contains(item) {
                XCTAssertEqual(item.version, item.geometryVersion)
                XCTAssertEqual(item.downloadSize, item.pin.size)
                XCTAssertEqual(item.editions.count, item.isModel ? 1 : 0)
                continue
            }
            let color = try XCTUnwrap(item.baseColor)
            XCTAssertEqual(item.downloadSize, item == .chair ? 1_669_522 : 312_209)
            XCTAssertEqual(item.version, item == .chair ? "2-aa091e82070c-343990f76479" : "2-60c3b740077d-ef587bffaf9f")
            XCTAssertEqual(item.editions.map(\.version), [item.version, item.geometryVersion])
            XCTAssertEqual(Set(item.editions.map(\.id)).count, 2)
            XCTAssertEqual(item.colorURL.absoluteString,
                           "https://dl.polyhaven.org/file/ph-assets/Models/jpg/1k/\(item.id)/\(item.id)_diff_1k.jpg")
            XCTAssertEqual(color.pin.hash.count, 64)
            XCTAssertEqual(BuildingFurnitureCollection.digest(item.materialData), item == .chair
                ? "fe8756ffaa25361c8cb85396dcf723a7b3a13c911f249bab6071c13c73451f0d"
                : "df61f1843f9b0b304934e651d8e6ca320a6432cda670f3b9c4b06e94d7706240")
        }
    }

    func testTwoCornersSharingPositionKeepDifferentTextureIndices() throws {
        typealias Corner = BuildingOpenTextureOBJ.Corner
        let a = Corner(position: .zero, uv: .init(0, 0.25))
        let b = Corner(position: .init(1, 0, 0), uv: .init(1, 0))
        let c = Corner(position: .init(0, 1, 0), uv: .init(0, 1))
        let d = Corner(position: .init(-1, 0, 0), uv: .init(-1, 0))
        let seam = Corner(position: a.position, uv: .init(0.75, 0.5))
        var writer = BuildingOpenTextureOBJ.Writer()
        try writer.append([a, b, c])
        XCTAssertFalse(writer.hasSeam)
        try writer.append([seam, c, d])
        XCTAssertTrue(writer.hasSeam)
        let item = BuildingOpenAsset.table
        let data = try writer.encoded(material: item.id + ".mtl")
        let obj = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(obj.hasSuffix("f 1/1 2/2 3/3\nf 1/4 3/3 4/5\n"))
        let parts = try OBJTexturedImporter.parts(from: data, siblings: [item.id + ".mtl": item.materialData], unitScale: 1)
        let mesh = try XCTUnwrap(parts.first?.mesh)
        let uv = try XCTUnwrap(mesh.texcoords)
        XCTAssertEqual(mesh.positions.count, 5)
        XCTAssertEqual(mesh.positions[0], mesh.positions[3])
        XCTAssertEqual(uv[0], SIMD2<Float>(0, 0.75))
        XCTAssertEqual(uv[3], SIMD2<Float>(0.75, 0.5))
        XCTAssertEqual(uv[4].x, -1)
        XCTAssertThrowsError(try writer.append([a, b, seam]))
        XCTAssertThrowsError(try writer.append([a, b, Corner(position: c.position, uv: .init(.nan, 0))]))
    }

    private func originals(_ item: BuildingOpenAsset, at source: URL) throws -> (Data, Data) {
        let directory = source.appendingPathComponent("official/" + item.id)
        let usdc = try Data(contentsOf: directory.appendingPathComponent(item.id + "_1k.usdc"))
        let jpeg = try Data(contentsOf: directory.appendingPathComponent("textures/" + item.colorFile))
        guard item.accepts(usdc), item.baseColor?.pin.accepts(jpeg) == true else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (usdc, jpeg)
    }

    func testOfflineWrongOrMissingColorDoesNotInstallOrReplaceGeometry() async throws {
        let source = try evidence(), root = try temporaryRoot()
        let store = BuildingOpenAssetStore(directory: root, offlineOnly: true)
        let library = FurnitureAssetLibrary(rootURL: root.appendingPathComponent("Library"))
        for item in items {
            let (usdc, jpeg) = try originals(item, at: source)
            let color = try XCTUnwrap(item.baseColor)
            let usdcPath = root.appendingPathComponent(item.pin.hash)
            let imagePath = root.appendingPathComponent(color.pin.hash)
            try usdc.write(to: usdcPath, options: .withoutOverwriting)
            let legacy = try await installOld(item, at: source, library: library)
            for corrupt in [false, true] {
                if corrupt {
                    var changed = jpeg
                    changed[changed.startIndex] ^= 1
                    try changed.write(to: imagePath, options: .withoutOverwriting)
                }
                do {
                    _ = try await store.importModel(item, into: library, chinese: true)
                    XCTFail("An absent or substituted JPEG cannot create a new version")
                } catch let error as CocoaError {
                    XCTAssertEqual(error.code, .fileNoSuchFile)
                }
                let versions = try await library.versions(for: item.assetID)
                XCTAssertEqual(versions.map(\.version), [item.geometryVersion])
                let old = try await library.open(pin: legacy)
                XCTAssertEqual(try old.pin(), legacy)
                XCTAssertEqual(try Data(contentsOf: usdcPath), usdc)
            }
        }
    }

    private func installOld(_ item: BuildingOpenAsset, at source: URL,
                            library: FurnitureAssetLibrary) async throws -> FurnitureAssetPin {
        let directory = source.appendingPathComponent("apple-geometry/" + item.id)
        let name = item.id + ".obj"
        let bytes = try Data(contentsOf: directory.appendingPathComponent(name))
        let expected = item == .chair
            ? "c64d25ac226f87a68d213edbdc1985054ed3a2d9901e08e680c61ba15e996ba3"
            : "c8a1be26d733c9b111073ed684b8a2d80290672026c4b8ea07ef1a93dbbf37e5"
        guard BuildingFurnitureCollection.digest(bytes) == expected else { throw CocoaError(.fileReadCorruptFile) }
        _ = try await library.importOBJ(sourceRootURL: directory, relativePath: name, assetID: item.assetID,
            version: item.geometryVersion, name: item.name(chinese: false), category: item.category,
            provenance: item.geometryProvenance, sourceBoundsUnit: .metre, sourceOrientation: item.modelOrientation)
        return try await library.pin(assetID: item.assetID, version: item.geometryVersion)
    }

    /// Independent glTF-derived fixture is Y-up, bottom-centred in mm.
    /// The runtime OBJ is Z-up metres. Compare the rendered corner relation
    /// after the fixed axis change, not OBJ ordering or vertex counts.
    private func compareCorners(_ mesh: RenderMesh, reference: RenderMesh) throws {
        let uv = try XCTUnwrap(mesh.texcoords)
        let expectedUV = try XCTUnwrap(reference.texcoords)
        XCTAssertEqual(mesh.indices.count, reference.indices.count)
        let aligned = mesh.positions.map { SIMD3($0.x, $0.z, -$0.y) * Float(1000) }
        let lo = aligned.reduce(SIMD3<Float>(repeating: .infinity)) { simd_min($0, $1) }
        let hi = aligned.reduce(SIMD3<Float>(repeating: -.infinity)) { simd_max($0, $1) }
        let centre = SIMD3((lo.x + hi.x) / 2, lo.y, (lo.z + hi.z) / 2)
        // Keep multiplicity at seams. The reference was rounded to six decimals.
        var byX: [Int: [Int]] = [:]
        for index in reference.indices {
            byX[Int(floor(reference.positions[Int(index)].x * 10)), default: []].append(Int(index))
        }
        for index in mesh.indices {
            let p = aligned[Int(index)] - centre
            let x = Int(floor(p.x * 10))
            var found = false
            for key in (x - 1)...(x + 1) {
                guard let location = byX[key]?.firstIndex(where: {
                    simd_distance(reference.positions[$0], p) < 0.01 && simd_distance(expectedUV[$0], uv[Int(index)]) < 0.0001
                }) else { continue }
                byX[key]?.remove(at: location)
                found = true
                break
            }
            if !found { XCTFail("No matching position and UV corner for \(p), \(uv[Int(index)])"); return }
        }
        XCTAssertTrue(byX.values.allSatisfy { $0.isEmpty })
    }

    func testReviewedUSDCAndJPEGMatchOriginalTexturedCornersAndOfflinePackage() async throws {
        let source = try evidence(), root = try temporaryRoot()
        let store = BuildingOpenAssetStore(directory: root, offlineOnly: true)
        let library = FurnitureAssetLibrary(rootURL: root.appendingPathComponent("Library"))
        for item in items {
            let (usdc, jpeg) = try originals(item, at: source)
            let color = try XCTUnwrap(item.baseColor)
            try usdc.write(to: root.appendingPathComponent(item.pin.hash), options: .withoutOverwriting)
            try jpeg.write(to: root.appendingPathComponent(color.pin.hash), options: .withoutOverwriting)
            let bundle = try await store.importModel(item, into: library, chinese: false)
            let saved = try bundle.pin()
            let copy = try await library.makeOfflineCopy(pin: saved, to: root.appendingPathComponent(saved.manifestSHA256))
            try BuildingOpenModel(item).validate(copy.bundle)
            XCTAssertThrowsError(try BuildingOpenModel(item, geometryOnly: true).validate(copy.bundle))
            XCTAssertNotEqual(saved.sourceSHA256, item.pin.hash)
            XCTAssertEqual(saved.dependencySHA256, [item.colorFile: color.pin.hash,
                item.id + ".mtl": BuildingFurnitureCollection.digest(item.materialData)])
            let main = try copy.mainFileURL()
            let folder = main.deletingLastPathComponent()
            let reference = source.appendingPathComponent("textured/" + item.id)
            let originalOBJ = try Data(contentsOf: reference.appendingPathComponent(item.id + ".obj"))
            XCTAssertEqual(BuildingFurnitureCollection.digest(originalOBJ), item == .chair
                ? "5e2c83382fbec41b8dfaeb80e1d915b8edf6f895a19aede6cbf034028d3d2d95"
                : "412df42c7330bf96764d24d6df17a98f984c06e13ab9eb364c355641cfaa6fee")
            for (name, data) in [(item.id + ".mtl", item.materialData), (item.colorFile, jpeg)] {
                XCTAssertEqual(try Data(contentsOf: reference.appendingPathComponent(name)), data)
                XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), data)
            }
            let siblings = [item.id + ".mtl": item.materialData, item.colorFile: jpeg]
            let referenceParts = try OBJTexturedImporter.parts(from: originalOBJ, siblings: siblings, unitScale: 1)
            let parts = try OBJTexturedImporter.parts(from: Data(contentsOf: main), siblings: siblings, unitScale: 1)
            XCTAssertEqual(parts.count, 1)
            let part = try XCTUnwrap(parts.first)
            XCTAssertEqual(part.material?.baseColorTexture, jpeg)
            XCTAssertEqual(part.material?.baseColor, SIMD4<Double>(repeating: 1))
            XCTAssertEqual(part.mesh.indices.count, 3 * item.triangles)
            try compareCorners(part.mesh, reference: XCTUnwrap(referenceParts.first?.mesh))
            let empty = BuildingOpenAssetStore(directory: root.appendingPathComponent("Unused"), offlineOnly: true)
            let reopened = try await empty.importModel(item, into: library, chinese: true)
            XCTAssertEqual(try reopened.pin(), saved)
            // Change only the test's private offline copy, never the original.
            var damaged = jpeg
            damaged[damaged.startIndex] ^= 1
            try damaged.write(to: folder.appendingPathComponent(item.colorFile), options: .atomic)
            XCTAssertThrowsError(try FurnitureAssetOfflineCopy(rootURL: copy.rootURL).mainFileURL())
            XCTAssertEqual(try reopened.pin(), saved)
        }
    }

    func testSameVersionWithSelfConsistentButSubstitutedDependenciesIsRejected() async throws {
        let source = try evidence(), root = try temporaryRoot()
        let item = BuildingOpenAsset.table
        let (usdc, jpeg) = try originals(item, at: source)
        let (_, otherJPEG) = try originals(.chair, at: source)
        let raw = root.appendingPathComponent("Originals")
        try FileManager.default.createDirectory(at: raw, withIntermediateDirectories: false)
        try usdc.write(to: raw.appendingPathComponent(item.pin.hash), options: .withoutOverwriting)
        let color = try XCTUnwrap(item.baseColor)
        try jpeg.write(to: raw.appendingPathComponent(color.pin.hash), options: .withoutOverwriting)
        let store = BuildingOpenAssetStore(directory: raw, offlineOnly: true)
        let originalLibrary = FurnitureAssetLibrary(rootURL: root.appendingPathComponent("OriginalLibrary"))
        let original = try await store.importModel(item, into: originalLibrary, chinese: false)
        let obj = try Data(contentsOf: original.mainFileURL())
        let originalPin = try original.pin()
        for replaceImage in [true, false] {
            let stage = root.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false)
            let material = replaceImage ? item.materialData :
                Data("newmtl wood_or_fabric\nKd 0.5 0.5 0.5\nmap_Kd \(item.colorFile)\n".utf8)
            try obj.write(to: stage.appendingPathComponent(item.id + ".obj"), options: .withoutOverwriting)
            try material.write(to: stage.appendingPathComponent(item.id + ".mtl"), options: .withoutOverwriting)
            try (replaceImage ? otherJPEG : jpeg).write(to: stage.appendingPathComponent(item.colorFile),
                                                       options: .withoutOverwriting)
            let separate = FurnitureAssetLibrary(rootURL: root.appendingPathComponent(UUID().uuidString))
            _ = try await separate.importOBJ(sourceRootURL: stage, relativePath: item.id + ".obj",
                assetID: item.assetID, version: item.version, name: item.name(chinese: false), category: item.category,
                provenance: original.manifest.provenance, sourceBoundsUnit: .metre, sourceOrientation: item.modelOrientation)
            let alien = try await separate.open(assetID: item.assetID, version: item.version)
            let substituted = try alien.pin()
            XCTAssertEqual(substituted.sourceSHA256, originalPin.sourceSHA256)
            XCTAssertNotEqual(substituted.dependencySHA256, originalPin.dependencySHA256)
            XCTAssertThrowsError(try BuildingPlanItem.catalog(item).validate(alien))
            do {
                _ = try await store.importModel(item, into: separate, chinese: false)
                XCTFail("Do not accept or overwrite a conflicting installed version")
            } catch BuildingFurnitureInputError.wrongOfflinePin {}
            let preserved = try await separate.open(pin: substituted)
            XCTAssertEqual(try preserved.pin(), substituted)
            XCTAssertEqual(try original.pin(), originalPin)
        }
    }

    private func place(_ model: BuildingOpenModel, in workspace: BuildingFurnitureWorkspace,
                       x: Double, y: Double) async throws -> UUID {
        let id = UUID()
        workspace.confirmPlan(.openModel(model), id: id, pose: .init(planXMM: x, planYMM: y,
            floorElevationMM: 0, elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter),
            room: nil, chinese: true, validate: {})
        await workspace.waitForIdle()
        XCTAssertEqual(workspace.completedPlacementID, id, workspace.errorDetails ?? "Placement failed")
        return id
    }

    private func checkScene(_ session: BuildingEditorProjectSession, instance: UUID,
                            edition: BuildingOpenModel) throws {
        let placement = try XCTUnwrap(session.cad.manifest.furniture.first { $0.instanceID == instance })
        let asset = edition.asset
        XCTAssertEqual(placement.assetVersion, edition.version)
        XCTAssertEqual(placement.assetID, edition.assetID)
        let pin = try XCTUnwrap(session.state.assetPins.first {
            $0.assetID == edition.assetID && $0.version == edition.version
        })
        XCTAssertEqual(placement.sourceSHA256, pin.sourceSHA256)
        XCTAssertEqual(placement.dependencySHA256, pin.dependencySHA256)
        XCTAssertEqual(placement.assemblyInstanceIDs.count, 1)
        let occurrence = try XCTUnwrap(placement.assemblyInstanceIDs.first)
        let bodies = session.nativeDocument.viewModel().scene.bodies.filter { $0.assemblyInstanceID == occurrence }
        XCTAssertEqual(bodies.count, 1, "Expected one scene body for \(instance)")
        let body = try XCTUnwrap(bodies.first)
        XCTAssertEqual(body.renderMesh.indices.count, 3 * asset.triangles)
        let map = body.material?.map(.baseColor)
        if edition.textured {
            let image = try XCTUnwrap(map)
            XCTAssertEqual(body.renderMesh.texcoords?.count, body.renderMesh.positions.count)
            XCTAssertTrue(image.isSRGB)
            XCTAssertEqual(BuildingFurnitureCollection.digest(image.data), pin.dependencySHA256[asset.colorFile])
            XCTAssertEqual(pin.dependencySHA256[asset.colorFile], asset.baseColor?.pin.hash)
            XCTAssertEqual(pin.dependencySHA256.count, 2)
        } else {
            XCTAssertNil(map)
            XCTAssertTrue(pin.dependencySHA256.isEmpty)
        }
    }

    private func seedAndReopen(_ source: URL, in root: URL) async throws
        -> (BuildingEditorProjectSession, [(UUID, BuildingOpenModel)]) {
        let url = root.appendingPathComponent("Mixed")
        let first = try await BuildingEditorProjectSession.create(at: url, name: "Mixed",
            assetLibraryDirectory: root.appendingPathComponent("OriginalLibrary"))
        let w = try XCTUnwrap(first.furniture)
        let cache = root.appendingPathComponent("Cache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: false)
        w.openAssets = BuildingOpenAssetStore(directory: cache, offlineOnly: true)
        let token = try first.wallSnapshot()
        let floor = try XCTUnwrap(token.storeys.first?.id)
        try await first.createPresetRoom(.init(), floor: floor, name: "Studio", finish: "wood-oak",
                                         chinese: false, mount: first.mountID, snapshot: token)
        var placed = [(UUID, BuildingOpenModel)]()
        for (i, item) in items.enumerated() {
            let old = BuildingOpenModel(item, geometryOnly: true)
            let current = BuildingOpenModel(item)
            let oldPin = try await installOld(item, at: source, library: w.library)
            let y = i == 0 ? 750.0 : 2150.0
            let firstID = try await place(old, in: w, x: 800, y: y)
            XCTAssertTrue(first.state.assetPins.contains(oldPin))
            XCTAssertFalse(w.hasProjectCopy(item))
            let (usdc, jpeg) = try originals(item, at: source)
            let color = try XCTUnwrap(item.baseColor)
            try usdc.write(to: cache.appendingPathComponent(item.pin.hash), options: .withoutOverwriting)
            try jpeg.write(to: cache.appendingPathComponent(color.pin.hash), options: .withoutOverwriting)
            let secondID = try await place(current, in: w, x: 2100, y: y)
            XCTAssertTrue(first.state.assetPins.contains(oldPin))
            try checkScene(first, instance: firstID, edition: old)
            try checkScene(first, instance: secondID, edition: current)
            placed += [(firstID, old), (secondID, current)]
        }
        let pins = first.state.assetPins
        XCTAssertEqual(pins.count, 4)
        try await first.checkpoint()
        try await first.close()
        let second = try await BuildingEditorProjectSession.open(at: url,
            assetLibraryDirectory: root.appendingPathComponent("EmptyLibrary"))
        let workspace = try XCTUnwrap(second.furniture)
        workspace.openAssets = BuildingOpenAssetStore(directory: root.appendingPathComponent("NoCache"), offlineOnly: true)
        XCTAssertEqual(second.state.assetPins, pins)
        XCTAssertEqual(Set(workspace.projectModels.map(\.id)).count, 4)
        for (id, model) in placed {
            try checkScene(second, instance: id, edition: model)
            workspace.selectProjectEdition(model)
            await workspace.waitForIdle()
            XCTAssertNil(workspace.errorDetails)
            XCTAssertEqual(workspace.selectedBundle?.manifest.version, model.version)
            XCTAssertEqual(workspace.selectedBundle?.manifest.assetID, model.assetID)
            XCTAssertEqual(try XCTUnwrap(workspace.proposedSize).heightMM, model.asset.dimensions.z, accuracy: 0.1)
        }
        return (second, placed)
    }

    func testPlaceBothVersionsAndReopenWithoutGlobalCacheOrLibrary() async throws {
        let (second, _) = try await seedAndReopen(evidence(), in: temporaryRoot())
        let workspace = try XCTUnwrap(second.furniture)
        let pins = second.state.assetPins
        let newChair = BuildingOpenModel(.chair)
        let oldTable = BuildingOpenModel(.table, geometryOnly: true)
        let chairID = try await place(newChair, in: workspace, x: 3300, y: 2150)
        let tableID = try await place(oldTable, in: workspace, x: 3300, y: 750)
        try checkScene(second, instance: chairID, edition: newChair)
        try checkScene(second, instance: tableID, edition: oldTable)
        XCTAssertEqual(second.state.assetPins, pins)
        let rows = try await workspace.library.list()
        XCTAssertTrue(rows.isEmpty)
        try await second.checkpoint()
        try await second.close()
    }

    // This qualification is mandatory when selected. Never pass it via XCTSkip.
    private func requiredOfflineSource(in root: URL) throws -> URL {
        if let path = ProcessInfo.processInfo.environment["FLOE_PH_FIXTURES"] {
            guard path.hasPrefix("/") else { throw CocoaError(.fileReadInvalidFileName) }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let file = try XCTUnwrap(Bundle(for: BuildingPolyHavenTextureTests.self)
            .url(forResource: "PHSession08", withExtension: "json"),
            "Missing PHSession08.json in InteriorEditorChecks or absolute FLOE_PH_FIXTURES.")
        let payload = try JSONDecoder().decode([String: Data].self, from: Data(contentsOf: file))
        let folder = root.appendingPathComponent("Fixtures", isDirectory: true)
        // Write only the six known fixture names under the private test root.
        for asset in items {
            let id = asset.id
            for key in ["official/\(id)/\(id)_1k.usdc", "official/\(id)/textures/\(asset.colorFile)",
                        "apple-geometry/\(id)/\(id).obj"] {
                let url = folder.appendingPathComponent(key)
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                let data = try XCTUnwrap(payload[key], key)
                try data.write(to: url, options: .withoutOverwriting)
            }
        }
        return folder
    }

    func testTexturedPairUndoRedoAndColdReopenOffline() async throws {
        let root = try temporaryRoot()
        let source = try requiredOfflineSource(in: root)
        let (second, placed) = try await seedAndReopen(source, in: root)
        let workspace = try XCTUnwrap(second.furniture)
        let pins = second.state.assetPins
        let baseline = try XCTUnwrap(second.published?.generationID)
        let originals = second.cad.manifest.furniture
        XCTAssertEqual(originals.count, 4)
        let table = BuildingOpenModel(.table)
        let chair = BuildingOpenModel(.chair)
        let tableID = try await place(table, in: workspace, x: 3300, y: 750)
        let afterTable = second.cad.manifest.furniture
        XCTAssertEqual(afterTable.count, 5)
        XCTAssertEqual(Array(afterTable.dropLast()), originals)
        XCTAssertEqual(afterTable.last?.instanceID, tableID)
        XCTAssertEqual(second.state.assetPins, pins)
        let chairID = try await place(chair, in: workspace, x: 3300, y: 2150)
        let afterBoth = second.cad.manifest.furniture
        XCTAssertEqual(afterBoth.count, 6)
        XCTAssertEqual(Array(afterBoth.dropLast()), afterTable)
        XCTAssertEqual(afterBoth.last?.instanceID, chairID)
        XCTAssertEqual(Set(afterBoth.map(\.instanceID)).count, 6)
        XCTAssertEqual(second.state.assetPins, pins)
        try checkScene(second, instance: tableID, edition: table)
        try checkScene(second, instance: chairID, edition: chair)
        for (removed, expected) in [(chairID, afterTable), (tableID, originals)] {
            let retiring = try XCTUnwrap(second.cad.manifest.furniture.last)
            XCTAssertEqual(retiring.instanceID, removed)
            let token = try second.wallSnapshot()
            _ = try second.undoWallChange(expectedChangeCount: token.changeCount,
                                           expectedWallRevision: token.wallRevision)
            XCTAssertEqual(second.cad.manifest.furniture, expected)
            XCTAssertEqual(second.state.assetPins, pins)
            let bodies = second.nativeDocument.viewModel().scene.bodies
            for occurrence in retiring.assemblyInstanceIDs {
                XCTAssertFalse(bodies.contains { $0.assemblyInstanceID == occurrence })
            }
            for (id, model) in placed {
                try checkScene(second, instance: id, edition: model)
            }
            if removed == chairID {
                try checkScene(second, instance: tableID, edition: table)
            }
        }
        let all = placed + [(tableID, table), (chairID, chair)]
        for (count, expected) in [(5, afterTable), (6, afterBoth)] {
            let token = try second.wallSnapshot()
            _ = try second.redoWallChange(expectedChangeCount: token.changeCount,
                                          expectedWallRevision: token.wallRevision)
            XCTAssertEqual(second.cad.manifest.furniture, expected)
            XCTAssertEqual(second.state.assetPins, pins)
            for (id, model) in all.prefix(count) {
                try checkScene(second, instance: id, edition: model)
            }
        }
        XCTAssertFalse(second.canRedoWallChange)
        let installed = try await workspace.library.list()
        XCTAssertTrue(installed.isEmpty)
        try await second.checkpoint()
        let saved = try XCTUnwrap(second.published?.generationID)
        XCTAssertNotEqual(saved, baseline)
        let url = second.projectDirectory
        let projectID = second.projectID
        let mount = second.mountID
        try await second.close()

        // A new session and different empty directories, not an in-place reload.
        let cold = try await BuildingEditorProjectSession.open(at: url,
            assetLibraryDirectory: root.appendingPathComponent("ColdLibrary"), choice: .published)
        do {
            let fresh = try XCTUnwrap(cold.furniture)
            fresh.openAssets = BuildingOpenAssetStore(directory: root.appendingPathComponent("ColdCache"),
                                                     offlineOnly: true)
            XCTAssertEqual(cold.projectID, projectID)
            XCTAssertNotEqual(cold.mountID, mount)
            XCTAssertEqual(cold.published?.generationID, saved)
            XCTAssertFalse(cold.canUndoWallChange)
            XCTAssertFalse(cold.canRedoWallChange)
            XCTAssertEqual(cold.state.assetPins, pins)
            let bindings = cold.cad.manifest.furniture
            XCTAssertEqual(bindings, afterBoth)
            XCTAssertEqual(Set(bindings.flatMap(\.assemblyInstanceIDs)).count, 6)
            for binding in bindings { try cold.cad.validateFurnitureBinding(binding) }
            for (id, model) in all { try checkScene(cold, instance: id, edition: model) }
            let rows = try await fresh.library.list()
            XCTAssertTrue(rows.isEmpty)
        } catch {
            try? await cold.close()
            throw error
        }
        try await cold.close()
    }
}
#endif
