// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import AVFoundation
import Foundation
import Testing
import FloeCore
import FloeDocuments
import FloePersistence
import FloeTools
import FloeWorkbench
import FloeMusicCore
@testable import FloeApp

@Suite("Registered native selection targeting", .serialized)
@MainActor struct StudioNativeSelectionContractTests {
    private func invoke(_ name: String, _ args: [String: Any], _ context: ToolContext) async throws -> [String: Any] {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: args), context: context)
        let bytes = Data((output.capturedOutput ?? output.summary).utf8)
        #expect(StudioToolOutput.hash(bytes) == output.fullOutputSHA256)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }
    private func json(_ value: [String: Any]) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: value), as: UTF8.self) }
    private func contexts(_ body: @MainActor (ToolContext, ToolContext) async throws -> Void) async throws {
        let environment = FloeAgentApp.liveEnvironment; try await environment.ensureDurableAutomationReady()
        var ids: [UUID] = [], contexts: [ToolContext] = [], leases: [WorkspaceCenter.TaskRootLease] = []
        func cleanup() async {
            for lease in leases { lease.release(); try? FileManager.default.removeItem(at: lease.url) }
            for id in ids { try? await environment.conversationStore.deleteConversation(id: id) }
        }
        do {
            for _ in 0..<2 {
                let id = UUID(), runID = UUID(), now = Date(); ids.append(id)
                try await environment.conversationStore.saveConversation(.init(id: id, title: "N13 audio contract", createdAt: now, updatedAt: now))
                try await environment.conversationStore.setArchived(id: id, archived: true)
                let workspace = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: id, title: "N13 audio contract")
                let lease = try await environment.workspaceCenter.acquireTaskRoot(workspace, conversationID: id); leases.append(lease)
                try await environment.runStore.saveRun(.init(id: runID, conversationID: id, state: "executing", goal: "Observe native audio", startedAt: now))
                var context = ToolContext(runID: runID, toolCallID: "n13-fixture", allowedToolNames: StudioCoordinator.names,
                    workspaceRootURL: lease.url, cancellation: CancellationToken(), conversationID: id)
                context.frozenEffectiveCatalogNames = StudioCoordinator.names
                context.approvalGrantID = UUID() // Trusted fixture host only; never a model-minted grant.
                contexts.append(context)
            }
            try await body(contexts[0], contexts[1]); await cleanup()
        } catch { await cleanup(); throw error }
    }
    private func withOriginal(_ kind: String, context original: ToolContext,
                              body: @MainActor (UUID, URL, ToolContext) async throws -> Void) async throws {
        var context = original; context.toolCallID = "n13-create-" + UUID().uuidString
        let created = try await invoke("studio.create", ["kind": kind, "title": "N13 audio \(UUID().uuidString.prefix(8))"], context)
        let text = try #require((created["record"] as? [String: Any])?["id"] as? String), id = try #require(UUID(uuidString: text))
        let library = try await PersonalContentService.shared.library(), location = try await library.resolve(id)
        context.approvalGrantID = nil
        do {
            try await body(id, location.url, context)
            try await PersonalLibraryFileActions.delete(try await library.resolve(id).record, environment: FloeAgentApp.liveEnvironment)
        } catch {
            if let current = try? await library.resolve(id) { try? await PersonalLibraryFileActions.delete(current.record, environment: FloeAgentApp.liveEnvironment) }
            throw error
        }
    }

    private func mutate(_ id: UUID, _ toolID: String, _ input: [String: Any], context original: ToolContext) async throws {
        var context = original; context.approvalGrantID = UUID(); context.toolCallID = "n13-edit-" + UUID().uuidString
        _ = try await invoke("studio.media", ["projectID": id.uuidString, "toolID": toolID, "inputJSON": json(input)], context)
    }
    private func fence(_ id: UUID, context: ToolContext) async throws -> String {
        let read = try await invoke("studio.read", ["projectID": id.uuidString, "limit": 1], context)
        let selection = try #require(read["liveSelection"] as? [String: Any])
        #expect(selection["status"] as? String == "existingNativeSession")
        return try #require((selection["media"] as? [String: Any])?["selectionFence"] as? String)
    }

    @Test func officeProjectionOmitsHiddenAndUnresolvedCellsAndRefusesWritesToThem() throws {
        let part = "xl/worksheets/sheet1.xml", hidden = "xl/worksheets/sheet2.xml"
        let sheets = [
            OfficeWorkbookSheetPreview(name: "Public", visibility: .visible, target: part, section: "Sheet 1",
                hiddenRows: [2], hiddenColumnSpans: [.init(first: 3, last: Int.max)]),
            OfficeWorkbookSheetPreview(name: "Hidden", visibility: .veryHidden, target: hidden, section: "Sheet 2")
        ]
        let ids = [part + "|c|A1", part + "|c|B2", part + "|c|C1", hidden + "|c|A1"]
        var snapshot = OfficeDocumentSnapshot(kind: .workbook, fields: ids.map {
            OfficeEditableField(id: $0, section: "", label: "", text: $0)
        }, packageEntries: 4, packageBytes: 256, sha256: String(repeating: "a", count: 64),
            workbookPreview: .init(sheets: sheets))
        let page = try StudioOfficePage.project(snapshot, fileName: "QA.xlsx", updates: [part + "|c|B1": "new"])
        #expect(page.partial && page.sheets.count == 1)
        #expect(page.fields.map(\.id) == [ids[0]])
        for id in ids.dropFirst() {
            #expect(throws: PersonalContentError.self) {
                _ = try StudioOfficePage.project(snapshot, fileName: "QA.xlsx", updates: [id: "hidden"])
            }
        }
        snapshot.workbookPreview = nil
        let unresolved = try StudioOfficePage.project(snapshot, fileName: "QA.xlsx", updates: [:])
        #expect(unresolved.partial && unresolved.fields.isEmpty && unresolved.sheets.isEmpty)
    }

    @Test func officeAssistantCopiesReopenWithEditsAndLeaveAllThreeOriginalsIntact() async throws {
        try await contexts { original, stranger in
            let library = try await PersonalContentService.shared.library()
            var ids: [UUID] = []
            func cleanup() async throws {
                for id in ids.reversed() {
                    try await PersonalLibraryFileActions.delete(try await library.resolve(id).record, environment: FloeAgentApp.liveEnvironment)
                }
            }
            do {
                for format in ["docx", "xlsx", "pptx"] {
                    var call = original
                    call.toolCallID = "office-original-" + format
                    let created = try await invoke("studio.create", ["kind": "document", "format": format, "title": "Office \(format)"], call)
                    let record = try #require(created["record"] as? [String: Any])
                    let id = try #require(record["id"] as? String)
                    let uuid = try #require(UUID(uuidString: id))
                    ids.append(uuid)
                    let url = try await PersonalContentService.shared.originalFile(uuid)
                    let before = try Data(contentsOf: url)
                    let page = try await invoke("studio.read", ["projectID": id], call)
                    let revision = try #require(page["revision"] as? String)
                    #expect(revision == StudioToolOutput.hash(before))
                    let content = try #require(page["contentJSON"] as? String)
                    let saved = try #require(JSONSerialization.jsonObject(with: Data(content.utf8)) as? [String: Any])
                    #expect(saved["format"] as? String == format)
                    let key: String
                    if format == "xlsx" {
                        let sheets = try #require(saved["sheets"] as? [[String: String]])
                        key = try #require(sheets.first?["part"]) + "|c|B2"
                    } else {
                        let fields = try #require(saved["fields"] as? [[String: String]])
                        key = try #require(fields.first?["id"])
                    }
                    let value = "已复核-" + format
                    let operations = try json(["action": "saveOfficeCopy", "title": "Review \(format)", "updates": [key: value]])
                    var args = ["projectID": id, "expectedRevision": "wrong", "operationsJSON": operations]
                    call.toolCallID = "office-copy-" + format
                    await #expect(throws: (any Error).self) { _ = try await invoke("studio.edit", args, call) }
                    args["expectedRevision"] = revision
                    var restricted = call
                    restricted.frozenEffectiveCatalogNames = ["studio.edit", "studio.read"]
                    await #expect(throws: (any Error).self) { _ = try await invoke("studio.edit", args, restricted) }
                    let copy = try await invoke("studio.edit", args, call)
                    let output = try #require(copy["record"] as? [String: Any])
                    let newID = try #require(output["id"] as? String)
                    try #require(newID != id)
                    ids.append(try #require(UUID(uuidString: newID)))
                    let replay = try await invoke("studio.edit", args, call)
                    #expect((replay["record"] as? [String: Any])?["id"] as? String == newID)
                    let reopened = try await invoke("studio.read", ["projectID": newID], call)
                    let text = try #require(reopened["contentJSON"] as? String)
                    #expect(text.contains(value))
                    #expect(try Data(contentsOf: url) == before)
                    await #expect(throws: (any Error).self) { _ = try await invoke("studio.read", ["projectID": newID], stranger) }
                }
            } catch {
                try? await cleanup()
                throw error
            }
            try await cleanup()
        }
    }

    @Test func registeredTextReadAndAppendLeaveNoPhantomEditorAndRespectLiveInput() async throws {
        try await contexts { context, _ in
            try await withOriginal("document", context: context) { id, _, original in
                var call = original
                let url = try await PersonalContentService.shared.originalFile(id)
                let before = try String(contentsOf: url, encoding: .utf8)
                let page = try await invoke("studio.read", ["projectID": id.uuidString], call)
                let revision = try #require(page["revision"] as? String)
                try PersonalTextDocument.requireClosedForFileAction(projectID: id)
                call.approvalGrantID = UUID()
                call.toolCallID = "append-" + UUID().uuidString
                let edit: [String: Any] = ["projectID": id.uuidString, "expectedRevision": revision,
                    "operationsJSON": try json(["action": "append", "text": "Reviewed"])]
                _ = try await invoke("studio.edit", edit, call)
                try PersonalTextDocument.requireClosedForFileAction(projectID: id)
                #expect(try String(contentsOf: url, encoding: .utf8) == before + "Reviewed")

                let editor = try PersonalTextDocument.open(url: url, projectID: id)
                let read = try await invoke("studio.read", ["projectID": id.uuidString], call)
                let outdated = try #require(read["revision"] as? String)
                editor.setText("Manual draft")
                do {
                    try await PersonalTextDocument.applyAssistantEdit(url: url, projectID: id, expectedRevision: outdated,
                        text: "Lost edit", append: false, checkCancellation: {})
                    Issue.record("A stale assistant edit replaced live input")
                } catch PersonalContentError.changedDocument {}
                #expect(editor.text == "Manual draft")
                let current = try await invoke("studio.read", ["projectID": id.uuidString], call)
                let fresh = try #require(current["revision"] as? String)
                call.toolCallID = "append-live-" + UUID().uuidString
                _ = try await invoke("studio.edit", ["projectID": id.uuidString, "expectedRevision": fresh,
                    "operationsJSON": try json(["action": "append", "text": " + assistant"])], call)
                #expect(editor.text == "Manual draft + assistant")
                #expect(await editor.close())
                #expect(try String(contentsOf: url, encoding: .utf8) == "Manual draft + assistant")
                try PersonalTextDocument.requireClosedForFileAction(projectID: id)
            }
        }
    }

    @Test func failedTextAssistantCommitDoesNotReplaceDraftOrExternalBytes() async throws {
        try await contexts { context, _ in
            try await withOriginal("document", context: context) { id, _, _ in
                let url = try await PersonalContentService.shared.originalFile(id)
                let editor = try PersonalTextDocument.open(url: url, projectID: id)
                let original = editor.text
                editor.setText("Unsaved")
                let revision = StudioToolOutput.hash(Data(editor.text.utf8))
                try Data("Concurrent".utf8).write(to: url, options: .atomic)
                do {
                    try await PersonalTextDocument.applyAssistantEdit(url: url, projectID: id, expectedRevision: revision,
                        text: "Must not be saved", append: false, checkCancellation: {})
                    Issue.record("An external change must reject the commit")
                } catch PersonalContentError.changedDocument {}
                #expect(editor.text == "Unsaved")
                #expect(try String(contentsOf: url, encoding: .utf8) == "Concurrent")
                try Data(original.utf8).write(to: url, options: .atomic)
                #expect(await editor.close())
                #expect(try String(contentsOf: url, encoding: .utf8) == "Unsaved")
            }
        }
    }

    @Test func registeredMediaTargetsExplicitObjectAndRefusesUnknownOrChangedSelection() async throws {
        try await contexts { context, _ in
            try await withOriginal("image", context: context) { id, root, context in
                let session = try await PersonalMediaFactory.session(id: id, directory: root)
                for color in ["#112233", "#445566"] {
                    try await mutate(id, "image.fill", ["expectedRevision": String(session.document.revision), "color": color], context: context)
                }
                let first = try #require(session.document.layers.first), second = try #require(session.document.layers.last)
                #expect(first.id != second.id)
                session.select(first)
                let before = session.document
                let disk = session.store.projectURL(id: id), beforeBytes = try Data(contentsOf: disk)
                for extra in [[:], ["objectID": UUID().uuidString]] as [[String: Any]] {
                    var input: [String: Any] = ["expectedRevision": String(before.revision), "number": 45]
                    input.merge(extra) { _, new in new }
                    do { try await mutate(id, "image.rotate", input, context: context); Issue.record("An unbound/unknown target fell back to UI selection") } catch {}
                    let unchangedBytes = try Data(contentsOf: disk)
                    #expect(session.document == before && unchangedBytes == beforeBytes)
                }
                try await mutate(id, "image.rotate", ["expectedRevision": String(before.revision), "objectID": second.id.uuidString, "number": 45], context: context)
                #expect(session.document.layer(first.id)?.transform.rotationDegrees == first.transform.rotationDegrees)
                #expect(session.document.layer(second.id)?.transform.rotationDegrees == second.transform.rotationDegrees + 45)
                #expect(session.selectedLayerID == first.id, "Explicit model targeting must not select a different user layer")
                let oldFence = try await fence(id, context: context), current = session.document
                session.select(try #require(session.document.layer(second.id)))
                do {
                    try await mutate(id, "image.rotate", ["expectedRevision": String(current.revision), "selectionFence": oldFence, "number": 30], context: context)
                    Issue.record("A stale selection fence edited the newly selected layer")
                } catch {}
                #expect(session.document == current)
                let freshFence = try await fence(id, context: context)
                try await mutate(id, "image.rotate", ["expectedRevision": String(current.revision), "selectionFence": freshFence, "number": 30], context: context)
                #expect(session.document.layer(second.id)?.transform.rotationDegrees == second.transform.rotationDegrees + 75)
                let retained = session.document
                do {
                    try await mutate(id, "image.merge-layer", ["expectedRevision": String(retained.revision), "selectionFence": try await fence(id, context: context)], context: context)
                    Issue.record("A model merge implicitly picked the last two layers")
                } catch {}
                #expect(session.document == retained)
            }
        }
    }

    @Test func registeredMusicReadDoesNotCreateDefaultSelectionAndReportsActualNativeClip() async throws {
        try await contexts { context, _ in
            try await withOriginal("music", context: context) { id, root, context in
                for _ in 0..<2 {
                    let value = try await invoke("studio.read", ["projectID": id.uuidString, "limit": 1], context)
                    #expect((value["liveSelection"] as? [String: Any])?["status"] as? String == "noExistingNativeSession")
                    #expect(try MusicProjectSession.existingForAudioObservation(id: id, directory: root.appendingPathComponent("Music")) == nil)
                }
                let session = try await MusicProjectSession.open(id: id, directory: root.appendingPathComponent("Music"), environment: FloeAgentApp.liveEnvironment)
                var editing = context; editing.approvalGrantID = UUID(); editing.toolCallID = "n13-insert-real-midi"
                let operations = try StudioTypedEditExamples.encode(StudioTypedEditExamples.musicOperations(ticksPerQuarter: session.document.tempoMap.ticksPerQuarter))
                _ = try await invoke("studio.edit", ["projectID": id.uuidString, "expectedRevision": String(session.document.revision), "operationsJSON": operations], editing)
                let track = try #require(session.document.tracks.first), clip = try #require(track.clips.first)
                session.selectedTrack = track.id; session.selectedClip = clip.id; session.playheadSeconds = 0.25; session.looping = true
                let before = session.document
                let read = try await invoke("studio.read", ["projectID": id.uuidString, "limit": 1], context)
                let projection = try #require((read["liveSelection"] as? [String: Any])?["music"] as? [String: Any])
                #expect((projection["selectedTrackID"] as? [String: Any])?["rawValue"] as? String == track.id.rawValue)
                #expect((projection["selectedClipID"] as? [String: Any])?["rawValue"] as? String == clip.id.rawValue)
                #expect(projection["playheadSeconds"] as? Double == 0.25 && projection["looping"] as? Bool == true)
                #expect(session.document == before && !session.isPlaying && !session.isRendering)
                #expect(try await session.repository.load(projectID: before.id) == before)
            }
        }
    }
}
#endif
