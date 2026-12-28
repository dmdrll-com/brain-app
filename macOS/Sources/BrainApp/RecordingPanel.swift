import AppKit
import BrainCore
import BrainAppSupport
import SwiftUI

/// A menu-bar surface with four identical corners and no popover arrow.
@MainActor
final class RecordingPanel: NSPanel {
    private weak var anchor: NSStatusBarButton?
    private let display = RecordingDisplaySize()
    private var localMonitor: Any?
    private var globalMonitor: Any?

    init<Content: View>(content: Content) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 144, height: 144),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let hosting = NSHostingView(rootView: AnyView(content.clipShape(RoundedRectangle(cornerRadius: 18))))
        // AppKit owns the panel frame. Hosting-driven window resizing can recurse
        // through NSHostingView.windowDidLayout on macOS 26.
        hosting.sizingOptions = []
        hosting.autoresizingMask = [.width, .height]
        hosting.frame = NSRect(origin: .zero, size: frame.size)
        contentView = hosting
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isReleasedWhenClosed = false
        // Status-item clicks must work while another app owns activation.
        // Activation-policy changes used to hide this panel during its own show.
        hidesOnDeactivate = false
        isFloatingPanel = true
        level = .popUpMenu
        collectionBehavior = [.transient, .moveToActiveSpace, .fullScreenAuxiliary]
        title = "Brain"
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    func toggle(below button: NSStatusBarButton) {
        if isVisible { orderOut(nil); return }
        anchor = button
        display.update(screen: button.window?.screen)
        updatePreviewSize(LivePreview.shared.active)
        positionBelowAnchor()
        makeKeyAndOrderFront(nil)
        startDismissalMonitors()
    }

    override func cancelOperation(_ sender: Any?) { orderOut(sender) }

    override func resignKey() {
        super.resignKey()
        // Let the status-item action toggle the existing panel before dismissing it.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isKeyWindow else { return }
            self.orderOut(nil)
        }
    }

    override func orderOut(_ sender: Any?) {
        super.orderOut(sender)
        stopDismissalMonitors()
        WindowActivationController.shared.requestRefresh()
    }

    private func stopDismissalMonitors() {
        if let localMonitor { NSEvent.removeMonitor(localMonitor) }
        if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }
        localMonitor = nil
        globalMonitor = nil
    }

    func updatePreviewSize(_ active: Bool) {
        let side = RecordingCircleSize.panelSide(canvas: display.canvas)
        resize(to: active ? NSSize(width: max(300, side), height: side + 60) : NSSize(width: side, height: side))
    }

    private func resize(to size: NSSize) {
        guard size.width.isFinite, size.height.isFinite, size.width > 0, size.height > 0 else { return }
        let target = size
        if frame.size != target { setContentSize(target) }
        positionBelowAnchor()
    }

    private func positionBelowAnchor() {
        guard let anchor, let window = anchor.window, let screen = window.screen else { return }
        let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
        let available = screen.visibleFrame
        let x = min(max(rect.maxX - frame.width, available.minX), max(available.minX, available.maxX - frame.width))
        let y = max(available.minY, rect.minY - frame.height - 6)
        setFrameOrigin(NSPoint(x: x, y: y))
    }

    private func startDismissalMonitors() {
        stopDismissalMonitors()
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self, event.window !== self else { return }
                if let anchor = self.anchor, let window = anchor.window {
                    let rect = window.convertToScreen(anchor.convert(anchor.bounds, to: nil))
                    if rect.contains(NSEvent.mouseLocation) { return }
                }
                self.orderOut(nil)
            }
            return event
        }
        globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            MainActor.assumeIsolated { self?.orderOut(nil) }
        }
    }
}
