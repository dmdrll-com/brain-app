#if BRAIN_TRIGGER_PREVIEW
import XCTest
import StoreKitTest

final class TriggerTests: XCTestCase {
    @MainActor func testJournalAndSubscription() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["brain.menu"].waitForExistence(timeout: 8))
        app.terminate()
        let store = try SKTestSession(configurationFileNamed: "Trigger")
        store.resetToDefaultState()
        store.disableDialogs = true
        defer { withExtendedLifetime(store) {} }
        app.launch()
        XCTAssertTrue(app.buttons["brain.menu"].waitForExistence(timeout: 8))
        app.buttons["brain.menu"].tap()
        let settings = app.buttons.matching(NSPredicate(format: "label == 'Settings'")).firstMatch
        XCTAssertTrue(settings.waitForExistence(timeout: 5))
        settings.tap()
        XCTAssertTrue(app.navigationBars["Settings"].waitForExistence(timeout: 8))
        let drive = app.buttons["brain.drive.connect"]
        let connect = app.buttons["brain.mcp.connect"]
        let subscription = app.buttons["brain.mcp.subscription"]
        XCTAssertTrue(drive.waitForExistence(timeout: 6))
        XCTAssertTrue(connect.waitForExistence(timeout: 8))
        XCTAssertTrue(subscription.exists)
        XCTAssertTrue(connect.wait(for: \.isEnabled, toEqual: true, timeout: 15))
        XCTAssertLessThan(drive.frame.midY, subscription.frame.midY)
        XCTAssertLessThan(subscription.frame.midY, connect.frame.midY)
        XCTAssertFalse(app.buttons["Retry Pending Copies"].exists)
        XCTAssertFalse(app.buttons["Stop Saving Copies"].exists)
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.lifetime = .keepAlways
        capture.name = "Flat Brain settings"
        add(capture)
        subscription.tap()
        XCTAssertTrue(app.navigationBars["Brain MCP"].waitForExistence(timeout: 6))
        for period in ["Monthly", "Yearly"] {
            let plan = app.buttons.matching(NSPredicate(format:"label CONTAINS %@", period)).firstMatch
            XCTAssertTrue(plan.waitForExistence(timeout: 15))
            XCTAssertTrue(plan.label.contains("$") || plan.label.contains("USD"))
            XCTAssertFalse(plan.label.contains("RUB"))
        }
        XCTAssertTrue(app.buttons["Restore Purchases"].exists)
        app.navigationBars["Brain MCP"].buttons["Done"].tap()
        XCTAssertTrue(connect.waitForExistence(timeout: 5))
        connect.tap()
        XCTAssertTrue(app.buttons["Sign in with Apple"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Sign in with Google"].exists)
        XCTAssertFalse(app.buttons["brain.mcp.disconnect"].exists)
        // Newer iOS versions use a popover without an explicit Cancel button.
        if app.buttons["Cancel"].exists {
            app.buttons["Cancel"].tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.17)).tap()
        }
        XCTAssertTrue(app.buttons["Sign in with Apple"].waitForNonExistence(timeout: 5))
        XCTAssertTrue(drive.waitForExistence(timeout: 5))
    }
}
#endif
