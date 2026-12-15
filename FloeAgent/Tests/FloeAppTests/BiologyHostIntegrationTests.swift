// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import GRDB
import Testing
import FloeCore
import FloePersistence
import FloeTools
import FloeBiologyCore
import FloeBiologyEngine
import FloeBiologyUI
import FloeBiologyHostAdapter
import FloeEnvironments
import FloeExecution
@testable import FloeApp

@Suite("Biology original/task/registered-tool host contracts", .serialized)
@MainActor struct BiologyHostIntegrationTests {
    private func sandbox() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("biology-host-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    @Test func reservedPersonalIDIsTheNativeIDAndCollisionNeverOverwrites() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try BiologyProjectStore(root: root), id = UUID()
        let original = try await store.createBound(id: id, title: "Original")
        #expect(original.id == id)
        do { _ = try await store.createBound(id: id, title: "Replacement"); Issue.record("Reserved ID overwrote an original") } catch { }
        #expect(try await store.load(id) == original)
        try await store.trash(id, expectedRevision: original.revision)
        do { _ = try await store.createBound(id: id, title: "Reused after delete"); Issue.record("Deleted ID was reused") } catch { }
        let deleted = try #require(try await store.deletedProjects().first { $0.projectID == id })
        let restored = try await store.restoreDeleted(deleted.id, projectID: id)
        #expect(restored.id == id && restored.title == "Original")
    }
    @Test func twoStoreInstancesSerializeTheSameReservedID() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let a = try BiologyProjectStore(root: root), b = try BiologyProjectStore(root: root), id = UUID()
        let first = Task { () -> BiologyProject? in try? await a.createBound(id: id, title: "A") }
        let second = Task { () -> BiologyProject? in try? await b.createBound(id: id, title: "B") }
        let (aResult, bResult) = await (first.value, second.value)
        let results = [aResult, bResult].compactMap { $0 }
        #expect(results.count == 1)
        #expect(try await a.load(id) == results.first)
    }
    @Test func toolCreationIdentityReplayStillUsesItsOriginalDeterministicID() async throws {
        let root = try sandbox(); defer { try? FileManager.default.removeItem(at: root) }
        let store = try BiologyProjectStore(root: root)
        var identity = BiologyMutationIdentity(owner: .init(taskID: UUID(), hostRunID: UUID()),
            requestID: "exact-create", argumentDigest: BiologyProjectStore.digest(Data("original".utf8)))
        let original = try await store.create(title: "Original", identity: identity)
        #expect(try await store.create(title: "Ignored on exact replay", identity: identity) == original)
        do { _ = try await store.createBound(id: original.id, title: "Host override"); Issue.record("Host ID replaced a tool-created project") } catch { }
        identity.argumentDigest = BiologyProjectStore.digest(Data("changed".utf8))
        do { _ = try await store.create(title: "Changed", identity: identity); Issue.record("Changed call replay overwrote its original") } catch { }
        #expect(try await store.load(original.id) == original)
    }

    private struct Fixture: Sendable {
        let root: URL
        let database: DatabaseManager
        let conversations: SQLiteConversationStore
        let runs: SQLiteRunStore
        let authority: StudioDocumentAccess
        let authorityRoot: URL
        let library: PersonalContentLibrary
        let store: BiologyProjectStore
        let access: BiologyHostAccess
        let taskID: UUID
        let runID: UUID
        let projectID: UUID
        let registry: ToolRunnerRegistry
        let service: BiologyService
        @MainActor func context(_ tool: String, call: String = UUID().uuidString) -> ToolContext {
            var context = ToolContext(runID: runID, toolCallID: call,
                allowedToolNames: BiologyHostServices.names, workspaceRootURL: root,
                cancellation: CancellationToken(), conversationID: taskID,
                frozenEffectiveCatalogNames: BiologyHostServices.names)
            context.executionToolName = tool
            return context
        }
    }
    private func fixture() async throws -> Fixture {
        let root = try sandbox()
        let database = try DatabaseManager.inMemory(); try await database.migrate()
        let conversations = SQLiteConversationStore(database: database), runs = SQLiteRunStore(database: database)
        let authorityRoot = root.appendingPathComponent("Authority"), authority = try StudioDocumentAccess(root: authorityRoot)
        let libraryRoot = root.appendingPathComponent("Library"), library = PersonalContentLibrary(root: libraryRoot)
        let store = try BiologyProjectStore(root: root.appendingPathComponent("Projects"))
        let taskID = UUID(), runID = UUID(), projectID = UUID(), now = Date()
        try await conversations.saveConversation(.init(id: taskID, title: "Owned synthetic biology task", createdAt: now, updatedAt: now))
        try await runs.saveRun(.init(id: runID, conversationID: taskID, state: "executing", goal: "Contract", startedAt: now))
        _ = try await library.create(kind: .biology, title: "Owned", id: projectID) { directory, id in
            _ = try await store.createBound(id: id, title: "Owned")
            try BiologyOriginalBinding(projectID: id).write(to: directory)
        }
        try await authority.finishCreation(conversationID: taskID, projectID: projectID)
        let access = BiologyHostAccess(runs: runs, conversations: conversations, authority: authority,
            libraryRoot: libraryRoot, library: { library })
        let service = try BiologyService(store: store, authorize: { try await access.permit($0) })
        let bridge = BiologyToolBridge(service: service, contexts: BiologyExecutionContexts(),
            grant: { try await access.grant($0) }, registerCreatedProject: { _, _ in throw BiologyHostError.readOnly })
        let registry = ToolRunnerRegistry(); try await bridge.register(in: registry)
        let hooks = BiologyLibraryHooks(attachCreated: { _, _ in throw BiologyHostError.readOnly },
            lifecycle: { _, _, _ in throw BiologyHostError.readOnly })
        let boundary = BiologyToolCallBoundary(access: access, hooks: hooks, store: store, didMutate: { ids, name in
            if name != "biology.deleteProject" { try await access.synchronizeMetadata(ids, store: store) }
        })
        for name in BiologyHostServices.names {
            let original = try #require(registry.runner(named: name))
            // Test only the actual native store/authorization boundary here,
            // without changing the process-wide App/Linux routing instance.
            let isolated = AnyAgentTool(descriptor: original.descriptor, run: original.run,
                validateArguments: original.validateArguments,
                preflightSubmission: original.preflightSubmission, routing: ToolEnvironmentRouting())
            registry.register(boundary.wrap(isolated))
        }
        return Fixture(root: root, database: database, conversations: conversations, runs: runs,
            authority: authority, authorityRoot: authorityRoot, library: library, store: store,
            access: access, taskID: taskID, runID: runID, projectID: projectID, registry: registry, service: service)
    }
    @Test func savedToolAssetsAndResultsReachTheVisibleModelAndColdReopen() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let visible = BiologyWorkbenchModel(service: f.service, projectID: f.projectID)
        await visible.refresh()
        #expect(visible.project?.assets.isEmpty == true && visible.selected == nil)
        var changes = try await f.service.changes(f.projectID).makeAsyncIterator()
        _ = await changes.next() // The production stream's initial snapshot.
        let importer = try #require(f.registry.runner(named: "biology.import"))
        let bytes = Data(">tiny\nATGGCCATT\n".utf8)
        let imported = try await importer.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object([
            "projectID": .string(f.projectID.uuidString), "title": .string("Synthetic tiny FASTA"),
            "format": .string("fasta"), "base64": .string(bytes.base64EncodedString())])), context: f.context("biology.import"))
        #expect(imported.exitStatus == 0)
        let change = await changes.next()
        #expect(change != nil)
        await visible.refresh()
        let source = try #require(visible.selected)
        guard case .sequence(let records) = source.payload else { Issue.record("Saved FASTA has no native sequence payload"); return }
        #expect(records.first?.sequence == "ATGGCCATT")
        let analyze = try #require(f.registry.runner(named: "biology.analyze"))
        let analyzed = try await analyze.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object([
            "projectID": .string(f.projectID.uuidString), "assetID": .string(source.id.uuidString),
            "expectedRevision": .number(Double(source.revision)), "method": .string("sequence.translate")
        ])), context: f.context("biology.analyze"))
        #expect(analyzed.exitStatus == 0)
        let started = try #require(try await f.service.project(f.projectID).runs.last)
        let completed = try await f.service.wait(f.projectID, runID: started.id)
        #expect(completed.status == .succeeded && completed.result != nil)
        var derivedChanges = try await f.service.changes(f.projectID).makeAsyncIterator()
        _ = await derivedChanges.next()
        let derive = try #require(f.registry.runner(named: "biology.derive"))
        let derived = try await derive.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object([
            "projectID": .string(f.projectID.uuidString), "runID": .string(completed.id.uuidString),
            "expectedRevision": .number(Double(source.revision))])), context: f.context("biology.derive"))
        #expect(derived.exitStatus == 0)
        let derivedChange = await derivedChanges.next()
        #expect(derivedChange != nil)
        await visible.refresh()
        #expect(visible.project?.assets.count == 2 && visible.selectedID == source.id)
        #expect(visible.selectRun(completed.id))
        #expect(visible.selectedRunID == completed.id && visible.runSource?.id == source.id)
        let saved = try await f.store.load(f.projectID)
        let derivedAsset = try #require(saved.assets.first { $0.id != source.id })
        guard case .sequence(let protein) = derivedAsset.payload else { Issue.record("Derived protein has no native sequence"); return }
        #expect(protein.first?.sequence == "MAI")
        let coldStore = try BiologyProjectStore(root: f.store.root)
        let coldService = try BiologyService(store: coldStore, authorize: { try await f.access.permit($0) })
        let reopened = BiologyWorkbenchModel(service: coldService, projectID: f.projectID)
        await reopened.refresh()
        #expect(reopened.project?.assets.map(\.id) == saved.assets.map(\.id))
        #expect(reopened.project?.runs.map(\.id) == saved.runs.map(\.id))
        #expect(reopened.selectRun(completed.id) && reopened.run?.result == completed.result)
        reopened.selectedID = derivedAsset.id
        await reopened.refresh()
        #expect(reopened.selected?.id == derivedAsset.id)
    }

    @Test func microscopyRegionAnnotationPersistsReopensAndReachesAssistantRead() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        // Import a generic synthetic microscopy slide (ASCII PGM) via the real tool.
        let importer = try #require(f.registry.runner(named: "biology.import"))
        let pgm = "P2\n8 8\n255\n" + (0..<64).map { String($0 * 4) }.joined(separator: " ") + "\n"
        let imported = try await importer.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object([
            "projectID": .string(f.projectID.uuidString), "title": .string("Generic slide"),
            "format": .string("pgm"), "base64": .string(Data(pgm.utf8).base64EncodedString())])), context: f.context("biology.import"))
        #expect(imported.exitStatus == 0)
        let visible = BiologyWorkbenchModel(service: f.service, projectID: f.projectID)
        await visible.refresh()
        let image = try #require(visible.selected)
        guard case .microscopyImage = image.payload else { Issue.record("Imported slide is not a native microscopy image"); return }
        // Annotate the slide: persist a bounded region selection via the real select tool.
        let region: [Double] = [1, 2, 4, 3]
        let select = try #require(f.registry.runner(named: "biology.select"))
        let annotated = try await select.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object([
            "projectID": .string(f.projectID.uuidString), "assetID": .string(image.id.uuidString),
            "expectedRevision": .number(Double(image.revision)),
            "selection": .object(["channel": .number(0), "slice": .number(0), "frame": .number(0),
                                  "region": .array(region.map { .number($0) })])])), context: f.context("biology.select"))
        #expect(annotated.exitStatus == 0)
        // The shared project assistant reads the same persisted selection through biology.read.
        let reader = try #require(f.registry.runner(named: "biology.read"))
        let read = try await reader.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object([
            "projectID": .string(f.projectID.uuidString)])), context: f.context("biology.read"))
        #expect(read.exitStatus == 0)
        let payload = try #require(read.capturedOutput.flatMap { try? JSONDecoder().decode(BiologyJSON.self, from: Data($0.utf8)) })
        let active = try #require(payload["activeSelection"])
        guard case .object(let fields) = active else { Issue.record("Assistant read returned no persisted selection"); return }
        #expect(fields["region"]?.array?.compactMap { $0.number } == region)
        // Cold reopen: a fresh store/service over the same files sees the same annotation.
        let coldStore = try BiologyProjectStore(root: f.store.root)
        let coldService = try BiologyService(store: coldStore, authorize: { try await f.access.permit($0) })
        let reopened = BiologyWorkbenchModel(service: coldService, projectID: f.projectID)
        await reopened.refresh()
        #expect(reopened.selectedID == image.id)
        let reopenedSelection = try #require(reopened.project?.selections?[image.id.uuidString])
        #expect(reopenedSelection["region"]?.array?.compactMap { $0.number } == region)
    }

    @Test func readOnlyAssistantSummaryIndexesTeachingAnnotationsAndSafeFileExport() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let longTitle = "教学资料 / 惰性示例：对照组说明（用于长标题与安全文件名测试）"
        _ = try await f.service.rename(f.projectID, title: longTitle, expectedRevision: 1)
        try await f.access.synchronizeMetadata([f.projectID], store: f.store)
        let update = try #require(f.registry.runner(named: "biology.update"))
        let text = "惰性教学研究记录：仅用于只读检索与导出验证。"
        func notes(_ value: String, revision: Int) throws -> Data {
            try BiologyCoding.encode(BiologyJSON.object([
                "projectID": .string(f.projectID.uuidString), "operation": .string("project.notes"),
                "expectedRevision": .number(Double(revision)), "parameters": .object(["text": .string(value)])]))
        }
        let before = try await f.store.load(f.projectID)
        let result = try await update.execute(argumentsJSON: notes(text, revision: Int(before.revision)), context: f.context("biology.update"))
        #expect(result.exitStatus == 0)
        let saved = try await f.store.load(f.projectID)
        #expect(saved.notes == text)
        #expect(BiologyProjectSession.matchingReference(in: saved, query: longTitle).contains(where: { $0.kind == .notes }))
        #expect(BiologyProjectSession.matchingReference(in: saved, query: "教学研究记录").contains(where: { $0.kind == .notes }))
        // A genuinely read-only assistant task gets the one-call locating index
        // through the real registered bridge, and cannot mutate the original.
        let readerTask = UUID(), readerRun = UUID(), now = Date()
        try await f.conversations.saveConversation(.init(id: readerTask, title: "Read-only biology reader", createdAt: now, updatedAt: now))
        try await f.runs.saveRun(.init(id: readerRun, conversationID: readerTask, state: "executing", goal: "Read only", startedAt: now))
        try await f.authority.setUserSelectedWork(f.projectID, conversationID: readerTask, editable: false)
        var reader = f.context("biology.read", call: "reader-summary"); reader.conversationID = readerTask; reader.runID = readerRun
        let read = try #require(f.registry.runner(named: "biology.read"))
        let summary = try await read.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object([
            "projectID": .string(f.projectID.uuidString)])), context: reader)
        #expect(summary.exitStatus == 0)
        let payload = try #require(summary.capturedOutput.flatMap { try? JSONDecoder().decode(BiologyJSON.self, from: Data($0.utf8)) })
        let index = try #require(payload["referenceIndex"]?.object)
        #expect(index["notesPreview"]?.string?.contains("惰性教学研究记录") == true)
        var writer = reader
        writer.toolCallID = "reader-edit"
        writer.executionToolName = "biology.update"
        do {
            let denied = try await update.execute(argumentsJSON: notes("unexpected edit", revision: Int(saved.revision)), context: writer)
            #expect(denied.exitStatus != 0)
        } catch {}
        let reopened = try await f.store.load(f.projectID)
        #expect(reopened.notes == text && reopened.revision == saved.revision)
        let files = BiologyHostFiles(root: f.root.appendingPathComponent("OriginalFiles"), access: f.access)
        let context = BiologyFileContext(projectID: f.projectID, owner: nil)
        let bytes = Data(reopened.notes.utf8)
        let receipt = try await files.export(bytes, fileName: longTitle + ": " + String(repeating: "教学", count: 32) + ".txt", context: context)
        #expect(!receipt.fileName.contains("/") && !receipt.fileName.contains("\\") && !receipt.fileName.contains(":"))
        #expect(receipt.fileName.hasSuffix(".txt") && receipt.fileName.utf8.count <= 120)
        #expect(receipt.fileName.hasPrefix("教学资料 - 惰性示例"))
        let file = try await files.resolve(receipt.fileID, context: context)
        let actual = try await files.read(file, offset: 0, length: Int(receipt.byteCount), context: context)
        #expect(actual == bytes)
    }

    @Test func backgroundSelectionAndEditsKeepTheVisibleAssetAndRefuseStaleDraftSave() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let first = try await f.service.importAsset(f.projectID, title: "Draft source", format: "fasta", data: Data(">a\nATGGCCATT\n".utf8))
        let visible = BiologyWorkbenchModel(service: f.service, projectID: f.projectID)
        await visible.refresh()
        let editing = try #require(visible.selected) // Same immutable snapshot captured by the editor sheet.
        #expect(editing.id == first.id)
        guard case .sequence(var draft) = editing.payload else { Issue.record("Missing fixture sequence"); return }
        draft[0].sequence = "ATGAAA"
        let second = try await f.service.importAsset(f.projectID, title: "Background dataset", format: "fasta", data: Data(">b\nATGTTT\n".utf8))
        _ = try await f.service.select(f.projectID, assetID: second.id, selection: .object([:]), expectedAssetRevision: second.revision)
        await visible.refresh()
        #expect(visible.selectedID == first.id && visible.project?.assets.count == 2)
        guard case .sequence(var background) = editing.payload else { return }
        background[0].sequence = "ATGCCC"
        try await f.service.replacePayload(f.projectID, assetID: first.id, expectedAssetRevision: editing.revision, payload: .sequence(background))
        await visible.refresh()
        #expect(visible.selectedID == first.id && visible.selected?.revision != editing.revision)
        do {
            try await visible.savePayload(.sequence(draft), for: editing)
            Issue.record("An unsaved old-revision draft overwrote the newer original")
        } catch { }
        let saved = try await f.store.load(f.projectID)
        let keptAsset = try #require(saved.assets.first { $0.id == first.id })
        guard case .sequence(let kept) = keptAsset.payload else { Issue.record("Source disappeared"); return }
        #expect(kept[0].sequence == "ATGCCC" && draft[0].sequence == "ATGAAA")
        #expect(!visible.canUndo)
    }

    private func scientificProbeFixture(_ f:Fixture, failure:Bool? = nil) async throws
        -> (coordinator:EnvironmentExecutionCoordinator, transport:BiologyScientificJobs, context:ToolContext, environmentID:String) {
        let roots = EnvironmentRoots(rootURL: f.root.appendingPathComponent("ScienceEnvironments"))
        let environments = EnvironmentRegistry(roots: roots, baseRevision: "biology-science-routing-fixture")
        let workspaceID = FloeDigest.sha256Hex(Data(f.root.resolvingSymlinksInPath().standardizedFileURL.path.utf8))
        let record = try await environments.ensureSessionContainer(conversationID: f.taskID.uuidString,
            workspaceID: workspaceID, workspaceRootPath: f.root.path, executionBackend: .linuxVM)
        let coordinator = EnvironmentExecutionCoordinator(roots: roots, registry: environments)
        var original = f.context("biology.methods")
        original.environmentID = record.id
        original.environment = nil
        original.allowedToolNames = BiologyHostServices.names.union(["exec.shell"])
        original.frozenEffectiveCatalogNames = BiologyHostServices.names.union(["exec.shell"])
        let expected = original
        let registry = ToolRunnerRegistry()
        registry.register(AnyAgentTool(descriptor: .init(name: "exec.shell", parametersJSON: LocalShellTool.parametersJSON,
            riskLabels: [.executesLocalCode], isSideEffecting: true), run: { _, resolved in
                #expect(await coordinator.activeLeaseCount(environmentID: record.id) == 1)
                #expect(resolved.environment?.id == record.id && resolved.executionToolName == "exec.shell")
                #expect(resolved.runID == expected.runID && resolved.conversationID == expected.conversationID)
                #expect(resolved.toolCallID == expected.toolCallID && resolved.approvalGrantID == expected.approvalGrantID)
                #expect(resolved.allowedToolNames == expected.allowedToolNames && resolved.workspaceRootURL == expected.workspaceRootURL)
                #expect(resolved.environment?.variables["FLOE_EXECUTION_BACKEND"] == nil)
                if let failure {
                    if failure { resolved.cancellation.cancel(); throw CancellationError() }
                    throw BiologyError.unavailable("Synthetic downstream probe failure")
                }
                // Only the downstream scientific process is substituted. The
                // native resolver/lease/owner checks are real; no engine claim.
                let receipt = BiologyJSON.object(["protocol": .string("floe.biology.worker"), "version": .number(1),
                    "methods": .array([]), "engines": .object([:]), "unavailable": .object([:])])
                return .init(digesting: "BIOLOGY_RECEIPT " + (try BiologyCoding.encode(receipt)).base64EncodedString(), exitStatus: 0)
            }, routing: ToolEnvironmentRouting()))
        let jobs = BackgroundJobService(store: BackgroundJobStore(database: f.database), registry: registry)
        let transport = BiologyScientificJobs(jobs: jobs, registry: registry, environments: environments,
            contexts: BiologyExecutionContexts(), resolveEnvironment: { context in
                #expect(context.executionToolName == "biology.methods" && context.environment == nil)
                return try await coordinator.acquireSelectedTaskEnvironment(context)
            })
        return (coordinator, transport, original, record.id)
    }

    @Test func scientificProbeMaterializesSelectedContextAndReleasesItsLease() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let science = try await scientificProbeFixture(f)
        #expect(science.context.environment == nil)
        let result = try await science.transport.probe(context: science.context)
        #expect(result.environmentID == science.environmentID && result.methods.isEmpty)
        #expect(await science.coordinator.activeLeaseCount(environmentID: science.environmentID) == 0)
        #expect(await science.coordinator.fenceMigrationIfIdle(environmentID: science.environmentID))
        await science.coordinator.releaseMigrationFence(environmentID: science.environmentID)
    }

    @Test func scientificProbeThrowAndCancellationStillReleaseSelectedLease() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        for cancellation in [false, true] {
            let science = try await scientificProbeFixture(f, failure: cancellation)
            do {
                _ = try await science.transport.probe(context: science.context)
                Issue.record("The synthetic failed/cancelled probe unexpectedly succeeded")
            } catch { }
            #expect(await science.coordinator.activeLeaseCount(environmentID: science.environmentID) == 0)
            #expect(science.context.cancellation.isCancelled == cancellation)
        }
    }

    @Test func actualRegisteredFamilyReadsWritesAndRejectsStaleRevision() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        #expect(Set(f.registry.allDescriptors.map(\.name)) == BiologyHostServices.names)
        #expect(f.registry.allDescriptors.allSatisfy { $0.executionBoundary == .mainRunOnly })
        let read = try #require(f.registry.runner(named: "biology.read"))
        let before = try await read.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object(["projectID": .string(f.projectID.uuidString)])),
            context: f.context("biology.read"))
        #expect(before.exitStatus == 0 && before.capturedOutput?.contains("Owned") == true)
        let edit = try #require(f.registry.runner(named: "biology.edit"))
        let args = try BiologyCoding.encode(BiologyJSON.object(["projectID": .string(f.projectID.uuidString),
            "expectedRevision": .number(1), "notes": .string("persisted through real registered bridge")]))
        _ = try await edit.execute(argumentsJSON: args, context: f.context("biology.edit", call: "edit-a"))
        let saved = try await f.store.load(f.projectID)
        #expect(saved.notes == "persisted through real registered bridge")
        let projected = try await f.library.resolve(f.projectID).record
        #expect(projected.modifiedAt >= saved.modifiedAt)
        do { _ = try await edit.execute(argumentsJSON: args, context: f.context("biology.edit", call: "stale-b")); Issue.record("Stale revision wrote") } catch { }
        #expect(try await f.store.load(f.projectID) == saved)
    }
    @Test func actualBridgeRejectsTemporaryForeignEndedAndCancelledRuns() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let read = try #require(f.registry.runner(named: "biology.read"))
        let args = try BiologyCoding.encode(BiologyJSON.object(["projectID": .string(f.projectID.uuidString)]))
        var contexts = [f.context("biology.read"), f.context("biology.read"), f.context("biology.read")]
        contexts[0].temporaryReadOnly = true; contexts[1].conversationID = UUID(); contexts[2].cancellation.cancel()
        for context in contexts {
            do { _ = try await read.execute(argumentsJSON: args, context: context); Issue.record("Invalid run reached Biology original") } catch { }
        }
        try await f.runs.updateRunState(id: f.runID, state: "completed", endedAt: Date())
        do { _ = try await read.execute(argumentsJSON: args, context: f.context("biology.read")); Issue.record("Ended run read as current") } catch { }
        #expect(try await f.store.load(f.projectID).revision == 1)
    }
    @Test func writableSiblingDoesNotElevateAReadOnlyOriginal() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let sibling = UUID()
        _ = try await f.library.create(kind: .biology, title: "Read only", id: sibling) { directory, id in
            _ = try await f.store.createBound(id: id, title: "Read only")
            try BiologyOriginalBinding(projectID: id).write(to: directory)
        }
        let pool = try DatabasePool(path: f.authorityRoot.appendingPathComponent("access.sqlite").path)
        try await pool.write { db in try db.execute(sql: "INSERT INTO document_access(conversation_id,project_id,can_edit) VALUES (?,?,0)",
            arguments: [f.taskID.uuidString, sibling.uuidString]) }
        let grant = try await f.access.grant(f.context("biology.read"))
        #expect(grant.projects == [f.projectID, sibling] && !grant.readOnly)
        let read = try #require(f.registry.runner(named: "biology.read"))
        _ = try await read.execute(argumentsJSON: BiologyCoding.encode(BiologyJSON.object(["projectID": .string(sibling.uuidString)])), context: f.context("biology.read"))
        let edit = try #require(f.registry.runner(named: "biology.edit"))
        let args = try BiologyCoding.encode(BiologyJSON.object(["projectID": .string(sibling.uuidString), "expectedRevision": .number(1), "notes": .string("Must not write")]))
        do { _ = try await edit.execute(argumentsJSON: args, context: f.context("biology.edit")); Issue.record("Writable sibling elevated a read-only grant") } catch { }
        #expect(try await f.store.load(sibling).notes.isEmpty)
    }
    @Test func nativeConsoleSeamForwardsOnlyValidatedCurrentProjectRequests() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        actor Capture {
            var calls: [String] = []
            func record(_ id: String?) throws -> BiologyJSON {
                guard let id else { throw BiologyHostError.changed }; calls.append(id)
                return .object(["realHostCall": .string(id)])
            }
            func count() -> Int { calls.count }
        }
        let capture = Capture(), owner = BiologyExecutionOwner(taskID: f.taskID, hostRunID: f.runID)
        let session = BiologyToolSession(service: f.service, authorizedProjectIDs: [f.projectID], owner: owner,
            hostInvocation: { _, _, id in try await capture.record(id) })
        let args: BiologyJSON = .object(["projectID": .string(f.projectID.uuidString)])
        let result = try await session.invoke(name: "biology.read", arguments: args, requestID: "native-a")
        #expect(result["realHostCall"]?.string == "native-a")
        do { _ = try await session.invoke(name: "biology.read", arguments: .object(["projectID": .string(UUID().uuidString)]), requestID: "foreign"); Issue.record("Foreign target forwarded") } catch { }
        do { _ = try await session.invoke(name: "biology.read", arguments: args); Issue.record("Missing stable request ID forwarded") } catch { }
        do { _ = try await session.invoke(name: "biology.read", arguments: .object(["projectID": .string(f.projectID.uuidString), "invented": .bool(true)]), requestID: "invalid"); Issue.record("Invalid schema forwarded") } catch { }
        let cancelled = BiologyToolSession(service: f.service, authorizedProjectIDs: [f.projectID], owner: owner,
            isCancelled: { true }, hostInvocation: { _, _, id in try await capture.record(id) })
        do { _ = try await cancelled.invoke(name: "biology.read", arguments: args, requestID: "cancelled"); Issue.record("Cancelled console forwarded") } catch { }
        #expect(await capture.count() == 1)
    }

    @Test func coldScientificCandidatesDoNotClaimAnInstalledBackend() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let sequence = try BiologyImporter.parse(title: "Synthetic", format: "fasta", data: Data(">synthetic\nACGTACGT\n".utf8))
        let candidates = BiologyService.optionalScientificMethods(for: sequence)
        #expect(candidates.contains("seq.stats") && candidates.contains("seq.phylogeny"))
        #expect(!candidates.contains("micro.tile") && !candidates.contains("omics.cluster"))
        let configured = await f.service.capabilities(for: sequence)
        #expect(Set(configured.keys) == ["native.local"])
        #expect(configured["native.local"]?.contains("seq.stats") == false)
        let large = BiologyAsset(title: "Opaque image", payload: .externalDataset("tiff"), originalData: Data(), originalFormat: "tiff")
        #expect(BiologyService.optionalScientificMethods(for: large).contains("micro.tile"))
        #expect(!BiologyService.optionalScientificMethods(for: large).contains("seq.stats"))
    }

    @Test func taskBoundLargeFileKeepsSourceAndExplicitReauthorizationCreatesANewHandle() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let registry = EnvironmentRegistry(roots: .init(rootURL: f.root.appendingPathComponent("Environments")), baseRevision: "fixture-arm64")
        let ownerKey = FloeDigest.sha256Hex(Data(f.root.resolvingSymlinksInPath().standardizedFileURL.path.utf8))
        let selected = try await registry.ensureProjectContainer(workspaceID: ownerKey, workspaceRootPath: f.root.path, executionBackend: .linuxVM)
        var run = try #require(try await f.runs.run(id: f.runID))
        run.executionBinding = .init(conversationID: f.taskID,
            target: .init(environmentID: selected.id, backend: .linuxVM, operatingSystem: "linux", architecture: "arm64"))
        try await f.runs.saveRun(run)
        let access = BiologyHostAccess(runs: f.runs, conversations: f.conversations, authority: f.authority,
            environments: registry, libraryRoot: f.root.appendingPathComponent("Library"), library: { f.library })
        let files = BiologyHostFiles(root: f.root.appendingPathComponent("OriginalFiles"), access: access)
        let owner = BiologyExecutionOwner(taskID: f.taskID, hostRunID: f.runID)
        let source = f.root.appendingPathComponent("opaque-input.tiff")
        let bytes = Data(repeating: 0x37, count: BiologyImporter.maximumInputBytes + 257)
        try bytes.write(to: source)
        let native = try await files.register(trustedSourceURL: source, fileName: source.lastPathComponent,
            context: .init(projectID: f.projectID, owner: nil))
        #expect(native.environmentID == "native.local")
        let originalSHA = BiologyProjectStore.digest(bytes)
        let reference = try await files.reauthorize(native, to: .init(projectID: f.projectID, owner: owner))
        #expect(reference.id != native.id && reference.environmentID == selected.id)
        #expect(reference.sha256 == originalSHA && reference.byteCount == UInt64(bytes.count))
        #expect(try await files.resolve(native.id, context: .init(projectID: f.projectID, owner: nil)) == native)
        #expect(try Data(contentsOf: source) == bytes)
        let service = try BiologyService(store: f.store, fileAccess: files, authorize: { try await access.permit($0) })
        let asset = try await service.importFile(f.projectID, fileID: reference.id, title: "Task-bound opaque input", format: "tiff", owner: owner)
        #expect(asset.originalData.isEmpty && asset.fileReference == reference)
        let tail = try await files.read(reference, offset: reference.byteCount - 257, length: 257,
            context: .init(projectID: f.projectID, owner: owner))
        #expect(tail == Data(repeating: 0x37, count: 257))
        do {
            _ = try await files.read(native, offset: 0, length: 16, context: .init(projectID: f.projectID, owner: owner))
            Issue.record("Native-local reference silently became task-scoped")
        } catch { }
        var foreign = run; foreign.id = UUID(); foreign.conversationID = UUID()
        do {
            _ = try await files.resolve(reference.id, context: .init(projectID: f.projectID, owner: .init(taskID: foreign.conversationID, hostRunID: f.runID)))
            Issue.record("A mismatched task/run resolved the opaque file")
        } catch { }
    }

    #if DEBUG
    /// Holds only presentation-owned console cleanup. The assistant run, its
    /// database binding, the native project and the file leases stay real.
    private final class PausedConsoleClose: BiologyNativeRuntime {
        let entered = AsyncStream<Void>.makeStream()
        let resumeClose = AsyncStream<Void>.makeStream()
        private var firstClose = true
        func closeConsoleOwner(projectID: UUID) async {
            guard firstClose else { return }
            firstClose = false
            entered.continuation.finish()
            for await _ in resumeClose.stream { }
        }
        func consoleOwner(projectID: UUID) async throws -> BiologyExecutionOwner { throw BiologyHostError.missingRuntime }
        func authorizeTool(projectID: UUID, toolName: String, arguments: Data, requestID: String) async throws -> BiologyNativeAuthorization { throw BiologyHostError.missingRuntime }
        func authorizeScientificLaunch(projectID: UUID, assetID: UUID, assetRevision: UInt64) async throws -> BiologyNativeAuthorization { throw BiologyHostError.missingRuntime }
        func authorizeAnalysis(projectID: UUID, arguments: Data, requestID: String, source: BiologyNativeUIIntent.Source) async throws -> BiologyNativeAuthorization { throw BiologyHostError.missingRuntime }
    }

    @Test func reopeningDuringAssistantWorkRetiresOnlyTheOldPresentation() async throws {
        let app = try await appQualificationEnvironment()
        let appHost = try await app.biologyComposition.host()
        let gate = PausedConsoleClose()
        let host = try BiologyHostServices(environment: app, root: appHost.root, jobs: appHost.jobs,
            registry: ToolRunnerRegistry(), hooks: appHost.hooks, nativeRuntime: gate)
        let record = try await PersonalContentService.shared.create(kind: .biology, title: "QA-Biology-Reopen-" + UUID().uuidString.prefix(8))
        let library = try await PersonalContentService.shared.library()
        let directory = try await library.resolve(record.id).url
        let taskID = try await app.studioCoordinator.assistant(for: record)
        let runID = UUID()
        try await app.runStore.saveRun(.init(id: runID, conversationID: taskID, state: "executing",
            goal: "Save project notes", startedAt: Date()))
        var presentations: [BiologyProjectSession] = []
        func open() async throws -> BiologyProjectSession {
            try await BiologyProjectSession.open(id: record.id, directory: directory, host: host)
        }
        func cleanup() async throws {
            gate.resumeClose.continuation.finish()
            for session in presentations { await session.close() }
            try await app.runStore.updateRunState(id: runID, state: "completed", endedAt: Date())
            try await PersonalLibraryFileActions.delete(try await library.resolve(record.id).record, environment: app)
        }
        do {
            let first = Task { @MainActor in try await open() }
            let second = Task { @MainActor in try await open() }
            var conflicts = 0
            for result in await [first.result, second.result] {
                do { presentations.append(try result.get()) }
                catch BiologyHostError.alreadyOpen { conflicts += 1 }
            }
            #expect(conflicts == 1 && presentations.count == 1)
            let old = try #require(presentations.first)
            do {
                _ = try await PersonalLibraryFileActions.withBiologyLifecycle(projectID: record.id) { _, _, _ in true }
                Issue.record("An open original allowed exclusive file organization")
            } catch PersonalFileActionError.closeFirst { }

            let retiring = Task { @MainActor in await old.close() }
            for await _ in gate.entered.stream { }
            let started = AsyncStream<Void>.makeStream()
            let cancelled = Task { @MainActor in
                started.continuation.yield(())
                return try await open()
            }
            let replacement = Task { @MainActor in
                started.continuation.yield(())
                return try await open()
            }
            var entrants = started.stream.makeAsyncIterator()
            _ = await entrants.next()
            _ = await entrants.next()
            cancelled.cancel()
            // The shared assistant can still own a normal file read/write lease
            // and commit a new revision while the old presentation is draining.
            let leases = try await host.access.acquire([record.id])
            defer { for lease in leases { lease.release() } }
            try await host.service.saveNotes(record.id, text: "Background project notes", expectedRevision: old.project.revision)
            gate.resumeClose.continuation.finish()
            await retiring.value
            do {
                presentations.append(try await cancelled.value)
                Issue.record("A cancelled opener acquired the replacement presentation")
            } catch is CancellationError { }
            let current = try await replacement.value
            presentations.append(current)
            #expect(old !== current)
            await old.close()
            try await current.refreshFromHost()
            #expect(current.project.notes == "Background project notes")
            #expect(current.workbenchModel.project?.revision == current.project.revision)
            #expect(try await host.store.load(record.id) == current.project)
            #expect(try await app.studioCoordinator.assistant(for: record) == taskID)
            let run = try #require(try await app.runStore.run(id: runID))
            #expect(run.conversationID == taskID && run.endedAt == nil && run.state == "executing")
        } catch {
            try? await cleanup()
            throw error
        }
        try await cleanup()
    }

    @Test func assistantSelectReceiptLocatesVisibleWorkbenchAssetAndNotesPayload() async throws {
        let app = try await appQualificationEnvironment()
        let host = try await app.biologyComposition.host()
        let record = try await PersonalContentService.shared.create(kind: .biology,
            title: "QA-Biology-Locate-" + UUID().uuidString.prefix(8))
        let library = try await PersonalContentService.shared.library()
        let directory = try await library.resolve(record.id).url
        let taskID = try await app.studioCoordinator.assistant(for: record)
        let runID = UUID()
        try await app.runStore.saveRun(.init(id: runID, conversationID: taskID, state: "executing",
            goal: "Locate teaching reference", startedAt: Date()))
        let names = BiologyHostServices.names
        var context = ToolContext(runID: runID, toolCallID: "import-first", allowedToolNames: names,
            cancellation: CancellationToken(), conversationID: taskID, frozenEffectiveCatalogNames: names)
        func invoke(_ name: String, _ value: BiologyJSON) async throws -> ToolExecutionOutput {
            context.toolCallID = name + "-" + UUID().uuidString.lowercased()
            context.executionToolName = name
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
            return try await runner.execute(argumentsJSON: BiologyCoding.encode(value), context: context)
        }
        var openedSession: BiologyProjectSession?
        do {
            let importer = "biology.import"
            _ = try await invoke(importer, .object(["projectID": .string(record.id.uuidString),
                "title": .string("教学资料第一组"), "format": .string("fasta"),
                "base64": .string(Data(">第一组\nACGTACGT\n".utf8).base64EncodedString())]))
            _ = try await invoke(importer, .object(["projectID": .string(record.id.uuidString),
                "title": .string("教学资料第二组"), "format": .string("fasta"),
                "base64": .string(Data(">第二组\nTTTTAAAACCCC\n".utf8).base64EncodedString())]))
            let saved = try await host.store.load(record.id)
            let first = try #require(saved.assets.first(where: { $0.title == "教学资料第一组" }))
            let second = try #require(saved.assets.first(where: { $0.title == "教学资料第二组" }))
            let session = try await BiologyProjectSession.open(id: record.id, directory: directory, host: host)
            openedSession = session
            if session.workbenchModel.selectedID != first.id { session.workbenchModel.selectedID = first.id }
            try await session.prepareVisibleSelectionForAssistant()
            #expect(session.assistantContext?.assetID == first.id)
            #expect(try await host.store.load(record.id).activeAssetID == first.id)
            let hint = try await app.studioCoordinator.workRuntimeContext(conversationID: taskID, runID: runID,
                temporary: false, availableToolNames: ["biology.read"])
            #expect(hint?.contains(record.id.uuidString) == true && hint?.contains("biology.read") == true)
            #expect(hint?.contains("studio.edit") == false)
            // A real registered assistant biology.select call commits its atomic
            // receipt; refreshing the mounted session must locate that asset.
            let selected = try await invoke("biology.select", .object(["projectID": .string(record.id.uuidString),
                "assetID": .string(second.id.uuidString), "expectedRevision": .number(Double(second.revision)),
                "selection": .object(["record": .number(0), "start": .number(4), "end": .number(8)])]))
            #expect(selected.exitStatus == 0)
            try await session.refreshFromHost()
            #expect(session.workbenchModel.selectedID == second.id)
            #expect(session.workbenchModel.selectedRunID == nil)
            #expect(session.project.selections?[second.id.uuidString]?["start"]?.number == 4)
            #expect(session.project.selections?[second.id.uuidString]?["end"]?.number == 8)
            let cold = BiologyProjectSession.matchingReference(in: try await host.store.load(record.id), query: "第二组")
            #expect(cold.contains(where: { $0.assetID == second.id }))
            let payload = try await session.notePayload(projectID: record.id, assetID: second.id, runID: nil)
            #expect(payload.text.contains("教学资料第二组") && payload.text.contains("\"start\":4"))
            await session.close()
            try await app.runStore.updateRunState(id: runID, state: "completed", endedAt: Date())
            try await PersonalLibraryFileActions.delete(try await library.resolve(record.id).record, environment: app)
        } catch {
            if let openedSession { await openedSession.close() }
            try? await app.runStore.updateRunState(id: runID, state: "completed", endedAt: Date())
            if let current = try? await library.resolve(record.id) {
                try? await PersonalLibraryFileActions.delete(current.record, environment: app)
            }
            throw error
        }
    }

    @Test func actualAppNativeApprovalTokenAndPersonalTrashRestoreUseTheSameOriginal() async throws {
        let app = try await appQualificationEnvironment()
        let host = try await app.biologyComposition.host()
        let record = try await PersonalContentService.shared.create(kind: .biology, title: "QA-N02-Biology-" + UUID().uuidString.prefix(8))
        let library = try await PersonalContentService.shared.library()
        func retireFixture() async throws {
            await host.closeConsoleOwner(projectID: record.id)
            if let current = try? await library.resolve(record.id) {
                try await PersonalLibraryFileActions.delete(current.record, environment: app)
            }
        }
        do {
            guard let runtime = host.nativeRuntime else { throw BiologyHostError.missingRuntime }
            let owner = try await runtime.consoleOwner(projectID: record.id)
            let initial = try await host.store.load(record.id)
            let args = try BiologyCoding.encode(BiologyJSON.object(["projectID": .string(record.id.uuidString),
                "expectedRevision": .number(Double(initial.revision)), "notes": .string("Synthetic native approval and same-ID restore")]))
            let callID = "native-contract-" + UUID().uuidString.lowercased()
            let authorization = try await runtime.authorizeTool(projectID: record.id, toolName: "biology.edit", arguments: args, requestID: callID)
            let valid = await authorization.context.validatedRuntimeAuthority(binding: authorization.binding) == .valid
            #expect(valid)
            let durable = try #require(try await app.runStore.run(id: owner.hostRunID))
            #expect(durable.endedAt == nil && durable.executionBinding?.target.environmentID == authorization.context.environmentID)
            let grants = try await app.runStore.events(runID: owner.hostRunID).filter { $0.kind == .approval }
            #expect(grants.count == 1)
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: "biology.edit"))
            _ = try await runner.execute(argumentsJSON: args, context: authorization.context)
            let saved = try await host.store.load(record.id)
            #expect(saved.notes == "Synthetic native approval and same-ID restore")
            do {
                _ = try await runtime.authorizeTool(projectID: record.id, toolName: "biology.edit", arguments: args, requestID: callID)
                Issue.record("A native single-use request was approved twice")
            } catch { }
            await authorization.finish()
            let retired = await authorization.context.validatedRuntimeAuthority(binding: authorization.binding) != .valid
            #expect(retired)
            await host.closeConsoleOwner(projectID: record.id)
            #expect(try await app.runStore.run(id: owner.hostRunID)?.endedAt != nil)
            let originalBinding = try await library.resolve(record.id).url.appendingPathComponent("biology-binding.json")
            let bindingBytes = try Data(contentsOf: originalBinding)
            try await PersonalLibraryFileActions.delete(try await library.resolve(record.id).record, environment: app)
            #expect(try await host.store.deletedProjects().contains(where: { $0.projectID == record.id }))
            let entry = try #require(try await library.recentlyDeleted().first { $0.projectID == record.id })
            try await PersonalLibraryFileActions.restore(entry, environment: app)
            let restored = try await library.resolve(record.id)
            try BiologyOriginalBinding.verify(id: record.id, directory: restored.url)
            #expect(try Data(contentsOf: originalBinding) == bindingBytes)
            #expect(try await host.store.load(record.id).notes == saved.notes)
            #expect(restored.record.id == record.id)
            try await retireFixture()
        } catch {
            try? await retireFixture()
            throw error
        }
    }
    #endif
    @Test func actualRegisteredRenameAndSerializedMetadataKeepNativeTitleAndFolderIdentity() async throws {
        let f = try await fixture(); defer { try? FileManager.default.removeItem(at: f.root) }
        let original = try await f.library.resolve(f.projectID)
        let nativeRoot = f.root.appendingPathComponent("Projects")
        let runner = try #require(f.registry.runner(named: "biology.update"))
        let args: BiologyJSON = .object(["projectID": .string(f.projectID.uuidString), "operation": .string("project.rename"),
            "expectedRevision": .number(1), "parameters": .object(["title": .string("Renamed native project")])])
        _ = try await runner.execute(argumentsJSON: BiologyCoding.encode(args), context: f.context("biology.update"))
        let renamed = try await f.store.load(f.projectID)
        let projected = try await f.library.resolve(f.projectID)
        #expect(projected.record.title == renamed.title && renamed.title == "Renamed native project")
        #expect(projected.record.modifiedAt >= renamed.modifiedAt)
        #expect(projected.url == original.url && projected.record.id == f.projectID)
        let reopened = try BiologyProjectStore(root: nativeRoot)
        #expect(try await reopened.load(f.projectID) == renamed)
        // Exercise the same serializer used by native UI and the long-lived
        // job observer, with two queued projection requests after a real commit.
        _ = try await f.store.update(f.projectID, expectedRevision: renamed.revision) { $0.title = "Latest authoritative title" }
        async let a: Void = f.access.synchronizeMetadata([f.projectID], store: f.store)
        async let b: Void = f.access.synchronizeMetadata([f.projectID], store: f.store)
        _ = try await (a, b)
        #expect(try await f.library.resolve(f.projectID).record.title == "Latest authoritative title")
        #expect(try await f.library.resolve(f.projectID).url == original.url)
    }

}
#endif
