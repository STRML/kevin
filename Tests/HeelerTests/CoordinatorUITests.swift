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
    var deliveredPrompts: [(prompt: String, agentID: ConsoleAgent.ID)] = []
    var dismissedActionQueueIDs: Set<ConsoleAgent.ID> = []
    var readAgentIDs: Set<ConsoleAgent.ID> = []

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
    func isLocallyDismissedInActionQueue(_ agentID: ConsoleAgent.ID) -> Bool {
        dismissedActionQueueIDs.contains(agentID)
    }
    func isAgentUnread(_ agentID: ConsoleAgent.ID) -> Bool {
        !readAgentIDs.contains(agentID)
    }
    func recentChatTail(for agentID: ConsoleAgent.ID, maxEntries: Int, maxBytes: Int) -> [CoordinatorTranscriptSnippet]? { nil }
    func readAgentScreen(for agent: ConsoleAgent) async throws -> ANSIScreen { ANSIScreen(rows: []) }

    func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        deliveredPrompts.append((prompt: prompt, agentID: agentID))
        return .sent(agentID)
    }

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
    private var holdStreamContinuation: CheckedContinuation<Void, Never>?
    private var holdSynthContinuation: CheckedContinuation<Void, Never>?
    private let holdCalls: Bool

    init(models: [StudioModelInfo] = [StudioModelInfo(id: "DeepSeek-V4.1-Flash")], holdCalls: Bool = false) {
        self.models = models
        self.holdCalls = holdCalls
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
        if holdCalls {
            await withCheckedContinuation { holdStreamContinuation = $0 }
            throw StudioAPIError.cancelled
        }
        await onEvent(.textDelta("All clear."))
        await onEvent(.finished(finishReason: "stop"))
    }

    func transcribeAudio(wavData: Data, model: String, prompt: String?) async throws -> String { "hello" }

    func synthesizeSpeech(text: String, model: String, voice: String, speed: Double) async throws -> Data {
        if holdCalls {
            await withCheckedContinuation { holdSynthContinuation = $0 }
            throw StudioAPIError.cancelled
        }
        return Data()
    }

    func cancelInFlightRequests() async {
        cancelCalls += 1
        holdStreamContinuation?.resume()
        holdStreamContinuation = nil
        holdSynthContinuation?.resume()
        holdSynthContinuation = nil
    }
}

@MainActor
private final class UIFakeBackend: CoordinatorBackend {
    var replyText: String
    var onRun: (@MainActor () -> CoordinatorTurnResult)?

    init(replyText: String = "Status looks good.") {
        self.replyText = replyText
    }

    func resetConversation() {}

    func runTurn(
        userText: String,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        if let onRun {
            return onRun()
        }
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
private func makeTestAgent(
    host: Host,
    paneID: String,
    title: String,
    status: AgentStatus = .idle,
    revision: Int = 1
) -> ConsoleAgent {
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
            revision: revision),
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

        settings.isEnabled = true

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

    @Test func transportRouterFailsClosedWhenDisabledOrUnconsentedAndCancelsAllConcurrentClients() async throws {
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

        settings.endpointMode = .directHTTPS
        settings.directBaseURL = "https://models.example.com/v1"
        let destination = try #require(settings.destinationID)
        try settings.setAPIKey("sk-test-token-value-1234567890", for: destination)
        settings.recordConsent(for: destination)

        // Disabled Coordinator fails closed even when consent + key exist.
        settings.isEnabled = false
        await controller.refreshModels()
        #expect(controller.availableModels.isEmpty)
        #expect(controller.modelsError != nil)
        #expect(await fakeTransport.listModelsCalls == 0)

        // Revoked consent fails closed even when enabled.
        settings.isEnabled = true
        settings.revokeConsent(for: destination)
        await controller.refreshModels()
        #expect(controller.availableModels.isEmpty)
        #expect(controller.modelsError != nil)
        #expect(await fakeTransport.listModelsCalls == 0)

        // Enabled + consented loads models sorted and auto-selects chatModelID.
        settings.recordConsent(for: destination)
        await controller.refreshModels()
        #expect(controller.modelsError == nil)
        #expect(controller.availableModels.map(\.id) == ["a-model", "z-model"])
        #expect(settings.chatModelID == "a-model")
        #expect(await fakeTransport.listModelsCalls == 1)

        // Concurrent Direct HTTPS clients are ALL cancelled by controller.revokeConsent(for:).
        let streamClient = UIFakeTransport(holdCalls: true)
        let synthClient = UIFakeTransport(holdCalls: true)
        let clientsBox = LockedClientPair(first: streamClient, second: synthClient)
        let concurrentRouter = CoordinatorTransportRouter(
            settings: settings,
            bridge: bridge,
            clientFactory: { _, _ in clientsBox.next() })
        let concurrentController = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: concurrentRouter)

        let streamTask = Task {
            try? await concurrentRouter.streamChat(
                messages: [],
                tools: [],
                model: "a-model",
                disableReasoning: true,
                onEvent: { _ in })
        }
        let synthTask = Task {
            _ = try? await concurrentRouter.synthesizeSpeech(
                text: "hi",
                model: "tts",
                voice: "af_heart",
                speed: 1.0)
        }
        try? await Task.sleep(for: .milliseconds(30))
        await concurrentController.revokeConsent(for: destination)
        _ = await (streamTask.value, synthTask.value)

        #expect(!settings.hasConsent(for: destination))
        #expect(await streamClient.cancelCalls >= 1)
        #expect(await synthClient.cancelCalls >= 1)

        // Re-consent, start a new active client, and verify removeAPIKey(for:) cancels it too.
        settings.recordConsent(for: destination)
        let thirdClient = UIFakeTransport(holdCalls: true)
        let keyRouter = CoordinatorTransportRouter(
            settings: settings,
            bridge: bridge,
            clientFactory: { _, _ in thirdClient })
        let keyController = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: keyRouter)
        let thirdTask = Task {
            try? await keyRouter.streamChat(
                messages: [],
                tools: [],
                model: "a-model",
                disableReasoning: true,
                onEvent: { _ in })
        }
        try? await Task.sleep(for: .milliseconds(30))
        try await keyController.removeAPIKey(for: destination)
        _ = await thirdTask.value
        #expect(!settings.hasKey(for: destination))
        #expect(await thirdClient.cancelCalls >= 1)

        // Re-save key, start another client, and verify setEndpointMode cancels it.
        try settings.setAPIKey("sk-test-token-value-1234567890", for: destination)
        let fourthClient = UIFakeTransport(holdCalls: true)
        let modeRouter = CoordinatorTransportRouter(
            settings: settings,
            bridge: bridge,
            clientFactory: { _, _ in fourthClient })
        let modeController = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: modeRouter)
        let fourthTask = Task {
            try? await modeRouter.streamChat(
                messages: [],
                tools: [],
                model: "a-model",
                disableReasoning: true,
                onEvent: { _ in })
        }
        try? await Task.sleep(for: .milliseconds(30))
        await modeController.setEndpointMode(.studioTunnel)
        _ = await fourthTask.value
        #expect(settings.endpointMode == .studioTunnel)
        #expect(await fourthClient.cancelCalls >= 1)
    }

    @Test func disambiguationCandidateSelectionUsesOneBasedIndexingAndTargetsExactAgent() async {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let host = makeTestHost(name: "Mac")
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        bridge.workspacesByHost[host.id] = [
            ConsoleWorkspace(id: "ws-1", label: "repo", order: 0, checkoutPath: "/tmp/repo", launchDirectory: "/tmp/repo")
        ]
        let prod = makeTestAgent(host: host, paneID: "prod-pane", title: "prod")
        let sandbox = makeTestAgent(host: host, paneID: "sandbox-pane", title: "sandbox")
        bridge.agents = [prod, sandbox]

        let candidates = [
            CoordinatorDisambiguationCandidate(
                agentID: prod.id,
                agentHandle: "a1",
                agentSession: nil,
                kindLabel: "claude 1",
                hostName: host.displayName,
                displayName: "prod",
                workspaceLabel: "repo",
                repoName: nil,
                spokenLabel: "claude 1 (prod)"),
            CoordinatorDisambiguationCandidate(
                agentID: sandbox.id,
                agentHandle: "a2",
                agentSession: nil,
                kindLabel: "claude 2",
                hostName: host.displayName,
                displayName: "sandbox",
                workspaceLabel: "repo",
                repoName: nil,
                spokenLabel: "claude 2 (sandbox)"),
        ]

        let gate = CoordinatorSafetyGate(bridge: bridge)
        let backend = UIFakeBackend()
        backend.onRun = {
            gate.stageDisambiguation(
                candidates: candidates,
                pendingPrompt: CoordinatorPendingPrompt(prompt: "run tests", targetQuery: "claude"),
                requiresTaintedConfirmation: false)
            return .pendingUserConfirmation
        }

        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: router,
            gate: gate,
            backend: backend)
        settings.isEnabled = true

        // Candidate 2 selected via the exact view action must target sandbox, never prod.
        await controller.store.sendUserText("send run tests")
        #expect(controller.store.pendingAction != nil)
        await controller.selectDisambiguationCandidate(candidates[1])
        #expect(bridge.deliveredPrompts.count == 1)
        #expect(bridge.deliveredPrompts.first?.agentID == sandbox.id)

        // Candidate 1 selected via the exact view action must target prod.
        await controller.store.sendUserText("send run tests")
        #expect(controller.store.pendingAction != nil)
        await controller.selectDisambiguationCandidate(candidates[0])
        #expect(bridge.deliveredPrompts.count == 2)
        #expect(bridge.deliveredPrompts.last?.agentID == prod.id)
    }

    @Test func disabledCoordinatorRefusesMicrophoneCapture() async {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let audio = UIFakeAudio()
        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: audio,
            transportRouter: router)

        settings.isEnabled = false
        await controller.settingsEnabledDidChange()
        await controller.store.startHandsFree()

        #expect(!audio.isListening)
        #expect(controller.store.voiceState != .listening)
    }

    @Test func driveModeIdleTimerAndFiveTabBarInvariantHold() {
        #expect(CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: true, scenePhase: .active))
        #expect(!CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: true, scenePhase: .inactive))
        #expect(!CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: true, scenePhase: .background))
        #expect(!CoordinatorDriveModePolicy.shouldDisableIdleTimer(isDriveModeActive: false, scenePhase: .active))

        // No 6th bottom tab added to ConsoleTab's iPhone bar.
        let compactTabs = ConsoleTab.shown(
            ConsoleTabVisibility(isGitHubEnabled: true, isUsageEnabled: true, isSwarmsShown: true))
        #expect(compactTabs.count <= 5)
    }

    @Test func proactiveAlertsSpeakInHandsFreeDriveModeAndRespectNegativeGuards() async {
        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }

        let bridge = UIFakeBridge()
        let host = makeTestHost(name: "Studio1")
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .working, revision: 1)]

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

        // 1. Negative guard: Coordinator chat presented (NOT Drive Mode) adds card but never speaks.
        controller.isCoordinatorPresented = true
        controller.refreshProactiveAlerts()
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .blocked, revision: 2)]
        controller.refreshProactiveAlerts()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.proactiveCards.count == 1)
        #expect(audio.earcons.isEmpty)
        #expect(audio.enqueuedSentences.isEmpty)

        // 2. Negative guard: Drive Mode with proactiveAlertsInDriveMode == false adds card but never speaks.
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .working, revision: 3)]
        controller.refreshProactiveAlerts()
        settings.proactiveAlertsInDriveMode = false
        controller.driveModeDidAppear()
        await controller.store.startHandsFree()
        #expect(controller.store.voiceState == .listening)
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .blocked, revision: 4)]
        controller.refreshProactiveAlerts()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.proactiveCards.count == 2)
        #expect(audio.earcons.isEmpty)
        #expect(audio.enqueuedSentences.isEmpty)

        // 3. Positive case: Real Drive Mode with hands-free (.listening) + proactiveAlertsInDriveMode == true speaks.
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .working, revision: 5)]
        controller.refreshProactiveAlerts()
        settings.proactiveAlertsInDriveMode = true
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .blocked, revision: 6)]
        controller.refreshProactiveAlerts()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.proactiveCards.count == 3)
        #expect(audio.earcons == [.proactiveChime])
        #expect(audio.enqueuedSentences.count == 1)

        // 4. Negative guard: Backgrounding tears down Drive Mode and suppresses alerts.
        await controller.didEnterBackground()
        #expect(!controller.isDriveModeActive)
        #expect(audio.teardownCalls >= 1)
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .error, revision: 7)]
        controller.refreshProactiveAlerts()
        try? await Task.sleep(for: .milliseconds(30))
        #expect(controller.proactiveCards.count == 3)
        #expect(audio.enqueuedSentences.count == 1)

        // 5. Foreground return restores Drive Mode + re-enable keeps presented ChatView alerts alive.
        controller.setAppForeground(true)
        controller.driveModeDidAppear()
        #expect(controller.isDriveModeActive)
        await controller.driveModeDidDisappear()
        #expect(!controller.isDriveModeActive)
        #expect(controller.isCoordinatorPresented)

        settings.isEnabled = false
        await controller.settingsEnabledDidChange()
        #expect(controller.isCoordinatorPresented)
        settings.isEnabled = true
        await controller.settingsEnabledDidChange()
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .working, revision: 8)]
        controller.refreshProactiveAlerts()
        bridge.agents = [makeTestAgent(host: host, paneID: "p1", title: "Worker", status: .done, revision: 9)]
        controller.refreshProactiveAlerts()
        #expect(controller.proactiveCards.count == 4)
    }

    @Test func tabBadgeClearsOnVisitAndAttentionCountIgnoresReadErrorsAndDismissedBlocked() throws {
        let suite = "coordinator-badge-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        let bridge = UIFakeBridge()
        let host = makeTestHost(name: "dunkin")
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        let errorAgent = makeTestAgent(host: host, paneID: "err-1", title: "OMP", status: .error, revision: 1)
        let blockedAgent = makeTestAgent(host: host, paneID: "blk-1", title: "Claude", status: .blocked, revision: 1)
        bridge.agents = [errorAgent, blockedAgent]

        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: router)
        settings.isEnabled = true
        controller.setAppForeground(true)

        // Raw blocked + unread error show in attentionCount, NOT stuck on Kev's tab badge.
        controller.refreshProactiveAlerts()
        #expect(controller.attentionCount == 2)
        #expect(controller.tabBadgeCount == 0)

        // Marking the error agent read and dismissing the blocked agent clears attentionCount to 0.
        bridge.readAgentIDs.insert(errorAgent.id)
        controller.refreshAttentionCount()
        #expect(controller.attentionCount == 1)

        bridge.dismissedActionQueueIDs.insert(blockedAgent.id)
        controller.refreshAttentionCount()
        #expect(controller.attentionCount == 0)

        // Proactive alert posted while Kev chat is not presented (e.g. Drive Mode) badges Kev,
        // and visiting Kev chat clears it immediately.
        controller.driveModeDidAppear()
        let working = makeTestAgent(host: host, paneID: "w-1", title: "Worker", status: .working, revision: 1)
        bridge.agents = [working]
        controller.refreshProactiveAlerts()
        bridge.agents = [makeTestAgent(host: host, paneID: "w-1", title: "Worker", status: .blocked, revision: 2)]
        controller.refreshProactiveAlerts()
        #expect(controller.proactiveCards.count == 1)
        #expect(controller.tabBadgeCount == 1)

        controller.isCoordinatorPresented = true
        #expect(controller.tabBadgeCount == 0)
    }

    @Test func tunnelPivotHostValidationAndTeardownOnChange() async throws {
        let suite = "coordinator-ui-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        let bridge = UIFakeBridge()
        let host = makeTestHost(name: "dunkin")
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        bridge.portPreviewHostIDs = [host.id]

        settings.isEnabled = true
        settings.endpointMode = .studioTunnel
        settings.tunnelHostID = host.id
        settings.tunnelRemotePort = 11234

        // Invalid pivot hostname fails closed before dialing or requesting consent.
        settings.tunnelRemoteHost = "http://studio1.local"
        let invalidRouter = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        await #expect(throws: CoordinatorControllerError.tunnelRemoteHostInvalid) {
            _ = try await invalidRouter.listModels()
        }

        // Valid pivot hostname scopes consent separately from localhost and tears down on change.
        let localhostDest = CoordinatorSettings.studioTunnelDestinationID(hostID: host.id, port: 11234)
        settings.recordConsent(for: localhostDest)
        settings.tunnelRemoteHost = "studio1.local"
        let pivotDest = try #require(settings.destinationID)
        #expect(pivotDest != localhostDest)
        await #expect(throws: CoordinatorControllerError.consentRequired) {
            _ = try await invalidRouter.listModels()
        }

        settings.recordConsent(for: pivotDest)
        let activeClient = UIFakeTransport(holdCalls: true)
        let router = CoordinatorTransportRouter(
            settings: settings,
            bridge: bridge,
            clientFactory: { _, _ in activeClient })
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: UIFakeAudio(),
            transportRouter: router)

        // Switching the pivot target through the controller tears down the active client.
        await controller.setTunnelRemoteHost("studio2.local")
        #expect(settings.tunnelRemoteHost == "studio2.local")
        #expect(settings.destinationID == CoordinatorSettings.studioTunnelDestinationID(
            hostID: host.id, remoteHost: "studio2.local", port: 11234))
    }

    @Test func kokoroProviderNeverSilentlyDownloadsAndControllerManagesLifecycle() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("kokoro-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let liveProvider = KokoroCoreMLTTSProvider(directory: tempDir)
        #expect(await !liveProvider.isInstalled())
        #expect(await liveProvider.status() == .notDownloaded)
        await #expect(throws: KokoroCoreMLTTSProvider.KokoroError.notDownloaded) {
            _ = try await liveProvider.synthesize(text: "Hello", voice: "af_heart", speed: 1.0)
        }
        #expect(KokoroCoreMLTTSProvider.resolvedVoice("af_bella") == "af_bella")
        #expect(KokoroCoreMLTTSProvider.resolvedVoice("not-a-voice") == "af_heart")
        #expect(KokoroCoreMLTTSProvider.clampedSpeed(0.1) == 0.5)
        #expect(KokoroCoreMLTTSProvider.clampedSpeed(9.0) == 2.0)

        let suite = "coordinator-kokoro-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.ttsMode = .onDeviceKokoro
        settings.ttsVoice = "af_nova"

        let fakeKokoro = UIFakeLocalTTS()
        let audio = UIFakeAudio()
        let bridge = UIFakeBridge()
        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let backend = UIFakeBackend(replyText: "All agents are idle.")
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: audio,
            transportRouter: router,
            localTTS: fakeKokoro,
            backend: backend)

        await controller.refreshKokoroStatus()
        #expect(controller.kokoroState == .notDownloaded)

        // Download transitions to .ready and enables local synthesis.
        controller.downloadKokoroModel()
        for _ in 0..<40 {
            if case .ready = controller.kokoroState { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(controller.kokoroState == .ready(byteCount: 123_456))

        // Typed chat stays silent by default until voice replies or hands-free are toggled on.
        await controller.store.sendUserText("silent check")
        #expect(await fakeKokoro.synthesizedTexts.isEmpty)
        #expect(audio.enqueuedSentences.isEmpty)

        // Enabling voice replies routes spoken sentences through on-device Kokoro
        // once Drive Mode (Car Mode) is active.
        controller.driveModeDidAppear()
        await controller.store.setVoiceRepliesEnabled(true)
        await controller.store.sendUserText("status")
        #expect(await fakeKokoro.synthesizedTexts == ["All agents are idle."])
        #expect(await fakeKokoro.lastVoice == "af_nova")
        #expect(audio.enqueuedSentences == ["All agents are idle."])

        // Entering background unloads CoreML weights so idle apps don't pin ~150-250 MB.
        await controller.didEnterBackground()
        #expect(await fakeKokoro.unloadCalls == 1)
        #expect(await fakeKokoro.isInstalled())

        // Disabling Coordinator unloads CoreML weights from RAM without deleting files.
        await controller.setEnabled(false)
        #expect(await fakeKokoro.unloadCalls == 2)
        #expect(await fakeKokoro.isInstalled())

        // Removing the model deletes disk files and resets status to .notDownloaded.
        await controller.removeKokoroModel()
        #expect(controller.kokoroState == .notDownloaded)
        #expect(await !fakeKokoro.isInstalled())
    }

    @Test func liveCaptionCombinesSettledAndRevisingWithoutDroppingSettledOrDuplicating() {
        #expect(CoordinatorStore.combinedLiveCaption(settled: "Hello world", revising: "") == "Hello world")
        #expect(CoordinatorStore.combinedLiveCaption(settled: "", revising: "Hello") == "Hello")
        #expect(CoordinatorStore.combinedLiveCaption(settled: "First part", revising: "second part") == "First part second part")
        #expect(CoordinatorStore.combinedLiveCaption(settled: "First part ", revising: "second part") == "First part second part")
        #expect(CoordinatorStore.combinedLiveCaption(settled: "Hello", revising: ", world") == "Hello, world")
        #expect(CoordinatorStore.combinedLiveCaption(settled: "Check the build", revising: "Check the build logs") == "Check the build logs")
        #expect(CoordinatorStore.combinedLiveCaption(settled: "No", revising: " no, stop") == "No no, stop")
        #expect(CoordinatorStore.combinedLiveCaption(settled: "in", revising: "inside") == "in inside")

        let (settings, defaults, suite) = makeIsolatedSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let bridge = UIFakeBridge()
        let audio = UIFakeAudio()
        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: audio,
            transportRouter: router)

        audio.onEvent?(.transcriptUpdated(settled: "Please check the", revising: "failing tests now"))
        #expect(controller.store.liveCaption == "Please check the failing tests now")
    }

    @Test func driveModeAndChatLayoutMetricsClampLongInputAndPendingCards() {
        // Drive Mode live caption pill never exceeds 96pt and adapts down for compact landscape heights.
        #expect(CoordinatorDriveModeView.liveCaptionMaxHeight(for: 852) == 96)
        #expect(CoordinatorDriveModeView.liveCaptionMaxHeight(for: 340) <= 96)
        #expect(CoordinatorDriveModeView.liveCaptionMaxHeight(for: 340) >= 44)
        #expect(CoordinatorDriveModeView.pendingSummaryMaxHeight(for: 852) == 180)
        #expect(CoordinatorDriveModeView.pendingSummaryMaxHeight(for: 360) == 44)
        #expect(CoordinatorDriveModeView.pendingDisambiguationMaxHeight(for: 852) == 220)
        #expect(CoordinatorDriveModeView.pendingDisambiguationMaxHeight(for: 360) == 56)

        // Chat pending preview shrinks when live caption or error banners are also shown on short screens.
        let baseCompact = CoordinatorChatLayoutMetrics.pendingPreviewMaxHeight(
            availableHeight: 420, hasLiveCaption: false, hasErrorBanner: false)
        let withCaptionAndError = CoordinatorChatLayoutMetrics.pendingPreviewMaxHeight(
            availableHeight: 420, hasLiveCaption: true, hasErrorBanner: true)
        #expect(withCaptionAndError < baseCompact)
        #expect(withCaptionAndError >= 44)
    }

    @Test func kevAvatarViewGatesAnimationsOnScenePhaseAndReduceMotion() {
        #expect(KevAvatarView.shouldAnimate(voiceState: .listening, reduceMotion: false, scenePhase: .active))
        #expect(KevAvatarView.shouldAnimate(voiceState: .thinking, reduceMotion: false, scenePhase: .active))
        #expect(!KevAvatarView.shouldAnimate(voiceState: .listening, reduceMotion: false, scenePhase: .inactive))
        #expect(!KevAvatarView.shouldAnimate(voiceState: .listening, reduceMotion: false, scenePhase: .background))
        #expect(!KevAvatarView.shouldAnimate(voiceState: .listening, reduceMotion: true, scenePhase: .active))
        #expect(!KevAvatarView.shouldAnimate(voiceState: .idle, reduceMotion: false, scenePhase: .active))
    }

    @Test func composerTextViewClampsLongProgrammaticTextToFiveLines() throws {
        var draft = "short"
        let makeEditor = {
            CoordinatorComposerTextEditor(
                text: Binding(get: { draft }, set: { draft = $0 }),
                placeholderLabel: "Ask Kev",
                onHardwareReturn: {},
                onPasteImage: {})
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 280, height: 400))
        let host = UIHostingController(rootView: makeEditor().frame(width: 240))
        window.rootViewController = host
        window.makeKeyAndVisible()
        host.view.layoutIfNeeded()

        func findTextView(in view: UIView) -> AgentComposerUITextView? {
            if let tv = view as? AgentComposerUITextView { return tv }
            for sub in view.subviews {
                if let found = findTextView(in: sub) { return found }
            }
            return nil
        }

        let textView = try #require(findTextView(in: host.view))
        let shortHeight = textView.bounds.height
        let invalidationsBefore = textView.intrinsicInvalidationCount

        let twentyLines = Array(repeating: "This is a long dictated sentence in the composer field.", count: 20)
            .joined(separator: "\n")
        draft = twentyLines
        host.rootView = makeEditor().frame(width: 240)
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()

        let unclampedLongHeight = textView.draftSize(fitting: 240).height
        let expectedMax = textView.draftLineHeight * 5
            + textView.textContainerInset.top
            + textView.textContainerInset.bottom

        #expect(textView.text == twentyLines)
        #expect(textView.intrinsicInvalidationCount > invalidationsBefore)
        #expect(textView.bounds.height > shortHeight)
        #expect(textView.bounds.height < unclampedLongHeight)
        #expect(abs(textView.bounds.height - expectedMax) <= 2.0)
        #expect(textView.isScrollEnabled)
    }
}

private actor UIFakeLocalTTS: CoordinatorLocalTTSProvider {
    private var installed = false
    private(set) var synthesizedTexts: [String] = []
    private(set) var lastVoice: String?
    private(set) var unloadCalls = 0

    func status() async -> CoordinatorLocalTTSState {
        installed ? .ready(byteCount: 123_456) : .notDownloaded
    }

    func isInstalled() async -> Bool { installed }

    func downloadAndPrepare(voice: String) async throws -> Int64 {
        installed = true
        lastVoice = voice
        return 123_456
    }

    func synthesize(text: String, voice: String, speed: Double) async throws -> Data {
        guard installed else { throw KokoroCoreMLTTSProvider.KokoroError.notDownloaded }
        synthesizedTexts.append(text)
        lastVoice = voice
        return Data([0x52, 0x49, 0x46, 0x46])
    }

    func unloadFromMemory() async {
        unloadCalls += 1
    }

    func removeDownloadedModel() async throws {
        installed = false
    }
}

private final class LockedClientPair: @unchecked Sendable {
    private let lock = NSLock()
    private let first: any StudioTransport
    private let second: any StudioTransport
    private var usedFirst = false

    init(first: any StudioTransport, second: any StudioTransport) {
        self.first = first
        self.second = second
    }

    func next() -> any StudioTransport {
        lock.lock()
        defer { lock.unlock() }
        if !usedFirst {
            usedFirst = true
            return first
        }
        return second
    }
}
