import AppKit
import SwiftUI

/// Owns an AppKit window independently of a transient `MenuBarExtra` window.
///
/// SwiftUI scene actions issued by controls in a menu-bar popover can be lost
/// while the popover is being dismissed. Retaining the window controller here
/// gives menu actions a synchronous, stable presentation target.
@MainActor
public final class AppWindowPresenter: ObservableObject {
    private var windowController: NSWindowController?

    public init() {}

    public var isVisible: Bool {
        windowController?.window?.isVisible == true
    }

    public var presentedTitle: String? {
        windowController?.window?.title
    }

    public func close() {
        windowController?.close()
    }

    public func show<Content: View>(
        title: String,
        defaultSize: NSSize,
        @ViewBuilder content: () -> Content
    ) {
        let rootView = AnyView(content())

        if let window = windowController?.window {
            if let hostingController = window.contentViewController as? NSHostingController<AnyView> {
                hostingController.rootView = rootView
            }
            NSApplication.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hostingController = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: hostingController)
        window.title = title
        window.setContentSize(defaultSize)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()

        let controller = NSWindowController(window: window)
        windowController = controller
        NSApplication.shared.activate(ignoringOtherApps: true)
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}
