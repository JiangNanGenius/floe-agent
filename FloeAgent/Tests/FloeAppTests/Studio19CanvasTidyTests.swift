// SPDX-License-Identifier: MPL-2.0
#if canImport(UIKit)
import XCTest
import FloeCore
import FloeCanvasCore
import FloeCanvasIntegration
@testable import FloeApp

@MainActor final class Studio19CanvasTidyTests: XCTestCase {
    private typealias Node = FloeCore.CanvasNode
    private typealias Project = FloeCore.CanvasProject

    private func card(_ x: Double, _ y: Double, width: Double = 100, height: Double = 60,
                      angle: Double = 0, locked: Bool = false, parent: UUID? = nil) -> Node {
        Node(kind: .stickyNote, text: "项目 \(x), \(y)", position: .init(x: x, y: y),
             size: .init(width: width, height: height), rotation: angle, isLocked: locked,
             groupID: parent, metadata: ["untouched": "yes"])
    }

    private func project(_ cards: [Node]) -> Project {
        let link = FloeCore.CanvasConnection(sourceNodeID: cards[0].id, destinationNodeID: cards[1].id,
            kind: .arrow, label: "Reference", sourcePort: .trailing, destinationPort: .leading)
        let page = FloeCore.CanvasDocument(name: "第一张", nodes: cards, connections: [link])
        return Project(id: UUID(), name: "整理", documents: [page], selectedDocumentID: page.id)
    }

    private func selection(_ project: Project, _ ids: Set<UUID>) throws -> CanvasTidySelection {
        try XCTUnwrap(CanvasTidySelection(project: project, selectedIDs: ids))
    }

    func testSmartRowsReadLeftToRightWithDifferentSizesAndRotations() throws {
        let nodes = [card(480, 70), card(0, 80, width: 40, height: 240, angle: 90),
                     card(530, 400, width: 280), card(0, 395)]
        let source = project(nodes)
        let ids = Set(nodes.map(\.id))
        let input = try selection(source, ids)
        let grid = try CanvasTidyPlan(selection: input, options: .init(layout: .grid, spacing: 24, columns: 2))
        let arranged = try grid.applying(to: source, selectedIDs: ids)
        let cards = arranged.documents[0].nodes
        XCTAssertEqual(cards[0].y, cards[1].y, accuracy: 0.0001)
        XCTAssertEqual(cards[0].x, cards[2].x, accuracy: 0.0001)
        XCTAssertEqual(cards[1].x, cards[3].x, accuracy: 0.0001)
        XCTAssertEqual(cards[0].x - cards[1].x, 120 + 24 + 140, accuracy: 0.0001)
        XCTAssertEqual(cards[3].y - cards[1].y, 30 + 24 + 30, accuracy: 0.0001)
        XCTAssertEqual(source.documents[0].nodes, nodes)
        XCTAssertEqual(arranged.documents[0].connections, source.documents[0].connections)
        XCTAssertEqual(grid.before.links.count, 1)
        XCTAssertEqual(grid.after.links.count, 1)
        XCTAssertEqual(grid.after.links[0].0.x, cards[0].x, accuracy: 0.0001)
        let row = try CanvasTidyPlan(selection: input, options: .init(layout: .row, spacing: 8))
        let column = try CanvasTidyPlan(selection: input, options: .init(layout: .column, spacing: 16))
        XCTAssertEqual(row.rows, 1)
        XCTAssertEqual(column.columns, 1)
        for pair in zip(row.after.blocks, row.after.blocks.dropFirst()) {
            XCTAssertEqual(pair.1.minX - pair.0.maxX, 8, accuracy: 0.0001)
        }
        for pair in zip(column.after.blocks, column.after.blocks.dropFirst()) {
            XCTAssertEqual(pair.1.minY - pair.0.maxY, 16, accuracy: 0.0001)
        }
    }

    func testCompleteGroupsMoveRigidlyPartialAndLockedGroupsStayPut() throws {
        var group = card(-600, 160, width: 360, height: 220)
        group.kind = .group
        var nested = card(-650, 150, parent: group.id)
        nested.kind = .group
        let child = card(-680, 120, parent: nested.id)
        let legacy = UUID(), partial = UUID(), locked = UUID()
        let cards = [group, nested, child, card(800, 40, parent: legacy), card(960, 40, parent: legacy),
                     card(0, 100, locked: true, parent: locked), card(150, 100, parent: locked),
                     card(360, 180, parent: partial), card(380, 250, parent: partial)]
        let original = project(cards)
        // Include the synthetic ID produced by selectionForNode for a legacy group.
        let ids = Set(cards.dropLast().map(\.id)).union([legacy])
        let preview = try CanvasTidyPlan(selection: selection(original, ids), options: .init(layout: .row))
        XCTAssertEqual(preview.unitCount, 2)
        XCTAssertEqual(preview.skippedCount, 3)
        let arranged = try preview.applying(to: original, selectedIDs: ids)
        let after = arranged.documents[0].nodes
        for (a, b) in [(0, 1), (0, 2), (3, 4)] {
            XCTAssertNotEqual(after[a].position, cards[a].position)
            XCTAssertEqual(after[a].x - after[b].x, cards[a].x - cards[b].x, accuracy: 0.0001)
            XCTAssertEqual(after[a].y - after[b].y, cards[a].y - cards[b].y, accuracy: 0.0001)
        }
        XCTAssertEqual(after.map(\.groupID), cards.map(\.groupID))
        XCTAssertEqual(after.suffix(4), cards.suffix(4))
        for rect in preview.after.blocks {
            for node in after.suffix(4) {
                XCTAssertFalse(rect.intersects(CGRect(x: node.x - 50, y: node.y - 30, width: 100, height: 60)))
            }
        }
        XCTAssertEqual(arranged.documents[0].connections, original.documents[0].connections)
    }

    func testStaleOrInsufficientSelectionNeverFallsBackToWholePage() throws {
        let nodes = [card(0, 0), card(550, 20), card(860, 420, locked: true)]
        let source = project(nodes)
        let ids = Set(nodes.map(\.id))
        XCTAssertThrowsError(try CanvasTidyPlan(selection: selection(source, [nodes[0].id, nodes[2].id]), options: .init()))
        XCTAssertThrowsError(try CanvasTidyPlan(selection: selection(source, ids.union([UUID()])), options: .init()))
        XCTAssertThrowsError(try CanvasTidyPlan(selection: selection(source, ids), options: .init(spacing: .nan)))
        let plan = try CanvasTidyPlan(selection: selection(source, ids), options: .init())
        XCTAssertThrowsError(try plan.applying(to: source, selectedIDs: [nodes[0].id]))
        var changed = source
        changed.revision += 1
        XCTAssertThrowsError(try plan.applying(to: changed, selectedIDs: ids))
        changed = source
        changed.documents[0].nodes[0].isLocked = true
        XCTAssertThrowsError(try plan.applying(to: changed, selectedIDs: ids))
        changed = source
        changed.documents[0].connections.removeAll()
        XCTAssertThrowsError(try plan.applying(to: changed, selectedIDs: ids))
    }

    func testLargeSelectionWrapsAndRepeatedPreviewIsStable() throws {
        let nodes = (0..<5000).map { card(Double($0 % 125) * 73, Double($0 / 125) * 56) }
        let source = project(nodes)
        let ids = Set(nodes.map(\.id))
        let input = try selection(source, ids)
        let plan = try CanvasTidyPlan(selection: input, options: .init())
        XCTAssertGreaterThan(plan.rows, 1)
        XCTAssertGreaterThan(plan.columns, 1)
        XCTAssertEqual(plan.unitCount, nodes.count)
        XCTAssertEqual(plan.positions, try CanvasTidyPlan(selection: input, options: .init()).positions)
        let arranged = try plan.applying(to: source, selectedIDs: ids)
        let repeated = try CanvasTidyPlan(selection: selection(arranged, ids), options: .init())
        XCTAssertTrue(repeated.positions.isEmpty)
        XCTAssertThrowsError(try repeated.applying(to: arranged, selectedIDs: ids))
    }

    #if DEBUG
    func testNativeStoreSingleCommitUndoRedoAfterReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CanvasTidy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = project((0..<128).map { card(Double($0) * 210, Double($0 % 5) * 96) })
        let record = PersonalContentRecord(id: source.id, kind: .canvas, title: source.name,
            createdAt: source.createdAt, modifiedAt: source.updatedAt, folders: [], relativePath: "Tidy.floeproject")
        let canonical = root.appendingPathComponent("Canvas")
        let repository = try FileCanvasRepository(root: canonical)
        try await repository.create(canvasID: source.id, snapshot: CanvasFrameworkProjection.snapshot(source), requestID: UUID())
        func open() throws -> WorkspaceCanvasStoreQualification {
            let fresh = try FileCanvasRepository(root: canonical)
            let backing = try CanvasFrameworkBacking(record: record, directory: root, repository: fresh)
            return WorkspaceCanvasStoreQualification(backing: backing, project: try backing.load())
        }
        let store = try open()
        let initial = try XCTUnwrap(store.selectedDocument)
        let ids = Set(initial.nodes.map(\.id))
        let plan = try CanvasTidyPlan(selection: selection(store.project, ids), options: .init())
        XCTAssertGreaterThan(plan.positions.count, 100)
        let revision = store.project.revision
        let planned = try plan.applying(to: store.project, selectedIDs: ids).documents[0]
        // CanvasEditEngine commits in canonical paint order, breaking ties by ID.
        let committedNodes = planned.nodes.sorted {
            $0.zIndex == $1.zIndex ? $0.id.uuidString < $1.id.uuidString : $0.zIndex < $1.zIndex
        }
        try store.applyTidy(plan, selectedIDs: ids)
        XCTAssertEqual(store.project.revision, revision + 1)
        XCTAssertThrowsError(try store.applyTidy(plan, selectedIDs: ids))
        let reopened = try open()
        XCTAssertEqual(reopened.selectedDocument?.nodes, committedNodes)
        XCTAssertEqual(reopened.selectedDocument?.connections, initial.connections)
        XCTAssertTrue(reopened.canUndo)
        reopened.undo()
        XCTAssertNil(reopened.saveError)
        XCTAssertEqual(try open().selectedDocument?.nodes, initial.nodes)
        reopened.redo()
        XCTAssertNil(reopened.saveError)
        let final = try open()
        XCTAssertEqual(final.selectedDocument?.nodes, committedNodes)
        XCTAssertEqual(final.selectedDocument?.connections, initial.connections)
    }
    #endif
}
#endif
