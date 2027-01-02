import SwiftUI
import WidgetKit

@available(iOS 18, watchOS 26, *)
struct StartTranscriptionControl: ControlWidget {
    private struct TimerProvider: ControlValueProvider {
        var previewValue: Date? { nil }
        func currentValue() async throws -> Date? { BrainControlStatus.started() }
    }

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: BrainControlStatus.kind, provider: TimerProvider()) { started in
            #if os(watchOS)
            // A toggle shows the cached value (Off) before an Action Button
            // press. Use a button with a hint for the action it will perform.
            ControlWidgetButton(action: RecordVoiceCommandIntent()) {
                Text("Toggle Transcription")
            } actionLabel: { _ in
                if let started {
                    Label { Text(started, style: .timer) } icon: { Image(systemName: "stop.circle.fill") }
                        .controlWidgetActionHint("Off")
                } else {
                    Label("On", systemImage: "b.circle.fill")
                        .controlWidgetActionHint("On")
                }
            }
            #else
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
            #endif
        }
        .displayName("Toggle Transcription")
        .description("Start or stop transcription on this device.")
    }
}
