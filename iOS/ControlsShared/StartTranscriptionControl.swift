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
    }
}
