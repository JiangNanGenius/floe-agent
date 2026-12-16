// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeGameCore
import FloePersistence
import FloeTools
import FloeWorkspace
@testable import FloeApp

@MainActor @Suite(.serialized)
struct Studio19GameTests {
    private func invoke(_ name: String, _ args: [String: Any], context: ToolContext) async throws -> [String: Any] {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: args), context: context)
        return try #require(JSONSerialization.jsonObject(with: Data((output.capturedOutput ?? output.summary).utf8)) as? [String: Any])
    }

    @Test func assistantEditSurvivesPortableImportAndFirstLiveMount() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let registry = environment.gameWorkspaces
        let service = PersonalContentService.shared
        let library = try await service.library()
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = try await service.createGame(title: "Portable game " + UUID().uuidString)
        var records = [record]
        var conversation: UUID?
        func cleanup() async {
            for item in records {
                if let session = registry.session(record: item) { _ = await registry.close(session) }
            }
            if let conversation { try? await environment.conversationStore.deleteConversation(id: conversation) }
            for item in records {
                await registry.forgetOwnedWorkspace(projectID: item.id)
                _ = try? await library.softDelete(library.resolve(item.id).record)
            }
        }
        do {
            let session = try await registry.openSpaceGame(record: record)
            let files = try #require(session.center.fileService)
            try files.createFile("package.json", content: #"{"private":true,"dependencies":{"phaser":"3.90.0"}}"#)
            try files.createFile("index.html", content: #"<!doctype html><html><body><script src="game.js"></script></body></html>"#)
            let original = #"const caption = "起点";"#
            let edited = #"const caption = "终点";"#
            try files.createFile("game.js", content: original)
            try await session.project.refresh()
            let id = try await registry.assistantConversation(for: record)
            conversation = id
            let runID = UUID()
            try await environment.runStore.saveRun(.init(id: runID, conversationID: id, state: "executing",
                goal: "Game project round trip", startedAt: Date()))
            var context = ToolContext(runID: runID, toolCallID: "read-game", allowedToolNames: GameProjectToolService.names,
                cancellation: CancellationToken(), conversationID: id)
            context.frozenEffectiveCatalogNames = GameProjectToolService.names
            context.approvalGrantID = UUID()
            let page = try await invoke("game.read", ["projectID": record.id.uuidString, "path": "game.js"], context: context)
            #expect(page["text"] as? String == original)
            let revision = try #require(page["revision"] as? String)
            context.toolCallID = "edit-game"
            let change: [String: Any] = ["projectID": record.id.uuidString, "expectedRevision": revision,
                "operations": [["kind": "write", "path": "game.js", "text": edited]]]
            let receipt = try await invoke("game.edit", change, context: context)
            #expect(receipt["previousRevision"] as? String == revision)
            context.toolCallID = "stale-game"
            await #expect(throws: (any Error).self) { _ = try await invoke("game.edit", change, context: context) }

            let file = root.appendingPathComponent("Playable.floework")
            _ = try await PortableWorkOriginal.export(record, sourceID: record.id, target: file)
            let (copy, source) = try await PortableWorkOriginal.restore(file: file)
            records.append(copy)
            #expect(copy.id != record.id)
            #expect(source == record.id)
            let location = try await library.resolve(copy.id)
            let paths = try await SpaceGameOriginal.verifiedLocation(id: copy.id, directory: location.url)
            let script = paths.files.appendingPathComponent("game.js")
            #expect(try String(contentsOf: script, encoding: .utf8) == edited)
            let before = try await PortableWorkOriginal.revision(copy)
            let restored = try await registry.openSpaceGame(record: copy)
            #expect(restored.project.project.files.count == 3)
            #expect(try await PortableWorkOriginal.revision(copy) == before)
            let authority = try environment.studioCoordinator.access.get()
            #expect(try await authority.assistant(projectID: copy.id) == nil)
            try #require(restored.center.fileService).writeFile("game.js", content: original)
            try await restored.project.refresh()
            #expect(try await PortableWorkOriginal.revision(copy) != before)
            let reread = try await invoke("game.read", ["projectID": record.id.uuidString, "path": "game.js"], context: context)
            #expect(reread["text"] as? String == edited)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }

    @Test func firstMountRecoversLegacyHistoryOnlyWithoutOverwritingLocalEdits() async throws {
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let id = UUID(), input = root.appendingPathComponent("Source")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
        let bytes = Data("let lives = 3".utf8)
        try bytes.write(to: input.appendingPathComponent("scene.js"))
        try await SpaceGameOriginal.create(id: id, title: "Legacy", directory: root)
        let (paths, initial) = try await SpaceGameOriginal.read(id: id, directory: root)
        let repo = try FileGameProjectRepository(directory: paths.history)
        let saved = try await repo.importContents(from: input, into: id, owner: .space(recordID: id),
            expectedRevision: initial.revision)
        try await SpaceGameOriginal.materializeUnattachedProject(saved, paths: paths, repository: repo)
        let script = paths.files.appendingPathComponent("scene.js")
        #expect(try Data(contentsOf: script) == bytes)
        let local = Data("let lives = 7".utf8)
        try local.write(to: script)
        try await SpaceGameOriginal.materializeUnattachedProject(saved, paths: paths, repository: repo)
        #expect(try Data(contentsOf: script) == local)
    }
}
#endif
