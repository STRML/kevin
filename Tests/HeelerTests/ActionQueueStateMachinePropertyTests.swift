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
        /// The newest prompt the queue has learned of, from Chat or the screen.
        var shown: Int?
        /// What the user dismissed: the summary, and the last prompt it covers.
        var dismissedSummary: String?
        var dismissedPrompt: Int?

        var isDismissed: Bool { tier == .blocked ? isPromptHidden : isRead }
    }

    private struct LiveAgent {
        let id: AgentID
        let hostName: String
        var status: AgentStatus
        var isPresent = true
        var summary: String?
        /// Prompts are numbered in the order the Agent asks them.
        var prompt = 1
        /// The prompt on Chat's card, which Chat can leave behind the screen.
        var card: Int?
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

        /// The one read the test holds open, and the prompt it saw.
        var pendingRead: (id: AgentID, prompt: Int, enrichment: Task<Void, Never>)?
        private var holdsNextRead = false
        private var readStarted: CheckedContinuation<Void, Never>?
        private var heldRead: CheckedContinuation<Void, Never>?
        private var dialogs: [Int: BlockedDialog] = [:]

        func index(_ id: AgentID) -> Int { agents.firstIndex { $0.id == id } ?? 0 }

        private static func screen(_ prompt: Int) -> ANSIScreen {
            ScreenFixture.synthetic([
                "\(SGR.bold)Command\(SGR.reset)", String(repeating: "─", count: 60), "Requesting permission for:", "",
                "   alpha \(prompt)", "", "\(SGR.bold)Run this command?\(SGR.reset)", "> 1. Yes, run command",
                "  2. Yes, and always allow alpha", "  3. No, cancel", "↑/↓ Navigate",
            ])
        }

        func dialog(_ prompt: Int) -> BlockedDialog? {
            if let known = dialogs[prompt] { return known }
            let dialog = AgyDialogParser.parse(Self.screen(prompt)).dialog
            dialogs[prompt] = dialog
            return dialog
        }

        func card(for id: AgentID) -> BlockedCard? {
            agents[index(id)].card.flatMap(dialog).map { BlockedCard(dialog: $0, request: nil) }
        }

        func read(_ id: AgentID) async -> ANSIScreen {
            let screen = Self.screen(agents[index(id)].prompt)
            guard holdsNextRead else { return screen }
            holdsNextRead = false
            await withCheckedContinuation { held in
                heldRead = held
                readStarted?.resume()
                readStarted = nil
            }
            return screen
        }

        func holdRead(of id: AgentID, by store: ActionQueueStore) async {
            holdsNextRead = true
            await withCheckedContinuation { started in
                readStarted = started
                let enrichment = Task { await store.enrich(agentID: id, force: true) }
                pendingRead = (id, agents[index(id)].prompt, enrichment)
            }
        }

        func releaseRead() async {
            guard let read = pendingRead else { return }
            pendingRead = nil
            heldRead?.resume()
            heldRead = nil
            await read.enrichment.value
            learn(read.prompt, for: read.id)
        }

        /// The queue never goes back to a prompt older than one it learned of.
        func learn(_ prompt: Int?, for id: AgentID) {
            let newest = [expected[id]?.shown, prompt].compactMap(\.self).max()
            expected[id]?.shown = newest
        }

        /// Agents ask new things, and Chat now and then looks at the screen or
        /// closes. The queue hears of it at its next sync or read.
        func movePrompts(_ rng: inout SeededSplitMix64) {
            for index in agents.indices where !reconnecting.contains(agents[index].id.hostID) {
                if rng.nextBool(probability: 0.5) { agents[index].card = rng.pick(from: [nil, agents[index].prompt]) }
                if rng.nextBool(probability: 0.4) { agents[index].prompt += 1 }
            }
        }

        /// Moves the outside world. A reconnecting Host reports nothing new:
        /// its Agents can only drop out and come back as they were.
        func advance(_ rng: inout SeededSplitMix64) {
            now += TimeInterval(rng.nextInt(in: 1...600))
            if rng.nextBool(probability: 0.15) {
                reconnecting = reconnecting.isEmpty ? [flakyHost] : []
            }
            movePrompts(&rng)
            for index in agents.indices where agents[index].id != pendingRead?.id {
                if reconnecting.contains(agents[index].id.hostID) {
                    if rng.nextBool(probability: 0.3) { agents[index].isPresent.toggle() }
                    continue
                }
                agents[index].isPresent = rng.nextBool(probability: 0.95)
                if rng.nextBool(probability: 0.25) {
                    agents[index].status = rng.pick(from: [.blocked, .blocked, .error, .done, .idle, .working])
                }
                if rng.nextBool(probability: 0.3) {
                    agents[index].summary = rng.pick(from: [nil, "", "alpha", "bravo"])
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
                    next.shown = nil
                } else if next.isPromptHidden, promptChanged(from: next, to: agent) {
                    next.isPromptHidden = false
                }
                next.dismissedPrompt = next.dismissedPrompt ?? agent.card
                if !next.isPromptHidden { next.shown = [next.shown, agent.card].compactMap(\.self).max() }
            } else if agent.tier == nil {
                next.since = nil
            } else if entersTier || next.since == nil {
                next.since = agent.activity ?? now
            }
            next.tier = agent.tier
            return next
        }

        private func promptChanged(from dismissed: Expectation, to agent: LiveAgent) -> Bool {
            if let card = agent.card, let covered = dismissed.dismissedPrompt, card > covered { return true }
            guard let old = dismissed.dismissedSummary, let new = agent.summary, !old.isEmpty, !new.isEmpty else {
                return false
            }
            return old != new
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
            dismissed.dismissedPrompt = dismissed.shown
            expected[id] = dismissed
        }

        func consoleAgents() -> [ConsoleAgent] {
            agents.filter(\.isPresent).map { live in
                ConsoleAgent(
                    hostID: live.id.hostID, hostName: live.hostName,
                    agent: Agent(
                        terminalID: "terminal-\(live.id.paneID)", kind: "agy", title: "Task", status: live.status,
                        workspaceID: "w1", tabID: "w1:t1", paneID: live.id.paneID, cwd: "/work", revision: 1),
                    workspaceLabel: "Work", repositoryCheckout: nil)
            }
        }

        func values<Value>(_ value: (LiveAgent) -> Value?) -> [AgentID: Value] {
            agents.reduce(into: [:]) { $0[$1.id] = value($1) }
        }
    }

    private static func makeStore(_ world: World) -> ActionQueueStore {
        ActionQueueStore(
            io: ActionQueueIO(
                readScreen: { await world.read($0.id) }, sendKeys: { _, _ in }, paste: { _, _ in },
                existingBlockedCard: { world.card(for: $0) }, existingGenericExcerpt: { _ in nil },
                recordAnswer: { _, _ in }, isHostReadyForInput: { _ in true }, canWriteInline: { _ in true },
                playSuccessHaptic: {}),
            timing: ActionQueueStore.Timing(promptRefreshThrottle: .zero, screenReadTimeout: .seconds(600)),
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

    private static func fingerprint(_ item: ActionQueueItem) -> DialogFingerprint? {
        guard case .dialog(_, _, _, _, let fingerprint, _, _, _) = item.prompt.state else { return nil }
        return fingerprint
    }

    private static func requireModel(_ store: ActionQueueStore, _ world: World, _ run: PropertyRun) throws {
        let ids = store.items.map(\.id)
        try run.require(Set(ids).count == ids.count, "duplicate ids in \(ids)")
        let missing = world.visible.subtracting(ids)
        let extra = Set(ids).subtracting(world.visible)
        let prompts = missing.union(extra).map { id in
            "\(id.paneID) asks \(world.agents[world.index(id)].card ?? 0) in Chat, "
                + "dismissed through \(world.expected[id]?.dismissedPrompt ?? 0)"
        }
        try run.require(missing.isEmpty && extra.isEmpty, "missing \(missing), showing dismissed \(extra): \(prompts)")
        for item in store.items where item.kind == .blocked && item.id != world.pendingRead?.id {
            let shown = world.expected[item.id]?.shown
            let chat = world.agents[world.index(item.id)].card
            try run.require(
                fingerprint(item) == shown.flatMap(world.dialog)?.fingerprint,
                "\(item.id.paneID) should show prompt \(shown ?? 0), and Chat has \(chat ?? 0)")
        }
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

    private static func enrich(_ id: AgentID, force: Bool, _ store: ActionQueueStore, _ world: World) async {
        await store.enrich(agentID: id, force: force)
        let agent = world.agents[world.index(id)]
        let isChatCurrent = agent.card.map { $0 >= world.expected[id]?.shown ?? 0 } ?? false
        world.learn(isChatCurrent && !force ? agent.card : agent.prompt, for: id)
    }

    private static func takeStep(_ store: ActionQueueStore, _ world: World, _ rng: inout SeededSplitMix64) async {
        let free = store.items.filter { $0.id != world.pendingRead?.id }
        let item = free.isEmpty ? nil : rng.pick(from: free)
        let blocked = item?.kind == .blocked ? item?.id : nil
        switch rng.nextInt(in: 0...16) {
        case 0...4:
            world.advance(&rng)
            sync(store, world)
        case 5...7: world.movePrompts(&rng)
        case 8...9:
            guard let item else { return }
            store.dismiss(item.id)
            world.expectDismissal(of: item.id)
        case 10: dismissAll(store, world, &rng)
        case 11: restore(store, world, &rng)
        case 12...13:
            guard let blocked else { return }
            await enrich(blocked, force: rng.nextBool(), store, world)
        default:
            guard world.pendingRead == nil, let blocked else { return await world.releaseRead() }
            await world.holdRead(of: blocked, by: store)
        }
    }

    @Test(
        "The queue follows its rules through any run of syncs, reads and dismissals", .timeLimit(.minutes(1)),
        arguments: UInt64(1)...10)
    func queueFollowsModel(seed: UInt64) async throws {
        var rng = SeededSplitMix64(seed: seed)
        var run = PropertyRun(seed: seed)
        let world = World()
        let store = Self.makeStore(world)
        for step in 1...200 {
            run.step = step
            await Self.takeStep(store, world, &rng)
            try Self.requireModel(store, world, run)
            try Self.requireOrder(store.items, run)
            try Self.requireQueries(store, world, run)
        }
        await world.releaseRead()
    }

    // MARK: Orderings between Chat, the screen and the user

    /// One Agent blocked on prompt 1, which Chat shows.
    @MainActor
    private struct Episode {
        let world = World()
        let store: ActionQueueStore
        let id: AgentID

        init() {
            world.agents = Array(world.agents.prefix(1))
            world.agents[0].status = .blocked
            world.agents[0].card = 1
            id = world.agents[0].id
            store = ActionQueueStateMachinePropertyTests.makeStore(world)
            sync()
        }

        /// The prompt the queue shows, or nil once the item is gone.
        var shown: Int? {
            guard let item = store.item(for: id) else { return nil }
            return (1...3).first {
                world.dialog($0)?.fingerprint == ActionQueueStateMachinePropertyTests.fingerprint(item)
            }
        }

        func sync() { ActionQueueStateMachinePropertyTests.sync(store, world) }
    }

    @Test("A prompt that replaced another shows, stays dismissed, and gives way to the first asked again")
    func replacedPromptStaysDismissed() {
        let episode = Episode()
        episode.world.agents[0].card = 2
        episode.sync()
        #expect(episode.shown == 2)
        episode.store.dismiss(episode.id)
        episode.sync()
        #expect(episode.store.items.isEmpty)
        episode.world.agents[0].card = 1
        episode.sync()
        #expect(episode.shown == 1)
    }

    @Test("Dismissing a prompt never hides the one Chat already moved on to")
    func dismissalCoversOnlyWhatWasShown() {
        let episode = Episode()
        episode.world.agents[0].card = 2
        #expect(episode.shown == 1)
        episode.store.dismiss(episode.id)
        episode.sync()
        #expect(episode.shown == 2)
    }

    @Test("A live read ahead of Chat outlasts syncs and enrichment, and its dismissal outlasts Chat catching up")
    func liveReadOutlastsStaleCard() async {
        let episode = Episode()
        episode.world.agents[0].card = 2
        episode.world.agents[0].prompt = 3
        await episode.store.enrich(agentID: episode.id, force: true)
        #expect(episode.shown == 3)
        episode.sync()
        #expect(episode.shown == 3)
        await episode.store.enrich(agentID: episode.id)
        #expect(episode.shown == 3)

        episode.store.dismiss(episode.id)
        episode.sync()
        #expect(episode.store.items.isEmpty)
        episode.world.agents[0].card = 3
        episode.sync()
        #expect(episode.store.items.isEmpty)
        episode.world.agents[0].card = 2
        episode.sync()
        #expect(episode.shown == 2)
    }

    @Test("A refused answer shows the live prompt, and a sync keeps it over an older Chat card")
    func refusedAnswerKeepsLivePrompt() async throws {
        let episode = Episode()
        let item = try #require(episode.store.item(for: episode.id))
        guard case .dialog(_, _, _, let choices, _, _, _, _) = item.prompt.state else {
            Issue.record("No dialog to answer")
            return
        }
        episode.world.agents[0].card = 2
        episode.world.agents[0].prompt = 3
        let isAnswered = await episode.store.performChoice(try #require(choices.first), for: episode.id)
        #expect(!isAnswered)
        #expect(episode.shown == 3)
        episode.sync()
        #expect(episode.shown == 3)
    }

    @Test("A read outlasts a sync that takes a card Chat already held when the read began")
    func syncKeepsReadNewerThanCard() async {
        let episode = Episode()
        episode.world.agents[0].card = 2
        episode.world.agents[0].prompt = 3
        await episode.world.holdRead(of: episode.id, by: episode.store)
        episode.sync()
        await episode.world.releaseRead()
        #expect(episode.shown == 3)
        episode.sync()
        #expect(episode.shown == 3)
    }

    @Test("A read that finishes late does not replace a newer Chat card")
    func lateReadKeepsNewerCard() async {
        let episode = Episode()
        await episode.world.holdRead(of: episode.id, by: episode.store)
        episode.world.agents[0].prompt = 2
        episode.world.agents[0].card = 2
        episode.sync()
        #expect(episode.shown == 2)
        await episode.world.releaseRead()
        #expect(episode.shown == 2)
        episode.sync()
        #expect(episode.shown == 2)
    }
}
