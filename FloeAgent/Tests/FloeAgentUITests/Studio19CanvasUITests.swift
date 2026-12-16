// SPDX-License-Identifier: MPL-2.0
import XCTest

@MainActor final class Studio19CanvasUITests: XCTestCase {
    func testCaptureNavigatePresentAndReturnToBoard() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-ui-testing", "-ui-testing-ipad", "--ui-test-skip-onboarding"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { app.terminate() }

        func tap(_ control: XCUIElement) {
            XCTAssertTrue(control.waitForExistence(timeout: 24), "Missing \(control)")
            control.tap()
        }
        func capture(_ name: String) {
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = name
            screenshot.lifetime = .keepAlways
            add(screenshot)
        }

        let creative = app.descendants(matching: .any).matching(identifier: "sidebar.creative").firstMatch
        XCTAssertTrue(creative.waitForExistence(timeout: 90))
        creative.tap()
        tap(app.buttons["canvas.home.create"])
        tap(app.buttons["canvas.start.blank"])
        if app.otherElements["canvas.onboarding"].waitForExistence(timeout: 3) {
            tap(app.buttons.matching(NSPredicate(format: "label IN %@", ["关闭", "Close"])).firstMatch)
        }
        let navigator = app.buttons["canvas.navigator.zoom"]
        tap(navigator)
        let captureButton = app.buttons["canvas.scene.capture"]
        tap(captureButton)
        tap(app.alerts.buttons["保存"])
        let play = app.buttons["canvas.scene.play"]
        XCTAssertTrue(play.waitForExistence(timeout: 15))
        capture("Canvas Navigator")
        tap(play)
        let end = app.buttons["结束演示"]
        XCTAssertTrue(end.waitForExistence(timeout: 10))
        capture("Scene Presentation")
        tap(end)
        tap(navigator)
        XCTAssertTrue(play.waitForExistence(timeout: 12))
        tap(app.buttons["完成"].firstMatch)
        XCTAssertTrue(navigator.waitForExistence(timeout: 12))
        tap(app.buttons["space.editor.done"])
    }
}
