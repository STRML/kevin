import Foundation
import Observation
import Testing

@testable import Heeler

/// Build 52 crashed in agy Chat: a visible step, which no observation sees, kept a 100 ms poll re-arming
/// the observer, every re-arm left its observation behind, and the first change fired them all, each
/// re-arming again. Memory went from 1.5 GB to 3.4 GB in three seconds.
@MainActor
@Suite("Foreground chat load watch", .serialized)
struct ForegroundChatLoadWatchTests {
    @Observable
    final class Flags {
        var initialLoad = false
        @ObservationIgnored var visibleStep = false
        var isLoading: Bool { initialLoad || visibleStep }
    }

    private final class Wakes {
        var count = 0
    }

    private func arm(_ watch: ForegroundChatLoadWatch, _ flags: Flags, _ wakes: Wakes, rearm: Bool = false) -> Bool {
        watch.arm(
            loading: { flags.initialLoad || flags.visibleStep },
            pollsWhileLoading: { !flags.initialLoad },
            changed: {
                wakes.count += 1
                if rearm { _ = self.arm(watch, flags, wakes, rearm: true) }
            })
    }

    private func settle(_ milliseconds: Int) async throws {
        try await Task.sleep(for: .milliseconds(milliseconds))
    }

    @Test func aVisibleStepThatRunsForSecondsArmsOnce() async throws {
        let flags = Flags()
        flags.visibleStep = true
        let watch = ForegroundChatLoadWatch()
        let wakes = Wakes()
        #expect(arm(watch, flags, wakes))
        try await settle(650)
        #expect(watch.armCount == 1, "the poll re-armed the watch \(watch.armCount) times while the step ran")
        #expect(wakes.count == 0)
    }

    @Test func theEndOfAVisibleStepWakesOnceAndEndsTheWatch() async throws {
        let flags = Flags()
        flags.visibleStep = true
        let watch = ForegroundChatLoadWatch()
        let wakes = Wakes()
        _ = arm(watch, flags, wakes)
        try await settle(150)
        flags.visibleStep = false
        try await settle(350)
        #expect(wakes.count == 1)
        #expect(!watch.isArmed)
        flags.initialLoad = true
        flags.initialLoad = false
        try await settle(250)
        #expect(wakes.count == 1, "a change after the watch ended woke it again")
    }

    @Test func changesWhileARearmingWaiterRunsStayLinear() async throws {
        let flags = Flags()
        flags.visibleStep = true
        let watch = ForegroundChatLoadWatch()
        let wakes = Wakes()
        _ = arm(watch, flags, wakes, rearm: true)
        for _ in 0..<5 {
            try await settle(250)
            flags.initialLoad.toggle()
            try await settle(50)
        }
        let armings = watch.armCount
        let woke = wakes.count
        try await settle(300)
        #expect(armings <= 2 * 5 + 1, "\(armings) armings for 5 changes")
        #expect(woke <= 2 * 5, "\(woke) wakes for 5 changes")
        #expect(watch.armCount - armings <= 2, "the watch kept arming itself at rest")
        #expect(wakes.count - woke <= 2, "the watch kept waking itself at rest")
    }

    @Test func aDisarmedWatchIgnoresItsOldObservationAndPoll() async throws {
        let flags = Flags()
        flags.visibleStep = true
        let watch = ForegroundChatLoadWatch()
        let wakes = Wakes()
        _ = arm(watch, flags, wakes)
        watch.disarm()
        flags.initialLoad = true
        flags.visibleStep = false
        try await settle(350)
        #expect(wakes.count == 0)
        #expect(watch.armCount == 1)
    }

    @Test func armingAgainEndsTheEarlierObservation() async throws {
        let flags = Flags()
        let watch = ForegroundChatLoadWatch()
        let wakes = Wakes()
        for _ in 0..<20 {
            flags.initialLoad = true
            _ = arm(watch, flags, wakes)
            watch.disarm()
        }
        _ = arm(watch, flags, wakes)
        flags.initialLoad = false
        flags.initialLoad = true
        try await settle(150)
        #expect(wakes.count == 1, "\(wakes.count) wakes from one change after 21 armings")
    }

    @Test func nothingLoadingReturnsFalseAndSchedulesNothing() async throws {
        let watch = ForegroundChatLoadWatch()
        let wakes = Wakes()
        #expect(!arm(watch, Flags(), wakes))
        try await settle(250)
        #expect(wakes.count == 0)
    }
}
