import XCTest

/// WI-014 XCUITest: the first-run experience end-to-end in the real UI.
/// Gated like every other UI test here (KEELOG_UI_TESTS_ENABLED=1); the
/// target always compiles with `make build`. On this machine the runner
/// cannot initialize while the GUI session is locked (LocalAuthentication
/// -4 at runner init — see docs/ENV-NOTES), so the AC evidence for the
/// step counts comes from the hosted walkthrough tests; this file is the
/// gated proof that the real screens render and respond.
final class OnboardingSettingsUITests: XCTestCase {
    private static var uiTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["KEELOG_UI_TESTS_ENABLED"] == "1"
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    /// Full card flow: fresh install → tour (welcome → boat → nudge) →
    /// File menu carries Export/Import Vessel Data… → Settings ▸ AI
    /// helper renders and the Test button answers (✗ paragraph here —
    /// no helper is configured on a fresh root, which is the honest
    /// render proof).
    @MainActor
    func testFreshInstallTourToFileCommandsToSettingsTest() throws {
        try XCTSkipUnless(
            Self.uiTestsEnabled,
            "XCUITest execution gated behind KEELOG_UI_TESTS_ENABLED=1 (beta toolchain flakiness)"
        )
        let dataRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-ui-onboarding-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dataRoot, withIntermediateDirectories: true)

        let app = XCUIApplication()
        app.launchEnvironment = [
            "KEELOG_DATA_ROOT": dataRoot.path,
            "KEELOG_INMEMORY_SECRETS": "1",
        ]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))

        // 1 — Welcome renders on a fresh install; Begin moves to the boat step.
        let welcome = app.descendants(matching: .any)["onboarding-welcome"].firstMatch
        XCTAssertTrue(welcome.waitForExistence(timeout: 15), "No first-run welcome on a fresh root")
        app.buttons["onboarding-begin"].click()

        // 2 — "Tell us about your boat": name → create → drop nudge.
        let boatPane = app.descendants(matching: .any)["onboarding-boat"].firstMatch
        XCTAssertTrue(boatPane.waitForExistence(timeout: 10), "Boat step never appeared")
        let nameField = app.textFields["onboarding-boat-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.click()
        nameField.typeText("Windward")
        app.buttons["onboarding-boat-create"].click()
        let nudge = app.descendants(matching: .any)["onboarding-nudge"].firstMatch
        XCTAssertTrue(nudge.waitForExistence(timeout: 10), "Drop nudge never appeared")
        app.buttons["onboarding-done"].click()

        // 3 — File menu carries the interchange commands (WI-010 deferral).
        app.menuBars.menuBarItems["File"].click()
        let exportItem = app.menuItems["Export Vessel Data…"]
        XCTAssertTrue(exportItem.waitForExistence(timeout: 5), "File ▸ Export Vessel Data… missing")
        let importItem = app.menuItems["Import Vessel Data…"]
        XCTAssertTrue(importItem.exists, "File ▸ Import Vessel Data… missing")
        app.typeKey(.escape, modifierFlags: [])

        // 4 — Settings ▸ AI helper renders; Test answers honestly on a
        // fresh root (no helper picked → ✗ paragraph, not a crash).
        app.descendants(matching: .any)["nav-settings"].firstMatch.click()
        let testButton = app.buttons["ai-helper-test-button"]
        XCTAssertTrue(testButton.waitForExistence(timeout: 15), "AI helper Test button never rendered")
        testButton.click()
        let failure = app.descendants(matching: .any)["ai-helper-failure"].firstMatch
        XCTAssertTrue(failure.waitForExistence(timeout: 10), "Test button produced no ✗ paragraph")
    }
}
