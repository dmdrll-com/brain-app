import SwiftUI
import WidgetKit

@available(iOS 18, watchOS 26, *)
struct StartTranscriptionControl: ControlWidget {
    private struct TimerProvider: ControlValueProvider {
        var previewValue: Date? { nil }
        func currentValue() async throws -> Date? { BrainControlStatus.started() }
    }

    var body: some ControlWidgetConfiguration {
        #if os(watchOS)
        // The hint describes the *next* press. The overlay shown during
        // execution describes the command being performed. Only the app
        // decides whether to start or stop the current microphone session.
        StaticControlConfiguration(kind: BrainControlStatus.kind, provider: TimerProvider()) { started in
            ControlWidgetButton(action: RecordVoiceCommandIntent()) {
                Label("Transcription", systemImage: started == nil ? "mic.circle.fill" : "stop.circle.fill")
                    .controlWidgetActionHint(started == nil ? Text("Start Transcription") : Text("Stop Transcription"))
            } actionLabel: { performing in
                if performing {
                    if started == nil { Text("Starting…") }
                    else { Text("Stopping…") }
                } else if let started {
                    Text(started, style: .timer).monospacedDigit()
                }
            }
        }
        .displayName("Transcription")
        .description("Start or stop transcription on this device.")
        #else
        StaticControlConfiguration(kind: BrainControlStatus.kind, provider: TimerProvider()) { started in
            ControlWidgetToggle(isOn: started != nil, action: StartTranscriptionIntent()) {
                Text("Brain")
            } valueLabel: { enabled in
                if enabled, let started {
                    Label { Text(started, style: .timer) } icon: { Image(systemName: "stop.circle.fill") }
                        .controlWidgetActionHint(Text("Transcribing · \(started, style: .timer)"))
                } else {
                    Label(enabled ? "Starting…" : "Off", systemImage: "b.circle.fill")
                        .controlWidgetActionHint(enabled ? "Starting…" : "Transcription off")
                }
            }
        }
        .displayName("Toggle Transcription")
        .description("Start or stop transcription on this device.")
        #endif
    }
}
