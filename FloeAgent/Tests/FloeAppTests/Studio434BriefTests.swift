// SPDX-License-Identifier: MPL-2.0
// FloeAppTests — Build 434 work-assistant project review & issue localization.
//
// Target membership (Main integrates project.yml / Xcode project):
//     - path: Tests/FloeAppTests/Studio434BriefTests.swift
//
// Synthetic temporary fixtures only: no real accounts, no network, no shared
// library mutation and no editable editor/repository initialization.

#if canImport(UIKit)
import Foundation
import Testing
import FloeElectronicsCore
import FloeManufacturingCore
@testable import FloeApp

@MainActor @Suite("Studio 434 project brief review", .serialized)
struct Studio434BriefTests {
    private let marker = "untrusted-imported-content"
    private let hashA = String(repeating: "a", count: 64)
    private let hashB = String(repeating: "b", count: 64)

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Studio434Brief-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }

    private func record(_ kind: PersonalContentKind) -> PersonalContentRecord {
        .init(id: UUID(), kind: kind, title: marker, createdAt: Date(), modifiedAt: Date(),
              folders: [], relativePath: marker + ".floeproject")
    }

    private func write(_ bytes: Data, at path: String, in root: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }

    private func writeJSON<T: Encodable>(_ value: T, at path: String, in root: URL) throws {
        try write(JSONEncoder().encode(value), at: path, in: root)
    }

    private func writeCADManifest(in root: URL, revision: Int, digest: String, bodies: Int = 1) throws {
        let manifest: [String: Any] = [
            "schemaVersion": 1, "revision": revision, "name": marker,
            "contentSHA256": digest, "counts": ["bodies": bodies, "sketches": 1, "features": 1],
        ]
        try write(try JSONSerialization.data(withJSONObject: manifest), at: "Document.floecad/manifest.json", in: root)
    }

    private func snapshot(_ kind: PersonalContentKind, in root: URL) throws -> StudioAssistantProjectBrief {
        var reader = StudioBriefReader(record: record(kind), directory: root)
        return try reader.snapshot()
    }

    @Test func cadPackageChecksBlobReferencesAndRecoveryWithoutWeakeningSymlinkGuards() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = record(.cad3D)
        try writeCADManifest(in: root, revision: 3, digest: hashA)
        let document: [String: Any] = [
            "bodies": [["bodyID": UUID().uuidString, "name": marker, "meshBlob": "blobs/body.mesh"]],
            "images": [], "sketches": [],
        ]
        try write(try JSONSerialization.data(withJSONObject: document), at: "Document.floecad/document.json", in: root)

        var reader = StudioBriefReader(record: original, directory: root)
        let missing = try reader.snapshot()
        #expect(missing.counts[.bodies] == 1)
        #expect(missing.attention == [.cadStructureIssue])
        #expect(!missing.providerNote.contains(marker))
        #expect(!missing.providerNote.contains(root.path))

        try write(Data([1, 2, 3, 4]), at: "Document.floecad/blobs/body.mesh", in: root)
        reader = StudioBriefReader(record: original, directory: root)
        #expect(try reader.snapshot().attention.isEmpty)

        let outside = root.deletingLastPathComponent().appendingPathComponent("outside-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: outside) }
        try Data([9, 9, 9]).write(to: outside)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Document.floecad/blobs/body.mesh"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Document.floecad/blobs/body.mesh"),
                                                   withDestinationURL: outside)
        reader = StudioBriefReader(record: original, directory: root)
        #expect(try reader.snapshot().attention == [.cadStructureIssue])

        let manifestBytes = try Data(contentsOf: root.appendingPathComponent("Document.floecad/manifest.json"))
        try FileManager.default.removeItem(at: root.appendingPathComponent("Document.floecad/manifest.json"))
        try write(manifestBytes, at: "Document.floecad/previous/manifest.json", in: root)
        reader = StudioBriefReader(record: original, directory: root)
        #expect(try reader.snapshot().attention == [.cadRecoveryAvailable])

        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("Document.floecad/manifest.json"),
                                                   withDestinationURL: root.appendingPathComponent("Document.floecad/previous/manifest.json"))
        reader = StudioBriefReader(record: original, directory: root)
        #expect(throws: (any Error).self) { try reader.snapshot() }
    }

    @Test func printAndCAMDependenciesAreCheckedAgainstCurrentProjectOnly() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = record(.cad3D)
        try writeCADManifest(in: root, revision: 5, digest: hashA, bodies: 0)
        try write(try JSONSerialization.data(withJSONObject: ["bodies": [], "images": []]),
                  at: "Document.floecad/document.json", in: root)

        // A sibling project's files must never satisfy this project's references.
        let sibling = try temporary()
        defer { try? FileManager.default.removeItem(at: sibling) }
        try write(Data([1, 2, 3]), at: "Printing/meshA.mesh", in: sibling)

        let plateA = UUID(), plateB = UUID()
        let source = PrintSourceSnapshot(
            kind: .cad, sourceDocumentID: "cad:" + original.id.uuidString.lowercased(),
            sourceOwnerID: original.id.uuidString, sourceRevision: "cad:4:0:" + hashB,
            sourceLocator: "CAD/" + original.id.uuidString, sourceName: marker,
            workspaceID: nil, conversationID: nil, savedCADRevision: 4, cadChangeCount: 0,
            sourceContentSHA256: hashB, geometrySHA256: hashB, geometryAsset: "source.mesh")
        var print = PrintProjectDocument(projectID: original.id)
        print.plateID = plateA
        print.cadAttached = true
        print.plates = [.init(id: plateA, name: "A", resultAsset: "slice.gcode"),
                        .init(id: plateB, name: "B", resultAsset: nil)]
        print.objects = [.init(plateID: plateA, name: "A", meshAsset: "meshA.mesh"),
                         .init(plateID: plateB, name: "B", meshAsset: "meshB.mesh")]
        print.resultAsset = "slice.gcode"
        print.sourceSnapshot = source
        try writeJSON(print, at: "Printing/print.json", in: root)
        try write(Data([1, 2, 3]), at: "Printing/source.mesh", in: root)

        let mill = ManufacturingCAM.Tool(id: "mill-1", name: "End mill", kind: "flatEndMill",
                                         diameterMM: 4, cuttingLengthMM: 12)
        var study = ManufacturingStudy(name: marker, source: .init(
            documentID: "cad:" + original.id.uuidString.lowercased(), revision: 4, contentSHA256: hashB),
            profile: [.init(10, 0), .init(10, 20)])
        study.cam = ManufacturingCAM(tools: [mill], operations: [
            .init(id: "op-1", name: "Face", strategy: "face", toolID: "missing-tool"),
        ])
        try write(try study.encoded(), at: "Manufacturing/draft.json", in: root)

        var reader = StudioBriefReader(record: original, directory: root)
        let brief = try reader.snapshot()
        #expect(brief.counts[.plates] == 2 && brief.counts[.models] == 2 && brief.counts[.operations] == 1)
        #expect(brief.attention == [.missingPrintAsset, .unslicedPlates, .staleSlice, .invalidCAMStudy, .staleCAMStudy])
        #expect(!brief.providerNote.contains(marker))
        #expect(!brief.providerNote.contains(original.id.uuidString))

        // Repairing the saved dependencies clears the targeted flags.
        try write(Data([1, 2, 3]), at: "Printing/meshA.mesh", in: root)
        try write(Data([1, 2, 3]), at: "Printing/meshB.mesh", in: root)
        try write(Data([1, 2, 3]), at: "Printing/slice.gcode", in: root)
        try write(Data([1, 2, 3]), at: "Printing/slice2.gcode", in: root)
        print.plates?[1].resultAsset = "slice2.gcode"
        print.sourceSnapshot?.savedCADRevision = 5
        print.sourceSnapshot?.sourceContentSHA256 = hashA
        print.sourceSnapshot?.sourceRevision = "cad:5:0:" + hashA
        try writeJSON(print, at: "Printing/print.json", in: root)
        study.source.revision = 5
        study.source.contentSHA256 = hashA
        study.cam?.operations[0].toolID = mill.id
        try write(try study.encoded(), at: "Manufacturing/draft.json", in: root)
        reader = StudioBriefReader(record: original, directory: root)
        #expect(try reader.snapshot().attention.isEmpty)

        // All operations parked -> explicit no-active-operation review.
        study.turning.enabled = false
        study.milling.enabled = false
        study.cam?.operations[0].enabled = false
        try write(try study.encoded(), at: "Manufacturing/draft.json", in: root)
        reader = StudioBriefReader(record: original, directory: root)
        #expect(try reader.snapshot().attention == [.noActiveCAMOperation])

        // Explicit CAD-update marker takes precedence over duplicate stale-CAM nag.
        study.source.revision = 4
        try write(try study.encoded(), at: "Manufacturing/draft.json", in: root)
        try write(Data(original.id.uuidString.utf8), at: "Manufacturing/pending-cad-update", in: root)
        reader = StudioBriefReader(record: original, directory: root)
        #expect(try reader.snapshot().attention == [.confirmGeometry, .noActiveCAMOperation])
    }

    @Test func largeCAMDraftReadsOperationsWithoutMaterializingReferenceMesh() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = record(.manufacturing)
        let tool = ManufacturingCAM.Tool(id: "t1", name: "Mill", kind: "flatEndMill", diameterMM: 6, cuttingLengthMM: 20)
        var study = ManufacturingStudy.shaft(milled: true)
        study.id = original.id
        study.source = .init(documentID: "fixture:large", revision: 1, contentSHA256: hashA)
        study.cam = ManufacturingCAM(tools: [tool], operations: [
            .init(id: "op1", name: "Face", strategy: "face", toolID: tool.id),
            .init(id: "op2", name: "Contour", strategy: "contour", toolID: tool.id),
        ])
        var object = try #require(JSONSerialization.jsonObject(with: try study.encoded()) as? [String: Any])
        var cam = try #require(object["cam"] as? [String: Any])
        // Exceed the old 2 MiB preview cap within the real 120k-vertex / 180k-triangle budget.
        let vertices = (0..<100_000).map { [Double($0 % 1000) * 1.123456, Double($0 % 500) * 0.987654, 0.0] }
        let triangles = (0..<150_000).map { _ in [0, 1, 2] }
        cam["partMesh"] = ["vertices": vertices, "triangles": triangles]
        object["cam"] = cam
        let data = try JSONSerialization.data(withJSONObject: object)
        try #require(data.count > 2 << 20)
        try write(data, at: "Manufacturing/draft.json", in: root)

        var reader = StudioBriefReader(record: original, directory: root)
        let brief = try reader.snapshot()
        #expect(brief.counts[.operations] == 2)
        #expect(brief.attention.isEmpty)
    }

    @Test func electronicsChecksPlacementZonesPlatingAndLargeProjectLimit() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = record(.electronics)
        let symbol = EDASymbolDefinition(name: "R", referencePrefix: "R")
        let footprint = EDAFootprintDefinition(name: "R_0603", pads: [
            .init(number: "1", position: .init(0, 0), size: .init(1, 1), drill: 0.8, drillPlated: nil),
        ])
        let placed = EDAComponent(symbolID: symbol.id, footprintID: footprint.id, reference: "R1", value: "10k")
        let unplaced = EDAComponent(symbolID: symbol.id, footprintID: footprint.id, reference: "R2", value: "10k")
        var board = EDABoard()
        board.footprints = [.init(definitionID: footprint.id, componentID: placed.id, reference: "R1")]
        board.zones = [.init(netID: "GND", outline: [.init(0, 0), .init(10, 0), .init(10, 10)])]
        var project = EDAProject(id: original.id, title: marker)
        project.revision = 3
        project.symbols = [symbol]
        project.footprints = [footprint]
        project.components = [placed, unplaced]
        project.boards = [board]
        project.preservedSource = ["import/raw": String(repeating: "x", count: 2_200_000)]
        let bytes = try JSONEncoder().encode(project)
        try #require(bytes.count > 2 << 20)
        try write(bytes, at: "Electronics/project.json", in: root)

        var reader = StudioBriefReader(record: original, directory: root)
        let brief = try reader.snapshot()
        #expect(brief.counts[.components] == 2 && brief.counts[.boards] == 1)
        #expect(brief.attention == [.unplacedComponents, .staleCopperFill, .unspecifiedPadPlating, .reviewBoard])
        #expect(!brief.providerNote.contains(marker))
    }

    @Test func documentChecksEmptyEncodingAndLocalAssetContainment() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = record(.document)
        let path = "Original/Document.md"

        try write(Data(), at: path, in: root)
        #expect(try snapshot(.document, in: root).attention == [.emptyDocument])

        try write(Data([0xFF, 0xFE, 0x00, 0x41]), at: path, in: root)
        #expect(try snapshot(.document, in: root).attention == [.unreadableTextDocument])

        try write(Data("# Note\n![ok](../Assets/ok.png)\n![missing](../Assets/missing.png)\n[web](https://example.com/a.png)\n".utf8),
                  at: path, in: root)
        try write(Data([1, 2, 3]), at: "Assets/ok.png", in: root)
        #expect(try snapshot(.document, in: root).attention == [.missingDocumentAsset])

        try write(Data("# Note\n![ok](../Assets/ok.png \"caption\")\n[web](https://example.com/a.png)\n".utf8), at: path, in: root)
        #expect(try snapshot(.document, in: root).attention.isEmpty)

        // Out-of-project relative links are flagged without reading outside root.
        try write(Data("# Note\n![escape](../../outside.png)\n".utf8), at: path, in: root)
        #expect(try snapshot(.document, in: root).attention == [.missingDocumentAsset])

        // `\![d](...)` escapes only the bang (still a link); `\[d](...)` escapes the link itself.
        #expect(StudioBriefReader.markdownLocalTargets(in: "[a](#top) ![b](<img a.png>) ![c](http://x/y.png) \\![d](kept.png) \\[e](dropped.png) ![f](pic%202.png \"t\") [g](foo(1).png)")
                == ["img a.png", "kept.png", "pic 2.png", "foo(1).png"])
    }

    @Test func reviewRequestsArePrivateLocalizedAndPreserveExistingDraft() throws {
        let attention = StudioAssistantProjectBrief.Attention.allCases
        #expect(attention.count == 23)
        for item in attention {
            #expect(!item.title.isEmpty)
            #expect(!item.reviewRequest.isEmpty)
            #expect(!item.reviewRequest.contains(marker))
            #expect(item.reviewRequest.contains("不要修改、覆盖、导出或发送") || item.reviewRequest.contains("do not modify, overwrite, export or send"))
            let input = ThreadComposerInput(text: item.reviewRequest, attachments: [], sendImmediately: false)
            #expect(!input.sendImmediately)
            #expect(input.attachments.isEmpty)
        }

        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = ComposerDraftStore(fileURL: root.appendingPathComponent("drafts.json"))
        let conversationID = UUID()
        let existing = "用户尚未发送的草稿"
        let firstRevision = try #require(store.save(text: existing, conversationID: conversationID))
        let input = ThreadComposerInput(text: StudioAssistantProjectBrief.Attention.unsliced.reviewRequest,
                                        attachments: [], sendImmediately: false)
        // Same non-destructive append used by ThreadDetailView for sendImmediately == false.
        let merged = existing + (existing.isEmpty ? "" : "\n\n") + input.text
        let nextRevision = try #require(store.save(text: merged, conversationID: conversationID, expectedRevision: firstRevision))
        #expect(nextRevision > firstRevision)
        #expect(store.flushAndWait())
        let reloaded = ComposerDraftStore(fileURL: root.appendingPathComponent("drafts.json"))
        #expect(reloaded.text(for: conversationID) == existing + "\n\n" + input.text)
    }

    @Test func legacyCADPrintFixtureKeepsExistingSummaryContract() throws {
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let original = record(.cad3D)
        let header: [String: Any] = ["name": marker, "revision": 8, "counts": ["sketches": 3, "bodies": 2, "features": 4]]
        let manifest = try JSONSerialization.data(withJSONObject: header)
        try write(manifest, at: "Document.floecad/manifest.json", in: root)
        try write(Data(original.id.uuidString.utf8), at: "Manufacturing/pending-cad-update", in: root)
        var print = PrintProjectDocument(projectID: original.id)
        print.meshAsset = marker + ".stl"
        print.meshName = marker
        try writeJSON(print, at: "Printing/print.json", in: root)

        var reader = StudioBriefReader(record: original, directory: root)
        let summary = try reader.snapshot()
        #expect(summary.counts == [.sketches: 3, .bodies: 2, .features: 4, .plates: 1, .models: 1])
        #expect(summary.attention == [.unsliced, .confirmGeometry])
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Printing").path) == ["print.json"])
    }
}
#endif
