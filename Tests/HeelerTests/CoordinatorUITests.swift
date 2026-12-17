import Foundation
import SwiftUI
import Testing
@testable import Heeler

@MainActor
private final class UIFakeBridge: CoordinatorConsoleBridge {
    var hosts: [Host] = []
    var connectedHostIDs: Set<Host.ID> = []
    var agents: [ConsoleAgent] = []
    var savedAgentIDs: Set<ConsoleAgent.ID> = []
    var workspacesByHost: [Host.ID: [ConsoleWorkspace]] = [:]
    var actionQueueItems: [ActionQueueItem] = []
    var capabilitiesByHost: [Host.ID: HostCapabilities] = [:]
    var portPreviewHostIDs: Set<Host.ID> = []
    var focusedAgents: [(ConsoleAgent.ID, AgentDetailSurface?)] = []

    func capabilities(for hostID: Host.ID) -> HostCapabilities {
        capabilitiesByHost[hostID] ?? HostCapabilities(serverKind: .herdrTUI)
    }

    func offersPortPreview(for hostID: Host.ID) -> Bool {
        portPreviewHostIDs.contains(hostID)
    }

    func portPreviewLink(for hostID: Host.ID) -> PortPreviewLink? {
        nil
    }

    func refreshActionQueue() {}
    func enrichActionQueue(agentID: ConsoleAgent.ID, force: Bool) async {}
    func isActionQueueHostReady(for hostID: Host.ID) -> Bool { connectedHostIDs.contains(hostID) }
    func canAnswerInline(agent: ConsoleAgent) -> Bool { true }
    func performActionQueueChoice(agentID: ConsoleAgent.ID, choice: ActionQueueChoice) async -> Bool { true }
    func isLocallyDismissedInActionQueue(_ agentID: ConsoleAgent.ID) -> Bool { false }
    func recentChatTail(for agentID: ConsoleAgent.ID, maxEntries: Int, maxBytes: Int) -> [CoordinatorTranscriptSnippet]? { nil }
    func readAgentScreen(for agent: ConsoleAgent) async throws -> ANSIScreen { ANSIScreen(rows: []) }
    func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome { .sent(agentID) }

    func launchAgentSession(
        on hostID: Host.ID,
        workspace: ConsoleWorkspace,
        kind: SupportedAgentKind,
        suppressAutoTrust: Bool
    ) async throws -> ConsoleAgent.ID {
        ConsoleAgent.ID(hostID: hostID, paneID: "launched")
    }

    func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome { .stopped }

    func focusAgent(_ agentID: ConsoleAgent.ID, surface: AgentDetailSurface?) {
        focusedAgents.append((agentID, surface))
    }
}

@MainActor
private final class UIFakeAudio: CoordinatorAudioIO {
    var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
    var isListening = false
    var isSpeaking = false
    var enqueuedSentences: [String] = []
    var earcons: [CoordinatorEarconKind] = []
    var teardownCalls = 0
    var cancelCalls = 0

    func requestPermission() async -> Bool { true }
    func startListening(settings: CoordinatorSettingsSnapshot) async throws { isListening = true }
    func stopListening() async { isListening = false }

    func enqueueSpeechSentence(_ text: String, wavData: Data?) async {
        enqueuedSentences.append(text)
    }

    func finishSpeechQueue() async {}

    func playEarcon(_ kind: CoordinatorEarconKind) {
        earcons.append(kind)
    }

    func cancelAllAudio() async {
        cancelCalls += 1
        isListening = false
        isSpeaking = false
    }

    func teardownForBackground() async {
        teardownCalls += 1
        isListening = false
        isSpeaking = false
    }
}

private actor UIFakeTransport: StudioTransport {
    let models: [StudioModelInfo]
    private(set) var listModelsCalls = 0
    private(set) var cancelCalls = 0

    init(models: [StudioModelInfo] = [StudioModelInfo(id: "DeepSeek-V4.1-Flash")]) {
        self.models = models
    }

    func listModels() async throws -> [StudioModelInfo] {
        listModelsCalls += 1
        return models
    }

    func streamChat(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool,
        onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
    ) async throws {
        await onEvent(.textDelta("All clear."))
        await onEvent(.finished(finishReason: "stop"))
    }

    func transcribeAudio(wavData: Data, model: String, prompt: String?) async throws -> String { "hello" }
    func synthesizeSpeech(text: String, model: String, voice: String, speed: Double) async throws -> Data { Data() }
    func cancelInFlightRequests() async { cancelCalls += 1 }
}

@MainActor
private final class UIFakeBackend: CoordinatorBackend {
    var replyText: String

    init(replyText: String = "Status looks good.") {
        self.replyText = replyText
    }

    func resetConversation() {}

    func runTurn(
        userText: String,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        onSentence(replyText)
        return .completed(assistantText: replyText)
    }

    func cancelCurrentTurn() async {}
}

@MainActor
private func makeTestHost(name: String, id: Host.ID = UUID()) -> Host {
    Host(
        id: id,
        name: name,
        address: "\(name.lowercased()).local",
        username: "dev")
}

@MainActor
private func makeTestAgent(host: Host, paneID: String, title: String, status: AgentStatus = .idle) -> ConsoleAgent {
    ConsoleAgent(
        hostID: host.id,
        hostName: host.displayName,
        agent: Agent(
            terminalID: "term-\(paneID)",
            kind: "claude",
            title: title,
            status: status,
            workspaceID: "ws-1",
            tabID: "tab-\(paneID)",
            paneID: paneID,
            cwd: "/tmp/repo",
            revision: 1),
        workspaceLabel: "repo",
        repositoryCheckout: nil)
}

@MainActor
private func makeIsolatedSettings() -> (CoordinatorSettings, UserDefaults, String) {
    let suite = "coordinator-ui-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
    return (settings, defaults, suite)
}

@Suite("Coordinator UI & Controller")
@MainActor
struct CoordinatorUITests {
    @Test func tunnelCandidateHostsFiltersStrictlyByOffersPortPreview() {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let hostA = makeTestHost(name: "Studio1")
        let hostB = makeTestHost(name: "NoForward")
        bridge.hosts = [hostA, hostB]
        bridge.portPreviewHostIDs = [hostA.id]
        bridge.connectedHostIDs = [hostA.id, hostB.id]

        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: router)

        #expect(controller.tunnelCandidateHosts.map(\.id) == [hostA.id])
        #expect(controller.connectedTunnelHostIDs == [hostA.id])
    }

    @Test func handOffTargetsFiltersByUploadsCapabilityAndExcludesSavedChats() {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let uploadHost = makeTestHost(name: "MacStudio")
        let noUploadHost = makeTestHost(name: "ReadOnlyBox")
        bridge.hosts = [uploadHost, noUploadHost]
        bridge.capabilitiesByHost[uploadHost.id] = HostCapabilities(serverKind: .herdrTUI)
        bridge.capabilitiesByHost[noUploadHost.id] = HostCapabilities(
            startsAgents: true,
            startsTerminals: true,
            renameAgent: false,
            renamesWorkspaces: false,
            worktrees: false,
            uploads: false,
            composerSend: true,
            chat: true,
            tabNames: false,
            closeTab: false,
            syncLayoutFromPlugin: false)

        let liveUpload = makeTestAgent(host: uploadHost, paneID: "p1", title: "Live")
        let savedUpload = makeTestAgent(host: uploadHost, paneID: "p2", title: "Saved")
        let liveNoUpload = makeTestAgent(host: noUploadHost, paneID: "p3", title: "NoUpload")
        bridge.agents = [liveUpload, savedUpload, liveNoUpload]
        bridge.savedAgentIDs = [savedUpload.id]

        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: router)

        #expect(controller.handOffTargets.map(\.id) == [liveUpload.id])
        #expect(controller.handOffLaunchHosts.map(\.id) == [uploadHost.id])
    }

    @Test func handOffWritesRedactedRecordAndStagesIntoUploadCapableAgentWithoutSending() async throws {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let host = makeTestHost(name: "DevMac")
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        let agent = makeTestAgent(host: host, paneID: "p1", title: "Kevin")
        bridge.agents = [agent]

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoordinatorHandOffTest-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        var delivered: [(URL, String, ConsoleAgent.ID)] = []
        let backend = UIFakeBackend(
            replyText: "Checked <untrusted_abc>sk-123456789012345678901234 secret block</untrusted_abc> and ready.")
        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: router,
            deliverHandOff: { url, message, targetID in
                delivered.append((url, message, targetID))
            },
            handOffDirectory: tempDir,
            backend: backend)

        // Empty conversation fails closed.
        await #expect(throws: CoordinatorControllerError.handOffEmpty) {
            try await controller.handOffConversation(to: agent.id)
        }

        await controller.store.sendUserText("Summarize the failing build")
        try await controller.handOffConversation(to: agent.id)

        #expect(delivered.count == 1)
        let (recordURL, message, targetID) = try #require(delivered.first)
        #expect(targetID == agent.id)
        #expect(recordURL.lastPathComponent == "handoff-coordinator.md")
        #expect(message == CoordinatorDriveModePolicy.handOffMessage)

        let written = try String(contentsOf: recordURL, encoding: .utf8)
        #expect(written.contains("Summarize the failing build"))
        #expect(!written.contains("sk-123456789012345678901234"))
        #expect(!written.contains("secret block"))
        #expect(written.contains(CoordinatorSafetyGate.redactedUntrustedOutput))
    }

    @Test func transportRouterFailsClosedWithoutConsentAndSucceedsWithDirectHTTPSConsent() async throws {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let fakeTransport = UIFakeTransport(models: [
            StudioModelInfo(id: "z-model"),
            StudioModelInfo(id: "a-model"),
        ])
        let router = CoordinatorTransportRouter(
            settings: settings,
            bridge: bridge,
            clientFactory: { _, _ in fakeTransport })
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: router)

        settings.isEnabled = true
        settings.endpointMode = .directHTTPS
        settings.directBaseURL = "https://models.example.com/v1"
        let destination = try #require(settings.destinationID)
        try settings.setAPIKey("sk-test-token-value-1234567890", for: destination)

        // Without consent, refreshModels fails closed without calling transport.
        await controller.refreshModels()
        #expect(controller.availableModels.isEmpty)
        #expect(controller.modelsError != nil)
        #expect(await fakeTransport.listModelsCalls == 0)

        // With consent, models load sorted and auto-select chatModelID when empty.
        settings.recordConsent(for: destination)
        await controller.refreshModels()
        #expect(controller.modelsError == nil)
        #expect(controller.availableModels.map(\.id) == ["a-model", "z-model"])
        #expect(settings.chatModelID == "a-model")
        #expect(await fakeTransport.listModelsCalls == 1)
    }

    @Test func driveModeIdleTimerAndLaunchEntryPoliciesAreStrict() {
        #expect(CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: true, scenePhase: .active))
        #expect(!CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: true, scenePhase: .inactive))
        #expect(!CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: true, scenePhase: .background))
        #expect(!CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: false, scenePhase: .active))

        #expect(!CoordinatorDriveModePolicy.shouldShowLaunchEntry(isEnabled: false))
        #expect(CoordinatorDriveModePolicy.shouldShowLaunchEntry(isEnabled: true))

        // No 6th bottom tab added to ConsoleTab's iPhone bar.
        let compactTabs = ConsoleTab.shown(
            ConsoleTabVisibility(isGitHubEnabled: true, isUsageEnabled: true, isSwarmsShown: true))
        #expect(compactTabs.count <= 5)
    }

    @Test func proactiveAlertsSpeakOnlyInForegroundDriveModeAndBackgroundTearsDown() async {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let host = makeTestHost(name: "Studio1")
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .working)]

        let audio = UIFakeAudio()
        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: audio,
            transportRouter: router)

        settings.isEnabled = true
        settings.proactiveAlertsInDriveMode = true
        controller.setAppForeground(true)
        controller.isDriveModeActive = true

        // First refresh establishes baseline without alerting.
        controller.refreshProactiveAlerts()
        #expect(controller.proactiveCards.isEmpty)

        // Transition to blocked triggers proactive card + Drive Mode chime & speech.
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .blocked)]
        controller.refreshProactiveAlerts()
        try? await Task.sleep(for: .milliseconds(30))

        #expect(controller.proactiveCards.count == 1)
        #expect(audio.earcons.contains(.proactiveChime))
        #expect(audio.enqueuedSentences.count == 1)

        // Backgrounding unconditionally exits Drive Mode and tears down audio.
        await controller.didEnterBackground()
        #expect(!controller.isDriveModeActive)
        #expect(audio.teardownCalls >= 1)
    }
}
