import AppKit
import BrainCore
import BrainAppSupport
import SwiftUI

/// Keep the same system arrow, sizing and dismissal behavior as Sol on macOS.
@MainActor
final class RecordingPanel {
    static let size = NSSize(width: 400, height: 610)
    let popover = NSPopover()
    private let fallback = AppWindowPresenter()

    init() {
        popover.behavior = .transient
        popover.animates = false
        popover.appearance = NSAppearance(named: .darkAqua)
    }

    func install<Content: View>(_ content: Content) {
        let hosting = NSHostingController(rootView: AnyView(content))
        // Updating the timer or live captions must never resize the panel.
        hosting.sizingOptions = []
        popover.contentViewController = hosting
        popover.contentSize = Self.size
    }

    func present(at button: NSStatusBarButton?) {
        guard !popover.isShown else { return }
        // Finder can reopen Brain when the status item is hidden behind a notch.
        guard let button, let window = button.window, let screen = window.screen,
              window.isVisible, screen.frame.intersects(window.frame) else {
            if let hosting = popover.contentViewController as? NSHostingController<AnyView> {
                fallback.show(title: "Brain", defaultSize: Self.size) { hosting.rootView }
            }
            return
        }
        if fallback.isVisible { fallback.close() }
        NSApp.activate()
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    func close() {
        if popover.isShown { popover.performClose(nil) }
        if fallback.isVisible { fallback.close() }
    }
}

struct BrainVersionLink: View {
    static let site = URL(string: "https://brain.dmdrll.com/")!
    static func title(bundle: Bundle = .main) -> String {
        "brain.dmdrll.com · \(AppVersion.number(bundle: bundle))"
    }

    var body: some View {
        Link(destination: Self.site) {
            Text(verbatim: Self.title())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .accessibilityIdentifier("brain.version")
    }
}
