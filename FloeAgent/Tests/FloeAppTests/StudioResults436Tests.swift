// FloeAppTests — Build 436 Task Center priority, Space recent projects,
// centralized results and verified chat-output → Space bridge regressions.
//
// Target membership: add `Tests/FloeAppTests/StudioResults436Tests.swift` to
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
@testable import FloeApp

@Suite("Results 436 task priority and Space results bridge", .serialized)
@MainActor
struct StudioResults436Tests {
    private func conversation(
        _ id: UUID = UUID(),
        title: String,
        updated: TimeInterval,
        owner: ConversationEditorOwnership? = nil
    ) -> ConversationRecord {
        ConversationRecord(
            id: id, title: title,
            createdAt: Date(timeIntervalSince1970: updated - 60),
            updatedAt: Date(timeIntervalSince1970: updated),
            editorOwnership: owner)
    }

    private func work(
        _ id: UUID = UUID(),
        kind: PersonalContentKind = .cad3D,
        title: String,
        opened: TimeInterval? = nil,
        modified: TimeInterval = 100
    ) -> PersonalContentRecord {
        PersonalContentRecord(
            id: id, kind: kind, title: title,
            createdAt: Date(timeIntervalSince1970: 1),
            modifiedAt: Date(timeIntervalSince1970: modified),
            lastOpenedAt: opened.map { Date(timeIntervalSince1970: $0) },
            folders: [], relativePath: "\(title).floeproject")
    }

    private func receipt(
        runID: UUID = UUID(),
        taskID: UUID,
        name: String = "part.step",
        callID: String = "call-1",
        tool: String = "studio.run",
        slot: String = "deliverable",
        bytes: Int = 128
    ) -> RunOutputFile {
        let outputID = RunOutputFile.derivedOutputID(
            runID: runID, producerCallID: callID, slot: slot)
        return RunOutputFile(
            outputID: outputID, slot: slot, runID: runID, taskID: taskID,
            environmentID: nil, producerCallID: callID, producerTool: tool,
            relativePath: RunOutputFile.canonicalRelativePath(
                runID: runID, outputID: outputID, displayName: name),
            displayName: name, mimeType: "application/octet-stream", uti: nil,
            byteCount: bytes,
            sha256: String(repeating: "a", count: 64), role: .userFile)
    }

    // MARK: - Task Center priority

    @Test func taskCenterPrioritizesAttentionThenRunningThenContinueAndRecentCompleted() {
        let waitingApproval = conversation(title: "待批准", updated: 90)
        let interrupted = conversation(title: "已中断", updated: 80)
        let waitingUser = conversation(title: "等待回答", updated: 70)
        let running = conversation(title: "进行中", updated: 60)
        let fileOwner = ConversationEditorOwnership.file(UUID())
        let boundIdle = conversation(title: "作品助手 · 支架", updated: 100, owner: fileOwner)
        let recentDone = conversation(title: "刚完成", updated: 50)
        let olderDone = conversation(title: "较早完成", updated: 40)
        let oldestDone = conversation(title: "最早完成", updated: 30)
        let records = [waitingApproval, interrupted, waitingUser, running, boundIdle,
                       recentDone, olderDone, oldestDone, running]
        let states: [UUID: String] = [
            waitingApproval.id: "waitingApproval",
            interrupted.id: "interrupted",
            waitingUser.id: "waitingUser",
            running.id: "streamingModel",
            recentDone.id: "completed",
            olderDone.id: "completed",
            oldestDone.id: "completed",
        ]
        let sections = FileAssistantTaskProjection.sections(
            records: records, boundConversationIDs: [boundIdle.id],
            latestRunState: { states[$0] })
        let display = FileAssistantTaskProjection.priorityDisplay(
            sections: sections, latestRunState: { states[$0] }, completedLimit: 2)

        #expect(display.needsAttention.map(\.id) == [waitingApproval.id, interrupted.id, waitingUser.id])
        // A parked run waiting on the user appears once, not again in Running.
        #expect(display.running.map(\.id) == [running.id])
        // Continue Last Work surfaces the most recent work not already visible
        // (here the document assistant that would otherwise sit collapsed).
        #expect(display.continueLastWork?.id == boundIdle.id)
        #expect(display.recentlyCompleted.map(\.id) == [recentDone.id, olderDone.id])

        let rendered = display.needsAttention + display.running
            + [display.continueLastWork].compactMap { $0 } + display.recentlyCompleted
        #expect(Set(rendered.map(\.id)).count == rendered.count)

        // With no attention rows, Continue Last Work picks the most recent
        // non-running work (the bound assistant) and the completed cap holds.
        let noPrompt = FileAssistantTaskProjection.priorityDisplay(
            sections: FileAssistantTaskProjection.sections(
                records: [running, boundIdle, recentDone, olderDone],
                boundConversationIDs: [boundIdle.id], latestRunState: { states[$0] }),
            latestRunState: { states[$0] }, completedLimit: 1)
        #expect(noPrompt.needsAttention.isEmpty)
        #expect(noPrompt.continueLastWork?.id == boundIdle.id)
        #expect(noPrompt.recentlyCompleted.map(\.id) == [recentDone.id])
    }

    @Test func legacySectionsKeepWaitingApprovalOutOfRunningAndFailed() {
        let id = UUID()
        let owned = conversation(id, title: "作品助手 · x", updated: 1)
        let sections = FileAssistantTaskProjection.sections(
            records: [owned], boundConversationIDs: [id],
            latestRunState: { _ in "waitingApproval" })
        #expect(sections.ordinary.isEmpty)
        #expect(sections.running.isEmpty)
        #expect(sections.failed.isEmpty)
        #expect(sections.fileArea.map(\.id) == [id])
        #expect(sections.awaitingInput.map(\.id) == [id])
    }

    // MARK: - Space recent projects & centralized result ordering

    @Test func recentProjectsAndMergedResultsAreDeterministicAndBounded() {
        let first = work(title: "旧工程", opened: 10, modified: 500)
        let second = work(title: "最近打开", opened: 300, modified: 20)
        let third = work(title: "新修改未打开", opened: nil, modified: 200)
        let projects = SpaceResultsProjection.recentProjects(
            from: [first, second, third], limit: 2)
        #expect(projects.map(\.record.id) == [second.id, third.id])

        let task = UUID(), run = UUID()
        let older = SpaceResultItem(
            projectID: first.id, projectTitle: first.title, conversationID: task, runID: run,
            date: Date(timeIntervalSince1970: 10),
            content: .runOutput(receipt(runID: run, taskID: task, name: "a.txt"), callID: "c", toolName: "studio.run"))
        let newer = SpaceResultItem(
            projectID: second.id, projectTitle: second.title, conversationID: UUID(), runID: nil,
            date: Date(timeIntervalSince1970: 50),
            content: .delivery(batchID: UUID(), area: .cad, draft: false, memberCount: 3))
        let middle = SpaceResultItem(
            projectID: third.id, projectTitle: third.title, conversationID: task, runID: run,
            date: Date(timeIntervalSince1970: 25),
            content: .runOutput(receipt(runID: run, taskID: task, name: "b.txt", callID: "c2"),
                                callID: "c2", toolName: "studio.run"))
        let merged = SpaceResultsProjection.mergedResults(
            deliveries: [newer], outputs: [older, middle, older], limit: 2)
        #expect(merged.map(\.id) == [newer.id, middle.id])
        #expect(SpaceResultsProjection.mergedResults(
            deliveries: [newer], outputs: [older, middle], limit: 0).isEmpty)
    }

    // MARK: - Real bindings survive rename/move; verified output import

    @Test func authorizedBindingsSurviveRenameAndMoveAndRejectStrangers() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("Results436-Bindings-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let library = PersonalContentLibrary(root: root.appendingPathComponent("Library"))
        let authority = try StudioDocumentAccess(root: root.appendingPathComponent("Authority"))
        let record = try await library.create(kind: .cad3D, title: "原始支架", in: ["设计"]) { staging, _ in
            try Data("cad".utf8).write(to: staging.appendingPathComponent("model.bin"))
        }
        let assistant = UUID(), stranger = UUID()
        try await authority.bindAssistant(conversationID: assistant, projectID: record.id)

        try await library.markChanged(record.id, title: "改名后的支架")
        let moved = try await library.move(
            record.id, to: ["归档", "2026"], expectedRelativePath: record.relativePath)
        #expect(moved.folders == ["归档", "2026"])
        // Rename + move keep the exact same durable project binding.
        let reopenedAuthority = try StudioDocumentAccess(root: root.appendingPathComponent("Authority"))
        #expect(try await reopenedAuthority.assistant(projectID: record.id) == assistant)
        #expect(try await reopenedAuthority.assistantProject(conversationID: assistant) == record.id)
        #expect(try await reopenedAuthority.canAccess(
            conversationID: stranger, projectID: record.id, editing: false) == false)
        let resolved = try await library.resolve(record.id)
        #expect(resolved.record.title == "改名后的支架")
        #expect(resolved.record.folders == ["归档", "2026"])
        #expect(try String(contentsOf: resolved.url.appendingPathComponent("model.bin"), encoding: .utf8) == "cad")
    }

    @Test func verifiedOutputImportsIntoSpaceAndTamperingPublishesNothing() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("Results436-Import-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager.inMemory()
        try await database.migrate()
        let conversations = SQLiteConversationStore(database: database)
        let runs = SQLiteRunStore(database: database)
        let taskID = UUID(), runID = UUID(), callID = "call-verified"
        try await conversations.saveConversation(.init(
            id: taskID, title: "Chat", createdAt: Date(), updatedAt: Date()))
        try await runs.saveRun(.init(
            id: runID, conversationID: taskID, state: "completed",
            goal: "Export", startedAt: Date(), endedAt: Date()))

        let artifacts = root.appendingPathComponent("Artifacts", isDirectory: true)
        let library = PersonalContentLibrary(root: root.appendingPathComponent("Library"))
        let bytes = Data("Floe 436 交付字节\n".utf8)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("source.txt")
        try bytes.write(to: source)
        let toolContext = ToolContext(
            runID: runID, toolCallID: callID, cancellation: CancellationToken(), conversationID: taskID)
        let draft = try RunOutputSnapshotStore.publish(.init(
            producerTool: "studio.run", slot: "deliverable",
            commit: .init(sourceURL: source, sha256: FloeDigest.sha256Hex(ofFileAt: source),
                          byteCount: bytes.count, displayName: "结果.txt", mimeType: "text/plain")),
            using: toolContext, artifactRoot: artifacts)
        guard case .sealed(let sealed) = RunOutputSnapshotStore.seal(
            drafts: [draft], runID: runID, taskID: taskID, environmentID: nil,
            callID: callID, toolName: "studio.run"), let receipt = sealed.first else {
            Issue.record("Fixture output did not seal")
            return
        }
        let payload = [
            "tool": "studio.run", "id": callID, "status": "ok", "outcomeUnknown": "false",
            "outputFilesJSON": String(decoding: try JSONEncoder().encode([receipt]), as: UTF8.self),
        ]
        _ = try await runs.appendEvent(
            runID: runID, kind: .toolResult,
            payloadJSON: String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
        let context = RunOutputReceiptContext(
            runID: runID, conversationID: taskID, callID: callID, toolName: "studio.run")

        let imported = try await SpaceResultBridge.importVerifiedOutputToSpace(
            receipt, context: context, folders: ["成果"], library: library,
            conversations: conversations, runs: runs, artifactRoot: artifacts)
        #expect(imported.kind == .document)
        #expect(imported.folders == ["成果"])
        let stored = try await library.resolve(imported.id).url
            .appendingPathComponent("Original/结果.txt")
        #expect(try Data(contentsOf: stored) == bytes)

        // A foreign task binding is refused before any file is created.
        await #expect(throws: (any Error).self) {
            _ = try await SpaceResultBridge.importVerifiedOutputToSpace(
                receipt, context: .init(runID: runID, conversationID: UUID(),
                                        callID: callID, toolName: "studio.run"),
                library: library, conversations: conversations, runs: runs, artifactRoot: artifacts)
        }
        #expect(try await library.records().count == 1)

        // Tampering with the canonical snapshot fails closed and leaves no
        // half-published Space record behind.
        guard case .verified(let snapshotURL) = RunOutputSnapshotStore.verify(
            receipt, artifactRoot: artifacts) else {
            Issue.record("Expected verified snapshot")
            return
        }
        try Data("tampered".utf8).write(to: snapshotURL)
        await #expect(throws: (any Error).self) {
            _ = try await SpaceResultBridge.importVerifiedOutputToSpace(
                receipt, context: context, library: library,
                conversations: conversations, runs: runs, artifactRoot: artifacts)
        }
        #expect(try await library.records().count == 1)
    }
}
#endif
