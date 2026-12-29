import SwiftUI
import WidgetKit

struct WatchNeedsYouWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetKinds.needsYou, provider: WatchSnapshotProvider()) { entry in
            WatchNeedsYouView(entry: entry)
                .containerBackground(for: .widget) {}
        }
        .configurationDisplayName("Needs You")
        .description("Agents waiting for you.")
        .supportedFamilies(WidgetFamily.watchComplications)
    }
}

private struct WatchNeedsYouView: View {
    let entry: WatchSnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let snapshot = entry.current {
            switch family {
            case .accessoryCorner: corner(snapshot)
            case .accessoryInline: inline(snapshot)
            case .accessoryRectangular: rectangular(snapshot)
            default: circular(snapshot)
            }
        } else {
            WatchMutedView.stale
        }
    }

    /// The most urgent kind waiting; idle when nothing is.
    private func leading(_ snapshot: WatchSnapshot) -> WatchAgentStatus {
        guard snapshot.attentionCount > 0 else { return .idle }
        if snapshot.counts.blocked > 0 { return .blocked }
        return snapshot.counts.error > 0 ? .error : .done
    }

    @ViewBuilder
    private func circular(_ snapshot: WatchSnapshot) -> some View {
        let status = leading(snapshot)
        if status == .idle {
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: status.symbolName)
                    .font(.title3)
                    .foregroundStyle(status.mochaInk)
            }
            .accessibilityLabel("All clear")
        } else {
            WatchCountRing(count: snapshot.attentionCount, status: status)
        }
    }

    private func corner(_ snapshot: WatchSnapshot) -> some View {
        let status = leading(snapshot)
        let label = switch status {
        case .blocked: String(localized: "Blocked")
        case .idle: String(localized: "All clear")
        default: String(localized: "Needs You")
        }
        return Group {
            if status == .idle {
                Image(systemName: status.symbolName)
            } else {
                Text(status == .blocked ? snapshot.counts.blocked : snapshot.attentionCount, format: .number)
            }
        }
        .font(.title2.weight(.semibold))
        .foregroundStyle(status.mochaInk)
        .widgetAccentable()
        .widgetLabel(label)
    }

    /// "2 blocked", counting the leading kind only.
    private func summary(_ snapshot: WatchSnapshot) -> String {
        switch leading(snapshot) {
        case .blocked: String(localized: "\(snapshot.counts.blocked) blocked")
        case .error: String(localized: "\(snapshot.counts.error) failed")
        case .done: String(localized: "\(snapshot.attentionCount) done")
        case .working, .idle, .unknown: String(localized: "All clear")
        }
    }

    /// The first shown title of the kind the summary counts.
    private func leadingTitle(_ snapshot: WatchSnapshot) -> String? {
        let status = leading(snapshot).rawValue
        return snapshot.actionItems.prefix(2).first { $0.kind.rawValue == status }?.displayTitle
    }

    @ViewBuilder
    private func inline(_ snapshot: WatchSnapshot) -> some View {
        if let title = leadingTitle(snapshot) {
            Text(verbatim: "\(summary(snapshot)) · \(title)")
                .privacySensitive()
        } else {
            Text(summary(snapshot))
        }
    }

    private func rectangular(_ snapshot: WatchSnapshot) -> some View {
        let status = leading(snapshot)
        let items = snapshot.actionItems.prefix(2)
        return VStack(alignment: .leading, spacing: 1) {
            HStack {
                Text("Needs You").font(.headline).widgetAccentable()
                Spacer(minLength: 4)
                if status != .idle {
                    Text(snapshot.attentionCount, format: .number)
                        .font(.headline.monospacedDigit())
                        .foregroundStyle(status.mochaInk)
                }
            }
            if status == .idle {
                Label("All clear", systemImage: status.symbolName)
                    .foregroundStyle(status.mochaInk)
            } else if items.isEmpty {
                // A trimmed snapshot keeps the counts without the items.
                Label(summary(snapshot), systemImage: status.symbolName)
                    .foregroundStyle(status.mochaInk)
            } else {
                ForEach(items) { item in
                    HStack(spacing: 4) {
                        Image(systemName: itemStatus(item).symbolName)
                            .foregroundStyle(itemStatus(item).mochaInk)
                        Text(item.displayTitle).privacySensitive()
                    }
                }
            }
        }
        .font(.caption)
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func itemStatus(_ item: WatchActionItem) -> WatchAgentStatus {
        switch item.kind {
        case .blocked: .blocked
        case .error: .error
        case .done: .done
        }
    }
}
