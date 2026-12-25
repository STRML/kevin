import Foundation
import Testing

@testable import Heeler

@Suite("Action queue state machine")
@MainActor
struct ActionQueueStateMachinePropertyTests {
    private typealias AgentID = ConsoleAgent.ID

    /// What the user should see for one Agent, from the rules rather than
    /// the store's bookkeeping.
    private struct Expectation {
        var tier: ActionQueueKind?
        var since: Date?
        /// A turn the user marked read, until the Agent leaves attention.
        var isRead = false
        /// A prompt the user hid, until the Agent leaves `.blocked` or asks
        /// something else.
        var isPromptHidden = false
        /// The newest card this blocked episode showed.
        var shownCard: String?
        /// The prompt the user dismissed: its summary and its card.
        var dismissedSummary: String?
        var dismissedCard: String?

        var isDismissed: Bool { tier == .blocked ? isPromptHidden : isRead }
    }

    private struct LiveAgent {
        let id: AgentID
        let hostName: String
        var status: AgentStatus
        var isPresent = true
        var summary: String?
        var card: String?
        var activity: Date?

        var tier: ActionQueueKind? { isPresent ? ActionQueueKind(status: status) : nil }
        var isTracked: Bool { isPresent && [.blocked, .error, .done, .idle].contains(status) }
    }

    @MainActor
    private final class World {
        var agents: [LiveAgent]
        var expected: [AgentID: Expectation] = [:]
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var reconnecting: Set<Host.ID> = []
        let flakyHost: Host.ID
        /// Dismissals undone since the last sync show a provisional age.
        var restored: Set<AgentID> = []

        init() {
            let hosts = (1...3).map { UUID(uuidString: "00000000-0000-4000-8000-00000000000\($0)")! }
            flakyHost = hosts[0]
            agents = hosts.enumerated().flatMap { hostIndex, host in
                (0..<4).map { pane in
                    LiveAgent(
                        id: AgentID(hostID: host, paneID: "pane-\(pane)"), hostName: "host-\(hostIndex % 2)",
                        status: .working)
                }
            }
        }

        var hostIDs: [Host.ID] { Array(Set(agents.map(\.id.hostID))).sorted { $0.uuidString < $1.uuidString } }

        var visible: Set<AgentID> {
            Set(agents.filter { $0.tier != nil && expected[$0.id]?.isDismissed != true }.map(\.id))
        }

        func card(for id: AgentID) -> BlockedCard? {
            guard let command = agents.first(where: { $0.id == id })?.card else { return nil }
            let options = [
                DialogOption(ordinal: 1, number: 1, label: "Yes", role: .approve, isFocused: true),
                DialogOption(ordinal: 2, number: 2, label: "No", role: .decline),
            ]
            let dialog = BlockedDialog(
                kind: .claudeBash, title: "Bash command", sourceSuffix: nil, positionLabel: nil, body: [command],
                progress: nil, options: options, rows: 0..<4,
                fingerprint: DialogFingerprint(
                    program: .claude, kind: .claudeBash, title: "Bash command", sourceSuffix: nil, body: [command],
                    progress: nil, options: options),
                focus: DialogFocusState(focusedOrdinal: 1), subject: DialogSubject())
            return BlockedCard(dialog: dialog, request: nil)
        }

        /// Moves the outside world. A reconnecting Host reports nothing new:
        /// its Agents can only drop out and come back as they were.
        func advance(_ rng: inout SeededSplitMix64) {
            now += TimeInterval(rng.nextInt(in: 1...600))
            if rng.nextBool(probability: 0.15) {
                reconnecting = reconnecting.isEmpty ? [flakyHost] : []
            }
            for index in agents.indices {
                if reconnecting.contains(agents[index].id.hostID) {
                    if rng.nextBool(probability: 0.3) { agents[index].isPresent.toggle() }
                    continue
                }
                agents[index].isPresent = rng.nextBool(probability: 0.95)
                if rng.nextBool(probability: 0.25) {
                    agents[index].status = rng.pick(from: [.blocked, .blocked, .error, .done, .idle, .working])
                }
                if rng.nextBool(probability: 0.15) {
                    agents[index].summary = rng.pick(from: [nil, "", "alpha", "bravo"])
                }
                if rng.nextBool(probability: 0.15) {
                    agents[index].card = rng.pick(from: [nil, "ls", "pwd"])
                }
                if rng.nextBool(probability: 0.3) {
                    agents[index].activity = rng.nextBool() ? now - TimeInterval(rng.nextInt(in: 0...900)) : nil
                }
            }
        }

        func expectSync() {
            restored = []
            for agent in agents {
                guard agent.isTracked || !reconnecting.contains(agent.id.hostID) else { continue }
                expected[agent.id] = agent.isTracked ? expectation(for: agent) : nil
            }
        }

        private func expectation(for agent: LiveAgent) -> Expectation {
            var next = expected[agent.id] ?? Expectation()
            let entersTier = next.tier != agent.tier
            if agent.tier == .blocked {
                if entersTier {
                    next.since = now
                    next.isPromptHidden = false
                    next.shownCard = nil
                } else if next.isPromptHidden, promptChanged(from: next, to: agent) {
                    next.isPromptHidden = false
                }
                if !next.isPromptHidden { next.shownCard = agent.card ?? next.shownCard }
            } else if agent.tier == nil {
                next.since = nil
            } else if entersTier || next.since == nil {
                next.since = agent.activity ?? now
            }
            next.tier = agent.tier
            return next
        }

        private func promptChanged(from dismissed: Expectation, to agent: LiveAgent) -> Bool {
            func differs(_ old: String?, _ new: String?) -> Bool {
                guard let old, let new, !old.isEmpty, !new.isEmpty else { return false }
                return old != new
            }
            return differs(dismissed.dismissedSummary, agent.summary) || differs(dismissed.dismissedCard, agent.card)
        }

        func expectDismissal(of id: AgentID) {
            guard let agent = agents.first(where: { $0.id == id }), var dismissed = expected[id] else { return }
            guard dismissed.tier == .blocked else {
                dismissed.isRead = true
                expected[id] = dismissed
                return
            }
            dismissed.isPromptHidden = true
            dismissed.dismissedSummary = agent.summary
            dismissed.dismissedCard = dismissed.shownCard
            expected[id] = dismissed
        }

        func consoleAgents() -> [ConsoleAgent] {
            agents.filter(\.isPresent).map { live in
                ConsoleAgent(
                    hostID: live.id.hostID, hostName: live.hostName,
                    agent: Agent(
                        terminalID: "terminal-\(live.id.paneID)", kind: "claude", title: "Task", status: live.status,
                        workspaceID: "w1", tabID: "w1:t1", paneID: live.id.paneID, cwd: "/work", revision: 1),
                    workspaceLabel: "Work", repositoryCheckout: nil)
            }
        }

        func values<Value>(_ value: (LiveAgent) -> Value?) -> [AgentID: Value] {
            agents.reduce(into: [:]) { $0[$1.id] = value($1) }
        }
    }

    private static func makeStore(_ world: World, liveScreen: ANSIScreen? = nil) -> ActionQueueStore {
        ActionQueueStore(
            io: ActionQueueIO(
                readScreen: { _ in
                    guard let liveScreen else { throw TransportError.cancelled }
                    return liveScreen
                },
                sendKeys: { _, _ in }, paste: { _, _ in },
                existingBlockedCard: { world.card(for: $0) }, existingGenericExcerpt: { _ in nil },
                recordAnswer: { _, _ in }, isHostReadyForInput: { _ in true }, canWriteInline: { _ in true },
                playSuccessHaptic: {}),
            now: { world.now })
    }

    private static func sync(_ store: ActionQueueStore, _ world: World) {
        store.sync(
            agents: world.consoleAgents(), activityDates: world.values(\.activity),
            messageSummaries: world.values(\.summary), reconnectingHostIDs: world.reconnecting)
        world.expectSync()
    }

    // MARK: Invariants

    private static func requireOrder(_ items: [ActionQueueItem], _ run: PropertyRun) throws {
        try run.require(ActionQueueStore.sortItems(items) == items, "the published items are not sorted")
        try run.require(ActionQueueStore.sortItems(items.reversed()) == items, "the order depends on arrival")
        for (earlier, later) in zip(items, items.dropFirst()) {
            try run.require(earlier.kind <= later.kind, "\(earlier.kind) sits above \(later.kind)")
            guard earlier.kind == later.kind else { continue }
            let isOrdered =
                earlier.kind == .blocked
                ? earlier.waitingSince <= later.waitingSince : earlier.sortTimestamp >= later.sortTimestamp
            try run.require(isOrdered, "\(earlier.id) and \(later.id) are out of order")
        }
    }

    private static func requireQueries(_ store: ActionQueueStore, _ world: World, _ run: PropertyRun) throws {
        let items = store.items
        try run.require(store.badgeCount == items.count, "badge \(store.badgeCount) for \(items.count) items")
        try run.require(store.items(filteredByHostIDs: []) == items, "an empty filter hides items")
        let perHost = world.hostIDs.map { store.items(filteredByHostIDs: [$0]) }
        try run.require(perHost.map(\.count).reduce(0, +) == items.count, "the hosts do not add up to the queue")
        for (host, filtered) in zip(world.hostIDs, perHost) {
            try run.require(filtered.allSatisfy { $0.agent.hostID == host }, "another host shows under \(host)")
        }
        for agent in world.agents {
            let others = items.map(\.id).filter { $0 != agent.id }
            try run.require(store.count(excluding: agent.id) == others.count, "count excluding \(agent.id)")
            try run.require(store.nextAgent(excluding: agent.id)?.id == others.first, "next excluding \(agent.id)")
        }
    }

    private static func requireModel(_ store: ActionQueueStore, _ world: World, _ run: PropertyRun) throws {
        let ids = store.items.map(\.id)
        try run.require(Set(ids).count == ids.count, "duplicate ids in \(ids)")
        let missing = world.visible.subtracting(ids)
        let extra = Set(ids).subtracting(world.visible)
        let prompts = missing.union(extra).map { id in
            "\(id.paneID) asks \(world.agents.first { $0.id == id }?.card ?? "nothing"), "
                + "dismissed on \(world.expected[id]?.dismissedCard ?? "nothing")"
        }
        try run.require(missing.isEmpty && extra.isEmpty, "missing \(missing), showing dismissed \(extra): \(prompts)")
        for item in store.items where !world.restored.contains(item.id) {
            let since = world.expected[item.id]?.since
            try run.require(item.waitingSince == since, "\(item.id) waits since \(item.waitingSince), not \(String(describing: since))")
        }
    }

    // MARK: Machine

    private static func dismissAll(_ store: ActionQueueStore, _ world: World, _ rng: inout SeededSplitMix64) {
        let filter = Set(world.hostIDs.filter { _ in rng.nextBool(probability: 0.4) })
        let dismissable = world.agents.filter { agent in
            world.visible.contains(agent.id) && agent.tier != .blocked
                && (filter.isEmpty || filter.contains(agent.id.hostID))
        }
        store.dismissAllDismissable(filteredByHostIDs: filter)
        for agent in dismissable { world.expectDismissal(of: agent.id) }
    }

    private static func restore(_ store: ActionQueueStore, _ world: World, _ rng: inout SeededSplitMix64) {
        let id = rng.pick(from: world.agents).id
        store.clearLocalDismissal(id)
        guard let expected = world.expected[id], expected.isRead else { return }
        world.expected[id]?.isRead = false
        guard expected.tier != .blocked else { return }
        world.expected[id]?.since = nil
        world.restored.insert(id)
    }

    private static func takeStep(_ store: ActionQueueStore, _ world: World, _ rng: inout SeededSplitMix64) {
        switch rng.nextInt(in: 0...9) {
        case 0...5:
            world.advance(&rng)
            sync(store, world)
        case 6...7:
            guard let item = store.items.isEmpty ? nil : rng.pick(from: store.items) else { return }
            store.dismiss(item.id)
            world.expectDismissal(of: item.id)
        case 8: dismissAll(store, world, &rng)
        default: restore(store, world, &rng)
        }
    }

    @Test("The queue follows its rules through any run of syncs and dismissals", arguments: UInt64(1)...10)
    func queueFollowsModel(seed: UInt64) throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        let world = World()
        let store = Self.makeStore(world)
        for step in 1...300 {
            run.step = step
            Self.takeStep(store, world, &rng)
            try Self.requireModel(store, world, run)
            try Self.requireOrder(store.items, run)
            try Self.requireQueries(store, world, run)
        }
    }

    // MARK: Found by the machine

    /// One Agent blocked on the prompt "ls".
    private static func blockedWorld() -> World {
        let world = World()
        world.agents = Array(world.agents.prefix(1))
        world.agents[0].status = .blocked
        world.agents[0].card = "ls"
        return world
    }

    @Test("A prompt that replaced another shows, and stays dismissed")
    func replacedPromptStaysDismissed() throws {
        let world = Self.blockedWorld()
        let store = Self.makeStore(world)
        Self.sync(store, world)
        let first = try #require(store.items.first).prompt
        world.agents[0].card = "pwd"
        Self.sync(store, world)
        let second = try #require(store.items.first)
        #expect(second.prompt != first)

        store.dismiss(second.id)
        Self.sync(store, world)
        #expect(store.items.isEmpty)
    }

    @Test("A sync keeps a live read that Chat's card is behind, and its dismissal")
    func liveReadOutlastsStaleCard() async throws {
        let world = Self.blockedWorld()
        let store = Self.makeStore(world, liveScreen: ScreenFixture.synthetic(["plain"]))
        Self.sync(store, world)
        let id = try #require(store.items.first).id
        let seeded = store.items.first?.prompt
        await store.enrich(agentID: id, force: true)
        let read = store.items.first?.prompt
        #expect(read != seeded)
        Self.sync(store, world)
        #expect(store.items.first?.prompt == read)

        store.dismiss(id)
        Self.sync(store, world)
        #expect(store.items.isEmpty)
    }
}
