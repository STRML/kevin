import Foundation

/// What each complication draws from a snapshot. Both ends compare signatures
/// so WidgetKit's budget is spent only when a face would change.
struct WatchComplicationSignature: Equatable, Sendable {
    struct NeedsYou: Equatable, Sendable {
        let attentionCount: Int
        let blocked: Int
        let error: Int
        let done: Int
        let topTitles: [String]
    }

    struct Agents: Equatable, Sendable {
        let counts: WatchSnapshot.Counts
        let connectedHosts: Int
    }

    struct UsageLimits: Equatable, Sendable {
        /// Window ids repeat across Hosts and programs.
        let hostID: UUID
        let limitsID: String
        let windowID: String
        let usedPercent: Double?
        let resetsAt: Date?
    }

    let needsYou: NeedsYou
    let agents: Agents
    let usage: UsageWidgetSnapshot.Summary?
    let usageLimits: UsageLimits?

    static func from(_ snapshot: WatchSnapshot, now: Date) -> Self {
        let pressure = snapshot.usage.flatMap {
            UsageLimitsPick.highestPressureAcrossHosts(snapshot: $0, now: now)
        }
        return Self(
            needsYou: NeedsYou(
                attentionCount: snapshot.attentionCount, blocked: snapshot.counts.blocked,
                error: snapshot.counts.error, done: snapshot.counts.done,
                topTitles: snapshot.actionItems.prefix(2).map(\.displayTitle)),
            agents: Agents(counts: snapshot.counts, connectedHosts: snapshot.hostHealth.connectedHosts),
            usage: snapshot.usage.flatMap { UsageWidgetScope(snapshot: $0, hostID: nil)?.total(.today) },
            usageLimits: pressure.map {
                UsageLimits(
                    hostID: $0.host.id, limitsID: $0.limits.id, windowID: $0.window.id,
                    usedPercent: $0.window.usedPercent, resetsAt: $0.window.resetsAt)
            })
    }

    /// The widget kinds to reload; all of them with nothing to compare.
    func changedKinds(since previous: Self?) -> [String] {
        [
            (WatchWidgetKinds.needsYou, needsYou != previous?.needsYou),
            (WatchWidgetKinds.agents, agents != previous?.agents),
            (WatchWidgetKinds.usage, previous == nil || usage != previous?.usage),
            (WatchWidgetKinds.usageLimits, previous == nil || usageLimits != previous?.usageLimits),
        ]
        .filter(\.1)
        .map(\.0)
    }
}
