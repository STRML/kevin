import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Swarm board session")
struct SwarmTerminalStoreTests {
    private let host = UUID()

    private func makeStore(generation: UInt64? = 1) -> SwarmTerminalStore {
        SwarmTerminalStore(
            hostID: host, generation: generation,
            launch: SwarmBoardLaunch(source: .live(room: "room"), mode: .board)!, runTerminal: { _, _ in })
    }

    @Test func theBoardsBellsAreCountedAndTitlesAreNot() {
        let store = makeStore()
        store.noteOutput(Data("\u{1B}]0;swarm\u{07}board\u{07}".utf8))
        store.noteOutput(Data("\u{07}".utf8))
        #expect(store.bellCount == 2)
        store.clearBells()
        #expect(store.bellCount == 0)
    }

    @Test func aBellStringSplitAcrossReadsStillCountsRight() {
        let store = makeStore()
        store.noteOutput(Data("\u{1B}]0;sw".utf8))
        store.noteOutput(Data("arm\u{07}".utf8))
        #expect(store.bellCount == 0)
    }

    @Test func aSessionThatIsRunningIsNotRestartedAndOneThatEndedIs() {
        let store = makeStore()
        let first = store.surfaceID
        #expect(!store.hasEnded)
        store.restart()
        #expect(store.surfaceID == first)
    }

    @Test func aRestartedSessionIsAnotherSurfaceOnTheSameInputAndKeepsItsBells() async {
        let store = makeStore()
        store.noteOutput(Data("\u{07}".utf8))
        let first = store.surfaceID
        await store.terminal.stop()
        #expect(store.hasEnded)
        store.restart()
        #expect(store.surfaceID != first)
        #expect(store.bellCount == 1)
        #expect(!store.hasEnded)
        // The new session counts bells too, with no string left half open.
        store.noteOutput(Data("\u{07}".utf8))
        #expect(store.bellCount == 2)
    }

    @Test func aTapOnTheBoardIsAClickAndOnAnyOtherTerminalItStaysATap() {
        #expect(makeStore().input.sendsTapClicks)
        #expect(!TerminalInputController().sendsTapClicks)
    }

    @Test func theSessionIsMadeForTheGenerationItWasGiven() {
        #expect(makeStore(generation: 7).generation == 7)
        #expect(makeStore(generation: nil).generation == nil)
    }
}
