import SwiftUI
import WidgetKit

struct BrainTimelineEntry: TimelineEntry {
    let date: Date
}

struct BrainTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> BrainTimelineEntry { BrainTimelineEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (BrainTimelineEntry) -> Void) {
        completion(BrainTimelineEntry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BrainTimelineEntry>) -> Void) {
        completion(Timeline(entries: [BrainTimelineEntry(date: .now)], policy: .never))
    }
}

struct BrainWidgetView: View {
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Link(destination: URL(string: "brain://capture")!) {
            if family == .accessoryCircular {
                Image(systemName: "b.circle.fill")
                    .font(.title2)
            } else {
                Label("Record", systemImage: "b.circle.fill")
                    .font(.headline)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .accessibilityLabel("Start or stop recording in Brain")
    }
}

struct BrainQuickCaptureWidget: Widget {
    let kind = "brain.quick-capture"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: BrainTimelineProvider()) { entry in
            BrainWidgetView()
        }
        .configurationDisplayName("Brain capture")
        .description("Start or stop an explicit local recording without showing note content.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

@main
struct BrainWatchWidgets: WidgetBundle {
    var body: some Widget {
        BrainQuickCaptureWidget()
    }
}
