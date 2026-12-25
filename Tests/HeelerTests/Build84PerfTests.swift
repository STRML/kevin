import Foundation
import Observation
import Synchronization
import Testing
import os

@testable import Heeler

struct Build84PerfTests {
    @Test func coldReadsFinishWhilePruneIsPaused() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let knownHosts = InMemoryKnownHostsStore()
        let host = Host(id: UUID(), address: "host.example", username: "dev")
        let key = ChatCacheKey(hostID: host.id, herdrSession: "", program: .claude, conversationID: "chat")
        let document = ChatCacheDocument(
            key: key, adapterRevision: 1, transcriptPath: "chat.jsonl", head: Data(),
            coverageStart: 0, coverageEnd: 0, reachedStart: true, title: "Saved chat",
            entries: [], savedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let directory = ChatAgentDirectory.Contents(workspaces: [
            ChatCachedWorkspace(id: "work", label: "Work", checkout: RepositoryCheckout(
                repoKey: "/work/.git", repoName: "work", repoRoot: "/work",
                checkoutPath: "/work", isLinkedWorktree: false))
        ])
        let writer = FileChatTranscriptCache(root: root, knownHosts: knownHosts)
        await writer.save(document)
        await writer.saveAgentDirectory(directory, for: host)

        let started = AsyncStream<Void>.makeStream()
        let didPause = OSAllocatedUnfairLock(initialState: false)
        let release = DispatchSemaphore(value: 0)
        let cache = FileChatTranscriptCache(root: root, now: {
            let shouldPause = didPause.withLock { paused in
                guard !paused else { return false }
                paused = true
                return true
            }
            if shouldPause {
                started.continuation.finish()
                #expect(release.wait(timeout: .now() + 5) == .success, "Reads queued behind prune")
            }
            return Date()
        }, knownHosts: knownHosts)
        let pruning = Task { await cache.prune() }
        for await _ in started.stream {}
        async let loadedDocument = cache.load(key)
        async let loadedDirectory = cache.loadAgentDirectory(for: host)
        let (transcript, agents) = await (loadedDocument, loadedDirectory)
        release.signal()
        await pruning.value
        #expect(transcript == .hit(document))
        #expect(agents == directory)
    }

    @Test func notificationRecordCacheReadsOnceAndTracksSuccessfulMutations() throws {
        let secrets = ReadCountingSecrets()
        let writer = NotificationKeyStore(secrets: secrets, mirror: nil, cachesRecords: true)
        let extensionReader = NotificationKeyStore(secrets: secrets, mirror: nil)
        let host = UUID()
        let first = NotificationKeyRecord(hostID: host, hostName: "one", key: NotificationKeyStore.generateKey())
        let second = NotificationKeyRecord(hostID: host, hostName: "two", key: NotificationKeyStore.generateKey())

        #expect(try writer.record(forHost: host) == nil)
        #expect(try writer.record(forHost: host) == nil)
        #expect(secrets.readCount == 1)

        try writer.save(first)
        #expect(try writer.record(forHost: host) == first)
        #expect(secrets.readCount == 1)
        #expect(try extensionReader.record(forHost: host) == first)

        try writer.save(second)
        #expect(try writer.record(forHost: host) == second)
        #expect(try extensionReader.record(forHost: host) == second)
        try writer.removeRecord(forHost: host)
        #expect(try writer.record(forHost: host) == nil)
        #expect(try extensionReader.record(forHost: host) == nil)
        #expect(secrets.readCount == 4)
    }
}

extension Build84PerfTests {
    @Test func notificationCacheHitDoesNotWaitForAnotherHostsWrite() async throws {
        let otherHost = UUID()
        let started = AsyncStream<Void>.makeStream()
        let release = DispatchSemaphore(value: 0)
        let secrets = ReadCountingSecrets(beforeWrite: { account in
            guard account == otherHost.uuidString else { return }
            started.continuation.finish()
            #expect(release.wait(timeout: .now() + 5) == .success, "Cached lookup waited for a Keychain write")
        })
        let keys = NotificationKeyStore(secrets: secrets, mirror: nil, cachesRecords: true)
        let first = NotificationKeyRecord(hostID: UUID(), hostName: "first", key: NotificationKeyStore.generateKey())
        let second = NotificationKeyRecord(hostID: otherHost, hostName: "second", key: NotificationKeyStore.generateKey())
        try keys.save(first)
        let writing = Task.detached { try keys.save(second) }
        for await _ in started.stream {}
        #expect(try keys.record(forHost: first.hostID) == first)
        release.signal()
        try await writing.value
    }

    @Test func failedKeyMutationsRecheckTheBackingStore() throws {
        let secrets = ReadCountingSecrets()
        let writer = NotificationKeyStore(secrets: secrets, mirror: nil, cachesRecords: true)
        let host = UUID()
        let first = NotificationKeyRecord(hostID: host, hostName: "first", key: NotificationKeyStore.generateKey())
        let second = NotificationKeyRecord(hostID: host, hostName: "second", key: NotificationKeyStore.generateKey())
        try writer.save(first)
        secrets.reportFailure.withLock { $0 = true }

        #expect(throws: ReadCountingSecrets.MutationError.self) { try writer.save(second) }
        #expect(try writer.record(forHost: host) == second)
        #expect(secrets.readCount == 1)
        #expect(throws: ReadCountingSecrets.MutationError.self) { try writer.removeRecord(forHost: host) }
        #expect(try writer.record(forHost: host) == nil)
        #expect(secrets.readCount == 2)
    }
}

private final class ReadCountingSecrets: SecretStore {
    private let backing = InMemorySecretStore()
    enum MutationError: Error { case failed }
    private let beforeWrite: @Sendable (String) -> Void
    let reportFailure = Mutex(false)

    init(beforeWrite: @escaping @Sendable (String) -> Void = { _ in }) {
        self.beforeWrite = beforeWrite
    }

    private let reads = Mutex(0)
    var readCount: Int { reads.withLock { $0 } }

    func read(account: String) throws -> Data? {
        reads.withLock { $0 += 1 }
        return try backing.read(account: account)
    }

    func readAll() throws -> [String: Data] { try backing.readAll() }
    func write(_ secret: Data, account: String) throws {
        beforeWrite(account)
        try backing.write(secret, account: account)
        if reportFailure.withLock({ $0 }) { throw MutationError.failed }
    }
    func removeSecret(account: String) throws {
        try backing.removeSecret(account: account)
        if reportFailure.withLock({ $0 }) { throw MutationError.failed }
    }
}

@MainActor
extension Build84PerfTests {
    private func blockedAgent() -> ConsoleAgent {
        ConsoleAgent(
            hostID: UUID(), hostName: "Host",
            agent: Agent(
                terminalID: "terminal", kind: "claude", title: "Task", status: .blocked,
                workspaceID: "work", tabID: "tab", paneID: "pane", cwd: "/work", revision: 1),
            workspaceLabel: nil, repositoryCheckout: nil)
    }

    @Test func changingSummaryPublishesItemsWithoutInvalidatingBadge() {
        let agent = blockedAgent()
        let store = ActionQueueStore()
        store.sync(agents: [agent])
        let badgeChanged = OSAllocatedUnfairLock(initialState: false)
        let itemsChanged = OSAllocatedUnfairLock(initialState: false)
        withObservationTracking {
            _ = store.badgeCount
        } onChange: {
            badgeChanged.withLock { $0 = true }
        }
        withObservationTracking {
            _ = store.items
        } onChange: {
            itemsChanged.withLock { $0 = true }
        }
        store.sync(agents: [agent])
        #expect(!itemsChanged.withLock { $0 })
        store.sync(agents: [agent], messageSummaries: [agent.id: "New summary"])
        #expect(itemsChanged.withLock { $0 })
        #expect(store.items.first?.fallbackSummary == "New summary")
        #expect(!badgeChanged.withLock { $0 })
        store.sync(agents: [])
        #expect(badgeChanged.withLock { $0 })
        #expect(store.badgeCount == 0)
    }

    @Test func reconnectReadsBlockedPromptImmediatelyWithoutManualRefresh() async throws {
        let agent = blockedAgent()
        let screen = try ScreenFixture.screen("claude-02-c1-bash-blocked")
        var io = ActionQueueIO.unavailable
        let reads = OSAllocatedUnfairLock(initialState: 0)
        io.readScreen = { _ in
            reads.withLock { $0 += 1 }
            return screen
        }
        io.canWriteInline = { _ in true }
        let store = ActionQueueStore(io: io)
        store.sync(agents: [agent])
        let disconnected = store.enrichmentIDs(for: [agent.id])
        await store.enrich(agentID: agent.id)
        #expect(reads.withLock { $0 } == 0)
        store.io.isHostReadyForInput = { _ in true }
        #expect(store.enrichmentIDs(for: [agent.id]) != disconnected)
        await store.enrich(agentID: agent.id)
        #expect(reads.withLock { $0 } == 1)
        #expect(store.item(for: agent.id)?.inlineChoices.contains { $0.role == .approve } == true)
    }

    @Test func conversationChromeIgnoresStreamingRevisionAndEntryDeltas() {
        var first = ChatConversationSnapshot()
        first.phase = .following(path: "/tmp/session.jsonl")
        first.revision = 1
        first.transcript.model = "model-a"
        first.transcript.permissionMode = "default"
        first.transcript.effort = "high"
        first.transcript.entries = [
            ChatEntry(id: ChatEntryID("u1"), sourceOffset: 0, content: .user(ChatUserMessage(text: "hello")))
        ]

        var streamingNext = first
        streamingNext.revision = 2
        streamingNext.readOffset = 4096
        streamingNext.transcript.entries.append(
            ChatEntry(id: ChatEntryID("a1"), sourceOffset: 100, content: .assistant(ChatAssistantMessage(text: "streaming chunk 1"))))

        // Streaming chunks leave ChatConversationChrome identical so
        // AgentChatSurfaceView.body does not re-evaluate on every token.
        #expect(ChatConversationChrome(first) == ChatConversationChrome(streamingNext))

        // Changing chrome-visible metadata (model, readFailure, phase, cache)
        // must produce a distinct ChatConversationChrome.
        var modelChanged = streamingNext
        modelChanged.transcript.model = "model-b"
        #expect(ChatConversationChrome(streamingNext) != ChatConversationChrome(modelChanged))

        var failed = streamingNext
        failed.readFailure = .timedOut
        #expect(ChatConversationChrome(streamingNext) != ChatConversationChrome(failed))
    }

    @Test func rowKeysTrackSwimlaneChangesPerRowOnly() {
        let hostID = UUID()
        let agentA = ConsoleAgent(
            hostID: hostID, hostName: "Host",
            agent: Agent(
                terminalID: "t1", kind: "claude", title: "Alpha", status: .working,
                workspaceID: "w1", tabID: "tab1", paneID: "p1", cwd: "/work", revision: 1),
            workspaceLabel: "Work", repositoryCheckout: nil)
        let agentB = ConsoleAgent(
            hostID: hostID, hostName: "Host",
            agent: Agent(
                terminalID: "t2", kind: "claude", title: "Beta", status: .idle,
                workspaceID: "w1", tabID: "tab2", paneID: "p2", cwd: "/work", revision: 1),
            workspaceLabel: "Work", repositoryCheckout: nil)

        var keyA1 = ConsoleAgentRowKey.makeForTesting(agentA)
        var keyA2 = ConsoleAgentRowKey.makeForTesting(agentA)
        let keyB1 = ConsoleAgentRowKey.makeForTesting(agentB)
        let keyB2 = ConsoleAgentRowKey.makeForTesting(agentB)
        #expect(keyA1 == keyA2)
        #expect(keyB1 == keyB2)

        let snapshotRunning = AgentSwimlaneSnapshot(
            lanes: [
                .init(
                    id: "lane-1", title: "worker-1", label: "testing",
                    symbol: "cpu", palette: .blue, state: .running,
                    startedAt: nil, endedAt: nil, parentLaneID: nil)
            ],
            timelineStart: Date(timeIntervalSince1970: 1_800_000_000),
            isSwarm: false)
        let snapshotUpdatedLabel = AgentSwimlaneSnapshot(
            lanes: [
                .init(
                    id: "lane-1", title: "worker-1", label: "building",
                    symbol: "cpu", palette: .blue, state: .running,
                    startedAt: nil, endedAt: nil, parentLaneID: nil)
            ],
            timelineStart: Date(timeIntervalSince1970: 1_800_000_000),
            isSwarm: false)

        keyA2.swimlaneBadge = AgentSwimlaneBadgeSummary(snapshot: snapshotRunning)
        #expect(keyA1 != keyA2)
        #expect(keyB1 == keyB2)
        keyA1.swimlaneBadge = AgentSwimlaneBadgeSummary(snapshot: snapshotUpdatedLabel)
        // Label-only activity changes must not invalidate the Agents list row key.
        #expect(keyA1 == keyA2)
    }

    @Test func swimlaneTimeScaleSnapsToCleanHumanIntervals() {
        // 3h 40m (13,200s) must snap to clean hourly ticks (0, 1h, 2h, 3h, 4h),
        // never weird fractional minutes like 86:51 / 173:43 / 260:34.
        let longScale = AgentSwimlaneSnapshot.TimeScale.forElapsed(3 * 3_600 + 40 * 60)
        #expect(longScale.step == 3_600)
        #expect(longScale.ticks.map(AgentSwimlaneSnapshot.formatTick) == ["0", "1h", "2h", "3h", "4h"])
        #expect(longScale.span >= 3 * 3_600 + 40 * 60)

        let shortScale = AgentSwimlaneSnapshot.TimeScale.forElapsed(47)
        #expect(shortScale.step == 10)
        #expect(shortScale.ticks.map(AgentSwimlaneSnapshot.formatTick) == ["0", "10s", "20s", "30s", "40s", "50s"])

        let oneMinuteScale = AgentSwimlaneSnapshot.TimeScale.forElapsed(52)
        #expect(oneMinuteScale.step == 15)
        #expect(oneMinuteScale.ticks.map(AgentSwimlaneSnapshot.formatTick) == ["0", "15s", "30s", "45s", "1m"])

        let midScale = AgentSwimlaneSnapshot.TimeScale.forElapsed(17 * 60)
        #expect(midScale.step == 300)
        #expect(midScale.ticks.map(AgentSwimlaneSnapshot.formatTick) == ["0", "5m", "10m", "15m", "20m"])

        let multiHour = AgentSwimlaneSnapshot.TimeScale.forElapsed(8 * 3_600 + 20 * 60)
        #expect(multiHour.step == 7_200)
        #expect(multiHour.ticks.map(AgentSwimlaneSnapshot.formatTick) == ["0", "2h", "4h", "6h", "8h", "10h"])
    }

    @Test func swimlaneSnapshotCapturesAllWorkersAndWhatTheyWereDoing() throws {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let members: [AgySwarmSnapshot.Member] = [
            .init(
                name: "coordinator", conversationID: "c-0", role: "coordinator",
                model: "gemini-helium-high", workspaceMode: "inherit", wakeMode: "always",
                status: .working, isKilled: false, isStuck: false, steps: 22, posts: 6,
                unread: 0, lastReadSeq: 10, lastPostSeq: 10, activity: "Synthesizing Metal fixes",
                failure: nil, channels: ["main"]),
            .init(
                name: "gpu-sculptor", conversationID: "c-1", role: "worker",
                model: "gemini-helium-high", workspaceMode: "share", wakeMode: "mention",
                status: .killed, isKilled: true, isStuck: false, steps: 14, posts: 2,
                unread: 0, lastReadSeq: 10, lastPostSeq: 9, activity: nil,
                failure: nil, channels: ["main"]),
        ]
        let messages: [AgySwarmSnapshot.BoardMessage] = [
            .init(
                seq: 1, agent: "coordinator",
                text: "@gpu-sculptor Fix vertex buffer alignment in Metal pipeline",
                time: "12:00", timestamp: t0, channel: "main",
                isBrief: true, isControl: false,
                mentions: ["gpu-sculptor"], leadingMentions: ["gpu-sculptor"],
                channelMentions: [], mentionsAll: false),
            .init(
                seq: 2, agent: "gpu-sculptor",
                text: "@coordinator [done] Aligned vertex stride to 16B and verified 11/11 tests",
                time: "12:18", timestamp: t0.addingTimeInterval(18 * 60), channel: "main",
                isBrief: false, isControl: false,
                mentions: ["coordinator"], leadingMentions: ["coordinator"],
                channelMentions: [], mentionsAll: false),
        ]
        let swarm = AgySwarmSnapshot(
            id: "swarm-1", title: "Metal Pipeline Stabilization", head: 2,
            members: members, messages: messages, channels: [],
            systemAlerts: [], overview: nil, isLive: true)

        let bg = [
            ChatBackgroundWorkItem(
                id: "sub-1", kind: .subagent, title: "Audit shader cache eviction",
                subtitle: "DeepInvestigator", state: .completed,
                launchOffset: 10, endOffset: 50,
                launchedAt: t0.addingTimeInterval(60),
                endedAt: t0.addingTimeInterval(5 * 60),
                usage: .init(tokens: 14_200, toolUses: 9, durationMilliseconds: 240_000)),
        ]

        let snapshot = try #require(AgentSwimlaneSnapshot.build(backgroundWork: bg, swarm: swarm, fallbackNow: t0))
        #expect(snapshot.title == "Metal Pipeline Stabilization")
        #expect(snapshot.totalCount == 3)

        let gpu = try #require(snapshot.lanes.first(where: { $0.title == "gpu-sculptor" }))
        // Must label by real worker name, never generic "worker".
        #expect(gpu.label == "gpu-sculptor")
        #expect(gpu.startedAt == t0)
        #expect(gpu.endedAt == t0.addingTimeInterval(18 * 60))
        #expect(gpu.taskSummary == "Fix vertex buffer alignment in Metal pipeline")
        #expect(gpu.latestUpdate?.contains("Aligned vertex stride to 16B") == true)
        #expect(gpu.steps == 14)

        let sub = try #require(snapshot.lanes.first(where: { $0.id == "bg:sub-1" }))
        #expect(sub.title == "Audit shader cache eviction")
        #expect(sub.role == "DeepInvestigator")
        #expect(sub.parentLaneID == nil)
        #expect(sub.toolUses == 9)
        #expect(sub.tokens == 14_200)
    }

    @Test func showsFinishedInStripLazyOverloadDefersTurnCheckToUnknownStatusOnly() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let work = ChatBackgroundWork(
            transcript: ChatTranscript(
                backgroundWork: [
                    ChatBackgroundWorkItem(
                        id: "bg-1", kind: .subagent, title: "Worker",
                        state: .completed, launchOffset: 10, endOffset: 40,
                        launchedAt: now.addingTimeInterval(-30))
                ],
                latestPromptOffset: 5),
            progress: [:], isLive: true, now: now)
        var evaluated = 0
        #expect(work.showsFinishedInStrip(agentStatus: .working, isHostConnected: true) {
            evaluated += 1
            return false
        })
        #expect(!work.showsFinishedInStrip(agentStatus: .idle, isHostConnected: true) {
            evaluated += 1
            return true
        })
        #expect(!work.showsFinishedInStrip(agentStatus: .unknown, isHostConnected: false) {
            evaluated += 1
            return true
        })
        #expect(evaluated == 0)

        #expect(work.showsFinishedInStrip(agentStatus: .unknown, isHostConnected: true) {
            evaluated += 1
            return true
        })
        #expect(evaluated == 1)
    }

    @Test func spuriousDetailDisappearPreservesHangContextUntilRealExit() async throws {
        let state = DetailVisibilityBox()
        let mount = AgentDetailMount()
        let activity = AppActivityCoordinator()
        let owner = UUID()
        let agentID = ConsoleAgent.ID(hostID: UUID(), paneID: "p1")
        HangContext.set(.tab, "Agents")
        defer {
            AgentDetailHangContext.clear(owner: owner)
            HangContext.set(.detail, nil)
            HangContext.set(.tab, nil)
        }

        mount.appear(
            activity: activity,
            state: {
                AgentFocusCoordinator.ViewingState(
                    agentID: agentID,
                    terminalID: "t1",
                    transportGeneration: 1,
                    status: .working,
                    isHostReady: true,
                    isSceneActive: true,
                    isOnStage: state.isVisible,
                    showsShellTerminal: false)
            },
            onUpdate: {})
        AgentDetailHangContext.set("AgentChat", owner: owner)
        #expect(HangContext.get() == "Agents › AgentChat")

        mount.scheduleExit(isVisible: { state.isVisible }) {
            AgentDetailHangContext.clear(owner: owner)
        }
        await Task.yield()
        #expect(HangContext.get() == "Agents › AgentChat")

        state.isVisible = false
        for _ in 0..<20 where HangContext.get() != "Agents" {
            await Task.yield()
        }
        #expect(HangContext.get() == "Agents")
    }

    @Test func switchingDetailAgentDoesNotClearNewerDetailHangContext() {
        let ownerA = UUID()
        let ownerB = UUID()
        HangContext.set(.tab, "Agents")
        defer {
            AgentDetailHangContext.clear(owner: ownerA)
            AgentDetailHangContext.clear(owner: ownerB)
            HangContext.set(.detail, nil)
            HangContext.set(.tab, nil)
        }

        AgentDetailHangContext.set("AgentTerminal", owner: ownerA)
        #expect(HangContext.get() == "Agents › AgentTerminal")

        AgentDetailHangContext.set("AgentChat", owner: ownerB)
        #expect(HangContext.get() == "Agents › AgentChat")

        AgentDetailHangContext.clear(owner: ownerA)
        #expect(HangContext.get() == "Agents › AgentChat")

        AgentDetailHangContext.clear(owner: ownerB)
        #expect(HangContext.get() == "Agents")
    }

    @Test func sidebarListShownFactorsSidebarVisibilityAndActiveTab() {
        #expect(ConsoleView.isSidebarListShown(
            list: .agents, showingTab: .agents, visibilityTab: .agents,
            currentTab: .agents, isSidebarVisible: true))
        #expect(!ConsoleView.isSidebarListShown(
            list: .agents, showingTab: .agents, visibilityTab: .agents,
            currentTab: .agents, isSidebarVisible: false))
        #expect(ConsoleView.isSidebarListShown(
            list: .agents, showingTab: .agents, visibilityTab: .agents,
            currentTab: .agents, isSidebarVisible: nil))
        #expect(!ConsoleView.isSidebarListShown(
            list: .terminals, showingTab: .agents, visibilityTab: .agents,
            currentTab: .agents, isSidebarVisible: true))
        #expect(!ConsoleView.isSidebarListShown(
            list: .agents, showingTab: .agents, visibilityTab: .agents,
            currentTab: .queue, isSidebarVisible: true))
        #expect(ConsoleView.isSidebarListShown(
            list: .agents, showingTab: .agents, visibilityTab: .coordinator,
            currentTab: .coordinator, isSidebarVisible: true))
        #expect(!ConsoleView.isSidebarListShown(
            list: .agents, showingTab: .agents, visibilityTab: .coordinator,
            currentTab: .coordinator, isSidebarVisible: false))
        #expect(!ConsoleView.isSidebarListShown(
            list: .agents, showingTab: .agents, visibilityTab: .coordinator,
            currentTab: .agents, isSidebarVisible: true))
    }

    @Test func detailHangContextTracksPushedShellRouteAndReturn() {
        let owner = UUID()
        HangContext.set(.tab, "Agents")
        defer {
            AgentDetailHangContext.clear(owner: owner)
            HangContext.set(.detail, nil)
            HangContext.set(.tab, nil)
        }

        let chatLabel = AgentDetailView.detailHangContextLabel(
            hasShellRoute: false, showsOpenTerminal: false, effectiveSurface: .chat)
        #expect(chatLabel == "AgentChat")
        AgentDetailHangContext.set(chatLabel, owner: owner)
        #expect(HangContext.get() == "Agents › AgentChat")

        // Compact Open Terminal pushes shellRoute while openTerminal stays idle.
        let pushedShellLabel = AgentDetailView.detailHangContextLabel(
            hasShellRoute: true, showsOpenTerminal: false, effectiveSurface: .chat)
        #expect(pushedShellLabel == "ShellTerminal")
        AgentDetailHangContext.set(pushedShellLabel, owner: owner)
        #expect(HangContext.get() == "Agents › ShellTerminal")

        // Surface updates while the pushed shell stands over Chat keep ShellTerminal.
        #expect(AgentDetailView.detailHangContextLabel(
            hasShellRoute: true, showsOpenTerminal: false, effectiveSurface: .terminal) == "ShellTerminal")

        // Back from the pushed shell restores the underlying Agent surface.
        let returnedLabel = AgentDetailView.detailHangContextLabel(
            hasShellRoute: false, showsOpenTerminal: false, effectiveSurface: .chat)
        #expect(returnedLabel == "AgentChat")
        AgentDetailHangContext.set(returnedLabel, owner: owner)
        #expect(HangContext.get() == "Agents › AgentChat")

        AgentDetailHangContext.clear(owner: owner)
        #expect(HangContext.get() == "Agents")
    }

    @Test func hiddenChatStoreEvictionCapsSoftProtectedStoresAndSweepsOnMemoryWarning() {
        let hostID = UUID()
        func agentID(_ name: String) -> ConsoleAgent.ID {
            ConsoleAgent.ID(hostID: hostID, paneID: name)
        }

        let visible = agentID("visible")
        let sending = agentID("sending")
        // Older backlog entries must outlast newer non-backlog entries in both pools.
        let regularBacklogOld = agentID("reg-backlog-old")
        let regularNew = agentID("reg-new")
        let regularNewest = agentID("reg-newest")
        let softBacklogOld = (0..<2).map { agentID("soft-backlog-\($0)") }
        let softNonBacklogNew = (0..<5).map { agentID("soft-\($0)") }

        var candidates: [ConsoleStore.HiddenChatStoreCandidate] = [
            .init(id: visible, isHardProtected: true, isSoftProtected: false, isBacklog: false, recency: 100),
            .init(id: sending, isHardProtected: true, isSoftProtected: true, isBacklog: false, recency: 101),
            .init(id: regularBacklogOld, isHardProtected: false, isSoftProtected: false, isBacklog: true, recency: 1),
            .init(id: regularNew, isHardProtected: false, isSoftProtected: false, isBacklog: false, recency: 50),
            .init(id: regularNewest, isHardProtected: false, isSoftProtected: false, isBacklog: false, recency: 51),
        ]
        for (idx, id) in softBacklogOld.enumerated() {
            candidates.append(.init(
                id: id, isHardProtected: false, isSoftProtected: true,
                isBacklog: true, recency: UInt64(1 + idx)))
        }
        for (idx, id) in softNonBacklogNew.enumerated() {
            candidates.append(.init(
                id: id, isHardProtected: false, isSoftProtected: true,
                isBacklog: false, recency: UInt64(20 + idx)))
        }

        let normalEvicted = Set(ConsoleStore.hiddenChatStoreIDsToEvict(
            candidates: candidates, limit: 2, hardLimit: 6))
        #expect(!normalEvicted.contains(visible))
        #expect(!normalEvicted.contains(sending))
        #expect(!normalEvicted.contains(regularBacklogOld))
        #expect(normalEvicted.contains(regularNew))
        #expect(!normalEvicted.contains(regularNewest))
        // 2 regular remain -> softBudget = 4 -> 3 oldest non-backlog soft stores evicted,
        // while older softBacklogOld[0..1] survive.
        #expect(normalEvicted.contains(softNonBacklogNew[0]))
        #expect(normalEvicted.contains(softNonBacklogNew[1]))
        #expect(normalEvicted.contains(softNonBacklogNew[2]))
        #expect(!normalEvicted.contains(softNonBacklogNew[3]))
        #expect(!normalEvicted.contains(softNonBacklogNew[4]))
        #expect(!normalEvicted.contains(softBacklogOld[0]))
        #expect(!normalEvicted.contains(softBacklogOld[1]))

        let warningEvicted = Set(ConsoleStore.hiddenChatStoreIDsToEvict(
            candidates: candidates,
            limit: 0,
            hardLimit: ConsoleStore.memoryWarningMaximumBackgroundWorkStores))
        #expect(!warningEvicted.contains(visible))
        #expect(!warningEvicted.contains(sending))
        #expect(warningEvicted.contains(regularBacklogOld))
        #expect(warningEvicted.contains(regularNew))
        #expect(warningEvicted.contains(regularNewest))
        #expect(!warningEvicted.contains(softBacklogOld[0]))
        #expect(!warningEvicted.contains(softBacklogOld[1]))
        #expect(warningEvicted.contains(softNonBacklogNew[0]))
        #expect(warningEvicted.contains(softNonBacklogNew[1]))
        #expect(warningEvicted.contains(softNonBacklogNew[2]))
        #expect(!warningEvicted.contains(softNonBacklogNew[3]))
        #expect(!warningEvicted.contains(softNonBacklogNew[4]))
    }

    @Test func concurrentPrefetchesAcrossEightHostsCompleteWithBoundedRequests() async throws {
        let hostCount = 8
        let hosts = (0..<hostCount).map { Host(address: "prefetch-\($0).example", username: "dev") }
        let concurrency = OSAllocatedUnfairLock(initialState: (active: 0, peak: 0, completedReads: 0))
        var transports: [Host.ID: ScriptedTransport] = [:]
        var expectedKeys: [ChatCacheKey] = []

        for (index, host) in hosts.enumerated() {
            let sessionID = String(format: "00000000-0000-4000-8000-%012d", index + 1)
            let session = AgentSessionInfo(
                agent: "claude", kind: .id, source: "herdr:claude", value: sessionID)
            let info = AgentInfo(
                agentStatus: .idle, focused: false, paneID: "w1:p1", revision: 1,
                tabID: "t1", terminalID: "term-1", workspaceID: "w1", agent: "claude",
                agentSession: session, cwd: "/home/dev/proj")
            let transport = ScriptedTransport(snapshot: .fixture(agents: [info]))
            let files = VirtualHostFiles()
            let path = "/home/dev/.claude/projects/-home-dev-proj/\(sessionID).jsonl"
            await files.write(NumberedChatReducer.lines(0..<3), at: path)
            let base = files.hostFiles()
            let delayedFiles = ChatHostFiles(
                status: base.status,
                list: base.list,
                read: { range in
                    concurrency.withLock { state in
                        state.active += 1
                        state.peak = max(state.peak, state.active)
                    }
                    defer {
                        concurrency.withLock { state in
                            state.active -= 1
                            state.completedReads += 1
                        }
                    }
                    try await Task.sleep(for: .milliseconds(80))
                    return try await base.read(range)
                },
                home: base.home,
                queryDevin: base.queryDevin,
                queryOpenCode: base.queryOpenCode,
                accountDirectories: base.accountDirectories)
            await transport.scriptChat(files: delayedFiles, agent: Agent(info))
            transports[host.id] = transport
            expectedKeys.append(ChatCacheKey(
                hostID: host.id, herdrSession: "", program: .claude, conversationID: sessionID))
        }

        let transportsByHost = transports
        let cache = VolatileChatTranscriptCache()
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            chatPrefetchRetryDelay: .milliseconds(20),
            chatCache: cache,
            makeSession: { host, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: {
                        guard let transport = transportsByHost[host.id] else {
                            throw TransportError.sshUnreachable(detail: "unscripted")
                        }
                        return transport
                    },
                    keepalive: nil)
            },
            chatAdapter: { _ in NumberedChatReducer.adapter() })
        defer { console.setHosts([]) }

        console.setHosts(hosts)
        await console.resume()

        for _ in 0..<400 {
            let doneReads = concurrency.withLock { $0.completedReads }
            if console.agents.count == hostCount,
               doneReads >= hostCount,
               !console.hasActiveChatPrefetchForTesting
            {
                break
            }
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(console.agents.count == hostCount)
        #expect(!console.hasActiveChatPrefetchForTesting)

        for key in expectedKeys {
            let outcome = await cache.load(key)
            if case .hit = outcome {} else {
                Issue.record("Expected prefetched transcript cache hit for \(key.conversationID)")
            }
        }

        let stats = concurrency.withLock { $0 }
        #expect(stats.peak <= ConsoleStore.maximumConcurrentChatPrefetches)
        #expect(stats.completedReads >= hostCount)

        var totalAgentGets = 0
        for transport in transports.values {
            totalAgentGets += await transport.chatAgentReads.count
        }
        #expect(totalAgentGets <= hostCount * 2)
    }

    @Test func queuedFifthHostPrefetchYieldsToForegroundChatOpenedDuringSlotWait() async throws {
        let satCount = ConsoleStore.maximumConcurrentChatPrefetches
        let satHosts = (0..<satCount).map { Host(address: "sat-\($0).example", username: "dev") }
        let fifthHost = Host(address: "fifth.example", username: "dev")
        let satGate = ScriptedTransportCallGate()
        let p2Gate = ScriptedTransportCallGate()
        defer {
            Task {
                await satGate.open()
                await p2Gate.open()
            }
        }
        let satCompleted = OSAllocatedUnfairLock(initialState: 0)
        let p1State = OSAllocatedUnfairLock(initialState: (reads: 0, readWhileP2Held: false))
        let p2Held = OSAllocatedUnfairLock(initialState: false)
        var transports: [Host.ID: ScriptedTransport] = [:]

        for (index, host) in satHosts.enumerated() {
            let sessionID = String(format: "10000000-0000-4000-8000-%012d", index + 1)
            let session = AgentSessionInfo(
                agent: "claude", kind: .id, source: "herdr:claude", value: sessionID)
            let info = AgentInfo(
                agentStatus: .idle, focused: false, paneID: "w1:p1", revision: 1,
                tabID: "t1", terminalID: "term-1", workspaceID: "w1", agent: "claude",
                agentSession: session, cwd: "/home/dev/proj")
            let transport = ScriptedTransport(snapshot: .fixture(agents: [info]))
            let files = VirtualHostFiles()
            let path = "/home/dev/.claude/projects/-home-dev-proj/\(sessionID).jsonl"
            await files.write(NumberedChatReducer.lines(0..<3), at: path)
            let base = files.hostFiles()
            let gatedFiles = ChatHostFiles(
                status: base.status,
                list: base.list,
                read: { range in
                    await satGate.waitUntilOpen()
                    defer { satCompleted.withLock { $0 += 1 } }
                    return try await base.read(range)
                },
                home: base.home,
                queryDevin: base.queryDevin,
                queryOpenCode: base.queryOpenCode,
                accountDirectories: base.accountDirectories)
            await transport.scriptChat(files: gatedFiles, agent: Agent(info))
            transports[host.id] = transport
        }

        let p1SessionID = "20000000-0000-4000-8000-000000000001"
        let p2SessionID = "20000000-0000-4000-8000-000000000002"
        let p1Info = AgentInfo(
            agentStatus: .idle, focused: false, paneID: "w1:p1", revision: 1,
            tabID: "t1", terminalID: "term-1", workspaceID: "w1", agent: "claude",
            agentSession: AgentSessionInfo(
                agent: "claude", kind: .id, source: "herdr:claude", value: p1SessionID),
            cwd: "/home/dev/proj")
        let p2Info = AgentInfo(
            agentStatus: .idle, focused: false, paneID: "w1:p2", revision: 1,
            tabID: "t2", terminalID: "term-2", workspaceID: "w1", agent: "claude",
            agentSession: AgentSessionInfo(
                agent: "claude", kind: .id, source: "herdr:claude", value: p2SessionID),
            cwd: "/home/dev/proj")
        let fifthTransport = ScriptedTransport(snapshot: .fixture(agents: [p1Info, p2Info]))
        let fifthFiles = VirtualHostFiles()
        let p1Path = "/home/dev/.claude/projects/-home-dev-proj/\(p1SessionID).jsonl"
        let p2Path = "/home/dev/.claude/projects/-home-dev-proj/\(p2SessionID).jsonl"
        await fifthFiles.write(NumberedChatReducer.lines(0..<3), at: p1Path)
        await fifthFiles.write(NumberedChatReducer.lines(0..<3), at: p2Path)
        let fifthBase = fifthFiles.hostFiles()
        let fifthGatedFiles = ChatHostFiles(
            status: fifthBase.status,
            list: fifthBase.list,
            read: { range in
                if range.path == p2Path {
                    p2Held.withLock { $0 = true }
                    await p2Gate.waitUntilOpen()
                    p2Held.withLock { $0 = false }
                } else if range.path == p1Path {
                    let held = p2Held.withLock { $0 }
                    p1State.withLock { state in
                        state.reads += 1
                        if held { state.readWhileP2Held = true }
                    }
                }
                return try await fifthBase.read(range)
            },
            home: fifthBase.home,
            queryDevin: fifthBase.queryDevin,
            queryOpenCode: fifthBase.queryOpenCode,
            accountDirectories: fifthBase.accountDirectories)
        await fifthTransport.scriptChat(files: fifthGatedFiles, agent: Agent(p2Info))
        transports[fifthHost.id] = fifthTransport

        let transportsByHost = transports
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            chatPrefetchRetryDelay: .milliseconds(20),
            chatCache: VolatileChatTranscriptCache(),
            makeSession: { host, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: {
                        guard let transport = transportsByHost[host.id] else {
                            throw TransportError.sshUnreachable(detail: "unscripted")
                        }
                        return transport
                    },
                    keepalive: nil)
            },
            chatAdapter: { _ in NumberedChatReducer.adapter() })
        defer { console.setHosts([]) }

        // Saturate all 4 global prefetch slots first.
        console.setHosts(satHosts)
        await console.resume()
        await satGate.waitForEntry(count: satCount)

        // Add the 5th host so its w1:p1 prefetch queues on the admission semaphore.
        console.setHosts(satHosts + [fifthHost])
        for _ in 0..<200 where console.agents.count < satCount + 2 {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(console.agents.count == satCount + 2)
        try await Task.sleep(for: .milliseconds(60))

        // Open w1:p2 in the foreground while w1:p1 waits for a slot, and hold p2's initial read.
        let p2ID = ConsoleAgent.ID(hostID: fifthHost.id, paneID: "w1:p2")
        let p2Row = try #require(console.agents.first(where: { $0.id == p2ID }))
        let p2Store = try #require(console.chatStore(for: p2Row, program: .claude))
        let viewer = UUID()
        p2Store.show(viewer)
        defer { p2Store.hide(viewer) }
        await p2Gate.waitForEntry(count: 1)
        #expect(console.hasForegroundChatInitialLoad(on: fifthHost.id))

        // Switch scripted agentInfo to p1 so p1 would succeed immediately if not yielded, then free all 4 slots.
        await fifthTransport.scriptChat(files: fifthGatedFiles, agent: Agent(p1Info))
        await satGate.open()
        for _ in 0..<200 where satCompleted.withLock({ $0 }) < satCount {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(console.hasForegroundChatInitialLoad(on: fifthHost.id))
        #expect(p1State.withLock { $0.reads } == 0)
        #expect(!p1State.withLock { $0.readWhileP2Held })

        // Releasing p2's foreground load lets p1 resume and complete cleanly.
        await p2Gate.open()
        for _ in 0..<300 where p1State.withLock({ $0.reads }) == 0 {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(p1State.withLock { $0.reads } >= 1)
        #expect(!p1State.withLock { $0.readWhileP2Held })
    }

    @Test func memoryWarningPreservesRunningBackgroundWorkPromotionAcrossFullRebuild() async throws {
        let host = Host.fixture()
        let agySessionID = "92f562e4-129f-4e43-87dc-be2f661d5633"
        let subID = "22222222-2222-4000-8000-000000000001"
        let claudeInfo = AgentInfo(
            agentStatus: .idle, focused: false, paneID: "w1:p1", revision: 1,
            tabID: "t1", terminalID: "term-1", workspaceID: "w1", agent: "claude",
            agentSession: AgentSessionInfo(
                agent: "claude", kind: .id, source: "herdr:claude", value: "e951205e-24af-4a5e-baa7-3ccbebd2de2c"),
            cwd: "/home/dev/proj")
        let agyInfo = AgentInfo(
            agentStatus: .idle, focused: false, paneID: "w1:p2", revision: 1,
            tabID: "t1", terminalID: "term-2", workspaceID: "w1", agent: "agy",
            agentSession: AgentSessionInfo(
                agent: ChatProgram.agy.sessionNaming.agent,
                kind: .id,
                source: ChatProgram.agy.sessionNaming.source,
                value: agySessionID),
            cwd: "/home/dev/proj")
        let transport = ScriptedTransport(snapshot: .fixture(agents: [claudeInfo, agyInfo]))
        let files = VirtualHostFiles()
        let agyPath = "/home/dev/.gemini/antigravity-cli/brain/\(agySessionID)/.system_generated/logs/transcript_full.jsonl"
        let initialSteps: [JSONValue] = [
            AgyToolActivityTests.step(
                0, "USER_EXPLICIT", "USER_INPUT", content: "<USER_REQUEST>\nAudit router\n</USER_REQUEST>"),
            AgyToolActivityTests.step(
                1, "MODEL", "PLANNER_RESPONSE",
                calls: [
                    "invoke_subagent": .object([
                        "TypeName": .string("research"),
                        "Role": .string("Codebase Researcher"),
                        "Prompt": .string("Inspect Router.swift"),
                    ])
                ]),
            AgyToolActivityTests.step(
                2, "MODEL", "GENERIC", content: AgyTranscriptReducerTests.launchedSubagentResult(subID)),
            AgyToolActivityTests.step(
                3, "MODEL", "PLANNER_RESPONSE", content: "Launched subagent; standing by."),
        ]
        await files.write(AgyToolActivityTests.jsonl(initialSteps), at: agyPath)
        await transport.scriptChat(files: files.hostFiles(), agent: Agent(agyInfo))
        let fixedNow = try #require(ISO8601DateFormatter().date(from: "2026-11-07T16:25:00Z"))
        let store = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            chatPrefetchRetryDelay: .milliseconds(10),
            chatCache: VolatileChatTranscriptCache(),
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions, connect: { transport },
                    keepalive: nil)
            },
            chatTiming: AgentChatStore.Timing(activeInterval: .milliseconds(15), idleInterval: .milliseconds(15)),
            chatNow: { fixedNow })
        defer { store.setHosts([]) }
        let agyID = ConsoleAgent.ID(hostID: host.id, paneID: "w1:p2")

        store.setHosts([host])
        await store.resume()

        for _ in 0..<300 where store.agents.first(where: { $0.id == agyID })?.agent.status != .working {
            try await Task.sleep(for: .milliseconds(15))
        }
        try #require(store.agents.first(where: { $0.id == agyID })?.agent.status == .working)
        let agyRow = try #require(store.agents.first(where: { $0.id == agyID }))
        let chat = try #require(store.chatStore(for: agyRow, program: .agy))
        #expect(chat.hasRunningBackgroundWork)

        // Memory warning sheds inactive memory without dropping active background-work tracking.
        store.handleMemoryWarning()
        #expect(chat.hasRunningBackgroundWork)

        // Trigger a full order rebuild via a sibling event and verify Working survives.
        _ = await transport.emit(.agentStatusChanged(paneID: "w1:p1", status: .done))
        for _ in 0..<100 where store.agents.first(where: { $0.agent.paneID == "w1:p1" })?.agent.status != .done {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(store.agents.first(where: { $0.id == agyID })?.agent.status == .working)

        // Completion clears the promotion back to Idle once the hidden watcher reads it.
        let completionSteps: [JSONValue] = [
            AgyToolActivityTests.step(
                4, "SYSTEM_SDK", "SYSTEM_MESSAGE",
                content: AgyTranscriptReducerTests.systemMessage(
                    timestamp: "2026-11-07T16:26:00Z", sender: subID,
                    content: "Found 3 callers.")),
            AgyToolActivityTests.step(5, "MODEL", "PLANNER_RESPONSE", content: "All callers verified."),
        ]
        await files.append(AgyToolActivityTests.jsonl(completionSteps), to: agyPath)

        for _ in 0..<300 where store.agents.first(where: { $0.id == agyID })?.agent.status != .idle {
            try await Task.sleep(for: .milliseconds(15))
        }
        #expect(store.agents.first(where: { $0.id == agyID })?.agent.status == .idle)
    }

    @Test func sessionUsageStoresBoundedByCapAndTrimmedOnMemoryWarning() async throws {
        let host = Host(address: "usage.example", username: "dev")
        let count = ConsoleStore.maximumSessionUsageStores + 6
        let agentInfos = (0..<count).map { index in
            AgentInfo.fixture(
                paneID: "w1:p\(index)",
                status: .idle,
                workspaceID: "w1",
                kind: "omp",
                title: "Agent \(index)")
        }
        let panes = (0..<count).map { index in
            PaneInfo(
                agentStatus: .idle, focused: index == 0, paneID: "w1:p\(index)", revision: 1,
                tabID: "w1:t\(index)", terminalID: "term_w1:p\(index)", workspaceID: "w1")
        }
        let snapshot = SessionSnapshot(
            agents: agentInfos,
            layouts: [],
            panes: panes,
            protocolVersion: 17,
            tabs: [],
            version: "0.7.5-fake",
            workspaces: [.fixture(workspaceID: "w1", label: "Proj")])
        let transport = ScriptedTransport(snapshot: snapshot)
        let console = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            prefetchesProcessBoundChats: false,
            chatCache: VolatileChatTranscriptCache(),
            makeSession: { _, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: { transport },
                    keepalive: nil)
            })
        defer { console.setHosts([]) }

        console.setHosts([host])
        await console.resume()
        for _ in 0..<200 where console.agents.count < count {
            try await Task.sleep(for: .milliseconds(10))
        }
        try #require(console.agents.count == count)

        let viewedID = ConsoleAgent.ID(hostID: host.id, paneID: "w1:p0")
        let viewer = UUID()
        let viewedStore = console.sessionUsageStore(for: viewedID)
        console.setAgentShown(viewedID, viewer: viewer, scene: UUID())

        for index in 1..<count {
            let id = ConsoleAgent.ID(hostID: host.id, paneID: "w1:p\(index)")
            _ = console.sessionUsageStore(for: id)
            #expect(console.liveSessionUsageStoreCountForTesting <= ConsoleStore.maximumSessionUsageStores)
        }

        #expect(console.liveSessionUsageStoreCountForTesting == ConsoleStore.maximumSessionUsageStores)
        #expect(console.liveSessionUsageStoreIDsForTesting.contains(viewedID))
        #expect(console.sessionUsageStore(for: viewedID) === viewedStore)

        _ = AgentKindMark(kind: .claude).menuImage(style: .dark)
        #expect(!AgentKindMenuGlyphCache.images.isEmpty)

        console.handleMemoryWarning()
        #expect(AgentKindMenuGlyphCache.images.isEmpty)
        #expect(console.liveSessionUsageStoreIDsForTesting == [viewedID])
        #expect(console.sessionUsageStore(for: viewedID) === viewedStore)
    }

    @Test func terminalAccessMaterializesAttachWhenFlippingToTerminalLiveInAnotherWindow() async throws {
        #expect(
            AgentDetailView.terminalAccessAction(
                access: .liveInAnotherWindow(canTakeOver: true), hasRetainedAgent: false, hasAttach: false)
                == .materializePrivateAttachAndLeave)
        #expect(
            AgentDetailView.terminalAccessAction(
                access: .liveInAnotherWindow(canTakeOver: true), hasRetainedAgent: false, hasAttach: true)
                == .leaveExistingAttach)
        #expect(
            AgentDetailView.terminalAccessAction(
                access: .liveInAnotherWindow(canTakeOver: false), hasRetainedAgent: true, hasAttach: true)
                == .releaseRetainedAndReplaceWithPrivateAttach)
        #expect(
            AgentDetailView.terminalAccessAction(
                access: .holds, hasRetainedAgent: false, hasAttach: false)
                == .prepareRetainedAndRejoin)

        // Behavioral check: a private attach materialized under .liveInAnotherWindow must stay
        // left/non-attached even when AgentTerminalView.onAppear subsequently calls rejoin(),
        // and only replace/attach once terminalAccess becomes .holds.
        var access: HostTerminalAccess = .liveInAnotherWindow(canTakeOver: true)
        let runCalls = OSAllocatedUnfairLock(initialState: 0)
        let attach = AgentAttachStore(
            target: "w1:p1",
            paneTitle: "Agent",
            transportGeneration: 1,
            isOnStage: {
                AgentDetailView.isPrivateAttachOnStage(
                    isOnStage: true, hasSceneEnded: false, terminalAccess: access)
            },
            runTerminal: { _, _ in
                runCalls.withLock { $0 += 1 }
            },
            closePane: {})

        let initialTerminalID = attach.terminal.surfaceID
        await attach.leaveForTerminalHandoff().value
        attach.rejoin()
        try await Task.sleep(for: .milliseconds(30))
        #expect(attach.terminal.surfaceID == initialTerminalID)
        #expect(attach.publishedReplacementCount == 0)
        #expect(runCalls.withLock { $0 } == 0)

        access = .holds
        attach.rejoin()
        let deadline = ContinuousClock.now + .seconds(1)
        while attach.terminal.surfaceID == initialTerminalID, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(attach.terminal.surfaceID != initialTerminalID)
        #expect(attach.publishedReplacementCount == 1)
    }
}

@MainActor
@Observable
private final class DetailVisibilityBox {
    var isVisible = true
}
