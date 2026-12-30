import SwiftUI
import WidgetKit

struct WatchAgentsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetKinds.agents, provider: WatchSnapshotProvider()) { entry in
            WatchAgentsView(entry: entry)
                .containerBackground(for: .widget) {}
        }
        .configurationDisplayName("Agents")
        .description("What your Agents are doing.")
        .supportedFamilies(WidgetFamily.watchComplications)
    }
}

private struct WatchAgentsView: View {
    let entry: WatchSnapshotEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let snapshot = entry.current {
            switch family {
            case .accessoryCorner: corner(snapshot.counts)
            case .accessoryInline: inline(snapshot.counts)
            case .accessoryRectangular: rectangular(snapshot)
            default: WatchCountRing(count: active(snapshot.counts), status: leading(snapshot.counts))
            }
        } else {
            WatchMutedView.stale
        }
    }

    private func active(_ counts: WatchSnapshot.Counts) -> Int {
        counts.blocked + counts.error + counts.working + counts.done
    }

    private func leading(_ counts: WatchSnapshot.Counts) -> WatchAgentStatus {
        if counts.blocked > 0 { return .blocked }
        if counts.error > 0 { return .error }
        if counts.working > 0 { return .working }
        return counts.done > 0 ? .done : .idle
    }

    private func corner(_ counts: WatchSnapshot.Counts) -> some View {
        Text(counts.blocked > 0 ? counts.blocked : active(counts), format: .number)
            .font(.title2.weight(.semibold))
            .foregroundStyle(leading(counts).mochaInk)
            .widgetAccentable()
            .widgetLabel(counts.blocked > 0 ? String(localized: "Blocked") : String(localized: "Agents"))
    }

    /// "1! · 3 running", the first figure being the blocked and failed.
    private func inline(_ counts: WatchSnapshot.Counts) -> some View {
        let urgent = counts.blocked + counts.error
        let running = String(localized: "\(counts.working) running")
        let line = if urgent > 0 {
            "\(urgent)! · \(running)"
        } else if counts.working > 0 {
            running
        } else {
            String(localized: "\(active(counts)) active")
        }
        return Text(line)
    }

    private func rectangular(_ snapshot: WatchSnapshot) -> some View {
        let counts = snapshot.counts
        return VStack(alignment: .leading, spacing: 1) {
            Text("Agents").font(.headline).widgetAccentable()
            HStack(spacing: 8) {
                tally(counts.blocked, .blocked, String(localized: "Blocked"))
                if counts.error > 0 { tally(counts.error, .error, String(localized: "Error")) }
                tally(counts.working, .working, String(localized: "Working"))
                tally(counts.done, .done, String(localized: "Done"))
            }
            .privacySensitive()
            Text("Hosts connected: \(snapshot.hostHealth.connectedHosts)")
                .font(.caption2)
                .foregroundStyle(WatchAgentStatus.idle.mochaInk)
                .privacySensitive()
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func tally(_ count: Int, _ status: WatchAgentStatus, _ name: String) -> some View {
        HStack(spacing: 2) {
            Image(systemName: status.symbolName)
            Text(count, format: .number).monospacedDigit()
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(status.mochaInk)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name)
        .accessibilityValue(Text(count, format: .number))
    }
}
