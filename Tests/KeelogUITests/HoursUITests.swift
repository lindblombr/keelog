import XCTest

/// WI-009 gated XCUITest: with an extracted proposal waiting (stubbed
/// invoice read), open Hours, Confirm one reading, then add a manual
/// reading from the "+ Add reading" sheet and watch the table follow.
/// Gated like every other XCUITest here (KEELOG_UI_TESTS_ENABLED=1);
/// it always compiles as part of `make test`.
final class HoursUITests: XCTestCase {
    private static var uiTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["KEELOG_UI_TESTS_ENABLED"] == "1"
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testConfirmProposalAndAddReadingFlow() throws {
        try XCTSkipUnless(
            Self.uiTestsEnabled,
            "XCUITest execution gated behind KEELOG_UI_TESTS_ENABLED=1 (beta toolchain flakiness)"
        )
        // Same preamble as the WI-008/WI-011 tests: the stubbed invoice
        // import is the UI's only boat-creation flow today. The stub's
        // PORT ENGINE / GENSET meters become the unconfirmed proposals
        // this test confirms (WI-008 contract note).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let fixture = repoRoot
            .appendingPathComponent("Eval/Fixtures/invoices/coastal_wave_9282.pdf")
        let stubRecording = repoRoot
            .appendingPathComponent("Eval/Fixtures/invoices/stub_recordings/coastal_wave_9282.stub.json")

        let dataRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-ui-hours-\(UUID().uuidString)", isDirectory: true)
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

        // File ▸ Import Invoice… → go-to-folder → fixture.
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

        // Create the boat WITH the engine quick-adds, so the stub's
        // PORT ENGINE / GENSET meters resolve to real systems.
        let nameField = app.textFields["vessel-prompt-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 15), "vessel prompt never opened")
        nameField.click()
        nameField.typeText("Test Sea Ray")
        app.buttons["engine-chip-port"].click()
        app.buttons["engine-chip-genset"].click()
        app.buttons["vessel-prompt-create"].click()

        // Hours tab: the extracted proposals must surface once the stub
        // job lands (jobs run off the main actor — poll, don't sleep).
        app.buttons["nav-hours"].click()
        XCTAssertTrue(app.descendants(matching: .any)["hours-view"]
            .waitForExistence(timeout: 10), "hours view never appeared")
        let proposal = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "hours-proposal-")).firstMatch
        XCTAssertTrue(proposal.waitForExistence(timeout: 30),
                      "extracted proposals never appeared in the Hours view")
        // …and the proposals strip itself (amber, nothing counts yet).
        XCTAssertTrue(app.descendants(matching: .any)["hours-proposals"].exists)

        // Confirm the waiting readings one by one.
        let confirmButtons = app.buttons.matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier NOT CONTAINS %@",
            "hours-confirm-", "group"
        ))
        XCTAssertGreaterThanOrEqual(confirmButtons.count, 2, "expected two extracted proposals")
        confirmButtons.firstMatch.click()
        XCTAssertTrue(confirmButtons.firstMatch.waitForExistence(timeout: 5))
        confirmButtons.firstMatch.click()

        // Both confirmed readings join the table; nothing is left waiting.
        XCTAssertTrue(app.staticTexts["412.3 h"].waitForExistence(timeout: 10),
                      "confirmed port reading never joined the table")
        XCTAssertTrue(app.staticTexts["431.7 h"].waitForExistence(timeout: 10),
                      "confirmed genset reading never joined the table")
        XCTAssertEqual(
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "identifier BEGINSWITH %@", "hours-proposal-"))
                .count,
            0, "confirming everything should empty the proposals strip"
        )

        // "+ Add reading": a manual 450.0 h on the port engine (higher
        // than the 412.3 just confirmed ⇒ saves straight through).
        app.buttons["hours-add-reading"].click()
        XCTAssertTrue(app.descendants(matching: .any)["add-hour-sheet"]
            .waitForExistence(timeout: 5))
        app.popUpButtons["hours-add-system"].click()
        selectMenuItem(app, titled: "Port engine")
        let hoursField = app.textFields["hours-add-hours"]
        XCTAssertTrue(hoursField.waitForExistence(timeout: 5))
        hoursField.click()
        hoursField.typeText("450")
        app.buttons["hours-add-save"].click()
        XCTAssertTrue(app.staticTexts["450 h"].waitForExistence(timeout: 10),
                      "manual reading never appeared in the table")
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
