import Foundation
import Testing
import os

@testable import Heeler

@Suite("Hang watchdog")
struct HangWatchdogTests {
    private final class Clock: Sendable {
        private let time = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_796_100_000))
        var now: Date { time.withLock { $0 } }
        func advance(_ seconds: TimeInterval) { time.withLock { $0 = $0.addingTimeInterval(seconds) } }
    }

    private struct Rig {
        let clock = Clock()
        let recorded = OSAllocatedUnfairLock(initialState: [DiagnosticReport]())
        let screen = OSAllocatedUnfairLock(initialState: "Agents")
        let watchdog: HangWatchdog

        init() {
            let clock = clock, recorded = recorded, screen = screen
            watchdog = HangWatchdog(
                now: { clock.now }, context: { screen.withLock { $0 } },
                record: { report in recorded.withLock { $0.append(report) } })
        }

        var reports: [DiagnosticReport] { recorded.withLock { $0 } }
    }

    @Test func aMainThreadThatKeepsTickingLeavesNothing() {
        let rig = Rig()
        for _ in 0..<20 {
            rig.clock.advance(0.5)
            rig.watchdog.mainTicked()
            rig.watchdog.check()
        }
        #expect(rig.reports.isEmpty)
    }

    @Test func aStallOfTwoSecondsIsRecordedWithWhereTheAppWas() {
        let rig = Rig()
        rig.watchdog.mainTicked()
        rig.clock.advance(1.5)
        rig.watchdog.check()
        #expect(rig.reports.isEmpty)

        rig.screen.withLock { $0 = "Swarms" }
        rig.clock.advance(0.5)
        rig.watchdog.check()
        let marker = rig.reports.first
        #expect(rig.reports.count == 1)
        #expect(marker?.kind == .watchdog)
        #expect(marker?.headline == "Main thread stalled 2.0 s · Swarms")
        #expect(marker?.date == rig.clock.now)
    }

    @Test func oneStallMakesOneMarkerHoweverLongItLasts() {
        let rig = Rig()
        rig.watchdog.mainTicked()
        for _ in 0..<10 {
            rig.clock.advance(0.5)
            rig.watchdog.check()
        }
        #expect(rig.reports.count == 1)
    }

    @Test func aSecondStallAfterTheMainThreadRecoversMakesAnotherMarker() {
        let rig = Rig()
        rig.watchdog.mainTicked()
        rig.clock.advance(2.5)
        rig.watchdog.check()
        rig.watchdog.mainTicked()
        rig.watchdog.check()
        rig.clock.advance(2.5)
        rig.watchdog.check()
        #expect(rig.reports.count == 2)
        #expect(Set(rig.reports.map(\.id)).count == 2)
    }

    @Test(.serialized) func theContextNamesTheTabAndTheSheetOrRoomOverIt() {
        HangContext.set(.tab, "Agents")
        HangContext.set(.sheet, nil)
        #expect(HangContext.get() == "Agents")
        HangContext.set(.sheet, "Chat swarm sheet: ios-polish")
        #expect(HangContext.get() == "Agents › Chat swarm sheet: ios-polish")
        HangContext.set(.sheet, nil)
        #expect(HangContext.get() == "Agents")
        HangContext.set(.tab, nil)
        #expect(HangContext.get() == "")
    }

    @Test func timeSpentOutOfTheForegroundIsNotAStall() {
        let rig = Rig()
        rig.watchdog.mainTicked()
        rig.watchdog.setActive(false)
        rig.clock.advance(600)
        rig.watchdog.check()
        rig.watchdog.setActive(true)
        rig.clock.advance(0.5)
        rig.watchdog.check()
        #expect(rig.reports.isEmpty)
    }
}
