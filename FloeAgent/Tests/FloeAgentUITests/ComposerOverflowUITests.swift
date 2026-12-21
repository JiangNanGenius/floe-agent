import XCTest
import UIKit
import Vision

@MainActor
func assertComposerAboveSoftwareKeyboardIfRequired(
    _ app: XCUIApplication, input: XCUIElement,
    file: StaticString = #filePath, line: UInt = #line
) {
    guard ProcessInfo.processInfo.environment["FLOE_REQUIRE_SOFTWARE_KEYBOARD"] == "1" else { return }
    let keyboard = app.keyboards.firstMatch
    XCTAssertTrue(keyboard.waitForExistence(timeout: 10),
                  "This acceptance run requires the actual onscreen keyboard", file: file, line: line)
    guard keyboard.exists else { return }
    let visibleKeyboard = keyboard.frame.intersection(app.windows.firstMatch.frame)
    XCTAssertFalse(visibleKeyboard.isNull || visibleKeyboard.isEmpty,
                   "A parked offscreen AX keyboard is not software-keyboard evidence",
                   file: file, line: line)
    XCTAssertTrue(keyboard.keys.allElementsBoundByIndex.contains { key in
        key.isHittable && visibleKeyboard.contains(CGPoint(x: key.frame.midX, y: key.frame.midY))
    }, "The software keyboard must paint usable keys inside the App window", file: file, line: line)
    XCTAssertLessThanOrEqual(input.frame.maxY, keyboard.frame.minY + 1,
                            "The editable viewport and current line must stay above the keyboard",
                            file: file, line: line)
}

/// Clears an owned synthetic draft through the real UIKit edit menu.
///
/// Per-character Delete delivery can outlive typeText. Use Select All and
/// one Delete, then wait for the actual field value before the next phase.
@MainActor
func clearComposerDraftThroughNativeEditMenu(
    _ composer: XCUIElement, in app: XCUIApplication,
    file: StaticString = #filePath, line: UInt = #line
) {
    guard !((composer.value as? String) ?? "").isEmpty else { return }
    // Focus and let keyboard layout settle before locating the native menu.
    // typeText can deliver to a focused field while the software keyboard is
    // hidden; a long press that also opens it otherwise uses the old frame.
    composer.tap()
    var previousFrame = composer.frame
    let layoutDeadline = Date().addingTimeInterval(3)
    repeat {
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        let current = composer.frame
        if current == previousFrame { break }
        previousFrame = current
    } while Date() < layoutDeadline
    // Use the visible field centre, never the AX activation point: a
    // restored draft can put that point on the leading edge.
    composer.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        .press(forDuration: 1.2)
    let labels = NSPredicate(format: "label IN %@", ["全选", "Select All"])
    let selectAllItem = app.menuItems.matching(labels).firstMatch
    let selectAllButton = app.buttons.matching(labels).firstMatch
    if selectAllItem.waitForExistence(timeout: 2) {
        selectAllItem.tap()
    } else {
        XCTAssertTrue(selectAllButton.waitForExistence(timeout: 5),
                      "UIKit must offer Select All for the nonempty synthetic draft",
                      file: file, line: line)
        selectAllButton.tap()
    }
    composer.typeText(XCUIKeyboardKey.delete.rawValue)
    let deadline = Date().addingTimeInterval(5)
    while Date() < deadline, !((composer.value as? String) ?? "").isEmpty {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }
    XCTAssertEqual(composer.value as? String ?? "", "",
                   "the synthetic draft clear must land before the next assertion",
                   file: file, line: line)
}

@MainActor
final class ComposerOverflowUITests: XCTestCase {
    /// Read the visible field pixels, not its AX value or allocated height.
    /// The previous regression passed both while painting only "one".
    private func assertTwoRowsArePainted(
        _ screenshot: XCUIScreenshot, field: XCUIElement, window: XCUIElement
    ) throws {
        let image = try XCTUnwrap(screenshot.image.cgImage)
        let screen = window.frame
        let scale = CGFloat(image.width) / screen.width
        let frame = field.frame.offsetBy(dx: -screen.minX, dy: -screen.minY)
        let crop = CGRect(x: frame.minX * scale, y: frame.minY * scale,
                          width: frame.width * scale, height: frame.height * scale)
            .integral.intersection(CGRect(x: 0, y: 0, width: CGFloat(image.width), height: CGFloat(image.height)))
        let fieldImage = try XCTUnwrap(image.cropping(to: crop))
        let request = VNRecognizeTextRequest()
        request.recognitionLanguages = ["en-US"]
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: fieldImage, options: [:]).perform([request])
        let visible = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
            .joined(separator: " ").lowercased()
        let words = Set(visible.split(whereSeparator: { !$0.isLetter }).map(String.init))
        XCTAssertTrue(words.contains("one") && words.contains("two"),
                      "The screenshot must paint both input rows; recognized: \(visible)")
    }

    func testCompactBalanceIsLastScrollableControl() {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-ui-testing", "-ui-testing-ipad", "--ui-test-skip-onboarding",
            "--ui-test-task-management-fixture", "--ui-test-home-composer", "--ui-test-model-layout",
            "--ui-test-balance-row", "-floe.settings.appearance", "light"]
        app.launch()
        defer { app.terminate() }
        let sidebar = app.descendants(matching: .any).matching(identifier: "sidebar.list").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 60))
        if !app.buttons["home.temporary.toggle"].waitForExistence(timeout: 2) {
            let home = app.buttons["sidebar.workbench.new_task"].firstMatch
            for _ in 0..<10 where !home.isHittable { sidebar.swipeDown() }
            home.tap()
        }
        let row = app.scrollViews["composer.context"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        XCTAssertLessThanOrEqual(row.frame.width, 320)
        let model = app.descendants(matching: .any).matching(identifier: "composer.model").firstMatch
        XCTAssertTrue(model.isHittable)
        let y = model.frame.midY
        let balance = app.buttons["composer.balance"].firstMatch
        for _ in 0..<4 {
            row.swipeLeft()
            if balance.isHittable && row.frame.contains(balance.frame) { break }
        }
        XCTAssertTrue(balance.isHittable)
        XCTAssertTrue(row.frame.insetBy(dx: -1, dy: -1).contains(balance.frame))
        XCTAssertEqual(y, balance.frame.midY, accuracy: 3)
        XCTAssertTrue((balance.value as? String)?.contains("128.60") == true)
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "compact-balance"
        image.lifetime = .keepAlways
        add(image)

        // `/chat` states its real read-only capabilities instead of the old,
        // false "不调用工具" claim, and switches mode in one tap.
        let input = app.textViews["composer.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        input.tap()
        input.typeText("/chat")
        let palette = app.descendants(matching: .any).matching(identifier: "composer.slash.palette").firstMatch
        XCTAssertTrue(palette.waitForExistence(timeout: 4))
        XCTAssertFalse(app.staticTexts["不调用工具"].exists)
        XCTAssertTrue(app.staticTexts["可联网搜索、读工作区文本、用记忆与提问"].waitForExistence(timeout: 2))
        // With a single match SwiftUI exposes the palette as the button itself.
        let chat = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "/chat")).firstMatch
        XCTAssertTrue(chat.isHittable)
        chat.tap()
        XCTAssertEqual(input.value as? String ?? "", "")

        // Keep an unsent draft in the synthetic Home slot while presenting,
        // masking, disabling and re-enabling the account in the direct sheet.
        let draft = "balance draft 2026"
        input.tap()
        input.typeText(draft)
        XCTAssertEqual(input.value as? String, draft)
        // XCTest can temporarily park the software keyboard for typeText.
        // Do not target the row during the return animation.
        var lastFrame = balance.frame
        var stableSince = Date()
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline && Date().timeIntervalSince(stableSince) < 1.8 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let next = balance.frame
            if next != lastFrame {
                lastFrame = next
                stableSince = Date()
            }
        }
        XCTAssertEqual(lastFrame, balance.frame)
        for _ in 0..<4 where !balance.isHittable { row.swipeLeft() }
        XCTAssertTrue(balance.isHittable)
        balance.tap()

        // UIKit may expose an iPad form sheet as a window or a sheet.
        let sheet = app
        let doneButtons = app.buttons.matching(identifier: "composer.balance.done")
        XCTAssertTrue(doneButtons.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(doneButtons.count, 1)
        XCTAssertLessThanOrEqual(app.sheets.count, 1)
        XCTAssertFalse(app.buttons["composer.balance.close"].exists,
                       "The intermediate inline expansion layer was removed")
        let sheetAmount = sheet.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "128.6")).firstMatch
        XCTAssertTrue(sheetAmount.waitForExistence(timeout: 4),
                      "One tap opens the full BalanceDetail backed by the same fixture store")
        XCTAssertTrue(sheet.buttons["composer.balance.refresh"].exists)
        XCTAssertTrue(sheet.buttons["providers.balance.disable"].exists)
        XCTAssertTrue(sheet.buttons["usage.balanceMask"].exists)
        XCTAssertTrue(sheet.buttons["composer.balance.all"].exists)

        // Masking stays inside the same sheet and hides every amount.
        sheet.buttons["usage.balanceMask"].tap()
        XCTAssertTrue(sheet.staticTexts["已隐藏"].firstMatch.waitForExistence(timeout: 3))
        XCTAssertFalse(sheetAmount.exists)
        sheet.buttons["usage.balanceMask"].tap()
        XCTAssertTrue(sheetAmount.waitForExistence(timeout: 3))

        // Disabling switches the SAME sheet to direct configuration; enabling
        // and testing returns to the full detail without stacking a sheet.
        sheet.buttons["providers.balance.disable"].tap()
        let enable = sheet.buttons["providers.balance.enable"]
        XCTAssertTrue(enable.waitForExistence(timeout: 4))
        XCTAssertEqual(doneButtons.count, 1)
        XCTAssertLessThanOrEqual(app.sheets.count, 1)
        enable.tap()
        XCTAssertTrue(sheetAmount.waitForExistence(timeout: 4))
        XCTAssertTrue(sheet.buttons["providers.balance.disable"].waitForExistence(timeout: 4))

        let sheetShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        sheetShot.name = "compact-balance-direct-sheet"
        sheetShot.lifetime = .keepAlways
        add(sheetShot)

        sheet.buttons["composer.balance.done"].tap()
        let dismissDeadline = Date().addingTimeInterval(5)
        while Date() < dismissDeadline, doneButtons.count > 0 {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(doneButtons.count, 0)
        XCTAssertEqual(input.value as? String, draft, "Opening and using the balance sheet preserves the draft")
        XCTAssertTrue((balance.value as? String)?.contains("128.60") == true)

        for _ in 0..<4 where !model.isHittable { row.swipeRight() }
        XCTAssertTrue(model.isHittable)
        XCTAssertTrue(input.isHittable)
        clearComposerDraftThroughNativeEditMenu(input, in: app)
    }

    func testLandscapeHomeContextControls() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let previous = XCUIDevice.shared.orientation
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
            "-ui-testing", "-ui-testing-ipad", "--ui-test-skip-onboarding",
            "--ui-test-task-management-fixture", "--ui-test-home-composer", "--ui-test-model-layout",
            "-floe.settings.appearance", "dark"]
        app.launch()
        defer { app.terminate(); XCUIDevice.shared.orientation = previous }
        // Cold launch on the shared simulator can still be restoring workspaces.
        let sidebar = app.descendants(matching: .any).matching(identifier: "sidebar.list").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 60))
        if !app.buttons["home.temporary.toggle"].waitForExistence(timeout: 2) {
            let home = app.descendants(matching: .any).matching(identifier: "sidebar.workbench.new_task").firstMatch
            for _ in 0..<10 where !home.isHittable { sidebar.swipeDown() }
            XCTAssertTrue(home.waitForExistence(timeout: 10))
            home.tap()
        }
        XCTAssertTrue(app.textViews["composer.input"].waitForExistence(timeout: 12))
        let model = app.descendants(matching: .any).matching(identifier: "composer.model").firstMatch
        let approval = app.buttons["composer.permissions"]
        XCTAssertTrue(model.waitForExistence(timeout: 8))
        XCTAssertTrue(approval.waitForExistence(timeout: 8))
        XCTAssertTrue(approval.isHittable)
        let effort = app.buttons["composer.reasoning_effort"]
        XCTAssertTrue(effort.waitForExistence(timeout: 6))
        XCTAssertTrue(effort.isHittable)
        XCTAssertEqual(effort.frame.midY, model.frame.midY, accuracy: 4)
        XCTAssertLessThanOrEqual(effort.frame.minX - model.frame.maxX, 12)
        XCTAssertGreaterThanOrEqual(effort.frame.minX - model.frame.maxX, -1)
        XCTAssertTrue(app.windows.firstMatch.frame.contains(approval.frame))
        let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        image.name = "landscape-home-context"
        image.lifetime = .keepAlways
        add(image)
    }

    func testSoftWrappedDraftExpandsWithoutLosingText() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-ui-testing", "-ui-testing-ipad", "--ui-test-skip-onboarding",
                               "--ui-test-task-management-fixture"]
        app.launch()
        defer { app.terminate() }

        // Only the fixed, synthetic task is edited. Never replace a user's
        // current draft, send a request or change a configured provider.
        let row = app.descendants(matching: .any)
            .matching(identifier: "sidebar.conversation.A1D4A0F2-6F2E-4E7A-9C31-0B7C51E6A003").firstMatch
        // The reused simulator preserves many workspace groups above the
        // Chats section and chat rows stay lazy until the sidebar scrolls
        // them into the realized window. Scroll only the sidebar list —
        // never workspace or user data — until the seeded fixture row is
        // visible. iOS 27 may report no AX activation point for a visible
        // drawer row; use its verified frame, as TemporaryConversation does.
        let sidebar = app.descendants(matching: .any)
            .matching(identifier: "sidebar.list").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
        func rowIsVisible() -> Bool {
            guard row.exists else { return false }
            let frame = row.frame
            let point = CGPoint(x: frame.midX, y: frame.midY)
            return frame.width > 0 && frame.height > 0
                && point.x.isFinite && point.y.isFinite
                && sidebar.frame.contains(point) && app.windows.firstMatch.frame.contains(point)
        }
        for _ in 0..<20 where !rowIsVisible() { sidebar.swipeUp() }
        for _ in 0..<20 where !rowIsVisible() { sidebar.swipeDown() }
        XCTAssertTrue(rowIsVisible(),
                      "the seeded synthetic conversation must be reachable in the sidebar")
        let screen = app.windows.firstMatch.frame
        app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: row.frame.midX - screen.minX, dy: row.frame.midY - screen.minY))
            .tap()
        XCTAssertTrue(app.navigationBars["任务管理测试-C"].waitForExistence(timeout: 10),
                      "Only the synthetic conversation may receive the test draft")
        let input = app.textViews["composer.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 20))
        let text = String(repeating: "Soft wrapping must keep this complete sentence inside the composer. ", count: 16)
            + "https://example.invalid/" + String(repeating: "a", count: 220)
        input.tap()
        let previous = input.value as? String ?? ""
        if previous != text {
            if !previous.isEmpty {
                input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previous.count))
            }
            input.typeText(text)
        }
        let expand = app.buttons["composer.expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 15), "A genuinely overflowing soft-wrapped draft exposes Expand")
        let settled = input.frame
        for _ in 0..<8 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.15))
            XCTAssertEqual(input.frame.width, settled.width, accuracy: 1, "Idle composer must not oscillate between row layouts")
            XCTAssertEqual(input.frame.height, settled.height, accuracy: 1)
        }
        XCTAssertLessThan(input.frame.height, 115, "Default text must show at most three complete rows")

        // Direct editable-width evidence on the real viewport: the field owns
        // the row's usable width and the natural controls sit below it, not in
        // a ~100pt column beside the text.
        assertFieldOwnsComposerRow(app: app, input: input, rowIdentifier: "composer.row")
        let inline = XCTAttachment(screenshot: app.screenshot())
        inline.name = "Composer soft-wrapped overflow"
        inline.lifetime = .keepAlways
        add(inline)

        expand.tap()
        let editor = app.textViews["composer.editor.input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, text, "Expanding must retain the whole draft")
        let expanded = XCTAttachment(screenshot: app.screenshot())
        expanded.name = "Composer full editor complete draft"
        expanded.lifetime = .keepAlways
        add(expanded)
        app.buttons["composer.editor.done"].tap()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, text, "Closing the editor retains the same draft")
    }

    /// The shipped-build failure this round repairs: a long ONE-LINE mixed
    /// Chinese/Latin draft typed into the real New Task launchpad composer
    /// (HomeLaunchpadView → ThreadComposerView → ComposerReturnField, in
    /// the bottom `safeAreaInset` band) neither wrapped nor revealed
    /// Expand. This drives that exact production surface and width — not
    /// the thread fixture above, which passed before the repair.
    func testNewTaskLaunchpadComposerWrapsGrowsAndExpands() throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-ui-testing", "-ui-testing-ipad", "--ui-test-skip-onboarding",
                               "--ui-test-task-management-fixture", "--ui-test-home-composer"]
        app.launch()
        defer { app.terminate() }

        let input = app.textViews["composer.input"]
        let homeToggle = app.buttons["home.temporary.toggle"]
        // Home's toolbar marker distinguishes the canonical New Task
        // launchpad from any thread that a previous session may have left
        // selected. Reach it explicitly when it is not already shown.
        if !(input.waitForExistence(timeout: 8) && homeToggle.waitForExistence(timeout: 1)) {
            let sidebar = app.descendants(matching: .any)
                .matching(identifier: "sidebar.list").firstMatch
            XCTAssertTrue(sidebar.waitForExistence(timeout: 10))
            let newTask = app.descendants(matching: .any)
                .matching(identifier: "sidebar.workbench.new_task").firstMatch
            for _ in 0..<10 where !newTask.isHittable { sidebar.swipeDown() }
            XCTAssertTrue(newTask.waitForExistence(timeout: 10),
                          "New Task must be reachable from the sidebar")
            newTask.tap()
        }
        XCTAssertTrue(input.waitForExistence(timeout: 15),
                      "The New Task composer must be on screen")
        XCTAssertTrue(homeToggle.exists,
                      "Acceptance is on the Home launchpad, never an existing thread")

        // This launch flag owns a separate synthetic Home draft slot. A
        // previous large-text case intentionally persisted its exact draft;
        // clear only that slot through the real editor before line-count
        // assertions, without touching the user's ordinary Home draft.
        input.tap()
        assertComposerAboveSoftwareKeyboardIfRequired(app, input: input)
        let previousDraft = input.value as? String ?? ""
        if !previousDraft.isEmpty {
            clearComposerDraftThroughNativeEditMenu(input, in: app)
        }
        XCTAssertEqual(input.value as? String ?? "", "")
        let restHeight = input.frame.height
        XCTAssertLessThan(restHeight, 120, "An empty launchpad composer rests near one line")

        // Exercise the exact third-line affordance on the real Home surface.
        // These are real keyboard edits of a synthetic draft, not a seeded
        // text snapshot or a detached sizing fixture.
        let stagedDraft = "one\ntwo\nthree\nfour\nCARET-VISIBLE-END"
        input.tap()
        input.typeText("one\ntwo")
        // The product contract: two explicit lines are two visible rows in
        // the live field, not one row clipped inside a taller slot.
        XCTAssertGreaterThan(input.frame.height, restHeight + 8,
                             "Two explicit lines must grow the field past its resting row")
        XCTAssertFalse(app.buttons["composer.expand"].exists,
                       "Two short visual lines do not need an expand control")
        let twoLineScreen = XCUIScreen.main.screenshot()
        let twoLineShot = XCTAttachment(screenshot: twoLineScreen)
        twoLineShot.name = "Home two-line viewport: both rows visible, no expand control"
        twoLineShot.lifetime = .keepAlways
        add(twoLineShot)
        try assertTwoRowsArePainted(twoLineScreen, field: input, window: app.windows.firstMatch)
        input.typeText("\nthree")
        XCTAssertTrue(app.buttons["composer.expand"].waitForExistence(timeout: 10),
                      "The third visual line must expose the editor before scrolling")
        let threeLineHeight = input.frame.height
        input.typeText("\nfour\nCARET-VISIBLE-END")
        XCTAssertEqual(input.value as? String, stagedDraft)
        XCTAssertEqual(input.frame.height, threeLineHeight, accuracy: 1,
                       "Further lines scroll internally instead of growing past three")
        let caretShot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        caretShot.name = "Home three-line viewport: inspect CARET-VISIBLE-END and insertion point"
        caretShot.lifetime = .keepAlways
        add(caretShot)
        clearComposerDraftThroughNativeEditMenu(input, in: app)
        XCTAssertEqual(input.value as? String ?? "", "")

        // One logical line mixing CJK, spaced Latin and an unbroken URL —
        // the actual screenshot shape. Nothing is sent; send stays
        // hardware Cmd+Return-only.
        let mixed = String(
            repeating: "新建任务里这段中文mixed with English plus an unbroken https://example.invalid/",
            count: 24) + "TAIL-VISIBLE-END"
        input.tap()
        input.typeText(mixed)

        // 1. Dynamic growth: wrapping at the ROW'S ACTUAL width must grow
        //    the field past its resting line, through the shared budget.
        var grew = false
        for _ in 0..<40 {
            if input.frame.height > restHeight + 8 { grew = true; break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertTrue(grew,
                      "A one-line mixed draft must wrap and grow the composer at the real row width")

        // 2. Beyond the collapsed visible area the Expand control appears
        //    from the third visual line, with a three-line scrolling cap.
        let expand = app.buttons["composer.expand"]
        XCTAssertTrue(expand.waitForExistence(timeout: 15),
                      "The launchpad composer must expose Expand once the draft passes its cap")
        XCTAssertLessThanOrEqual(input.frame.height, 400,
                                "Growth stays inside the composer height budget, then scrolls")

        // 2b. Direct editable-width evidence at the rejected layout: the
        //     shipped screenshot squeezed the text into ~100pt beside five
        //     44pt controls. The live field must now own the row's usable
        //     width and the controls must reflow below it.
        assertFieldOwnsComposerRow(app: app, input: input, rowIdentifier: "composer.row")
        XCTAssertGreaterThanOrEqual(input.frame.width, 240,
                                    "the launchpad's editable column must be practical, not a squeeze")
        let stacked = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        stacked.name = "New Task composer: field owns the row, controls below (device screenshot)"
        stacked.lifetime = .keepAlways
        add(stacked)
        assertComposerAboveSoftwareKeyboardIfRequired(app, input: input)

        // 3. The single logical line was never mutated by layout.
        XCTAssertEqual(input.value as? String, mixed,
                       "Wrapping and growth must not alter the draft")

        // 4. Expand preserves the whole draft; collapse retains it too.
        expand.tap()
        let editor = app.textViews["composer.editor.input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, mixed, "Expanding retains the whole draft")
        let expandedShot = XCTAttachment(screenshot: app.screenshot())
        expandedShot.name = "New Task full editor complete draft"
        expandedShot.lifetime = .keepAlways
        add(expandedShot)
        app.buttons["composer.editor.done"].tap()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, mixed, "Closing the editor retains the same draft")

        // 5. The preserved send policy: Return inserts a newline, never
        //    sends, on the launchpad surface too.
        input.tap()
        input.typeText(XCUIKeyboardKey.return.rawValue + "第二行")
        let after = input.value as? String ?? ""
        XCTAssertTrue(after.contains("\n第二行"), "Return must insert a newline, never send")
        XCTAssertTrue(input.exists, "Typing or Return on the launchpad composer sends nothing")
        let finalShot = XCTAttachment(screenshot: app.screenshot())
        finalShot.name = "New Task composer wrapped with newline"
        finalShot.lifetime = .keepAlways
        add(finalShot)
    }

    func testLargeTextComposerKeepsDraftAcrossRotation() {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL",
                               "-ui-testing", "-ui-testing-ipad", "--ui-test-skip-onboarding",
                               "--ui-test-task-management-fixture", "--ui-test-home-composer"]
        app.launch()
        defer {
            app.terminate()
            XCUIDevice.shared.orientation = .portrait
        }
        let input = app.textViews["composer.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["home.temporary.toggle"].exists,
                      "The test must edit only the synthetic Home draft")
        let draft = String(repeating: "大字输入需要换行 Mixed input ", count: 10) + "LARGE-TAIL-VISIBLE"
        input.tap()
        // This launch flag uses a dedicated synthetic Home draft identity.
        let previousDraft = input.value as? String ?? ""
        if !previousDraft.isEmpty {
            input.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: previousDraft.count))
        }
        input.typeText(draft)
        XCTAssertTrue(app.buttons["composer.expand"].waitForExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, draft)
        for orientation in [UIDeviceOrientation.landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = orientation
            XCTAssertTrue(input.waitForExistence(timeout: 10))
            XCTAssertEqual(input.value as? String, draft, "Rotation must preserve the exact draft")
            XCTAssertTrue(app.buttons["composer.expand"].waitForExistence(timeout: 10))
            let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            shot.name = "Home large text \(orientation.rawValue): inspect LARGE-TAIL-VISIBLE and caret"
            shot.lifetime = .keepAlways
            add(shot)
        }
        app.buttons["composer.expand"].tap()
        let editor = app.textViews["composer.editor.input"]
        XCTAssertTrue(editor.waitForExistence(timeout: 10))
        XCTAssertEqual(editor.value as? String, draft)
        editor.tap()
        editor.typeText(" edited")
        let edited = editor.value as? String
        app.buttons["composer.editor.done"].tap()
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, edited)
    }

    /// Direct measurement against the live host: the editable field must own
    /// (essentially) the whole composer row at a constrained width, and the
    /// natural controls must sit below the multiline field instead of beside
    /// it. The row's own accessibility frame is the width the real composer
    /// actually gives the field — a measured relation, not a screenshot
    /// guess and not a re-stated arithmetic.
    private func assertFieldOwnsComposerRow(
        app: XCUIApplication,
        input: XCUIElement,
        rowIdentifier: String
    ) {
        let row = app.descendants(matching: .any).matching(identifier: rowIdentifier).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10),
                      "the composer row must expose its live width")
        XCTAssertGreaterThan(row.frame.width, 200, "the composer row must be measured on screen")
        XCTAssertGreaterThanOrEqual(input.frame.width / row.frame.width, 0.90,
            "the editable field must own the row's usable width, not a fraction beside the controls")
        XCTAssertGreaterThanOrEqual(input.frame.width, 200,
            "the editable text column must stay above the shared practical minimum")
        let send = app.buttons["composer.send"]
        XCTAssertTrue(send.exists)
        XCTAssertGreaterThanOrEqual(send.frame.minY, input.frame.maxY - 1,
            "natural controls must reflow below the multiline field")
    }
}
