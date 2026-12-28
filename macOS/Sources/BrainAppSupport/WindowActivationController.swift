import AppKit

/// Only the explicitly registered Inbox participates in Dock/Command-Tab.
/// The recording panel, settings and review remain accessory windows.
@MainActor
public final class WindowActivationController {
    public static let shared = WindowActivationController()
    private var observers: [NSObjectProtocol] = []
    private var refreshScheduled = false
    private let switcherWindows = NSHashTable<NSWindow>.weakObjects()

    private init() {
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didMiniaturizeNotification,
                     NSWindow.didDeminiaturizeNotification, NSWindow.willCloseNotification,
                     NSApplication.didUpdateNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let closingWindow = notification.object as? NSWindow
                MainActor.assumeIsolated {
                    if name == NSWindow.willCloseNotification, let window = closingWindow {
                        self?.switcherWindows.remove(window)
                    }
                    self?.requestRefresh()
                }
            })
        }
    }

    public func willShowWindow(_ window: NSWindow, participatesInApplicationSwitcher: Bool = false) {
        if participatesInApplicationSwitcher {
            switcherWindows.add(window)
            if NSApplication.shared.activationPolicy() != .regular { NSApplication.shared.setActivationPolicy(.regular) }
        } else {
            switcherWindows.remove(window)
            refresh()
        }
    }

    public func refresh() {
        let hasWindow = switcherWindows.allObjects.contains {
            $0.isVisible || $0.isMiniaturized
        }
        let policy: NSApplication.ActivationPolicy = hasWindow ? .regular : .accessory
        if NSApplication.shared.activationPolicy() != policy { NSApplication.shared.setActivationPolicy(policy) }
    }

    public func requestRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refresh()
        }
    }
}
