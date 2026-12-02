import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Swarms tab availability")
struct SwarmTabStoreTests {
    private final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [UUID: [Result<Bool, any Error>]] = [:]
        private var gates: [UUID: CheckedContinuation<Void, Never>] = [:]
        private var released: Set<UUID> = []
        private(set) var asked: [UUID] = []
        var holds: Set<UUID> = []

        func answer(_ id: UUID, _ results: Result<Bool, any Error>...) {
            lock.withLock { answers[id] = results }
        }

        /// Lets the held question through, or the next one if it has not come yet.
        func release(_ id: UUID) {
            let gate = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                if let gate = gates.removeValue(forKey: id) { return gate }
                released.insert(id)
                return nil
            }
            gate?.resume()
        }

        func ask(_ id: UUID) async throws -> Bool {
            let held = lock.withLock { () -> Bool in
                asked.append(id)
                return holds.contains(id)
            }
            if held {
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let early = lock.withLock { () -> Bool in
                        if released.remove(id) != nil { return true }
                        gates[id] = continuation
                        return false
                    }
                    if early { continuation.resume() }
                }
            }
            let next = lock.withLock { () -> Result<Bool, any Error> in
                guard var queue = answers[id], !queue.isEmpty else { return .success(false) }
                let result = queue.count > 1 ? queue.removeFirst() : queue[0]
                answers[id] = queue
                return result
            }
            return try next.get()
        }
    }

    private struct Down: Error {}

    private let one = UUID()
    private let two = UUID()

    private func makeStore(
        _ probe: Probe, suite: String = UUID().uuidString
    ) -> (SwarmTabStore, UserDefaults) {
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let store = SwarmTabStore(
            probe: { try await probe.ask($0) }, defaults: defaults, sleep: { _ in })
        return (store, defaults)
    }

    private func connection(_ id: UUID, _ name: String, generation: UInt64?) -> SwarmTabStore.Connection {
        .init(hostID: id, name: name, generation: generation)
    }

    @Test func theTabIsHiddenWithNoSwarmHostAndShownWithOne() async {
        let probe = Probe()
        probe.answer(one, .success(false))
        probe.answer(two, .success(true))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(!store.isTabShown)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        #expect(store.isTabShown)
        #expect(store.hosts.map(\.hostID) == [two])
    }

    @Test func nothingShowsWhileTheFirstAnswerIsStillOnItsWay() async {
        let probe = Probe()
        probe.holds = [one]
        probe.answer(one, .success(true))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1)])
        #expect(!store.isTabShown)
        probe.release(one)
        await store.waitForProbes()
        #expect(store.isTabShown)
    }

    @Test func aHostIsAskedOncePerConnectionAndAgainOnlyOnAnotherOne() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let (store, _) = makeStore(probe)
        for _ in 0..<3 { store.update([connection(one, "a", generation: 4)]) }
        await store.waitForProbes()
        #expect(probe.asked == [one])
        store.update([connection(one, "a", generation: 5)])
        await store.waitForProbes()
        #expect(probe.asked == [one, one])
    }

    @Test func aHostKeepsItsAnswerWhileItReconnectsAndLosesItOnlyWhenAskedAgain() async {
        let probe = Probe()
        probe.answer(one, .success(true), .success(false))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.isTabShown)
        // Away: no connection, so no new question and no flicker.
        store.update([connection(one, "a", generation: nil)])
        #expect(store.isTabShown)
        probe.holds = [one]
        store.update([connection(one, "a", generation: 2)])
        #expect(store.isTabShown)
        probe.holds = []
        probe.release(one)
        await store.waitForProbes()
        #expect(!store.isTabShown)
    }

    @Test func aProbeThatFailsIsAskedAgainAndThenGivesUpWithoutChangingTheAnswer() async {
        let probe = Probe()
        probe.answer(one, .failure(Down()), .success(true))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.isTabShown)
        #expect(probe.asked.count == 2)

        let broken = Probe()
        broken.answer(two, .failure(Down()))
        let (other, _) = makeStore(broken)
        other.update([connection(two, "b", generation: 1)])
        await other.waitForProbes()
        #expect(!other.isTabShown)
        #expect(broken.asked.count == SwarmTabStore.retries + 1)
    }

    @Test func aHostTakenOffTheListIsForgotten() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.update([])
        #expect(!store.isTabShown)
    }

    @Test func theChosenHostIsRememberedAndTheFirstIsUsedUntilOneIsChosen() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true))
        let suite = UUID().uuidString
        let (store, _) = makeStore(probe, suite: suite)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        #expect(store.selectedHostID == one)
        store.select(two)
        #expect(store.selectedHostID == two)

        let defaults = UserDefaults(suiteName: suite)!
        let reopened = SwarmTabStore(probe: { try await probe.ask($0) }, defaults: defaults, sleep: { _ in })
        reopened.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await reopened.waitForProbes()
        #expect(reopened.selectedHostID == two)
    }

    @Test func aChosenHostThatLosesTheCLIFallsBackWithoutForgettingTheChoice() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true), .success(false), .success(true))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        store.select(two)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 2)])
        await store.waitForProbes()
        #expect(store.selectedHostID == one)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 3)])
        await store.waitForProbes()
        #expect(store.selectedHostID == two)
    }

    @Test func choosingAHostWithNoSwarmChangesNothing() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(false))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        store.select(two)
        #expect(store.selectedHostID == one)
    }

    // MARK: Sessions

    private func makeSessionStore(_ probe: Probe, made: @escaping @MainActor (UUID, UInt64?) -> Void = { _, _ in })
        -> SwarmTabStore
    {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        return SwarmTabStore(
            probe: { try await probe.ask($0) }, defaults: defaults, sleep: { _ in },
            makeSession: { id, generation in
                made(id, generation)
                return SwarmTerminalStore(hostID: id, generation: generation, runTerminal: { _, _ in })
            })
    }

    @Test func aBoardIsStartedOnceAndKeptThroughTabSwitchesAndTheHostBeingAway() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        var made = 0
        let store = makeSessionStore(probe) { _, _ in made += 1 }
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        let first = store.startSession(for: one)
        #expect(first != nil)
        #expect(store.startSession(for: one) === first)
        #expect(store.session(for: one) === first)
        store.update([connection(one, "a", generation: nil)])
        #expect(store.startSession(for: one) === first)
        #expect(made == 1)
    }

    @Test func aNewConnectionMakesANewBoardAndEndsTheOldOne() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        let first = store.startSession(for: one)
        store.update([connection(one, "a", generation: 2)])
        await store.waitForProbes()
        let second = store.startSession(for: one)
        #expect(second !== first)
        #expect(second?.generation == 2)
    }

    @Test func noBoardIsStartedForAHostWithoutTheCLIOrOneTakenOffTheList() async {
        let probe = Probe()
        probe.answer(one, .success(false))
        probe.answer(two, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        #expect(store.startSession(for: one) == nil)
        #expect(store.startSession(for: two) != nil)
        store.update([connection(one, "a", generation: 1)])
        #expect(store.session(for: two) == nil)
    }

    @Test func theBellsOfEveryBoardAddUpAndClearWithTheirBoard() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        let first = store.startSession(for: one)
        let second = store.startSession(for: two)
        first?.noteOutput(Data("\u{07}\u{07}".utf8))
        second?.noteOutput(Data("\u{07}".utf8))
        #expect(store.unseenBells == 3)
        first?.clearBells()
        #expect(store.unseenBells == 1)
    }

    // MARK: A Host that is away

    private final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let resume = lock.withLock { () -> Bool in
                    if open { return true }
                    waiting.append(continuation)
                    return false
                }
                if resume { continuation.resume() }
            }
        }

        func release() {
            let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
                open = true
                defer { waiting = [] }
                return waiting
            }
            for continuation in all { continuation.resume() }
        }
    }

    private func makeAwayStore(_ probe: Probe, grace: Gate) -> SwarmTabStore {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        return SwarmTabStore(
            probe: { try await probe.ask($0) }, defaults: defaults, sleep: { _ in },
            wait: { _ in await grace.wait() },
            makeSession: { id, generation in
                SwarmTerminalStore(hostID: id, generation: generation, runTerminal: { _, _ in })
            })
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test func theTabLeavesWhenTheLastSwarmHostHasBeenAwayPastTheGraceAndComesBackWithIt() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let grace = Gate()
        let store = makeAwayStore(probe, grace: grace)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.isTabShown)
        store.update([connection(one, "a", generation: nil)])
        #expect(store.isTabShown)
        grace.release()
        await settle()
        #expect(!store.isTabShown)
        store.update([connection(one, "a", generation: 2)])
        #expect(store.isTabShown)
    }

    @Test func aHostBackWithinTheGraceKeepsTheTabAndItsBoard() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let grace = Gate()
        let store = makeAwayStore(probe, grace: grace)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        let board = store.startSession(for: one)
        store.update([connection(one, "a", generation: nil)])
        store.update([connection(one, "a", generation: 1)])
        grace.release()
        await settle()
        #expect(store.isTabShown)
        #expect(store.session(for: one) === board)
    }

    @Test func noBoardIsStartedOnAHostThatIsAwayAndHasNoneRunning() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeAwayStore(probe, grace: Gate())
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.update([connection(one, "a", generation: nil)])
        #expect(store.startSession(for: one) == nil)
    }

    @Test func aHostThatNoLongerHasTheCLILosesItsBoardAndItsBells() async {
        let probe = Probe()
        probe.answer(one, .success(true), .success(false))
        let store = makeAwayStore(probe, grace: Gate())
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        let board = store.startSession(for: one)
        board?.noteOutput(Data("\u{07}".utf8))
        #expect(store.unseenBells == 1)
        store.update([connection(one, "a", generation: 2)])
        await store.waitForProbes()
        #expect(store.session(for: one) == nil)
        #expect(store.unseenBells == 0)
        store.clearAllBells()
    }

    @Test func bellsOfABoardWhoseHostLeftTheTabAreNotCountedAndClearWithTheRest() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true))
        let grace = Gate()
        let store = makeAwayStore(probe, grace: grace)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        let first = store.startSession(for: one)
        let second = store.startSession(for: two)
        first?.noteOutput(Data("\u{07}".utf8))
        second?.noteOutput(Data("\u{07}\u{07}".utf8))
        store.update([connection(one, "a", generation: nil), connection(two, "b", generation: 1)])
        grace.release()
        await settle()
        #expect(store.unseenBells == 2)
        store.clearAllBells()
        #expect(store.unseenBells == 0)
        #expect(first?.bellCount == 0)
    }
}
