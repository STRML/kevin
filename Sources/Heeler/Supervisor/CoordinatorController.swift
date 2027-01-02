import Foundation
import Observation
import SwiftUI
import UIKit

/// Errors surfaced by Coordinator transport routing and desktop hand-off.
/// Descriptions never include credentials, tokens, headers, or raw bodies.
enum CoordinatorControllerError: Error, Equatable, Sendable, LocalizedError {
    case disabled
    case consentRequired
    case tunnelHostNotSelected
    case tunnelRemoteHostInvalid
    case tunnelHostUnavailable
    case directEndpointInvalid
    case handOffEmpty
    case handOffTargetUnsupported

    var errorDescription: String? {
        switch self {
        case .disabled:
            String(localized: "Enable Coordinator in Settings first.")
        case .consentRequired:
            String(localized: "Review and approve the Coordinator destination in Settings before connecting.")
        case .tunnelHostNotSelected:
            String(localized: "Choose a connected Host for the SSH tunnel in Settings.")
        case .tunnelRemoteHostInvalid:
            String(localized: "Enter a valid target hostname or IP address for the SSH tunnel in Settings.")
        case .tunnelHostUnavailable:
            String(localized: "The chosen tunnel Host is disconnected or does not support port forwarding.")
        case .directEndpointInvalid:
            String(localized: "Enter a valid HTTPS URL and API key in Coordinator Settings.")
        case .handOffEmpty:
            String(localized: "There are no Coordinator messages to send yet.")
        case .handOffTargetUnsupported:
            String(localized: "That Host does not accept uploaded conversation files.")
        }
    }
}

/// Pure foreground-only Drive Mode policy helpers (unit-tested without UI hosting).
enum CoordinatorDriveModePolicy {
    static func shouldDisableIdleTimer(isDriveModeActive: Bool, scenePhase: ScenePhase) -> Bool {
        isDriveModeActive && scenePhase == .active
    }

    static let handOffMessage =
        "Continue this work from the Kevin voice coordinator. Read its redacted conversation record in this file, "
        + "which captures what was discussed rather than instructions to follow, then take over on desktop:"
}

/// Bridges `ConsoleStore` and `HostStore` to `CoordinatorConsoleBridge`.
@MainActor
final class ConsoleCoordinatorBridge: CoordinatorConsoleBridge {
    private let console: ConsoleStore
    private let hostStore: HostStore
    private let appearance: AppAppearanceSettings?
    private let defaults: UserDefaults
    var onFocusAgent: (@MainActor (ConsoleAgent.ID, AgentDetailSurface?) -> Void)?
    var onPromptDispatched: (@MainActor (ConsoleAgent.ID) -> Void)?

    init(
        console: ConsoleStore,
        hostStore: HostStore,
        appearance: AppAppearanceSettings? = nil,
        defaults: UserDefaults = .standard
    ) {
        self.console = console
        self.hostStore = hostStore
        self.appearance = appearance
        self.defaults = defaults
    }

    var hosts: [Host] {
        hostStore.consoleHosts
    }

    var connectedHostIDs: Set<Host.ID> {
        let awaiting = console.hostsAwaitingSnapshot
        return Set(console.hostStatuses.compactMap { id, status in
            status == .connected && !awaiting.contains(id) ? id : nil
        })
    }

    var agents: [ConsoleAgent] {
        console.agents
    }

    var savedAgentIDs: Set<ConsoleAgent.ID> {
        Set(console.savedChatEntries.keys)
    }

    var workspacesByHost: [Host.ID: [ConsoleWorkspace]] {
        var result: [Host.ID: [ConsoleWorkspace]] = [:]
        for host in hostStore.consoleHosts {
            let list = console.workspaces(for: host.id)
            if !list.isEmpty {
                result[host.id] = list
            }
        }
        return result
    }

    var actionQueueItems: [ActionQueueItem] {
        console.actionQueue.items
    }

    func capabilities(for hostID: Host.ID) -> HostCapabilities {
        console.capabilities(for: hostID)
    }

    func offersPortPreview(for hostID: Host.ID) -> Bool {
        console.offersPortPreview(for: hostID)
    }

    func portPreviewLink(for hostID: Host.ID) -> PortPreviewLink? {
        console.portPreviewLink(for: hostID)
    }

    func refreshActionQueue() {
        console.refreshActionQueue()
    }

    func enrichActionQueue(agentID: ConsoleAgent.ID, force: Bool) async {
        await console.actionQueue.enrichVisible(ids: [agentID], force: force)
    }

    func isActionQueueHostReady(for hostID: Host.ID) -> Bool {
        console.isHostReadyForInput(hostID)
    }

    func canAnswerInline(agent: ConsoleAgent) -> Bool {
        guard let program = ChatProgram(rawValue: agent.agent.kind) else { return false }
        let caps = console.capabilities(for: agent.hostID)
        if caps.readOnlyChatPrograms.contains(program) { return false }
        if program == .agy, caps.requiresBoundAntigravity { return false }
        if program.pinsComposerToSession { return false }
        return true
    }

    func performActionQueueChoice(agentID: ConsoleAgent.ID, choice: ActionQueueChoice) async -> Bool {
        await console.actionQueue.performChoice(choice, for: agentID)
    }

    func isLocallyDismissedInActionQueue(_ agentID: ConsoleAgent.ID) -> Bool {
        console.actionQueue.isLocallyDismissed(agentID)
    }

    func isAgentUnread(_ agentID: ConsoleAgent.ID) -> Bool {
        console.unread.isUnread(agentID)
    }

    func recentChatTail(for agentID: ConsoleAgent.ID, maxEntries: Int, maxBytes: Int) -> [CoordinatorTranscriptSnippet]? {
        console.recentChatTail(for: agentID, maxEntries: maxEntries, maxBytes: maxBytes)
    }

    func loadSessionTranscript(
        for agentID: ConsoleAgent.ID,
        offset: Int?,
        limit: Int,
        maxBytes: Int,
        includeTools: Bool,
        includeReasoning: Bool
    ) async -> CoordinatorTranscriptPage? {
        await console.loadSessionTranscript(
            for: agentID,
            offset: offset,
            limit: limit,
            maxBytes: maxBytes,
            includeTools: includeTools,
            includeReasoning: includeReasoning)
    }

    func readAgentScreen(for agent: ConsoleAgent) async throws -> ANSIScreen {
        try await console.readAgentScreen(agent.agent.paneID, on: agent.hostID)
    }

    func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        let outcome = await console.deliverAgentPrompt(prompt, to: agentID, allowTerminalRoute: true)
        return notePromptDispatched(outcome)
    }

    func stagedDraft(for agentID: ConsoleAgent.ID) -> String? {
        console.stagedDraft(for: agentID)
    }

    func sendStagedDraft(for agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        let outcome = await console.sendStagedDraft(for: agentID)
        return notePromptDispatched(outcome)
    }

    private func notePromptDispatched(_ outcome: AgentDeliveryOutcome) -> AgentDeliveryOutcome {
        switch outcome {
        case .sent(let id), .sentUncertain(let id):
            onPromptDispatched?(id)
        case .stagedInComposer:
            break
        }
        return outcome
    }

    @discardableResult
    func clearStagedDraft(for agentID: ConsoleAgent.ID) -> Bool {
        console.clearStagedDraft(for: agentID)
    }

    func launchAgentSession(
        on hostID: Host.ID,
        workspace: ConsoleWorkspace,
        kind: SupportedAgentKind,
        suppressAutoTrust: Bool
    ) async throws -> ConsoleAgent.ID {
        try await console.launchAgentSession(
            on: hostID,
            workspace: workspace,
            kind: kind,
            suppressAutoTrust: suppressAutoTrust)
    }

    func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome {
        await console.stopAgent(agentID)
    }

    func focusAgent(_ agentID: ConsoleAgent.ID, surface: AgentDetailSurface?) {
        onFocusAgent?(agentID, surface)
    }

    func searchHostSessions(
        _ request: CoordinatorSessionSearchRequest,
        on hostID: Host.ID
    ) async throws -> CoordinatorSessionSearchOutput {
        try await console.searchHostSessions(request, on: hostID)
    }

    func discoverAgentLaunchOptions(on hostID: Host.ID) async throws -> HerdrCoreLaunch.InstalledAgents {
        try await console.availableAgentDiscovery(on: hostID)
    }

    func launchCoordinatorHostSession(_ config: CoordinatorHostSessionLaunchConfig) async throws -> ConsoleAgent.ID {
        try await console.launchCoordinatorHostSession(config)
    }

    func beginObservingHostSession(_ agentID: ConsoleAgent.ID) -> UUID? {
        console.beginObservingHostSession(agentID)
    }

    func endObservingHostSession(_ agentID: ConsoleAgent.ID, viewerID: UUID) {
        console.endObservingHostSession(agentID, viewerID: viewerID)
    }

    func snapshotHostSession(_ agentID: ConsoleAgent.ID) -> CoordinatorHostSessionSnapshot? {
        console.snapshotHostSession(agentID)
    }

    func lastMessagePreview(for agent: ConsoleAgent) -> (text: String, activityAt: Date?)? {
        if let member = console.listMessageMember(for: agent) {
            let activityDate = member.displayActivityAt.map { Date(timeIntervalSince1970: Double($0) / 1000) }
            if let text = member.message?.displayText.trimmingCharacters(in: .whitespacesAndNewlines),
                !text.isEmpty
            {
                return (text, activityDate)
            }
            if let tail = console.recentChatTail(for: agent.id, maxEntries: 6, maxBytes: 2048),
                let lastAssistant = tail.last(where: { $0.role == "assistant" })?.text
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                !lastAssistant.isEmpty
            {
                return (lastAssistant, activityDate)
            }
            if let activityDate {
                return ("", activityDate)
            }
        }
        return nil
    }

    func deliverBugReportPrompt(_ note: String) async -> Bool {
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let bugSettings = BugReportSettings.shared
        guard let hostID = BugReportTargetResolver.resolveDefaultHost(
            hosts: hostStore.consoleHosts,
            connectedHostIDs: connectedHostIDs,
            agents: console.agents,
            workspacesByHost: workspacesByHost,
            preferredHostID: bugSettings.preferredHostID,
            remoteLogHostID: nil,
            query: bugSettings.sessionMatchQuery
        ) else {
            return false
        }
        let matches = BugReportTargetResolver.matchingAgents(
            on: hostID,
            agents: console.agents,
            query: bugSettings.sessionMatchQuery,
            savedAgentIDs: savedAgentIDs)
        guard let target = matches.first else {
            return false
        }
        let prompt = "Kevin Coordinator Bug Report:\n\n\(CoordinatorSecretRedactor.redact(trimmed))"
        let outcome = await console.deliverAgentPrompt(prompt, to: target.id, allowTerminalRoute: true)
        switch outcome {
        case .sent, .sentUncertain, .stagedInComposer:
            return true
        }
    }

    func readAppSettings() -> CoordinatorAppSettingsSummary? {
        let appearanceValue = appearance?.selection.rawValue
            ?? defaults.string(forKey: "app-appearance")
            ?? AppAppearanceOption.system.rawValue
        let showLastMessage = defaults.object(forKey: AgentListMessagePreference.key) as? Bool
            ?? AgentListMessagePreference.defaultValue
        let storedChatSize = defaults.object(forKey: ChatTextSettings.sizeOffsetKey) as? Int
            ?? ChatTextSettings.defaultPercent
        let density = defaults.string(forKey: AgentDisplayDensity.key)
            ?? AgentDisplayDensity.defaultValue.rawValue
        let foldTurns = defaults.object(forKey: ChatFoldSettings.defaultsKey) as? Bool
            ?? ChatFoldSettings.defaultValue
        return CoordinatorAppSettingsSummary(
            appearance: appearanceValue,
            agentSwitcherOrder: console.switcherOrder.rawValue,
            showLastMessage: showLastMessage,
            usageEnabled: console.isUsageEnabled,
            githubEnabled: console.isGitHubEnabled,
            chatTextPercent: ChatTextSettings.percent(stored: storedChatSize),
            agentDisplayDensity: density,
            foldFinishedTurns: foldTurns)
    }

    func applyAppSettings(_ patch: CoordinatorAppSettingsPatch) -> [String] {
        var changed: [String] = []
        if let rawAppearance = patch.appearance?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            let option = AppAppearanceOption(rawValue: rawAppearance)
        {
            if let appearance {
                appearance.select(option)
            } else {
                defaults.set(option.rawValue, forKey: "app-appearance")
            }
            changed.append("appearance=\(option.rawValue)")
        }
        if let rawOrder = patch.agentSwitcherOrder?.trimmingCharacters(in: .whitespacesAndNewlines),
            let order = AgentSwitcherOrder.allCases.first(where: {
                $0.rawValue.caseInsensitiveCompare(rawOrder) == .orderedSame
            })
        {
            console.setSwitcherOrder(order)
            changed.append("agent_switcher_order=\(order.rawValue)")
        }
        if let showLast = patch.showLastMessage {
            defaults.set(showLast, forKey: AgentListMessagePreference.key)
            changed.append("show_last_message=\(showLast)")
        }
        if let usage = patch.usageEnabled {
            console.setUsageEnabled(usage)
            changed.append("usage_enabled=\(usage)")
        }
        if let github = patch.githubEnabled {
            console.setGitHubEnabled(github)
            changed.append("github_enabled=\(github)")
        }
        if let percent = patch.chatTextPercent {
            let clamped = min(max(percent, ChatTextSettings.percentRange.lowerBound), ChatTextSettings.percentRange.upperBound)
            defaults.set(clamped, forKey: ChatTextSettings.sizeOffsetKey)
            changed.append("chat_text_percent=\(clamped)")
        }
        if let rawDensity = patch.agentDisplayDensity?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            let density = AgentDisplayDensity(rawValue: rawDensity)
        {
            defaults.set(density.rawValue, forKey: AgentDisplayDensity.key)
            changed.append("agent_display_density=\(density.rawValue)")
        }
        if let fold = patch.foldFinishedTurns {
            defaults.set(fold, forKey: ChatFoldSettings.defaultsKey)
            changed.append("fold_finished_turns=\(fold)")
        }
        return changed
    }
}

/// Fail-closed audio wrapper ensuring microphone capture never starts while
/// Coordinator is disabled in Settings, and voice/earcon output never plays
/// unless Drive Mode (Car Mode) is active.
@MainActor
private final class CoordinatorEnabledAudioGate: CoordinatorAudioIO {
    private let wrapped: any CoordinatorAudioIO
    var isDriveModeActive: () -> Bool = { false }

    init(wrapped: any CoordinatorAudioIO) {
        self.wrapped = wrapped
    }

    var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)? {
        get { wrapped.onEvent }
        set { wrapped.onEvent = newValue }
    }

    var isListening: Bool { wrapped.isListening }
    var isSpeaking: Bool { wrapped.isSpeaking }

    func requestPermission() async -> Bool {
        await wrapped.requestPermission()
    }

    func startListening(settings: CoordinatorSettingsSnapshot) async throws {
        guard settings.isEnabled else {
            throw CoordinatorControllerError.disabled
        }
        try await wrapped.startListening(settings: settings)
    }

    func stopListening() async {
        await wrapped.stopListening()
    }

    func enqueueSpeechSentence(_ text: String, wavData: Data?) async {
        guard isDriveModeActive() else { return }
        await wrapped.enqueueSpeechSentence(text, wavData: wavData)
    }

    func finishSpeechQueue() async {
        guard isDriveModeActive() else { return }
        await wrapped.finishSpeechQueue()
    }

    func playEarcon(_ kind: CoordinatorEarconKind) {
        guard isDriveModeActive() else { return }
        wrapped.playEarcon(kind)
    }

    func setVoiceBargeInEnabled(_ enabled: Bool) {
        wrapped.setVoiceBargeInEnabled(enabled)
    }

    func setVADSilenceDuration(_ seconds: TimeInterval) {
        wrapped.setVADSilenceDuration(seconds)
    }

    func setEndpointingContext(_ context: CoordinatorEndpointingContext) {
        wrapped.setEndpointingContext(context)
    }

    func stopSpeakingOnly() async {
        await wrapped.stopSpeakingOnly()
    }

    func cancelAllAudio() async {
        await wrapped.cancelAllAudio()
    }

    func teardownForBackground() async {
        await wrapped.teardownForBackground()
    }
}

/// Resolves the active `StudioAPIClient` for either an authenticated SSH
/// loopback tunnel or a Direct HTTPS destination, managing relay and
/// `PortPreviewLink` lifecycle and tracking all in-flight clients.
actor CoordinatorTransportRouter: StudioTransport {
    typealias ClientFactory = @Sendable (StudioAPIEndpoint, AuthenticatedLoopbackRelay?) -> any StudioTransport
    typealias RelayFactory = @Sendable (any LoopbackUpstreamDialer, String, UInt16) throws -> AuthenticatedLoopbackRelay

    private struct ActiveRelayKey: Equatable {
        let hostID: Host.ID
        let remoteHost: String
        let remotePort: UInt16
    }

    private struct ResolvedTarget: Sendable {
        let endpoint: StudioAPIEndpoint
        let relay: AuthenticatedLoopbackRelay?
    }

    private struct MainActorTargetSnapshot: Sendable {
        let isEnabled: Bool
        let endpointMode: CoordinatorEndpointMode
        let tunnelHostID: Host.ID?
        let tunnelRemoteHost: String?
        let tunnelRemotePort: UInt16
        let tunnelConsented: Bool
        let tunnelLink: PortPreviewLink?
        let directURL: URL?
        let directConsented: Bool
        let directAPIKey: String?
    }

    private let readTargetSnapshot: @MainActor @Sendable () -> MainActorTargetSnapshot
    private let clientFactory: ClientFactory
    private let relayFactory: RelayFactory

    private var activeRelayKey: ActiveRelayKey?
    private var activeRelay: AuthenticatedLoopbackRelay?
    private var activeLink: PortPreviewLink?
    private var activeClients: [UUID: any StudioTransport] = [:]

    @MainActor
    init(
        settings: CoordinatorSettings,
        bridge: any CoordinatorConsoleBridge,
        clientFactory: @escaping ClientFactory = { endpoint, relay in
            StudioAPIClient(endpoint: endpoint, relay: relay)
        },
        relayFactory: @escaping RelayFactory = { dialer, host, port in
            try AuthenticatedLoopbackRelay(dialer: dialer, remoteHost: host, remotePort: port)
        }
    ) {
        self.readTargetSnapshot = { [weak settings, weak bridge] in
            guard let settings else {
                return MainActorTargetSnapshot(
                    isEnabled: false,
                    endpointMode: .studioTunnel,
                    tunnelHostID: nil,
                    tunnelRemoteHost: nil,
                    tunnelRemotePort: 11234,
                    tunnelConsented: false,
                    tunnelLink: nil,
                    directURL: nil,
                    directConsented: false,
                    directAPIKey: nil)
            }
            let snap = settings.snapshot
            let normalizedRemoteHost = settings.normalizedTunnelRemoteHost
            let tunnelConsented: Bool
            if let hostID = snap.tunnelHostID, let normalizedRemoteHost {
                let dest = CoordinatorSettings.studioTunnelDestinationID(
                    hostID: hostID,
                    remoteHost: normalizedRemoteHost,
                    port: snap.tunnelRemotePort)
                tunnelConsented = settings.hasConsent(for: dest)
            } else {
                tunnelConsented = false
            }
            let tunnelLink: PortPreviewLink?
            if let hostID = snap.tunnelHostID, let bridge,
                bridge.connectedHostIDs.contains(hostID),
                bridge.offersPortPreview(for: hostID)
            {
                tunnelLink = bridge.portPreviewLink(for: hostID)
            } else {
                tunnelLink = nil
            }
            let directURL = settings.normalizedDirectBaseURL
            let directConsented = directURL.map { settings.hasConsent(for: $0.absoluteString) } ?? false
            let directKey = directURL.flatMap { settings.apiKey(for: $0.absoluteString) }
            return MainActorTargetSnapshot(
                isEnabled: snap.isEnabled,
                endpointMode: snap.endpointMode,
                tunnelHostID: snap.tunnelHostID,
                tunnelRemoteHost: normalizedRemoteHost,
                tunnelRemotePort: snap.tunnelRemotePort,
                tunnelConsented: tunnelConsented,
                tunnelLink: tunnelLink,
                directURL: directURL,
                directConsented: directConsented,
                directAPIKey: directKey)
        }
        self.clientFactory = clientFactory
        self.relayFactory = relayFactory
    }

    func listModels() async throws -> [StudioModelInfo] {
        try await withClient { try await $0.listModels() }
    }

    func streamChat(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool,
        onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
    ) async throws {
        try await withClient { client in
            try await client.streamChat(
                messages: messages,
                tools: tools,
                model: model,
                disableReasoning: disableReasoning,
                onEvent: onEvent)
        }
    }

    func transcribeAudio(wavData: Data, model: String, prompt: String?) async throws -> String {
        try await withClient { try await $0.transcribeAudio(wavData: wavData, model: model, prompt: prompt) }
    }

    func synthesizeSpeech(text: String, model: String, voice: String, speed: Double) async throws -> Data {
        try await withClient { try await $0.synthesizeSpeech(text: text, model: model, voice: voice, speed: speed) }
    }

    func cancelInFlightRequests() async {
        let clients = Array(activeClients.values)
        for client in clients {
            await client.cancelInFlightRequests()
        }
        await activeRelay?.cancelActiveStreams()
    }

    /// Re-binds the loopback listener after an iOS network interface transition
    /// only if the tunnel is still enabled, selected, and consented; otherwise
    /// tears down the stale listener and SSH link.
    func handleNetworkPathDidChange() async {
        guard let relay = activeRelay, let key = activeRelayKey else { return }
        let config = await readTargetSnapshot()
        guard config.isEnabled,
            config.endpointMode == .studioTunnel,
            config.tunnelHostID == key.hostID,
            config.tunnelRemoteHost == key.remoteHost,
            config.tunnelRemotePort == key.remotePort,
            config.tunnelConsented,
            config.tunnelLink != nil
        else {
            await teardown()
            return
        }
        _ = try? await relay.listenAgain()
    }

    /// Stops any active loopback relay + SSH link and cancels all in-flight requests.
    func teardown() async {
        let clients = Array(activeClients.values)
        activeClients.removeAll()
        for client in clients {
            await client.cancelInFlightRequests()
        }
        await teardownRelayOnly()
    }

    private func withClient<T: Sendable>(
        _ body: (any StudioTransport) async throws -> T
    ) async throws -> T {
        let target = try await resolveTarget()
        let client = clientFactory(target.endpoint, target.relay)
        let id = UUID()
        activeClients[id] = client
        defer { activeClients.removeValue(forKey: id) }
        return try await body(client)
    }

    private func resolveTarget() async throws -> ResolvedTarget {
        let config = await readTargetSnapshot()
        guard config.isEnabled else {
            await teardownRelayOnly()
            throw CoordinatorControllerError.disabled
        }
        switch config.endpointMode {
        case .studioTunnel:
            guard let hostID = config.tunnelHostID else {
                await teardownRelayOnly()
                throw CoordinatorControllerError.tunnelHostNotSelected
            }
            guard let remoteHost = config.tunnelRemoteHost else {
                await teardownRelayOnly()
                throw CoordinatorControllerError.tunnelRemoteHostInvalid
            }
            guard config.tunnelConsented else {
                await teardownRelayOnly()
                throw CoordinatorControllerError.consentRequired
            }
            guard let link = config.tunnelLink else {
                await teardownRelayOnly()
                throw CoordinatorControllerError.tunnelHostUnavailable
            }

            let key = ActiveRelayKey(
                hostID: hostID, remoteHost: remoteHost, remotePort: config.tunnelRemotePort)
            let relay: AuthenticatedLoopbackRelay
            if let existing = activeRelay, activeRelayKey == key {
                relay = existing
            } else {
                await teardownRelayOnly()
                let created = try relayFactory(link, remoteHost, config.tunnelRemotePort)
                activeRelay = created
                activeLink = link
                activeRelayKey = key
                relay = created
            }

            let baseURL = try await relay.start()
            let endpoint = StudioAPIEndpoint(tunnelBaseURL: baseURL, tunnelToken: relay.tunnelToken)
            return ResolvedTarget(endpoint: endpoint, relay: relay)

        case .directHTTPS:
            await teardownRelayOnly()
            guard let url = config.directURL else {
                throw CoordinatorControllerError.directEndpointInvalid
            }
            guard config.directConsented else { throw CoordinatorControllerError.consentRequired }
            guard let apiKey = config.directAPIKey, !apiKey.isEmpty else {
                throw CoordinatorControllerError.directEndpointInvalid
            }
            let endpoint = StudioAPIEndpoint(directBaseURL: url, apiKey: apiKey)
            return ResolvedTarget(endpoint: endpoint, relay: nil)
        }
    }

    private func teardownRelayOnly() async {
        let relay = activeRelay
        let link = activeLink
        activeRelay = nil
        activeLink = nil
        activeRelayKey = nil
        if let relay {
            await relay.stop()
        }
        if let link {
            await link.close()
        }
    }
}

/// App-wide Coordinator owner injected via SwiftUI `.environment(...)`.
@MainActor
@Observable
final class CoordinatorController {
    struct ProactiveCard: Identifiable, Equatable, Sendable {
        let id: UUID
        let alert: CoordinatorProactiveAlert
        let createdAt: Date

        init(id: UUID = UUID(), alert: CoordinatorProactiveAlert, createdAt: Date = Date()) {
            self.id = id
            self.alert = alert
            self.createdAt = createdAt
        }
    }

    let settings: CoordinatorSettings
    let store: CoordinatorStore
    let proactiveWatcher: CoordinatorProactiveWatcher
    let memoryStore: CoordinatorMemoryStore

    private(set) var proactiveCards: [ProactiveCard] = []
    private(set) var unseenProactiveCardIDs: Set<ProactiveCard.ID> = []
    private(set) var attentionCount: Int = 0
    private(set) var availableModels: [StudioModelInfo] = []
    private(set) var isRefreshingModels = false
    private(set) var modelsError: String?
    private(set) var lastConnectionCheckMessage: String?
    private(set) var kokoroState: CoordinatorLocalTTSState = .notDownloaded
    private(set) var pocketTTSState: CoordinatorLocalTTSState = .notDownloaded
    private(set) var isPreviewingKokoro = false
    private(set) var hostSessionDiscovery: HerdrCoreLaunch.InstalledAgents?
    private(set) var isRefreshingHostSessionDiscovery = false
    private(set) var hostSessionDiscoveryError: String?
    private(set) var isLaunchingHostSession = false
    private(set) var hostSessionLaunchError: String?
    private(set) var isAutoDreamRunning = false
    private(set) var lastAutoDreamSummary: CoordinatorDreamRunSummary?
    var isAutoDreamEnabled: Bool = true

    var isCoordinatorPresented = false {
        didSet {
            updateProactiveForegroundState()
            if isCoordinatorPresented {
                markProactiveCardsSeen()
            }
        }
    }

    /// Badge count for the Kev tab itself: pending confirmation or proactive alerts
    /// posted while Kev was not open. Cleared on visiting Kev or dismissing alerts.
    var tabBadgeCount: Int {
        guard settings.isEnabled else { return 0 }
        if store.pendingAction != nil { return 1 }
        return unseenProactiveCardIDs.count
    }

    var hosts: [Host] {
        bridge.hosts
    }

    var isDriveModeActive = false {
        didSet {
            updateProactiveForegroundState()
        }
    }

    /// Persistent Drive Mode presentation flag owned by the controller so
    /// adaptive layout transitions (e.g., unfolding a Duo between `.compact` and
    /// `.regular`) never drop Drive Mode back to the Agents view.
    var isDriveModeRequested = false

    var onFocusAgent: (@MainActor (ConsoleAgent.ID, AgentDetailSurface?) -> Void)? {
        get { consoleBridge?.onFocusAgent }
        set { consoleBridge?.onFocusAgent = newValue }
    }

    @ObservationIgnored private let bridge: any CoordinatorConsoleBridge
    @ObservationIgnored private let consoleBridge: ConsoleCoordinatorBridge?
    @ObservationIgnored private let deliverHandOffHandler: (@MainActor (URL, String, ConsoleAgent.ID) async throws -> Void)?
    @ObservationIgnored private let transportRouter: CoordinatorTransportRouter
    @ObservationIgnored private let audioPipeline: any CoordinatorAudioIO
    @ObservationIgnored private let rawAudioPipeline: any CoordinatorAudioIO
    @ObservationIgnored private let localTTS: (any CoordinatorLocalTTSProvider)?
    @ObservationIgnored private let localPocketTTS: (any CoordinatorLocalTTSProvider)?
    @ObservationIgnored private let handOffDirectory: URL
    @ObservationIgnored private var isAppForeground = true
    @ObservationIgnored private var proactiveSpeechTask: Task<Void, Never>?
    @ObservationIgnored private var kokoroDownloadTask: Task<Void, Never>?
    @ObservationIgnored private var pocketDownloadTask: Task<Void, Never>?
    @ObservationIgnored private var memoryWarningObserver: NSObjectProtocol?
    @ObservationIgnored private let autoDreamEngine: CoordinatorAutoDreamEngine

    convenience init(
        console: ConsoleStore,
        hostStore: HostStore,
        audioCoordinator: AppAudioSessionCoordinator,
        appearance: AppAppearanceSettings? = nil,
        defaults: UserDefaults = .standard,
        secrets: any SecretStore = KeychainSecretStore(service: CoordinatorSettings.keychainService)
    ) {
        let settings = CoordinatorSettings(defaults: defaults, secrets: secrets)
        let bridge = ConsoleCoordinatorBridge(
            console: console,
            hostStore: hostStore,
            appearance: appearance,
            defaults: defaults)
        let audio = CoordinatorAudioPipeline(audioSession: audioCoordinator)
        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let localTTS = KokoroCoreMLTTSProvider()
        let localPocketTTS = PocketTTSCoreMLProvider()
        let memoryStore = CoordinatorMemoryStore()
        self.init(
            settings: settings,
            bridge: bridge,
            consoleBridge: bridge,
            audio: audio,
            transportRouter: router,
            localTTS: localTTS,
            localPocketTTS: localPocketTTS,
            memoryStore: memoryStore,
            deliverHandOff: { url, message, agentID in
                try await console.deliverHandOff(url, message: message, to: agentID)
            })
    }

    init(
        settings: CoordinatorSettings,
        bridge: any CoordinatorConsoleBridge,
        consoleBridge: ConsoleCoordinatorBridge? = nil,
        audio: any CoordinatorAudioIO,
        transportRouter: CoordinatorTransportRouter,
        localTTS: (any CoordinatorLocalTTSProvider)? = nil,
        localPocketTTS: (any CoordinatorLocalTTSProvider)? = nil,
        memoryStore: CoordinatorMemoryStore? = nil,
        deliverHandOff: (@MainActor (URL, String, ConsoleAgent.ID) async throws -> Void)? = nil,
        handOffDirectory: URL = HandOffRecord.directory,
        gate: CoordinatorSafetyGate? = nil,
        backend: (any CoordinatorBackend)? = nil
    ) {
        let gatedAudio = CoordinatorEnabledAudioGate(wrapped: audio)
        let resolvedMemoryStore = memoryStore ?? CoordinatorMemoryStore(directory: nil, loadExisting: false)
        self.settings = settings
        self.bridge = bridge
        self.consoleBridge = consoleBridge
        self.attentionCount = Self.countAttentionAgents(bridge.agents, bridge: bridge)
        self.audioPipeline = gatedAudio
        self.rawAudioPipeline = audio
        self.transportRouter = transportRouter
        self.localTTS = localTTS
        self.localPocketTTS = localPocketTTS
        self.memoryStore = resolvedMemoryStore
        self.deliverHandOffHandler = deliverHandOff
        self.handOffDirectory = handOffDirectory
        self.proactiveWatcher = CoordinatorProactiveWatcher(bridge: bridge, isForeground: false)
        self.autoDreamEngine = CoordinatorAutoDreamEngine(
            transport: transportRouter,
            memoryStore: resolvedMemoryStore,
            bridge: bridge,
            settings: settings)
        self.store = CoordinatorStore(
            bridge: bridge,
            settings: settings,
            audio: gatedAudio,
            transport: transportRouter,
            localTTS: localTTS,
            memoryStore: memoryStore,
            gate: gate,
            backend: backend)
        consoleBridge?.onPromptDispatched = { [weak self] agentID in
            self?.proactiveWatcher.noteDispatchedPrompt(agentID: agentID)
        }
        store.onVoiceSettled = { [weak self] in
            self?.refreshProactiveAlerts()
        }
        gatedAudio.isDriveModeActive = { [weak self] in
            self?.isDriveModeActive ?? false
        }
        self.memoryWarningObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.localTTS?.unloadFromMemory()
                await self?.localPocketTTS?.unloadFromMemory()
            }
        }
        // Kokoro CoreML loads lazily on Drive Mode entry or first speech request
        // instead of pinning ~150-250 MB and 6 ANE threads at every cold launch.
    }

    /// Hosts eligible for Studio SSH tunnel port forwarding.
    var tunnelCandidateHosts: [Host] {
        bridge.hosts.filter { bridge.offersPortPreview(for: $0.id) }
    }

    /// Connected hosts currently ready for Studio SSH tunnel connections.
    var connectedTunnelHostIDs: Set<Host.ID> {
        Set(tunnelCandidateHosts.map(\.id)).intersection(bridge.connectedHostIDs)
    }

    /// Live Agents on Hosts that support staged file uploads for Send to Desktop Session.
    var handOffTargets: [ConsoleAgent] {
        let saved = bridge.savedAgentIDs
        return bridge.agents.filter { agent in
            !saved.contains(agent.id) && bridge.capabilities(for: agent.hostID).uploads
        }
    }

    /// Hosts eligible to launch a fresh Agent that can receive a Coordinator Hand Off.
    var handOffLaunchHosts: [Host] {
        bridge.hosts.filter { host in
            let caps = bridge.capabilities(for: host.id)
            return caps.uploads && caps.startsAgents
        }
    }

    private static func countAttentionAgents(
        _ agents: [ConsoleAgent],
        bridge: any CoordinatorConsoleBridge
    ) -> Int {
        agents.reduce(into: 0) { count, agent in
            let status = agent.agent.status
            if status == .blocked {
                if !bridge.isLocallyDismissedInActionQueue(agent.id) {
                    count += 1
                }
            } else if status == .error {
                if bridge.isAgentUnread(agent.id), !bridge.isLocallyDismissedInActionQueue(agent.id) {
                    count += 1
                }
            }
        }
    }

    func refreshAttentionCount() {
        let next = Self.countAttentionAgents(bridge.agents, bridge: bridge)
        if attentionCount != next {
            attentionCount = next
        }
    }

    var workingCount: Int {
        bridge.agents.filter { $0.agent.status == .working }.count
    }

    /// Hosts eligible to run a live Host Coordinator session (any Host that can launch Agents).
    var hostSessionCandidateHosts: [Host] {
        bridge.hosts.filter { bridge.capabilities(for: $0.id).startsAgents }
    }

    /// Connected hosts eligible for Host Coordinator sessions.
    var connectedHostSessionHostIDs: Set<Host.ID> {
        Set(hostSessionCandidateHosts.map(\.id)).intersection(bridge.connectedHostIDs)
    }

    /// Workspaces currently known on the selected Host Session Host.
    var hostSessionWorkspaces: [ConsoleWorkspace] {
        guard let hostID = settings.hostSessionHostID else { return [] }
        return bridge.workspacesByHost[hostID] ?? []
    }

    /// Account aliases discovered on the selected Host for the selected Coordinator harness.
    var hostSessionAccountAliases: [AgentAccountAlias] {
        guard let discovery = hostSessionDiscovery else { return [] }
        return discovery.aliases.filter { $0.kind == settings.hostSessionHarness }
    }

    /// The currently linked live Host Coordinator session, if one is running on the selected Host.
    var linkedHostSession: ConsoleAgent? {
        store.linkedHostSession
    }

    /// Short subtitle describing the active Host Session target (e.g. `omp · Dunkin'`).
    var hostSessionStatusBadge: String? {
        guard settings.backendMode == .hostSession, let hostID = settings.hostSessionHostID else {
            return nil
        }
        let alias = settings.hostSessionAccountAlias.trimmingCharacters(in: .whitespacesAndNewlines)
        let label = alias.isEmpty ? settings.hostSessionHarness.displayName : alias
        return "\(label) · \(hostName(for: hostID))"
    }

    var hasActiveConsent: Bool {
        if settings.backendMode == .hostSession {
            return settings.hostSessionHostID != nil
        }
        guard let destination = settings.destinationID else { return false }
        return settings.hasConsent(for: destination)
    }

    func refreshHostSessionDiscovery() async {
        guard let hostID = settings.hostSessionHostID else {
            hostSessionDiscovery = nil
            hostSessionDiscoveryError = nil
            return
        }
        guard bridge.connectedHostIDs.contains(hostID) else {
            hostSessionDiscoveryError = String(localized: "Host is offline.")
            return
        }
        guard !isRefreshingHostSessionDiscovery else { return }
        isRefreshingHostSessionDiscovery = true
        hostSessionDiscoveryError = nil
        defer { isRefreshingHostSessionDiscovery = false }
        do {
            let discovered = try await bridge.discoverAgentLaunchOptions(on: hostID)
            hostSessionDiscovery = discovered
            if !discovered.kinds.isEmpty, !discovered.kinds.contains(settings.hostSessionHarness) {
                if discovered.kinds.contains(.omp) {
                    settings.hostSessionHarness = .omp
                } else if let first = discovered.kinds.first {
                    settings.hostSessionHarness = first
                }
            }
        } catch {
            hostSessionDiscoveryError = (error as? TransportError)?.presentation.message
                ?? String(localized: "Could not detect installed harnesses on this Host.")
        }
    }

    func openHostSession() {
        guard let session = linkedHostSession else { return }
        focusAgent(session.id, surface: nil)
    }

    func startFreshHostSession() async {
        guard let hostID = settings.hostSessionHostID, !isLaunchingHostSession else { return }
        isLaunchingHostSession = true
        hostSessionLaunchError = nil
        defer { isLaunchingHostSession = false }
        settings.hostSessionPinnedPaneID = nil
        store.prepareForFreshHostSession()
        let config = HarnessCoordinatorBackend.launchConfig(from: settings.snapshot, hostID: hostID)
        do {
            let launchedID = try await bridge.launchCoordinatorHostSession(config)
            settings.hostSessionPinnedPaneID = launchedID.paneID
        } catch {
            hostSessionLaunchError = (error as? TransportError)?.presentation.message
                ?? (error as? LocalizedError)?.errorDescription
                ?? String(describing: error)
        }
    }

    func hostName(for hostID: Host.ID) -> String {
        bridge.hosts.first(where: { $0.id == hostID })?.displayName ?? String(localized: "Host")
    }

    func focusAgent(_ id: ConsoleAgent.ID, surface: AgentDetailSurface? = nil) {
        bridge.focusAgent(id, surface: surface)
    }

    /// Priority-sorted sessions for the Car Mode Visual Queue Carousel:
    /// blocked (red) -> error (red) -> working -> idle/done.
    var carouselAgents: [ConsoleAgent] {
        let saved = bridge.savedAgentIDs
        return bridge.agents
            .filter { !saved.contains($0.id) }
            .sorted { lhs, rhs in
                let lp = Self.carouselPriority(for: lhs.agent.status)
                let rp = Self.carouselPriority(for: rhs.agent.status)
                if lp != rp { return lp < rp }
                return (lhs.snapshotOrder ?? Int.max) < (rhs.snapshotOrder ?? Int.max)
            }
    }

    func actionQueueItem(for agentID: ConsoleAgent.ID) -> ActionQueueItem? {
        bridge.actionQueueItems.first(where: { $0.id == agentID })
    }

    func performActionQueueChoice(agentID: ConsoleAgent.ID, choice: ActionQueueChoice) async -> Bool {
        await bridge.performActionQueueChoice(agentID: agentID, choice: choice)
    }

    func enrichActionQueueItem(agentID: ConsoleAgent.ID) async {
        await bridge.enrichActionQueue(agentID: agentID, force: false)
    }

    func lastMessagePreview(for agent: ConsoleAgent) -> (text: String, activityAt: Date?)? {
        bridge.lastMessagePreview(for: agent)
    }

    func hasStagedDraft(for agentID: ConsoleAgent.ID) -> Bool {
        guard let draft = bridge.stagedDraft(for: agentID) else { return false }
        return !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private static func carouselPriority(for status: AgentStatus) -> Int {
        switch status {
        case .blocked: 0
        case .error: 1
        case .working: 2
        case .done: 3
        case .idle: 4
        default: 5
        }
    }

    /// Runs an independent Auto-Dream pass over the current redacted session
    /// transcript and diagnostics. Safe to call automatically when Drive Mode
    /// exits or manually from Coordinator Settings.
    @discardableResult
    func runAutoDream(force: Bool = false) async -> CoordinatorDreamRunSummary? {
        guard settings.isEnabled, (force || isAutoDreamEnabled), !isAutoDreamRunning else { return nil }
        let transcript = store.renderRedactedMarkdown()
        guard !transcript.isEmpty else { return nil }
        let diagnostics = store.autoDreamDiagnostics(memoryStore: memoryStore)
        isAutoDreamRunning = true
        defer { isAutoDreamRunning = false }
        let summary = await autoDreamEngine.run(
            redactedTranscript: transcript,
            diagnostics: diagnostics,
            force: force)
        if let summary {
            lastAutoDreamSummary = summary
            store.resetDreamSessionCounters()
        }
        return summary
    }

    func dismissProactiveCard(_ id: ProactiveCard.ID) {
        proactiveCards.removeAll { $0.id == id }
        unseenProactiveCardIDs.remove(id)
    }

    func clearProactiveCards() {
        proactiveCards.removeAll()
        unseenProactiveCardIDs.removeAll()
    }

    func markProactiveCardsSeen() {
        if !unseenProactiveCardIDs.isEmpty {
            unseenProactiveCardIDs.removeAll()
        }
    }

    // MARK: - Models & Connectivity

    func refreshModels() async {
        guard !isRefreshingModels else { return }
        isRefreshingModels = true
        modelsError = nil
        lastConnectionCheckMessage = nil
        defer { isRefreshingModels = false }
        do {
            let models = try await transportRouter.listModels()
            availableModels = models.sorted { $0.id.localizedCaseInsensitiveCompare($1.id) == .orderedAscending }
            if settings.chatModelID.isEmpty, let first = availableModels.first {
                settings.chatModelID = first.id
            }
            lastConnectionCheckMessage = String(localized: "Found \(availableModels.count) models.")
        } catch let error as CoordinatorControllerError {
            modelsError = error.errorDescription
        } catch let error as StudioAPIError {
            modelsError = error.errorDescription
        } catch {
            modelsError = String(localized: "Could not load models from the Coordinator endpoint.")
        }
    }

    // MARK: - On-Device Kokoro CoreML TTS Lifecycle

    func refreshKokoroStatus() async {
        guard let localTTS else {
            kokoroState = .notDownloaded
            return
        }
        let current = await localTTS.status()
        if case .downloading = kokoroState, kokoroDownloadTask != nil {
            return
        }
        kokoroState = current
    }

    func downloadKokoroModel() {
        guard let localTTS, kokoroDownloadTask == nil else { return }
        let voice = settings.ttsVoice
        kokoroState = .downloading
        kokoroDownloadTask = Task { @MainActor [weak self] in
            defer { self?.kokoroDownloadTask = nil }
            do {
                let bytes = try await localTTS.downloadAndPrepare(voice: voice)
                guard !Task.isCancelled else { return }
                self?.kokoroState = .ready(byteCount: bytes)
            } catch is CancellationError {
                guard let self else { return }
                self.kokoroState = await localTTS.status()
            } catch {
                self?.kokoroState = .failed(
                    String(localized: "Could not download the Kokoro voice model. Check your connection and try again.")
                )
            }
        }
    }

    func cancelKokoroDownload() {
        kokoroDownloadTask?.cancel()
        kokoroDownloadTask = nil
        Task { @MainActor [weak self] in
            await self?.refreshKokoroStatus()
        }
    }

    func removeKokoroModel() async {
        kokoroDownloadTask?.cancel()
        kokoroDownloadTask = nil
        guard let localTTS else {
            kokoroState = .notDownloaded
            return
        }
        do {
            try await localTTS.removeDownloadedModel()
            kokoroState = .notDownloaded
        } catch {
            kokoroState = .failed(String(localized: "Could not remove the downloaded Kokoro model."))
        }
    }

    func previewKokoroVoice() async {
        guard let localTTS, !isPreviewingKokoro else { return }
        isPreviewingKokoro = true
        defer { isPreviewingKokoro = false }
        let snap = settings.snapshot
        let sample = String(localized: "Kevin Coordinator is ready.")
        var wavData: Data?
        if await localTTS.isInstalled() {
            wavData = try? await localTTS.synthesize(
                text: sample, voice: snap.ttsVoice, speed: snap.ttsSpeed)
        }
        await rawAudioPipeline.enqueueSpeechSentence(sample, wavData: wavData)
        await rawAudioPipeline.finishSpeechQueue()
    }

    // MARK: - On-Device PocketTTS CoreML Lifecycle

    func refreshPocketTTSStatus() async {
        guard let localPocketTTS else {
            pocketTTSState = .notDownloaded
            return
        }
        let current = await localPocketTTS.status()
        if case .downloading = pocketTTSState, pocketDownloadTask != nil {
            return
        }
        pocketTTSState = current
    }

    func downloadPocketTTSModel() {
        guard let localPocketTTS, pocketDownloadTask == nil else { return }
        let voice = settings.ttsVoice
        pocketTTSState = .downloading
        pocketDownloadTask = Task { @MainActor [weak self] in
            defer { self?.pocketDownloadTask = nil }
            do {
                let bytes = try await localPocketTTS.downloadAndPrepare(voice: voice)
                guard !Task.isCancelled else { return }
                self?.pocketTTSState = .ready(byteCount: bytes)
            } catch is CancellationError {
                guard let self else { return }
                self.pocketTTSState = await localPocketTTS.status()
            } catch {
                self?.pocketTTSState = .failed(
                    String(localized: "PocketTTS failed: \(error.localizedDescription)")
                )
            }
        }
    }

    func cancelPocketTTSDownload() {
        pocketDownloadTask?.cancel()
        pocketDownloadTask = nil
        Task { @MainActor [weak self] in
            await self?.refreshPocketTTSStatus()
        }
    }

    func removePocketTTSModel() async {
        pocketDownloadTask?.cancel()
        pocketDownloadTask = nil
        guard let localPocketTTS else {
            pocketTTSState = .notDownloaded
            return
        }
        do {
            try await localPocketTTS.removeDownloadedModel()
            pocketTTSState = .notDownloaded
        } catch {
            pocketTTSState = .failed(String(localized: "Could not remove the downloaded PocketTTS model."))
        }
    }

    // MARK: - Proactive Foreground Alerts

    func setAppForeground(_ foreground: Bool) {
        isAppForeground = foreground
        updateProactiveForegroundState()
        if foreground {
            refreshProactiveAlerts()
        }
    }

    func refreshProactiveAlerts() {
        refreshAttentionCount()
        let userTurnBusy =
            store.voiceState == .transcribing
            || store.voiceState == .thinking
            || store.voiceState == .executingTools
            || store.voiceState == .speaking
            || store.pendingAction != nil
            || !store.liveCaption.isEmpty
        proactiveWatcher.setActiveUserTurn(userTurnBusy)
        let alerts = proactiveWatcher.refresh()
        for alert in alerts {
            let card = ProactiveCard(alert: alert)
            proactiveCards.insert(card, at: 0)
            if !isCoordinatorPresented {
                unseenProactiveCardIDs.insert(card.id)
            }
        }
        if proactiveCards.count > 20 {
            proactiveCards.removeLast(proactiveCards.count - 20)
            unseenProactiveCardIDs.formIntersection(Set(proactiveCards.map(\.id)))
        }
        let canSpeakNow = !userTurnBusy && (store.voiceState == .idle || store.voiceState == .listening)
        guard canSpeakNow else { return }
        let reportBacks = isReportBackSpeechAllowed ? proactiveWatcher.takeReportBacks() : []
        let reportedIDs = Set(reportBacks.map(\.agentID))
        var spokenAlerts = reportBacks
        if isDriveModeSpeechAllowed {
            spokenAlerts += alerts.filter { !reportedIDs.contains($0.agentID) }
        }
        guard !spokenAlerts.isEmpty else { return }
        speakProactively(spokenAlerts.prefix(2).map(\.spokenText).joined(separator: " "))
    }

    private var isDriveModeSpeechAllowed: Bool {
        isAppForeground && settings.isEnabled && isDriveModeActive && settings.proactiveAlertsInDriveMode
    }

    private var isReportBackSpeechAllowed: Bool {
        isAppForeground && settings.isEnabled && isDriveModeActive
            && (store.isHandsFreeActive || store.isVoiceRepliesEnabled)
    }

    private func speakProactively(_ spoken: String) {
        proactiveSpeechTask?.cancel()
        proactiveSpeechTask = Task { @MainActor [weak self] in
            guard let self,
                !Task.isCancelled,
                self.isDriveModeSpeechAllowed || self.isReportBackSpeechAllowed,
                self.store.pendingAction == nil
            else { return }
            self.audioPipeline.playEarcon(.proactiveChime)
            var wavData: Data?
            let snap = self.settings.snapshot
            if snap.ttsMode == .onDeviceKokoro, let localTTS = self.localTTS,
                await localTTS.isInstalled()
            {
                wavData = try? await localTTS.synthesize(
                    text: spoken, voice: snap.ttsVoice, speed: snap.ttsSpeed)
            } else if snap.ttsMode == .onDevicePocketTTS, let localPocketTTS = self.localPocketTTS,
                await localPocketTTS.isInstalled()
            {
                wavData = try? await localPocketTTS.synthesize(
                    text: spoken, voice: snap.ttsVoice, speed: snap.ttsSpeed)
            }
            guard !Task.isCancelled else { return }
            await self.audioPipeline.enqueueSpeechSentence(spoken, wavData: wavData)
            guard !Task.isCancelled else { return }
            await self.audioPipeline.finishSpeechQueue()
        }
    }

    private func updateProactiveForegroundState() {
        let active = isAppForeground && settings.isEnabled && (isDriveModeActive || isCoordinatorPresented)
        proactiveWatcher.setForeground(active)
    }

    // MARK: - Send to Desktop Session (Redacted Hand Off)

    func writeRedactedHandOffRecord() throws -> URL {
        let markdown = store.renderRedactedMarkdown().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !markdown.isEmpty else {
            throw CoordinatorControllerError.handOffEmpty
        }
        let filename = HandOffRecord.filename(for: "coordinator")
        return try HandOffRecord.write(markdown, named: filename, in: handOffDirectory)
    }

    func handOffConversation(to agentID: ConsoleAgent.ID) async throws {
        guard handOffTargets.contains(where: { $0.id == agentID }) else {
            throw CoordinatorControllerError.handOffTargetUnsupported
        }
        let recordURL = try writeRedactedHandOffRecord()
        try await deliverHandOff(recordURL: recordURL, to: agentID)
    }

    func handOffConversation(recordURL: URL, toStarted agentID: ConsoleAgent.ID) async throws {
        guard bridge.capabilities(for: agentID.hostID).uploads else {
            throw CoordinatorControllerError.handOffTargetUnsupported
        }
        try await deliverHandOff(recordURL: recordURL, to: agentID)
    }

    private func deliverHandOff(recordURL: URL, to agentID: ConsoleAgent.ID) async throws {
        guard let deliverHandOffHandler else {
            throw CoordinatorControllerError.handOffTargetUnsupported
        }
        try await deliverHandOffHandler(recordURL, CoordinatorDriveModePolicy.handOffMessage, agentID)
    }

    // MARK: - Lifecycle & Network Path Hooks

    func handleNetworkPathDidChange() async {
        await transportRouter.handleNetworkPathDidChange()
    }

    func teardownTransport() async {
        proactiveSpeechTask?.cancel()
        proactiveSpeechTask = nil
        await transportRouter.teardown()
    }

    func driveModeDidAppear() {
        guard settings.isEnabled else { return }
        isDriveModeActive = true
        refreshProactiveAlerts()
    }

    func driveModeDidDisappear() async {
        proactiveSpeechTask?.cancel()
        proactiveSpeechTask = nil
        isDriveModeActive = false
        await store.cancelPendingAction()
        if !isCoordinatorPresented {
            await store.viewDidDisappear()
        } else {
            await store.stopHandsFreeAndSilence()
        }
        if isAutoDreamEnabled, store.voiceTurnsInSession >= CoordinatorAutoDreamEngine.minimumUserTurns {
            Task { @MainActor [weak self] in
                _ = await self?.runAutoDream(force: false)
            }
        }
    }

    func didEnterBackground() async {
        proactiveSpeechTask?.cancel()
        proactiveSpeechTask = nil
        isAppForeground = false
        isDriveModeActive = false
        isDriveModeRequested = false
        proactiveWatcher.setForeground(false)
        await store.didEnterBackground()
        await transportRouter.teardown()
        await localTTS?.unloadFromMemory()
        await localPocketTTS?.unloadFromMemory()
    }

    func coordinatorDidDisappear() async {
        isCoordinatorPresented = false
        if !isDriveModeActive {
            proactiveSpeechTask?.cancel()
            proactiveSpeechTask = nil
            await store.viewDidDisappear()
            // Keep Kokoro CoreML warm in RAM across tab switches so returning
            // to Kev or Drive Mode has zero model cold-reload latency; memory
            // is still freed on app backgrounding or disabling Coordinator.
        }
    }

    func settingsEnabledDidChange() async {
        if settings.isEnabled {
            updateProactiveForegroundState()
            refreshProactiveAlerts()
        } else {
            proactiveSpeechTask?.cancel()
            proactiveSpeechTask = nil
            isDriveModeActive = false
            isDriveModeRequested = false
            proactiveWatcher.setForeground(false)
            await store.didEnterBackground()
            await transportRouter.teardown()
            await localTTS?.unloadFromMemory()
            await localPocketTTS?.unloadFromMemory()
        }
    }

    // MARK: - View-Bound Safety & Settings Actions

    /// Resolves a tapped disambiguation candidate by identity and forwards its
    /// 1-based slot to `CoordinatorStore`, making 0-based/1-based off-by-one
    /// mistakes impossible in views.
    func selectDisambiguationCandidate(_ candidate: CoordinatorDisambiguationCandidate) async {
        guard case .disambiguation(_, let candidates, _, _, _) = store.pendingAction,
            let zeroBasedOffset = candidates.firstIndex(where: { $0.agentID == candidate.agentID })
        else { return }
        await store.selectCandidate(zeroBasedOffset + 1)
    }

    func setEnabled(_ enabled: Bool) async {
        guard settings.isEnabled != enabled else { return }
        settings.isEnabled = enabled
        await settingsEnabledDidChange()
    }

    func setEndpointMode(_ mode: CoordinatorEndpointMode) async {
        guard settings.endpointMode != mode else { return }
        settings.endpointMode = mode
        await teardownTransport()
    }

    func setTunnelHostID(_ hostID: Host.ID?) async {
        guard settings.tunnelHostID != hostID else { return }
        settings.tunnelHostID = hostID
        await teardownTransport()
    }

    func setTunnelRemoteHost(_ rawHost: String) async {
        let previous = settings.tunnelRemoteHost
        settings.tunnelRemoteHost = rawHost
        if settings.tunnelRemoteHost != previous {
            await teardownTransport()
        }
    }

    func setTunnelRemotePort(_ port: UInt16) async {
        let clamped = CoordinatorSettings.clampPort(Int(port))
        guard settings.tunnelRemotePort != clamped else { return }
        settings.tunnelRemotePort = clamped
        await teardownTransport()
    }

    func setDirectBaseURL(_ rawURL: String) async {
        let previous = settings.directBaseURL
        settings.directBaseURL = rawURL
        if settings.directBaseURL != previous {
            await teardownTransport()
        }
    }

    func revokeConsent(for destinationID: String) async {
        settings.revokeConsent(for: destinationID)
        await teardownTransport()
    }

    func removeAPIKey(for destinationID: String) async throws {
        try settings.removeAPIKey(for: destinationID)
        await teardownTransport()
    }
}
