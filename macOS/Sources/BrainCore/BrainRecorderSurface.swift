#if os(macOS) || os(iOS)
import BrainSpeech
import SwiftUI

/// Keep the same layout on Mac and iPhone. Only the hardware actions and
/// native menu presentation are supplied by the host application.
public struct BrainRecorderSurface<Actions: View, Control: View>: View {
    @ObservedObject private var preview = LivePreview.shared
    private let recording: Bool
    private let paused: Bool
    private let elapsed: @MainActor () -> Int64
    private let actions: Actions
    private let control: Control

    public init(recording: Bool, paused: Bool = false,
                elapsed: @escaping @MainActor () -> Int64,
                @ViewBuilder actions: () -> Actions, @ViewBuilder control: () -> Control) {
        self.recording = recording
        self.paused = paused
        self.elapsed = elapsed
        self.actions = actions()
        self.control = control()
    }

    public var body: some View {
        GeometryReader { bounds in
            let compact = bounds.size.height < 480
            Color.black.ignoresSafeArea()
                .overlay {
                    RecordingControls {
                        if recording {
                            TimelineView(.periodic(from: .now, by: 1)) { _ in
                                let value = Self.time(elapsed())
                                Text(verbatim: value)
                                    .font(.system(size: 17, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .accessibilityLabel(paused ? "Recording paused" : "Recording time")
                                    .accessibilityValue(value)
                            }
                            .fixedSize()
                            .allowsHitTesting(false)
                        }
                    } control: {
                        control
                    } captions: {
                        if preview.active { LiveCaptions(preview: preview) }
                    }
                    .ignoresSafeArea()
                }
                .overlay(alignment: .top) {
                    HStack {
                        Text(BrainBrand.displayName)
                            .font(.system(size: 28, weight: .semibold))
                            .accessibilityAddTraits(.isHeader)
                        Spacer()
                        actions.frame(width: 44, height: 44)
                    }
                    .padding(.leading, 24)
                    .padding(.trailing, 14)
                    .padding(.top, compact ? 0 : 20)
                }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
    }

    private static func time(_ elapsed: Int64) -> String {
        let seconds = max(0, elapsed)
        if seconds >= 3600 {
            return String(format: "%lld:%02lld:%02lld", seconds / 3600, seconds / 60 % 60, seconds % 60)
        }
        return String(format: "%02lld:%02lld", seconds / 60, seconds % 60)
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
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct LiveCaptions: View {
    @ObservedObject var preview: LivePreview

    var body: some View {
        TimelineView(.periodic(from:.now, by:1)) { _ in
            VStack(alignment:.leading, spacing:5) {
                row(system:false)
                if preview.caption(system: true) != .unavailable { row(system: true) }
            }
            .padding(.horizontal, 24)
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
        .font(.system(size: 16))
        .frame(height: 42, alignment: .top)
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
#endif
