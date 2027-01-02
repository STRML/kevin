import Foundation
import WidgetKit

/// Keeps the blocked Agents widget in step with the Console's Agents.
@MainActor
final class ActionQueueWidgetPublisher {
    /// How old an unchanged snapshot's time may grow before it is written again.
    nonisolated static let refreshInterval: TimeInterval = 15 * 60

    private let store: ActionQueueWidgetSnapshotStore
    private let reloadTimelines: @MainActor () -> Void
    private var published: ActionQueueWidgetSnapshot?

    init(
        store: ActionQueueWidgetSnapshotStore = ActionQueueWidgetSnapshotStore(),
        reloadTimelines: @escaping @MainActor () -> Void = {
            WidgetCenter.shared.reloadTimelines(ofKind: ActionQueueWidgetSnapshotStore.kind)
        }
    ) {
        self.store = store
        self.reloadTimelines = reloadTimelines
    }

    /// Call with every Agent after each inventory or status change.
    func publish(_ agents: [ConsoleAgent], now: Date = .now) {
        let next = ActionQueueWidgetSnapshot(agents: agents, asOf: now)
        guard needsWrite(next) else { return }
        do {
            try store.write(next)
        } catch {
            AppLog.event(
                .warn, .app, "Blocked Agents widget not updated",
                fields: ["error": String(describing: type(of: error)), "code": "\((error as NSError).code)"])
            return
        }
        published = next
        reloadTimelines()
    }

    private func needsWrite(_ next: ActionQueueWidgetSnapshot) -> Bool {
        guard let published else { return true }
        return published.blockedCount != next.blockedCount || published.agentKinds != next.agentKinds
            || abs(next.asOf.timeIntervalSince(published.asOf)) >= Self.refreshInterval
    }
}

extension ActionQueueWidgetSnapshot {
    /// Counts every blocked Agent and names only programs the app knows: a
    /// Host's own text for a kind never reaches the widget.
    init(agents: [ConsoleAgent], asOf: Date) {
        let blocked = agents.filter { $0.agent.status == .blocked }
        self.init(
            blockedCount: blocked.count,
            agentKinds: Set(blocked.compactMap { SupportedAgentKind(rawValue: $0.agent.kind)?.displayName }).sorted(),
            asOf: asOf)
    }
}
