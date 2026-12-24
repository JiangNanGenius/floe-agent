// SPDX-License-Identifier: MPL-2.0
import XCTest

@MainActor
final class HolidayEffectsUITests: XCTestCase {
    func testNewTaskAndAppearanceSetting() {
        continueAfterFailure = false
        let originalOrientation = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = originalOrientation }
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        let common = ["-ui-testing", "--ui-test-skip-onboarding", "--ui-test-preserve-animations"]
        let regular = common + ["-ui-testing-ipad", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                                "-floe.settings.appearance", "light"]
        let replay = app.buttons["home.holiday.replay"].firstMatch
        func launch(_ day: String, arguments: [String]) {
            app.launchArguments = arguments
            app.launchEnvironment["FLOE_UI_TEST_HOLIDAY_DAY"] = day
            app.launch()
            XCTAssertTrue(app.buttons["home.temporary.toggle"].firstMatch.waitForExistence(timeout: 25))
        }
        func screenshot(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        func toggle(from previous: String) {
            app.buttons["sidebar.settings"].firstMatch.tap()
            let general = app.descendants(matching: .any)["settings.section.general"].firstMatch
            XCTAssertTrue(general.waitForExistence(timeout: 10))
            general.tap()
            let themes = app.buttons["appearance.themes"].firstMatch
            XCTAssertTrue(themes.waitForExistence(timeout: 10))
            themes.tap()
            let setting = app.switches["appearance.holidayEffects"].firstMatch
            XCTAssertTrue(setting.waitForExistence(timeout: 10))
            XCTAssertEqual(setting.value as? String, previous)
            screenshot("appearance-" + previous)
            setting.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.5)).tap()
            let changed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", previous == "1" ? "0" : "1"), object: setting
            )
            XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 5), .completed)
        }

        launch("20261224", arguments: regular)
        XCTAssertTrue(replay.waitForExistence(timeout: 10))
        XCTAssertEqual(replay.label, "重播动画")
        XCTAssertGreaterThanOrEqual(replay.frame.width, 44)
        XCTAssertGreaterThanOrEqual(replay.frame.height, 44)
        replay.tap()
        screenshot("new-task-light")
        Thread.sleep(forTimeInterval: 2.6)
        screenshot("snow-after-entry")
        Thread.sleep(forTimeInterval: 0.7)
        screenshot("snow-falling")
        toggle(from: "1")
        app.terminate()
        launch("20261224", arguments: regular)
        XCTAssertFalse(replay.waitForExistence(timeout: 2))
        toggle(from: "0")
        app.terminate()
        for day in ["20260405", "20280627"] {
            launch(day, arguments: regular)
            XCTAssertFalse(replay.waitForExistence(timeout: 2))
            screenshot(day)
            app.terminate()
        }
        launch("20261224", arguments: regular + ["-floe.settings.reduceMotion", "YES"])
        XCTAssertFalse(replay.waitForExistence(timeout: 2))
        screenshot("reduced")
        app.terminate()
        launch("20261225", arguments: common + ["--ui-test-phone-width", "-AppleLanguages", "(en)",
                                               "-AppleLocale", "en_US", "-floe.settings.appearance", "dark"])
        XCTAssertTrue(replay.waitForExistence(timeout: 10))
        XCTAssertEqual(replay.label, "Replay animation")
        screenshot("new-task-compact-dark")
        app.buttons["home.temporary.toggle"].firstMatch.tap()
        XCTAssertTrue(replay.waitForNonExistence(timeout: 10))
    }

    func testConversationAndWorkspace() {
        continueAfterFailure = false
        let originalOrientation = XCUIDevice.shared.orientation
        defer { XCUIDevice.shared.orientation = originalOrientation }
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        let args = ["--ui-test-skip-onboarding", "-ui-testing", "-ui-testing-ipad", "--ui-test-preserve-animations",
                    "-AppleLanguages", "(en)", "-AppleLocale", "en_US", "-floe.settings.appearance", "dark"]
        func snapshot(_ name: String) {
            let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            a.name = name
            a.lifetime = .keepAlways
            add(a)
        }
        app.launchEnvironment["FLOE_UI_TEST_HOLIDAY_DAY"] = "20260217"
        app.launchArguments = args + ["--ui-test-native-answer-fixture", "message-burst"]
        app.launch()
        let viewport = app.scrollViews["thread.messages.viewport"].firstMatch
        XCTAssertTrue(viewport.waitForExistence(timeout: 25))
        XCTAssertFalse(app.buttons["home.holiday.replay"].exists)
        snapshot("spring-thread")
        // First visible content must stay below the shelf when the split
        // view promotes the toolbar into the parent navigation bar.
        let bars = app.navigationBars.allElementsBoundByIndex.filter {
            $0.frame.midX > viewport.frame.minX && !$0.frame.isEmpty
        }
        let top = bars.map(\.frame.maxY).max() ?? app.frame.minY
        XCTAssertGreaterThanOrEqual(viewport.frame.minY - top, 26)
        let editor = app.textViews["composer.input"].firstMatch
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        editor.tap()
        editor.typeText("Spring draft")
        viewport.swipeDown()
        XCTAssertTrue((editor.value as? String)?.contains("Spring draft") == true)
        snapshot("spring-draft")
        app.terminate()
        app.launchArguments = args
        app.launch()
        let center = app.descendants(matching: .any)["sidebar.task_center"].firstMatch
        XCTAssertTrue(center.waitForExistence(timeout: 20))
        center.tap()
        Thread.sleep(forTimeInterval: 2.7)
        snapshot("spring-center")
        Thread.sleep(forTimeInterval: 0.8)
        snapshot("spring-center-late")
        app.terminate()
    }
}
