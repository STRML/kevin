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
    private var dispatched: [ConsoleAgent.ID: DispatchedPrompt] = [:]

    static let dispatchedPromptTTL: TimeInterval = 30 * 60
    static let reportBackPreviewLimit = 160

    private struct DispatchedPrompt {
        let sentAt: Date
        let baseline: CoordinatorProactiveSignature?
    }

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

    /// Remembers that Kev just sent a prompt to `agentID` so its next
    /// blocked, error, or finished state is reported back by voice. The
    /// signature at send time is the baseline, so a stale `.done` from the
    /// previous turn does not count.
    func noteDispatchedPrompt(agentID: ConsoleAgent.ID, now: Date = Date()) {
        let baseline = bridge.agents.first(where: { $0.id == agentID }).flatMap { signature(for: $0) }
        dispatched[agentID] = DispatchedPrompt(sentAt: now, baseline: baseline)
    }

    var dispatchedAgentIDs: Set<ConsoleAgent.ID> {
        Set(dispatched.keys)
    }

    /// Returns one terse report-back per dispatched agent that reached a new
    /// blocked, error, or finished state, and stops tracking it. Holds every
    /// report while a user turn is active so Kev never talks over the user.
    func takeReportBacks(now: Date = Date()) -> [CoordinatorProactiveAlert] {
        dispatched = dispatched.filter { now.timeIntervalSince($0.value.sentAt) < Self.dispatchedPromptTTL }
        guard !isUserTurnActive, !dispatched.isEmpty else { return [] }
        let agents = bridge.agents
        let connected = bridge.connectedHostIDs
        let kindLabels = Self.kindLabels(for: agents)
        var reports: [CoordinatorProactiveAlert] = []
        for agent in agents {
            guard let entry = dispatched[agent.id],
                connected.contains(agent.hostID),
                let current = signature(for: agent),
                current != entry.baseline
            else { continue }
            dispatched[agent.id] = nil
            reports.append(
                reportBack(
                    for: agent,
                    signature: current,
                    kindLabel: kindLabels[agent.id] ?? "agent"))
        }
        return reports
    }

    private func reportBack(
        for agent: ConsoleAgent,
        signature: CoordinatorProactiveSignature,
        kindLabel: String
    ) -> CoordinatorProactiveAlert {
        let preview = bridge.lastMessagePreview(for: agent).map { Self.speakablePreview($0.text) } ?? ""
        let spokenText: String
        switch (signature.kind, preview.isEmpty) {
        case (.done, true):
            spokenText = "\(kindLabel) finished."
        case (.done, false):
            spokenText = "\(kindLabel) finished: \(preview)"
        case (.blocked, true):
            spokenText = "\(kindLabel) is blocked and needs you."
        case (.blocked, false):
            spokenText = "\(kindLabel) needs you: \(preview)"
        case (.error, true):
            spokenText = "\(kindLabel) hit an error."
        case (.error, false):
            spokenText = "\(kindLabel) hit an error: \(preview)"
        }
        return CoordinatorProactiveAlert(
            agentID: signature.agentID,
            kind: signature.kind,
            status: agent.agent.status,
            fingerprintOrEpoch: signature.fingerprintOrEpoch,
            spokenText: spokenText)
    }

    /// Collapses whitespace and keeps the first sentence, cut at a word
    /// boundary when it runs past `reportBackPreviewLimit`.
    static func speakablePreview(_ text: String) -> String {
        let collapsed = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let firstSentence = sentenceEnd(in: collapsed).map { String(collapsed[...$0]) } ?? collapsed
        guard firstSentence.count > reportBackPreviewLimit else { return firstSentence }
        let prefix = firstSentence.prefix(reportBackPreviewLimit)
        let cut = prefix.lastIndex(of: " ").map { prefix[..<$0] } ?? prefix
        return cut.trimmingCharacters(in: .punctuationCharacters.union(.whitespaces)) + "..."
    }

    private static func sentenceEnd(in text: String) -> String.Index? {
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            if ".!?".contains(text[index]), next == text.endIndex || text[next] == " " {
                return index
            }
            index = next
        }
        return nil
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
        if kind == .blocked,
           let item,
           case .idle = item.prompt.state,
           CoordinatorWorldSnapshot.mappedAgentKind(for: agent.agent.kind) == "claude"
        {
            return nil
        }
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
