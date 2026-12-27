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
        let modes=app.segmentedControls["building.mode"];ready(modes)
        let model=modes.buttons.matching(NSPredicate(format:"label == '模型' OR label == 'Model'")).firstMatch
        ready(model);model.tap()
        XCTAssertTrue(app.buttons["UndoButton"].waitForExistence(timeout:30))
        XCTAssertEqual(app.buttons.matching(identifier:"UndoButton").count,1)
        XCTAssertEqual(app.buttons.matching(identifier:"RedoButton").count,1)
        XCTAssertFalse(app.buttons["building.undo"].exists)
        XCTAssertFalse(app.buttons["building.redo"].exists)
        XCTAssertEqual(app.buttons.matching(identifier:"building.design.save").count,1)
        XCTAssertFalse(app.buttons["CADBuildingSave"].exists)
        let exports=app.buttons["ExportMenu"];ready(exports);exports.tap()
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
        press("building.plan.basic.table")
        ready(app.buttons["building.plan.cancel"])
        position(0, 0)
        press("building.plan.confirm")
        expect("1 件家具")
        press("building.plan.furniture")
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
}
