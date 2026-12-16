// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCore
import FloeDocuments
import FloePersistence
import FloeTools
@testable import FloeApp

/// Office original visible-field edits (preview / commit / reopen / undo) and
/// text outline + history recovery, exercised through the real registered
/// studio tools and the mounted document owners.
@MainActor @Suite("Studio19 Office original revision and text recovery", .serialized)
struct Studio19OfficeTests {
    private typealias Object = [String: Any]

    // MARK: - Pure outline and diff contracts

    @Test func textOutlineParsesATXAndSetextAndSkipsFencedCode() throws {
        let text = """
        # Title

        Intro line
        ==========

        ```swift
        # not a heading
        ## also ignored
        ```

        ## Section A ##

        Subtitle
        --------

        ~~~text
        # fenced tilde
        ~~~

        ####### too many hashes
        #tag without space
        """
        let headings = StudioTextOutline.headings(in: text)
        #expect(headings.map(\.title) == ["Title", "Intro line", "Section A", "Subtitle"])
        #expect(headings.map(\.level) == [1, 1, 2, 2])
        #expect(headings.map(\.id) == [0, 1, 2, 3])
        let ns = text as NSString
        for heading in headings {
            #expect(heading.utf16Location >= 0 && heading.utf16Location < ns.length)
            let prefix = ns.substring(to: heading.utf16Location)
            #expect(prefix.components(separatedBy: "\n").count - 1 == heading.line)
        }
        #expect(StudioTextOutline.headings(in: "plain body\nno headings").isEmpty)
    }

    @Test func textDiffPreviewReportsExactCountsAndBoundsLargeInputs() {
        let before = "one\ntwo\nthree\nfour\nfive"
        let after = "one\ntwo\nTHREE\nfour\nfive\nsix"
        let diff = StudioTextDiff.preview(before: before, after: after)
        #expect(diff.addedLines == 2)
        #expect(diff.removedLines == 1)
        #expect(!diff.truncated)
        #expect(!diff.isEmpty)
        let kinds = diff.hunks.flatMap(\.lines).map(\.kind)
        #expect(kinds.contains(.removed))
        #expect(kinds.contains(.added))
        #expect(StudioTextDiff.preview(before: before, after: before).isEmpty)

        let spacedBefore = (0..<10).map { "row \($0)" }.joined(separator: "\n")
        let spacedAfter = (0..<10).map { $0 == 1 ? "row 1 edited" : ($0 == 8 ? "row 8 edited" : "row \($0)") }.joined(separator: "\n")
        #expect(StudioTextDiff.preview(before: spacedBefore, after: spacedAfter).hunks.count == 2)

        let bigBefore = (0..<6_000).map { "line \($0)" }.joined(separator: "\n")
        let bigAfter = (0..<6_000).map { $0 == 3_000 ? "changed" : "line \($0)" }.joined(separator: "\n")
        let sparse = StudioTextDiff.preview(before: bigBefore, after: bigAfter, maximumLines: 40)
        #expect(sparse.addedLines == 1 && sparse.removedLines == 1)
        #expect(sparse.hunks.flatMap(\.lines).count <= 40)
        #expect(!sparse.truncated)

        let wideBefore = (0..<100).map { "old \($0)" }.joined(separator: "\n")
        let wideAfter = (0..<100).map { "new \($0)" }.joined(separator: "\n")
        let bounded = StudioTextDiff.preview(before: wideBefore, after: wideAfter, maximumLines: 40)
        #expect(bounded.addedLines == 100 && bounded.removedLines == 100)
        #expect(bounded.hunks.flatMap(\.lines).count <= 40)
        #expect(bounded.truncated)
    }

    @Test func officeHistoryStoreRejectsTraversalAndTamperedSnapshots() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Studio19OfficeHistory-\(UUID().uuidString)")
        let original = root.appendingPathComponent("Original/Document.docx")
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try OfficeDocumentBuilder.createWord(at: original, title: "Baseline", paragraphs: ["Body"])
        let baseSHA = try FloeDigest.sha256Hex(ofFileAt: original)
        let batch = UUID().uuidString.lowercased()
        #expect(throws: PersonalContentError.self) {
            _ = try StudioOfficeHistoryStore.snapshotURL(for: root, batchID: "../escape", fileExtension: "docx")
        }
        _ = try StudioOfficeHistoryStore.stageSnapshot(
            projectDirectory: root, batchID: batch, fileExtension: "docx",
            sourceURL: original, expectedBaseSHA: baseSHA)
        let committed = String(repeating: "b", count: 64)
        try StudioOfficeHistoryStore.commit(
            projectDirectory: root, batchID: batch, fileExtension: "docx",
            baseRevision: baseSHA, committedRevision: committed, fieldCount: 1)
        let active = try #require(StudioOfficeHistoryStore.latestActive(projectDirectory: root, committedRevision: committed.uppercased()))
        #expect(active.id == batch)
        let snapshot = try StudioOfficeHistoryStore.verifiedSnapshot(projectDirectory: root, record: active)
        try Data("tampered".utf8).write(to: snapshot)
        #expect(throws: PersonalContentError.self) {
            _ = try StudioOfficeHistoryStore.verifiedSnapshot(projectDirectory: root, record: active)
        }
        try StudioOfficeHistoryStore.markUndone(projectDirectory: root, batchID: batch)
        #expect(StudioOfficeHistoryStore.latestActive(projectDirectory: root) == nil)
    }

    // MARK: - Registered Office original edit / preview / reopen / undo

    @Test func registeredOfficeOriginalEditReopenAndUndoAcrossAllFormats() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        for tool in ["studio.create", "studio.read", "studio.edit", "studio.run", "document.office.inspect", "document.office.updateText"] {
            #expect(ToolRunnerRegistry.shared.runner(named: tool) != nil, "Missing registered tool \(tool)")
        }
        let library = try await PersonalContentService.shared.library()
        let harness = try await TestHarness.start(environment: environment, title: "Studio19 Office QA")
        let context = harness.context
        let notifications = NotificationBox()
        let observer = NotificationCenter.default.addObserver(
            forName: .floeStudioDocumentDidChange, object: nil, queue: nil) { note in
                if let id = note.object as? UUID { notifications.append(id) }
            }
        func cleanup() async {
            NotificationCenter.default.removeObserver(observer)
            await harness.cleanupRecords()
            await harness.finish()
        }
        do {
            for format in ["docx", "xlsx", "pptx"] {
                var call = context
                call.toolCallID = "s19-create-" + format + "-" + UUID().uuidString
                let created = try await invoke("studio.create", ["kind": "document", "format": format,
                                                                 "title": "Studio19 \(format)"], call)
                let record = try #require(created["record"] as? Object)
                let idString = try #require(record["id"] as? String)
                let id = try #require(UUID(uuidString: idString))
                harness.track(id)
                let location = try await library.resolve(id)
                let originalURL = try await PersonalContentService.shared.originalFile(id)

                // Seed a real, non-empty package (writePackageData refuses to replace).
                let seed = location.url.appendingPathComponent("Seed.\(format)")
                switch format {
                case "docx":
                    try OfficeDocumentBuilder.createWord(at: seed, title: "年度规划", paragraphs: ["第一段正文", "Second paragraph"])
                case "xlsx":
                    try OfficeDocumentBuilder.createWorkbook(at: seed, sheets: [
                        .init(name: "Public", rows: [["Item", "Qty"], ["Apples", "12"], ["Pears", "7"]], hiddenRows: [3]),
                        .init(name: "Secret", rows: [["HiddenValue"]], visibility: .veryHidden),
                    ])
                default:
                    try OfficeDocumentBuilder.createPresentation(at: seed, title: "Deck", slides: [
                        .init(title: "第一页标题", bullets: ["Bullet one", "Bullet two"], notes: "Speaker only"),
                        .init(title: "Second slide", bullets: ["Keep me"]),
                    ])
                }
                _ = try FileManager.default.replaceItemAt(originalURL, withItemAt: seed)
                let pristineBytes = try Data(contentsOf: originalURL)
                let pristineSHA = try FloeDigest.sha256Hex(ofFileAt: originalURL)

                let read = try await invoke("studio.read", ["projectID": id.uuidString], call)
                let revision = try #require(read["revision"] as? String)
                #expect(revision == pristineSHA)
                let state = try #require(JSONSerialization.jsonObject(with: Data((read["contentJSON"] as? String ?? "").utf8)) as? Object)
                #expect(state["canUndoOriginal"] as? Bool == false)
                let fields = try #require(state["fields"] as? [Object])
                #expect(!fields.isEmpty, "Non-empty \(format) must expose visible fields")

                let target: (key: String, old: String, next: String)
                switch format {
                case "docx":
                    let field = try #require(fields.first { ($0["text"] as? String) == "第一段正文" })
                    target = (try #require(field["id"] as? String), "第一段正文", "第一段正文（已修订）")
                case "xlsx":
                    let part = try #require((state["sheets"] as? [Object])?.first?["part"] as? String)
                    #expect(fields.contains { ($0["id"] as? String) == "\(part)|c|A2" })
                    #expect(!fields.contains { ($0["section"] as? String)?.contains("Secret") == true })
                    target = ("\(part)|c|B2", "12", "24")
                default:
                    let field = try #require(fields.first { ($0["text"] as? String) == "第一页标题" })
                    #expect(!fields.contains { ($0["text"] as? String)?.contains("Speaker only") == true })
                    target = (try #require(field["id"] as? String), "第一页标题", "第一页标题（已复核）")
                }

                // 1. Diff preview changes nothing on disk.
                call.toolCallID = "s19-preview-" + UUID().uuidString
                let preview = try await invoke("studio.edit", [
                    "projectID": id.uuidString, "expectedRevision": revision,
                    "operationsJSON": try json(["action": "previewOfficeEdit", "updates": [target.key: target.next]]),
                ], call)
                #expect(preview["baseRevision"] as? String == revision)
                let previewChanges = try #require(preview["changes"] as? [Object])
                #expect(previewChanges.count == 1)
                #expect(previewChanges.first?["before"] as? String == target.old)
                #expect(previewChanges.first?["after"] as? String == target.next)
                #expect(try Data(contentsOf: originalURL) == pristineBytes)

                // 2. Hidden / speaker-note fields and stale revisions are refused.
                call.toolCallID = "s19-stale-" + UUID().uuidString
                try await expectFailure {
                    _ = try await invoke("studio.edit", [
                        "projectID": id.uuidString, "expectedRevision": String(repeating: "0", count: 64),
                        "operationsJSON": try json(["action": "editOriginal", "updates": [target.key: target.next]]),
                    ], call)
                }
                let forbiddenKey = format == "pptx" ? "ppt/notesSlides/notesSlide1.xml|p|0" : "xl/worksheets/sheet2.xml|c|A1"
                if format != "docx" {
                    call.toolCallID = "s19-hidden-" + UUID().uuidString
                    try await expectFailure {
                        _ = try await invoke("studio.edit", [
                            "projectID": id.uuidString, "expectedRevision": revision,
                            "operationsJSON": try json(["action": "editOriginal", "updates": [forbiddenKey: "nope"]]),
                        ], call)
                    }
                }
                #expect(try Data(contentsOf: originalURL) == pristineBytes)

                // 3. Commit to the original through the registered native tool.
                notifications.drain()
                call.toolCallID = "s19-apply-" + UUID().uuidString
                let receipt = try await invoke("studio.edit", [
                    "projectID": id.uuidString, "expectedRevision": revision,
                    "operationsJSON": try json(["action": "editOriginal", "updates": [target.key: target.next]]),
                ], call)
                let committedSHA = try #require(receipt["revision"] as? String)
                #expect(committedSHA != revision)
                #expect(receipt["canUndo"] as? Bool == true)
                let batchID = try #require(receipt["undoBatchID"] as? String)
                #expect(notifications.drain().contains(id), "Original commit must notify .floeStudioDocumentDidChange")
                try PersonalOfficeDocument.requireClosedForFileAction(projectID: id)

                // 4. Reopen from disk: non-empty edited content survives, untouched fields stay.
                let reopened = try OfficeDocumentService.inspect(url: originalURL)
                #expect(reopened.sha256 == committedSHA)
                #expect(reopened.fields.first { $0.id == target.key }?.text == target.next)
                #expect(reopened.kind.rawValue == format)
                if format == "pptx" {
                    #expect(reopened.fields.contains { $0.text == "Speaker only" })
                    #expect(reopened.fields.contains { $0.text == "Keep me" })
                }
                let reread = try await invoke("studio.read", ["projectID": id.uuidString], call)
                #expect(reread["revision"] as? String == committedSHA)
                let rereadState = try #require(JSONSerialization.jsonObject(with: Data((reread["contentJSON"] as? String ?? "").utf8)) as? Object)
                #expect(rereadState["canUndoOriginal"] as? Bool == true)

                // 5. Undo with a stale revision is refused; exact undo restores original bytes.
                call.toolCallID = "s19-undo-stale-" + UUID().uuidString
                try await expectFailure {
                    _ = try await invoke("studio.edit", [
                        "projectID": id.uuidString, "expectedRevision": revision,
                        "operationsJSON": try json(["action": "undoOfficeEdit", "batchID": batchID]),
                    ], call)
                }
                call.toolCallID = "s19-undo-" + UUID().uuidString
                let undone = try await invoke("studio.edit", [
                    "projectID": id.uuidString, "expectedRevision": committedSHA,
                    "operationsJSON": try json(["action": "undoOfficeEdit", "batchID": batchID]),
                ], call)
                #expect(undone["revision"] as? String == revision)
                #expect(try Data(contentsOf: originalURL) == pristineBytes)
                try PersonalOfficeDocument.requireClosedForFileAction(projectID: id)

                // 6. saveOfficeCopy remains intact and leaves the original untouched.
                if format == "docx" {
                    call.toolCallID = "s19-copy-" + UUID().uuidString
                    let copy = try await invoke("studio.edit", [
                        "projectID": id.uuidString, "expectedRevision": revision,
                        "operationsJSON": try json(["action": "saveOfficeCopy", "title": "Studio19 Copy", "updates": [target.key: "副本"]]),
                    ], call)
                    let copyRecord = try #require(copy["record"] as? Object)
                    let copyIDString = try #require(copyRecord["id"] as? String)
                    let copyID = try #require(UUID(uuidString: copyIDString))
                    harness.track(copyID)
                    #expect(copyID != id)
                    #expect(try Data(contentsOf: originalURL) == pristineBytes)
                    let copyURL = try await PersonalContentService.shared.originalFile(copyID)
                    #expect(try OfficeDocumentService.inspect(url: copyURL).fields.contains { $0.text == "副本" })
                }
            }
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test func mountedOfficeOwnerPreviewsCommitsAndUndoesOriginal() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let library = try await PersonalContentService.shared.library()
        let harness = try await TestHarness.start(environment: environment, title: "Studio19 Mounted Office")
        let context = harness.context
        func cleanup() async {
            await harness.cleanupRecords()
            await harness.finish()
        }
        do {
            var call = context
            call.toolCallID = "s19-mounted-create"
            let created = try await invoke("studio.create", ["kind": "document", "format": "docx", "title": "Mounted"], call)
            let createdRecord = try #require(created["record"] as? Object)
            let uuidString = try #require(createdRecord["id"] as? String)
            let uuid = try #require(UUID(uuidString: uuidString))
            harness.track(uuid)
            let location = try await library.resolve(uuid)
            let original = try await PersonalContentService.shared.originalFile(uuid)
            let page = try OfficeDocumentService.inspect(url: original)
            let baseline = try #require(page.sha256)
            let key = try #require(page.fields.first?.id)
            let owner = try await PersonalOfficeDocument.open(record: location.record, directory: location.url, url: original)
            let preview = try await owner.previewOriginalEdit(updates: [key: "Mounted edit"], expectedRevision: baseline) {}
            #expect(preview.changes.count == 1)
            #expect(owner.pendingEditPreview != nil)
            let receipt = try await owner.applyOriginalEdit(updates: [key: "Mounted edit"], expectedRevision: baseline) {}
            #expect(owner.pendingEditPreview == nil)
            #expect(try OfficeDocumentService.inspect(url: original).fields.first?.text == "Mounted edit")
            let undone = try await owner.undoOriginalEdit(expectedRevision: receipt.revision, batchID: receipt.undoBatchID) {}
            #expect(undone.revision == baseline)
            #expect(try OfficeDocumentService.inspect(url: original).fields.first?.text == page.fields.first?.text)
            #expect(await owner.close())
            try PersonalOfficeDocument.requireClosedForFileAction(projectID: uuid)
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test func nonEmptyFloeworkProjectSyncedByNotificationReopensWithOfficeEdit() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        let harness = try await TestHarness.start(environment: environment, title: "Studio19 Floework QA")
        let context = harness.context
        let library = try await PersonalContentService.shared.library()
        var projectSession: StudioProjectSession?
        func cleanup() async {
            projectSession?.retire()
            center.closeCurrentWorkspace()
            await harness.cleanupRecords()
            await harness.finish()
        }
        do {
            var call = context
            call.toolCallID = "s19-floework-create"
            let created = try await invoke("studio.create", ["kind": "document", "format": "pptx", "title": "Studio19 工程"], call)
            let createdRecord = try #require(created["record"] as? Object)
            let idString = try #require(createdRecord["id"] as? String)
            let id = try #require(UUID(uuidString: idString))
            harness.track(id)
            let record = try await library.resolve(id).record
            let original = try await PersonalContentService.shared.originalFile(id)
            let seed = original.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Seed.pptx")
            try OfficeDocumentBuilder.createPresentation(at: seed, title: "工程演示", slides: [.init(title: "初始标题", bullets: ["要点 A", "要点 B"])])
            _ = try FileManager.default.replaceItemAt(original, withItemAt: seed)

            let conversationID = try #require(context.conversationID)
            try await center.openTaskWorkspace(conversationID: conversationID)
            let scope = try WorkspaceFileActionScope(center: center)
            let path = try await WorkspaceProfessionalProject.create(record, name: "演示", parent: "文档", scope: scope, center: center)
            let project = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
            let session = try center.attachStudio(project)
            projectSession = session
            session.begin()
            let initialDigest = project.binding.digest

            let read = try await invoke("studio.read", ["projectID": id.uuidString], call)
            let revision = try #require(read["revision"] as? String)
            let state = try #require(JSONSerialization.jsonObject(with: Data((read["contentJSON"] as? String ?? "").utf8)) as? Object)
            let key = try #require((state["fields"] as? [Object])?.first?["id"] as? String)
            call.toolCallID = "s19-floework-edit"
            let receipt = try await invoke("studio.edit", [
                "projectID": id.uuidString, "expectedRevision": revision,
                "operationsJSON": try json(["action": "editOriginal", "updates": [key: "工程标题已更新"]]),
            ], call)
            #expect(receipt["canUndo"] as? Bool == true)

            for _ in 0..<100 {
                if session.state == .saved && project.binding.digest != initialDigest { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(session.state == .saved)
            #expect(project.binding.digest != initialDigest)
            await session.end()

            center.closeCurrentWorkspace()
            try await center.openTaskWorkspace(conversationID: conversationID)
            let nextScope = try WorkspaceFileActionScope(center: center)
            let reopened = try await WorkspaceProfessionalProject.open(path, center: center, scope: nextScope)
            #expect(reopened.record.id == id)
            let restored = try await PortableWorkOriginal.restore(file: nextScope.root.appendingPathComponent(path))
            harness.track(restored.0.id)
            let restoredURL = try await PersonalContentService.shared.originalFile(restored.0.id)
            let reopenedDeck = try OfficeDocumentService.inspect(url: restoredURL)
            #expect(try OfficeOutputSnapshot.capture(url: restoredURL).slideCount == 1)
            #expect(reopenedDeck.fields.contains { $0.text == "工程标题已更新" })
            #expect(reopenedDeck.fields.contains { $0.text == "要点 A" })
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    @Test func registeredTextPreviewHistoryRecoveryAndReopen() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let harness = try await TestHarness.start(environment: environment, title: "Studio19 Text QA")
        let context = harness.context
        func cleanup() async {
            await harness.cleanupRecords()
            await harness.finish()
        }
        do {
            var call = context
            call.toolCallID = "s19-text-create"
            let created = try await invoke("studio.create", ["kind": "document", "format": "md", "title": "笔记"], call)
            let createdRecord = try #require(created["record"] as? Object)
            let uuidString = try #require(createdRecord["id"] as? String)
            let uuid = try #require(UUID(uuidString: uuidString))
            harness.track(uuid)
            let url = try await PersonalContentService.shared.originalFile(uuid)
            let initial = "# 标题\n\n## 背景\n初始内容\n"
            try Data(initial.utf8).write(to: url, options: .atomic)

            let read = try await invoke("studio.read", ["projectID": uuid.uuidString], call)
            let rev1 = try #require(read["revision"] as? String)
            let state1 = try #require(JSONSerialization.jsonObject(with: Data((read["contentJSON"] as? String ?? "").utf8)) as? Object)
            let outline1 = try #require(state1["outline"] as? [Object])
            #expect(outline1.map { $0["title"] as? String } == ["标题", "背景"])
            #expect(state1["historyCount"] as? Int == 0)

            let updated = "# 标题\n\n## 背景\n修订内容\n\n## 结论\n完成\n"
            call.toolCallID = "s19-text-preview"
            let preview = try await invoke("studio.edit", [
                "projectID": uuid.uuidString, "expectedRevision": rev1,
                "operationsJSON": try json(["action": "previewTextEdit", "text": updated]),
            ], call)
            #expect(preview["revision"] as? String == rev1)
            let previewDiff = try #require(preview["diff"] as? Object)
            #expect((previewDiff["addedLines"] as? Int ?? 0) >= 3)
            #expect(try String(contentsOf: url, encoding: .utf8) == initial)

            call.toolCallID = "s19-text-replace"
            let replaced = try await invoke("studio.edit", [
                "projectID": uuid.uuidString, "expectedRevision": rev1,
                "operationsJSON": try json(["action": "replace", "text": updated]),
            ], call)
            #expect(try String(contentsOf: url, encoding: .utf8) == updated)
            let opResult = try #require(replaced["operationResult"] as? Object)
            let rev2 = try #require(opResult["revision"] as? String)
            #expect(rev2 != rev1)

            call.toolCallID = "s19-text-append"
            let appended = try await invoke("studio.edit", [
                "projectID": uuid.uuidString, "expectedRevision": rev2,
                "operationsJSON": try json(["action": "append", "text": "\n补充一行。\n"]),
            ], call)
            let rev3 = try #require(appended["revision"] as? String)
            #expect(rev3 != rev2)

            call.toolCallID = "s19-text-history"
            let history = try await invoke("studio.run", [
                "projectID": uuid.uuidString, "action": "history",
                "inputJSON": try json(["expectedRevision": rev3]),
            ], call)
            #expect(history["canUndo"] as? Bool == true)
            let items = try #require(history["items"] as? [Object])
            #expect(items.count >= 2)
            // History is newest first. Restore the exact pre-append content.
            let firstEntry = try #require(items.compactMap { $0["entry"] as? Object }.first { ($0["sha256"] as? String) == rev2 })
            let snapshotID = try #require(firstEntry["id"] as? String)

            call.toolCallID = "s19-text-undo-stale"
            try await expectFailure {
                _ = try await invoke("studio.run", [
                    "projectID": uuid.uuidString, "action": "undo",
                    "inputJSON": try json(["expectedRevision": rev1, "snapshotID": snapshotID]),
                ], call)
            }

            call.toolCallID = "s19-text-undo"
            let undone = try await invoke("studio.run", [
                "projectID": uuid.uuidString, "action": "undo",
                "inputJSON": try json(["expectedRevision": rev3, "snapshotID": snapshotID]),
            ], call)
            let restoredRevision = try #require(undone["revision"] as? String)
            #expect(restoredRevision != rev3)
            // Close and reopen from disk to prove the non-empty recovery persisted.
            let reopened = try PersonalTextDocument.open(url: url, projectID: uuid)
            #expect(reopened.text == updated)
            #expect(reopened.outline.map(\.title) == ["标题", "背景", "结论"])
            #expect(await reopened.close())
            try PersonalTextDocument.requireClosedForFileAction(projectID: uuid)
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }

    // MARK: - Harness

    private final class NotificationBox: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [UUID] = []
        func append(_ id: UUID) { lock.lock(); ids.append(id); lock.unlock() }
        func drain() -> [UUID] { lock.lock(); defer { lock.unlock() }; let copy = ids; ids = []; return copy }
    }

    @MainActor private final class TestHarness {
        let environment: AppEnvironment
        let context: ToolContext
        private let lease: WorkspaceCenter.TaskRootLease
        private var records: [UUID] = []

        private init(environment: AppEnvironment, context: ToolContext, lease: WorkspaceCenter.TaskRootLease) {
            self.environment = environment; self.context = context; self.lease = lease
        }

        static func start(environment: AppEnvironment, title: String) async throws -> TestHarness {
            let conversationID = UUID(), runID = UUID(), now = Date()
            try await environment.conversationStore.saveConversation(.init(id: conversationID, title: title, createdAt: now, updatedAt: now))
            let workspace = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: conversationID, title: title)
            let lease = try await environment.workspaceCenter.acquireTaskRoot(workspace, conversationID: conversationID)
            do {
                try await environment.runStore.saveRun(.init(id: runID, conversationID: conversationID, state: "executing",
                                                             goal: title, startedAt: now))
                var context = ToolContext(runID: runID, toolCallID: "s19-init", allowedToolNames: StudioCoordinator.names,
                                          workspaceRootURL: lease.url, cancellation: CancellationToken(), conversationID: conversationID)
                context.frozenEffectiveCatalogNames = StudioCoordinator.names
                context.approvalGrantID = UUID() // Trusted test host grant; never model-minted.
                return TestHarness(environment: environment, context: context, lease: lease)
            } catch {
                lease.release()
                throw error
            }
        }

        func track(_ id: UUID) { records.append(id) }

        func cleanupRecords() async {
            let library = try? await PersonalContentService.shared.library()
            for id in records.reversed() {
                if let current = try? await library?.resolve(id) {
                    try? await PersonalLibraryFileActions.delete(current.record, environment: environment)
                }
            }
            records.removeAll()
        }

        func finish() async {
            _ = await RuntimeAuthorityStore.shared.revoke(runID: context.runID)
            try? await environment.runStore.updateRunState(id: context.runID, state: "completed", endedAt: Date())
            if let conversationID = context.conversationID {
                try? await environment.conversationStore.deleteConversation(id: conversationID)
            }
            lease.release()
            if let root = context.workspaceRootURL { try? FileManager.default.removeItem(at: root) }
        }
    }

    private func expectFailure(_ body: () async throws -> Void) async {
        do {
            try await body()
            Issue.record("Expected the guarded operation to be refused")
        } catch {
            // Expected refusal; state assertions in the caller verify no mutation.
        }
    }

    private func json(_ value: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys]), as: UTF8.self)
    }

    private func invoke(_ name: String, _ args: [String: Any], _ context: ToolContext) async throws -> Object {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: args), context: context)
        let bytes = Data((output.capturedOutput ?? output.summary).utf8)
        #expect(StudioToolOutput.hash(bytes) == output.fullOutputSHA256)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? Object)
    }
}
#endif
