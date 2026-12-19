// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeCanvasCore
import FloeChemistryCore
import FloeDiagramCore
import FloeElectronicsCore
import FloeMusicCore
import FloePersistence
import FloeTools
import FloeWorkbench
@testable import FloeApp

/// Uses the application's registered tools, saved editor conversations and IDE
/// file boundary. Tests drive tools directly and make no model requests.
@MainActor @Suite("IDE project assistant round trips", .serialized)
struct Studio19AssistantTests {
    private typealias Object = [String: Any]
    private struct Page {
        let revision: String
        let data: Data
        let guide: String
        func object() throws -> Object {
            try #require(JSONSerialization.jsonObject(with: data) as? Object)
        }
    }

    private func json(_ value: Any) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: value, options: .sortedKeys), as: UTF8.self)
    }

    private func context(_ conversation: UUID) async throws -> ToolContext {
        let run = UUID()
        try await FloeAgentApp.liveEnvironment.runStore.saveRun(.init(id: run, conversationID: conversation,
            state: "executing", goal: "Edit and verify the bound IDE project", startedAt: Date()))
        var result = ToolContext(runID: run, toolCallID: UUID().uuidString, allowedToolNames: StudioCoordinator.names,
                                 cancellation: CancellationToken(), conversationID: conversation)
        result.frozenEffectiveCatalogNames = StudioCoordinator.names
        return result
    }

    private func call(_ name: String, _ arguments: Object, _ initial: ToolContext, approved: Bool = false) async throws -> Object {
        var context = initial
        context.executionToolName = name
        context.toolCallID = UUID().uuidString
        // Like StudioRegisteredWorkflowTests, exercise the native runner after
        // the trusted host decision. A grant cannot authorize a different work.
        if approved { context.approvalGrantID = UUID() }
        let runner = try #require(ToolRunnerRegistry.shared.runner(named: name))
        let output = try await runner.execute(argumentsJSON: JSONSerialization.data(withJSONObject: arguments), context: context)
        let data = Data((output.capturedOutput ?? output.summary).utf8)
        return try #require(JSONSerialization.jsonObject(with: data) as? Object)
    }

    private func read(_ id: UUID, _ context: ToolContext, sketch: String? = nil) async throws -> Page {
        var text = "", offset = 0, revision: String?, digest: String?
        for _ in 0..<128 {
            var arguments: Object = ["projectID": id.uuidString, "offset": offset, "limit": 12_000]
            if let sketch { arguments["cad"] = ["sketchID": sketch] }
            let page = try await call("studio.read", arguments, context)
            let current = try #require(page["revision"] as? String)
            let hash = try #require(page["contentSHA256"] as? String)
            if let revision { try #require(current == revision) }
            if let digest { try #require(hash == digest) }
            revision = current
            digest = hash
            text += try #require(page["contentJSON"] as? String)
            if let next = page["nextOffset"] as? Int {
                try #require(next > offset)
                offset = next
            } else {
                let data = Data(text.utf8)
                try #require(StudioToolOutput.hash(data) == hash)
                return Page(revision: current, data: data, guide: try #require(page["editFormat"] as? String))
            }
        }
        throw PersonalContentError.changedDocument
    }

    private func edit(_ id: UUID, _ context: ToolContext, _ page: Page, _ operations: String) async throws -> Object {
        try await call("studio.edit", ["projectID": id.uuidString, "expectedRevision": page.revision,
                                      "operationsJSON": operations], context, approved: true)
    }

    private func modify(_ record: PersonalContentRecord, _ context: ToolContext, _ before: Page,
                        marker: String) async throws -> String? {
        let id = record.id
        let operations: String
        switch record.kind {
        case .diagram, .music, .chemistry:
            let parts = before.guide.components(separatedBy: "\nExample JSON:\n")
            try #require(parts.count == 2)
            operations = parts[1]
        case .canvas:
            let snapshot = try JSONDecoder().decode(CanvasSnapshot.self, from: before.data)
            let node = CanvasNodeSnapshot(content: .text(marker),
                                          frame: CanvasGeometry.Frame(center: .zero, size: .init(width: 260, height: 120)))
            operations = try StudioTypedEditExamples.encode(CanvasEditBatch(pageID: snapshot.selectedPageID,
                                                                            operations: [.insertNode(node)]))
        case .document:
            operations = try json(["action": "append", "text": marker])
            let args: Object = ["projectID": id.uuidString, "expectedRevision": before.revision, "operationsJSON": operations]
            do {
                _ = try await call("studio.edit", args, context)
                Issue.record("A mutation without the host grant succeeded")
            } catch { #expect(error.localizedDescription.contains("approval grant")) }
        case .meeting:
            operations = try json(["action": "todo", "text": marker])
        case .building:
            operations = try json(["action": "createRoom", "name": marker])
        case .electronics:
            let project = try JSONDecoder().decode(EDAProject.self, from: before.data)
            let board = try #require(project.boards.first)
            let via = EDAVia(netID: "A", position: .init(20, 10), maskLayers: [])
            let value = try JSONSerialization.jsonObject(with: JSONEncoder().encode(via))
            let put: Object = ["op": "native.put", "kind": "via", "boardID": board.id.uuidString, "value": value]
            operations = try json([put])
        case .drawing, .image, .video:
            let tool = record.kind == .video ? "video.caption" : "image.text"
            var input = StudioTypedEditExamples.mediaInput(kind: record.kind, revision: try #require(Int64(before.revision)))
            input.text = marker
            let text = try StudioTypedEditExamples.encode(input)
            _ = try await call("studio.media", ["projectID": id.uuidString, "toolID": tool, "inputJSON": text],
                               context, approved: true)
            return nil
        case .cad2D, .cad3D:
            func command(_ op: String, _ args: Object) throws -> String { try json(["op": op, "args": args]) }
            let created = try await edit(id, context, before, command("sketch.create", ["name": marker]))
            let sketch = try #require((created["operationResult"] as? Object)?["sketchID"] as? String)
            let entity: Object = record.kind == .cad2D
                ? ["kind": "line", "a": [0, 0], "b": [100, 0]]
                : ["kind": "rect", "min": [0, 0], "max": [10, 5]]
            let added = try await read(id, context, sketch: sketch)
            _ = try await edit(id, context, added, command("sketch.addEntities", ["sketchID": sketch, "entities": [entity]]))
            if record.kind == .cad3D {
                let drawn = try await read(id, context)
                _ = try await edit(id, context, drawn, command("feature.extrude",
                    ["sketchID": sketch, "seedPoint": [5.0, 2.5], "distance": 3]))
            }
            return sketch
        default: throw PersonalContentError.invalidProject
        }
        _ = try await edit(id, context, before, operations)
        return nil
    }

    private func verify(_ record: PersonalContentRecord, _ page: Page, marker: String) throws {
        switch record.kind {
        case .canvas:
            let canvas = try JSONDecoder().decode(CanvasSnapshot.self, from: page.data)
            #expect(canvas.id == record.id)
            #expect(canvas.pages.flatMap(\.nodes).contains { $0.content == .text(marker) })
        case .diagram:
            let diagram = try JSONDecoder().decode(DiagramDocument.self, from: page.data)
            #expect(diagram.id == record.id)
            #expect(diagram.pages.flatMap(\.elements).count == 2)
            #expect(diagram.pages.flatMap(\.connections).count == 1)
        case .music:
            let music = try JSONDecoder().decode(MusicDocument.self, from: page.data)
            let clip = try #require(music.tracks.first?.clips.first)
            guard case .midi(let midi) = clip.body else { throw PersonalContentError.invalidProject }
            #expect(midi.notes.map(\.pitch) == [60, 64, 67])
        case .chemistry:
            let project = try JSONDecoder().decode(StudioChemistryContractSnapshot.self, from: page.data).project
            let molecule = try #require(project.objects.first)
            #expect(molecule.facts?["atomCount"]?.number == 12)
            #expect(molecule.facts?["bondCount"]?.number == 12)
        case .electronics:
            let project = try JSONDecoder().decode(EDAProject.self, from: page.data)
            #expect(project.id == record.id)
            let via = try #require(project.boards.first?.vias.first)
            #expect(via.netID == "A")
            #expect(via.position == EDAPoint(20, 10))
        case .document:
            let text = try #require(try page.object()["text"] as? String)
            #expect(text.hasSuffix(marker))
        case .meeting, .building:
            let key = record.kind == .meeting ? "todos" : "rooms"
            let field = record.kind == .meeting ? "text" : "name"
            let rows = try #require(try page.object()[key] as? [Object])
            #expect(rows.contains { $0[field] as? String == marker })
        case .drawing, .image, .video:
            struct Projection: Decodable { let project: MediaProject }
            let project = try JSONDecoder().decode(Projection.self, from: page.data).project
            let prepared = try #require(project.prepared)
            #expect(prepared.id == record.id)
            if record.kind == .video {
                let clips = prepared.trackGraph.tracks.flatMap(\.clips)
                #expect(clips.contains { $0.captionText == marker && $0.timelineRange.durationSeconds == 3 })
            } else {
                let titles = prepared.layers.compactMap { layer -> String? in
                    if case .text(let content) = layer.content { return content.text }
                    return nil
                }
                #expect(titles.contains(marker))
            }
        case .cad2D, .cad3D:
            let state = try page.object()
            let native = try #require(state["nativeCAD"] as? Object)
            #expect(native["hasUnsavedChanges"] as? Bool == false)
            if record.kind == .cad2D {
                let rows = try #require((native["entities"] as? Object)?["rows"] as? [Object])
                #expect(rows.first?["lengthMM"] as? Double == 100)
            } else {
                let bodies = try #require(state["bodies"] as? [Object])
                #expect(bodies.count == 1)
                #expect(bodies.first?["brep"] as? Bool == true)
            }
        default: throw PersonalContentError.invalidProject
        }
    }

    @Test func ordinaryChatToOriginalAndDuplicateEditReceipt() async throws {
        let app = FloeAgentApp.liveEnvironment
        try await app.ensureDurableAutomationReady()
        let store = SQLiteWorkspaceStore(database: app.database)
        let service = PersonalContentService.shared
        let library = try await service.library()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("Original-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let owner = try await WorkspaceCenter.ensureWorkspaceRecord(forDirectory: root, name: "Local QA", store: store)
        let conversation = UUID(), now = Date()
        try await app.conversationStore.saveConversation(.init(id: conversation, title: "Work QA", createdAt: now, updatedAt: now))
        try await store.assignConversation(workspaceID: owner.id, conversationID: conversation)
        var records: [PersonalContentRecord] = []
        let center = WorkspaceCenter(environment: app, publishesSharedState: false)
        func cleanup() async {
            if let scope = try? WorkspaceFileActionScope(center: center) {
                for record in records {
                    if let original = WorkspaceProfessionalProject.origin(record.id) {
                        WorkspaceProfessionalProject.forget(original.path, scope: scope)
                    }
                }
            }
            center.closeCurrentWorkspace()
            try? await app.conversationStore.deleteConversation(id: conversation)
            try? await store.deleteWorkspace(id: owner.id)
            for record in records {
                StudioProjectHistory.purge(record.id)
                _ = try? await library.softDelete(library.resolve(record.id).record)
            }
            try? FileManager.default.removeItem(at: root)
        }
        do {
            var task = try await context(conversation)
            task.workspaceRootURL = root
            task.serviceStorePaths[TypedMutationContract.studioDeliveryRootKey] = root.standardizedFileURL.resolvingSymlinksInPath().path
            let existing = root.appendingPathComponent("Report.floework")
            try Data("existing".utf8).write(to: existing)
            let created = try await call("studio.create", ["kind": "document", "title": "Report"], task, approved: true)
            let record = try JSONDecoder().decode(PersonalContentRecord.self, from: JSONSerialization.data(withJSONObject: try #require(created["record"])))
            records.append(record)
            try #require(created["delivery"] as? String == "saved")
            #expect(try Data(contentsOf: existing) == Data("existing".utf8))
            let origin = try #require(WorkspaceProfessionalProject.origin(record.id))
            #expect(origin.workspaceID == owner.id)
            #expect(origin.path == "Report (2).floework")
            try await center.openWorkspace(id: owner.id)
            let scope = try WorkspaceFileActionScope(center: center)
            let raw = try await WorkspaceProfessionalProject.open(origin.path, center: center, scope: scope)
            try #require(raw.record.id == record.id)
            let session = try center.attachStudio(raw)
            session.begin()
            let manual = "# 报告\n本月用电 120 kWh。\n"
            let source = try await service.originalFile(record.id)
            try Data(manual.utf8).write(to: source, options: .atomic)
            await session.end()
            try #require(session.state == .saved)
            try center.move(from: origin.path, to: "Energy.floework")
            center.closeCurrentWorkspace()
            let before = try await read(record.id, task)
            let addition = "日均用电 4 kWh。"
            let operations = try json(["action": "append", "text": addition])
            task.toolCallID = UUID().uuidString
            task.executionToolName = "studio.edit"
            task.approvalGrantID = UUID()
            let arguments: Object = ["projectID": record.id.uuidString, "expectedRevision": before.revision, "operationsJSON": operations]
            let runner = try #require(ToolRunnerRegistry.shared.runner(named: "studio.edit"))
            let bytes = try JSONSerialization.data(withJSONObject: arguments)
            for replay in [false, true] {
                let output = try await runner.execute(argumentsJSON: bytes, context: task)
                let receipt = try #require(JSONSerialization.jsonObject(with: Data(output.summary.utf8)) as? Object)
                #expect(receipt["delivery"] as? String == "saved")
                if replay { #expect(receipt["replayed"] as? Bool == true) }
            }
            #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent(origin.path).path))
            let file = root.appendingPathComponent("Energy.floework")
            let copy = try await PortableWorkOriginal.restore(file: file).0
            records.append(copy)
            #expect(copy.id != record.id)
            let restored = try await service.originalFile(copy.id)
            #expect(try String(contentsOf: restored, encoding: .utf8) == manual + addition)
            try await center.openWorkspace(id: owner.id)
            let recovered = try await WorkspaceProfessionalProject.open("Energy.floework", center: center, scope: scope)
            #expect(recovered.record.id == record.id)
            let external = Data("external".utf8)
            try external.write(to: file, options: .atomic)
            try Data("local".utf8).write(to: source, options: .atomic)
            #expect(await app.studioDelivery.flush(record.id) == .conflict)
            #expect(try Data(contentsOf: file) == external)
            #expect(try String(contentsOf: source, encoding: .utf8) == "local")
            await cleanup()
        } catch { await cleanup(); throw error }
    }

    @Test(arguments: [PersonalContentKind.diagram, .canvas, .document, .electronics, .cad2D, .cad3D,
                      .meeting, .music, .building, .image, .drawing, .video, .chemistry])
    func boundToolEditSurvivesFileOnlyTransfer(_ kind: PersonalContentKind) async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        let service = PersonalContentService.shared
        let library = try await service.library()
        let coordinator = environment.studioCoordinator
        let host = UUID(), now = Date()
        let marker = "Review-" + String(host.uuidString.prefix(8))
        try await environment.conversationStore.saveConversation(.init(id: host, title: marker, createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: host, title: marker)
        try await environment.conversationStore.setArchived(id: host, archived: true)
        try await center.openTaskWorkspace(conversationID: host)
        let scope = try WorkspaceFileActionScope(center: center)
        var records: [PersonalContentRecord] = []
        var conversations = [host]
        func cleanup() async {
            center.closeCurrentWorkspace()
            for id in conversations { try? await environment.conversationStore.deleteConversation(id: id) }
            for record in records {
                if record.kind == .meeting { try? await MeetingProjectSession.prepareForDeletion(id: record.id) }
                if record.kind == .chemistry { try? await ChemistryProjectSession.prepareForDeletion(id: record.id) }
                if [.cad2D, .cad3D].contains(record.kind), let directory = try? await library.resolve(record.id).url {
                    try? PersonalCADSessions.prepareForLibraryMove(id: record.id, directory: directory)
                }
                _ = try? await library.softDelete(library.resolve(record.id).record)
            }
            try? FileManager.default.removeItem(at: scope.root)
        }
        do {
            let original = try await service.create(kind: kind, title: "IDE " + kind.rawValue)
            records.append(original)
            let path = try await WorkspaceProfessionalProject.create(original, name: kind.rawValue, parent: "设计",
                                                                      scope: scope, center: center)
            let source = scope.root.appendingPathComponent(path)
            let blank = try Data(contentsOf: source)
            let project = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
            try #require(project.record.id == original.id)
            let bound = try await coordinator.assistant(for: project.record)
            conversations.append(bound)
            let initial = try await context(bound)
            let before = try await read(original.id, initial)
            let sketch = try await modify(original, initial, before, marker: marker)
            let after = try await read(original.id, initial, sketch: sketch)
            try #require(after.revision != before.revision)
            try verify(original, after, marker: marker)
            try await project.save(center: center)
            let saved = try Data(contentsOf: source)
            try #require(saved != blank)
            try center.move(from: "设计", to: "Reopened")
            let moved = "Reopened/" + source.lastPathComponent
            let reopened = try await WorkspaceProfessionalProject.open(moved, center: center, scope: scope)
            try #require(reopened.record.id == original.id)
            let same = try await coordinator.assistant(for: reopened.record)
            #expect(same == bound)
            let destination = "Independent." + source.pathExtension
            try center.copy(from: moved, to: destination)
            let copy = try await WorkspaceProfessionalProject.open(destination, center: center, scope: scope)
            records.append(copy.record)
            try #require(copy.record.id != original.id)
            try #require(copy.record.kind == kind)
            let independent = try await coordinator.assistant(for: copy.record)
            conversations.append(independent)
            try #require(independent != bound)
            let next = try await context(independent)
            try await service.verify(copy.record)
            try verify(copy.record, try await read(copy.record.id, next, sketch: sketch), marker: marker)
            let authority = try coordinator.access.get()
            #expect(try await !authority.canAccess(conversationID: independent, projectID: original.id, editing: true))
            #expect(try await !authority.canAccess(conversationID: bound, projectID: copy.record.id, editing: true))
            #expect(try Data(contentsOf: scope.root.appendingPathComponent(moved)) == saved)
            #expect(try Data(contentsOf: scope.root.appendingPathComponent(destination)) == saved)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}
#endif
