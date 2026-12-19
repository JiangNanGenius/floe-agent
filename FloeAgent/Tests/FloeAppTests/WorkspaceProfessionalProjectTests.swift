// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import Foundation
import Testing
import FloePersistence
import FloeWorkspace
import FloeElectronicsCore
@testable import FloeApp

@MainActor @Suite(.serialized)
struct WorkspaceProfessionalProjectTests {
    @Test func nativeDocumentsStayOutOfTextEditor() throws {
        for format in ProfessionalFormat.allCases {
            let path = "Parts/Board." + format.rawValue.uppercased()
            #expect(WorkspaceFileRouter.destination(for: path).isNativeSurface)
            #expect(!WorkspaceTextPolicy.isTextualPath(path))
        }
        #expect(WorkspaceTextPolicy.isTextualPath("antenna.tex"))
        #expect(WorkspaceTextPolicy.isTextualPath("map.geojson"))
        #expect(throws: PersonalContentError.self) {
            _ = try WorkspaceProfessionalProject.destination(name: "../escape", parent: "", format: .electronics)
        }
    }

    @Test(arguments: PersonalContentKind.creationKinds.filter { ProfessionalFormat.output($0) == .portable } + [.game])
    func portableDocumentReopensUnderNewOwner(_ kind: PersonalContentKind) async throws {
        let root = try PortableWorkArchive.staging()
        defer { try? FileManager.default.removeItem(at: root) }
        let service = PersonalContentService.shared
        let environment = FloeAgentApp.liveEnvironment
        try await environment.ensureDurableAutomationReady()
        let original = try await service.create(kind: kind, title: "Portable " + kind.rawValue)
        let library = try await service.library()
        var copies = [original]
        do {
            let file = root.appendingPathComponent("First.floework")
            _ = try await PortableWorkOriginal.export(original, sourceID: original.id, target: file)
            let (restored, source) = try await PortableWorkOriginal.restore(file: file)
            copies.append(restored)
            #expect(restored.id != original.id)
            #expect(source == original.id)
            #expect(restored.kind == kind)
            try await service.verify(restored)
            let next = root.appendingPathComponent("Second.floework")
            _ = try await PortableWorkOriginal.export(restored, sourceID: source, target: next)
            let (third, identity) = try await PortableWorkOriginal.restore(file: next)
            copies.append(third)
            #expect(identity == source)
            #expect(third.id != restored.id)
            try await service.verify(third)
        } catch {
            for record in copies { _ = try? await library.softDelete(record) }
            throw error
        }
        for record in copies { _ = try? await library.softDelete(record) }
    }

    @Test func nativeFilesAndConflictProtection() async throws {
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
            for record in records { _ = try? await library.softDelete(record) }
            try? await environment.conversationStore.deleteConversation(id: id)
            try? FileManager.default.removeItem(at: scope.root)
        }
        do {
            for kind in [PersonalContentKind.electronics, .diagram, .geography, .canvas, .document] {
                let record = try await PersonalContentService.shared.create(kind: kind, title: "IDE QA " + kind.rawValue)
                records.append(record)
                let path = try await WorkspaceProfessionalProject.create(record, name: kind.rawValue, parent: "设计", scope: scope, center: center)
                let opened = try await WorkspaceProfessionalProject.open(path, center: center, scope: scope)
                #expect(opened.record.id == record.id)
                let url = scope.root.appendingPathComponent(path)
                let original = try Data(contentsOf: url)
                try await opened.save(center: center)
                #expect(try Data(contentsOf: url) == original)
                if kind == .canvas {
                    let damaged = scope.root.appendingPathComponent("damaged.floework")
                    try Data("{}".utf8).write(to: damaged)
                    await #expect(throws: (any Error).self) { try await WorkspaceProfessionalProject.open("damaged.floework", center: center, scope: scope) }
                }
                let externalPath = "copy-" + kind.rawValue + "." + url.pathExtension

                let external = scope.root.appendingPathComponent(externalPath)
                try original.write(to: external)
                let session = try await WorkspaceProfessionalProject.open(externalPath, center: center, scope: scope)
                records.append(session.record)
                #expect(session.record.id != record.id)
                #expect(session.record.kind == kind)
                if kind == .document {
                    let editorFile = try await PersonalContentService.shared.originalFile(session.record.id)
                    let text = Data("# 保存验证\n第一版 → 第二版".utf8)
                    try text.write(to: editorFile, options: .atomic)
                    try await session.save(center: center)
                    let diff = try WorkspaceProfessionalProject.differences(original: original, working: external, kind: kind)
                    #expect(diff.contains { $0.contains("保存验证") })
                    let transferred = try await PortableWorkOriginal.importSelection(external, folders: [])
                    records.append(transferred)
                    let movedFile = try await PersonalContentService.shared.originalFile(transferred.id)
                    #expect(try Data(contentsOf: movedFile) == text)
                    let reopened = try await WorkspaceProfessionalProject.open(externalPath, center: center, scope: scope)
                    #expect(reopened.record.id == session.record.id)
                    try Data("another edit".utf8).write(to: editorFile)
                    try original.write(to: external, options: .atomic)
                    await #expect(throws: (any Error).self) { try await reopened.save(center: center) }
                    #expect(try Data(contentsOf: external) == original)
                }
                guard kind == .electronics else { continue }
                let location = try await library.resolve(session.record.id)
                let store = try EDAProjectStore(root: location.url.appendingPathComponent("Electronics"), projectID: session.record.id)
                let initial = try await store.load()
                var edited = initial.project
                edited.title = "Power board"
                edited.revision += 1
                _ = try await store.save(edited, expectedRevision: initial.project.revision, expectedDigest: initial.digest)
                let live = try await session.checkModels(center: center)
                #expect(live.revision == String(edited.revision))
                #expect(live.revision != session.binding.revision)
                try await session.save(center: center)
                let actual = try EDAExchange.decodeProject(Data(contentsOf: external))
                #expect(actual.id == record.id)
                #expect(actual.title == "Power board")
                let reopened = try await WorkspaceProfessionalProject.open(externalPath, center: center, scope: scope)
                #expect(reopened.record.id == session.record.id)
                try original.write(to: external, options: .atomic)
                await #expect(throws: (any Error).self) { try await reopened.save(center: center) }
                #expect(try Data(contentsOf: external) == original)
                let service = try #require(center.fileService)
                #expect(throws: (any Error).self) {
                    _ = try service.createBinaryFile(externalPath, data: Data(), overwrite: true, replacing: reopened.request.metadata)
                }
                #expect(try Data(contentsOf: external) == original)
            }
            await cleanup()
        } catch { await cleanup(); throw error }
    }
}
#endif
