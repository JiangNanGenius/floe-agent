// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import XCTest
import UIKit
import FloeBuildingAssets
import FloeBuildingProject
import FloeInteriorCore
@testable import FloeCAD
@testable import FloeBuildingCAD
@testable import FloeBuildingEditor

@MainActor
final class BuildingCollectionReuseTests: XCTestCase {
    private typealias Catalog = BuildingFurnitureCollection
    private typealias Inventory = BuildingCollectionInventory

    private func temporaryRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    // Real catalogue metadata only. No assertion here claims to have opened s10/s11.
    func testFavoriteDoesNotInstallOrGrantAnotherProjectAccess() throws {
        let catalog = try XCTUnwrap(Catalog.bundled)
        let item = try XCTUnwrap(catalog.items.first { $0.id == "s11" })
        let neighbor = try XCTUnwrap(catalog.items.first { $0.id == "s10" })
        let hash = String(repeating: "c", count: 64)
        let pin = FurnitureAssetPin(assetID: item.assetID, version: item.version,
            manifestSHA256: hash, sourceSHA256: hash, dependencySHA256: [:])
        let stars: Set<String> = [item.id]
        let empty = Inventory(rows: [], pins: [], placements: [])
        let scoped = Inventory(rows: [], pins: [pin], placements: [])
        let entry = scoped.location(item)
        XCTAssertTrue(entry.includes(item, source: "project", favorites: stars, localFavorites: true))
        XCTAssertFalse(entry.includes(item, source: "local", favorites: [], localFavorites: true))
        XCTAssertTrue(entry.includes(item, source: "local", favorites: []))
        XCTAssertEqual(entry, .project(pin, placed: false))
        XCTAssertEqual(scoped.location(neighbor), .remote)
        XCTAssertTrue(empty.location(item).includes(item, source: "favorites", favorites: stars))
        XCTAssertFalse(empty.location(item).includes(item, source: "local", favorites: stars))
        XCTAssertFalse(empty.location(item).includes(item, source: "project", favorites: stars))
        for query in [item.zh, item.en, "scopia " + item.zh, item.version] {
            XCTAssertEqual(scoped.projectEntries(in: catalog.items, search: query).map(\.id), [item.id])
        }
        var older = pin
        older.version = "retired"
        XCTAssertEqual(Inventory(rows: [], pins: [older], placements: []).location(item), .remote)
        XCTAssertEqual(Inventory(rows: [], pins: [pin, pin], placements: []).location(item), .conflict)
    }

    private struct Fixture {
        let item: BuildingFurnitureCollection.Item
        let icon: Data
        let color: Data
        let pin: FurnitureAssetPin
    }

    /// A tiny original textured cube occupying the same ingestion boundary as
    /// an already converted catalogue entry. Never substitute a real item ID.
    private func seed(_ root: URL, library: FurnitureAssetLibrary) async throws -> Fixture {
        let source = root.appendingPathComponent("NumericFixture")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
        func png(_ color: UIColor) -> Data {
            UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
            }
        }
        let icon = png(.orange), color = png(.blue)
        let obj = """
        mtllib model.mtl
        v 0 0 0
        v 200 0 0
        v 200 200 0
        v 0 200 0
        v 0 0 200
        v 200 0 200
        v 200 200 200
        v 0 200 200
        vt 0 0
        vt 1 0
        vt 1 1
        vt 0 1
        usemtl enamel
        f 1/1 4/2 3/3 2/4
        f 5/1 6/2 7/3 8/4
        f 1/1 2/2 6/3 5/4
        f 2/1 3/2 7/3 6/4
        f 4/1 8/2 7/3 3/4
        f 1/1 5/2 8/3 4/4
        """
        let mtl = "newmtl enamel\nKd 1 1 1\nmap_Kd image1.png\n"
        var files = ["model.obj": Data(obj.utf8), "model.mtl": Data(mtl.utf8), "image1.png": color]
        let digest = Catalog.Item.fingerprint(files.map { ($0.key, Catalog.digest($0.value)) })
        let item = Catalog.Item(id: "bQAOnly", zh: "离线方块", en: "Offline cube", category: "decor",
            artist: "Synthetic QA", sourceTitle: "Test cube", sourceID: "fixture-only",
            dimensions: SIMD3(repeating: 200), elevation: 0, path: "/blendswap-cc-0/fixture-only",
            contentSHA: digest, rotation: [1,0,0,0,1,0,0,0,1],
            icon: .init(size: icon.count, hash: Catalog.digest(icon)),
            model: .init(size: 1, hash: Catalog.digest(Data([0]))), members: [])
        files["preview.png"] = icon
        files["LICENSE.txt"] = Data(item.credits.utf8)
        for (name, data) in files {
            try data.write(to: source.appendingPathComponent(name), options: .withoutOverwriting)
        }
        _ = try await library.importOBJ(sourceRootURL: source, relativePath: "model.obj", assetID: item.assetID,
            version: item.version, name: item.en, category: item.category, provenance: item.provenance,
            declaredDimensions: item.declared, sourceBoundsUnit: .millimetre, sourceOrientation: .cadYUp,
            thumbnailRelativePath: "preview.png", licenseFileRelativePath: "LICENSE.txt")
        let bundle = try await library.open(assetID: item.assetID, version: item.version)
        try item.validate(bundle)
        return Fixture(item: item, icon: icon, color: color, pin: try bundle.pin())
    }

    private func put(_ item: Catalog.Item, in workspace: BuildingFurnitureWorkspace, x: Double) async throws -> UUID {
        // No network fallback is needed or allowed by this fixture.
        guard workspace.collectionInventory.location(item).local else { throw CocoaError(.fileNoSuchFile) }
        let id = UUID()
        workspace.confirmPlan(.collection(item), id: id,
            pose: .init(planXMM: x, planYMM: 1500, floorElevationMM: 0,
                        elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter),
            room: nil, chinese: true, validate: {})
        await workspace.waitForIdle()
        XCTAssertEqual(workspace.completedPlacementID, id, workspace.errorDetails ?? "")
        return id
    }

    private func check(_ session: BuildingEditorProjectSession, _ fixture: Fixture, ids: [UUID]) throws {
        XCTAssertEqual(session.state.assetPins, [fixture.pin])
        let instances = session.cad.manifest.furniture
        XCTAssertEqual(instances.map(\.instanceID), ids)
        let scene = session.nativeDocument.viewModel().scene
        for item in instances {
            XCTAssertEqual(item.sourceSHA256, fixture.pin.sourceSHA256)
            XCTAssertEqual(item.dependencySHA256, fixture.pin.dependencySHA256)
            let occurrence = try XCTUnwrap(item.assemblyInstanceIDs.first)
            let body = try XCTUnwrap(scene.bodies.first { $0.assemblyInstanceID == occurrence })
            XCTAssertEqual(body.renderMesh.texcoords?.count, body.renderMesh.positions.count)
            XCTAssertEqual(body.material?.map(.baseColor)?.data, fixture.color)
        }
        let w = try XCTUnwrap(session.furniture)
        let folder = w.resourcesDirectory.appendingPathComponent(fixture.pin.manifestSHA256)
        let copy = try FurnitureAssetOfflineCopy(rootURL: folder)
        XCTAssertEqual(try copy.bundle.pin(), fixture.pin)
        try fixture.item.validate(copy.bundle)
        XCTAssertEqual(copy.manifest.provenance.attribution?.notice, fixture.item.credits)
        XCTAssertEqual(try copy.bundle.verifiedThumbnail(maximumBytes: fixture.icon.count), fixture.icon)
        XCTAssertNil(try copy.bundle.verifiedThumbnail(maximumBytes: fixture.icon.count - 1))
    }

    func testTwoProjectsEmptyLibraryAfterReopenRetainedCopyAndRepeatedPlacement() async throws {
        let root = try temporaryRoot(), url = root.appendingPathComponent("A")
        let first = try await BuildingEditorProjectSession.create(at: url, name: "A",
            assetLibraryDirectory: root.appendingPathComponent("SeedLibrary"))
        let firstWorkspace = try XCTUnwrap(first.furniture)
        let token = try first.wallSnapshot(), floor = try XCTUnwrap(token.storeys.first?.id)
        try await first.createPresetRoom(.init(), floor: floor, name: "A", finish: "wood-oak",
                                          chinese: false, mount: first.mountID, snapshot: token)
        let fixture = try await seed(root, library: firstWorkspace.library)
        let item = fixture.item
        await firstWorkspace.refreshPickerRows()
        XCTAssertEqual(firstWorkspace.collectionInventory.location(item), .library)
        let downloaded = try await firstWorkspace.collectionPreview(item, location: .library)
        XCTAssertEqual(downloaded, fixture.icon)
        let firstID = try await put(item, in: firstWorkspace, x: 800)
        try check(first, fixture, ids: [firstID])
        try await first.checkpoint()
        try await first.close()
        XCTAssertTrue(firstWorkspace.projectPins().isEmpty)

        let empty = root.appendingPathComponent("OtherEmptyLibrary")
        let a = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: empty)
        let b = try await BuildingEditorProjectSession.create(at: root.appendingPathComponent("B"), name: "B",
                                                              assetLibraryDirectory: empty)
        let wa = try XCTUnwrap(a.furniture), wb = try XCTUnwrap(b.furniture)
        await wa.refreshPickerRows()
        await wb.refreshPickerRows()
        XCTAssertTrue(wa.rows.isEmpty && wb.rows.isEmpty)
        let placed = Inventory.Location.project(fixture.pin, placed: true)
        XCTAssertEqual(wa.collectionInventory.location(item), placed)
        XCTAssertEqual(wb.collectionInventory.location(item), .remote)
        try check(a, fixture, ids: [firstID])
        let preview = try await wa.collectionPreview(item, location: placed)
        XCTAssertEqual(preview, fixture.icon)
        do {
            _ = try await wb.collectionPreview(item, location: placed)
            XCTFail("An old card cannot resolve A's files through B")
        } catch BuildingFurnitureInputError.wrongOfflinePin {}
        wb.selectCollectionItem(item, expected: fixture.pin)
        await wb.waitForIdle()
        XCTAssertNil(wb.selectedBundle)
        XCTAssertTrue(wb.projectCopyUnavailable)
        XCTAssertTrue(b.state.assetPins.isEmpty && b.cad.manifest.furniture.isEmpty)
        let existing = try XCTUnwrap(a.cad.manifest.furniture.first)
        let snapshot = try a.wallSnapshot()
        let pick = BuildingFurnitureSelection(item: existing, number: 1, floor: floor, snapshot: snapshot,
                                              mount: a.mountID, preferredWall: nil)
        try a.removeFurniture(selection: pick)
        let retained = Inventory.Location.project(fixture.pin, placed: false)
        XCTAssertEqual(wa.collectionInventory.location(item), retained)
        try check(a, fixture, ids: [])
        let gone = try a.wallSnapshot()
        _ = try a.undoWallChange(expectedChangeCount: gone.changeCount, expectedWallRevision: gone.wallRevision)
        XCTAssertEqual(wa.collectionInventory.location(item), placed)
        wa.selectCollectionItem(item, expected: fixture.pin)
        wa.cancel()
        await wa.waitForIdle()
        XCTAssertNil(wa.selectedBundle)
        wa.selectCollectionItem(item, expected: fixture.pin)
        await wa.waitForIdle()
        XCTAssertTrue(wa.isSelectedProjectCopy(fixture.pin))
        XCTAssertEqual(wa.selectedBundle?.rootURL.lastPathComponent, fixture.pin.manifestSHA256)
        let secondID = try await put(item, in: wa, x: 2100)
        XCTAssertNotEqual(secondID, firstID)
        try check(a, fixture, ids: [firstID, secondID])
        let stillEmpty = try await wb.library.list()
        XCTAssertTrue(stillEmpty.isEmpty && b.state.assetPins.isEmpty)
        try await a.checkpoint()
        try await a.close()
        try await b.close()
        let final = try await BuildingEditorProjectSession.open(at: url, assetLibraryDirectory: empty)
        try check(final, fixture, ids: [firstID, secondID])
        try await final.close()
    }

    func testProjectDamageDoesNotBorrowCleanLibraryOrReplaceRetiredPin() async throws {
        let root = try temporaryRoot()
        let library = FurnitureAssetLibrary(rootURL: root.appendingPathComponent("Library"))
        let fx = try await seed(root, library: library)
        let resources = root.appendingPathComponent("resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: false)
        let copy = try await library.makeOfflineCopy(pin: fx.pin, to: resources.appendingPathComponent(fx.pin.manifestSHA256))
        let w = BuildingFurnitureWorkspace(library: library, resourcesDirectory: resources) { _, _, _ in
            XCTFail("Never place an incomplete project copy")
        }
        w.projectPins = { [pin = fx.pin] in [pin] }
        await w.refreshPickerRows()
        let state = Inventory.Location.project(fx.pin, placed: false)
        XCTAssertEqual(w.collectionInventory.location(fx.item), state)
        let thumbnail = try XCTUnwrap(copy.manifest.thumbnail)
        let texture = try XCTUnwrap(copy.manifest.dependencies.first { $0.role == .texture })
        let license = try XCTUnwrap(copy.manifest.licenseFile)
        for file in [thumbnail, texture, license] {
            let url = copy.rootURL.appendingPathComponent(file.relativePath)
            let bytes = try Data(contentsOf: url)
            var damaged = bytes
            damaged[0] ^= 1
            try damaged.write(to: url, options: .atomic)
            if file == thumbnail {
                do {
                    _ = try await w.collectionPreview(fx.item, location: state)
                    XCTFail("Mismatch must not fall through to the library")
                } catch FurnitureAssetLibraryError.hashMismatch(_) {}
            } else {
                let preview = try await w.collectionPreview(fx.item, location: state)
                XCTAssertEqual(preview, fx.icon)
            }
            w.selectCollectionItem(fx.item, expected: fx.pin)
            await w.waitForIdle()
            XCTAssertNil(w.selectedBundle)
            XCTAssertTrue(w.projectCopyUnavailable)
            w.confirmPlan(.collection(fx.item), id: UUID(),
                pose: .init(planXMM: 800, planYMM: 1500, floorElevationMM: 0,
                            elevationAboveFloorMM: 0, yawDegrees: 0, anchor: .bottomCenter),
                room: nil, chinese: true, validate: {})
            await w.waitForIdle()
            XCTAssertNil(w.completedPlacementID)
            XCTAssertTrue(w.projectCopyUnavailable)
            try bytes.write(to: url, options: .atomic)
        }
        let intact = try await library.open(pin: fx.pin)
        XCTAssertEqual(try intact.pin(), fx.pin)
        w.projectPins = { [] }
        XCTAssertEqual(w.collectionInventory.location(fx.item), .library)
        w.selectCollectionItem(fx.item, expected: fx.pin)
        await w.waitForIdle()
        XCTAssertNil(w.selectedBundle)
        XCTAssertTrue(w.projectCopyUnavailable)
        await w.stop()
    }
}
#endif
