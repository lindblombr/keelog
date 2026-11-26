import XCTest

/// WI-001 UI-test skeleton. Execution is intentionally skipped: XCUITest
/// execution under the Xcode 27.0 beta is flaky on this host, and the
/// environment brief for WI-001 marks a skipping placeholder acceptable —
/// the deliverable here is that the target compiles and is wired into the
/// Keelog scheme's test action. The real intake/drop UI tests arrive with
/// WI-007+; enable and extend this then.
final class KeelogUITests: XCTestCase {
    func testPlaceholderWindow() throws {
        throw XCTSkip(
            "XCUITest execution flaky under Xcode 27 beta (WI-001 brief). "
            + "Skeleton kept; wire real launch checks with WI-007."
        )
    }
}
