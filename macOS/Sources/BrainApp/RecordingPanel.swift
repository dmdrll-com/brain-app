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

struct RecordingControls<TimerLabel: View, Control: View, Captions: View>: View {
    @ViewBuilder var timer: TimerLabel
    @ViewBuilder var control: Control
    @ViewBuilder var captions: Captions

    var body: some View {
        // Equal slots keep the button centered even when either label is absent.
        VStack(spacing: 16) {
            VStack { timer }.frame(height: 96, alignment: .bottom)
            control
            VStack { captions }.frame(height: 96, alignment: .top)
        }
        .frame(width: RecordingPanel.size.width, height: RecordingPanel.size.height)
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
