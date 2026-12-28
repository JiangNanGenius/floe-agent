// SPDX-License-Identifier: MPL-2.0
import XCTest

@MainActor
final class InteriorEditorUITests:XCTestCase {
    private func application()->XCUIApplication {
        let app=XCUIApplication()
        app.launchArguments=["-AppleLanguages","(zh-Hans)","-AppleLocale","zh_CN"]
        app.launchEnvironment["FLOE_INTERIOR_QUALIFICATION_RUN_ID"]=UUID().uuidString
        app.launch();return app
    }
    private func ready(_ element:XCUIElement,file:StaticString=#filePath,line:UInt=#line) {
        let predicate=NSPredicate(format:"exists == true AND hittable == true AND enabled == true")
        XCTAssertEqual(XCTWaiter.wait(for:[XCTNSPredicateExpectation(predicate:predicate,object:element)],timeout:30),.completed,file:file,line:line)
    }
    private func choose(_ name:String,app:XCUIApplication) {
        let item=app.descendants(matching:.any)["building.section."+name].firstMatch
        if !item.isHittable {
            let toggle=app.buttons.matching(NSPredicate(format:"label CONTAINS[c] 'sidebar' OR label CONTAINS '边栏'")).firstMatch
            if toggle.exists && toggle.isHittable {toggle.tap()}
        }
        ready(item);item.tap()
    }
    private func chooseBasicModels(_ app: XCUIApplication) {
        for id in ["building.library.source", "building.library.source.basic"] {
            let item = app.descendants(matching: .any)[id].firstMatch
            ready(item)
            item.tap()
        }
    }

    func testCatalogArmchairPreviewAndCabinetShortcut() {
        let app = application()
        ready(app.buttons["building.design.save"])
        choose("model", app: app)
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        func tap(_ id: String) {
            let control = app.descendants(matching: .any)[id].firstMatch
            ready(control)
            control.tap()
        }
        func expect(_ label: String) {
            let predicate = NSPredicate(format: "value CONTAINS %@", label)
            let wait = XCTNSPredicateExpectation(predicate: predicate, object: plan)
            XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 30), .completed)
        }
        tap("building.preset.open")
        tap("building.preset.create")
        expect("4 面墙")
        tap("building.plan.furniture")
        tap("building.collection.s89")
        ready(app.buttons["building.plan.cancel"])
        plan.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5)).tap()
        // The public model download is separate from the UI-only fixture.
        tap("building.plan.cancel")
        expect("0 件家具")
        tap("building.cabinet.open")
        ready(app.buttons["building.cabinet.presets"].firstMatch)
        tap("building.cabinet.return")
        expect("0 件家具")
    }

    private func capture(_ title:String,app:XCUIApplication) {
        let attachment=XCTAttachment(screenshot:app.screenshot());attachment.name=title;attachment.lifetime = .keepAlways;add(attachment)
    }
    func testOneProjectToolbarAcrossNativeModelFurnitureAndDrawings() {
        let app=application()
        ready(app.buttons["building.design.save"])
        for section in ["model","furniture","cabinet","deliverables","project"] {
            choose(section,app:app)
            XCTAssertEqual(app.buttons.matching(identifier:"building.design.save").count,1)
            XCTAssertEqual(app.buttons.matching(identifier:"building.close").count,1)
            XCTAssertFalse(app.buttons["building.cabinet.save"].exists)
            XCTAssertFalse(app.buttons["building.cabinet.update"].exists)
            capture("Editor-"+section,app:app)
        }
    }
    func testUnfinishedWorkingCopyIsOfferedAfterProcessTermination() {
        let app=application();ready(app.buttons["building.design.save"])
        choose("project",app:app)
        let field=app.textFields["building.room.name"];ready(field);field.tap();field.typeText("Recovered room")
        let add=app.buttons["building.room.add"];ready(add);add.tap()
        XCTAssertTrue(app.buttons["Recovered room"].waitForExistence(timeout:15))
        app.terminate();app.launch()
        XCTAssertTrue(app.buttons["building.recovery.published"].waitForExistence(timeout:30))
        capture("Editor-recovery-choice",app:app)
    }
    func testNativeModelModeHasOneHistoryAndProjectSaveOwner() {
        let app=application();ready(app.buttons["building.design.save"])
        choose("model",app:app)
        let modes=app.segmentedControls["building.model.mode"];ready(modes)
        let model=modes.buttons.matching(NSPredicate(format:"label == '三维模型' OR label == '3D Model'")).firstMatch
        ready(model);model.tap()
        XCTAssertTrue(app.buttons["building.room.undo"].waitForExistence(timeout:30))
        XCTAssertEqual(app.buttons.matching(identifier:"building.room.undo").count,1)
        XCTAssertEqual(app.buttons.matching(identifier:"building.room.redo").count,1)
        XCTAssertFalse(app.buttons["UndoButton"].exists)
        XCTAssertFalse(app.buttons["RedoButton"].exists)
        XCTAssertFalse(app.buttons["building.undo"].exists)
        XCTAssertFalse(app.buttons["building.redo"].exists)
        XCTAssertEqual(app.buttons.matching(identifier:"building.design.save").count,1)
        XCTAssertFalse(app.buttons["CADBuildingSave"].exists)
        let more=app.buttons["building.room.more"];ready(more);more.tap()
        XCTAssertTrue(app.buttons["building.corners.review"].waitForExistence(timeout:5))
        XCTAssertTrue(app.buttons["building.corners.previous"].exists)
        XCTAssertFalse(app.buttons["SaveProjectButton"].exists, "Native CAD must not offer a partial save as the whole building project save")
        capture("Editor-native-history-and-save-owner",app:app)
    }
    func testFloorDraftingUsesOneProjectToolbarAndReturnsToModel() {
        let app=application();ready(app.buttons["building.design.save"])
        choose("model",app:app)
        let modes=app.segmentedControls["building.mode"];ready(modes)
        let drafting=modes.buttons.matching(NSPredicate(format:"label == '二维 CAD' OR label == '2D CAD'")).firstMatch
        ready(drafting);drafting.tap()
        XCTAssertTrue(app.descendants(matching:.any)["building.drafting.workspace"].waitForExistence(timeout:30))
        XCTAssertTrue(app.descendants(matching:.any)["CAD2DDraftingBar"].waitForExistence(timeout:30))
        XCTAssertEqual(app.buttons.matching(identifier:"building.design.save").count,1)
        XCTAssertEqual(app.buttons.matching(identifier:"building.close").count,1)
        XCTAssertEqual(app.buttons.matching(identifier:"UndoButton").count,1)
        XCTAssertEqual(app.buttons.matching(identifier:"RedoButton").count,1)
        XCTAssertFalse(app.buttons["building.undo"].exists)
        XCTAssertFalse(app.buttons["building.redo"].exists)
        let exports=app.buttons["ExportMenu"];ready(exports);exports.tap()
        XCTAssertFalse(app.buttons["SaveProjectButton"].exists)
        capture("Editor-floor-drafting-toolbar",app:app)
        // Close the menu without choosing an output or a partial save.
        app.tap()
        let model=modes.buttons.matching(NSPredicate(format:"label == '模型' OR label == 'Model'")).firstMatch
        ready(model);model.tap()
        XCTAssertFalse(app.descendants(matching:.any)["CAD2DDraftingBar"].exists)
        XCTAssertEqual(app.buttons.matching(identifier:"building.design.save").count,1)
        XCTAssertEqual(app.buttons.matching(identifier:"UndoButton").count,1)
        choose("project",app:app);choose("model",app:app)
        ready(drafting);drafting.tap()
        XCTAssertTrue(app.descendants(matching:.any)["CAD2DDraftingBar"].waitForExistence(timeout:30))
        capture("Editor-floor-drafting-return",app:app)
    }
    func testDiningRoomRepeatAndReturnToPlan() throws {
        let app = application()
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        func press(_ id: String) {
            let button = app.buttons[id].firstMatch
            ready(button)
            button.tap()
        }
        func expect(_ value: String) {
            let predicate = NSPredicate(format: "value CONTAINS %@", value)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: predicate, object: plan)],
                                         timeout: 30), .completed)
        }
        func position(_ x: CGFloat, _ y: CGFloat) {
            let frame = plan.frame
            let scale = max(4, 7400 / max(1, frame.width - 48), 6800 / max(1, frame.height - 48))
            plan.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                .withOffset(CGVector(dx: x / scale, dy: -y / scale)).tap()
        }
        ready(app.buttons["building.design.save"])
        press("building.rectangle.start")
        ready(plan)
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.25))
            .press(forDuration: 0.1, thenDragTo: plan.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.72)))
        press("building.preset.4200")
        press("building.preset.create")
        expect("4200 × 3600")
        expect("0 扇门")
        position(0, -1900)
        press("building.walls.measure")
        let length = app.textFields["building.plan.inside"]
        ready(length)
        XCTAssertEqual(length.value as? String, "4200")
        app.buttons["固定 B"].firstMatch.tap()
        capture("Fixed-corner", app: app)
        app.buttons["取消"].firstMatch.tap()
        expect("4200 × 3600")
        press("building.wall.addDoor")
        press("building.plan.apply")
        expect("1 扇门")
        position(0, 1900)
        press("building.wall.addWindow")
        press("building.plan.apply")
        expect("1 扇窗")
        press("building.walls.deselect")
        press("building.plan.furniture")
        chooseBasicModels(app)
        press("building.plan.basic.table")
        ready(app.buttons["building.plan.cancel"])
        position(0, 0)
        press("building.plan.confirm")
        expect("1 件家具")
        press("building.plan.furniture")
        chooseBasicModels(app)
        press("building.plan.basic.chair")
        let toggle = app.descendants(matching: .any)["building.plan.repeat"].firstMatch
        ready(toggle)
        toggle.tap()
        for (i, pair) in [(0, 920), (1150, 0), (0, -920), (-1150, 0)].enumerated() {
            ready(app.buttons["building.plan.rotate"])
            if i > 0 { press("building.plan.rotate") }
            position(CGFloat(pair.0), CGFloat(pair.1))
            press("building.plan.confirm")
            expect("\(i + 2) 件家具")
        }
        ready(app.buttons["building.plan.rotate"])
        XCTAssertFalse(app.buttons["building.plan.confirm"].isEnabled)
        position(1600, 1200)
        press("building.plan.cancel")
        expect("5 件家具")
        press("building.walls.undo")
        expect("4 件家具")
        press("building.walls.redo")
        expect("5 件家具")
        capture("Dining-plan", app: app)
        let mode = app.segmentedControls["building.model.mode"]
        mode.buttons["三维模型"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["building.model.3d"].firstMatch.waitForExistence(timeout: 15))
        capture("Dining-3D", app: app)
        mode.buttons["二维平面"].tap()
        expect("5 件家具")
        press("building.design.save")
        press("building.close")
        press("building.closed.reopen")
        expect("5 件家具")
        expect("1 扇门")
        expect("1 扇窗")
        capture("Dining-reopened", app: app)
    }

    func testQuickRoomDropCancelPlaceAndReopen() {
        let app = application()
        ready(app.buttons["building.design.save"])
        choose("model", app: app)
        func press(_ id: String) {
            let button = app.buttons[id].firstMatch
            ready(button)
            button.tap()
        }
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        func expect(_ value: String) {
            let match = NSPredicate(format: "value CONTAINS %@", value)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: match, object: plan)], timeout: 30), .completed)
        }
        press("building.preset.open")
        press("building.preset.create")
        expect("4 面墙")
        expect("1 扇门")
        expect("1 扇窗")
        for commit in [false, true] {
            press("building.plan.furniture")
            chooseBasicModels(app)
            press("building.plan.basic.chair")
            ready(plan)
            plan.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.54)).tap()
            press("building.plan.rotate")
            ready(app.buttons["building.plan.confirm"])
            capture(commit ? "Furniture-placement" : "Furniture-cancel", app: app)
            press(commit ? "building.plan.confirm" : "building.plan.cancel")
            expect(commit ? "1 件家具" : "0 件家具")
        }
        press("building.design.save")
        press("building.close")
        press("building.closed.reopen")
        ready(app.buttons["building.design.save"])
        choose("model", app: app)
        expect("1 件家具")
        capture("Furniture-reopened", app: app)
    }
    func testSavedProjectClosesAndReopensWithoutRelaunchingApp() {
        let app=application();let save=app.buttons["building.design.save"];ready(save);save.tap()
        let close=app.buttons["building.close"];ready(close);close.tap()
        let reopen=app.buttons["building.closed.reopen"];ready(reopen)
        capture("Editor-closed-project",app:app);reopen.tap()
        ready(app.buttons["building.design.save"])
        XCTAssertFalse(app.descendants(matching:.any)["building.error"].exists)
    }

    /// Regular-width iPad, one fresh project. Every input goes through the visible UI.
    func testBedOffCentreDragUndoOutsideAndOrbit() throws {
        continueAfterFailure = false
        let app = application()
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        let mode = app.segmentedControls["building.model.mode"]
        let undo = app.buttons["building.room.undo"]
        let redo = app.buttons["building.room.redo"]
        let more = app.buttons["building.room.more"]
        let details = app.buttons["贴墙与定位"].firstMatch
        func press(_ button: XCUIElement) {
            ready(button)
            button.tap()
        }
        func button(_ id: String) { press(app.buttons[id].firstMatch) }
        func expectPlan(_ count: Int) {
            let conditions = ["4000 × 3000", "，4 面墙", "，1 扇门", "，1 扇窗", "，\(count) 件家具"]
            let match = NSCompoundPredicate(andPredicateWithSubpredicates:
                conditions.map { NSPredicate(format: "value CONTAINS %@", $0) })
            let wait = XCTNSPredicateExpectation(predicate: match, object: plan)
            XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 30), .completed)
        }
        func readPose(_ name: String) throws -> [Double] {
            ready(app.buttons["building.room.copy"])
            press(details)
            let bar = app.navigationBars["移动家具 #1"]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            let values = try ["x", "y", "yaw"].map { key -> Double in
                let field = app.textFields["building.move." + key]
                XCTAssertTrue(field.waitForExistence(timeout: 5))
                let text = try XCTUnwrap(field.value as? String)
                let number = try XCTUnwrap(Double(text))
                XCTAssertTrue(number.isFinite)
                return number
            }
            capture("Pose-" + name, app: app)
            press(bar.buttons["取消"].firstMatch)
            ready(details)
            return values
        }
        ready(app.buttons["building.design.save"])
        choose("model", app: app)
        button("building.preset.open")
        button("building.preset.create")
        expectPlan(0)
        button("building.walls.fit")
        let size = plan.frame.size
        // Fit before the drop bar changes the available height. The stored scale
        // is retained and the new drawing frame supplies the centre.
        let mm = max(4, 7200 / max(1, size.width - 48), 6200 / max(1, size.height - 48))
        button("building.plan.furniture")
        chooseBasicModels(app)
        button("building.plan.basic.bed")
        ready(app.buttons["building.plan.cancel"])
        ready(plan)
        plan.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .withOffset(CGVector(dx: 1100 / mm, dy: -350 / mm)).tap()
        button("building.plan.confirm")
        expectPlan(1)
        ready(app.buttons["building.pick.details"])
        capture("Bed-plan-before", app: app)
        press(mode.buttons["三维模型"])
        let tip = app.staticTexts["拖家具移动，松手生效。拖空白处转视角。"].firstMatch
        ready(details)
        XCTAssertTrue(tip.waitForExistence(timeout: 5), "Missing guidance with inherited selection")
        press(more)
        button("building.corners.review")
        let noChange = app.staticTexts["没有可更新的墙角。请在二维平面检查墙端，缝隙不会自动补齐。"].firstMatch
        XCTAssertTrue(noChange.waitForExistence(timeout: 5))
        XCTAssertTrue(tip.waitForNonExistence(timeout: 5))
        button("building.room.fit")
        XCTAssertTrue(tip.waitForExistence(timeout: 5), "A corner notice must not consume the move tip")
        let before = try readPose("original")
        XCTAssertEqual(before[0], 3100, accuracy: 35)
        XCTAssertEqual(before[1], 1850, accuracy: 35)
        XCTAssertEqual(before[2], 0)
        // Use the visible controls bounding the Metal surface, not the whole
        // screen. Fit-view landmarks are gesture targets, never the readback.
        ready(undo)
        ready(more)
        let left = undo.frame.midX - 30
        let right = more.frame.midX + 30
        let top = undo.frame.midY + 22
        let bottom = details.frame.midY - 29
        let view = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        let span = min(view.width, view.height)
        guard right > left, bottom > top, span >= 380, app.frame.contains(view) else {
            XCTFail("No regular-width room surface. Inspect this layout manually.")
            return
        }
        let origin = app.coordinate(withNormalizedOffset: .zero)
        func point(_ x: CGFloat, _ y: CGFloat) -> XCUICoordinate {
            origin.withOffset(CGVector(dx: view.midX - app.frame.minX + x * span,
                                       dy: view.midY - app.frame.minY + y * span))
        }
        // Under the fitted 36°/68.4° camera the open strip left of the
        // bed is near (-0.078,0). Require an accepted drop before every
        // invalidation. A blocked ray must never count as success here.
        button("building.room.copy")
        let placeCopy = app.buttons["building.room.placeCopy"]
        XCTAssertTrue(tip.waitForNonExistence(timeout: 5), "Copy guidance takes priority")
        let waiting = app.staticTexts["轻点可见的空地"].firstMatch
        let chosen = app.staticTexts["位置已选，尚未复制"].firstMatch
        XCTAssertTrue(waiting.waitForExistence(timeout: 5))
        func requireNoTarget() {
            let wait = XCTNSPredicateExpectation(
                predicate: NSPredicate(format: "exists == true AND enabled == false"), object: placeCopy)
            XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 5), .completed)
        }
        requireNoTarget()
        point(-0.078, 0).tap()
        ready(placeCopy)
        XCTAssertTrue(chosen.waitForExistence(timeout: 5))
        button("building.room.fit")
        requireNoTarget()
        XCTAssertTrue(waiting.waitForExistence(timeout: 5))
        XCTAssertTrue(chosen.waitForNonExistence(timeout: 5))
        point(-0.078, 0).tap()
        ready(placeCopy)
        point(-0.43, -0.39).press(forDuration: 0.08, thenDragTo: point(-0.22, -0.31),
                                  withVelocity: .slow, thenHoldForDuration: 0.1)
        requireNoTarget()
        capture("Copy-cleared-after-orbit", app: app)
        button("building.room.fit")
        point(-0.078, 0).tap()
        ready(placeCopy)
        press(mode.buttons["二维平面"])
        expectPlan(1)
        press(mode.buttons["三维模型"])
        ready(app.buttons["building.room.copy"])
        XCTAssertFalse(placeCopy.exists)
        button("building.room.copy")
        requireNoTarget()
        press(app.buttons["取消"].firstMatch)
        XCTAssertTrue(tip.waitForExistence(timeout: 5), "Check before opening the inspector or resetting the camera")
        XCTAssertFalse(app.staticTexts["已放置副本 #2"].exists)
        XCTAssertEqual(try readPose("copy-cancelled"), before)
        button("building.room.fit")
        // Clear the inherited plan selection. Starting on blank space must
        // fail the next selection and numeric checks even if the camera moved.
        button("取消选中")
        XCTAssertTrue(details.waitForNonExistence(timeout: 5))
        XCTAssertTrue(tip.waitForExistence(timeout: 5), "Missing guidance after deselecting")
        capture("Bed-fit-unselected", app: app)
        let grab = point(0.070, 0.075)
        grab.press(forDuration: 0.08, thenDragTo: point(-0.021, 0.043),
                   withVelocity: .slow, thenHoldForDuration: 0.12)
        ready(details)
        XCTAssertTrue(tip.waitForNonExistence(timeout: 5))
        button("building.room.fit")
        XCTAssertFalse(tip.exists, "A committed move consumes the introductory tip")
        capture("Bed-moved", app: app)
        let moved = try readPose("moved")
        XCTAssertTrue((-1000.0 ... -640.0).contains(moved[0] - before[0]))
        XCTAssertTrue((-390.0 ... -50.0).contains(moved[1] - before[1]))
        XCTAssertEqual(moved[2], before[2])
        press(undo)
        ready(redo)
        let undone = try readPose("one-undo")
        XCTAssertEqual(undone, before)
        button("building.room.fit")
        capture("Bed-undo", app: app)
        // The four-wall preset checks the room envelope first. The end point
        // beyond its right wall must show the actual rejection and keep redo.
        grab.press(forDuration: 0.04, thenDragTo: point(0.335, 0.265),
                   withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.staticTexts["请放在房间内。"].waitForExistence(timeout: 5))
        capture("Bed-outside-rejected", app: app)
        let rejected = try readPose("rejected")
        XCTAssertEqual(rejected, before)
        ready(redo)
        button("building.room.fit")
        capture("Bed-before-orbit", app: app)
        point(-0.43, -0.39).press(forDuration: 0.08, thenDragTo: point(-0.22, -0.31),
                                  withVelocity: .slow, thenHoldForDuration: 0.1)
        capture("Bed-orbit", app: app)
        let orbited = try readPose("orbit")
        XCTAssertEqual(orbited, before)
        button("building.room.fit")
        capture("Bed-refit", app: app)
        let refitted = try readPose("refit")
        XCTAssertEqual(refitted, before)
        ready(redo)
        press(redo)
        let repeated = try readPose("redo")
        XCTAssertEqual(repeated, moved)
        capture("Bed-redone", app: app)
        press(mode.buttons["二维平面"])
        expectPlan(1)
        capture("Bed-plan-after", app: app)
    }
    func testPickRoomAndDragSelectedBedInPlan() throws {
        continueAfterFailure = false
        let app = application()
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        let mode = app.segmentedControls["building.model.mode"]
        func press(_ control: XCUIElement) { ready(control); control.tap() }
        func button(_ name: String) { press(app.buttons[name].firstMatch) }
        func count(_ n: Int) {
            let expected = NSPredicate(format: "value CONTAINS %@", "，\(n) 件家具")
            let wait = XCTNSPredicateExpectation(predicate: expected, object: plan)
            XCTAssertEqual(XCTWaiter.wait(for: [wait], timeout: 30), .completed)
        }
        func x() throws -> Double {
            button("building.pick.details")
            let bar = app.navigationBars["移动家具 #1"]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            let field = app.textFields["building.move.x"]
            XCTAssertTrue(field.waitForExistence(timeout: 5))
            let result = try XCTUnwrap(Double(try XCTUnwrap(field.value as? String)))
            press(bar.buttons["取消"].firstMatch)
            ready(app.buttons["building.pick.details"])
            return result
        }
        func center() -> XCUICoordinate {
            plan.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        }
        ready(app.buttons["building.design.save"])
        choose("model", app: app)
        button("building.preset.open")
        button("building.preset.create")
        count(0)
        button("building.walls.fit")
        let size = plan.frame.size
        let mm = max(4, 7200 / max(1, size.width - 48), 6200 / max(1, size.height - 48))
        center().tap()
        ready(app.buttons["building.room.editHeight"])
        XCTAssertFalse(app.navigationBars["房间高度"].exists)
        capture("Selected-room", app: app)
        button("building.room.editHeight")
        ready(app.textFields["building.room.drop"])
        press(app.navigationBars["房间高度"].buttons["取消"])
        button("building.room.deselect")
        button("building.plan.furniture")
        chooseBasicModels(app)
        button("building.plan.basic.bed")
        ready(app.buttons["building.plan.cancel"])
        center().tap()
        button("building.plan.confirm")
        count(1)
        let initial = try x()
        XCTAssertEqual(initial, 2000, accuracy: 35)
        func drag(_ dx: CGFloat) {
            let origin = center().withOffset(CGVector(dx: 250 / mm, dy: 0))
            origin.press(forDuration: 0.08, thenDragTo: origin.withOffset(CGVector(dx: dx / mm, dy: 0)),
                         withVelocity: .slow, thenHoldForDuration: 0.12)
            ready(app.buttons["building.plan.cancel"])
        }
        drag(550)
        ready(app.buttons["building.plan.confirm"])
        capture("Plan-offset-cancel", app: app)
        button("building.plan.cancel")
        XCTAssertEqual(try x(), initial)
        // Both drops are valid, yet cancellation must keep the same item
        // and pose. The existing rejected outside drag follows separately.
        drag(-450)
        ready(app.buttons["building.plan.confirm"])
        button("building.plan.cancel")
        count(1)
        XCTAssertEqual(try x(), initial)
        button("building.pick.details")
        press(app.segmentedControls["building.move.mode"].buttons["按墙面"])
        let along = app.textFields["building.move.along"]
        let gap = app.textFields["building.move.gap"]
        let angle = app.textFields["building.move.yaw"]
        ready(along)
        ready(gap)
        let oldGap = try XCTUnwrap(gap.value as? String)
        let oldAlong = try XCTUnwrap(along.value as? String)
        let oldAngle = try XCTUnwrap(angle.value as? String)
        along.tap()
        along.typeText("7")
        let edited = try XCTUnwrap(along.value as? String)
        XCTAssertNotEqual(edited, oldAlong)
        XCTAssertEqual(gap.value as? String, oldGap)
        ready(gap)
        gap.tap()
        gap.typeText("9")
        XCTAssertNotEqual(try XCTUnwrap(gap.value as? String), oldGap)
        XCTAssertEqual(along.value as? String, edited)
        XCTAssertEqual(angle.value as? String, oldAngle)
        capture("Wall-offset-and-clearance", app: app)
        press(app.navigationBars["移动家具 #1"].buttons["取消"])
        ready(app.buttons["building.pick.details"])
        XCTAssertEqual(try x(), initial)
        drag(1620)
        XCTAssertFalse(app.buttons["building.plan.confirm"].isEnabled)
        button("building.plan.cancel")
        XCTAssertEqual(try x(), initial)
        drag(550)
        button("building.plan.confirm")
        let moved = try x()
        XCTAssertEqual(moved - initial, 550, accuracy: 50)
        press(mode.buttons["三维模型"])
        ready(app.buttons["building.room.copy"])
        capture("Move-selection-in-3D", app: app)
        press(mode.buttons["二维平面"])
        count(1)
        XCTAssertEqual(try x(), moved)
        button("building.walls.undo")
        ready(app.buttons["building.walls.redo"])
        count(1)
        XCTAssertEqual(try x(), initial)
        button("building.walls.redo")
        count(1)
        XCTAssertEqual(try x(), moved)
    }
}

extension InteriorEditorUITests {
    func testTwoFingerZoomDoesNotDrawAndClosingSelectsNewRoom() {
        let app = application()
        ready(app.buttons["building.design.save"])
        choose("model", app: app)
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        func walls(_ count: Int) {
            let match = NSPredicate(format: "value CONTAINS %@", "，\(count) 面墙")
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: match, object: plan)],
                                         timeout: 15), .completed)
        }
        let draw = app.buttons["building.walls.draw"].firstMatch
        ready(draw)
        draw.tap()
        ready(plan)
        plan.pinch(withScale: 1.4, velocity: 1)
        walls(0)
        let next = app.buttons["building.walls.placeExact"].firstMatch
        XCTAssertFalse(next.isEnabled)
        let a = plan.coordinate(withNormalizedOffset: .init(dx: 0.24, dy: 0.25))
        let b = plan.coordinate(withNormalizedOffset: .init(dx: 0.76, dy: 0.25))
        let c = plan.coordinate(withNormalizedOffset: .init(dx: 0.76, dy: 0.75))
        let d = plan.coordinate(withNormalizedOffset: .init(dx: 0.24, dy: 0.75))
        a.press(forDuration: 0.1, thenDragTo: b)
        walls(1)
        c.tap()
        walls(2)
        d.tap()
        walls(3)
        let close = app.buttons["building.walls.closeLoop"].firstMatch
        ready(close)
        close.tap()
        walls(4)
        ready(app.buttons["building.room.editHeight"].firstMatch)
        XCTAssertFalse(app.buttons["building.walls.finish"].exists)
        capture("Plan-closed-room", app: app)
    }

    func testLockedWallsAndFurnitureLayerDoNotChangeThePlan() {
        let app = application()
        ready(app.buttons["building.design.save"])
        choose("model", app: app)
        let plan = app.descendants(matching: .any)["building.walls.plan"].firstMatch
        func tap(_ id: String) {
            let control = app.descendants(matching: .any)[id].firstMatch
            ready(control)
            control.tap()
        }
        func expect(_ label: String) {
            let match = NSPredicate(format: "value CONTAINS %@", label)
            XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: match, object: plan)],
                                         timeout: 15), .completed)
        }
        func toggle(_ id: String) {
            tap("building.plan.options")
            tap(id)
        }
        tap("building.preset.open")
        tap("building.preset.create")
        expect("4 面墙")
        tap("building.plan.furniture")
        chooseBasicModels(app)
        tap("building.plan.basic.bed")
        ready(app.buttons["building.plan.cancel"])
        let centre = plan.coordinate(withNormalizedOffset: .init(dx: 0.5, dy: 0.5))
        centre.tap()
        tap("building.plan.confirm")
        expect("1 件家具")
        toggle("building.plan.lockWalls")
        expect("墙体已锁定")
        XCTAssertFalse(app.buttons["building.walls.draw"].exists)
        toggle("building.plan.showFurniture")
        expect("家具已隐藏")
        centre.tap()
        ready(app.buttons["building.room.editHeight"].firstMatch)
        XCTAssertFalse(app.buttons["building.pick.details"].exists)
        expect("1 件家具")
        tap("building.plan.restoreFurniture")
        centre.press(forDuration: 0.1, thenDragTo: centre.withOffset(.init(dx: 30, dy: 0)))
        tap("building.plan.cancel")
        tap("building.plan.unlockWalls")
        ready(app.buttons["building.walls.draw"].firstMatch)
        expect("4 面墙")
        expect("1 件家具")
    }
}
