import Foundation
import Observation
import os
import Synchronization
import Testing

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
}
