import Foundation
import Observation

/// Persistent Coordinator configuration and its per-destination credentials
/// and consents. Keys live in the Coordinator's own Keychain service, scoped
/// by stable destination identity instead of an ephemeral loopback port.
@MainActor
@Observable
final class CoordinatorSettings: CoordinatorSettingsReading {
    static let keychainService = "\(AppIdentity.bundleID).coordinator"

    enum SettingsError: Error, Equatable, Sendable {
        case invalidAPIKey
        case invalidDestination
        case keychain

        var message: String {
            switch self {
            case .invalidAPIKey:
                String(localized: "Remove the spaces or line breaks from the API key.")
            case .invalidDestination:
                String(localized: "Choose a valid Coordinator destination first.")
            case .keychain:
                String(localized: "The API key could not be saved in the Keychain.")
            }
        }
    }

    private enum Key {
        static let isEnabled = "coordinator-is-enabled"
        static let endpointMode = "coordinator-endpoint-mode"
        static let tunnelHostID = "coordinator-tunnel-host-id"
        static let tunnelRemoteHost = "coordinator-tunnel-remote-host"
        static let tunnelRemotePort = "coordinator-tunnel-remote-port"
        static let directBaseURL = "coordinator-direct-base-url"
        static let chatModelID = "coordinator-chat-model-id"
        static let sttModelID = "coordinator-stt-model-id"
        static let ttsModelID = "coordinator-tts-model-id"
        static let ttsVoice = "coordinator-tts-voice"
        static let ttsSpeed = "coordinator-tts-speed"
        static let sttMode = "coordinator-stt-mode"
        static let ttsMode = "coordinator-tts-mode"
        static let useCarHandsFreeHFP = "coordinator-car-hands-free-hfp"
        static let confirmationPolicy = "coordinator-confirmation-policy"
        static let proactiveAlertsInDriveMode = "coordinator-proactive-alerts-in-drive-mode"
        static let vadSilenceSeconds = "coordinator-vad-silence-seconds"
        static let disableReasoningForVoice = "coordinator-disable-reasoning-for-voice"
        static let assistantName = "coordinator-assistant-name"
        static let avatarStyle = "coordinator-avatar-style"
        static let avatarColor = "coordinator-avatar-color"
        static let avatarCustomSymbol = "coordinator-avatar-custom-symbol"
        static let personality = "coordinator-personality"
        static let baseInstructions = "coordinator-base-instructions"
        static let backendMode = "coordinator-backend-mode"
        static let hostSessionHostID = "coordinator-host-session-host-id"
        static let hostSessionWorkspaceID = "coordinator-host-session-workspace-id"
        static let hostSessionHarness = "coordinator-host-session-harness"
        static let hostSessionAccountAlias = "coordinator-host-session-account-alias"
        static let hostSessionModel = "coordinator-host-session-model"
        static let hostSessionDisableAdvisor = "coordinator-host-session-disable-advisor"
        static let hostSessionExtraArgs = "coordinator-host-session-extra-args"
        static let hostSessionPinnedPaneID = "coordinator-host-session-pinned-pane-id"
        static let consents = "coordinator-consents"
    }

    @ObservationIgnored private nonisolated(unsafe) let defaults: UserDefaults
    @ObservationIgnored private let secrets: any SecretStore

    private var storedTunnelRemoteHostRaw: String
    private var storedTunnelRemotePort: UInt16
    private var storedTTSSpeed: Double
    private var storedVADSilenceSeconds: Double
    private var directBaseURLRaw: String

    var isEnabled: Bool {
        didSet {
            guard isEnabled != oldValue else { return }
            defaults.set(isEnabled, forKey: Key.isEnabled)
        }
    }

    var endpointMode: CoordinatorEndpointMode {
        didSet {
            guard endpointMode != oldValue else { return }
            defaults.set(endpointMode.rawValue, forKey: Key.endpointMode)
        }
    }

    var tunnelHostID: Host.ID? {
        didSet {
            guard tunnelHostID != oldValue else { return }
            if let tunnelHostID {
                defaults.set(tunnelHostID.uuidString, forKey: Key.tunnelHostID)
            } else {
                defaults.removeObject(forKey: Key.tunnelHostID)
            }
        }
    }

    /// Target hostname or IP reachable from the SSH tunnel Host (`localhost` by default).
    var tunnelRemoteHost: String {
        get { storedTunnelRemoteHostRaw }
        set {
            let normalized = Self.canonicalTunnelRemoteHost(newValue)
            guard normalized != storedTunnelRemoteHostRaw else { return }
            storedTunnelRemoteHostRaw = normalized
            defaults.set(normalized, forKey: Key.tunnelRemoteHost)
        }
    }

    /// Remote target port, clamped to the non-privileged range.
    var tunnelRemotePort: UInt16 {
        get { storedTunnelRemotePort }
        set {
            let clamped = Self.clampPort(Int(newValue))
            guard clamped != storedTunnelRemotePort else { return }
            storedTunnelRemotePort = clamped
            defaults.set(Int(clamped), forKey: Key.tunnelRemotePort)
        }
    }

    /// Normalized Direct HTTPS base URL when valid; otherwise the trimmed draft.
    var directBaseURL: String {
        get { directBaseURLRaw }
        set {
            let normalized = Self.canonicalDirectBaseURL(newValue)
            guard normalized != directBaseURLRaw else { return }
            let previousURL = Self.normalizedURL(from: directBaseURLRaw)
            let nextURL = Self.normalizedURL(from: normalized)
            directBaseURLRaw = normalized
            defaults.set(normalized, forKey: Key.directBaseURL)
            if let previousURL, previousURL != nextURL {
                let account = VoiceInputEndpoint.custom(baseURL: previousURL, model: "").keyAccount
                try? secrets.removeSecret(account: account)
                keyRevision += 1
            }
        }
    }

    var chatModelID: String {
        didSet {
            guard chatModelID != oldValue else { return }
            defaults.set(chatModelID, forKey: Key.chatModelID)
        }
    }

    var sttModelID: String {
        didSet {
            guard sttModelID != oldValue else { return }
            defaults.set(sttModelID, forKey: Key.sttModelID)
        }
    }

    var ttsModelID: String {
        didSet {
            guard ttsModelID != oldValue else { return }
            defaults.set(ttsModelID, forKey: Key.ttsModelID)
        }
    }

    var ttsVoice: String {
        didSet {
            guard ttsVoice != oldValue else { return }
            defaults.set(ttsVoice, forKey: Key.ttsVoice)
        }
    }

    var ttsSpeed: Double {
        get { storedTTSSpeed }
        set {
            let clamped = Self.clampTTSSpeed(newValue)
            guard clamped != storedTTSSpeed else { return }
            storedTTSSpeed = clamped
            defaults.set(clamped, forKey: Key.ttsSpeed)
        }
    }

    var sttMode: CoordinatorSTTMode {
        didSet {
            guard sttMode != oldValue else { return }
            defaults.set(sttMode.rawValue, forKey: Key.sttMode)
        }
    }

    var ttsMode: CoordinatorTTSMode {
        didSet {
            guard ttsMode != oldValue else { return }
            defaults.set(ttsMode.rawValue, forKey: Key.ttsMode)
        }
    }

    var useCarHandsFreeHFP: Bool {
        didSet {
            guard useCarHandsFreeHFP != oldValue else { return }
            defaults.set(useCarHandsFreeHFP, forKey: Key.useCarHandsFreeHFP)
        }
    }

    var confirmationPolicy: CoordinatorConfirmationPolicy {
        didSet {
            guard confirmationPolicy != oldValue else { return }
            defaults.set(confirmationPolicy.rawValue, forKey: Key.confirmationPolicy)
        }
    }

    var proactiveAlertsInDriveMode: Bool {
        didSet {
            guard proactiveAlertsInDriveMode != oldValue else { return }
            defaults.set(proactiveAlertsInDriveMode, forKey: Key.proactiveAlertsInDriveMode)
        }
    }

    var vadSilenceSeconds: Double {
        get { storedVADSilenceSeconds }
        set {
            let clamped = Self.clampVADSilence(newValue)
            guard clamped != storedVADSilenceSeconds else { return }
            storedVADSilenceSeconds = clamped
            defaults.set(clamped, forKey: Key.vadSilenceSeconds)
        }
    }

    var disableReasoningForVoice: Bool {
        didSet {
            guard disableReasoningForVoice != oldValue else { return }
            defaults.set(disableReasoningForVoice, forKey: Key.disableReasoningForVoice)
        }
    }

    var assistantName: String {
        didSet {
            guard assistantName != oldValue else { return }
            defaults.set(assistantName, forKey: Key.assistantName)
        }
    }

    var avatarStyle: CoordinatorAvatarStyle {
        didSet {
            guard avatarStyle != oldValue else { return }
            defaults.set(avatarStyle.rawValue, forKey: Key.avatarStyle)
        }
    }

    var avatarColor: CoordinatorAvatarColor {
        didSet {
            guard avatarColor != oldValue else { return }
            defaults.set(avatarColor.rawValue, forKey: Key.avatarColor)
        }
    }

    var avatarCustomSymbol: String {
        didSet {
            guard avatarCustomSymbol != oldValue else { return }
            defaults.set(avatarCustomSymbol, forKey: Key.avatarCustomSymbol)
        }
    }

    var personality: String {
        didSet {
            guard personality != oldValue else { return }
            defaults.set(personality, forKey: Key.personality)
        }
    }

    var baseInstructions: String {
        didSet {
            guard baseInstructions != oldValue else { return }
            defaults.set(baseInstructions, forKey: Key.baseInstructions)
        }
    }

    var backendMode: CoordinatorBackendMode {
        didSet {
            guard backendMode != oldValue else { return }
            defaults.set(backendMode.rawValue, forKey: Key.backendMode)
        }
    }

    var hostSessionHostID: Host.ID? {
        didSet {
            guard hostSessionHostID != oldValue else { return }
            if let hostSessionHostID {
                defaults.set(hostSessionHostID.uuidString, forKey: Key.hostSessionHostID)
            } else {
                defaults.removeObject(forKey: Key.hostSessionHostID)
            }
            // Switching hosts clears the pinned pane and workspace from the previous host.
            hostSessionWorkspaceID = nil
            hostSessionPinnedPaneID = nil
        }
    }

    var hostSessionWorkspaceID: String? {
        didSet {
            guard hostSessionWorkspaceID != oldValue else { return }
            if let hostSessionWorkspaceID, !hostSessionWorkspaceID.isEmpty {
                defaults.set(hostSessionWorkspaceID, forKey: Key.hostSessionWorkspaceID)
            } else {
                defaults.removeObject(forKey: Key.hostSessionWorkspaceID)
            }
        }
    }

    var hostSessionHarness: SupportedAgentKind {
        didSet {
            guard hostSessionHarness != oldValue else { return }
            defaults.set(hostSessionHarness.rawValue, forKey: Key.hostSessionHarness)
        }
    }

    var hostSessionAccountAlias: String {
        didSet {
            guard hostSessionAccountAlias != oldValue else { return }
            defaults.set(hostSessionAccountAlias, forKey: Key.hostSessionAccountAlias)
        }
    }

    var hostSessionModel: String {
        didSet {
            guard hostSessionModel != oldValue else { return }
            defaults.set(hostSessionModel, forKey: Key.hostSessionModel)
        }
    }

    var hostSessionDisableAdvisor: Bool {
        didSet {
            guard hostSessionDisableAdvisor != oldValue else { return }
            defaults.set(hostSessionDisableAdvisor, forKey: Key.hostSessionDisableAdvisor)
        }
    }

    var hostSessionExtraArgs: String {
        didSet {
            guard hostSessionExtraArgs != oldValue else { return }
            defaults.set(hostSessionExtraArgs, forKey: Key.hostSessionExtraArgs)
        }
    }

    var hostSessionPinnedPaneID: String? {
        didSet {
            guard hostSessionPinnedPaneID != oldValue else { return }
            if let hostSessionPinnedPaneID, !hostSessionPinnedPaneID.isEmpty {
                defaults.set(hostSessionPinnedPaneID, forKey: Key.hostSessionPinnedPaneID)
            } else {
                defaults.removeObject(forKey: Key.hostSessionPinnedPaneID)
            }
        }
    }

    func setHostSessionPinnedPaneID(_ paneID: String?) {
        hostSessionPinnedPaneID = paneID
    }

    /// Trimmed display name (falls back to "Kev" when blank; capped to 24 chars).
    var displayName: String {
        let trimmed = assistantName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return CoordinatorPersonaDefaults.name }
        return String(trimmed.prefix(24))
    }

    func resetPersonaToDefaults() {
        assistantName = CoordinatorPersonaDefaults.name
        avatarStyle = .orb
        avatarColor = .emerald
        avatarCustomSymbol = CoordinatorPersonaDefaults.customSymbol
        personality = CoordinatorPersonaDefaults.personality
        baseInstructions = CoordinatorPersonaDefaults.baseInstructions
    }

    private(set) var consents: Set<String> {
        didSet {
            defaults.set(consents.sorted(), forKey: Key.consents)
        }
    }

    /// Bumped by every credential write or removal so views re-read key state.
    private(set) var keyRevision = 0

    init(
        defaults: UserDefaults = .standard,
        secrets: any SecretStore = KeychainSecretStore(service: CoordinatorSettings.keychainService)
    ) {
        self.defaults = defaults
        self.secrets = secrets
        let defaultsSnapshot = CoordinatorSettingsSnapshot.default
        isEnabled = defaults.object(forKey: Key.isEnabled) == nil
            ? defaultsSnapshot.isEnabled : defaults.bool(forKey: Key.isEnabled)
        endpointMode = defaults.string(forKey: Key.endpointMode)
            .flatMap(CoordinatorEndpointMode.init(rawValue:)) ?? defaultsSnapshot.endpointMode
        tunnelHostID = defaults.string(forKey: Key.tunnelHostID).flatMap(UUID.init(uuidString:))
        storedTunnelRemoteHostRaw = Self.canonicalTunnelRemoteHost(
            defaults.string(forKey: Key.tunnelRemoteHost) ?? defaultsSnapshot.tunnelRemoteHost)
        storedTunnelRemotePort = defaults.object(forKey: Key.tunnelRemotePort) == nil
            ? defaultsSnapshot.tunnelRemotePort
            : Self.clampPort(defaults.integer(forKey: Key.tunnelRemotePort))
        directBaseURLRaw = Self.canonicalDirectBaseURL(defaults.string(forKey: Key.directBaseURL) ?? "")
        chatModelID = defaults.string(forKey: Key.chatModelID) ?? defaultsSnapshot.chatModelID
        sttModelID = defaults.string(forKey: Key.sttModelID) ?? defaultsSnapshot.sttModelID
        ttsModelID = defaults.string(forKey: Key.ttsModelID) ?? defaultsSnapshot.ttsModelID
        ttsVoice = defaults.string(forKey: Key.ttsVoice) ?? defaultsSnapshot.ttsVoice
        storedTTSSpeed = Self.clampTTSSpeed(
            defaults.object(forKey: Key.ttsSpeed) == nil
                ? defaultsSnapshot.ttsSpeed : defaults.double(forKey: Key.ttsSpeed))
        sttMode = defaults.string(forKey: Key.sttMode)
            .flatMap(CoordinatorSTTMode.init(rawValue:)) ?? defaultsSnapshot.sttMode
        ttsMode = defaults.string(forKey: Key.ttsMode)
            .flatMap(CoordinatorTTSMode.init(rawValue:)) ?? defaultsSnapshot.ttsMode
        useCarHandsFreeHFP = defaults.object(forKey: Key.useCarHandsFreeHFP) == nil
            ? defaultsSnapshot.useCarHandsFreeHFP : defaults.bool(forKey: Key.useCarHandsFreeHFP)
        confirmationPolicy = defaults.string(forKey: Key.confirmationPolicy)
            .flatMap(CoordinatorConfirmationPolicy.init(rawValue:)) ?? defaultsSnapshot.confirmationPolicy
        proactiveAlertsInDriveMode = defaults.object(forKey: Key.proactiveAlertsInDriveMode) == nil
            ? defaultsSnapshot.proactiveAlertsInDriveMode
            : defaults.bool(forKey: Key.proactiveAlertsInDriveMode)
        storedVADSilenceSeconds = Self.clampVADSilence(
            defaults.object(forKey: Key.vadSilenceSeconds) == nil
                ? defaultsSnapshot.vadSilenceSeconds
                : defaults.double(forKey: Key.vadSilenceSeconds))
        disableReasoningForVoice = defaults.object(forKey: Key.disableReasoningForVoice) == nil
            ? defaultsSnapshot.disableReasoningForVoice
            : defaults.bool(forKey: Key.disableReasoningForVoice)
        assistantName = defaults.string(forKey: Key.assistantName) ?? defaultsSnapshot.assistantName
        avatarStyle = defaults.string(forKey: Key.avatarStyle)
            .flatMap(CoordinatorAvatarStyle.init(rawValue:)) ?? defaultsSnapshot.avatarStyle
        avatarColor = defaults.string(forKey: Key.avatarColor)
            .flatMap(CoordinatorAvatarColor.init(rawValue:)) ?? defaultsSnapshot.avatarColor
        avatarCustomSymbol = defaults.string(forKey: Key.avatarCustomSymbol) ?? defaultsSnapshot.avatarCustomSymbol
        personality = defaults.string(forKey: Key.personality) ?? defaultsSnapshot.personality
        baseInstructions = defaults.string(forKey: Key.baseInstructions) ?? defaultsSnapshot.baseInstructions
        backendMode = defaults.string(forKey: Key.backendMode)
            .flatMap(CoordinatorBackendMode.init(rawValue:)) ?? defaultsSnapshot.backendMode
        hostSessionHostID = defaults.string(forKey: Key.hostSessionHostID).flatMap(UUID.init(uuidString:))
        hostSessionWorkspaceID = defaults.string(forKey: Key.hostSessionWorkspaceID)
        hostSessionHarness = defaults.string(forKey: Key.hostSessionHarness)
            .flatMap(SupportedAgentKind.init(rawValue:)) ?? defaultsSnapshot.hostSessionHarness
        hostSessionAccountAlias = defaults.string(forKey: Key.hostSessionAccountAlias)
            ?? defaultsSnapshot.hostSessionAccountAlias
        hostSessionModel = defaults.string(forKey: Key.hostSessionModel) ?? defaultsSnapshot.hostSessionModel
        hostSessionDisableAdvisor = defaults.object(forKey: Key.hostSessionDisableAdvisor) == nil
            ? defaultsSnapshot.hostSessionDisableAdvisor
            : defaults.bool(forKey: Key.hostSessionDisableAdvisor)
        hostSessionExtraArgs = defaults.string(forKey: Key.hostSessionExtraArgs)
            ?? defaultsSnapshot.hostSessionExtraArgs
        hostSessionPinnedPaneID = defaults.string(forKey: Key.hostSessionPinnedPaneID)
        consents = Set(defaults.stringArray(forKey: Key.consents) ?? [])
    }

    // MARK: - CoordinatorSettingsReading

    var snapshot: CoordinatorSettingsSnapshot {
        CoordinatorSettingsSnapshot(
            isEnabled: isEnabled,
            endpointMode: endpointMode,
            tunnelHostID: tunnelHostID,
            tunnelRemoteHost: tunnelRemoteHost,
            tunnelRemotePort: tunnelRemotePort,
            directBaseURL: directBaseURL,
            chatModelID: chatModelID,
            sttModelID: sttModelID,
            ttsModelID: ttsModelID,
            ttsVoice: ttsVoice,
            ttsSpeed: ttsSpeed,
            sttMode: sttMode,
            ttsMode: ttsMode,
            useCarHandsFreeHFP: useCarHandsFreeHFP,
            confirmationPolicy: confirmationPolicy,
            proactiveAlertsInDriveMode: proactiveAlertsInDriveMode,
            vadSilenceSeconds: vadSilenceSeconds,
            disableReasoningForVoice: disableReasoningForVoice,
            assistantName: displayName,
            avatarStyle: avatarStyle,
            avatarColor: avatarColor,
            avatarCustomSymbol: avatarCustomSymbol,
            personality: personality,
            baseInstructions: baseInstructions,
            backendMode: backendMode,
            hostSessionHostID: hostSessionHostID,
            hostSessionWorkspaceID: hostSessionWorkspaceID,
            hostSessionHarness: hostSessionHarness,
            hostSessionAccountAlias: hostSessionAccountAlias,
            hostSessionModel: hostSessionModel,
            hostSessionDisableAdvisor: hostSessionDisableAdvisor,
            hostSessionExtraArgs: hostSessionExtraArgs,
            hostSessionPinnedPaneID: hostSessionPinnedPaneID)
    }

    func applyPersona(_ patch: CoordinatorPersonaPatch) -> [String] {
        var changed: [String] = []
        if let rawName = patch.name {
            let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let bounded = String(trimmed.prefix(24))
                assistantName = bounded
                changed.append("name=\(bounded)")
            }
        }
        if let style = patch.avatarStyle {
            avatarStyle = style
            changed.append("avatar_style=\(style.rawValue)")
        }
        if let color = patch.avatarColor {
            avatarColor = color
            changed.append("avatar_color=\(color.rawValue)")
        }
        if let rawSymbol = patch.avatarCustomSymbol {
            let trimmed = rawSymbol.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                let bounded = String(trimmed.prefix(4))
                avatarCustomSymbol = bounded
                if patch.avatarStyle == nil {
                    avatarStyle = .emoji
                }
                changed.append("avatar_emoji=\(bounded)")
            }
        }
        if let rawPersonality = patch.personality {
            let trimmed = rawPersonality.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "default" {
                personality = CoordinatorPersonaDefaults.personality
                changed.append("personality=default")
            } else if !trimmed.isEmpty {
                personality = String(trimmed.prefix(1200))
                changed.append("personality=updated")
            }
        }
        if let rawInstructions = patch.baseInstructions {
            let trimmed = rawInstructions.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased() == "default" {
                baseInstructions = CoordinatorPersonaDefaults.baseInstructions
                changed.append("base_instructions=default")
            } else if !trimmed.isEmpty {
                baseInstructions = String(trimmed.prefix(2000))
                changed.append("base_instructions=updated")
            }
        }
        return changed
    }

    func applyVoiceSettings(_ patch: CoordinatorVoiceSettingsPatch) -> [String] {
        var changed: [String] = []
        if let rawVoice = patch.ttsVoice {
            let resolved = Self.resolveVoiceIdentifier(rawVoice)
            if !resolved.isEmpty {
                ttsVoice = resolved
                changed.append("tts_voice=\(resolved)")
            }
        }
        if let speed = patch.ttsSpeed {
            ttsSpeed = speed
            changed.append(String(format: "tts_speed=%.2f", ttsSpeed))
        }
        if let mode = patch.ttsMode {
            ttsMode = mode
            changed.append("tts_mode=\(mode.rawValue)")
        }
        if let mode = patch.sttMode {
            sttMode = mode
            changed.append("stt_mode=\(mode.rawValue)")
        }
        if let silence = patch.vadSilenceSeconds {
            vadSilenceSeconds = silence
            changed.append(String(format: "vad_silence_seconds=%.2f", vadSilenceSeconds))
        }
        if let disableReasoning = patch.disableReasoningForVoice {
            disableReasoningForVoice = disableReasoning
            changed.append("disable_reasoning_for_voice=\(disableReasoning)")
        }
        if let proactive = patch.proactiveAlertsInDriveMode {
            proactiveAlertsInDriveMode = proactive
            changed.append("proactive_alerts_in_drive_mode=\(proactive)")
        }
        if let hfp = patch.useCarHandsFreeHFP {
            useCarHandsFreeHFP = hfp
            changed.append("car_hands_free_hfp=\(hfp)")
        }
        return changed
    }

    static func resolveVoiceIdentifier(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lower = trimmed.lowercased()
        if let exact = KokoroCoreMLTTSProvider.curatedVoices.first(where: { $0.id.lowercased() == lower }) {
            return exact.id
        }
        if let byName = KokoroCoreMLTTSProvider.curatedVoices.first(where: {
            $0.label.lowercased().hasPrefix(lower) || $0.id.lowercased().hasSuffix("_\(lower)")
        }) {
            return byName.id
        }
        return trimmed
    }

    func apiKey(for destinationID: String) -> String? {
        _ = keyRevision
        guard let account = Self.keyAccount(for: destinationID),
            let data = try? secrets.read(account: account),
            let key = String(data: data, encoding: .utf8), !key.isEmpty
        else { return nil }
        return key
    }

    func hasConsent(for destinationID: String) -> Bool {
        consents.contains(Self.canonicalDestinationID(destinationID))
    }

    // MARK: - Destination identity

    static func clampPort(_ value: Int) -> UInt16 {
        let clamped = min(max(value, 1024), 65535)
        return UInt16(clamped)
    }

    static func clampTTSSpeed(_ value: Double) -> Double {
        guard value.isFinite else { return CoordinatorSettingsSnapshot.default.ttsSpeed }
        return min(max(value, 0.25), 4.0)
    }

    static func clampVADSilence(_ value: Double) -> Double {
        guard value.isFinite else { return CoordinatorSettingsSnapshot.default.vadSilenceSeconds }
        return min(max(value, 0.1), 10.0)
    }

    static func studioTunnelDestinationID(
        hostID: Host.ID,
        remoteHost: String = "localhost",
        port: UInt16
    ) -> String {
        let normalized = AuthenticatedLoopbackRelay.normalizeRemoteHost(remoteHost) ?? "localhost"
        if normalized == "localhost" {
            return "studio-tunnel:\(hostID.uuidString):\(port)"
        }
        return "studio-tunnel:\(hostID.uuidString):\(normalized):\(port)"
    }

    /// Validated remote host for SSH tunnel forwarding, or nil when the user
    /// entered an invalid hostname.
    var normalizedTunnelRemoteHost: String? {
        AuthenticatedLoopbackRelay.normalizeRemoteHost(storedTunnelRemoteHostRaw)
    }

    /// The active destination, nil while its host or URL is not configured.
    var destinationID: String? {
        destinationID(for: endpointMode)
    }

    func destinationID(for mode: CoordinatorEndpointMode) -> String? {
        switch mode {
        case .studioTunnel:
            guard let tunnelHostID, let remoteHost = normalizedTunnelRemoteHost else { return nil }
            return Self.studioTunnelDestinationID(
                hostID: tunnelHostID, remoteHost: remoteHost, port: tunnelRemotePort)
        case .directHTTPS:
            return normalizedDirectBaseURL?.absoluteString
        }
    }

    var normalizedDirectBaseURL: URL? {
        Self.normalizedURL(from: directBaseURLRaw)
    }

    func studioAPIEndpoint(
        tunnelBaseURL: URL,
        tunnelToken: String,
        requireConsent: Bool = true
    ) -> StudioAPIEndpoint? {
        switch endpointMode {
        case .studioTunnel:
            guard let destination = destinationID(for: .studioTunnel) else { return nil }
            if requireConsent, !hasConsent(for: destination) { return nil }
            return StudioAPIEndpoint(tunnelBaseURL: tunnelBaseURL, tunnelToken: tunnelToken)
        case .directHTTPS:
            guard let url = normalizedDirectBaseURL else { return nil }
            let destination = url.absoluteString
            if requireConsent, !hasConsent(for: destination) { return nil }
            guard let key = apiKey(for: destination) else { return nil }
            return StudioAPIEndpoint(directBaseURL: url, apiKey: key)
        }
    }

    private static func canonicalTunnelRemoteHost(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "localhost" }
        if let normalized = AuthenticatedLoopbackRelay.normalizeRemoteHost(trimmed) {
            return normalized
        }
        return trimmed
    }

    private static func canonicalDirectBaseURL(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if case .success(let url) = VoiceInputCustomURL.normalize(trimmed) {
            return url.absoluteString
        }
        return trimmed
    }

    private static func normalizedURL(from raw: String) -> URL? {
        if case .success(let url) = VoiceInputCustomURL.normalize(raw) { return url }
        return nil
    }

    private static func canonicalDestinationID(_ destinationID: String) -> String {
        if destinationID.hasPrefix("studio-tunnel:") { return destinationID }
        if case .success(let url) = VoiceInputCustomURL.normalize(destinationID) {
            return url.absoluteString
        }
        return destinationID
    }

    private static func keyAccount(for destinationID: String) -> String? {
        if destinationID.hasPrefix("studio-tunnel:") {
            return destinationID.count > "studio-tunnel:".count ? destinationID : nil
        }
        guard let url = normalizedURL(from: destinationID) else { return nil }
        return VoiceInputEndpoint.custom(baseURL: url, model: "").keyAccount
    }

    // MARK: - Credentials and consent

    func setAPIKey(_ key: String, for destinationID: String) throws {
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, VoiceInputSettings.isWellFormedKey(trimmed) else {
            throw SettingsError.invalidAPIKey
        }
        guard let account = Self.keyAccount(for: destinationID) else {
            throw SettingsError.invalidDestination
        }
        do {
            try secrets.write(Data(trimmed.utf8), account: account)
        } catch {
            throw SettingsError.keychain
        }
        keyRevision += 1
    }

    func removeAPIKey(for destinationID: String) throws {
        guard let account = Self.keyAccount(for: destinationID) else {
            throw SettingsError.invalidDestination
        }
        do {
            try secrets.removeSecret(account: account)
        } catch {
            throw SettingsError.keychain
        }
        keyRevision += 1
    }

    func hasKey(for destinationID: String) -> Bool {
        apiKey(for: destinationID) != nil
    }

    func recordConsent(for destinationID: String) {
        let canonical = Self.canonicalDestinationID(destinationID)
        guard !canonical.isEmpty else { return }
        consents.insert(canonical)
    }

    func revokeConsent(for destinationID: String) {
        consents.remove(Self.canonicalDestinationID(destinationID))
    }
}
