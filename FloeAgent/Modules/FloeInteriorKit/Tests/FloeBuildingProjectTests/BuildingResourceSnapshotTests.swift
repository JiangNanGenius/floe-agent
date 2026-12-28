// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import FloeBuildingProject
import FloeBuildingRecords

final class BuildingResourceSnapshotTests: XCTestCase {
    func testProjectionCopiesOnlySelectedBytesAndFencesEqualLengthChangeToExcludedFile() throws {
        let root = try ProjectTestSupport.makeSpace("resource-projection")
        let source = root.appendingPathComponent("source")
        let local = source.appendingPathComponent("draft/files/user.obj")
        try ProjectTestSupport.write("abc", to: local)
        try ProjectTestSupport.write("kept", to: source.appendingPathComponent("historic/surface.bin"))
        let select: @Sendable ([BuildingFileRecord]) -> [BuildingFileRecord] = { files in
            files.filter { $0.section == .assetResources && $0.relativePath == "historic/surface.bin" }
        }
        let saved = try BuildingProjectRepository.captureResourceSnapshot(
            source: source, to: root.appendingPathComponent("first"), select: select)
        XCTAssertEqual(saved.files.map(\.relativePath), ["historic/surface.bin"])
        XCTAssertEqual(saved.totalByteCount, 4)
        XCTAssertEqual(saved.treeSHA256, ProjectFileTreeDigest.digest(saved.files))
        XCTAssertFalse(FileManager.default.fileExists(atPath: saved.directoryURL.appendingPathComponent("draft").path))
        XCTAssertEqual(try Data(contentsOf: local), Data("abc".utf8))

        let next = root.appendingPathComponent("second")
        XCTAssertThrowsError(try BuildingProjectRepository.captureResourceSnapshot(
            source: source, to: next, progress: { event in
                if event.completedFiles == 1 {
                    do { try ProjectTestSupport.write("xyz", to: local) }
                    catch { XCTFail("Fixture update failed: \(error)") }
                }
            }, select: select)) { error in
                XCTAssertEqual(error as? BuildingProjectError, .sourceChangedDuringCommit("assetResources"))
            }
        XCTAssertEqual(try Data(contentsOf: local), Data("xyz".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: next.path))
        XCTAssertEqual(try Data(contentsOf: saved.directoryURL.appendingPathComponent("historic/surface.bin")),
                       Data("kept".utf8))
        try FileManager.default.removeItem(at: root)
    }

    func testSelectionCannotInjectOrDuplicateInventoryEntries() throws {
        let root = try ProjectTestSupport.makeSpace("resource-selection")
        let source = root.appendingPathComponent("source")
        try ProjectTestSupport.write("file", to: source.appendingPathComponent("unknown.bin"))
        let target = root.appendingPathComponent("snapshot")
        for duplicate in [false, true] {
            XCTAssertThrowsError(try BuildingProjectRepository.captureResourceSnapshot(
                source: source, to: target, select: { original in
                    if duplicate { return original + original }
                    return original + [BuildingFileRecord(section: .assetResources, relativePath: "unseen.bin",
                        byteCount: 4, sha256: String(repeating: "0", count: 64))]
                })) { error in
                    XCTAssertEqual(error as? BuildingProjectError, .ioFailure("Invalid resource snapshot selection"))
                }
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        }
        try FileManager.default.removeItem(at: root)
    }
}
