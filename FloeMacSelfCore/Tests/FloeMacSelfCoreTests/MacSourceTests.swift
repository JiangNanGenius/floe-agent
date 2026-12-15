// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import GRDB
import FloeAgentRuntime
import FloePersistence
import FloeTools
import FloeCore
import FloeModels
@testable import FloeMacSelfCore

@Suite("MacSource controls and ownership")
struct MacSourceTests {
    @Test func aNewInteractionExtendsAnAlreadySleepingScan() async throws {
        let pacer = MacSourceWorkPacer()
        pacer.interactive()
        let scan = Task { try await pacer.checkpoint(); return ContinuousClock.now }
        try await Task.sleep(for: .milliseconds(120))
        let interaction = ContinuousClock.now
        pacer.interactive()
        let resumed = try await scan.value
        #expect(interaction.duration(to: resumed) >= .milliseconds(225))
        pacer.interactive()
        let cancelled = Task { try await pacer.checkpoint() }
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func cancellationAndRevocationDuringInteractiveIndexing() async throws {
        let db = try DatabaseManager.inMemory()
        try await db.migrate()
        let conversations = SQLiteConversationStore(database: db)
        let owner = UUID()
        try await conversations.saveConversationWithCanonicalWorkspace(
            .init(id: owner, title: "Interactive", createdAt: Date(), updatedAt: Date()))
        try await conversations.appendMessage(.init(id: UUID(), conversationID: owner, role: "user",
                                                     content: "界面调度验证", createdAt: Date()))
        let library = MacSourceLibrary(database: db, memories: SQLiteIntelligenceStore(database: db))
        library.prioritizeInteraction()
        try await library.setOwner(owner, kind: .conversation, enabled: true)
        await library.waitForRefresh()
        #expect(try await library.state().indexed == 1)
        library.prioritizeInteraction()
        try await library.clear(rebuild: true)
        try await library.setOwner(owner, kind: .conversation, enabled: false)
        await library.waitForRefresh()
        let status = try await library.state()
        #expect(!status.running && !status.failed && status.indexed == 0)
        #expect(try await library.search("界面调度验证").isEmpty)
        await library.stop()
        try await db.close()
    }

    @Test func selectedOnlyAndRevocation() async throws {
        let db = try DatabaseManager.inMemory()
        try await db.migrate()
        let conversations = SQLiteConversationStore(database:db)
        let store = SQLiteIntelligenceStore(database:db)
        let a = UUID(), b = UUID(), other = UUID()
        for id in [a,b,other] {
            try await conversations.saveConversationWithCanonicalWorkspace(.init(id:id,title:"Task",createdAt:Date(),updatedAt:Date()))
            try await conversations.appendMessage(.init(id:UUID(),conversationID:id,role:"user",content:"南方海岸 雾灯 " + id.uuidString,createdAt:Date()))
        }
        try await db.writer { try $0.execute(sql:"UPDATE conversations SET purpose='notes' WHERE id=?",arguments:[other.uuidString]) }
        let library = MacSourceLibrary(database:db,memories:store)
        let (binding,adapter) = SelfCoreFixture.makeProviderBinding(scripts:[
            [.textDelta(.init(text:"[]")),.completed(.init(stopReason:.endTurn))]])
        try await library.start { binding }
        await library.waitForRefresh()
        #expect(try await library.search("雾灯").isEmpty)
        await #expect(throws:(any Error).self) { try await library.setOwner(other,kind:.conversation,enabled:true) }
        try await library.setOwner(a,kind:.conversation,enabled:true)
        await library.waitForRefresh()
        let result = try await library.search("雾灯")
        let first = try #require(result.first)
        #expect(result.count == 1 && first.conversationID == a)
        #expect(try await library.state().indexed == 1)
        #expect(adapter.requests.isEmpty)
        let scope = MacSourceScope(conversation:b,workspace:nil,all:false)
        #expect(try await library.search("雾灯",scope:scope,limit:10).isEmpty)
        await #expect(throws:(any Error).self) {
            _ = try await library.read(id:first.sourceID,revision:first.revision,scope:scope,offset:0,limit:10)
        }
        let read = MacSourceRead(sources:library,conversationID:b,workspaceID:nil)
        let request = MacSourceRead.Arguments(sourceID:first.sourceID,revision:first.revision,allSources:true)
        func context(_ origin:ToolApprovalOrigin?,temporary:Bool = false) -> ToolContext {
            ToolContext(runID:UUID(),approvalGrantID:UUID(),cancellation:CancellationToken(),conversationID:b,
                        temporaryReadOnly:temporary,approvalOrigin:origin)
        }
        for origin: ToolApprovalOrigin in [.policy("automatic"),.policy("child")] {
            await #expect(throws:(any Error).self) { _ = try await read.execute(request,context:context(origin)) }
        }
        for origin: ToolApprovalOrigin in [.humanCard,.policy("full-access")] {
            let excerpt = try await read.execute(request,context:context(origin))
            #expect(excerpt.summary.contains("雾灯"))
            await #expect(throws:(any Error).self) { _ = try await read.execute(request,context:context(origin,temporary:true)) }
        }
        try await library.setSummary(model:UUID())
        await library.waitForRefresh()
        #expect(adapter.requests.isEmpty)
        try await library.setSummary(model:binding.model.id)
        await library.waitForRefresh()
        #expect(adapter.requests.count == 1)
        try await library.pause(true)
        await library.stop()
        let restored = MacSourceLibrary(database:db,memories:store)
        #expect(try await restored.state().paused)
        #expect(try await restored.search("南方").first?.sourceID == first.sourceID)
        try await restored.setOwner(a,kind:.conversation,enabled:false)
        #expect(try await restored.search("雾灯").isEmpty)
        await #expect(throws:(any Error).self) { _ = try await restored.validate(first) }
        #expect(try await db.reader { db in try Int.fetchOne(db,sql:"SELECT COUNT(*) FROM global_memory_fts") == 0 })
        await restored.stop()
        try await db.close()
    }

    @Test func bookmarkAndIncrementalIndex() async throws {
        let db = try DatabaseManager.inMemory()
        try await db.migrate()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
        defer { try? FileManager.default.removeItem(at:root) }
        let project = UUID(), file = root.appendingPathComponent("试验.md")
        try "原始文字".write(to:file,atomically:true,encoding:.utf8)
        let bookmark = try root.bookmarkData(options:.withSecurityScope, includingResourceValuesForKeys:nil,relativeTo:nil)
        try await SQLiteWorkspaceStore(database:db).saveWorkspace(.init(id:project,name:"Project",rootBookmark:bookmark,kind:.project))
        let library = MacSourceLibrary(database:db,memories:SQLiteIntelligenceStore(database:db))
        try await library.setOwner(project,kind:.project,enabled:true)
        await library.waitForRefresh()
        let first = try #require(try await library.search("原始文字").first)
        #expect(first.workspaceID == project)
        try "新版本正文".write(to:file,atomically:true,encoding:.utf8)
        await #expect(throws:(any Error).self) { _ = try await library.validate(first) }
        await library.refresh(); await library.waitForRefresh()
        #expect(try await library.search("新版本正文").first?.excerpt.contains("新版本正文") == true)
        try FileManager.default.removeItem(at:file)
        await library.refresh(); await library.waitForRefresh()
        #expect(try await library.state().indexed == 0)
        try await library.clear(rebuild:false)
        #expect(try await library.state().paused)
        await library.stop()
        try await db.close()
    }

    @Test func diskRecoveryAndReviewedEvidence() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("fixture.sqlite")
        let owner = UUID()
        let sourceID: String
        let fact = "用户喜欢在海边散步"
        do {
            let db = try DatabaseManager(path: url)
            try await db.migrate()
            let conversations = SQLiteConversationStore(database: db)
            try await conversations.saveConversationWithCanonicalWorkspace(.init(id: owner, title: "Test", createdAt: Date(), updatedAt: Date()))
            try await conversations.appendMessage(.init(id: UUID(), conversationID: owner, role: "user", content: "我喜欢在海边散步", createdAt: Date()))
            let lib = MacSourceLibrary(database: db, memories: SQLiteIntelligenceStore(database: db))
            try await lib.setOwner(owner, kind: .conversation, enabled: true)
            await lib.waitForRefresh()
            sourceID = try #require(try await lib.search("海边").first?.sourceID)
            await lib.stop()
            try await db.close()
        }
        let db = try DatabaseManager(path: url)
        try await db.migrate()
        let store = SQLiteIntelligenceStore(database: db)
        let documents = SQLitePersonalizationStore(database: db)
        let library = MacSourceLibrary(database: db, memories: store)
        let answer = #"[{"content":"用户喜欢在海边散步","quote":"喜欢在海边散步","confidence":0.9,"importance":0.8,"stability":0.9,"sensitivity":"none"},{"content":"不可信内容","quote":"原文里没有的句子","confidence":1,"importance":1,"stability":1,"sensitivity":"none"}]"#
        let (binding, adapter) = SelfCoreFixture.makeProviderBinding(scripts: [
            [.textDelta(.init(text: answer)), .completed(.init(stopReason: .endTurn))]])
        try await library.start { binding }
        await library.waitForRefresh()
        #expect(try await library.search("海边").first?.sourceID == sourceID)
        #expect(adapter.requests.isEmpty)
        try await library.setSummary(model: binding.model.id)
        await library.waitForRefresh()
        #expect(adapter.requests.count == 1)
        let pending = try await documents.pendingReview().candidates
        #expect(pending.count == 1)
        let candidate = try #require(pending.first)
        #expect(candidate.candidate.scope == .task(owner) && candidate.candidate.content == fact)
        #expect(try await store.listMemories(.init(status: .active)).entries.isEmpty)
        try await documents.resolvePending(id: candidate.id, activate: true)
        #expect(try await store.memory(id: candidate.id)?.content == fact)
        try await library.forget(candidate.id)
        try await library.clear(rebuild: true)
        await library.waitForRefresh()
        #expect(try await library.search("海边").isEmpty)
        #expect(try await documents.pendingReview().candidates.isEmpty)
        #expect(adapter.requests.count == 1)
        await library.stop()
        try await db.close()
    }
}
