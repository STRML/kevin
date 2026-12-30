import SwiftUI

struct WatchUsageView: View {
    let store: WatchAppStore
    @Environment(\.locale) private var locale

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { context in
            let usage = store.snapshot?.usage
            let scope = usage.flatMap { UsageWidgetScope(snapshot: $0, hostID: nil) }
            let limitHosts = usage.map { activeLimitHosts(in: $0, now: context.date) } ?? []

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !store.isPhoneReachable || store.isStale(at: context.date) || store.isSyncing {
                        WatchConnectionStatusPill(store: store)
                    }

                    if let scope, !scope.isEmpty {
                        totalsCard(scope: scope, now: context.date)
                    }

                    if !limitHosts.isEmpty {
                        limitsSection(hosts: limitHosts, now: context.date)
                    } else if let scope, !scope.isEmpty {
                        Text(UsageWidgetText.noLimits)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }

                    if (scope == nil || scope?.isEmpty == true) && limitHosts.isEmpty {
                        emptyState
                    }
                }
                .padding(.horizontal, 4)
                .padding(.bottom, 8)
            }
            .navigationTitle("Usage")
        }
    }

    private func totalsCard(scope: UsageWidgetScope, now: Date) -> some View {
        let today = scope.total(.today)
        let last7 = scope.total(.last7Days)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(scope.title)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let coverage = scope.coverage {
                    Text(coverage)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            summaryRow(label: UsageWidgetText.range(.today), summary: today)
            summaryRow(label: UsageWidgetText.rangeShort(.last7Days), summary: last7)

            if let updatedAt = scope.updatedAt {
                Text(UsageWidgetText.updated(updatedAt, now: now))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
    }

    private func summaryRow(label: String, summary: UsageWidgetSnapshot.Summary) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            VStack(alignment: .trailing, spacing: 1) {
                Text(UsageWidgetText.short(summary, metric: .cost, locale: locale))
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                Text(UsageWidgetText.tokens(summary.tokens, locale: locale))
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private func limitsSection(hosts: [HostActiveLimits], now: Date) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Rate Limits")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)

            ForEach(hosts) { host in
                VStack(alignment: .leading, spacing: 6) {
                    Text(host.name)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)

                    ForEach(host.entries) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(AgentUsageStyle.color(for: entry.limits.program))
                                    .frame(width: 6, height: 6)
                                    .accessibilityHidden(true)
                                Text(entry.limits.title)
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                            }

                            ForEach(entry.windows) { window in
                                limitWindowRow(
                                    window: window,
                                    program: entry.limits.program,
                                    now: now)
                            }
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private func limitWindowRow(
        window: UsageWidgetSnapshot.Window,
        program: String,
        now: Date
    ) -> some View {
        let percent = window.usedPercent ?? 0
        let fraction = min(max(percent / 100, 0), 1)
        let barColor = pressureColor(percent: percent, program: program)

        return VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Text(window.name)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(UsageWidgetText.percent(window.usedPercent))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(barColor)
                    .monospacedDigit()
            }

            ProgressView(value: fraction)
                .tint(barColor)
                .accessibilityLabel(window.name)
                .accessibilityValue(UsageWidgetText.percent(window.usedPercent))

            if let reset = window.resetsAt {
                Text("Resets \(AgentUsageStyle.countdown(to: reset, now: now, locale: locale))")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "chart.bar")
                .font(.title3)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("No usage data")
                .font(.headline)
            Text("Usage appears after your iPhone syncs.")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                Task { await store.refresh(enrichAgentID: nil) }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
                    .font(.caption)
            }
            .buttonStyle(.bordered)
            .disabled(!store.isPhoneReachable || store.isSyncing)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 12)
    }

    private func pressureColor(percent: Double, program: String) -> Color {
        if percent >= 90 {
            return WatchAgentStatus.blocked.mochaInk
        }
        if percent >= 75 {
            return WatchAgentStatus.working.mochaInk
        }
        return AgentUsageStyle.color(for: program)
    }

    private func activeLimitHosts(in snapshot: UsageWidgetSnapshot, now: Date) -> [HostActiveLimits] {
        snapshot.hosts.compactMap { host in
            let entries = host.limits.compactMap { limits -> LimitsEntry? in
                guard limits.leftOut == nil else { return nil }
                let windows = limits.windows.filter { !$0.isExpired(at: now) && $0.usedPercent != nil }
                guard !windows.isEmpty else { return nil }
                return LimitsEntry(limits: limits, windows: windows)
            }
            guard !entries.isEmpty else { return nil }
            return HostActiveLimits(id: host.id, name: host.name, entries: entries)
        }
    }

    private struct HostActiveLimits: Identifiable {
        let id: UUID
        let name: String
        let entries: [LimitsEntry]
    }

    private struct LimitsEntry: Identifiable {
        let limits: UsageWidgetSnapshot.Limits
        let windows: [UsageWidgetSnapshot.Window]
        var id: String { limits.id }
    }
}
