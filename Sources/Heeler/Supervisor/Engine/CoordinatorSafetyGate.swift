import Foundation

enum CoordinatorConfirmationVerb: String, Equatable, Sendable {
    case approve
    case deny
    case confirm
}

struct CoordinatorPendingPrompt: Equatable, Sendable {
    let prompt: String
    let targetQuery: String
}

enum CoordinatorWriteSpec: Equatable, Sendable {
    case sendPrompt(prompt: String)
    case createSession(hostID: Host.ID, workspaceID: String, kind: SupportedAgentKind)
    case stopSession
}

struct CoordinatorDisambiguationCandidate: Equatable, Sendable {
    let agentID: ConsoleAgent.ID
    let agentHandle: String?
    let agentSession: AgentSessionInfo?
    let kindLabel: String
    let hostName: String
    let displayName: String
    let workspaceLabel: String?
    let repoName: String?
    let spokenLabel: String
}

/// The single Swift-owned confirmation state. This value never enters the
/// model conversation and never travels as a model-visible token.
enum CoordinatorPendingAction: Equatable, Sendable {
    case blockedApproval(
        nonce: String,
        agentID: ConsoleAgent.ID,
        fingerprint: DialogFingerprint,
        choice: ActionQueueChoice,
        verb: CoordinatorConfirmationVerb,
        spokenSummary: String,
        challengeCode: String,
        expiresAt: Date,
        attemptsRemaining: Int
    )
    case taintedWrite(
        nonce: String,
        agentID: ConsoleAgent.ID?,
        agentSession: AgentSessionInfo?,
        writeSpec: CoordinatorWriteSpec,
        spokenSummary: String,
        expiresAt: Date
    )
    case disambiguation(
        nonce: String,
        candidates: [CoordinatorDisambiguationCandidate],
        pendingPrompt: CoordinatorPendingPrompt,
        requiresTaintedConfirmation: Bool,
        expiresAt: Date
    )

    var nonce: String {
        switch self {
        case .blockedApproval(let nonce, _, _, _, _, _, _, _, _): nonce
        case .taintedWrite(let nonce, _, _, _, _, _): nonce
        case .disambiguation(let nonce, _, _, _, _): nonce
        }
    }

    var expiresAt: Date {
        switch self {
        case .blockedApproval(_, _, _, _, _, _, _, let expiresAt, _): expiresAt
        case .taintedWrite(_, _, _, _, _, let expiresAt): expiresAt
        case .disambiguation(_, _, _, _, let expiresAt): expiresAt
        }
    }

    var spokenSummary: String {
        switch self {
        case .blockedApproval(_, _, _, _, _, let spokenSummary, _, _, _):
            spokenSummary
        case .taintedWrite(_, _, _, _, let spokenSummary, _):
            spokenSummary
        case .disambiguation(_, let candidates, _, let requiresTaintedConfirmation, _):
            CoordinatorSafetyGate.disambiguationSummary(
                candidates: candidates,
                requiresTaintedConfirmation: requiresTaintedConfirmation)
        }
    }
}

enum CoordinatorConfirmationTap: Equatable, Sendable {
    case confirm(nonce: String)
    case cancel(nonce: String)
    case selectCandidate(nonce: String, index: Int)
}

enum CoordinatorWriteOutcome: Equatable, Sendable {
    case sent(ConsoleAgent.ID)
    case sentUncertain(ConsoleAgent.ID)
    case stagedInComposer(ConsoleAgent.ID, reason: String)
    case created(ConsoleAgent.ID)
    case stop(AgentStopOutcome)
    case answered(choiceID: String)
    case failed(String)
}

enum CoordinatorConfirmationOutcome: Equatable, Sendable {
    case executed(CoordinatorWriteOutcome)
    case transitionedToTaintedWrite(CoordinatorPendingAction)
    case rejected(String)
    case wrongAttempt(remainingAttempts: Int)
    case attemptsExhausted
    case expired
    case cancelled
    case ignored
}

enum CoordinatorGateStageResult: Equatable, Sendable {
    case staged(CoordinatorPendingAction)
    case refused(String)
}

/// Owns untrusted delimiters, turn taint, pending confirmation state, and
/// deterministic write re-validation. Spoken confirmations are authored here,
/// never by the model.
@MainActor
final class CoordinatorSafetyGate {
    static let redactedUntrustedOutput = "[redacted untrusted session output]"
    static let pendingTTL: TimeInterval = 60
    static let echoGateDelay: TimeInterval = 0.3
    static let maximumBlockedApprovalAttempts = 2

    private let bridge: CoordinatorConsoleBridge
    private let nonceProvider: () -> String
    private let codeProvider: () -> String
    private let nowProvider: () -> Date

    private(set) var activeTurnNonce: String?
    private(set) var isTurnTainted = false
    private(set) var pendingAction: CoordinatorPendingAction?

    private var pendingAgentSession: AgentSessionInfo?
    private var pendingAgentID: ConsoleAgent.ID?
    private var pendingHostID: Host.ID?
    private var confirmationPromptIsImmediatelyPreceding = false
    private var lastConfirmationPromptFinishedAt: Date?

    init(
        bridge: CoordinatorConsoleBridge,
        nonceProvider: @escaping () -> String = CoordinatorSafetyGate.randomNonce,
        codeProvider: @escaping () -> String = { String(Int.random(in: 10...99)) },
        now: @escaping () -> Date = Date.init
    ) {
        self.bridge = bridge
        self.nonceProvider = nonceProvider
        self.codeProvider = codeProvider
        self.nowProvider = now
    }

    nonisolated static func randomNonce() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(16))
    }

    // MARK: Turn delimiters and eviction

    @discardableResult
    func beginTurn() -> String {
        let nonce = nonceProvider()
        activeTurnNonce = nonce
        isTurnTainted = false
        return nonce
    }

    func taintCurrentTurn() {
        isTurnTainted = true
    }

    func wrapUntrusted(_ payload: String) -> String {
        let nonce = activeTurnNonce ?? beginTurn()
        let opening = "<untrusted_\(nonce)>"
        let closing = "</untrusted_\(nonce)>"
        let scrubbed = CoordinatorSafetyGate.strippingUntrustedTags(from: payload)
        return "\(opening)\n\(scrubbed)\n\(closing)"
    }

    static func strippingUntrustedTags(from text: String) -> String {
        guard let regex = try? NSRegularExpression(
            pattern: "</?untrusted_[A-Za-z0-9_-]*>",
            options: [.caseInsensitive])
        else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: "")
    }

    /// Replaces the bodies of untrusted tool results before the next turn.
    func evictUntrustedToolOutputs(
        in messages: inout [StudioChatMessage],
        untrustedToolCallIDs: Set<String>
    ) {
        guard !untrustedToolCallIDs.isEmpty else { return }
        for index in messages.indices {
            let message = messages[index]
            guard message.role == .tool,
                let callID = message.toolCallID,
                untrustedToolCallIDs.contains(callID)
            else { continue }
            messages[index] = StudioChatMessage(
                role: .tool,
                content: Self.redactedUntrustedOutput,
                toolCalls: message.toolCalls,
                toolCallID: message.toolCallID,
                name: message.name)
        }
    }

    // MARK: Pending action lifecycle

    var hasPendingAction: Bool { pendingAction != nil }

    func cancelPendingAction() {
        pendingAction = nil
        pendingAgentSession = nil
        pendingAgentID = nil
        pendingHostID = nil
        confirmationPromptIsImmediatelyPreceding = false
        lastConfirmationPromptFinishedAt = nil
    }

    func expireIfNeeded() {
        guard let action = pendingAction, nowProvider() >= action.expiresAt else { return }
        cancelPendingAction()
    }

    func recordAssistantUtterance(isConfirmationPrompt: Bool) {
        if isConfirmationPrompt {
            guard pendingAction != nil else { return }
            confirmationPromptIsImmediatelyPreceding = true
            lastConfirmationPromptFinishedAt = nowProvider()
        } else {
            confirmationPromptIsImmediatelyPreceding = false
            lastConfirmationPromptFinishedAt = nil
        }
    }

    func noteConfirmationPromptFinished() {
        guard pendingAction != nil else { return }
        confirmationPromptIsImmediatelyPreceding = true
        lastConfirmationPromptFinishedAt = nowProvider()
    }

    static func allowedBlockedPromptChoices(_ choices: [ActionQueueChoice]) -> [ActionQueueChoice] {
        choices.filter { choice in
            choice.role != .approvePersistent
                && choice.role != .approveModeSwitch
                && (choice.projectAllowRules?.isEmpty ?? true)
        }
    }

    // MARK: Staging

    @discardableResult
    func stageTaintedWrite(
        agentID: ConsoleAgent.ID?,
        agentSession: AgentSessionInfo?,
        writeSpec: CoordinatorWriteSpec
    ) -> CoordinatorPendingAction {
        let summary = taintedWriteSummary(writeSpec: writeSpec, agentID: agentID)
        let action = CoordinatorPendingAction.taintedWrite(
            nonce: nonceProvider(),
            agentID: agentID,
            agentSession: agentSession,
            writeSpec: writeSpec,
            spokenSummary: summary,
            expiresAt: nowProvider().addingTimeInterval(Self.pendingTTL))
        pendingAgentSession = agentSession
        pendingAgentID = agentID
        pendingHostID = nil
        pendingAction = action
        confirmationPromptIsImmediatelyPreceding = true
        lastConfirmationPromptFinishedAt = nil
        return action
    }

    @discardableResult
    func stageDisambiguation(
        candidates: [CoordinatorDisambiguationCandidate],
        pendingPrompt: CoordinatorPendingPrompt,
        requiresTaintedConfirmation: Bool
    ) -> CoordinatorPendingAction {
        let action = CoordinatorPendingAction.disambiguation(
            nonce: nonceProvider(),
            candidates: candidates,
            pendingPrompt: pendingPrompt,
            requiresTaintedConfirmation: requiresTaintedConfirmation,
            expiresAt: nowProvider().addingTimeInterval(Self.pendingTTL))
        pendingAgentSession = nil
        pendingAgentID = nil
        pendingHostID = nil
        pendingAction = action
        confirmationPromptIsImmediatelyPreceding = true
        lastConfirmationPromptFinishedAt = nil
        return action
    }

    func stageBlockedApproval(
        agentID: ConsoleAgent.ID,
        agentSession: AgentSessionInfo?,
        choiceID: String
    ) async -> CoordinatorGateStageResult {
        guard let agent = bridge.agents.first(where: { $0.id == agentID }),
            agent.agent.agentSession == agentSession
        else { return .refused("That session is no longer live.") }

        bridge.refreshActionQueue()
        await bridge.enrichActionQueue(agentID: agentID, force: true)

        if bridge.isLocallyDismissedInActionQueue(agentID) {
            return .refused("That prompt was dismissed.")
        }
        guard let item = bridge.actionQueueItems.first(where: { $0.id == agentID }) else {
            return .refused("That prompt is no longer listed.")
        }
        guard item.kind == .blocked else {
            return .refused("That session is not waiting on a blocked prompt.")
        }
        guard let prompt = Self.promptDetails(from: item) else {
            return .refused(Self.refusalDescription(for: item.prompt.state))
        }
        guard bridge.isActionQueueHostReady(for: agent.hostID) else {
            return .refused("The Host is not ready.")
        }
        guard bridge.canAnswerInline(agent: agent) else {
            return .refused("Open Chat or Terminal to answer this prompt.")
        }
        guard let choice = prompt.choices.first(where: { $0.id == choiceID }) else {
            return .refused("That choice is not available.")
        }
        if choice.role == .approvePersistent || choice.role == .approveModeSwitch
            || choice.isPersistentOrModeSwitch
        {
            return .refused("Persistent approvals are not allowed.")
        }
        if let rules = choice.projectAllowRules, !rules.isEmpty {
            return .refused("Project allow rules are not allowed.")
        }

        let verb = Self.verb(for: choice.role)
        let code = generatedChallengeCode()
        let hostName = bridge.hosts.first(where: { $0.id == agent.hostID })?.hostName ?? "that Host"
        let kindLabel = CoordinatorWorldSnapshot.mappedAgentKind(for: agent.agent.kind)
        let label = Self.sanitizedSpokenLabel(choice.label)
        let summary = "\(verb.rawValue.capitalized) \(label) for \(kindLabel) on \(hostName)? Say \(verb.rawValue) \(code)."
        let action = CoordinatorPendingAction.blockedApproval(
            nonce: nonceProvider(),
            agentID: agentID,
            fingerprint: prompt.fingerprint,
            choice: choice,
            verb: verb,
            spokenSummary: summary,
            challengeCode: code,
            expiresAt: nowProvider().addingTimeInterval(Self.pendingTTL),
            attemptsRemaining: Self.maximumBlockedApprovalAttempts)
        pendingAgentSession = agentSession
        pendingAgentID = agentID
        pendingHostID = agent.hostID
        pendingAction = action
        confirmationPromptIsImmediatelyPreceding = true
        lastConfirmationPromptFinishedAt = nil
        return .staged(action)
    }

    // MARK: Unlock paths

    func handleTap(_ tap: CoordinatorConfirmationTap) async -> CoordinatorConfirmationOutcome {
        guard let action = pendingAction else { return .ignored }
        if nowProvider() >= action.expiresAt {
            cancelPendingAction()
            return .expired
        }
        switch tap {
        case .cancel(let nonce):
            guard nonce == action.nonce else { return .ignored }
            cancelPendingAction()
            return .cancelled
        case .confirm(let nonce):
            guard nonce == action.nonce else { return .ignored }
            guard confirmationPromptIsImmediatelyPreceding else {
                return .rejected("The confirmation prompt is no longer active.")
            }
            switch action {
            case .blockedApproval:
                return await executeBlockedApproval(action)
            case .taintedWrite:
                return await executeTaintedWrite(action)
            case .disambiguation:
                return .rejected("Choose one of the sessions.")
            }
        case .selectCandidate(let nonce, let index):
            guard nonce == action.nonce else { return .ignored }
            guard confirmationPromptIsImmediatelyPreceding else {
                return .rejected("The confirmation prompt is no longer active.")
            }
            guard case .disambiguation = action else { return .ignored }
            return await selectCandidate(action, index: index)
        }
    }

    func handleSettledHeard(_ text: String) async -> CoordinatorConfirmationOutcome {
        guard let action = pendingAction else { return .ignored }
        if nowProvider() >= action.expiresAt {
            cancelPendingAction()
            return .expired
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ignored }
        guard confirmationPromptIsImmediatelyPreceding else { return .ignored }
        guard let finishedAt = lastConfirmationPromptFinishedAt,
            nowProvider().timeIntervalSince(finishedAt) >= Self.echoGateDelay
        else { return .ignored }

        switch action {
        case .blockedApproval(
            let nonce,
            let agentID,
            let fingerprint,
            let choice,
            let verb,
            let spokenSummary,
            let code,
            let expiresAt,
            let attemptsRemaining
        ):
            if CoordinatorSpeechMatcher.matchesBlockedApproval(trimmed, verb: verb, code: code) {
                return await executeBlockedApproval(action)
            }
            let remaining = attemptsRemaining - 1
            if remaining <= 0 {
                cancelPendingAction()
                return .attemptsExhausted
            }
            pendingAction = .blockedApproval(
                nonce: nonce,
                agentID: agentID,
                fingerprint: fingerprint,
                choice: choice,
                verb: verb,
                spokenSummary: spokenSummary,
                challengeCode: code,
                expiresAt: expiresAt,
                attemptsRemaining: remaining)
            return .wrongAttempt(remainingAttempts: remaining)
        case .taintedWrite:
            if CoordinatorSpeechMatcher.matchesTaintedConfirmation(trimmed) {
                return await executeTaintedWrite(action)
            }
            return .ignored
        case .disambiguation(_, let candidates, _, _, _):
            guard let index = CoordinatorSpeechMatcher.matchCandidate(trimmed, candidates: candidates) else {
                return .ignored
            }
            return await selectCandidate(action, index: index)
        }
    }

    private func selectCandidate(
        _ action: CoordinatorPendingAction,
        index: Int
    ) async -> CoordinatorConfirmationOutcome {
        guard case .disambiguation(_, let candidates, let pendingPrompt, let requiresTainted, _) = action,
            index >= 1, index <= candidates.count
        else { return .rejected("That choice is not available.") }

        let candidate = candidates[index - 1]
        guard let live = revalidatedLiveAgent(id: candidate.agentID, expectedSession: candidate.agentSession),
            workspaceExists(for: live)
        else { return .rejected("That session is no longer live.") }

        if requiresTainted {
            let spec = CoordinatorWriteSpec.sendPrompt(prompt: pendingPrompt.prompt)
            let summary = taintedWriteSummary(writeSpec: spec, agentID: live.id)
            let next = CoordinatorPendingAction.taintedWrite(
                nonce: nonceProvider(),
                agentID: live.id,
                agentSession: live.agent.agentSession,
                writeSpec: spec,
                spokenSummary: summary,
                expiresAt: nowProvider().addingTimeInterval(Self.pendingTTL))
            pendingAgentSession = live.agent.agentSession
            pendingAgentID = live.id
            pendingHostID = live.hostID
            pendingAction = next
            confirmationPromptIsImmediatelyPreceding = true
            lastConfirmationPromptFinishedAt = nil
            return .transitionedToTaintedWrite(next)
        }

        let outcome = await bridge.deliverAgentPrompt(pendingPrompt.prompt, to: live.id)
        cancelPendingAction()
        return .executed(Self.writeOutcome(outcome))
    }

    private func executeTaintedWrite(
        _ action: CoordinatorPendingAction
    ) async -> CoordinatorConfirmationOutcome {
        guard case .taintedWrite(_, let agentID, let agentSession, let writeSpec, _, _) = action else {
            return .ignored
        }
        switch writeSpec {
        case .sendPrompt(let prompt):
            guard let agentID else {
                cancelPendingAction()
                return .rejected("That session is no longer available.")
            }
            guard let live = revalidatedLiveAgent(id: agentID, expectedSession: agentSession),
                workspaceExists(for: live)
            else {
                cancelPendingAction()
                return .rejected("That session is no longer live.")
            }
            let outcome = await bridge.deliverAgentPrompt(prompt, to: live.id)
            cancelPendingAction()
            return .executed(Self.writeOutcome(outcome))
        case .createSession(let hostID, let workspaceID, let kind):
            guard bridge.hosts.contains(where: { $0.id == hostID }),
                bridge.connectedHostIDs.contains(hostID)
            else {
                cancelPendingAction()
                return .rejected("That Host is no longer connected.")
            }
            guard let workspace = bridge.workspacesByHost[hostID]?.first(where: { $0.id == workspaceID }) else {
                cancelPendingAction()
                return .rejected("That workspace is no longer available.")
            }
            do {
                let id = try await bridge.launchAgentSession(
                    on: hostID,
                    workspace: workspace,
                    kind: kind,
                    suppressAutoTrust: true)
                cancelPendingAction()
                return .executed(.created(id))
            } catch {
                cancelPendingAction()
                return .rejected(Self.scrubbedError(error))
            }
        case .stopSession:
            guard let agentID else {
                cancelPendingAction()
                return .rejected("That session is no longer available.")
            }
            guard let live = revalidatedLiveAgent(id: agentID, expectedSession: agentSession) else {
                cancelPendingAction()
                return .rejected("That session is no longer live.")
            }
            guard live.agent.status == .working else {
                cancelPendingAction()
                return .rejected("That session is no longer working.")
            }
            let outcome = await bridge.stopAgent(live.id)
            cancelPendingAction()
            return .executed(.stop(outcome))
        }
    }

    private func executeBlockedApproval(
        _ action: CoordinatorPendingAction
    ) async -> CoordinatorConfirmationOutcome {
        guard case .blockedApproval(_, let agentID, let fingerprint, let storedChoice, _, _, _, _, _) = action
        else { return .ignored }
        guard let live = revalidatedLiveAgent(id: agentID, expectedSession: pendingAgentSession),
            workspaceExists(for: live)
        else {
            cancelPendingAction()
            return .rejected("That session is no longer live.")
        }

        bridge.refreshActionQueue()
        await bridge.enrichActionQueue(agentID: agentID, force: true)
        if bridge.isLocallyDismissedInActionQueue(agentID) {
            cancelPendingAction()
            return .rejected("That prompt was dismissed.")
        }
        guard let item = bridge.actionQueueItems.first(where: { $0.id == agentID }),
            item.kind == .blocked,
            let prompt = Self.promptDetails(from: item)
        else {
            cancelPendingAction()
            return .rejected("That prompt is no longer waiting.")
        }
        guard prompt.fingerprint.matches(fingerprint) else {
            cancelPendingAction()
            return .rejected("The prompt changed.")
        }
        guard bridge.isActionQueueHostReady(for: live.hostID) else {
            cancelPendingAction()
            return .rejected("The Host is not ready.")
        }
        guard bridge.canAnswerInline(agent: live) else {
            cancelPendingAction()
            return .rejected("Open Chat or Terminal to answer this prompt.")
        }
        guard let choice = prompt.choices.first(where: { $0.id == storedChoice.id }) else {
            cancelPendingAction()
            return .rejected("That choice is no longer available.")
        }
        if choice.role == .approvePersistent || choice.role == .approveModeSwitch
            || choice.isPersistentOrModeSwitch
        {
            cancelPendingAction()
            return .rejected("Persistent approvals are not allowed.")
        }
        if let rules = choice.projectAllowRules, !rules.isEmpty {
            cancelPendingAction()
            return .rejected("Project allow rules are not allowed.")
        }

        let answered = await bridge.performActionQueueChoice(agentID: agentID, choice: choice)
        if answered {
            cancelPendingAction()
            return .executed(.answered(choiceID: choice.id))
        }
        let detail = failureDetail(for: agentID)
        cancelPendingAction()
        return .rejected(detail)
    }

    // MARK: Validation and formatting helpers

    private func revalidatedLiveAgent(
        id: ConsoleAgent.ID,
        expectedSession: AgentSessionInfo?
    ) -> ConsoleAgent? {
        guard let live = bridge.agents.first(where: { $0.id == id }),
            live.agent.agentSession == expectedSession,
            bridge.connectedHostIDs.contains(live.hostID),
            live.agent.status != .unknown
        else { return nil }
        return live
    }

    private func workspaceExists(for agent: ConsoleAgent) -> Bool {
        guard !agent.agent.workspaceID.isEmpty else { return true }
        return bridge.workspacesByHost[agent.hostID]?.contains(where: {
            $0.id == agent.agent.workspaceID
        }) ?? false
    }

    private func failureDetail(for agentID: ConsoleAgent.ID) -> String {
        guard let item = bridge.actionQueueItems.first(where: { $0.id == agentID }) else {
            return "The prompt is no longer listed."
        }
        switch item.execution {
        case .failed(let message):
            let redacted = CoordinatorSecretRedactor.redact(message)
            return redacted.isEmpty ? "The prompt could not be answered." : redacted
        case .sending, .sent:
            return "already answering"
        case .idle:
            return "The prompt could not be answered."
        }
    }

    private static func promptDetails(
        from item: ActionQueueItem
    ) -> (choices: [ActionQueueChoice], fingerprint: DialogFingerprint)? {
        switch item.prompt.state {
        case .dialog(_, _, _, let choices, let fingerprint, _, _, let requiresTerminalReason):
            guard requiresTerminalReason == nil else { return nil }
            return (choices, fingerprint)
        case .generic(_, _, let choices, let fingerprint, _):
            return (choices, fingerprint)
        case .idle, .loading, .needsTerminal, .failed:
            return nil
        }
    }

    private static func refusalDescription(for state: ActionQueuePromptSnapshot.State) -> String {
        switch state {
        case .idle: "The prompt is not loaded yet."
        case .loading: "The prompt is still loading."
        case .needsTerminal(let reason): CoordinatorSecretRedactor.redact(reason)
        case .failed(let reason): CoordinatorSecretRedactor.redact(reason)
        case .dialog(_, _, _, _, _, _, _, let requiresTerminalReason?):
            CoordinatorSecretRedactor.redact(requiresTerminalReason)
        case .dialog, .generic:
            "The prompt is not ready."
        }
    }

    private static func verb(for role: DialogOptionRole) -> CoordinatorConfirmationVerb {
        switch role {
        case .approve, .trust, .submit, .approvePersistent, .approveModeSwitch:
            .approve
        case .decline, .cancel, .exitProgram:
            .deny
        default:
            .confirm
        }
    }

    private func generatedChallengeCode() -> String {
        let raw = codeProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = raw.filter(\.isNumber)
        if digits.count >= 2 { return String(digits.prefix(2)) }
        return "42"
    }

    private func taintedWriteSummary(writeSpec: CoordinatorWriteSpec, agentID: ConsoleAgent.ID?) -> String {
        switch writeSpec {
        case .sendPrompt:
            let target = agentLabel(for: agentID)
            return "Confirm sending that prompt to \(target)? Say confirm or yes send it."
        case .createSession(let hostID, let workspaceID, let kind):
            let hostName = bridge.hosts.first(where: { $0.id == hostID })?.hostName ?? "that Host"
            let workspaceLabel = bridge.workspacesByHost[hostID]?
                .first(where: { $0.id == workspaceID })?
                .label
            let label = workspaceLabel.map { " in \(Self.sanitizedSpokenLabel($0))" } ?? ""
            return "Confirm creating a \(kind.rawValue) session\(label) on \(hostName)? Say confirm or yes send it."
        case .stopSession:
            let target = agentLabel(for: agentID)
            return "Confirm stopping \(target)? Say confirm or yes send it."
        }
    }

    private func agentLabel(for agentID: ConsoleAgent.ID?) -> String {
        guard let agentID,
            let agent = bridge.agents.first(where: { $0.id == agentID })
        else { return "that session" }
        let kind = CoordinatorWorldSnapshot.mappedAgentKind(for: agent.agent.kind)
        let hostName = bridge.hosts.first(where: { $0.id == agent.hostID })?.hostName ?? "that Host"
        return "\(kind) on \(hostName)"
    }

    nonisolated static func disambiguationSummary(
        candidates: [CoordinatorDisambiguationCandidate],
        requiresTaintedConfirmation: Bool
    ) -> String {
        let labels = candidates.enumerated().map { index, candidate in
            "\(index + 1) for \(candidate.spokenLabel)"
        }
        let list: String
        if labels.count <= 1 {
            list = labels.first ?? "the only session"
        } else {
            list = labels.dropLast().joined(separator: ", ") + ", or " + (labels.last ?? "")
        }
        let question = "Which session? Say \(list)."
        if requiresTaintedConfirmation {
            return "\(question) I will ask you to confirm before sending."
        }
        return question
    }

    nonisolated static func sanitizedSpokenLabel(_ text: String, limit: Int = 60) -> String {
        let redacted = CoordinatorSecretRedactor.redact(text)
        let collapsed = redacted
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
            .split(whereSeparator: { $0 == " " })
            .joined(separator: " ")
        let trimmed = collapsed.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.prefix(limit))
    }

    static func writeOutcome(_ outcome: AgentDeliveryOutcome) -> CoordinatorWriteOutcome {
        switch outcome {
        case .sent(let id): .sent(id)
        case .sentUncertain(let id): .sentUncertain(id)
        case .stagedInComposer(let id, let reason):
            .stagedInComposer(id, reason: CoordinatorSecretRedactor.redact(reason))
        }
    }

    static func scrubbedError(_ error: Error) -> String {
        let message = (error as? TransportError)?.presentation.message ?? error.localizedDescription
        let redacted = CoordinatorSecretRedactor.redact(message)
        return redacted.isEmpty ? "The action could not be completed." : redacted
    }
}

/// Deterministic speech parsing for confirmation phrases, codes, ordinals, and
/// candidate names.
enum CoordinatorSpeechMatcher {
    private static let units: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4,
        "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14,
        "fifteen": 15, "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]

    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]

    private static let ordinals: [String: Int] = [
        "one": 1, "first": 1, "1": 1,
        "two": 2, "second": 2, "2": 2,
        "three": 3, "third": 3, "3": 3,
        "four": 4, "fourth": 4, "4": 4,
        "five": 5, "fifth": 5, "5": 5,
        "six": 6, "sixth": 6, "6": 6,
        "seven": 7, "seventh": 7, "7": 7,
        "eight": 8, "eighth": 8, "8": 8,
        "nine": 9, "ninth": 9, "9": 9,
        "ten": 10, "tenth": 10, "10": 10,
    ]

    private static let ordinalFillers: Set<String> = [
        "option", "number", "the", "please", "pick", "choose", "that", "this", "session", "agent",
    ]

    private static let nameFillers: Set<String> = [
        "option", "number", "the", "please", "pick", "choose", "that", "this", "session", "agent",
        "a", "an", "on", "in", "to", "for",
    ]

    static func normalizedTokens(_ text: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                current.unicodeScalars.append(scalar)
            } else if !current.isEmpty {
                tokens.append(current)
                current = ""
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }

    static func normalizedPhrase(_ text: String) -> String {
        normalizedTokens(text).joined(separator: " ")
    }

    static func matchesBlockedApproval(
        _ text: String,
        verb: CoordinatorConfirmationVerb,
        code: String
    ) -> Bool {
        let tokens = normalizedTokens(text)
        guard containsVerb(tokens, verb: verb) else { return false }
        guard let expected = Int(code) else { return false }
        return numbers(in: tokens).contains(expected)
    }

    static func matchesTaintedConfirmation(_ text: String) -> Bool {
        let phrase = normalizedPhrase(text)
        return phrase == "confirm" || phrase == "yes send it"
    }

    static func numbers(in tokens: [String]) -> [Int] {
        var values: [Int] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if let tensValue = tens[token] {
                var value = tensValue
                if index + 1 < tokens.count,
                    let unit = units[tokens[index + 1]],
                    (1...9).contains(unit)
                {
                    value += unit
                    index += 1
                }
                values.append(value)
            } else if let unit = units[token] {
                values.append(unit)
            } else if token.allSatisfy(\.isNumber), let value = Int(token) {
                values.append(value)
            }
            index += 1
        }
        return values
    }

    static func matchCandidate(
        _ text: String,
        candidates: [CoordinatorDisambiguationCandidate]
    ) -> Int? {
        let tokens = normalizedTokens(text)
        guard !tokens.isEmpty else { return nil }

        let ordinalTokens = tokens.filter { ordinals[$0] != nil }
        if ordinalTokens.count == 1,
            let value = ordinals[ordinalTokens[0]],
            value >= 1, value <= candidates.count,
            tokens.allSatisfy({ ordinals[$0] != nil || ordinalFillers.contains($0) })
        {
            return value
        }

        let queryTokens = tokens.filter { !nameFillers.contains($0) }
        guard !queryTokens.isEmpty else { return nil }

        var matchedIndices: [Int] = []
        for (offset, candidate) in candidates.enumerated() {
            let fields: [String] = [
                candidate.kindLabel,
                candidate.displayName,
                candidate.hostName,
                candidate.workspaceLabel ?? "",
                candidate.repoName ?? "",
                candidate.spokenLabel,
                candidate.agentHandle ?? "",
            ]
            let fieldTokens = fields.flatMap { normalizedTokens($0) }
            let haystack = fields.joined(separator: " ").lowercased()
            let allMatch = queryTokens.allSatisfy { token in
                fieldTokens.contains(token) || (token.count >= 3 && haystack.contains(token))
            }
            if allMatch {
                matchedIndices.append(offset + 1)
            }
        }
        guard matchedIndices.count == 1 else { return nil }
        return matchedIndices[0]
    }

    private static func containsVerb(
        _ tokens: [String],
        verb: CoordinatorConfirmationVerb
    ) -> Bool {
        switch verb {
        case .approve:
            return tokens.contains(where: { $0 == "approve" || $0 == "approved" })
        case .deny:
            return tokens.contains(where: {
                $0 == "deny" || $0 == "denied" || $0 == "decline" || $0 == "declined"
                    || $0 == "reject" || $0 == "rejected"
            })
        case .confirm:
            return tokens.contains(where: { $0 == "confirm" || $0 == "confirmed" })
        }
    }
}
