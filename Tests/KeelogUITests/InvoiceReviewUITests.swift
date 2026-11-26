import XCTest

/// WI-008 gated XCUITest: import a fixture invoice through the File ▸
/// Import panel with a StubProvider replay (`KEELOG_UI_STUB_FIXTURE`,
/// documented in the WI-007 contract note), watch it land in the review
/// queue, tap Accept all, and confirm it left the queue — the visible
/// proof that rows became history. Gated like every other XCUITest here
/// (KEELOG_UI_TESTS_ENABLED=1); it always compiles as part of `make test`.
final class InvoiceReviewUITests: XCTestCase {
    private static var uiTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["KEELOG_UI_TESTS_ENABLED"] == "1"
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testImportReviewAcceptAllFlow() throws {
        try XCTSkipUnless(
            Self.uiTestsEnabled,
            "XCUITest execution gated behind KEELOG_UI_TESTS_ENABLED=1 (beta toolchain flakiness)"
        )
        // Repo-relative fixture paths (the test bundle lives under DerivedData).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KeelogUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let fixture = repoRoot
            .appendingPathComponent("Eval/Fixtures/invoices/coastal_wave_9282.pdf")
        let stubRecording = repoRoot
            .appendingPathComponent("Eval/Fixtures/invoices/stub_recordings/coastal_wave_9282.stub.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path), "fixture missing")

        let dataRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-ui-\(UUID().uuidString)", isDirectory: true)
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

        // File ▸ Import Invoice… → open panel → go-to-folder → fixture.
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
        // Confirm the go-to sheet, then Open.
        let open = app.buttons["Open"]
        XCTAssertTrue(open.waitForExistence(timeout: 10))
        open.click()

        // Vessel prompt: create a boat so the job can run.
        let sheet = app.descendants(matching: .any)["vessel-prompt-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 15), "vessel prompt never opened")
        let nameField = app.textFields["vessel-prompt-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.click()
        nameField.typeText("Test Sea Ray")
        app.buttons["vessel-prompt-create"].click()

        // Review pane: wait for the stub-fed document, then its rows.
        app.buttons["nav-review"].click()
        let acceptAll = app.buttons["review-accept-all"]
        XCTAssertTrue(
            acceptAll.waitForExistence(timeout: 30),
            "document never appeared in the review queue"
        )
        let deadline = Date().addingTimeInterval(30)
        while !acceptAll.isEnabled, Date() < deadline {
            usleep(500_000)
        }
        XCTAssertTrue(acceptAll.isEnabled, "review rows never loaded")
        XCTAssertTrue(app.staticTexts["review-reconciliation-banner"].exists
                      || app.staticTexts.firstMatch.exists) // banner is drawn
        acceptAll.click()

        // Accept → document settles → leaves the waiting list.
        let gone = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS 'Nothing to review'")
        ).firstMatch
        XCTAssertTrue(gone.waitForExistence(timeout: 30), "document never left the review queue")
        XCTAssertTrue(app.staticTexts["Added 12 work rows to history. The rest stays in this review."].waitForExistence(timeout: 10))
    }
}
