// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import CryptoKit
import FloeTools
@testable import FloeWorkspace

final class CADMachiningCompanionTests: XCTestCase {
    private typealias Row = [String: Any]
    private let fm = FileManager.default
    private func fixture() throws -> (root: URL, service: WorkspaceFileService, cad: URL, sidecar: URL, printing: URL) {
        let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("cad-print-" + UUID().uuidString)
        let cad = root.appendingPathComponent("A.floecad"), sidecar = CADMachiningCompanion.directory(forCADURL: cad)
        let printing = sidecar.appendingPathComponent("Printing")
        try fm.createDirectory(at: cad, withIntermediateDirectories: true)
        try fm.createDirectory(at: printing, withIntermediateDirectories: true)
        for file in ["manifest.json", "document.json"] { try Data("{}".utf8).write(to: cad.appendingPathComponent(file)) }
        let owner = UUID().uuidString, first = UUID().uuidString, second = UUID().uuidString
        func mesh(_ points: [Float]) throws -> String {
            let bytes = points.withUnsafeBytes { Data($0) }
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            try bytes.write(to: printing.appendingPathComponent(digest + ".mesh"))
            return digest
        }
        let raw = try mesh([0,0,0,2,0,0,0,0,2]), placed = try mesh([-1,1,0,1,1,0,-1,-1,0])
        let model = try mesh([2,1,0,4,1,0,2,-1,0]) + ".mesh"
        let imported = try mesh([5,1,0,7,1,0,5,-1,0]) + ".mesh"
        let initial: Row = ["version": 1, "sourceFrame": "cadWorldYUp", "rotationRows": [1,0,0,0,0,-1,0,1,0],
            "translationMM": [-1,1,0], "sourceGeometrySHA256": raw, "geometrySHA256": placed, "geometryAsset": placed + ".mesh"]
        let source: Row = ["kind":"cad", "sourceOwnerID":owner, "sourceDocumentID":"cad:" + owner, "sourceLocator":"CAD/" + owner,
            "sourceRevision":"cad:1", "sourceName":"Part", "sourceHadUnsavedChanges":false, "geometrySHA256":raw,
            "geometryAsset":raw + ".mesh", "initialPlacement":initial, "capturedAt":1, "outputUnit":"mm",
            "includedBodyIDs":[UUID().uuidString], "includedInstanceIDs":[], "acceptedPartialGeometry":false,
            "excludedObjectCount":0, "formatLoss":[], "workspaceID":UUID().uuidString]
        let placement: Row = ["sourceGeometrySHA256":raw, "rotation":[0,0,0,1], "scale":1, "repair":false]
        let objects: [Row] = [
            ["id":UUID().uuidString, "plateID":first, "name":"Part", "meshAsset":model, "toolID":0, "cadPlacement":placement],
            ["id":UUID().uuidString, "plateID":second, "name":"Insert", "meshAsset":imported, "toolID":0]]
        let plates: [Row] = [["id":first, "name":"Fit", "resultAsset":"old.gcode", "resultFingerprint":"previous", "resultLayerCount":4],
                             ["id":second, "name":"Spare", "printerID":UUID().uuidString]]
        let manifest: Row = ["projectID":owner, "revision":42, "plateID":first, "meshAsset":model, "cadAttached":true,
            "preset":"generic-marlin-pla-v1", "layerHeight":0.2, "processSettings":["sliceShells":3], "objects":objects,
            "plates":plates, "sourceSnapshot":source, "resultAsset":"old.gcode", "resultFingerprint":"old",
            "resultLayerCount":4, "printerID":UUID().uuidString, "delivery":["state":"sending"]]
        try write(manifest, in: printing)
        for name in ["old.gcode", "obsolete.mesh", ".print.lock", "device.json"] {
            try Data("stale".utf8).write(to: printing.appendingPathComponent(name))
        }
        return (root, WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root)), cad, sidecar, printing)
    }

    private func read(_ directory: URL) throws -> Row {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: directory.appendingPathComponent("print.json"))) as? Row)
    }
    private func write(_ row: Row, in directory: URL) throws {
        try JSONSerialization.data(withJSONObject: row).write(to: directory.appendingPathComponent("print.json"))
    }

    func testPrintOnlyMoveAndCopyKeepEditableAssetsAndRebaseAllIdentities() throws {
        let f = try fixture(); defer { try? fm.removeItem(at: f.root) }
        let before = try read(f.printing)
        let destination = f.root.appendingPathComponent("Sub/B.floecad")
        let moved = CADMachiningCompanion.directory(forCADURL: destination)
        try f.service.move("A.floecad", to: "Sub/B.floecad")
        XCTAssertFalse(fm.fileExists(atPath: f.sidecar.path))
        XCTAssertTrue(fm.fileExists(atPath: moved.appendingPathComponent("Printing/old.gcode").path))
        XCTAssertEqual(try read(moved.appendingPathComponent("Printing"))["projectID"] as? String, before["projectID"] as? String)
        try f.service.copy("Sub/B.floecad", to: "C.floecad")
        let copied = CADMachiningCompanion.directory(forCADURL: f.root.appendingPathComponent("C.floecad"))
        let folder = copied.appendingPathComponent("Printing")
        let after = try read(folder), id = try XCTUnwrap(after["projectID"] as? String)
        XCTAssertNotEqual(id, before["projectID"] as? String)
        XCTAssertEqual(after["revision"] as? Int, 0)
        XCTAssertEqual(after["processSettings"] as? [String: Int], ["sliceShells":3])
        for key in ["printerID","delivery","resultAsset","resultFingerprint","resultLayerCount"] { XCTAssertNil(after[key]) }
        let plates = try XCTUnwrap(after["plates"] as? [Row]), objects = try XCTUnwrap(after["objects"] as? [Row])
        let oldObjects = try XCTUnwrap(before["objects"] as? [Row])
        XCTAssertEqual(plates.compactMap { $0["name"] as? String }, ["Fit","Spare"])
        XCTAssertEqual(after["plateID"] as? String, plates.first?["id"] as? String)
        XCTAssertNotEqual(after["plateID"] as? String, before["plateID"] as? String)
        XCTAssertEqual(objects.count, 2)
        for (i, object) in objects.enumerated() {
            XCTAssertEqual(plates[i].count, 2)
            XCTAssertNotEqual(object["id"] as? String, oldObjects[i]["id"] as? String)
            XCTAssertEqual(object["plateID"] as? String, plates[i]["id"] as? String)
            XCTAssertEqual(object["meshAsset"] as? String, oldObjects[i]["meshAsset"] as? String)
        }
        let source = try XCTUnwrap(after["sourceSnapshot"] as? Row)
        XCTAssertEqual(source["sourceOwnerID"] as? String, id)
        XCTAssertEqual(source["sourceDocumentID"] as? String, "cad:" + id)
        XCTAssertEqual(source["sourceLocator"] as? String, "CAD/" + id)
        XCTAssertNil(source["workspaceID"])
        XCTAssertNotNil(objects.first?["cadPlacement"])
        let placement = try XCTUnwrap(source["initialPlacement"] as? Row)
        var expected = Set(objects.compactMap { $0["meshAsset"] as? String })
        expected.insert(try XCTUnwrap(source["geometryAsset"] as? String))
        expected.insert(try XCTUnwrap(placement["geometryAsset"] as? String))
        XCTAssertEqual(expected.count, 4)
        XCTAssertEqual(Set(try fm.contentsOfDirectory(atPath: folder.path)), expected.union(["print.json"]))
        for name in expected {
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(name)), try Data(contentsOf: moved.appendingPathComponent("Printing/" + name)))
        }
    }

    func testMixedCAMRecoveryCannotSmuggleOriginalPrintingOrItsResults() throws {
        let f = try fixture(); defer { try? fm.removeItem(at: f.root) }
        let draft: Row = ["id":UUID().uuidString, "source":["documentID":"cad:original"]]
        let data = try JSONSerialization.data(withJSONObject: draft)
        try data.write(to: f.sidecar.appendingPathComponent("draft.json"))
        try f.service.copy("A.floecad", to: "Mixed.floecad")
        let copied = CADMachiningCompanion.directory(forCADURL: f.root.appendingPathComponent("Mixed.floecad"))
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("recovery/original-job/draft.json")), data)
        XCTAssertFalse(fm.fileExists(atPath: copied.appendingPathComponent("recovery/original-job/Printing").path))
        XCTAssertTrue(fm.fileExists(atPath: copied.appendingPathComponent("Printing/print.json").path))
        XCTAssertFalse(fm.fileExists(atPath: copied.appendingPathComponent("Printing/old.gcode").path))
    }

    func testRefusesUntrustedMissingCorruptAndLinkedPrintFilesWithoutPartialPublication() throws {
        let f = try fixture(); defer { try? fm.removeItem(at: f.root) }
        let original = try read(f.printing)
        let external = f.root.appendingPathComponent("external")
        let name = try XCTUnwrap(original["meshAsset"] as? String)
        let asset = f.printing.appendingPathComponent(name)
        let bytes = try Data(contentsOf: asset)
        try bytes.write(to: external)
        let target = f.root.appendingPathComponent("Unsafe.floecad")
        func refuse() {
            XCTAssertThrowsError(try f.service.copy("A.floecad", to: "Unsafe.floecad"))
            XCTAssertFalse(fm.fileExists(atPath: target.path))
            XCTAssertFalse(fm.fileExists(atPath: CADMachiningCompanion.directory(forCADURL: target).path))
            XCTAssertTrue(fm.fileExists(atPath: f.cad.path))
            XCTAssertEqual(try Data(contentsOf: external), bytes)
        }
        var unsafe = original
        unsafe["meshAsset"] = "../../../external"
        try write(unsafe, in: f.printing)
        refuse()
        try write(original, in: f.printing)
        try fm.removeItem(at: asset)
        refuse()
        try Data(repeating: 0, count: bytes.count).write(to: asset)
        refuse()
        try fm.removeItem(at: asset)
        try fm.createSymbolicLink(at: asset, withDestinationURL: external)
        refuse()
        try fm.removeItem(at: asset)
        try fm.linkItem(at: external, to: asset)
        refuse()
    }

    func testOpeningBeforeFirstSaveFencesMoveCopyAndDeleteWithoutCreatingACompanion() throws {
        let f = try fixture(); defer { try? fm.removeItem(at: f.root) }
        try fm.removeItem(at: f.sidecar)
        let lease = try CADMachiningCompanion.storageLease(cadURL: f.cad, directory: f.sidecar)
        try withExtendedLifetime(lease) {
            XCTAssertThrowsError(try f.service.move("A.floecad", to: "B.floecad"))
            XCTAssertThrowsError(try f.service.copy("A.floecad", to: "C.floecad"))
            XCTAssertThrowsError(try f.service.delete("A.floecad", recursive: true))
        }
        XCTAssertTrue(fm.fileExists(atPath: f.cad.path))
        XCTAssertFalse(fm.fileExists(atPath: f.sidecar.path))
    }

    func testDeleteChecksWorkLeaseFrozenPathAndCompanionCASBeforeRemovingBoth() throws {
        let f = try fixture(); defer { try? fm.removeItem(at: f.root) }
        let selected = try f.service.deletionMetadata("A.floecad")
        var lease: AnyObject? = try CADMachiningCompanion.storageLease(cadURL: f.cad, directory: f.sidecar)
        try withExtendedLifetime(lease) {
            XCTAssertThrowsError(try f.service.delete("A.floecad", recursive: true, expectedMetadata: selected))
            XCTAssertThrowsError(try f.service.copy("A.floecad", to: "B.floecad"))
            XCTAssertThrowsError(try f.service.move("A.floecad", to: "C.floecad"))
        }
        lease = nil
        let blocked = CADMachiningCompanion.directory(forCADURL: try f.service.guardResolver.resolve("A.floecad"))
        let frozen = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: f.root), mutationGuard: {
            if $0.path == blocked.path { throw WorkspaceToolError.secretFile("Frozen") }
        })
        XCTAssertThrowsError(try frozen.delete("A.floecad", recursive: true, expectedMetadata: selected))
        XCTAssertThrowsError(try f.service.delete("A.floecad"))
        try Data("changed".utf8).write(to: f.printing.appendingPathComponent("old.gcode"))
        XCTAssertThrowsError(try f.service.delete("A.floecad", recursive: true, expectedMetadata: selected)) { error in
            guard case WorkspaceToolError.conflict = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertTrue(fm.fileExists(atPath: f.cad.path) && fm.fileExists(atPath: f.sidecar.path))
        let confirmed = try f.service.deletionMetadata("A.floecad")
        try f.service.delete("A.floecad", recursive: true, expectedMetadata: confirmed, expectedResolvedURL: f.cad.resolvingSymlinksInPath())
        XCTAssertFalse(fm.fileExists(atPath: f.cad.path) || fm.fileExists(atPath: f.sidecar.path))
    }
}
