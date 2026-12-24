// SPDX-License-Identifier: MPL-2.0
//
// Target membership: add `Tests/FloeAppTests/StudioDeliveryVersionTests.swift`
// to the explicit FloeAppTests source list in `FloeAgent/project.yml`
// (Main-owned), alongside `FloeApp/Space/StudioDeliveryCenter.swift`.
#if canImport(UIKit)
import Foundation
import CryptoKit
import Testing
import FloeCore
import FloeTools
import FloeCAD
import FloeElectronicsCore
import ZIPFoundation
@testable import FloeApp

@MainActor @Suite("Studio 436 delivery versions, snapshots and comparison", .serialized)
struct StudioDeliveryVersionTests {
    private func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeCADWork(title: String, distance: Double = 8) async throws -> (PersonalContentRecord, URL) {
        let record = try await PersonalContentService.shared.create(kind: .cad3D, title: title)
        let directory = try await PersonalContentService.shared.library().resolve(record.id).url
        try await editCAD(record, directory: directory, distance: distance, wall: nil)
        return (record, directory)
    }

    private func withCADWork(title: String, distance: Double = 8,
                             _ body: (PersonalContentRecord, URL) async throws -> Void) async throws {
        let (record, directory) = try await makeCADWork(title: title, distance: distance)
        do {
            try await body(record, directory)
            await cleanup(record)
        } catch {
            await cleanup(record)
            throw error
        }
    }

    private func withPCBWork(_ body: (PersonalContentRecord, URL) async throws -> Void) async throws {
        let record = try await PersonalContentService.shared.create(kind: .electronics, title: "电源板 " + UUID().uuidString.prefix(6))
        do {
            let directory = try await PersonalContentService.shared.library().resolve(record.id).url
            try await body(record, directory)
            await cleanup(record)
        } catch {
            await cleanup(record)
            throw error
        }
    }

    private func editCAD(_ record: PersonalContentRecord, directory: URL, distance: Double, wall: Double?) async throws {
        let document = try await PersonalCADSessions.open(id: record.id, directory: directory)
        if wall == nil {
            let sketch = document.execute(["op": "sketch.create", "args": ["name": "Base"]])
            try #require(sketch.isOK)
            let sketchID = try #require((try JSONSerialization.jsonObject(with: sketch.payload) as? [String: Any])?["sketchID"] as? String)
            for command: [String: Any] in [
                ["op": "sketch.addEntities", "args": ["sketchID": sketchID, "entities": [["kind": "rect", "min": [0, 0], "max": [20, 10]]]]],
                ["op": "feature.extrude", "args": ["sketchID": sketchID, "seedPoint": [5, 5], "distance": distance]],
            ] {
                try #require(document.execute(command).isOK)
            }
        } else if let wall {
            let service = CADParameterService(document: document)
            let featuresReply = document.nativeQueryJSON(["scope": "features"])
            let rows = try #require((try JSONSerialization.jsonObject(with: featuresReply.payload) as? [String: Any])?["rows"] as? [[String: Any]])
            let featureID = try #require(rows.first?["id"] as? String)
            let created = service.handle(action: "variable.create", args: ["name": "wall", "expression": "\(wall)"])
            try #require(created["ok"] as? Bool == true, "\(created)")
            let updated = service.handle(action: "update", args: ["feature_id": featureID, "changes": ["distance": distance]])
            try #require(updated["ok"] as? Bool == true, "\(updated)")
        }
        try #require(await document.save().succeeded)
        document.close()
    }

    private func cleanup(_ record: PersonalContentRecord) async {
        if let directory = try? await PersonalContentService.shared.library().resolve(record.id).url {
            if let document = try? await PersonalCADSessions.open(id: record.id, directory: directory) {
                document.close()
            }
            try? PersonalCADSessions.prepareForLibraryMove(id: record.id, directory: directory)
        }
        try? StudioDeliveryBatch.purge(record.id)
        StudioProjectHistory.purge(record.id)
        if let current = try? await PersonalContentService.shared.library().resolve(record.id).record {
            _ = try? await PersonalContentService.shared.library().softDelete(current)
        }
    }

    private func deliver(_ record: PersonalContentRecord, directory: URL,
                         area: StudioDeliveryArea = .cad, draft: Bool = false) async throws -> StudioDeliveryBatch {
        let request = StudioDeliveryRequest(projectID: record.id, area: area)
        let center = StudioDeliveryCenter.shared
        let reviewed = try await center.perform(.review, request: request, expected: nil, record: record, directory: directory) {}
        let result = try await center.perform(.deliver(draft: draft), request: request, expected: reviewed.review.revision,
                                              record: record, directory: directory) {}
        return try #require(result.batch)
    }

    private func makeArchive(entries: [String: Data], kind: PersonalContentKind = .cad3D, in folder: URL) throws -> URL {
        let root = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Content"), withIntermediateDirectories: true)
        for (path, data) in entries {
            let url = root.appendingPathComponent("Content/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .withoutOverwriting)
        }
        let header = PortableWorkArchive.Header(schema: 1, kind: kind, sourceID: UUID(), contentID: UUID(), title: "Fixture")
        let target = folder.appendingPathComponent(UUID().uuidString + ".floework")
        try PortableWorkArchive.pack(header, folder: root, target: target)
        return target
    }

    @Test func deliveryHistoryCombinesKindAndTextWithoutChangingOrderOrScope() {
        let project = UUID(), board = UUID(), other = UUID()
        func row(_ draft: Bool, _ kept: Bool, _ name: String, _ note: String?, _ id: UUID?) -> StudioDeliveryBatch {
            let request = StudioDeliveryRequest(projectID: project, area: .pcb, boardID: id, variant: "V2")
            let review = StudioDeliveryReview(request: request, revision: "prior", findings: [])
            return StudioDeliveryBatch(id: UUID(), date: Date(), review: review, draft: draft,
                members: [.init(kind: .file, name: name, bytes: 1, sha256: String(repeating: "a", count: 64))],
                operationKey: nil, inputRevision: nil, pinned: kept, note: note)
        }
        let target = row(true, true, "验证.dxf", "中文校样", board)
        let formal = row(false, true, "Board.DXF", nil, other)
        let unknown = row(true, false, "Draft-Layout.csv", nil, nil)
        let source = [target, formal, unknown]
        var filter = StudioDeliveryHistoryFilter()
        #expect(filter.matching(source) == source)
        filter.kind = .kept
        #expect(filter.matching(source) == [target, formal])
        filter.query = "  中文 "
        #expect(filter.matching(source) == [target])
        filter.kind = .formal
        #expect(filter.matching(source).isEmpty)
        filter.query = ".dxf"
        #expect(filter.matching(source) == [formal])
        filter.kind = .drafts
        #expect(filter.matching(source) == [target])
        filter.query = "  "
        #expect(filter.matching(source) == [target, unknown])
        let available = [board: "主板", other: "副板"]
        #expect(StudioHistoryBoard.resolve(target, available: available) == StudioHistoryBoard(id: board, name: "主板", variant: "V2"))
        #expect(StudioHistoryBoard.resolve(formal, available: available)?.name == "副板")
        #expect(StudioHistoryBoard.resolve(target, available: [other: "副板"])?.name == nil)
        #expect(StudioHistoryBoard.resolve(unknown, available: [board: "主板"])?.name == nil)
        #expect(source.first?.draft == true && source.first?.review.revision == "prior")
    }

    @Test func pcbHistoryFiltersUseBoardIdentityAcrossNamesAndVariants() throws {
        let project = UUID(), first = UUID(), second = UUID(), retired = UUID()
        func row(_ board: UUID?, _ variant: String, _ owner: UUID? = nil) -> StudioDeliveryBatch {
            let request = StudioDeliveryRequest(projectID: owner ?? project, area: .pcb, boardID: board, variant: variant)
            return StudioDeliveryBatch(id: UUID(), date: Date(), review: .init(request: request, revision: "r1", findings: []),
                draft: true, members: [.init(kind: .file, name: "board.svg", bytes: 8, sha256: String(repeating: "a", count: 64))],
                operationKey: nil, inputRevision: nil)
        }
        let a = row(first, "V1"), b = row(second, "V1"), c = row(first, "V2")
        let removed = row(retired, "V2"), unknown = row(nil, "V2"), foreign = row(first, "V1", UUID())
        let rows = [c, b, removed, a, unknown]
        let history = try StudioPCBHistory(.init(projectID: project, batches: rows + [foreign],
                                                available: [first: "驱动板", second: "驱动板"], generation: UUID()))
        #expect(history.boards.count == 3)
        #expect(Set(history.boards.compactMap(\.ordinal)) == [1, 2])
        #expect(history.board(for: foreign) == nil)
        #expect(history.board(for: unknown)?.id == nil)
        #expect(history.board(for: unknown)?.variant == "V2")
        var filter = StudioDeliveryHistoryFilter()
        #expect(filter.matching(rows + [foreign], history: history) == rows)
        filter.query = "board.svg"
        #expect(filter.matching(rows + [foreign], history: history) == rows)
        filter.query = "驱动板"
        #expect(filter.matching(rows, history: history) == [c, b, a])
        filter.boardID = first
        #expect(filter.matching(rows, history: history) == [c, a])
        filter.variant = "V1"
        #expect(filter.matching(rows, history: history) == [a])
        filter.boardID = second
        #expect(filter.matching(rows, history: history) == [b])
        filter.query = ""
        filter.boardID = retired
        filter.variant = "V2"
        #expect(filter.matching(rows, history: history) == [removed])
        filter = .init()
        #expect(filter.matching(rows, history: history) == rows)
    }

    @Test(.timeLimit(.minutes(2))) func formalPersistsDraftCachesAndLegacyReceiptsRemainReadable() async throws {
        try await withCADWork(title: "存储与旧包 " + UUID().uuidString.prefix(6)) { record, directory in
        let formal = try await deliver(record, directory: directory, draft: false)
        let persistentRoot = try StudioDeliveryBatch.persistentRoot(record.id)
        #expect(formal.draft == false)
        #expect(try StudioDeliveryBatch.load(record.id, id: formal.id) == formal)
        #expect(FileManager.default.fileExists(atPath: persistentRoot.appendingPathComponent(formal.id.uuidString).path))
        #expect(formal.snapshot != nil)
        try await formal.verifyAll()

        let draft = try await deliver(record, directory: directory, draft: true)
        let cacheRoot = try StudioDeliveryBatch.root(record.id)
        #expect(draft.draft == true)
        #expect(FileManager.default.fileExists(atPath: cacheRoot.appendingPathComponent(draft.id.uuidString).path))
        #expect(draft.snapshot != nil)

        // Simulate a pre-436 receipt (no pinned/note/snapshot keys) in cache.
        let legacyID = UUID()
        let legacyFolder = cacheRoot.appendingPathComponent(legacyID.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: legacyFolder, withIntermediateDirectories: false)
        let encoded = try JSONEncoder().encode(draft)
        var object = try #require(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        for key in ["pinned", "note", "snapshot", "snapshotIssue"] { object.removeValue(forKey: key) }
        object["id"] = legacyID.uuidString
        try JSONSerialization.data(withJSONObject: object).write(to: legacyFolder.appendingPathComponent("receipt.json"))
        try FileManager.default.copyItem(at: cacheRoot.appendingPathComponent(draft.id.uuidString + "/files"),
                                         to: legacyFolder.appendingPathComponent("files"))
        try FileManager.default.copyItem(at: cacheRoot.appendingPathComponent(draft.id.uuidString + "/package"),
                                         to: legacyFolder.appendingPathComponent("package"))
        let legacy = try StudioDeliveryBatch.load(record.id, id: legacyID)
        #expect(legacy.pinned == false && legacy.snapshot == nil)
        try await legacy.verifyAll()
        let history = try StudioDeliveryBatch.history(record.id, area: .cad)
        #expect(history.contains(where: { $0.id == legacyID }))

        // Tampered member bytes fail full verification.
        let member = try #require(formal.members.first(where: { $0.kind == .file }))
        let url = try formal.verified(member)
        let original = try Data(contentsOf: url)
        try Data("tampered".utf8).write(to: url)
        await #expect(throws: (any Error).self) { try await formal.verifyAll() }
        try original.write(to: url)
        try await formal.verifyAll()
        }
    }

    @Test(.timeLimit(.minutes(3))) func rotatingSnapshotsPreservesEveryDeliveryAndPinnedSource() async throws {
        try await withCADWork(title: "Rotation " + UUID().uuidString.prefix(6)) { record, directory in
            let first = try await deliver(record, directory: directory)
            let pinned = try await StudioDeliveryCenter.shared.setPinned(first, pinned: true)
            // A repeat delivery reuses the package. Rotate six distinct saved revisions.
            let repeated = try await deliver(record, directory: directory)
            #expect(repeated.id == first.id)
            try await editCAD(record, directory: directory, distance: 9, wall: nil)
            let second = try await deliver(record, directory: directory)
            var deliveries: Set<UUID> = [first.id, second.id]
            for distance in 10...14 {
                try await editCAD(record, directory: directory, distance: Double(distance), wall: nil)
                let fresh = try await deliver(record, directory: directory)
                deliveries.insert(fresh.id)
            }
            #expect(deliveries.count == 7)
            let old = try StudioDeliveryBatch.load(record.id, id: second.id)
            #expect(old.snapshot == nil && old.snapshotIssue == "expired")
            #expect(old.members == second.members)
            try await old.verifyAll()
            let protected = try StudioDeliveryBatch.load(record.id, id: pinned.id)
            #expect(protected.pinned && protected.snapshot != nil)
            try await protected.verifyAll()
        }
    }

    @Test(.timeLimit(.minutes(3))) func keepVersionAndRollingDraftLimitPreserveFormalAndPinned() async throws {
        try await withCADWork(title: "滚动限额 " + UUID().uuidString.prefix(6)) { record, directory in
        let formal = try await deliver(record, directory: directory, draft: false)
        let kept = try await StudioDeliveryCenter.shared.keepVersion(
            request: StudioDeliveryRequest(projectID: record.id, area: .cad),
            note: "基准版本", record: record, directory: directory) {}
        #expect(kept.pinned == true && kept.draft == true)
        #expect(kept.members.isEmpty && kept.snapshot != nil)
        #expect(try StudioDeliveryBatch.load(record.id, id: kept.id) == kept)

        var lastDraft: StudioDeliveryBatch?
        for pass in 1...6 {
            try await editCAD(record, directory: directory, distance: Double(8 + pass), wall: nil)
            lastDraft = try await deliver(record, directory: directory, draft: true)
        }
        let cacheRoot = try StudioDeliveryBatch.root(record.id)
        let cached = try StudioDeliveryBatch.history(record.id, area: .cad).filter { $0.draft && !$0.pinned }
        #expect(cached.count == StudioDeliveryBatch.maximumDraftVersions)
        #expect(cached.count == 5)
        if let lastDraft {
            #expect(try StudioDeliveryBatch.load(record.id, id: lastDraft.id).id == lastDraft.id)
            // Pinning a cached draft moves it into durable storage.
            let pinnedDraft = try await StudioDeliveryCenter.shared.setPinned(lastDraft, pinned: true)
            #expect(FileManager.default.fileExists(atPath: try StudioDeliveryBatch.persistentRoot(record.id)
                .appendingPathComponent(pinnedDraft.id.uuidString).path))
            let unpinned = try await StudioDeliveryCenter.shared.setPinned(pinnedDraft, pinned: false)
            #expect(FileManager.default.fileExists(atPath: cacheRoot.appendingPathComponent(unpinned.id.uuidString).path))
        }
        // Formal deliverables and manually kept versions are retained independently.
        try #require(try StudioDeliveryBatch.load(record.id, id: formal.id))
        try #require(try StudioDeliveryBatch.load(record.id, id: kept.id))
        #expect(try StudioDeliveryBatch.history(record.id, area: .cad).count == 7)
        }
    }

    @Test(.timeLimit(.minutes(2))) func compareItemizesCADParametersCAMOperationsAndPrintSettings() async throws {
        try await withCADWork(title: "参数对比 " + UUID().uuidString.prefix(6), distance: 8) { record, directory in
        let v1 = try await deliver(record, directory: directory, draft: false)
        try await editCAD(record, directory: directory, distance: 14, wall: 2)
        let v2 = try await deliver(record, directory: directory, draft: false)
        let report = try await StudioDeliveryCenter.shared.compare(v1, v2)
        #expect(report.baseID == v1.id && report.targetID == v2.id)
        let parameters = try #require(report.sections.first(where: { $0.category == .parameters }))
        let joined = parameters.lines.joined(separator: "\n")
        #expect(parameters.totalChanges > 0)
        #expect(joined.contains("wall") && joined.contains("distance"))
        #expect(joined.contains("8") && joined.contains("14"))
        #expect(report.sections.contains(where: { $0.category == .issues }))
        #expect(report.sections.contains(where: { $0.category == .files }))
        let identical = try await StudioDeliveryCenter.shared.compare(v1, v1)
        #expect(identical.totalChanges == 0)

        // CAM operation parameters, added tooling and binary assets are itemized.
        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        func camJSON(depth: Double, feed: Double, extraTool: Bool) throws -> Data {
            var tools: [[String: Any]] = [["id": "mill", "name": "End mill", "kind": "flatEndMill", "diameterMM": 2, "cuttingLengthMM": 8]]
            if extraTool { tools.append(["id": "drill", "name": "Drill 3", "kind": "drill", "diameterMM": 3, "cuttingLengthMM": 10]) }
            let root: [String: Any] = [
                "name": "Bracket CAM",
                "stock": ["radiusMM": 12, "zMinMM": 0, "zMaxMM": 40],
                "cam": [
                    "tools": tools,
                    "operations": [[
                        "id": "op-1", "name": "Pocket", "strategy": "pocket", "toolID": "mill",
                        "depthMM": depth, "stepDownMM": 1, "stepOverMM": 1, "feedMMPerMinute": feed,
                    ]],
                ],
            ]
            return try JSONSerialization.data(withJSONObject: root)
        }
        let camA = try makeArchive(entries: [
            "Manufacturing/draft.json": try camJSON(depth: 8, feed: 200, extraTool: false),
            "Document.floecad/blobs/mat.bin": Data("material-v1".utf8),
        ], in: folder)
        let camB = try makeArchive(entries: [
            "Manufacturing/draft.json": try camJSON(depth: 14, feed: 350, extraTool: true),
            "Document.floecad/blobs/mat.bin": Data("material-v2".utf8),
        ], in: folder)
        let camDiff = try StudioConflictComparator.compare(original: Data(contentsOf: camA), working: camB, kind: .cad3D)
        let operations = try #require(camDiff.sections.first(where: { $0.category == .operations }))
        let opText = operations.lines.joined(separator: "\n")
        #expect(opText.contains("Pocket") && opText.contains("depthMM"))
        #expect(opText.contains("8") && opText.contains("14"))
        #expect(opText.contains("feedMMPerMinute") && opText.contains("350"))
        #expect(opText.contains("Drill 3"))
        #expect(camDiff.sections.contains(where: { $0.category == .assets && $0.totalChanges > 0 }))

        // Print manifest (Printing/print.json) reports layer/process changes.
        func printJSON(_ layer: Double) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "projectID": UUID().uuidString, "layerHeight": layer, "preset": "genericMarlinPLA",
                "processSettings": ["nozzleTemperature": 210],
            ])
        }
        let printA = try makeArchive(entries: ["Printing/print.json": try printJSON(0.2)], kind: .printing, in: folder)
        let printB = try makeArchive(entries: ["Printing/print.json": try printJSON(0.12)], kind: .printing, in: folder)
        let printDiff = try StudioConflictComparator.compare(original: Data(contentsOf: printA), working: printB, kind: .printing)
        let printOps = try #require(printDiff.sections.first(where: { $0.category == .operations }))
        #expect(printOps.lines.joined(separator: "\n").contains("layerHeight"))
        #expect(printOps.lines.joined(separator: "\n").contains("0.12"))
        }
    }

    @Test(.timeLimit(.minutes(2))) func restoreSnapshotCreatesIndependentProjectWithoutOverwritingOriginal() async throws {
        try await withCADWork(title: "恢复原件 " + UUID().uuidString.prefix(6), distance: 8) { record, directory in
        let v1 = try await deliver(record, directory: directory, draft: false)
        let originalCAD = directory.appendingPathComponent("Document.floecad")
        let originalIdentity = await FloeCADDocument.storedIdentity(at: originalCAD)
        try await editCAD(record, directory: directory, distance: 14, wall: 2)
        let editedIdentity = await FloeCADDocument.storedIdentity(at: originalCAD)
        #expect(editedIdentity?.contentSHA256 != originalIdentity?.contentSHA256)

        let restored = try await StudioDeliveryCenter.shared.restoreSnapshot(v1, title: "恢复的支架")
        #expect(restored.id != record.id)
        #expect(restored.kind == .cad3D)
        #expect(restored.title == "恢复的支架")
        let restoredURL = try await PersonalContentService.shared.library().resolve(restored.id).url
        let restoredIdentity = await FloeCADDocument.storedIdentity(at: restoredURL.appendingPathComponent("Document.floecad"))
        #expect(restoredIdentity?.contentSHA256 == originalIdentity?.contentSHA256)
        let afterRestore = await FloeCADDocument.storedIdentity(at: originalCAD)
        #expect(afterRestore?.contentSHA256 == editedIdentity?.contentSHA256)
        _ = try? await PersonalContentService.shared.library().softDelete(restored)

        // A modified snapshot is refused before any new project is created.
        let (snapshot, snapshotURL) = try v1.verifiedSnapshot()
        let bytes = try Data(contentsOf: snapshotURL)
        try Data("corrupt".utf8).write(to: snapshotURL)
        let beforeCount = try await PersonalContentService.shared.library().records().count
        await #expect(throws: (any Error).self) { _ = try await StudioDeliveryCenter.shared.restoreSnapshot(v1) }
        let afterCount = try await PersonalContentService.shared.library().records().count
        #expect(beforeCount == afterCount)
        #expect(snapshot.sha256 != sha256(Data("corrupt".utf8)))
        try bytes.write(to: snapshotURL)
        }
    }

    @Test(.timeLimit(.minutes(2))) func pcbSnapshotRoundTripsAndStatusValidationSupportsHistory() async throws {
        try await withPCBWork { record, directory in
        let store = try EDAProjectStore(root: directory.appendingPathComponent("Electronics"), projectID: record.id)
        let saved = try await store.load()
        var project = saved.project
        if project.boards.isEmpty { project.boards = [EDABoard(name: "Main")] }
        project.boards[0].vias = [.init(netID: "GND", position: .init(5, 5), diameter: 0.6, drill: 0.3)]
        project.revision += 1
        _ = try await store.save(project, expectedRevision: saved.project.revision, expectedDigest: saved.digest)

        let batch = try await deliver(record, directory: directory, area: .pcb, draft: true)
        let scope = try #require(StudioHistoryBoard.resolve(batch, available: [:]))
        #expect(scope.id == project.boards[0].id)
        #expect(scope.name == project.boards[0].name)
        let originalID = project.boards[0].id
        let renamed = "New board " + String(originalID.uuidString.prefix(6))
        let history = try StudioPCBHistory(.init(projectID: record.id, batches: [batch],
                                                available: [originalID: renamed], generation: UUID()))
        #expect(history.board(for: batch)?.name == project.boards[0].name)
        var byBoard = StudioDeliveryHistoryFilter()
        byBoard.boardID = originalID
        byBoard.query = renamed
        #expect(byBoard.matching([batch], history: history) == [batch])
        byBoard.query = project.boards[0].name
        #expect(byBoard.matching([batch], history: history) == [batch])
        byBoard.boardID = UUID()
        #expect(byBoard.matching([batch], history: history).isEmpty)
        #expect(scope.variant == (project.variants.contains("Default") ? "Default" : project.variants.first ?? "Default"))
        let snapshot = try #require(batch.snapshot)
        #expect(snapshot.format == "floeeda" && snapshot.kind == .electronics)
        try await batch.verifyAll()
        let restored = try await StudioDeliveryCenter.shared.restoreSnapshot(batch)
        #expect(restored.id != record.id && restored.kind == .electronics)
        let restoredStore = try EDAProjectStore(root: try await PersonalContentService.shared.library().resolve(restored.id).url
            .appendingPathComponent("Electronics"), projectID: restored.id, readOnly: true)
        #expect(try await restoredStore.load().project.boards.first?.vias.count == 1)
        _ = try? await PersonalContentService.shared.library().softDelete(restored)

        let tool = StudioDeliveryTool<DeliveryStatus>(coordinator: FloeAgentApp.liveEnvironment.studioCoordinator)
        try tool.validate(.init(projectID: record.id, batchID: batch.id))
        try tool.validate(.init(projectID: record.id, area: .pcb))
        #expect(throws: PersonalContentError.self) {
            try tool.validate(.init(projectID: record.id, expectedRevision: String(repeating: "a", count: 64), batchID: batch.id))
        }
        }
    }
}
#endif
