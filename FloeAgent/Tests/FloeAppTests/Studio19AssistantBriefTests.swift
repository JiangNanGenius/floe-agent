// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloeMeetings
import FloePersistence
@testable import FloeApp

@MainActor @Suite("Studio assistant opening overview", .serialized)
struct Studio19AssistantBriefTests {
    private let marker = "untrusted-imported-content"

    private func temporary() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func record(_ kind: PersonalContentKind) -> PersonalContentRecord {
        .init(id: UUID(), kind: kind, title: marker, createdAt: Date(), modifiedAt: Date(),
              folders: [], relativePath: marker + ".floeproject")
    }
    private func write(_ bytes: Data, at path: String, in root: URL) throws {
        let file = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: file, options: .atomic)
    }

    @Test func copiedCADAndPrintRequireReviewWithoutOpeningAnEditor() throws {
        let root = try temporary(), original = record(.cad3D)
        defer { try? FileManager.default.removeItem(at: root) }
        let header: [String: Any] = ["name": marker, "revision": 8, "counts": ["sketches": 3, "bodies": 2, "features": 4]]
        let manifest = try JSONSerialization.data(withJSONObject: header)
        try write(manifest, at: "Document.floecad/manifest.json", in: root)
        try write(Data(original.id.uuidString.utf8), at: "Manufacturing/pending-cad-update", in: root)
        var print = PrintProjectDocument(projectID: original.id)
        print.meshAsset = marker + ".stl"
        print.meshName = marker
        try write(JSONEncoder().encode(print), at: "Printing/print.json", in: root)
        var reader = StudioBriefReader(record: original, directory: root)
        let summary = try reader.snapshot()
        #expect(summary.counts == [.sketches: 3, .bodies: 2, .features: 4, .plates: 1, .models: 1])
        #expect(summary.attention == [.unsliced, .confirmGeometry])
        #expect(!summary.providerNote.contains(marker))
        #expect(!summary.providerNote.contains(original.id.uuidString))
        #expect(!summary.providerNote.contains(root.path))
        #expect(try Data(contentsOf: root.appendingPathComponent("Document.floecad/manifest.json")) == manifest)
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Printing").path) == ["print.json"])
        try write(manifest, at: "Document.floecad/manifest.json", in: root)
        let previous = try #require(reader.inputs.first)
        #expect(throws: (any Error).self) { try previous.validate() }
    }

    @Test func rejectOversizedOrRedirectedManifest() throws {
        let root = try temporary(), original = record(.cad3D)
        defer { try? FileManager.default.removeItem(at: root) }
        let path = "Document.floecad/manifest.json"
        try write(Data(repeating: 32, count: 512 * 1024 + 1), at: path, in: root)
        var first = StudioBriefReader(record: original, directory: root)
        #expect(throws: (any Error).self) { try first.snapshot() }
        let file = root.appendingPathComponent(path)
        try FileManager.default.removeItem(at: file)
        try write(Data(#"{"revision":8,"counts":{"bodies":1}}"#.utf8), at: "other.json", in: root)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root.appendingPathComponent("other.json"))
        var second = StudioBriefReader(record: original, directory: root)
        #expect(throws: (any Error).self) { try second.snapshot() }
    }

    @Test func meetingShowsOnlyUnfinishedTodoCount() async throws {
        let root = try temporary(), original = record(.meeting)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("Meeting"), withIntermediateDirectories: false)
        let database = try MeetingDatabase(path: root.appendingPathComponent("Meeting/meeting.sqlite").path)
        let meetings = MeetingService(database: database)
        let id = MeetingID(original.id)
        _ = try await meetings.createMeeting(id: id, title: marker)
        _ = try await meetings.addTodo(meeting: id, text: marker, origin: .aiProposed)
        let closed = try await meetings.addTodo(meeting: id, text: "Closed item", origin: .aiProposed)
        _ = try await meetings.updateTodo(closed.id, meeting: id, status: .done)
        let other = MeetingID(UUID())
        _ = try await meetings.createMeeting(id: other, title: "Other project")
        _ = try await meetings.addTodo(meeting: other, text: "Other task", origin: .aiProposed)
        var reader = StudioBriefReader(record: original, directory: root)
        let brief = try reader.snapshot()
        #expect(brief.counts[.openTodos] == 1)
        #expect(brief.attention == [.openTodos])
        #expect(!brief.providerNote.contains(marker))
    }

    @Test func importedCopyReceivesItsOwnFirstRunContextOnly() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let coordinator = environment.studioCoordinator
        let service = PersonalContentService.shared
        let library = try await service.library()
        let root = try temporary()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = try await service.create(kind: .document, title: marker + "-" + UUID().uuidString)
        var records = [source], ids: [UUID] = []
        func cleanup() async {
            for id in ids { try? await environment.conversationStore.deleteConversation(id: id) }
            for record in records { _ = try? await library.softDelete(record) }
        }
        do {
            let file = root.appendingPathComponent("Synthetic.floework")
            _ = try await PortableWorkOriginal.export(source, sourceID: source.id, target: file)
            let (copy, _) = try await PortableWorkOriginal.restore(file: file)
            records.append(copy)
            let a = try await coordinator.assistant(for: source)
            ids.append(a)
            let b = try await coordinator.assistant(for: copy)
            ids.append(b)
            try #require(a != b)
            let result = try await coordinator.projectBrief(for: .personal(copy), conversationID: b)
            #expect((result.counts[.bytes] ?? 0) > 0)
            #expect(!result.providerNote.contains(marker))
            let runs = try await environment.runStore.recentRuns(conversationID: b, limit: 1)
            #expect(runs.isEmpty)
            await #expect(throws: (any Error).self) {
                _ = try await coordinator.projectBrief(for: .personal(source), conversationID: b)
            }
            let first = UUID()
            try await environment.runStore.saveRun(.init(id: first, conversationID: b, state: "executing",
                                                         goal: "Read the imported file", startedAt: Date()))
            let text = try await coordinator.workRuntimeContext(conversationID: b, runID: first, temporary: false,
                                                                 availableToolNames: ["studio.read"])
            #expect(text?.contains(result.providerNote) == true)
            #expect(text?.contains("studio.edit") == false)
            #expect(text?.contains(source.id.uuidString) == false)
            #expect(try await coordinator.workRuntimeContext(conversationID: b, runID: first, temporary: true,
                                                              availableToolNames: ["studio.read"]) == nil)
            #expect(try await coordinator.workRuntimeContext(conversationID: b, runID: first, temporary: false,
                                                              availableToolNames: []) == nil)
            try await environment.runStore.updateRunState(id: first, state: "completed", endedAt: Date())
            let second = UUID()
            try await environment.runStore.saveRun(.init(id: second, conversationID: b, state: "executing",
                                                         goal: "Review the file again", startedAt: Date()))
            let later = try await coordinator.workRuntimeContext(conversationID: b, runID: second, temporary: false,
                                                                  availableToolNames: ["studio.read"])
            #expect(later?.contains(result.providerNote) == false)
            #expect(later?.contains(copy.id.uuidString) == true)
        } catch {
            await cleanup()
            throw error
        }
        await cleanup()
    }
}
#endif
