import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Remote log streaming to ~/.kevin/logs")
struct RemoteLogStreamerTests {
    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appending(path: "kevin-remotelog-\(UUID().uuidString)", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "com.samuelreed.kevin.remotelog.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (defaults, suite)
    }

    @Test func streamsIncrementalNDJSONAndCrashReportsToDotKevinLogsWithoutDuplicates() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "sess1234")
        let diagFolder = DiagnosticsFolder(directory: temp.appending(path: "diag"))
        let diagStore = DiagnosticsStore(folder: diagFolder)
        let settings = RemoteLogStreamSettings(defaults: defaults)
        let hostID = Host.ID()
        settings.isEnabled = true
        settings.targetHostID = hostID
        settings.includeOSLog = false

        let streamer = RemoteLogStreamer(settings: settings, spool: spool, diagnostics: diagStore)
        let host = InMemoryHostFiles(home: "/home/dev")

        let fixedDate = Date(timeIntervalSince1970: 1_796_100_000)
        let expectedFile = "/home/dev/.kevin/logs/\(AppLogSpool.logFileName(for: fixedDate))"

        spool.record(
            level: .error,
            category: .cmux,
            message: "cmux pane unreachable",
            fields: ["surface": "s-42", "error": "notFound"],
            src: "CmuxHostLoopSession.swift:282",
            timestamp: fixedDate)
        let stall = DiagnosticReport.watchdog(date: fixedDate, stalledSeconds: 3.4, context: "Terminal")
        diagStore.add([stall])

        let firstOK = await streamer.flush(hostID: hostID, services: host)
        #expect(firstOK)
        #expect(streamer.status == .streaming)
        #expect(streamer.crashReportsSent == 1)
        #expect(streamer.bytesSent > 0)

        let firstLogData = try #require(await host.files[expectedFile])
        let firstLines = String(decoding: firstLogData, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        #expect(firstLines.count == 1)
        let firstEntry = try JSONDecoder().decode(AppLog.Entry.self, from: Data(firstLines[0].utf8))
        #expect(firstEntry.cat == .cmux)
        #expect(firstEntry.lvl == .error)
        #expect(firstEntry.msg == "cmux pane unreachable")
        #expect(firstEntry.fields?["surface"] == "s-42")
        #expect(firstEntry.session == "sess1234")

        let crashPath = "/home/dev/.kevin/logs/crashes/\(stall.hostFileName)"
        #expect(await host.files[crashPath] == stall.file)

        // Second flush with no new entries is a no-op (no duplicate writes).
        let bytesAfterFirst = streamer.bytesSent
        let secondOK = await streamer.flush(hostID: hostID, services: host)
        #expect(secondOK)
        #expect(streamer.bytesSent == bytesAfterFirst)

        // Append a second event and confirm only the new line is appended.
        spool.record(
            level: .warn,
            category: .dialog,
            message: "Dialog action planning failed",
            fields: ["program": "omp", "planError": "textFieldNotEmpty"],
            src: "BlockedCardStore.swift:1771",
            timestamp: fixedDate.addingTimeInterval(5))
        let thirdOK = await streamer.flush(hostID: hostID, services: host)
        #expect(thirdOK)

        let updatedLogData = try #require(await host.files[expectedFile])
        let updatedLines = String(decoding: updatedLogData, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        #expect(updatedLines.count == 2)
        let secondEntry = try JSONDecoder().decode(AppLog.Entry.self, from: Data(updatedLines[1].utf8))
        #expect(secondEntry.cat == .dialog)
        #expect(secondEntry.fields?["planError"] == "textFieldNotEmpty")

        // Simulated relaunch restores persisted cursor and does not resend earlier lines.
        let relaunchedSpool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "sess5678")
        let relaunchedStreamer = RemoteLogStreamer(
            settings: settings, spool: relaunchedSpool, diagnostics: DiagnosticsStore(folder: diagFolder))
        let fourthOK = await relaunchedStreamer.flush(hostID: hostID, services: host)
        #expect(fourthOK)
        #expect(relaunchedStreamer.bytesSent == 0)
        #expect(relaunchedStreamer.crashReportsSent == 0)
    }

    @Test func failedAppendPreservesCursorAndRetriesCleanly() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "retry001")
        let diagStore = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))
        let settings = RemoteLogStreamSettings(defaults: defaults)
        let hostID = Host.ID()
        settings.isEnabled = true
        settings.targetHostID = hostID
        settings.includeOSLog = false

        let streamer = RemoteLogStreamer(settings: settings, spool: spool, diagnostics: diagStore)
        let host = InMemoryHostFiles(home: "/home/dev")
        await host.setReplaceFailure(TransportError.timedOut)

        let fixedDate = Date(timeIntervalSince1970: 1_796_100_000)
        spool.record(
            level: .error,
            category: .composer,
            message: "Composer failed to submit text",
            fields: ["reason": "disconnected"],
            timestamp: fixedDate)

        let firstOK = await streamer.flush(hostID: hostID, services: host)
        #expect(!firstOK)
        if case .failed = streamer.status {} else {
            Issue.record("Expected failed status, got \(streamer.status)")
        }

        // Next attempt succeeds and delivers the preserved event.
        await host.setReplaceFailure(nil)
        let secondOK = await streamer.flush(hostID: hostID, services: host)
        #expect(secondOK)
        #expect(streamer.status == .streaming)
        let expectedFile = "/home/dev/.kevin/logs/\(AppLogSpool.logFileName(for: fixedDate))"
        let content = String(decoding: try #require(await host.files[expectedFile]), as: UTF8.self)
        #expect(content.contains("Composer failed to submit text"))
    }

    @Test func screenExcerptIncludesRowNumbersAndANSIReverseFlags() {
        let rows = [
            ScreenRow(index: 0, runs: [ScreenRun(text: "  1. Allow once  ", style: ScreenStyle(isReverse: true), column: 0, width: 17)]),
            ScreenRow(index: 1, runs: [ScreenRun(text: "  2. Deny", style: .plain, column: 0, width: 9)]),
        ]
        let screen = ANSIScreen(rows: rows, reportedColumns: 40)
        let excerpt = AppLog.screenExcerpt(screen, maxRows: 10)
        #expect(excerpt.contains("grid=40x2"))
        #expect(excerpt.contains("[R]|  1. Allow once"))
        #expect(excerpt.contains("2. Deny"))
    }

    @Test func repeatedUrgentNotificationsDoNotStarveScheduledFlush() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "starve01")
        let diagStore = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))
        let settings = RemoteLogStreamSettings(defaults: defaults)
        let hostID = Host.ID()
        settings.isEnabled = true
        settings.targetHostID = hostID
        settings.includeOSLog = false

        let streamer = RemoteLogStreamer(
            settings: settings, spool: spool, diagnostics: diagStore,
            urgentDelay: .milliseconds(60), normalDelay: .seconds(5))
        let host = InMemoryHostFiles(home: "/home/dev")
        streamer.withConnectedHostServices = { _, operation in
            try await operation(host)
        }

        let fixedDate = Date(timeIntervalSince1970: 1_796_100_000)
        spool.record(
            level: .error,
            category: .app,
            message: "Must flush under rebuild storm",
            timestamp: fixedDate)

        // Rapidly hammer hostConnected every 20 ms for 200 ms — previously
        // each call cancelled scheduledFlush and restarted the timer forever.
        for _ in 0..<10 {
            streamer.hostConnected(hostID)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .milliseconds(100))

        let expectedFile = "/home/dev/.kevin/logs/\(AppLogSpool.logFileName(for: fixedDate))"
        let content = String(decoding: try #require(await host.files[expectedFile]), as: UTF8.self)
        #expect(content.contains("Must flush under rebuild storm"))
        #expect(streamer.status == .streaming)
    }

    @Test func entriesLoggedDuringInFlightFlushAutomaticallyDrainAfterward() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "inflight")
        let diagStore = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))
        let settings = RemoteLogStreamSettings(defaults: defaults)
        let hostID = Host.ID()
        settings.isEnabled = true
        settings.targetHostID = hostID
        settings.includeOSLog = false

        let streamer = RemoteLogStreamer(
            settings: settings, spool: spool, diagnostics: diagStore,
            urgentDelay: .milliseconds(30), normalDelay: .milliseconds(60))
        let host = InMemoryHostFiles(home: "/home/dev")
        let fixedDate = Date(timeIntervalSince1970: 1_796_100_000)
        var firstRun = true
        streamer.withConnectedHostServices = { _, operation in
            let ok = try await operation(host)
            if firstRun {
                firstRun = false
                // Log a second entry after the first chunk drain finished,
                // while flushTask is still non-nil.
                spool.record(
                    level: .error,
                    category: .app,
                    message: "Logged mid-flush",
                    timestamp: fixedDate.addingTimeInterval(1))
                try? await Task.sleep(for: .milliseconds(20))
            }
            return ok
        }

        spool.record(level: .error, category: .app, message: "First entry", timestamp: fixedDate)
        await streamer.flushNow()
        try await Task.sleep(for: .milliseconds(150))

        let expectedFile = "/home/dev/.kevin/logs/\(AppLogSpool.logFileName(for: fixedDate))"
        let content = String(decoding: try #require(await host.files[expectedFile]), as: UTF8.self)
        #expect(content.contains("First entry"))
        #expect(content.contains("Logged mid-flush"))
    }

    @Test func sameGenerationHostConnectedDoesNotResetFailureOrCancelBackoff() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "gen00001")
        let diagStore = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))
        let settings = RemoteLogStreamSettings(defaults: defaults)
        let hostID = Host.ID()
        settings.isEnabled = true
        settings.targetHostID = hostID
        settings.includeOSLog = false

        let streamer = RemoteLogStreamer(
            settings: settings, spool: spool, diagnostics: diagStore,
            urgentDelay: .milliseconds(25), normalDelay: .seconds(5))
        let host = InMemoryHostFiles(home: "/home/dev")
        await host.setReplaceFailure(TransportError.timedOut)
        var attempts = 0
        streamer.withConnectedHostServices = { _, operation in
            attempts += 1
            return try await operation(host)
        }

        spool.record(level: .error, category: .app, message: "Fails first", timestamp: Date(timeIntervalSince1970: 1_796_100_000))
        streamer.hostConnected(hostID, generation: 1)
        try await Task.sleep(for: .milliseconds(80))
        #expect(attempts == 1)

        // Repeat notifications for the same transport generation must be ignored.
        for _ in 0..<5 {
            streamer.hostConnected(hostID, generation: 1)
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(attempts == 1)

        // A genuinely new generation (reconnect) retries promptly.
        await host.setReplaceFailure(nil)
        streamer.hostConnected(hostID, generation: 2)
        try await Task.sleep(for: .milliseconds(80))
        #expect(attempts == 2)
        #expect(streamer.status == .streaming)
    }

    @Test func sameMachineSiblingProjectionStreamsLogsWhenSelectedRecordIsOffline() async {
        let route = HostRoute(address: "workstation.example", port: 22)
        let coreHost = Host(
            id: UUID(), name: "Workstation", username: "dev",
            authMethod: .deviceKey, serverKind: .herdrCore, routes: [route])
        let tuiHost = Host(
            id: UUID(), name: "Workstation", username: "dev",
            authMethod: .deviceKey, serverKind: .herdrTUI, routes: [route])

        let transport = ScriptedTransport(snapshot: .fixture())
        let store = ConsoleStore(
            snapshotRetryDelay: .milliseconds(10),
            makeSession: { host, subscriptions in
                EventsSession(
                    subscriptions: subscriptions,
                    connect: {
                        if host.id == tuiHost.id { return transport }
                        throw TransportError.sshUnreachable(detail: "offline")
                    },
                    keepalive: nil)
            },
            makeCoreSession: { _ in
                HerdrCoreHostSession(
                    connect: { throw TransportError.sshUnreachable(detail: "core offline") },
                    keepalive: nil)
            })
        defer { store.setHosts([]) }
        store.setHosts([coreHost, tuiHost])
        await store.resume()
        for _ in 0..<80 {
            if store.connectedLogStreamProjection(for: coreHost.id)?.host.id == tuiHost.id {
                break
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        let resolved = store.connectedLogStreamProjection(for: coreHost.id)
        #expect(resolved?.host.id == tuiHost.id)
        await store.suspend()
    }

    @Test func reconnectDuringFailingInFlightFlushImmediatelyFlushesNewGeneration() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "rec00001")
        let diagStore = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))
        let settings = RemoteLogStreamSettings(defaults: defaults)
        let hostID = Host.ID()
        settings.isEnabled = true
        settings.targetHostID = hostID
        settings.includeOSLog = false

        let streamer = RemoteLogStreamer(
            settings: settings, spool: spool, diagnostics: diagStore,
            urgentDelay: .milliseconds(25), normalDelay: .seconds(5))
        let host = InMemoryHostFiles(home: "/home/dev")
        let fixedDate = Date(timeIntervalSince1970: 1_796_100_000)

        var attempt = 0
        streamer.withConnectedHostServices = { _, operation in
            attempt += 1
            if attempt == 1 {
                // Simulate generation 1 hanging while generation 2 reconnects, then failing.
                try? await Task.sleep(for: .milliseconds(40))
                streamer.hostConnected(hostID, generation: 2)
                throw TransportError.timedOut
            }
            return try await operation(host)
        }

        spool.record(level: .error, category: .app, message: "Delivered on gen 2", timestamp: fixedDate)
        streamer.hostConnected(hostID, generation: 1)

        // Generation 2 must flush promptly (~65ms), not sleep in 15s retry backoff.
        for _ in 0..<25 {
            if streamer.status == .streaming { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        #expect(attempt == 2)
        #expect(streamer.status == .streaming)
        let expectedFile = "/home/dev/.kevin/logs/\(AppLogSpool.logFileName(for: fixedDate))"
        let content = String(decoding: try #require(await host.files[expectedFile]), as: UTF8.self)
        #expect(content.contains("Delivered on gen 2"))
    }

    @Test func flushNowWaitsForInFlightFlushAndDrainsNewEntries() async throws {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "flnow001")
        let diagStore = DiagnosticsStore(folder: DiagnosticsFolder(directory: temp.appending(path: "diag")))
        let settings = RemoteLogStreamSettings(defaults: defaults)
        let hostID = Host.ID()
        settings.isEnabled = true
        settings.targetHostID = hostID
        settings.includeOSLog = false

        let streamer = RemoteLogStreamer(
            settings: settings, spool: spool, diagnostics: diagStore,
            urgentDelay: .seconds(5), normalDelay: .seconds(5))
        let host = InMemoryHostFiles(home: "/home/dev")
        let fixedDate = Date(timeIntervalSince1970: 1_796_100_000)

        var firstFlush = true
        streamer.withConnectedHostServices = { _, operation in
            if firstFlush {
                firstFlush = false
                let ok = try await operation(host)
                try? await Task.sleep(for: .milliseconds(60))
                return ok
            }
            return try await operation(host)
        }

        spool.record(level: .info, category: .app, message: "Before manual flush", timestamp: fixedDate)
        let backgroundFlush = Task { await streamer.flushNow() }
        try await Task.sleep(for: .milliseconds(15))

        // Record a new entry while the first flush is still in flight, then call flushNow().
        spool.record(level: .info, category: .app, message: "Manual test entry", timestamp: fixedDate.addingTimeInterval(1))
        await streamer.flushNow()
        await backgroundFlush.value

        let expectedFile = "/home/dev/.kevin/logs/\(AppLogSpool.logFileName(for: fixedDate))"
        let content = String(decoding: try #require(await host.files[expectedFile]), as: UTF8.self)
        #expect(content.contains("Before manual flush"))
        #expect(content.contains("Manual test entry"))
    }

    @Test func silentSpoolRecordDoesNotInvokeNotificationCallback() {
        let temp = makeTempDir()
        defer { try? FileManager.default.removeItem(at: temp) }
        let spool = AppLogSpool(directory: temp.appending(path: "spool"), sessionID: "quiet001")
        let notified = LockedCounter()
        spool.setOnNewEntry { _ in notified.increment() }

        spool.record(level: .error, category: .oslog, message: "Harvested OSLog", notify: false)
        #expect(notified.value == 0)

        spool.record(level: .info, category: .app, message: "Normal app log")
        #expect(notified.value == 1)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
