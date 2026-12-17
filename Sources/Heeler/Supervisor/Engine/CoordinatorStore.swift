import Foundation
import Observation

@MainActor
@Observable
final class CoordinatorStore {
    enum VoiceState: Equatable, Sendable {
        case idle
        case listening
        case transcribing
        case thinking
        case executingTools
        case speaking
        case awaitingConfirmation
        case error
    }

    struct ConversationMessage: Identifiable, Equatable, Sendable {
        enum Role: String, Equatable, Sendable {
            case user
            case assistant
            case tool
        }

        let id: UUID
        let role: Role
        var text: String
        var isUntrustedToolOutput: Bool

        init(
            id: UUID = UUID(),
            role: Role,
            text: String,
            isUntrustedToolOutput: Bool = false
        ) {
            self.id = id
            self.role = role
            self.text = text
            self.isUntrustedToolOutput = isUntrustedToolOutput
        }
    }

    private(set) var messages: [ConversationMessage] = []
    private(set) var voiceState: VoiceState = .idle
    private(set) var pendingAction: CoordinatorPendingAction?
    private(set) var liveCaption: String = ""
    private(set) var toolActivity: String?
    private(set) var errorMessage: String?
    private(set) var isHandsFreeActive = false

    @ObservationIgnored private let bridge: CoordinatorConsoleBridge
    @ObservationIgnored private let settings: CoordinatorSettingsReading
    @ObservationIgnored private let audio: CoordinatorAudioIO
    @ObservationIgnored private let transport: StudioTransport
    @ObservationIgnored private let gate: CoordinatorSafetyGate
    @ObservationIgnored private let backend: CoordinatorBackend
    @ObservationIgnored private var activeTurnTask: Task<Void, Never>?
    @ObservationIgnored private var speechChain: Task<Void, Never>?
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var isSpeakingConfirmationPrompt = false
    @ObservationIgnored private var awaitingSettledTranscript = false
    @ObservationIgnored private var turnCounter: UInt64 = 0

    init(
        bridge: CoordinatorConsoleBridge,
        settings: CoordinatorSettingsReading,
        audio: CoordinatorAudioIO,
        transport: StudioTransport,
        gate: CoordinatorSafetyGate? = nil,
        backend: CoordinatorBackend? = nil
    ) {
        let resolvedGate = gate ?? CoordinatorSafetyGate(bridge: bridge)
        self.bridge = bridge
        self.settings = settings
        self.audio = audio
        self.transport = transport
        self.gate = resolvedGate
        self.backend =
            backend
            ?? DirectModelCoordinatorBackend(
                transport: transport,
                bridge: bridge,
                settings: settings,
                gate: resolvedGate)
        audio.onEvent = { [weak self] event in
            self?.handleAudioEvent(event)
        }
    }

    // MARK: Text and voice turns

    func sendUserText(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if pendingAction != nil {
            gate.cancelPendingAction()
            refreshPendingAction()
        }
        await audio.stopListening()
        await interruptSpeech()
        appendMessage(role: .user, text: trimmed)
        liveCaption = ""
        errorMessage = nil
        toolActivity = nil
        voiceState = .thinking

        turnCounter &+= 1
        let generation = turnCounter
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeTurn(userText: trimmed)
        }
        activeTurnTask = task
        await task.value
        if turnCounter == generation {
            activeTurnTask = nil
        }
    }

    private func executeTurn(userText: String) async {
        let result = await backend.runTurn(
            userText: userText,
            onSentence: { [weak self] sentence in
                self?.handleModelSentence(sentence)
            },
            onToolActivity: { [weak self] activity in
                self?.handleToolActivity(activity)
            })
        if Task.isCancelled {
            voiceState = .idle
            return
        }
        switch result {
        case .completed:
            toolActivity = nil
            await drainSpeech()
            await audio.finishSpeechQueue()
            await settleAfterTurn()
        case .pendingUserConfirmation:
            toolActivity = nil
            await handlePendingConfirmation()
        case .cancelled:
            toolActivity = nil
            voiceState = .idle
        case .failed(let message):
            toolActivity = nil
            voiceState = .error
            errorMessage = CoordinatorSecretRedactor.redact(message)
        }
    }

    private func handleModelSentence(_ sentence: String) {
        appendMessage(role: .assistant, text: sentence)
        gate.recordAssistantUtterance(isConfirmationPrompt: false)
        if pendingAction == nil {
            voiceState = .speaking
        }
        enqueueSpeech(sentence)
    }

    private func handleToolActivity(_ activity: String) {
        toolActivity = activity
        voiceState = .executingTools
    }

    private func handlePendingConfirmation() async {
        pendingAction = gate.pendingAction
        guard let action = pendingAction else {
            voiceState = .idle
            return
        }
        await drainSpeech()
        await audio.finishSpeechQueue()
        appendMessage(role: .assistant, text: action.spokenSummary)
        isSpeakingConfirmationPrompt = true
        enqueueSpeech(action.spokenSummary)
        await drainSpeech()
        await audio.finishSpeechQueue()
        audio.playEarcon(.confirmPrompt)
        voiceState = .awaitingConfirmation
        scheduleExpiry(for: action)
    }

    // MARK: Voice input

    func startHandsFree() async {
        guard !isHandsFreeActive else { return }
        isHandsFreeActive = true
        errorMessage = nil
        let granted = await audio.requestPermission()
        guard granted else {
            isHandsFreeActive = false
            voiceState = .error
            errorMessage = "Microphone access is required for hands-free mode."
            return
        }
        await startListeningIfNeeded()
    }

    func stopHandsFree() async {
        isHandsFreeActive = false
        await audio.stopListening()
        if pendingAction == nil, voiceState == .listening {
            voiceState = .idle
        }
    }

    func startListening() async {
        let granted = await audio.requestPermission()
        guard granted else {
            voiceState = .error
            errorMessage = "Microphone access is required."
            return
        }
        do {
            try await audio.startListening(settings: settings.snapshot)
            voiceState = .listening
        } catch {
            voiceState = .error
            errorMessage = CoordinatorSafetyGate.scrubbedError(error)
        }
    }

    func stopListening() async {
        await audio.stopListening()
        if pendingAction == nil, voiceState == .listening {
            voiceState = .idle
        }
    }

    private func startListeningIfNeeded() async {
        guard isHandsFreeActive, pendingAction == nil else { return }
        do {
            try await audio.startListening(settings: settings.snapshot)
            voiceState = .listening
        } catch {
            voiceState = .error
            errorMessage = CoordinatorSafetyGate.scrubbedError(error)
        }
    }

    func handleSettledUtterance(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if pendingAction != nil {
            let outcome = await gate.handleSettledHeard(trimmed)
            await applyGateOutcome(outcome)
            return
        }
        await sendUserText(trimmed)
    }

    // MARK: Confirmation controls

    func confirmPendingAction() async {
        guard let action = pendingAction else { return }
        let outcome = await gate.handleTap(.confirm(nonce: action.nonce))
        await applyGateOutcome(outcome)
    }

    func cancelPendingAction() async {
        guard let action = pendingAction else { return }
        let outcome = await gate.handleTap(.cancel(nonce: action.nonce))
        await applyGateOutcome(outcome)
    }

    func selectCandidate(_ index: Int) async {
        guard let action = pendingAction else { return }
        let outcome = await gate.handleTap(.selectCandidate(nonce: action.nonce, index: index))
        await applyGateOutcome(outcome)
    }

    private func applyGateOutcome(_ outcome: CoordinatorConfirmationOutcome) async {
        switch outcome {
        case .executed(let writeOutcome):
            expiryTask?.cancel()
            expiryTask = nil
            refreshPendingAction()
            let summary = Self.spokenSummary(for: writeOutcome)
            appendMessage(role: .assistant, text: summary)
            gate.recordAssistantUtterance(isConfirmationPrompt: false)
            voiceState = .speaking
            enqueueSpeech(summary)
            await drainSpeech()
            await audio.finishSpeechQueue()
            await settleAfterTurn()
        case .transitionedToTaintedWrite(let action):
            refreshPendingAction()
            appendMessage(role: .assistant, text: action.spokenSummary)
            isSpeakingConfirmationPrompt = true
            enqueueSpeech(action.spokenSummary)
            await drainSpeech()
            await audio.finishSpeechQueue()
            audio.playEarcon(.confirmPrompt)
            voiceState = .awaitingConfirmation
            scheduleExpiry(for: action)
        case .wrongAttempt:
            refreshPendingAction()
            voiceState = .awaitingConfirmation
        case .attemptsExhausted:
            expiryTask?.cancel()
            expiryTask = nil
            refreshPendingAction()
            appendMessage(role: .assistant, text: "Confirmation attempts exhausted.")
            voiceState = .idle
        case .expired:
            refreshPendingAction()
            voiceState = .idle
        case .cancelled:
            refreshPendingAction()
            voiceState = .idle
        case .rejected(let reason):
            refreshPendingAction()
            appendMessage(role: .assistant, text: CoordinatorSecretRedactor.redact(reason))
            voiceState = pendingAction != nil ? .awaitingConfirmation : .idle
        case .ignored:
            break
        }
    }

    // MARK: Audio events

    private func handleAudioEvent(_ event: CoordinatorAudioEvent) {
        switch event {
        case .levelChanged:
            break
        case .transcriptUpdated(let settled, let revising):
            liveCaption = revising.isEmpty ? settled : revising
            if awaitingSettledTranscript, revising.isEmpty, !settled.isEmpty {
                awaitingSettledTranscript = false
                Task { @MainActor [weak self] in
                    await self?.handleSettledUtterance(settled)
                }
            }
        case .utteranceFinished(let settledText, let wavData):
            if let settledText {
                let trimmed = settledText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    liveCaption = ""
                    Task { @MainActor [weak self] in
                        await self?.handleSettledUtterance(trimmed)
                    }
                    return
                }
            }
            if wavData != nil {
                voiceState = .transcribing
                awaitingSettledTranscript = true
            } else {
                voiceState = isHandsFreeActive ? .listening : .idle
            }
        case .speechPlaybackStarted:
            if pendingAction == nil {
                voiceState = .speaking
            }
        case .speechPlaybackFinished:
            if isSpeakingConfirmationPrompt {
                isSpeakingConfirmationPrompt = false
                gate.noteConfirmationPromptFinished()
                if pendingAction != nil {
                    voiceState = .awaitingConfirmation
                }
                return
            }
            if pendingAction != nil {
                voiceState = .awaitingConfirmation
            } else if isHandsFreeActive {
                Task { @MainActor [weak self] in
                    await self?.startListeningIfNeeded()
                }
            } else {
                voiceState = .idle
            }
        case .bargeInTriggered:
            Task { @MainActor [weak self] in
                await self?.bargeIn()
            }
        case .routeOrInterruptionRecovered:
            if isHandsFreeActive, pendingAction == nil {
                Task { @MainActor [weak self] in
                    await self?.startListeningIfNeeded()
                }
            }
        case .failed(let message):
            gate.cancelPendingAction()
            refreshPendingAction()
            voiceState = .error
            errorMessage = CoordinatorSecretRedactor.redact(message)
        }
    }

    // MARK: Barge-in, background, and view lifecycle

    func bargeIn() async {
        activeTurnTask?.cancel()
        activeTurnTask = nil
        speechChain?.cancel()
        speechChain = nil
        await backend.cancelCurrentTurn()
        await transport.cancelInFlightRequests()
        await audio.cancelAllAudio()
        toolActivity = nil
        if pendingAction != nil {
            voiceState = .awaitingConfirmation
        } else if isHandsFreeActive {
            await startListeningIfNeeded()
        } else {
            voiceState = .idle
        }
    }

    /// Called when the audio session reports an interruption (route loss,
    /// phone call, or capture preemption). Pending confirmations never survive.
    func handleAudioInterruption() async {
        gate.cancelPendingAction()
        refreshPendingAction()
        activeTurnTask?.cancel()
        activeTurnTask = nil
        speechChain?.cancel()
        speechChain = nil
        await backend.cancelCurrentTurn()
        await audio.cancelAllAudio()
        voiceState = .idle
    }

    func didEnterBackground() async {
        await teardownForegroundSession()
    }

    func viewDidDisappear() async {
        await teardownForegroundSession()
    }

    private func teardownForegroundSession() async {
        isHandsFreeActive = false
        awaitingSettledTranscript = false
        isSpeakingConfirmationPrompt = false
        gate.cancelPendingAction()
        refreshPendingAction()
        expiryTask?.cancel()
        expiryTask = nil
        activeTurnTask?.cancel()
        activeTurnTask = nil
        speechChain?.cancel()
        speechChain = nil
        await backend.cancelCurrentTurn()
        await transport.cancelInFlightRequests()
        await audio.teardownForBackground()
        voiceState = .idle
        toolActivity = nil
        liveCaption = ""
    }

    // MARK: Conversation history

    func clearConversation() {
        backend.resetConversation()
        messages.removeAll()
        gate.cancelPendingAction()
        refreshPendingAction()
        expiryTask?.cancel()
        expiryTask = nil
        liveCaption = ""
        toolActivity = nil
        errorMessage = nil
    }

    /// Markdown export for Send to Desktop Session. Untrusted tool bodies and
    /// any inline untrusted delimiter blocks stay redacted.
    func renderRedactedMarkdown() -> String {
        guard !messages.isEmpty else { return "" }
        var lines: [String] = ["# Coordinator Conversation", ""]
        for message in messages {
            let body: String
            if message.isUntrustedToolOutput {
                body = CoordinatorSafetyGate.redactedUntrustedOutput
            } else {
                body = Self.redactingUntrustedBlocks(in: message.text)
            }
            let role: String
            switch message.role {
            case .user: role = "User"
            case .assistant: role = "Coordinator"
            case .tool: role = "Tool"
            }
            lines.append("**\(role):** \(body)")
            lines.append("")
        }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func redactingUntrustedBlocks(in text: String) -> String {
        var result = text
        let patterns = [
            #"<untrusted_[A-Za-z0-9_-]*>[\s\S]*?</untrusted_[A-Za-z0-9_-]*>"#,
            #"</?untrusted_[A-Za-z0-9_-]*>"#,
        ]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            let template = pattern.hasPrefix("<untrusted_")
                ? CoordinatorSafetyGate.redactedUntrustedOutput
                : ""
            result = regex.stringByReplacingMatches(
                in: result,
                options: [],
                range: range,
                withTemplate: NSRegularExpression.escapedTemplate(for: template))
        }
        return result
    }

    // MARK: Helpers

    private func appendMessage(
        role: ConversationMessage.Role,
        text: String,
        isUntrustedToolOutput: Bool = false
    ) {
        messages.append(
            ConversationMessage(
                role: role,
                text: text,
                isUntrustedToolOutput: isUntrustedToolOutput))
    }

    private func refreshPendingAction() {
        pendingAction = gate.pendingAction
        if pendingAction == nil {
            expiryTask?.cancel()
            expiryTask = nil
        }
    }

    private func scheduleExpiry(for action: CoordinatorPendingAction) {
        expiryTask?.cancel()
        let interval = max(0, action.expiresAt.timeIntervalSinceNow)
        expiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(interval))
            guard !Task.isCancelled, let self else { return }
            self.gate.expireIfNeeded()
            self.refreshPendingAction()
            if self.pendingAction == nil, self.voiceState == .awaitingConfirmation {
                self.voiceState = .idle
            }
        }
    }

    private func enqueueSpeech(_ text: String) {
        let previous = speechChain
        speechChain = Task { @MainActor [weak self] in
            await previous?.value
            guard !Task.isCancelled, let self else { return }
            await self.audio.enqueueSpeechSentence(text, wavData: nil)
        }
    }

    private func drainSpeech() async {
        await speechChain?.value
    }

    private func interruptSpeech() async {
        speechChain?.cancel()
        speechChain = nil
        isSpeakingConfirmationPrompt = false
        if audio.isSpeaking || audio.isListening {
            await audio.cancelAllAudio()
        }
    }

    private func settleAfterTurn() async {
        if pendingAction != nil {
            voiceState = .awaitingConfirmation
            return
        }
        if audio.isSpeaking {
            voiceState = .speaking
            return
        }
        if isHandsFreeActive {
            await startListeningIfNeeded()
        } else {
            voiceState = .idle
        }
    }

    static func spokenSummary(for outcome: CoordinatorWriteOutcome) -> String {
        switch outcome {
        case .sent:
            return "Sent."
        case .sentUncertain:
            return "The prompt was sent, but the Host did not confirm it."
        case .stagedInComposer:
            return "I staged that in the Composer draft."
        case .created:
            return "Session created."
        case .answered:
            return "Answered the prompt."
        case .stop(let stop):
            switch stop {
            case .stopped:
                return "Stopped."
            case .keysSent:
                return "Stop keys were sent, but the session is still working."
            case .leftRunning:
                return "Stop keys were sent, but background work is still running."
            case .notRunning:
                return "That session was not running."
            case .blockedRequiresPromptAnswer:
                return "That session is blocked on a prompt."
            case .unsupportedWithoutOpenTerminal:
                return "That session cannot be stopped without an open terminal."
            case .failed:
                return "Stopping that session failed."
            }
        case .failed:
            return "That action failed."
        }
    }
}
