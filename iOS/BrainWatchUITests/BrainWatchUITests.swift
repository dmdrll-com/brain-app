import XCTest

final class BrainWatchUITests: XCTestCase {
    func testPrimaryRecordingToggleIsReachable() {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["brain.watch.recording.toggle"].waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["brain.settings"].exists)
        XCTAssertEqual(app.buttons["brain.watch.recording.toggle"].label, "Start")
    }
}
