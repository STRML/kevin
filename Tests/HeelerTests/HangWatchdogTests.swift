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
        let recorded = OSAllocatedUnfairLock(initialState: [(report: DiagnosticReport, isSettled: Bool)]())
        let screen = OSAllocatedUnfairLock(initialState: "Agents")
        /// How many stacks the watchdog asked for.
        let attempts = OSAllocatedUnfairLock(initialState: 0)
        let watchdog: HangWatchdog

        /// `stacks` are what the sampler answers in turn, the last one for good; none means it cannot sample.
        init(stacks: [[UInt]?] = []) {
            let clock = clock, recorded = recorded, screen = screen, attempts = attempts
            let queue = OSAllocatedUnfairLock(initialState: stacks)
            watchdog = HangWatchdog(
                now: { clock.now }, context: { screen.withLock { $0 } },
                sampler: {
                    attempts.withLock { $0 += 1 }
                    return queue.withLock { $0.count > 1 ? $0.removeFirst() : ($0.first ?? nil) }
                },
                record: { report, isSettled in recorded.withLock { $0.append((report, isSettled)) } })
        }

        var reports: [DiagnosticReport] { recorded.withLock { $0.map(\.report) } }
        var settled: [DiagnosticReport] { recorded.withLock { $0.filter(\.isSettled).map(\.report) } }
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
        let began = rig.clock.now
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
        #expect(marker?.date == began)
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
        #expect(rig.settled.count == 1)
        #expect(Set(rig.reports.map(\.id)).count == 2)
    }

    @MainActor
    @Test func aStallThatMissedItsStacksThroughTwoSecondsKeepsOneIdentityThroughTheFirstStack() throws {
        let rig = Rig(stacks: [nil, nil, nil, nil, [7, 8]])
        rig.watchdog.mainTicked()
        for _ in 0..<5 {
            rig.clock.advance(0.6)
            rig.watchdog.check()
        }
        #expect(rig.reports.count == 2)
        #expect(rig.settled.isEmpty)
        let marker = try #require(rig.reports.first)
        let withStack = try #require(rig.reports.last)
        #expect(marker.id == withStack.id)
        #expect(!marker.file.isEmpty && marker.file != withStack.file)
        #expect(withStack.frames.count == 2)

        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        for (report, isSettled) in rig.recorded.withLock({ $0 }) { folder.write(report, isSettled: isSettled) }
        store.reload()
        #expect(store.pending(for: "mac").isEmpty)

        rig.watchdog.mainTicked()
        rig.watchdog.check()
        let final = try #require(rig.settled.last)
        #expect(rig.settled.count == 1)
        folder.write(final, isSettled: true)
        store.reload()
        let copied = store.pending(for: "mac")
        #expect(copied.map(\.id) == [marker.id])
        #expect(copied.first?.frames.count == 2)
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
        rig.clock.advance(0.2)
        rig.watchdog.check()
        #expect(rig.reports.isEmpty)
    }

    @Test func aStallIsSampledFromHalfASecondAndWrittenAtOnce() {
        let rig = Rig(stacks: [[10, 11, 12]])
        rig.watchdog.mainTicked()
        rig.clock.advance(0.4)
        rig.watchdog.check()
        #expect(rig.reports.isEmpty)

        rig.clock.advance(0.2)
        rig.watchdog.check()
        #expect(rig.reports.count == 1)
        #expect(rig.settled.isEmpty)
        #expect(rig.reports.first?.headline == "Main thread stalled 0.6 s · Agents")
    }

    @Test func aStallKeepsOneIdentityAsItsReportIsWrittenAgain() {
        let rig = Rig(stacks: [[10, 11]])
        rig.watchdog.mainTicked()
        for _ in 0..<(1 + HangWatchdog.samplesPerWrite) {
            rig.clock.advance(0.6)
            rig.watchdog.check()
        }
        #expect(rig.reports.count == 2)
        rig.watchdog.mainTicked()
        rig.watchdog.check()
        #expect(rig.reports.count == 3)
        #expect(rig.settled.count == 1)
        #expect(Set(rig.reports.map(\.id)).count == 1)
        #expect(Set(rig.reports.map(\.hostFileName)).count == 1)
    }

    @Test func theStallReportNamesTheFirstAndTheMostSeenStack() throws {
        let rig = Rig(stacks: [[1, 2], [3, 4], [3, 4], [5, 6]])
        rig.watchdog.mainTicked()
        for _ in 0..<4 {
            rig.clock.advance(0.6)
            rig.watchdog.check()
        }
        rig.watchdog.mainTicked()
        rig.watchdog.check()
        let file = try #require(rig.settled.last?.file)
        let diagnostic = try #require(
            (try JSONSerialization.jsonObject(with: file) as? [String: Any])?["diagnostic"] as? [String: Any])
        let first = try #require(diagnostic["firstStack"] as? [String: Any])
        let top = try #require(diagnostic["topStack"] as? [String: Any])
        func offsets(_ stack: [String: Any]) -> [UInt] {
            ((stack["frames"] as? [[String: Any]]) ?? []).compactMap {
                ($0["pc"] as? String).flatMap { UInt($0.dropFirst(2), radix: 16) }
            }
        }
        #expect(offsets(first) == [1, 2])
        #expect(offsets(top) == [3, 4])
        #expect(top["count"] as? Int == 2)
        #expect(diagnostic["samples"] as? Int == 4)
    }

    @Test func aSamplerThatCannotReadTheThreadIsNotAskedAgainAfterTenSeconds() {
        let rig = Rig()
        rig.watchdog.mainTicked()
        for _ in 0..<300 {
            rig.clock.advance(0.1)
            rig.watchdog.check()
        }
        let asked = rig.attempts.withLock { $0 }
        #expect(asked <= HangWatchdog.mostSamples)
        #expect(asked >= HangWatchdog.mostSamples - 10)
    }

    @Test func aStallPastTenSecondsStopsBeingSampledAndKeepsTheLastWrite() {
        let rig = Rig(stacks: [[1]])
        rig.watchdog.mainTicked()
        rig.clock.advance(0.6)
        for _ in 0..<(HangWatchdog.mostSamples + 20) {
            rig.watchdog.check()
            rig.clock.advance(0.1)
        }
        let taken = rig.recorded.withLock { $0.count }
        let samples = rig.reports.last.flatMap { report in
            (try? JSONSerialization.jsonObject(with: report.file) as? [String: Any])
                .flatMap { ($0["diagnostic"] as? [String: Any])?["samples"] as? Int }
        }
        #expect(samples == HangWatchdog.mostSamples)
        #expect(taken >= 10)
    }

    @Test func watchdogsSuspendAndResumeBalancedAndStopCleanlyWhileSuspended() {
        let hang = HangWatchdog(context: { "Agents" }, record: { _, _ in })
        hang.start()
        #expect(!hang.isTimerSuspended)
        hang.setActive(false)
        #expect(hang.isTimerSuspended)
        hang.setActive(false)
        #expect(hang.isTimerSuspended)
        hang.setActive(true)
        #expect(!hang.isTimerSuspended)
        hang.setActive(false)
        #expect(hang.isTimerSuspended)
        hang.stop()
        #expect(!hang.isTimerSuspended)

        let memory = MemoryWatchdog(
            read: { MemoryReading.Sample(footprint: 0, available: 100) },
            record: { _ in })
        memory.start()
        #expect(!memory.isTimerSuspended)
        memory.setActive(false)
        #expect(memory.isTimerSuspended)
        memory.setActive(false)
        #expect(memory.isTimerSuspended)
        memory.setActive(true)
        #expect(!memory.isTimerSuspended)
        memory.setActive(false)
        #expect(memory.isTimerSuspended)
        memory.stop()
        #expect(!memory.isTimerSuspended)
    }

    @Test func watchdogsDeliverZeroCallbacksWhenStartedInactiveAndAfterSuspension() async throws {
        let memoryReads = OSAllocatedUnfairLock(initialState: 0)
        let memory = MemoryWatchdog(
            interval: 0.02,
            read: {
                memoryReads.withLock { $0 += 1 }
                return MemoryReading.Sample(footprint: 0, available: 100)
            },
            record: { _ in })
        defer { memory.stop() }

        // Cold background/widget launch: inactive before start -> 0 reads delivered.
        memory.setActive(false)
        memory.start()
        try await Task.sleep(for: .milliseconds(120))
        #expect(memoryReads.withLock { $0 } == 0)

        // Activating resumes the DispatchSourceTimer and delivers reads.
        memory.setActive(true)
        let deadline = ContinuousClock.now + .seconds(1)
        while memoryReads.withLock({ $0 }) == 0, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(memoryReads.withLock { $0 } >= 1)

        // Suspending stops callback delivery.
        memory.setActive(false)
        try await Task.sleep(for: .milliseconds(40))
        let countAfterSuspend = memoryReads.withLock { $0 }
        try await Task.sleep(for: .milliseconds(120))
        #expect(memoryReads.withLock { $0 } == countAfterSuspend)

        // Same lifecycle proof for HangWatchdog sampler callbacks on a simulated stall.
        let hangClock = Clock()
        let hangSamples = OSAllocatedUnfairLock(initialState: 0)
        let hang = HangWatchdog(
            interval: 0.02,
            now: { hangClock.now },
            context: { "Agents" },
            sampler: {
                hangSamples.withLock { $0 += 1 }
                return [1]
            },
            record: { _, _ in })
        defer { hang.stop() }

        hang.setActive(false)
        hang.start()
        hangClock.advance(1.0)
        try await Task.sleep(for: .milliseconds(120))
        #expect(hangSamples.withLock { $0 } == 0)

        hang.setActive(true)
        hangClock.advance(1.0)
        let hangDeadline = ContinuousClock.now + .seconds(1)
        while hangSamples.withLock({ $0 }) == 0, ContinuousClock.now < hangDeadline {
            hangClock.advance(1.0)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hangSamples.withLock { $0 } >= 1)

        hang.setActive(false)
        try await Task.sleep(for: .milliseconds(40))
        let samplesAfterSuspend = hangSamples.withLock { $0 }
        hangClock.advance(1.0)
        try await Task.sleep(for: .milliseconds(120))
        #expect(hangSamples.withLock { $0 } == samplesAfterSuspend)
    }
}
