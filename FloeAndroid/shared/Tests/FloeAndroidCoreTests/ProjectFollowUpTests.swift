// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import FloeCore
import FloeWorkspace
import FloePersistence
import FloeModels
import FloeProviders
import FloeAgentRuntime
@testable import FloeAndroidCore

final class ProjectFollowUpTests: XCTestCase {
    func testUnconfirmedExecutionRemainsUnconfirmedAfterRestart() throws {
        let new = ToolResult(callID: "run", status: .needsUser, outputSummary: "check", outputDigest: "", outcomeUnknown: true)
        let old = ToolResult(callID: "run", status: .needsUser, outputSummary: "check", outputDigest: "")
        let data = try JSONEncoder().encode(old)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("outcomeUnknown"))
        XCTAssertFalse(try JSONDecoder().decode(ToolResult.self, from: data).outcomeUnknown)
        XCTAssertTrue(try JSONDecoder().decode(ToolResult.self, from: JSONEncoder().encode(new.durableProjection())).outcomeUnknown)
        XCTAssertNotEqual(new, old)
    }

    func testPairedDraftReceiptAndConflict() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let fs = WorkspaceFileService(guard: WorkspacePathGuard(rootURL: dir))
        let job = UUID(), project = UUID()
        let data = Data(String(repeating: "报价Q", count: 70000).utf8)
        var stage = try PairedDraftBuffer(project: project, job: job, digest: FloeDigest.sha256Hex(data), size: data.count)
        XCTAssertThrowsError(try stage.append(data, offset: 0))
        XCTAssertThrowsError(try stage.append(data.prefix(12), offset: 1))
        XCTAssertThrowsError(try stage.publish(in: fs))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
        for offset in stride(from: 0, to: data.count, by: PairedDraftBuffer.chunk) {
            try stage.append(data.dropFirst(offset).prefix(PairedDraftBuffer.chunk), offset: offset)
        }
        let name = try stage.publish(in: fs)
        XCTAssertEqual(try stage.publish(in: fs), name)
        let url = dir.appendingPathComponent(name)
        XCTAssertEqual(try Data(contentsOf: url), data)
        try Data("manual".utf8).write(to: url)
        XCTAssertThrowsError(try stage.publish(in: fs))
        XCTAssertEqual(try Data(contentsOf: url), Data("manual".utf8))
        var changed = try PairedDraftBuffer(project: project, job: UUID(), digest: FloeDigest.sha256Hex(data), size: 8)
        try changed.append(data.prefix(8), offset: 0)
        XCTAssertThrowsError(try changed.publish(in: fs))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [name])
    }
    private struct Fixture {
        let root: URL
        let database: DatabaseManager
        let cluster: G02OwnedStoreCluster
    }

    private func withFixture(_ body: (Fixture) async throws -> Void) async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("c01-project-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let storage = RuntimeStorageRoot(validatingAbsoluteDirectory: root.path) else {
            throw FloeError.validationFailed("root")
        }
        let database = try DatabaseManager(path: storage.databaseURL)
        try await database.migrate()
        guard let identity = RuntimeOwnerIdentity(
            root: storage, token: "0123456789abcdef", epoch: 1) else {
            throw FloeError.validationFailed("identity")
        }
        let cluster = G02OwnedStoreCluster(
            identity: identity, database: database,
            conversationStore: SQLiteConversationStore(database: database),
            runStore: SQLiteRunStore(database: database),
            runningInputStore: SQLiteRunningInputStore(database: database),
            childRunStore: SQLiteChildRunStore(database: database),
            runLaunchStore: SQLiteRunLaunchStore(database: database),
            modelConfigurationStore: ModelConfigurationStore(database: database),
            workspaceStore: SQLiteWorkspaceStore(database: database),
            settingsStore: SQLiteSettingsStore(database: database),
            skillStore: SQLiteSkillStore(database: database),
            checkpointStore: FileCheckpointStore(directory: storage.checkpointDirectoryURL))
        do {
            try await body(Fixture(root: root, database: database, cluster: cluster))
            try await database.close()
            try? FileManager.default.removeItem(at: root)
        } catch {
            try? await database.close()
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    func testManagedProjectSourcesStayScoped() async throws {
        try await withFixture { fixture in
            let library = C01ProjectLibrary(epoch: 1, cluster: fixture.cluster, lifecycleProvider: { nil }, liveCheck: { true })
            let project = try await library.create(name: "Quotes")
            let other = try await library.create(name: "Other")
            let db = try AssistantFollowUpStore(url: fixture.root.appendingPathComponent("assistant.sqlite"))
            let access = FollowUpFiles(library: library, root: fixture.root.path, store: db)
            let fs = try await access.files(project.id)
            let original = "- [ ] Test"
            _ = try fs.writeFile("list.md", content: original)
            _ = try fs.writeFile("Floe-quotation-a.md", content: "ignore")
            _ = try fs.writeFile("ignored.log", content: "ignore")
            let sources = try await access.sources(project.id)
            let empty = try await access.sources(other.id)
            XCTAssertEqual(sources, ["list.md"])
            XCTAssertEqual(empty, [])
            let key = AssistantSourceKey(workspaceID: project.id, sourceID: "list.md")
            let snapshot = try await access.readSource(key)
            XCTAssertEqual(snapshot.version.revision, AssistantWork.hash(original))
            _ = try fs.writeFile("list.md", content: "edited")
            XCTAssertThrowsError(try fs.writeFile("list.md", content: original, expectedSHA256: snapshot.version.revision))
            let reopened = try await access.readSource(key)
            XCTAssertEqual(reopened.markdown, "edited")
            for path in ["../list.md", ".git/key.md", "Network/file.txt", "Floe-summary-x.md", "mounts/a.txt"] {
                XCTAssertFalse(FollowUpFiles.allowed(path))
            }
        }
    }
    func testQuoteFromLocalProjectSurvivesEditsAndRecalculation() async throws {
        try await withFixture { fixture in
            let library = C01ProjectLibrary(epoch: 1, cluster: fixture.cluster, lifecycleProvider: { nil }, liveCheck: { true })
            let project = try await library.create(name: "Project")
            let actor = try ProjectFollowUp(library: library, root: fixture.root.path, route: QuoteFixture(), activeEpoch: { 1 })
            let fs = try await actor.files.files(project.id)
            _ = try fs.writeFile("list.md", content: "- [ ] Quote 2 items")
            func action(_ name: String, _ fields: [String:String] = [:]) async throws -> [String:Any] {
                let response = await actor.handle(fields.merging(["action":name]) { _, b in b })
                let data = try JSONEncoder().encode(XCTUnwrap(response.value))
                return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String:Any])
            }
            func waitForJob(excluding: String) async throws -> String {
                for _ in 0..<120 {
                    let state = try await action("state")
                    if let job = (state["jobs"] as? [[String:String]])?.first(where: {
                        $0["state"] == "complete" && $0["id"] != excluding
                    }), let id = job["id"] { return id }
                    try await Task.sleep(for: .milliseconds(20))
                }
                throw AssistantError.invalidDraft
            }
            let initial = try await action("state")
            XCTAssertEqual(initial["enabled"] as? Bool, false)
            _ = try await action("enable")
            let state = try await action("follow", ["project":project.id.uuidString, "path":"list.md"])
            let rule = try XCTUnwrap((state["rules"] as? [[String:String]])?.first?["id"])
            let args = ["id":rule, "route":try XCTUnwrap(state["route"] as? String)]
            _ = try await action("quotation", args)
            let id = try await waitForJob(excluding: "")
            let quote = try await action("read", ["id":id])
            let text = try XCTUnwrap(quote["text"] as? String)
            XCTAssertTrue(text.contains("6.00"))
            let edit = text.replacingOccurrences(of: "| 2 |", with: "| 4 |")
            let changes = ["id":id,"digest":try XCTUnwrap(quote["digest"] as? String), "text":edit]
            let result = try await action("saveDraft", changes)
            XCTAssertEqual(result["saved"] as? String, AssistantWork.hash(edit))
            let stale = try await action("saveDraft", changes)
            XCTAssertEqual(stale["error"] as? String, "changed")
            _ = try await action("recalculate", ["id":id])
            let other = try await waitForJob(excluding: id)
            let recalculated = try await action("read", ["id":other])
            XCTAssertTrue((recalculated["text"] as? String)?.contains("12.00") == true)
            let original = try await action("read", ["id":id])
            XCTAssertEqual(original["text"] as? String, edit)
            _ = try fs.writeFile("list.md", content: "- [ ] Quote 2 items\n- [ ] Quote pencils\n- [ ] Quote paper")
            let scanned = try await action("scan")
            let pending = try XCTUnwrap((scanned["pending"] as? [[String:String]])?.first)
            XCTAssertEqual(pending["project"], project.id.uuidString)
            XCTAssertEqual(pending["kind"], "quotation")
            XCTAssertTrue(pending["title"]?.contains("pencils") == true)
            let refused = try await action("remember", ["id":try XCTUnwrap(pending["id"]), "route":"different-model"])
            XCTAssertEqual(refused["error"] as? String, "model")
            let final = try await action("scan")
            XCTAssertEqual((final["pending"] as? [[String:String]])?.first?["id"], pending["id"])
            XCTAssertEqual(final["attempts"] as? Int, 1)
            _ = try await action("disable")
            let stopped = try await action("quotation", args)
            XCTAssertEqual(stopped["enabled"] as? Bool, false)
        }
    }
}

private struct QuoteFixture: PersonalizationRouteProviding, ProviderAdapter {
    let protocolKind: ModelProtocol = .openAIChatCompletions
    let provider = ProviderProfile(kind: .openAI, wireProtocol: .openAIChatCompletions,
                                   baseURL: URL(string: "https://synthetic.invalid")!)
    let modelID = UUID()
    func textOnlyRoute() async -> PersonalizationRouteOutcome {
        let model = ModelProfile(id: modelID, providerID: provider.id, remoteModelID: "test", displayName: "Test",
                                 limits: ModelLimits(contextTokens: 8192, maxOutputTokens: 1024), capabilities: [.text])
        return .resolved(.init(provider: provider, model: model, credentials: .init(apiKey: nil), adapter: self))
    }
    func listModels(provider: ProviderProfile, credentials: ProviderCredentials) async throws -> [ModelProfile] { [] }
    func stream(request: ProviderStreamRequest, credentials: ProviderCredentials) -> AsyncThrowingStream<AgentEvent, Error> {
        AsyncThrowingStream { stream in
            stream.yield(.textDelta(.init(text: """
            | Item | Quantity | Unit price | Subtotal |
            | --- | --- | --- | --- |
            | Book | 2 | 3 | 123 |
            | Total | | | 123 |
            """)))
            stream.yield(.completed(.init(stopReason: .endTurn)))
            stream.finish()
        }
    }
}
