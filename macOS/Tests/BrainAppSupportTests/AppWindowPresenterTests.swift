import AppKit
@testable import BrainAppSupport
import SwiftUI
import Testing

@MainActor
struct AppWindowPresenterTests {
    @Test
    func presentsAndReopensOneStableWindow() {
        let presenter = AppWindowPresenter()

        presenter.show(title: "Brain Settings", defaultSize: NSSize(width: 520, height: 360)) {
            Text("First settings view")
        }

        #expect(presenter.isVisible)
        #expect(NSApp.activationPolicy() == .accessory)
        #expect(presenter.presentedTitle == "Brain Settings")

        presenter.close()
        #expect(!presenter.isVisible)

        presenter.show(title: "Meeting review", defaultSize: NSSize(width: 720, height: 680)) {
            Text("Updated review view")
        }

        #expect(presenter.isVisible)
        #expect(NSApp.activationPolicy() == .accessory)
        #expect(presenter.presentedTitle == "Meeting review")
        presenter.close()
        presenter.show(title: "Inbox", defaultSize: NSSize(width: 900, height: 620)) {
            Text("Empty Inbox")
        }
        #expect(presenter.isVisible)
        #expect(NSApp.activationPolicy() == .accessory)
        presenter.close()
        #expect(NSApp.activationPolicy() == .accessory)
    }
}
