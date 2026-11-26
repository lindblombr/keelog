import XCTest

/// WI-012b gated XCUITest: import a fixture manual (File ▸ Import
/// Manual…) with a StubProvider replay pointed at the MANUAL recording
/// (`KEELOG_UI_STUB_FIXTURE`), take the post-import Learn offer, watch
/// the page progress render in the Manuals row ("…/40 pages"), then
/// open the maintenance queue and accept exactly one drafted item —
/// the visible proof of the whole App surface. Gated like every other
/// XCUITest here (KEELOG_UI_TESTS_ENABLED=1); always compiles.
final class ManualLearnUITests: XCTestCase {
    private static var uiTestsEnabled: Bool {
        ProcessInfo.processInfo.environment["KEELOG_UI_TESTS_ENABLED"] == "1"
    }

    override func setUp() {
        super.setUp()
        continueAfterFailure = false
    }

    @MainActor
    func testLearnManualThenAcceptOneDraft() throws {
        try XCTSkipUnless(
            Self.uiTestsEnabled,
            "XCUITest execution gated behind KEELOG_UI_TESTS_ENABLED=1 (beta toolchain flakiness)"
        )
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // KeelogUITests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let fixture = repoRoot
            .appendingPathComponent("Eval/Fixtures/manuals/sea_ray_280_manual.pdf")
        let stubRecording = repoRoot
            .appendingPathComponent("Eval/Fixtures/manuals/stub_recordings/sea_ray_280_manual.stub.json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.path), "fixture missing")

        let dataRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("keelog-ui-manual-\(UUID().uuidString)", isDirectory: true)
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

        // File ▸ Import Manual… → go-to-folder → staged PDF.
        app.menuBars.menuBarItems["File"].click()
        let manualItem = app.menuItems["Import Manual…"]
        XCTAssertTrue(manualItem.waitForExistence(timeout: 5))
        manualItem.click()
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

        // Vessel prompt: create a boat so the manual has an owner.
        let sheet = app.descendants(matching: .any)["vessel-prompt-sheet"]
        XCTAssertTrue(sheet.waitForExistence(timeout: 15), "vessel prompt never opened")
        let nameField = app.textFields["vessel-prompt-name"]
        XCTAssertTrue(nameField.waitForExistence(timeout: 5))
        nameField.click()
        nameField.typeText("Test Sea Ray")
        app.buttons["vessel-prompt-create"].click()

        // Manuals pane: the cost chip (offline page count) renders, and
        // either the Learn offer sheet pops or the row's Learn button
        // starts the run.
        app.buttons["nav-manuals"].click()
        let costChips = app.staticTexts.matching(
            NSPredicate(format: "identifier BEGINSWITH 'manual-cost-chip-'")
        )
        XCTAssertTrue(costChips.firstMatch.waitForExistence(timeout: 15), "manual row never listed")
        XCTAssertTrue(
            costChips.firstMatch.label.contains("40"),
            "cost chip should cite the 40 pages: \(costChips.firstMatch.label)"
        )

        let offer = app.descendants(matching: .any)["manual-learn-sheet"]
        if offer.waitForExistence(timeout: 8) {
            // FR-6: web lookup is present and defaults OFF.
            XCTAssertTrue(app.descendants(matching: .any)["learn-web-toggle"].waitForExistence(timeout: 5))
            app.buttons["learn-start"].click()
        } else {
            let learnButtons = app.buttons.matching(
                NSPredicate(format: "identifier BEGINSWITH 'manual-learn-'")
            )
            XCTAssertTrue(learnButtons.firstMatch.waitForExistence(timeout: 5), "no learn affordance")
            learnButtons.firstMatch.click()
            let confirm = app.buttons["learn-start"]
            if confirm.waitForExistence(timeout: 3) { confirm.click() }
        }

        // Progress: the row shows the pipeline's page counter while the
        // run lives ("12/40 pages"). Poll fast — the stub replay is quick.
        let progress = app.staticTexts.matching(
            NSPredicate(format: "identifier BEGINSWITH 'manual-progress-'")
        )
        var sawProgress = false
        let learnDeadline = Date().addingTimeInterval(60)
        while Date() < learnDeadline {
            if progress.firstMatch.exists { sawProgress = true; break }
            usleep(20_000)
        }
        // Completion: the row settles at its review status (the sheet's
        // result line may also show the drafted count).
        let statuses = app.staticTexts.matching(
            NSPredicate(format: "identifier BEGINSWITH 'manual-status-'")
        )
        XCTAssertTrue(statuses.firstMatch.waitForExistence(timeout: 30))
        var settled = false
        while Date() < learnDeadline {
            let label = statuses.firstMatch.label.lowercased()
            if label.contains("drafts") || label.contains("learned") { settled = true; break }
            usleep(100_000)
        }
        XCTAssertTrue(sawProgress, "no page-progress line ever rendered")
        XCTAssertTrue(settled, "manual never reached its review/done status")

        // Maintenance suggestions: six drafted items, accept exactly one
        // (the first ENABLED accept button — an unverified card keeps its
        // accept disabled until the informed toggle, so a tap here can
        // only hit the accept-policy-legal path).
        app.buttons["nav-review"].click()
        let tab = app.buttons["Maintenance suggestions"]
        XCTAssertTrue(tab.waitForExistence(timeout: 5))
        tab.click()
        let cards = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH 'maintenance-accept-'")
        )
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 30), "no drafted items listed")
        let deadline = Date().addingTimeInterval(30)
        while cards.count < 5, Date() < deadline { usleep(100_000) }
        XCTAssertGreaterThanOrEqual(cards.count, 5)   // six gold findings (±in-flight)

        var accepted = false
        for index in 0..<cards.count {
            let button = cards.element(boundBy: index)
            if button.isEnabled {
                button.click()
                accepted = true
                break
            }
        }
        XCTAssertTrue(accepted, "every accept button stayed disabled without the toggle")
        let acceptedBadge = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH 'maintenance-accepted-'")
        )
        XCTAssertTrue(acceptedBadge.firstMatch.waitForExistence(timeout: 15),
                      "accepted row never appeared in the accepted section")
    }
}
