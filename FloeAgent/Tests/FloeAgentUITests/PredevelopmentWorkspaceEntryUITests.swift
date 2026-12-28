// SPDX-License-Identifier: MPL-2.0
import XCTest
import UIKit

@MainActor
final class PredevelopmentWorkspaceEntryUITests: XCTestCase {
    func testPhoneSpaceSwitchesDirectlyAndLevelReturnsToToolSearch() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Exercises the iPhone Space layout")
        let app = openPhoneSpace()
        let sidebar = app.buttons["phone.sidebar.open"]
        let sections = app.segmentedControls["space.sections"]
        XCTAssertTrue(sections.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["space.quickEntries"].firstMatch.exists)
        for name in ["Notes", "Files", "Overview", "Toolbox"] {
            let section = sections.buttons[name]
            XCTAssertTrue(section.isHittable)
            section.tap()
            XCTAssertTrue(section.isSelected)
        }

        let captures = app.buttons["toolbox.captures"]
        XCTAssertTrue(captures.isHittable)
        XCTAssertFalse(app.descendants(matching: .any)["toolbox.featured"].firstMatch.exists)
        captures.tap()
        let done = app.navigationBars.buttons["Done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        done.tap()
        app.buttons["toolbox.search.open"].tap()
        let search = app.textFields["toolbox.search.field"]
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("level")
        let levels = app.buttons.matching(identifier: "toolbox.tool.level")
        XCTAssertTrue(levels.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(levels.count, 1)
        levels.firstMatch.tap()

        let close = app.buttons["toolbox.level.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        let levelWindow = app.windows.firstMatch
        let landscape = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            levelWindow.frame.width > levelWindow.frame.height
        }, object: levelWindow)
        XCTAssertEqual(XCTWaiter.wait(for: [landscape], timeout: 10), .completed)
        XCTAssertTrue(app.descendants(matching: .any)["toolbox.level.mainReading"].firstMatch.isHittable)
        XCTAssertTrue(app.buttons["toolbox.level.zero"].isHittable)
        XCTAssertFalse(app.buttons["toolbox.level.retryRotation"].exists)
        XCTAssertFalse(app.buttons["toolbox.level.orientation"].exists)
        XCTAssertFalse(sections.isHittable)
        XCTAssertFalse(sidebar.isHittable)

        close.tap()
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        XCTAssertEqual(search.value as? String, "level")
        let portrait = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            levelWindow.frame.height > levelWindow.frame.width
        }, object: levelWindow)
        XCTAssertEqual(XCTWaiter.wait(for: [portrait], timeout: 10), .completed)
    }

    func testPhoneSpaceSectionsRemainReachableAtAccessibilitySize() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .phone, "Exercises the iPhone Space layout")
        let app = openPhoneSpace(additionalArguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        let sections = app.scrollViews["space.sections"].firstMatch
        XCTAssertTrue(sections.waitForExistence(timeout: 10))
        let toolbox = sections.buttons["space.sections.toolbox"]
        for _ in 0..<6 where !toolbox.isHittable { sections.swipeLeft() }
        XCTAssertTrue(toolbox.isHittable)
        toolbox.tap()
        XCTAssertTrue(app.buttons["toolbox.search.open"].waitForExistence(timeout: 10))
    }

    func testPadSpaceKeepsSidebarAndToolboxShowcase() throws {
        try XCTSkipUnless(UIDevice.current.userInterfaceIdiom == .pad, "Exercises the iPad Space split view")
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        let space = app.staticTexts["sidebar.notes"].firstMatch
        XCTAssertTrue(space.waitForExistence(timeout: 25))
        space.tap()
        let toolbox = app.segmentedControls["space.sections"].buttons["工具箱"]
        XCTAssertTrue(toolbox.waitForExistence(timeout: 10))
        toolbox.tap()
        XCTAssertTrue(space.isHittable)
        XCTAssertTrue(app.descendants(matching: .any)["toolbox.featured"].firstMatch.waitForExistence(timeout: 10))
    }

    private func openPhoneSpace(additionalArguments: [String] = []) -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication(bundleIdentifier: "org.floeagent.ios")
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-ui-testing", "--ui-test-skip-onboarding", "-floe.settings.language", "en"] + additionalArguments
        app.launch()
        let sidebar = app.buttons["phone.sidebar.open"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 25))
        sidebar.tap()
        let space = app.staticTexts["sidebar.notes"].firstMatch
        XCTAssertTrue(space.waitForExistence(timeout: 10))
        space.tap()
        return app
    }

    private func application() -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .landscapeLeft
        let app = XCUIApplication(bundleIdentifier: "org.floeagent.ios")
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN",
                               "-ui-testing", "-ui-testing-ipad", "--ui-test-skip-onboarding"]
        return app
    }

    private func openNewFileMenu(_ app: XCUIApplication) {
        let space = app.collectionViews["sidebar.list"].cells.containing(.staticText, identifier: "sidebar.notes").firstMatch
        XCTAssertTrue(space.waitForExistence(timeout: 25))
        space.tap()
        let files = app.segmentedControls["space.sections"].buttons["文件"]
        XCTAssertTrue(files.waitForExistence(timeout: 15))
        files.tap()
        let new = app.buttons["space.new"]
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        new.tap()
    }

    func testPrintProjectSlicesAndOpensLocalDeliveryAndAssistant() {
        continueAfterFailure = false
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        openNewFileMenu(app)
        XCTAssertFalse(app.buttons["space.create.printing"].exists)
        XCTAssertFalse(app.buttons["space.create.manufacturing"].exists)
        app.buttons["space.new.cad"].tap()
        app.buttons["三维 CAD"].firstMatch.tap()
        let title = app.textFields["space.creation.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        title.typeKey("a", modifierFlags: .command)
        title.typeText("QA-Print-" + String(UUID().uuidString.prefix(8)))
        app.buttons["space.creation.create"].tap()
        func openPrinting() {
            for id in ["CADWorkbenchToolsButton", "cad.manufacturing.open", "cad.manufacturing.printing"] {
                let entry = app.buttons[id].firstMatch
                XCTAssertTrue(entry.waitForExistence(timeout: 25))
                entry.tap()
            }
        }
        openPrinting()
        let cube = app.buttons["printing.cube"].firstMatch
        XCTAssertTrue(cube.waitForExistence(timeout: 25))
        cube.tap()
        let slice = app.buttons["printing.slice"].firstMatch
        XCTAssertTrue(slice.wait(for: \.isEnabled, toEqual: true, timeout: 20))
        slice.tap()
        XCTAssertTrue(slice.wait(for: \.label, toEqual: "导出文件", timeout: 120))
        slice.tap()
        XCTAssertTrue(app.buttons["printing.export"].firstMatch.waitForExistence(timeout: 10))
        let connect = app.buttons["printing.delivery.add"].firstMatch
        let proof = XCTAttachment(screenshot: app.screenshot())
        proof.name = "Sliced project delivery"
        proof.lifetime = .keepAlways
        add(proof)
        XCTAssertTrue(connect.waitForExistence(timeout: 10))
        connect.tap()
        XCTAssertTrue(app.buttons["printing.delivery.test"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["printing.delivery.test"].isEnabled)
        app.buttons["取消"].firstMatch.tap()
        let done = app.buttons["cad.print.done"].firstMatch
        XCTAssertTrue(done.waitForExistence(timeout: 10))
        done.tap()
        openPrinting()
        XCTAssertTrue(slice.waitForExistence(timeout: 20))
        XCTAssertTrue(slice.wait(for: \.label, toEqual: "导出文件", timeout: 15))
        let assistant = app.buttons["space.editor.assistant"].firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 10))
        assistant.tap()
        XCTAssertTrue(app.descendants(matching: .any)["composer.input"].firstMatch.waitForExistence(timeout: 20))
    }

    func testBiologyEmptyProjectOffersImportAndReturnsToFiles() {
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        defer { app.terminate() }
        openNewFileMenu(app)
        let biology = app.buttons["space.create.biology"]
        XCTAssertTrue(biology.waitForExistence(timeout: 10))
        biology.tap()
        let title = app.textFields["space.creation.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        title.typeKey("a", modifierFlags: .command)
        let name = "QA-Bio-Long-Project-Title-" + String(UUID().uuidString.prefix(8))
        title.typeText(name)
        app.buttons["space.creation.create"].tap()
        let importButton = app.buttons["biology.empty.import"]
        XCTAssertTrue(importButton.waitForExistence(timeout: 20))
        XCTAssertTrue(importButton.isHittable)
        XCTAssertTrue(app.buttons["biology.add"].isHittable)
        let heading = app.staticTexts["biology.projectTitle"]
        XCTAssertTrue(heading.waitForExistence(timeout: 5))
        XCTAssertTrue(heading.label.contains(name))
        XCTAssertGreaterThanOrEqual(heading.frame.minY, app.buttons["space.editor.done"].frame.maxY)
        XCTAssertLessThanOrEqual(heading.frame.maxX, app.windows.firstMatch.frame.minX + 244)
        let screenshot = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        screenshot.name = "Biology-empty-project"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        let assistant = app.buttons["space.editor.assistant"].firstMatch
        XCTAssertTrue(assistant.waitForExistence(timeout: 5))
        assistant.tap()
        let sessions = app.buttons["studio.assistant.sessions"].firstMatch
        XCTAssertTrue(sessions.waitForExistence(timeout: 15), "The assistant should resolve the bound conversation")
        let closeAssistant = app.buttons["studio.assistant.close"].firstMatch
        XCTAssertTrue(closeAssistant.waitForExistence(timeout: 5))
        closeAssistant.tap()
        XCTAssertTrue(closeAssistant.waitForNonExistence(timeout: 10))
        XCTAssertTrue(importButton.isHittable)
        app.buttons["space.editor.done"].tap()
        XCTAssertTrue(app.segmentedControls["space.sections"].waitForExistence(timeout: 15))
    }

    func testSpaceOffersGameProjectCreation() {
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        openNewFileMenu(app)
        app.buttons["space.new.game"].tap()
        let title = app.textFields["game.new.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["创建"].isEnabled)
        XCTAssertFalse(app.descendants(matching: .any)["引擎"].exists)
        title.tap()
        let name = "QA-Game-" + String(UUID().uuidString.prefix(8))
        title.typeText(name)
        app.buttons["创建"].tap()
        let setup = app.buttons["game.setup.open"]
        XCTAssertTrue(setup.waitForExistence(timeout: 25))
        let assistant = app.buttons["game.overview.aiModify"]
        XCTAssertTrue(assistant.waitForExistence(timeout: 10))
        assistant.tap()
        let panel = app.descendants(matching: .any).matching(identifier: "studio.assistant.content").firstMatch
        XCTAssertTrue(panel.waitForExistence(timeout: 15))
        let close = app.buttons["studio.assistant.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertTrue(setup.isHittable, "The game remains interactive while the assistant is open")
        XCTAssertGreaterThan(panel.frame.minX, setup.frame.midX, "The assistant is shown to the right of the game")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        setup.tap()
        let ask = app.buttons["game.setup.askAI"]
        XCTAssertTrue(ask.waitForExistence(timeout: 25))
        XCTAssertTrue(app.buttons["game.setup.import"].exists)
        ask.tap()
        XCTAssertTrue(app.buttons["studio.assistant.sessions"].waitForExistence(timeout: 15))
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertEqual(close.label, "关闭助手")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10))
        XCTAssertTrue(setup.isHittable)
        app.buttons["完成"].firstMatch.tap()
        deleteGame(named: name, in: app)
    }

    func testGameRunsFromHomeAndIDEAndReturnsToItsCaller() {
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        openNewFileMenu(app)
        app.buttons["space.new.game"].tap()
        let name = "QA-Game-Run-" + String(UUID().uuidString.prefix(8))
        let title = app.textFields["game.new.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        title.typeText(name)
        app.buttons["创建"].tap()
        let starter = app.buttons["创建起始模板"]
        XCTAssertTrue(starter.waitForExistence(timeout: 25))
        starter.tap()
        let engine = app.buttons["game.starter.engine.phaser"]
        let engines = app.collectionViews.firstMatch
        for _ in 0..<8 where !engine.isHittable { engines.swipeUp() }
        XCTAssertTrue(engine.isHittable)
        engine.tap()
        let create = app.buttons["game.starter.create"]
        XCTAssertEqual(XCTWaiter.wait(for: [
            XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: create)
        ], timeout: 10), .completed)
        create.tap()

        let homeRun = app.buttons["game.overview.play"]
        let ideRun = app.buttons["workspace.ide.run"]
        let stop = app.buttons["game.play.stop"]
        func runAndReturn(_ run: XCUIElement) {
            XCTAssertTrue(run.waitForExistence(timeout: 30))
            run.tap()
            XCTAssertTrue(stop.waitForExistence(timeout: 45), "The running game must expose its player controls")
            stop.tap()
            XCTAssertTrue(stop.waitForNonExistence(timeout: 20))
            XCTAssertTrue(run.waitForExistence(timeout: 15))
        }
        runAndReturn(homeRun)
        app.buttons["game.overview.ide"].tap()
        runAndReturn(ideRun)
        app.buttons["workspace.ide.close"].tap()
        XCTAssertTrue(homeRun.waitForExistence(timeout: 15))
        app.buttons["完成"].firstMatch.tap()
        deleteGame(named: name, in: app)
    }

    private func deleteGame(named name: String, in app: XCUIApplication) {
        let search = app.searchFields["查找作品和文件"]
        XCTAssertTrue(search.waitForExistence(timeout: 15))
        search.tap()
        search.typeText(name)
        let menu = app.buttons["更多操作：" + name]
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        app.buttons["space.files.delete"].tap()
        let confirmation = app.sheets.buttons["space.files.delete.confirm"].firstMatch
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        confirmation.tap()
        // Closing the game's owned operations and committing its library record are asynchronous.
        // The row must disappear even when the library contains many other projects.
        XCTAssertTrue(menu.waitForNonExistence(timeout: 60))
    }

    func testWallPlanEditsAndReopensDoorAndWindow() {
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        openNewFileMenu(app)
        app.buttons["space.create.building"].tap()
        let name = app.textFields["space.creation.title"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("Studio-" + String(UUID().uuidString.prefix(5)))
        app.buttons["space.creation.create"].tap()
        let plan = app.descendants(matching: .any).matching(identifier: "building.walls.plan").firstMatch
        func showPlan() {
            if !plan.waitForExistence(timeout: 6) {
                let section = app.descendants(matching: .any).matching(identifier: "building.section.model").firstMatch
                XCTAssertTrue(section.waitForExistence(timeout: 20))
                section.tap()
            }
            XCTAssertTrue(plan.waitForExistence(timeout: 20))
        }
        func expect(_ text: String) {
            let has = NSPredicate(format: "value CONTAINS %@", text)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: has, object: plan)], timeout: 10), .completed, text)
        }
        func shot(_ name: String) {
            let capture = XCTAttachment(screenshot: app.screenshot())
            capture.name = name
            capture.lifetime = .keepAlways
            add(capture)
        }
        func button(_ id: String) {
            let target = app.buttons["building." + id].firstMatch
            XCTAssertTrue(target.waitForExistence(timeout: 8), id)
            target.tap()
        }
        func fill(_ id: String, _ text: String) {
            let field = app.textFields["building.plan." + id].firstMatch
            XCTAssertTrue(field.waitForExistence(timeout: 8), id)
            field.tap()
            field.typeKey("a", modifierFlags: .command)
            field.typeText(text)
        }
        showPlan()
        expect("0 面墙")
        button("walls.draw")
        for (index, point) in [(0.29,0.5), (0.71,0.5), (0.71,0.8)].enumerated() {
            plan.coordinate(withNormalizedOffset: CGVector(dx: point.0, dy: point.1)).tap()
            if index > 0 { expect("\(index) 面墙") }
        }
        button("walls.finish")
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.50)).tap()
        button("walls.openings")
        fill("length", "4700")
        button("plan.apply")
        XCTAssertTrue(app.buttons["building.plan.apply"].waitForNonExistence(timeout: 10))
        button("walls.openings")
        button("plan.door")
        fill("offset", "300")
        button("plan.apply")
        expect("1 扇门")
        button("walls.openings")
        button("plan.window")
        button("plan.apply")
        expect("1 扇窗")
        button("walls.undo")
        expect("0 扇窗")
        button("walls.redo")
        expect("1 扇窗")
        button("walls.fit")
        shot("Studio-Plan")
        let a = app.descendants(matching: .any)["building.walls.handle.start"].firstMatch
        let b = app.descendants(matching: .any)["building.walls.handle.end"].firstMatch
        XCTAssertTrue(a.waitForExistence(timeout: 8))
        let from = a.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        from.withOffset(CGVector(dx: (b.frame.midX - a.frame.midX) * 2950 / 4700, dy: 0)).tap()
        let offset = app.textFields["building.plan.offset"].firstMatch
        XCTAssertTrue(offset.waitForExistence(timeout: 8))
        XCTAssertEqual(offset.value as? String, "2350")
        shot("Studio-Window")
        fill("offset", "3900")
        button("plan.apply")
        XCTAssertTrue(app.descendants(matching: .any)["building.plan.issue"].firstMatch.waitForExistence(timeout: 5))
        shot("Studio-Invalid")
        fill("offset", "2000")
        button("plan.apply")
        XCTAssertTrue(offset.waitForNonExistence(timeout: 10))
        let mode = app.segmentedControls["building.model.mode"]
        mode.buttons["三维模型"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["building.model.3d"].firstMatch.waitForExistence(timeout: 20))
        shot("Studio-Model")
        mode.buttons["二维平面"].tap()
        showPlan()
        button("design.save")
        let saved = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label == %@", "building.notice", "整个工程已保存。")).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 25))
        button("more")
        let reopen = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ OR label == %@", "building.reopen", "重新打开")).firstMatch
        XCTAssertTrue(reopen.waitForExistence(timeout: 10))
        reopen.tap()
        XCTAssertTrue(saved.waitForNonExistence(timeout: 25))
        showPlan()
        expect("2 面墙")
        expect("1 扇门")
        expect("1 扇窗")
        shot("Studio-Reopened")
    }

    func testNewBuildingDrawsConnectedWallsAndChangesOneFinish() {
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        openNewFileMenu(app)
        app.buttons["space.create.building"].tap()
        let name = app.textFields["space.creation.title"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("QA-Walls-" + String(UUID().uuidString.prefix(8)))
        app.buttons["space.creation.create"].tap()
        let plan = app.descendants(matching: .any).matching(identifier: "building.walls.plan").firstMatch
        func openWallPlan() {
            if !plan.waitForExistence(timeout: 6) {
                let section = app.descendants(matching: .any).matching(identifier: "building.section.model").firstMatch
                XCTAssertTrue(section.waitForExistence(timeout: 20))
                section.tap()
            }
            XCTAssertTrue(plan.waitForExistence(timeout: 20))
        }
        openWallPlan()
        func expectWalls(_ count: Int) {
            let condition = NSPredicate(format: "value CONTAINS %@", "\(count) 面墙")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: condition, object: plan)],
                                          timeout: 10), .completed)
        }
        expectWalls(0)
        app.buttons["building.walls.draw"].tap()
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.30, dy: 0.50)).tap()
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.50)).tap()
        expectWalls(1)
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.70, dy: 0.75)).tap()
        expectWalls(2)
        app.buttons["building.walls.finish"].tap()
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let left = app.buttons["building.walls.finish.left"]
        XCTAssertTrue(left.waitForExistence(timeout: 10))
        left.tap()
        app.buttons["白色乳胶漆"].tap()
        let applied = NSPredicate(format: "label CONTAINS %@", "白色乳胶漆")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: applied, object: left)], timeout: 10), .completed)
        XCTAssertFalse(app.buttons["building.walls.finish.right"].label.contains("白色乳胶漆"))
        let model = app.segmentedControls["building.model.mode"]
        model.buttons["三维模型"].tap()
        let viewport = app.descendants(matching: .any).matching(identifier: "building.model.3d").firstMatch
        XCTAssertTrue(viewport.waitForExistence(timeout: 20))
        XCTAssertTrue(app.buttons["building.close"].exists)
        model.buttons["二维平面"].tap()
        openWallPlan()
        expectWalls(2)
        let image = XCTAttachment(screenshot: app.screenshot())
        image.name = "建筑墙体与单侧饰面"
        image.lifetime = .keepAlways
        add(image)
        app.buttons["building.design.save"].tap()
        let saved = app.staticTexts.matching(NSPredicate(
            format: "identifier == %@ AND label == %@", "building.notice", "整个工程已保存。"
        )).firstMatch
        XCTAssertTrue(saved.waitForExistence(timeout: 25))

        func tapProjectCommand(_ identifier: String, title: String) {
            let more = app.buttons["building.more"]
            let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true AND hittable == true"), object: more)
            XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed)
            more.tap()
            let command = app.descendants(matching: .any).matching(NSPredicate(
                format: "identifier == %@ OR label == %@", identifier, title
            )).firstMatch
            XCTAssertTrue(command.waitForExistence(timeout: 8))
            command.tap()
        }

        tapProjectCommand("building.reopen", title: "重新打开")
        // The integrated editor replaces its mount after loading the saved project.
        // A still-visible plan and its old wall count alone cannot prove that happened.
        let replaced = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: saved)
        XCTAssertEqual(XCTWaiter.wait(for: [replaced], timeout: 25), .completed)
        openWallPlan()
        expectWalls(2)
        let saveAs = app.buttons["building.saveAs"].firstMatch
        XCTAssertTrue(saveAs.waitForExistence(timeout: 10))
        saveAs.tap()
        let saveCopy = app.buttons["building.copy.confirm"]
        XCTAssertTrue(saveCopy.waitForExistence(timeout: 8))
        saveCopy.tap()
        let shareCopy = app.buttons["分享或存储到文件"]
        XCTAssertTrue(shareCopy.waitForExistence(timeout: 25))
        for _ in 0..<2 {
            XCTAssertFalse(app.buttons["building.share.continue"].exists)
            shareCopy.tap()
            let warning = app.staticTexts["building.share.warning"]
            XCTAssertTrue(warning.waitForExistence(timeout: 8))
            XCTAssertTrue(warning.label.contains("已撤销或移除"))
            XCTAssertTrue(app.buttons["building.share.continue"].exists)
            app.buttons["building.share.cancel"].tap()
            XCTAssertTrue(warning.waitForNonExistence(timeout: 8))
            XCTAssertTrue(shareCopy.waitForExistence(timeout: 8))
        }
        let done = app.navigationBars["另存为"].buttons["完成"]
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        done.tap()

        let closeButtons = app.buttons.matching(identifier: "building.close")
        let close = closeButtons.firstMatch
        let available = NSPredicate(format: "exists == true AND enabled == true AND hittable == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: available, object: close)],
                                      timeout: 15), .completed)
        XCTAssertEqual(closeButtons.count, 1)
        XCTAssertEqual(close.label, "退出工程")
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)
        XCTAssertLessThan(close.frame.midX, app.frame.midX)
        close.tap()
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: close)
        let space = XCTNSPredicateExpectation(predicate: available, object: app.buttons["space.new"])
        XCTAssertEqual(XCTWaiter.wait(for: [gone, space], timeout: 25), .completed)
        XCTAssertTrue(app.segmentedControls["space.sections"].buttons["文件"].isSelected)
    }

    func testCADToolsOpensMachiningFullScreen() {
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        openNewFileMenu(app)
        app.buttons["space.new.cad"].tap()
        app.buttons["三维 CAD"].firstMatch.tap()
        let name = app.textFields["space.creation.title"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("QA-Machining-" + String(UUID().uuidString.prefix(8)))
        app.buttons["space.creation.create"].tap()
        let tools = app.buttons["CADWorkbenchToolsButton"].firstMatch
        XCTAssertTrue(tools.waitForExistence(timeout: 25))
        XCTAssertFalse(app.buttons["cad.manufacturing.open"].exists)
        tools.tap()
        let manufacturing = app.buttons["cad.manufacturing.open"].firstMatch
        XCTAssertTrue(manufacturing.waitForExistence(timeout: 10))
        manufacturing.tap()
        XCTAssertTrue(app.buttons["cad.manufacturing.printing"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["CADToolsSheetCloseButton"].exists)
        app.buttons["cad.manufacturing.cutting"].tap()
        let machine = app.descendants(matching: .any)["cad.manufacturing.machine"].firstMatch
        XCTAssertTrue(machine.waitForExistence(timeout: 15))
        let cutting = app.navigationBars["切削加工"]
        XCTAssertTrue(cutting.exists)
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(cutting.frame.width, window.width * 0.9)
        XCTAssertLessThan(cutting.frame.minY, window.height * 0.2)
    }

    func testBuildingDrawsWallByDraggingAndPansWithoutMovingIt() {
        continueAfterFailure = false
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        openNewFileMenu(app)
        app.buttons["space.create.building"].tap()
        let name = app.textFields["space.creation.title"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("QA-Plan-" + String(UUID().uuidString.prefix(8)))
        app.buttons["space.creation.create"].tap()
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        if !plan.waitForExistence(timeout: 8) {
            app.descendants(matching: .any)["building.section.model"].firstMatch.tap()
        }
        XCTAssertTrue(plan.waitForExistence(timeout: 20))
        app.buttons["building.walls.draw"].tap()
        let left = plan.coordinate(withNormalizedOffset: CGVector(dx: 0.32, dy: 0.5))
        let right = plan.coordinate(withNormalizedOffset: CGVector(dx: 0.68, dy: 0.5))
        left.press(forDuration: 0.08, thenDragTo: right)
        let hasWall = NSPredicate(format: "value CONTAINS %@", "1 面墙")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: hasWall, object: plan)], timeout: 12), .completed)
        app.buttons["building.walls.finish"].tap()
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let endpoint = app.descendants(matching: .any)["building.walls.handle.start"].firstMatch
        XCTAssertTrue(endpoint.waitForExistence(timeout: 12))
        let from = endpoint.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let originalX = endpoint.frame.midX
        from.press(forDuration: 0.08, thenDragTo: from.withOffset(CGVector(dx: -40, dy: 0)))
        let moved = NSPredicate { _, _ in endpoint.exists && endpoint.frame.midX < originalX - 25 }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: moved, object: endpoint)], timeout: 12), .completed)
        let editedX = endpoint.frame.midX
        let pan = app.descendants(matching: .any)["building.walls.pan"].firstMatch
        pan.tap()
        let blank = plan.coordinate(withNormalizedOffset: CGVector(dx: 0.42, dy: 0.34))
        blank.press(forDuration: 0.08, thenDragTo: blank.withOffset(CGVector(dx: 70, dy: 0)))
        pan.tap()
        XCTAssertTrue(endpoint.waitForExistence(timeout: 10))
        XCTAssertEqual(endpoint.frame.midX, editedX + 70, accuracy: 8)
        XCTAssertTrue(hasWall.evaluate(with: plan))
    }

    func testSpaceBuildingFixedExitReturnsToFiles() {
        let app = application()
        app.launchArguments += ["-floe.settings.language", "zh-Hans"]
        app.launch()
        openNewFileMenu(app)
        app.buttons["space.create.building"].tap()
        let name = app.textFields["space.creation.title"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeKey("a", modifierFlags: .command)
        name.typeText("QA-Exit-" + String(UUID().uuidString.prefix(8)))
        app.buttons["space.creation.create"].tap()

        let exits = app.buttons.matching(identifier: "building.close")
        let exit = exits.firstMatch
        let available = NSPredicate(format: "exists == true AND enabled == true AND hittable == true")
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: available, object: exit)],
                                      timeout: 30), .completed)
        XCTAssertEqual(exits.count, 1)
        XCTAssertEqual(exit.label, "退出工程")
        XCTAssertGreaterThanOrEqual(exit.frame.height, 44)
        XCTAssertLessThan(exit.frame.midX, app.frame.midX)
        let projectSave = app.buttons["building.design.save"]
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: available, object: projectSave)],
                                      timeout: 15), .completed)
        XCTAssertLessThanOrEqual(exit.frame.maxY, projectSave.frame.minY)
        exit.tap()

        let save = app.buttons["building.reopen.save"]
        let exitResponse = NSPredicate { _, _ in !exit.exists || (save.exists && save.isHittable) }
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: exitResponse, object: app)],
                                      timeout: 20), .completed)
        if save.exists {
            XCTAssertEqual(save.label, "保存并关闭")
            XCTAssertTrue(save.isEnabled)
            save.tap()
        }
        XCTAssertTrue(exit.waitForNonExistence(timeout: 20))
        let space = XCTNSPredicateExpectation(predicate: available, object: app.buttons["space.new"])
        XCTAssertEqual(XCTWaiter.wait(for: [space], timeout: 15), .completed)
        XCTAssertTrue(app.segmentedControls["space.sections"].buttons["文件"].isSelected)
    }

    func testSavedCADDrawingOpensAnIndependentBuildingProject() {
        let app = application()
        app.launchEnvironment["FLOE_BUILDING_FIXTURE_ID"] = UUID().uuidString
        app.launchArguments += ["--ui-test-cad-fixture", "--ui-test-cad-building", "--ui-test-cad-building-reopen"]
        app.launch()
        let project = app.buttons["cad.building.project"]
        XCTAssertTrue(project.waitForExistence(timeout: 25))
        project.tap()
        let create = app.buttons["建立工程"]
        XCTAssertTrue(create.waitForExistence(timeout: 10))
        create.tap()
        let close = app.buttons["building.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 30))
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "建筑工程"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
