// SPDX-License-Identifier: MPL-2.0
import Foundation
import GRDB
import Testing
import FloeAssistantKit

/// Qualification workspace. Source edits and artifact commits share one actor; the actual draft and
/// its request binding are committed in one on-disk SQLite row.
private actor FixtureWorkspace: AssistantWorkspaceAccess {
    private let database: DatabaseQueue
    private var sources: [AssistantSourceKey: AssistantSourceSnapshot] = [:]
    private let workspaceID: UUID

    init(database: DatabaseQueue, workspaceID: UUID) throws {
        self.database = database
        self.workspaceID = workspaceID
        try database.write { db in
            try db.execute(sql: "CREATE TABLE IF NOT EXISTS fixture_draft (id TEXT PRIMARY KEY, payload BLOB NOT NULL)")
        }
    }

    func set(_ snapshot: AssistantSourceSnapshot) { sources[snapshot.version.key] = snapshot }
    func revoke(_ key: AssistantSourceKey) { sources[key] = nil }

    func readSource(_ key: AssistantSourceKey) throws -> AssistantSourceSnapshot {
        guard let source = sources[key] else { throw AssistantError.sourceUnavailable }
        return source
    }

    func existingDraft(for request: AssistantBriefRequest) throws -> AssistantDraft? {
        guard request.workspaceID == workspaceID else { throw AssistantError.sourceUnavailable }
        return try database.read { try Self.readDraft(request, database: $0) }
    }

    func commitDraft(_ draft: AssistantDraft) throws -> AssistantDraft {
        guard draft.request.workspaceID == workspaceID else { throw AssistantError.sourceUnavailable }
        for version in draft.request.sources {
            guard try readSource(version.key).version == version else { throw AssistantError.sourceChanged }
        }
        return try database.write { db in
            if let existing = try Self.readDraft(draft.request, database: db) { return existing }
            try db.execute(
                sql: "INSERT INTO fixture_draft (id, payload) VALUES (?, ?)",
                arguments: [draft.id.uuidString, try JSONEncoder().encode(draft)]
            )
            return draft
        }
    }

    func draftCount() throws -> Int {
        try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM fixture_draft") ?? 0 }
    }

    private static func readDraft(_ request: AssistantBriefRequest, database db: Database) throws -> AssistantDraft? {
        guard let bytes = try Data.fetchOne(db, sql: "SELECT payload FROM fixture_draft WHERE id = ?",
                                           arguments: [request.id.uuidString]) else { return nil }
        let draft = try JSONDecoder().decode(AssistantDraft.self, from: bytes)
        guard draft.request == request else { throw AssistantError.idConflict }
        return draft
    }
}

private struct Fixture {
    let databaseURL: URL
    let workspaceID = UUID()

    init(in directory: URL) {
        databaseURL = directory.appendingPathComponent("assistant.sqlite")
    }

    var source: AssistantSourceKey { .init(workspaceID: workspaceID, sourceID: "meeting-notes") }

    func version(_ number: Int) -> AssistantSourceVersion { .init(key: source, revision: String(number)) }

    func snapshot(_ number: Int, _ markdown: String, isAssistantOutput: Bool = false) -> AssistantSourceSnapshot {
        .init(version: version(number), title: "会议纪要", markdown: markdown, isAssistantOutput: isAssistantOutput)
    }

    func open(generate: @escaping AssistantBriefGenerator = { sources in
        "# 项目简报\n\n" + sources.map(\.markdown).joined(separator: "\n\n")
    }) throws -> (AssistantService, FixtureWorkspace) {
        let database = try DatabaseQueue(path: databaseURL.path)
        let workspace = try FixtureWorkspace(database: database, workspaceID: workspaceID)
        let store = try AssistantFollowUpStore(database: database)
        return (AssistantService(store: store, workspace: workspace, generate: generate), workspace)
    }
}

private func withFixture(_ run: (Fixture) async throws -> Void) async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("floe-assistant-\(UUID())")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    try await run(Fixture(in: directory))
}

@Test func draftPersistsWithItsSourcesAndReplaysAfterReopen() async throws {
    try await withFixture { fixture in
        let (assistant, workspace) = try fixture.open()
        await workspace.set(fixture.snapshot(1, "- [ ] 确认交付日期"))
        let request = AssistantBriefRequest(workspaceID: fixture.workspaceID, sources: [fixture.version(1)])
        let draft = try await assistant.generateBrief(request)
        #expect(draft.markdown.contains("确认交付日期"))
        #expect(draft.request.sources == [fixture.version(1)])

        let (reopened, reader) = try fixture.open { _ in throw AssistantError.invalidDraft }
        #expect(try await reopened.generateBrief(request) == draft)
        #expect(try await reader.draftCount() == 1)
        await #expect(throws: AssistantError.idConflict) {
            try await reopened.generateBrief(.init(id: request.id, workspaceID: fixture.workspaceID,
                                                   sources: [fixture.version(2)]))
        }
    }
}

@Test func crossProjectAndOldVersionsAreRejectedBeforeGeneration() async throws {
    try await withFixture { fixture in
        let (assistant, workspace) = try fixture.open { _ in throw AssistantError.invalidDraft }
        await workspace.set(fixture.snapshot(2, "新的纪要"))
        let unrelated = AssistantSourceVersion(key: .init(workspaceID: UUID(), sourceID: "meeting-notes"), revision: "1")
        await #expect(throws: AssistantError.invalidSelection) {
            try await assistant.generateBrief(.init(workspaceID: fixture.workspaceID,
                                                    sources: [fixture.version(2), unrelated]))
        }
        await #expect(throws: AssistantError.sourceChanged) {
            try await assistant.generateBrief(.init(workspaceID: fixture.workspaceID, sources: [fixture.version(1)]))
        }
        #expect(try await workspace.draftCount() == 0)
    }
}

@Test func revocationDuringGenerationPreventsDraftCommit() async throws {
    try await withFixture { fixture in
        let database = try DatabaseQueue(path: fixture.databaseURL.path)
        let workspace = try FixtureWorkspace(database: database, workspaceID: fixture.workspaceID)
        let store = try AssistantFollowUpStore(database: database)
        await workspace.set(fixture.snapshot(1, "项目记录"))
        let assistant = AssistantService(store: store, workspace: workspace) { _ in
            await workspace.revoke(fixture.source)
            return "# 项目简报\n由已撤回的资料生成"
        }
        await #expect(throws: AssistantError.sourceUnavailable) {
            try await assistant.generateBrief(.init(workspaceID: fixture.workspaceID, sources: [fixture.version(1)]))
        }
        #expect(try await workspace.draftCount() == 0)
    }
}

@Test func discoveryStaysReadOnlyAndAdoptionHasOneRequestIdentity() async throws {
    try await withFixture { fixture in
        let (assistant, workspace) = try fixture.open()
        let rule = UUID()
        await workspace.set(fixture.snapshot(1, "# 会议纪要\n- [ ] 确认日期"))
        try await assistant.enableFollowUp(id: rule, source: fixture.version(1))
        await workspace.set(fixture.snapshot(2, "## 排版调整\n* [ ]   确认日期\n```md\n- [ ] 示例\n```"))
        #expect(try await assistant.observeChange(ruleID: rule, source: fixture.version(2)) == nil)
        await workspace.set(fixture.snapshot(3, "- [ ] 确认日期\n- [ ] 联系负责人"))
        async let first = assistant.observeChange(ruleID: rule, source: fixture.version(3))
        async let duplicate = assistant.observeChange(ruleID: rule, source: fixture.version(3))
        let (firstID, duplicateID) = try await (first, duplicate)
        let id = try #require(firstID)
        #expect(duplicateID == id)
        let reformatted = fixture.snapshot(4, "# 会议纪要\n* [ ] 确认日期\n* [ ]  联系负责人")
        await workspace.set(reformatted)
        #expect(try await assistant.observeChange(ruleID: rule, source: fixture.version(4)) == id)
        #expect(try await workspace.draftCount() == 0)

        let (reopened, reader) = try fixture.open()
        await reader.set(reformatted)
        let cards = try await reopened.pendingSuggestions(in: fixture.workspaceID)
        #expect(cards.map(\.id) == [id])
        #expect(cards.first?.addedItems == ["联系负责人"])
        let request = try await reopened.acceptSuggestion(id: id, workspaceID: fixture.workspaceID)
        #expect(request.sources == [fixture.version(4)])
        #expect(try await reopened.acceptSuggestion(id: id, workspaceID: fixture.workspaceID) == request)
        #expect(try await reopened.pendingSuggestions(in: fixture.workspaceID).isEmpty)
        #expect(try await reopened.generateBrief(request).id == id)
        await reader.set(fixture.snapshot(5, "- [x] 已联系负责人"))
        #expect(try await reopened.acceptSuggestion(id: id, workspaceID: fixture.workspaceID) == request)
        #expect(try await reopened.generateBrief(request).id == id)
        #expect(try await reader.draftCount() == 1)
    }
}

@Test func revocationHidesEvidenceAndDeclinesAdoption() async throws {
    try await withFixture { fixture in
        let (assistant, workspace) = try fixture.open()
        let rule = UUID()
        await workspace.set(fixture.snapshot(1, "# 无未决事项"))
        try await assistant.enableFollowUp(id: rule, source: fixture.version(1))
        await workspace.set(fixture.snapshot(2, "- [ ] 发送确认"))
        let id = try #require(await assistant.observeChange(ruleID: rule, source: fixture.version(2)))
        await workspace.revoke(fixture.source)
        #expect(try await assistant.pendingSuggestions(in: fixture.workspaceID).isEmpty)
        await #expect(throws: AssistantError.sourceUnavailable) {
            try await assistant.acceptSuggestion(id: id, workspaceID: fixture.workspaceID)
        }
        #expect(try await workspace.draftCount() == 0)
    }
}

@Test func pauseAndAssistantOutputKeepTheInboxQuiet() async throws {
    try await withFixture { fixture in
        let (assistant, workspace) = try fixture.open()
        let rule = UUID()
        await workspace.set(fixture.snapshot(1, "# 会议纪要"))
        try await assistant.enableFollowUp(id: rule, source: fixture.version(1))
        await workspace.set(fixture.snapshot(2, "- [ ] 自动生成", isAssistantOutput: true))
        #expect(try await assistant.observeChange(ruleID: rule, source: fixture.version(2)) == nil)
        try await assistant.pauseFollowUp(id: rule, workspaceID: fixture.workspaceID)
        await workspace.set(fixture.snapshot(3, "- [ ] 暂停时写入"))
        #expect(try await assistant.observeChange(ruleID: rule, source: fixture.version(3)) == nil)
        try await assistant.enableFollowUp(id: rule, source: fixture.version(3))
        #expect(try await assistant.observeChange(ruleID: rule, source: fixture.version(3)) == nil)
        #expect(try await assistant.pendingSuggestions(in: fixture.workspaceID).isEmpty)
    }
}

@Test func firstConsentReplayAndScopedAutomation() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let rule = UUID()
        await workspace.set(f.snapshot(1, "Minutes"))
        try await assistant.enableFollowUp(id: rule, source: f.version(1))
        func update(_ version: Int, _ body: String) async throws -> AssistantSuggestion {
            await workspace.set(f.snapshot(version, body))
            try await assistant.observeChange(ruleID: rule, source: f.version(version))
            let items = try await assistant.pendingSuggestions(in: f.workspaceID)
            return try #require(items.first)
        }
        let first = try await update(2, "- [ ] 周五前提交报价")
        await #expect(throws: AssistantError.ruleUnavailable) {
            try await assistant.schedule(first, automatic: true)
        }
        let accepted = try await assistant.schedule(first, remember: true)
        let claimed = try store.advance(accepted, to: .generating)
        #expect(throws: AssistantError.ruleChanged) { try store.advance(accepted, to: .generating) }
        let staged = try store.advance(claimed, to: .staged, body: "报价草稿")
        let reopened = try AssistantFollowUpStore(url: f.databaseURL)
        let saved = try #require(reopened.jobs().first)
        #expect(saved.state == .staged && saved.draft == "报价草稿" && staged.filename == saved.filename)
        #expect(throws: AssistantError.idConflict) { try reopened.advance(saved, to: .complete, body: "其他内容") }
        let done = try reopened.advance(saved, to: .complete, body: "报价草稿")
        #expect(done.draft == nil && done.digest != nil)
        let next = try await update(3, "- [ ] 另一份报价")
        let second = try await assistant.schedule(next, automatic: true)
        #expect(second.kind == .quotation)
        let different = try await update(4, "- [ ] 整理文档")
        await #expect(throws: AssistantError.ruleUnavailable) { try await assistant.schedule(different, automatic: true) }
        await workspace.set(f.snapshot(2, "- [ ] 周五前提交报价"))
        try await assistant.observeChange(ruleID: rule, source: f.version(2))
        #expect(try await assistant.pendingSuggestions(in: f.workspaceID).isEmpty)
        try await assistant.pauseFollowUp(id: rule, workspaceID: f.workspaceID)
        #expect(try store.rules().first?.automaticKind == nil)
        #expect(try store.jobs().filter { $0.state == .stopped }.map(\.id) == [second.id])
        #expect(throws: AssistantError.ruleChanged) { try store.advance(second, to: .generating) }
    }
}

@Test func pairedDraftLimitDoesNotExpandLocalGeneration() throws {
    let target = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: target) }
    let text = String(repeating: "a", count: 512 * 1024)
    #expect(throws: AssistantError.invalidDraft) { try AssistantDraftFile.publish(text, to: target) }
    #expect(throws: AssistantError.invalidDraft) { try AssistantDraftFile.publish(text + "b", to: target, maximumBytes: Int.max) }
    #expect(!FileManager.default.fileExists(atPath: target.path))
    #expect(try AssistantDraftFile.publish(text, to: target, maximumBytes: 512 * 1024) == text)
    #expect(try Data(contentsOf: target) == Data(text.utf8))
}

@Test func replayAfterFileCommitDoesNotOverwriteAnIDEEdit() throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: folder) }
    let target = folder.appendingPathComponent("报价.md")
    let draft = "数量 2 × 单价 30 = 60"
    _ = try AssistantDraftFile.publish(draft, to: target)
    #expect(try AssistantDraftFile.publish(draft, to: target) == draft)
    let edited = "数量 3 × 单价 30 = 90"
    try Data(edited.utf8).write(to: target, options: .atomic)
    #expect(throws: AssistantError.idConflict) { try AssistantDraftFile.publish(draft, to: target) }
    #expect(try String(contentsOf: target, encoding: .utf8) == edited)
    #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["报价.md"])
}

@Test func disableClearsGrantsAcrossRestartAndCancelsStagedOutput() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let rule = UUID()
        await workspace.set(f.snapshot(1, "Minutes"))
        try await assistant.enableFollowUp(id: rule, source: f.version(1))
        let manual = try store.requestDraft(ruleID: rule, version: f.version(1), kind: .summary)
        #expect(try store.requestDraft(ruleID: rule, version: f.version(1), kind: .summary).id == manual.id)
        let active = try store.advance(manual, to: .generating)
        let staged = try store.advance(active, to: .staged, body: "Draft")
        await workspace.set(f.snapshot(2, "- [ ] Prepare quote for customer"))
        try await assistant.observeChange(ruleID: rule, source: f.version(2))
        let pending = try await assistant.pendingSuggestions(in: f.workspaceID)
        let next = try await assistant.schedule(#require(pending.first), remember: true)
        try store.disableAll()
        let reopened = try AssistantFollowUpStore(url: f.databaseURL)
        #expect(try reopened.rules().allSatisfy { !$0.enabled && $0.automaticKind == nil })
        #expect(try reopened.jobs().allSatisfy { $0.state == .stopped && $0.draft == nil })
        #expect(throws: AssistantError.ruleChanged) { try reopened.advance(staged, to: .complete, body: "Draft") }
        #expect(throws: AssistantError.ruleChanged) { try reopened.advance(next, to: .generating) }
        await workspace.set(f.snapshot(3, "- [ ] Skipped while disabled"))
        try await assistant.enableFollowUp(id: rule, source: f.version(3))
        #expect(try await assistant.pendingSuggestions(in: f.workspaceID).isEmpty)
    }
}

@Test func staleDecisionCannotInstallAutomation() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let rule = UUID()
        await workspace.set(f.snapshot(1, "Project"))
        try await assistant.enableFollowUp(id: rule, source: f.version(1))
        await workspace.set(f.snapshot(2, "- [ ] Quote for A"))
        try await assistant.observeChange(ruleID: rule, source: f.version(2))
        let before = try await assistant.pendingSuggestions(in: f.workspaceID)
        let stale = try #require(before.first)
        await workspace.set(f.snapshot(3, "- [ ] Quote for B"))
        try await assistant.observeChange(ruleID: rule, source: f.version(3))
        await #expect(throws: AssistantError.suggestionUnavailable) {
            try await assistant.schedule(stale, remember: true)
        }
        #expect(try store.jobs().isEmpty)
        #expect(try store.rules().first?.automaticKind == nil)
    }
}

@Test func folderMovePreservesIdentityAndRemovalFencesOldWork() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "Minutes"))
        try await assistant.enableFollowUp(id: id, source: f.version(1))
        let job = try store.requestDraft(ruleID: id, version: f.version(1), kind: .quotation)
        let staged = try store.advance(store.advance(job, to: .generating), to: .staged, body: "Quote")
        try store.advance(staged, to: .complete, body: "Quote")
        let pending = try store.requestDraft(ruleID: id, version: f.version(1), kind: .summary)
        _ = try store.updatePaths(in: UUID(), from: f.source.sourceID, to: nil)
        #expect(try store.rules().first?.enabled == true)
        _ = try store.updatePaths(in: f.workspaceID, from: job.filename, to: "Notes/quote.md")
        _ = try store.updatePaths(in: f.workspaceID, from: f.source.sourceID, to: "Notes/meeting.md")
        _ = try store.updatePaths(in: f.workspaceID, from: "Notes", to: "Archive")
        let reopened = try AssistantFollowUpStore(url: f.databaseURL)
        #expect(try reopened.rules().first?.source.sourceID == "Archive/meeting.md")
        #expect(try reopened.jobs().first { $0.id == job.id }?.filename == "Archive/quote.md")
        #expect(try reopened.isOutput(.init(workspaceID: f.workspaceID, sourceID: "Archive/quote.md")))
        #expect(throws: AssistantError.ruleChanged) { try reopened.advance(pending, to: .generating) }
        #expect(try reopened.updatePaths(in: f.workspaceID, from: "Archive", to: nil) == [id])
        #expect(try reopened.jobs().first { $0.id == job.id }?.filename == "")
        #expect(try reopened.jobs().first { $0.id == pending.id }?.state == .stopped)
    }
}

@Test func projectImportInterruptedAfterRenameAndEditedInIDE() throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: folder) }
    let db = folder.appending(path: "imports.sqlite")
    let owner = UUID()
    let staged = folder.appending(path: ".stage")
    let file = folder.appending(path: "quote.md")
    let other = folder.appending(path: "copy.md")
    let data = Data("报价单".utf8)
    try data.write(to: staged)
    let hash = AssistantWork.hash("报价单")
    let original = try ProjectOutputJournal(url: db).stage(task: owner, root: "project", output: "file",
        digest: hash, path: "quote.md", file: staged)
    try fm.moveItem(at: staged, to: file)
    try fm.copyItem(at: file, to: other)
    let live = try ProjectOutputJournal(url: db)
    func digest(_ url: URL) throws -> String { AssistantWork.hash(try String(contentsOf: url, encoding: .utf8)) }
    func lookup(_ task: UUID) throws -> [ProjectOutputJournal.Binding] {
        try live.bindings(task: task, root: "project", output: "file", digest: hash)
    }
    #expect(try lookup(owner) == [original])
    #expect(try lookup(UUID()).isEmpty)
    #expect(throws: AssistantError.idConflict) { try live.confirm(original, at: other, digest: digest) }
    try live.confirm(original, at: file, digest: digest)
    #expect(try lookup(owner).first?.completed == true)
    try Data("改价".utf8).write(to: file)
    #expect(throws: AssistantError.idConflict) { try live.confirm(original, at: file, digest: digest) }
    try live.relocated(root: "project", from: "quote.md", to: "New/quote.md")
    #expect(try lookup(owner).first?.path == "New/quote.md")
    try live.relocated(root: "project", from: "New", to: nil)
    #expect(try lookup(owner).isEmpty)
}

@Test func dailyAgendaIgnoresDuplicateOccurrencesAndBackToBackEvents() {
    func item(_ id: String, _ start: Int, _ end: Int) -> AssistantAgendaItem {
        AssistantAgendaItem(id: id, title: "Review", start: Date(timeIntervalSince1970: Double(start)),
                            end: Date(timeIntervalSince1970: Double(end)))
    }
    let items = [item("series@20", 20, 30), item("series@10", 10, 20), item("series@10", 10, 20),
                 item("empty", 14, 14), item("nested", 12, 14), item("late", 17, 18)]
    #expect(AssistantAgendaItem.overlapping(items) == ["series@10", "nested", "late"])
}

@Test func assistantUsagePersistsCapsAndDoesNotSumDuplicateFrames() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "Minutes"))
        try await assistant.enableFollowUp(id: id, source: f.version(1))
        let job = try store.requestDraft(ruleID: id, version: f.version(1), kind: .quotation)
        let active = try store.advance(job, to: .generating)
        let date = Date(timeIntervalSince1970: 1_740_000_000)
        let first = try store.beginAttempt(for: active, now: date)
        try store.recordUsage(id: first, input: 20, output: 0)
        try store.recordUsage(id: first, input: 0, output: 10)
        try store.recordUsage(id: first, input: 20, output: 10)
        let reopened = try AssistantFollowUpStore(url: f.databaseURL)
        #expect(throws: AssistantUsageError.dailyLimit) { try reopened.beginAttempt(for: active, dailyLimit: 1, now: date) }
        _ = try reopened.beginAttempt(for: active, now: date)
        _ = try reopened.beginAttempt(for: active, now: date)
        #expect(throws: AssistantUsageError.frequentChanges) { try reopened.beginAttempt(for: active, now: date) }
        let usage = try reopened.usage(on: date)
        #expect(usage.attempts == 3)
        #expect(usage.tokens == 30)
        #expect(usage.unknown == 2)
        #expect(try reopened.usage(on: date.addingTimeInterval(90000)).attempts == 0)
    }
}

@Test func acceptingAfterManualDraftReusesWorkAndCannotRepublishStaleBytes() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "Minutes"))
        try await assistant.enableFollowUp(id: id, source: f.version(1))
        await workspace.set(f.snapshot(2, "- [ ] 报价"))
        try await assistant.observeChange(ruleID: id, source: f.version(2))
        let items = try await assistant.pendingSuggestions(in: f.workspaceID)
        let item = try #require(items.first)
        let job = try store.requestDraft(ruleID: id, version: f.version(2), kind: .quotation)
        let accepted = try await assistant.schedule(item, remember: true)
        #expect(accepted.id == job.id)
        #expect(try store.jobs().count == 1)
        let target = f.databaseURL.deletingLastPathComponent().appendingPathComponent(job.filename)
        #expect(throws: (any Error).self) { try AssistantDraftFile.verifyPublished("Body", at: target) }
        #expect(!FileManager.default.fileExists(atPath: target.path))
        try Data("Body".utf8).write(to: target)
        #expect(try AssistantDraftFile.verifyPublished("Body", at: target) == "Body")
    }
}

@Test func recalculateEditedQuoteKeepsQuantitiesAndRefusesUnknownPrices() throws {
    let edited = """
    # 会后报价
    | 项目 | 数量 | 单价 | 小计 |
    | --- | ---: | ---: | ---: |
    | 支架 | 7 | 12.50 | 25.00 |
    | 垫片 | 3 | 0.015 | 0 |
    | 合计 | | | 25.00 |

    周五交货
    """
    let verified = try AssistantQuote.recalculated(edited)
    #expect(verified.contains("| 支架 | 7 | 12.50 | 87.50 |"))
    #expect(verified.contains("| 合计 |  |  | 87.55 |"))
    #expect(verified.hasSuffix("周五交货"))
    #expect(try AssistantQuote.recalculated(verified) == verified)
    #expect(throws: AssistantError.invalidDraft) {
        try AssistantQuote.recalculated(edited.replacingOccurrences(of: "12.50", with: "待定"))
    }
    #expect(throws: AssistantError.invalidDraft) { try AssistantQuote.recalculated(edited + "\n" + edited) }
}

@Test func quoteCorrectionIsAnIndependentRecoverableDraft() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "Notes"))
        try await assistant.enableFollowUp(id: id, source: f.version(1))
        let original = try store.requestDraft(ruleID: id, version: f.version(1), kind: .quotation)
        let active = try store.advance(original, to: .generating)
        let staged = try store.advance(active, to: .staged, body: "Draft")
        let parent = try store.advance(staged, to: .complete, body: "Draft")
        let edited = "| Item | Quantity | Unit price | Subtotal |\n| --- | --- | --- | --- |\n| A | 8 | 2 | 6 |\n| Total | | | 6 |"
        let child = try store.recalculate(parent, contents: edited)
        #expect(child.correctedFrom == parent.id)
        #expect(child.filename != parent.filename)
        #expect(child.draft?.contains("16.00") == true)
        let reopened = try AssistantFollowUpStore(url: f.databaseURL)
        #expect(try reopened.recalculate(parent, contents: edited).id == child.id)
        _ = try reopened.updatePaths(in: f.workspaceID, from: parent.filename, to: nil)
        #expect(try reopened.jobs().first { $0.id == child.id }?.state == .stopped)
    }
}

@Test func removalStopsPendingDraftAndRequiresFreshConsent() async throws {
    try await withFixture { f in
        let (assistant, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "Notes"))
        try await assistant.enableFollowUp(id: id, source: f.version(1))
        await #expect(throws: AssistantError.idConflict) {
            try await assistant.enableFollowUp(id: UUID(), source: f.version(1))
        }
        await workspace.set(f.snapshot(2, "- [ ] 报价"))
        try await assistant.observeChange(ruleID: id, source: f.version(2))
        let items = try await assistant.pendingSuggestions(in: f.workspaceID)
        let job = try await assistant.schedule(#require(items.first), remember: true)
        try store.forget(ruleID: id, workspaceID: f.workspaceID)
        #expect(try store.job(job.id) == nil)
        #expect(try store.rules().isEmpty)
        #expect(throws: AssistantError.ruleChanged) { try store.advance(job, to: .generating) }
        try await assistant.enableFollowUp(id: UUID(), source: f.version(2))
        #expect(try store.rules().first?.automaticKind == nil)
    }
}

@Test func freeHourSkipsOverlapAndHonorsLocalTimeAndWorkingDay() throws {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = try #require(TimeZone(identifier: "Asia/Kathmandu"))
    let start = try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 9)))
    let busy = [AssistantAgendaItem(id: "a", title: "call", start: start.addingTimeInterval(-60), end: start.addingTimeInterval(1200)),
                AssistantAgendaItem(id: "b", title: "review", start: start.addingTimeInterval(2400), end: start.addingTimeInterval(3600))]
    #expect(AssistantAgendaItem.freeHour(in: .init(start: start, duration: 7200), after: start,
        busy: busy.reversed(), calendar: calendar) == start.addingTimeInterval(3600))
    #expect(AssistantAgendaItem.freeHour(in: .init(start: start, duration: 7199), after: start, busy: busy, calendar: calendar) == nil)
    #expect(AssistantAgendaItem.freeHour(in: .init(start: start, duration: 7200), after: start.addingTimeInterval(1),
        busy: [], calendar: calendar) == start.addingTimeInterval(900))
}

@Test func agendaRecoversOnlyMissingStepAndRejectsStaleReadback() throws {
    let first = Date(timeIntervalSince1970: 1_770_000_000)
    var plan = AssistantAppointment(title: "Project meeting", start: first)
    try plan.begin()
    #expect(throws: AssistantError.idConflict) { try plan.begin() }
    try plan.verified(id: "entry", time: first)
    // Reminder access denied before commit. After a restart never create a second event.
    plan = try JSONDecoder().decode(AssistantAppointment.self, from: JSONEncoder().encode(plan))
    #expect(plan.step == .reminder && plan.due == first.addingTimeInterval(-1800))
    try plan.begin()
    try plan.verified(id: "reminder", time: first.addingTimeInterval(-1800))
    try plan.delayHour()
    try plan.begin()
    #expect(throws: AssistantError.idConflict) { try plan.verified(id: "other", time: plan.start) }
    #expect(throws: AssistantError.idConflict) { try plan.verified(id: "entry", time: first) }
    try plan.verified(id: "entry", time: first.addingTimeInterval(3600))
    try plan.begin()
    try plan.verified(id: "reminder", time: first.addingTimeInterval(1800))
    #expect(plan.step == .done && plan.previous == nil)
}

@Test func planFocusSurvivesReopenAndNeverInheritsBriefConsent() async throws {
    try await withFixture { f in
        let (service, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "- [ ] Keep this original"))
        try await service.enableFollowUp(id: id, source: f.version(1))
        await workspace.set(f.snapshot(2, "- [ ] Keep this original\n- [ ] Summarize"))
        try await service.observeChange(ruleID: id, source: f.version(2))
        let brief = try #require(try await service.pendingSuggestions(in: f.workspaceID).first)
        _ = try await service.schedule(brief, remember: true)
        let current = f.snapshot(3, "- [ ] Keep this original\n- [ ] Prepare an action plan for publishing")
        await workspace.set(current)
        try await service.observeChange(ruleID: id, source: f.version(3))
        let item = try #require(try await service.pendingSuggestions(in: f.workspaceID).first)
        await #expect(throws: AssistantError.ruleUnavailable) { try await service.schedule(item, automatic: true) }
        let job = try await service.schedule(item, remember: true)
        #expect(job.kind == .actionPlan)
        let opened = try AssistantFollowUpStore(url: f.databaseURL)
        let next = AssistantService(store: opened, reader: workspace)
        let focus = try await next.focus(for: job, in: current)
        #expect(focus == ["Prepare an action plan for publishing"])
        let active = try store.advance(job, to: .generating)
        let content = try AssistantActionPlan.markdown(from:
            #"{"title":"Publish","steps":[{"action":"Build","dependsOn":[],"check":"package exists"},{"action":"Review","dependsOn":[1],"check":"archive opens"}]}"#, chinese: false)
        let staged = try store.advance(active, to: .staged, body: content)
        let file = f.databaseURL.deletingLastPathComponent().appendingPathComponent(job.filename)
        let readback = try AssistantDraftFile.publish(content, to: file)
        let done = try opened.advance(staged, to: .complete, body: readback)
        #expect(try String(contentsOf: file, encoding: .utf8).contains("After step 1"))
        #expect(done.digest == AssistantWork.hash(content))
        let task = UUID()
        #expect(throws: AssistantError.sourceChanged) { try store.linkTask(task, workspaceID: UUID(), to: done) }
        #expect(throws: AssistantError.sourceChanged) { try store.linkTask(task, workspaceID: f.workspaceID, to: staged) }
        try store.linkTask(task, workspaceID: f.workspaceID, to: done)
        #expect(try AssistantFollowUpStore(url: f.databaseURL).job(done.id)?.conversationID == task)
        #expect(throws: AssistantError.sourceChanged) { try opened.linkTask(UUID(), workspaceID: f.workspaceID, to: done) }
        #expect(!readback.contains(task.uuidString))
        _ = try opened.updatePaths(in: f.workspaceID, from: done.filename, to: nil)
        let replacement = try opened.requestDraft(ruleID: id, version: f.version(3), kind: .actionPlan)
        #expect(replacement.id != done.id)
        let same = try opened.requestDraft(ruleID: id, version: f.version(3), kind: .actionPlan)
        #expect(replacement.id == same.id)
    }
}

@Test func changedSourceReplansAtomicallyAndRejectsLateResults() async throws {
    try await withFixture { f in
        let (service, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "Old"))
        try await service.enableFollowUp(id: id, source: f.version(1))
        let job = try store.requestDraft(ruleID: id, version: f.version(1), kind: .summary)
        let old = try store.advance(job, to: .generating)
        await workspace.set(f.snapshot(2, "Revised"))
        try await service.observeChange(ruleID: id, source: f.version(2))
        let saved = try #require(try store.job(old.id))
        let current = try store.requestDraft(ruleID: id, version: f.version(2), kind: .summary, replacing: saved)
        #expect(current.id != old.id && current.state == .ready)
        #expect(try store.job(old.id)?.state == .stopped)
        #expect(throws: AssistantError.ruleChanged) { try store.advance(old, to: .staged, body: "Late") }
        #expect(throws: AssistantError.ruleChanged) {
            try store.requestDraft(ruleID: id, version: f.version(2), kind: .summary, replacing: saved)
        }
        #expect(try store.jobs().count == 2)
    }
}

@Test func invalidActionPlansCannotBePresentedAsCompletedWork() throws {
    for bad in [
        #"{"title":"x","steps":[]}"#,
        #"{"title":"x","steps":[{"action":"A","check":"ok","dependsOn":[1]}]}"#,
        #"{"title":"x","steps":[{"action":"A","check":" ","dependsOn":[]}]}"#,
        #"{"title":"x","steps":[{"action":"A","check":"ok","dependsOn":[]},{"action":"a","check":"ok","dependsOn":[]}]}"#
    ] {
        #expect(throws: AssistantError.invalidDraft) { try AssistantActionPlan.markdown(from: bad, chinese: true) }
    }
}

@Test func mixedRequestsNeverInheritOrCreateAutomation() async throws {
    try await withFixture { f in
        let (service, workspace) = try f.open()
        let store = try AssistantFollowUpStore(url: f.databaseURL)
        let id = UUID()
        await workspace.set(f.snapshot(1, "Start"))
        try await service.enableFollowUp(id: id, source: f.version(1))
        await workspace.set(f.snapshot(2, "- [ ] Review minutes"))
        try await service.observeChange(ruleID: id, source: f.version(2))
        let first = try #require(try await service.pendingSuggestions(in: f.workspaceID).first)
        _ = try await service.schedule(first, remember: true)
        await workspace.set(f.snapshot(3, "- [ ] Review invoices\n- [ ] Create an action plan"))
        try await service.observeChange(ruleID: id, source: f.version(3))
        let mixed = try #require(try await service.pendingSuggestions(in: f.workspaceID).first)
        await #expect(throws: AssistantError.ruleUnavailable) { try await service.schedule(mixed, automatic: true) }
        await #expect(throws: AssistantError.ruleUnavailable) { try await service.schedule(mixed, remember: true) }
        #expect(try store.jobs().count == 1)
        let manual = try await service.schedule(mixed)
        #expect(manual.kind == .summary)
        #expect(AssistantWork.Kind.automaticKind(for: ["规划报价行动计划"]) == nil)
    }
}
