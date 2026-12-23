import XCTest

final class SyncSettingsUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    @MainActor
    func testAssistantRequiresExplicitOptInAndCanBeDisabled() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-skip-onboarding", "-ui-testing", "-ui-testing-ipad",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let settings = app.buttons["sidebar.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 30))
        let side = app.descendants(matching: .any)["sidebar.proactiveAssistant"]
        let initial = side.exists
        settings.tap()
        let row = app.descendants(matching: .any).matching(identifier: "settings.section.proactiveAssistant").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        let toggle = app.switches["assistant.enabled"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        guard !initial else { throw XCTSkip("Existing assistant rules must be preserved") }
        XCTAssertEqual(toggle.value as? String, "0")
        defer { if toggle.exists { setSwitch(toggle, enabled: false) } }
        setSwitch(toggle, enabled: true)
        let open = app.buttons["Open assistant"]
        XCTAssertTrue(open.waitForExistence(timeout: 5))
        open.tap()
        let activity = app.buttons["assistant.activityButton"]
        XCTAssertTrue(activity.waitForExistence(timeout: 15))
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.descendants(matching: .any)["assistant.dashboard"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["assistant.follow"].exists)
        activity.tap()
        XCTAssertTrue(app.descendants(matching: .any)["assistant.activity"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["assistant.notes"].waitForExistence(timeout: 8))
        let management = app.navigationBars["Assistant management"]
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = "Assistant management"
        shot.lifetime = .keepAlways
        add(shot)
        management.buttons["Done"].tap()
        XCTAssertTrue(management.waitForNonExistence(timeout: 8))
        let close = app.buttons["assistant.close"]
        XCTAssertTrue(close.wait(for: \.isHittable, toEqual: true, timeout: 8))
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 8))
        let manage = app.buttons["assistant.settings.manage"]
        XCTAssertTrue(manage.wait(for: \.isHittable, toEqual: true, timeout: 8))
        manage.tap()
        XCTAssertTrue(app.descendants(matching: .any)["assistant.activity"].waitForExistence(timeout: 8))
        management.buttons["Done"].tap()
        XCTAssertTrue(management.waitForNonExistence(timeout: 8))
        XCTAssertTrue(toggle.waitForExistence(timeout: 8))
        setSwitch(toggle, enabled: false)
        XCTAssertFalse(open.exists)
        app.terminate()
        app.launch()
        XCTAssertTrue(settings.waitForExistence(timeout: 30))
        XCTAssertFalse(side.exists)
    }

    @MainActor
    func testPluginCatalogRefreshFromSidebar() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-skip-onboarding", "-ui-testing", "-ui-testing-ipad",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        let store = app.descendants(matching: .any).matching(identifier: "sidebar.skills").firstMatch
        XCTAssertTrue(store.waitForExistence(timeout: 60))
        store.tap()
        XCTAssertTrue(app.scrollViews["skills.featured.carousel"].waitForExistence(timeout: 25))
        let refresh = app.buttons["skills.updates.check_all"].firstMatch
        XCTAssertTrue(refresh.waitForExistence(timeout: 15))
        XCTAssertTrue(refresh.wait(for: \.isEnabled, toEqual: true, timeout: 60))
        refresh.tap()
        XCTAssertTrue(refresh.wait(for: \.isEnabled, toEqual: true, timeout: 90))
        XCTAssertFalse(app.staticTexts["skills.catalog.error"].exists)
        XCTAssertFalse(app.staticTexts["skills.builtin.error"].exists)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Plugin catalog after refresh"
        screenshot.lifetime = .keepAlways
        add(screenshot)
    }

    @MainActor
    func testAssistantSidebarChatAndCompactReopen() throws {
        let app = XCUIApplication()
        let arguments = ["--ui-test-skip-onboarding", "-ui-testing", "-AppleLanguages", "(en)",
                         "-AppleLocale", "en_US", "-floe.proactiveAssistant.enabled", "YES"]
        for compact in [false, true] {
            app.launchArguments = arguments + (compact ? ["--ui-test-phone-width"] : ["-ui-testing-ipad"])
            app.launch()
            if compact {
                let drawer = app.buttons["phone.sidebar.open"]
                XCTAssertTrue(drawer.waitForExistence(timeout: 45))
                drawer.tap()
            }
            let item = app.descendants(matching: .any).matching(identifier: "sidebar.proactiveAssistant").firstMatch
            XCTAssertTrue(item.waitForExistence(timeout: 45))
            if compact {
                // The drawer's SwiftUI List labels can report isHittable=false on iPad.
                // Tap inside the visible row, then verify the actual conversation opened.
                let list = app.collectionViews["sidebar.list"].firstMatch
                XCTAssertTrue(list.waitForExistence(timeout: 10))
                let visible = item.frame.intersection(list.frame).intersection(app.frame)
                XCTAssertGreaterThan(visible.width, 44)
                XCTAssertGreaterThan(visible.height, 20)
                app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(
                    dx: visible.midX - app.frame.minX, dy: visible.midY - app.frame.minY)).tap()
            } else {
                item.tap()
            }
            let activity = app.buttons["assistant.activityButton"]
            XCTAssertTrue(activity.waitForExistence(timeout: 20))
            XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 20))
            XCTAssertFalse(app.descendants(matching: .any)["assistant.follow"].exists)
            XCTAssertFalse(app.buttons["assistant.close"].exists)
            let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            screenshot.name = compact ? "Assistant compact" : "Assistant iPad"
            screenshot.lifetime = .keepAlways
            add(screenshot)
            activity.tap()
            XCTAssertTrue(app.descendants(matching: .any)["assistant.activity"].waitForExistence(timeout: 10))
            app.terminate()
        }
    }

    @MainActor
    func testRemoteTasksRequireSyncAndExplicitDestination() throws {
        try checkRemoteRoutes(compact: false)
    }

    @MainActor
    func testRemoteTasksCompactRoutes() throws {
        try checkRemoteRoutes(compact: true)
    }

    @MainActor
    private func checkRemoteRoutes(compact: Bool) throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = ["--ui-test-skip-onboarding", "-ui-testing",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"] +
            (compact ? ["--ui-test-phone-width"] : ["-ui-testing-ipad"])
        app.launch()
        if compact {
            let drawer = app.buttons["phone.sidebar.open"]
            XCTAssertTrue(drawer.waitForExistence(timeout: 45))
            drawer.tap()
        }
        openSyncSettings(app)
        let enabled = app.switches["settings.sync.device_history.enabled"]
        let remote = app.descendants(matching: .any)["settings.sync.remoteTasks"].firstMatch
        XCTAssertTrue(enabled.waitForExistence(timeout: 10))
        let initial = try XCTUnwrap(enabled.value as? String) == "1"
        defer {
            for _ in 0..<2 where !enabled.exists {
                let back = app.navigationBars.buttons.firstMatch
                if back.exists { back.tap() }
            }
            if enabled.exists { setSwitch(enabled, enabled: initial) }
        }
        if !initial {
            XCTAssertFalse(remote.exists)
            setSwitch(enabled, enabled: true)
        }
        XCTAssertTrue(remote.waitForExistence(timeout: 8))
        remote.tap()
        let routes = app.descendants(matching: .any)["remote.routes"].firstMatch
        XCTAssertTrue(routes.waitForExistence(timeout: 12))
        XCTAssertFalse(app.buttons["remote.create"].exists)
        routes.tap()
        for id in ["remote.primary", "remote.backup", "remote.crossNetwork"] {
            XCTAssertTrue(app.descendants(matching: .any)[id].firstMatch.waitForExistence(timeout: 8))
        }
        XCTAssertFalse(app.buttons["remote.create"].exists)
        let shot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        shot.name = compact ? "Remote routes at phone width" : "Remote routes on iPad"
        shot.lifetime = .keepAlways
        add(shot)
        let name = app.textFields["remote.localName"].firstMatch
        XCTAssertTrue(name.waitForExistence(timeout: 12), "A local device identity must be available")
        XCTAssertFalse(app.staticTexts["remote.startFailed"].exists)
        if compact {
            XCTAssertGreaterThan(name.frame.width, 220)
            XCTAssertLessThanOrEqual(name.frame.width, 390)
            let categories = app.descendants(matching: .any)["settings.sections"].firstMatch
            XCTAssertFalse(categories.exists && categories.isHittable)
        } else {
            XCTAssertGreaterThan(name.frame.width, 390)
        }
        app.navigationBars["Connection routes"].buttons.firstMatch.tap()
        XCTAssertTrue(routes.waitForExistence(timeout: 5))
        app.navigationBars["Remote tasks · Beta"].buttons.firstMatch.tap()
        XCTAssertTrue(enabled.waitForExistence(timeout: 5))
    }

    @MainActor
    func testMacSyncHasOneSwitchAndKeepsICloudIndependent() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test-skip-onboarding", "-ui-testing", "-ui-testing-ipad",
            "-AppleLanguages", "(en)", "-AppleLocale", "en_US"
        ]
        app.launch()

        openSyncSettings(app)

        let macSync = app.switches["settings.sync.device_history.enabled"]
        let iCloud = app.switches["settings.sync.master"]
        let pairing = app.descendants(matching: .any).matching(identifier: "settings.sync.device_history.devices").firstMatch
        XCTAssertTrue(macSync.waitForExistence(timeout: 8))
        XCTAssertTrue(iCloud.exists)
        let initialICloud = try XCTUnwrap(iCloud.value as? String)
        let initialMacSync = try XCTUnwrap(macSync.value as? String) == "1"
        defer {
            let back = app.navigationBars["Pairing and Sharing · Beta"].buttons.firstMatch
            if !macSync.exists, back.exists {
                back.tap()
            }
            if macSync.exists {
                setSwitch(macSync, enabled: initialMacSync)
            }
        }

        setSwitch(macSync, enabled: false)
        XCTAssertFalse(pairing.exists)
        setSwitch(macSync, enabled: true)
        XCTAssertEqual(wait(forValue: initialICloud, element: iCloud), .completed)
        XCTAssertTrue(pairing.waitForExistence(timeout: 8))
        pairing.tap()
        XCTAssertTrue(app.buttons["deviceHistorySync.addDevice"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.switches["deviceHistorySync.enabled"].exists)
        XCTAssertFalse(macSync.exists)
    }

    @MainActor
    func testDedicatedSyncMenuAndIndependentConfigurationSwitch() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test-reset-sync",
            "--ui-test-skip-onboarding",
            "-ui-testing",
            "-ui-testing-ipad",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        app.launch()

        XCTAssertTrue(app.buttons["sidebar.settings"].waitForExistence(timeout: 8))
        app.buttons["sidebar.settings"].tap()

        let syncSection = app.descendants(matching: .any)
            .matching(identifier: "settings.section.sync")
            .firstMatch
        XCTAssertTrue(syncSection.waitForExistence(timeout: 8))
        syncSection.tap()

        let master = app.switches["settings.sync.master"]
        let configuration = app.switches["settings.sync.configuration"]
        let syncNow = app.buttons["settings.sync.now"]
        XCTAssertTrue(master.waitForExistence(timeout: 5))
        XCTAssertTrue(configuration.exists)
        XCTAssertTrue(syncNow.exists)
        XCTAssertTrue(configuration.isEnabled)
        XCTAssertEqual(wait(forValue: "1", element: master), .completed)
        XCTAssertEqual(wait(forValue: "1", element: configuration), .completed)

        XCTAssertEqual(wait(forEnabled: true, element: configuration), .completed)
        XCTAssertEqual(wait(forValue: "available", element: syncNow), .completed)
        turnOff(configuration)
        XCTAssertEqual(wait(forEnabled: true, element: configuration), .completed)
        XCTAssertEqual(wait(forValue: "disabled", element: syncNow), .completed)
    }

    @MainActor
    func testMasterSwitchDisablesConfigurationSync() throws {
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication()
        app.launchArguments = [
            "--ui-test-reset-sync",
            "--ui-test-skip-onboarding",
            "-ui-testing",
            "-ui-testing-ipad",
            "-AppleLanguages", "(zh-Hans)",
            "-AppleLocale", "zh_CN"
        ]
        app.launch()

        XCTAssertTrue(app.buttons["sidebar.settings"].waitForExistence(timeout: 8))
        app.buttons["sidebar.settings"].tap()
        let syncSection = app.descendants(matching: .any)
            .matching(identifier: "settings.section.sync")
            .firstMatch
        XCTAssertTrue(syncSection.waitForExistence(timeout: 8))
        syncSection.tap()

        let master = app.switches["settings.sync.master"]
        let configuration = app.switches["settings.sync.configuration"]
        let syncNow = app.buttons["settings.sync.now"]
        XCTAssertTrue(master.waitForExistence(timeout: 5))
        XCTAssertEqual(wait(forValue: "1", element: master), .completed)
        turnOff(master)
        XCTAssertEqual(wait(forEnabled: false, element: configuration), .completed)
        XCTAssertEqual(wait(forValue: "disabled", element: syncNow), .completed)
    }

    @MainActor
    private func openSyncSettings(_ app: XCUIApplication) {
        let settings = app.buttons["sidebar.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 25))
        settings.tap()
        let categories = app.descendants(matching: .any).matching(identifier: "settings.sections").firstMatch
        XCTAssertTrue(categories.waitForExistence(timeout: 12))
        let sync = categories.descendants(matching: .any).matching(identifier: "settings.section.sync").firstMatch
        for _ in 0..<4 {
            if sync.exists && sync.isHittable { break }
            categories.swipeUp(velocity: .fast)
        }
        XCTAssertTrue(sync.waitForExistence(timeout: 5))
        sync.tap()
    }

    @MainActor
    private func wait(forEnabled enabled: Bool, element: XCUIElement) -> XCTWaiter.Result {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == %@", NSNumber(value: enabled)),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 8)
    }

    @MainActor
    private func wait(forValue value: String, element: XCUIElement) -> XCTWaiter.Result {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", value),
            object: element
        )
        return XCTWaiter.wait(for: [expectation], timeout: 8)
    }

    @MainActor
    private func turnOff(_ element: XCUIElement) {
        setSwitch(element, enabled: false)
    }

    @MainActor
    private func setSwitch(_ element: XCUIElement, enabled: Bool) {
        let value = enabled ? "1" : "0"
        guard (element.value as? String) != value else { return }
        // iOS Simulator occasionally drops the first synthesized event while
        // a three-column Form is settling. Retry at distinct points within
        // the native trailing UISwitch; the operation is idempotent because
        // we re-read the accessibility value after every attempt.
        for x in [0.90, 0.94, 0.87] {
            element.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.50))
                .press(forDuration: 0.08)
            let changed = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "value == %@", value),
                object: element
            )
            if XCTWaiter.wait(for: [changed], timeout: 2) == .completed { return }
        }
        XCTFail("Switch did not reach the requested value after three control attempts")
    }

}
