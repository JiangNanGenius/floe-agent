import Foundation
import Testing
import FloeCanvasCore
import FloeCanvasIntegration

@Suite struct ProjectLocatorTests {
    @Test func multipageObjectSearchAndAssetAuditSurviveCommitAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CanvasLocator-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let sharedAsset = UUID()
        let shared = CanvasAssetLocator(id: sharedAsset, contentHash: String(repeating: "a", count: 64),
                                        relativePath: "Assets/shared.png", mimeType: "image/png", byteCount: 128)
        let conflict = CanvasAssetLocator(id: sharedAsset, contentHash: String(repeating: "b", count: 64),
                                          relativePath: "Assets/shared.png", mimeType: "image/png", byteCount: 128)
        let formulaAsset = UUID()
        let nodeA = CanvasNodeSnapshot(title: "首页媒体", content: .media(shared),
            frame: .init(center: .init(x: 0, y: 0), size: .init(width: 200, height: 120)))
        let nodeB = CanvasNodeSnapshot(title: "远端公式", content: .formula(source: "E=mc^2", renderedAssetID: formulaAsset),
            frame: .init(center: .init(x: 5000, y: -2000), size: .init(width: 240, height: 100)))
        let nodeC = CanvasNodeSnapshot(title: "第二页引用", content: .media(conflict),
            frame: .init(center: .init(x: 100, y: 100), size: .init(width: 200, height: 120)))
        let boundaryNode = CanvasNodeSnapshot(title: "边界节点", content: .text("精确边界"),
            frame: .init(center: .init(x: 300, y: 200), size: .init(width: 100, height: 60)))
        let region = CanvasRegionRecord(name: "发布区", frame: .init(center: .zero, size: .init(width: 600, height: 400)))
        let page1 = CanvasPageSnapshot(name: "概览", nodes: [nodeA, boundaryNode], regions: [region],
                                       scenes: [.init(name: "开场", focusedNodeIDs: [nodeA.id])])
        let page2 = CanvasPageSnapshot(name: "细节", nodes: [nodeB, nodeC])
        let snapshot = CanvasSnapshot(name: "多页画布", pages: [page1, page2], selectedPageID: page1.id)

        let repository = try FileCanvasRepository(root: root.appendingPathComponent("Canvas"))
        try await repository.create(canvasID: snapshot.id, snapshot: snapshot, requestID: UUID())
        let nodeBNewTitle = "已更新公式"
        let receipt = try await repository.commit(.init(pageID: page2.id, scope: .wholeDocument, operations: [
            .updateTitle(nodeID: nodeB.id, title: nodeBNewTitle)
        ]), canvasID: snapshot.id, expectedRevision: 0, requestID: UUID())
        #expect(receipt.revision == 1)

        // Reopen from disk with a fresh repository instance.
        let reopened = try await FileCanvasRepository(root: root.appendingPathComponent("Canvas")).load(canvasID: snapshot.id)
        #expect(reopened.revision == 1)
        #expect(CanvasObjectLocator.locate(nodeID: nodeB.id, in: reopened)?.node.title == nodeBNewTitle)
        #expect(CanvasObjectLocator.locate(nodeID: nodeA.id, in: reopened)?.pageName == "概览")
        // Inclusive boundary matches Core's region containment rule.
        #expect(CanvasObjectLocator.locate(nodeID: boundaryNode.id, in: reopened)?.regionID == region.id)

        let hits = CanvasObjectLocator.search("发布区", in: reopened)
        #expect(hits.contains { $0.kind == .region && $0.objectID == region.id && $0.nodeIDs.contains(boundaryNode.id) })
        let farHits = CanvasObjectLocator.search("已更新", in: reopened)
        #expect(farHits.count == 1 && farHits[0].pageID == page2.id && farHits[0].pageIndex == 1)
        let sceneHits = CanvasObjectLocator.search("开场", in: reopened)
        #expect(sceneHits.first?.kind == .scene && sceneHits.first?.nodeIDs == [nodeA.id])

        let usages = CanvasAssetIndex.usages(in: reopened)
        #expect(usages.count == 2)
        let sharedUsage = usages.first { $0.assetID == sharedAsset }!
        #expect(sharedUsage.hasConflictingLocators)
        #expect(sharedUsage.pageIDs == [page1.id, page2.id])
        #expect(sharedUsage.nodeIDs == [nodeA.id, nodeC.id])
        let audit = await CanvasAssetIndex.audit(in: reopened) { locator in
            locator.id == formulaAsset
        }
        #expect(audit.first { $0.id == formulaAsset }?.isAvailable == true)
        #expect(audit.first { $0.id == sharedAsset }?.isAvailable == false)
    }
}
