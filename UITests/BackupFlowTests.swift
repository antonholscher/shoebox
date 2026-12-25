import XCTest

/// Runs the real app against the simulator's real photo library, with a folder standing in for a drive.
@MainActor
final class BackupFlowTests: XCTestCase {
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    override func setUp() async throws { continueAfterFailure = false }

    func testBackUpThenFreeSpaceThenRelaunch() throws {
        let app = XCUIApplication()
        app.resetAuthorizationStatus(for: .photos)
        app.launchArguments = ["-test-drive", "-test-reset"]
        app.launch()

        app.buttons["Continue"].tapWhenReady()
        answer(["Allow Full Access"])

        let start = app.buttons["Back Up Now"]
        XCTAssertTrue(start.waitForExistence(timeout: 240), app.debugDescription)
        snapshot("1-ready")
        XCTAssertTrue(app.buttons["Choose Years"].exists)
        app.buttons["Choose Years"].tap()
        XCTAssertTrue(app.buttons.containing(NSPredicate(format: "label CONTAINS '2024'")).firstMatch.waitForExistence(timeout: 10))
        snapshot("2-years")
        app.buttons["Cancel"].tap()

        start.tapWhenReady()
        let copied = app.staticTexts["copied"]
        XCTAssertTrue(copied.waitForExistence(timeout: 120), app.debugDescription)
        XCTAssertTrue(app.staticTexts["allBackedUp"].waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(app.staticTexts["Backup complete"].exists, app.debugDescription)
        snapshot("3-complete")

        app.scrollTo(app.buttons["freeSpace"]).tap()
        app.buttons["Check Photos"].tapWhenReady()
        let understand = app.switches["understand"]
        XCTAssertTrue(understand.waitForExistence(timeout: 60), app.debugDescription)
        snapshot("4-review")
        app.scrollTo(understand).switches.firstMatch.tap()
        app.scrollTo(app.buttons["remove"]).tap()
        answer(["Delete"])
        let result = app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'moved to Recently Deleted'")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 60), app.debugDescription)
        snapshot("5-removed")

        // A second launch must recognise the same drive and find nothing to do.
        app.terminate()
        app.launchArguments = ["-test-drive"]
        app.launch()
        let nothingNew = app.staticTexts.containing(NSPredicate(format: "label IN {'Nothing new to back up', 'Everything is backed up'}")).firstMatch
        XCTAssertTrue(nothingNew.waitForExistence(timeout: 60), app.debugDescription)
        snapshot("6-second-launch")
    }

    private func answer(_ titles: [String]) {
        let alert = springboard.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 60), "no question from iOS")
        for title in titles {
            let button = alert.buttons[title].firstMatch
            guard button.exists else { continue }
            for _ in 0..<5 {
                button.tap()
                if alert.waitForNonExistence(timeout: 3) { return }
            }
        }
        XCTFail("could not answer: \(springboard.alerts.firstMatch.debugDescription)")
    }

    private func snapshot(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

@MainActor
extension XCUIElement {
    func tapWhenReady() {
        XCTAssertTrue(waitForExistence(timeout: 30), "missing: \(self)")
        tap()
    }
}

@MainActor
extension XCUIApplication {
    func scrollTo(_ element: XCUIElement) -> XCUIElement {
        for _ in 0..<6 where !(element.exists && element.isHittable) { swipeUp() }
        return element
    }
}
