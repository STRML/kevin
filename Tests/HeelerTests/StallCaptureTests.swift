import Foundation
import Testing
import os

@testable import Heeler

/// A frame the test can look for in the stack of a main thread that is stuck in it.
@inline(never)
func sleepOnTheMainThreadForTheStallTest() {
    Thread.sleep(forTimeInterval: 1.5)
}

@Suite("Stall capture")
struct StallCaptureTests {
    private func diagnosticJSON(of report: DiagnosticReport) throws -> [String: Any] {
        let envelope = try #require(try JSONSerialization.jsonObject(with: report.file) as? [String: Any])
        return try #require(envelope["diagnostic"] as? [String: Any])
    }

    @MainActor
    @Test(.enabled(if: StallStackSampler.isSupported))
    func aMainThreadSleepingForOneAndAHalfSecondsLeavesItsStackWithTheSleepingFunction() async throws {
        let sampler = try #require(StallStackSampler())
        let writes = OSAllocatedUnfairLock(initialState: [(report: DiagnosticReport, isSettled: Bool)]())
        let watchdog = HangWatchdog(
            context: { "Agents" }, details: { DiagnosticsContext.snapshot() }, sampler: { sampler.sample() },
            record: { report, isSettled in writes.withLock { $0.append((report, isSettled)) } })
        watchdog.start()

        sleepOnTheMainThreadForTheStallTest()
        for _ in 0..<50 where !writes.withLock({ $0.contains { $0.isSettled } }) {
            try await Task.sleep(for: .milliseconds(100))
        }

        let all = writes.withLock { $0 }
        let last = try #require(all.last)
        #expect(last.isSettled)
        #expect(Set(all.map(\.report.id)).count == 1)
        let report = try #require(DiagnosticReport(file: last.report.file))
        #expect(report.id == last.report.id)
        #expect(report.frames.contains { $0.contains("sleepOnTheMainThreadForTheStallTest") })

        let diagnostic = try diagnosticJSON(of: last.report)
        #expect((diagnostic["stalledSeconds"] as? Double ?? 0) >= 1.3)
        #expect((diagnostic["samples"] as? Int ?? 0) >= 5)
        #expect(diagnostic["surface"] is String)
        #expect((diagnostic["recentSpans"] as? [Any]) != nil)
        #expect((diagnostic["footprintMB"] as? Double ?? 0) > 0)
        let top = try #require(diagnostic["topStack"] as? [String: Any])
        let frames = try #require(top["frames"] as? [[String: Any]])
        #expect(frames.allSatisfy { $0["pc"] is String && $0["image"] is String })
        #expect(frames.contains { ($0["uuid"] as? String)?.count == 36 })
    }

    @Test func memoryCrossingHalfAndThreeQuartersWritesOneReportEach() {
        let share = OSAllocatedUnfairLock(initialState: 0.2)
        let written = OSAllocatedUnfairLock(initialState: [DiagnosticReport]())
        let watchdog = MemoryWatchdog(
            read: {
                let used = share.withLock { $0 }
                return MemoryReading.Sample(footprint: UInt64(used * 1_000), available: UInt64((1 - used) * 1_000))
            },
            record: { report in written.withLock { $0.append(report) } })

        func settle(at value: Double) {
            share.withLock { $0 = value }
            watchdog.check()
        }
        settle(at: 0.4)
        #expect(written.withLock { $0.isEmpty })
        settle(at: 0.55)
        settle(at: 0.56)
        #expect(written.withLock { $0.count } == 1)
        settle(at: 0.8)
        #expect(written.withLock { $0.count } == 2)
        settle(at: 0.76)
        settle(at: 0.74)
        settle(at: 0.79)
        #expect(written.withLock { $0.count } == 2)
        settle(at: 0.6)
        settle(at: 0.8)
        #expect(written.withLock { $0.count } == 3)
        #expect(written.withLock { $0.map(\.kind) }.allSatisfy { $0 == .memory })
        #expect(written.withLock { $0.first?.headline } == "Memory 50% of the limit")
    }

    @Test func aLimitTheSystemDoesNotSayIsNotAShare() {
        let written = OSAllocatedUnfairLock(initialState: 0)
        let watchdog = MemoryWatchdog(
            read: { MemoryReading.Sample(footprint: 900, available: 0) },
            record: { _ in written.withLock { $0 += 1 } })
        watchdog.check()
        #expect(written.withLock { $0 } == 0)
    }

    @Test func theSnapshotNamesTheChatOnScreenAndWhatItHolds() throws {
        DiagnosticsBreadcrumbs.setChat(.init(owner: "snapshot-test", program: "agy", entries: 1234, bytesRead: 5_678_901))
        let snapshot = DiagnosticsContext.snapshot()
        DiagnosticsBreadcrumbs.clearChat(owner: "snapshot-test")
        #expect(snapshot["surface"] as? String == "Chat")
        #expect(snapshot["program"] as? String == "agy")
        let transcript = try #require(snapshot["transcript"] as? [String: Int])
        #expect(transcript == ["entries": 1234, "bytesRead": 5_678_901])
    }

    @Test func aMemoryReportCarriesTheContextItWasWrittenIn() throws {
        let sample = MemoryReading.Sample(footprint: 600 * 1_048_576, available: 200 * 1_048_576)
        let report = DiagnosticReport.memory(
            date: Date(timeIntervalSince1970: 1_796_100_000), level: 0.75,
            details: DiagnosticsContext.snapshot(memory: sample))
        let diagnostic = try diagnosticJSON(of: report)
        #expect(report.headline == "Memory 75% of the limit · 600 MB")
        #expect(diagnostic["availableMB"] as? Double == 200)
        #expect(diagnostic["app"] is [String: Any])
        #expect(DiagnosticReport(file: report.file)?.id == report.id)
    }
}
