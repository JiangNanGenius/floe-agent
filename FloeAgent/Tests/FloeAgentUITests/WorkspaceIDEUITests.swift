// SPDX-License-Identifier: MPL-2.0
import XCTest
import UIKit

@MainActor
final class WorkspaceIDEUITests: XCTestCase {
    func testNativePCBFromExplorer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing",
                               "-ui-testing-ipad", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-ide-fixture"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { app.terminate() }
        try openWorkbench(app, ipad: true)
        let add = app.buttons["workspace.ide.newProject"]
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        let field = app.textFields["studio.project.name"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        let name = "Board-" + UUID().uuidString.prefix(6)
        field.tap()
        field.typeText(name)
        capture("ide-pcb-create")
        app.buttons["studio.project.add"].tap()
        for index in 0...1 {
            let board = app.buttons["PCB"].firstMatch
            XCTAssertTrue(board.waitForExistence(timeout: 25))
            board.tap()
            XCTAssertTrue(app.buttons["space.editor.assistant"].waitForExistence(timeout: 10))
            capture("ide-pcb-open-\(index)")
            app.buttons["space.editor.done"].tap()
            XCTAssertTrue(app.buttons["studio.project.open"].waitForExistence(timeout: 20))
            if index == 0 {
                app.buttons["workspace.ide.tab.close"].firstMatch.tap()
                let row = app.buttons["fileTree.row." + name + ".floeeda"]
                XCTAssertTrue(row.waitForExistence(timeout: 10))
                row.tap()
            }
        }
    }

    func testWorkspaceVideoOpensAndReopensFromRealExplorer() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing",
                               "-ui-testing-ipad", "--ui-test-skip-onboarding", "--ui-test-batch-fixture",
                               "--ui-test-ide-fixture", "--ui-test-workspace-video-fixture"]
        XCUIDevice.shared.orientation = .landscapeLeft
        app.launch()
        defer { app.terminate() }
        try openWorkbench(app, ipad: true)

        let container = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "fileTree.row.Floe Studio "))
        XCTAssertTrue(container.firstMatch.waitForExistence(timeout: 30))
        XCTAssertEqual(container.count, 1, "the fixture must identify one workspace container")
        container.firstMatch.tap()
        let project = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "fileTree.row.Workspace Video UI Fixture "))
        XCTAssertTrue(project.firstMatch.waitForExistence(timeout: 30))
        XCTAssertEqual(project.count, 1, "the test must open its own unique project")

        func assertVideoOpen() {
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "media.v2.canvas").firstMatch.waitForExistence(timeout: 30))
            XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "media.v2.timeline").firstMatch.waitForExistence(timeout: 10))
            XCTAssertTrue(app.buttons["media.v2.fileActions"].waitForExistence(timeout: 10))
        }
        project.firstMatch.tap()
        assertVideoOpen()
        capture("workspace-studio-video-open")
        let close = app.buttons.matching(identifier: "workspace.ide.tab.close")
        XCTAssertTrue(close.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(close.count, 1)
        close.firstMatch.tap()
        let documentTab = app.buttons["workspace.ide.tab.document"]
        let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: documentTab)
        XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 10), .completed)
        project.firstMatch.tap()
        assertVideoOpen()
        capture("workspace-studio-video-reopened")
        app.buttons["workspace.ide.tab.close"].tap()
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: documentTab)], timeout: 10), .completed)
        app.buttons["workspace.ide.close"].tap()
    }

    /// The IDE's text/code editor is native Swift/UIKit only (no Web/Monaco
    /// text kernel and no switch entry). This is the reachability proof: real
    /// keystrokes into the real UITextView, real save, disk readback after a
    /// cold App launch. No test-injection controls exist in the product UI.
    func testNativeEditorSaveAndColdReopen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let ipad = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]?.hasPrefix("iPad") == true || UIDevice.current.userInterfaceIdiom == .pad
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-ide-fixture"]
        if ipad { app.launchArguments.append("-ui-testing-ipad") }
        XCUIDevice.shared.orientation = ipad ? .landscapeLeft : .portrait
        app.launch()
        defer { app.terminate() }
        try openWorkbench(app, ipad: ipad)
        let editor = app.textViews["workspace.ide.nativeEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 30), "the native editor must be reachable by default")
        XCTAssertFalse(app.buttons["workspace.ide.insertTestText"].exists, "no web test-injection control may exist")
        XCTAssertFalse(app.buttons["workspace.ide.nativeInsertTestText"].exists, "no native test-injection control may exist")
        XCTAssertFalse(app.buttons["workspace.ide.editorMode"].exists, "there must be no editor-kernel switch entry")
        // Real typing through the native UITextView; the marker is generated
        // here so the cold readback can require exactly this string.
        let marker = "saved-" + UUID().uuidString.prefix(8)
        editor.tap()
        editor.typeText("\n\(marker)\n")
        // The native status bar reports the unsaved state before the save and
        // the saved state after it, so the assertion is about the buffer.
        XCTAssertTrue(app.staticTexts["未保存"].waitForExistence(timeout: 10))
        let save = app.buttons["workspace.ide.save"]
        XCTAssertTrue(save.isEnabled)
        save.tap()
        XCTAssertTrue(app.staticTexts["已保存"].waitForExistence(timeout: 20))
        capture("ide-native-editor-saved")
        app.buttons["workspace.ide.close"].tap()
        XCTAssertTrue(app.buttons["file.preview.openIDE"].waitForExistence(timeout: 10))

        // A cold App + a fresh native model must read the committed bytes.
        app.terminate()
        app.launch()
        try openWorkbench(app, ipad: ipad, expectedSavedText: String(marker))
        XCTAssertTrue(app.textViews["workspace.ide.nativeEditor"].waitForExistence(timeout: 30))
        capture("ide-native-cold-reopen")
        app.buttons["workspace.ide.close"].tap()
        XCTAssertTrue(app.buttons["file.preview.openIDE"].waitForExistence(timeout: 10))
    }

    /// Native-only IDE chrome: the persistent left activity rail exposes
    /// files/search/source control/terminal, the Explorer opens files into the
    /// native editor, and a typed edit saves through the toolbar. There is no
    /// Web workbench to reach.
    func testNativeExplorerAndActivityRail() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let ipad = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]?.hasPrefix("iPad") == true || UIDevice.current.userInterfaceIdiom == .pad
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-ide-fixture"]
        if ipad { app.launchArguments.append("-ui-testing-ipad") }
        XCUIDevice.shared.orientation = ipad ? .landscapeLeft : .portrait
        app.launch()
        defer { app.terminate() }
        try openWorkbench(app, ipad: ipad)
        // The rail is present on both idioms; tapping Source Control opens the
        // pinned workspace's Git surface (or its truthful not-a-repository
        // state for this fixture workspace).
        for identifier in ["workspace.ide.files", "workspace.ide.search", "workspace.ide.sourceControl", "workspace.ide.terminal"] {
            let control = app.buttons[identifier]
            XCTAssertTrue(control.waitForExistence(timeout: 10), "the activity rail must expose \(identifier)")
            XCTAssertTrue(control.isEnabled, "\(identifier) must be enabled")
        }
        assertTerminalRailAndPanel(app)
        // Explorer: regular widths open with the Files sidebar visible; the
        // fixture file row opens the native editor for that path.
        if ipad {
            XCTAssertTrue(
                app.descendants(matching: .any).matching(identifier: "workspace.ide.sidebar").firstMatch
                    .waitForExistence(timeout: 10),
                "regular widths must open with the Explorer sidebar visible"
            )
            capture("ide-ipad-explorer")
        } else {
            app.buttons["workspace.ide.files"].tap()
            XCTAssertTrue(app.otherElements["workspace.ide.sidebar.drawer"].waitForExistence(timeout: 10),
                          "compact widths must open the Explorer drawer from the rail")
            capture("ide-iphone-explorer-drawer")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        }
        let editor = app.textViews["workspace.ide.nativeEditor"]
        XCTAssertTrue(editor.waitForExistence(timeout: 30), "the native editor must be the default for a verified text file")
        let marker = "edited-" + UUID().uuidString.prefix(8)
        editor.tap()
        editor.typeText("\n\(marker)\n")
        XCTAssertTrue(app.staticTexts["未保存"].waitForExistence(timeout: 10))
        app.buttons["workspace.ide.save"].tap()
        XCTAssertTrue(app.staticTexts["已保存"].waitForExistence(timeout: 20))
        capture("ide-native-rail-saved")
        app.buttons["workspace.ide.close"].tap()
        XCTAssertTrue(app.buttons["file.preview.openIDE"].waitForExistence(timeout: 10))
    }

    /// The toolbar Run affordance is eligibility-gated. The shared fixture
    /// workspace is an ordinary one whose only file is a plain .txt, so the
    /// IDE must show no play button at all — never a dead enabled one — and
    /// the editor status bar agrees. Renaming the file to a runnable Python
    /// name through the IDE's own file tree makes the affordance appear with
    /// the unchanged first-run sheet (including its web-service entry); the
    /// durable fixture name is restored before the test ends. Recognized
    /// game projects keep their IDE run in
    /// PredevelopmentWorkspaceEntryUITests.
    func testFirstRunSheetAndWebServiceEntry() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let ipad = UIDevice.current.userInterfaceIdiom == .pad
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-ide-fixture"]
        if ipad { app.launchArguments.append("-ui-testing-ipad") }
        XCUIDevice.shared.orientation = ipad ? .landscapeLeft : .portrait
        app.launch()
        defer { app.terminate() }
        try openWorkbench(app, ipad: ipad)
        // Screenshot case: an ordinary workspace whose active file is not
        // runnable shows no Run affordance anywhere in the IDE chrome.
        XCTAssertFalse(app.buttons["workspace.ide.run"].exists,
                       "the toolbar play must be absent for an unsupported active file")
        XCTAssertFalse(app.buttons["workspace.ide.nativeRun"].exists,
                       "the editor status bar must agree for plain text")
        capture("ide-run-affordance-absent")
        // The durable .txt fixture is renamed to a runnable Python name and
        // restored before the test ends; `restored` records that so the
        // teardown cleanup below is a no-op on the happy path.
        var restored = false
        addTeardownBlock { @MainActor in
            // Failure-path cleanup only. Silent by design: a teardown must
            // never re-fail a test that already failed, and must not touch
            // the fixture once the normal restore completed.
            guard !restored else { return }
            if app.state == .notRunning { app.launch() }
            self.silentRestoreFixtureName(app, ipad: ipad)
        }
        // Make the active file runnable, proving the gate follows the real
        // language-runner policy rather than hiding the sheet wholesale.
        try renameFixtureFile(app, ipad: ipad, from: "IDE验收.txt", to: "IDE验收.py")
        openFixtureFileInIDE(app, ipad: ipad, name: "IDE验收.py")
        let run = app.buttons["workspace.ide.run"]
        XCTAssertTrue(run.waitForExistence(timeout: 10),
                      "the toolbar play must appear for a runnable active file")
        run.tap()
        let serviceEntry = app.buttons["workspace.ide.run.webService"]
        XCTAssertTrue(serviceEntry.waitForExistence(timeout: 15), "the first run presentation must contain its controls")
        capture("ide-run-sheet-content")
        serviceEntry.tap()
        XCTAssertTrue(app.buttons["workspace.ide.service.start"].waitForExistence(timeout: 10))
        capture("ide-web-service-options")
        app.navigationBars["网页服务"].buttons.firstMatch.tap()
        app.buttons["workspace.ide.run.close"].tap()
        try renameFixtureFile(app, ipad: ipad, from: "IDE验收.py", to: "IDE验收.txt")
        restored = true
    }

    /// Best-effort, assertion-free restore of the durable IDE fixture name
    /// after a failed `testFirstRunSheetAndWebServiceEntry`. Navigates the
    /// same route a user takes; any missing control simply ends the attempt
    /// so the cleanup can never fail the already-failing test.
    private func silentRestoreFixtureName(_ app: XCUIApplication, ipad: Bool) {
        if !ipad {
            let sidebar = app.buttons["phone.sidebar.open"]
            guard sidebar.waitForExistence(timeout: 15) else { return }
            sidebar.tap()
        }
        let settings = app.buttons["sidebar.settings"]
        guard settings.waitForExistence(timeout: 15) else { return }
        settings.tap()
        let files = ipad ? app.staticTexts["settings.section.files"].firstMatch : app.buttons["settings.section.files"]
        let filesDeadline = Date().addingTimeInterval(30)
        while Date() < filesDeadline {
            if files.exists && files.isHittable {
                let frame = files.frame
                let screen = app.windows.firstMatch.frame
                let center = CGPoint(x: frame.midX, y: frame.midY)
                guard frame.width > 0, screen.contains(center) else { break }
                app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                    .withOffset(CGVector(dx: center.x - screen.minX, dy: center.y - screen.minY))
                    .tap()
                break
            }
            let anchor = app.staticTexts
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.section."))
                .allElementsBoundByIndex.first { $0.isHittable }
            if let anchor { anchor.swipeUp() } else { app.swipeUp() }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        let manage = app.buttons["settings.files.manage"]
        guard manage.waitForExistence(timeout: 10) else { return }
        manage.tap()
        let workspace = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "files.workspace.", "批量选择测试"
        )).firstMatch
        if !workspace.waitForExistence(timeout: 5) {
            let search = app.searchFields["搜索工作区或聊天"]
            guard search.waitForExistence(timeout: 10) else { return }
            search.tap()
            search.typeText("批量选择测试\n")
        }
        guard workspace.waitForExistence(timeout: 30) else { return }
        workspace.tap()
        guard app.staticTexts["IDE验收.py"].waitForExistence(timeout: 30) else { return }
        app.staticTexts["IDE验收.py"].firstMatch.tap()
        guard app.buttons["file.preview.openIDE"].waitForExistence(timeout: 10) else { return }
        app.buttons["file.preview.openIDE"].tap()
        silentRenameInOpenIDE(app, ipad: ipad, from: "IDE验收.py", to: "IDE验收.txt")
    }

    /// Assertion-free variant of the IDE file-tree rename used only by
    /// teardown cleanup. Returns after the rename attempt; the visible tree
    /// row is the success signal and is not asserted.
    private func silentRenameInOpenIDE(
        _ app: XCUIApplication, ipad: Bool, from oldName: String, to newName: String
    ) {
        if !ipad {
            let rail = app.buttons["workspace.ide.files"]
            guard rail.waitForExistence(timeout: 10) else { return }
            rail.tap()
        }
        let menuButton = app.buttons["fileTree.row.menu." + oldName]
        guard menuButton.waitForExistence(timeout: 10) else { return }
        menuButton.tap()
        let rename = app.menuItems["重命名"].firstMatch
        let renameButton = app.buttons["重命名"].firstMatch
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !rename.exists, !renameButton.exists {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        guard rename.exists || renameButton.exists else { return }
        (rename.exists ? rename : renameButton).tap()
        let alert = app.alerts.firstMatch
        guard alert.waitForExistence(timeout: 10) else { return }
        let field = alert.textFields.firstMatch
        field.tap()
        field.press(forDuration: 1.2)
        let selectAll = app.menuItems["全选"].firstMatch
        if selectAll.waitForExistence(timeout: 3) { selectAll.tap() }
        field.typeText(newName)
        alert.buttons["确定"].tap()
        _ = app.buttons["fileTree.row.menu." + newName].waitForExistence(timeout: 10)
        if !ipad {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        }
    }

    /// Renames a fixture workspace file through the IDE file tree's own row
    /// menu (the same path a user takes). Assumes the IDE is open; restores
    /// nothing on failure — callers own teardown.
    private func renameFixtureFile(
        _ app: XCUIApplication, ipad: Bool,
        from oldName: String, to newName: String,
        file: StaticString = #filePath, line: UInt = #line
    ) throws {
        if !ipad {
            let rail = app.buttons["workspace.ide.files"]
            XCTAssertTrue(rail.waitForExistence(timeout: 10), file: file, line: line)
            rail.tap()
        }
        let menuButton = app.buttons["fileTree.row.menu." + oldName]
        XCTAssertTrue(menuButton.waitForExistence(timeout: 10),
                      "the file tree must expose the row menu for \(oldName)", file: file, line: line)
        menuButton.tap()
        let rename = app.menuItems["重命名"].firstMatch
        let renameButton = app.buttons["重命名"].firstMatch
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline, !rename.exists, !renameButton.exists {
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTAssertTrue(rename.exists || renameButton.exists, "the row menu must offer 重命名", file: file, line: line)
        (rename.exists ? rename : renameButton).tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "the rename alert must appear", file: file, line: line)
        let field = alert.textFields.firstMatch
        field.tap()
        field.press(forDuration: 1.2)
        let selectAll = app.menuItems["全选"].firstMatch
        if selectAll.waitForExistence(timeout: 3) { selectAll.tap() }
        field.typeText(newName)
        alert.buttons["确定"].tap()
        XCTAssertTrue(app.buttons["fileTree.row.menu." + newName].waitForExistence(timeout: 10),
                      "the tree must list \(newName) after the rename", file: file, line: line)
        if !ipad {
            // Dismiss the drawer so the editor and toolbar are reachable.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        }
    }

    /// Opens a fixture workspace file from the IDE file tree into the native
    /// editor, replacing any active buffer selection.
    private func openFixtureFileInIDE(
        _ app: XCUIApplication, ipad: Bool, name: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        if !ipad {
            let rail = app.buttons["workspace.ide.files"]
            XCTAssertTrue(rail.waitForExistence(timeout: 10), file: file, line: line)
            rail.tap()
        }
        let row = app.buttons["fileTree.row." + name]
        XCTAssertTrue(row.waitForExistence(timeout: 10),
                      "the file tree must list \(name)", file: file, line: line)
        row.tap()
        if !ipad {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        }
        XCTAssertTrue(app.textViews["workspace.ide.nativeEditor"].waitForExistence(timeout: 30),
                      "\(name) must open in the native editor", file: file, line: line)
    }

    /// The Git sidebar stays usable at the workbench's narrow split width:
    /// fetch/pull/push render as one row of equal icon buttons (never
    /// single-character columns), each keeping a >=44pt target inside the
    /// pane, and the branch/commit controls keep theirs too. The shared
    /// fixture workspace starts as a plain folder, so the product's own
    /// initialize action turns it into the repository this test inspects.
    func testGitSidebarCompactSyncRow() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let ipad = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]?.hasPrefix("iPad") == true || UIDevice.current.userInterfaceIdiom == .pad
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-ide-fixture"]
        if ipad { app.launchArguments.append("-ui-testing-ipad") }
        XCUIDevice.shared.orientation = ipad ? .landscapeLeft : .portrait
        app.launch()
        defer { app.terminate() }
        try openWorkbench(app, ipad: ipad)
        app.buttons["workspace.ide.sourceControl"].tap()
        let sidebar = app.descendants(matching: .any).matching(identifier: "workspace.ide.sidebar").firstMatch
        XCTAssertTrue(sidebar.waitForExistence(timeout: 10), "the source-control sidebar must open")
        // Only a repository exposes the sync row; the not-a-repository state
        // is initialized through the product button, never a test hook.
        let initialize = app.buttons["sourceControl.initialize"]
        if initialize.waitForExistence(timeout: 8) {
            app.buttons["workspace.ide.sidebar.refresh"].tap()
            let clone = app.buttons["sourceControl.clone.open"]
            XCTAssertFalse(app.alerts["源码管理错误"].exists, "a plain folder is a normal source-control state")
            XCTAssertTrue(initialize.isHittable)
            XCTAssertTrue(clone.isHittable)
            XCTAssertGreaterThanOrEqual(initialize.frame.height, 44)
            XCTAssertGreaterThanOrEqual(clone.frame.height, 44)
            XCTAssertEqual(initialize.frame.width, clone.frame.width, accuracy: 1)
            XCTAssertEqual(initialize.frame.midY, clone.frame.midY, accuracy: 1)
            capture("ide-git-before-initialize")
            clone.tap()
            XCTAssertTrue(app.textFields["sourceControl.clone.address"].waitForExistence(timeout: 10))
            app.navigationBars["克隆仓库"].buttons["取消"].tap()
            initialize.tap()
        }
        XCTAssertTrue(
            app.buttons["sourceControl.sync.fetch"].waitForExistence(timeout: 30),
            "the source-control sidebar must expose its sync actions"
        )
        for (identifier, label) in [
            ("sourceControl.sync.fetch", "抓取"),
            ("sourceControl.sync.pull", "拉取"),
            ("sourceControl.sync.push", "推送"),
            ("sourceControl.sync.pullMerge", "拉取并合并"),
        ] {
            let control = app.buttons[identifier]
            XCTAssertTrue(control.exists, "\(identifier) must exist")
            XCTAssertTrue(control.label.contains(label), "\(identifier) must carry its action name")
            XCTAssertGreaterThanOrEqual(control.frame.height, 44, "\(identifier) must keep a 44pt touch target")
            XCTAssertGreaterThanOrEqual(control.frame.width, 44, "\(identifier) must keep a 44pt touch target")
            XCTAssertGreaterThan(
                control.frame.width, control.frame.height,
                "\(identifier) must not wrap back into a vertical character column"
            )
            XCTAssertLessThanOrEqual(
                control.frame.maxX, sidebar.frame.maxX + 1,
                "\(identifier) must stay inside the Git pane"
            )
        }
        let branch = app.buttons["sourceControl.branch.open"]
        XCTAssertTrue(branch.exists, "the branch row must stay reachable")
        XCTAssertGreaterThanOrEqual(branch.frame.height, 44, "the branch row must keep a 44pt target")
        let stageAll = app.buttons["sourceControl.commit.stageAll"]
        let submit = app.buttons["sourceControl.commit.submit"]
        XCTAssertGreaterThanOrEqual(stageAll.frame.height, 44)
        XCTAssertGreaterThanOrEqual(submit.frame.height, 44)
        XCTAssertEqual(stageAll.frame.width, submit.frame.width, accuracy: 1)
        let fetch = app.buttons["sourceControl.sync.fetch"].frame
        let pull = app.buttons["sourceControl.sync.pull"].frame
        let push = app.buttons["sourceControl.sync.push"].frame
        let merge = app.buttons["sourceControl.sync.pullMerge"].frame
        XCTAssertEqual(stageAll.frame.minX, fetch.minX, accuracy: 1)
        XCTAssertEqual(submit.frame.minX, pull.minX, accuracy: 1)
        XCTAssertEqual(fetch.midY, pull.midY, accuracy: 1)
        XCTAssertEqual(push.midY, merge.midY, accuracy: 1)
        XCTAssertGreaterThanOrEqual(push.minY, fetch.maxY - 1)
        XCTAssertEqual(fetch.minX, push.minX, accuracy: 1)
        XCTAssertEqual(pull.minX, merge.minX, accuracy: 1)
        XCTAssertTrue(
            app.descendants(matching: .any).matching(identifier: "sourceControl.commit.message").firstMatch.exists,
            "the multiline commit field must remain reachable"
        )
        capture("ide-git-sidebar-compact-sync-row")
        // The fixture has no remote, so each sync action must surface a local
        // error. A real tap verifies hit testing inside the compact List row;
        // `isHittable` alone reports false for visible sibling buttons on SDK27.
        for identifier in ["sourceControl.sync.fetch", "sourceControl.sync.pull", "sourceControl.sync.push"] {
            app.buttons[identifier].tap()
            let error = app.alerts["源码管理错误"]
            XCTAssertTrue(error.waitForExistence(timeout: 10), "\(identifier) must respond to a tap")
            error.buttons["好"].tap()
        }
    }

    func testEngineeringDrawingInlineAndFullScreen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let ipad = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]?.hasPrefix("iPad") == true || UIDevice.current.userInterfaceIdiom == .pad
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-engineering-fixture"]
        if ipad { app.launchArguments.append("-ui-testing-ipad") }
        XCUIDevice.shared.orientation = ipad ? .landscapeLeft : .portrait
        app.launch()
        defer { app.terminate() }
        try openFile(app, ipad: ipad, name: "工程图验收.dxf")
        let rendered = app.webViews.staticTexts.matching(NSPredicate(format: "label == %@", "二维图纸")).firstMatch
        XCTAssertTrue(rendered.waitForExistence(timeout: 60))
        capture("engineering-dxf-inline")
        let full = app.buttons["file.preview.engineering.fullscreen"]
        XCTAssertTrue(full.waitForExistence(timeout: 10)); full.tap()
        XCTAssertTrue(rendered.waitForExistence(timeout: 60))
        let layers = app.webViews.buttons["图层"]
        XCTAssertTrue(layers.waitForExistence(timeout: 10)); layers.tap()
        XCTAssertTrue(app.webViews.staticTexts["Outline"].waitForExistence(timeout: 10))
        capture("engineering-dxf-fullscreen-layers")
        app.buttons["engineering.done"].tap()
        XCTAssertTrue(full.waitForExistence(timeout: 10))
    }

    func testDWGEditSaveAndColdReopen() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        let ipad = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"]?.hasPrefix("iPad") == true || UIDevice.current.userInterfaceIdiom == .pad
        app.launchArguments = ["-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN", "-ui-testing", "--ui-test-skip-onboarding", "--ui-test-batch-fixture", "--ui-test-engineering-fixture"]
        if ipad { app.launchArguments.append("-ui-testing-ipad") }
        XCUIDevice.shared.orientation = ipad ? .landscapeLeft : .portrait
        app.launch()
        defer { app.terminate() }
        try openFile(app, ipad: ipad, name: "可编辑图纸验收.dwg")
        let full = app.buttons["file.preview.engineering.fullscreen"]
        XCTAssertTrue(full.waitForExistence(timeout: 60)); full.tap()
        let edit = app.webViews.buttons["编辑"]
        XCTAssertTrue(edit.waitForExistence(timeout: 60)); edit.tap()
        let marker = "CAD-" + UUID().uuidString.prefix(8)
        // The numeric draw controls create a default text entity; its content
        // is then set through the entity properties so a unique marker can be
        // verified after the native save and cold reopen.
        let add = app.webViews.buttons["文字"]
        XCTAssertTrue(add.waitForExistence(timeout: 10)); add.tap()
        let dirty = app.webViews.staticTexts["有未保存的修改"]
        XCTAssertTrue(dirty.waitForExistence(timeout: 20))
        let selector = app.webViews.buttons["选择图元"]
        XCTAssertTrue(selector.waitForExistence(timeout: 10)); selector.tap()
        let textOption = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Text · "))
            .firstMatch
        XCTAssertTrue(textOption.waitForExistence(timeout: 10)); textOption.tap()
        let text = app.webViews.textFields["文字"]
        XCTAssertTrue(text.waitForExistence(timeout: 10)); text.tap(); text.typeText(String(marker))
        let setText = app.webViews.buttons["修改文字"]
        XCTAssertTrue(setText.waitForExistence(timeout: 10)); setText.tap()
        XCTAssertTrue(dirty.waitForExistence(timeout: 20))
        app.webViews.buttons["保存"].tap()
        XCTAssertTrue(app.webViews.staticTexts["已保存，原版已保留"].waitForExistence(timeout: 30))
        capture("engineering-dwg-native-saved")
        app.buttons["engineering.done"].tap()
        app.terminate(); app.launch()
        try openFile(app, ipad: ipad, name: "可编辑图纸验收.dwg")
        XCTAssertTrue(full.waitForExistence(timeout: 60)); full.tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 60))
        let review = app.webViews.buttons["图纸助手"]
        XCTAssertTrue(review.waitForExistence(timeout: 10)); review.tap()
        XCTAssertTrue(app.buttons["engineering.review.send"].waitForExistence(timeout: 20))
        // The evidence control is the DisclosureGroup label (a StaticText on
        // the current layout) and the review Form is lazy: scroll it into the
        // realized window before tapping.
        let evidenceToggle = app.staticTexts["engineering.review.evidence"]
        for _ in 0..<6 {
            if evidenceToggle.exists && evidenceToggle.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(evidenceToggle.waitForExistence(timeout: 10)); evidenceToggle.tap()
        let evidence = app.staticTexts["engineering.review.context"]
        XCTAssertTrue(evidence.waitForExistence(timeout: 10))
        XCTAssertTrue(evidence.label.contains(String(marker)), "Native cold readback must retain the saved text")
        // Captured native pixels + parsed geometry, without a paid model call.
        capture("engineering-dwg-native-review")
    }

    private func openFile(_ app: XCUIApplication, ipad: Bool, name: String) throws {
        if !ipad {
            let sidebar = app.buttons["phone.sidebar.open"]
            XCTAssertTrue(sidebar.waitForExistence(timeout: 15)); sidebar.tap()
        }
        let settings = app.buttons["sidebar.settings"]
        XCTAssertTrue(settings.waitForExistence(timeout: 15)); settings.tap()
        // Compact NavigationLink rows are buttons and virtualize below the
        // fold. The iPad sidebar uses text labels. Both are lazy lists: the
        // settings sections ahead of Files can push the row just past the
        // first realizable page (reproduced on an iPad mini in landscape), so
        // scroll the visible sidebar until the row exists and can be tapped.
        let files = ipad ? app.staticTexts["settings.section.files"].firstMatch : app.buttons["settings.section.files"]
        // Capture the on-screen point while the row is verified hittable: a
        // later `tap()` re-evaluates the query and can time out when the
        // runner's accessibility snapshot stalls (observed on CI while the
        // retry passed). A coordinate tap from the just-verified frame skips
        // the second query.
        var filesCenter: CGPoint?
        func verifiedFilesCenter() -> CGPoint? {
            let frame = files.frame
            let screen = app.windows.firstMatch.frame
            let center = CGPoint(x: frame.midX, y: frame.midY)
            guard frame.width > 0, frame.height > 0,
                  frame.origin.x.isFinite, frame.origin.y.isFinite,
                  screen.contains(center) else { return nil }
            return center
        }
        if ipad {
            // Swipe on a *visible* settings row: the sidebar behind the sheet
            // and the detail column are also collection views, so querying a
            // collection view by index is ambiguous.
            for _ in 0..<8 {
                if files.exists && files.isHittable {
                    filesCenter = verifiedFilesCenter()
                    break
                }
                let anchor = app.staticTexts
                    .matching(NSPredicate(format: "identifier BEGINSWITH %@", "settings.section."))
                    .allElementsBoundByIndex.first { $0.isHittable }
                if let anchor { anchor.swipeUp() } else { app.swipeUp() }
            }
        } else {
            let sections = app.collectionViews["settings.sections"]
            XCTAssertTrue(sections.waitForExistence(timeout: 10))
            for _ in 0..<6 {
                if files.exists && files.isHittable {
                    filesCenter = verifiedFilesCenter()
                    break
                }
                sections.swipeUp()
            }
        }
        XCTAssertTrue(files.waitForExistence(timeout: 30))
        if let filesCenter {
            let screen = app.windows.firstMatch.frame
            app.windows.firstMatch.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: filesCenter.x - screen.minX, dy: filesCenter.y - screen.minY))
                .tap()
        } else {
            files.tap()
        }
        let manage = app.buttons["settings.files.manage"]
        XCTAssertTrue(manage.waitForExistence(timeout: 10)); manage.tap()
        let workspace = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND label CONTAINS %@", "files.workspace.", "批量选择测试"
        )).firstMatch
        if !workspace.exists {
            let search = app.searchFields["搜索工作区或聊天"]
            XCTAssertTrue(search.waitForExistence(timeout: 10))
            search.tap()
            search.typeText("批量选择测试\n")
        }
        XCTAssertTrue(workspace.waitForExistence(timeout: 30)); workspace.tap()
        // Retain the actual listing state before the file query: on loaded
        // runners AX snapshots of a restored heavy editor can stall answers.
        capture("ide-files-before-open")
        let file = app.staticTexts[name].firstMatch
        XCTAssertTrue(file.waitForExistence(timeout: 30)); file.tap()
    }

    private func openWorkbench(
        _ app: XCUIApplication,
        ipad: Bool,
        expectedSavedText: String? = nil
    ) throws {
        try openFile(app, ipad: ipad, name: "IDE验收.txt")
        if let expectedSavedText {
            // Read through Floe's independent native preview after a cold
            // launch, which renders the committed bytes.
            let savedText = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", expectedSavedText)).firstMatch
            XCTAssertTrue(savedText.waitForExistence(timeout: 30))
            capture("ide-native-disk-readback")
        }
        let expand = app.buttons["file.preview.openIDE"]
        XCTAssertTrue(expand.waitForExistence(timeout: 10)); expand.tap()
        // Text editing is native-only: the editor view is the readiness probe
        // (the buffer load finishes before the first keystroke assertions).
        XCTAssertTrue(
            app.textViews["workspace.ide.nativeEditor"].waitForExistence(timeout: 30),
            "the native editor must be the only text editor for a verified text file"
        )
        XCTAssertFalse(app.webViews.firstMatch.exists, "no Web text workbench may be mounted")
        capture("ide-native-workbench")
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// Overflowed toolbar actions surface as menu items on current OS
    /// releases and as plain buttons on others; poll both renderings until
    /// one appears so the menu's presentation animation cannot race us.
    private func overflowedAction(_ app: XCUIApplication, label: String, timeout: TimeInterval = 5) -> XCUIElement {
        let item = app.menuItems[label].firstMatch
        let button = app.buttons[label].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if item.exists { return item }
            if button.exists { return button }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return item
    }

    /// Asserts one toolbar action is reachable and enabled through either the
    /// bar itself or the compact overflow menu, and leaves the menu dismissed
    /// so the next probe starts from the normal workbench.
    private func assertToolbarAction(
        _ app: XCUIApplication,
        identifier: String,
        overflowLabel: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let direct = app.buttons[identifier]
        if direct.waitForExistence(timeout: 5), direct.isHittable {
            XCTAssertTrue(direct.isEnabled, "\(identifier) must stay enabled", file: file, line: line)
            return
        }
        let overflow = app.buttons["OverflowBarButtonItem"]
        XCTAssertTrue(
            overflow.waitForExistence(timeout: 5),
            "neither the toolbar nor the overflow menu renders \(identifier)",
            file: file, line: line
        )
        overflow.tap()
        // The app is forced to zh-Hans above; overflow menu items carry only
        // their localized labels, not the button identifiers.
        let item = overflowedAction(app, label: overflowLabel, timeout: 10)
        XCTAssertTrue(item.exists && item.isEnabled, "\(identifier) must stay enabled", file: file, line: line)
        capture("ide-web-fallback-overflow-\(identifier)")
        // Dismiss the menu through its own dismissal layer; the tap must not
        // reach the editor. The dismissal assertion is scoped to the presented
        // menu itself: `app.buttons[overflowLabel]` can also match a toolbar
        // button that survives the probe (and a slow snapshot must not fail
        // the reachability assertion above).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.05, dy: 0.4)).tap()
        XCTAssertTrue(overflowMenuClosed(app, timeout: 10), "the overflow menu must close", file: file, line: line)
    }

    /// True once the presented overflow menu is gone. Scoped to the menu
    /// container's `menuItems` so a toolbar button that happens to share the
    /// item's localized label can never keep this check open.
    private func overflowMenuClosed(_ app: XCUIApplication, timeout: TimeInterval) -> Bool {
        let menu = app.menuItems.firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !menu.exists { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        return !menu.exists
    }

    /// Verifies the terminal lives in the persistent left activity rail and
    /// drives the collapsible bottom panel: the rail control is enabled,
    /// tapping it reveals the panel, and the panel's collapse button hides
    /// it without recreating the session. Runs on iPad and iPhone.
    private func assertTerminalRailAndPanel(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let rail = app.buttons["workspace.ide.terminal"]
        XCTAssertTrue(rail.waitForExistence(timeout: 10), "the activity rail must expose a terminal control", file: file, line: line)
        XCTAssertTrue(rail.isEnabled, "the terminal rail control must stay enabled", file: file, line: line)
        // The panel may surface as a container of any element type; query the
        // whole tree rather than only `otherElements`.
        let panel = app.descendants(matching: .any).matching(identifier: "workspace.ide.terminalPanel").firstMatch
        if !panel.exists { rail.tap() }
        XCTAssertTrue(panel.waitForExistence(timeout: 10), "tapping the rail must open the terminal panel", file: file, line: line)
        capture("ide-terminal-panel")
        let expand = app.buttons["terminal.fullscreen"]
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        expand.tap()
        let close = app.buttons["terminal.fullscreen.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        capture("ide-terminal-fullscreen")
        close.tap()
        XCTAssertTrue(panel.waitForExistence(timeout: 10))
        let collapse = app.buttons["workspace.ide.panel.close"]
        XCTAssertTrue(collapse.waitForExistence(timeout: 5), "the panel must offer a collapse control", file: file, line: line)
        collapse.tap()
        XCTAssertTrue(
            elementGone(panel, timeout: 10),
            "the panel collapse control must hide the panel", file: file, line: line
        )
    }

    /// Polls until the element leaves the hierarchy (the panel collapse
    /// animation makes a plain expectation racy).
    private func elementGone(_ element: XCUIElement, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !element.exists { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        return !element.exists
    }
}
