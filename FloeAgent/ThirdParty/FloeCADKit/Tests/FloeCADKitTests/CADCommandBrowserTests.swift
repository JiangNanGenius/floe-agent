// SPDX-License-Identifier: MPL-2.0

import XCTest
@testable import FloeCAD

final class CADCommandBrowserTests: XCTestCase {
    func testEmptyQueryFollowsContextAndOnlyOffersExecutableCommands() {
        let registry = CommandRegistry()
        for (sketch, selected, expected) in [
            (false, false, AppCommand.Category.modeling),
            (false, true, .transform),
            (true, true, .sketch)
        ] {
            let rows = CADCommandBrowser.rows(registry: registry, query: " ",
                                              draftingOnly: false, sketching: sketch, bodySelected: selected)
            XCTAssertEqual(rows.first?.category, expected)
            XCTAssertEqual(Set(rows.map(\.id)), Set(CommandRegistry.launchableCommands.map(\.id)))
            XCTAssertEqual(rows.count, Set(rows.map(\.id)).count)
        }
    }

    func testRecentOrderIsStableAndFilteredForDrafting() {
        var registry = CommandRegistry()
        registry.markUsed("sketch.circle")
        registry.markUsed("view.fit")
        registry.markUsed("model.move")
        registry.markUsed("project.export")
        let rows = CADCommandBrowser.rows(registry: registry, query: "",
                                          draftingOnly: false, sketching: true, bodySelected: false)
        XCTAssertEqual(rows.prefix(3).map(\.id), ["model.move", "view.fit", "sketch.circle"])
        XCTAssertEqual(rows.count, Set(rows.map(\.id)).count)
        let drawing = CADCommandBrowser.rows(registry: registry, query: "",
                                             draftingOnly: true, sketching: false, bodySelected: false)
        XCTAssertEqual(drawing.prefix(2).map(\.id), ["view.fit", "sketch.circle"])
        XCTAssertTrue(drawing.allSatisfy { CADDraftingCommandAvailability.allows($0.id) })
    }

    func testTypedSearchPreservesRegistryRankingAndEmptyResults() {
        var registry = CommandRegistry()
        registry.markUsed("model.move")
        for query in ["p3", "fit", "line", "xzqxzxz"] {
            let rows = CADCommandBrowser.rows(registry: registry, query: query,
                                              draftingOnly: false, sketching: false, bodySelected: true)
            XCTAssertEqual(rows, registry.search(query))
        }
    }
}
