// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeDiagramCore
import FloeDiagramIntegration

@Suite struct AttachmentCheckTests {
    @Test func nonemptyProjectRepairCommitAndReopenPreservesAttachments() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DiagramAttachment-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try FileDiagramRepository(directory: root.appendingPathComponent("Docs"))
        let assets = try FileDiagramAssets(directory: root.appendingPathComponent("Assets"))

        let realAsset = try await assets.store(Data("diagram-image-payload".utf8), fileName: "plot.png", mediaType: "image/png")
        let lostAsset = DiagramAsset(fileName: "lost.png", mediaType: "image/png", byteCount: 4,
                                     sha256: DiagramCodec.digest(Data("lost".utf8)))
        var a = DiagramElement(kind: .topic, title: "需求", frame: .init(x: 0, y: 0, width: 120, height: 60))
        a.collapsed = true
        let hidden = DiagramElement(kind: .topic, title: "子需求", parentID: a.id)
        let b = DiagramElement(kind: .rectangle, title: "实现", frame: .init(x: 400, y: 200, width: 160, height: 80))
        let c = DiagramElement(kind: .rectangle, title: "验收", frame: .init(x: 900, y: -100, width: 100, height: 60))
        var emptyGroup = DiagramElement(kind: .group, title: "空分组", frame: .init(x: -400, y: 0, width: 200, height: 160))
        emptyGroup.memberIDs = []
        var decorated = b
        decorated.content = [
            .image(assetID: realAsset.id, caption: "架构图"),
            .attachment(lostAsset.id),
            .note("保留笔记")
        ]
        decorated.links = [
            .init(pageID: UUID(), title: "失效页面"),
            .init(pageID: nil, elementID: UUID(), title: "失效主题"),
            .init(url: "https://example.com/spec", title: "外部规范")
        ]
        let stale = DiagramConnection(from: a.id, to: decorated.id, kind: .flow, route: .orthogonal,
                                      waypoints: [.init(x: 50_000, y: 50_000)])
        let folded = DiagramConnection(from: hidden.id, to: c.id, kind: .association)
        let loop = DiagramConnection(from: c.id, to: c.id, kind: .association)
        let page1 = DiagramPage(title: "总览", structure: .free, elements: [a, hidden, decorated, c, emptyGroup],
                                connections: [stale, folded, loop])
        let page2 = DiagramPage(title: "附录", structure: .free,
                                elements: [.init(title: "附录主题", frame: .init(x: 10, y: 20, width: 140, height: 56))])
        var doc = DiagramDocument(title: "发布设计", pages: [page1, page2], assets: [realAsset, lostAsset])
        doc.id = UUID()
        try await repository.create(doc)

        // Simulate the on-disk attachment file being lost after save.
        let store = try FileDiagramAssets(directory: root.appendingPathComponent("Assets"))
        var available = Set<UUID>()
        for asset in doc.assets where (try? await store.data(for: asset)) != nil { available.insert(asset.id) }
        #expect(available == [realAsset.id])

        let layoutFrames = [a.id: a.frame!, decorated.id: decorated.frame!, c.id: c.frame!, emptyGroup.id: emptyGroup.frame!]
        let issues = DiagramAttachmentChecker.check(document: doc, availableAssetIDs: available, frames: layoutFrames)
        #expect(issues.filter { $0.kind == .brokenLink }.count == 2)
        #expect(issues.contains { $0.kind == .missingAssetBytes && $0.targetID == lostAsset.id })
        #expect(issues.contains { $0.kind == .staleWaypoints })
        #expect(issues.contains { $0.kind == .collapsedEndpoint })
        #expect(issues.contains { $0.kind == .selfConnection })
        #expect(issues.contains { $0.kind == .emptyContainer })
        #expect(!issues.contains { $0.kind == .missingAssetBytes && $0.targetID == realAsset.id })

        let edits = DiagramAttachmentChecker.repairEdits(for: issues, in: doc)
        let batch = DiagramEditBatch(documentID: doc.id, expectedRevision: doc.revision, title: "Repair", edits: edits)
        let saved = try await repository.commit(batch, context: .init())
        #expect(saved.revision == 1)

        // Reopen from disk with a fresh repository instance.
        let reopenedRepo = try FileDiagramRepository(directory: root.appendingPathComponent("Docs"))
        let reopened = try await reopenedRepo.load(doc.id)
        #expect(reopened.revision == 1)
        #expect(reopened.pages.count == 2)
        let fixed = reopened.pages[0].elements.first { $0.id == decorated.id }!
        #expect(fixed.content == decorated.content)
        #expect(fixed.links == [.init(url: "https://example.com/spec", title: "外部规范")])
        #expect(reopened.pages[0].connections.count == 3)
        #expect(reopened.pages[0].connections.first { $0.id == stale.id }?.waypoints.isEmpty == true)
        let reopenedIssues = DiagramAttachmentChecker.check(document: reopened, availableAssetIDs: available, frames: layoutFrames)
        #expect(!reopenedIssues.contains { $0.kind == .brokenLink || $0.kind == .staleWaypoints })
        #expect(reopenedIssues.contains { $0.kind == .missingAssetBytes && $0.targetID == lostAsset.id })

        let history = try await reopenedRepo.history(doc.id)
        #expect(history.canUndo)
        let undone = try await reopenedRepo.undo(doc.id, expectedRevision: 1, redo: false)
        #expect(undone.pages[0].elements.first { $0.id == decorated.id }?.links.count == 3)
        #expect(undone.pages[0].connections.first { $0.id == stale.id }?.waypoints.count == 1)
        let redone = try await reopenedRepo.undo(doc.id, expectedRevision: undone.revision, redo: true)
        #expect(redone.pages[0].elements.first { $0.id == decorated.id }?.links.count == 1)
    }

    @Test func draftStructuralDamageIsReportedAndRepaired() throws {
        let a = DiagramElement(kind: .rectangle, title: "A", frame: .init(x: 0, y: 0, width: 100, height: 50))
        var b = DiagramElement(kind: .rectangle, title: "B", frame: .init(x: 300, y: 0, width: 100, height: 50))
        let ghost = UUID()
        b.content = [.image(assetID: ghost, caption: "丢失")]
        b.taskID = UUID()
        b.memberIDs = [a.id, ghost]
        let edge = DiagramConnection(from: a.id, to: ghost)
        let page = DiagramPage(structure: .free, elements: [a, b], connections: [edge])
        let doc = DiagramDocument(pages: [page])
        let issues = DiagramAttachmentChecker.check(document: doc)
        #expect(issues.contains { $0.kind == .missingAsset && $0.targetID == ghost })
        #expect(issues.contains { $0.kind == .missingTask })
        #expect(issues.contains { $0.kind == .missingSummaryMember })
        #expect(issues.contains { $0.kind == .danglingConnection })
        let edits = DiagramAttachmentChecker.repairEdits(for: issues, in: doc)
        #expect(edits.count == 2)
        #expect(edits.contains { if case .deleteConnection(let p, let id) = $0 { return p == page.id && id == edge.id }; return false })
        let repairedNode = edits.compactMap { edit -> DiagramElement? in
            if case .upsertElement(_, let node) = edit { return node }; return nil
        }.first
        #expect(repairedNode?.content.isEmpty == true)
        #expect(repairedNode?.taskID == nil)
        #expect(repairedNode?.memberIDs == [a.id])
    }
}
