import SwiftUI
import WidgetKit

@main
struct HeelerWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        PlaceholderComplication()
    }
}

/// Stands in until the complications exist; a bundle cannot be empty.
private struct PlaceholderComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetKinds.needsYou, provider: PlaceholderProvider()) { _ in
            Text(verbatim: "Kevin")
                .containerBackground(.clear, for: .widget)
        }
        .supportedFamilies([.accessoryInline])
    }
}

private struct PlaceholderProvider: TimelineProvider {
    struct Entry: TimelineEntry {
        let date: Date
    }

    func placeholder(in context: Context) -> Entry {
        Entry(date: .now)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (Entry) -> Void) {
        completion(Entry(date: .now))
    }

    func getTimeline(in context: Context, completion: @escaping @Sendable (Timeline<Entry>) -> Void) {
        completion(Timeline(entries: [Entry(date: .now)], policy: .never))
    }
}
