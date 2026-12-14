// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeCore
import FloeTools
import FloeWorkspace
import FloeGit
import FloeGameCore
import FloeGameIDEBridge
import FloeGameWorkspaceHost
import FloeGameBuildKit
#if canImport(UIKit)
import SwiftUI
import UIKit
import FloePersistence
import FloeModels
import FloeGameAppIntegration
import FloeGameExecutionBridge
import FloeGameProjectFlow
import FloeGameStarterKit
@testable import FloeApp
#endif

#if canImport(Darwin)
@Suite("Game workspace import integration")
struct GameWorkspaceImportIntegrationTests {
    #if canImport(UIKit)
    @Test("Reopening a conversation reads its current durable workspace owner")
    @MainActor func reopenedTaskUsesPersistedOwnerAfterReassignment() async throws {
        let environment = FloeAgentApp.liveEnvironment
        let conversation = UUID(), now = Date()
        let store = SQLiteWorkspaceStore(database: environment.database)
        try await environment.conversationStore.saveConversation(.init(id: conversation, title: "Workspace owner fixture", createdAt: now, updatedAt: now))
        let first = try await store.ensureWorkspace(conversationID: conversation, title: "First")
        let second = WorkspaceRecord(name: "Replacement", rootBookmark: Data(), kind: .privateTask,
                       internalRelativePath: "PrivateTasks/" + UUID().uuidString, createdAt: now, updatedAt: now)
        try await store.saveWorkspace(second)
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        try await center.openTaskWorkspace(conversationID: conversation)
        let previousRoot = try #require(center.currentRootURL)
        defer { try? FileManager.default.removeItem(at: previousRoot) }
        #expect(center.currentWorkspace?.id == first.id)
        try await store.assignConversation(workspaceID: second.id, conversationID: conversation)
        try await center.openTaskWorkspace(conversationID: conversation)
        let newRoot = try #require(center.currentRootURL)
        defer { try? FileManager.default.removeItem(at: newRoot) }
        #expect(center.currentWorkspace?.id == second.id)
        #expect(newRoot != previousRoot)
        #expect(center.workspaceID(for: conversation) == second.id)
        center.closeCurrentWorkspace()
        try await environment.conversationStore.deleteConversation(id: conversation)
        try await store.deleteWorkspace(id: first.id)
        try await store.deleteWorkspace(id: second.id)
    }

    @Test("Workspace-authored files can run without a game record and deleting the entry prevents another run")
    @MainActor func actualFilesDetermineWhetherTheChatHasARunnableGame() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let owner = UUID(), run = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: owner, title: "Disk game fixture", createdAt: now, updatedAt: now))
        let store = SQLiteWorkspaceStore(database: environment.database)
        let workspace = try await store.ensureWorkspace(conversationID: owner, title: "Disk game fixture")
        let lease = try await environment.workspaceCenter.acquireTaskRoot(workspace, conversationID: owner)
        defer { lease.release() }
        let registry = environment.gameWorkspaces
        let service = GameProjectToolService(environment: environment, registry: registry)
        var context = ToolContext(runID: run, toolCallID: "file-only", allowedToolNames: ["game.run", "game.list"],
                                  workspaceRootURL: lease.url, cancellation: CancellationToken(), conversationID: owner)
        context.executionToolName = "game.run"
        var historyRoot: URL?
        var failure: Error?
        do {
            try await environment.runStore.saveRun(.init(id: run, conversationID: owner, state: "executing", goal: "Run from files", startedAt: now))
            #expect(try await service.boundChatSession(context, conversationID: owner) == nil)
            #expect(!registry.hasSavedChatGame(conversationID: owner, workspaceID: workspace.id))
            let entry = lease.url.appendingPathComponent("index.html")
            let story = """
                <!doctype html><html><body><main></main><button>Walk on</button>
                <tw-storydata hidden name="Forest" startnode="1" creator="Twine" creator-version="2.8.1" ifid="8E7C4F3A-1D2B-4C5E-9F60-112233445566" format="SugarCube" format-version="2.37.3">
                <tw-passagedata pid="1" name="Start">Forest clearing</tw-passagedata>
                <tw-passagedata pid="2" name="End">Home</tw-passagedata></tw-storydata>
                <script>
                const passages = document.querySelectorAll('tw-passagedata');
                const main = document.querySelector('main');
                main.textContent = passages[0].textContent;
                document.querySelector('button').onclick = () => { main.textContent = passages[1].textContent; };
                </script></body></html>
                """
            try Data(story.utf8).write(to: entry)
            let discovered = try await service.resolve(context)
            historyRoot = discovered.support
            #expect(discovered.selection?.runSelection?.engine == .twine)
            let started = try await service.run(discovered, action: .run, context: context)
            #expect(started.receipt.runID != nil)
            _ = try await service.run(discovered, action: .stop, context: context)
            try FileManager.default.removeItem(at: entry)
            var listContext = context
            listContext.executionToolName = "game.list"
            let list = try #require(ToolRunnerRegistry.shared.runner(named: "game.list"))
            let output = try await list.execute(argumentsJSON: Data("{}".utf8), context: listContext)
            let json = try #require(JSONSerialization.jsonObject(with: Data(output.summary.utf8)) as? [String: Any])
            let works = try #require(json["works"] as? [[String: Any]])
            #expect(works.allSatisfy { $0["engine"] == nil })
            await #expect(throws: (any Error).self) { _ = try await service.run(discovered, action: .run, context: context) }
            #expect(!FileManager.default.fileExists(atPath: entry.path))
        } catch { failure = error }
        if let session = registry.session(projectID: workspace.id, owner: .conversation(conversationID: owner, workspaceID: workspace.id)) {
            _ = await registry.close(session)
        }
        try await environment.conversationStore.deleteConversation(id: owner)
        try await store.deleteWorkspace(id: workspace.id)
        if let historyRoot { try FileManager.default.removeItem(at: historyRoot) }
        try FileManager.default.removeItem(at: lease.url)
        if let failure { throw failure }
    }

    @Test("A relaunched ordinary chat runs its saved game and rejects a foreign root")
    @MainActor func ordinaryGameRunsAfterRegistryRecreation() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let conversation = UUID(), run = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: conversation, title: "Game reopen fixture", createdAt: now, updatedAt: now))
        let store = SQLiteWorkspaceStore(database: environment.database)
        let workspace = try await store.ensureWorkspace(conversationID: conversation, title: "Game reopen fixture")
        let lease = try await environment.workspaceCenter.acquireTaskRoot(workspace, conversationID: conversation)
        defer { lease.release() }
        let initial = GameWorkspaceRegistry(environment: environment)
        let relaunched = GameWorkspaceRegistry(environment: environment)
        let session = try await initial.openChatTaskGame(conversationID: conversation, title: workspace.name)
        let alternate = WorkspaceRecord(name: "Other game workspace", rootBookmark: Data(), kind: .privateTask,
                                        internalRelativePath: "PrivateTasks/" + UUID().uuidString, createdAt: now, updatedAt: now)
        try await store.saveWorkspace(alternate)
        var alternateRoot: URL?
        var runFailure: Error?
        do {
            try await environment.conversationStore.setArchived(id: conversation, archived: true)
            try await environment.runStore.saveRun(.init(id: run, conversationID: conversation, state: "executing", goal: "Reopen saved game", startedAt: now))
            try await initial.initializeStarter(for: .rpgMakerMV, session: session)
            #expect(session.key.projectID == workspace.id)
            _ = await initial.close(session)
            var context = ToolContext(runID: run, toolCallID: "cold-run", allowedToolNames: ["game.run"],
                                      workspaceRootURL: lease.url, cancellation: CancellationToken(), conversationID: conversation)
            context.executionToolName = "game.run"
            let service = GameProjectToolService(environment: environment, registry: relaunched)
            var foreign = context
            foreign.workspaceRootURL = lease.url.deletingLastPathComponent()
            await #expect(throws: (any Error).self) { _ = try await service.resolve(foreign, projectID: workspace.id) }
            let reopened = try await service.resolve(context, projectID: workspace.id)
            #expect(reopened.key == session.key)
            let started = try await service.run(reopened, action: .run, context: context)
            #expect(started.receipt.projectID == workspace.id)
            #expect(started.receipt.runID != nil)
            _ = try await service.run(reopened, action: .stop, context: context)

            // The IDE keeps its center while the user closes this game and opens a different folder.
            let visibleCenter = reopened.center
            try await visibleCenter.openAppOwnedWorkspace(id: alternate.id)
            alternateRoot = visibleCenter.currentRootURL
            #expect(reopened.project.currentPin == nil)
            let restored = try await service.resolve(context, projectID: workspace.id)
            #expect(restored.project.currentPin?.workspaceID == workspace.id)
            let restarted = try await service.run(restored, action: .run, context: context)
            #expect(restarted.receipt.runID != nil)
            #expect(visibleCenter.currentWorkspace?.id == alternate.id)
            _ = try await service.run(restored, action: .stop, context: context)
            visibleCenter.closeCurrentWorkspace()

        } catch {
            runFailure = error
        }
        _ = await initial.closeAll()
        _ = await relaunched.closeAll()
        try await environment.conversationStore.deleteConversation(id: conversation)
        try await store.deleteWorkspace(id: workspace.id)
        try await store.deleteWorkspace(id: alternate.id)
        if let alternateRoot { try FileManager.default.removeItem(at: alternateRoot) }
        try FileManager.default.removeItem(at: session.support)
        try FileManager.default.removeItem(at: lease.url)
        if let runFailure { throw runFailure }
    }

    @Test("Assistant game tools adopt IDE/workspace saves before read, edit, history and rollback")
    @MainActor func assistantToolsAdoptWorkspaceEditsAcrossMutations() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let owner = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: owner, title: "Game edit loop", createdAt: now, updatedAt: now))
        let store = SQLiteWorkspaceStore(database: environment.database)
        let workspace = try await store.ensureWorkspace(conversationID: owner, title: "Game edit loop")
        let lease = try await environment.workspaceCenter.acquireTaskRoot(workspace, conversationID: owner)
        defer { lease.release() }
        let registry = GameWorkspaceRegistry(environment: environment)
        let session = try await registry.openChatTaskGame(conversationID: owner, title: workspace.name)
        let service = GameProjectToolService(environment: environment, registry: registry)
        var failure: Error?
        do {
            let files = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: lease.url))
            try files.createFile("package.json", content: #"{"private":true,"dependencies":{"phaser":"3.90.0"}}"#)
            try files.createFile("index.html", content: "<!doctype html><html><body><script src=\"game.js\"></script></body></html>")
            try files.createFile("game.js", content: "console.log('v1');")

            let initial = try await service.summary(session)
            #expect(initial.engine == GameEngineID.phaser.rawValue)

            // The user saves in the IDE outside game.inspect; read/history/edit
            // must adopt that revision instead of throwing a false staleRevision.
            try files.writeFile("game.js", content: "console.log('v2');")
            let read = try await service.read(session, path: GameRelativePath("game.js"), offset: 0, limit: 1024)
            #expect(read.text == "console.log('v2');")
            #expect(read.revision != initial.revision)

            let history = try await service.history(session, limit: 16)
            #expect(history.revisions.first?.revision == read.revision)

            let edited = try await service.edit(session, arguments: GameEditArguments(
                projectID: session.key.projectID, expectedRevision: read.revision,
                operations: [.init(write: "game.js", text: "console.log('v3');")]))
            #expect(edited.previousRevision == read.revision)
            #expect(try String(contentsOf: lease.url.appendingPathComponent("game.js"), encoding: .utf8) == "console.log('v3');")

            // A later IDE save is restored through CAS rollback as a new head.
            try files.writeFile("game.js", content: "console.log('v4');")
            let current = try await service.history(session, limit: 16)
            let head = try #require(current.revisions.first?.revision)
            let rolledBack = try await service.rollback(session, arguments: GameRollbackArguments(
                projectID: session.key.projectID, expectedRevision: head,
                historicalRevision: edited.revision, paths: ["game.js"]))
            #expect(rolledBack.previousRevision == head)
            #expect(try String(contentsOf: lease.url.appendingPathComponent("game.js"), encoding: .utf8) == "console.log('v3');")

            // A malformed manifest records a recognition issue without
            // blocking ordinary source reads.
            try files.writeFile("package.json", content: "{broken")
            let stillReadable = try await service.read(session, path: GameRelativePath("game.js"), offset: 0, limit: 1024)
            #expect(stillReadable.text == "console.log('v3');")
            // Discovery may recover by returning diagnostics for the broken
            // root instead of throwing out the entire selection snapshot.
            let diagnostics = session.project.selectionSnapshot?.diagnostics ?? []
            #expect(session.project.recognitionIssue != nil || diagnostics.contains {
                ($0.source == .discovery || $0.source == .inspection) && !$0.message.isEmpty
            })
            #expect(stillReadable.revision != rolledBack.revision)
        } catch { failure = error }
        _ = await registry.close(session)
        try await environment.conversationStore.deleteConversation(id: owner)
        try await store.deleteWorkspace(id: workspace.id)
        try FileManager.default.removeItem(at: session.support)
        try FileManager.default.removeItem(at: lease.url)
        if let failure { throw failure }
    }

    @Test("A real Phaser source build publishes a verified run output that seals and resolves for the chat")
    @MainActor func gameBuildPublishesVerifiedSourceArchiveAsSealedRunOutput() async throws {
        let environment = FloeAgentApp.liveEnvironment
        let base = URL(fileURLWithPath: "/private/var/tmp", isDirectory: true)
            .appendingPathComponent("floe-game-build-output-" + UUID().uuidString, isDirectory: true)
        let root = base.appendingPathComponent("game", isDirectory: true)
        let support = base.appendingPathComponent("support", isDirectory: true)
        let artifactRoot = base.appendingPathComponent("artifacts", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let id = UUID(), workspaceID = UUID(), owner = GameProjectOwner.space(recordID: id)
        let files = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))
        try files.createFile("package.json", content: #"{"private":true,"dependencies":{"phaser":"3.90.0"}}"#)
        try files.createFile("index.html", content: "<!doctype html><html><body><canvas></canvas><script src=\"game.js\"></script></body></html>")
        try files.createFile("game.js", content: "window.gameReady = true;")
        let originalScript = try Data(contentsOf: root.appendingPathComponent("game.js"))

        let context = try GameProjectContext(projectID: id, owner: owner, rootURL: root, savedRevision: "initial")
        let pin = try GameIDEWorkspacePin(workspaceID: workspaceID, context: context)
        let tracker = GameWorkspaceRevisionTracker(binding: pin)
        let target = try ExistingGameWorkspaceTarget(binding: GameWorkingTreeBinding(workspaceID: workspaceID, context: context),
            service: files, revisions: tracker)
        let history = base.appendingPathComponent("history", isDirectory: true)
        let tree = try ExistingWorkspaceGameFiles(targets: [target], repositoryDirectory: history)
        let repository = try FileGameProjectRepository(directory: history, workingTree: tree)
        let project = try await repository.createProject(projectID: id, owner: owner, title: "Phaser export")
        let savedContext = try GameProjectContext(projectID: id, owner: owner, rootURL: root,
            savedRevision: project.revision, environmentID: nil)
        let contexts = try ExistingWorkspaceGameContexts(repository: repository, targets: [target])
        let catalog = try GameStarterCatalog.bundled()
        let scaffolder = GameStarterScaffolder(repository: repository, contexts: contexts, catalog: catalog,
            workRoot: base.appendingPathComponent("StarterJobs", isDirectory: true))
        let selection = try GameProjectSelectionCoordinator(scaffolder: scaffolder, contexts: contexts,
            store: FileGameProjectSelectionStore(directory: base.appendingPathComponent("Selection", isDirectory: true)))
        let snapshot = try await selection.refresh(project: project, context: savedContext)
        let runSelection = try snapshot.requireRunSelection()
        let buildSelection = try GameBuildProjectSelection(context: savedContext, engine: .phaser, gameRoot: runSelection.gameRoot)

        let execution = try GameWorkspaceExecutionSession(configuration: .init(
            projectID: id, owner: owner, rootURL: root, environmentID: nil, supportDirectory: support,
            contexts: contexts, repository: repository,
            currentContext: { savedContext },
            authority: { _ in throw GameWorkspaceRegistryError.runBindingMissing },
            shell: MainLocalShellRunner(shell: environment.localShellService, runs: environment.runStore),
            gitHub: nil))
        let outcome = try await execution.build(.init(engine: .phaser, selectedRouteIDs: ["phaser-source"],
            selection: buildSelection))
        #expect(outcome.ready)
        #expect(outcome.artifacts.map(\.name) == ["phaser-source.zip"])

        let runID = UUID(), conversationID = UUID(), callID = "call-build-1"
        let toolContext = ToolContext(runID: runID, toolCallID: callID,
            allowedToolNames: ["game.build"], workspaceRootURL: root,
            cancellation: CancellationToken(), conversationID: conversationID)
        let outputs = try GameBuildOutputPublisher.publish(
            artifacts: outcome.artifacts, buildID: outcome.record.buildID,
            supportDirectory: support, context: toolContext, artifactRoot: artifactRoot)
        #expect(outputs.count == 1)
        let receipt = try #require(outputs.first)
        #expect(receipt.displayName == "phaser-source.zip")
        #expect(receipt.producerTool == "game.build")
        guard case .verified(let snapshotURL) = RunOutputSnapshotStore.verify(receipt, artifactRoot: artifactRoot) else {
            Issue.record("Expected verified run output snapshot")
            return
        }
        let snapshotBytes = try Data(contentsOf: snapshotURL)
        #expect(snapshotBytes.count == receipt.byteCount)
        #expect(FloeDigest.sha256Hex(snapshotBytes) == receipt.sha256)
        #expect(snapshotBytes.prefix(4) == Data([0x50, 0x4B, 0x03, 0x04]))

        // The exact receipt passes the runtime's call seal and the chat's
        // inline-output ownership gate, and replay is idempotent.
        let sealed = RunOutputSnapshotStore.seal(drafts: outputs, runID: runID, taskID: conversationID,
            environmentID: nil, callID: callID, toolName: "game.build")
        guard case .sealed(let sealedOutputs) = sealed else {
            Issue.record("Expected runtime seal to accept game.build outputs")
            return
        }
        #expect(sealedOutputs == outputs)
        #expect(ChatInlineContentCatalog.accepts(receipt, runID: runID, taskID: conversationID,
            callID: callID, tool: "game.build"))
        if case .rejected = RunOutputSnapshotStore.seal(drafts: outputs, runID: runID, taskID: conversationID,
            environmentID: nil, callID: "other-call", toolName: "game.build") {} else {
            Issue.record("A foreign call ID must not seal the build output")
        }
        let replay = try GameBuildOutputPublisher.publish(
            artifacts: outcome.artifacts, buildID: outcome.record.buildID,
            supportDirectory: support, context: toolContext, artifactRoot: artifactRoot)
        #expect(replay == outputs)

        // Building never rewrites the working source; a tampered artifact or
        // escaping name is refused before any snapshot is advertised.
        #expect(try Data(contentsOf: root.appendingPathComponent("game.js")) == originalScript)
        let tampered = GameBuildArtifact(name: "phaser-source.zip", sha256: String(repeating: "0", count: 64),
            bytes: receipt.byteCount, sealed: nil)
        let tamperedContext = ToolContext(runID: UUID(), toolCallID: "call-build-tampered",
            workspaceRootURL: root, cancellation: CancellationToken(), conversationID: conversationID)
        await #expect(throws: (any Error).self) {
            _ = try GameBuildOutputPublisher.publish(artifacts: [tampered], buildID: outcome.record.buildID,
                supportDirectory: support, context: tamperedContext, artifactRoot: artifactRoot)
        }
        let escaping = GameBuildArtifact(name: "../escape.zip", sha256: receipt.sha256,
            bytes: receipt.byteCount, sealed: nil)
        await #expect(throws: (any Error).self) {
            _ = try GameBuildOutputPublisher.publish(artifacts: [escaping], buildID: outcome.record.buildID,
                supportDirectory: support, context: tamperedContext, artifactRoot: artifactRoot)
        }
        #expect(try await execution.close().isConfirmed)
        tracker.close()
    }
    #endif

    @Test("Workspace file edits are adopted by the game repository without changing Git metadata")
    func workspaceEditsBecomeTheGameRevision() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("floe-game-workspace-" + UUID().uuidString)
        let root = base.appendingPathComponent("game", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let git = LocalGitService.shared
        _ = try await git.initialize(at: root)
        let gitConfig = try Data(contentsOf: root.appendingPathComponent(".git/config"))
        let id = UUID(), workspaceID = UUID(), owner = GameProjectOwner.space(recordID: id)
        let context = try GameProjectContext(projectID: id, owner: owner, rootURL: root, savedRevision: "initial")
        let tracker = GameWorkspaceRevisionTracker(binding: try GameIDEWorkspacePin(workspaceID: workspaceID, context: context))
        let service = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))
        let target = try ExistingGameWorkspaceTarget(binding: GameWorkingTreeBinding(workspaceID: workspaceID, context: context), service: service, revisions: tracker)
        let history = base.appendingPathComponent("history")
        let tree = try ExistingWorkspaceGameFiles(targets: [target], repositoryDirectory: history)
        let repository = try FileGameProjectRepository(directory: history, workingTree: tree)
        let initial = try await repository.createProject(projectID: id, owner: owner, title: "Game")
        try service.createFile("script.js", content: "window.ready = true;")
        let updated = try await repository.open(id, owner: owner)
        #expect(updated.revision != initial.revision)
        #expect(updated.files.contains { $0.path.value == "script.js" })
        #expect(try await repository.read(id, owner: owner, revision: updated.revision,
                                          path: GameRelativePath("script.js")) == Data("window.ready = true;".utf8))
        #expect((try await git.snapshot(at: root)).changes.contains { $0.path == "script.js" })
        #expect(try Data(contentsOf: root.appendingPathComponent(".git/config")) == gitConfig)
    }

    @Test("Game folder imports through the real workspace transaction and remains recognizable")
    func gameImportThroughWorkspaceTransaction() async throws {
        let base = URL(fileURLWithPath: "/private/var/tmp", isDirectory: true)
            .appendingPathComponent("floe-game-transaction-" + UUID().uuidString)
        let source = base.appendingPathComponent("原始游戏", isDirectory: true)
        let root = base.appendingPathComponent("工作区", isDirectory: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("www/js"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: source.appendingPathComponent("www/data"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        for (path, content) in [("Game.exe", "windows"), ("package.json", "{}"),
                                ("www/index.html", "<html></html>"), ("www/js/rpg_core.js", "// MV"),
                                ("www/data/System.json", "{}")] {
            try Data(content.utf8).write(to: source.appendingPathComponent(path))
        }
        let large = source.appendingPathComponent("nw.dll")
        #expect(FileManager.default.createFile(atPath: large.path, contents: nil))
        let handle = try FileHandle(forWritingTo: large)
        try handle.truncate(atOffset: 190 * 1_024 * 1_024)
        try handle.close()

        let id = UUID(), workspaceID = UUID(), owner = GameProjectOwner.space(recordID: id)
        let context = try GameProjectContext(projectID: id, owner: owner, rootURL: root, savedRevision: "initial")
        let binding = try GameWorkingTreeBinding(workspaceID: workspaceID, context: context)
        let tracker = GameWorkspaceRevisionTracker(binding: try GameIDEWorkspacePin(workspaceID: workspaceID, context: context))
        let service = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))
        let target = try ExistingGameWorkspaceTarget(binding: binding, service: service, revisions: tracker)
        let repositoryDirectory = base.appendingPathComponent("repository", isDirectory: true)
        let workingTree = try ExistingWorkspaceGameFiles(targets: [target], repositoryDirectory: repositoryDirectory)
        let repository = try FileGameProjectRepository(directory: repositoryDirectory, workingTree: workingTree)
        let project = try await repository.createProject(projectID: id, owner: owner, title: "RPG")
        let originalStore = try GameArchiveOriginalStore(directory: base.appendingPathComponent("originals"))
        let result = try await GameProjectSourceImporter(originalStore: originalStore).importSource(
            source, into: project, repository: repository, workspace: base.appendingPathComponent("jobs"))
        #expect(result.project.files.first { $0.path.value == "nw.dll" }?.bytes == 190 * 1_024 * 1_024)
        #expect(result.preview.recognizedEngines.contains(.rpgMakerMV))
        #expect(try Data(contentsOf: root.appendingPathComponent("Game.exe")) == Data("windows".utf8))
        #expect(try FloeDigest.sha256Hex(ofFileAt: root.appendingPathComponent("nw.dll")) == FloeDigest.sha256Hex(ofFileAt: large))
        let inspection = try GameProjectInspector().inspect(rootURL: root.appendingPathComponent("www"))
        #expect(inspection.candidates.contains { $0.engine == .rpgMakerMV })
    }

    @Test("A replaced game root never reuses the earlier workspace snapshot")
    func replacedRootFailsClosed() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("floe-game-root-" + UUID().uuidString)
        let root = base.appendingPathComponent("game", isDirectory: true)
        let old = base.appendingPathComponent("old", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        try Data("original".utf8).write(to: root.appendingPathComponent("index.html"))
        let id = UUID(), workspaceID = UUID(), owner = GameProjectOwner.space(recordID: id)
        let context = try GameProjectContext(projectID: id, owner: owner, rootURL: root, savedRevision: "initial")
        let binding = try GameWorkingTreeBinding(workspaceID: workspaceID, context: context)
        let tracker = GameWorkspaceRevisionTracker(binding: try GameIDEWorkspacePin(workspaceID: workspaceID, context: context))
        let target = try ExistingGameWorkspaceTarget(binding: binding,
            service: WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root)), revisions: tracker)
        let tree = try ExistingWorkspaceGameFiles(targets: [target], repositoryDirectory: base.appendingPathComponent("history"))
        _ = try tree.snapshot(projectID: id, owner: owner, limits: GameRepositoryLimits())
        try FileManager.default.moveItem(at: root, to: old)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("replacement".utf8).write(to: root.appendingPathComponent("index.html"))
        #expect(throws: GameProjectError.rootUnavailable) {
            try tree.snapshot(projectID: id, owner: owner, limits: GameRepositoryLimits())
        }
        #expect(try Data(contentsOf: old.appendingPathComponent("index.html")) == Data("original".utf8))
    }
}
#endif

#if canImport(UIKit)
@Suite("Workspace code editor integration")
struct WorkspaceCodeEditorIntegrationTests {
    @MainActor
    private final class EditorFixture {
        var text = ""
        var selection = NSRange(location: 0, length: 0)
        var command = CodeEditorCommand()
    }

    @Test("Syntax highlighting mutates text storage without clearing native undo/redo")
    @MainActor func highlightingPreservesNativeUndoStack() throws {
        let fixture = EditorFixture()
        let languages: [CodeLanguage?] = [.python, nil]
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 640, height: 480))
        for language in languages {
            let editor = StructuredCodeTextView(
                text: Binding(get: { fixture.text }, set: { fixture.text = $0 }),
                selectedRange: Binding(get: { fixture.selection }, set: { fixture.selection = $0 }),
                language: language,
                command: Binding(get: { fixture.command }, set: { fixture.command = $0 }))
            let view = LineNumberTextView(frame: window.bounds)
            window.addSubview(view)
            let coordinator = editor.makeCoordinator()
            view.delegate = coordinator
            _ = view.becomeFirstResponder()
            let undo = try #require(view.undoManager)
            undo.removeAllActions()

            view.insertText("print('你好')")
            coordinator.textViewDidChange(view)
            #expect(fixture.text == "print('你好')")
            #expect(undo.canUndo, "Highlighting must not wipe the undo stack after a keystroke")
            undo.undo()
            #expect(view.text.isEmpty)
            coordinator.textViewDidChange(view)
            #expect(fixture.text.isEmpty)
            #expect(undo.canRedo)
            undo.redo()
            #expect(view.text == "print('你好')")
            view.resignFirstResponder()
            view.removeFromSuperview()
            fixture.text = ""
            fixture.selection = NSRange(location: 0, length: 0)
        }
    }

    @Test("Symbol navigation lands on declaration keywords and command revisions advance")
    func symbolsAndCommandsStayExact() throws {
        let swift = "🎮\n    public final class Player {}\n    extension Player {\n        func move() {}\n    }\n"
        let swiftSymbols = CodeLanguage.swift.symbols(in: swift)
        #expect(swiftSymbols.map { $0.label } == ["class Player", "extension Player", "func move"])
        let nsSwift = swift as NSString
        #expect(swiftSymbols.map { $0.offset } == [
            nsSwift.range(of: "class").location,
            nsSwift.range(of: "extension").location,
            nsSwift.range(of: "func").location
        ])
        let python = CodeLanguage.python.symbols(in: "🎮\n  async def load():\n      pass\nclass World:\n    pass\n")
        #expect(python.map { $0.label } == ["def load", "class World"])
        let js = CodeLanguage.javascript(displayName: "JavaScript").symbols(in: "export async function boot() {}\nclass Scene {}\n")
        #expect(js.map { $0.label } == ["function boot", "class Scene"])

        var command = CodeEditorCommand()
        command.send(.undo)
        command.send(.redo)
        command.send(.select(NSRange(location: 1, length: 2)))
        #expect(command.revision == 3)
        #expect(command.kind == .select(NSRange(location: 1, length: 2)))
    }

    @Test("IDE run/preview eligibility covers scripts and active HTML pages, never plain text or unsafe paths")
    func runPreviewEligibility() {
        #expect(WorkspaceIDEView.canRunOrPreviewActiveFile("src/main.py"))
        #expect(WorkspaceIDEView.canRunOrPreviewActiveFile("www/game.js"))
        #expect(WorkspaceIDEView.canRunOrPreviewActiveFile("网页/测试 页.HTML"))
        #expect(WorkspaceIDEView.canRunOrPreviewActiveFile("index.htm"))
        for path in ["", "notes.txt", "README.md", "../escape.py", "/abs/main.py", "a//b.py"] {
            #expect(!WorkspaceIDEView.canRunOrPreviewActiveFile(path), "Unexpected run action for \(path)")
        }
    }

    @Test("IDE clean-buffer refresh follows assistant writes but never drops an unsaved draft")
    @MainActor func cleanBufferReloadProtectsDrafts() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("floe-ide-clean-reload-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: root))
        try service.createFile("main.py", content: "print('v1')\n")
        let state = IDEWorkbenchState(files: service)
        let buffer = try #require(await state.nativeText.open("main.py"))
        #expect(buffer.text == "print('v1')\n")

        // An assistant write advances the disk revision while the clean buffer
        // still holds v1; the IDE's reload decision remounts it cleanly.
        try service.writeFile("main.py", content: "print('v2')\n")
        let baseline = WorkspaceIDEView.IDECleanBufferBaseline(
            path: "main.py", text: buffer.baselineText, sha256: buffer.baseSHA256)
        let current = try? service.editConflict(path: "main.py", base: baseline.text, draft: baseline.text)
        #expect(WorkspaceIDEView.shouldReloadCleanBuffer(
            baseline: baseline, current: current, stillClean: !buffer.isDirty))
        state.nativeText.close("main.py", force: true)
        await state.nativeText.open("main.py")
        let reloaded = try #require(state.nativeText.buffer("main.py"))
        #expect(reloaded.text == "print('v2')\n")
        #expect(!reloaded.isDirty)
        #expect(await state.saveAll())

        // Once the user has an unsaved draft, an external write is never
        // auto-reloaded over it; saving routes to conflict review instead.
        reloaded.text = "print('draft')\n"
        try service.writeFile("main.py", content: "print('v3')\n")
        let dirtyBaseline = WorkspaceIDEView.IDECleanBufferBaseline(
            path: "main.py", text: reloaded.baselineText, sha256: reloaded.baseSHA256)
        let dirtyCurrent = try? service.editConflict(path: "main.py", base: dirtyBaseline.text, draft: dirtyBaseline.text)
        #expect(!WorkspaceIDEView.shouldReloadCleanBuffer(
            baseline: dirtyBaseline, current: dirtyCurrent, stillClean: !reloaded.isDirty))
        #expect(!(await state.saveAll()))
        #expect(reloaded.text == "print('draft')\n")
        #expect(reloaded.conflict != nil)
        #expect(try String(contentsOf: root.appendingPathComponent("main.py"), encoding: .utf8) == "print('v3')\n")
        let recovered = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Recovered Edits").path)
        #expect(recovered.count == 1)
    }
}
#endif
