// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import FloeBuildingAssets
import FloeBuildingProject
import FloeBuildingRecords
@testable import FloeBuildingEditor

final class BuildingFurnitureSnapshotSelectionTests: XCTestCase {
    private typealias Plan = BuildingFurnitureSnapshotSelection
    private func digest(_ c: Character) -> String { String(repeating: c, count: 64) }
    private func record(_ path: String, _ hash: Character, bytes: Int = 64) -> BuildingFileRecord {
        .init(section: .assetResources, relativePath: path, byteCount: bytes, sha256: digest(hash))
    }

    private func receipt(_ root: Character = "a", version: String = "1") -> Plan.Receipt {
        let prefix = digest(root) + "/"
        let pin = FurnitureAssetPin(assetID: "user.33514ad4-a217-4b43-95dd-5025fdf83da4", version: version,
                                    manifestSHA256: digest(root), sourceSHA256: digest("1"),
                                    dependencySHA256: ["m.mtl": digest("2"), "tile.jpg": digest("3")])
        return .init(pin: pin, files: [
            record(prefix + "manifest.json", root), record(prefix + "pin.json", "0"),
            record(prefix + "files/private.obj", "1"), record(prefix + "files/m.mtl", "2"),
            record(prefix + "files/tile.jpg", "3"), record(prefix + "metadata/thumbnail/preview.png", "4"),
            record(prefix + "metadata/license/notice.txt", "5")
        ])
    }

    func testRejectedOrUndoneFirstPlacementExcludesOnlyNewPackageAndLeavesRedoSource() {
        let fresh = receipt(), old = receipt("b", version: "0")
        let other = [record("surface-" + digest("3") + ".jpg", "3"),
                     record("legacy/files/private.obj", "1"), record(digest("a") + "-extra/pin.json", "0")]
        let full = other + fresh.files + old.files
        let plan = Plan(receipts: [fresh], baseline: old.files, pins: [], placedAssetIDs: [])
        let selection = plan.project(full)
        XCTAssertEqual(selection.source, full)
        XCTAssertEqual(selection.included, other + old.files)
        XCTAssertTrue(selection.matches(sourceAfter: full, destination: other + old.files))
        let redo = Plan(receipts: [fresh], baseline: old.files, pins: [fresh.pin],
                        placedAssetIDs: [fresh.pin.assetID])
        XCTAssertEqual(redo.project(full).included, full)
    }

    func testRetainedPinWithoutAnyInstanceAndAnyLiveVersionProtectPackage() {
        let fresh = receipt(), sibling = receipt("c", version: "2")
        for pins in [[fresh.pin], [sibling.pin]] {
            let plan = Plan(receipts: [fresh], baseline: [], pins: pins, placedAssetIDs: [])
            XCTAssertFalse(plan.needsInventory)
            XCTAssertEqual(plan.project(fresh.files).included, fresh.files)
        }
        let live = Plan(receipts: [fresh], baseline: [], pins: [], placedAssetIDs: [fresh.pin.assetID])
        XCTAssertEqual(live.project(fresh.files).included, fresh.files)
        let both = Plan(receipts: [fresh, sibling], baseline: [], pins: [], placedAssetIDs: [])
        let full = fresh.files + sibling.files
        XCTAssertEqual(both.project(full).included, full)
    }

    func testUnregisteredRecoveredPreviouslyPublishedAndAmbiguousCopiesArePreserved() {
        let fresh = receipt()
        XCTAssertEqual(Plan.keepAll.project(fresh.files).included, fresh.files)
        for old in [fresh.files, [record(digest("a") + "/legacy.bin", "7")]] {
            let plan = Plan(receipts: [fresh], baseline: old, pins: [], placedAssetIDs: [])
            XCTAssertEqual(plan.project(fresh.files).included, fresh.files)
        }
        let duplicate = Plan(receipts: [fresh, fresh], baseline: [], pins: [], placedAssetIDs: [])
        XCTAssertEqual(duplicate.project(fresh.files).included, fresh.files)
    }

    func testChangedBytesMissingMemberAndUnknownAttachmentKeepWholeGroup() {
        let fresh = receipt()
        let plan = Plan(receipts: [fresh], baseline: [], pins: [], placedAssetIDs: [])
        for index in fresh.files.indices {
            var rows = fresh.files
            let file = rows.remove(at: index)
            XCTAssertEqual(plan.project(rows).included, rows)
            rows.append(record(file.relativePath, "f", bytes: file.byteCount))
            XCTAssertEqual(plan.project(rows).included, rows)
        }
        for extra in [record(digest("a") + "/other.txt", "e"), fresh.files[1],
                      record(digest("A") + "/other.txt", "e")] {
            let rows = fresh.files + [extra]
            XCTAssertEqual(plan.project(rows).included, rows)
        }
    }

    func testEvenExcludedFilesParticipateInSourceChangeCheck() {
        let fresh = receipt()
        let kept = [record("unrelated.jpg", "c")]
        let source = fresh.files + kept
        let pair = Plan(receipts: [fresh], baseline: [], pins: [], placedAssetIDs: []).project(source)
        XCTAssertEqual(pair.included, kept)
        XCTAssertFalse(pair.matches(sourceAfter: Array(source.dropFirst()), destination: kept))
        XCTAssertFalse(pair.matches(sourceAfter: source, destination: source))
        XCTAssertFalse(pair.matches(sourceAfter: source, destination: []))
    }

    #if os(iOS)
    /// Use only a new test-host directory and the real library writer. Exercise
    /// the exact manifest and pin encoding rather than mirroring it in the test.
    @MainActor
    func testRealPrivateOBJReceiptIsBoundToOneMountAndOnlyANewDestination() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let input = root.appendingPathComponent("Input", isDirectory: true)
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        let obj = Data("""
        mtllib m.mtl
        v 0 0 0
        v 40 0 0
        v 0 40 0
        v 0 0 40
        usemtl white
        f 1 3 2
        f 1 2 4
        f 2 3 4
        f 3 1 4
        """.utf8)
        let main = input.appendingPathComponent("private.obj")
        try obj.write(to: main, options: .withoutOverwriting)
        try Data("newmtl white\nKd 1 1 1\n".utf8).write(to: input.appendingPathComponent("m.mtl"),
                                                        options: .withoutOverwriting)
        let p = try await BuildingEditorProjectSession.create(at: root.appendingPathComponent("Home"),
            name: "Snapshot QA", assetLibraryDirectory: root.appendingPathComponent("Library"))
        let library = p.assetLibrary
        let asset = "user." + UUID().uuidString.lowercased()
        _ = try await library.importOBJ(sourceRootURL: input, relativePath: "private.obj", assetID: asset,
            version: "1", name: "QA", provenance: .userProvided(source: "User-selected OBJ package"),
            sourceBoundsUnit: .millimetre, sourceOrientation: .cadYUp)
        let pin = try await library.pin(assetID: asset, version: "1")
        let working = p.workingCopy, directory = working.assetResourcesDirectoryURL
        let scope = BuildingFurnitureCopyLedger.Scope(mountID: p.mountID, workingCopyID: working.workingCopyID,
                                                      resources: directory)
        let ledger = BuildingFurnitureCopyLedger(scope: scope)
        let target = directory.appendingPathComponent(pin.manifestSHA256, isDirectory: true)
        let copy = try await ledger.makeOfflineCopy(library: library, pin: pin, to: target)
        XCTAssertEqual(copy.pin, pin)
        XCTAssertEqual(pin.dependencySHA256.count, 1)
        let frozen = try BuildingProjectRepository.captureDirectorySnapshot(
            source: directory, to: root.appendingPathComponent("SyntheticInventory"))
        let full = frozen.files.map { BuildingFileRecord(section: .assetResources,
            relativePath: $0.relativePath, byteCount: $0.byteCount, sha256: $0.sha256) }
        let expected = full.filter { !$0.relativePath.hasPrefix(pin.manifestSHA256 + "/") }
        XCTAssertEqual(full.count - expected.count, 4)
        let active = ledger.selection(mountID: p.mountID, workingCopy: working, published: p.published,
                                      pins: [], placements: [])
        XCTAssertEqual(active.project(full).included, expected)
        let other = ledger.selection(mountID: UUID(), workingCopy: working, published: p.published,
                                     pins: [], placements: [])
        XCTAssertEqual(other.project(full).included, full)
        let unknown = ledger.selection(mountID: p.mountID, workingCopy: working, published: nil,
                                       pins: [], placements: [])
        XCTAssertEqual(unknown.project(full).included, full)
        let recovered = BuildingFurnitureCopyLedger(scope: scope)
        do {
            _ = try await recovered.makeOfflineCopy(library: library, pin: pin, to: target)
            XCTFail("A pre-existing package must not be adopted")
        } catch FurnitureAssetLibraryError.destinationExists(_) {}
        XCTAssertEqual(recovered.selection(mountID: p.mountID, workingCopy: working, published: p.published,
                                           pins: [], placements: []).project(full).included, full)
        XCTAssertEqual(try copy.bundle.pin(), pin)
        XCTAssertEqual(try Data(contentsOf: main), obj)
        try await p.close(discardWorkingCopy: false)
    }
    #endif
}
