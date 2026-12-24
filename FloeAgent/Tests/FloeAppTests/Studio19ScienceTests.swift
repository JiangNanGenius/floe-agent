// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeGISKit
import FloeHeavyEditorSupport
import FloeCAD
import FloeBuildingEditor
import FloeBuildingRecords
import FloeChemistryCore
import FloeChemistryEngine
import FloeBiologyCore
import FloeBiologyEngine
@testable import FloeApp

/// Behavioral coverage for Studio 19 GIS batch/thematic output, Building floor
/// & component changes + quantity takeoff, Chemistry archival comparison, and
/// Biology file organization/annotations/historical provenance (no lab workflows).
@MainActor @Suite("Studio 19 science & building archive management", .serialized)
struct Studio19ScienceTests {
    private func tempRoot(_ name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Studio19Science-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // MARK: - 1. GIS batch attributes, spatial filter & thematic output (edited + cold reopened)

    @Test func gisBatchSpatialFilterAndThematicSurviveColdReopen() async throws {
        let root = try tempRoot("GIS"), id = UUID()
        defer { try? FileManager.default.removeItem(at: root) }
        try await GISProjectOriginal.create(id: id, title: "城区专题", directory: root)
        let gisRoot = GISProjectOriginal.root(in: root)
        let store = try HeavyEditorProjectStore(directory: gisRoot, documentID: id, kind: .gis)
        let hooks = HeavyEditorHostHooks(authorize: { request in
            guard request.documentID == id, request.owner == .space(id) else { throw HeavyEditorError.wrongDocument }
        }, didSave: { _ in }, export: { _, artifact in
            let url = gisRoot.appendingPathComponent("Exports/\(artifact.name)")
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try artifact.data.write(to: url, options: .withoutOverwriting)
            return try HeavyEditorExportReceipt(fileID: "test:\(artifact.name)", artifact: artifact)
        })
        let controller = try await GISWorkbench.open(directory: gisRoot, documentID: id, owner: .space(id), hooks: hooks)
        try await controller.waitUntilReady()

        func run(_ name: String, _ args: [String: Any]) async throws -> EditorJSON {
            let data = try JSONSerialization.data(withJSONObject: args)
            return try await controller.execute(name, arguments: try EditorJSON.decode(data), expectedRevision: controller.document.revision)
        }
        let zones = try #require(try await run("layer.create", ["name": "分区", "crs": "EPSG:4326"])["result"]["layerID"].string)
        let sites = try #require(try await run("layer.create", ["name": "站点", "crs": "EPSG:4326"])["result"]["layerID"].string)
        for (name, lon, lat, pop) in [("东", 151.21, -33.87, 1800.0), ("西", 151.15, -33.89, 1200.0)] {
            let ring: [Any] = [[lon - 0.01, lat - 0.01], [lon + 0.01, lat - 0.01], [lon + 0.01, lat + 0.01], [lon - 0.01, lat + 0.01], [lon - 0.01, lat - 0.01]]
            _ = try await run("feature.add", ["layer": zones, "geometry": "Polygon", "coordinates": [ring], "properties": ["name": name, "population": pop]])
        }
        var siteIDs: [String] = []
        // Strict "within" excludes the boundary. Use the polygon's own
        // arithmetic for the corner, rather than a rounded decimal literal.
        let stations = [
            ("甲", 151.21, -33.87, 12.0), ("乙", 151.15, -33.89, 31.0),
            ("边界", 151.15 + 0.01, -33.89 + 0.01, 31.0), ("区外", 151.18, -33.88, 43.0)
        ]
        for (name, lon, lat, value) in stations {
            let added = try await run("feature.add", ["layer": sites, "geometry": "Point", "coordinates": [lon, lat], "properties": ["name": name, "value": value]])
            siteIDs.append(try #require(added["result"]["featureID"].string))
        }
        _ = try await run("layer.batchUpdate", ["layers": [zones, sites], "setGroup": true, "group": "专题组", "opacity": 0.8])
        _ = try await run("attribute.batchSet", ["layer": sites, "features": siteIDs, "field": "status", "type": "string", "value": "已核验"])
        _ = try await run("thematic.apply", ["layer": zones, "field": "population", "mode": "graduated", "method": "quantile", "classes": 2, "label": "name"])
        let inside = try await run("query.spatialFilter", ["layer": sites, "target": zones, "predicate": "within"])
        #expect(inside["result"]["featureIDs"].array.compactMap(\.string) == [siteIDs[0], siteIDs[1]])
        let touching = try await run("query.spatialFilter", ["layer": sites, "target": zones, "predicate": "intersects", "field": "value", "operator": "greater", "value": 20])
        #expect(touching["result"]["featureIDs"].array.compactMap(\.string) == [siteIDs[1], siteIDs[2]])
        let filtered = try await run("vector.spatialFilter", ["layer": sites, "target": zones, "predicate": "within", "field": "value", "operator": "greater", "value": 20, "name": "高值站点"])
        let filteredID = try #require(filtered["result"]["layerID"].string)
        let preview = try await run("thematic.preview", ["layer": zones, "field": "population", "mode": "graduated", "method": "equal", "classes": 2])
        #expect(preview["result"]["classified"].number == 2)
        let exported = try await run("thematic.export", ["layer": zones, "field": "population", "mode": "graduated", "method": "quantile", "classes": 2, "format": "both", "extentMode": "layer", "label": "name"])
        #expect(exported["exports"].array.count == 3)
        let revision = controller.document.revision
        #expect(revision >= 8)
        await controller.endPresentation(); controller.cancel()

        // Cold reopen from the immutable on-disk original.
        let saved = try GISProjectOriginal.read(id: id, directory: root)
        #expect(saved.document.revision == revision)
        let reopened = try await GISWorkbench.open(directory: gisRoot, documentID: id, owner: .space(id), hooks: hooks)
        try await reopened.waitUntilReady()
        let layers = reopened.document.content["data"]["layers"].array
        let reopenedZones = try #require(layers.first { $0["id"].string == zones })
        let reopenedSites = try #require(layers.first { $0["id"].string == sites })
        let reopenedFiltered = try #require(layers.first { $0["id"].string == filteredID })
        #expect(reopenedZones["group"].string == "专题组")
        #expect(reopenedZones["style"]["method"].string == "quantile")
        #expect(reopenedZones["style"]["label"].string == "name")
        #expect(reopenedSites["data"]["features"].array.allSatisfy { $0["properties"]["status"].string == "已核验" })
        #expect(reopenedFiltered["data"]["features"].array.count == 1)
        #expect(reopenedFiltered["data"]["features"].array.first?["properties"]["name"].string == "乙")
        await reopened.endPresentation(); reopened.cancel()
    }

    @Test func gisScienceRequestValidationRejectsInvalidInput() throws {
        #expect(throws: GISScienceInputError.self) { try GISLayerBatchEdit(layerIDs: []).arguments() }
        var badOpacity = GISLayerBatchEdit(layerIDs: ["a"]); badOpacity.opacity = 1.4
        #expect(throws: GISScienceInputError.self) { try badOpacity.arguments() }
        #expect(throws: GISScienceInputError.self) { try GISFeatureBatchEdit(layerID: "a", field: "n", type: "number", value: "abc").arguments() }
        #expect(throws: GISScienceInputError.self) { try GISSpatialFilterRequest(sourceLayerID: "a", referenceLayerID: "a").arguments() }
    }

    // MARK: - 2. Building floor/component change + quantity overview (CAS + cold reopened)

    @Test func quantityExportPreservesQuotedFloorNamesAndCancellation() async throws {
        let floor = BuildingFloorSpec(name: "二层,\"北\"\r走廊", elevationMM: -125.5)
        let model = BuildingModelSnapshot(name: "档案馆", storeys: [floor], elements: [])
        let overview = BuildingQuantityEngine.overview(model: model, bom: .empty)
        #expect(overview.csv().contains("\"二层,\"\"北\"\"\r走廊\",-125.5,3000,"))
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try BuildingFloorComponentService.writeQuantityCSV(overview, projectID: UUID())
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func quantityTotalsIncludeOpeningsAndSpacesAcrossStoreys() throws {
        let ground = BuildingFloorSpec(name: "一层, \"南\"", elevationMM: -120)
        let upper = BuildingFloorSpec(name: "二层", elevationMM: 3000)
        let south = BuildingComponentSpec(storeyID: ground.id, kind: "wall", name: "南墙", a: [0, 0], b: [6000, 0])
        let north = BuildingComponentSpec(storeyID: upper.id, kind: "wall", name: "北墙", a: [0, 0], b: [4000, 0])
        let door = BuildingComponentSpec(storeyID: ground.id, kind: "door", name: "门", a: [200, 0], b: [1200, 0],
                                         heightMM: 2100, hostID: south.id, offsetMM: 200, widthMM: 1000)
        let window = BuildingComponentSpec(storeyID: upper.id, kind: "window", name: "窗", a: [500, 0], b: [2000, 0],
                                           heightMM: 1200, baseOffsetMM: 900, hostID: north.id, offsetMM: 500, widthMM: 1500)
        let hall = BuildingComponentSpec(storeyID: ground.id, kind: "space", name: "大厅", a: [0, 0], b: [6000, 4000])
        let study = BuildingComponentSpec(storeyID: upper.id, kind: "space", name: "书房", a: [4000, 3500], b: [0, 0])
        let model = try BuildingModelSnapshot(name: "双层档案馆", storeys: [ground, upper],
                                              elements: [south, door, hall, north, window, study]).validated()
        let overview = BuildingQuantityEngine.overview(model: model, bom: .empty)

        #expect(abs(overview.totalOpeningAreaM2 - 3.9) < 0.000_001)
        #expect(overview.totalSpaceAreaM2 == 38)
        let saved = try JSONEncoder().encode(overview)
        let reopened = try JSONDecoder().decode(BuildingQuantityOverview.self, from: saved)
        #expect(reopened.csv() == overview.csv())
        let response = try StudioToolOutput.data(BuildingQuantityToolReport(overview: reopened))
        let fields = try #require(JSONSerialization.jsonObject(with: response) as? [String: Any])
        let openings = try #require(fields["totalOpeningAreaM2"] as? Double)
        #expect(abs(openings - 3.9) < 0.000_001)
        #expect(fields["totalSpaceAreaM2"] as? Double == 38)
        let legacy = try JSONDecoder().decode(BuildingQuantityOverview.self, from: response)
        #expect(legacy == overview)
        #expect(reopened.csv().contains(",,,10,26.1,3.9,0,38,0,"))
        let noRooms = BuildingModelSnapshot(name: "单墙", storeys: [ground], elements: [south])
        #expect(BuildingQuantityEngine.overview(model: noRooms, bom: .empty).csv().contains(",,,6,18,0,0,0,0,"))
    }

    @Test func buildingFloorComponentChangesAndQuantitiesSurviveColdReopen() async throws {
        let root = try tempRoot("Building"), library = root.appendingPathComponent("Assets", isDirectory: true)
        let package = root.appendingPathComponent("Project.floebuilding", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await BuildingEditorProjectSession.create(at: package, name: "双层档案馆", assetLibraryDirectory: library)
        let context = session.assistantContext()
        let before = try context.wallSnapshot()
        let groundID = before.storeys[0].id
        let l2 = try #require(try await BuildingFloorComponentService.apply(context: context,
            edit: .addFloor(name: "二层", elevationMM: 3000, heightMM: 3200),
            expectedChangeCount: before.changeCount, expectedWallRevision: before.wallRevision))

        // Stale CAS fence must reject a second writer at the old generation.
        await #expect(throws: BuildingFloorQuantityError.self) {
            _ = try await BuildingFloorComponentService.apply(context: context,
                edit: .addFloor(name: "冲突层", elevationMM: nil, heightMM: 3000),
                expectedChangeCount: before.changeCount, expectedWallRevision: before.wallRevision)
        }

        let current = try context.wallSnapshot()
        let wallResult = try await context.applyWallCommand(.addWall(storeyID: groundID, a: [0, 0], b: [6000, 0], thicknessMM: 200, heightMM: 3000, name: "北墙"),
            expectedChangeCount: current.changeCount, expectedWallRevision: current.wallRevision)
        _ = try await BuildingFloorComponentService.apply(context: context,
            edit: .addComponent(BuildingComponentSpec(storeyID: groundID, kind: "slab", name: "一层楼板", a: [0, 0], b: [6000, 4000], thicknessMM: 200, heightMM: 200)),
            expectedChangeCount: wallResult.changeCount, expectedWallRevision: wallResult.wallRevision)
        let withSlab = try context.wallSnapshot()
        let initialOverview = try await BuildingFloorComponentService.quantities(context: context)
        let column = BuildingComponentSpec(storeyID: l2, kind: "column", name: "二层柱", a: [1000, 1000], b: [1, 0], thicknessMM: 300, heightMM: 3200)
        _ = try await BuildingFloorComponentService.apply(context: context, edit: .addComponent(column),
            expectedChangeCount: withSlab.changeCount, expectedWallRevision: withSlab.wallRevision)

        try await session.checkpoint()
        let liveQuantities = try await BuildingFloorComponentService.quantities(context: context)
        #expect(liveQuantities.floors.count == 2)
        #expect(liveQuantities.totalWallLengthM == 6)
        #expect(liveQuantities.totalSlabAreaM2 == 24)
        #expect(liveQuantities.csv().contains("二层"))
        let project = context.projectID.rawValue
        let first = try BuildingFloorComponentService.writeQuantityCSV(initialOverview, projectID: project)
        defer { try? FileManager.default.removeItem(at: first) }
        let second = try BuildingFloorComponentService.writeQuantityCSV(liveQuantities, projectID: project)
        defer { try? FileManager.default.removeItem(at: second) }
        #expect(first != second && initialOverview.csv() != liveQuantities.csv())
        #expect(second.deletingLastPathComponent().lastPathComponent == project.uuidString.lowercased())
        #expect(try Data(contentsOf: first) == Data(initialOverview.csv().utf8))
        #expect(try Data(contentsOf: second) == Data(liveQuantities.csv().utf8))
        #expect(liveQuantities.csv().contains("column:1"))
        try await session.close(discardWorkingCopy: true)

        let reopened = try await BuildingEditorProjectSession.open(at: package, assetLibraryDirectory: library)
        let reopenedContext = reopened.assistantContext()
        let model = try BuildingFloorComponentService.initialSnapshot(context: reopenedContext)
        #expect(model.storeys.count == 2)
        #expect(model.elements.contains { $0.id == column.id && $0.kind == "column" })
        #expect(model.elements.contains { $0.name == "北墙" })
        let after = try await BuildingFloorComponentService.quantities(context: reopenedContext)
        #expect(after == liveQuantities)
        try await reopened.close(discardWorkingCopy: true)

        // Assistant wire decoding for the new floor/component actions.
        let decoded = try JSONDecoder().decode(BuildingStudioEdit.self, from: Data(#"{"action":"deleteFloor","floorID":"\#(l2.uuidString)","moveElementsTo":"\#(groundID.uuidString)","expectedChangeCount":4,"expectedWallRevision":2}"#.utf8))
        #expect(decoded.expectedChangeCount == 4)
        #expect(decoded.expectedWallRevision == 2)
        guard case .deleteFloor(let id, let destination)? = decoded.floorModelEdit else { Issue.record("Expected deleteFloor"); return }
        #expect(id == l2 && destination == groundID)
    }

    // MARK: - 3. Chemistry structure/document/result archival comparison (edited + cold reopened)

    @Test func chemistryArchiveComparisonReadsVerifiedRevisionsAndReopens() async throws {
        let root = try tempRoot("Chemistry"), id = UUID()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try ChemistryProjectStore(root: ChemistryHostFactory.storeDirectory(in: root))
        _ = try await store.save(ChemistryProject(id: id, title: "溶剂对比"), expectedRevision: 0)
        let service = try ChemistryService(store: store, backends: [NativeChemistryBackend()]) { _ in }
        let water = try await service.importObject(id, title: "水", kind: .molecule, format: "smi", source: "O")
        _ = try await service.addText(id, text: "初始记录")
        let v1 = try await store.load(id)
        guard let r1 = try await store.history(id).first else { Issue.record("Missing r1"); return }

        _ = try await service.importObject(id, title: "乙醇", kind: .molecule, format: "smi", source: "CCO")
        _ = try await service.addText(id, text: "归档补充")
        let runA = ChemistryRun(input: water, inputDigest: "a", method: "formula", options: .object([:]), environmentID: "native.local", engineVersion: "1")
        var completedA = runA; completedA.status = .succeeded; completedA.result = .object(["energy": .number(-10.0), "dipole": .number(1.8)])
        var completedB = runA; completedB.id = UUID(); completedB.status = .succeeded; completedB.result = .object(["energy": .number(-12.5), "dipole": .number(1.9), "note": .string("ok")])
        let current = try await store.load(id)
        var withRuns = current; withRuns.runs = [completedA, completedB]
        let v2 = try await store.save(withRuns, expectedRevision: current.revision)

        let archived = try await ChemistryArchiveReader.load(store: store, id: id, revision: r1)
        #expect(archived.project.objects.count == 1)
        let comparison = try ChemistryArchiveComparison.compare(base: archived.project, target: v2)
        #expect(comparison.structureChanges.count == 1)
        #expect(comparison.structureChanges.first?.title == "乙醇")
        #expect(comparison.documentChanges.count == 1)
        #expect(comparison.documentChanges.first?.addedLines == 1)

        let delta = try ChemistryArchiveComparison.compareRuns(completedA, completedB)
        #expect(delta.numericDeltas.count == 2)
        #expect(delta.numericDeltas.first { $0.key == "energy" }?.delta == -2.5)
        #expect(delta.addedFields == ["note"])

        // Tampered revision bytes are rejected rather than compared.
        let file = ChemistryHostFactory.storeDirectory(in: root).appendingPathComponent("\(id.uuidString)/revisions/\(r1.filename)")
        let originalBytes = try Data(contentsOf: file)
        try Data("corrupt".utf8).write(to: file)
        await #expect(throws: (any Error).self) { _ = try await ChemistryArchiveReader.load(store: store, id: id, revision: r1) }
        try originalBytes.write(to: file)

        let cold = try ChemistryProjectStore(root: ChemistryHostFactory.storeDirectory(in: root))
        let reopened = try await cold.load(id)
        #expect(reopened.revision == v2.revision)
        #expect(reopened.objects.count == 2)
        #expect(reopened.blocks.count == 4)
        #expect(reopened.blocks.filter { $0.objectID == nil }.count == 2)
    }

    // MARK: - 4. Biology file organization, descriptive annotations & provenance (no lab workflows)

    @Test func biologyOrganizationAnnotationsAndProvenanceSurviveColdReopen() async throws {
        let root = try tempRoot("Biology")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try BiologyProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let service = try BiologyService(store: store, backends: [NativeBiologyBackend()]) { _ in }
        let created = try await service.create(title: "样本资料库")
        let asset = try await service.importAsset(created.id, title: "参考序列", format: "fasta",
            data: Data(">ref\nACGTACGTACGT\n".utf8), provenance: ["origin": "user-import"])
        let imported = try await store.load(created.id)
        _ = try await service.update(created.id, operation: "annotation.upsert", assetID: asset.id, expectedRevision: asset.revision,
            parameters: .object(["record": .number(0), "annotation": .object([
                "name": .string("标记区段"), "start": .number(0), "end": .number(4), "strand": .number(1),
                "qualifiers": .object(["note": .array([.string("描述性注释")])])])]))
        let annotated = try await store.load(created.id)
        let plan = try BiologyOrganizationEngine.renamePlan(entries: BiologyOrganizationEngine.fileEntries(in: annotated),
            selected: [asset.id], prefix: "批次A-", suffix: "", find: "", replace: "")
        #expect(plan.count == 1)
        _ = try await service.update(created.id, operation: "asset.rename", assetID: asset.id, expectedRevision: annotated.assets[0].revision,
            parameters: .object(["title": .string(plan[0].title)]))

        let current = try await store.load(created.id)
        let entries = BiologyOrganizationEngine.fileEntries(in: current)
        #expect(entries.first?.title == "批次A-参考序列")
        #expect(entries.first?.origin == "user-import")
        let annotations = BiologyOrganizationEngine.annotationEntries(in: current)
        #expect(annotations.count == 1)
        #expect(annotations.first?.annotation.qualifiers["note"] == ["描述性注释"])
        let manifest = try BiologyOrganizationEngine.manifestData(project: current)
        #expect(String(decoding: manifest, as: UTF8.self).contains("org.floe.biology.file-organization"))
        // The creation revision predates the file. Verify additions separately
        // from edits to an existing file, using the actual stored revisions.
        let empty = try await BiologyOrganizationEngine.loadRevision(store: store, id: created.id, revision: created.revision)
        let addition = BiologyOrganizationEngine.summarize(current: imported, revision: created.revision, snapshot: empty.project, digest: empty.digest)
        #expect(addition.addedAssets == [asset.title])
        #expect(addition.modifiedAssets.isEmpty)
        let baseline = try await BiologyOrganizationEngine.loadRevision(store: store, id: created.id, revision: imported.revision)
        let annotationChange = BiologyOrganizationEngine.summarize(current: annotated, revision: imported.revision, snapshot: baseline.project, digest: baseline.digest)
        #expect(annotationChange.modifiedAssets.count == 1)
        #expect(BiologyOrganizationEngine.annotationEntries(in: baseline.project).isEmpty)
        let summary = BiologyOrganizationEngine.summarize(current: current, revision: imported.revision, snapshot: baseline.project, digest: baseline.digest)
        #expect(summary.addedAssets.isEmpty)
        #expect(summary.removedAssets.isEmpty)
        #expect(summary.modifiedAssets.count == 1)
        #expect(summary.modifiedAssets.first?.contains("批次A-参考序列") == true)
        #expect(summary.digest.count == 64)

        let cold = try BiologyProjectStore(root: root.appendingPathComponent("Projects", isDirectory: true))
        let reopened = try await cold.load(created.id)
        #expect(reopened.assets.first?.title == "批次A-参考序列")
        #expect(BiologyOrganizationEngine.annotationEntries(in: reopened).count == 1)
        #expect(BiologyOrganizationEngine.provenanceGraph(in: reopened).first?.assetID == asset.id)
    }
}
#endif
