import XCTest

final class BrainWatchUITests: XCTestCase {
    func testPrimaryRecordingToggleIsReachable() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["brain.watch.recording.toggle"].waitForExistence(timeout: 15))
        let settings = app.buttons["brain.settings"]
        let inbox = app.buttons["Inbox"]
        let record = app.buttons["brain.watch.recording.toggle"]
        XCTAssertTrue(settings.isHittable)
        XCTAssertTrue(inbox.isHittable)
        XCTAssertLessThan(settings.frame.midX, record.frame.midX)
        XCTAssertGreaterThan(settings.frame.midY, record.frame.midY)
        XCTAssertGreaterThan(inbox.frame.midX, record.frame.midX)
        XCTAssertLessThan(inbox.frame.midY, record.frame.midY)
        XCTAssertEqual(record.label, "Start")
        settings.tap()
        XCTAssertTrue(app.staticTexts["TinyASR on Watch. Only text is saved."].waitForExistence(timeout: 5))
    }
}
