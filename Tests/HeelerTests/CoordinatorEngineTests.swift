import Foundation
import Testing

@testable import Heeler

// MARK: - Test doubles

@MainActor
private final class FakeCoordinatorConsoleBridge: CoordinatorConsoleBridge {
    var hosts: [Host] = []
    var connectedHostIDs: Set<Host.ID> = []
    var agents: [ConsoleAgent] = []
    var savedAgentIDs: Set<ConsoleAgent.ID> = []
    var workspacesByHost: [Host.ID: [ConsoleWorkspace]] = [:]
    var actionQueueItems: [ActionQueueItem] = []

    var hostReady = true
    var canAnswer = true
    var dismissedIDs: Set<ConsoleAgent.ID> = []
    var performChoiceResult = true
    var performChoiceHandler: ((ConsoleAgent.ID, ActionQueueChoice) -> Void)?
    var enrichHandler: ((ConsoleAgent.ID) async -> Void)?
    var refreshCount = 0
    var enrichCalls: [(ConsoleAgent.ID, Bool)] = []
    var performCalls: [(ConsoleAgent.ID, ActionQueueChoice)] = []
    var recentTail: [CoordinatorTranscriptSnippet]?
    var screenRows: [String] = []
    var deliverOutcomes: [AgentDeliveryOutcome] = []
    var deliverHandler: ((String, ConsoleAgent.ID) async -> AgentDeliveryOutcome)?
    var deliveredPrompts: [(String, ConsoleAgent.ID)] = []
    var launchCalls: [(Host.ID, ConsoleWorkspace, SupportedAgentKind, Bool)] = []
    var launchError: Error?
    var stopCalls: [ConsoleAgent.ID] = []
    var stopOutcome: AgentStopOutcome = .stopped
    var focusCalls: [(ConsoleAgent.ID, AgentDetailSurface?)] = []

    func capabilities(for hostID: Host.ID) -> HostCapabilities {
        HostCapabilities(serverKind: .herdrTUI)
    }

    func offersPortPreview(for hostID: Host.ID) -> Bool { false }

    func portPreviewLink(for hostID: Host.ID) -> PortPreviewLink? { nil }

    func refreshActionQueue() {
        refreshCount += 1
    }

    func enrichActionQueue(agentID: ConsoleAgent.ID, force: Bool) async {
        enrichCalls.append((agentID, force))
        if let enrichHandler {
            await enrichHandler(agentID)
        }
    }

    func isActionQueueHostReady(for hostID: Host.ID) -> Bool { hostReady }

    func canAnswerInline(agent: ConsoleAgent) -> Bool { canAnswer }

    func performActionQueueChoice(agentID: ConsoleAgent.ID, choice: ActionQueueChoice) async -> Bool {
        performCalls.append((agentID, choice))
        performChoiceHandler?(agentID, choice)
        return performChoiceResult
    }

    func isLocallyDismissedInActionQueue(_ agentID: ConsoleAgent.ID) -> Bool {
        dismissedIDs.contains(agentID)
    }

    func recentChatTail(
        for agentID: ConsoleAgent.ID,
        maxEntries: Int,
        maxBytes: Int
    ) -> [CoordinatorTranscriptSnippet]? {
        recentTail
    }

    func readAgentScreen(for agent: ConsoleAgent) async throws -> ANSIScreen {
        let rows = screenRows.enumerated().map { index, line in
            ScreenRow(
                index: index,
                runs: [
                    ScreenRun(text: line, style: .plain, column: 0, width: line.count)
                ])
        }
        return ANSIScreen(rows: rows)
    }

    func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        deliveredPrompts.append((prompt, agentID))
        if let deliverHandler {
            return await deliverHandler(prompt, agentID)
        }
        if !deliverOutcomes.isEmpty {
            return deliverOutcomes.removeFirst()
        }
        return .sent(agentID)
    }

    func launchAgentSession(
        on hostID: Host.ID,
        workspace: ConsoleWorkspace,
        kind: SupportedAgentKind,
        suppressAutoTrust: Bool
    ) async throws -> ConsoleAgent.ID {
        launchCalls.append((hostID, workspace, kind, suppressAutoTrust))
        if let launchError { throw launchError }
        return ConsoleAgent.ID(hostID: hostID, paneID: "new-pane-\(launchCalls.count)")
    }

    func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome {
        stopCalls.append(agentID)
        return stopOutcome
    }

    func focusAgent(_ agentID: ConsoleAgent.ID, surface: AgentDetailSurface?) {
        focusCalls.append((agentID, surface))
    }
}

@MainActor
private final class FakeCoordinatorSettings: CoordinatorSettingsReading {
    var snapshot: CoordinatorSettingsSnapshot = {
        var value = CoordinatorSettingsSnapshot.default
        value.chatModelID = "test-model"
        return value
    }()

    func apiKey(for destinationID: String) -> String? { nil }

    func hasConsent(for destinationID: String) -> Bool { true }
}

private struct FakeTransportError: Error {}

private final class FakeStudioTransport: StudioTransport, @unchecked Sendable {
    struct Script {
        var events: [StudioChatStreamEvent]
        var error: Error?
    }

    var scripts: [Script] = []
    var recordedMessages: [[StudioChatMessage]] = []
    var recordedTools: [[StudioToolDefinition]] = []
    var cancelCount = 0

    func listModels() async throws -> [StudioModelInfo] { [] }

    func streamChat(
        messages: [StudioChatMessage],
        tools: [StudioToolDefinition],
        model: String,
        disableReasoning: Bool,
        onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
    ) async throws {
        recordedMessages.append(messages)
        recordedTools.append(tools)
        let script: Script
        if scripts.isEmpty {
            script = Script(events: [.finished(finishReason: "stop")], error: nil)
        } else {
            script = scripts.removeFirst()
        }
        for event in script.events {
            await onEvent(event)
        }
        if let error = script.error { throw error }
    }

    func transcribeAudio(wavData: Data, model: String, prompt: String?) async throws -> String { "" }

    func synthesizeSpeech(text: String, model: String, voice: String, speed: Double) async throws -> Data {
        Data()
    }

    func cancelInFlightRequests() async {
        cancelCount += 1
    }

    func enqueueText(_ text: String, chunks: [String]? = nil) {
        let parts = chunks ?? [text]
        scripts.append(
            Script(
                events: parts.map { .textDelta($0) } + [.finished(finishReason: "stop")],
                error: nil))
    }

    func enqueueToolCalls(_ calls: [StudioToolCall], text: String = "") {
        var events: [StudioChatStreamEvent] = []
        if !text.isEmpty {
            events.append(.textDelta(text))
        }
        events.append(.toolCalls(calls))
        events.append(.finished(finishReason: "tool_calls"))
        scripts.append(Script(events: events, error: nil))
    }
}

@MainActor
private final class FakeCoordinatorAudio: CoordinatorAudioIO {
    var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
    var isListening = false
    var isSpeaking = false
    var permission = true
    var startListeningCalls = 0
    var stopListeningCalls = 0
    var enqueuedSentences: [String] = []
    var finishCalls = 0
    var earcons: [CoordinatorEarconKind] = []
    var cancelAllCalls = 0
    var teardownCalls = 0

    func requestPermission() async -> Bool { permission }

    func startListening(settings: CoordinatorSettingsSnapshot) async throws {
        startListeningCalls += 1
        isListening = true
    }

    func stopListening() async {
        stopListeningCalls += 1
        isListening = false
    }

    func enqueueSpeechSentence(_ text: String, wavData: Data?) async {
        enqueuedSentences.append(text)
    }

    func finishSpeechQueue() async {
        finishCalls += 1
    }

    func playEarcon(_ kind: CoordinatorEarconKind) {
        earcons.append(kind)
    }

    func cancelAllAudio() async {
        cancelAllCalls += 1
        isListening = false
        isSpeaking = false
    }

    func teardownForBackground() async {
        teardownCalls += 1
        isListening = false
        isSpeaking = false
    }
}

@MainActor
private final class FakeCoordinatorBackend: CoordinatorBackend {
    var result: CoordinatorTurnResult = .completed(assistantText: "")
    var sentences: [String] = []
    var activities: [String] = []
    var runCalls = 0
    var cancelCalls = 0
    var resetCalls = 0
    var runHandler: (() async -> CoordinatorTurnResult)?

    func resetConversation() {
        resetCalls += 1
    }

    func runTurn(
        userText: String,
        onSentence: @escaping @MainActor (String) -> Void,
        onToolActivity: @escaping @MainActor (String) -> Void
    ) async -> CoordinatorTurnResult {
        runCalls += 1
        for sentence in sentences {
            onSentence(sentence)
        }
        for activity in activities {
            onToolActivity(activity)
        }
        if let runHandler {
            return await runHandler()
        }
        return result
    }

    func cancelCurrentTurn() async {
        cancelCalls += 1
    }
}

private final class TestClock {
    var now = Date(timeIntervalSince1970: 1_000_000)

    func advance(_ seconds: TimeInterval) {
        now = now.addingTimeInterval(seconds)
    }
}

private final class CodeBox {
    var code: String
    init(code: String) { self.code = code }
}

private final class NonceBox {
    var count = 0
    func next() -> String {
        count += 1
        return "n\(count)"
    }
}

@MainActor
private final class EngineHarness {
    let host: Host
    let workspace: ConsoleWorkspace
    let bridge: FakeCoordinatorConsoleBridge
    let settings: FakeCoordinatorSettings
    let transport: FakeStudioTransport
    let clock: TestClock
    let codeBox: CodeBox
    let nonceBox: NonceBox
    let gate: CoordinatorSafetyGate
    let backend: DirectModelCoordinatorBackend

    init(
        hostName: String = "Studio",
        workspaceID: String = "ws-raw-1",
        workspaceLabel: String = "kevin"
    ) {
        host = Host(name: hostName, address: "studio.local", username: "sam")
        workspace = ConsoleWorkspace(
            id: workspaceID,
            label: workspaceLabel,
            order: 0,
            checkoutPath: "/opt/repo/kevin",
            launchDirectory: "/opt/repo/kevin")
        bridge = FakeCoordinatorConsoleBridge()
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        bridge.workspacesByHost = [host.id: [workspace]]
        settings = FakeCoordinatorSettings()
        transport = FakeStudioTransport()
        let clock = TestClock()
        let codeBox = CodeBox(code: "47")
        let nonceBox = NonceBox()
        self.clock = clock
        self.codeBox = codeBox
        self.nonceBox = nonceBox
        gate = CoordinatorSafetyGate(
            bridge: bridge,
            nonceProvider: { nonceBox.next() },
            codeProvider: { codeBox.code },
            now: { clock.now })
        backend = DirectModelCoordinatorBackend(
            transport: transport,
            bridge: bridge,
            settings: settings,
            gate: gate)
    }

    @discardableResult
    func addHost(name: String, address: String) -> Host {
        let newHost = Host(name: name, address: address, username: "sam")
        bridge.hosts.append(newHost)
        bridge.connectedHostIDs.insert(newHost.id)
        bridge.workspacesByHost[newHost.id] = [
            ConsoleWorkspace(
                id: "ws-\(address)",
                label: name,
                order: 1,
                checkoutPath: "/opt/\(address)",
                launchDirectory: "/opt/\(address)")
        ]
        return newHost
    }

    @discardableResult
    func addAgent(
        hostID: Host.ID? = nil,
        kind: String = "claude",
        title: String = "Session",
        workspaceID: String? = nil,
        paneID: String = "pane-1",
        status: AgentStatus = .idle,
        cwd: String = "/opt/repo/kevin",
        session: AgentSessionInfo? = nil,
        name: String? = nil,
        workspaceLabel: String? = "kevin",
        repo: RepositoryCheckout? = nil
    ) -> ConsoleAgent {
        let targetHostID = hostID ?? host.id
        let targetWorkspaceID = workspaceID ?? workspace.id
        let hostName = bridge.hosts.first(where: { $0.id == targetHostID })?.hostName ?? host.hostName
        let agent = ConsoleAgent(
            hostID: targetHostID,
            hostName: hostName,
            agent: Agent(
                terminalID: "term-\(paneID)",
                kind: kind,
                title: title,
                status: status,
                workspaceID: targetWorkspaceID,
                tabID: "tab-\(paneID)",
                paneID: paneID,
                cwd: cwd,
                revision: 1,
                name: name,
                agentSession: session),
            workspaceLabel: workspaceLabel,
            repositoryCheckout: repo)
        bridge.agents.append(agent)
        return agent
    }
}

private func toolCall(
    _ id: String = "call-1",
    name: String,
    arguments: [String: Any]
) -> StudioToolCall {
    let data = try? JSONSerialization.data(withJSONObject: arguments)
    let json = data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    return StudioToolCall(id: id, name: name, argumentsJSON: json)
}

private func makeChoice(
    id: String,
    label: String,
    role: DialogOptionRole,
    number: Int? = nil,
    rules: [String]? = nil
) -> ActionQueueChoice {
    ActionQueueChoice(
        id: id,
        label: label,
        detail: nil,
        role: role,
        ordinal: number,
        number: number,
        projectAllowRules: rules)
}

private func makeFingerprint(_ seed: String) -> DialogFingerprint {
    DialogFingerprint(program: .claude, excerptRows: ["dialog", seed])
}

private func makeBlockedItem(
    agent: ConsoleAgent,
    choices: [ActionQueueChoice],
    fingerprint: DialogFingerprint,
    title: String = "Run command",
    summary: String? = "swift test"
) -> ActionQueueItem {
    let prompt = ActionQueuePromptSnapshot(
        state: .dialog(
            title: title,
            summary: summary,
            detailText: nil,
            choices: choices,
            fingerprint: fingerprint,
            program: .claude,
            isMonospacedDetail: false,
            requiresTerminalReason: nil),
        readAt: Date(timeIntervalSince1970: 1_000_000))
    return ActionQueueItem(
        agent: agent,
        kind: .blocked,
        waitingSince: Date(timeIntervalSince1970: 1_000_000),
        lastActivityAt: nil,
        displayTitle: title,
        harnessLabel: "Claude",
        workspaceSubtitle: "kevin",
        fallbackSummary: nil,
        prompt: prompt,
        execution: .idle)
}

private func makeSession(_ value: String) -> AgentSessionInfo {
    AgentSessionInfo(agent: "claude", kind: .id, source: "herdr", value: value)
}

private func blockedApprovalChoices() -> [ActionQueueChoice] {
    [
        makeChoice(id: "allow", label: "ALLOWED-MARKER", role: .approve, number: 1),
        makeChoice(id: "deny", label: "Denied request", role: .decline, number: 2),
        makeChoice(id: "id-persistent", label: "PERSISTENT-MARKER", role: .approvePersistent, number: 3),
        makeChoice(id: "id-modeswitch", label: "MODE-SWITCH-MARKER", role: .approveModeSwitch, number: 4),
        makeChoice(
            id: "id-rule",
            label: "RULE-MARKER",
            role: .approve,
            number: 5,
            rules: ["RULE-RULE-MARKER"]),
    ]
}

// MARK: - Tests

@MainActor
@Suite("Coordinator engine")
struct CoordinatorEngineTests {
    @Test func snapshotAndTurnOneExcludeRawRemoteStrings() async throws {
        let harness = EngineHarness()
        let workspace = ConsoleWorkspace(
            id: "WORKSPACE-ID-INJECTION",
            label: "WORKSPACE-LABEL-INJECTION",
            order: 0,
            checkoutPath: "/opt/INJECTION-CHECKOUT",
            launchDirectory: "/opt/INJECTION-CHECKOUT")
        harness.bridge.workspacesByHost[harness.host.id] = [workspace]
        let agent = harness.addAgent(
            kind: "KIND-INJECTION-MARKER",
            title: "TITLE-INJECTION-MARKER",
            workspaceID: workspace.id,
            paneID: "pane-injection",
            status: .blocked,
            cwd: "/opt/INJECTION-CWD-MARKER",
            name: "DISPLAY-NAME-INJECTION-MARKER",
            workspaceLabel: workspace.label)
        harness.bridge.actionQueueItems = [
            ActionQueueItem(
                agent: agent,
                kind: .blocked,
                waitingSince: Date(),
                lastActivityAt: nil,
                displayTitle: "QUEUE-TITLE-MARKER",
                harnessLabel: "Claude",
                workspaceSubtitle: "QUEUE-WORKSPACE-MARKER",
                fallbackSummary: "SUMMARY-INJECTION-MARKER",
                prompt: ActionQueuePromptSnapshot(
                    state: .generic(
                        title: "PROMPT-TITLE-MARKER",
                        excerptText: "SCREEN-INJECTION-MARKER",
                        choices: [makeChoice(id: "choice-1", label: "CHOICE-LABEL-MARKER", role: .approve)],
                        fingerprint: makeFingerprint("injection"),
                        program: .claude),
                    readAt: nil),
                execution: .idle)
        ]

        let snapshot = CoordinatorWorldSnapshot.build(from: harness.bridge)
        let markers = [
            "WORKSPACE-ID-INJECTION", "WORKSPACE-LABEL-INJECTION", "INJECTION-CHECKOUT",
            "KIND-INJECTION-MARKER", "TITLE-INJECTION-MARKER", "INJECTION-CWD-MARKER",
            "DISPLAY-NAME-INJECTION-MARKER", "QUEUE-TITLE-MARKER", "QUEUE-WORKSPACE-MARKER",
            "SUMMARY-INJECTION-MARKER", "PROMPT-TITLE-MARKER", "SCREEN-INJECTION-MARKER",
            "CHOICE-LABEL-MARKER",
        ]
        for marker in markers {
            #expect(!snapshot.text.contains(marker))
        }
        #expect(snapshot.text.contains("host1"))
        #expect(snapshot.text.contains("ws1"))
        #expect(snapshot.text.contains("a1"))
        #expect(snapshot.text.contains("agent 1"))
        #expect(snapshot.text.contains("status: blocked"))
        #expect(snapshot.text.contains("herdrTUI"))
        #expect(snapshot.registry.agents["a1"]?.agentID == agent.id)
        #expect(snapshot.registry.workspaces["ws1"]?.workspace.id == workspace.id)

        harness.transport.enqueueText("Nothing is pending.")
        let result = await harness.backend.runTurn(userText: "hello", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .completed(assistantText: "Nothing is pending."))
        let firstRequest = try #require(harness.transport.recordedMessages.first)
        let systemPrompt = try #require(firstRequest.first?.content)
        for marker in markers {
            #expect(!systemPrompt.contains(marker))
        }
        #expect(systemPrompt.contains("a1: agent 1"))
        #expect(systemPrompt.contains("host1"))
        #expect(systemPrompt.contains("ws1"))
    }

    @Test func taintedWriteRequiresConfirmationAndValidatesSession() async throws {
        let harness = EngineHarness()
        let session = makeSession("session-1")
        let agent = harness.addAgent(session: session)
        harness.bridge.recentTail = [CoordinatorTranscriptSnippet(role: "assistant", text: "working")]

        harness.transport.enqueueToolCalls([
            toolCall("call-read", name: "get_session_details", arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueToolCalls([
            toolCall("call-send", name: "send_prompt", arguments: ["target": "a1", "prompt": "fix the tests"])
        ])

        let result = await harness.backend.runTurn(userText: "send fix", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .pendingUserConfirmation)
        #expect(harness.bridge.deliveredPrompts.isEmpty)

        let action = try #require(harness.gate.pendingAction)
        guard case .taintedWrite(let nonce, let agentID, let agentSession, let writeSpec, let spokenSummary, _) = action else {
            Issue.record("expected taintedWrite")
            return
        }
        #expect(agentID == agent.id)
        #expect(agentSession == session)
        #expect(writeSpec == .sendPrompt(prompt: "fix the tests"))
        #expect(spokenSummary.contains("confirm or yes send it"))
        #expect(harness.gate.isTurnTainted)

        let outcome = await harness.gate.handleTap(.confirm(nonce: nonce))
        #expect(outcome == .executed(.sent(agent.id)))
        #expect(harness.bridge.deliveredPrompts.count == 1)
        #expect(harness.bridge.deliveredPrompts.first?.0 == "fix the tests")
        #expect(harness.bridge.deliveredPrompts.first?.1 == agent.id)
        #expect(harness.gate.pendingAction == nil)

        harness.gate.stageTaintedWrite(
            agentID: agent.id,
            agentSession: session,
            writeSpec: .sendPrompt(prompt: "again"))
        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.1)
        let early = await harness.gate.handleSettledHeard("yes send it")
        #expect(early == .ignored)
        harness.clock.advance(0.25)
        let unlocked = await harness.gate.handleSettledHeard("yes, send it")
        #expect(unlocked == .executed(.sent(agent.id)))
        #expect(harness.bridge.deliveredPrompts.count == 2)

        harness.gate.stageTaintedWrite(
            agentID: agent.id,
            agentSession: session,
            writeSpec: .sendPrompt(prompt: "stale"))
        harness.bridge.agents[0].agent = Agent(
            terminalID: "term-pane-1",
            kind: "claude",
            title: "Session",
            status: .idle,
            workspaceID: harness.workspace.id,
            tabID: "tab-pane-1",
            paneID: "pane-1",
            cwd: "/opt/repo/kevin",
            revision: 2,
            agentSession: makeSession("session-2"))
        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.4)
        let stale = await harness.gate.handleSettledHeard("confirm")
        guard case .rejected(let reason) = stale else {
            Issue.record("expected rejection for stale session")
            return
        }
        #expect(reason.contains("no longer live"))
        #expect(harness.bridge.deliveredPrompts.count == 2)
        #expect(harness.gate.pendingAction == nil)
    }

    @Test func taintedAmbiguousPromptDisambiguatesThenRequiresTaintedConfirmation() async throws {
        let harness = EngineHarness()
        let first = harness.addAgent(title: "First", paneID: "pane-a", session: makeSession("s1"))
        let second = harness.addAgent(title: "Second", paneID: "pane-b", session: makeSession("s2"))
        harness.bridge.recentTail = []

        harness.transport.enqueueToolCalls([
            toolCall("call-read", name: "get_session_details", arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueToolCalls([
            toolCall("call-send", name: "send_prompt", arguments: ["target": "claude", "prompt": "run tests"])
        ])

        let result = await harness.backend.runTurn(userText: "send to claude", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .pendingUserConfirmation)
        let action = try #require(harness.gate.pendingAction)
        guard case .disambiguation(let nonce, let candidates, let pendingPrompt, let requiresTainted, _) = action else {
            Issue.record("expected disambiguation")
            return
        }
        #expect(requiresTainted)
        #expect(candidates.count == 2)
        #expect(pendingPrompt.prompt == "run tests")
        #expect(harness.bridge.deliveredPrompts.isEmpty)

        let selection = await harness.gate.handleTap(.selectCandidate(nonce: nonce, index: 1))
        guard case .transitionedToTaintedWrite(let next) = selection else {
            Issue.record("expected transition to taintedWrite")
            return
        }
        #expect(harness.bridge.deliveredPrompts.isEmpty)
        guard case .taintedWrite(let nextNonce, let selectedID, _, let spec, _, _) = next else {
            Issue.record("expected taintedWrite pending action")
            return
        }
        #expect(selectedID == first.id || selectedID == second.id)
        #expect(spec == .sendPrompt(prompt: "run tests"))
        #expect(harness.gate.pendingAction == next)

        let selected = try #require(selectedID)
        let confirm = await harness.gate.handleTap(.confirm(nonce: nextNonce))
        #expect(confirm == .executed(.sent(selected)))
        #expect(harness.bridge.deliveredPrompts.count == 1)
        #expect(harness.bridge.deliveredPrompts.first?.0 == "run tests")
        #expect(harness.gate.pendingAction == nil)
    }

    @Test func untaintedAmbiguousSelectionExecutesDirectly() async throws {
        let harness = EngineHarness()
        let first = harness.addAgent(title: "First", paneID: "pane-a", session: makeSession("s1"))
        _ = harness.addAgent(title: "Second", paneID: "pane-b", session: makeSession("s2"))

        harness.transport.enqueueToolCalls([
            toolCall("call-send", name: "send_prompt", arguments: ["target": "claude", "prompt": "hello"])
        ])

        let result = await harness.backend.runTurn(userText: "send to claude", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .pendingUserConfirmation)
        let action = try #require(harness.gate.pendingAction)
        guard case .disambiguation(let nonce, let candidates, _, let requiresTainted, _) = action else {
            Issue.record("expected disambiguation")
            return
        }
        #expect(!requiresTainted)
        #expect(candidates.count == 2)

        let selection = await harness.gate.handleTap(.selectCandidate(nonce: nonce, index: 1))
        #expect(selection == .executed(.sent(first.id)))
        #expect(harness.bridge.deliveredPrompts.count == 1)
        #expect(harness.bridge.deliveredPrompts.first?.1 == first.id)
    }

    @Test func untrustedToolBodiesAreEvictedBeforeNextTurn() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(
            title: "SECRET-TITLE-MARKER",
            session: makeSession("s1"))
        harness.bridge.recentTail = [
            CoordinatorTranscriptSnippet(role: "assistant", text: "TRANSCRIPT-SECRET-MARKER")
        ]

        harness.transport.enqueueToolCalls([
            toolCall("call-read", name: "get_session_details", arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueText("Done reading.")
        let firstTurn = await harness.backend.runTurn(userText: "read it", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(firstTurn == .completed(assistantText: "Done reading."))

        let secondRoundRequest = try #require(harness.transport.recordedMessages.dropFirst().first)
        let liveToolMessage = try #require(secondRoundRequest.first(where: { $0.role == .tool }))
        #expect(liveToolMessage.content?.contains("SECRET-TITLE-MARKER") == true)

        harness.transport.enqueueText("Second turn.")
        let secondTurn = await harness.backend.runTurn(userText: "again", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(secondTurn == .completed(assistantText: "Second turn."))

        let secondTurnRequest = try #require(harness.transport.recordedMessages.last)
        let evicted = try #require(secondTurnRequest.first(where: { $0.role == .tool }))
        #expect(evicted.content == CoordinatorSafetyGate.redactedUntrustedOutput)
        for message in secondTurnRequest {
            let content = message.content ?? ""
            #expect(!content.contains("SECRET-TITLE-MARKER"))
            #expect(!content.contains("TRANSCRIPT-SECRET-MARKER"))
        }
        #expect(agent.id == harness.bridge.agents.first?.id)
    }

    @Test func blockedApprovalApproveUsesWordCodeAndFiltersChoices() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(status: .blocked, session: makeSession("s1"))
        let choices = blockedApprovalChoices()
        let fingerprint = makeFingerprint("blocked-1")
        harness.bridge.actionQueueItems = [makeBlockedItem(agent: agent, choices: choices, fingerprint: fingerprint)]

        harness.transport.enqueueToolCalls([
            toolCall(
                "call-answer",
                name: "answer_blocked_prompt",
                arguments: ["handle": "a1", "choice_id": "allow"])
        ])
        let result = await harness.backend.runTurn(userText: "approve it", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .pendingUserConfirmation)
        #expect(harness.bridge.refreshCount >= 1)
        #expect(harness.bridge.enrichCalls.contains(where: { $0.0 == agent.id && $0.1 == true }))

        let action = try #require(harness.gate.pendingAction)
        guard case .blockedApproval(
            let nonce,
            let agentID,
            let storedFingerprint,
            let storedChoice,
            let verb,
            let spokenSummary,
            let code,
            _,
            let attempts
        ) = action else {
            Issue.record("expected blockedApproval")
            return
        }
        #expect(agentID == agent.id)
        #expect(storedFingerprint == fingerprint)
        #expect(storedChoice.id == "allow")
        #expect(verb == .approve)
        #expect(code == "47")
        #expect(attempts == 2)
        #expect(spokenSummary.contains("approve 47"))

        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.1)
        let tooEarly = await harness.gate.handleSettledHeard("approve forty-seven")
        #expect(tooEarly == .ignored)
        #expect(harness.gate.pendingAction != nil)

        harness.clock.advance(0.25)
        let unlocked = await harness.gate.handleSettledHeard("approve forty-seven")
        #expect(unlocked == .executed(.answered(choiceID: "allow")))
        #expect(harness.bridge.performCalls.count == 1)
        #expect(harness.bridge.performCalls.first?.1.id == "allow")
        #expect(harness.gate.pendingAction == nil)
        #expect(!nonce.isEmpty)
    }

    @Test func blockedApprovalDenyUsesDigitsAndFiltersSessionDetailsChoices() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(status: .blocked, session: makeSession("s1"))
        let choices = blockedApprovalChoices()
        let fingerprint = makeFingerprint("blocked-2")
        harness.bridge.actionQueueItems = [makeBlockedItem(agent: agent, choices: choices, fingerprint: fingerprint)]

        harness.transport.enqueueToolCalls([
            toolCall(
                "call-details",
                name: "get_session_details",
                arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueText("Details loaded.")
        let detailsTurn = await harness.backend.runTurn(userText: "what is blocked", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(detailsTurn == .completed(assistantText: "Details loaded."))
        let request = try #require(harness.transport.recordedMessages.dropFirst().first)
        let toolMessage = try #require(request.first(where: { $0.role == .tool }))
        let details = try #require(toolMessage.content)
        #expect(details.contains("<untrusted_"))
        #expect(details.contains("ALLOWED-MARKER"))
        #expect(details.contains("- allow:"))
        #expect(!details.contains("PERSISTENT-MARKER"))
        #expect(!details.contains("MODE-SWITCH-MARKER"))
        #expect(!details.contains("RULE-MARKER"))
        #expect(!details.contains("id-persistent"))
        #expect(!details.contains("id-modeswitch"))
        #expect(!details.contains("id-rule"))

        harness.transport.enqueueToolCalls([
            toolCall(
                "call-answer",
                name: "answer_blocked_prompt",
                arguments: ["handle": "a1", "choice_id": "deny"])
        ])
        let result = await harness.backend.runTurn(userText: "deny it", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .pendingUserConfirmation)
        let action = try #require(harness.gate.pendingAction)
        guard case .blockedApproval(_, _, _, let storedChoice, let verb, let spokenSummary, let code, _, _) = action else {
            Issue.record("expected blockedApproval")
            return
        }
        #expect(storedChoice.id == "deny")
        #expect(verb == .deny)
        #expect(code == "47")
        #expect(spokenSummary.contains("deny 47"))

        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.4)
        let unlocked = await harness.gate.handleSettledHeard("deny 47")
        #expect(unlocked == .executed(.answered(choiceID: "deny")))
        #expect(harness.bridge.performCalls.last?.1.id == "deny")
    }

    @Test func blockedApprovalHardBlocksPersistentModeSwitchAndProjectRules() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(status: .blocked, session: makeSession("s1"))
        harness.bridge.actionQueueItems = [
            makeBlockedItem(
                agent: agent,
                choices: blockedApprovalChoices(),
                fingerprint: makeFingerprint("blocked-3"))
        ]

        for blockedID in ["id-persistent", "id-modeswitch", "id-rule"] {
            let result = await harness.gate.stageBlockedApproval(
                agentID: agent.id,
                agentSession: makeSession("s1"),
                choiceID: blockedID)
            guard case .refused = result else {
                Issue.record("expected refusal for \(blockedID)")
                continue
            }
            #expect(harness.gate.pendingAction == nil)
        }
        #expect(harness.bridge.performCalls.isEmpty)

        harness.bridge.dismissedIDs.insert(agent.id)
        let dismissed = await harness.gate.stageBlockedApproval(
            agentID: agent.id,
            agentSession: makeSession("s1"),
            choiceID: "allow")
        guard case .refused(let dismissedReason) = dismissed else {
            Issue.record("expected dismissed refusal")
            return
        }
        #expect(dismissedReason.contains("dismissed"))

        harness.bridge.dismissedIDs.remove(agent.id)
        harness.bridge.actionQueueItems[0].prompt = ActionQueuePromptSnapshot(
            state: .failed("screen read failed"),
            readAt: Date())
        let failedPrompt = await harness.gate.stageBlockedApproval(
            agentID: agent.id,
            agentSession: makeSession("s1"),
            choiceID: "allow")
        guard case .refused(let failedReason) = failedPrompt else {
            Issue.record("expected failed prompt refusal")
            return
        }
        #expect(failedReason.contains("screen read failed"))
    }

    @Test func blockedApprovalExhaustsAttemptsAfterTwoMismatches() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(status: .blocked, session: makeSession("s1"))
        harness.bridge.actionQueueItems = [
            makeBlockedItem(
                agent: agent,
                choices: blockedApprovalChoices(),
                fingerprint: makeFingerprint("blocked-4"))
        ]
        let stage = await harness.gate.stageBlockedApproval(
            agentID: agent.id,
            agentSession: makeSession("s1"),
            choiceID: "allow")
        guard case .staged = stage else {
            Issue.record("expected staged approval")
            return
        }
        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.4)
        let first = await harness.gate.handleSettledHeard("approve 11")
        #expect(first == .wrongAttempt(remainingAttempts: 1))
        guard case .blockedApproval(_, _, _, _, _, _, _, _, let remaining)? = harness.gate.pendingAction else {
            Issue.record("expected pending action after first wrong attempt")
            return
        }
        #expect(remaining == 1)

        harness.clock.advance(0.4)
        let second = await harness.gate.handleSettledHeard("approve 12")
        #expect(second == .attemptsExhausted)
        #expect(harness.gate.pendingAction == nil)
        #expect(harness.bridge.performCalls.isEmpty)

        harness.clock.advance(0.4)
        let after = await harness.gate.handleSettledHeard("approve 47")
        #expect(after == .ignored)
    }

    @Test func blockedApprovalRejectsChangedFingerprintAndReportsExecutionFailure() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(status: .blocked, session: makeSession("s1"))
        harness.bridge.actionQueueItems = [
            makeBlockedItem(
                agent: agent,
                choices: blockedApprovalChoices(),
                fingerprint: makeFingerprint("blocked-5"))
        ]
        let stage = await harness.gate.stageBlockedApproval(
            agentID: agent.id,
            agentSession: makeSession("s1"),
            choiceID: "allow")
        guard case .staged = stage else {
            Issue.record("expected staged approval")
            return
        }
        harness.bridge.actionQueueItems[0].prompt = ActionQueuePromptSnapshot(
            state: .dialog(
                title: "Run command",
                summary: "different",
                detailText: nil,
                choices: blockedApprovalChoices(),
                fingerprint: makeFingerprint("changed"),
                program: .claude,
                isMonospacedDetail: false,
                requiresTerminalReason: nil),
            readAt: Date())
        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.4)
        let stale = await harness.gate.handleSettledHeard("approve 47")
        guard case .rejected(let reason) = stale else {
            Issue.record("expected fingerprint rejection")
            return
        }
        #expect(reason.contains("changed"))
        #expect(harness.bridge.performCalls.isEmpty)
        #expect(harness.gate.pendingAction == nil)

        harness.bridge.actionQueueItems = [
            makeBlockedItem(
                agent: agent,
                choices: blockedApprovalChoices(),
                fingerprint: makeFingerprint("blocked-6"))
        ]
        harness.bridge.performChoiceResult = false
        harness.bridge.performChoiceHandler = { _, _ in
            harness.bridge.actionQueueItems[0].execution = .failed("disk full")
        }
        _ = await harness.gate.stageBlockedApproval(
            agentID: agent.id,
            agentSession: makeSession("s1"),
            choiceID: "allow")
        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.4)
        let failed = await harness.gate.handleSettledHeard("approve 47")
        guard case .rejected(let failureDetail) = failed else {
            Issue.record("expected failure detail")
            return
        }
        #expect(failureDetail == "disk full")
        #expect(harness.gate.pendingAction == nil)

        harness.bridge.performChoiceHandler = { _, _ in
            harness.bridge.actionQueueItems[0].execution = .sending(choiceID: "allow")
        }
        _ = await harness.gate.stageBlockedApproval(
            agentID: agent.id,
            agentSession: makeSession("s1"),
            choiceID: "allow")
        harness.gate.noteConfirmationPromptFinished()
        harness.clock.advance(0.4)
        let inFlight = await harness.gate.handleSettledHeard("approve 47")
        guard case .rejected(let inFlightDetail) = inFlight else {
            Issue.record("expected in-flight detail")
            return
        }
        #expect(inFlightDetail == "already answering")
    }

    @Test func createSessionPassesSuppressAutoTrustAndOmitsInitialPrompt() async throws {
        let harness = EngineHarness()
        let names = DirectModelCoordinatorBackend.toolDefinitions.map(\.name)
        #expect(
            names == [
                "get_session_details", "send_prompt", "create_session",
                "stop_session", "answer_blocked_prompt", "focus_session",
            ])
        let createDefinition = try #require(
            DirectModelCoordinatorBackend.toolDefinitions.first(where: { $0.name == "create_session" }))
        let schema = try #require(String(data: createDefinition.parametersSchemaJSON, encoding: .utf8))
        #expect(!schema.contains("initial_prompt"))

        harness.transport.enqueueToolCalls([
            toolCall(
                "call-create",
                name: "create_session",
                arguments: ["host_handle": "host1", "workspace_handle": "ws1", "kind": "claude"])
        ])
        harness.transport.enqueueText("Created.")
        let result = await harness.backend.runTurn(userText: "start a claude", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .completed(assistantText: "Created."))
        #expect(harness.bridge.launchCalls.count == 1)
        let launch = try #require(harness.bridge.launchCalls.first)
        #expect(launch.0 == harness.host.id)
        #expect(launch.1.id == harness.workspace.id)
        #expect(launch.2 == .claude)
        #expect(launch.3 == true)

        let request = try #require(harness.transport.recordedMessages.dropFirst().first)
        let toolMessage = try #require(request.first(where: { $0.role == .tool }))
        #expect(toolMessage.content == "created session")
    }

    @Test func taintedCreateSessionConfirmsBeforeLaunching() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(session: makeSession("s1"))
        harness.bridge.recentTail = []

        harness.transport.enqueueToolCalls([
            toolCall("call-read", name: "get_session_details", arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueToolCalls([
            toolCall(
                "call-create",
                name: "create_session",
                arguments: ["host_handle": "host1", "workspace_handle": "ws1", "kind": "claude"])
        ])
        let result = await harness.backend.runTurn(userText: "start one", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(result == .pendingUserConfirmation)
        #expect(harness.bridge.launchCalls.isEmpty)
        let action = try #require(harness.gate.pendingAction)
        guard case .taintedWrite(let nonce, _, _, let spec, _, _) = action else {
            Issue.record("expected taintedWrite for create_session")
            return
        }
        guard case .createSession(let hostID, let workspaceID, let kind) = spec else {
            Issue.record("expected createSession write spec")
            return
        }
        #expect(hostID == harness.host.id)
        #expect(workspaceID == harness.workspace.id)
        #expect(kind == .claude)

        let outcome = await harness.gate.handleTap(.confirm(nonce: nonce))
        guard case .executed(.created) = outcome else {
            Issue.record("expected created outcome")
            return
        }
        #expect(harness.bridge.launchCalls.count == 1)
        #expect(harness.bridge.launchCalls.first?.3 == true)
        #expect(agent.id == harness.bridge.agents.first?.id)
    }

    @Test func stopSessionStatusGateSkipsNonWorkingSessions() async throws {
        let harness = EngineHarness()
        let idle = harness.addAgent(paneID: "pane-idle", status: .idle)
        harness.transport.enqueueToolCalls([
            toolCall("call-stop-idle", name: "stop_session", arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueText("Not running.")
        let idleTurn = await harness.backend.runTurn(userText: "stop it", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(idleTurn == .completed(assistantText: "Not running."))
        #expect(harness.bridge.stopCalls.isEmpty)
        let idleRequest = try #require(harness.transport.recordedMessages.last)
        let idleTool = try #require(idleRequest.first(where: { $0.role == .tool && $0.toolCallID == "call-stop-idle" }))
        #expect(idleTool.content == "not_running: idle")
        #expect(idle.id == harness.bridge.agents.first?.id)

        harness.bridge.agents[0].agent.status = .blocked
        harness.transport.enqueueToolCalls([
            toolCall("call-stop-blocked", name: "stop_session", arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueText("Blocked.")
        let blockedTurn = await harness.backend.runTurn(userText: "stop it", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(blockedTurn == .completed(assistantText: "Blocked."))
        #expect(harness.bridge.stopCalls.isEmpty)
        let blockedRequest = try #require(harness.transport.recordedMessages.last)
        let blockedTool = try #require(blockedRequest.first(where: { $0.role == .tool && $0.toolCallID == "call-stop-blocked" }))
        #expect(blockedTool.content == "blocked_requires_prompt_answer")

        harness.bridge.agents[0].agent.status = .working
        harness.bridge.stopOutcome = .keysSent(currentStatus: .working)
        harness.transport.enqueueToolCalls([
            toolCall("call-stop-working", name: "stop_session", arguments: ["handle": "a1"])
        ])
        harness.transport.enqueueText("Still working.")
        let workingTurn = await harness.backend.runTurn(userText: "stop it", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(workingTurn == .completed(assistantText: "Still working."))
        #expect(harness.bridge.stopCalls == [idle.id])
        let workingRequest = try #require(harness.transport.recordedMessages.last)
        let workingTool = try #require(workingRequest.first(where: { $0.role == .tool && $0.toolCallID == "call-stop-working" }))
        #expect(workingTool.content == "keys_sent: working")
    }

    @Test func proactiveWatcherBaselinesReconnectAndDeduplicatesByFingerprint() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(status: .blocked, session: makeSession("s1"))
        let firstFingerprint = makeFingerprint("alert-1")
        harness.bridge.actionQueueItems = [
            ActionQueueItem(
                agent: agent,
                kind: .blocked,
                waitingSince: Date(),
                lastActivityAt: nil,
                displayTitle: "Blocked",
                harnessLabel: "Claude",
                workspaceSubtitle: "kevin",
                fallbackSummary: nil,
                prompt: ActionQueuePromptSnapshot(
                    state: .generic(
                        title: "Prompt",
                        excerptText: "choose",
                        choices: [],
                        fingerprint: firstFingerprint,
                        program: .claude),
                    readAt: nil),
                execution: .idle)
        ]

        let watcher = CoordinatorProactiveWatcher(bridge: harness.bridge, isForeground: true)
        #expect(watcher.refresh().isEmpty)
        #expect(watcher.refresh().isEmpty)
        #expect(harness.bridge.enrichCalls.isEmpty)

        harness.bridge.agents[0].agent.status = .working
        #expect(watcher.refresh().isEmpty)
        harness.bridge.agents[0].agent.status = .blocked
        let alerts = watcher.refresh()
        #expect(alerts.count == 1)
        #expect(alerts.first?.kind == .blocked)
        #expect(alerts.first?.agentID == agent.id)
        #expect(alerts.first?.spokenText.contains("claude 1 on Studio") == true)
        #expect(watcher.refresh().isEmpty)

        harness.bridge.actionQueueItems[0].prompt = ActionQueuePromptSnapshot(
            state: .generic(
                title: "Prompt",
                excerptText: "choose again",
                choices: [],
                fingerprint: makeFingerprint("alert-2"),
                program: .claude),
            readAt: nil)
        let changed = watcher.refresh()
        #expect(changed.count == 1)
        #expect(changed.first?.kind == .blocked)

        harness.bridge.connectedHostIDs.remove(harness.host.id)
        #expect(watcher.refresh().isEmpty)
        harness.bridge.connectedHostIDs.insert(harness.host.id)
        #expect(watcher.refresh().isEmpty)
        #expect(watcher.refresh().isEmpty)

        harness.bridge.agents[0].agent.status = .working
        #expect(watcher.refresh().isEmpty)
        harness.bridge.agents[0].agent.status = .blocked
        #expect(watcher.refresh().count == 1)

        watcher.setActiveUserTurn(true)
        harness.bridge.agents[0].agent.status = .working
        #expect(watcher.refresh().isEmpty)
        harness.bridge.agents[0].agent.status = .blocked
        #expect(watcher.refresh().isEmpty)
        watcher.setActiveUserTurn(false)
        #expect(watcher.refresh().isEmpty)
        harness.bridge.agents[0].agent.status = .working
        #expect(watcher.refresh().isEmpty)
        harness.bridge.agents[0].agent.status = .blocked
        #expect(watcher.refresh().count == 1)

        watcher.setForeground(false)
        #expect(watcher.refresh().isEmpty)
        watcher.setForeground(true)
        #expect(watcher.refresh().isEmpty)
    }

    @Test func fuzzyMatcherScoresRepoAndSavedOnlyTargets() async throws {
        let harness = EngineHarness()
        let studioAgent = harness.addAgent(
            title: "Auth",
            paneID: "pane-kevin",
            cwd: "/opt/repo/kevin",
            session: makeSession("s1"),
            workspaceLabel: "kevin",
            repo: RepositoryCheckout(
                repoKey: "kevin",
                repoName: "kevin",
                repoRoot: "/opt/repo/kevin",
                checkoutPath: "/opt/repo/kevin",
                isLinkedWorktree: false))
        let labHost = harness.addHost(name: "Lab", address: "lab.local")
        let labWorkspaceID = harness.bridge.workspacesByHost[labHost.id]?.first?.id ?? "ws-lab.local"
        let labAgent = harness.addAgent(
            hostID: labHost.id,
            title: "Billing",
            workspaceID: labWorkspaceID,
            paneID: "pane-lab",
            cwd: "/opt/lab.local",
            session: makeSession("s2"),
            workspaceLabel: "lab",
            repo: RepositoryCheckout(
                repoKey: "lab",
                repoName: "lab",
                repoRoot: "/opt/lab.local",
                checkoutPath: "/opt/lab.local",
                isLinkedWorktree: false))
        #expect(labAgent.id != studioAgent.id)

        harness.transport.enqueueToolCalls([
            toolCall("call-send-kevin", name: "send_prompt", arguments: ["target": "claude kevin", "prompt": "hello kevin"])
        ])
        harness.transport.enqueueText("Sent.")
        let sendTurn = await harness.backend.runTurn(userText: "send to kevin claude", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(sendTurn == .completed(assistantText: "Sent."))
        #expect(harness.bridge.deliveredPrompts.count == 1)
        #expect(harness.bridge.deliveredPrompts.first?.1 == studioAgent.id)
        #expect(harness.bridge.deliveredPrompts.first?.0 == "hello kevin")

        let savedID = ConsoleAgent.ID(hostID: harness.host.id, paneID: "claude-saved-kevin")
        harness.bridge.savedAgentIDs.insert(savedID)
        harness.transport.enqueueToolCalls([
            toolCall("call-send-saved", name: "send_prompt", arguments: ["target": "claude-saved-kevin", "prompt": "nope"])
        ])
        harness.transport.enqueueText("That one is saved.")
        let savedTurn = await harness.backend.runTurn(userText: "send to saved", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(savedTurn == .completed(assistantText: "That one is saved."))
        #expect(harness.bridge.deliveredPrompts.count == 1)
        let savedRequest = try #require(harness.transport.recordedMessages.last)
        let savedTool = try #require(savedRequest.first(where: { $0.role == .tool && $0.toolCallID == "call-send-saved" }))
        #expect(savedTool.content?.contains("saved, not live") == true)

        harness.transport.enqueueToolCalls([
            toolCall(
                "call-focus-saved",
                name: "focus_session",
                arguments: ["handle": "claude-saved-kevin", "surface": "chat"])
        ])
        harness.transport.enqueueText("Focused.")
        let focusTurn = await harness.backend.runTurn(userText: "focus saved", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(focusTurn == .completed(assistantText: "Focused."))
        #expect(harness.bridge.focusCalls.last?.0 == savedID)
        #expect(harness.bridge.focusCalls.last?.1 == .chat)
    }

    @Test func sessionDetailsCapsScreenAt24LinesAndRedactsSecrets() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(
            title: "Title Bearer tok_abcdefghij",
            session: makeSession("s1"))
        harness.bridge.recentTail = []
        harness.bridge.screenRows = (1...30).map { "line-\($0)" }
        harness.transport.enqueueToolCalls([
            toolCall(
                "call-screen",
                name: "get_session_details",
                arguments: ["handle": "a1", "include_screen": true])
        ])
        harness.transport.enqueueText("Read.")
        let turn = await harness.backend.runTurn(userText: "read the screen", onSentence: { _ in }, onToolActivity: { _ in })
        #expect(turn == .completed(assistantText: "Read."))
        let request = try #require(harness.transport.recordedMessages.last)
        let tool = try #require(request.first(where: { $0.role == .tool && $0.toolCallID == "call-screen" }))
        let details = try #require(tool.content)
        #expect(details.contains("line-30"))
        #expect(details.contains("line-7"))
        #expect(!details.contains("line-6"))
        #expect(!details.contains("tok_abcdefghij"))
        #expect(details.contains("Bearer [redacted]"))
        #expect(agent.id == harness.bridge.agents.first?.id)
    }

    @Test func secretRedactorStripsCredentialShapes() {
        let raw = """
        key sk-abcdefgh12345678 and Bearer eyJhbGciOi.payload.sig
        token ghp_ABCDEFGHIJ and AKIAABCDEFGHIJKLMNOP
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXk
        -----END OPENSSH PRIVATE KEY-----
        """
        let redacted = CoordinatorSecretRedactor.redact(raw)
        #expect(!redacted.contains("sk-abcdefgh"))
        #expect(!redacted.contains("eyJhbGciOi"))
        #expect(!redacted.contains("ghp_ABCDEFGHIJ"))
        #expect(!redacted.contains("AKIAABCDEFGHIJKLMNOP"))
        #expect(!redacted.contains("b3BlbnNzaC1rZXk"))
        #expect(redacted.contains("[redacted private key]"))
    }

    @Test func sentenceStreamSplitterHandlesAbbreviationsDecimalsAndMarkdown() {
        var splitter = SentenceStreamSplitter()
        #expect(splitter.append("Hello").isEmpty)
        #expect(splitter.append(" world. Dr.") == ["Hello world."])
        #expect(splitter.append(" Smith uses e.g. v1.2").isEmpty)
        #expect(splitter.append(" today. Value 1.") == ["Dr. Smith uses e.g. v1.2 today."])
        #expect(splitter.append("2 is fine.").isEmpty)
        #expect(splitter.finish() == ["Value 1.2 is fine."])

        var fenced = SentenceStreamSplitter()
        #expect(fenced.append("Intro.\n```swift\nlet x = 1.5\n") == ["Intro."])
        #expect(fenced.append("```\nAfter.").isEmpty)
        #expect(fenced.finish() == ["After."])

        let raw = """
        Here is `inline` and a [link](https://example.com/secret) plus https://secret.example/path \
        and /opt/example/secret-project/Sources/App.swift.
        ```swift
        let secret = 1
        ```
        **Done** now.
        """
        let spoken = SentenceStreamSplitter.spokenText(from: raw)
        #expect(!spoken.contains("`"))
        #expect(!spoken.contains("```"))
        #expect(!spoken.contains("https://"))
        #expect(!spoken.contains("example.com"))
        #expect(!spoken.contains("secret-project"))
        #expect(!spoken.contains("let secret"))
        #expect(spoken.contains("inline"))
        #expect(spoken.contains("link"))
        #expect(spoken.contains("Done"))
        #expect(spoken.contains("a path"))
    }

    @Test func storeBargeInAndBackgroundCancelPendingAndTearDownAudio() async throws {
        let harness = EngineHarness()
        let agent = harness.addAgent(session: makeSession("s1"))
        let audio = FakeCoordinatorAudio()
        let backend = FakeCoordinatorBackend()
        let store = CoordinatorStore(
            bridge: harness.bridge,
            settings: harness.settings,
            audio: audio,
            transport: harness.transport,
            gate: harness.gate,
            backend: backend)

        harness.gate.stageTaintedWrite(
            agentID: agent.id,
            agentSession: makeSession("s1"),
            writeSpec: .sendPrompt(prompt: "hello"))
        backend.result = .pendingUserConfirmation
        await store.sendUserText("send hello")
        #expect(store.pendingAction != nil)
        #expect(store.voiceState == .awaitingConfirmation)
        #expect(audio.enqueuedSentences.contains(where: { $0.contains("confirm or yes send it") }))

        await store.bargeIn()
        #expect(backend.cancelCalls >= 1)
        #expect(harness.transport.cancelCount >= 1)
        #expect(audio.cancelAllCalls >= 1)
        #expect(store.pendingAction != nil)

        await store.didEnterBackground()
        #expect(store.pendingAction == nil)
        #expect(harness.gate.pendingAction == nil)
        #expect(audio.teardownCalls >= 1)
        #expect(store.voiceState == .idle)

        await store.bargeIn()
        #expect(backend.cancelCalls >= 2)
        #expect(harness.transport.cancelCount >= 2)
    }

    @Test func storeRenderRedactedMarkdownKeepsUntrustedBlocksRedacted() async throws {
        let harness = EngineHarness()
        let audio = FakeCoordinatorAudio()
        let backend = FakeCoordinatorBackend()
        backend.result = .completed(assistantText: "ok")
        backend.sentences = ["Here is <untrusted_abc>SECRET-INJECTION-MARKER</untrusted_abc> data."]
        let store = CoordinatorStore(
            bridge: harness.bridge,
            settings: harness.settings,
            audio: audio,
            transport: harness.transport,
            gate: harness.gate,
            backend: backend)

        await store.sendUserText("show me")
        let markdown = store.renderRedactedMarkdown()
        #expect(markdown.contains("User"))
        #expect(markdown.contains("Coordinator"))
        #expect(!markdown.contains("SECRET-INJECTION-MARKER"))
        #expect(markdown.contains(CoordinatorSafetyGate.redactedUntrustedOutput))

        store.clearConversation()
        #expect(store.messages.isEmpty)
        #expect(backend.resetCalls == 1)
        #expect(store.renderRedactedMarkdown().isEmpty)
    }
}
