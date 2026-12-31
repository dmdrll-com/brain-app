import AppKit
import SwiftUI

/// Owns an AppKit window independently of the transient status popover.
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
        undoManager: UndoManager? = nil,
        @ViewBuilder content: () -> Content
    ) {
        // Also keep Inbox, Settings and review out of the Dock and Command-Tab.
        if NSApplication.shared.activationPolicy() != .accessory { NSApp.setActivationPolicy(.accessory) }
        let rootView = AnyView(content())

        if let window = windowController?.window {
            if let hostingController = window.contentViewController as? NSHostingController<AnyView> {
                hostingController.rootView = rootView
            }
            (window as? PresentedWindow)?.providedUndoManager = undoManager
            window.title = title
            window.setContentSize(defaultSize)
            NSApp.activate()
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hostingController = NSHostingController(rootView: rootView)
        let window = PresentedWindow(contentViewController: hostingController)
        window.providedUndoManager = undoManager
        window.title = title
        window.setContentSize(defaultSize)
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()

        let controller = NSWindowController(window: window)
        windowController = controller
        NSApp.activate()
        controller.showWindow(nil)
        window.makeKeyAndOrderFront(nil)
    }
}

@MainActor
private final class PresentedWindow: NSWindow {
    var providedUndoManager: UndoManager?
    override var undoManager: UndoManager? { providedUndoManager ?? super.undoManager }

    @objc func undo(_ sender: Any?) { undoManager?.undo() }
    @objc func redo(_ sender: Any?) { undoManager?.redo() }

    override func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(undo(_:)) { return undoManager?.canUndo == true }
        if menuItem.action == #selector(redo(_:)) { return undoManager?.canRedo == true }
        return super.validateMenuItem(menuItem)
    }
}
