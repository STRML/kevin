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

    private final class HostsAsked: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [UUID] = []
        var hosts: [UUID] { lock.withLock { asked } }
        func add(_ host: UUID) { lock.withLock { asked.append(host) } }
    }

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

    @Test func anAwayHostIsNotShownAndKeepsItsAnswerForTheReconnectWhichCanOverturnIt() async {
        let probe = Probe()
        probe.answer(one, .success(true), .success(false))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.isTabShown)
        // Away: not a connected Host, so not shown, and no new question.
        store.update([connection(one, "a", generation: nil)])
        #expect(!store.isTabShown)
        probe.holds = [one]
        // Back: its kept answer shows it at once, and the new connection's question corrects it.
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

    private static let hive = SwarmBoardLaunch(source: .live(room: "room"), mode: .hive)!

    /// Settings that ask for the CLI's own hive, so every mode runs a terminal.
    private static func terminalDefaults() -> UserDefaults {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set(false, forKey: "swarmNativeHive")
        return defaults
    }

    private func makeSessionStore(
        _ probe: Probe, defaults: UserDefaults = SwarmTabStoreTests.terminalDefaults(),
        made: @escaping @MainActor (UUID, UInt64?) -> Void = { _, _ in }
    ) -> SwarmTabStore {
        SwarmTabStore(
            probe: { try await probe.ask($0) }, defaults: defaults, sleep: { _ in },
            roomsClient: { _ in nil },
            makeSession: { id, generation, launch in
                made(id, generation)
                return SwarmTerminalStore(
                    hostID: id, generation: generation, launch: launch, runTerminal: { _, _ in })
            })
    }

    @Test func aBoardIsStartedOnceAndKeptThroughTabSwitchesAndTheHostBeingAwayButNotStartedAgainThere() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        var made = 0
        let store = makeSessionStore(probe) { _, _ in made += 1 }
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        let first = store.startSession(for: one, launch: Self.hive)
        #expect(first != nil)
        #expect(store.startSession(for: one, launch: Self.hive) === first)
        #expect(store.session(for: one) === first)
        store.update([connection(one, "a", generation: nil)])
        #expect(store.session(for: one) === first)
        #expect(store.startSession(for: one, launch: Self.hive) == nil)
        #expect(made == 1)
    }

    @Test func aNewConnectionMakesANewBoardAndEndsTheOldOne() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        let first = store.startSession(for: one, launch: Self.hive)
        store.update([connection(one, "a", generation: 2)])
        await store.waitForProbes()
        let second = store.resumeSession(for: one)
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
        #expect(store.startSession(for: one, launch: Self.hive) == nil)
        #expect(store.startSession(for: two, launch: Self.hive) != nil)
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
        let first = store.startSession(for: one, launch: Self.hive)
        let second = store.startSession(for: two, launch: Self.hive)
        first?.noteOutput(Data("\u{07}\u{07}".utf8))
        second?.noteOutput(Data("\u{07}".utf8))
        #expect(store.unseenBells == 3)
        first?.clearBells()
        #expect(store.unseenBells == 1)
    }

    @Test func openingARoomRunsItInTheChosenModeAndAnotherRoomReplacesIt() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.session(for: one) == nil)
        let first = store.open(.live(room: "alpha"), on: one)
        #expect(first?.launch == SwarmBoardLaunch(source: .live(room: "alpha"), mode: .hive))
        #expect(store.open(.live(room: "alpha"), on: one) === first)
        let second = store.open(.archived(id: "alpha:1796175854991"), on: one)
        #expect(second !== first)
        #expect(store.session(for: one) === second)
    }

    @Test func aNameThatCouldBreakOutOfTheCommandLineOpensNothing() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.open(.live(room: "x'; rm -rf ~; '"), on: one) == nil)
        #expect(store.open(.archived(id: "x:1 --bell"), on: one) == nil)
        #expect(store.session(for: one) == nil)
    }

    @Test func switchingModeOpensNativeBoardAndTerminalBoardIsExplicitAndRemembered() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let defaults = Self.terminalDefaults()
        let store = makeSessionStore(probe, defaults: defaults)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        _ = store.open(.live(room: "alpha"), on: one)
        store.setMode(.board, on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)
        store.openTerminalBoard(on: one)
        let board = store.session(for: one)
        #expect(board?.launch.arguments == "--room=alpha board --bell")
        let reopened = makeSessionStore(probe, defaults: defaults)
        #expect(reopened.mode == .board)
    }

    @Test func theModeIsHiveUntilOneIsChosenAndChoosingWithNoRoomOpenOnlyRemembersIt() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        #expect(store.mode == .hive)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.setMode(.board, on: one)
        #expect(store.session(for: one) == nil)
        let session = store.open(.live(room: "alpha"), on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(session == nil)
        store.openTerminalBoard(on: one)
        #expect(store.session(for: one)?.launch.arguments == "--room=alpha board --bell")
    }

    @Test func theAppsOwnHiveRunsNoTerminalAndOnlyForALiveRoomInHiveMode() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.prefersNativeHive)
        #expect(store.open(.live(room: "alpha"), on: one) == nil)
        #expect(store.showsNativeHive(for: one))
        #expect(store.openRoom(for: one) == .live(room: "alpha"))
        #expect(store.session(for: one) == nil)
        store.setMode(.board, on: one)
        #expect(!store.showsNativeHive(for: one))
        #expect(store.showsNativeBoard(for: one))
        store.openTerminalBoard(on: one)
        #expect(store.session(for: one)?.launch.arguments == "--room=alpha board --bell")
        store.setMode(.hive, on: one)
        #expect(store.showsNativeHive(for: one))
        #expect(store.session(for: one) == nil)
        store.open(.archived(id: "alpha:1796175854991"), on: one)
        #expect(!store.showsNativeHive(for: one))
        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)
        store.openTerminalBoard(on: one)
        #expect(store.session(for: one)?.launch.arguments == "board --archive=alpha:1796175854991 --bell")
        #expect(store.mode == .hive)
    }

    @Test func cardsAndBoardAreNativeViewsAndTerminalBoardIsExplicit() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = makeSessionStore(probe, defaults: defaults)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.open(.live(room: "alpha"), on: one)

        store.setMode(.cards, on: one)
        #expect(store.showsNativeCards(for: one))
        #expect(!store.showsNativeHive(for: one))
        #expect(store.session(for: one) == nil)
        #expect(store.hiveStore(for: one, room: "alpha") != nil)

        store.setMode(.board, on: one)
        #expect(!store.showsNativeCards(for: one))
        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)

        store.openTerminalBoard(on: one)
        #expect(!store.showsNativeBoard(for: one))
        #expect(store.session(for: one)?.launch.arguments == "--room=alpha board --bell")

        store.setMode(.cards, on: one)
        #expect(store.session(for: one) == nil)
        #expect(makeSessionStore(probe, defaults: defaults).mode == .cards)
    }

    @Test func anArchivedRoomHasNoRosterSoItShowsNativeBoardReadOnlyAndKeepsTheTerminalOption() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.setMode(.cards, on: one)
        store.open(.archived(id: "alpha:1796175854991"), on: one)
        #expect(!store.showsNativeCards(for: one))
        #expect(store.effectiveMode(for: one) == .board)
        #expect(store.mode == .cards)
        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)
        store.openTerminalBoard(on: one)
        #expect(store.session(for: one)?.launch.arguments == "board --archive=alpha:1796175854991 --bell")
        store.open(.live(room: "alpha"), on: one)
        #expect(store.effectiveMode(for: one) == .cards)
        #expect(store.showsNativeCards(for: one))
    }

    @Test func boardOpensNativeFirstAndTerminalBoardReturnsToNativeBoardOnBack() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.setMode(.board, on: one)
        store.open(.live(room: "alpha"), on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(!store.isTerminalBoardOpenedFromBoard(for: one))
        #expect(store.session(for: one) == nil)

        store.openTerminalBoard(on: one)
        #expect(!store.showsNativeBoard(for: one))
        #expect(store.isTerminalBoardOpenedFromBoard(for: one))
        #expect(store.session(for: one)?.launch.arguments == "--room=alpha board --bell")

        store.closeTerminalBoard(on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(!store.isTerminalBoardOpenedFromBoard(for: one))
        #expect(store.session(for: one) == nil)

        store.setMode(.cards, on: one)
        #expect(store.showsNativeCards(for: one))
        #expect(store.session(for: one) == nil)
        store.setMode(.board, on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)

        store.closeRoom(on: one)
        #expect(store.session(for: one) == nil)
        store.open(.live(room: "alpha"), on: one)
        #expect(store.showsNativeBoard(for: one))
    }

    @Test func closingARoomDropsItsStoreSoReopeningItStartsWithAnEmptyBoardAndAVisitedRoomIsNotKept() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.setMode(.board, on: one)
        store.open(.live(room: "alpha"), on: one)
        let first = store.hiveStore(for: one, room: "alpha")
        store.closeRoom(on: one)
        store.open(.live(room: "beta"), on: one)
        let beta = store.hiveStore(for: one, room: "beta")
        store.closeRoom(on: one)
        store.open(.live(room: "alpha"), on: one)
        let again = store.hiveStore(for: one, room: "alpha")

        #expect(first != nil && again != nil && first !== again, "a read still running for the first alpha cannot publish into the second")
        #expect(again?.board.isEmpty == true)
        #expect(beta !== again)
    }

    @Test func openingAnotherRoomOnBoardSwitchesTheNativeBoardAndEndsAnyTerminalBoard() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.setMode(.board, on: one)
        store.open(.live(room: "alpha"), on: one)
        store.openTerminalBoard(on: one)
        #expect(store.session(for: one)?.launch.arguments == "--room=alpha board --bell")

        store.open(.live(room: "beta"), on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)
        store.openTerminalBoard(on: one)
        #expect(store.session(for: one)?.launch.arguments == "--room=beta board --bell")

        store.open(.live(room: "alpha"), on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)
    }

    @Test func aModeChangeOnOneHostEndsEveryHostsTerminalBoardBecauseTheModeIsShared() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        store.setMode(.board, on: one)
        store.open(.live(room: "alpha"), on: one)
        store.open(.live(room: "alpha"), on: two)
        store.openTerminalBoard(on: one)
        store.openTerminalBoard(on: two)

        #expect(store.session(for: two) != nil)
        store.setMode(.cards, on: one)
        #expect(store.session(for: one) == nil)
        #expect(store.session(for: two) == nil)
        store.setMode(.board, on: one)

        #expect(store.showsNativeBoard(for: one))
        #expect(store.session(for: one) == nil)
    }

    @Test func openInTerminalIsOfferedFromAnyNativeModeIncludingArchiveAndReturnsOnBack() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(!store.canOpenTerminalBoard(for: one), "no room is open")

        store.setMode(.cards, on: one)
        store.open(.live(room: "alpha"), on: one)
        #expect(store.canOpenTerminalBoard(for: one))
        store.openTerminalBoardFromAnyMode(on: one)
        #expect(store.mode == .cards)
        #expect(store.isTerminalBoardOpenedFromBoard(for: one))
        #expect(store.session(for: one)?.launch.arguments == "--room=alpha board --bell")
        #expect(!store.canOpenTerminalBoard(for: one), "already on the terminal board")

        store.closeTerminalBoard(on: one)
        #expect(store.showsNativeCards(for: one))
        #expect(store.session(for: one) == nil)

        store.open(.archived(id: "alpha:1796175854991"), on: one)
        #expect(store.showsNativeBoard(for: one))
        #expect(store.canOpenTerminalBoard(for: one), "archived rooms can also open the terminal board")
        store.openTerminalBoardFromAnyMode(on: one)
        #expect(store.session(for: one)?.launch.arguments == "board --archive=alpha:1796175854991 --bell")
    }

    @Test func anArchivedRoomOpensTheNativeBoardAndStillSupportsTerminalBoardFallback() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.setMode(.board, on: one)
        store.open(.archived(id: "alpha:1796175854991"), on: one)

        #expect(store.showsNativeBoard(for: one))
        #expect(!store.isTerminalBoardOpenedFromBoard(for: one))
        #expect(store.session(for: one) == nil)

        store.openTerminalBoard(on: one)
        #expect(!store.showsNativeBoard(for: one))
        #expect(store.isTerminalBoardOpenedFromBoard(for: one))
        #expect(store.session(for: one)?.launch.arguments == "board --archive=alpha:1796175854991 --bell")
    }

    @Test func askingForTheTerminalHiveStartsItForTheOpenRoomAndIsRemembered() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let store = makeSessionStore(probe, defaults: defaults)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.open(.live(room: "alpha"), on: one)
        store.setPrefersNativeHive(false, on: one)
        #expect(store.session(for: one)?.launch.arguments == "--room=alpha view hive --bell")
        #expect(!store.showsNativeHive(for: one))
        #expect(makeSessionStore(probe, defaults: defaults).prefersNativeHive == false)
        store.setPrefersNativeHive(true, on: one)
        #expect(store.session(for: one) == nil)
        #expect(store.showsNativeHive(for: one))
    }

    @Test func theAppsHiveStaysOpenThroughAHostBeingAwayAndLeavesWithTheHost() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.open(.live(room: "alpha"), on: one)
        store.update([connection(one, "a", generation: nil)])
        #expect(store.openRoom(for: one) == .live(room: "alpha"))
        store.update([])
        #expect(store.openRoom(for: one) == nil)
    }

    @Test func twoHostsWithARoomOfTheSameNameGetTheirOwnHiveStores() async throws {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true))
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let asked = HostsAsked()
        let store = SwarmTabStore(
            probe: { try await probe.ask($0) }, defaults: defaults, sleep: { _ in },
            roomsClient: { host in
                asked.add(host)
                return nil
            },
            makeSession: nil)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        let first = try #require(store.hiveStore(for: one, room: "shared"))
        let second = try #require(store.hiveStore(for: two, room: "shared"))
        #expect(first !== second)
        #expect(store.hiveStore(for: one, room: "shared") === first)
        #expect(store.hiveStore(for: one, room: "other") !== first)
        await first.refresh()
        await second.refresh()
        #expect(asked.hosts == [one, two])
        store.open(.live(room: "shared"), on: one)
        store.closeRoom(on: one)
        #expect(store.hiveStore(for: one, room: "shared") !== first)
        #expect(store.hiveStore(for: two, room: "shared") === second)
    }

    @Test func goingBackEndsTheRoomsBoardAndLeavesThePickerToShow() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.open(.live(room: "alpha"), on: one)
        store.closeRoom(on: one)
        #expect(store.session(for: one) == nil)
        #expect(store.openRoom(for: one) == nil)
        #expect(store.resumeSession(for: one) == nil)
    }

    // MARK: A Host that is away

    @Test func theTabLeavesAtOnceWithTheLastSwarmHostAndComesBackWithItsKeptAnswer() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        #expect(store.isTabShown)
        store.update([connection(one, "a", generation: nil)])
        #expect(!store.isTabShown)
        probe.holds = [one]
        store.update([connection(one, "a", generation: 2)])
        #expect(store.isTabShown)
        probe.holds = []
        probe.release(one)
        await store.waitForProbes()
    }

    @Test func aFirstAnswerThatArrivesAfterTheHostLeftIsDroppedAndTheNextConnectionAsksAgain() async {
        let probe = Probe()
        probe.holds = [one]
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        store.update([connection(one, "a", generation: nil)])
        probe.release(one)
        await store.waitForProbes()
        #expect(!store.isTabShown)
        #expect(store.hosts.isEmpty)
        probe.holds = []
        store.update([connection(one, "a", generation: 2)])
        // The stale yes from generation 1 must not show the tab before generation 2 answers.
        #expect(!store.isTabShown)
        await store.waitForProbes()
        #expect(store.isTabShown)
        #expect(probe.asked == [one, one])
    }

    @Test func noBoardIsStartedOnAHostThatIsAwayAndHasNoneRunning() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        store.update([connection(one, "a", generation: nil)])
        #expect(store.startSession(for: one, launch: Self.hive) == nil)
    }

    @Test func aHostThatNoLongerHasTheCLILosesItsBoardAndItsBells() async {
        let probe = Probe()
        probe.answer(one, .success(true), .success(false))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()
        let board = store.startSession(for: one, launch: Self.hive)
        board?.noteOutput(Data("\u{07}".utf8))
        #expect(store.unseenBells == 1)
        store.update([connection(one, "a", generation: 2)])
        await store.waitForProbes()
        #expect(store.session(for: one) == nil)
        #expect(store.unseenBells == 0)
    }

    @Test func bellsOfABoardWhoseHostIsAwayAreNotCountedAndViewingTheTabStillClearsThem() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true))
        let store = makeSessionStore(probe)
        store.update([connection(one, "a", generation: 1), connection(two, "b", generation: 1)])
        await store.waitForProbes()
        let first = store.startSession(for: one, launch: Self.hive)
        let second = store.startSession(for: two, launch: Self.hive)
        first?.noteOutput(Data("\u{07}".utf8))
        second?.noteOutput(Data("\u{07}\u{07}".utf8))
        store.update([connection(one, "a", generation: nil), connection(two, "b", generation: 1)])
        #expect(store.unseenBells == 2)
        store.clearAllBells()
        #expect(store.unseenBells == 0)
        #expect(first?.bellCount == 0)
    }

    @Test func chaosTerminalBoardStateClearsOnMissingCLIAndPrefersNativeHiveAndFailingMakeSession() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        let store = makeSessionStore(probe, defaults: UserDefaults(suiteName: UUID().uuidString)!)
        store.update([connection(one, "a", generation: 1)])
        await store.waitForProbes()

        store.open(.live(room: "alpha"), on: one)
        store.setPrefersNativeHive(false, on: one)
        #expect(store.canOpenTerminalBoard(for: one), "terminal hive is not the terminal board")
        store.openTerminalBoardFromAnyMode(on: one)
        #expect(store.isTerminalBoardOpenedFromBoard(for: one))

        store.setPrefersNativeHive(false, on: one)
        #expect(!store.isTerminalBoardOpenedFromBoard(for: one), "switching hive mode clears terminalBoards")

        store.openTerminalBoardFromAnyMode(on: one)
        probe.answer(one, .success(false))
        store.update([connection(one, "a", generation: 2)])
        await store.waitForProbes()
        #expect(!store.isTerminalBoardOpenedFromBoard(for: one))
        #expect(store.openRoom(for: one) == nil)

        let noSessionStore = SwarmTabStore(
            probe: { _ in true },
            defaults: UserDefaults(suiteName: UUID().uuidString)!)
        noSessionStore.update([connection(one, "a", generation: 1)])
        await noSessionStore.waitForProbes()
        noSessionStore.open(.live(room: "alpha"), on: one)
        noSessionStore.openTerminalBoardFromAnyMode(on: one)
        #expect(!noSessionStore.isTerminalBoardOpenedFromBoard(for: one), "failed startSession must not stick terminalBoards")
    }

    @Test func visibleHostsDefaultsToAllMachinesAndSupportsSingleHostFilter() async {
        let probe = Probe()
        probe.answer(one, .success(true))
        probe.answer(two, .success(true))
        let (store, _) = makeStore(probe)
        store.update([connection(one, "Dunkin", generation: 1), connection(two, "BitMEX", generation: 1)])
        await store.waitForProbes()

        #expect(store.activeHostFilter == nil)
        #expect(store.visibleHosts.map(\.hostID) == [one, two])

        store.selectHostFilter(two)
        #expect(store.activeHostFilter == two)
        #expect(store.visibleHosts.map(\.hostID) == [two])

        store.selectHostFilter(nil)
        #expect(store.activeHostFilter == nil)
        #expect(store.visibleHosts.map(\.hostID) == [one, two])
    }
}
