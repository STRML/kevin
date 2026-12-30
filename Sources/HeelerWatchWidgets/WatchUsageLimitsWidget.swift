import SwiftUI
import WidgetKit

struct WatchUsageLimitsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(
            kind: WatchWidgetKinds.usageLimits, provider: WatchSnapshotProvider(ticks: Self.ticks)
        ) { entry in
            WatchUsageLimitsView(entry: entry)
                .containerBackground(for: .widget) {}
        }
        .configurationDisplayName("Usage Limits")
        .description("The Usage Limit closest to full.")
        .supportedFamilies(WidgetFamily.watchComplications)
    }

    /// The reset, and each minute before it while the countdown shows minutes.
    private nonisolated static func ticks(_ snapshot: WatchSnapshot, now: Date) -> [Date] {
        guard
            let reset = snapshot.usage.flatMap({
                UsageLimitsPick.highestPressureAcrossHosts(snapshot: $0, now: now)?.window.resetsAt
            })
        else { return [] }
        guard reset.timeIntervalSince(now) < 86_400 else { return [reset] }
        return [reset] + (1..<30).map { now.addingTimeInterval(TimeInterval($0 * 60)) }
    }
}

private struct WatchUsageLimitsView: View {
    let entry: WatchSnapshotEntry
    @Environment(\.widgetFamily) private var family

    private typealias Reading = (
        host: UsageWidgetSnapshot.Host, limits: UsageWidgetSnapshot.Limits, window: UsageWidgetSnapshot.Window
    )

    var body: some View {
        if let snapshot = entry.current {
            if let reading = snapshot.usage.flatMap({
                UsageLimitsPick.highestPressureAcrossHosts(snapshot: $0, now: entry.date)
            }) {
                figures(reading)
            } else {
                WatchMutedView.noData
            }
        } else {
            WatchMutedView.stale
        }
    }

    @ViewBuilder
    private func figures(_ reading: Reading) -> some View {
        let used = min(max(reading.window.usedPercent ?? 0, 0), 100)
        let percent = UsageWidgetText.percent(reading.window.usedPercent)
        let tint = AgentUsageStyle.color(for: reading.limits.program)
        switch family {
        case .accessoryCorner:
            Text(percent)
                .font(.title3.weight(.semibold).monospacedDigit())
                .privacySensitive()
                .widgetLabel {
                    Gauge(value: used, in: 0...100) {
                        Text(mark(reading.limits))
                    }
                    .tint(tint)
                    .privacySensitive()
                }
        case .accessoryInline:
            Text(verbatim: inline(reading, percent: percent))
                .privacySensitive()
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 2) {
                Text(reading.limits.title)
                    .font(.headline)
                    .widgetAccentable()
                    .privacySensitive()
                Gauge(value: used, in: 0...100) {
                    Text(reading.window.name)
                }
                .gaugeStyle(.accessoryLinearCapacity)
                .labelsHidden()
                .tint(tint)
                .privacySensitive()
                HStack {
                    Text("\(percent) used")
                    Spacer(minLength: 4)
                    if let countdown = countdown(reading.window) {
                        Text("resets in \(countdown)")
                            .foregroundStyle(WatchAgentStatus.idle.mochaInk)
                    }
                }
                .font(.caption2.monospacedDigit())
                .privacySensitive()
            }
            .lineLimit(1)
        default:
            Gauge(value: used, in: 0...100) {
                Text(mark(reading.limits))
            } currentValueLabel: {
                VStack(spacing: 0) {
                    Text(mark(reading.limits))
                        .font(.system(size: 9, weight: .medium))
                    Text(percent)
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                }
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            }
            .gaugeStyle(.accessoryCircularCapacity)
            .tint(tint)
            .privacySensitive()
        }
    }

    private func countdown(_ window: UsageWidgetSnapshot.Window) -> String? {
        window.resetsAt.map { UsageWidgetText.countdown(to: $0, now: entry.date) }
    }

    /// "Claude 72% · 1h 40m".
    private func inline(_ reading: Reading, percent: String) -> String {
        let name = switch reading.limits.program {
        case "claude": "Claude"
        case "codex": "Codex"
        case "agy": "Antigravity"
        default: reading.limits.name
        }
        let figure = "\(name) \(percent)"
        return countdown(reading.window).map { "\(figure) · \($0)" } ?? figure
    }

    /// Two letters for the sizes with no room for a program's name.
    private func mark(_ limits: UsageWidgetSnapshot.Limits) -> String {
        switch limits.program {
        case "claude": "CC"
        case "codex": "CX"
        case "agy": "AG"
        default: String(limits.name.prefix(2)).uppercased()
        }
    }
}
