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
        #expect(presenter.presentedTitle == "Brain Settings")

        presenter.close()
        #expect(!presenter.isVisible)

        presenter.show(title: "Brain Settings", defaultSize: NSSize(width: 520, height: 360)) {
            Text("Updated settings view")
        }

        #expect(presenter.isVisible)
        #expect(presenter.presentedTitle == "Brain Settings")
        presenter.close()
    }
}
