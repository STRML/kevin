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
    case sendStagedMessage(preview: String)
    case clearStagedMessage(preview: String)
    case createSession(
        hostID: Host.ID,
        workspaceID: String,
        checkoutPath: String?,
        launchDirectory: String?,
        kind: SupportedAgentKind
    )
    case stopSession
    case saveMemory(key: String, content: String)
    case deleteMemory(key: String)
    case saveSkill(name: String, description: String, instructions: String)
    case deleteSkill(name: String)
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
    case clearedStagedDraft(ConsoleAgent.ID)
    case created(ConsoleAgent.ID)
    case stop(AgentStopOutcome)
    case answered(choiceID: String)
    case savedMemory(key: String)
    case deletedMemory(key: String)
    case savedSkill(name: String)
    case deletedSkill(name: String)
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
    var memoryStore: CoordinatorMemoryStore?
    private let nonceProvider: () -> String
    private let codeProvider: () -> String
    private let nowProvider: () -> Date

    private(set) var activeTurnNonce: String?
    private(set) var isTurnTainted = false
    private(set) var pendingAction: CoordinatorPendingAction?

    private var pendingAgentSession: AgentSessionInfo?
    private var confirmationPromptFinished = false
    private var confirmationPromptIsImmediatelyPreceding = false
    private var lastConfirmationPromptFinishedAt: Date?
    private var cancelCounter: UInt64 = 0
    private var inFlightNonce: String?

    init(
        bridge: CoordinatorConsoleBridge,
        memoryStore: CoordinatorMemoryStore? = nil,
        nonceProvider: @escaping () -> String = CoordinatorSafetyGate.randomNonce,
        codeProvider: @escaping () -> String = { String(Int.random(in: 10...99)) },
        now: @escaping () -> Date = Date.init
    ) {
        self.bridge = bridge
        self.memoryStore = memoryStore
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

    static let untrustedTagRegex: NSRegularExpression? = try? NSRegularExpression(
        pattern: "</?untrusted_[^>]*>",
        options: [.caseInsensitive])

    static func strippingUntrustedTags(from text: String) -> String {
        guard text.range(of: "untrusted_", options: .caseInsensitive) != nil,
            let regex = untrustedTagRegex
        else { return text }
        var result = text
        while true {
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            let next = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "")
            if next == result { return result }
            result = next
        }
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

    func cancelPendingAction() {
        pendingAction = nil
        pendingAgentSession = nil
        confirmationPromptFinished = false
        confirmationPromptIsImmediatelyPreceding = false
        lastConfirmationPromptFinishedAt = nil
        inFlightNonce = nil
        cancelCounter &+= 1
    }

    func expireIfNeeded() {
        guard let action = pendingAction, nowProvider() >= action.expiresAt else { return }
        cancelPendingAction()
    }

    func clearConfirmationPromptRecency() {
        confirmationPromptFinished = false
        confirmationPromptIsImmediatelyPreceding = false
        lastConfirmationPromptFinishedAt = nil
    }

    func noteConfirmationPromptPresented() {
        guard pendingAction != nil else { return }
        confirmationPromptIsImmediatelyPreceding = true
    }

    func noteConfirmationPromptFinished(bypassEchoGate: Bool = false) {
        guard pendingAction != nil else { return }
        confirmationPromptFinished = true
        confirmationPromptIsImmediatelyPreceding = true
        lastConfirmationPromptFinishedAt = bypassEchoGate
            ? nowProvider().addingTimeInterval(-(Self.echoGateDelay + 0.05))
            : nowProvider()
    }

    static func allowedBlockedPromptChoices(_ choices: [ActionQueueChoice]) -> [ActionQueueChoice] {
        choices.filter { choice in
            !choice.isPersistentOrModeSwitch && (choice.projectAllowRules?.isEmpty ?? true)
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
        installPendingAction(action, agentSession: nil)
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
        installPendingAction(action, agentSession: nil)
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

        let validation = await validatedBlockedPrompt(
            agentID: agentID,
            liveAgent: agent,
            choiceID: choiceID,
            expectedFingerprint: nil)
        let choice: ActionQueueChoice
        let fingerprint: DialogFingerprint
        let liveAgent: ConsoleAgent
        switch validation {
        case .refused(let reason):
            return .refused(reason)
        case .valid(let validated):
            choice = validated.choice
            fingerprint = validated.fingerprint
            liveAgent = validated.liveAgent
        }
        guard !Task.isCancelled else { return .refused("cancelled") }

        let verb = Self.verb(for: choice.role)
        let code = generatedChallengeCode()
        let hostName = bridge.hosts.first(where: { $0.id == liveAgent.hostID })?.hostName ?? "that Host"
        let kindLabel = CoordinatorWorldSnapshot.mappedAgentKind(for: liveAgent.agent.kind)
        let label = Self.sanitizedSpokenLabel(choice.label)
        let summary = "\(verb.rawValue.capitalized) \(label) for \(kindLabel) on \(hostName)? Say \(verb.rawValue) \(code)."
        let action = CoordinatorPendingAction.blockedApproval(
            nonce: nonceProvider(),
            agentID: agentID,
            fingerprint: fingerprint,
            choice: choice,
            verb: verb,
            spokenSummary: summary,
            challengeCode: code,
            expiresAt: nowProvider().addingTimeInterval(Self.pendingTTL),
            attemptsRemaining: Self.maximumBlockedApprovalAttempts)
        installPendingAction(action, agentSession: agentSession)
        return .staged(action)
    }

    private func installPendingAction(
        _ action: CoordinatorPendingAction,
        agentSession: AgentSessionInfo?
    ) {
        pendingAction = action
        pendingAgentSession = agentSession
        confirmationPromptFinished = false
        confirmationPromptIsImmediatelyPreceding = false
        lastConfirmationPromptFinishedAt = nil
        inFlightNonce = nil
        cancelCounter &+= 1
    }

    private func claimPendingAction(_ action: CoordinatorPendingAction) -> UInt64? {
        guard let current = pendingAction, current.nonce == action.nonce else { return nil }
        pendingAction = nil
        pendingAgentSession = nil
        confirmationPromptFinished = false
        confirmationPromptIsImmediatelyPreceding = false
        lastConfirmationPromptFinishedAt = nil
        inFlightNonce = action.nonce
        return cancelCounter
    }

    private func isClaimValid(_ token: UInt64, nonce: String) -> Bool {
        cancelCounter == token && inFlightNonce == nonce
    }

    private func finishClaim(_ token: UInt64, nonce: String) {
        guard cancelCounter == token, inFlightNonce == nonce else { return }
        pendingAction = nil
        pendingAgentSession = nil
        confirmationPromptFinished = false
        confirmationPromptIsImmediatelyPreceding = false
        lastConfirmationPromptFinishedAt = nil
        inFlightNonce = nil
        cancelCounter &+= 1
    }

    // MARK: Unlock paths

    func handleTap(_ tap: CoordinatorConfirmationTap) async -> CoordinatorConfirmationOutcome {
        if case .cancel(let nonce) = tap {
            if let action = pendingAction {
                if nowProvider() >= action.expiresAt {
                    cancelPendingAction()
                    return .expired
                }
                guard nonce == action.nonce else { return .ignored }
                cancelPendingAction()
                return .cancelled
            }
            if inFlightNonce == nonce {
                cancelPendingAction()
                return .cancelled
            }
            return .ignored
        }
        guard let action = pendingAction else { return .ignored }
        if nowProvider() >= action.expiresAt {
            cancelPendingAction()
            return .expired
        }
        switch tap {
        case .cancel:
            return .ignored
        case .confirm(let nonce):
            guard nonce == action.nonce else { return .ignored }
            guard confirmationPromptIsImmediatelyPreceding else {
                cancelPendingAction()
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
                cancelPendingAction()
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
        guard confirmationPromptFinished else { return .ignored }
        guard confirmationPromptIsImmediatelyPreceding else {
            cancelPendingAction()
            return .ignored
        }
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
            if CoordinatorSpeechMatcher.isCancellationPhrase(trimmed) {
                cancelPendingAction()
                return .cancelled
            }
            guard CoordinatorSpeechMatcher.looksLikeBlockedApprovalAttempt(trimmed) else {
                cancelPendingAction()
                return .ignored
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
            if CoordinatorSpeechMatcher.isCancellationPhrase(trimmed) {
                cancelPendingAction()
                return .cancelled
            }
            cancelPendingAction()
            return .ignored
        case .disambiguation(_, let candidates, _, _, _):
            if let index = CoordinatorSpeechMatcher.matchCandidate(trimmed, candidates: candidates) {
                return await selectCandidate(action, index: index)
            }
            if CoordinatorSpeechMatcher.isCancellationPhrase(trimmed) {
                cancelPendingAction()
                return .cancelled
            }
            cancelPendingAction()
            return .ignored
        }
    }

    private func selectCandidate(
        _ action: CoordinatorPendingAction,
        index: Int
    ) async -> CoordinatorConfirmationOutcome {
        guard let claimToken = claimPendingAction(action) else { return .ignored }
        guard case .disambiguation(_, let candidates, let pendingPrompt, let requiresTainted, _) = action,
            index >= 1, index <= candidates.count
        else {
            finishClaim(claimToken, nonce: action.nonce)
            return .rejected("That choice is not available.")
        }

        let candidate = candidates[index - 1]
        guard let live = revalidatedLiveAgent(id: candidate.agentID, expectedSession: candidate.agentSession) else {
            finishClaim(claimToken, nonce: action.nonce)
            return .rejected("That session is no longer live.")
        }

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
            installPendingAction(next, agentSession: nil)
            return .transitionedToTaintedWrite(next)
        }

        guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
        guard nowProvider() < action.expiresAt else {
            finishClaim(claimToken, nonce: action.nonce)
            return .expired
        }
        let outcome = await bridge.deliverAgentPrompt(pendingPrompt.prompt, to: live.id)
        finishClaim(claimToken, nonce: action.nonce)
        return .executed(Self.writeOutcome(outcome))
    }

    private func executeTaintedWrite(
        _ action: CoordinatorPendingAction
    ) async -> CoordinatorConfirmationOutcome {
        guard let claimToken = claimPendingAction(action) else { return .ignored }
        guard case .taintedWrite(_, let agentID, let agentSession, let writeSpec, _, _) = action else {
            return .ignored
        }
        switch writeSpec {
        case .sendPrompt(let prompt):
            guard let agentID else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer available.")
            }
            guard let live = revalidatedLiveAgent(id: agentID, expectedSession: agentSession) else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer live.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            let outcome = await bridge.deliverAgentPrompt(prompt, to: live.id)
            finishClaim(claimToken, nonce: action.nonce)
            return .executed(Self.writeOutcome(outcome))
        case .sendStagedMessage:
            guard let agentID else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer available.")
            }
            guard let live = revalidatedLiveAgent(id: agentID, expectedSession: agentSession) else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer live.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            let outcome = await bridge.sendStagedDraft(for: live.id)
            finishClaim(claimToken, nonce: action.nonce)
            return .executed(Self.writeOutcome(outcome))
        case .clearStagedMessage:
            guard let agentID else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer available.")
            }
            guard let live = revalidatedLiveAgent(id: agentID, expectedSession: agentSession) else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer live.")
            }
            guard live.agent.status != .blocked else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is blocked on a prompt.")
            }
            guard bridge.stagedDraft(for: live.id) != nil else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("No staged message in Composer.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            let cleared = bridge.clearStagedDraft(for: live.id)
            finishClaim(claimToken, nonce: action.nonce)
            return cleared
                ? .executed(.clearedStagedDraft(live.id))
                : .rejected("No staged message in Composer.")
        case .createSession(let hostID, let workspaceID, let checkoutPath, let launchDirectory, let kind):
            guard bridge.hosts.contains(where: { $0.id == hostID }),
                bridge.connectedHostIDs.contains(hostID)
            else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That Host is no longer connected.")
            }
            guard bridge.capabilities(for: hostID).startsAgents else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That Host cannot start Agents.")
            }
            guard let workspace = bridge.workspacesByHost[hostID]?.first(where: {
                $0.id == workspaceID
                    && $0.checkoutPath == checkoutPath
                    && $0.launchDirectory == launchDirectory
            }) else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That workspace is no longer available.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            do {
                let id = try await bridge.launchAgentSession(
                    on: hostID,
                    workspace: workspace,
                    kind: kind,
                    suppressAutoTrust: true)
                finishClaim(claimToken, nonce: action.nonce)
                return .executed(.created(id))
            } catch {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected(Self.scrubbedError(error))
            }
        case .stopSession:
            guard let agentID else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer available.")
            }
            guard let live = revalidatedLiveAgent(id: agentID, expectedSession: agentSession) else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer live.")
            }
            guard live.agent.status == .working else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("That session is no longer working.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            let outcome = await bridge.stopAgent(live.id)
            finishClaim(claimToken, nonce: action.nonce)
            return .executed(.stop(outcome))
        case .saveMemory(let key, let content):
            guard let memoryStore else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("Memory storage is unavailable.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            guard let saved = memoryStore.upsertMemory(key: key, content: content) else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("Invalid memory key or content.")
            }
            finishClaim(claimToken, nonce: action.nonce)
            return .executed(.savedMemory(key: saved.key))
        case .deleteMemory(let key):
            guard let memoryStore else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("Memory storage is unavailable.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            let removed = memoryStore.deleteMemory(key: key)
            finishClaim(claimToken, nonce: action.nonce)
            return removed
                ? .executed(.deletedMemory(key: key))
                : .rejected("No saved memory matched that key.")
        case .saveSkill(let name, let description, let instructions):
            guard let memoryStore else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("Skill storage is unavailable.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            guard let saved = memoryStore.upsertSkill(
                name: name, description: description, instructions: instructions)
            else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("Invalid skill name or instructions.")
            }
            finishClaim(claimToken, nonce: action.nonce)
            return .executed(.savedSkill(name: saved.name))
        case .deleteSkill(let name):
            guard let memoryStore else {
                finishClaim(claimToken, nonce: action.nonce)
                return .rejected("Skill storage is unavailable.")
            }
            guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
            guard nowProvider() < action.expiresAt else {
                finishClaim(claimToken, nonce: action.nonce)
                return .expired
            }
            let removed = memoryStore.deleteSkill(name: name)
            finishClaim(claimToken, nonce: action.nonce)
            return removed
                ? .executed(.deletedSkill(name: name))
                : .rejected("No saved skill matched that name.")
        }
    }

    private func executeBlockedApproval(
        _ action: CoordinatorPendingAction
    ) async -> CoordinatorConfirmationOutcome {
        let expectedSession = pendingAgentSession
        guard let claimToken = claimPendingAction(action) else { return .ignored }
        guard case .blockedApproval(_, let agentID, let fingerprint, let storedChoice, _, _, _, _, _) = action
        else { return .ignored }
        guard let live = revalidatedLiveAgent(id: agentID, expectedSession: expectedSession) else {
            finishClaim(claimToken, nonce: action.nonce)
            return .rejected("That session is no longer live.")
        }

        let validation = await validatedBlockedPrompt(
            agentID: agentID,
            liveAgent: live,
            choiceID: storedChoice.id,
            expectedFingerprint: fingerprint)
        let choice: ActionQueueChoice
        switch validation {
        case .refused(let reason):
            finishClaim(claimToken, nonce: action.nonce)
            return .rejected(reason)
        case .valid(let validated):
            choice = validated.choice
        }

        guard isClaimValid(claimToken, nonce: action.nonce) else { return .cancelled }
        guard nowProvider() < action.expiresAt else {
            finishClaim(claimToken, nonce: action.nonce)
            return .expired
        }
        let answered = await bridge.performActionQueueChoice(agentID: agentID, choice: choice)
        if answered {
            finishClaim(claimToken, nonce: action.nonce)
            return .executed(.answered(choiceID: choice.id))
        }
        let detail = failureDetail(for: agentID)
        finishClaim(claimToken, nonce: action.nonce)
        return .rejected(detail)
    }

    // MARK: Validation and formatting helpers

    private struct ValidatedBlockedPrompt {
        let choice: ActionQueueChoice
        let fingerprint: DialogFingerprint
        let liveAgent: ConsoleAgent
    }

    private enum BlockedPromptValidation {
        case valid(ValidatedBlockedPrompt)
        case refused(String)
    }

    private func validatedBlockedPrompt(
        agentID: ConsoleAgent.ID,
        liveAgent: ConsoleAgent,
        choiceID: String,
        expectedFingerprint: DialogFingerprint?
    ) async -> BlockedPromptValidation {
        bridge.refreshActionQueue()
        await bridge.enrichActionQueue(agentID: agentID, force: true)
        guard let live = CoordinatorHandleRegistry.liveAgent(
            id: liveAgent.id,
            expectedSession: liveAgent.agent.agentSession,
            bridge: bridge)
        else {
            return .refused("That session is no longer live.")
        }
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
        if let expectedFingerprint, !prompt.fingerprint.matches(expectedFingerprint) {
            return .refused("The prompt changed.")
        }
        guard bridge.isActionQueueHostReady(for: live.hostID) else {
            return .refused("The Host is not ready.")
        }
        guard bridge.canAnswerInline(agent: live) else {
            return .refused("Open Chat or Terminal to answer this prompt.")
        }
        guard let choice = prompt.choices.first(where: { $0.id == choiceID }) else {
            return .refused("That choice is not available.")
        }
        if choice.isPersistentOrModeSwitch {
            return .refused("Persistent approvals are not allowed.")
        }
        if let rules = choice.projectAllowRules, !rules.isEmpty {
            return .refused("Project allow rules are not allowed.")
        }
        return .valid(
            ValidatedBlockedPrompt(
                choice: choice,
                fingerprint: prompt.fingerprint,
                liveAgent: live))
    }

    private func revalidatedLiveAgent(
        id: ConsoleAgent.ID,
        expectedSession: AgentSessionInfo?
    ) -> ConsoleAgent? {
        CoordinatorHandleRegistry.liveAgent(id: id, expectedSession: expectedSession, bridge: bridge)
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
        case .idle: "prompt_not_loaded"
        case .loading: "prompt_loading"
        case .needsTerminal: "prompt_needs_terminal"
        case .failed: "prompt_failed"
        case .dialog(_, _, _, _, _, _, _, let requiresTerminalReason):
            requiresTerminalReason == nil ? "prompt_not_ready" : "prompt_requires_terminal"
        case .generic: "prompt_not_ready"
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
        case .sendPrompt(let prompt):
            let target = agentLabel(for: agentID)
            let preview = Self.sanitizedSpokenLabel(prompt, limit: 80)
            if preview.isEmpty {
                return "Confirm sending that prompt to \(target)? Say confirm or yes send it."
            }
            return "Confirm sending \"\(preview)\" to \(target)? Say confirm or yes send it."
        case .sendStagedMessage(let previewText):
            let target = agentLabel(for: agentID)
            let preview = Self.sanitizedSpokenLabel(previewText, limit: 80)
            if preview.isEmpty {
                return "Confirm sending the staged Composer draft to \(target)? Say confirm or yes send it."
            }
            return "Confirm sending the staged draft \"\(preview)\" to \(target)? Say confirm or yes send it."
        case .clearStagedMessage(let previewText):
            let target = agentLabel(for: agentID)
            let preview = Self.sanitizedSpokenLabel(previewText, limit: 80)
            if preview.isEmpty {
                return "Confirm discarding the staged Composer draft for \(target)? Say confirm or yes."
            }
            return "Confirm discarding the staged draft \"\(preview)\" for \(target)? Say confirm or yes."
        case .createSession(let hostID, let workspaceID, _, _, let kind):
            let hostName = bridge.hosts.first(where: { $0.id == hostID })?.hostName ?? "that Host"
            let workspaceLabel = bridge.workspacesByHost[hostID]?
                .first(where: { $0.id == workspaceID })?
                .label
            let label = workspaceLabel.map { " in \(Self.sanitizedSpokenLabel($0))" } ?? ""
            return "Confirm creating a \(kind.rawValue) session\(label) on \(hostName)? Say confirm or yes send it."
        case .stopSession:
            let target = agentLabel(for: agentID)
            return "Confirm stopping \(target)? Say confirm or yes send it."
        case .saveMemory(let key, _):
            let cleanKey = Self.sanitizedSpokenLabel(key, limit: 48)
            return "Confirm saving memory \"\(cleanKey)\"? Say confirm or yes."
        case .deleteMemory(let key):
            let cleanKey = Self.sanitizedSpokenLabel(key, limit: 48)
            return "Confirm deleting memory \"\(cleanKey)\"? Say confirm or yes."
        case .saveSkill(let name, _, _):
            let cleanName = Self.sanitizedSpokenLabel(name, limit: 48)
            return "Confirm saving skill \"\(cleanName)\"? Say confirm or yes."
        case .deleteSkill(let name):
            let cleanName = Self.sanitizedSpokenLabel(name, limit: 48)
            return "Confirm deleting skill \"\(cleanName)\"? Say confirm or yes."
        }
    }

    private func agentLabel(for agentID: ConsoleAgent.ID?) -> String {
        guard let agentID,
            let agent = bridge.agents.first(where: { $0.id == agentID })
        else { return "that session" }
        let kind = CoordinatorWorldSnapshot.mappedAgentKind(for: agent.agent.kind)
        let hostName = bridge.hosts.first(where: { $0.id == agent.hostID })?.hostName ?? "that Host"
        let title = Self.sanitizedSpokenLabel(
            CoordinatorWorldSnapshot.preferredSessionTitle(for: agent), limit: 48)
        let workspace = bridge.workspacesByHost[agent.hostID]?
            .first(where: { $0.id == agent.agent.workspaceID })
            .map { Self.sanitizedSpokenLabel($0.label, limit: 36) }
        let repo = agent.repositoryCheckout.map { Self.sanitizedSpokenLabel($0.repoName, limit: 36) }
        let context = [repo, workspace]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .first
        var label = "\(kind) on \(hostName)"
        if !title.isEmpty, title.lowercased() != kind.lowercased() {
            label += " - \"\(title)\""
        }
        if let context, context.lowercased() != title.lowercased() {
            label += " (\(context))"
        }
        return label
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
        guard trimmed.count > limit else { return trimmed }
        if limit <= 1 { return String(trimmed.prefix(limit)) }
        return String(trimmed.prefix(limit - 1)) + "…"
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

    private struct ParsedNumber {
        let value: Int
        let range: Range<Int>
        var tokenCount: Int { range.count }
    }

    private static let negationWords: Set<String> = [
        "no", "not", "never", "dont", "don", "doesn", "isn", "won", "cant",
        "cannot", "cancel", "cancelled", "canceled", "stop", "abort", "wait",
        "hold", "nope",
    ]

    private static let cancellationWords = negationWords.union(["nevermind"])

    private static let approvalFillers: Set<String> = [
        "yes", "ok", "okay", "please", "sure", "now",
    ]

    static func matchesBlockedApproval(
        _ text: String,
        verb: CoordinatorConfirmationVerb,
        code: String
    ) -> Bool {
        guard let expected = Int(code), (10...99).contains(expected) else { return false }
        let tokens = normalizedTokens(text)
        guard !tokens.isEmpty else { return false }
        guard !tokens.contains(where: { negationWords.contains($0) }) else { return false }
        let parsed = parsedNumbers(in: tokens)
        guard parsed.count == 1, let number = parsed.first, number.value == expected else {
            return false
        }
        if number.tokenCount == 1 {
            let rawToken = tokens[number.range.lowerBound]
            if rawToken.allSatisfy(\.isNumber), rawToken.count != 2 { return false }
        }
        let verbIndices = verbTokenIndices(tokens, verb: verb)
        guard verbIndices.count == 1 else { return false }
        let verbIndex = verbIndices[0]
        var fillerCount = 0
        for (index, token) in tokens.enumerated() {
            if index == verbIndex { continue }
            if number.range.contains(index) { continue }
            guard approvalFillers.contains(token) else { return false }
            fillerCount += 1
            guard fillerCount <= 2 else { return false }
        }
        return true
    }

    static func isCancellationPhrase(_ text: String) -> Bool {
        let tokens = normalizedTokens(text)
        guard !tokens.isEmpty else { return false }
        if normalizedPhrase(text) == "never mind" { return true }
        return tokens.contains(where: { cancellationWords.contains($0) })
    }

    static func looksLikeBlockedApprovalAttempt(_ text: String) -> Bool {
        let tokens = normalizedTokens(text)
        guard !tokens.isEmpty else { return false }
        if !parsedNumbers(in: tokens).isEmpty { return true }
        return !verbTokenIndices(tokens, verb: .approve).isEmpty
            || !verbTokenIndices(tokens, verb: .deny).isEmpty
            || !verbTokenIndices(tokens, verb: .confirm).isEmpty
    }

    private static let taintedConfirmationHeads: Set<String> = [
        "confirm", "confirmed", "yes", "yeah", "yep", "yup",
        "ok", "okay", "sure", "approve", "approved",
    ]

    private static let taintedConfirmationAllowedTokens: Set<String> = [
        "confirm", "confirmed", "yes", "yeah", "yep", "yup",
        "ok", "okay", "sure", "please", "now", "approve", "approved",
        "go", "ahead", "and", "send", "do", "clear", "discard", "delete", "it",
    ]

    private static let taintedConfirmationActionPhrases: Set<String> = [
        "go ahead", "send it", "do it", "clear it", "discard it", "delete it",
    ]

    static func matchesTaintedConfirmation(_ text: String) -> Bool {
        let tokens = normalizedTokens(text)
        guard !tokens.isEmpty, tokens.count <= 4 else { return false }
        guard !tokens.contains(where: { negationWords.contains($0) }) else { return false }
        guard tokens.allSatisfy({ taintedConfirmationAllowedTokens.contains($0) }) else {
            return false
        }
        if tokens.contains(where: { taintedConfirmationHeads.contains($0) }) {
            return true
        }
        let phrase = tokens.joined(separator: " ")
        return taintedConfirmationActionPhrases.contains(where: { phrase.contains($0) })
    }

    private static func parsedNumbers(in tokens: [String]) -> [ParsedNumber] {
        var values: [ParsedNumber] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            if let tensValue = tens[token] {
                var value = tensValue
                var end = index + 1
                if index + 1 < tokens.count,
                    let unit = units[tokens[index + 1]],
                    (1...9).contains(unit)
                {
                    value += unit
                    end = index + 2
                }
                values.append(ParsedNumber(value: value, range: index..<end))
                index = end
            } else if let unit = units[token] {
                values.append(ParsedNumber(value: unit, range: index..<(index + 1)))
                index += 1
            } else if token.allSatisfy(\.isNumber), let value = Int(token) {
                values.append(ParsedNumber(value: value, range: index..<(index + 1)))
                index += 1
            } else {
                index += 1
            }
        }
        var combined: [ParsedNumber] = []
        var cursor = 0
        while cursor < values.count {
            let current = values[cursor]
            if (0...9).contains(current.value),
                cursor + 1 < values.count,
                (0...9).contains(values[cursor + 1].value),
                values[cursor + 1].range.lowerBound == current.range.upperBound
            {
                let next = values[cursor + 1]
                combined.append(
                    ParsedNumber(
                        value: current.value * 10 + next.value,
                        range: current.range.lowerBound..<next.range.upperBound))
                cursor += 2
            } else {
                combined.append(current)
                cursor += 1
            }
        }
        return combined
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

    private static func verbTokenIndices(
        _ tokens: [String],
        verb: CoordinatorConfirmationVerb
    ) -> [Int] {
        tokens.indices.filter { matchesVerbToken(tokens[$0], verb: verb) }
    }

    private static func matchesVerbToken(_ token: String, verb: CoordinatorConfirmationVerb) -> Bool {
        switch verb {
        case .approve:
            return token == "approve" || token == "approved"
        case .deny:
            return token == "deny" || token == "denied" || token == "decline"
                || token == "declined" || token == "reject" || token == "rejected"
        case .confirm:
            return token == "confirm" || token == "confirmed"
        }
    }
}
