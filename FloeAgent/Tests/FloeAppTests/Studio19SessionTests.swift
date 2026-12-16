// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloePersistence
import FloeWorkspace
import FloeElectronicsCore
@testable import FloeApp

@MainActor @Suite(.serialized)
struct Studio19SessionTests {
    @Test func rejectUnversionedAndWeakNetworkUpdates() {
        #expect(StudioRemoteFile.strongVersion(nil) == nil)
        for tag in ["*", "a", "W/\"a\"", "\"a\",\"b\"", "\"a\nb\""] { #expect(StudioRemoteFile.strongVersion(tag) == nil) }
        #expect(StudioRemoteFile.strongVersion("\"v2\"") == "\"v2\"")
    }

    @Test func queuedSaveRelocationBackgroundEditAndConflict() async throws {
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let center = WorkspaceCenter(environment: environment, publishesSharedState: false)
        let id = UUID(), now = Date()
        try await environment.conversationStore.saveConversation(.init(id: id, title: "Studio QA", createdAt: now, updatedAt: now))
        _ = try await SQLiteWorkspaceStore(database: environment.database).ensureWorkspace(conversationID: id, title: "Studio QA")
        try await environment.conversationStore.setArchived(id: id, archived: true)
        try await center.openTaskWorkspace(conversationID: id)
        let scope = try WorkspaceFileActionScope(center: center)
        let library = try await PersonalContentService.shared.library()
        var records: [PersonalContentRecord] = []
        func cleanup() async {
            center.closeCurrentWorkspace()
            for record in records {
                StudioProjectHistory.purge(record.id)
                _ = try? await library.softDelete(library.resolve(record.id).record)
            }
            try? await environment.conversationStore.deleteConversation(id: id)
            try? FileManager.default.removeItem(at: scope.root)
        }
        do {
            let work = try await PersonalContentService.shared.create(kind: .document, title: "原件")
            records.append(work)
            let path = try await WorkspaceProfessionalProject.create(work, name: "说明", parent: "资料", scope: scope, center: center)
            let project = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
            let session = try center.attachStudio(project)
            session.begin()
            let source = try await PersonalContentService.shared.originalFile(work.id)
            let initial = project.binding.digest
            try Data("first".utf8).write(to: source, options: .atomic)
            session.schedule()
            try Data("second".utf8).write(to: source, options: .atomic)
            session.schedule()
            try center.move(from: "资料", to: "移入")
            let newPath = "移入/说明.floework"
            #expect(project.request.relativePath == newPath)
            for _ in 0..<100 {
                if session.state == .saved && project.binding.digest != initial { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(session.state == .saved)
            #expect(project.binding.digest != initial)
            #expect(!FileManager.default.fileExists(atPath: scope.root.appendingPathComponent(path).path))
            let reopened = try await WorkspaceProfessionalProject.open(newPath, center: center, scope: scope)
            #expect(reopened.record.id == work.id)
            await session.end()
            let before = project.binding.digest
            try Data("后台助手修改".utf8).write(to: source, options: .atomic)
            let ownerID = work.id
            await Task.detached {
                NotificationCenter.default.post(name: Notification.Name("FloeStudioWorkCommitted"), object: ownerID)
            }.value
            for _ in 0..<100 {
                if session.state == .saved && project.binding.digest != before { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            #expect(project.binding.digest != before)
            let history = try StudioProjectHistory.versions(work.id)
            let version = try #require(history.first { $0.id.deletingPathExtension().lastPathComponent == before })
            let restoredPath = try await StudioProjectHistory.recover(version, project: project, center: center)
            let restored = try await WorkspaceProfessionalProject.open(restoredPath, center: center, scope: scope)
            records.append(restored.record)
            #expect(restored.record.id != work.id)
            let earlier = try await PersonalContentService.shared.originalFile(restored.record.id)
            #expect(try Data(contentsOf: earlier) == Data("second".utf8))
            try center.delete(relativePath: restoredPath)
            try center.copy(from: newPath, to: restoredPath)
            let duplicate = try await WorkspaceProfessionalProject.open(restoredPath, center: center, scope: scope)
            records.append(duplicate.record)
            #expect(duplicate.record.id != restored.record.id && duplicate.record.id != work.id)
            let url = scope.root.appendingPathComponent(newPath)
            let copy = try await PortableWorkOriginal.restore(file: url).0
            records.append(copy)
            let file = try await PersonalContentService.shared.originalFile(copy.id)
            #expect(try Data(contentsOf: file) == Data("后台助手修改".utf8))
            try Data("external".utf8).write(to: url, options: .atomic)
            try Data("unsaved".utf8).write(to: source, options: .atomic)
            await session.flush()
            #expect(session.state == .conflict)
            #expect(try Data(contentsOf: url) == Data("external".utf8))
            #expect(try Data(contentsOf: source) == Data("unsaved".utf8))
            center.closeCurrentWorkspace()
            try await center.openTaskWorkspace(conversationID: id)
            let freshScope = try WorkspaceFileActionScope(center: center)
            let recovered = try await WorkspaceProfessionalProject.open(newPath, center: center, scope: freshScope)
            #expect(recovered.record.id == work.id)
            let conflict = try center.attachStudio(recovered)
            #expect(conflict.state == .conflict)
            await conflict.flush()
            #expect(try Data(contentsOf: url) == Data("external".utf8))
            #expect(try Data(contentsOf: source) == Data("unsaved".utf8))
            await cleanup()
        } catch { await cleanup(); throw error }
    }
}
#endif
