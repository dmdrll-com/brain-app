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

    static let extraHeight: CGFloat = 164

    func updatePreviewSize(_ active: Bool) {
        let side = RecordingCircleSize.panelSide(canvas: display.canvas)
        resize(to: active ? NSSize(width: max(368, side), height: side + Self.extraHeight) : NSSize(width: side, height: side))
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

struct LiveCaptions: View {
    @ObservedObject var preview: LivePreview

    var body: some View {
        TimelineView(.periodic(from:.now, by:1)) { _ in
            VStack(alignment:.leading, spacing:5) {
                row(system:false)
                row(system:true)
            }
            .padding(.horizontal, 12)
            .padding(.top, 3)
        }
        .accessibilityElement(children:.contain)
        .accessibilityIdentifier("brain.live.transcript")
        .allowsHitTesting(false)
    }

    private func row(system:Bool) -> some View {
        let state = preview.caption(system:system)
        let label = system ? "Mac audio" : "Microphone"
        return HStack(alignment:.top, spacing:8) {
            Image(systemName:system ? "speaker.wave.2" : "mic")
                .frame(width:20).foregroundStyle(.secondary)
            captionText(state)
                .lineLimit(2).truncationMode(.head)
                .frame(maxWidth:.infinity, alignment:.leading)
        }
        .font(.body)
        .frame(height:36,alignment:.top)
        .accessibilityElement(children:.combine)
        .accessibilityLabel(Text(label))
        .accessibilityValue(captionText(state))
        .accessibilityIdentifier(system ? "brain.live.system" : "brain.live.microphone")
    }

    private func captionText(_ state:LiveCaption) -> Text {
        switch state {
        case .words(let line): Text(verbatim:String(line.suffix(120)))
        case .quiet: Text("Quiet").foregroundColor(.secondary)
        case .listening: Text("Listening…").foregroundColor(.secondary)
        case .failed: Text("Transcription interrupted").foregroundColor(.orange)
        case .noInput: Text("Waiting for audio…").foregroundColor(.secondary)
        case .unavailable: Text("Audio unavailable").foregroundColor(.orange)
        }
    }
}
