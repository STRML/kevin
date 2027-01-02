import Foundation
import Testing
import os

@testable import Heeler

/// A frame the test can look for in the stack of a main thread that is stuck in it.
@inline(never)
func sleepOnTheMainThreadForTheStallTest() {
    Thread.sleep(forTimeInterval: 1.5)
}

@_silgen_name("swift_demangle")
private func swiftDemangle(
    _ name: UnsafePointer<CChar>?, _ length: UInt, _ output: UnsafeMutablePointer<CChar>?,
    _ outputSize: UnsafeMutablePointer<UInt>?, _ flags: UInt32
) -> UnsafeMutablePointer<CChar>?

/// A report frame line (`image symbol+offset`) with its symbol demangled. The compiler shortens a
/// repeated word of a name in the mangled form, so `sleepOnTheMainThreadForTheStallTest` reads
/// `sleepOnTheMainThreadForC9StallTest` there.
private func demangledFrame(_ line: String) -> String {
    line.split(separator: " ").map { word -> String in
        let symbol = word.split(separator: "+").first.map(String.init) ?? String(word)
        return symbol.withCString { name in
            guard symbol.hasPrefix("$s"), let result = swiftDemangle(name, UInt(strlen(name)), nil, nil, 0) else {
                return String(word)
            }
            defer { free(result) }
            return String(cString: result)
        }
    }.joined(separator: " ")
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
        let named = report.frames.map(demangledFrame)
        #expect(
            named.contains { $0.contains("sleepOnTheMainThreadForTheStallTest") },
            "frames the report held: \(report.frames)")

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

    @MainActor
    @Test(arguments: [
        (ProcessInfo.ThermalState.nominal, 0), (.fair, 0), (.serious, 5), (.critical, 5),
    ])
    func aBusyMainThreadIsSuspendedForItsStackOnlyWhenTheDeviceRunsHot(
        _ thermal: ProcessInfo.ThermalState, _ expected: Int
    ) async {
        let samples = OSAllocatedUnfairLock(initialState: 0)
        let monitor = ThermalPerfMonitor(
            thermalState: { thermal },
            sampleStack: {
                samples.withLock { $0 += 1 }
                return nil
            })
        await monitor.logSample(reason: "baseline", force: true)?.value
        samples.withLock { $0 = 0 }

        let busyUntil = ContinuousClock.now + .milliseconds(50)
        while ContinuousClock.now < busyUntil {}
        await monitor.logSample(reason: "busy", force: true)?.value
        #expect(samples.withLock { $0 } == expected)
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

@MainActor
@Suite("Stall reports in the store")
struct StallReportStoreTests {
    private let began = Date(timeIntervalSince1970: 1_796_100_000)

    private func stall(seconds: Double, samples: Int) -> DiagnosticReport {
        var profile = StallProfile()
        for _ in 0..<samples { profile.add([1, 2, 3]) }
        return .stall(began: began, stalledSeconds: seconds, context: "Agents", profile: profile, details: [:])
    }

    private func files(in folder: DiagnosticsFolder) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.directory.path)) ?? []).sorted()
    }

    @Test func aStallStillGoingStaysOutOfTheListAndTheCopyUntilItEnds() {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        let partial = stall(seconds: 0.6, samples: 1)
        folder.write(partial, isSettled: false)
        store.reload()
        #expect(store.reports.isEmpty)
        #expect(store.pending(for: "mac").isEmpty)

        let final = stall(seconds: 2, samples: 12)
        #expect(final.id == partial.id)
        folder.write(final, isSettled: true)
        store.reload()
        #expect(store.reports.map(\.id) == [final.id])
        #expect(store.reports.first?.headline == "Main thread stalled 2.0 s · Agents")
        #expect(store.pending(for: "mac").map(\.id) == [final.id])
        #expect(files(in: folder) == [final.hostFileName])
    }

    @Test func aStallTheAppWasKilledInIsFoundAsItLastWasAtTheNextLaunch() {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let partial = stall(seconds: 3.4, samples: 30)
        folder.write(partial, isSettled: false)

        let relaunched = DiagnosticsStore(folder: folder)
        #expect(relaunched.reports.map(\.id) == [partial.id])
        #expect(relaunched.reports.first?.headline == "Main thread stalled 3.4 s · Agents")
        #expect(files(in: folder) == [partial.hostFileName])
    }

    @Test func aSettledReportWinsOverAnOlderUnsettledOneAtTheNextLaunch() {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let final = stall(seconds: 5, samples: 50)
        folder.write(final, isSettled: true)
        folder.write(stall(seconds: 1, samples: 5), isSettled: false)

        let relaunched = DiagnosticsStore(folder: folder)
        #expect(relaunched.reports.first?.headline == "Main thread stalled 5.0 s · Agents")
        #expect(files(in: folder) == [final.hostFileName])
    }
}
