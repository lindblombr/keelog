import XCTest

/// Shared UI-test plumbing (WI-014). The first-run tour (welcome → boat →
/// nudge) covers the window on a fresh data root, so every older gated
/// UI test — whose flows assume a bare window — calls this right after
/// launch. On a root where the tour was already completed, it no-ops.
extension XCTestCase {
    @MainActor
    func dismissOnboardingTourIfNeeded(_ app: XCUIApplication) {
        let welcome = app.descendants(matching: .any)["onboarding-welcome"].firstMatch
        guard welcome.waitForExistence(timeout: 8) else { return }
        let skip = app.buttons["onboarding-skip"].firstMatch
        if skip.waitForExistence(timeout: 3) {
            skip.click()
        }
        // The tour sheet must be gone before any pane is reachable.
        XCTAssertTrue(
            !welcome.waitForExistence(timeout: 5),
            "The welcome tour refused to be skipped"
        )
    }
}
