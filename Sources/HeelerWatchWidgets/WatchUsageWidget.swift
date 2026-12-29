import SwiftUI
import WidgetKit

struct WatchUsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: WatchWidgetKinds.usage, provider: WatchSnapshotProvider()) { entry in
            WatchUsageView(entry: entry)
                .containerBackground(for: .widget) {}
        }
        .configurationDisplayName("Usage")
        .description("Today's Usage across your Hosts.")
        .supportedFamilies(WidgetFamily.watchComplications)
    }
}

private struct WatchUsageView: View {
    let entry: WatchSnapshotEntry
    @Environment(\.widgetFamily) private var family
    @Environment(\.locale) private var locale

    var body: some View {
        if let snapshot = entry.current {
            // An empty scope totals $0, which would read as a real figure.
            if let usage = snapshot.usage, let scope = UsageWidgetScope(snapshot: usage, hostID: nil),
                !scope.isEmpty
            {
                figures(scope)
            } else {
                WatchMutedView.noData
            }
        } else {
            WatchMutedView.stale
        }
    }

    @ViewBuilder
    private func figures(_ scope: UsageWidgetScope) -> some View {
        let total = scope.total(.today)
        switch family {
        case .accessoryCorner:
            fitted(total, size: 17)
                .widgetAccentable()
                .widgetLabel(total.cost == nil ? String(localized: "Tokens") : UsageWidgetText.range(.today))
        case .accessoryInline:
            Label(UsageWidgetText.inline(figure(total), range: .today), systemImage: "chart.bar.fill")
                .privacySensitive()
        case .accessoryRectangular:
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Image(systemName: "chart.bar.fill")
                    Text(UsageWidgetText.range(.today)).fontWeight(.semibold)
                    Text("· \(scope.title)").foregroundStyle(WatchAgentStatus.idle.mochaInk)
                }
                .font(.caption)
                .widgetAccentable()
                fitted(total, size: 22)
                Text(total.cost == nil
                    ? String(localized: "Tokens")
                    : UsageWidgetText.tokens(total.tokens, locale: locale))
                    .font(.caption2)
                    .foregroundStyle(WatchAgentStatus.idle.mochaInk)
                    .privacySensitive()
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: .leading)
        default:
            ZStack {
                AccessoryWidgetBackground()
                VStack(spacing: 0) {
                    Image(systemName: "chart.bar.fill")
                        .font(.system(size: 10, weight: .semibold))
                    fitted(total, size: 15)
                    Text(total.cost == nil ? String(localized: "Tokens") : UsageWidgetText.rangeShort(.today))
                        .font(.system(size: 9))
                        .foregroundStyle(WatchAgentStatus.idle.mochaInk)
                }
                .lineLimit(1)
                .padding(.horizontal, 4)
            }
        }
    }

    /// The cost, or the token count when nothing could be priced.
    private func figure(_ total: UsageWidgetSnapshot.Summary) -> String {
        total.cost == nil
            ? UsageWidgetText.tokens(total.tokens, locale: locale)
            : UsageWidgetText.short(total, metric: .cost, locale: locale)
    }

    /// The longest form of the figure that fits, so it never truncates.
    private func fitted(_ total: UsageWidgetSnapshot.Summary, size: CGFloat) -> some View {
        let variants = total.cost == nil
            ? [UsageWidgetText.short(total, metric: .tokens, locale: locale)]
            : UsageWidgetText.costVariants(total.cost, locale: locale)
        return ViewThatFits(in: .horizontal) {
            ForEach(variants, id: \.self) { Text($0).fixedSize() }
            Text(variants.last ?? "").minimumScaleFactor(0.5)
        }
        .font(.system(size: size, weight: .semibold).monospacedDigit())
        .lineLimit(1)
        .privacySensitive()
    }
}
