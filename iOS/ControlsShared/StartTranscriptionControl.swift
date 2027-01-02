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
        // watchOS can redraw the Action Button overlay after a command has
        // finished. Never label the completed command with the *next* action.
        StaticControlConfiguration(kind: BrainControlStatus.kind) {
            ControlWidgetButton(action: RecordVoiceCommandIntent()) {
                Label("Transcription", systemImage: "mic.circle.fill")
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
