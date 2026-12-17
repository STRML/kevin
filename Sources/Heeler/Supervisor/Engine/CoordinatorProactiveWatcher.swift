import Foundation

struct CoordinatorProactiveAlert: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case blocked
        case error
        case done
    }

    let agentID: ConsoleAgent.ID
    let kind: Kind
    let status: AgentStatus
    let fingerprintOrEpoch: String
    let spokenText: String
}

struct CoordinatorProactiveSignature: Equatable, Hashable, Sendable {
    let agentID: ConsoleAgent.ID
    let kind: CoordinatorProactiveAlert.Kind
    let statusRaw: String
    let fingerprintOrEpoch: String
}

/// Foreground-only watcher for blocked prompts, errors, and finished turns.
/// The first snapshot after launch or reconnect only establishes a baseline,
/// and an alert repeats only after the agent leaves the alerting state or the
/// prompt fingerprint / turn epoch changes. Evaluation is synchronous and
/// never waits on ActionQueue enrichment.
@MainActor
final class CoordinatorProactiveWatcher {
    private let bridge: CoordinatorConsoleBridge
    private(set) var isForeground: Bool
    private(set) var isUserTurnActive = false

    private var knownConnectedHosts: Set<Host.ID> = []
    private var baselinedHosts: Set<Host.ID> = []
    private var announced: [ConsoleAgent.ID: CoordinatorProactiveSignature] = [:]

    init(bridge: CoordinatorConsoleBridge, isForeground: Bool = false) {
        self.bridge = bridge
        self.isForeground = isForeground
    }

    func setForeground(_ foreground: Bool) {
        guard foreground != isForeground else { return }
        isForeground = foreground
        if !foreground { reset() }
    }

    func setActiveUserTurn(_ active: Bool) {
        isUserTurnActive = active
    }

    /// Evaluates the current bridge snapshot and returns alerts that should be
    /// announced now. Updates dedupe state even when alerts are dropped.
    func refresh() -> [CoordinatorProactiveAlert] {
        guard isForeground else {
            reset()
            return []
        }

        let connected = bridge.connectedHostIDs
        for hostID in knownConnectedHosts.subtracting(connected) {
            baselinedHosts.remove(hostID)
            announced = announced.filter { $0.key.hostID != hostID }
        }
        knownConnectedHosts = connected

        let agents = bridge.agents
        let liveIDs = Set(agents.map(\.id))
        announced = announced.filter { liveIDs.contains($0.key) }

        let kindLabels = Self.kindLabels(for: agents)
        var alerts: [CoordinatorProactiveAlert] = []
        var hostsWithInventory: Set<Host.ID> = []

        for agent in agents {
            guard connected.contains(agent.hostID) else { continue }
            hostsWithInventory.insert(agent.hostID)
            let kindLabel = kindLabels[agent.id] ?? "agent"
            let signature = signature(for: agent)
            if !baselinedHosts.contains(agent.hostID) {
                announced[agent.id] = signature
                continue
            }
            guard let signature else {
                announced[agent.id] = nil
                continue
            }
            if announced[agent.id] == signature {
                continue
            }
            if let previous = announced[agent.id],
                previous.kind == signature.kind,
                previous.statusRaw == signature.statusRaw,
                !previous.fingerprintOrEpoch.hasPrefix("fp:"),
                signature.fingerprintOrEpoch.hasPrefix("fp:")
            {
                announced[agent.id] = signature
                continue
            }
            announced[agent.id] = signature
            guard !isUserTurnActive else { continue }
            alerts.append(alert(for: agent, signature: signature, kindLabel: kindLabel))
        }

        for hostID in hostsWithInventory where !baselinedHosts.contains(hostID) {
            baselinedHosts.insert(hostID)
        }
        return alerts
    }

    private func reset() {
        knownConnectedHosts.removeAll()
        baselinedHosts.removeAll()
        announced.removeAll()
    }

    private func signature(for agent: ConsoleAgent) -> CoordinatorProactiveSignature? {
        let status = agent.agent.status
        let kind: CoordinatorProactiveAlert.Kind
        if status == .blocked {
            kind = .blocked
        } else if status == .done {
            kind = .done
        } else if status == .error {
            kind = .error
        } else {
            return nil
        }
        let item = bridge.actionQueueItems.first(where: { $0.id == agent.id })
        return CoordinatorProactiveSignature(
            agentID: agent.id,
            kind: kind,
            statusRaw: status.rawValue,
            fingerprintOrEpoch: fingerprintOrEpoch(for: agent, item: item, kind: kind))
    }

    private func fingerprintOrEpoch(
        for agent: ConsoleAgent,
        item: ActionQueueItem?,
        kind: CoordinatorProactiveAlert.Kind
    ) -> String {
        if let item {
            switch item.prompt.state {
            case .dialog(_, _, _, _, let fingerprint, _, _, _):
                return fingerprintKey(fingerprint)
            case .generic(_, _, _, let fingerprint, _):
                return fingerprintKey(fingerprint)
            case .idle, .loading, .needsTerminal, .failed:
                break
            }
            if kind != .done, let activity = item.lastActivityAt {
                return "at:\(Int(activity.timeIntervalSince1970))"
            }
        }
        if let sequence = agent.agent.stateChangeSeq {
            return "seq:\(sequence)"
        }
        return "rev:\(agent.agent.revision)"
    }

    private func fingerprintKey(_ fingerprint: DialogFingerprint) -> String {
        "fp:\(fingerprint.value):r:\(fingerprint.requestLines ?? "-"):a:\(fingerprint.ruleLines ?? "-")"
    }

    private func alert(
        for agent: ConsoleAgent,
        signature: CoordinatorProactiveSignature,
        kindLabel: String
    ) -> CoordinatorProactiveAlert {
        let hostName = bridge.hosts.first(where: { $0.id == agent.hostID })?.hostName ?? "A Host"
        let spokenText: String
        switch signature.kind {
        case .blocked:
            spokenText = "\(kindLabel) on \(hostName) is blocked and needs you."
        case .error:
            spokenText = "\(kindLabel) on \(hostName) reported an error."
        case .done:
            spokenText = "\(kindLabel) on \(hostName) finished its turn."
        }
        return CoordinatorProactiveAlert(
            agentID: signature.agentID,
            kind: signature.kind,
            status: agent.agent.status,
            fingerprintOrEpoch: signature.fingerprintOrEpoch,
            spokenText: spokenText)
    }

    private static func kindLabels(for agents: [ConsoleAgent]) -> [ConsoleAgent.ID: String] {
        var counts: [String: Int] = [:]
        var labels: [ConsoleAgent.ID: String] = [:]
        for agent in agents {
            let mapped = CoordinatorWorldSnapshot.mappedAgentKind(for: agent.agent.kind)
            let ordinal = (counts[mapped] ?? 0) + 1
            counts[mapped] = ordinal
            labels[agent.id] = "\(mapped) \(ordinal)"
        }
        return labels
    }
}
