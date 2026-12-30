import SwiftUI
import WidgetKit

@main
struct HeelerWatchWidgetsBundle: WidgetBundle {
    var body: some Widget {
        WatchNeedsYouWidget()
        WatchAgentsWidget()
        WatchUsageWidget()
        WatchUsageLimitsWidget()
    }
}

extension WidgetFamily {
    static let watchComplications: [WidgetFamily] = [
        .accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular,
    ]
}

struct WatchSnapshotEntry: TimelineEntry {
    /// How long the iPhone's last confirmation is trusted.
    static let staleAfter: TimeInterval = 30 * 60

    let date: Date
    let snapshot: WatchSnapshot?

    /// nil with no snapshot, or one too old to claim anything from.
    var current: WatchSnapshot? {
        snapshot.flatMap { date.timeIntervalSince($0.confirmedAt) < Self.staleAfter ? $0 : nil }
    }
}

struct WatchSnapshotProvider: TimelineProvider {
    /// Further dates to redraw at while the snapshot is fresh.
    var ticks: @Sendable (_ snapshot: WatchSnapshot, _ now: Date) -> [Date] = { _, _ in [] }

    func placeholder(in context: Context) -> WatchSnapshotEntry {
        WatchSnapshotEntry(date: .now, snapshot: nil)
    }

    func getSnapshot(in context: Context, completion: @escaping @Sendable (WatchSnapshotEntry) -> Void) {
        completion(WatchSnapshotEntry(date: .now, snapshot: WatchSnapshotStore().read()))
    }

    func getTimeline(
        in context: Context, completion: @escaping @Sendable (Timeline<WatchSnapshotEntry>) -> Void
    ) {
        let now = Date.now
        let snapshot = WatchSnapshotStore().read()
        let first = WatchSnapshotEntry(date: now, snapshot: snapshot)
        guard let snapshot, first.current != nil else {
            completion(Timeline(entries: [first], policy: .after(now.addingTimeInterval(3_600))))
            return
        }
        // The Watch app reloads only when a face would change, so a newer
        // confirmation of the same figures is picked up by reading again here.
        let staleAt = snapshot.confirmedAt.addingTimeInterval(WatchSnapshotEntry.staleAfter)
        let later = Set(ticks(snapshot, now) + [staleAt]).filter { $0 > now && $0 <= staleAt }
        let entries = [first] + later.sorted().map { WatchSnapshotEntry(date: $0, snapshot: snapshot) }
        completion(Timeline(entries: entries, policy: .after(staleAt)))
    }
}

extension WatchAgentStatus {
    /// Tinted faces drop colour, so each status also has its own shape.
    var symbolName: String {
        switch self {
        case .blocked: "exclamationmark.circle.fill"
        case .error: "xmark.octagon.fill"
        case .working: "circle.dotted"
        case .done: "checkmark.circle.fill"
        case .idle: "checkmark"
        case .unknown: "questionmark"
        }
    }
}

/// A count inside a ring of the status colour.
struct WatchCountRing: View {
    let count: Int
    let status: WatchAgentStatus

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()
            Circle()
                .strokeBorder(status.mochaTint, lineWidth: 3)
                .widgetAccentable()
            VStack(spacing: 0) {
                Image(systemName: status.symbolName)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(status.mochaInk)
                Text(count, format: .number)
                    .font(.system(size: 17, weight: .semibold).monospacedDigit())
                    .minimumScaleFactor(0.6)
            }
            .lineLimit(1)
            .padding(.horizontal, 5)
        }
    }
}

/// The muted face for a snapshot that is stale, missing, or lacks the figure.
struct WatchMutedView: View {
    let message: String
    @Environment(\.widgetFamily) private var family

    static var stale: Self { Self(message: String(localized: "Stale")) }
    static var noData: Self { Self(message: String(localized: "No data")) }

    var body: some View {
        switch family {
        case .accessoryInline:
            Text("Kevin · \(message)")
        case .accessoryRectangular:
            VStack(alignment: .leading) {
                Text(verbatim: "Kevin").font(.headline)
                Text(message).foregroundStyle(WatchAgentStatus.idle.mochaInk)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .accessoryCorner:
            Image(systemName: "minus")
                .font(.title2)
                .widgetLabel(message)
        default:
            ZStack {
                Circle()
                    .strokeBorder(WatchAgentStatus.idle.mochaTint, style: StrokeStyle(lineWidth: 3, dash: [4, 4]))
                Image(systemName: "minus")
            }
            .accessibilityLabel(message)
        }
    }
}
