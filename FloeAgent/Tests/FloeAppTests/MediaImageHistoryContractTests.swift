// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import CoreGraphics
import ImageIO
import Testing
import FloeCore
import FloeModels
import FloePersistence
import FloeSecurity
import FloeTools
import FloeWorkbench
@testable import FloeApp

@Suite("Managed media saved-history contracts", .serialized)
@MainActor struct MediaImageHistoryContractTests {
    @MainActor private struct Fixture: Sendable {
        let root: URL
        let session: MediaV2Session
        let authority: StudioDocumentAccess
        let taskID: UUID
        var projectURL: URL { session.store.projectURL(id: session.id) }
        func validate(taskID: UUID, editing: Bool) async throws {
            guard try await authority.canAccess(conversationID: taskID, projectID: session.id, editing: editing) else {
                throw FloeError.validationFailed("This task does not own the original")
            }
        }
    }
    @MainActor private final class InterleavingState {
        var committedBytes: Data?
        var ownerChecks = 0
        var publications = 0
    }

    private func fixture() async throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("media-history-\(UUID())")
        let media = PersonalMediaFactory.mediaRoot(directory: root)
        try FileManager.default.createDirectory(at: media.appendingPathComponent("Assets"), withIntermediateDirectories: true)
        let store = MediaProjectStore(directory: media.appendingPathComponent("Projects"))
        let id = UUID(), taskID = UUID()
        let project = try MediaPreparedUpgrade.upgrade(MediaProject(id: id, kind: .image, name: "History fixture",
            canvas: .init(width: 64, height: 48), ownerKind: "files", ownerID: id, taskWorkspacePath: media.path))
        try await store.save(project)
        let session = try await PersonalMediaFactory.session(id: id, directory: root)
        let authority = try StudioDocumentAccess(root: root.appendingPathComponent("Authority"))
        try await authority.finishCreation(conversationID: taskID, projectID: id)
        return .init(root: root, session: session, authority: authority, taskID: taskID)
    }
    private func request(_ action: StudioMediaHistoryAction, revision: Int64, groupID: UUID? = nil, limit: Int = 20) throws -> StudioMediaHistoryRequest {
        var value: [String:Any] = ["expectedRevision": String(revision), "limit": limit]
        if let groupID { value["groupID"] = groupID.uuidString }
        let data = try JSONSerialization.data(withJSONObject: value)
        return try StudioMediaHistory.decode(String(decoding: data, as: UTF8.self), action: action)
    }
    private func invoke(_ action: StudioMediaHistoryAction, fixture: Fixture, revision: Int64,
                        taskID: UUID? = nil, groupID: UUID? = nil, limit: Int = 20,
                        cancellation: CancellationToken = CancellationToken()) async throws -> StudioMediaHistoryReceipt {
        let value = try request(action, revision: revision, groupID: groupID, limit: limit)
        return try await StudioMediaHistory.perform(action: action, request: value, projectID: fixture.session.id,
            directory: fixture.root, expectedKind: .image,
            cancellation: cancellation, validateOwner: {
                try await fixture.validate(taskID: taskID ?? fixture.taskID, editing: action.isMutation)
            })
    }

    @Test func savedMediaEditHistoryUndoRedoKeepsProjectAndRefusesStaleOrForeignRequests() async throws {
        let f = try await fixture()
        defer { f.session.stopPlayback(); try? FileManager.default.removeItem(at: f.root) }
        let id = f.session.id
        let layer = MediaPreparedLayer(name: "Saved editable text", content: .text(.init(text: "History payload sentinel", fontSize: 8)))
        let edit = try await PersonalMediaFactory.apply(id: id, directory: f.root,
            operations: [.init(action: .insertLayer(layer: layer, parentID: nil, index: nil))], expectedRevision: f.session.document.revision)
        let editedRevision = f.session.document.revision
        let history = try await invoke(.history, fixture: f, revision: editedRevision, limit: 1)
        #expect(history.projectID == id && history.history.canUndo && !history.history.canRedo)
        #expect(history.history.nextUndoGroupID == edit.groupID && history.history.groups.count == 1)
        let before = try Data(contentsOf: f.projectURL)
        do {
            _ = try await invoke(.undo, fixture: f, revision: editedRevision, taskID: UUID())
            Issue.record("A foreign task undid the original")
        } catch { }
        #expect(try Data(contentsOf: f.projectURL) == before)

        let undo = try await invoke(.undo, fixture: f, revision: editedRevision, groupID: edit.groupID)
        #expect(undo.performedGroupID == edit.groupID && undo.committedRevision == undo.revision)
        #expect(f.session.id == id && f.session.document.layer(layer.id) == nil)
        #expect(undo.history.canRedo && undo.history.nextRedoGroupID == edit.groupID)
        let coldStore = MediaProjectStore(directory: f.session.root.appendingPathComponent("Projects"))
        let undone = try #require(try await coldStore.loadProject(id: id))
        #expect(undone.prepared?.layer(layer.id) == nil && undone.preparedJournal?.entry(edit.groupID)?.status == .undone)
        let undoneBytes = try Data(contentsOf: f.projectURL)
        do {
            _ = try await invoke(.redo, fixture: f, revision: editedRevision, groupID: edit.groupID)
            Issue.record("A stale revision redid the original")
        } catch { }
        #expect(try Data(contentsOf: f.projectURL) == undoneBytes)

        let redo = try await invoke(.redo, fixture: f, revision: f.session.document.revision, groupID: edit.groupID)
        #expect(redo.projectID == id && redo.performedGroupID == edit.groupID)
        #expect(f.session.document.layer(layer.id)?.content == layer.content)
        let reopened = try #require(try await coldStore.loadProject(id: id))
        #expect(reopened.id == id && reopened.prepared?.layer(layer.id)?.content == layer.content)
        #expect(reopened.preparedJournal?.entry(edit.groupID)?.status == .committed)
    }

    @Test func historyAtomicRevisionAndCancellationRefuseWithoutUndoingOrOverwriting() async throws {
        let f = try await fixture()
        defer { f.session.stopPlayback(); try? FileManager.default.removeItem(at: f.root) }
        let layer = MediaPreparedLayer(name: "Original", content: .strokes(.init()))
        let edit = try await f.session.apply([.init(action: .insertLayer(layer: layer, parentID: nil, index: nil))])
        let oldRevision = f.session.document.revision
        let other = MediaPreparedLayer(name: "Interleaved edit", content: .strokes(.init()))
        let state = InterleavingState()
        let input = try request(.undo, revision: oldRevision, groupID: edit.groupID)
        do {
            _ = try await StudioMediaHistory.perform(action: .undo, request: input, projectID: f.session.id,
                directory: f.root, expectedKind: .image,
                cancellation: CancellationToken(), validateOwner: {
                    try await f.validate(taskID: f.taskID, editing: true)
                    state.ownerChecks += 1
                    guard state.ownerChecks == 2 else { return }
                    // Real same-coordinator change after the caller's revision
                    // check proves the inner document-gate CAS is required.
                    _ = try await f.session.coordinator.applyUserOperations([.init(action: .insertLayer(layer: other, parentID: nil, index: nil))], to: f.session.id)
                    state.committedBytes = try Data(contentsOf: f.projectURL)
                })
            Issue.record("Undo accepted a revision changed while validating ownership")
        } catch { }
        #expect(try Data(contentsOf: f.projectURL) == state.committedBytes)
        try await f.session.reload()
        #expect(f.session.document.layer(layer.id) != nil && f.session.document.layer(other.id) != nil)
        #expect(f.session.project.preparedJournal?.entry(edit.groupID)?.status == .committed)
        #expect(!f.session.saving)

        let before = try Data(contentsOf: f.projectURL)
        let cancellation = CancellationToken()
        let current = try request(.undo, revision: f.session.document.revision)
        do {
            _ = try await StudioMediaHistory.perform(action: .undo, request: current, projectID: f.session.id,
                directory: f.root, expectedKind: .image,
                cancellation: cancellation, validateOwner: {
                    try await f.validate(taskID: f.taskID, editing: true)
                    cancellation.cancel()
                })
            Issue.record("Cancelled history operation committed")
        } catch { }
        #expect(try Data(contentsOf: f.projectURL) == before && !f.session.saving)
        do {
            _ = try await invoke(.undo, fixture: f, revision: f.session.document.revision, groupID: UUID())
            Issue.record("An unknown/non-boundary group was restored")
        } catch { }
        #expect(try Data(contentsOf: f.projectURL) == before)
    }

    @Test func historyPayloadAndPoliciesStayBoundedAndMutationScoped() async throws {
        let f = try await fixture()
        defer { f.session.stopPlayback(); try? FileManager.default.removeItem(at: f.root) }
        for index in 0..<2 {
            let layer = MediaPreparedLayer(name: "Private content \(index)", content: .text(.init(text: "Payload must not enter history \(index)", fontSize: 8)))
            _ = try await f.session.apply([.init(action: .insertLayer(layer: layer, parentID: nil, index: nil))])
        }
        let before = try Data(contentsOf: f.projectURL)
        let observation = InterleavingState()
        f.session.onCommit = { _ in observation.publications += 1 }
        let selected = f.session.selectedLayerID
        let result = try await invoke(.history, fixture: f, revision: f.session.document.revision, limit: 1)
        #expect(result.performedGroupID == nil && result.history.totalGroups == 2 && result.history.truncated)
        #expect(result.history.groups.count == 1 && result.history.groups[0].operationCount == 1)
        let encoded = try JSONEncoder().encode(result)
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(!text.contains("Payload must not enter") && !text.contains("changes") && !text.contains("operationIDs"))
        #expect(try Data(contentsOf: f.projectURL) == before)
        #expect(observation.publications == 0 && f.session.selectedLayerID == selected)
        for json in ["{}", #"{"expectedRevision":-1}"#, #"{"expectedRevision":true}"#, #"{"expectedRevision":"0","limit":51}"#, #"{"expectedRevision":"0","limit":0}"#, #"{"expectedRevision":"0","path":"/tmp/elsewhere"}"#] {
            do { _ = try StudioMediaHistory.decode(json, action: .history); Issue.record("Malformed/path-shaped history input was accepted") } catch { }
        }
        let valid = try JSONSerialization.data(withJSONObject: ["expectedRevision": String(f.session.document.revision)])
        for action in ["history", "undo", "redo"] {
            let arguments: [String:Any] = ["projectID": f.session.id.uuidString, "action": action, "inputJSON": String(decoding: valid, as: UTF8.self)]
            let role = OrdinaryDocumentActionProfile.role(forToolName: "studio.run", arguments: arguments)
            let targets = TypedMutationContract.specs(for: "studio.run", arguments: arguments)
            if action == "history" {
                #expect(role == .readOnly && targets.isEmpty)
            } else {
                #expect(role == nil && targets.count == 1)
                #expect(targets.first?.storeKey == TypedMutationContract.nativeStudioLibraryStoreKey)
                #expect(targets.first?.role == .sourceWrite)
            }
        }
    }

    private func invokeTool(_ name: String, _ arguments: [String: Any], _ context: ToolContext) async throws -> [String: Any] {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: arguments), context: context)
        let bytes = Data((output.capturedOutput ?? output.summary).utf8)
        #expect(StudioToolOutput.hash(bytes) == output.fullOutputSHA256)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }
    private func jsonText(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
    }
    private func mediaRead(_ id: UUID, context: ToolContext) async throws -> (revision: String, fence: String) {
        let page = try await invokeTool("studio.read", ["projectID": id.uuidString, "limit": 4_000], context)
        let revision = try #require(page["revision"] as? String)
        let live = try #require(page["liveSelection"] as? [String: Any])
        let media = try #require(live["media"] as? [String: Any])
        return (revision, try #require(media["selectionFence"] as? String))
    }
    private func composedRGBA(_ id: UUID, revision: String, context: ToolContext) async throws -> (width: Int, height: Int, bytes: [UInt8]) {
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: "studio.run"))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: ["projectID": id.uuidString, "action": "inspectFrame",
            "inputJSON": try jsonText(["expectedRevision": revision, "maximumPixelSize": 64])]), context: context)
        let reference = try #require(output.artifacts.first)
        let png = try VerifiedToolImageArtifact.load(reference, root: FloeArtifactStore.root()).data
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var bytes = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let context = try #require(CGContext(data: &bytes, width: image.width, height: image.height, bitsPerComponent: 8,
            bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setBlendMode(.copy)
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        return (image.width, image.height, bytes)
    }
    private func pixel(_ rgba: (width: Int, height: Int, bytes: [UInt8]), x: Int, y: Int) -> [UInt8] {
        Array(rgba.bytes[((y * rgba.width + x) * 4)..<((y * rgba.width + x) * 4 + 4)])
    }

    @Test func imageAssistantImportSelectionFillHistoryReopenAndExportClosedLoop() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let taskID = UUID(), runID = UUID(), now = Date()
        var lease: WorkspaceCenter.TaskRootLease?
        var workID: UUID?
        func cleanup() async {
            if let workID, let current = try? await PersonalContentService.shared.library().resolve(workID) {
                _ = try? await PersonalLibraryFileActions.delete(current.record, environment: environment)
            }
            if let lease { lease.release(); try? FileManager.default.removeItem(at: lease.url) }
            if let root = try? FloeArtifactStore.root() {
                for relative in ["RunOutputs/\(runID.uuidString)", "GeneratedImages/Studio/\(runID.uuidString)"] {
                    try? FileManager.default.removeItem(at: root.appendingPathComponent(relative))
                }
            }
            try? await environment.conversationStore.deleteConversation(id: taskID)
        }
        do {
            try await environment.conversationStore.saveConversation(.init(id: taskID, title: "Image closed loop", createdAt: now, updatedAt: now))
            try await environment.conversationStore.setArchived(id: taskID, archived: true)
            let workspace = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: taskID, title: "Image closed loop")
            let rootLease = try await environment.workspaceCenter.acquireTaskRoot(workspace, conversationID: taskID); lease = rootLease
            try await environment.runStore.saveRun(.init(id: runID, conversationID: taskID, state: "executing", goal: "Image closed loop", startedAt: now))
            var context = ToolContext(runID: runID, toolCallID: "create-image-loop", allowedToolNames: StudioCoordinator.names,
                workspaceRootURL: rootLease.url, cancellation: CancellationToken(), conversationID: taskID)
            context.frozenEffectiveCatalogNames = StudioCoordinator.names
            context.approvalGrantID = UUID()
            let created = try await invokeTool("studio.create", ["kind": "image", "title": "Assistant image \(UUID().uuidString.prefix(8))"], context)
            let createdRecord = try #require(created["record"] as? [String: Any])
            let createdID = try #require(createdRecord["id"] as? String)
            let id = try #require(UUID(uuidString: createdID))
            workID = id
            let location = try await PersonalContentService.shared.library().resolve(id)
            let session = try await PersonalMediaFactory.session(id: id, directory: location.url)
            defer { session.stopPlayback() }

            // Real 16x16 opaque red PNG in the authorized task workspace.
            let side = 16
            // An all-255 alpha channel is still an alpha channel. Encode RGB
            // so this fixture genuinely tests an import without alpha.
            var sourcePixels = [UInt8](repeating: 0, count: side * side * 3)
            for index in 0..<(side * side) { sourcePixels[index * 3] = 255 }
            let provider = try #require(CGDataProvider(data: Data(sourcePixels) as CFData))
            let sourceImage = try #require(CGImage(width: side, height: side, bitsPerComponent: 8, bitsPerPixel: 24, bytesPerRow: side * 3,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: .init(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
            let sourceData = try #require(WorkbenchPNG.encode(sourceImage))
            let original = try #require(CGImageSourceCreateWithData(sourceData as CFData, nil))
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [CFString: Any])
            #expect((properties[kCGImagePropertyHasAlpha] as? Bool) != true)
            let relative = "Attachments/\(UUID().uuidString)/red.png"
            let sourceURL = rootLease.url.appendingPathComponent(relative)
            try FileManager.default.createDirectory(at: sourceURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try sourceData.write(to: sourceURL)

            var read = try await mediaRead(id, context: context)
            context.toolCallID = "import-red-png"
            let imported = try await invokeTool("studio.media", ["projectID": id.uuidString, "toolID": "media.import",
                "inputJSON": try jsonText(["expectedRevision": read.revision, "source": ["workspacePath": relative, "expectedSHA256": StudioToolOutput.hash(sourceData)]])], context)
            let assetIDText = try #require(imported["assetID"] as? String)
            let assetID = try #require(UUID(uuidString: assetIDText))
            let importedAsset = try #require(session.document.asset(assetID))
            #expect(importedAsset.metadata?.width == 16 && importedAsset.metadata?.height == 16 && importedAsset.metadata?.hasAlpha == false)

            read = try await mediaRead(id, context: context)
            context.toolCallID = "canvas-16"
            _ = try await invokeTool("studio.media", ["projectID": id.uuidString, "toolID": "image.canvas-size",
                "inputJSON": try jsonText(["expectedRevision": read.revision, "number": 16, "secondary": 16, "points": [["x": 0.5, "y": 0.5]]])], context)
            read = try await mediaRead(id, context: context)
            context.toolCallID = "select-left-half"
            let marquee = try await invokeTool("studio.media", ["projectID": id.uuidString, "toolID": "image.rectangle",
                "inputJSON": try jsonText(["expectedRevision": read.revision, "points": [["x": 0, "y": 0], ["x": 0.5, "y": 1]]])], context)
            #expect(marquee["selectionOnly"] as? Bool == true && (marquee["groupID"] == nil || marquee["groupID"] is NSNull))
            let fenced = try await mediaRead(id, context: context)
            #expect(fenced.fence != read.fence)
            context.toolCallID = "fill-left-blue"
            let fill = try await invokeTool("studio.media", ["projectID": id.uuidString, "toolID": "image.fill",
                "inputJSON": try jsonText(["expectedRevision": fenced.revision, "selectionFence": fenced.fence, "color": "#0000FF"])], context)
            let fillGroup = try #require(fill["groupID"] as? String)

            // studio.media emits an Int64 receipt. History and studio.read
            // use decimal strings, and must agree with that exact revision.
            let savedRevision = try #require(fill["revision"] as? Int64)
            let filledRevision = String(savedRevision)
            let committed = try await mediaRead(id, context: context)
            #expect(committed.revision == filledRevision && session.document.revision == savedRevision)
            context.toolCallID = "inspect-fill-history"
            let history = try await invokeTool("studio.run", ["projectID": id.uuidString, "action": "history",
                "inputJSON": try jsonText(["expectedRevision": filledRevision, "limit": 3])], context)
            #expect(history["performedGroupID"] == nil || history["performedGroupID"] is NSNull)
            let summary = try #require(history["history"] as? [String: Any])
            #expect(summary["canUndo"] as? Bool == true && summary["nextUndoGroupID"] as? String == fillGroup)

            var frame = try await composedRGBA(id, revision: filledRevision, context: context)
            #expect(frame.width == 16 && frame.height == 16)
            #expect(pixel(frame, x: 4, y: 8)[2] > 220 && pixel(frame, x: 4, y: 8)[0] < 30)
            #expect(pixel(frame, x: 12, y: 8)[0] > 220 && pixel(frame, x: 12, y: 8)[2] < 30)

            context.toolCallID = "undo-fill"
            let undo = try await invokeTool("studio.run", ["projectID": id.uuidString, "action": "undo",
                "inputJSON": try jsonText(["expectedRevision": filledRevision, "groupID": fillGroup])], context)
            #expect(undo["performedGroupID"] as? String == fillGroup)
            frame = try await composedRGBA(id, revision: try #require(undo["revision"] as? String), context: context)
            #expect(pixel(frame, x: 4, y: 8)[0] > 220 && pixel(frame, x: 4, y: 8)[2] < 30)

            context.toolCallID = "redo-fill"
            let undoneRevision = try #require(undo["revision"] as? String)
            let redo = try await invokeTool("studio.run", ["projectID": id.uuidString, "action": "redo",
                "inputJSON": try jsonText(["expectedRevision": undoneRevision, "groupID": fillGroup])], context)
            #expect(redo["performedGroupID"] as? String == fillGroup)
            let redoneRevisionText = try #require(redo["revision"] as? String)
            let redoneRevision = try #require(Int64(redoneRevisionText))

            // Cold store read-back bypasses the cached session entirely.
            let cold = MediaProjectStore(directory: session.root.appendingPathComponent("Projects"))
            let reopened = try #require(try await cold.loadProject(id: id))
            #expect(reopened.revision == redoneRevision)
            #expect(reopened.preparedJournal?.entry(try #require(UUID(uuidString: fillGroup)))?.status == .committed)

            context.toolCallID = "export-image-loop"
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: "studio.run"))
            let exportOutput = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: ["projectID": id.uuidString, "action": "exportMedia"]), context: context)
            let published = try #require(exportOutput.outputFiles.first)
            guard case .verified(let exportedURL) = RunOutputSnapshotStore.verify(published) else {
                Issue.record("Exported image snapshot was not verifiable"); return
            }
            let exportedData = try Data(contentsOf: exportedURL)
            #expect(StudioToolOutput.hash(exportedData) == published.sha256)
            let exportedSource = try #require(CGImageSourceCreateWithData(exportedData as CFData, nil))
            let exportedImage = try #require(CGImageSourceCreateImageAtIndex(exportedSource, 0, nil))
            #expect(exportedImage.width == 16 && exportedImage.height == 16)
            #expect(try Data(contentsOf: sourceURL) == sourceData, "Assistant edit/export must never rewrite the imported source PNG")
            await cleanup()
        } catch {
            await cleanup()
            throw error
        }
    }
}
#endif
