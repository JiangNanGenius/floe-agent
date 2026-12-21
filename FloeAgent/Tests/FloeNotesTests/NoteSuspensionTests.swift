import Foundation
import GRDB
import Testing
@testable import FloeNotes

/// Run this process-wide notification regression as an exclusive test
/// selection, separate from suites which deliberately perform database writes.
@Suite("Notes process suspension", .serialized)
struct NoteSuspensionTests {
    @Test("An independent Notes writer releases admission and resumes without losing content")
    func independentNotesWriterFollowsProcessFence() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("notes-suspension-\(UUID())", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try NotesStore(root: root)
        let original = try await store.createNotebook(title: "Before suspension")
        let note = try await store.create(NoteDocument(title: "Space recent note"))
        try await store.markOpened(note.id)
        NotificationCenter.default.post(name: Database.suspendNotification, object: nil)
        defer { NotificationCenter.default.post(name: Database.resumeNotification, object: nil) }
        await store.drainWriterForSuspension()
        // Space overview reads both collections. A suspended reader fails
        // at the transaction boundary, before the SELECT can run.
        for visits in [false, true] {
            do {
                if visits { _ = try await store.recentVisits(limit: 100) }
                else { _ = try await store.documents() }
                Issue.record("A suspended Notes read was admitted")
            } catch let error as DatabaseError {
                #expect(error.isInterruptionError)
                #expect(error.sql?.hasPrefix("BEGIN DEFERRED") == true)
            }
        }
        do {
            _ = try await store.createNotebook(title: "Must not commit while suspended")
            Issue.record("The independent Notes writer admitted a suspended transaction")
        } catch let error as DatabaseError {
            #expect(error.resultCode == .SQLITE_ABORT)
        }
        NotificationCenter.default.post(name: Database.resumeNotification, object: nil)
        let documents = try await store.documents()
        let visits = try await store.recentVisits(limit: 100)
        #expect(documents.map(\.id) == [note.id])
        #expect(visits.map(\.document.id) == [note.id])
        let resumed = try await store.createNotebook(title: "After resume")
        let books = try await store.notebooks()
        #expect(Set(books.map(\.id)) == Set([original.id, resumed.id]))
    }
}
