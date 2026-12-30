import Foundation

extension WatchDialogFingerprint {
    init(_ fingerprint: DialogFingerprint) {
        self.init(
            value: fingerprint.value, requestLines: fingerprint.requestLines, ruleLines: fingerprint.ruleLines)
    }
}

extension ActionQueueItem {
    /// The fingerprint of the prompt whose choices the item offers.
    var promptFingerprint: DialogFingerprint? {
        switch prompt.state {
        case .dialog(_, _, _, _, let fingerprint, _, _, _):
            fingerprint
        case .generic(_, _, _, let fingerprint, _):
            fingerprint
        case .idle, .loading, .needsTerminal, .failed:
            nil
        }
    }
}

/// Turns what the Console shows into what the Watch may see: redacted, without
/// message text when the Agents list hides it, and offering only the choices
/// that persist nothing.
@MainActor
enum WatchSnapshotBuilder {
    struct Input {
        var hostIDs: [Host.ID] = []
        var hostStatuses: [Host.ID: EventsSessionStatus] = [:]
        var agents: [ConsoleAgent] = []
        var actionItems: [ActionQueueItem] = []
        var pinned: Set<ConsoleAgent.ID> = []
        var unread: Set<ConsoleAgent.ID> = []
        var lastMessages: [ConsoleAgent.ID: String] = [:]
        var showsLastMessage = true
        var usage: UsageWidgetSnapshot?
    }

    static func build(
        _ input: Input, senderBootID: UUID, sequence: UInt64, generatedAt: Date, confirmedAt: Date
    ) -> WatchSnapshot {
        let agents = summaries(input)
        func count(_ status: WatchAgentStatus) -> Int {
            agents.count { $0.status == status }
        }
        let statuses = input.hostIDs.compactMap { input.hostStatuses[$0] }
        var connected = 0
        var connecting = 0
        var failed = 0
        for status in statuses {
            switch status {
            case .connected: connected += 1
            case .connecting, .reconnecting: connecting += 1
            case .failed: failed += 1
            case .suspended, .ended: break
            }
        }
        return WatchSnapshot(
            senderBootID: senderBootID,
            sequence: sequence,
            generatedAt: generatedAt,
            confirmedAt: confirmedAt,
            hostHealth: WatchHostHealth(
                totalHosts: input.hostIDs.count, connectedHosts: connected,
                connectingHosts: connecting, failedHosts: failed),
            attentionCount: input.actionItems.count,
            counts: WatchSnapshot.Counts(
                blocked: count(.blocked), error: count(.error), working: count(.working),
                done: count(.done), idle: count(.idle)),
            actionItems: input.actionItems.map { actionItem($0, showsLastMessage: input.showsLastMessage) },
            agents: agents,
            usage: input.usage)
    }

    static func sessionToken(_ session: AgentSessionInfo?) -> String? {
        WatchSnapshotCodec.canonicalSessionToken(
            session.map { "\($0.agent)|\($0.kind.rawValue)|\($0.source)|\($0.value)" })
    }

    static func status(_ status: AgentStatus) -> WatchAgentStatus {
        WatchAgentStatus(rawValue: status.rawValue) ?? .unknown
    }

    private static func redact(_ text: String) -> String {
        CoordinatorSecretRedactor.redact(text)
    }

    /// Attention order, pinned first within a tier, otherwise the Console's order.
    private static func summaries(_ input: Input) -> [WatchAgentSummary] {
        let summaries = input.agents.map { agent in
            let status = status(agent.agent.status)
            return WatchAgentSummary(
                id: WatchAgentID(hostID: agent.hostID, paneID: agent.agent.paneID),
                sessionToken: sessionToken(agent.agent.agentSession),
                status: status,
                displayTitle: redact(AgentTerminalView.displayTitle(for: agent)),
                hostName: agent.hostName,
                workspaceSubtitle: agent.workspaceContext.map(redact),
                harnessLabel: AgentKindMark(kind: agent.agent.kind).label,
                isPinned: input.pinned.contains(agent.id),
                isUnread: input.unread.contains(agent.id),
                lastMessagePreview: input.showsLastMessage ? input.lastMessages[agent.id].map(redact) : nil,
                canStop: status == .working,
                canSendPrompt: ConsoleStore.takesWatchPrompt(agent.agent.status))
        }
        return summaries.enumerated()
            .sorted { lhs, rhs in
                (lhs.element.status.attentionRank, lhs.element.isPinned ? 0 : 1, lhs.offset)
                    < (rhs.element.status.attentionRank, rhs.element.isPinned ? 0 : 1, rhs.offset)
            }
            .map(\.element)
    }

    static func actionKind(_ kind: ActionQueueKind) -> WatchActionKind {
        switch kind {
        case .blocked: .blocked
        case .error: .error
        case .done: .done
        }
    }

    private static func actionItem(_ item: ActionQueueItem, showsLastMessage: Bool) -> WatchActionItem {
        // The queue's fallback summary is the Agent's last message.
        let shown = showsLastMessage
            ? item
            : ActionQueueItem(
                agent: item.agent, kind: item.kind, waitingSince: item.waitingSince,
                lastActivityAt: item.lastActivityAt, displayTitle: item.displayTitle,
                harnessLabel: item.harnessLabel, workspaceSubtitle: item.workspaceSubtitle,
                fallbackSummary: nil, prompt: item.prompt, execution: item.execution)
        return WatchActionItem(
            id: WatchAgentID(hostID: item.agent.hostID, paneID: item.agent.agent.paneID),
            sessionToken: sessionToken(item.agent.agent.agentSession),
            kind: actionKind(item.kind),
            displayTitle: redact(item.displayTitle),
            hostName: item.agent.hostName,
            workspaceSubtitle: item.workspaceSubtitle.map(redact),
            harnessLabel: item.harnessLabel,
            waitingSince: item.waitingSince,
            summaryText: redact(shown.summaryText),
            promptState: promptState(shown),
            canSendPrompt: ConsoleStore.takesWatchPrompt(item.agent.agent.status),
            isProcessing: item.isProcessing)
    }

    private static func promptState(_ item: ActionQueueItem) -> WatchPromptState {
        guard item.kind == .blocked else { return .unavailable(reason: "") }
        switch item.prompt.state {
        case .idle, .loading:
            return .loading
        case .dialog(let title, let summary, let detail, _, let fingerprint, _, _, let terminalReason):
            if let terminalReason { return .needsTerminal(reason: redact(terminalReason)) }
            return choicesState(item, title: title, summary: summary, detail: detail, fingerprint: fingerprint)
        case .generic(let title, let excerpt, _, let fingerprint, _):
            return choicesState(item, title: title, summary: nil, detail: excerpt, fingerprint: fingerprint)
        case .needsTerminal(let reason):
            return .needsTerminal(reason: redact(reason))
        case .failed(let message):
            return .unavailable(reason: redact(message))
        }
    }

    private static func choicesState(
        _ item: ActionQueueItem, title: String, summary: String?, detail: String?,
        fingerprint: DialogFingerprint
    ) -> WatchPromptState {
        let choices = CoordinatorSafetyGate.allowedBlockedPromptChoices(item.inlineChoices)
        guard !choices.isEmpty else {
            return .needsTerminal(reason: String(localized: "Open Chat or Terminal to answer this prompt."))
        }
        return .choices(
            title: redact(title),
            summary: summary.map(redact),
            detailExcerpt: detail.map(redact),
            detailTruncated: false,
            choices: choices.map(choice),
            fingerprint: WatchDialogFingerprint(fingerprint))
    }

    private static func choice(_ choice: ActionQueueChoice) -> WatchActionChoice {
        let role: WatchChoiceRole =
            switch choice.role {
            case .approve: .approve
            case .trust: .trust
            case .submit: .submit
            case .answer: .answer
            case .decline: .decline
            case .cancel: .cancel
            case .exitProgram: .exitProgram
            default: .other
            }
        return WatchActionChoice(
            id: choice.id, label: redact(choice.label), compactLabel: redact(choice.compactLabel),
            role: role, isPrimary: choice.isPrimary, isDestructive: choice.isDestructive)
    }
}
