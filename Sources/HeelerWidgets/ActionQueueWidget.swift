import os
import SwiftUI
import WidgetKit

/// How many Agents wait on the user, and which programs they are.
struct ActionQueueWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: ActionQueueWidgetSnapshotStore.kind, provider: ActionQueueWidgetProvider()) {
            ActionQueueWidgetView(snapshot: $0.snapshot)
                .usageWidgetBackground()
                .widgetURL(ActionQueueWidgetLink.url)
        }
        .configurationDisplayName("Blocked Agents")
        .description("How many Agents are waiting on you.")
        .supportedFamilies([.systemSmall, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private struct ActionQueueWidgetEntry: TimelineEntry {
    let date: Date
    /// nil until the app has written one this device can read.
    let snapshot: ActionQueueWidgetSnapshot?
}

private struct ActionQueueWidgetProvider: TimelineProvider {
    private static let retryInterval: TimeInterval = 15 * 60

    func placeholder(in context: Context) -> ActionQueueWidgetEntry {
        ActionQueueWidgetEntry(date: .now, snapshot: .init(blockedCount: 0, agentKinds: [], asOf: .now))
    }

    func getSnapshot(in context: Context, completion: @escaping (ActionQueueWidgetEntry) -> Void) {
        completion(entry())
    }

    /// The app's next write reloads the widget. An unreadable file, as on a
    /// locked device, is tried again on its own.
    func getTimeline(in context: Context, completion: @escaping (Timeline<ActionQueueWidgetEntry>) -> Void) {
        let entry = entry()
        completion(Timeline(
            entries: [entry],
            policy: entry.snapshot == nil ? .after(entry.date.addingTimeInterval(Self.retryInterval)) : .never))
    }

    private func entry() -> ActionQueueWidgetEntry {
        do {
            return ActionQueueWidgetEntry(date: .now, snapshot: try ActionQueueWidgetSnapshotStore().read())
        } catch {
            Logger(subsystem: AppIdentity.bundleID, category: "widgets")
                .error("Blocked Agents snapshot unreadable: \((error as NSError).code)")
            return ActionQueueWidgetEntry(date: .now, snapshot: nil)
        }
    }
}

private struct ActionQueueWidgetView: View {
    let snapshot: ActionQueueWidgetSnapshot?
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let snapshot {
            switch family {
            case .accessoryCircular: circular(snapshot)
            case .accessoryInline: Text(summary(snapshot.blockedCount))
            case .accessoryRectangular: details(snapshot, countFont: .headline)
            default: details(snapshot, countFont: .title2.bold())
            }
        } else if family == .accessoryCircular {
            Image(systemName: "person.crop.circle.badge.questionmark")
                .accessibilityLabel("Open Kevin to update.")
        } else {
            Text("Open Kevin to update.")
        }
    }

    private func circular(_ snapshot: ActionQueueWidgetSnapshot) -> some View {
        VStack(spacing: 0) {
            Image(systemName: "hand.raised.fill").font(.caption)
            Text(snapshot.blockedCount.formatted()).font(.title2.bold()).monospacedDigit()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(summary(snapshot.blockedCount))
    }

    private func details(_ snapshot: ActionQueueWidgetSnapshot, countFont: Font) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(summary(snapshot.blockedCount))
                .font(countFont)
                .minimumScaleFactor(0.7)
            if !snapshot.agentKinds.isEmpty {
                Text(snapshot.agentKinds.formatted(.list(type: .and)))
                    .font(.caption)
                    .lineLimit(2)
            }
            Text("Updated \(Text(snapshot.asOf, style: .relative)) ago")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func summary(_ count: Int) -> String {
        switch count {
        case 0: String(localized: "No blocked Agents")
        case 1: String(localized: "1 blocked Agent")
        default: String(localized: "\(count.formatted()) blocked Agents")
        }
    }
}
