import SwiftUI
import WidgetKit

struct BrainTimelineEntry: TimelineEntry {
    let date: Date
    var listening = false
}

struct BrainTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> BrainTimelineEntry { BrainTimelineEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (BrainTimelineEntry) -> Void) {
        completion(BrainTimelineEntry(date: .now, listening: (CaptureStatus.expires() ?? .distantPast) > .now))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BrainTimelineEntry>) -> Void) {
        let now = Date()
        var entries = [BrainTimelineEntry(date: now)]
        if let expiry = CaptureStatus.expires(), expiry > now {
            entries = [BrainTimelineEntry(date: now, listening: true), BrainTimelineEntry(date: expiry)]
        }
        completion(Timeline(entries: entries, policy: entries.count > 1 ? .atEnd : .never))
    }
}

struct BrainWidgetView: View {
    let listening: Bool
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Link(destination: URL(string: "brain://capture")!) {
            if listening {
                Circle()
                    .fill(.white)
                    .overlay {
                        Circle().fill(.black).scaleEffect(0.32 / 0.9)
                    }
                    .frame(width: 24, height: 24)
            } else if family == .accessoryCircular {
                Image(systemName: "b.circle.fill")
                    .font(.title2)
            } else {
                Label("Record", systemImage: "b.circle.fill")
                    .font(.headline)
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .accessibilityLabel(listening ? "Stop dictation" : "Start dictation")
    }
}

struct BrainQuickCaptureWidget: Widget {
    let kind = CaptureStatus.kind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: BrainTimelineProvider()) { entry in
            BrainWidgetView(listening: entry.listening)
        }
        .configurationDisplayName("Brain")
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
