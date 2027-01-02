import SwiftUI
import WidgetKit

struct BrainTimelineEntry: TimelineEntry {
    let date: Date
    var listening = false
    var started: Date?
}

struct BrainTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> BrainTimelineEntry { BrainTimelineEntry(date: .now) }

    func getSnapshot(in context: Context, completion: @escaping (BrainTimelineEntry) -> Void) {
        completion(BrainTimelineEntry(date: .now, listening: (CaptureStatus.expires() ?? .distantPast) > .now, started: BrainControlStatus.started()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<BrainTimelineEntry>) -> Void) {
        let now = Date()
        var entries = [BrainTimelineEntry(date: now)]
        if let expiry = CaptureStatus.expires(), expiry > now {
            entries = [BrainTimelineEntry(date: now, listening: true, started: BrainControlStatus.started()), BrainTimelineEntry(date: expiry)]
        }
        completion(Timeline(entries: entries, policy: entries.count > 1 ? .atEnd : .never))
    }
}

struct BrainWidgetView: View {
    let listening: Bool
    let started: Date?
    @Environment(\.widgetFamily) private var family

    var body: some View {
        Group {
            if listening {
                HStack {
                    Circle().fill(.white)
                        .overlay { Circle().fill(.black).scaleEffect(0.32 / 0.9) }
                        .frame(width: 24, height: 24)
                    if family == .accessoryRectangular, let started {
                        Text(started, style: .timer).monospacedDigit()
                    }
                }
            } else if family == .accessoryCircular {
                Image(systemName: "b.circle.fill")
                    .font(.title2)
            } else {
                Label("Brain", systemImage: "b.circle.fill")
                    .font(.headline)
            }
        }
        // Let WidgetKit open the app normally. Only the explicit recording intent starts dictation.
        .containerBackground(.fill.tertiary, for: .widget)
        .accessibilityLabel(listening ? "View dictation" : "Open Brain")
    }
}

struct BrainQuickCaptureWidget: Widget {
    let kind = CaptureStatus.kind

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: BrainTimelineProvider()) { entry in
            BrainWidgetView(listening: entry.listening, started: entry.started)
        }
        .configurationDisplayName("Brain")
        .description("Open Brain without showing note content.")
        .supportedFamilies([.accessoryCircular, .accessoryRectangular])
    }
}

@main
struct BrainWatchWidgets: WidgetBundle {
    var body: some Widget {
        BrainQuickCaptureWidget()
        if #available(watchOS 26, *) {
            StartTranscriptionControl()
        }
    }
}
