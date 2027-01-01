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
        let link = app.buttons["Brain MCP"]
        for _ in 0..<3 where !link.isHittable { app.swipeUp() }
        XCTAssertTrue(link.isHittable)
        link.tap()
        let title = app.navigationBars["Brain MCP"]
        XCTAssertTrue(title.waitForExistence(timeout: 6))
        let signIn = app.buttons["Sign in to Brain MCP"]
        XCTAssertTrue(signIn.waitForExistence(timeout: 5))
        XCTAssertTrue(signIn.wait(for: \.isEnabled, toEqual: true, timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "Sign in to Brain MCP").count, 1)
        XCTAssertFalse(app.buttons["Create Pairing Code"].exists)
        XCTAssertFalse(app.buttons["Connect Google Drive…"].exists)
        XCTAssertFalse(app.buttons["Delete Brain MCP Data"].exists)
        XCTAssertFalse(app.buttons["Restore Purchases"].exists)
        signIn.tap()
        for label in ["Sign in with Apple", "Sign in with Google"] {
            XCTAssertTrue(app.buttons[label].waitForExistence(timeout: 3))
            XCTAssertTrue(app.buttons[label].isEnabled)
        }
        // Recent iOS versions dismiss this popover by tapping outside it.
        if app.buttons["Cancel"].exists {
            app.buttons["Cancel"].tap()
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.12)).tap()
        }
        XCTAssertTrue(app.buttons["Sign in with Google"].waitForNonExistence(timeout: 4))
        XCTAssertTrue(signIn.waitForExistence(timeout: 3))
        app.buttons["Subscription"].firstMatch.tap()
        for period in ["Brain MCP Monthly","Brain MCP Yearly"] {
            let plan = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", period)).firstMatch
            XCTAssertTrue(plan.waitForExistence(timeout: 10))
            XCTAssertTrue(plan.wait(for: \.isEnabled, toEqual: true, timeout: 5))
        }
        let restore = app.buttons["Restore Purchases"]
        if !restore.isHittable { app.swipeUp() }
        XCTAssertTrue(restore.isHittable)
        app.buttons["Subscription"].firstMatch.tap()
        app.buttons["Setup help"].firstMatch.tap()
        for label in ["ChatGPT Plugin", "Claude Connector"] {
            let destination = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch
            XCTAssertTrue(destination.waitForExistence(timeout: 5))
            XCTAssertTrue(destination.isEnabled)
        }
        XCTAssertFalse(title.waitForNonExistence(timeout: 2))
        title.buttons.firstMatch.tap()
        XCTAssertTrue(link.waitForExistence(timeout: 4))
        link.tap()
        XCTAssertTrue(title.waitForExistence(timeout: 4))
        XCTAssertFalse(title.waitForNonExistence(timeout: 2))
        let capture = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        capture.lifetime = .keepAlways
        capture.name = "Brain MCP plans"
        add(capture)
        title.buttons.firstMatch.tap()
        XCTAssertTrue(app.buttons["Connect Google Drive…"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.buttons.matching(identifier: "Connect Google Drive…").count, 1)
        app.buttons["Other export options"].firstMatch.tap()
        let journal = app.buttons["Choose Watch Journal…"]
        for _ in 0..<3 where !journal.exists || !journal.isHittable { app.swipeUp() }
        XCTAssertTrue(journal.exists)
        XCTAssertTrue(journal.isHittable)
    }
}
#endif
