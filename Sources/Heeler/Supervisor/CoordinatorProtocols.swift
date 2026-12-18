@preconcurrency import AVFoundation
import Foundation

// MARK: - Settings & Configuration Contracts

/// How the Coordinator reaches its inference / audio models.
enum CoordinatorEndpointMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Authenticated ephemeral `127.0.0.1:0` loopback relay over a dedicated
    /// `PortPreviewLink` SSH connection to `localhost:<port>` on a chosen Host.
    case studioTunnel
    /// Direct HTTPS OpenAI-compatible API endpoint (e.g. hosted provider or TLS proxy).
    case directHTTPS

    var id: String { rawValue }
}

/// Speech-to-text source for Coordinator voice turns.
enum CoordinatorSTTMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// On-device iOS 26 `DeviceVoiceTranscriber` (`SpeechAnalyzer` + `DictationTranscriber`),
    /// falling back to Studio STT when unavailable and configured.
    case onDevicePreferred
    /// Studio `/v1/audio/transcriptions` (e.g. Qwen3-ASR / whisper-large-v3-turbo).
    case studioASR

    var id: String { rawValue }
}

/// Text-to-speech source for Coordinator spoken replies.
enum CoordinatorTTSMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// On-device CoreML/ANE Kokoro-82M neural speech (downloaded separately on
    /// user request, never bundled in the app), falling back to system speech
    /// while not downloaded or on error.
    case onDeviceKokoro
    /// Remote `/v1/audio/speech`, falling back to on-device Kokoro when
    /// downloaded or system speech otherwise.
    case studioTTSPreferred
    /// On-device `AVSpeechSynthesizer` buffer rendering only.
    case onDeviceSpeech

    var id: String { rawValue }
}

/// Download and readiness state of the optional on-device Kokoro CoreML model.
enum CoordinatorLocalTTSState: Equatable, Sendable {
    case notDownloaded
    case downloading
    case ready(byteCount: Int64)
    case failed(String)
}

/// On-device neural TTS provider backed by an on-demand downloaded CoreML model.
protocol CoordinatorLocalTTSProvider: Sendable {
    func status() async -> CoordinatorLocalTTSState
    func isInstalled() async -> Bool
    func downloadAndPrepare(voice: String) async throws -> Int64
    func synthesize(text: String, voice: String, speed: Double) async throws -> Data
    func unloadFromMemory() async
    func removeDownloadedModel() async throws
}

/// Confirmation policy for medium-risk write actions (`send_prompt`, `create_session`, `stop_session`).
/// High-risk `answer_blocked_prompt` ALWAYS requires two-turn deterministic confirmation regardless.
enum CoordinatorConfirmationPolicy: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Untainted, unambiguous medium writes run immediately; tainted writes and
    /// all blocked-prompt approvals require deterministic confirmation.
    case confirmApprovalsAndTaintedWrites
    /// Every write action requires deterministic confirmation.
    case confirmAllWrites

    var id: String { rawValue }
}

/// Immutable value snapshot of Coordinator settings shared across Transport,
/// Engine, Audio, and UI tracks without cross-track concrete dependencies.
struct CoordinatorSettingsSnapshot: Equatable, Sendable {
    var isEnabled: Bool
    var endpointMode: CoordinatorEndpointMode
    var tunnelHostID: Host.ID?
    var tunnelRemoteHost: String
    var tunnelRemotePort: UInt16
    var directBaseURL: String
    var chatModelID: String
    var sttModelID: String
    var ttsModelID: String
    var ttsVoice: String
    var ttsSpeed: Double
    var sttMode: CoordinatorSTTMode
    var ttsMode: CoordinatorTTSMode
    var useCarHandsFreeHFP: Bool
    var confirmationPolicy: CoordinatorConfirmationPolicy
    var proactiveAlertsInDriveMode: Bool
    var vadSilenceSeconds: Double
    var disableReasoningForVoice: Bool

    static let `default` = CoordinatorSettingsSnapshot(
        isEnabled: false,
        endpointMode: .studioTunnel,
        tunnelHostID: nil,
        tunnelRemoteHost: "localhost",
        tunnelRemotePort: 11234,
        directBaseURL: "",
        chatModelID: "",
        sttModelID: "",
        ttsModelID: "",
        ttsVoice: "af_heart",
        ttsSpeed: 1.0,
        sttMode: .onDevicePreferred,
        ttsMode: .onDeviceKokoro,
        useCarHandsFreeHFP: false,
        confirmationPolicy: .confirmApprovalsAndTaintedWrites,
        proactiveAlertsInDriveMode: true,
        vadSilenceSeconds: 1.0,
        disableReasoningForVoice: true)
}

/// Read-only settings contract consumed by Tracks B and C (implemented by
/// Track A's `CoordinatorSettings`).
@MainActor
protocol CoordinatorSettingsReading: AnyObject {
    var snapshot: CoordinatorSettingsSnapshot { get }
    func apiKey(for destinationID: String) -> String?
    func hasConsent(for destinationID: String) -> Bool
}

// MARK: - Studio / OpenAI Inference Transport Contracts

struct StudioModelInfo: Identifiable, Equatable, Hashable, Codable, Sendable {
    let id: String
    let capabilities: [String]
    let state: String?
    let contextLength: Int?

    init(id: String, capabilities: [String] = [], state: String? = nil, contextLength: Int? = nil) {
        self.id = id
        self.capabilities = capabilities
        self.state = state
        self.contextLength = contextLength
    }
}

enum StudioChatRole: String, Codable, Sendable {
    case system
    case user
    case assistant
    case tool
}

struct StudioToolCall: Equatable, Codable, Sendable {
    let id: String
    let name: String
    /// Raw JSON object string accumulated from streaming deltas.
    let argumentsJSON: String

    init(id: String, name: String, argumentsJSON: String) {
        self.id = id
        self.name = name
        self.argumentsJSON = argumentsJSON
    }
}

struct StudioChatMessage: Equatable, Codable, Sendable {
    let role: StudioChatRole
    var content: String?
    let toolCalls: [StudioToolCall]?
    let toolCallID: String?
    let name: String?

    init(
        role: StudioChatRole,
        content: String? = nil,
        toolCalls: [StudioToolCall]? = nil,
        toolCallID: String? = nil,
        name: String? = nil
    ) {
        self.role = role
        self.content = content
        self.toolCalls = toolCalls
        self.toolCallID = toolCallID
        self.name = name
    }
}

struct StudioToolDefinition: Equatable, Sendable {
    let name: String
    let description: String
    /// JSON Schema object for `function.parameters` serialized as UTF-8 JSON data.
    let parametersSchemaJSON: Data

    init(name: String, description: String, parametersSchemaJSON: Data) {
        self.name = name
        self.description = description
        self.parametersSchemaJSON = parametersSchemaJSON
    }
}

enum StudioChatStreamEvent: Equatable, Sendable {
    case textDelta(String)
    case toolCalls([StudioToolCall])
    case finished(finishReason: String?)
}

/// Transport contract for Studio `mlx-route` (via authenticated loopback relay)
/// and Direct HTTPS endpoints (implemented by Track A's `StudioAPIClient`).
protocol StudioTransport: Sendable {
    func listModels() async throws -> [StudioModelInfo]
    func streamChat(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool,
        onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
    ) async throws
    func transcribeAudio(wavData: Data, model: String, prompt: String?) async throws -> String
    func synthesizeSpeech(text: String, model: String, voice: String, speed: Double) async throws -> Data
    func cancelInFlightRequests() async
}

// MARK: - Console & ActionQueue Bridge Contracts

/// Truthful delivery outcome for sending a prompt to an existing Agent.
enum AgentDeliveryOutcome: Equatable, Sendable {
    case sent(ConsoleAgent.ID)
    /// Prompt left the device but the Host did not confirm receipt; never re-sent.
    case sentUncertain(ConsoleAgent.ID)
    /// Direct send was refused or unavailable; prompt staged in Composer draft instead.
    case stagedInComposer(ConsoleAgent.ID, reason: String)
}

/// Truthful outcome for headless `ConsoleStore.stopAgent(_:)`.
enum AgentStopOutcome: Equatable, Sendable {
    /// Agent was `.working` and left `.working` within `interrupt.wait.window`.
    case stopped
    /// Keys were sent, but the Agent did not confirm leaving `.working` within the window.
    case keysSent(currentStatus: AgentStatus)
    /// Keys went out but the Agent left background work running.
    case leftRunning(String)
    /// Agent was not `.working` (`.idle`, `.done`, `.error`, `.unknown`); no keys sent.
    case notRunning(currentStatus: AgentStatus)
    /// Agent is `.blocked`; refusing Esc so live prompts cannot be accidentally cancelled.
    case blockedRequiresPromptAnswer
    /// Projection has no headless stop without an open terminal attach (e.g. Grok/unsupported).
    case unsupportedWithoutOpenTerminal
    case failed(String)
}

/// Compact read-only snippet of a loaded chat entry for `get_session_details`.
struct CoordinatorTranscriptSnippet: Equatable, Sendable {
    let role: String
    let text: String
}

/// Injectable bridge over `ConsoleStore` & `ActionQueueStore` so Track B is
/// 100% unit-testable without live SSH transports.
@MainActor
protocol CoordinatorConsoleBridge: AnyObject {
    var hosts: [Host] { get }
    var connectedHostIDs: Set<Host.ID> { get }
    var agents: [ConsoleAgent] { get }
    var savedAgentIDs: Set<ConsoleAgent.ID> { get }
    var workspacesByHost: [Host.ID: [ConsoleWorkspace]] { get }
    var actionQueueItems: [ActionQueueItem] { get }

    func capabilities(for hostID: Host.ID) -> HostCapabilities
    func offersPortPreview(for hostID: Host.ID) -> Bool
    func portPreviewLink(for hostID: Host.ID) -> PortPreviewLink?

    func refreshActionQueue()
    func enrichActionQueue(agentID: ConsoleAgent.ID, force: Bool) async
    func isActionQueueHostReady(for hostID: Host.ID) -> Bool
    func canAnswerInline(agent: ConsoleAgent) -> Bool
    func performActionQueueChoice(agentID: ConsoleAgent.ID, choice: ActionQueueChoice) async -> Bool
    func isLocallyDismissedInActionQueue(_ agentID: ConsoleAgent.ID) -> Bool

    func recentChatTail(for agentID: ConsoleAgent.ID, maxEntries: Int, maxBytes: Int) -> [CoordinatorTranscriptSnippet]?
    func readAgentScreen(for agent: ConsoleAgent) async throws -> ANSIScreen

    func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome
    func stagedDraft(for agentID: ConsoleAgent.ID) -> String?
    func sendStagedDraft(for agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome
    func launchAgentSession(
        on hostID: Host.ID,
        workspace: ConsoleWorkspace,
        kind: SupportedAgentKind,
        suppressAutoTrust: Bool
    ) async throws -> ConsoleAgent.ID
    func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome
    func focusAgent(_ agentID: ConsoleAgent.ID, surface: AgentDetailSurface?)
}

extension CoordinatorConsoleBridge {
    func stagedDraft(for _: ConsoleAgent.ID) -> String? { nil }

    func sendStagedDraft(for agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        guard let draft = stagedDraft(for: agentID) else {
            return .stagedInComposer(agentID, reason: String(localized: "No staged message in Composer."))
        }
        return await deliverAgentPrompt(draft, to: agentID)
    }
}

// MARK: - Audio Pipeline & Hardware Test Seams

/// Events pushed from `CoordinatorAudioIO` to `CoordinatorStore`.
enum CoordinatorAudioEvent: Equatable, Sendable {
    case levelChanged(Double)
    case transcriptUpdated(settled: String, revising: String)
    case utteranceFinished(settledText: String?, wavData: Data?)
    case speechPlaybackStarted
    case speechPlaybackFinished
    case bargeInTriggered
    case routeOrInterruptionRecovered
    case failed(String)
}

/// High-level voice I/O contract implemented by Track C's `CoordinatorAudioPipeline`
/// and consumed by Track B's `CoordinatorStore`.
@MainActor
protocol CoordinatorAudioIO: AnyObject {
    var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)? { get set }
    var isListening: Bool { get }
    var isSpeaking: Bool { get }

    func requestPermission() async -> Bool
    func startListening(settings: CoordinatorSettingsSnapshot) async throws
    func stopListening() async
    func enqueueSpeechSentence(_ text: String, wavData: Data?) async
    func finishSpeechQueue() async
    func playEarcon(_ kind: CoordinatorEarconKind)
    func cancelAllAudio() async
    func teardownForBackground() async
}

enum CoordinatorEarconKind: Equatable, Sendable {
    case listeningStart
    case thinkingTick
    case proactiveChime
    case confirmPrompt
}

/// Hardware-free audio engine seam for deterministic `CoordinatorAudioTests`.
@MainActor
protocol CoordinatorAudioEngineProtocol: AnyObject {
    var isRunning: Bool { get }
    var outputFormat: AVAudioFormat? { get }
    func startInputTap(onPCM: @escaping @Sendable (Data, Double) -> Void) throws
    func stopInputTap()
    func scheduleBuffer(_ buffer: AVAudioPCMBuffer, completion: @escaping @Sendable () -> Void) throws
    func stopPlayback()
    func shutdown()
}

/// Hardware-free speech synthesis seam for deterministic `CoordinatorAudioTests`.
@MainActor
protocol CoordinatorSpeechSynthesizerProtocol: AnyObject {
    func synthesizeBuffers(for text: String) async throws -> [AVAudioPCMBuffer]
    func cancel()
}

// MARK: - Backend Contract (Frozen for v1.1 Host Harness & v2 Swarm Extensions)

enum CoordinatorTurnResult: Equatable, Sendable {
    case completed(assistantText: String)
    case pendingUserConfirmation
    case cancelled
    case failed(String)
}

/// Frozen Coordinator backend contract: v1 ships `DirectModelCoordinatorBackend`;
/// v1.1 can plug in `HarnessCoordinatorBackend` behind this exact seam.
@MainActor
protocol CoordinatorBackend: AnyObject {
    func resetConversation()
    func runTurn(
        userText: String,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult
    func cancelCurrentTurn() async
}
