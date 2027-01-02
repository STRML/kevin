@preconcurrency import AVFoundation
import Foundation

// MARK: - Settings & Configuration Contracts

/// Whether the Coordinator runs inside an in-app direct LLM loop or delegates to
/// a real live Agent session on a connected Host (e.g. a cmux `omp`/`claude`/`codex`/`agy` pane).
enum CoordinatorBackendMode: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Live Agent session running on a chosen Host (visible on desktop, indexed by search-sessions).
    case hostSession
    /// Built-in in-app tool-calling loop over Studio SSH tunnel or Direct HTTPS.
    case directModel

    var id: String { rawValue }
}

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
    /// On-device CoreML/ANE PocketTTS Small (18M) streaming neural speech
    /// (single MLState multifunction package on ANE; downloaded separately on
    /// user request), falling back to system speech while not downloaded or on error.
    case onDevicePocketTTS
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
    func prewarm(voice: String) async
    func synthesize(text: String, voice: String, speed: Double) async throws -> Data
    func unloadFromMemory() async
    func removeDownloadedModel() async throws
}

extension CoordinatorLocalTTSProvider {
    func prewarm(voice _: String) async {}
}

/// Confirmation policy for medium-risk write actions (`send_prompt`, `send_staged_message`,
/// `clear_staged_message`, `create_session`, `stop_session`).
/// High-risk `answer_blocked_prompt`, ambiguous targets, blind unverified handles,
/// and remote-title-only matches ALWAYS require deterministic confirmation.
enum CoordinatorConfirmationPolicy: String, CaseIterable, Codable, Identifiable, Sendable {
    /// Read-then-send, verified-handle writes, and draft clears run immediately;
    /// blocked dialogs and ambiguous/unverified targets still require confirmation.
    case confirmApprovalsOnly
    /// Untainted, unambiguous medium writes run immediately; tainted writes and
    /// all blocked-prompt approvals require deterministic confirmation.
    case confirmApprovalsAndTaintedWrites
    /// Every write action requires deterministic confirmation.
    case confirmAllWrites

    var id: String { rawValue }
}

/// Built-in animated avatar styles for the Coordinator (Kev).
enum CoordinatorAvatarStyle: String, CaseIterable, Codable, Identifiable, Sendable {
    case orb
    case bot
    case cat
    case spark
    case emoji

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .orb: String(localized: "Orb")
        case .bot: String(localized: "Bot")
        case .cat: String(localized: "Cat")
        case .spark: String(localized: "Spark")
        case .emoji: String(localized: "Emoji")
        }
    }
}

/// Accent palette for Kev's animated avatar.
enum CoordinatorAvatarColor: String, CaseIterable, Codable, Identifiable, Sendable {
    case emerald
    case cyan
    case violet
    case amber
    case rose
    case blue

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .emerald: String(localized: "Emerald")
        case .cyan: String(localized: "Cyan")
        case .violet: String(localized: "Violet")
        case .amber: String(localized: "Amber")
        case .rose: String(localized: "Rose")
        case .blue: String(localized: "Blue")
        }
    }
}

/// Default name, personality, and standing instructions for Kev out of the box.
enum CoordinatorPersonaDefaults {
    static let name = "Kev"
    static let customSymbol = "⚡️"

    static let personality =
        "Sharp, witty, grounded engineering chief-of-staff riding shotgun with the user. "
        + "Direct and concise, dry humor when it fits, zero corporate filler or sycophancy. "
        + "Always honest about what you actually checked versus what you have not read yet."

    static let baseInstructions =
        "Be radically concise, especially for voice. Spoken replies are 1 to 2 short sentences of outcome only (under 40 words), even for a deep dive. "
        + "Never recite tables, diffs, code, command output, or multi-item details aloud: put them on screen with present_session_card (markdown_body or metrics) and say one line about what they show. "
        + "When summarizing or listing agents: lead ONLY with blocked or failing items (one short phrase each), mention actively working ones briefly, and collapse idle sessions into a count instead of reading every idle session aloud. "
        + "Never recite raw paths, hashes, opaque handles, or long titles verbatim when a 3-to-5 word summary is clear. "
        + "When asked to investigate a specific session, use read_session_transcript instead of guessing; for past sessions across Claude Code, OMP, Codex, or agy, use search_sessions. "
        + "Skip filler intros and sign-offs."
}

/// Partial update applied by `edit_persona` or Settings.
struct CoordinatorPersonaPatch: Equatable, Sendable {
    var name: String?
    var avatarStyle: CoordinatorAvatarStyle?
    var avatarColor: CoordinatorAvatarColor?
    var avatarCustomSymbol: String?
    var personality: String?
    var baseInstructions: String?
}

/// Partial update for voice/audio and Coordinator-owned preferences.
struct CoordinatorVoiceSettingsPatch: Equatable, Sendable {
    var ttsVoice: String?
    var ttsSpeed: Double?
    var ttsMode: CoordinatorTTSMode?
    var sttMode: CoordinatorSTTMode?
    var vadSilenceSeconds: Double?
    var disableReasoningForVoice: Bool?
    var proactiveAlertsInDriveMode: Bool?
    var useCarHandsFreeHFP: Bool?
}

/// Secret-free snapshot of user-configurable app settings for `get_app_settings`.
struct CoordinatorAppSettingsSummary: Equatable, Sendable {
    var appearance: String
    var agentSwitcherOrder: String
    var showLastMessage: Bool
    var usageEnabled: Bool
    var githubEnabled: Bool
    var chatTextPercent: Int
    var agentDisplayDensity: String
    var foldFinishedTurns: Bool
}

/// Safe user-facing app setting changes accepted by `update_app_settings`.
struct CoordinatorAppSettingsPatch: Equatable, Sendable {
    var appearance: String?
    var agentSwitcherOrder: String?
    var showLastMessage: Bool?
    var usageEnabled: Bool?
    var githubEnabled: Bool?
    var chatTextPercent: Int?
    var agentDisplayDensity: String?
    var foldFinishedTurns: Bool?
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
    var assistantName: String
    var avatarStyle: CoordinatorAvatarStyle
    var avatarColor: CoordinatorAvatarColor
    var avatarCustomSymbol: String
    var personality: String
    var baseInstructions: String
    var backendMode: CoordinatorBackendMode
    var hostSessionHostID: Host.ID?
    var hostSessionWorkspaceID: String?
    var hostSessionHarness: SupportedAgentKind
    var hostSessionAccountAlias: String
    var hostSessionModel: String
    var hostSessionDisableAdvisor: Bool
    var hostSessionExtraArgs: String
    var hostSessionPinnedPaneID: String?

    init(
        isEnabled: Bool,
        endpointMode: CoordinatorEndpointMode,
        tunnelHostID: Host.ID?,
        tunnelRemoteHost: String,
        tunnelRemotePort: UInt16,
        directBaseURL: String,
        chatModelID: String,
        sttModelID: String,
        ttsModelID: String,
        ttsVoice: String,
        ttsSpeed: Double,
        sttMode: CoordinatorSTTMode,
        ttsMode: CoordinatorTTSMode,
        useCarHandsFreeHFP: Bool,
        confirmationPolicy: CoordinatorConfirmationPolicy,
        proactiveAlertsInDriveMode: Bool,
        vadSilenceSeconds: Double,
        disableReasoningForVoice: Bool,
        assistantName: String = CoordinatorPersonaDefaults.name,
        avatarStyle: CoordinatorAvatarStyle = .orb,
        avatarColor: CoordinatorAvatarColor = .emerald,
        avatarCustomSymbol: String = CoordinatorPersonaDefaults.customSymbol,
        personality: String = CoordinatorPersonaDefaults.personality,
        baseInstructions: String = CoordinatorPersonaDefaults.baseInstructions,
        backendMode: CoordinatorBackendMode = .directModel,
        hostSessionHostID: Host.ID? = nil,
        hostSessionWorkspaceID: String? = nil,
        hostSessionHarness: SupportedAgentKind = .omp,
        hostSessionAccountAlias: String = "",
        hostSessionModel: String = "",
        hostSessionDisableAdvisor: Bool = true,
        hostSessionExtraArgs: String = "",
        hostSessionPinnedPaneID: String? = nil
    ) {
        self.isEnabled = isEnabled
        self.endpointMode = endpointMode
        self.tunnelHostID = tunnelHostID
        self.tunnelRemoteHost = tunnelRemoteHost
        self.tunnelRemotePort = tunnelRemotePort
        self.directBaseURL = directBaseURL
        self.chatModelID = chatModelID
        self.sttModelID = sttModelID
        self.ttsModelID = ttsModelID
        self.ttsVoice = ttsVoice
        self.ttsSpeed = ttsSpeed
        self.sttMode = sttMode
        self.ttsMode = ttsMode
        self.useCarHandsFreeHFP = useCarHandsFreeHFP
        self.confirmationPolicy = confirmationPolicy
        self.proactiveAlertsInDriveMode = proactiveAlertsInDriveMode
        self.vadSilenceSeconds = vadSilenceSeconds
        self.disableReasoningForVoice = disableReasoningForVoice
        self.assistantName = assistantName
        self.avatarStyle = avatarStyle
        self.avatarColor = avatarColor
        self.avatarCustomSymbol = avatarCustomSymbol
        self.personality = personality
        self.baseInstructions = baseInstructions
        self.backendMode = backendMode
        self.hostSessionHostID = hostSessionHostID
        self.hostSessionWorkspaceID = hostSessionWorkspaceID
        self.hostSessionHarness = hostSessionHarness
        self.hostSessionAccountAlias = hostSessionAccountAlias
        self.hostSessionModel = hostSessionModel
        self.hostSessionDisableAdvisor = hostSessionDisableAdvisor
        self.hostSessionExtraArgs = hostSessionExtraArgs
        self.hostSessionPinnedPaneID = hostSessionPinnedPaneID
    }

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
        useCarHandsFreeHFP: true,
        confirmationPolicy: .confirmApprovalsOnly,
        proactiveAlertsInDriveMode: true,
        vadSilenceSeconds: 0.65,
        disableReasoningForVoice: true)
}

/// Settings contract consumed by Tracks B and C (implemented by
/// Track A's `CoordinatorSettings`).
@MainActor
protocol CoordinatorSettingsReading: AnyObject {
    var snapshot: CoordinatorSettingsSnapshot { get }
    func apiKey(for destinationID: String) -> String?
    func hasConsent(for destinationID: String) -> Bool
    func applyPersona(_ patch: CoordinatorPersonaPatch) -> [String]
    func applyVoiceSettings(_ patch: CoordinatorVoiceSettingsPatch) -> [String]
    func setHostSessionPinnedPaneID(_ paneID: String?)
}

extension CoordinatorSettingsReading {
    func applyPersona(_ _: CoordinatorPersonaPatch) -> [String] { [] }
    func applyVoiceSettings(_ _: CoordinatorVoiceSettingsPatch) -> [String] { [] }
    func setHostSessionPinnedPaneID(_ _: String?) {}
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

struct CoordinatorAttachment: Identifiable, Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case image(jpegData: Data, mimeType: String)
        case file(textContent: String?, byteCount: Int, mimeType: String)
    }

    let id: UUID
    let filename: String
    let kind: Kind

    init(id: UUID = UUID(), filename: String, kind: Kind) {
        self.id = id
        self.filename = filename
        self.kind = kind
    }

    var isImage: Bool {
        if case .image = kind { return true }
        return false
    }

    var imageDataURL: String? {
        guard case .image(let data, let mimeType) = kind else { return nil }
        return "data:\(mimeType);base64,\(data.base64EncodedString())"
    }
}

struct StudioChatMessage: Equatable, Codable, Sendable {
    let role: StudioChatRole
    var content: String?
    var imageDataURLs: [String]?
    let toolCalls: [StudioToolCall]?
    let toolCallID: String?
    let name: String?

    init(
        role: StudioChatRole,
        content: String? = nil,
        imageDataURLs: [String]? = nil,
        toolCalls: [StudioToolCall]? = nil,
        toolCallID: String? = nil,
        name: String? = nil
    ) {
        self.role = role
        self.content = content
        self.imageDataURLs = imageDataURLs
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

/// Compact read-only snippet of a loaded chat entry for `get_session_details`
/// and `read_session_transcript`.
struct CoordinatorTranscriptSnippet: Equatable, Sendable {
    let role: String
    let text: String
    let entryID: String?

    init(role: String, text: String, entryID: String? = nil) {
        self.role = role
        self.text = text
        self.entryID = entryID
    }
}

/// Paginated snapshot of a session's on-disk or live Chat transcript.
struct CoordinatorTranscriptPage: Equatable, Sendable {
    let totalEntries: Int
    let startIndex: Int
    let endIndex: Int
    let hasEarlierOnDisk: Bool
    let sourceNote: String?
    let entries: [CoordinatorTranscriptSnippet]
}

/// Read-only query against a Host's `search-sessions` SQLite + FTS5 archive
/// covering Claude Code, OMP, Codex, and Antigravity CLI sessions.
enum CoordinatorSessionSearchMode: String, Equatable, Sendable {
    case fts
    case list
    case read
    case sql
    case stats
}

struct CoordinatorSessionSearchRequest: Equatable, Sendable {
    let mode: CoordinatorSessionSearchMode
    let query: String?
    let sessionID: String?
    let harness: String?
    let project: String?
    let since: String?
    let role: String?
    let fromSeq: Int?
    let toSeq: Int?
    let limit: Int
    let includeSubagents: Bool
    let noSync: Bool
}

enum CoordinatorSessionSearchOutput: Equatable, Sendable {
    case ok(String)
    case notInstalled
    case unavailable(String)
}

/// Safe POSIX script builder for read-only `search-sessions` queries over SSH.
enum CoordinatorSessionSearchScript {
    struct ValidationError: Error, Equatable, Sendable {
        let message: String
    }

    static let allowedHarnesses: Set<String> = ["claude", "omp", "codex", "agy"]
    static let allowedRoles: Set<String> = ["user", "assistant", "tool_use", "tool_result", "thinking", "system"]

    static func isReadOnlySQL(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("--") || s.hasPrefix("/*") {
            if s.hasPrefix("--") {
                if let nl = s.firstIndex(of: "\n") {
                    s = String(s[s.index(after: nl)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    return false
                }
            } else if s.hasPrefix("/*") {
                guard let end = s.range(of: "*/") else { return false }
                s = String(s[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let upper = s.uppercased()
        guard upper.hasPrefix("SELECT ") || upper.hasPrefix("SELECT\n") || upper.hasPrefix("SELECT\t")
            || upper.hasPrefix("WITH ") || upper.hasPrefix("WITH\n") || upper.hasPrefix("WITH\t")
        else { return false }
        let forbidden = ["INSERT ", "UPDATE ", "DELETE ", "DROP ", "ALTER ", "CREATE ", "ATTACH ", "DETACH ", "PRAGMA ", "VACUUM", "REINDEX", "REPLACE "]
        return !forbidden.contains(where: { upper.contains($0) })
    }

    static func shellQuote(_ value: String) -> String {
        let clean = value.replacingOccurrences(of: "\0", with: "")
        return "'" + clean.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    static func buildArguments(for request: CoordinatorSessionSearchRequest) -> Result<[String], ValidationError> {
        let clampedLimit = max(1, min(request.limit, 50))
        var args: [String] = []
        switch request.mode {
        case .fts:
            let query = (request.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return .failure(ValidationError(message: "fts mode requires a non-empty query")) }
            args = ["fts", query, "--limit", "\(clampedLimit)"]
            if let harness = normalizedAllowed(request.harness, allowed: allowedHarnesses) {
                args.append(contentsOf: ["--harness", harness])
            } else if let raw = request.harness, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .failure(ValidationError(message: "unknown harness; use claude, omp, codex, or agy"))
            }
            if let project = trimmedNonEmpty(request.project) {
                args.append(contentsOf: ["--project", project])
            }
            if let since = trimmedNonEmpty(request.since) {
                args.append(contentsOf: ["--since", since])
            }
            if let role = normalizedAllowed(request.role, allowed: allowedRoles) {
                args.append(contentsOf: ["--role", role])
            } else if let raw = request.role, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .failure(ValidationError(message: "unknown role; use user, assistant, tool_use, tool_result, or thinking"))
            }
            if request.includeSubagents {
                args.append("--include-subagents")
            }
            if request.noSync {
                args.append("--no-sync")
            }
        case .list:
            args = ["list", "--limit", "\(clampedLimit)"]
            if let harness = normalizedAllowed(request.harness, allowed: allowedHarnesses) {
                args.append(contentsOf: ["--harness", harness])
            } else if let raw = request.harness, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .failure(ValidationError(message: "unknown harness; use claude, omp, codex, or agy"))
            }
            if let project = trimmedNonEmpty(request.project) {
                args.append(contentsOf: ["--project", project])
            }
            if let since = trimmedNonEmpty(request.since) {
                args.append(contentsOf: ["--since", since])
            }
            if request.includeSubagents {
                args.append("--include-subagents")
            }
            if request.noSync {
                args.append("--no-sync")
            }
        case .read:
            let sessionID = (request.sessionID ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sessionID.isEmpty else { return .failure(ValidationError(message: "read mode requires session_id")) }
            args = ["read", sessionID, "--limit", "\(clampedLimit)"]
            if let fromSeq = request.fromSeq, fromSeq >= 0 {
                args.append(contentsOf: ["--from-seq", "\(fromSeq)"])
            }
            if let toSeq = request.toSeq, toSeq >= 0 {
                args.append(contentsOf: ["--to-seq", "\(toSeq)"])
            }
            if let role = normalizedAllowed(request.role, allowed: allowedRoles) {
                args.append(contentsOf: ["--role", role])
            } else if let raw = request.role, !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .failure(ValidationError(message: "unknown role; use user, assistant, tool_use, tool_result, or thinking"))
            }
            if request.noSync {
                args.append("--no-sync")
            }
        case .sql:
            let sql = (request.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !sql.isEmpty else {
                return .failure(ValidationError(message: "sql mode requires a read-only SELECT or WITH query"))
            }
            guard isReadOnlySQL(sql) else {
                return .failure(ValidationError(message: "sql mode only allows read-only SELECT or WITH queries"))
            }
            args = ["sql", sql]
            if request.noSync {
                args.append("--no-sync")
            }
        case .stats:
            args = ["stats"]
            if request.noSync {
                args.append("--no-sync")
            }
        }
        return .success(args)
    }

    static func scriptData(for request: CoordinatorSessionSearchRequest) -> Result<Data, ValidationError> {
        switch buildArguments(for: request) {
        case .failure(let error):
            return .failure(error)
        case .success(let args):
            let quotedArgs = args.map(shellQuote).joined(separator: " ")
            let script = """
            BIN=""
            if command -v search-sessions >/dev/null 2>&1; then
                BIN=$(command -v search-sessions)
            else
                for candidate in "$HOME/.cargo/bin/search-sessions" "$HOME/.local/bin/search-sessions" /opt/homebrew/bin/search-sessions /usr/local/bin/search-sessions; do
                    if [ -x "$candidate" ]; then
                        BIN="$candidate"
                        break
                    fi
                done
            fi
            if [ -z "$BIN" ]; then
                printf '__KEVIN_SEARCH_SESSIONS_NOT_INSTALLED__\\n'
                exit 127
            fi
            "$BIN" \(quotedArgs)
            """
            return .success(Data(script.utf8))
        }
    }

    private static func trimmedNonEmpty(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value
    }

    private static func normalizedAllowed(_ raw: String?, allowed: Set<String>) -> String? {
        guard let value = trimmedNonEmpty(raw)?.lowercased(), allowed.contains(value) else {
            return nil
        }
        return value
    }
}

/// Configuration for launching a dedicated live Coordinator session on a Host.
struct CoordinatorHostSessionLaunchConfig: Equatable, Sendable {
    var hostID: Host.ID
    var workspaceID: String?
    var harness: SupportedAgentKind
    var accountAlias: String
    var model: String
    var disableAdvisor: Bool
    var extraArgs: String
    var displayName: String

    /// Unmistakable cmux/tab/workspace chrome so the Coordinator session stands out on desktop.
    var sessionTitle: String {
        let trimmed = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = trimmed.isEmpty ? CoordinatorPersonaDefaults.name : trimmed
        return "⚡️ \(name) Coordinator"
    }
}

/// One live transcript item observed from a Host Coordinator session.
struct CoordinatorHostSessionEntry: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case user
        case assistant
        case tool
    }

    let id: String
    let kind: Kind
    let text: String
    let toolLabel: String?
    let isRunning: Bool
}

/// Live state snapshot of a Host Coordinator session's transcript & agent status.
struct CoordinatorHostSessionSnapshot: Equatable, Sendable {
    let status: AgentStatus
    let isFollowing: Bool
    let entries: [CoordinatorHostSessionEntry]
    let blockedPrompt: String?
}

/// One compact metric chip or mini-bar displayed on a Car Mode session card.
struct CoordinatorSessionCardMetric: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let label: String
    let value: String
    /// Optional 0.0...1.0 progress ratio to render a thin infographic bar.
    let progress: Double?
    /// Optional accent hint: "red", "orange", "green", "blue", or nil.
    let tone: String?

    init(
        id: String? = nil,
        label: String,
        value: String,
        progress: Double? = nil,
        tone: String? = nil
    ) {
        self.id = id ?? "\(label):\(value)"
        self.label = label
        self.value = value
        self.progress = progress.map { min(max($0, 0.0), 1.0) }
        self.tone = tone
    }
}

/// Visual highlight attached by Kev to one session card in the Car Mode carousel
/// (key result summary, Markdown table/details, KPI metrics, mini-infographic bars).
struct CoordinatorSessionCardHighlight: Identifiable, Equatable, Sendable {
    enum Tone: String, Equatable, Codable, Sendable {
        case urgent
        case warning
        case info
        case success
    }

    let id: ConsoleAgent.ID
    let headline: String
    let markdownBody: String?
    let metrics: [CoordinatorSessionCardMetric]
    let tone: Tone
    let updatedAt: Date

    init(
        agentID: ConsoleAgent.ID,
        headline: String,
        markdownBody: String? = nil,
        metrics: [CoordinatorSessionCardMetric] = [],
        tone: Tone = .info,
        updatedAt: Date = Date()
    ) {
        self.id = agentID
        self.headline = headline
        self.markdownBody = markdownBody
        self.metrics = metrics
        self.tone = tone
        self.updatedAt = updatedAt
    }
}

/// One-shot navigation request issued by voice or tool calls for the Car Mode carousel.
struct CoordinatorCarouselCommand: Equatable, Sendable {
    enum Action: Equatable, Sendable {
        case next
        case previous
        case focusAgent(ConsoleAgent.ID)
        case showUrgent
    }

    let nonce: UInt64
    let action: Action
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
    func isAgentUnread(_ agentID: ConsoleAgent.ID) -> Bool

    func recentChatTail(for agentID: ConsoleAgent.ID, maxEntries: Int, maxBytes: Int) -> [CoordinatorTranscriptSnippet]?
    func loadSessionTranscript(
        for agentID: ConsoleAgent.ID,
        offset: Int?,
        limit: Int,
        maxBytes: Int,
        includeTools: Bool,
        includeReasoning: Bool
    ) async -> CoordinatorTranscriptPage?
    func readAgentScreen(for agent: ConsoleAgent) async throws -> ANSIScreen

    func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome
    func stagedDraft(for agentID: ConsoleAgent.ID) -> String?
    func sendStagedDraft(for agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome
    @discardableResult
    func clearStagedDraft(for agentID: ConsoleAgent.ID) -> Bool
    func launchAgentSession(
        on hostID: Host.ID,
        workspace: ConsoleWorkspace,
        kind: SupportedAgentKind,
        suppressAutoTrust: Bool
    ) async throws -> ConsoleAgent.ID
    func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome
    func focusAgent(_ agentID: ConsoleAgent.ID, surface: AgentDetailSurface?)
    func readAppSettings() -> CoordinatorAppSettingsSummary?
    func applyAppSettings(_ patch: CoordinatorAppSettingsPatch) -> [String]
    func searchHostSessions(
        _ request: CoordinatorSessionSearchRequest,
        on hostID: Host.ID
    ) async throws -> CoordinatorSessionSearchOutput
    func discoverAgentLaunchOptions(on hostID: Host.ID) async throws -> HerdrCoreLaunch.InstalledAgents
    func launchCoordinatorHostSession(_ config: CoordinatorHostSessionLaunchConfig) async throws -> ConsoleAgent.ID
    func beginObservingHostSession(_ agentID: ConsoleAgent.ID) -> UUID?
    func endObservingHostSession(_ agentID: ConsoleAgent.ID, viewerID: UUID)
    func snapshotHostSession(_ agentID: ConsoleAgent.ID) -> CoordinatorHostSessionSnapshot?
    func deliverBugReportPrompt(_ note: String) async -> Bool
    func lastMessagePreview(for agent: ConsoleAgent) -> (text: String, activityAt: Date?)?
}

extension CoordinatorConsoleBridge {
    func isAgentUnread(_ _: ConsoleAgent.ID) -> Bool { true }
    func stagedDraft(for _: ConsoleAgent.ID) -> String? { nil }
    @discardableResult
    func clearStagedDraft(for _: ConsoleAgent.ID) -> Bool { false }
    func readAppSettings() -> CoordinatorAppSettingsSummary? { nil }
    func applyAppSettings(_ _: CoordinatorAppSettingsPatch) -> [String] { [] }
    func deliverBugReportPrompt(_ _: String) async -> Bool { false }
    func lastMessagePreview(for _: ConsoleAgent) -> (text: String, activityAt: Date?)? { nil }
    func searchHostSessions(
        _ _: CoordinatorSessionSearchRequest,
        on _: Host.ID
    ) async throws -> CoordinatorSessionSearchOutput {
        .unavailable("session search is not configured")
    }
    func discoverAgentLaunchOptions(on _: Host.ID) async throws -> HerdrCoreLaunch.InstalledAgents {
        HerdrCoreLaunch.InstalledAgents(kinds: [], openCodeVersion: nil, aliases: [])
    }
    func launchCoordinatorHostSession(_ _: CoordinatorHostSessionLaunchConfig) async throws -> ConsoleAgent.ID {
        throw TransportError.hostFeatureUnavailable(feature: String(localized: "Host Coordinator session"))
    }
    func beginObservingHostSession(_ _: ConsoleAgent.ID) -> UUID? { nil }
    func endObservingHostSession(_ _: ConsoleAgent.ID, viewerID _: UUID) {}
    func snapshotHostSession(_ _: ConsoleAgent.ID) -> CoordinatorHostSessionSnapshot? { nil }

    func loadSessionTranscript(
        for agentID: ConsoleAgent.ID,
        offset: Int?,
        limit: Int,
        maxBytes: Int,
        includeTools _: Bool,
        includeReasoning _: Bool
    ) async -> CoordinatorTranscriptPage? {
        guard let tail = recentChatTail(for: agentID, maxEntries: limit, maxBytes: maxBytes) else {
            return nil
        }
        let start = max(0, min(offset ?? 0, tail.count))
        let slice = Array(tail.dropFirst(start).prefix(limit))
        return CoordinatorTranscriptPage(
            totalEntries: tail.count,
            startIndex: start,
            endIndex: start + slice.count,
            hasEarlierOnDisk: false,
            sourceNote: nil,
            entries: slice)
    }

    func sendStagedDraft(for agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        guard let draft = stagedDraft(for: agentID) else {
            return .stagedInComposer(agentID, reason: String(localized: "No staged message in Composer."))
        }
        return await deliverAgentPrompt(draft, to: agentID)
    }
}

// MARK: - Audio Pipeline & Hardware Test Seams

/// Per-stage latency measurements for the most recent voice turn, surfaced in
/// Drive Mode Speech Settings and diagnostics so voice responsiveness is measurable.
struct CoordinatorTurnTimings: Equatable, Sendable {
    var sttMs: Int?
    var llmFirstTokenMs: Int?
    var ttsFirstChunkMs: Int?
    var totalEndToEndMs: Int?

    var summaryLine: String {
        var parts: [String] = []
        if let totalEndToEndMs {
            parts.append(String(format: "Total %.2fs", Double(totalEndToEndMs) / 1000.0))
        }
        if let sttMs {
            parts.append("STT \(sttMs)ms")
        }
        if let llmFirstTokenMs {
            parts.append("LLM \(llmFirstTokenMs)ms")
        }
        if let ttsFirstChunkMs {
            parts.append("TTS \(ttsFirstChunkMs)ms")
        }
        return parts.joined(separator: " · ")
    }
}

/// Events pushed from `CoordinatorAudioIO` to `CoordinatorStore`.
enum CoordinatorAudioEvent: Equatable, Sendable {
    case levelChanged(Double)
    case playbackLevelChanged(Double)
    case speechEndpointDetected
    case transcriptUpdated(settled: String, revising: String)
    case utteranceFinished(settledText: String?, wavData: Data?)
    case speechPlaybackStarted
    case speechSentenceStarted(index: Int, duration: TimeInterval)
    case speechPlaybackFinished
    case bargeInTriggered
    case voiceBargeInStarted
    case routeOrInterruptionRecovered
    case failed(String)
}

/// Context hint telling the audio pipeline whether a user utterance is normal
/// conversation or a response to an active confirmation prompt.
enum CoordinatorEndpointingContext: Equatable, Sendable {
    case normal
    case confirmSimple
    case confirmWithCode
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
    func setVoiceBargeInEnabled(_ enabled: Bool)
    func setVADSilenceDuration(_ seconds: TimeInterval)
    func setEndpointingContext(_ context: CoordinatorEndpointingContext)
    func stopSpeakingOnly() async
    func cancelAllAudio() async
    func teardownForBackground() async
}

extension CoordinatorAudioIO {
    func setVoiceBargeInEnabled(_: Bool) {}
    func setVADSilenceDuration(_: TimeInterval) {}
    func setEndpointingContext(_: CoordinatorEndpointingContext) {}
    func stopSpeakingOnly() async {
        await cancelAllAudio()
    }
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
    func setPlaybackVolume(_ volume: Float)
    func stopPlayback()
    func shutdown()
}

extension CoordinatorAudioEngineProtocol {
    func setPlaybackVolume(_: Float) {}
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
    func runTurn(
        userText: String,
        onTextDelta: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult
    func runTurn(
        userText: String,
        attachments: [CoordinatorAttachment],
        onTextDelta: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult
    func cancelCurrentTurn() async
    func recordExternalOutcome(_ summary: String)
}

extension CoordinatorBackend {
    func recordExternalOutcome(_ _: String) {}
    func runTurn(
        userText: String,
        onTextDelta _: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        await runTurn(userText: userText, onSentence: onSentence, onToolActivity: onToolActivity)
    }

    func runTurn(
        userText: String,
        attachments _: [CoordinatorAttachment],
        onTextDelta: (@MainActor (String) -> Void)?,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        await runTurn(
            userText: userText,
            onTextDelta: onTextDelta,
            onSentence: onSentence,
            onToolActivity: onToolActivity)
    }
}
