import Foundation
import Observation
import Synchronization
import Testing

@testable import Heeler

/// Production-sized churn through the real cmux projection and Console store.
/// Each test prints an `AMBITION` line; only behavior and counts are asserted,
/// because wall time depends on the Simulator's host.
@MainActor
@Suite("Ambition console performance", .serialized)
struct AmbitionConsolePerfTests {
    @Test(.timeLimit(.minutes(3))) func aFleetAbsorbsSinglePaneUpdates() async throws {
        let fleet = try await ConsoleFleet(hosts: 5, workspaces: 4, panesPerWorkspace: 5)
        defer { fleet.end() }
        #expect(fleet.store.agents.count == 100)
        let rebuildsBefore = fleet.store.rebuildCountForTesting
        let sortsBefore = fleet.store.agentSortCountForTesting

        var rebuilding = Duration.zero
        for update in 0..<1_000 {
            let host = update % 5
            let pane = (update / 5) % 20
            if update.isMultiple(of: 10) {
                fleet.panes[host][pane].state = fleet.panes[host][pane].state == "working" ? "idle" : "working"
            }
            fleet.panes[host][pane].title = "step \(update)"
            try fleet.publish(host)
            rebuilding += try await fleet.settle(host) {
                fleet.row(host, pane)?.agent.terminalTitleStripped == "step \(update)"
            }
            if update.isMultiple(of: 50) { fleet.expectReferenceOrder() }
        }
        fleet.expectReferenceOrder()
        let rebuilds = fleet.store.rebuildCountForTesting - rebuildsBefore
        #expect((1_000...1_050).contains(rebuilds))
        // Only the 100 status changes can move a row.
        let sorts = fleet.store.agentSortCountForTesting - sortsBefore
        #expect((100...150).contains(sorts))
        print("AMBITION fleet updates=1000 rebuilds=\(rebuilds) sorts=\(sorts) rebuildTotal=\(rebuilding) perRebuild=\(rebuilding / 1_000)")
    }

    @Test(.timeLimit(.minutes(1))) func rowsThatComeLeaveOrArePinnedStillSort() async throws {
        let fleet = try await ConsoleFleet(hosts: 3, workspaces: 2, panesPerWorkspace: 3)
        defer { fleet.end() }
        let gone = fleet.panes[1][4].id
        fleet.panes[1][4] = .init(title: "arrived")
        try fleet.publish(1)
        _ = try await fleet.settle(1) { fleet.row(1, 4) != nil }
        #expect(!fleet.store.listedAgentIDs.contains { $0.paneID == gone })
        #expect(!fleet.store.terminals.contains { $0.paneID == gone })
        #expect(fleet.store.terminals.map(\.hostID) == fleet.hosts.flatMap { Array(repeating: $0.id, count: 6) })
        fleet.expectReferenceOrder()

        let pinned = fleet.panes[2][5].id
        fleet.store.togglePin(hostID: fleet.hosts[2].id, paneID: pinned)
        #expect(fleet.store.agents.first?.agent.paneID == pinned)
        fleet.panes[2][5].title = "pinned"
        try fleet.publish(2)
        _ = try await fleet.settle(2) { fleet.row(2, 5)?.agent.terminalTitleStripped == "pinned" }
        #expect(fleet.store.agents.first?.agent.paneID == pinned)
        fleet.store.togglePin(hostID: fleet.hosts[2].id, paneID: pinned)
        fleet.expectReferenceOrder()

        fleet.store.setHosts(Array(fleet.hosts.dropFirst()))
        #expect(!fleet.store.agents.contains { $0.hostID == fleet.hosts[0].id })
        #expect(!fleet.store.terminals.contains { $0.hostID == fleet.hosts[0].id })
        #expect(fleet.store.agents.count == 12)
    }

    @Test(.timeLimit(.minutes(2))) func summaryTicksLeaveTheAgentsListAlone() async throws {
        let fleet = try await ConsoleFleet(hosts: 1, workspaces: 10, panesPerWorkspace: 10)
        defer { fleet.end() }
        #expect(fleet.store.agents.count == 100)
        let rebuildsBefore = fleet.store.rebuildCountForTesting
        let publishedAgents = Mutex(false)
        withObservationTracking {
            _ = fleet.store.agents
        } onChange: {
            publishedAgents.withLock { $0 = true }
        }

        let started = ContinuousClock.now
        for tick in 0..<600 {
            let pane = tick % 100
            fleet.panes[0][pane].summary = "message \(tick)"
            fleet.panes[0][pane].at += 1_000
            try fleet.publish(0)
            try await fleet.until {
                fleet.row(0, pane).flatMap(fleet.store.listMessageMember)?.message?.text == "message \(tick)"
            }
        }
        let elapsed = ContinuousClock.now - started
        let rebuilds = fleet.store.rebuildCountForTesting - rebuildsBefore
        #expect(rebuilds == 0)
        #expect(!publishedAgents.withLock { $0 })
        print("AMBITION summaries ticks=600 rebuilds=\(rebuilds) total=\(elapsed) perTick=\(elapsed / 600)")
    }

    @Test(.timeLimit(.minutes(1))) func rapidForegroundFlapsKeepTheConnection() async throws {
        let fleet = try await ConsoleFleet(hosts: 1, workspaces: 1, panesPerWorkspace: 2)
        defer { fleet.end() }
        let dialsBefore = fleet.dials
        let activity = AppActivityCoordinator(gracePeriod: .milliseconds(10), granter: AlwaysGranted())
        let calls = ActivityCalls()
        let driver = Task {
            await ConsoleActivityDriver(
                activity: activity, console: fleet.store,
                afterSuspend: { await calls.suspended() },
                afterResume: { await calls.resumed() },
                backgroundTimeRemaining: { 25 }
            ).run()
        }
        defer { driver.cancel() }

        for _ in 0..<10 {
            activity.didEnterBackground()
            try await fleet.until { activity.phase == .suspended }
            try await Task.sleep(for: .milliseconds(90))
            activity.didBecomeActive()
            try await Task.sleep(for: .milliseconds(90))
        }
        try await fleet.until { calls.resumes == 10 && fleet.store.hostStatuses[fleet.hosts[0].id] == .connected }
        #expect(calls.suspends == 0)
        #expect(fleet.dials == dialsBefore)
        print("AMBITION flaps=10 suspends=\(calls.suspends) resumes=\(calls.resumes) redials=\(fleet.dials - dialsBefore)")
    }

    @Test(.timeLimit(.minutes(1)), arguments: [
        (grace: Duration.milliseconds(200), remaining: TimeInterval(25)),
        (grace: Duration.seconds(600), remaining: TimeInterval(6)),
    ])
    func anAbsenceThatOutlastsItsGraceOrBackgroundTimeSuspends(
        grace: Duration, remaining: TimeInterval
    ) async throws {
        let fleet = try await ConsoleFleet(hosts: 1, workspaces: 1, panesPerWorkspace: 2)
        defer { fleet.end() }
        let activity = AppActivityCoordinator(gracePeriod: .milliseconds(10), granter: AlwaysGranted())
        let calls = ActivityCalls()
        let driver = Task {
            await ConsoleActivityDriver(
                activity: activity, console: fleet.store,
                afterSuspend: { await calls.suspended() },
                suspendGrace: grace, backgroundTimeRemaining: { remaining }
            ).run()
        }
        defer { driver.cancel() }
        activity.didEnterBackground()
        try await fleet.until { calls.suspends == 1 }
        #expect(fleet.store.hostStatuses[fleet.hosts[0].id] == .suspended)
        activity.didBecomeActive()
        try await fleet.until { fleet.store.hostStatuses[fleet.hosts[0].id] == .connected }
    }
}

@MainActor
private final class ActivityCalls {
    private(set) var suspends = 0
    private(set) var resumes = 0
    func suspended() { suspends += 1 }
    func resumed() { resumes += 1 }
}

@MainActor
private final class AlwaysGranted: BackgroundExecutionGranting {
    private var granted = 0

    func begin(onExpiration _: @escaping @MainActor @Sendable () -> Void) -> BackgroundExecutionToken? {
        granted += 1
        return BackgroundExecutionToken(rawValue: granted)
    }

    func end(_: BackgroundExecutionToken) {}
}

/// cmux Hosts whose every dial connects and lists the panes as they stand.
@MainActor
private final class ConsoleFleet {
    struct Pane {
        let id = UUID().uuidString
        var title = "shell"
        var state = "idle"
        var summary = "hello"
        var at = 1_800_000_000_000
    }

    let hosts: [Host]
    let store: ConsoleStore
    var panes: [[Pane]]
    private let workspaceIDs: [[String]]
    private let panesPerWorkspace: Int
    private let links: LinkBook
    private let defaultsSuite = "ambition-fleet-\(UUID().uuidString)"

    var dials: Int { links.dials.withLock { $0.values.reduce(0, +) } }

    init(hosts count: Int, workspaces: Int, panesPerWorkspace: Int) async throws {
        let links = LinkBook()
        self.links = links
        self.panesPerWorkspace = panesPerWorkspace
        hosts = (0..<count).map {
            Host(name: "host-\($0)", address: "10.0.0.\($0 + 1)", username: "dev", serverKind: .cmux)
        }
        panes = (0..<count).map { _ in (0..<workspaces * panesPerWorkspace).map { _ in Pane() } }
        workspaceIDs = (0..<count).map { _ in (0..<workspaces).map { _ in UUID().uuidString } }
        let defaults = try #require(UserDefaults(suiteName: defaultsSuite))
        store = ConsoleStore(
            connectCmux: { host, _ in
                let link = RecordingCmuxTransport()
                links.dialed(host.id, link)
                return link
            }, switcherDefaults: defaults)
        for host in 0..<count { try record(host) }
        store.setHosts(hosts)
        await store.resume()
        try await until { self.store.agents.count == self.panes.joined().count }
    }

    func end() {
        store.setHosts([])
        UserDefaults.standard.removePersistentDomain(forName: defaultsSuite)
    }

    func row(_ host: Int, _ pane: Int) -> ConsoleAgent? {
        store.agents.first { $0.hostID == hosts[host].id && $0.agent.paneID == panes[host][pane].id }
    }

    func publish(_ host: Int) throws {
        try record(host)
        links.sendListing(hosts[host].id)
    }

    /// Runs the pending rebuild as soon as the projection has asked for it,
    /// in place of the store's coalescing wait, and says what it took.
    func settle(_ host: Int, _ done: () -> Bool) async throws -> Duration {
        var spent = Duration.zero
        try await until {
            let started = ContinuousClock.now
            await self.store.checkDesktopApp(on: self.hosts[host].id)
            spent += ContinuousClock.now - started
            return done()
        }
        return spent
    }

    func until(
        _ condition: () async -> Bool, sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return }
            try await Task.sleep(for: .microseconds(200))
        }
        Issue.record("Timed out", sourceLocation: sourceLocation)
    }

    func expectReferenceOrder(sourceLocation: SourceLocation = #_sourceLocation) {
        let order = Dictionary(uniqueKeysWithValues: hosts.enumerated().map { ($0.element.id, $0.offset) })
        #expect(
            store.agents.map(\.id) == store.agents.shuffled().consoleSorted(serverOrder: order).map(\.id),
            sourceLocation: sourceLocation)
        for (host, rows) in panes.enumerated() {
            for (index, pane) in rows.enumerated() {
                let shown = row(host, index)?.agent
                #expect(shown?.terminalTitleStripped == pane.title, sourceLocation: sourceLocation)
                #expect(shown?.status.rawValue == pane.state, sourceLocation: sourceLocation)
            }
        }
    }

    private func record(_ host: Int) throws {
        let spaces = workspaceIDs[host].enumerated().map { index, id -> [String: Any] in
            let first = index * panesPerWorkspace
            return [
                "id": id, "title": "work \(index)",
                "terminals": panes[host][first..<first + panesPerWorkspace].map { pane -> [String: Any] in
                    [
                        "id": pane.id, "title": pane.title, "is_ready": true, "foreground_pid": 42,
                        "agent_source": "codex", "agent_state": pane.state, "output_at_ms": pane.at,
                        "summary": ["k": "said", "text": pane.summary, "at": pane.at] as [String: Any],
                    ]
                },
            ]
        }
        let data = try JSONSerialization.data(withJSONObject: ["groups": [], "workspaces": spaces])
        let listing = try JSONDecoder().decode(CmuxInventory.self, from: data)
        links.listings.withLock { $0[hosts[host].id] = listing }
    }
}

private final class LinkBook: Sendable {
    let listings = Mutex<[Host.ID: CmuxInventory]>([:])
    let dials = Mutex<[Host.ID: Int]>([:])
    private let links = Mutex<[Host.ID: RecordingCmuxTransport]>([:])

    func dialed(_ host: Host.ID, _ link: RecordingCmuxTransport) {
        let generation = dials.withLock { dials in
            dials[host, default: 0] += 1
            return dials[host, default: 0]
        }
        links.withLock { $0[host] = link }
        link.eventsPipe.continuation.yield(.connected(generation: generation, socket: "fixture"))
        sendListing(host)
    }

    func sendListing(_ host: Host.ID) {
        guard let link = links.withLock({ $0[host] }), let listing = listings.withLock({ $0[host] }),
            let generation = dials.withLock({ $0[host] })
        else { return }
        link.eventsPipe.continuation.yield(.inventory(generation: generation, listing))
    }
}
