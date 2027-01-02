import Foundation
import Observation
import SwiftUI

/// Which 5-hour and weekly Usage Limits windows are past the user's
/// threshold. A dismissed alert stays away until its window resets.
@MainActor
@Observable
final class AgentUsageThresholdAlerts {
    struct Alert: Identifiable, Equatable {
        let id: String
        let hostName: String
        let title: String
        let windowName: String
        let usedPercent: Double
        let resetsAt: Date?
        /// When a dismissal ends if the program names no reset.
        let durationMinutes: Int
    }

    static let shared = AgentUsageThresholdAlerts()
    nonisolated static let choices = [50, 70, 80, 90, 95]
    private nonisolated static let defaultThreshold = 80
    private nonisolated static let windowMinutes: Set<Int> = [300, 10_080]
    /// Programs recompute a reset on every read, which moves it a little.
    private nonisolated static let resetTolerance: TimeInterval = 5 * 60
    private nonisolated static let thresholdKey = "usage.limitAlerts.threshold"
    private nonisolated static let dismissedKey = "usage.limitAlerts.dismissed"

    @ObservationIgnored private let defaults: UserDefaults
    /// Percent used that alerts; nil turns alerts off.
    var threshold: Int? {
        didSet { defaults.set(threshold ?? 0, forKey: Self.thresholdKey) }
    }
    /// Each dismissed alert's window end.
    private var dismissed: [String: Date] {
        didSet { defaults.set(dismissed, forKey: Self.dismissedKey) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let stored = defaults.object(forKey: Self.thresholdKey) as? Int ?? Self.defaultThreshold
        threshold = Self.choices.contains(stored) ? stored : stored == 0 ? nil : Self.defaultThreshold
        dismissed = defaults.dictionary(forKey: Self.dismissedKey) as? [String: Date] ?? [:]
    }

    /// The alerts to show, the fullest window first.
    func alerts(in hosts: [AgentUsageScope.IncludedHost], now: Date) -> [Alert] {
        guard let threshold else { return [] }
        return hosts
            .flatMap { Self.crossings(in: $0, threshold: threshold, now: now) }
            .filter { !isDismissed($0, now: now) }
            .sorted { ($0.usedPercent, $1.id) > ($1.usedPercent, $0.id) }
    }

    func dismiss(_ alert: Alert, now: Date) {
        var kept = dismissed.filter { $0.value.addingTimeInterval(Self.resetTolerance) > now }
        kept[alert.id] = alert.resetsAt ?? now.addingTimeInterval(TimeInterval(alert.durationMinutes) * 60)
        dismissed = kept
    }

    private func isDismissed(_ alert: Alert, now: Date) -> Bool {
        guard let end = dismissed[alert.id] else { return false }
        guard let resetsAt = alert.resetsAt else { return now < end }
        return resetsAt <= end.addingTimeInterval(Self.resetTolerance)
    }

    private static func crossings(
        in host: AgentUsageScope.IncludedHost, threshold: Int, now: Date
    ) -> [Alert] {
        AgentUsageLimitsCard.readings(for: host.report).flatMap { card -> [Alert] in
            guard case .limits(_, let program, let account, let limits) = card,
                limits.state == "ok" || limits.state == "throttled"
            else { return [] }
            let name = AgentUsageReport.Program.displayName(for: program)
            return (limits.windows ?? []).compactMap { window in
                guard let minutes = window.durationMinutes, windowMinutes.contains(minutes),
                    let used = window.usedPercent, used >= Double(threshold), !window.expired
                else { return nil }
                let resetsAt = AgentUsageLimitsView.date(window.resetsAt)
                if let resetsAt, resetsAt <= now { return nil }
                return Alert(
                    id: [host.id.uuidString, card.id, window.id, "\(threshold)"].joined(separator: "|"),
                    hostName: host.name, title: account.map { "\(name) · \($0)" } ?? name,
                    windowName: AgentUsageLimitsView.windowName(window, program: program),
                    usedPercent: used, resetsAt: resetsAt, durationMinutes: minutes)
            }
        }
    }
}

/// The windows past the threshold, over the Usage figures.
struct AgentUsageThresholdBanner: View {
    let hosts: [AgentUsageScope.IncludedHost]
    var alerts = AgentUsageThresholdAlerts.shared
    @Environment(\.locale) private var locale

    var body: some View {
        // A window that resets while the page is open takes its alert along.
        TimelineView(.everyMinute) { context in
            VStack(spacing: 8) {
                ForEach(alerts.alerts(in: hosts, now: context.date)) { row($0, now: context.date) }
            }
        }
    }

    private func row(_ alert: AgentUsageThresholdAlerts.Alert, now: Date) -> some View {
        HStack(alignment: .center, spacing: 11) {
            Image(systemName: "gauge.with.dots.needle.67percent")
                .foregroundStyle(.orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                let used = (alert.usedPercent / 100).formatted(.percent.precision(.fractionLength(0)).locale(locale))
                Text("\(alert.title) · \(alert.windowName): \(used) used")
                    .font(.subheadline.weight(.semibold))
                Group {
                    if let resetsAt = alert.resetsAt {
                        Text("\(alert.hostName) · Resets \(resetsAt.formatted(.relative(presentation: .named).locale(locale)))")
                    } else {
                        Text(alert.hostName)
                    }
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            Button("Dismiss Alert", systemImage: "xmark") { alerts.dismiss(alert, now: now) }
                .labelStyle(.iconOnly)
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, minHeight: 44)
        }
        .padding(.leading, 14)
        .padding(.trailing, 4)
        .padding(.vertical, 6)
        .background(
            Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 24, style: .continuous))
        .padding(.top, 14)
        .accessibilityIdentifier("usage.limitAlert")
    }
}

/// Chooses how full a window gets before the banner says so.
struct AgentUsageThresholdMenu: View {
    @Bindable var alerts = AgentUsageThresholdAlerts.shared
    @Environment(\.locale) private var locale

    var body: some View {
        Menu {
            Picker("Alert When Used", selection: $alerts.threshold) {
                ForEach(AgentUsageThresholdAlerts.choices, id: \.self) { choice in
                    Text((Double(choice) / 100).formatted(.percent.locale(locale))).tag(Optional(choice))
                }
                Text("Off").tag(Int?.none)
            }
        } label: {
            Label("Usage Limit Alerts", systemImage: alerts.threshold == nil ? "bell.slash" : "bell")
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("usage.limitAlerts.menu")
    }
}
