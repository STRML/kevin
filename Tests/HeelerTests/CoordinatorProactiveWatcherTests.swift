import Foundation
import Testing
@testable import Heeler

@MainActor
private final class ReportBackFakeBridge: CoordinatorConsoleBridge {
    var hosts: [Host] = []
    var connectedHostIDs: Set<Host.ID> = []
    var agents: [ConsoleAgent] = []
    var savedAgentIDs: Set<ConsoleAgent.ID> = []
    var workspacesByHost: [Host.ID: [ConsoleWorkspace]] = [:]
    var actionQueueItems: [ActionQueueItem] = []
    var previews: [ConsoleAgent.ID: String] = [:]

    func capabilities(for hostID: Host.ID) -> HostCapabilities { HostCapabilities(serverKind: .herdrTUI) }
    func offersPortPreview(for hostID: Host.ID) -> Bool { false }
    func portPreviewLink(for hostID: Host.ID) -> PortPreviewLink? { nil }
    func refreshActionQueue() {}
    func enrichActionQueue(agentID: ConsoleAgent.ID, force: Bool) async {}
    func isActionQueueHostReady(for hostID: Host.ID) -> Bool { true }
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
    func focusAgent(_ agentID: ConsoleAgent.ID, surface: AgentDetailSurface?) {}

    func lastMessagePreview(for agent: ConsoleAgent) -> (text: String, activityAt: Date?)? {
        previews[agent.id].map { ($0, nil) }
    }

    func setStatus(_ status: AgentStatus, revision: Int) {
        guard let host = hosts.first else { return }
        agents = [makeReportBackAgent(host: host, status: status, revision: revision)]
    }
}

@MainActor
private final class ReportBackFakeAudio: CoordinatorAudioIO {
    var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
    var isListening = false
    var isSpeaking = false
    var enqueuedSentences: [String] = []

    func requestPermission() async -> Bool { true }
    func startListening(settings: CoordinatorSettingsSnapshot) async throws { isListening = true }
    func stopListening() async { isListening = false }
    func enqueueSpeechSentence(_ text: String, wavData: Data?) async { enqueuedSentences.append(text) }
    func finishSpeechQueue() async {}
    func playEarcon(_ kind: CoordinatorEarconKind) {}
    func cancelAllAudio() async {}
    func teardownForBackground() async {}
}

@MainActor
private final class ToolActivityBackend: CoordinatorBackend {
    let activities: [String]

    init(activities: [String]) {
        self.activities = activities
    }

    func resetConversation() {}

    func runTurn(
        userText: String,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        activities.forEach(onToolActivity)
        return .completed(assistantText: "")
    }

    func cancelCurrentTurn() async {}
}

@MainActor
private func makeReportBackBridge(status: AgentStatus) -> (ReportBackFakeBridge, ConsoleAgent.ID) {
    let bridge = ReportBackFakeBridge()
    let host = Host(id: UUID(), name: "Studio", address: "studio.local", username: "dev")
    bridge.hosts = [host]
    bridge.connectedHostIDs = [host.id]
    let agent = makeReportBackAgent(host: host, status: status, revision: 1)
    bridge.agents = [agent]
    return (bridge, agent.id)
}

@MainActor
private func makeReportBackAgent(host: Host, status: AgentStatus, revision: Int) -> ConsoleAgent {
    ConsoleAgent(
        hostID: host.id,
        hostName: host.displayName,
        agent: Agent(
            terminalID: "term-p1",
            kind: "claude",
            title: "Worker",
            status: status,
            workspaceID: "ws-1",
            tabID: "tab-p1",
            paneID: "p1",
            cwd: "/tmp/repo",
            revision: revision),
        workspaceLabel: "repo",
        repositoryCheckout: nil)
}

@MainActor
private func makeSettings() -> (CoordinatorSettings, UserDefaults, String) {
    let suite = "coordinator-report-back-tests-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite) ?? .standard
    let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
    settings.isEnabled = true
    settings.ttsMode = .onDeviceSpeech
    return (settings, defaults, suite)
}

@Suite("Coordinator dispatch report-back")
@MainActor
struct CoordinatorProactiveWatcherTests {
    @Test func staleDoneIsIgnoredAndNextFinishReportsOnceWithPreview() {
        let (bridge, agentID) = makeReportBackBridge(status: .done)
        bridge.previews[agentID] = "Tests pass on main.\nAlso refactored the parser."
        let watcher = CoordinatorProactiveWatcher(bridge: bridge)

        watcher.noteDispatchedPrompt(agentID: agentID)
        #expect(watcher.takeReportBacks().isEmpty)

        bridge.setStatus(.working, revision: 2)
        #expect(watcher.takeReportBacks().isEmpty)

        bridge.setStatus(.done, revision: 3)
        let reports = watcher.takeReportBacks()
        #expect(reports.map(\.spokenText) == ["claude 1 finished: Tests pass on main."])
        #expect(watcher.dispatchedAgentIDs.isEmpty)
        #expect(watcher.takeReportBacks().isEmpty)
    }

    @Test func reportBackWaitsForUserTurnThenSpeaksBlocked() {
        let (bridge, agentID) = makeReportBackBridge(status: .working)
        let watcher = CoordinatorProactiveWatcher(bridge: bridge)
        watcher.noteDispatchedPrompt(agentID: agentID)

        watcher.setActiveUserTurn(true)
        bridge.setStatus(.blocked, revision: 2)
        #expect(watcher.takeReportBacks().isEmpty)
        #expect(watcher.dispatchedAgentIDs == [agentID])

        watcher.setActiveUserTurn(false)
        let reports = watcher.takeReportBacks()
        #expect(reports.map(\.kind) == [.blocked])
        #expect(reports.first?.spokenText == "claude 1 is blocked and needs you.")
    }

    @Test func dispatchExpiresAfterTTL() {
        let (bridge, agentID) = makeReportBackBridge(status: .working)
        let watcher = CoordinatorProactiveWatcher(bridge: bridge)
        let sentAt = Date()
        watcher.noteDispatchedPrompt(agentID: agentID, now: sentAt)

        bridge.setStatus(.error, revision: 2)
        let later = sentAt.addingTimeInterval(CoordinatorProactiveWatcher.dispatchedPromptTTL + 1)
        #expect(watcher.takeReportBacks(now: later).isEmpty)
        #expect(watcher.dispatchedAgentIDs.isEmpty)
    }

    @Test func speakablePreviewCutsLongTextAtWordBoundary() {
        let long = String(repeating: "word ", count: 60)
        let preview = CoordinatorProactiveWatcher.speakablePreview(long)
        #expect(preview.hasSuffix("word..."))
        #expect(preview.count <= CoordinatorProactiveWatcher.reportBackPreviewLimit + 3)
        #expect(CoordinatorProactiveWatcher.speakablePreview("Bumped to v1.2 ok. Next") == "Bumped to v1.2 ok.")
    }

    @Test func controllerSuppressesReportBackOutsideDriveMode() async {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (bridge, agentID) = makeReportBackBridge(status: .working)
        bridge.previews[agentID] = "Merged the fix."
        let audio = ReportBackFakeAudio()
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: audio,
            transportRouter: CoordinatorTransportRouter(settings: settings, bridge: bridge))
        controller.setAppForeground(true)
        controller.isCoordinatorPresented = true
        await controller.store.setVoiceRepliesEnabled(true)
        controller.refreshProactiveAlerts()

        controller.proactiveWatcher.noteDispatchedPrompt(agentID: agentID)
        bridge.setStatus(.done, revision: 2)
        controller.refreshProactiveAlerts()
        try? await Task.sleep(for: .milliseconds(30))

        #expect(!controller.isDriveModeActive)
        #expect(audio.enqueuedSentences.isEmpty)
        #expect(controller.proactiveWatcher.dispatchedAgentIDs == [agentID])

        controller.driveModeDidAppear()
        try? await Task.sleep(for: .milliseconds(30))

        #expect(controller.isDriveModeActive)
        #expect(audio.enqueuedSentences == ["claude 1 finished: Merged the fix."])
        #expect(controller.proactiveWatcher.dispatchedAgentIDs.isEmpty)
    }

    @Test func dispatchAckSpeaksOnlyInDriveModeOncePerTurn() async {
        let (settings, defaults, suite) = makeSettings()
        defer { defaults.removePersistentDomain(forName: suite) }
        let (bridge, _) = makeReportBackBridge(status: .idle)
        let audio = ReportBackFakeAudio()
        let backend = ToolActivityBackend(activities: ["Listing sessions", "Sending prompt", "Sending prompt"])
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: audio,
            transportRouter: CoordinatorTransportRouter(settings: settings, bridge: bridge),
            backend: backend)

        await controller.store.setVoiceRepliesEnabled(true)
        await controller.store.sendUserText("send it")
        #expect(audio.enqueuedSentences.isEmpty)

        controller.driveModeDidAppear()
        await controller.store.sendUserText("send it")
        await controller.store.sendUserText("send again")
        let ack = CoordinatorSpeechPronunciation.normalizeForSpeech(CoordinatorStore.dispatchAckText)
        #expect(audio.enqueuedSentences == [ack, ack])
        #expect(!controller.store.messages.contains { $0.text == CoordinatorStore.dispatchAckText })
    }
}
