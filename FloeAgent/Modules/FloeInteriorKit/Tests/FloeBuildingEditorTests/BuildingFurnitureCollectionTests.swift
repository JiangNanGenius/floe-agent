// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
#if os(iOS)
import FloeBuildingResources
#endif
@testable import FloeBuildingEditor

final class BuildingFurnitureCollectionTests: XCTestCase {
    private typealias Catalog = BuildingFurnitureCollection

    private func directory() throws -> URL {
        #if os(iOS)
        return try BuildingResourceCatalog.collectionDirectory()
        #else
        return URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Sources/FloeBuildingResources/Resources/FurnitureCollection")
        #endif
    }

    func testCatalogShipsOnlyMetadataWithUniqueModels() throws {
        let root = try directory()
        let catalog = try Catalog(directory: root)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path).filter { !$0.hasPrefix(".") }
        XCTAssertTrue(names.allSatisfy { $0.hasSuffix(".txt") || $0.hasSuffix(".json") })
        XCTAssertGreaterThanOrEqual(catalog.items.count, 300)
        XCTAssertEqual(Set(catalog.items.map(\.contentSHA)).count, catalog.items.count)
        XCTAssertEqual(Set(catalog.items.map(\.source)).count, catalog.items.count)
        XCTAssertEqual(Catalog.readRoutes(in: root)?.catalog, Catalog.catalogHash)
        for item in catalog.items {
            XCTAssertFalse(item.zh.isEmpty || item.en.isEmpty || item.artist.isEmpty)
            XCTAssertEqual(item.source.host, "www.sweethome3d.com")
            XCTAssertEqual(item.rotation.count, 9)
            XCTAssertGreaterThan(item.dimensions.min(), 0)
            for member in item.members {
                XCTAssertGreaterThanOrEqual(member.offset, 0)
                XCTAssertLessThanOrEqual(member.offset + member.length, item.model.size)
            }
        }
    }

    func testRetargetingOnlyChangesTheProviderDirectory() throws {
        let catalog = try Catalog(directory: directory())
        let item = try XCTUnwrap(catalog.items.first)
        let path = "/library" + item.path + ".zip"
        func route(_ path: String, _ key: String = Catalog.catalogHash) -> URL? {
            Catalog.Routes(catalog: key, routes: [item.id + ".zip": path]).alternative(for: item, preview: false)
        }
        XCTAssertEqual(route(path)?.absoluteString, "https://www.sweethome3d.com" + path)
        XCTAssertNil(route(path, "earlier"))
        for bad in ["/library/scopia/unrelated.zip", "//other.org" + path, "/../x" + path, path + "?key", path + ".png"] {
            XCTAssertNil(route(bad))
        }
    }

    func testAddressChangesAreAcceptedAsOneCatalogBoundSet() throws {
        let catalog = try Catalog(directory: directory())
        let item = try XCTUnwrap(catalog.items.first)
        let path = "/moved" + item.path
        let key = item.id + ".zip"
        func verify(_ changes: [String: String], catalogID: String = Catalog.catalogHash) throws -> Catalog.Routes? {
            let data = try JSONSerialization.data(withJSONObject: ["catalog": catalogID, "routes": changes])
            return catalog.verifiedRoutes(data)
        }
        XCTAssertNotNil(try verify([:]))
        XCTAssertNotNil(try verify([key: path + ".zip", item.id + ".png": path + ".png"]))
        XCTAssertNil(try verify([key: path + ".zip"], catalogID: "other"))
        XCTAssertNil(try verify([key: path + ".zip", "unknown.png": path + ".png"]))
        for wrong in ["//site" + path + ".zip", path + ".png", "/new/scopia/other.zip", "/../" + path + ".zip"] {
            XCTAssertNil(try verify([key: wrong]))
        }
        XCTAssertNil(catalog.verifiedRoutes(Data(repeating: 32, count: Catalog.routeLimit + 1)))
        XCTAssertNil(catalog.verifiedRoutes(Data("not json".utf8)))
    }

    func testDamagedModelRejectedBeforeConversion() throws {
        let item = try XCTUnwrap(Catalog(directory: directory()).items.first)
        XCTAssertThrowsError(try item.converted(Data(repeating: 0, count: item.model.size)))
        XCTAssertThrowsError(try item.converted(Data()))
        XCTAssertFalse(item.icon.accepts(Data(repeating: 0, count: item.icon.size)))
    }
}
