import AppIntents
import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Action queue widget, intents and Spotlight", .serialized)
struct ActionQueueWidgetTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)

    // MARK: Snapshot

    @Test func theFileHoldsOnlyCountKindsAndTime() throws {
        try Self.withContainer { container in
            let publisher = ActionQueueWidgetPublisher(
                store: ActionQueueWidgetSnapshotStore(containerURL: container), reloadTimelines: {})
            publisher.publish([
                Self.agent("secret-pane-1", kind: "codex", status: .blocked),
                Self.agent("secret-pane-2", kind: "claude", status: .blocked),
                Self.agent("secret-pane-3", kind: "claude", status: .blocked),
                Self.agent("secret-pane-4", kind: "secret-kind", status: .blocked),
                Self.agent("secret-pane-5", kind: "gemini", status: .working),
            ], now: Self.now)

            let files = try FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil)
            let data = try Data(contentsOf: #require(files.first))
            #expect(files.count == 1)
            // The Lock Screen widget reads it while the device is locked. The
            // simulator may not report the protection.
            let protection = try FileManager.default.attributesOfItem(
                atPath: #require(files.first).path)[.protectionKey] as? FileProtectionType
            #expect(protection == nil || protection == .completeUntilFirstUserAuthentication)
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(Set(object.keys) == ["version", "blockedCount", "agentKinds", "asOf"])
            #expect(object["blockedCount"] as? Int == 4)
            #expect(object["agentKinds"] as? [String] == ["Claude Code", "Codex"])
            #expect(!String(decoding: data, as: UTF8.self).localizedCaseInsensitiveContains("secret"))
        }
    }

    @Test func aSnapshotReadsBackAndOthersReadAsNoneOrFail() throws {
        try Self.withContainer { container in
            let store = ActionQueueWidgetSnapshotStore(containerURL: container)
            #expect(try store.read() == nil)
            var snapshot = ActionQueueWidgetSnapshot(blockedCount: 2, agentKinds: ["Codex"], asOf: Self.now)
            try store.write(snapshot)
            #expect(try store.read() == snapshot)

            snapshot.version += 1
            try store.write(snapshot)
            #expect(try store.read() == nil)

            let file = try #require(
                FileManager.default.contentsOfDirectory(at: container, includingPropertiesForKeys: nil).first)
            try Data("{".utf8).write(to: file)
            #expect(throws: DecodingError.self) { try store.read() }
        }
        #expect(throws: ActionQueueWidgetSnapshotStore.Failure.noAppGroup) {
            try ActionQueueWidgetSnapshotStore(containerURL: nil).read()
        }
    }

    @Test func thePublisherReloadsOnChangeAgeAndAfterAFailedWrite() throws {
        try Self.withContainer { parent in
            let container = parent.appendingPathComponent("later")
            var reloads = 0
            let publisher = ActionQueueWidgetPublisher(
                store: ActionQueueWidgetSnapshotStore(containerURL: container), reloadTimelines: { reloads += 1 })
            let blocked = [Self.agent("p1", kind: "claude", status: .blocked)]
            publisher.publish(blocked, now: Self.now)
            #expect(reloads == 0)

            // The same Agents are written once the container is there.
            try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
            publisher.publish(blocked, now: Self.now)
            publisher.publish(blocked, now: Self.now + 60)
            #expect(reloads == 1)
            publisher.publish(blocked, now: Self.now + ActionQueueWidgetPublisher.refreshInterval)
            #expect(reloads == 2)
            publisher.publish([], now: Self.now + ActionQueueWidgetPublisher.refreshInterval)
            #expect(reloads == 3)
        }
    }

    // MARK: Links and intents

    @Test(arguments: [
        "kevin://queue", "kevin://usage", "kevin://drive", "kevin://drive-mode", "kevin://queue/drive?start=1",
        "kevin://start-drive-mode",
    ])
    func noLinkStartsDriveMode(link: String) throws {
        let navigator = KevinIntentNavigator.shared
        _ = navigator.takeDestination()
        let url = try #require(URL(string: link))
        _ = ActionQueueWidgetLink.matches(url)
        _ = UsageWidgetLink.target(from: url)
        _ = AgentActivityLink.target(from: url)
        #expect(navigator.request == nil)
    }

    @Test func theWidgetsLinkOpensTheQueueAlone() throws {
        #expect(ActionQueueWidgetLink.matches(try #require(ActionQueueWidgetLink.url)))
        #expect(!ActionQueueWidgetLink.matches(try #require(URL(string: "kevin://usage"))))
        #expect(!ActionQueueWidgetLink.matches(try #require(URL(string: "https://queue"))))
        #expect(!ActionQueueWidgetLink.matches(try #require(URL(string: "kevin://queue/drive?start=1"))))
    }

    @Test func intentsOnlyLeaveADestination() async throws {
        let navigator = KevinIntentNavigator.shared
        _ = try await StartDriveModeIntent().perform()
        #expect(navigator.takeDestination() == .driveMode)
        _ = try await TriageNextBlockedIntent().perform()
        #expect(navigator.takeDestination() == .nextBlockedAgent)
        _ = try await OpenUsageIntent().perform()
        #expect(navigator.takeDestination() == .usage)
        #expect(navigator.takeDestination() == nil)
        #expect(StartDriveModeIntent.authenticationPolicy == .requiresAuthentication)
        #expect(StartDriveModeIntent.openAppWhenRun)
        #expect(KevinAppShortcuts.appShortcuts.count == 3)
    }

    @Test func aStaleRequestIsDroppedAndTheLatestWins() {
        let navigator = KevinIntentNavigator()
        navigator.open(.driveMode, now: Self.now)
        #expect(navigator.takeDestination(now: Self.now + KevinIntentNavigator.lifetime) == nil)
        #expect(navigator.request == nil)
        navigator.open(.driveMode, now: Self.now + 10)
        #expect(navigator.takeDestination(now: Self.now) == nil)
        navigator.open(.driveMode, now: Self.now)
        navigator.open(.usage, now: Self.now + 1)
        #expect(navigator.takeDestination(now: Self.now + 2) == .usage)
    }

    // MARK: Spotlight

    private actor FakeIndex: AgentSpotlightIndex {
        struct Failure: Error {}
        private(set) var entries: [AgentSpotlightEntry] = []
        private(set) var adds = 0
        private var failures = 0
        private var removalGate: CheckedContinuation<Void, Never>?
        private var holdsNextRemoval = false

        var isHoldingARemoval: Bool { removalGate != nil }

        func failNextRemoval() { failures += 1 }
        func holdNextRemoval() { holdsNextRemoval = true }
        func releaseRemoval() {
            removalGate?.resume()
            removalGate = nil
        }

        func add(_ added: [AgentSpotlightEntry]) async throws {
            adds += 1
            entries += added
        }

        func removeAll() async throws {
            if failures > 0 {
                failures -= 1
                throw Failure()
            }
            if holdsNextRemoval {
                holdsNextRemoval = false
                await withCheckedContinuation { removalGate = $0 }
            }
            entries = []
        }
    }

    @Test func nothingIsIndexedUntilTheUserOptsIn() async throws {
        try await Self.withDefaults { defaults in
            let index = FakeIndex()
            let indexer = AgentSpotlightIndexer(index: index, defaults: defaults)
            await indexer.update([Self.agent("p1")])
            #expect(!indexer.isEnabled)
            #expect(await index.adds == 0)
        }
    }

    @Test func anEntryCarriesOnlyTheKindAndTheHost() {
        let entry = AgentSpotlightEntry(Self.agent("secret-pane", kind: "claude"))
        #expect(entry.agentKind == "Claude Code")
        #expect(entry.hostLabel == "Studio")
        #expect(!"\(entry)".contains("secret"))
        #expect(AgentSpotlightEntry(Self.agent("p", kind: "secret-kind")).agentKind == "Agent")
    }

    @Test func anExitedAgentAndARemovedHostLeaveWithTheNextUpdate() async throws {
        try await Self.withDefaults { defaults in
            let index = FakeIndex()
            let indexer = AgentSpotlightIndexer(index: index, defaults: defaults)
            let other = Host(name: "Build", address: "build.local", username: "dev")
            let agents = [Self.agent("p1"), Self.agent("p2"), Self.agent("p1", host: other)]
            await indexer.setEnabled(true)
            await indexer.update(agents)
            await indexer.update(agents)
            #expect(await index.adds == 1)
            #expect(await index.entries.count == 3)

            await indexer.update(Array(agents.dropFirst()))
            #expect(await index.entries.map(\.identifier) == agents.dropFirst().map {
                AgentSpotlightEntry.identifier(for: $0.id)
            })
            await indexer.update(agents.filter { $0.hostID != Self.host.id })
            #expect(await index.entries.map(\.hostLabel) == ["Build"])
            await indexer.setEnabled(false)
            #expect(await index.entries.isEmpty)
        }
    }

    /// When the removal fails, the next launch finishes it.
    @Test(arguments: [false, true])
    func optingOutDuringAnUpdateLeavesNothing(removalFails: Bool) async throws {
        try await Self.withDefaults { defaults in
            let index = FakeIndex()
            let indexer = AgentSpotlightIndexer(index: index, defaults: defaults)
            await indexer.setEnabled(true)
            await index.holdNextRemoval()
            let update = Task { await indexer.update([Self.agent("p1")]) }
            while await !index.isHoldingARemoval { await Task.yield() }
            let disable = Task { await indexer.setEnabled(false) }
            while indexer.isEnabled { await Task.yield() }
            if removalFails { await index.failNextRemoval() }
            await index.releaseRemoval()
            await update.value
            await disable.value
            #expect(await index.entries.count == (removalFails ? 1 : 0))
            await AgentSpotlightIndexer(index: index, defaults: defaults).update([])
            #expect(await index.entries.isEmpty)
        }
    }

    @Test func aFailedRemovalIsFinishedAfterARelaunch() async throws {
        try await Self.withDefaults { defaults in
            let index = FakeIndex()
            let indexer = AgentSpotlightIndexer(index: index, defaults: defaults)
            await indexer.setEnabled(true)
            await indexer.update([Self.agent("p1")])
            await index.failNextRemoval()
            await indexer.setEnabled(false)
            #expect(await index.entries.count == 1)

            await AgentSpotlightIndexer(index: index, defaults: defaults).update([Self.agent("p1")])
            #expect(await index.entries.isEmpty)
        }
    }

    @Test(arguments: [false, true])
    func aFailedRemovalWhileOnIsRetried(afterRelaunch: Bool) async throws {
        try await Self.withDefaults { defaults in
            let index = FakeIndex()
            var indexer = AgentSpotlightIndexer(index: index, defaults: defaults)
            await indexer.setEnabled(true)
            await indexer.update([Self.agent("p1")])
            await index.failNextRemoval()
            await indexer.update([])
            #expect(await index.entries.count == 1)

            if afterRelaunch { indexer = AgentSpotlightIndexer(index: index, defaults: defaults) }
            await indexer.update([])
            #expect(await index.entries.isEmpty)
        }
    }

    // MARK: Fixtures

    private static let host = Host(name: "Studio", address: "studio.local", username: "dev")

    private static func agent(
        _ paneID: String, kind: String = "claude", status: AgentStatus = .idle, host: Host? = nil
    ) -> ConsoleAgent {
        let host = host ?? Self.host
        return ConsoleAgent(
            hostID: host.id, hostName: host.displayName,
            agent: Agent(
                terminalID: "secret-terminal", kind: kind, title: "secret title", status: status,
                workspaceID: "secret-workspace", tabID: "secret-tab", paneID: paneID, cwd: "/var/empty/secret",
                revision: 1),
            workspaceLabel: "secret label", repositoryCheckout: nil)
    }

    private static func withContainer(_ body: (URL) throws -> Void) throws {
        let container = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: container) }
        try body(container)
    }

    private static func withDefaults(_ body: @MainActor (UserDefaults) async throws -> Void) async throws {
        let suite = "action-queue-widget-tests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        try await body(defaults)
    }
}
