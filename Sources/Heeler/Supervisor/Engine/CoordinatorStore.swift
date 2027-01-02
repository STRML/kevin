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
        /// Identifies the dedicated Host session (`"<hostUUID>:<paneID>"`) that owns
        /// this message when created in `.hostSession` mode, or `nil` for Direct Model
        /// turns so Host transcript syncs replace only their own session's block.
        var hostSessionID: String?
        /// Transcript entry IDs for Host messages (a combined reply spanning
        /// tool calls may map to multiple assistant entries) so a bounded sync
        /// window preserves all older owned turns instead of dropping them.
        var hostEntryIDs: [String]

        init(
            id: UUID = UUID(),
            role: Role,
            text: String,
            isUntrustedToolOutput: Bool = false,
            hostSessionID: String? = nil,
            hostEntryIDs: [String] = []
        ) {
            self.id = id
            self.role = role
            self.text = text
            self.isUntrustedToolOutput = isUntrustedToolOutput
            self.hostSessionID = hostSessionID
            self.hostEntryIDs = hostEntryIDs
        }
    }

    struct StagedDelivery: Equatable, Sendable {
        let agentID: ConsoleAgent.ID
        let reason: String
    }

    struct SpokenSegment: Identifiable, Equatable, Sendable {
        let id: Int
        let text: String
        let paragraphIndex: Int

        init(id: Int, text: String, paragraphIndex: Int = 0) {
            self.id = id
            self.text = text
            self.paragraphIndex = paragraphIndex
        }
    }

    static let maxMessages = 200
    static let maxSpokenSegments = 200

    private(set) var messages: [ConversationMessage] = []
    private(set) var voiceState: VoiceState = .idle {
        didSet {
            guard voiceState != oldValue, voiceState == .idle || voiceState == .listening else { return }
            onVoiceSettled?()
        }
    }
    private(set) var pendingAction: CoordinatorPendingAction?
    private(set) var lastStagedDelivery: StagedDelivery?
    private(set) var liveCaption: String = ""
    private(set) var inputAudioLevel: Double = 0
    private(set) var outputAudioLevel: Double = 0
    private(set) var toolActivity: String?
    private(set) var errorMessage: String?
    private(set) var isHandsFreeActive = false
    private(set) var turnStartedAt: Date = Date()
    private(set) var spokenSegments: [SpokenSegment] = []
    private(set) var activeSpokenSegmentIndex: Int?
    private(set) var activeSpokenSegmentStartedAt: Date?
    private(set) var activeSpokenSegmentDuration: TimeInterval = 0
    private(set) var lastTurnTimings: CoordinatorTurnTimings?
    private(set) var isPreparingVoice = false
    private(set) var sessionCardHighlights: [ConsoleAgent.ID: CoordinatorSessionCardHighlight] = [:]
    private(set) var carouselCommand: CoordinatorCarouselCommand?
    private(set) var voiceTurnsInSession = 0
    private(set) var cancelledTurnsInSession = 0
    private(set) var bargeInCountInSession = 0
    /// Spoken replies for typed text chat are opt-in (off by default); voice
    /// turns, Hands-Free, and Drive Mode always speak automatically.
    var isVoiceRepliesEnabled = false

    @ObservationIgnored private let bridge: CoordinatorConsoleBridge
    @ObservationIgnored private let settings: CoordinatorSettingsReading
    @ObservationIgnored private let audio: CoordinatorAudioIO
    @ObservationIgnored private let transport: StudioTransport
    @ObservationIgnored private let localTTS: (any CoordinatorLocalTTSProvider)?
    @ObservationIgnored private let localPocketTTS: (any CoordinatorLocalTTSProvider)?
    @ObservationIgnored private let memoryStore: CoordinatorMemoryStore?
    @ObservationIgnored private let gate: CoordinatorSafetyGate
    @ObservationIgnored private let backend: CoordinatorBackend
    @ObservationIgnored private let directBackend: DirectModelCoordinatorBackend?
    @ObservationIgnored private let harnessBackend: HarnessCoordinatorBackend?
    @ObservationIgnored private var activeTurnTask: Task<Void, Never>?
    @ObservationIgnored private var activeTurnGeneration: UInt64?
    @ObservationIgnored private var activeAssistantMessageID: UUID?
    @ObservationIgnored private var droppedUntrustedDepth = 0
    @ObservationIgnored private var spokenSegmentCounter = 0
    @ObservationIgnored private var speechSegmentOffset = 0
    @ObservationIgnored private var lastSpokenParagraphIndex = 0
    @ObservationIgnored private var carouselCommandNonce: UInt64 = 0
    @ObservationIgnored private var receivedTextDeltaInTurn = false
    @ObservationIgnored private var lastSpeechEndpointAt: Date?
    @ObservationIgnored private var turnDispatchedAt: Date?
    @ObservationIgnored private var turnFirstTokenAt: Date?
    @ObservationIgnored private var turnFirstSentenceAt: Date?
    @ObservationIgnored private var turnFirstAudioAt: Date?
    @ObservationIgnored private var needsParagraphBreakBeforeNextDelta = false
    @ObservationIgnored private var currentTurnSpeaks = false
    @ObservationIgnored private var dispatchAckSpokenInTurn = false
    @ObservationIgnored private var slowToolFeedbackTask: Task<Void, Never>?
    @ObservationIgnored var slowToolFeedbackDelay: Duration = .milliseconds(1200)
    /// Called when voice returns to idle or listening, so held report-backs can play.
    @ObservationIgnored var onVoiceSettled: (@MainActor () -> Void)?
    @ObservationIgnored private var speechChain: Task<Void, Never>?
    @ObservationIgnored private var prewarmTTSTask: Task<Void, Never>?
    @ObservationIgnored private var prewarmTTSGeneration: UInt64 = 0
    @ObservationIgnored private var expiryTask: Task<Void, Never>?
    @ObservationIgnored private var transcriptionTask: Task<Void, Never>?
    @ObservationIgnored private var confirmationToken: UInt64?
    @ObservationIgnored private var confirmationPlaybackCompleted = false
    @ObservationIgnored private var nextConfirmationToken: UInt64 = 0
    @ObservationIgnored private var awaitingSettledTranscript = false
    @ObservationIgnored private var modelSpeechEnqueuedForTurn = false
    @ObservationIgnored private var playbackFinishedCount = 0
    @ObservationIgnored private var turnPlaybackBaseline = 0
    @ObservationIgnored private var turnCounter: UInt64 = 0
    @ObservationIgnored private var listeningEpoch: UInt64 = 0
    @ObservationIgnored private var acceptsSettledUtterance = true
    @ObservationIgnored private var audioCancelSuppressionDepth = 0
    @ObservationIgnored private var isHandlingBargeIn = false
    @ObservationIgnored private var isStartingListening = false

    init(
        bridge: CoordinatorConsoleBridge,
        settings: CoordinatorSettingsReading,
        audio: CoordinatorAudioIO,
        transport: StudioTransport,
        localTTS: (any CoordinatorLocalTTSProvider)? = nil,
        localPocketTTS: (any CoordinatorLocalTTSProvider)? = nil,
        memoryStore: CoordinatorMemoryStore? = nil,
        gate: CoordinatorSafetyGate? = nil,
        backend: CoordinatorBackend? = nil
    ) {
        let resolvedGate = gate ?? CoordinatorSafetyGate(bridge: bridge, memoryStore: memoryStore)
        if resolvedGate.memoryStore == nil {
            resolvedGate.memoryStore = memoryStore
        }
        self.bridge = bridge
        self.settings = settings
        self.audio = audio
        self.transport = transport
        self.localTTS = localTTS
        self.localPocketTTS = localPocketTTS
        self.memoryStore = memoryStore
        self.gate = resolvedGate
        if let backend {
            self.backend = backend
            self.directBackend = backend as? DirectModelCoordinatorBackend
            self.harnessBackend = backend as? HarnessCoordinatorBackend
        } else {
            let direct = DirectModelCoordinatorBackend(
                transport: transport,
                bridge: bridge,
                settings: settings,
                gate: resolvedGate,
                memoryStore: memoryStore)
            let harness = HarnessCoordinatorBackend(bridge: bridge, settings: settings)
            self.directBackend = direct
            self.harnessBackend = harness
            self.backend = CoordinatorBackendRouter(direct: direct, harness: harness, settings: settings)
            direct.onSessionCardHighlight = { [weak self] highlight in
                self?.updateSessionCardHighlight(highlight)
            }
            harness.priorHistoryProvider = { [weak self] in
                guard let self else { return ([], 0) }
                return (self.messages, self.droppedUntrustedDepth)
            }
        }
        if let persisted = memoryStore?.loadConversation(), !persisted.isEmpty {
            self.messages = persisted.compactMap { item in
                guard let role = ConversationMessage.Role(rawValue: item.role) else { return nil }
                return ConversationMessage(
                    id: item.id, role: role, text: item.text,
                    hostSessionID: item.hostSessionID, hostEntryIDs: item.hostEntryIDs ?? [])
            }
            trimMessagesIfNeeded()
        }
        audio.onEvent = { [weak self] event in
            self?.handleAudioEvent(event)
        }
    }

    // MARK: Text and voice turns

    func sendUserText(
        _ text: String,
        attachments: [CoordinatorAttachment] = [],
        fromVoice: Bool = false
    ) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return }
        if !fromVoice, attachments.isEmpty, gate.pendingAction != nil {
            refreshPendingAction()
            await stopConfirmationSpeechForForegroundTap()
            gate.noteConfirmationPromptFinished(bypassEchoGate: true)
            let outcome = await gate.handleSettledHeard(trimmed)
            if !(outcome == .ignored && gate.pendingAction == nil) {
                appendMessage(role: .user, text: trimmed)
                await applyGateOutcome(outcome)
                return
            }
            refreshPendingAction()
        }
        stopAcceptingUtterances()
        turnCounter &+= 1
        let generation = turnCounter

        // Show the submitted message and thinking state immediately so Chat
        // never stalls while cancelling any previous turn or audio playback.
        activeAssistantMessageID = nil
        let displayText = Self.formatDisplayedUserMessage(text: trimmed, attachments: attachments)
        let activeHostKey = currentHostSessionKey
        let submittedUserMessageID = appendMessage(
            role: .user, text: displayText, hostSessionID: activeHostKey)
        liveCaption = ""
        errorMessage = nil
        toolActivity = nil
        lastStagedDelivery = nil
        turnStartedAt = Date()
        voiceState = .thinking

        if let previous = activeTurnTask {
            let previousGeneration = activeTurnGeneration
            previous.cancel()
            speechChain?.cancel()
            speechChain = nil
            await backend.cancelCurrentTurn()
            await transport.cancelInFlightRequests()
            await previous.value
            if activeTurnGeneration == previousGeneration {
                activeTurnTask = nil
                activeTurnGeneration = nil
            }
            guard turnCounter == generation else { return }
        }
        transcriptionTask?.cancel()
        transcriptionTask = nil
        awaitingSettledTranscript = false
        confirmationToken = nil
        confirmationPlaybackCompleted = false
        if gate.pendingAction != nil {
            gate.cancelPendingAction()
            refreshPendingAction()
        }
        if isHandsFreeActive {
            await interruptSpeech(keepListeningForHandsFree: true)
            guard turnCounter == generation else { return }
            if !audio.isListening {
                try? await audio.startListening(settings: settings.snapshot)
            }
            acceptsSettledUtterance = true
        } else {
            await audio.stopListening()
            guard turnCounter == generation else { return }
            await interruptSpeech(keepListeningForHandsFree: false)
            guard turnCounter == generation else { return }
        }
        currentTurnSpeaks = fromVoice || isHandsFreeActive || isVoiceRepliesEnabled

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.executeTurn(
                userText: trimmed,
                attachments: attachments,
                fromVoice: fromVoice,
                userMessageID: submittedUserMessageID)
        }
        activeTurnTask = task
        activeTurnGeneration = generation
        await task.value
        if turnCounter == generation {
            activeTurnTask = nil
            activeTurnGeneration = nil
        }
    }

    func setVoiceRepliesEnabled(_ enabled: Bool) async {
        guard isVoiceRepliesEnabled != enabled else { return }
        isVoiceRepliesEnabled = enabled
        if enabled {
            prewarmTTS()
        }
        if !enabled, !isHandsFreeActive {
            currentTurnSpeaks = false
            speechChain?.cancel()
            speechChain = nil
            if audio.isSpeaking {
                await cancelAllAudioFromStore()
            }
            if voiceState == .speaking {
                voiceState = pendingAction != nil ? .awaitingConfirmation : .idle
            }
        }
    }

    private func executeTurn(
        userText: String,
        attachments: [CoordinatorAttachment] = [],
        fromVoice: Bool = false,
        userMessageID: UUID? = nil
    ) async {
        if fromVoice {
            voiceTurnsInSession += 1
        }
        let turnBackendMode = settings.snapshot.backendMode
        activeTurnBackendMode = turnBackendMode
        defer { activeTurnBackendMode = nil }
        if turnBackendMode != .hostSession,
            let userID = userMessageID,
            let idx = messages.lastIndex(where: { $0.id == userID })
        {
            messages[idx].hostSessionID = nil
            messages[idx].hostEntryIDs = []
        }
        activeAssistantMessageID = nil
        spokenSegments = []
        spokenSegmentCounter = 0
        speechSegmentOffset = 0
        lastSpokenParagraphIndex = 0
        clearActiveSpokenSegment()
        receivedTextDeltaInTurn = false
        turnDispatchedAt = Date()
        turnFirstTokenAt = nil
        turnFirstSentenceAt = nil
        turnFirstAudioAt = nil
        needsParagraphBreakBeforeNextDelta = false
        modelSpeechEnqueuedForTurn = false
        dispatchAckSpokenInTurn = false
        cancelSlowToolFeedback()
        turnPlaybackBaseline = playbackFinishedCount
        var turnAssistantMessageID: UUID?
        let result = await backend.runTurn(
            userText: userText,
            attachments: attachments,
            onTextDelta: { [weak self] delta in
                self?.handleTextDelta(delta)
                if turnAssistantMessageID == nil {
                    turnAssistantMessageID = self?.activeAssistantMessageID
                }
            },
            onSentence: { [weak self] sentence in
                self?.handleModelSentence(sentence)
                if turnAssistantMessageID == nil {
                    turnAssistantMessageID = self?.activeAssistantMessageID
                }
            },
            onToolActivity: { [weak self] activity in
                self?.handleToolActivity(activity)
            })
        cancelSlowToolFeedback()
        if Task.isCancelled {
            if turnBackendMode == .hostSession {
                backfillHostSessionTagForTurn(
                    userMessageID: userMessageID,
                    assistantMessageID: turnAssistantMessageID)
                persistConversation()
            }
            if voiceState != .listening {
                voiceState = .idle
            }
            return
        }
        switch result {
        case .completed:
            toolActivity = nil
            if turnBackendMode == .hostSession {
                backfillHostSessionTagForTurn(
                    userMessageID: userMessageID,
                    assistantMessageID: turnAssistantMessageID)
            }
            persistConversation()
            if currentTurnSpeaks {
                await drainSpeech()
                await audio.finishSpeechQueue()
            }
            await settleAfterTurn()
        case .pendingUserConfirmation:
            toolActivity = nil
            await handlePendingConfirmation()
        case .cancelled:
            toolActivity = nil
            if turnBackendMode == .hostSession {
                backfillHostSessionTagForTurn(
                    userMessageID: userMessageID,
                    assistantMessageID: turnAssistantMessageID)
                persistConversation()
            }
            cancelledTurnsInSession += 1
            if voiceState != .listening {
                await settleAfterTurn()
            }
        case .failed(let message):
            toolActivity = nil
            voiceState = .error
            errorMessage = CoordinatorSecretRedactor.redact(message)
        }
    }

    private func handleTextDelta(_ delta: String) {
        guard !delta.isEmpty else { return }
        cancelSlowToolFeedback()
        if turnFirstTokenAt == nil {
            turnFirstTokenAt = Date()
            updateTurnTimings()
        }
        receivedTextDeltaInTurn = true
        if let id = activeAssistantMessageID,
            let index = messages.lastIndex(where: { $0.id == id && $0.role == .assistant })
        {
            if needsParagraphBreakBeforeNextDelta {
                needsParagraphBreakBeforeNextDelta = false
                let existing = messages[index].text
                if !existing.isEmpty, !existing.hasSuffix("\n\n") {
                    messages[index].text += existing.hasSuffix("\n") ? "\n" : "\n\n"
                }
            }
            messages[index].text += delta
        } else {
            needsParagraphBreakBeforeNextDelta = false
            let cleaned = delta.drop(while: { $0 == "\n" || $0 == "\r" })
            guard !cleaned.isEmpty else { return }
            activeAssistantMessageID = appendMessage(
                role: .assistant,
                text: String(cleaned),
                hostSessionID: activeTurnBackendMode == .hostSession ? currentHostSessionKey : nil)
        }
        gate.clearConfirmationPromptRecency()
    }

    private func handleModelSentence(_ sentence: String) {
        let trimmed = sentence.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        cancelSlowToolFeedback()
        if !receivedTextDeltaInTurn {
            if let id = activeAssistantMessageID,
                let index = messages.lastIndex(where: { $0.id == id && $0.role == .assistant })
            {
                messages[index].text += " " + trimmed
            } else {
                activeAssistantMessageID = appendMessage(
                    role: .assistant,
                    text: trimmed,
                    hostSessionID: activeTurnBackendMode == .hostSession ? currentHostSessionKey : nil)
            }
        }
        gate.clearConfirmationPromptRecency()
        guard currentTurnSpeaks else { return }
        guard !CoordinatorSpeechPronunciation.normalizeForSpeech(trimmed).isEmpty else { return }
        let segmentID = spokenSegmentCounter
        spokenSegmentCounter += 1
        let paragraphIndex = Self.inferParagraphIndex(
            sentence: trimmed,
            assistantText: activeAssistantMessageID.flatMap { id in
                messages.last(where: { $0.id == id && $0.role == .assistant })?.text
            },
            fallback: lastSpokenParagraphIndex)
        lastSpokenParagraphIndex = max(lastSpokenParagraphIndex, paragraphIndex)
        appendSpokenSegment(SpokenSegment(id: segmentID, text: trimmed, paragraphIndex: paragraphIndex))
        if turnFirstSentenceAt == nil {
            turnFirstSentenceAt = Date()
        }
        modelSpeechEnqueuedForTurn = true
        if pendingAction == nil {
            voiceState = .speaking
        }
        focusCarouselCardIfMentioned(in: trimmed)
        enqueueSpeech(trimmed)
    }

    static let dispatchAckText = "On it."
    private static let dispatchActivities: Set<String> = ["Sending prompt", "Sending staged draft"]

    private func handleToolActivity(_ activity: String) {
        toolActivity = activity
        voiceState = .executingTools
        if activeAssistantMessageID != nil {
            needsParagraphBreakBeforeNextDelta = true
        }
        speakDispatchAckIfNeeded(for: activity)
        scheduleSlowToolFeedbackIfNeeded()
    }

    private func scheduleSlowToolFeedbackIfNeeded() {
        guard slowToolFeedbackTask == nil,
            currentTurnSpeaks,
            !modelSpeechEnqueuedForTurn,
            !receivedTextDeltaInTurn,
            !audio.isSpeaking,
            pendingAction == nil
        else { return }
        let delay = slowToolFeedbackDelay
        slowToolFeedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            guard let self, !Task.isCancelled else { return }
            self.slowToolFeedbackTask = nil
            guard self.voiceState == .executingTools,
                self.currentTurnSpeaks,
                !self.modelSpeechEnqueuedForTurn,
                !self.receivedTextDeltaInTurn,
                !self.audio.isSpeaking,
                self.pendingAction == nil
            else { return }
            self.audio.playEarcon(.thinkingTick)
        }
    }

    private func cancelSlowToolFeedback() {
        slowToolFeedbackTask?.cancel()
        slowToolFeedbackTask = nil
    }

    private func speakDispatchAckIfNeeded(for activity: String) {
        guard currentTurnSpeaks,
            Self.dispatchActivities.contains(activity),
            !dispatchAckSpokenInTurn,
            !modelSpeechEnqueuedForTurn
        else { return }
        dispatchAckSpokenInTurn = true
        modelSpeechEnqueuedForTurn = true
        let segmentID = spokenSegmentCounter
        spokenSegmentCounter += 1
        appendSpokenSegment(
            SpokenSegment(id: segmentID, text: Self.dispatchAckText, paragraphIndex: lastSpokenParagraphIndex))
        enqueueSpeech(Self.dispatchAckText)
    }

    private func handlePendingConfirmation() async {
        pendingAction = gate.pendingAction
        syncEndpointingContext()
        guard let action = pendingAction else {
            voiceState = .idle
            return
        }
        // If confirmation presentation exits early (cancelled/interrupted speech)
        // while the pending action is still live, arm its expiry timer so it can
        // never remain stuck past its TTL.
        defer {
            if gate.pendingAction?.nonce == action.nonce, expiryTask == nil {
                scheduleExpiry(for: action)
            }
        }
        guard !Task.isCancelled else { return }
        if currentTurnSpeaks {
            await drainSpeech()
            guard !Task.isCancelled, gate.pendingAction?.nonce == action.nonce else {
                refreshPendingAction()
                return
            }
            await audio.finishSpeechQueue()
            guard !Task.isCancelled, gate.pendingAction?.nonce == action.nonce else {
                refreshPendingAction()
                return
            }
            if modelSpeechEnqueuedForTurn {
                let finished = await waitForModelSpeechPlayback(for: action)
                guard !Task.isCancelled, gate.pendingAction?.nonce == action.nonce else {
                    refreshPendingAction()
                    return
                }
                guard finished else {
                    modelSpeechEnqueuedForTurn = false
                    refreshPendingAction()
                    return
                }
            }
        }
        modelSpeechEnqueuedForTurn = false
        guard !Task.isCancelled, gate.pendingAction?.nonce == action.nonce else {
            refreshPendingAction()
            return
        }
        await presentConfirmationPrompt(for: action)
    }

    private func waitForModelSpeechPlayback(for action: CoordinatorPendingAction) async -> Bool {
        while true {
            if Task.isCancelled { return false }
            if gate.pendingAction?.nonce != action.nonce { return false }
            if playbackFinishedCount > turnPlaybackBaseline, !audio.isSpeaking {
                return true
            }
            do {
                try await Task.sleep(for: .milliseconds(20))
            } catch {
                return false
            }
        }
    }

    private func presentConfirmationPrompt(for action: CoordinatorPendingAction) async {
        guard !Task.isCancelled, gate.pendingAction?.nonce == action.nonce else {
            refreshPendingAction()
            return
        }
        activeAssistantMessageID = nil
        gate.noteConfirmationPromptPresented()
        guard currentTurnSpeaks else {
            gate.noteConfirmationPromptFinished()
            voiceState = .awaitingConfirmation
            scheduleExpiry(for: action)
            return
        }
        nextConfirmationToken &+= 1
        let token = nextConfirmationToken
        confirmationToken = token
        confirmationPlaybackCompleted = false
        enqueueSpeech(action.spokenSummary)
        await drainSpeech()
        guard !Task.isCancelled,
            gate.pendingAction?.nonce == action.nonce,
            confirmationToken == token
        else {
            if confirmationToken == token {
                confirmationToken = nil
                confirmationPlaybackCompleted = false
            }
            refreshPendingAction()
            return
        }
        voiceState = .awaitingConfirmation
        scheduleExpiry(for: action)
        await audio.finishSpeechQueue()
        guard !Task.isCancelled,
            gate.pendingAction?.nonce == action.nonce,
            confirmationToken == token
        else {
            if confirmationToken == token {
                confirmationToken = nil
                confirmationPlaybackCompleted = false
            }
            refreshPendingAction()
            return
        }
        audio.playEarcon(.confirmPrompt)
    }

    // MARK: Voice input

    func prewarmTTS(voice overrideVoice: String? = nil) {
        let snapshot = settings.snapshot
        guard let activeProvider = activeLocalTTS(for: snapshot.ttsMode) else {
            isPreparingVoice = false
            return
        }
        let voice = overrideVoice ?? snapshot.ttsVoice
        prewarmTTSTask?.cancel()
        prewarmTTSGeneration &+= 1
        let gen = prewarmTTSGeneration
        prewarmTTSTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let installed = await activeProvider.isInstalled()
            guard installed, !Task.isCancelled, self.prewarmTTSGeneration == gen else { return }
            self.isPreparingVoice = true
            await activeProvider.prewarm(voice: voice)
            if self.prewarmTTSGeneration == gen {
                self.isPreparingVoice = false
            }
        }
    }

    private func activeLocalTTS(for mode: CoordinatorTTSMode) -> (any CoordinatorLocalTTSProvider)? {
        switch mode {
        case .onDeviceKokoro, .studioTTSPreferred:
            return localTTS
        case .onDevicePocketTTS:
            return localPocketTTS
        case .onDeviceSpeech:
            return nil
        }
    }

    func updateVADSilenceDuration(_ seconds: TimeInterval) {
        audio.setVADSilenceDuration(seconds)
    }

    func startHandsFree() async {
        guard !isHandsFreeActive else { return }
        isHandsFreeActive = true
        errorMessage = nil
        prewarmTTS()
        let granted = await audio.requestPermission()
        guard granted else {
            isHandsFreeActive = false
            voiceState = .error
            errorMessage = "Microphone access is required for hands-free mode."
            return
        }
        audio.setVoiceBargeInEnabled(true)
        await startListeningIfNeeded()
    }

    func stopHandsFree() async {
        isHandsFreeActive = false
        audio.setVoiceBargeInEnabled(false)
        inputAudioLevel = 0
        stopAcceptingUtterances()
        await audio.stopListening()
        if voiceState == .listening {
            voiceState = pendingAction != nil ? .awaitingConfirmation : .idle
        }
    }

    /// Exits Hands-Free / Drive Mode and immediately silences any active or queued speech.
    func stopHandsFreeAndSilence() async {
        cancelSpeculativeTurn()
        isHandsFreeActive = false
        currentTurnSpeaks = false
        cancelSlowToolFeedback()
        audio.setVoiceBargeInEnabled(false)
        inputAudioLevel = 0
        outputAudioLevel = 0
        stopAcceptingUtterances()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        awaitingSettledTranscript = false
        speechChain?.cancel()
        speechChain = nil
        clearActiveSpokenSegment()
        await cancelAllAudioFromStore()
        if voiceState == .listening || voiceState == .speaking || voiceState == .transcribing {
            voiceState = activeTurnTask != nil
                ? .thinking
                : (pendingAction != nil ? .awaitingConfirmation : .idle)
        }
    }

    /// Stops everything: mutes the microphone, disables hands-free listening,
    /// cancels any active turn or in-flight request, and silences all speech
    /// without restarting the microphone.
    func stopAll() async {
        cancelSpeculativeTurn()
        isHandsFreeActive = false
        currentTurnSpeaks = false
        cancelSlowToolFeedback()
        audio.setVoiceBargeInEnabled(false)
        inputAudioLevel = 0
        outputAudioLevel = 0
        stopAcceptingUtterances()
        _ = cancelActiveTasksAndResetFlags(cancelPending: false)
        clearActiveSpokenSegment()
        toolActivity = nil
        liveCaption = ""
        await backend.cancelCurrentTurn()
        await transport.cancelInFlightRequests()
        await cancelAllAudioFromStore()
        voiceState = pendingAction != nil ? .awaitingConfirmation : .idle
    }

    func startListening() async {
        let granted = await audio.requestPermission()
        guard granted else {
            voiceState = .error
            errorMessage = "Microphone access is required."
            return
        }
        await startAudioListening()
    }

    func stopListening() async {
        await audio.stopListening()
        if voiceState == .listening {
            voiceState = pendingAction != nil ? .awaitingConfirmation : .idle
        }
    }

    private func startListeningIfNeeded() async {
        guard isHandsFreeActive, !audio.isSpeaking, !isStartingListening else { return }
        if audio.isListening {
            acceptsSettledUtterance = true
            voiceState = .listening
            return
        }
        isStartingListening = true
        defer { isStartingListening = false }
        await startAudioListening()
    }

    private func startAudioListening() async {
        let epoch = listeningEpoch
        do {
            try await audio.startListening(settings: settings.snapshot)
            guard listeningEpoch == epoch else {
                await audio.stopListening()
                return
            }
            acceptsSettledUtterance = true
            voiceState = .listening
        } catch {
            voiceState = .error
            errorMessage = CoordinatorSafetyGate.scrubbedError(error)
        }
    }

    func handleSettledUtterance(_ text: String) async {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if gate.pendingAction == nil, let quickCommand = Self.matchLocalVoiceCommand(trimmed) {
            switch quickCommand {
            case .skipParagraph:
                await skipCurrentParagraph()
                return
            case .nextCard:
                issueCarouselCommand(.next)
                await settleAfterTurn()
                return
            case .previousCard:
                issueCarouselCommand(.previous)
                await settleAfterTurn()
                return
            case .showUrgentCards:
                issueCarouselCommand(.showUrgent)
                await settleAfterTurn()
                return
            }
        }
        if gate.pendingAction != nil {
            refreshPendingAction()
            let outcome = await gate.handleSettledHeard(trimmed)
            if outcome == .ignored, gate.pendingAction == nil {
                refreshPendingAction()
                await sendUserText(trimmed, fromVoice: true)
                return
            }
            await applyGateOutcome(outcome)
            return
        }
        await sendUserText(trimmed, fromVoice: true)
    }

    // MARK: Confirmation controls

    func confirmPendingAction() async {
        guard let action = pendingAction else { return }
        await stopConfirmationSpeechForForegroundTap()
        let outcome = await gate.handleTap(.confirm(nonce: action.nonce))
        await applyGateOutcome(outcome)
    }

    func cancelPendingAction() async {
        guard let action = pendingAction else { return }
        await stopConfirmationSpeechForForegroundTap()
        let outcome = await gate.handleTap(.cancel(nonce: action.nonce))
        await applyGateOutcome(outcome)
    }

    /// Drops what waits for approval before Drive Mode moves to another
    /// Agent, and ends the turn under way, which could stage more for the
    /// Agent left behind. The gate is disarmed before this first suspends,
    /// even while `pendingAction` does not show what a turn staged there, and
    /// again once the turn has ended.
    func cancelPendingActionForNavigation() async {
        let turn = activeTurnTask
        let wasWaiting = gate.pendingAction != nil || pendingAction != nil
        guard wasWaiting || turn != nil else { return }
        gate.cancelPendingAction()
        pendingAction = nil
        await bargeIn()
        await turn?.value
        gate.cancelPendingAction()
        refreshPendingAction()
        if wasWaiting { backend.recordExternalOutcome("User cancelled the pending action.") }
    }

    func selectCandidate(_ index: Int) async {
        guard let action = pendingAction else { return }
        await stopConfirmationSpeechForForegroundTap()
        let outcome = await gate.handleTap(.selectCandidate(nonce: action.nonce, index: index))
        await applyGateOutcome(outcome)
    }

    func sendLastStagedDelivery() async {
        guard let staged = lastStagedDelivery else { return }
        lastStagedDelivery = nil
        let outcome = await bridge.sendStagedDraft(for: staged.agentID)
        let writeOutcome = CoordinatorSafetyGate.writeOutcome(outcome)
        if case .stagedInComposer(let agentID, let reason) = writeOutcome {
            lastStagedDelivery = StagedDelivery(agentID: agentID, reason: reason)
        }
        let summary = Self.spokenSummary(for: writeOutcome)
        appendMessage(role: .assistant, text: summary)
        backend.recordExternalOutcome("Staged draft sent: \(summary)")
        if isHandsFreeActive || isVoiceRepliesEnabled {
            voiceState = .speaking
            enqueueSpeech(summary)
            await drainSpeech()
            await audio.finishSpeechQueue()
        }
        await settleAfterTurn()
    }

    func dismissLastStagedDelivery() {
        lastStagedDelivery = nil
    }

    private func stopConfirmationSpeechForForegroundTap() async {
        guard confirmationToken != nil || audio.isSpeaking else { return }
        confirmationToken = nil
        confirmationPlaybackCompleted = false
        speechChain?.cancel()
        speechChain = nil
        await cancelAllAudioFromStore()
    }

    private func applyGateOutcome(_ outcome: CoordinatorConfirmationOutcome) async {
        switch outcome {
        case .executed(let writeOutcome):
            expiryTask?.cancel()
            expiryTask = nil
            refreshPendingAction()
            activeAssistantMessageID = nil
            if case .stagedInComposer(let agentID, let reason) = writeOutcome {
                lastStagedDelivery = StagedDelivery(agentID: agentID, reason: reason)
            } else {
                lastStagedDelivery = nil
            }
            let summary = Self.spokenSummary(for: writeOutcome)
            appendMessage(role: .assistant, text: summary)
            backend.recordExternalOutcome("User confirmed pending action: \(summary)")
            gate.clearConfirmationPromptRecency()
            if currentTurnSpeaks || isHandsFreeActive || isVoiceRepliesEnabled {
                voiceState = .speaking
                enqueueSpeech(summary)
                await drainSpeech()
                await audio.finishSpeechQueue()
            }
            await settleAfterTurn()
        case .transitionedToTaintedWrite(let action):
            refreshPendingAction()
            await presentConfirmationPrompt(for: action)
        case .wrongAttempt, .ignored:
            if case .wrongAttempt = outcome { refreshPendingAction() }
            if pendingAction != nil {
                if isHandsFreeActive {
                    await startListeningIfNeeded()
                } else {
                    voiceState = .awaitingConfirmation
                }
            } else {
                await settleAfterTurn()
            }
        case .attemptsExhausted:
            expiryTask?.cancel()
            expiryTask = nil
            refreshPendingAction()
            appendMessage(role: .assistant, text: "Confirmation attempts exhausted.")
            backend.recordExternalOutcome("Pending confirmation failed: attempts exhausted.")
            await settleAfterTurn()
        case .expired:
            refreshPendingAction()
            backend.recordExternalOutcome("Pending confirmation expired without user confirmation.")
            await settleAfterTurn()
        case .cancelled:
            refreshPendingAction()
            backend.recordExternalOutcome("User cancelled the pending action.")
            await settleAfterTurn()
        case .rejected(let reason):
            refreshPendingAction()
            gate.clearConfirmationPromptRecency()
            let cleanReason = CoordinatorSecretRedactor.redact(reason)
            appendMessage(role: .assistant, text: cleanReason)
            backend.recordExternalOutcome("Pending action rejected: \(cleanReason)")
            if pendingAction != nil {
                voiceState = .awaitingConfirmation
            } else {
                await settleAfterTurn()
            }
        }
    }

    // MARK: Audio events

    static func combinedLiveCaption(settled: String, revising: String) -> String {
        let trimmedSettled = settled.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRevising = revising.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSettled.isEmpty {
            return trimmedRevising
        }
        if trimmedRevising.isEmpty {
            return trimmedSettled
        }
        let hasSegmentBoundarySpace = settled.last?.isWhitespace == true || revising.first?.isWhitespace == true
        if !hasSegmentBoundarySpace,
            let prefixRange = trimmedRevising.range(of: trimmedSettled, options: [.anchored, .caseInsensitive])
        {
            if prefixRange.upperBound == trimmedRevising.endIndex {
                return trimmedRevising
            }
            let nextChar = trimmedRevising[prefixRange.upperBound]
            if nextChar.isWhitespace || nextChar.isPunctuation {
                return trimmedRevising
            }
        }
        if let first = trimmedRevising.first, ",.!?;:)]}'".contains(first) {
            return "\(trimmedSettled)\(trimmedRevising)"
        }
        return "\(trimmedSettled) \(trimmedRevising)"
    }

    private func handleAudioEvent(_ event: CoordinatorAudioEvent) {
        switch event {
        case .levelChanged(let level):
            inputAudioLevel = level
        case .playbackLevelChanged(let level):
            outputAudioLevel = level
        case .speechEndpointDetected:
            lastSpeechEndpointAt = Date()
        case .transcriptUpdated(let settled, let revising):
            liveCaption = Self.combinedLiveCaption(settled: settled, revising: revising)
            if awaitingSettledTranscript, revising.isEmpty, !settled.isEmpty {
                transcriptionTask?.cancel()
                transcriptionTask = nil
                awaitingSettledTranscript = false
                Task { @MainActor [weak self] in
                    await self?.handleSettledUtterance(settled)
                }
            }
        case .utteranceFinished(let settledText, let wavData):
            guard acceptsSettledUtterance else {
                if isHandsFreeActive, activeTurnTask == nil {
                    Task { @MainActor [weak self] in
                        await self?.startListeningIfNeeded()
                    }
                }
                return
            }
            if let settledText {
                let trimmed = settledText.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    stopAcceptingUtterances()
                    transcriptionTask?.cancel()
                    transcriptionTask = nil
                    liveCaption = ""
                    awaitingSettledTranscript = false
                    Task { @MainActor [weak self] in
                        await self?.handleSettledUtterance(trimmed)
                    }
                    return
                }
            }
            if let wavData {
                stopAcceptingUtterances()
                voiceState = .transcribing
                awaitingSettledTranscript = true
                transcriptionTask?.cancel()
                transcriptionTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.transcribeStudioAudio(wavData)
                }
            } else {
                stopAcceptingUtterances()
                if isHandsFreeActive {
                    Task { @MainActor [weak self] in
                        await self?.startListeningIfNeeded()
                    }
                } else {
                    voiceState = .idle
                }
            }
        case .speechPlaybackStarted:
            if turnFirstAudioAt == nil, turnDispatchedAt != nil {
                turnFirstAudioAt = Date()
                updateTurnTimings()
            }
            if pendingAction == nil {
                voiceState = .speaking
            }
        case .speechSentenceStarted(let index, let duration):
            let resolvedIndex = speechSegmentOffset + index
            activeSpokenSegmentIndex = resolvedIndex
            activeSpokenSegmentStartedAt = Date()
            activeSpokenSegmentDuration = max(0.25, duration)
        case .speechPlaybackFinished:
            outputAudioLevel = 0
            clearActiveSpokenSegment()
            guard audioCancelSuppressionDepth == 0 else { return }
            playbackFinishedCount += 1
            if confirmationToken != nil {
                if !confirmationPlaybackCompleted, !audio.isSpeaking {
                    confirmationPlaybackCompleted = true
                    gate.noteConfirmationPromptFinished()
                    if pendingAction != nil {
                        voiceState = .awaitingConfirmation
                    }
                    if isHandsFreeActive {
                        Task { @MainActor [weak self] in
                            await self?.startListeningIfNeeded()
                        }
                    }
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
            outputAudioLevel = 0
            clearActiveSpokenSegment()
            guard audioCancelSuppressionDepth == 0, !isHandlingBargeIn else { return }
            Task { @MainActor [weak self] in
                await self?.bargeIn()
            }
        case .voiceBargeInStarted:
            outputAudioLevel = 0
            clearActiveSpokenSegment()
            guard audioCancelSuppressionDepth == 0 else { return }
            Task { @MainActor [weak self] in
                await self?.handleVoiceBargeInStarted()
            }
        case .routeOrInterruptionRecovered:
            if isHandsFreeActive {
                Task { @MainActor [weak self] in
                    await self?.startListeningIfNeeded()
                }
            }
        case .failed(let message):
            stopAcceptingUtterances()
            transcriptionTask?.cancel()
            transcriptionTask = nil
            awaitingSettledTranscript = false
            confirmationToken = nil
            confirmationPlaybackCompleted = false
            modelSpeechEnqueuedForTurn = false
            gate.cancelPendingAction()
            refreshPendingAction()
            voiceState = .error
            errorMessage = CoordinatorSecretRedactor.redact(message)
        }
    }

    // MARK: Barge-in, background, and view lifecycle

    /// Called when the user starts speaking over Kev in hands-free mode.
    /// Cancels any active LLM turn or queued speech while keeping the live
    /// microphone utterance intact so the user never has to repeat themselves.
    private func handleVoiceBargeInStarted() async {
        cancelSpeculativeTurn()
        bargeInCountInSession += 1
        cancelSlowToolFeedback()
        // `CoordinatorAudioPipeline` only emits `.voiceBargeInStarted` after
        // speech confirmation (never on raw road noise), so cancelling any
        // active turn or playback here is always a deliberate user interrupt.
        let shouldCancelTurn = activeTurnTask != nil
            || speechChain != nil
            || confirmationToken != nil
            || audio.isSpeaking
            || voiceState == .speaking
            || voiceState == .thinking
            || voiceState == .executingTools
            || voiceState == .awaitingConfirmation
        guard shouldCancelTurn || voiceState != .listening else {
            acceptsSettledUtterance = true
            return
        }
        let confirmationWasComplete = confirmationPlaybackCompleted
        let activeTask = cancelActiveTasksAndResetFlags(cancelPending: false)
        _ = activeTask
        outputAudioLevel = 0
        toolActivity = nil
        liveCaption = ""
        await backend.cancelCurrentTurn()
        await transport.cancelInFlightRequests()
        if gate.pendingAction != nil {
            refreshPendingAction()
            if !confirmationWasComplete {
                gate.noteConfirmationPromptFinished(bypassEchoGate: true)
            }
        }
        acceptsSettledUtterance = true
        voiceState = .listening
    }

    func bargeIn() async {
        cancelSpeculativeTurn()
        guard !isHandlingBargeIn else { return }
        isHandlingBargeIn = true
        defer { isHandlingBargeIn = false }
        stopAcceptingUtterances()
        let hadConfirmationPresentation = confirmationToken != nil
        let confirmationWasComplete = confirmationPlaybackCompleted
        _ = cancelActiveTasksAndResetFlags(cancelPending: false)
        await backend.cancelCurrentTurn()
        await transport.cancelInFlightRequests()
        await cancelAllAudioFromStore()
        toolActivity = nil
        if gate.pendingAction != nil {
            refreshPendingAction()
            if hadConfirmationPresentation {
                if !confirmationWasComplete {
                    gate.noteConfirmationPromptFinished(bypassEchoGate: true)
                }
            } else {
                gate.cancelPendingAction()
                refreshPendingAction()
            }
        } else {
            refreshPendingAction()
        }
        if pendingAction != nil {
            if isHandsFreeActive {
                await startListeningIfNeeded()
            } else {
                voiceState = .awaitingConfirmation
            }
        } else if isHandsFreeActive {
            await startListeningIfNeeded()
        } else {
            voiceState = .idle
        }
    }

    var hasActiveTurn: Bool { activeTurnTask != nil }

    func didEnterBackground() async {
        await teardownForegroundSession()
    }

    /// Called when the user switches away from the Kev tab or dismisses the
    /// Kev sheet while the app remains in the foreground. Stops microphone
    /// capture and off-screen audio playback, while keeping any in-flight
    /// turn, tool reads (such as `read_session_transcript`), and pending
    /// confirmation cards alive so work completes seamlessly in the background.
    func viewDidDisappear() async {
        cancelSpeculativeTurn()
        isHandsFreeActive = false
        currentTurnSpeaks = false
        cancelSlowToolFeedback()
        audio.setVoiceBargeInEnabled(false)
        stopAcceptingUtterances()
        transcriptionTask?.cancel()
        transcriptionTask = nil
        awaitingSettledTranscript = false
        liveCaption = ""
        inputAudioLevel = 0
        outputAudioLevel = 0
        speechChain?.cancel()
        speechChain = nil
        clearActiveSpokenSegment()
        // Always cancel playback & mic unconditionally so closing Kev silences
        // even in-flight Kokoro synthesis or just-enqueued buffers.
        await cancelAllAudioFromStore()
        switch voiceState {
        case .listening, .transcribing, .speaking:
            voiceState = activeTurnTask != nil
                ? .thinking
                : (pendingAction != nil ? .awaitingConfirmation : .idle)
        default:
            break
        }
    }

    @discardableResult
    private func cancelActiveTasksAndResetFlags(cancelPending: Bool) -> Task<Void, Never>? {
        let activeTask = activeTurnTask
        activeTask?.cancel()
        activeTurnTask = nil
        activeTurnGeneration = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        speechChain?.cancel()
        speechChain = nil
        cancelSlowToolFeedback()
        awaitingSettledTranscript = false
        confirmationToken = nil
        confirmationPlaybackCompleted = false
        modelSpeechEnqueuedForTurn = false
        if cancelPending {
            gate.cancelPendingAction()
            refreshPendingAction()
            expiryTask?.cancel()
            expiryTask = nil
        }
        return activeTask
    }

    private func teardownForegroundSession() async {
        isHandsFreeActive = false
        stopAcceptingUtterances()
        _ = cancelActiveTasksAndResetFlags(cancelPending: true)
        await backend.cancelCurrentTurn()
        await transport.cancelInFlightRequests()
        await audio.teardownForBackground()
        voiceState = .idle
        toolActivity = nil
        liveCaption = ""
    }

    // MARK: Conversation history

    func clearConversation() async {
        cancelSpeculativeTurn()
        stopAcceptingUtterances()
        let activeTask = cancelActiveTasksAndResetFlags(cancelPending: true)
        await backend.cancelCurrentTurn()
        await transport.cancelInFlightRequests()
        await cancelAllAudioFromStore()
        await activeTask?.value
        backend.resetConversation()
        activeAssistantMessageID = nil
        currentTurnSpeaks = false
        messages.removeAll()
        droppedUntrustedDepth = 0
        turnCounter &+= 1
        memoryStore?.clearConversation()
        liveCaption = ""
        toolActivity = nil
        errorMessage = nil
        isHandsFreeActive = false
        voiceState = .idle
    }

    /// Markdown export for Send to Desktop Session. Untrusted tool bodies and
    /// any inline untrusted delimiter blocks stay redacted.
    func renderRedactedMarkdown() -> String {
        guard !messages.isEmpty else { return "" }
        var lines: [String] = ["# Coordinator Conversation", ""]
        var redactor = UntrustedExportRedactor(initialDepth: droppedUntrustedDepth)
        for message in messages {
            let body: String
            if message.isUntrustedToolOutput {
                body = CoordinatorSafetyGate.redactedUntrustedOutput
            } else {
                body = redactor.redact(message.text)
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
        let markdown = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return CoordinatorSecretRedactor.redact(markdown)
    }

    @MainActor
    struct UntrustedExportRedactor {
        private static let placeholder = CoordinatorSafetyGate.redactedUntrustedOutput
        private(set) var untrustedDepth = 0

        init(initialDepth: Int = 0) {
            untrustedDepth = max(0, initialDepth)
        }

        mutating func redact(_ text: String) -> String {
            if untrustedDepth == 0, text.range(of: "untrusted_", options: .caseInsensitive) == nil {
                return text
            }
            guard let regex = CoordinatorSafetyGate.untrustedTagRegex else {
                return untrustedDepth > 0 ? Self.placeholder : text
            }
            let matches = regex.matches(
                in: text,
                options: [],
                range: NSRange(text.startIndex..<text.endIndex, in: text))
            if matches.isEmpty {
                if untrustedDepth > 0 {
                    return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ? "" : Self.placeholder
                }
                return text
            }
            let source = text as NSString
            var output = ""
            var cursor = 0
            var malformedClose = false
            for match in matches {
                let range = match.range
                let before = source.substring(with: NSRange(location: cursor, length: range.location - cursor))
                if untrustedDepth > 0 {
                    if !before.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        output += Self.placeholder
                    }
                } else {
                    output += before
                }
                let tag = source.substring(with: range).lowercased()
                if tag.hasPrefix("</") {
                    if untrustedDepth > 0 {
                        untrustedDepth -= 1
                    } else {
                        malformedClose = true
                    }
                } else {
                    untrustedDepth += 1
                }
                cursor = range.location + range.length
            }
            let rest = source.substring(from: cursor)
            if untrustedDepth > 0 {
                if !rest.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    output += Self.placeholder
                }
            } else {
                output += rest
            }
            if malformedClose { return Self.placeholder }
            return output
        }
    }

    // MARK: Transcript Seek, Paragraph Skip, Carousel & Diagnostics

    func updateSessionCardHighlight(_ highlight: CoordinatorSessionCardHighlight) {
        sessionCardHighlights[highlight.id] = highlight
        issueCarouselCommand(.focusAgent(highlight.id))
    }

    /// Stops spoken audio immediately (keeping hands-free active) and jumps
    /// straight to the full rendered text at the end of the reply on frame 0.
    func skipToEndOfSpeech() async {
        speechChain?.cancel()
        speechChain = nil
        clearActiveSpokenSegment()
        if voiceState == .speaking {
            voiceState = pendingAction != nil ? .awaitingConfirmation : (isHandsFreeActive ? .listening : .idle)
        }
        await stopSpeakingOnlyFromStore()
        await settleAfterTurn()
    }

    /// Smoothly brings the matching session/workspace card to the front of the
    /// Car Mode carousel when Kev mentions it during a spoken reply.
    private func focusCarouselCardIfMentioned(in text: String) {
        let lower = text.lowercased()
        guard lower.count >= 4 else { return }
        let saved = bridge.savedAgentIDs
        var bestMatch: (id: ConsoleAgent.ID, score: Int)?
        for agent in bridge.agents where !saved.contains(agent.id) {
            var score = 0
            let name = agent.agent.displayName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if name.count >= 4, lower.contains(name) {
                score = max(score, name.count + 20)
            }
            if let repo = agent.repositoryCheckout?.repoName.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                repo.count >= 3, lower.contains(repo)
            {
                score = max(score, repo.count + 10)
            }
            if let ws = agent.workspaceLabel?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                ws.count >= 4, lower.contains(ws)
            {
                score = max(score, ws.count + 6)
            }
            if score > 0, score > (bestMatch?.score ?? 0) {
                bestMatch = (agent.id, score)
            }
        }
        if let bestMatch {
            issueCarouselCommand(.focusAgent(bestMatch.id))
        }
    }

    func issueCarouselCommand(_ action: CoordinatorCarouselCommand.Action) {
        carouselCommandNonce &+= 1
        carouselCommand = CoordinatorCarouselCommand(nonce: carouselCommandNonce, action: action)
    }

    /// Jumps live speech playback and highlight directly to the tapped segment
    /// with 0ms optimistic visual feedback without re-querying the LLM.
    func seekToSpokenSegment(id targetID: Int) async {
        guard let targetPos = spokenSegments.firstIndex(where: { $0.id == targetID }) else { return }
        let remaining = Array(spokenSegments[targetPos...])
        guard !remaining.isEmpty else { return }

        // Frame-0 optimistic state flip so tap-to-seek feels instantaneous.
        speechChain?.cancel()
        speechChain = nil
        speechSegmentOffset = targetID
        activeSpokenSegmentIndex = targetID
        activeSpokenSegmentStartedAt = Date()
        activeSpokenSegmentDuration = max(0.8, Double(remaining[0].text.count) * 0.055)
        currentTurnSpeaks = true
        voiceState = .speaking

        await stopSpeakingOnlyFromStore()
        // Bail cleanly if another seek or cancel happened during audio stop.
        guard activeSpokenSegmentIndex == targetID, speechSegmentOffset == targetID else { return }
        for segment in remaining {
            enqueueSpeech(segment.text)
        }
    }

    /// Skips ahead to the first sentence of the next paragraph (or stops
    /// speaking if already in the final paragraph).
    func skipCurrentParagraph() async {
        guard !spokenSegments.isEmpty else { return }
        let currentID = activeSpokenSegmentIndex ?? spokenSegments.first?.id ?? 0
        let currentParagraph = spokenSegments.first(where: { $0.id == currentID })?.paragraphIndex ?? 0
        if let next = spokenSegments.first(where: { $0.id > currentID && $0.paragraphIndex > currentParagraph }) {
            await seekToSpokenSegment(id: next.id)
        } else {
            speechChain?.cancel()
            speechChain = nil
            await stopSpeakingOnlyFromStore()
            clearActiveSpokenSegment()
            await settleAfterTurn()
        }
    }

    func autoDreamDiagnostics(memoryStore: CoordinatorMemoryStore) -> CoordinatorDreamDiagnostics {
        let s = settings.snapshot
        let settingsSummary =
            "tts=\(s.ttsMode.rawValue), voice=\(s.ttsVoice), speed=\(String(format: "%.2f", s.ttsSpeed)), "
            + "stt=\(s.sttMode.rawValue), vad_silence=\(String(format: "%.2f", s.vadSilenceSeconds))s, "
            + "hfp=\(s.useCarHandsFreeHFP)"
        return CoordinatorDreamDiagnostics(
            voiceTurns: voiceTurnsInSession,
            cancelledTurns: cancelledTurnsInSession,
            bargeInCount: bargeInCountInSession,
            lastTurnTimings: lastTurnTimings,
            settingsSummary: settingsSummary,
            existingMemoryKeys: memoryStore.memories.map(\.key),
            existingSkillNames: memoryStore.skills.map(\.name),
            recentBugFingerprints: memoryStore.reportedBugFingerprints.map(\.fingerprint))
    }

    func resetDreamSessionCounters() {
        voiceTurnsInSession = 0
        cancelledTurnsInSession = 0
        bargeInCountInSession = 0
    }

    enum LocalVoiceCommand: Equatable, Sendable {
        case skipParagraph
        case nextCard
        case previousCard
        case showUrgentCards
    }

    static func matchLocalVoiceCommand(_ text: String) -> LocalVoiceCommand? {
        let normalized = text
            .lowercased()
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters))
        switch normalized {
        case "skip", "skip paragraph", "skip this paragraph", "next paragraph", "skip ahead", "fast forward":
            return .skipParagraph
        case "next card", "swipe next":
            return .nextCard
        case "previous card", "last card", "swipe back":
            return .previousCard
        case "show blocked", "blocked cards", "show urgent":
            return .showUrgentCards
        default:
            return nil
        }
    }

    static func inferParagraphIndex(sentence: String, assistantText: String?, fallback: Int) -> Int {
        guard let assistantText, !assistantText.isEmpty,
            let range = assistantText.range(of: sentence)
        else { return fallback }
        let prefix = assistantText[..<range.lowerBound]
        return prefix.components(separatedBy: "\n\n").count - 1
    }

    // MARK: Helpers

    private static func formatDisplayedUserMessage(
        text: String,
        attachments: [CoordinatorAttachment]
    ) -> String {
        guard !attachments.isEmpty else { return text }
        let labels = attachments.map { attachment in
            attachment.isImage
                ? "[Image: \(attachment.filename)]"
                : "[File: \(attachment.filename)]"
        }
        let header = labels.joined(separator: " ")
        return text.isEmpty ? header : "\(header)\n\(text)"
    }

    @ObservationIgnored private var activeTurnBackendMode: CoordinatorBackendMode?

    static func hostSessionKey(for id: ConsoleAgent.ID) -> String {
        "\(id.hostID.uuidString):\(id.paneID)"
    }

    private var currentHostSessionKey: String? {
        guard settings.snapshot.backendMode == .hostSession,
            let linked = harnessBackend?.linkedLiveSession()
        else { return nil }
        return Self.hostSessionKey(for: linked.id)
    }

    private func backfillHostSessionTagForTurn(
        userMessageID: UUID?,
        assistantMessageID: UUID?
    ) {
        let completed = harnessBackend?.takeLastCompletedTurnEntryIDs()
        guard let key = completed?.sessionKey ?? currentHostSessionKey else { return }
        if let userID = userMessageID,
            let idx = messages.lastIndex(where: { $0.id == userID })
        {
            if messages[idx].hostSessionID == nil {
                messages[idx].hostSessionID = key
            }
            if let ids = completed?.userIDs, !ids.isEmpty {
                messages[idx].hostEntryIDs = ids
            }
        }
        if let assistantID = assistantMessageID,
            let idx = messages.lastIndex(where: { $0.id == assistantID })
        {
            if messages[idx].hostSessionID == nil {
                messages[idx].hostSessionID = key
            }
            if let ids = completed?.assistantIDs, !ids.isEmpty {
                messages[idx].hostEntryIDs = ids
            }
        }
    }

    @discardableResult
    private func appendMessage(
        role: ConversationMessage.Role,
        text: String,
        isUntrustedToolOutput: Bool = false,
        hostSessionID: String? = nil
    ) -> UUID {
        let message = ConversationMessage(
            role: role,
            text: text,
            isUntrustedToolOutput: isUntrustedToolOutput,
            hostSessionID: hostSessionID)
        messages.append(message)
        trimMessagesIfNeeded()
        persistConversation()
        return message.id
    }

    private func trimMessagesIfNeeded() {
        guard messages.count > Self.maxMessages else { return }
        let dropCount = messages.count - Self.maxMessages
        var redactor = UntrustedExportRedactor(initialDepth: droppedUntrustedDepth)
        for message in messages[..<dropCount] where !message.isUntrustedToolOutput {
            _ = redactor.redact(message.text)
        }
        droppedUntrustedDepth = redactor.untrustedDepth
        messages = Array(messages.suffix(Self.maxMessages))
    }

    private func appendSpokenSegment(_ segment: SpokenSegment) {
        spokenSegments.append(segment)
        guard spokenSegments.count > Self.maxSpokenSegments else { return }
        spokenSegments = Array(spokenSegments.suffix(Self.maxSpokenSegments))
    }

    private func persistConversation() {
        guard let memoryStore else { return }
        var redactor = UntrustedExportRedactor(initialDepth: droppedUntrustedDepth)
        let persisted: [CoordinatorPersistedMessage] = messages.compactMap { message in
            guard !message.isUntrustedToolOutput else { return nil }
            let clean = CoordinatorSecretRedactor.redact(redactor.redact(message.text))
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty else { return nil }
            return CoordinatorPersistedMessage(
                id: message.id,
                role: message.role.rawValue,
                text: clean,
                hostSessionID: message.hostSessionID,
                hostEntryIDs: message.hostEntryIDs.isEmpty ? nil : message.hostEntryIDs)
        }
        memoryStore.saveConversation(persisted)
    }

    private func refreshPendingAction() {
        pendingAction = gate.pendingAction
        syncEndpointingContext()
        if pendingAction == nil {
            expiryTask?.cancel()
            expiryTask = nil
            confirmationToken = nil
            confirmationPlaybackCompleted = false
        }
    }

    func beginSpeculativeTurnIfEligible(partialText: String) {
        guard settings.snapshot.backendMode == .directModel,
            let directBackend,
            settings.snapshot.sttMode == .onDevicePreferred,
            gate.pendingAction == nil,
            activeTurnTask == nil,
            currentTurnSpeaks,
            currentEndpointingContext == .normal
        else { return }
        let trimmed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, Self.matchLocalVoiceCommand(trimmed) == nil else {
            cancelSpeculativeTurn()
            return
        }
        _ = directBackend.beginSpeculativeRound1(userText: trimmed)
    }

    func cancelSpeculativeTurn() {
        directBackend?.cancelSpeculativeRound1()
    }

    private var currentEndpointingContext: CoordinatorEndpointingContext {
        switch pendingAction {
        case .blockedApproval:
            return .confirmWithCode
        case .taintedWrite, .disambiguation:
            return .confirmSimple
        case nil:
            return .normal
        }
    }

    private func syncEndpointingContext() {
        audio.setEndpointingContext(currentEndpointingContext)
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
        let spokenText = CoordinatorSpeechPronunciation.normalizeForSpeech(text)
        guard !spokenText.isEmpty else { return }
        let previous = speechChain
        let snapshot = settings.snapshot
        // Start synthesis immediately so sentence N+1 is already synthesizing
        // while sentence N plays, while still preserving strict playback order.
        let synthesisTask = Task<Data?, Never> { @MainActor [weak self] in
            guard !Task.isCancelled, let self else { return nil }
            switch snapshot.ttsMode {
            case .onDeviceKokoro:
                return await self.synthesizeLocalKokoro(
                    text: spokenText, voice: snapshot.ttsVoice, speed: snapshot.ttsSpeed)
            case .onDevicePocketTTS:
                return await self.synthesizeLocalTTS(
                    provider: self.localPocketTTS,
                    text: spokenText, voice: snapshot.ttsVoice, speed: snapshot.ttsSpeed)
            case .studioTTSPreferred:
                var wavData: Data?
                do {
                    let data = try await self.transport.synthesizeSpeech(
                        text: spokenText,
                        model: snapshot.ttsModelID,
                        voice: snapshot.ttsVoice,
                        speed: snapshot.ttsSpeed)
                    if !data.isEmpty { wavData = data }
                } catch {
                    wavData = nil
                }
                if wavData == nil, !Task.isCancelled {
                    wavData = await self.synthesizeLocalKokoro(
                        text: spokenText, voice: snapshot.ttsVoice, speed: snapshot.ttsSpeed)
                }
                return wavData
            case .onDeviceSpeech:
                return nil
            }
        }
        speechChain = Task { @MainActor [weak self] in
            await withTaskCancellationHandler {
                let wavData = await synthesisTask.value
                await previous?.value
                guard !Task.isCancelled, let self else { return }
                await self.audio.enqueueSpeechSentence(spokenText, wavData: wavData)
            } onCancel: {
                synthesisTask.cancel()
            }
        }
    }

    private func synthesizeLocalKokoro(text: String, voice: String, speed: Double) async -> Data? {
        await synthesizeLocalTTS(provider: localTTS, text: text, voice: voice, speed: speed)
    }

    private func synthesizeLocalTTS(
        provider: (any CoordinatorLocalTTSProvider)?,
        text: String,
        voice: String,
        speed: Double
    ) async -> Data? {
        guard let provider, await provider.isInstalled() else { return nil }
        do {
            let data = try await provider.synthesize(text: text, voice: voice, speed: speed)
            return data.isEmpty ? nil : data
        } catch {
            return nil
        }
    }

    private func transcribeStudioAudio(_ wavData: Data) async {
        do {
            let transcript = try await transport.transcribeAudio(
                wavData: wavData,
                model: settings.snapshot.sttModelID,
                prompt: nil)
            guard !Task.isCancelled else { return }
            transcriptionTask = nil
            awaitingSettledTranscript = false
            let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                await settleAfterTurn()
                return
            }
            liveCaption = ""
            await handleSettledUtterance(trimmed)
        } catch {
            guard !Task.isCancelled else { return }
            transcriptionTask = nil
            awaitingSettledTranscript = false
            voiceState = .error
            errorMessage = CoordinatorSafetyGate.scrubbedError(error)
            if isHandsFreeActive {
                await startListeningIfNeeded()
            }
        }
    }

    private func drainSpeech() async {
        await speechChain?.value
    }

    private func interruptSpeech(keepListeningForHandsFree: Bool = false) async {
        if !keepListeningForHandsFree {
            stopAcceptingUtterances()
        }
        speechChain?.cancel()
        speechChain = nil
        transcriptionTask?.cancel()
        transcriptionTask = nil
        awaitingSettledTranscript = false
        confirmationToken = nil
        confirmationPlaybackCompleted = false
        modelSpeechEnqueuedForTurn = false
        clearActiveSpokenSegment()
        if keepListeningForHandsFree {
            if audio.isSpeaking {
                await stopSpeakingOnlyFromStore()
            }
        } else if audio.isSpeaking || audio.isListening {
            await cancelAllAudioFromStore()
        }
    }

    private func clearActiveSpokenSegment() {
        activeSpokenSegmentIndex = nil
        activeSpokenSegmentStartedAt = nil
        activeSpokenSegmentDuration = 0
    }

    private func updateTurnTimings() {
        guard let dispatched = turnDispatchedAt else { return }
        let sttMs: Int?
        if let endpoint = lastSpeechEndpointAt, endpoint <= dispatched,
            dispatched.timeIntervalSince(endpoint) < 15
        {
            sttMs = Int((dispatched.timeIntervalSince(endpoint) * 1000).rounded())
        } else {
            sttMs = nil
        }
        let llmMs = turnFirstTokenAt.map { max(0, Int(($0.timeIntervalSince(dispatched) * 1000).rounded())) }
        let ttsMs: Int?
        if let audioStart = turnFirstAudioAt, let sentenceStart = turnFirstSentenceAt ?? turnFirstTokenAt {
            ttsMs = max(0, Int((audioStart.timeIntervalSince(sentenceStart) * 1000).rounded()))
        } else {
            ttsMs = nil
        }
        let totalMs: Int?
        if let audioStart = turnFirstAudioAt {
            let origin = (sttMs != nil ? lastSpeechEndpointAt : nil) ?? dispatched
            totalMs = max(0, Int((audioStart.timeIntervalSince(origin) * 1000).rounded()))
        } else {
            totalMs = nil
        }
        lastTurnTimings = CoordinatorTurnTimings(
            sttMs: sttMs,
            llmFirstTokenMs: llmMs,
            ttsFirstChunkMs: ttsMs,
            totalEndToEndMs: totalMs)
    }

    private func stopSpeakingOnlyFromStore() async {
        audioCancelSuppressionDepth += 1
        await audio.stopSpeakingOnly()
        audioCancelSuppressionDepth -= 1
    }

    private func stopAcceptingUtterances() {
        listeningEpoch &+= 1
        acceptsSettledUtterance = false
    }

    private func cancelAllAudioFromStore() async {
        audioCancelSuppressionDepth += 1
        await audio.cancelAllAudio()
        audioCancelSuppressionDepth -= 1
    }

    /// Currently linked live Host Coordinator session, when running in `.hostSession` mode.
    var linkedHostSession: ConsoleAgent? {
        guard settings.snapshot.backendMode == .hostSession else { return nil }
        return harnessBackend?.linkedLiveSession()
    }

    /// Resets the linked Host session's primed flag so the next turn sent to a
    /// freshly launched session seeds prior visual chat history cleanly.
    func prepareForFreshHostSession() {
        harnessBackend?.prepareForFreshSession()
    }

    /// Pulls recent turns from the linked Host Coordinator session so messages typed on
    /// desktop appear in Kev's mobile Chat view when returning to the screen, replacing
    /// only the overlapping window of messages owned by that Host session so pre-switch
    /// Direct turns, older owned turns outside the sync window, earlier Host sessions,
    /// and interleaved Direct turns stay intact with zero duplication.
    func syncFromHostSessionIfNeeded() async {
        guard settings.snapshot.backendMode == .hostSession,
            activeTurnTask == nil,
            let harnessBackend
        else { return }
        let generationBeforeSync = turnCounter
        guard let result = await harnessBackend.syncMessagesWithSessionKey(),
            !result.messages.isEmpty
        else { return }
        // Drop stale sync if a user turn started/completed or backend mode changed while awaiting.
        guard settings.snapshot.backendMode == .hostSession,
            activeTurnTask == nil,
            turnCounter == generationBeforeSync
        else { return }
        let updated = Self.replacingHostSessionMessages(
            in: messages, for: result.sessionKey, with: result.messages)
        let existingPairs = messages.map { ($0.role, $0.text, $0.hostSessionID, $0.hostEntryIDs) }
        let updatedPairs = updated.map { ($0.role, $0.text, $0.hostSessionID, $0.hostEntryIDs) }
        guard existingPairs.count != updatedPairs.count
            || zip(existingPairs, updatedPairs).contains(where: { $0 != $1 })
        else { return }
        messages = updated
        trimMessagesIfNeeded()
        persistConversation()
    }

    /// Replaces only the overlapping window of messages owned by `sessionKey` with `synced`,
    /// keeping every owned message before the first overlapping entry (and keeping all owned
    /// messages when nothing overlaps a bounded tail window), plus preserving full stored text
    /// when a byte-capped sync clipped a prefix, and keeping all Direct / other-session turns.
    static func replacingHostSessionMessages(
        in existing: [ConversationMessage],
        for sessionKey: String,
        with synced: [(role: ConversationMessage.Role, text: String, entryID: String?)]
    ) -> [ConversationMessage] {
        guard !synced.isEmpty else { return existing }
        guard let firstOwned = existing.firstIndex(where: { $0.hostSessionID == sessionKey }) else {
            return existing + synced.map {
                ConversationMessage(
                    role: $0.role, text: $0.text, hostSessionID: sessionKey,
                    hostEntryIDs: $0.entryID.map { [$0] } ?? [])
            }
        }
        let owned = existing[firstOwned...].filter { $0.hostSessionID == sessionKey }
        let syncedEntryIDs = Set(synced.compactMap(\.entryID))

        // Preserve full stored text when the byte cap clipped an existing entry's text to a prefix.
        var storedTextByEntryID: [String: String] = [:]
        for msg in owned where msg.hostEntryIDs.count == 1 {
            if let entryID = msg.hostEntryIDs.first {
                storedTextByEntryID[entryID] = msg.text
            }
        }
        let replacement: [ConversationMessage] = synced.map { item in
            let text: String
            if let entryID = item.entryID,
                let stored = storedTextByEntryID[entryID],
                stored.count > item.text.count,
                stored.hasPrefix(item.text)
            {
                text = stored
            } else {
                text = item.text
            }
            return ConversationMessage(
                role: item.role, text: text, hostSessionID: sessionKey,
                hostEntryIDs: item.entryID.map { [$0] } ?? [])
        }

        func untaggedMatches(
            _ msg: ConversationMessage,
            _ item: (role: ConversationMessage.Role, text: String, entryID: String?)
        ) -> Bool {
            guard msg.hostEntryIDs.isEmpty, msg.role == item.role else { return false }
            if msg.text == item.text { return true }
            return msg.text.count >= 24 && item.text.count >= 24
                && (msg.text.hasPrefix(item.text) || item.text.hasPrefix(msg.text))
        }

        var keptOlderOwned: [ConversationMessage]
        if let firstOverlap = owned.firstIndex(where: { msg in
            !msg.hostEntryIDs.isEmpty && msg.hostEntryIDs.contains(where: { syncedEntryIDs.contains($0) })
        }) {
            var overlapStart = firstOverlap
            // Walk backwards across any contiguous untagged turn(s) immediately preceding
            // `firstOverlap` (e.g. an interrupted turn that didn't capture entry IDs before
            // the next turn completed) so they are replaced rather than duplicated.
            var untaggedRunStart = firstOverlap
            while untaggedRunStart > 0 && owned[untaggedRunStart - 1].hostEntryIDs.isEmpty {
                untaggedRunStart -= 1
            }
            if untaggedRunStart < firstOverlap {
                var syncedCursor = synced.firstIndex(where: { item in
                    guard let id = item.entryID else { return false }
                    return owned[firstOverlap].hostEntryIDs.contains(id)
                }) ?? 0
                var idx = firstOverlap - 1
                while idx >= untaggedRunStart && syncedCursor > 0 {
                    let msg = owned[idx]
                    if let match = synced[..<syncedCursor].lastIndex(where: { untaggedMatches(msg, $0) }) {
                        overlapStart = idx
                        syncedCursor = match
                        idx -= 1
                        continue
                    }
                    // An interrupted turn may have left a short partial assistant bubble
                    // immediately after its user message; if the preceding untagged user
                    // message matches an earlier entry in `synced`, replace the whole pair.
                    if msg.role == .assistant,
                        idx > untaggedRunStart,
                        owned[idx - 1].role == .user,
                        let userMatch = synced[..<syncedCursor].lastIndex(where: {
                            untaggedMatches(owned[idx - 1], $0)
                        })
                    {
                        overlapStart = idx - 1
                        syncedCursor = userMatch
                        idx -= 2
                        continue
                    }
                    break
                }
            }

            keptOlderOwned = Array(owned[..<overlapStart])

            // If `owned[firstOverlap]` combined multiple assistant entries (e.g. ["a1", "a2"])
            // and the bounded incoming window starts inside it (at "a2"), preserve the dropped
            // earlier part ("a1") before `replacement` so nothing is lost.
            if overlapStart == firstOverlap {
                let partial = owned[firstOverlap]
                if partial.hostEntryIDs.count > 1,
                    let firstCoveredOffset = partial.hostEntryIDs.firstIndex(where: { syncedEntryIDs.contains($0) }),
                    firstCoveredOffset > 0
                {
                    let droppedIDs = Array(partial.hostEntryIDs[..<firstCoveredOffset])
                    let firstCoveredID = partial.hostEntryIDs[firstCoveredOffset]
                    let firstCoveredText = synced.first(where: { $0.entryID == firstCoveredID })?.text ?? ""
                    var preservedPrefix: String?
                    if !firstCoveredText.isEmpty,
                        let range = partial.text.range(of: "\n\n" + firstCoveredText, options: .backwards)
                    {
                        let candidate = String(partial.text[..<range.lowerBound])
                        if !candidate.isEmpty {
                            preservedPrefix = candidate
                        }
                    }
                    if preservedPrefix == nil {
                        let chunks = partial.text.components(separatedBy: "\n\n")
                        if chunks.count == partial.hostEntryIDs.count {
                            let candidate = chunks[..<firstCoveredOffset].joined(separator: "\n\n")
                            if !candidate.isEmpty {
                                preservedPrefix = candidate
                            }
                        }
                    }
                    if let preservedPrefix {
                        keptOlderOwned.append(
                            ConversationMessage(
                                role: partial.role,
                                text: preservedPrefix,
                                hostSessionID: sessionKey,
                                hostEntryIDs: droppedIDs))
                    }
                }
            }
        } else {
            // Only search untagged messages strictly after the last ID-tagged message so a
            // repeated short prompt (e.g. "Status?") from an earlier untagged/failed send
            // can never anchor before and wipe later ID-tagged turns.
            let trailingUntaggedStart = (owned.lastIndex(where: { !$0.hostEntryIDs.isEmpty }) ?? -1) + 1
            let trailingUntagged = owned[trailingUntaggedStart...]
            if let exactTextAnchor = trailingUntagged.lastIndex(where: { msg in
                msg.role == synced[0].role && msg.text == synced[0].text
            }) {
                keptOlderOwned = Array(owned[..<exactTextAnchor])
            } else if synced[0].text.count >= 24, let prefixAnchor = trailingUntagged.lastIndex(where: { msg in
                msg.role == synced[0].role
                    && msg.text.count >= 24
                    && (msg.text.hasPrefix(synced[0].text) || synced[0].text.hasPrefix(msg.text))
            }) {
                keptOlderOwned = Array(owned[..<prefixAnchor])
            } else {
                // Nothing in the bounded incoming window overlaps stored owned messages
                // (e.g. session advanced past the 30-entry window on desktop): keep them all.
                keptOlderOwned = owned
            }
        }
        let before = existing[..<firstOwned].filter { $0.hostSessionID != sessionKey }
        let after = existing[firstOwned...].filter { $0.hostSessionID != sessionKey }
        return Array(before) + keptOlderOwned + replacement + Array(after)
    }

    private static func pairsEqual(
        _ lhs: [(ConversationMessage.Role, String)],
        _ rhs: [(ConversationMessage.Role, String)]
    ) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) where a.0 != b.0 || a.1 != b.1 {
            return false
        }
        return true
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
        case .stagedInComposer(_, let reason):
            let clean = CoordinatorSafetyGate.sanitizedSpokenLabel(reason, limit: 160)
            if clean.isEmpty {
                return "Staged in the Composer draft."
            }
            return "Staged in the Composer draft: \(clean)"
        case .clearedStagedDraft:
            return "Discarded the staged draft."
        case .created:
            return "Session created."
        case .answered:
            return "Answered the prompt."
        case .savedMemory(let key):
            return "Saved memory '\(key)'."
        case .deletedMemory(let key):
            return "Deleted memory '\(key)'."
        case .savedSkill(let name):
            return "Saved skill '\(name)'."
        case .deletedSkill(let name):
            return "Deleted skill '\(name)'."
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
