import XCTest

/// WI-011 gated XCUITest: open History, log work by hand from the
/// “+ Add work done” sheet (the FR-4 trust feature — no invoice needed),
/// apply a system filter, and confirm the table follows the filter.
/// Gated like every other XCUITest here (KEELOG_UI_TESTS_ENABLED=1);
/// it always compiles as part of `make test`.
final class HistoryUITests: XCTestCase {
    private static var uiTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["KEELOG_UI_TESTS_ENABLED"] == "1"
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testManualWorkFilterAndHistoryFlow() throws {
        try XCTSkipUnless(
            Self.uiTestsEnabled,
            "XCUITest execution gated behind KEELOG_UI_TESTS_ENABLED=1 (beta toolchain flakiness)"
        )
        // A vessel has to exist; the invoice-import path is the UI's only
        // creation flow today (same preamble as the WI-008 review test).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixture = repoRoot
            .appendingPathComponent("Eval/Fixtures/invoices/coastal_wave_9282.pdf")
        let stubRecording = repoRoot
            .appendingPathComponent("Eval/Fixtures/invoices/stub_recordings/coastal_wave_9282.stub.json")

        let dataRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-ui-history-\(UUID().uuidString)", isDirectory: true)
        let staged = dataRoot.appendingPathComponent(fixture.lastPathComponent)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: fixture, to: staged)

        let app = XCUIApplication()
        app.launchEnvironment = [
            "KEELOG_DATA_ROOT": dataRoot.path,
            "KEELOG_INMEMORY_SECRETS": "1",
            "KEELOG_UI_STUB_FIXTURE": stubRecording.path,
        ]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
        dismissOnboardingTourIfNeeded(app)   // WI-014: tour covers a fresh root

        // File ▸ Import Invoice… → go-to-folder → fixture → create a boat.
        app.menuBars.menuBarItems["File"].click()
        let invoiceItem = app.menuItems["Import Invoice…"]
        XCTAssertTrue(invoiceItem.waitForExistence(timeout: 5))
        invoiceItem.click()
        XCTAssertTrue(app.buttons["Cancel"].waitForExistence(timeout: 10), "no file panel")
        app.typeKey("g", modifierFlags: [.command, .shift])
        let goField = app.textFields.firstMatch
        XCTAssertTrue(goField.waitForExistence(timeout: 5))
        goField.click()
        goField.typeText(staged.path)
        app.typeKey(.return, modifierFlags: [])
        let open = app.buttons["Open"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.click()

        let nameField = app.textFields["vessel-prompt-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 15), "vessel prompt never opened")
        nameField.click()
        nameField.typeText("Test Sea Ray")
        app.buttons["vessel-prompt-create"].click()

        // History tab: fresh boat, nothing counted yet.
        app.buttons["nav-history"].click()
        XCTAssertTrue(app.descendants(matching: .any)["history-view"]
            .waitForExistence(timeout: 10), "history view never appeared")
        XCTAssertTrue(app.descendants(matching: .any)["history-empty-no-rows"]
            .waitForExistence(timeout: 10), "expected the plain-language empty state")
        XCTAssertTrue(app.staticTexts["0 jobs logged"].waitForExistence(timeout: 5))

        // “+ Add work done”: port engine, description, cost → save.
        app.buttons["history-add-work"].click()
        XCTAssertTrue(app.descendants(matching: .any)["add-work-sheet"]
            .waitForExistence(timeout: 5))
        app.popUpButtons["history-add-system"].click()
        selectMenuItem(app, titled: "Port engine")
        let desc = app.textFields["history-add-description"]
        XCTAssertTrue(desc.waitForExistence(timeout: 5))
        desc.click()
        desc.typeText("Impeller swap")
        let lineCost = app.textFields["history-add-linecost"]
        lineCost.click()
        lineCost.typeText("120")
        app.buttons["history-add-save"].click()

        // Immediate appearance + source badge + header stats move at once.
        XCTAssertTrue(app.staticTexts["Impeller swap"].waitForExistence(timeout: 10),
                      "manual row never appeared in the table")
        XCTAssertTrue(app.staticTexts["You added this"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["1 job logged"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["$120.00 in maintenance"].waitForExistence(timeout: 5))

        // A second row on the starboard engine, for the filter to exclude.
        app.buttons["history-add-work"].click()
        XCTAssertTrue(app.descendants(matching: .any)["add-work-sheet"]
            .waitForExistence(timeout: 5))
        app.popUpButtons["history-add-system"].click()
        selectMenuItem(app, titled: "Starboard engine")
        let desc2 = app.textFields["history-add-description"]
        desc2.click()
        desc2.typeText("Belt change")
        app.buttons["history-add-save"].click()
        XCTAssertTrue(app.staticTexts["Belt change"].waitForExistence(timeout: 10))

        // System filter: Port only.
        app.buttons["history-filter-systems"].click()
        selectMenuItem(app, titled: "Port engine")
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.staticTexts["Impeller swap"].waitForExistence(timeout: 5))
        let belt = app.staticTexts["Belt change"]
        let deadline = Date().addingTimeInterval(5)
        while belt.exists, Date() < deadline { usleep(250_000) }
        XCTAssertFalse(belt.exists, "starboard row survived the port-engine filter")
        XCTAssertTrue(app.staticTexts["Showing 1 of 2"].waitForExistence(timeout: 5)
                      || app.staticTexts["1 job logged"].exists)

        // Clear filters brings the starboard row back.
        app.buttons["history-clear-filters"].click()
        XCTAssertTrue(app.staticTexts["Belt change"].waitForExistence(timeout: 10))
    }

    /// Menu items surface differently across SwiftUI menu styles; try the
    /// usual suspects in order so the test doesn't hinge on which one wins.
    @MainActor
    private func selectMenuItem(_ app: XCUIApplication, titled title: String) {
        let candidates: [XCUIElement] = [
            app.menuItems[title],
            app.buttons[title],
            app.staticTexts[title],
            app.cells[title],
        ]
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            for candidate in candidates where candidate.waitForExistence(timeout: 1) {
                candidate.click()
                return
            }
        }
        XCTFail("menu item “\(title)” never became clickable")
    }
}
