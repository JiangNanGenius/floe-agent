// SPDX-License-Identifier: MPL-2.0
import Foundation
import XCTest
import FloeElectronicsCore
@testable import FloeElectronicsUI

@MainActor final class EDSheetTests: XCTestCase {
    func testSchematicSelectionUsesProjectOrderAndValidatesBeforeDrawing() throws {
        var project = EDAProject(title: "电路 & 调试")
        project.sheets = (1...501).map { EDASheet(name: "图页\($0)") }
        let first = project.sheets[0].id, last = project.sheets[500].id
        project.sheets[500].labels = [.init(name: "输出 & VCC", position: .init(7, 11))]
        let before = project
        func draw(_ ids: [UUID], revision: UInt64 = 0) throws -> EDAExchangeBundle {
            try EDAExchange.export(project, format: .schematicSVG,
                                   schematic: .init(revision: revision, sheetIDs: ids))
        }
        XCTAssertThrowsError(try EDAExchange.export(project, format: .schematicSVG)) { error in
            XCTAssertEqual(error as? EDAError, .invalid("schematic page limit"))
        }
        XCTAssertThrowsError(try draw([]))
        XCTAssertThrowsError(try draw([last, last]))
        XCTAssertThrowsError(try draw([last, UUID()]))
        let scope = EDASchematicExport(revision: 0, sheetIDs: [last])
        XCTAssertThrowsError(try EDAExchange.export(project, format: .boardSVG, schematic: scope))
        XCTAssertThrowsError(try EDAExchange.export(project, format: .schematicSVG, schematic: scope,
                                                     cancelled: { true })) { error in
            XCTAssertEqual(error as? EDAError, .cancelled)
        }
        let single = try draw([last])
        XCTAssertEqual(single.files.map(\.name), ["Sheet-501-图页501.svg"])
        let xml = String(decoding: try XCTUnwrap(single.files.first).data, as: UTF8.self)
        XCTAssertTrue(xml.contains("电路 &amp; 调试 — 图页501") && xml.contains("输出 &amp; VCC"))
        XCTAssertEqual(try draw([last, first]).files.map(\.name), ["Sheet-001-图页1.svg", "Sheet-501-图页501.svg"])
        XCTAssertEqual(project, before)
        project.sheets.swapAt(0, 500)
        project.revision += 1
        XCTAssertThrowsError(try draw([last]))
        XCTAssertEqual(try draw([first, last], revision: 1).files.map(\.name),
                       ["Sheet-001-图页501.svg", "Sheet-501-图页1.svg"])
        project.sheets.removeLast()
        XCTAssertEqual(try EDAExchange.export(project, format: .schematicSVG).files.count, 500)
    }

    func testMultiSheetEditingConnectivityAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floe-eda-pages-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, original) = try await EDWorkbenchSession.createNew(root: root, title: "Motor controller")
        let first = original.sheets[0].id, second = UUID()
        func apply(_ action: EDSheetAction) async throws {
            try await session.transaction(expectedRevision: session.revision) { try action.perform(in: &$0) }
        }
        try await apply(.rename(first, "Power"))
        try await apply(.add(second, "Logic"))
        let left = EDANetLabel(name: "PWM", position: .init(10, 10), scope: .global)
        var right = EDANetLabel(name: "PWM", position: .init(10, 10), scope: .local)
        let wire1 = EDAWire(points: [.zero, left.position]), wire2 = EDAWire(points: [.zero, right.position])
        let component = EDAComponent(symbolID: original.symbols[0].id, footprintID: original.footprints[0].id,
                                     reference: "R12", value: "10k")
        let placement = EDASymbolPlacement(componentID: component.id, position: .init(50, 20))
        try await session.apply([.putComponent(component), .placeSymbol(sheet: second, placement),
                                 .putWire(sheet: first, wire1), .putWire(sheet: second, wire2),
                                 .putLabel(sheet: first, left), .putLabel(sheet: second, right)])
        XCTAssertEqual(try session.netlist().nets.filter { $0.labels.contains("PWM") }.count, 2)
        right.scope = .global
        try await session.apply([.putLabel(sheet: second, right)])
        let nets = try session.netlist().nets.filter { $0.labels.contains("PWM") }
        XCTAssertEqual(nets.count, 1)
        XCTAssertEqual(Set(nets.first?.wireIDs ?? []), [wire1.id, wire2.id])
        let hit = EDSheetNavigator.results(in: session.project, selected: first, query: "r12")
        XCTAssertEqual(hit.map(\.id), [second])
        XCTAssertEqual(hit.first?.hits.first?.id, placement.id)
        XCTAssertEqual(EDSheetNavigator.results(in: session.project, selected: first, query: "pwm").count, 2)
        try await apply(.move(second, -1))
        XCTAssertEqual(session.project.sheets.map(\.id), [second, first])
        try await session.undo()
        XCTAssertEqual(session.project.sheets.map(\.id), [first, second])
        try await session.redo()
        let store = try EDAProjectStore(root: root, projectID: original.id)
        let reopened = try await EDWorkbenchSession(store: store)
        XCTAssertEqual(reopened.project, session.project)
        XCTAssertEqual(reopened.project.sheets.map(\.name), ["Logic", "Power"])
        XCTAssertEqual(try reopened.netlist().nets, try session.netlist().nets)
        let native = try EDAExchange.export(reopened.project, format: .project)
        XCTAssertEqual(try EDAExchange.decodeProject(XCTUnwrap(native.files.first).data), session.project)
        let svg = try EDAExchange.export(reopened.project, format: .schematicSVG)
        XCTAssertEqual(svg.files.map(\.name), ["Sheet-001-Logic.svg", "Sheet-002-Power.svg"])
        XCTAssertTrue(String(decoding: svg.files[0].data, as: UTF8.self).contains("Motor controller — Logic"))
        var imported = reopened.project
        imported.sheets[0].name = "../<Main>:" + String(repeating: "电", count: 100)
        let safe = try EDAExchange.export(imported, format: .schematicSVG).files[0]
        XCTAssertFalse(safe.name.contains("/"))
        XCTAssertTrue(safe.name.utf8.count < 240)
        XCTAssertTrue(String(decoding: safe.data, as: UTF8.self).contains("&lt;Main&gt;"))
        XCTAssertTrue(svg.files.allSatisfy { String(decoding: $0.data, as: UTF8.self).contains("PWM") })

        let previousRevision = reopened.revision
        let pageSelection = EDASchematicExport(revision: previousRevision, sheetIDs: [first])
        let selected = try await reopened.export(format: .schematicSVG, boardID: nil, variant: "Default",
                                                 schematic: pageSelection)
        XCTAssertEqual(selected.files, [svg.files[1]])
        XCTAssertEqual(reopened.revision, previousRevision)
        try await reopened.transaction(expectedRevision: previousRevision) { value in
            try EDSheetAction.rename(first, "Power renamed").perform(in: &value)
        }
        do {
            _ = try await reopened.export(format: .schematicSVG, boardID: nil, variant: "Default", schematic: pageSelection)
            XCTFail("An old selection must not be regenerated")
        } catch EDAError.staleRevision { }
        try await reopened.undo()
        XCTAssertEqual(reopened.project.sheets.map(\.name), ["Logic", "Power"])
    }

    func testDeleteOnlyEmptyUnlinkedAndRejectDuplicateNames() async throws {
        var project = EDABuiltinLibrary.makeProject(title: "Controller")
        let first = project.sheets[0].id, second = UUID()
        XCTAssertThrowsError(try EDSheetAction.removeEmpty(first).perform(in: &project))
        try EDSheetAction.add(second, "Signals").perform(in: &project)
        XCTAssertThrowsError(try EDSheetAction.rename(first, "  signals ").perform(in: &project))
        XCTAssertThrowsError(try EDSheetAction.add(UUID(), "   ").perform(in: &project))
        project.sheets[0].children = [.init(childSheetID: second, name: "Subpage")]
        XCTAssertThrowsError(try EDSheetAction.removeEmpty(second).perform(in: &project))
        XCTAssertThrowsError(try EDSheetAction.removeEmpty(first).perform(in: &project))
        project.sheets[0].children = []
        project.sheets[1].labels = [.init(name: "GND", position: .zero)]
        XCTAssertThrowsError(try EDSheetAction.removeEmpty(second).perform(in: &project))
        project.sheets[1].labels = []
        try EDSheetAction.removeEmpty(second).perform(in: &project)
        XCTAssertEqual(project.sheets.map(\.id), [first])
    }

    func testSubsheetPortIsScopedToItsParentAndCheckedForMismatch() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("floe-subpage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (session, original) = try await EDWorkbenchSession.createNew(root: root, title: "Controller")
        let parent = original.sheets[0].id, child = UUID(), other = UUID()
        try await session.transaction { project in
            try EDSheetAction.child(parent: parent, id: child, name: "Driver").perform(in: &project)
            try EDSheetAction.add(other, "Standalone").perform(in: &project)
        }
        var reordered = session.project
        try EDSheetAction.move(child, 1).perform(in: &reordered)
        let outline = EDSheetNavigator.outline(reordered.sheets)
        XCTAssertEqual(outline.map(\.id), [parent, child, other])
        XCTAssertEqual(outline.map(\.depth), [0, 1, 0])
        XCTAssertEqual(outline.map(\.number), [1, 3, 2])
        XCTAssertEqual(outline[1].parentName, original.sheets[0].name)
        let signal = EDANetLabel(name: "PWM", position: .zero, scope: .hierarchical)
        let a = EDAWire(points: [.zero, .init(10, 0)])
        let b = EDAWire(points: [.zero, .init(0, 10)])
        let c = EDAWire(points: [.zero, .init(15, 0)])
        try await session.apply([.putLabel(sheet: child, signal), .putWire(sheet: parent, a),
                                 .putWire(sheet: child, b), .putWire(sheet: other, c),
                                 .putLabel(sheet: other, .init(name: "PWM", position: .zero, scope: .global))])
        let missing = try XCTUnwrap(session.erc().issues.first { $0.code == "subsheet_pin_missing" })
        XCTAssertEqual(missing.details["sheetID"], child.uuidString)
        let linkID = try XCTUnwrap(session.project.sheets[0].children.first?.id)
        let port = EDPendingPort(parentID: parent, linkID: linkID, name: "PWM", revision: session.revision)
        try await session.apply([port.edit(in: session.project, at: .zero)])
        XCTAssertThrowsError(try port.edit(in: session.project, at: .zero))
        XCTAssertFalse(try session.erc().issues.contains { $0.code.hasPrefix("subsheet_") })
        let signalNet = try XCTUnwrap(session.netlist().nets.first { $0.wireIDs.contains(a.id) })
        XCTAssertEqual(Set(signalNet.wireIDs), [a.id, b.id])
        try await session.transaction { project in try EDSheetAction.rename(child, "Motor").perform(in: &project) }
        XCTAssertEqual(session.project.sheets[0].children.first?.name, "Motor")
        let svg = try EDAExchange.export(session.project, format: .schematicSVG)
        XCTAssertTrue(String(decoding: svg.files[0].data, as: UTF8.self).contains("Motor ▸ PWM"))
        try await session.apply([.removeSchematicObject(sheet: child, object: signal.id)])
        XCTAssertTrue(try session.erc().issues.contains { $0.code == "subsheet_label_missing" })
        try await session.undo()
        let saved = try await EDAProjectStore(root: root, projectID: original.id).load()
        XCTAssertEqual(saved.project.sheets, session.project.sheets)
        XCTAssertEqual(try EDAConnectivity.derive(saved.project).nets.first { $0.id == signalNet.id }, signalNet)
    }
}
