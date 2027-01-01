import SwiftUI
import WidgetKit

@available(iOS 18, watchOS 26, *)
struct StartTranscriptionControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "brain.start-transcription") {
            ControlWidgetButton(action: StartTranscriptionIntent()) {
                Label("Start Transcription", systemImage: "b.circle.fill")
            }
        }
        .displayName("Start Transcription")
        .description("Open Brain and start transcribing. Pressing again keeps the current session running.")
    }
}
