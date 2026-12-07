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
}
