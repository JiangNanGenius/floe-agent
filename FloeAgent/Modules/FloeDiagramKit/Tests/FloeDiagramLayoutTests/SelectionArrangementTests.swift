// SPDX-License-Identifier: MPL-2.0
import Foundation
import Testing
import FloeDiagramCore
import FloeDiagramLayout

@Suite struct SelectionArrangementTests {
    private func box(_ title: String, _ x: Double, _ y: Double, _ w: Double, _ h: Double, locked: Bool = false) -> DiagramElement {
        DiagramElement(kind: .rectangle, title: title, frame: DiagramRect(x: x, y: y, width: w, height: h), isLocked: locked)
    }

    @Test func distributeUsesEqualVisualGapsForDifferentWidths() throws {
        let a = box("A", 0, 10, 80, 40)
        let b = box("B", 150, 30, 200, 100)
        let c = box("C", 500, 0, 120, 60)
        let page = DiagramPage(structure: .free, elements: [a, b, c])
        let plan = try DiagramSelectionArranger.distribute(.horizontal, page: page, selection: [a.id, b.id, c.id])
        let fa = plan.frames[a.id] ?? a.frame!
        let fb = plan.frames[b.id] ?? b.frame!
        let fc = plan.frames[c.id] ?? c.frame!
        #expect(fa.x == 0 && fc.maxX == 620)
        let gap1 = fb.x - fa.maxX, gap2 = fc.x - fb.maxX
        #expect(abs(gap1 - gap2) < 0.0001)
        #expect(abs(gap1 - ((620 - 80 - 200 - 120) / 2)) < 0.0001)
        #expect(fa.y == 10 && fc.y == 0)

        let fixed = try DiagramSelectionArranger.distribute(.horizontal, page: page, selection: [a.id, b.id, c.id], spacing: 24)
        let xa = fixed.frames[a.id] ?? a.frame!, xb = fixed.frames[b.id] ?? b.frame!, xc = fixed.frames[c.id] ?? c.frame!
        #expect(abs((xb.x - xa.maxX) - 24) < 0.0001)
        #expect(abs((xc.x - xb.maxX) - 24) < 0.0001)
    }

    @Test func alignSixWaysAndLockedCarriersStayPut() throws {
        let locked = box("Locked", -300, 400, 100, 100, locked: true)
        let a = box("A", 0, 0, 60, 40)
        let b = box("B", 200, 100, 120, 80)
        let page = DiagramPage(structure: .free, elements: [locked, a, b])
        let ids: Set<UUID> = [locked.id, a.id, b.id]
        let expected: [DiagramSelectionArranger.Alignment: (Double, Double)] = [
            .left: (-300, -300), .right: (320, 320), .centerX: (10, 10),
            .top: (0, 0), .bottom: (500, 500), .centerY: (250, 250)
        ]
        for (mode, pair) in expected {
            let plan = try DiagramSelectionArranger.align(mode, page: page, selection: ids)
            #expect(plan.frames[locked.id] == nil)
            #expect(plan.skippedLockedIDs.contains(locked.id))
            let fa = plan.frames[a.id] ?? a.frame!, fb = plan.frames[b.id] ?? b.frame!
            if mode == .left || mode == .right || mode == .centerX {
                let va = mode == .left ? fa.x : mode == .right ? fa.maxX : fa.center.x
                let vb = mode == .left ? fb.x : mode == .right ? fb.maxX : fb.center.x
                #expect(abs(va - pair.0) < 0.0001 && abs(vb - pair.1) < 0.0001)
            } else {
                let va = mode == .top ? fa.y : mode == .bottom ? fa.maxY : fa.center.y
                let vb = mode == .top ? fb.y : mode == .bottom ? fb.maxY : fb.center.y
                #expect(abs(va - pair.0) < 0.0001 && abs(vb - pair.1) < 0.0001)
            }
        }
        let edits = try DiagramSelectionArranger.align(.right, page: page, selection: ids).edits(on: page)
        let doc = DiagramDocument(pages: [page])
        let committed = try DiagramEditEngine.applying(.init(documentID: doc.id, expectedRevision: 0, edits: edits), to: doc)
        #expect(committed.pages[0].elements.first { $0.id == locked.id }?.frame == locked.frame)
    }

    @Test func containerMovesRigidlyAndTidyGridCentersHeterogeneousCards() throws {
        var group = box("Group", 0, 0, 400, 300)
        group.kind = .group
        var child = box("Child", 40, 60, 120, 50)
        child.containerID = group.id
        let other = box("Other", 800, 500, 200, 80)
        let page = DiagramPage(structure: .free, elements: [group, child, other])
        let aligned = try DiagramSelectionArranger.align(.top, page: page, selection: [group.id, other.id])
        let movedGroup = aligned.frames[group.id] ?? group.frame!
        let movedChild = aligned.frames[child.id] ?? child.frame!
        #expect(abs((movedChild.y - movedGroup.y) - 60) < 0.0001)

        let tidy = try DiagramSelectionArranger.tidyGrid(page: page, selection: [group.id, child.id, other.id], spacing: 20, columns: 2)
        #expect(tidy.frames[group.id] != nil && tidy.frames[other.id] != nil)
        #expect(tidy.skippedLockedIDs.isEmpty)
        let boxes = [group.id, other.id].compactMap { tidy.frames[$0] }
        #expect(boxes.count == 2 && !boxes[0].intersects(boxes[1]))
        #expect(throws: DiagramError.self) {
            try DiagramSelectionArranger.tidyGrid(page: page, selection: [group.id, other.id], spacing: .nan)
        }
    }
}
