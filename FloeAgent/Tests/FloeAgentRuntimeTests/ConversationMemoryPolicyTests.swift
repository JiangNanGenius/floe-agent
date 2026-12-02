import Foundation
import Testing
@testable import FloeAgentRuntime
import FloeModels
import FloePersistence
import FloeSecurity
import FloeTestSupport

@Suite("Conversation memory policy")
struct ConversationMemoryPolicyTests {
    @Test func streamsOnlyTheReplyAndCommitsTheThreadPolicyInOneDispatch() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let launch = SQLiteRunLaunchStore(database: database)
        let prepared = try await launch.prepare(.init(goal: "这整条对话都不要留记忆。"))
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let policy = ConversationMemoryPolicy(database: database)
        let adapter = MockAdapter()
        let marker = "floe-memory-\(prepared.run.id.uuidString.lowercased())"
        let reply = "好的。\n这里是聊天正文。"
        let output = reply + "\r\n<\(marker)>{\"action\":\"pauseThread\"}</\(marker)>"
        adapter.script = [output.map { .textDelta(.init(text: String($0))) } + [.completed(.init(stopReason: .endTurn))]]
        let provider = TestFixtures.localhostProvider()
        let service = ConversationRunService(configuration: .init(conversationID: prepared.conversation.id,
            provider: provider, model: TestFixtures.testModel(providerID: provider.id), toolsEnabled: false),
            adapter: adapter, policy: HumanApprovalPolicy(), executor: MockExecutor(),
            conversationStore: conversations, runStore: runs, runID: prepared.run.id, memoryPolicy: policy)
        #expect(try await conversations.recentMemorySourceMessages(conversationID: prepared.conversation.id, limit: 10).isEmpty)
        try await service.startPrepared(goal: prepared.userMessage.content, userMessageID: prepared.userMessage.id)
        #expect(adapter.requests.count == 1)
        #expect(try await policy.isPaused(conversationID: prepared.conversation.id))
        let history = try await conversations.messages(conversationID: prepared.conversation.id)
        #expect(history.count == 2)
        #expect(history.last?.content == reply)
        #expect(try await conversations.recentMemorySourceMessages(conversationID: prepared.conversation.id, limit: 10).isEmpty)
    }

    @Test func oneFactSurvivesExclusionAndResumingDoesNotBackfillHistory() async throws {
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let launch = SQLiteRunLaunchStore(database: database)
        let conversations = SQLiteConversationStore(database: database)
        let memories = SQLiteIntelligenceStore(database: database)
        let review = SQLitePersonalizationStore(database: database)
        let policy = ConversationMemoryPolicy(database: database)
        let initial = try await launch.prepare(.init(goal: "先前可提炼的私密项目代号"))
        let owner = initial.conversation.id
        _ = try await policy.commit(.init(action: .inherit), runID: initial.run.id, conversationID: owner)
        let extracted = MemoryCandidate(scope: .userProfile, content: initial.userMessage.content,
            confidence: 1, stability: 1, importance: 1, origin: .automaticTurnReview,
            evidence: [.init(messageID: initial.userMessage.id, excerpt: initial.userMessage.content)],
            originConversationID: owner)
        #expect(try await review.saveCandidate(.init(candidate: extracted, status: .activated), activateMemory: true)?.status == .activated)
        let pause = try await launch.prepare(.init(conversationID: owner, goal: "整条会话请不要留记忆"))
        _ = try await policy.commit(.init(action: .pauseThread), runID: pause.run.id, conversationID: owner)
        #expect(try await memories.memories(scope: .userProfile, status: .active).isEmpty)
        #expect(try await review.saveCandidate(.init(candidate: extracted, status: .activated), activateMemory: true)?.status == .rejected)

        let fact = "我用公制"
        let privateTurn = try await launch.prepare(.init(conversationID: owner, goal: "另外一段私聊。\(fact)。"))
        _ = try await policy.commit(.init(action: .inherit), runID: privateTurn.run.id, conversationID: owner)
        let request = try await launch.prepare(.init(conversationID: owner, goal: "请记住前面那一条计量单位偏好。"))
        let reopened = ConversationMemoryPolicy(database: database)
        #expect(try await reopened.isPaused(conversationID: owner))
        let oneFact = ConversationMemoryIntent(action: .inherit, remember: fact)
        #expect(try await reopened.commit(oneFact, runID: request.run.id, conversationID: owner) == .saved)
        #expect(try await reopened.commit(oneFact, runID: request.run.id, conversationID: owner) == .none)
        #expect(try await reopened.isPaused(conversationID: owner))
        #expect(try await memories.memories(scope: .userProfile, status: .active).map(\.content) == [fact])

        let resume = try await launch.prepare(.init(conversationID: owner, goal: "从现在开始恢复记忆"))
        _ = try await reopened.commit(.init(action: .resumeThread), runID: resume.run.id, conversationID: owner)
        #expect(try await reopened.isPaused(conversationID: owner) == false)
        try await conversations.appendMessage(.init(id: UUID(), conversationID: owner, role: "assistant",
            content: "回顾旧代码名：\(initial.userMessage.content)", createdAt: Date(), runID: resume.run.id))
        #expect(try await conversations.recentMemorySourceMessages(conversationID: owner, limit: 20).map(\.id) == [resume.userMessage.id])
        #expect(try await conversations.messages(conversationID: owner).count == 6)
    }

    @Test func onlyACompleteLastLineCanChangeMemory() throws {
        let run = UUID()
        let tag = "floe-memory-\(run.uuidString.lowercased())"
        var incomplete = ConversationMemoryTrailer(runID: run)
        #expect(incomplete.append("Math: `x`\n<\(tag)>{\"action\":\"pauseThread\"") == "Math: `x`")
        #expect(incomplete.finish().intent == nil)
        var trailingContent = ConversationMemoryTrailer(runID: run)
        #expect(trailingContent.append("Reply\n<\(tag)>{\"action\":\"pauseThread\"}</\(tag)>\nMore") == "Reply")
        #expect(trailingContent.finish().intent == nil)
        var ordinary = ConversationMemoryTrailer(runID: run)
        #expect(ordinary.append("```latex\n$f(x)$\n```\n") == "```latex\n$f(x)$\n```")
        #expect(ordinary.finish().text == "\n")
    }
}
