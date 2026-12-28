// SPDX-License-Identifier: MPL-2.0
#if os(iOS)
import Foundation
import UIKit
import XCTest
import FloeBuildingAssets
import FloeBuildingCAD
import FloeBuildingProject
import FloeBuildingRecords
import FloeBuildingWorkspace
import FloeInteriorCore
@testable import FloeBuildingEditor

@MainActor
final class BuildingFurnitureSnapshotIntegrationTests: XCTestCase {
    private typealias Session = BuildingEditorProjectSession
    private typealias Pin = FurnitureAssetPin

    // Only test-owned data. Keep failed fixtures for diagnosis.
    private func fixture(rejected: Bool = false,
                         _ body: (Session, Pin, URL) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("FurnitureSelection-" + UUID().uuidString, isDirectory: true)
        let source = root.appendingPathComponent("Input", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        let obj = Data("""
        mtllib body.mtl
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
        """.utf8)
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { context in
            UIColor.orange.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        }
        let mtl = Data("newmtl enamel\nKd 1 1 1\nmap_Kd color.png\n".utf8)
        let inputs = ["body.obj": obj, "body.mtl": mtl, "color.png": image]
        for (path, bytes) in inputs {
            try bytes.write(to: source.appendingPathComponent(path), options: .withoutOverwriting)
        }
        let p = try await Session.create(at: root.appendingPathComponent("Project"), name: "QA",
                                         assetLibraryDirectory: root.appendingPathComponent("Library"))
        do {
            let records = try await p.recordsSnapshot()
            let room = try await p.createRoomRecord(name: "Room", expectedRevision: records.project.revision)
            try await p.createInitialRoom(recordsRoomID: room, widthMM: 4000, depthMM: 3200,
                                          heightMM: 2700, wallThicknessMM: 200)
            p.selectFurnitureRoom(room)
            let w = try XCTUnwrap(p.furniture)
            w.openAssets = BuildingOpenAssetStore(directory: root.appendingPathComponent("Offline"), offlineOnly: true)
            w.importOBJ(folder: source, relativePath: "body.obj", name: "Private cube",
                        unit: .millimetre, orientation: .cadYUp)
            await w.waitForIdle()
            XCTAssertNil(w.errorDetails)
            let pin = try XCTUnwrap(w.selectedBundle).pin()
            XCTAssertEqual(pin.dependencySHA256.count, 2)
            w.xText = "1300"
            w.yText = "1500"
            w.elevationText = rejected ? "3000" : "0"
            w.place()
            await w.waitForIdle()
            if rejected {
                XCTAssertNotNil(w.errorDetails)
                XCTAssertNil(w.completedPlacementID)
                XCTAssertTrue(p.state.assetPins.isEmpty && p.cad.manifest.furniture.isEmpty)
            } else {
                XCTAssertNil(w.errorDetails)
                XCTAssertEqual(p.state.assetPins, [pin])
                XCTAssertEqual(p.cad.manifest.furniture.count, 1)
            }
            try verify(pin, at: p.workingCopy.assetResourcesDirectoryURL)
            try await body(p, pin, root)
            for (path, bytes) in inputs {
                XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent(path)), bytes)
            }
            if !p.closed { try await p.close() }
            try FileManager.default.removeItem(at: root)
        } catch {
            if !p.closed { try? await p.close(discardWorkingCopy: false) }
            throw error
        }
    }

    private func verify(_ pin: Pin, at directory: URL) throws {
        let copy = try FurnitureAssetOfflineCopy(rootURL: directory.appendingPathComponent(pin.manifestSHA256))
        XCTAssertEqual(copy.pin, pin)
        XCTAssertEqual(try copy.bundle.pin(), pin)
    }

    private func undo(_ p: Session) throws {
        let s = try p.wallSnapshot()
        _ = try p.undoWallChange(expectedChangeCount: s.changeCount, expectedWallRevision: s.wallRevision)
        XCTAssertTrue(p.canRedoWallChange)
        XCTAssertTrue(p.state.assetPins.isEmpty && p.cad.manifest.furniture.isEmpty)
    }

    private func published(_ p: Session, pin: Pin, present: Bool) throws {
        let generation = try XCTUnwrap(try p.repository.currentGeneration())
        XCTAssertEqual(generation.generationID, p.workingCopy.baseGenerationID)
        XCTAssertEqual(generation.generationID, p.published?.generationID)
        let files = generation.record.files.filter {
            $0.section == .assetResources && $0.relativePath.hasPrefix(pin.manifestSHA256 + "/")
        }
        XCTAssertEqual(files.count, present ? 5 : 0)
        if present { try verify(pin, at: generation.assetResourcesDirectoryURL) }
    }

    private func portable(_ p: Session, pin: Pin, present: Bool) async throws {
        let copy = try await p.saveBuildingCopy(title: "Synthetic copy")
        let url = p.projectCopyURL(copy)
        let checked = try BuildingProjectRepository.verifyPortableCopy(at: url)
        XCTAssertEqual(checked.generationID, p.published?.generationID)
        let resources = url.appendingPathComponent("Generations").appendingPathComponent(checked.generationID)
            .appendingPathComponent("AssetResources")
        if present { try verify(pin, at: resources) }
        else { XCTAssertFalse(FileManager.default.fileExists(atPath: resources.appendingPathComponent(pin.manifestSHA256).path)) }
    }

    func testUndoSaveRedoSaveRetainsFullPrivatePackageAndReopens() async throws {
        try await fixture { p, pin, _ in
            let placement = try XCTUnwrap(p.cad.manifest.furniture.first)
            let mount = p.mountID, work = p.workingCopy.workingCopyID
            try self.undo(p)
            try await p.checkpoint()
            try self.published(p, pin: pin, present: false)
            try await self.portable(p, pin: pin, present: false)
            XCTAssertTrue(p.canRedoWallChange)
            XCTAssertEqual(p.mountID, mount)
            XCTAssertEqual(p.workingCopy.workingCopyID, work)
            try self.verify(pin, at: p.workingCopy.assetResourcesDirectoryURL)
            // A second save before redo must still omit the unreferenced files.
            try await p.checkpoint()
            try self.published(p, pin: pin, present: false)
            XCTAssertTrue(p.canRedoWallChange)
            let s = try p.wallSnapshot()
            _ = try p.redoWallChange(expectedChangeCount: s.changeCount, expectedWallRevision: s.wallRevision)
            XCTAssertEqual(p.state.assetPins, [pin])
            XCTAssertEqual(p.cad.manifest.furniture.first?.placementInput, placement.placementInput)
            try await p.checkpoint()
            try self.published(p, pin: pin, present: true)
            try await self.portable(p, pin: pin, present: true)
            try await p.reopenSavedMount()
            XCTAssertNotEqual(p.mountID, mount)
            XCTAssertEqual(p.cad.manifest.furniture.first?.placementInput, placement.placementInput)
            XCTAssertEqual(p.state.assetPins, [pin])
            try self.verify(pin, at: p.workingCopy.assetResourcesDirectoryURL)
        }
    }

    func testRejectedPlacementStaysOnlyInCurrentWorkAndNotInReopenedGeneration() async throws {
        try await fixture(rejected: true) { p, pin, _ in
            let mount = p.mountID
            try await p.checkpoint()
            try self.published(p, pin: pin, present: false)
            try await self.portable(p, pin: pin, present: false)
            try self.verify(pin, at: p.workingCopy.assetResourcesDirectoryURL)
            try await p.reopenSavedMount()
            XCTAssertNotEqual(p.mountID, mount)
            XCTAssertFalse(p.canRedoWallChange)
            XCTAssertFalse(FileManager.default.fileExists(atPath:
                p.workingCopy.assetResourcesDirectoryURL.appendingPathComponent(pin.manifestSHA256).path))
        }
    }

    func testRecoveryDoesNotAdoptOldReceiptOrPublishUntilExplicitSave() async throws {
        try await fixture { p, pin, root in
            try self.undo(p)
            try await p.checkpoint()
            try self.published(p, pin: pin, present: false)
            let directory = p.projectDirectory, id = p.workingCopy.workingCopyID, mount = p.mountID
            try await p.close(discardWorkingCopy: false)
            let options = try await Session.recoveryOptions(at: directory)
            XCTAssertTrue(options.workingCopies.contains { $0.id == id && $0.isBasedOnCurrentGeneration })
            let restored = try await Session.open(at: directory, assetLibraryDirectory: root.appendingPathComponent("Empty"),
                                                  choice: .workingCopy(id))
            do {
                XCTAssertNotEqual(restored.mountID, mount)
                XCTAssertFalse(restored.canRedoWallChange)
                XCTAssertTrue(restored.hasUnpublishedChanges)
                XCTAssertTrue(restored.state.assetPins.isEmpty && restored.cad.manifest.furniture.isEmpty)
                try self.verify(pin, at: restored.workingCopy.assetResourcesDirectoryURL)
                try self.published(restored, pin: pin, present: false)
                // Without proof of ownership the extra directory is an unknown historical attachment.
                try await restored.checkpoint()
                try self.published(restored, pin: pin, present: true)
                try await self.portable(restored, pin: pin, present: true)
                XCTAssertTrue(restored.state.assetPins.isEmpty)
                try await restored.close()
            } catch {
                if !restored.closed { try? await restored.close(discardWorkingCopy: false) }
                throw error
            }
        }
    }

    func testPreviouslyPublishedPackageSurvivesUndoEvenWithoutRemainingPin() async throws {
        try await fixture { p, pin, _ in
            try await p.checkpoint()
            try self.published(p, pin: pin, present: true)
            try self.undo(p)
            try await self.portable(p, pin: pin, present: true)
            try self.published(p, pin: pin, present: true)
            XCTAssertTrue(p.state.assetPins.isEmpty)
        }
    }

    func testOrdinaryLastRemovalKeepsPinAndWorkingPackage() async throws {
        try await fixture { p, pin, _ in
            let s = try p.wallSnapshot()
            let selection = BuildingFurnitureSelection(item: try XCTUnwrap(p.cad.manifest.furniture.first),
                number: 1, floor: try XCTUnwrap(s.storeys.first?.id), snapshot: s, mount: p.mountID, preferredWall: nil)
            try p.removeFurniture(selection: selection)
            XCTAssertTrue(p.cad.manifest.furniture.isEmpty)
            XCTAssertEqual(p.state.assetPins, [pin])
            try await p.checkpoint()
            try self.published(p, pin: pin, present: true)
            try await p.reopenSavedMount()
            XCTAssertEqual(p.state.assetPins, [pin])
            XCTAssertTrue(p.cad.manifest.furniture.isEmpty)
        }
    }
}
#endif
