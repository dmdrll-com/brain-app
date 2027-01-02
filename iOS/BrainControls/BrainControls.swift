import ActivityKit
import SwiftUI
import WidgetKit

@main
struct BrainControls: WidgetBundle {
    var body: some Widget {
        StartTranscriptionControl()
        BrainTimerWidget()
    }
}

private struct BrainTimerWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: TranscriptionAttributes.self) { context in
            HStack {
                Image(systemName: "record.circle.fill")
                Text(context.isStale ? "Check Brain" : "Brain")
                Spacer()
                if !context.isStale {
                    Text(context.state.started, style: .timer).monospacedDigit().multilineTextAlignment(.trailing)
                }
            }.font(.headline).padding().foregroundStyle(.white).activityBackgroundTint(.black)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { Text("Brain") }
                DynamicIslandExpandedRegion(.trailing) {
                    if context.isStale { Text("Check Brain") }
                    else { Text(context.state.started, style: .timer).monospacedDigit() }
                }
            } compactLeading: {
                Image(systemName: context.isStale ? "questionmark.circle" : "record.circle.fill").foregroundStyle(.white)
            } compactTrailing: {
                if !context.isStale {
                    Text(context.state.started, style: .timer).font(.caption2).monospacedDigit()
                        .multilineTextAlignment(.trailing).frame(width: 55)
                }
            } minimal: {
                Image(systemName: context.isStale ? "questionmark.circle" : "record.circle.fill").foregroundStyle(.white)
            }
        }
    }
}
