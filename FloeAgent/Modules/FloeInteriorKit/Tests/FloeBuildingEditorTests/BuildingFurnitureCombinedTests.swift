// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import XCTest
import FloeBuildingAssets
@testable import FloeBuildingEditor

@MainActor
final class BuildingFurnitureCombinedTests: XCTestCase {
    /// Metadata alone can exercise the two lists. These stand-in pins must
    /// never be used to open a bundle or to claim that its bytes are valid.
    func testMixedProjectKeepsCollectionAndBothPolyHavenEditionsSeparate() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let workspace = BuildingFurnitureWorkspace(
            library: FurnitureAssetLibrary(rootURL: folder.appendingPathComponent("Empty")),
            resourcesDirectory: folder.appendingPathComponent("Resources")
        ) { _, _, _ in XCTFail("Filtering must not place anything") }
        let item = try XCTUnwrap(BuildingFurnitureCollection.bundled?.items.first { $0.id == "s11" })
        let current = BuildingOpenModel(.chair)
        let old = BuildingOpenModel(.chair, geometryOnly: true)
        func record(_ id: String, _ version: String, _ digit: String) -> FurnitureAssetPin {
            let hash = String(repeating: digit, count: 64)
            return FurnitureAssetPin(assetID: id, version: version, manifestSHA256: hash,
                                     sourceSHA256: hash, dependencySHA256: [:])
        }
        let legacy = record(old.assetID, old.version, "a")
        let textured = record(current.assetID, current.version, "b")
        let saved = record(item.assetID, item.version, "c")
        workspace.projectPins = { [legacy, saved] }
        XCTAssertEqual(workspace.visibleProjectCollection.map(\.id), [item.id])
        XCTAssertEqual(workspace.visibleProjectModels.map(\.id), [old.id])
        XCTAssertFalse(workspace.hasProjectCopy(.chair))
        XCTAssertTrue(workspace.isAvailable(old))
        XCTAssertFalse(workspace.isAvailable(current))
        workspace.projectPins = { [legacy, saved, textured] }
        XCTAssertEqual(Set(workspace.visibleProjectModels.map(\.version)), [old.version, current.version])
        XCTAssertTrue(workspace.hasProjectCopy(.chair))
        XCTAssertEqual(workspace.collectionInventory.location(item), .project(saved, placed: false))
        workspace.projectPins = { [textured] }
        XCTAssertTrue(workspace.visibleProjectCollection.isEmpty)
        XCTAssertEqual(workspace.collectionInventory.location(item), .remote)
        XCTAssertEqual(workspace.visibleProjectModels.map(\.id), [current.id])
        XCTAssertFalse(workspace.isAvailable(old))
        XCTAssertNil(workspace.selectedBundle)
        await workspace.stop()
    }

    func testOnlyMatchingDownloadCanExplainCurrentEditionOrCollectionFailure() throws {
        let request = UUID()
        let member = try XCTUnwrap(BuildingFurnitureCollection.bundled?.items.first { $0.id == "s10" })
        let old = BuildingPlanItem.openModel(BuildingOpenModel(.table, geometryOnly: true))
        let current = BuildingPlanItem.catalog(.table)
        XCTAssertEqual(old.key.assetID, current.key.assetID)
        XCTAssertNotEqual(old.key.version, current.key.version)
        @MainActor func failure(_ item: BuildingPlanItem, _ owner: UUID, _ code: URLError.Code) -> String {
            BuildingWallPlanEditor.placementFailure(item, id: request, download: (id: owner, code: code), chinese: true)
        }
        for item in [current, .collection(member)] {
            XCTAssertTrue(failure(item, request, .timedOut).contains("网络"))
            XCTAssertFalse(failure(item, UUID(), .timedOut).contains("下载"))
            XCTAssertFalse(failure(item, request, .cancelled).contains("下载"))
        }
        XCTAssertTrue(failure(old, request, .timedOut).contains("本地"))
        XCTAssertFalse(failure(old, request, .timedOut).contains("下载"))
    }
}
#endif
