import Foundation
import Testing

@testable import Heeler

@Suite("Unified Agent Launch & Account Aliases")
struct UnifiedAgentLaunchTests {
    @Test func discoveryParsesExecutableAndConfigDirAliasesWithExecPriority() throws {
        let nonce = "testnonce"
        let output = """
            noise before marker
            __HEELER_AGENTS_BEGIN_\(nonce)
            agent claude
            agent agy
            agent codex
            agent omp
            alias claude claude-rush env /Users/dev/.claude-rush
            alias claude claude-rush exec claude-rush
            alias claude claude-sigint exec claude-sigint
            alias claude claude-ccr env /Users/dev/.claude-ccr
            alias agy agy-sigint exec agy-sigint
            alias codex codex-v12 env /Users/dev/.codex-v12
            alias claude bad/name exec bad/name
            alias unknown foo exec foo
            version 2.2.5
            __HEELER_AGENTS_END_\(nonce)
            """
        let installed = try HerdrCoreLaunch.installedAgents(stdout: Data(output.utf8), nonce: nonce)
        #expect(installed.kinds == [.claude, .codex, .antigravity, .omp])
        #expect(installed.openCodeVersion == "2.2.5")

        let rush = installed.aliases.first(where: { $0.name == "claude-rush" })
        #expect(rush?.kind == .claude)
        #expect(rush?.mechanism == .executable("claude-rush"))

        let sigint = installed.aliases.first(where: { $0.name == "claude-sigint" })
        #expect(sigint?.mechanism == .executable("claude-sigint"))

        let agySigint = installed.aliases.first(where: { $0.name == "agy-sigint" })
        #expect(agySigint?.kind == .antigravity)
        #expect(agySigint?.mechanism == .executable("agy-sigint"))

        let ccr = installed.aliases.first(where: { $0.name == "claude-ccr" })
        #expect(ccr?.mechanism == .configDirectory(path: "/Users/dev/.claude-ccr", variable: "CLAUDE_CONFIG_DIR"))

        let codexV12 = installed.aliases.first(where: { $0.name == "codex-v12" })
        #expect(codexV12?.kind == .codex)
        #expect(codexV12?.mechanism == .configDirectory(path: "/Users/dev/.codex-v12", variable: "CODEX_HOME"))

        #expect(!installed.aliases.contains(where: { $0.name == "bad/name" }))
        #expect(!installed.aliases.contains(where: { $0.name == "foo" }))
    }

    @Test func builderAppliesExecutableAliasModelAndOMPNoAdvisorOverlay() throws {
        let rushAlias = AgentAccountAlias(kind: .claude, name: "claude-rush", mechanism: .executable("claude-rush"))
        let claudeSpec = AgentHarnessLaunchSpec(
            kind: .claude,
            name: "claude-rush",
            accountAlias: rushAlias,
            model: "claude-opus-4-6",
            extraArguments: ["--verbose"],
            workspaceID: "ws-1",
            cwd: "/Users/dev/repo",
            tabLabel: "⚡️ Kev Coordinator")
        let claudeReq = try AgentLaunchBuilder.buildRequest(claudeSpec, home: "/Users/dev", accountVariable: "CLAUDE_CONFIG_DIR")
        #expect(claudeReq.executableOverride == "claude-rush")
        #expect(claudeReq.arguments == ["--model", "claude-opus-4-6", "--verbose"])
        #expect(claudeReq.tabLabel == "⚡️ Kev Coordinator")

        let started = HerdrCoreLaunch.agentStart(
            kind: .claude,
            arguments: claudeReq.arguments,
            environment: claudeReq.environment,
            openCodeVersion: nil,
            executableOverride: claudeReq.executableOverride)
        #expect(started.program.first == "claude-rush")
        #expect(started.program.contains("--model"))
        #expect(started.program.contains("claude-opus-4-6"))

        let ompSpec = AgentHarnessLaunchSpec(
            kind: .omp,
            name: "kev-coordinator",
            model: "claude-sonnet-4-6",
            ompConfigOverlayPath: "/Users/dev/.cache/kevin/omp-coordinator-no-advisor.yml",
            extraArguments: ["--thinking", "low"])
        let ompReq = try AgentLaunchBuilder.buildRequest(ompSpec, home: "/Users/dev", accountVariable: nil)
        #expect(ompReq.executableOverride == nil)
        #expect(
            ompReq.arguments == [
                "--model", "claude-sonnet-4-6",
                "--config", "/Users/dev/.cache/kevin/omp-coordinator-no-advisor.yml",
                "--thinking", "low",
            ])

        let codexAlias = AgentAccountAlias(
            kind: .codex,
            name: "codex-v12",
            mechanism: .configDirectory(path: "~/.codex-v12", variable: nil))
        let codexSpec = AgentHarnessLaunchSpec(
            kind: .codex,
            name: "codex-v12",
            accountAlias: codexAlias,
            model: "gpt-5.4")
        let codexReq = try AgentLaunchBuilder.buildRequest(codexSpec, home: "/Users/dev", accountVariable: "CODEX_HOME")
        #expect(codexReq.arguments == ["-m", "gpt-5.4"])
        #expect(codexReq.environment["CODEX_HOME"] == "/Users/dev/.codex-v12")
    }

    @Test func builderSkipsDuplicateModelAndConfigFlagsAndRejectsUnsafeAliases() throws {
        let ompWithManualFlags = AgentHarnessLaunchSpec(
            kind: .omp,
            name: "kev",
            model: "ignored-model",
            ompConfigOverlayPath: "/Users/dev/.cache/kevin/omp-coordinator-no-advisor.yml",
            extraArguments: ["--model=custom", "--config=/tmp/custom.yml"])
        let req = try AgentLaunchBuilder.buildRequest(ompWithManualFlags, home: "/Users/dev", accountVariable: nil)
        #expect(req.arguments == ["--model=custom", "--config=/tmp/custom.yml"])

        let unsafe = AgentHarnessLaunchSpec(
            kind: .claude,
            name: "bad",
            customExecutableOverride: "../claude-rush;rm -rf /")
        #expect(throws: AgentLaunchBuilder.Problem.invalidExecutableAlias("../claude-rush;rm -rf /")) {
            try AgentLaunchBuilder.buildRequest(unsafe, home: "/Users/dev", accountVariable: nil)
        }
    }

    @Test @MainActor func startAgentStoreDiscoversSelectsAndSubmitsAccountAlias() async {
        let host = Host(name: "Dunkin", address: "dunkin.local", username: "dev", serverKind: .cmux)
        let workspace = ConsoleWorkspace(
            id: "ws-1",
            label: "Kevin",
            order: 0,
            checkoutPath: "/Users/dev/git/kevin",
            launchDirectory: "/Users/dev/git/kevin")
        let rush = AgentAccountAlias(kind: .claude, name: "claude-rush", mechanism: .executable("claude-rush"))
        let sigint = AgentAccountAlias(kind: .claude, name: "claude-sigint", mechanism: .executable("claude-sigint"))
        var submittedRequest: AgentLaunchRequest?

        let suiteName = "UnifiedLaunchStartAgent-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = StartAgentStore(
            hosts: [host],
            workspaces: { _ in [workspace] },
            existingAgentNames: { _ in [] },
            discoverAgentKinds: { _ in [.claude, .omp] },
            discoverAgentDiscovery: { _ in
                HerdrCoreLaunch.InstalledAgents(kinds: [.claude, .omp], openCodeVersion: nil, aliases: [rush, sigint])
            },
            remoteHome: { _ in "/Users/dev" },
            start: { request, _, _ in
                submittedRequest = request
                return Agent(
                    terminalID: "p1", kind: request.kind, title: request.name, status: .idle,
                    workspaceID: "ws-1", tabID: "p1", paneID: "p1", cwd: "/Users/dev/git/kevin",
                    revision: 1, name: request.name)
            },
            awaitAgentVisible: { _ in },
            recents: RecentLaunchStore(defaults: defaults))

        await store.discoverAgents()
        #expect(store.selectedAgentKind == SupportedAgentKind.claude)
        #expect(store.selectedAgentAliases.map { $0.name } == ["claude-rush", "claude-sigint"])

        store.selectedAccountAliasID = rush.id
        #expect(store.defaultAgentName == "claude-rush")

        await store.submit()
        #expect(submittedRequest?.executableOverride == "claude-rush")
        #expect(submittedRequest?.kind == "claude")
        #expect(RecentLaunchStore(defaults: defaults).accountAliasName(for: .claude) == "claude-rush")
    }
}

@MainActor
private final class FakeHarnessBridge: CoordinatorConsoleBridge {
    var hosts: [Host] = []
    var connectedHostIDs: Set<Host.ID> = []
    var agents: [ConsoleAgent] = []
    var savedAgentIDs: Set<ConsoleAgent.ID> = []
    var workspacesByHost: [Host.ID: [ConsoleWorkspace]] = [:]
    var actionQueueItems: [ActionQueueItem] = []

    var launchedConfigs: [CoordinatorHostSessionLaunchConfig] = []
    var deliveredPrompts: [(String, ConsoleAgent.ID)] = []
    var stopCalls: [ConsoleAgent.ID] = []
    var observingCount = 0
    var snapshotsByAgent: [ConsoleAgent.ID: [CoordinatorHostSessionSnapshot]] = [:]
    var snapshotCursor: [ConsoleAgent.ID: Int] = [:]
    var transcriptPageByAgent: [ConsoleAgent.ID: CoordinatorTranscriptPage] = [:]
    var launchHandler: ((CoordinatorHostSessionLaunchConfig) async throws -> ConsoleAgent.ID)?

    func capabilities(for _: Host.ID) -> HostCapabilities { HostCapabilities(serverKind: .cmux) }
    func offersPortPreview(for _: Host.ID) -> Bool { false }
    func portPreviewLink(for _: Host.ID) -> PortPreviewLink? { nil }
    func refreshActionQueue() {}
    func enrichActionQueue(agentID _: ConsoleAgent.ID, force _: Bool) async {}
    func isActionQueueHostReady(for _: Host.ID) -> Bool { true }
    func canAnswerInline(agent _: ConsoleAgent) -> Bool { true }
    func performActionQueueChoice(agentID _: ConsoleAgent.ID, choice _: ActionQueueChoice) async -> Bool { false }
    func isLocallyDismissedInActionQueue(_ _: ConsoleAgent.ID) -> Bool { false }
    func recentChatTail(for _: ConsoleAgent.ID, maxEntries _: Int, maxBytes _: Int) -> [CoordinatorTranscriptSnippet]? { nil }
    func readAgentScreen(for _: ConsoleAgent) async throws -> ANSIScreen { ANSIScreen(rows: []) }

    func deliverAgentPrompt(_ prompt: String, to agentID: ConsoleAgent.ID) async -> AgentDeliveryOutcome {
        deliveredPrompts.append((prompt, agentID))
        return .sent(agentID)
    }

    func launchAgentSession(
        on _: Host.ID, workspace _: ConsoleWorkspace, kind _: SupportedAgentKind, suppressAutoTrust _: Bool
    ) async throws -> ConsoleAgent.ID {
        throw TransportError.cancelled
    }

    func stopAgent(_ agentID: ConsoleAgent.ID) async -> AgentStopOutcome {
        stopCalls.append(agentID)
        return .stopped
    }

    func focusAgent(_ _: ConsoleAgent.ID, surface _: AgentDetailSurface?) {}

    func launchCoordinatorHostSession(_ config: CoordinatorHostSessionLaunchConfig) async throws -> ConsoleAgent.ID {
        launchedConfigs.append(config)
        if let launchHandler {
            return try await launchHandler(config)
        }
        let id = ConsoleAgent.ID(hostID: config.hostID, paneID: "pane-kev-1")
        let agent = ConsoleAgent(
            hostID: config.hostID,
            hostName: "Dunkin",
            agent: Agent(
                terminalID: id.paneID, kind: config.harness.rawValue, title: config.sessionTitle,
                status: .idle, workspaceID: "ws-kev", tabID: id.paneID, paneID: id.paneID,
                cwd: "/Users/dev", revision: 1, name: "kev-coordinator"),
            workspaceLabel: config.sessionTitle,
            repositoryCheckout: nil)
        agents.append(agent)
        return id
    }

    var deliveredBugs: [String] = []

    func deliverBugReportPrompt(_ note: String) async -> Bool {
        deliveredBugs.append(note)
        return true
    }

    func beginObservingHostSession(_ _: ConsoleAgent.ID) -> UUID? {
        observingCount += 1
        return UUID()
    }

    func endObservingHostSession(_ _: ConsoleAgent.ID, viewerID _: UUID) {
        observingCount = max(0, observingCount - 1)
    }

    func snapshotHostSession(_ agentID: ConsoleAgent.ID) -> CoordinatorHostSessionSnapshot? {
        guard let sequence = snapshotsByAgent[agentID], !sequence.isEmpty else { return nil }
        let idx = snapshotCursor[agentID] ?? 0
        let clamped = min(idx, sequence.count - 1)
        snapshotCursor[agentID] = idx + 1
        return sequence[clamped]
    }

    var transcriptLoadHook: (@MainActor () async -> Void)?

    func loadSessionTranscript(
        for agentID: ConsoleAgent.ID,
        offset _: Int?,
        limit _: Int,
        maxBytes _: Int,
        includeTools _: Bool,
        includeReasoning _: Bool
    ) async -> CoordinatorTranscriptPage? {
        if let hook = transcriptLoadHook {
            await hook()
        }
        return transcriptPageByAgent[agentID]
    }
}

@MainActor
private final class FakeHarnessSettings: CoordinatorSettingsReading {
    var snapshot: CoordinatorSettingsSnapshot

    init(snapshot: CoordinatorSettingsSnapshot) {
        self.snapshot = snapshot
    }

    func apiKey(for _: String) -> String? { nil }
    func hasConsent(for _: String) -> Bool { true }
    func setHostSessionPinnedPaneID(_ paneID: String?) {
        snapshot.hostSessionPinnedPaneID = paneID
    }
}

@Suite("Harness Coordinator Backend")
struct HarnessCoordinatorBackendTests {
    @Test @MainActor func launchesStreamsSentencesAndReusesPinnedSession() async {
        let host = Host(name: "Dunkin", address: "dunkin.local", username: "dev", serverKind: .cmux)
        let bridge = FakeHarnessBridge()
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]

        var snap = CoordinatorSettingsSnapshot.default
        snap.isEnabled = true
        snap.backendMode = .hostSession
        snap.hostSessionHostID = host.id
        snap.hostSessionHarness = .omp
        snap.hostSessionModel = "claude-sonnet-4-6"
        snap.hostSessionDisableAdvisor = true
        let settings = FakeHarnessSettings(snapshot: snap)

        let sessionID = ConsoleAgent.ID(hostID: host.id, paneID: "pane-kev-1")
        bridge.snapshotsByAgent[sessionID] = [
            // Boot follow check + baseline snapshot (empty)
            CoordinatorHostSessionSnapshot(status: .idle, isFollowing: true, entries: [], blockedPrompt: nil),
            CoordinatorHostSessionSnapshot(status: .idle, isFollowing: true, entries: [], blockedPrompt: nil),
            // Tool running
            CoordinatorHostSessionSnapshot(
                status: .working,
                isFollowing: true,
                entries: [
                    CoordinatorHostSessionEntry(id: "u1", kind: .user, text: "status?", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "t1", kind: .tool, text: "cmux: list", toolLabel: "cmux: list", isRunning: true),
                ],
                blockedPrompt: nil),
            // Streaming assistant delta 1
            CoordinatorHostSessionSnapshot(
                status: .working,
                isFollowing: true,
                entries: [
                    CoordinatorHostSessionEntry(id: "u1", kind: .user, text: "status?", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "t1", kind: .tool, text: "cmux: list", toolLabel: "cmux: list", isRunning: false),
                    CoordinatorHostSessionEntry(id: "a1", kind: .assistant, text: "All tests passed. ", toolLabel: nil, isRunning: false),
                ],
                blockedPrompt: nil),
            // Streaming assistant delta 2 + idle
            CoordinatorHostSessionSnapshot(
                status: .idle,
                isFollowing: true,
                entries: [
                    CoordinatorHostSessionEntry(id: "u1", kind: .user, text: "status?", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "t1", kind: .tool, text: "cmux: list", toolLabel: "cmux: list", isRunning: false),
                    CoordinatorHostSessionEntry(
                        id: "a1", kind: .assistant,
                        text: "All tests passed. Ready to ship.", toolLabel: nil, isRunning: false),
                ],
                blockedPrompt: nil),
        ]

        let backend = HarnessCoordinatorBackend(
            bridge: bridge,
            settings: settings,
            pollInterval: .milliseconds(5),
            turnTimeout: .seconds(5),
            initialActivityGrace: .milliseconds(50),
            idleSettleWindow: .milliseconds(10))

        var deltas: [String] = []
        var sentences: [String] = []
        var activities: [String] = []

        let result = await backend.runTurn(
            userText: "What's the status?",
            onTextDelta: { deltas.append($0) },
            onSentence: { sentences.append($0) },
            onToolActivity: { activities.append($0) })

        #expect(result == .completed(assistantText: "All tests passed. Ready to ship."))
        #expect(bridge.launchedConfigs.count == 1)
        #expect(bridge.launchedConfigs[0].harness == .omp)
        #expect(bridge.launchedConfigs[0].model == "claude-sonnet-4-6")
        #expect(bridge.launchedConfigs[0].disableAdvisor == true)
        #expect(bridge.launchedConfigs[0].sessionTitle == "⚡️ Kev Coordinator")
        #expect(settings.snapshot.hostSessionPinnedPaneID == "pane-kev-1")
        #expect(bridge.deliveredPrompts.count == 1)
        #expect(bridge.deliveredPrompts[0].0.contains(HarnessCoordinatorBackend.preambleStartTag))
        #expect(deltas.joined() == "All tests passed. Ready to ship.")
        #expect(sentences == ["All tests passed.", "Ready to ship."])
        #expect(activities.contains("cmux: list"))
        #expect(bridge.observingCount == 0)

        // Second turn reuses the pinned session and omits the one-time preamble.
        bridge.snapshotsByAgent[sessionID] = [
            CoordinatorHostSessionSnapshot(
                status: .idle,
                isFollowing: true,
                entries: [
                    CoordinatorHostSessionEntry(id: "u1", kind: .user, text: "status?", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "a1", kind: .assistant, text: "All tests passed. Ready to ship.", toolLabel: nil, isRunning: false),
                ],
                blockedPrompt: nil),
            CoordinatorHostSessionSnapshot(
                status: .idle,
                isFollowing: true,
                entries: [
                    CoordinatorHostSessionEntry(id: "u1", kind: .user, text: "status?", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "a1", kind: .assistant, text: "All tests passed. Ready to ship.", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "u2", kind: .user, text: "Ship it", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "a2", kind: .assistant, text: "Shipping now.", toolLabel: nil, isRunning: false),
                ],
                blockedPrompt: nil),
        ]
        bridge.snapshotCursor[sessionID] = 0

        let second = await backend.runTurn(
            userText: "Ship it",
            onTextDelta: nil,
            onSentence: { _ in },
            onToolActivity: { _ in })

        #expect(second == .completed(assistantText: "Shipping now."))
        #expect(bridge.launchedConfigs.count == 1)
        #expect(bridge.deliveredPrompts.count == 2)
        #expect(!bridge.deliveredPrompts[1].0.contains(HarnessCoordinatorBackend.preambleStartTag))
    }

    @Test @MainActor func syncStripsPreambleAndSettingsPersistHostSessionFields() async {
        let suiteName = "HarnessSettings-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let hostID = UUID()
        let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.backendMode = .hostSession
        settings.hostSessionHostID = hostID
        settings.hostSessionHarness = .claude
        settings.hostSessionAccountAlias = "claude-rush"
        settings.hostSessionModel = "claude-opus-4-6"
        settings.hostSessionDisableAdvisor = false
        settings.hostSessionExtraArgs = "--verbose"
        settings.hostSessionPinnedPaneID = "pane-99"

        let reloaded = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        #expect(reloaded.backendMode == .hostSession)
        #expect(reloaded.hostSessionHostID == hostID)
        #expect(reloaded.hostSessionHarness == .claude)
        #expect(reloaded.hostSessionAccountAlias == "claude-rush")
        #expect(reloaded.hostSessionModel == "claude-opus-4-6")
        #expect(reloaded.hostSessionDisableAdvisor == false)
        #expect(reloaded.hostSessionExtraArgs == "--verbose")
        #expect(reloaded.hostSessionPinnedPaneID == "pane-99")

        let bridge = FakeHarnessBridge()
        let host = Host(id: hostID, name: "Dunkin", address: "dunkin.local", username: "dev", serverKind: .cmux)
        let sessionID = ConsoleAgent.ID(hostID: hostID, paneID: "pane-99")
        bridge.hosts = [host]
        bridge.connectedHostIDs = [hostID]
        bridge.agents = [
            ConsoleAgent(
                hostID: hostID,
                hostName: "Dunkin",
                agent: Agent(
                    terminalID: "pane-99", kind: "claude", title: "⚡️ Kev Coordinator",
                    status: .idle, workspaceID: "ws-1", tabID: "pane-99", paneID: "pane-99",
                    cwd: "/Users/dev", revision: 1, name: "kev-coordinator"),
                workspaceLabel: "⚡️ Kev Coordinator",
                repositoryCheckout: nil)
        ]
        let wrappedPrompt = HarnessCoordinatorBackend.composePrompt(
            userText: "Check build 135",
            attachments: [],
            settings: reloaded.snapshot,
            includePreamble: true)
        bridge.transcriptPageByAgent[sessionID] = CoordinatorTranscriptPage(
            totalEntries: 2,
            startIndex: 0,
            endIndex: 2,
            hasEarlierOnDisk: false,
            sourceNote: nil,
            entries: [
                CoordinatorTranscriptSnippet(role: "user", text: wrappedPrompt),
                CoordinatorTranscriptSnippet(role: "assistant", text: "Build 135 is uploaded."),
            ])

        let backend = HarnessCoordinatorBackend(bridge: bridge, settings: reloaded)
        let synced = await backend.syncMessagesFromLinkedSession()
        #expect(synced?.count == 2)
        #expect(synced?[0].role == .user)
        #expect(synced?[0].text == "Check build 135")
        #expect(synced?[1].role == .assistant)
        #expect(synced?[1].text == "Build 135 is uploaded.")
    }

    @Test func pronunciationNormalizesOmpAndEngineeringTerms() {
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech("Your omp session on cmux is idle.") == "Your O M P session on C mux is idle.")
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech("Check tmux, herdr, and agy-sigint.") == "Check T mux, herder, and aggie sigint.")
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech("CI/CD passed for PR #42 on SQLite FTS5.") == "C I C D passed for P R number 42 on sequel lite F T S 5.")
        #expect(CoordinatorSpeechPronunciation.normalizeForSpeech("Run `omp` over SSH using JSON.") == "Run O M P over S S H using jay-son.")
    }

    @Test func vadAdaptiveNoiseFloorRejectsSteadyRoadNoiseWhileDetectingSpeech() {
        var vad = CoordinatorVAD()
        vad.configuration.allowsVoiceBargeIn = true
        vad.beginListening()

        // Simulate steady car cabin road hum (~0.03 RMS, above base 0.02 threshold).
        let roadNoise = Self.pcmChunk(amplitude: 1000, duration: 0.1)
        var t = 0.0
        for _ in 0..<25 {
            _ = vad.process(pcm: roadNoise, at: t)
            t += 0.1
        }
        #expect(vad.noiseFloorRMS > 0.015)

        // Start speaking: steady road hum must NOT trigger barge-in.
        vad.beginSpeaking(at: t)
        t += 0.2
        for _ in 0..<6 {
            let out = vad.process(pcm: roadNoise, at: t)
            #expect(!out.bargeInTriggered)
            t += 0.1
        }

        // Clear human speech (~0.18 RMS >> 2.5x noise floor) triggers barge-in cleanly.
        let humanVoice = Self.pcmChunk(amplitude: 6000, duration: 0.08)
        let first = vad.process(pcm: humanVoice, at: t)
        #expect(!first.bargeInTriggered)
        let second = vad.process(pcm: humanVoice, at: t + 0.08)
        #expect(second.bargeInTriggered)
    }

    @Test @MainActor func directModelBackendKeepsSystemPromptStableForKVCacheAcrossTurns() async {
        final class RecordingTransport: StudioTransport, @unchecked Sendable {
            var recordedMessages: [[StudioChatMessage]] = []

            func listModels() async throws -> [StudioModelInfo] { [] }
            func streamChat(
                messages: [StudioChatMessage],
                tools _: [StudioToolDefinition],
                model _: String,
                disableReasoning _: Bool,
                onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
            ) async throws {
                recordedMessages.append(messages)
                await onEvent(.textDelta("OK."))
                await onEvent(.finished(finishReason: "stop"))
            }
            func transcribeAudio(wavData _: Data, model _: String, prompt _: String?) async throws -> String { "" }
            func synthesizeSpeech(text _: String, model _: String, voice _: String, speed _: Double) async throws -> Data { Data() }
            func cancelInFlightRequests() async {}
        }

        let host = Host(name: "Dunkin", address: "dunkin.local", username: "dev", serverKind: .cmux)
        let bridge = FakeHarnessBridge()
        bridge.hosts = [host]
        bridge.connectedHostIDs = [host.id]
        var snap = CoordinatorSettingsSnapshot.default
        snap.isEnabled = true
        snap.chatModelID = "test-model"
        let settings = FakeHarnessSettings(snapshot: snap)
        let transport = RecordingTransport()
        let gate = CoordinatorSafetyGate(bridge: bridge)
        let backend = DirectModelCoordinatorBackend(
            transport: transport,
            bridge: bridge,
            settings: settings,
            gate: gate)

        _ = await backend.runTurn(userText: "Status?", onSentence: { _ in }, onToolActivity: { _ in })

        // Mutate live world state between turns (new agent appears).
        bridge.agents.append(
            ConsoleAgent(
                hostID: host.id,
                hostName: "Dunkin",
                agent: Agent(
                    terminalID: "p2", kind: "omp", title: "New Session", status: .working,
                    workspaceID: "ws-1", tabID: "p2", paneID: "p2", cwd: "/tmp", revision: 2, name: "omp"),
                workspaceLabel: "Kevin",
                repositoryCheckout: nil))

        _ = await backend.runTurn(userText: "Any updates?", onSentence: { _ in }, onToolActivity: { _ in })

        #expect(transport.recordedMessages.count == 2)
        // System prompt (message 0) MUST remain byte-for-byte identical for KV-cache hits!
        #expect(transport.recordedMessages[0].first?.content == transport.recordedMessages[1].first?.content)
        // Fresh world snapshot rides on the current turn's user message.
        let turn2User = transport.recordedMessages[1].last(where: { $0.role == .user })?.content ?? ""
        #expect(turn2User.contains("Current world snapshot:"))
        #expect(turn2User.contains("Any updates?"))
    }

    @Test func turnTimingsSummaryFormatsMeasuredStages() {
        let timings = CoordinatorTurnTimings(sttMs: 280, llmFirstTokenMs: 740, ttsFirstChunkMs: 520, totalEndToEndMs: 1540)
        #expect(timings.summaryLine == "Total 1.54s · STT 280ms · LLM 740ms · TTS 520ms")
    }

    @Test func vadAllowsBargeInDuringEchoTailAndBriefConsonantDip() {
        var vad = CoordinatorVAD()
        vad.configuration.allowsVoiceBargeIn = true
        vad.beginListening()
        vad.beginSpeaking(at: 1.0)
        // Enter post-speech echo tail (isMuted == false, now < muteUntil)
        vad.endSpeaking(at: 1.3)

        let loud = Self.pcmChunk(amplitude: 4000, duration: 0.06)
        let dip = Self.pcmChunk(amplitude: 100, duration: 0.04)

        let out1 = vad.process(pcm: loud, at: 1.35)
        #expect(!out1.bargeInTriggered)
        // One quiet consonant frame must not reset accumulated barge-in speech duration.
        let out2 = vad.process(pcm: dip, at: 1.39)
        #expect(!out2.bargeInTriggered)
        let out3 = vad.process(pcm: loud, at: 1.45)
        #expect(out3.bargeInTriggered)
        #expect(out3.speechStarted)
    }

    @Test @MainActor func controllerAudioGateForwardsVoiceBargeInAndSilencesOnDriveModeExit() async {
        final class SpyAudio: CoordinatorAudioIO {
            var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
            var isListening = false
            var isSpeaking = false
            var voiceBargeInHistory: [Bool] = []
            var cancelAllCount = 0
            var stopSpeakingOnlyCount = 0

            func requestPermission() async -> Bool { true }
            func startListening(settings _: CoordinatorSettingsSnapshot) async throws { isListening = true }
            func stopListening() async { isListening = false }
            func enqueueSpeechSentence(_ _: String, wavData _: Data?) async { isSpeaking = true }
            func finishSpeechQueue() async {}
            func playEarcon(_ _: CoordinatorEarconKind) {}
            func setVoiceBargeInEnabled(_ enabled: Bool) { voiceBargeInHistory.append(enabled) }
            func stopSpeakingOnly() async {
                stopSpeakingOnlyCount += 1
                isSpeaking = false
            }
            func cancelAllAudio() async {
                cancelAllCount += 1
                isSpeaking = false
                isListening = false
            }
            func teardownForBackground() async {
                isSpeaking = false
                isListening = false
            }
        }

        let suiteName = "ControllerAudioGate-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        let bridge = FakeHarnessBridge()
        let spyAudio = SpyAudio()
        let router = CoordinatorTransportRouter(settings: settings, bridge: bridge)
        let controller = CoordinatorController(
            settings: settings,
            bridge: bridge,
            audio: spyAudio,
            transportRouter: router)

        controller.isCoordinatorPresented = true
        controller.driveModeDidAppear()
        await controller.store.startHandsFree()
        // Regression test: CoordinatorEnabledAudioGate MUST forward setVoiceBargeInEnabled(true)!
        #expect(spyAudio.voiceBargeInHistory.contains(true))

        // Simulate active speech, then exit Drive Mode back to Chat: must silence immediately.
        spyAudio.isSpeaking = true
        await controller.driveModeDidDisappear()
        #expect(spyAudio.cancelAllCount >= 1)
        #expect(!spyAudio.isSpeaking)
        #expect(spyAudio.voiceBargeInHistory.last == false)

        // Closing Kev while synthesis may be queued (even if isSpeaking == false) must still cancelAllAudio.
        let beforeCloseCancel = spyAudio.cancelAllCount
        await controller.coordinatorDidDisappear()
        #expect(spyAudio.cancelAllCount > beforeCloseCancel)
    }

    @Test @MainActor func systemPromptEnforcesConciseVoiceAgentSummaries() {
        let prompt = DirectModelCoordinatorBackend.systemPrompt(snapshot: "No hosts.")
        #expect(prompt.contains("Output brevity"))
        #expect(prompt.contains("idle"))
        #expect(CoordinatorPersonaDefaults.baseInstructions.contains("concise"))
    }

    @Test @MainActor func stickyHandleTableNeverReassignsRetiredHandles() {
        func makeTestAgent(hostID: Host.ID, paneID: String, displayName: String) -> ConsoleAgent {
            ConsoleAgent(
                hostID: hostID,
                hostName: "Dunkin",
                agent: Agent(
                    terminalID: paneID, kind: "omp", title: displayName,
                    status: .idle, workspaceID: "ws-1", tabID: paneID, paneID: paneID,
                    cwd: "/Users/dev", revision: 1, name: displayName),
                workspaceLabel: displayName,
                repositoryCheckout: nil)
        }
        let host = Host(name: "Dunkin", address: "dunkin.local", username: "dev", serverKind: .cmux)
        let first = makeTestAgent(hostID: host.id, paneID: "pane-1", displayName: "kevin")
        let second = makeTestAgent(hostID: host.id, paneID: "pane-2", displayName: "omp-vault")
        let table = CoordinatorHandleTable()

        let h1 = table.handle(for: first)
        let h2 = table.handle(for: second)
        #expect(h1 == "a1")
        #expect(h2 == "a2")

        // Even when first disappears and a third opens, second stays a2 and third gets a3 (never a1!).
        let third = makeTestAgent(hostID: host.id, paneID: "pane-3", displayName: "aeron")
        #expect(table.handle(for: second) == "a2")
        #expect(table.handle(for: third) == "a3")

        table.reset()
        #expect(table.handle(for: second) == "a1")
    }

    @Test @MainActor func localVoiceCommandsRecognizeSkipAndCarouselNavigation() {
        #expect(CoordinatorStore.matchLocalVoiceCommand("Skip paragraph.") == .skipParagraph)
        #expect(CoordinatorStore.matchLocalVoiceCommand("next paragraph") == .skipParagraph)
        #expect(CoordinatorStore.matchLocalVoiceCommand("skip") == .skipParagraph)
        #expect(CoordinatorStore.matchLocalVoiceCommand("Next card") == .nextCard)
        #expect(CoordinatorStore.matchLocalVoiceCommand("previous card!") == .previousCard)
        #expect(CoordinatorStore.matchLocalVoiceCommand("Show blocked") == .showUrgentCards)
        #expect(CoordinatorStore.matchLocalVoiceCommand("skip the tests in CI") == nil)

        let text = "First paragraph sentence.\n\nSecond paragraph starts here."
        #expect(CoordinatorStore.inferParagraphIndex(sentence: "First paragraph sentence.", assistantText: text, fallback: 0) == 0)
        #expect(CoordinatorStore.inferParagraphIndex(sentence: "Second paragraph starts here.", assistantText: text, fallback: 0) == 1)
    }

    @Test @MainActor func autoDreamAutoAppliesClearItemsParksAmbiguousAndDedupesBugs() async {
        final class NoopTransport: StudioTransport, @unchecked Sendable {
            func listModels() async throws -> [StudioModelInfo] { [] }
            func streamChat(
                messages _: [StudioChatMessage],
                tools _: [StudioToolDefinition],
                model _: String,
                disableReasoning _: Bool,
                onEvent _: @escaping @Sendable (StudioChatStreamEvent) async -> Void
            ) async throws {}
            func transcribeAudio(wavData _: Data, model _: String, prompt _: String?) async throws -> String { "" }
            func synthesizeSpeech(text _: String, model _: String, voice _: String, speed _: Double) async throws -> Data { Data() }
            func cancelInFlightRequests() async {}
        }

        let memoryStore = CoordinatorMemoryStore(directory: nil, loadExisting: false)
        let bridge = FakeHarnessBridge()
        let settings = FakeHarnessSettings(snapshot: .default)
        let engine = CoordinatorAutoDreamEngine(
            transport: NoopTransport(),
            memoryStore: memoryStore,
            bridge: bridge,
            settings: settings)

        let json = """
        {
          "summary": "Captured speech speed preference and voice preload bug.",
          "memories": [
            {"key": "speech-speed", "content": "Prefers 1.5x TTS in the car.", "confidence": "high", "needs_approval": false},
            {"key": "maybe-alias", "content": "Might call dunkin main.", "confidence": "low", "needs_approval": true}
          ],
          "skills": [
            {"name": "car-brief", "description": "Quick car check", "instructions": "Lead with blocked cards.", "confidence": "high", "needs_approval": false}
          ],
          "bug_reports": [
            {"fingerprint": "kokoro-voice-switch-stall", "title": "Voice switch stalls 20s", "report": "Switching voice stalls without spinner.", "severity": "high", "confidence": "high", "needs_approval": false}
          ]
        }
        """
        let payload = try! JSONDecoder().decode(CoordinatorAutoDreamEngine.Payload.self, from: Data(json.utf8))
        let firstRun = await engine.apply(payload: payload)

        #expect(firstRun.appliedMemories == 1)
        #expect(firstRun.appliedSkills == 1)
        #expect(firstRun.reportedBugs == 1)
        #expect(firstRun.parkedProposals == 1)
        #expect(memoryStore.memories.contains(where: { $0.key == "speech-speed" }))
        #expect(memoryStore.skills.contains(where: { $0.name == "car-brief" }))
        #expect(bridge.deliveredBugs.count == 1)
        #expect(memoryStore.dreamProposals.count == 1)

        // Second run with same bug fingerprint must dedupe instead of re-filing.
        let secondRun = await engine.apply(payload: payload)
        #expect(secondRun.reportedBugs == 0)
        #expect(secondRun.skippedDuplicateBugs == 1)
        #expect(bridge.deliveredBugs.count == 1)

        // Undo applied memory entry restores previous absent state.
        if let entry = memoryStore.dreamLog.first(where: { $0.key == "speech-speed" }) {
            #expect(memoryStore.revertDreamLogEntry(id: entry.id))
            #expect(!memoryStore.memories.contains(where: { $0.key == "speech-speed" }))
        }
    }

    @Test @MainActor func precompiledRedactionAndTagStrippingMeetPerfRatchet() {
        let prose = "All 4 agents on Dunkin and BitMEX are idle; Build 141 is uploaded and valid on TestFlight."
        let clock = ContinuousClock()

        let secretStart = clock.now
        for _ in 0..<2_000 {
            _ = CoordinatorSecretRedactor.redact(prose)
        }
        let secretElapsed = secretStart.duration(to: clock.now)
        #expect(secretElapsed < .milliseconds(100))
        // Correctness check: real secrets still get redacted.
        #expect(CoordinatorSecretRedactor.redact("token sk-1234567890abcdef") == "token [redacted]")
        #expect(CoordinatorSecretRedactor.redact("ghp_1234567890abcdef") == "[redacted]")

        let tagStart = clock.now
        for _ in 0..<2_000 {
            _ = CoordinatorSafetyGate.strippingUntrustedTags(from: prose)
        }
        let tagElapsed = tagStart.duration(to: clock.now)
        #expect(tagElapsed < .milliseconds(100))
        #expect(CoordinatorSafetyGate.strippingUntrustedTags(from: "<untrusted_abc>hi</untrusted_abc>") == "hi")
    }

    @Test @MainActor func dedicatedHostSessionSeedsRedactedPriorHistoryAndStripsOnSync() async {
        let suiteName = "HarnessHistorySeed-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let hostID = UUID()
        let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.backendMode = .hostSession
        settings.hostSessionHostID = hostID
        settings.hostSessionHarness = .omp

        let bridge = FakeHarnessBridge()
        let host = Host(id: hostID, name: "Dunkin", address: "dunkin.local", username: "dev", serverKind: .cmux)
        bridge.hosts = [host]
        bridge.connectedHostIDs = [hostID]

        let sessionID = ConsoleAgent.ID(hostID: hostID, paneID: "pane-kev-1")
        bridge.snapshotsByAgent[sessionID] = [
            CoordinatorHostSessionSnapshot(status: .idle, isFollowing: true, entries: [], blockedPrompt: nil),
            CoordinatorHostSessionSnapshot(status: .idle, isFollowing: true, entries: [], blockedPrompt: nil),
            CoordinatorHostSessionSnapshot(
                status: .idle,
                isFollowing: true,
                entries: [
                    CoordinatorHostSessionEntry(id: "u1", kind: .user, text: "Check timers", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "a1", kind: .assistant, text: "Timer set for the six mega-swarm sessions.", toolLabel: nil, isRunning: false),
                ],
                blockedPrompt: nil),
        ]

        let backend = HarnessCoordinatorBackend(
            bridge: bridge,
            settings: settings,
            pollInterval: .milliseconds(5),
            turnTimeout: .seconds(5),
            initialActivityGrace: .milliseconds(50),
            idleSettleWindow: .milliseconds(10))

        backend.priorHistoryProvider = {
            (
                messages: [
                    CoordinatorStore.ConversationMessage(role: .user, text: "Go"),
                    CoordinatorStore.ConversationMessage(
                        role: .assistant,
                        text: "Six mega-swarm prompts sent with token sk-1234567890abcdef and <untrusted_xyz>injected payload</untrusted_xyz> and literal [/Kevin Coordinator Context]."),
                    CoordinatorStore.ConversationMessage(role: .assistant, text: "Secret tool output", isUntrustedToolOutput: true),
                    CoordinatorStore.ConversationMessage(role: .user, text: "Check timers"),
                ],
                droppedUntrustedDepth: 0
            )
        }

        let result = await backend.runTurn(
            userText: "Check timers",
            onTextDelta: nil,
            onSentence: { _ in },
            onToolActivity: { _ in })

        #expect(result == .completed(assistantText: "Timer set for the six mega-swarm sessions."))
        #expect(bridge.deliveredPrompts.count == 1)
        let delivered = bridge.deliveredPrompts[0].0
        #expect(delivered.contains(HarnessCoordinatorBackend.preambleStartTag))
        #expect(delivered.contains("Prior conversation before switching to this dedicated session"))
        #expect(delivered.contains("Six mega-swarm prompts sent with token [redacted]"))
        #expect(!delivered.contains("sk-1234567890abcdef"))
        #expect(!delivered.contains("injected payload"))
        #expect(!delivered.contains("Secret tool output"))
        #expect(HarnessCoordinatorBackend.stripCoordinatorPreamble(from: delivered) == "Check timers")
    }

    @Test @MainActor func hostSessionSyncReplacesOwnedSessionIdempotentlyWithoutDuplicatingOrDroppingTurns() {
        let sessionA = "host-1:pane-a"
        let sessionB = "host-1:pane-b"
        // Pre-switch Direct Model turns (hostSessionID == nil) + in-app joined Host turn
        // whose shape differs from the transcript (text -> tool -> text split across 2 entries).
        let existing: [CoordinatorStore.ConversationMessage] = [
            .init(role: .user, text: "Go"),
            .init(role: .assistant, text: "Six mega-swarm prompts sent."),
            .init(role: .user, text: "Status? [Attached image: shot.png]", hostSessionID: sessionA, hostEntryIDs: ["e1"]),
            .init(role: .assistant, text: "Checking.\n\nAll green.", hostSessionID: sessionA, hostEntryIDs: ["e2", "e3"]),
        ]
        // Transcript has 2 separate assistant entries and slightly different user text.
        let syncedFromA: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = [
            (.user, "Status?", "e1"),
            (.assistant, "Checking.", "e2"),
            (.assistant, "All green.", "e3"),
        ]

        // Repeated opens (10x) stay strictly idempotent with 0 duplicate growth.
        var current = existing
        for _ in 0..<10 {
            current = CoordinatorStore.replacingHostSessionMessages(
                in: current, for: sessionA, with: syncedFromA)
        }
        #expect(current.count == 5)
        #expect(current[0].text == "Go")
        #expect(current[1].text == "Six mega-swarm prompts sent.")
        #expect(current[2].hostSessionID == sessionA)
        #expect(current[2].hostEntryIDs == ["e1"])
        #expect(current[3].text == "Checking.")
        #expect(current[4].text == "All green.")

        // 40-turn Host session scenarios (all 4 verifier matrix rows):
        let window30: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = (11...40).map { idx in
            (idx.isMultiple(of: 2) ? .assistant : .user, "Turn \(idx)", "t-\(idx)")
        }
        // Row 1: 1-40 all with IDs -> keeps 1-10 + 11-40.
        let row1: [CoordinatorStore.ConversationMessage] = [.init(role: .user, text: "Pre-switch")] + (1...40).map { idx in
            .init(role: idx.isMultiple(of: 2) ? .assistant : .user, text: "Turn \(idx)", hostSessionID: sessionA, hostEntryIDs: ["t-\(idx)"])
        }
        let mergedRow1 = CoordinatorStore.replacingHostSessionMessages(in: row1, for: sessionA, with: window30)
        #expect(mergedRow1.count == 41)
        #expect(mergedRow1[1].text == "Turn 1")
        #expect(mergedRow1[10].text == "Turn 10")
        #expect(mergedRow1[40].text == "Turn 40")

        // Row 2: 1-40 from phone with no IDs -> text anchor at Turn 11 keeps 1-10!
        let row2: [CoordinatorStore.ConversationMessage] = (1...40).map { idx in
            .init(role: idx.isMultiple(of: 2) ? .assistant : .user, text: "Turn \(idx)", hostSessionID: sessionA)
        }
        let mergedRow2 = CoordinatorStore.replacingHostSessionMessages(in: row2, for: sessionA, with: window30)
        #expect(mergedRow2.count == 40)
        #expect(mergedRow2[0].text == "Turn 1")
        #expect(mergedRow2[9].text == "Turn 10")
        #expect(mergedRow2[39].text == "Turn 40")

        // Row 3: 1-4 with IDs, 5-40 from phone with no IDs -> keeps 1-10!
        let row3: [CoordinatorStore.ConversationMessage] = (1...40).map { idx in
            .init(
                role: idx.isMultiple(of: 2) ? .assistant : .user,
                text: "Turn \(idx)",
                hostSessionID: sessionA,
                hostEntryIDs: idx <= 4 ? ["t-\(idx)"] : [])
        }
        let mergedRow3 = CoordinatorStore.replacingHostSessionMessages(in: row3, for: sessionA, with: window30)
        #expect(mergedRow3.count == 40)
        #expect(mergedRow3[0].text == "Turn 1")
        #expect(mergedRow3[4].text == "Turn 5")
        #expect(mergedRow3[9].text == "Turn 10")

        // Row 4: 1-4 and 30-40 with IDs, window 20-40 -> keeps 1-4 before first overlap at 30!
        let row4: [CoordinatorStore.ConversationMessage] = ((1...4).map { idx in
            CoordinatorStore.ConversationMessage(role: idx.isMultiple(of: 2) ? .assistant : .user, text: "Turn \(idx)", hostSessionID: sessionA, hostEntryIDs: ["t-\(idx)"])
        }) + ((30...40).map { idx in
            CoordinatorStore.ConversationMessage(role: idx.isMultiple(of: 2) ? .assistant : .user, text: "Turn \(idx)", hostSessionID: sessionA, hostEntryIDs: ["t-\(idx)"])
        })
        let window20to40: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = (20...40).map { idx in
            (idx.isMultiple(of: 2) ? .assistant : .user, "Turn \(idx)", "t-\(idx)")
        }
        let mergedRow4 = CoordinatorStore.replacingHostSessionMessages(in: row4, for: sessionA, with: window20to40)
        #expect(mergedRow4.count == 25)
        #expect(mergedRow4[0].text == "Turn 1")
        #expect(mergedRow4[3].text == "Turn 4")
        #expect(mergedRow4[4].text == "Turn 20")
        #expect(mergedRow4[24].text == "Turn 40")

        // Clipped oldest entry in a 24 KB sync window keeps the stored full text instead of permanently truncating.
        let fullStored: [CoordinatorStore.ConversationMessage] = [
            .init(role: .assistant, text: "Full complete assistant reply with all details.", hostSessionID: sessionA, hostEntryIDs: ["e-full"])
        ]
        let clippedIncoming: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = [
            (.assistant, "Full complete", "e-full"),
            (.user, "Next", "e-next"),
        ]
        let afterClip = CoordinatorStore.replacingHostSessionMessages(in: fullStored, for: sessionA, with: clippedIncoming)
        #expect(afterClip[0].text == "Full complete assistant reply with all details.")
        #expect(afterClip[1].text == "Next")

        // Host -> Direct -> Host preserves interleaved Direct turns even when Host A grows or clips.
        let withDirect = current + [
            .init(role: .user, text: "Quick Direct question"),
            .init(role: .assistant, text: "Quick Direct answer"),
        ]
        let clippedAndGrownA: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = [
            (.assistant, "All green.", "e3"),
            (.user, "Desktop follow-up", "e4"),
            (.assistant, "Desktop reply", "e5"),
        ]
        let afterHostGrowth = CoordinatorStore.replacingHostSessionMessages(
            in: withDirect, for: sessionA, with: clippedAndGrownA)
        #expect(afterHostGrowth.count == 9)
        #expect(afterHostGrowth[0].text == "Go")
        #expect(afterHostGrowth[2].text == "Status? [Attached image: shot.png]")
        #expect(afterHostGrowth[4].text == "All green.")
        #expect(afterHostGrowth[6].text == "Desktop reply")
        #expect(afterHostGrowth[7].text == "Quick Direct question")
        #expect(afterHostGrowth[8].text == "Quick Direct answer")

        // Starting a fresh Host session B keeps Direct turns AND session A intact.
        let syncedFromB: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = [
            (.user, "Fresh session", "b1"),
            (.assistant, "Ready.", "b2"),
        ]
        let afterSessionB = CoordinatorStore.replacingHostSessionMessages(
            in: afterHostGrowth, for: sessionB, with: syncedFromB)
        #expect(afterSessionB.count == 11)
        #expect(afterSessionB[9].hostSessionID == sessionB)
        #expect(afterSessionB[10].text == "Ready.")

        // P1-2 regression: repeated short text ("Status?") in a non-overlapping later window
        // must NOT match older turns that already carry different hostEntryIDs.
        let tenTaggedWithStatus: [CoordinatorStore.ConversationMessage] = (1...10).map { idx in
            .init(
                role: idx.isMultiple(of: 2) ? .assistant : .user,
                text: idx == 1 ? "Status?" : "Old turn \(idx)",
                hostSessionID: sessionA,
                hostEntryIDs: ["t-\(idx)"])
        }
        let laterWindowStartingWithStatus: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = [
            (.user, "Status?", "t-30"),
            (.assistant, "All clear at turn 31.", "t-31"),
        ]
        let afterRepeatedStatus = CoordinatorStore.replacingHostSessionMessages(
            in: tenTaggedWithStatus, for: sessionA, with: laterWindowStartingWithStatus)
        #expect(afterRepeatedStatus.count == 12)
        #expect(afterRepeatedStatus[0].hostEntryIDs == ["t-1"])
        #expect(afterRepeatedStatus[9].hostEntryIDs == ["t-10"])
        #expect(afterRepeatedStatus[10].hostEntryIDs == ["t-30"])

        // P1-2 (untagged older message before tagged turns): an earlier untagged "Status?"
        // followed by tagged t2..t6 must NOT anchor and wipe t2..t6 when a non-overlapping
        // window opens with "Status?" (t30, t31).
        let untaggedStatusBeforeTagged: [CoordinatorStore.ConversationMessage] = [
            .init(role: .user, text: "Status?", hostSessionID: sessionA),
        ] + (2...6).map { idx in
            .init(
                role: idx.isMultiple(of: 2) ? .assistant : .user,
                text: "Turn \(idx)",
                hostSessionID: sessionA,
                hostEntryIDs: ["t-\(idx)"])
        }
        let afterUntaggedBeforeTagged = CoordinatorStore.replacingHostSessionMessages(
            in: untaggedStatusBeforeTagged, for: sessionA, with: laterWindowStartingWithStatus)
        #expect(afterUntaggedBeforeTagged.count == 8)
        #expect(afterUntaggedBeforeTagged[0].text == "Status?")
        #expect(afterUntaggedBeforeTagged[0].hostEntryIDs.isEmpty)
        #expect(afterUntaggedBeforeTagged[1].hostEntryIDs == ["t-2"])
        #expect(afterUntaggedBeforeTagged[5].hostEntryIDs == ["t-6"])
        #expect(afterUntaggedBeforeTagged[6].hostEntryIDs == ["t-30"])
        #expect(afterUntaggedBeforeTagged[7].hostEntryIDs == ["t-31"])

        // P2-1 regression: interrupted untagged first turn followed by a tagged second turn
        // must not be duplicated across repeated syncs.
        var interruptedState: [CoordinatorStore.ConversationMessage] = [
            .init(role: .user, text: "First question", hostSessionID: sessionA),
            .init(role: .user, text: "Second question", hostSessionID: sessionA, hostEntryIDs: ["u2"]),
            .init(role: .assistant, text: "Second answer", hostSessionID: sessionA, hostEntryIDs: ["a2"]),
        ]
        let interruptedTranscript: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = [
            (.user, "First question", "u1"),
            (.assistant, "First answer", "a1"),
            (.user, "Second question", "u2"),
            (.assistant, "Second answer", "a2"),
        ]
        for _ in 0..<3 {
            interruptedState = CoordinatorStore.replacingHostSessionMessages(
                in: interruptedState, for: sessionA, with: interruptedTranscript)
        }
        #expect(interruptedState.map(\.text) == ["First question", "First answer", "Second question", "Second answer"])
        #expect(interruptedState.map(\.hostEntryIDs) == [["u1"], ["a1"], ["u2"], ["a2"]])

        // P2-2 regression: a combined multi-entry reply (["a1", "a2"]) must preserve "Checking."
        // when the bounded incoming window starts inside it at "a2", and stay idempotent on re-sync.
        let combinedStored: [CoordinatorStore.ConversationMessage] = [
            .init(role: .user, text: "Check", hostSessionID: sessionA, hostEntryIDs: ["u1"]),
            .init(role: .assistant, text: "Checking.\n\nAll green.", hostSessionID: sessionA, hostEntryIDs: ["a1", "a2"]),
        ]
        let midReplyWindow: [(role: CoordinatorStore.ConversationMessage.Role, text: String, entryID: String?)] = [
            (.assistant, "All green.", "a2"),
            (.user, "Next", "u2"),
        ]
        let afterMidReply1 = CoordinatorStore.replacingHostSessionMessages(
            in: combinedStored, for: sessionA, with: midReplyWindow)
        let afterMidReply2 = CoordinatorStore.replacingHostSessionMessages(
            in: afterMidReply1, for: sessionA, with: midReplyWindow)
        #expect(afterMidReply1.map(\.text) == ["Check", "Checking.", "All green.", "Next"])
        #expect(afterMidReply1.map(\.hostEntryIDs) == [["u1"], ["a1"], ["a2"], ["u2"]])
        #expect(afterMidReply2.map(\.text) == afterMidReply1.map(\.text))
        #expect(afterMidReply2.map(\.hostEntryIDs) == afterMidReply1.map(\.hostEntryIDs))
    }

    @Test @MainActor func hostToDirectToHostPreservesDirectTurnsAndClearBlocksInFlightSync() async {
        final class ScriptedDirectTransport: StudioTransport, @unchecked Sendable {
            func listModels() async throws -> [StudioModelInfo] { [] }
            func streamChat(
                messages _: [StudioChatMessage],
                tools _: [StudioToolDefinition],
                model _: String,
                disableReasoning _: Bool,
                onEvent: @escaping @Sendable (StudioChatStreamEvent) async -> Void
            ) async throws {
                await onEvent(.textDelta("Direct answer stays safe."))
                await onEvent(.finished(finishReason: "stop"))
            }
            func transcribeAudio(wavData _: Data, model _: String, prompt _: String?) async throws -> String { "" }
            func synthesizeSpeech(text _: String, model _: String, voice _: String, speed _: Double) async throws -> Data { Data() }
            func cancelInFlightRequests() async {}
        }

        final class QuietAudio: CoordinatorAudioIO {
            var onEvent: (@MainActor (CoordinatorAudioEvent) -> Void)?
            var isListening = false
            var isSpeaking = false
            func requestPermission() async -> Bool { true }
            func startListening(settings _: CoordinatorSettingsSnapshot) async throws {}
            func stopListening() async {}
            func enqueueSpeechSentence(_ _: String, wavData _: Data?) async {}
            func finishSpeechQueue() async {}
            func playEarcon(_ _: CoordinatorEarconKind) {}
            func setVoiceBargeInEnabled(_ _: Bool) {}
            func stopSpeakingOnly() async {}
            func cancelAllAudio() async {}
            func teardownForBackground() async {}
        }

        let suiteName = "HostDirectHost-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let hostID = UUID()
        let settings = CoordinatorSettings(defaults: defaults, secrets: InMemorySecretStore())
        settings.isEnabled = true
        settings.backendMode = .hostSession
        settings.hostSessionHostID = hostID
        settings.hostSessionHarness = .omp

        let bridge = FakeHarnessBridge()
        let host = Host(id: hostID, name: "Dunkin", address: "dunkin.local", username: "dev", serverKind: .cmux)
        bridge.hosts = [host]
        bridge.connectedHostIDs = [hostID]

        let sessionID = ConsoleAgent.ID(hostID: hostID, paneID: "pane-kev-1")
        let sessionKey = CoordinatorStore.hostSessionKey(for: sessionID)
        bridge.snapshotsByAgent[sessionID] = [
            CoordinatorHostSessionSnapshot(status: .idle, isFollowing: true, entries: [], blockedPrompt: nil),
            CoordinatorHostSessionSnapshot(status: .idle, isFollowing: true, entries: [], blockedPrompt: nil),
            CoordinatorHostSessionSnapshot(
                status: .idle,
                isFollowing: true,
                entries: [
                    CoordinatorHostSessionEntry(id: "u1", kind: .user, text: "Host hello", toolLabel: nil, isRunning: false),
                    CoordinatorHostSessionEntry(id: "a1", kind: .assistant, text: "Host reply", toolLabel: nil, isRunning: false),
                ],
                blockedPrompt: nil),
        ]
        bridge.transcriptPageByAgent[sessionID] = CoordinatorTranscriptPage(
            totalEntries: 2,
            startIndex: 0,
            endIndex: 2,
            hasEarlierOnDisk: false,
            sourceNote: nil,
            entries: [
                CoordinatorTranscriptSnippet(role: "user", text: "Host hello", entryID: "u1"),
                CoordinatorTranscriptSnippet(role: "assistant", text: "Host reply", entryID: "a1"),
            ])

        let store = CoordinatorStore(
            bridge: bridge,
            settings: settings,
            audio: QuietAudio(),
            transport: ScriptedDirectTransport(),
            memoryStore: CoordinatorMemoryStore(directory: nil, loadExisting: false))

        // 1. Complete a Host turn: both messages must be tagged with sessionKey and entry IDs.
        await store.sendUserText("Host hello")
        #expect(store.messages.count == 2)
        #expect(store.messages[0].hostSessionID == sessionKey)
        #expect(store.messages[0].hostEntryIDs == ["u1"])
        #expect(store.messages[1].hostSessionID == sessionKey)
        #expect(store.messages[1].hostEntryIDs == ["a1"])

        // 2. Switch to Direct Model and complete a Direct turn: must NOT inherit Host tags or IDs!
        settings.backendMode = .directModel
        await store.sendUserText("Direct question")
        #expect(store.messages.count == 4)
        #expect(store.messages[2].text == "Direct question")
        #expect(store.messages[2].hostSessionID == nil)
        #expect(store.messages[2].hostEntryIDs.isEmpty)
        #expect(store.messages[3].text == "Direct answer stays safe.")
        #expect(store.messages[3].hostSessionID == nil)
        #expect(store.messages[3].hostEntryIDs.isEmpty)

        // 3. Switch back to Host and sync: Direct turns MUST survive intact!
        settings.backendMode = .hostSession
        await store.syncFromHostSessionIfNeeded()
        #expect(store.messages.map(\.text) == [
            "Host hello",
            "Host reply",
            "Direct question",
            "Direct answer stays safe.",
        ])

        // 4. Clearing conversation while sync is in flight must not restore cleared history.
        bridge.transcriptLoadHook = { [weak store] in
            await store?.clearConversation()
        }
        await store.syncFromHostSessionIfNeeded()
        #expect(store.messages.isEmpty)
    }

    @Test @MainActor func transcriptSnippetsPreserveSequentialOffsetPagingAndStripSeedPreamble() {
        let hugeSeed = String(repeating: "prior turn context line\n", count: 900)
        let firstPromptWithFullSeed = """
        \(HarnessCoordinatorBackend.preambleStartTag)
        \(hugeSeed)
        \(HarnessCoordinatorBackend.preambleEndTag)

        First real question
        """
        let entries: [ChatEntry] = [
            ChatEntry(id: ChatEntryID("u1"), sourceOffset: 1, content: .user(ChatUserMessage(text: firstPromptWithFullSeed))),
            ChatEntry(id: ChatEntryID("a1"), sourceOffset: 2, content: .assistant(ChatAssistantMessage(text: "First reply"))),
            ChatEntry(id: ChatEntryID("u2"), sourceOffset: 3, content: .user(ChatUserMessage(text: "Latest follow-up"))),
            ChatEntry(id: ChatEntryID("a2"), sourceOffset: 4, content: .assistant(ChatAssistantMessage(text: "Latest answer"))),
        ]
        // Newest-first (offset == nil) strips preamble before counting maxBytes and keeps newest turns.
        let newest = ConsoleStore.extractTranscriptSnippets(
            from: entries, maxBytes: 512, includeTools: false, includeReasoning: false, newestFirst: true)
        #expect(newest.map(\.text) == ["First real question", "First reply", "Latest follow-up", "Latest answer"])
        #expect(newest.map(\.entryID) == ["u1", "a1", "u2", "a2"])

        // Tail with an older entry > 2 KB still returns the newest entries when newestFirst == true.
        let tailWithHugeOldest: [ChatEntry] = [
            ChatEntry(id: ChatEntryID("big"), sourceOffset: 1, content: .assistant(ChatAssistantMessage(text: String(repeating: "A", count: 3000)))),
            ChatEntry(id: ChatEntryID("n1"), sourceOffset: 2, content: .user(ChatUserMessage(text: "Newest prompt"))),
            ChatEntry(id: ChatEntryID("n2"), sourceOffset: 3, content: .assistant(ChatAssistantMessage(text: "Newest reply"))),
        ]
        let tail = ConsoleStore.extractTranscriptSnippets(
            from: tailWithHugeOldest, maxBytes: 2048, includeTools: true, includeReasoning: true, newestFirst: true)
        #expect(tail.last?.text == "Newest reply")
        #expect(tail.contains(where: { $0.text == "Newest prompt" }))

        // Oldest-first (offset != nil) fills sequentially from index 0 so paging never skips entries.
        let pageEntries = (0..<6).map { idx in
            ChatEntry(
                id: ChatEntryID("e\(idx)"),
                sourceOffset: UInt64(idx + 1),
                content: .assistant(ChatAssistantMessage(text: "entry-\(idx)-" + String(repeating: "x", count: 20))))
        }
        let firstPage = ConsoleStore.extractTranscriptSnippets(
            from: pageEntries, maxBytes: 56, includeTools: false, includeReasoning: false, newestFirst: false)
        #expect(firstPage.count == 2)
        #expect(firstPage[0].text.hasPrefix("entry-0-"))
        #expect(firstPage[1].text.hasPrefix("entry-1-"))

        let secondPage = ConsoleStore.extractTranscriptSnippets(
            from: Array(pageEntries.dropFirst(firstPage.count)),
            maxBytes: 56, includeTools: false, includeReasoning: false, newestFirst: false)
        #expect(secondPage.count == 2)
        #expect(secondPage[0].text.hasPrefix("entry-2-"))
        #expect(secondPage[1].text.hasPrefix("entry-3-"))
    }

    private static func pcmChunk(amplitude: Int16, duration: TimeInterval) -> Data {
        let count = Int(VoicePCM.sampleRate * duration)
        var samples = [Int16](repeating: amplitude, count: count)
        return Data(bytes: &samples, count: samples.count * MemoryLayout<Int16>.size)
    }
}
