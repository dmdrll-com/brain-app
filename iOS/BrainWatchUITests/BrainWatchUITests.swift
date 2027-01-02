import XCTest

final class BrainWatchUITests: XCTestCase {
    @MainActor func testPrimaryRecordingToggleIsReachable() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["brain.watch.recording.toggle"].waitForExistence(timeout: 15))
        let menu = app.buttons["brain.menu"]
        let record = app.buttons["brain.watch.recording.toggle"]
        XCTAssertTrue(menu.isHittable)
        XCTAssertFalse(app.buttons["brain.settings"].exists)
        XCTAssertFalse(app.buttons["Inbox"].exists)
        XCTAssertGreaterThan(menu.frame.midX, record.frame.midX)
        XCTAssertEqual(record.label, "Start")
        menu.tap()
        XCTAssertTrue(app.buttons["Settings"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Notes"].exists)
        app.buttons["Settings"].tap()
        XCTAssertTrue(app.staticTexts["TinyASR on Watch. Only text is saved."].waitForExistence(timeout: 5))
    }
}
