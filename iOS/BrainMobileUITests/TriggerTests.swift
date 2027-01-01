#if BRAIN_TRIGGER_PREVIEW
import XCTest
import StoreKitTest

final class TriggerTests: XCTestCase {
    @MainActor func testJournalAndSubscription() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        XCTAssertTrue(app.buttons["brain.settings"].waitForExistence(timeout: 8))
        app.terminate()
        let store = try SKTestSession(configurationFileNamed: "Trigger")
        store.resetToDefaultState()
        store.disableDialogs = true
        defer { withExtendedLifetime(store) {} }
        app.launch()
        XCTAssertTrue(app.buttons["brain.settings"].waitForExistence(timeout: 8))
        app.buttons["brain.settings"].tap()
        let link = app.buttons["Brain Trigger"]
        for _ in 0..<3 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.isHittable)
        link.tap()
        let title = app.navigationBars["Brain Trigger"]
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        for period in ["Monthly","Yearly"] {
            let plan = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", period)).firstMatch
            XCTAssertTrue(plan.waitForExistence(timeout: 10))
            XCTAssertTrue(plan.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        }
        XCTAssertTrue(app.buttons["Connect Google Drive…"].exists)
        XCTAssertTrue(app.buttons["Restore Purchases"].exists)
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.lifetime = .keepAlways
        capture.name = "Brain Trigger plans"
        add(capture)
        XCTAssertFalse(title.waitForNonExistence(timeout: 2))
        title.buttons.firstMatch.tap()
        XCTAssertTrue(link.waitForExistence(timeout: 4))
        link.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 4))
        XCTAssertFalse(title.waitForNonExistence(timeout: 2))
        title.buttons.firstMatch.tap()
        let journal = app.buttons["Choose Watch Journal…"]
        for _ in 0..<3 where !journal.exists || !journal.isHittable { app.swipeUp() }
        XCTAssertTrue(journal.exists)
        XCTAssertTrue(journal.isHittable)
    }
}
#endif
