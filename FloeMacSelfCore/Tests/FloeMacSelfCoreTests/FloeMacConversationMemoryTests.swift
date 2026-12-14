// SPDX-License-Identifier: MPL-2.0
//
// Uses the existing SelfCoreTestSupport synthetic fixtures only; every
// database and workspace lives in a fresh 0700 temporary directory.

import Foundation
import Testing
import GRDB
import FloeCore
import FloeModels
import FloeProviders
import FloeTools
import FloeSecurity
import FloePersistence
import FloeAgentRuntime
@testable import FloeMacSelfCore

@Suite("Mac ordinary conversation memory policy")
struct FloeMacConversationMemoryTests {
    private struct NoticePayload: Decodable {
        let message: String
    }

    private func trailer(_ runID: UUID, _ json: String) -> String {
        let tag = "floe-memory-\(runID.uuidString.lowercased())"
        return "<\(tag)>\(json)</\(tag)>"
    }

    private func replyScript(_ text: String, runID: UUID, intent: String) -> [AgentEvent] {
        [
            .textDelta(.init(text: text + "\n" + trailer(runID, intent))),
            .completed(.init(stopReason: .endTurn)),
        ]
    }

    private func systemText(_ request: ProviderStreamRequest?) -> String {
        guard let request else { return "" }
        return request.effectiveMessages
            .filter { $0.role == "system" }
            .flatMap(\.content)
            .compactMap { part -> String? in
                if case .text(let text) = part { return text }
                return nil
            }
            .joined(separator: "\n")
    }

    private func noticeMessages(_ handle: FloeMacSelfSessionHandle) async throws -> [String] {
        let events = try await handle.durableEvents(limit: 200)
        return events.filter { $0.kind == .notice }.compactMap { event in
            (try? JSONDecoder().decode(NoticePayload.self, from: Data(event.payloadJSON.utf8)))?.message
        }
    }

    private func withDatabase<T>(
        _ fixture: SelfCoreFixture,
        _ body: (DatabaseManager) async throws -> T
    ) async throws -> T {
        let database = try DatabaseManager(path: fixture.databaseURL)
        do {
            let value = try await body(database)
            try await database.close()
            return value
        } catch {
            try? await database.close()
            throw error
        }
    }

    private func memoryCapture(_ runID: UUID, in fixture: SelfCoreFixture) async throws -> String? {
        try await withDatabase(fixture) { database in
            try await database.reader { db in
                try String.fetchOne(
                    db, sql: "SELECT memory_capture FROM runs WHERE id=?",
                    arguments: [runID.uuidString]
                )
            }
        }
    }

    private func memorySourceIDs(
        _ conversationID: UUID, in fixture: SelfCoreFixture
    ) async throws -> [UUID] {
        try await withDatabase(fixture) { database in
            try await SQLiteConversationStore(database: database)
                .recentMemorySourceMessages(conversationID: conversationID, limit: 50)
                .map(\.id)
        }
    }

    private func activeUserMemories(in fixture: SelfCoreFixture) async throws -> [MemoryEntry] {
        try await withDatabase(fixture) { database in
            try await SQLiteIntelligenceStore(database: database)
                .memories(scope: .userProfile, status: .active)
        }
    }

    private func isMemoryPaused(_ conversationID: UUID, in fixture: SelfCoreFixture) async throws -> Bool {
        try await withDatabase(fixture) { database in
            try await ConversationMemoryPolicy(database: database).isPaused(conversationID: conversationID)
        }
    }

    @Test("Ordinary chat shares pause, skip, explicit fact, rejection and resume without backfill")
    func ordinaryChatCommitsSharedMemoryIntents() async throws {
        try await withSelfCoreFixture { fixture in
            let conversationID = UUID()
            let turn1 = UUID()
            let turn2 = UUID()
            let turn3 = UUID()
            let turn4 = UUID()
            let turn5 = UUID()
            let turn6 = UUID()
            let turn7 = UUID()
            let turn8 = UUID()
            let fact = "我用公制"
            let (provider, adapter) = fixture.makeProvider(
                scripts: [
                    replyScript("好的。", runID: turn1, intent: #"{"action":"inherit"}"#),
                    replyScript("这轮不记。", runID: turn2, intent: #"{"action":"skipTurn"}"#),
                    replyScript("已暂停整条对话。", runID: turn3, intent: #"{"action":"pauseThread"}"#),
                    replyScript("继续聊天。", runID: turn4, intent: #"{"action":"inherit"}"#),
                    replyScript("已记住这一项。", runID: turn5,
                                intent: #"{"action":"inherit","remember":"\#(fact)"}"#),
                    replyScript("无法保存那一项。", runID: turn6,
                                intent: #"{"action":"inherit","remember":"我喜欢滑雪"}"#),
                    replyScript("已恢复记忆。", runID: turn7, intent: #"{"action":"resumeThread"}"#),
                    replyScript("本轮只保留用户原话。", runID: turn8, intent: #"{"action":"inherit"}"#),
                ],
                capabilities: [.text]
            )
            func send(_ runID: UUID, _ goal: String, new: Bool = false) async throws -> FloeMacSelfSessionHandle {
                let request = FloeMacSelfSessionRequest(
                    conversationID: new ? nil : conversationID,
                    newConversationID: new ? conversationID : nil,
                    conversationTitle: "Memory chat",
                    goal: goal,
                    mode: .chat,
                    runID: runID,
                    chatFastMode: true
                )
                let handle = try await fixture.runtime.startSession(request, provider: provider)
                let receipt = await handle.waitForTerminal(timeout: 15)
                #expect(receipt?.confirmed == true)
                return handle
            }

            let first = try await send(turn1, "我们先聊一个项目代号 Orion。", new: true)
            let firstSystem = systemText(adapter.requests.first)
            #expect(firstSystem.contains("Durable memory for this thread is enabled."))
            #expect(firstSystem.contains("<floe-memory-\(turn1.uuidString.lowercased())>"))
            let firstMessages = try await first.durableMessages()
            #expect(firstMessages.last?.content == "好的。")
            let firstID = try #require(firstMessages.first?.id)
            let firstReplyID = try #require(firstMessages.last?.id)
            let firstSources = try await memorySourceIDs(conversationID, in: fixture)
            #expect(firstSources == [firstID, firstReplyID])
            #expect(try await memoryCapture(turn1, in: fixture) == "eligible")
            _ = try await first.close()

            let second = try await send(turn2, "这一轮只是随口聊聊，别记下来。")
            let secondMessages = try await second.durableMessages()
            #expect(secondMessages.last?.content == "这轮不记。")
            let secondSources = try await memorySourceIDs(conversationID, in: fixture)
            #expect(secondSources == [firstID, firstReplyID])
            #expect(try await memoryCapture(turn2, in: fixture) == "excluded")
            _ = try await second.close()

            let third = try await send(turn3, "这整条对话都不要留记忆。")
            #expect(try await isMemoryPaused(conversationID, in: fixture))
            let pausedSources = try await memorySourceIDs(conversationID, in: fixture)
            #expect(pausedSources.isEmpty)
            _ = try await third.close()

            let fourth = try await send(turn4, "另外一段私聊。\(fact)。")
            #expect(try await activeUserMemories(in: fixture).isEmpty)
            _ = try await fourth.close()

            let fifth = try await send(turn5, "请记住前面那一条计量单位偏好：\(fact)。")
            #expect(try await noticeMessages(fifth) == ["conversationMemorySaved"])
            let saved = try await activeUserMemories(in: fixture)
            #expect(saved.map(\.content) == [fact])
            #expect(saved.first?.sourceKind == .explicitUserRequest)
            #expect(saved.first?.originConversationID == conversationID)
            #expect(try await isMemoryPaused(conversationID, in: fixture))
            _ = try await fifth.close()

            let sixth = try await send(turn6, "再记一条：我喜欢登山。")
            #expect(try await noticeMessages(sixth) == ["conversationMemoryNotSaved"])
            let afterRejected = try await activeUserMemories(in: fixture)
            #expect(afterRejected.map(\.content) == [fact])
            _ = try await sixth.close()

            let seventh = try await send(turn7, "从现在开始恢复记忆。")
            #expect(try await isMemoryPaused(conversationID, in: fixture) == false)
            let resumedSources = try await memorySourceIDs(conversationID, in: fixture)
            let seventhMessages = try await seventh.durableMessages()
            #expect(resumedSources == seventhMessages.filter { $0.role == "user" }.map(\.id))
            _ = try await seventh.close()

            let eighth = try await send(turn8, "继续聊。")
            let eighthMessages = try await eighth.durableMessages()
            let afterResumeSources = try await memorySourceIDs(conversationID, in: fixture)
            #expect(afterResumeSources.last == eighthMessages.first?.id)
            #expect(!afterResumeSources.contains(eighthMessages.last?.id ?? UUID()))
            #expect(try await memoryCapture(turn8, in: fixture) == "userOnly")
            let fullTranscript = try await fixture.runtime.conversationTranscript(conversationID: conversationID)
            #expect(fullTranscript.count == 16)
            #expect(adapter.requests.count == 8)
            _ = try await eighth.close()
        }
    }

    @Test("Ordinary tool ceiling removes memory.remember and paused mutations before dispatch")
    func memoryToolCeilingBlocksBypass() async throws {
        try await withSelfCoreFixture { fixture in
            let workspaceID = try await fixture.createWorkspace(named: "Memory tools")
            let descriptors = [
                ToolCatalog.Descriptor(tool: MemoryRememberTool.self),
                ToolCatalog.Descriptor(tool: MemoryUpdateTool.self),
                ToolCatalog.Descriptor(tool: MemoryBatchApplyTool.self),
                ToolCatalog.Descriptor(tool: MemoryRecallTool.self),
            ]
            let allowed: Set<String> = [
                MemoryRememberTool.name, "memory.update", "memory.batchApply", MemoryRecallTool.name,
            ]
            let executor = RecordingToolExecutor(descriptors: descriptors)
            let binding = FloeMacSelfToolBinding(
                executor: executor,
                policy: HumanApprovalPolicy(),
                gate: try CatastrophicActionGate.withBundledPatterns(),
                boundary: FloeMacSelfTaskBoundary(
                    workspaceID: workspaceID, workspaceRootURL: fixture.workspaceRoot
                ),
                allowedToolNames: allowed,
                hostGate: fixture.makeHostGate(workspaceID: workspaceID, allowedToolNames: allowed)
            )
            let conversationID = UUID()
            let run1 = UUID()
            let run2 = UUID()
            let run3 = UUID()
            let (provider, adapter) = fixture.makeProvider(scripts: [
                replyScript("未调用记忆写入工具。", runID: run1, intent: #"{"action":"inherit"}"#),
                replyScript("已暂停。", runID: run2, intent: #"{"action":"pauseThread"}"#),
                replyScript("暂停中只记一项。", runID: run3,
                            intent: #"{"action":"inherit","remember":"我用公制"}"#),
            ])

            func start(_ runID: UUID, _ goal: String, new: Bool) async throws -> FloeMacSelfSessionHandle {
                let handle = try await fixture.runtime.startSession(
                    FloeMacSelfSessionRequest(
                        conversationID: new ? nil : conversationID,
                        newConversationID: new ? conversationID : nil,
                        workspaceID: workspaceID,
                        conversationTitle: "Tool memory",
                        goal: goal,
                        mode: .chat,
                        runID: runID,
                        chatFastMode: false
                    ),
                    provider: provider,
                    tools: binding
                )
                #expect(await handle.waitForTerminal(timeout: 15)?.confirmed == true)
                return handle
            }

            let first = try await start(run1, "记住我们的偏好。", new: true)
            let enabledNames = Set(try #require(adapter.requests.first).allToolNames)
            #expect(enabledNames.contains(MemoryRecallTool.name))
            #expect(enabledNames.contains("memory.update"))
            #expect(enabledNames.contains("memory.batchApply"))
            #expect(!enabledNames.contains(MemoryRememberTool.name))
            #expect(executor.executedCalls.isEmpty)
            _ = try await first.close()

            let second = try await start(run2, "暂停这条对话的记忆。", new: false)
            _ = try await second.close()

            let third = try await start(run3, "暂停期间只记住：我用公制。", new: false)
            try #require(adapter.requests.count == 3)
            let pausedNames = Set(adapter.requests[2].allToolNames)
            #expect(pausedNames.contains(MemoryRecallTool.name) && !pausedNames.contains(MemoryRememberTool.name))
            #expect(!pausedNames.contains("memory.update"))
            #expect(!pausedNames.contains("memory.batchApply"))
            #expect(executor.executedCalls.isEmpty)
            #expect(try await activeUserMemories(in: fixture).map(\.content) == ["我用公制"])
            _ = try await third.close()
        }
    }

    @Test("Temporary chats stay out of durable memory and manual memories survive thread pause")
    func temporaryAndManualMemoryBoundariesSurvivePause() async throws {
        try await withSelfCoreFixture { fixture in
            let library = try await fixture.runtime.memoryLibrary()
            try await library.save(
                content: "Prefer concise answers", scope: .userProfile, pinned: true, forReview: false
            )
            try await library.saveProfile(
                kind: .soul, workspaceID: nil, content: "Use plain language", expectedRevision: 0
            )

            let conversationID = UUID()
            let run1 = UUID()
            let run2 = UUID()
            let (provider, _) = fixture.makeProvider(
                scripts: [
                    replyScript("好的。", runID: run1, intent: #"{"action":"inherit"}"#),
                    replyScript("已暂停。", runID: run2, intent: #"{"action":"pauseThread"}"#),
                ],
                capabilities: [.text]
            )
            let first = try await fixture.runtime.startSession(
                FloeMacSelfSessionRequest(
                    newConversationID: conversationID, conversationTitle: "Ordinary",
                    goal: "项目代号是 Orion", runID: run1, chatFastMode: true
                ),
                provider: provider
            )
            #expect(await first.waitForTerminal(timeout: 15)?.confirmed == true)
            let firstMessages = try await first.durableMessages()
            let userMessage = try #require(firstMessages.first)
            try await withDatabase(fixture) { database in
                let candidate = MemoryCandidate(
                    scope: .userProfile, content: userMessage.content,
                    confidence: 1, stability: 1, importance: 1, origin: .automaticTurnReview,
                    evidence: [.init(messageID: userMessage.id, excerpt: userMessage.content)],
                    originConversationID: conversationID
                )
                let saved = try await SQLitePersonalizationStore(database: database)
                    .saveCandidate(.init(candidate: candidate, status: .activated), activateMemory: true)
                #expect(saved?.status == .activated)
            }
            #expect(try await activeUserMemories(in: fixture).count == 2)
            _ = try await first.close()

            let second = try await fixture.runtime.startSession(
                FloeMacSelfSessionRequest(
                    conversationID: conversationID, goal: "这条对话不要留记忆",
                    runID: run2, chatFastMode: true
                ),
                provider: provider
            )
            #expect(await second.waitForTerminal(timeout: 15)?.confirmed == true)
            let remaining = try await activeUserMemories(in: fixture)
            #expect(remaining.map(\.content) == ["Prefer concise answers"])
            let soul = try await library.profile(kind: .soul, workspaceID: nil)
            #expect(soul.current?.content == "Use plain language")

            // Manual library saves remain available while a thread is paused.
            try await library.save(
                content: "Prefer metric units", scope: .userProfile, pinned: false, forReview: false
            )
            _ = try await second.close()

            // RAM-only temporary chat never enrolls in the durable policy.
            let (tempProvider, tempAdapter) = fixture.makeProvider(
                scripts: [[.textDelta(.init(text: "临时回复")), .completed(.init(stopReason: .endTurn))]],
                capabilities: [.text]
            )
            let temporary = FloeMacTemporaryConversation()
            try await temporary.send(
                "我用公制，但临时聊天不要保存。", provider: tempProvider, onPrepared: {}, onEvent: { _ in }
            )
            #expect(tempAdapter.requests.allSatisfy { $0.ephemeralTransport })
            #expect(!systemText(tempAdapter.requests.first).contains("Durable memory for this thread"))
            #expect(try await fixture.runtime.memoryLibrary().list(scope: .userProfile, cursor: nil).entries.count == 2)
            #expect(try await fixture.runtime.conversations().map(\.id) == [conversationID])
            let temporarySources = try await memorySourceIDs(temporary.id, in: fixture)
            #expect(temporarySources.isEmpty)
            await temporary.discard()
        }
    }

    @Test("Non-ordinary conversations stay unenrolled and a failed policy write keeps the reply out of memory")
    func nonOrdinaryAndFailureBoundaries() async throws {
        try await withSelfCoreFixture { fixture in
            let notesID = UUID()
            let canvasID = UUID()
            let cleanupID = UUID()
            let now = Date()
            try await withDatabase(fixture) { database in
                let conversations = SQLiteConversationStore(database: database)
                try await conversations.saveConversationWithCanonicalWorkspace(
                    .init(id: notesID, title: "Notes", createdAt: now, updatedAt: now)
                )
                try await database.writer { db in
                    try db.execute(
                        sql: "UPDATE conversations SET purpose='notes' WHERE id=?",
                        arguments: [notesID.uuidString]
                    )
                }
                try await conversations.saveConversationWithCanonicalWorkspace(
                    .init(id: canvasID, title: "Canvas", createdAt: now, updatedAt: now)
                )
                try await conversations.claimEditorOwnership(
                    id: canvasID, owner: .canvas(UUID(), documentID: UUID())
                )
                try await conversations.saveConversationWithCanonicalWorkspace(
                    .init(id: cleanupID, title: "Cleanup", createdAt: now, updatedAt: now),
                    cleanupProfile: LinuxCacheCleanupTaskProfile(
                        conversationID: cleanupID, environmentID: "fixture-shared-linux"
                    )
                )
            }

            let ordinaryID = UUID()
            let ordinaryRun = UUID()
            let notesRun = UUID()
            let canvasRun = UUID()
            let cleanupRun = UUID()
            let (provider, adapter) = fixture.makeProvider(
                scripts: [
                    replyScript("笔记回复", runID: notesRun, intent: #"{"action":"inherit"}"#),
                    replyScript("画布回复", runID: canvasRun, intent: #"{"action":"inherit"}"#),
                    replyScript("清理回复", runID: cleanupRun, intent: #"{"action":"inherit"}"#),
                    replyScript("普通回复", runID: ordinaryRun,
                                intent: #"{"action":"inherit","remember":"我用公制"}"#),
                ],
                capabilities: [.text]
            )

            for (id, runID, goal) in [
                (notesID, notesRun, "笔记内容"),
                (canvasID, canvasRun, "画布内容"),
                (cleanupID, cleanupRun, "清理内容"),
            ] {
                let handle = try await fixture.runtime.startSession(
                    FloeMacSelfSessionRequest(
                        conversationID: id, goal: goal, runID: runID, chatFastMode: true
                    ),
                    provider: provider
                )
                #expect(await handle.waitForTerminal(timeout: 15)?.confirmed == true)
                _ = try await handle.close()
                // RunLaunchStore may already have reserved a pending slot. A
                // non-ordinary turn must never become eligible for extraction.
                let capture = try await memoryCapture(runID, in: fixture)
                #expect(capture == nil || capture == "pending")
                // The raw per-conversation history query also returns legacy
                // turns. The cross-thread corpus checks the owning purpose.
                let candidates = try await memorySourceIDs(id, in: fixture)
                for message in candidates {
                    let eligible = try await withDatabase(fixture) { database in
                        try await database.reader { db in
                            try ConversationMemorySources.isEligible(messageID: message.uuidString, database: db)
                        }
                    }
                    #expect(!eligible)
                }
            }
            for request in adapter.requests.prefix(3) {
                #expect(!systemText(request).contains("Durable memory for this thread"))
            }

            // A synthetic storage failure during the explicit fact write must
            // not lose the chat reply; the run stays outside the memory corpus
            // and the shared failure notice is emitted.
            try await withDatabase(fixture) { database in
                try await database.writer { db in
                    try db.execute(sql: """
                        CREATE TRIGGER fixture_fail_memory_insert BEFORE INSERT ON memory_entries
                        BEGIN SELECT RAISE(FAIL, 'synthetic memory write failure'); END
                        """)
                }
            }
            let failing = try await fixture.runtime.startSession(
                FloeMacSelfSessionRequest(
                    newConversationID: ordinaryID, conversationTitle: "Failure",
                    goal: "请记住：我用公制。", runID: ordinaryRun, chatFastMode: true
                ),
                provider: provider
            )
            let receipt = await failing.waitForTerminal(timeout: 15)
            #expect(receipt?.confirmed == true)
            #expect(try await failing.durableMessages().last?.content == "普通回复")
            #expect(try await noticeMessages(failing) == ["conversationMemoryChangeFailed"])
            #expect(try await activeUserMemories(in: fixture).isEmpty)
            #expect(try await memoryCapture(ordinaryRun, in: fixture) == "pending")
            let failedSources = try await memorySourceIDs(ordinaryID, in: fixture)
            #expect(failedSources.isEmpty)
            _ = try await failing.close()
        }
    }
}
