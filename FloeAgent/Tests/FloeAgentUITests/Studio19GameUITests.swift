// SPDX-License-Identifier: MPL-2.0
import XCTest
import UIKit

@MainActor
final class Studio19GameUITests: XCTestCase {
    func testGameAssistantAndNestedIDEFromExplorer() throws {
        try exerciseProject(kind: "游戏", name: "Game-" + UUID().uuidString.prefix(7))
    }

    func testDocumentManualEditAssistantAndReopenFromIDE() throws {
        try exerciseProject(kind: "文件", name: "Energy-" + UUID().uuidString.prefix(7))
    }

    func testPCBDeliveryFromIDE() throws {
        try exerciseProject(kind: "电路设计", name: "Board-" + UUID().uuidString.prefix(7))
    }

    private func exerciseProject(kind: String, name: String) throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing",
                               "-ui-testing-ipad", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-ide-fixture"]
        let previous = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = previous }
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { app.terminate() }
        func tap(_ element: XCUIElement, timeout: TimeInterval = 20) {
            XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing \(element)")
            element.tap()
        }
        // AX can advertise the button before the cold-launch overlay has
        // disappeared. A tap with a (-1, -1) hit point never presents Settings.
        let settings = app.buttons["sidebar.settings"]
        XCTAssertTrue(settings.wait(for: \.isHittable, toEqual: true, timeout: 60))
        settings.tap()
        let firstSection = app.staticTexts.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "settings.section."
        )).firstMatch
        XCTAssertTrue(firstSection.waitForExistence(timeout: 15))
        let section = app.staticTexts["settings.section.files"].firstMatch
        for _ in 0..<8 {
            if section.exists && section.isHittable { break }
            let anchor = app.staticTexts.matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.section."))
                .allElementsBoundByIndex.first(where: { $0.isHittable })
            (anchor ?? app).swipeUp()
        }
        tap(section)
        tap(app.buttons["settings.files.manage"])
        let workspace = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "files.workspace.", "批量选择测试"
        )).firstMatch
        if !workspace.exists {
            let search = app.searchFields["搜索工作区或聊天"]
            tap(search)
            search.typeText("批量选择测试\n")
        }
        tap(workspace)
        // Prior runs deliberately keep their projects. The lazy file list can
        // place the seed file below the visible rows after a new project sorts in.
        let seed = app.staticTexts["IDE验收.txt"].firstMatch
        let row = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@", "fileTree.row.menu."
        )).firstMatch
        if !seed.waitForExistence(timeout: 3), row.waitForExistence(timeout: 10) {
            // Drag inside the file pane, away from row menus and the resize handle.
            let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.80))
            let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.37))
            for _ in 0..<8 {
                if seed.exists { break }
                start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.1)
            }
        }
        if !seed.exists {
            let listing = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            listing.name = "IDE workspace file list"
            add(listing)
        }
        tap(seed)
        tap(app.buttons["file.preview.openIDE"])
        XCTAssertTrue(app.textViews["workspace.ide.nativeEditor"].waitForExistence(timeout: 30))
        tap(app.buttons["workspace.ide.newProject"])
        tap(app.descendants(matching: .any).matching(identifier: "studio.project.kind").firstMatch)
        let option = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", kind)).firstMatch
        tap(option)
        let field = app.textFields["studio.project.name"]
        tap(field)
        field.typeText(name)
        tap(app.buttons["studio.project.add"])
        if kind == "电路设计" {
            let addSheet = app.buttons["添加原理图页"].firstMatch
            let first = app.buttons["electronics.sheet.tab.0"].firstMatch
            let second = app.buttons["electronics.sheet.tab.1"].firstMatch
            tap(addSheet, timeout: 30)
            XCTAssertTrue(second.wait(for: \.isSelected, toEqual: true, timeout: 10))
            tap(app.buttons["管理当前图页"].firstMatch)
            tap(app.buttons["重命名"].firstMatch)
            let pageName = app.alerts.firstMatch.textFields.firstMatch
            tap(pageName)
            pageName.typeText("-PWM")
            tap(app.alerts.firstMatch.buttons["保存"])
            XCTAssertTrue(app.buttons.matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "electronics.sheet.tab.1", "PWM")).firstMatch.waitForExistence(timeout: 8))
            tap(first)
            XCTAssertTrue(first.wait(for: \.isSelected, toEqual: true, timeout: 5))
            tap(second)
            XCTAssertTrue(second.wait(for: \.isSelected, toEqual: true, timeout: 5))
            // IDE file details can remain in the AX tree behind the full-screen cover.
            // The visible status bar must not share space with a floating save badge.
            let status = app.descendants(matching: .any)["electronics.status"].firstMatch
            XCTAssertTrue(status.waitForExistence(timeout: 8))
            let bar = status.frame
            XCTAssertFalse(bar.isEmpty)
            for badge in app.buttons.matching(identifier: "studio.save.status").allElementsBoundByIndex {
                XCTAssertFalse(badge.frame.intersects(bar), "Save badge overlaps PCB grid readout")
            }
            let pages = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            pages.name = "Schematic sheets"
            pages.lifetime = .keepAlways
            add(pages)
            tap(app.buttons["space.editor.done"], timeout: 30)
            XCTAssertTrue(app.buttons["studio.project.open"].waitForExistence(timeout: 30))
            tap(app.buttons["workspace.ide.tab.close"].firstMatch)
            tap(app.buttons["fileTree.row." + name + ".floeeda"])
            XCTAssertTrue(second.waitForExistence(timeout: 30))
            XCTAssertTrue(second.label.contains("PWM"), "The renamed page must survive reopening the original")
            tap(app.buttons["space.editor.done"])
            tap(app.buttons["studio.project.delivery"])
            tap(app.buttons["重新检查"].firstMatch)
            XCTAssertTrue(app.navigationBars["检查与交付"].waitForExistence(timeout: 15))
            // Two buttons in one List row must not share the row action.
            XCTAssertFalse(app.alerts["保留当前版本"].waitForExistence(timeout: 2))
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "PCB review"
            shot.lifetime = .keepAlways
            add(shot)
            tap(app.buttons["studio.delivery.ask"].firstMatch)
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "studio.assistant.content").firstMatch.waitForExistence(timeout: 25))
            tap(app.buttons["studio.assistant.close"])
            tap(app.navigationBars["检查与交付"].buttons["完成"])
            XCTAssertTrue(app.buttons["studio.project.open"].waitForExistence(timeout: 20))
            return
        }
        if kind == "文件" {
            let editor = app.textViews["space.document.editor"]
            let report = "Monthly energy use 120 kWh"
            tap(editor)
            editor.typeText(report)
            tap(app.buttons["space.editor.done"])
            XCTAssertTrue(app.buttons["studio.project.open"].waitForExistence(timeout: 30))
            tap(app.buttons["workspace.ide.tab.close"].firstMatch)
            tap(app.buttons["fileTree.row." + name + ".floework"])
            XCTAssertTrue(editor.waitForExistence(timeout: 25))
            XCTAssertTrue((editor.value as? String)?.contains(report) == true)
            tap(app.buttons["space.editor.assistant"])
            let assistant = app.descendants(matching: .any).matching(identifier: "studio.assistant.content").firstMatch
            XCTAssertTrue(assistant.waitForExistence(timeout: 25))
            tap(app.buttons["studio.assistant.close"])
            tap(app.buttons["space.editor.done"])
            return
        }
        tap(app.buttons["game.overview.ide"])
        tap(app.buttons["workspace.ide.close"].firstMatch)
        tap(app.buttons["game.overview.aiModify"])
        let assistant = app.descendants(matching: .any).matching(identifier: "studio.assistant.content").firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 25))
        tap(app.buttons["studio.assistant.close"])
        tap(app.buttons["game.project.done"])
        XCTAssertTrue(app.buttons["studio.project.open"].waitForExistence(timeout: 30))
        tap(app.buttons["workspace.ide.tab.close"].firstMatch)
        tap(app.buttons["fileTree.row." + name + ".floework"])
        XCTAssertTrue(app.buttons["game.overview.ide"].waitForExistence(timeout: 30))
        tap(app.buttons["game.project.done"])
        tap(app.buttons["studio.project.assistant"])
        XCTAssertTrue(assistant.waitForExistence(timeout: 25))
        tap(app.buttons["studio.assistant.close"])
        tap(app.buttons["game.project.done"])
    }
}
