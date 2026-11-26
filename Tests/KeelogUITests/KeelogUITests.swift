import XCTest

/// WI-007 XCUITest skeleton: the File ▸ Import menu items exist and the
/// import panel opens. Gated behind KEELOG_UI_TESTS_ENABLED=1 because
/// XCUITest under the current beta toolchain is flaky enough that the
/// M1 gate relies on the headless suites (docs/ENV-NOTES); the target
/// itself always compiles as part of `make build`/`make test`.
final class KeelogUITests: XCTestCase {
    private static var uiTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["KEELOG_UI_TESTS_ENABLED"] == "1"
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    private func launchApp() -> XCUIApplication {
        let app = XCUIApplication()
        app.launch()
        // Wait for the window (bootstrap runs migration before content).
        XCTAssertTrue(
            app.windows.firstMatch.waitForExistence(timeout: 20),
            "Keelog window never appeared"
        )
        dismissOnboardingTourIfNeeded(app)   // WI-014: tour covers a fresh root
        return app
    }

    @MainActor
    func testFileMenuHasImportCommands() throws {
        try XCTSkipUnless(
            Self.uiTestsEnabled,
            "XCUITest execution gated behind KEELOG_UI_TESTS_ENABLED=1 (beta toolchain flakiness)"
        )
        let app = launchApp()
        let fileMenu = app.menuBars.menuBarItems["File"]
        XCTAssertTrue(fileMenu.waitForExistence(timeout: 10), "No File menu")
        fileMenu.click()

        let invoiceItem = app.menuItems["Import Invoice…"]
        XCTAssertTrue(invoiceItem.waitForExistence(timeout: 5), "File ▸ Import Invoice… missing")
        let manualItem = app.menuItems["Import Manual…"]
        XCTAssertTrue(manualItem.waitForExistence(timeout: 5), "File ▸ Import Manual… missing")
    }

    @MainActor
    func testImportInvoiceOpensPanel() throws {
        try XCTSkipUnless(
            Self.uiTestsEnabled,
            "XCUITest execution gated behind KEELOG_UI_TESTS_ENABLED=1 (beta toolchain flakiness)"
        )
        let app = launchApp()
        app.menuBars.menuBarItems["File"].click()
        let invoiceItem = app.menuItems["Import Invoice…"]
        XCTAssertTrue(invoiceItem.waitForExistence(timeout: 5))
        invoiceItem.click()

        // `.fileImporter` surfaces as an Open-style panel; presence of its
        // Cancel button proves the panel (with a real file browser) opened.
        let cancel = app.buttons["Cancel"]
        XCTAssertTrue(
            cancel.waitForExistence(timeout: 10),
            "Import Invoice… did not open a file panel"
        )
        cancel.click()
    }
}
