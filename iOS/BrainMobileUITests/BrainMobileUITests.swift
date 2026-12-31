import XCTest

final class BrainMobileUITests: XCTestCase {
    // Only run with the synthetic audio fixture on a dedicated simulator.
    func testReTranscribeFixture() throws {
        let app = XCUIApplication()
        app.launch()
        XCTAssertTrue(app.buttons["brain.settings"].waitForExistence(timeout: 5))
        app.buttons["brain.settings"].tap()
        let row = app.buttons["brain.recording.11111111-1111-4111-8111-111111111159"]
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        guard row.exists else { throw XCTSkip("Synthetic fixture required") }
        row.tap()
        app.buttons["Re-transcribe as Copy"].tap()
        XCTAssertTrue(app.staticTexts["New transcript saved in Inbox. Original unchanged."].waitForExistence(timeout: 60))
        XCTAssertTrue(app.staticTexts["Original fixture"].exists)
    }

    // Requires a dedicated simulator seeded with synthetic notes and audio.
    func testModelFixture() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        func capture(_ name: String) {
            let image = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
            image.name = name
            image.lifetime = .keepAlways
            add(image)
        }
        openInbox(app)
        capture("BrainInbox")
        app.buttons["Done"].tap()
        XCTAssertTrue(app.buttons["brain.settings"].waitForExistence(timeout: 5))
        sleep(1)
        capture("BrainRecorder")
        app.buttons["brain.settings"].tap()
        let row = app.buttons["brain.recording.11111111-1111-4111-8111-111111111159"]
        for _ in 0..<4 where !row.isHittable { app.swipeUp() }
        guard row.exists else { throw XCTSkip("Synthetic fixture required") }
        row.tap()
        app.buttons["Re-transcribe as Copy"].tap()
        XCTAssertTrue(app.staticTexts["New transcript saved in Inbox. Original unchanged."].waitForExistence(timeout: 90))
        XCTAssertTrue(app.staticTexts["Original fixture"].exists)
    }

    override func setUpWithError() throws { continueAfterFailure = false }

    func testStartAndSettingsAreReachableAtLargeText() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US",
                               "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityExtraExtraLarge"]
        app.launch()
        XCTAssertTrue(app.buttons["brain.recording.toggle"].waitForExistence(timeout: 10))
        let record = app.buttons["brain.recording.toggle"]
        let settings = app.buttons["brain.settings"]
        let inbox = app.buttons["Inbox"]
        XCTAssertEqual(record.label, "Start")
        XCTAssertTrue(settings.isHittable)
        XCTAssertTrue(inbox.isHittable)
        XCTAssertLessThan(settings.frame.midX, record.frame.midX)
        XCTAssertGreaterThan(settings.frame.midY, record.frame.midY)
        XCTAssertGreaterThan(inbox.frame.midX, record.frame.midX)
        XCTAssertLessThan(inbox.frame.midY, record.frame.midY)
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["brain.obsidian.vault"].exists)
        XCTAssertTrue(app.buttons["Done"].exists)
    }

    private func openInbox(_ app: XCUIApplication) {
        let inbox = app.buttons["Inbox"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 8))
        XCTAssertFalse(app.alerts["Files in Inbox"].exists)
        XCTAssertTrue(inbox.isHittable)
        inbox.tap()
        XCTAssertTrue(app.navigationBars["Inbox"].waitForExistence(timeout: 6))
    }

    // Run on a clean simulator seeded with 2026-11-14 0144 Meeting.md and 2026-12-18 1100 Meeting.md in Documents/Inbox.
    func testUnfiledNotesNewestFirst() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        openInbox(app)
        let newest = app.buttons["2026-12-18 1100 Meeting.md"]
        let oldest = app.buttons["2026-11-14 0144 Meeting.md"]
        XCTAssertTrue(newest.waitForExistence(timeout: 8))
        XCTAssertTrue(oldest.exists)
        XCTAssertLessThan(newest.frame.minY, oldest.frame.minY)
        app.buttons["Notes"].tap()
        XCTAssertTrue(app.navigationBars["Notes"].waitForExistence(timeout: 5))
        let row = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "2026-12-18 1100 Meeting.md")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let olderRow = app.buttons.containing(NSPredicate(format: "label CONTAINS %@", "2026-11-14 0144 Meeting.md")).firstMatch
        XCTAssertTrue(olderRow.exists)
        XCTAssertLessThan(row.frame.minY, olderRow.frame.minY)
        row.tap()
        XCTAssertTrue(app.staticTexts["Transcript fixture"].waitForExistence(timeout: 5))
    }

    func testRepeatedRecordingAndRelaunch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        addUIInterruptionMonitor(withDescription: "Microphone") { alert in
            guard alert.buttons["Allow"].exists else { return false }
            alert.buttons["Allow"].tap()
            return true
        }
        app.launch()
        for cycle in 0..<3 {
            let toggle = app.buttons["brain.recording.toggle"]
            XCTAssertTrue(toggle.waitForExistence(timeout: 10))
            XCTAssertEqual(toggle.label, "Start")
            toggle.tap()
            app.navigationBars["Brain"].tap() // triggers the interruption monitor without pressing Stop
            let recording = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == 'recording'"), object: toggle)
            XCTAssertEqual(XCTWaiter.wait(for: [recording], timeout: 10), .completed)
            XCTAssertEqual(toggle.label, "Stop")
            toggle.tap()
            XCTAssertTrue(toggle.waitForExistence(timeout: 5))
            XCTAssertEqual(toggle.label, "Start")
            XCTAssertEqual(app.state, .runningForeground)
            if cycle == 1 { app.terminate(); app.launch() }
        }
    }
}
