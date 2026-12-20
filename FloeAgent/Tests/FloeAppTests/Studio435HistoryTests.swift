// FloeAppTests — B01/B03/B07 Studio bounded recovery points, v1 parent-rename
// migration, assistant copy isolation, and CAD/PCB/document conflict comparison
// (build 435).
//
// Target membership: add `Tests/FloeAppTests/Studio435HistoryTests.swift` to
// the explicit FloeAppTests source list in `FloeAgent/project.yml` (Main-owned).
//
// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeModels
import FloePersistence
import FloeTools
import FloeWorkspace
import FloeElectronicsCore
import FloeCAD
import ZIPFoundation
@testable import FloeApp

@MainActor
private final class Studio435Fixture {
    let environment: AppEnvironment
    let store: SQLiteWorkspaceStore
    let root: URL
    let owner: WorkspaceRecord
    let center: WorkspaceCenter
    var records: [PersonalContentRecord] = []
    var conversations: [UUID] = []
    var workspaces: [UUID] = []
    var extraDirectories: [URL] = []

    init(label: String) async throws {
        environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        store = SQLiteWorkspaceStore(database: environment.database)
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Studio435-\(label)-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        owner = try await WorkspaceCenter.ensureWorkspaceRecord(forDirectory: root, name: label, store: store)
        workspaces.append(owner.id)
        center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        try await center.openWorkspace(id: owner.id)
    }

    func makeScope() throws -> WorkspaceFileActionScope { try WorkspaceFileActionScope(center: center) }

    @discardableResult
    func track(_ record: PersonalContentRecord) -> PersonalContentRecord {
        if !records.contains(where: { $0.id == record.id }) { records.append(record) }
        return record
    }

    func makeWork(kind: PersonalContentKind = .document, title: String, name: String,
                  parent: String = "") async throws -> (PersonalContentRecord, String) {
        let work = try await PersonalContentService.shared.create(kind: kind, title: title)
        track(work)
        let path = try await WorkspaceProfessionalProject.create(work, name: name, parent: parent,
                                                                 scope: makeScope(), center: center)
        return (work, path)
    }

    func archiveBytes(_ record: PersonalContentRecord) async throws -> Data {
        let stage = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: stage) }
        let file = stage.appendingPathComponent("Seed.floework")
        _ = try await PortableWorkOriginal.export(record, sourceID: record.id, target: file)
        return try Data(contentsOf: file)
    }

    func exportedText(_ url: URL) async throws -> String {
        let restored = try await PortableWorkOriginal.restore(file: url).0
        track(restored)
        let file = try await PersonalContentService.shared.originalFile(restored.id)
        return try String(contentsOf: file, encoding: .utf8)
    }

    func moveTool() -> WorkspaceMoveFileTool {
        let pinned = root
        return WorkspaceMoveFileTool(environment: WorkspaceToolEnvironment(rootProvider: { pinned }))
    }

    func toolContext() -> ToolContext {
        ToolContext(runID: UUID(), workspaceRootURL: root, cancellation: CancellationToken())
    }

    func cleanup() async {
        if let activeScope = try? WorkspaceFileActionScope(center: center) {
            for record in records {
                if let origin = WorkspaceProfessionalProject.origin(record.id) {
                    WorkspaceProfessionalProject.forget(origin.path, scope: activeScope)
                }
            }
        }
        center.closeCurrentWorkspace()
        for id in workspaces { try? await store.deleteWorkspace(id: id) }
        let library = try? await PersonalContentService.shared.library()
        for record in records {
            StudioProjectHistory.purge(record.id)
            if let library {
                if let directory = try? await library.resolve(record.id).url {
                    try? PersonalCADSessions.prepareForLibraryMove(id: record.id, directory: directory)
                }
                if let current = try? await library.resolve(record.id).record {
                    _ = try? await library.softDelete(current)
                }
            }
        }
        for id in conversations { try? await environment.conversationStore.deleteConversation(id: id) }
        for directory in extraDirectories { try? FileManager.default.removeItem(at: directory) }
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor @Suite("Studio 435 recovery points, migration and conflict comparison", .serialized)
struct Studio435HistoryTests {
    private func withFixture(_ label: String, _ body: (Studio435Fixture) async throws -> Void) async throws {
        let fixture = try await Studio435Fixture(label: label)
        do {
            try await body(fixture)
            await fixture.cleanup()
        } catch {
            await fixture.cleanup()
            throw error
        }
    }

    private func writeSparseUTF8File(_ url: URL, bytes: Int, marker: String) throws {
        try Data().write(to: url, options: .withoutOverwriting)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(bytes))
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(marker.utf8))
    }

    // MARK: - B01/B03 bounded automatic recovery points

    @Test func recoveryPointCovers129MiBSaveAndRetainsFiveVersions() async throws {
        try await withFixture("LargeHistory") { fixture in
            let (work, path) = try await fixture.makeWork(title: "大工程", name: "large")
            defer { StudioProjectHistory.purge(work.id) }
            let originalFile = try await PersonalContentService.shared.originalFile(work.id)
            let size = 129 << 20 // 129 MiB: skipped silently before 435
            try FileManager.default.removeItem(at: originalFile)
            try writeSparseUTF8File(originalFile, bytes: size, marker: "v0\n")
            let scope = try fixture.makeScope()
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: scope, reloadOriginal: true)

            // Persist the 129 MiB v0 baseline as the on-disk original first, then
            // drop the pre-baseline seed recovery point so each pass below
            // snapshots a >128 MiB original before overwriting it.
            try await project.save(center: fixture.center)
            #expect(project.lastHistoryCapture == .captured)
            let baselineSize = try Data(contentsOf: fixture.root.appendingPathComponent(path)).count
            #expect(baselineSize > 128 << 20 && baselineSize <= StudioProjectHistory.maximumVersionBytes)
            StudioProjectHistory.purge(work.id)
            #expect(try StudioProjectHistory.versions(work.id).isEmpty)

            for pass in 1...6 {
                let handle = try FileHandle(forWritingTo: originalFile)
                try handle.seek(toOffset: 0)
                try handle.write(contentsOf: Data("v\(pass)\n".utf8))
                try handle.close()
                let priorRevision = project.binding.revision
                try await project.save(center: fixture.center)
                #expect(project.lastHistoryCapture == .captured)
                #expect(project.lastHistoryCapture != .unchanged || pass > 1)
                let versions = try StudioProjectHistory.versions(work.id)
                #expect(versions.count == min(pass, StudioProjectHistory.maximumVersions))
                #expect(versions.allSatisfy { $0.size > 128 << 20 && $0.size <= StudioProjectHistory.maximumVersionBytes })
                #expect(versions.reduce(0) { $0 + $1.size } <= StudioProjectHistory.totalBudgetBytes)
                if pass == 1 {
                    let first = try #require(versions.first)
                    #expect(first.revision == priorRevision)
                    #expect(first.ownerID == work.id)
                    #expect(first.relativePath == path)
                }
            }
            let retained = try StudioProjectHistory.versions(work.id)
            #expect(retained.count == 5)
            #expect(Set(retained.map(\.digest)).count == 5)

            // Beyond the 256 MiB per-version ceiling returns an explicit
            // over-limit result instead of silently skipping.
            let oversized = fixture.root.appendingPathComponent("oversized.floework")
            try writeSparseUTF8File(oversized, bytes: StudioProjectHistory.maximumVersionBytes + 1, marker: "big")
            let actualDigest = try PersonalPreviewFile(root: fixture.root, url: oversized,
                                                       maximumBytes: StudioProjectHistory.maximumVersionBytes + 1).sha256()
            let realRequest = WorkspaceFileDeletionRequest(
                scope: scope, relativePath: "oversized.floework",
                metadata: WorkspaceFileMetadata(relativePath: "oversized.floework",
                                                size: Int64(StudioProjectHistory.maximumVersionBytes + 1),
                                                mtime: 0, uti: "", sha256: actualDigest,
                                                isSymlink: false, isDirectory: false),
                resolvedURL: oversized)
            let result = try await StudioProjectHistory.capture(
                realRequest, owner: work.id, revision: "r-big", workspaceID: scope.workspaceID, source: .automatic)
            guard case .overLimit(let bytes, let limit) = result else {
                Issue.record("Expected .overLimit for >256 MiB snapshot, got \(result)")
                return
            }
            #expect(bytes == StudioProjectHistory.maximumVersionBytes + 1)
            #expect(limit == StudioProjectHistory.maximumVersionBytes)
            #expect(try StudioProjectHistory.versions(work.id).count == 5)
            #expect(StudioHistoryCaptureStatus.overLimit(size: bytes, limit: limit).notice?.isEmpty == false)
        }
    }

    @Test func historyFailureDoesNotMisreportSavedOriginalAndManualRebuildRecovers() async throws {
        try await withFixture("HistoryFailure") { fixture in
            let (work, path) = try await fixture.makeWork(title: "恢复点故障", name: "report")
            defer { StudioProjectHistory.purge(work.id) }
            let scope = try fixture.makeScope()
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: scope)
            let session = try fixture.center.attachStudio(project)
            session.begin()

            // Occupy the per-project cache directory path with a regular file so
            // creating the recovery-point directory fails deterministically.
            let historyDir = try StudioProjectHistory.folder(work.id)
            try FileManager.default.createDirectory(at: historyDir.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("blocker".utf8).write(to: historyDir)

            let editorFile = try await PersonalContentService.shared.originalFile(work.id)
            try Data("第二版已写入原件".utf8).write(to: editorFile, options: .atomic)
            session.schedule()
            await session.flush()

            // Original save succeeded; only the recovery point failed.
            try #require(session.state == .saved)
            #expect(session.detail == nil)
            #expect(session.historyNotice?.contains(FloeL10n.isChinese ? "原件已保存" : "Original saved") == true)
            if case .failed = project.lastHistoryCapture {} else {
                Issue.record("Expected failed history capture, got \(project.lastHistoryCapture)")
            }
            #expect(try await fixture.exportedText(fixture.root.appendingPathComponent(path)) == "第二版已写入原件")

            // Manual rebuild after clearing the obstruction captures the exact
            // last-saved revision and clears the warning.
            try FileManager.default.removeItem(at: historyDir)
            let rebuilt = try await session.rebuildRecoveryPoint()
            guard case .captured(let version) = rebuilt else {
                Issue.record("Expected manual rebuild to capture, got \(rebuilt)")
                return
            }
            #expect(session.historyNotice == nil)
            #expect(version.matchesLastSaved(digest: project.binding.digest, revision: project.binding.revision))
            #expect(version.revision == project.binding.revision)
            #expect(try StudioProjectHistory.versions(work.id).count == 1)

            // Saving a working copy keeps both versions without touching the original.
            let originalBytes = try Data(contentsOf: fixture.root.appendingPathComponent(path))
            let copyPath = try await session.saveWorkingCopy()
            #expect(copyPath != path)
            #expect(try Data(contentsOf: fixture.root.appendingPathComponent(path)) == originalBytes)
            #expect(try await fixture.exportedText(fixture.root.appendingPathComponent(copyPath)) == "第二版已写入原件")
        }
    }

    @Test func revisionReviewFailureSurfacesInsteadOfPretendingSaved() async throws {
        try await withFixture("ProbeFailure") { fixture in
            let (work, path) = try await fixture.makeWork(title: "修订复核", name: "notes")
            defer { StudioProjectHistory.purge(work.id) }
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: fixture.makeScope())
            let session = try fixture.center.attachStudio(project)
            session.begin()
            let editorFile = try await PersonalContentService.shared.originalFile(work.id)
            try FileManager.default.removeItem(at: editorFile)
            await session.probe()
            #expect(session.state == .failed)
            #expect(session.detail?.contains(FloeL10n.isChinese ? "核验" : "verify") == true)
        }
    }

    // MARK: - B07 unopened v1 sub-project parent rename migration

    @Test func unopenedV1SubprojectMigratesOnParentRenameForIDEAndClosedAssistant() async throws {
        try await withFixture("V1Move") { fixture in
            let (work, path) = try await fixture.makeWork(title: "旧版子工程", name: "Report", parent: "Legacy/Sub")
            #expect(path == "Legacy/Sub/Report.floework")
            // Simulate a v1 binding created before the path index existed (or
            // never opened since upgrade): binding key remains, index entry gone.
            let defaults = UserDefaults.standard
            let indexKey = "workspace.studio.paths." + fixture.owner.id.uuidString
            defaults.set([], forKey: indexKey)
            #expect(WorkspaceProfessionalProject.origin(work.id) == nil)

            // IDE parent-directory rename discovers the unindexed v1 binding.
            try fixture.center.move(from: "Legacy", to: "Renamed")
            #expect(WorkspaceProfessionalProject.origin(work.id)
                    == .init(workspaceID: fixture.owner.id, path: "Renamed/Sub/Report.floework"))

            // Closed-workspace assistant parent rename uses the root-aware hook.
            defaults.set([], forKey: indexKey)
            fixture.center.closeCurrentWorkspace()
            _ = try await fixture.moveTool().execute(
                .init(from: "Renamed", to: "Archive"), context: fixture.toolContext())
            #expect(WorkspaceProfessionalProject.origin(work.id)
                    == .init(workspaceID: fixture.owner.id, path: "Archive/Sub/Report.floework"))

            try await fixture.center.openWorkspace(id: fixture.owner.id)
            let reopened = try await WorkspaceProfessionalProject.open(
                "Archive/Sub/Report.floework", center: fixture.center, scope: fixture.makeScope())
            #expect(reopened.record.id == work.id)
        }
    }

    // MARK: - Assistant continuation copy isolation

    @Test func savedCopyContinuesWithIsolatedAssistantAndNeverWritesOriginal() async throws {
        try await withFixture("CopyIsolation") { fixture in
            let (work, path) = try await fixture.makeWork(title: "冲突原件", name: "report")
            defer { StudioProjectHistory.purge(work.id) }
            let scope = try fixture.makeScope()
            let project = try await WorkspaceProfessionalProject.open(path, center: fixture.center, scope: scope)
            let session = try fixture.center.attachStudio(project)
            session.begin()

            let originalAssistant = try await fixture.environment.studioCoordinator.assistant(for: work)
            fixture.conversations.append(originalAssistant)
            let workspaces = SQLiteWorkspaceStore(database: fixture.environment.database)
            try await workspaces.saveTaskPolicy(.init(
                conversationID: originalAssistant, approvalMode: "ask",
                allowedToolNames: ["studio.read"], networkAllowed: false))

            let external = fixture.track(try await PersonalContentService.shared.create(kind: .document, title: "外部版本"))
            let externalFile = try await PersonalContentService.shared.originalFile(external.id)
            try Data("外部修改内容".utf8).write(to: externalFile, options: .atomic)
            let stage = try PortableWorkArchive.staging()
            let externalArchive = stage.appendingPathComponent("External.floework")
            _ = try await PortableWorkOriginal.export(external, sourceID: external.id, target: externalArchive)
            try Data(contentsOf: externalArchive).write(to: fixture.root.appendingPathComponent(path), options: .atomic)
            try? FileManager.default.removeItem(at: stage)

            let localFile = try await PersonalContentService.shared.originalFile(work.id)
            try Data("本地保留修改".utf8).write(to: localFile, options: .atomic)
            await session.flush()
            try #require(session.state == .conflict)

            let copyPath = try await session.saveWorkingCopy()
            let originalOnDisk = try Data(contentsOf: fixture.root.appendingPathComponent(path))

            // Continue in the saved copy exactly as the copy route does.
            let copyProject = try await WorkspaceProfessionalProject.open(copyPath, center: fixture.center, scope: scope)
            fixture.track(copyProject.record)
            let copySession = try fixture.center.attachStudio(copyProject)
            copySession.begin()
            #expect(copyProject.record.id != work.id)
            let copyAssistant = try await fixture.environment.studioCoordinator.assistant(for: copyProject.record)
            fixture.conversations.append(copyAssistant)
            #expect(copyAssistant != originalAssistant)

            let access = try fixture.environment.studioCoordinator.access.get()
            #expect(try await access.canAccess(conversationID: copyAssistant, projectID: work.id, editing: true) == false)
            #expect(try await access.canAccess(conversationID: originalAssistant, projectID: copyProject.record.id, editing: true) == false)
            let copyPolicy = try await workspaces.taskPolicy(conversationID: copyAssistant)
            #expect(copyPolicy.approvalMode != "ask")
            #expect(copyPolicy.allowedToolNames != ["studio.read"])

            let copyEditor = try await PersonalContentService.shared.originalFile(copyProject.record.id)
            try Data("副本独立修改".utf8).write(to: copyEditor, options: .atomic)
            await copySession.flush()
            try #require(copySession.state == .saved)
            #expect(try await fixture.exportedText(fixture.root.appendingPathComponent(copyPath)) == "副本独立修改")
            #expect(try Data(contentsOf: fixture.root.appendingPathComponent(path)) == originalOnDisk)
            #expect(WorkspaceProfessionalProject.origin(work.id)?.path == path)
        }
    }

    // MARK: - Deepened conflict comparison & unsupported distinction

    @Test func cadParameterComparisonReportsVariableFeatureAndSketchChanges() async throws {
        try await withFixture("CADDiff") { fixture in
            let (work, path) = try await fixture.makeWork(kind: .cad3D, title: "参数化支架", name: "Bracket")
            let directory = try await PersonalContentService.shared.library().resolve(work.id).url
            let stage = try PortableWorkArchive.staging()
            defer { try? FileManager.default.removeItem(at: stage) }
            let v1 = stage.appendingPathComponent("V1.floework")

            let document = try await PersonalCADSessions.open(id: work.id, directory: directory)
            let sketch = document.execute(["op": "sketch.create", "args": ["name": "Base"]])
            try #require(sketch.isOK)
            let sketchID = try #require((try JSONSerialization.jsonObject(with: sketch.payload) as? [String: Any])?["sketchID"] as? String)
            for command: [String: Any] in [
                ["op": "sketch.addEntities", "args": ["sketchID": sketchID, "entities": [["kind": "rect", "min": [0, 0], "max": [20, 10]]]]],
                ["op": "feature.extrude", "args": ["sketchID": sketchID, "seedPoint": [5, 5], "distance": 8]],
            ] {
                try #require(document.execute(command).isOK)
            }
            try #require(await document.save().succeeded)
            _ = try await PortableWorkOriginal.export(work, sourceID: work.id, target: v1)

            let service = CADParameterService(document: document)
            let featuresReply = document.nativeQueryJSON(["scope": "features"])
            let rows = try #require((try JSONSerialization.jsonObject(with: featuresReply.payload) as? [String: Any])?["rows"] as? [[String: Any]])
            let featureID = try #require(rows.first?["id"] as? String)
            let variable = service.handle(action: "variable.create", args: ["name": "wall", "expression": "2"])
            try #require(variable["ok"] as? Bool == true, "\(variable)")
            let updated = service.handle(action: "update", args: ["feature_id": featureID, "changes": ["distance": 14]])
            try #require(updated["ok"] as? Bool == true, "\(updated)")
            try #require(await document.save().succeeded)
            document.close()

            let v2 = stage.appendingPathComponent("V2.floework")
            _ = try await PortableWorkOriginal.export(work, sourceID: work.id, target: v2)
            let report = try StudioConflictComparator.compare(original: try Data(contentsOf: v1), working: v2, kind: .cad3D)
            #expect(report.isItemized)
            let joined = report.lines.joined(separator: "\n")
            #expect(joined.contains("wall"))
            #expect(joined.contains("distance"))
            #expect(joined.contains("8"))
            #expect(joined.contains("14"))
            // Identical exports produce no phantom differences.
            let same = try StudioConflictComparator.compare(original: try Data(contentsOf: v2), working: v2, kind: .cad3D)
            #expect(same.isItemized && same.lines.isEmpty && same.totalChanges == 0)
            _ = path
        }
    }

    @Test func pcbComparisonCoversComponentsPlacementRoutingRulesAndModels() async throws {
        let modelBytes = Data("ISO-10303-21;\nHEADER;\nENDSEC;\nEND-ISO-10303-21;\n".utf8)
        func makeAsset(_ bytes: Data) throws -> (EDAProjectAsset, EDAFootprintModelReference) {
            let hash = ElectronicsRemoteDigest.sha256(bytes)
            let reference = EDAFootprintModelReference(
                modelID: "model:kicad-packages3d:Studio435/R_0603.step", sourceID: "kicad-packages3d",
                sourcePath: "Resistor_SMD.3dshapes/R_0603.step", fileName: "R_0603.step", format: "step",
                sha256: hash, byteCount: bytes.count)
            let asset = try EDAProjectAsset.make(from: reference, data: bytes, licenseID: "CC-BY-SA-4.0",
                                                 licenseAttribution: "KiCad library contributors")
            return (asset, reference)
        }
        let (asset1, ref1) = try makeAsset(modelBytes)
        var v1 = EDAProject(title: "电源板")
        var footprint = EDAFootprintDefinition(name: "R_0603")
        footprint.modelReferences = [ref1]
        v1.footprints = [footprint]
        v1.components = [.init(symbolID: UUID(), footprintID: footprint.id, reference: "R1", value: "10k")]
        var board = EDABoard(name: "Main")
        board.footprints = [.init(definitionID: footprint.id, reference: "R1", value: "10k",
                                  position: .init(10, 20), angle: 0)]
        board.tracks = [.init(netID: "VCC", layer: "F.Cu", width: 0.25, points: [.init(0, 0), .init(10, 0)])]
        board.vias = [.init(netID: "VCC", position: .init(10, 0), diameter: 0.6, drill: 0.3)]
        board.netClasses = [.init(name: "Default", netNames: ["VCC"], clearance: 0.2, trackWidth: 0.25)]
        v1.boards = [board]
        let bytes1 = try EDAExchange.export(v1, format: .project, assets: [asset1]).files.first!.data

        var v2 = v1
        v2.components[0].value = "4.7k"
        v2.boards[0].footprints[0].position = .init(15, 20)
        v2.boards[0].footprints[0].angle = 90
        v2.boards[0].tracks.append(.init(netID: "VCC", layer: "F.Cu", width: 0.4, points: [.init(10, 0), .init(20, 0)]))
        v2.boards[0].netClasses[0].clearance = 0.15
        let (asset2, ref2) = try makeAsset(Data("ISO-10303-21;\n/* rev2 */\nEND-ISO-10303-21;\n".utf8))
        v2.footprints[0].modelReferences = [ref2]
        let bytes2 = try EDAExchange.export(v2, format: .project, assets: [asset2]).files.first!.data

        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        let edited = folder.appendingPathComponent("Edited.floeeda")
        try bytes2.write(to: edited)
        let report = try StudioConflictComparator.compare(original: bytes1, working: edited, kind: .electronics)
        #expect(report.isItemized)
        let text = report.lines.joined(separator: "\n")
        #expect(text.contains("R1") && text.contains("4.7k"))
        #expect(text.contains("(10, 20)") && text.contains("(15, 20)"))
        #expect(text.contains("VCC") && text.contains("走线"))
        #expect(text.contains("网络类") && text.contains("0.15"))
        #expect(text.contains("R_0603.step"))
    }

    @Test func documentAssetAndUnsupportedComparisonsAreDistinguished() async throws {
        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appendingPathComponent("A.txt")
        let b = folder.appendingPathComponent("B.txt")
        try Data("第一行\n第二行\n".utf8).write(to: a)
        try Data("第一行\n第二行已改\n第三行\n".utf8).write(to: b)
        let diff = try StudioConflictComparator.compare(
            original: PortableWorkArchiveTestSupport.archive(documentText: "第一行\n第二行\n"),
            working: try PortableWorkArchiveTestSupport.archiveFile(documentText: "第一行\n第二行已改\n第三行\n", in: folder),
            kind: .document)
        #expect(diff.isItemized)
        #expect(diff.lines.contains { $0.contains("第二行已改") })
        #expect(diff.lines.contains { $0.contains("+3 / −0") || $0.contains("第三行") })

        // Unsupported kind is explicit, not mislabeled as "original changed".
        let unsupported = try StudioConflictComparator.compare(
            original: Data("a".utf8), working: b, kind: .building)
        guard case .unsupported(let reason) = unsupported.availability else {
            Issue.record("Expected unsupported availability for .building")
            return
        }
        #expect(!reason.isEmpty)

        // Oversized working copy is explicit about the comparison limit.
        let huge = folder.appendingPathComponent("Huge.bin")
        try writeSparse(huge, bytes: StudioConflictComparator.byteLimit + 1)
        let oversized = try StudioConflictComparator.compare(original: Data("a".utf8), working: huge, kind: .document)
        guard case .unsupported(let sizeReason) = oversized.availability else {
            Issue.record("Expected unsupported availability for oversized working copy")
            return
        }
        #expect(sizeReason.contains(FloeL10n.isChinese ? "上限" : "limit"))
    }

    @Test func portableArchiveRootHeaderAndLegacyDifferencesStayCompatible() async throws {
        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        // Real PortableWorkArchive.pack output always carries root Project.json;
        // each archive below also has distinct copy IDs, which are not edits.
        let v1 = try PortableWorkArchiveTestSupport.archiveFile(documentText: "第一行\n第二行\n", in: folder)
        let v2 = try PortableWorkArchiveTestSupport.archiveFile(
            documentText: "第一行\n第二行已改\n第三行\n# 保存验证\n", in: folder)
        let original = try Data(contentsOf: v1)

        let report = try WorkspaceProfessionalProject.comparison(original: original, working: v2, kind: .document)
        #expect(report.isItemized)
        #expect(!report.lines.contains { $0.contains("Project.json") || $0.contains("sourceID") })
        #expect(report.lines.contains { $0.contains("− Document.md:2") && $0.contains("第二行") })
        #expect(report.lines.contains { $0.contains("+ Document.md:2") && $0.contains("第二行已改") })
        #expect(report.lines.contains { $0.contains("+ Document.md:3") && $0.contains("第三行") })
        #expect(report.lines.contains { $0.contains("+3 / −1") })

        // Legacy throwing entry point used by WorkspaceProfessionalProjectTests.
        let legacy = try WorkspaceProfessionalProject.differences(original: original, working: v2, kind: .document)
        #expect(legacy == report.lines)
        #expect(legacy.contains { $0.contains("保存验证") })

        // Identical design exported under a new copy identity has no phantom diff.
        let copy = try PortableWorkArchiveTestSupport.archive(
            title: "Doc", sourceID: UUID(), contentID: UUID(),
            files: ["Document.md": Data("第一行\n第二行\n".utf8)], in: folder)
        let same = try WorkspaceProfessionalProject.comparison(original: original, working: copy, kind: .document)
        #expect(same.isItemized && same.lines.isEmpty && same.totalChanges == 0)

        // A genuine title change is surfaced without exposing internal IDs.
        let renamed = try PortableWorkArchiveTestSupport.archive(
            title: "支架 v2", files: ["Document.md": Data("第一行\n第二行\n".utf8)], in: folder)
        let titleDiff = try WorkspaceProfessionalProject.comparison(original: original, working: renamed, kind: .document)
        #expect(titleDiff.isItemized)
        #expect(titleDiff.lines.contains { $0.contains("Doc") && $0.contains("支架 v2") })

        // Purely appended repeated lines must not be swallowed by suffix overlap.
        let repeatBase = try PortableWorkArchiveTestSupport.archive(
            files: ["Notes.txt": Data("same\n".utf8)], in: folder)
        let repeatEdited = try PortableWorkArchiveTestSupport.archive(
            files: ["Notes.txt": Data("same\nsame\n".utf8)], in: folder)
        let repeatDiff = try WorkspaceProfessionalProject.comparison(
            original: try Data(contentsOf: repeatBase), working: repeatEdited, kind: .document)
        #expect(repeatDiff.isItemized)
        #expect(repeatDiff.lines.contains { $0.contains("+ Notes.txt:2") && $0.contains("same") })
    }

    @Test func portableArchiveComparisonKeepsFailClosedGuards() async throws {
        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        let valid = try PortableWorkArchiveTestSupport.archive(
            files: ["Document.md": Data("hello\n".utf8)], in: folder)
        let validData = try Data(contentsOf: valid)

        func expectUnsupported(_ url: URL, _ label: String) throws {
            let report = try WorkspaceProfessionalProject.comparison(original: validData, working: url, kind: .document)
            guard case .unsupported = report.availability else {
                Issue.record("Expected unsupported comparison for \(label)")
                return
            }
            #expect(throws: PersonalContentError.self) {
                _ = try WorkspaceProfessionalProject.differences(original: validData, working: url, kind: .document)
            }
        }

        // A file outside Content/ (other than Project.json) is refused.
        let strayRoot = try PortableWorkArchiveTestSupport.rawArchive(
            entries: [("Project.json", Data("{}".utf8)), ("Secrets.txt", Data("x".utf8))], in: folder)
        try expectUnsupported(strayRoot, "stray root file")

        // Symlink entries are never followed or treated as text.
        let symlink = folder.appendingPathComponent("symlink.floework")
        do {
            let archive = try Archive(url: symlink, accessMode: .create)
            let target = Data("../outside".utf8)
            try archive.addEntry(with: "Content/Link.md", type: .symlink,
                                 uncompressedSize: Int64(target.count), compressionMethod: .none) { _, count in
                target.prefix(count)
            }
        }
        try expectUnsupported(symlink, "symlink entry")

        // Oversized root header (>8 KiB) is refused just like unpack().
        let hugeHeader = try PortableWorkArchiveTestSupport.rawArchive(
            entries: [("Project.json", Data(repeating: 0x20, count: 8193)),
                      ("Content/Document.md", Data("hello\n".utf8))], in: folder)
        try expectUnsupported(hugeHeader, "oversized Project.json")

        // Duplicate payload paths are ambiguous and refused.
        let duplicate = try PortableWorkArchiveTestSupport.rawArchive(
            entries: [("Project.json", Data("{}".utf8)),
                      ("Content/Document.md", Data("a".utf8)),
                      ("Content/Document.md", Data("b".utf8))], in: folder)
        try expectUnsupported(duplicate, "duplicate entry")
    }

    @Test func cadArchiveComparisonItemizesVariablesAndFeatureParameters() async throws {
        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        let sourceID = UUID(), featureID = UUID(), bodyID = UUID()
        func cadFiles(distance: Double, wall: Double?, receiptDate: String) throws -> [String: Data] {
            let kind: [String: Any] = [
                "extrude": [
                    "distance": ["value": distance],
                    "symmetric": false,
                    "boolean": ["op": "newBody", "resolvedTargets": [Any]()],
                    "extraProfiles": [Any](),
                ]
            ]
            var variables: [[String: Any]] = []
            if let wall {
                variables.append([
                    "variableID": UUID().uuidString, "orderIndex": 0,
                    "name": "wall", "expression": "2", "value": wall,
                ])
            }
            let document: [String: Any] = [
                "bodies": [["bodyID": bodyID.uuidString, "name": "Bracket", "isHidden": false]],
                "sketches": [[String: Any]](),
                "planes": [[String: Any]](),
                "axes": [[String: Any]](),
                "images": [[String: Any]](),
                "symbols": [[String: Any]](),
                "features": [[
                    "featureID": featureID.uuidString,
                    "orderIndex": 0,
                    "name": "Extrude",
                    "suppressed": false,
                    "kind": try JSONSerialization.data(withJSONObject: kind).base64EncodedString(),
                    "outputBodyIDs": try JSONSerialization.data(withJSONObject: [String]()).base64EncodedString(),
                ]],
                "variables": variables,
            ]
            let receipt: [String: Any] = [
                "format": "org.floe.library.copy", "sourceProjectID": sourceID.uuidString,
                "projectID": sourceID.uuidString, "sourceRevision": "rev-\(distance)", "date": receiptDate,
            ]
            return [
                "Document.floecad/document.json": try JSONSerialization.data(withJSONObject: document),
                "LibraryCopy.json": try JSONSerialization.data(withJSONObject: receipt),
            ]
        }

        let v1 = try PortableWorkArchiveTestSupport.archive(
            kind: .cad3D, title: "Bracket", sourceID: sourceID,
            files: try cadFiles(distance: 8, wall: nil, receiptDate: "2026-12-20T01:00:00Z"), in: folder)
        let v2 = try PortableWorkArchiveTestSupport.archive(
            kind: .cad3D, title: "Bracket", sourceID: sourceID,
            files: try cadFiles(distance: 14, wall: 2, receiptDate: "2026-12-20T02:00:00Z"), in: folder)
        let report = try WorkspaceProfessionalProject.comparison(
            original: try Data(contentsOf: v1), working: v2, kind: .cad3D)
        #expect(report.isItemized)
        let joined = report.lines.joined(separator: "\n")
        #expect(joined.contains("wall"))
        #expect(joined.contains("distance"))
        #expect(joined.contains("8"))
        #expect(joined.contains("14"))
        #expect(!joined.contains("LibraryCopy.json"))
    }

    private func writeSparse(_ url: URL, bytes: Int) throws {
        try Data().write(to: url)
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: UInt64(bytes))
    }
}

/// Small real-ZIP helper for document comparison fixtures.
private enum PortableWorkArchiveTestSupport {
    static func archive(documentText: String) throws -> Data {
        let folder = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try archiveFile(documentText: documentText, in: folder)
        return try Data(contentsOf: file)
    }

    static func archiveFile(documentText: String, in folder: URL) throws -> URL {
        try archive(title: "Doc", files: ["Document.md": Data(documentText.utf8)], in: folder)
    }

    static func archive(kind: PersonalContentKind = .document, title: String = "Doc",
                        sourceID: UUID = UUID(), contentID: UUID = UUID(),
                        files: [String: Data], in folder: URL) throws -> URL {
        let root = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Content"), withIntermediateDirectories: true)
        for (path, data) in files {
            let url = root.appendingPathComponent("Content/" + path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .withoutOverwriting)
        }
        let header = PortableWorkArchive.Header(schema: 1, kind: kind, sourceID: sourceID, contentID: contentID, title: title)
        let target = folder.appendingPathComponent(UUID().uuidString + ".floework")
        try PortableWorkArchive.pack(header, folder: root, target: target)
        return target
    }

    static func rawArchive(entries: [(String, Data)], in folder: URL) throws -> URL {
        let target = folder.appendingPathComponent(UUID().uuidString + ".floework")
        let archive = try Archive(url: target, accessMode: .create)
        for (path, data) in entries {
            try archive.addEntry(with: path, type: .file, uncompressedSize: Int64(data.count),
                                 compressionMethod: .none) { offset, count in
                data.subdata(in: Int(offset)..<(Int(offset) + count))
            }
        }
        return target
    }
}
#endif
