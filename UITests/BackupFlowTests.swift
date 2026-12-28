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
        let count = Int(copied.label.prefix { $0.isNumber }) ?? 0
        XCTAssertGreaterThan(count, 0, copied.label)

        // A second launch must recognise the same drive and every photo on it.
        app.terminate()
        app.launchArguments = ["-test-drive"]
        app.launch()
        XCTAssertTrue(app.staticTexts["allBackedUp"].waitForExistence(timeout: 120), app.debugDescription)
        XCTAssertTrue(app.staticTexts["allBackedUp"].label.hasPrefix("\(count) items"), app.staticTexts["allBackedUp"].label)

        app.scrollTo(app.buttons["freeSpace"]).tap()
        app.buttons["Check Photos"].tapWhenReady()
        XCTAssertTrue(app.buttons["Choose Other Photos"].waitForExistence(timeout: 60), app.debugDescription)
        let understand = app.switches["understand"]
        snapshot("4-review")
        app.scrollTo(understand).switches.firstMatch.tap()
        app.scrollTo(app.buttons["remove"]).tap()
        answer(["Delete"])
        let result = app.staticTexts.containing(NSPredicate(format: "label == %@", "\(count) moved to Recently Deleted")).firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 60), app.debugDescription)
        snapshot("5-removed")

        // The photos are gone from the phone, but the drive still holds all of them.
        app.terminate()
        app.launch()
        XCTAssertTrue(app.staticTexts["Nothing new to back up"].waitForExistence(timeout: 120), app.debugDescription)
        XCTAssertTrue(app.staticTexts["The backup holds \(count) items in total."].exists, app.debugDescription)
        snapshot("6-relaunch")

        // Browse the drive and put one of the removed photos back.
        app.tabBars.buttons["Memories"].tapWhenReady()
        XCTAssertTrue(app.staticTexts["thisDay"].waitForExistence(timeout: 30), app.debugDescription)
        sleep(3)
        snapshot("7-memories")
        app.scrollTo(app.buttons["2023, 1 item"]).tap()
        let photo = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 10), app.debugDescription)
        sleep(2)
        snapshot("8-year")
        photo.tap()
        let save = app.buttons["Save to iPhone"]
        XCTAssertTrue(save.waitForExistence(timeout: 10), app.debugDescription)
        XCTAssertTrue(app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch.waitForExistence(timeout: 20), app.debugDescription)
        snapshot("9-photo")
        save.tap()
        XCTAssertTrue(app.staticTexts["Saved to iPhone"].waitForExistence(timeout: 60), app.debugDescription)
        snapshot("10-saved")
        app.buttons["Close"].tap()

        // What was put back must be exactly what is on the drive: the backup recognises it and copies nothing.
        app.tabBars.buttons["Backup"].tapWhenReady()
        XCTAssertTrue(app.staticTexts["1 new item"].waitForExistence(timeout: 60), app.debugDescription)
        app.buttons["Back Up Now"].tapWhenReady()
        XCTAssertTrue(app.staticTexts["1 was already on the drive."].waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(app.staticTexts["allBackedUp"].waitForExistence(timeout: 60), app.debugDescription)
        XCTAssertTrue(app.staticTexts["allBackedUp"].label.hasPrefix("1 item on this iPhone is"), app.staticTexts["allBackedUp"].label)
        XCTAssertTrue(app.staticTexts["The backup holds \(count) items in total."].exists, app.debugDescription)
        snapshot("11-recognised")
    }

    private func answer(_ titles: [String]) {
        let alert = springboard.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 60), "no question from iOS")
        for title in titles {
            let button = alert.buttons[title].firstMatch
            guard button.exists else { continue }
            for _ in 0..<5 {
                guard button.exists else { return }
                button.tap()
                if alert.waitForNonExistence(timeout: 15) { return }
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
