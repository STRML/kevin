import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Diagnostics copied to a Host")
struct DiagnosticsHostSyncTests {
    private let end = Date(timeIntervalSince1970: 1_796_100_000)
    private let macHome = "/Users/dev"
    private let directory = "/Users/dev/Library/Logs/Kevin/diagnostics"
    private let darwin = HerdrCoreLocator.macOSKernel

    private struct Rig {
        let folder: DiagnosticsFolder
        let store: DiagnosticsStore
        let sync: DiagnosticsHostSync
        let reports: [DiagnosticReport]

        func cleanUp() { try? FileManager.default.removeItem(at: folder.directory) }

        @discardableResult
        func copy(
            to host: InMemoryHostFiles, key: String = "mac", generation: UInt64 = 1, kernel: String?
        ) async -> DiagnosticsHostSync.Outcome {
            await sync.copyPending(hostKey: key, generation: generation, kernel: kernel, services: host)
        }
    }

    private func rig() throws -> Rig {
        let folder = DiagnosticsFixtures.temporaryFolder()
        let store = DiagnosticsStore(folder: folder)
        let reports = store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        return Rig(folder: folder, store: store, sync: DiagnosticsHostSync(store: store), reports: reports)
    }

    @Test func eachReportIsWrittenToTheMacsLogsFolderOnce() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)

        #expect(await rig.copy(to: host, kernel: darwin) == .sent(2, failed: false))
        let files = await host.files
        #expect(Set(files.keys) == Set(rig.reports.map { "\(directory)/\($0.hostFileName)" }))
        for report in rig.reports { #expect(files["\(directory)/\(report.hostFileName)"] == report.file) }
        #expect(await host.folders.contains(directory))

        await host.clearJournal()
        #expect(await rig.copy(to: host, kernel: darwin) == .nothingPending)
        #expect(await host.journal.isEmpty)
        #expect(!rig.sync.shouldAttempt(hostKey: "mac", generation: 1))
    }

    @Test func aRelaunchDoesNotCopyAgain() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await rig.copy(to: host, kernel: darwin)

        let relaunched = DiagnosticsStore(folder: rig.folder)
        await host.clearJournal()
        let again = DiagnosticsHostSync(store: relaunched)
        #expect(await again.copyPending(hostKey: "mac", generation: 1, kernel: darwin, services: host) == .nothingPending)
        #expect(await host.journal.isEmpty)
    }

    @Test func aReportThatArrivesOnTheSameConnectionIsTheOnlyOneCopied() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await rig.copy(to: host, kernel: darwin)
        #expect(!rig.sync.shouldAttempt(hostKey: "mac", generation: 1))

        let marker = DiagnosticReport.watchdog(date: end.addingTimeInterval(60), stalledSeconds: 2.1, context: "Swarms")
        rig.store.add([marker])
        #expect(rig.sync.shouldAttempt(hostKey: "mac", generation: 1))
        #expect(await rig.copy(to: host, kernel: darwin) == .sent(1, failed: false))
        #expect(await host.writes.last?.path == "\(directory)/\(marker.hostFileName)")
        #expect(await host.writes.count == 3)
    }

    @Test func aHostThatIsNotAMacGetsNothingAndIsNotAskedAgainOnThatConnection() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let linux = InMemoryHostFiles(home: "/home/dev")
        #expect(await rig.copy(to: linux, key: "box", kernel: HerdrCoreLocator.linuxKernel) == .notAMac)
        #expect(await linux.journal.isEmpty)
        #expect(!rig.sync.shouldAttempt(hostKey: "box", generation: 1))
        #expect(rig.sync.shouldAttempt(hostKey: "box", generation: 2))
        #expect(rig.store.pending(for: "box").count == 2)
    }

    @Test func theKernelOutranksTheHomeFolder() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let linuxWithMacLikeHome = InMemoryHostFiles(home: "/Users/dev")
        #expect(await rig.copy(to: linuxWithMacLikeHome, key: "a", kernel: HerdrCoreLocator.linuxKernel) == .notAMac)
        #expect(await rig.copy(to: linuxWithMacLikeHome, key: "b", kernel: HerdrCoreLocator.windowsKernel) == .notAMac)
        #expect(await linuxWithMacLikeHome.journal.isEmpty)
    }

    @Test func aHostWithNoKernelYetIsAMacWhenItsHomeIsUnderUsers() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        #expect(await rig.copy(to: InMemoryHostFiles(home: "/home/dev"), key: "a", kernel: nil) == .notAMac)
        #expect(await rig.copy(to: InMemoryHostFiles(home: #"C:\Users\dev"#), key: "b", kernel: nil) == .notAMac)
        #expect(await rig.copy(to: InMemoryHostFiles(home: macHome), key: "c", kernel: nil) == .sent(2, failed: false))
    }

    @Test func eachHostIsSentTheReportsOnItsOwn() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        await rig.copy(to: InMemoryHostFiles(home: macHome), key: "first", kernel: darwin)
        let second = InMemoryHostFiles(home: "/Users/other")
        #expect(await rig.copy(to: second, key: "second", kernel: darwin) == .sent(2, failed: false))
        #expect(await second.files.count == 2)
    }

    @Test func aReportAlreadyOnTheMacCountsAsCopied() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let existing = "\(directory)/\(rig.reports[0].hostFileName)"
        let host = InMemoryHostFiles(files: [existing: Data("from an earlier install".utf8)], home: macHome)

        #expect(await rig.copy(to: host, kernel: darwin) == .sent(2, failed: false))
        #expect(await host.files[existing] == Data("from an earlier install".utf8))
        #expect(await host.writes.count == 1)
        #expect(!rig.sync.shouldAttempt(hostKey: "mac", generation: 1))
    }

    @Test func aFolderThatCannotBeMadeLeavesEverythingForTheNextTryOnTheSameConnection() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await host.setFolderFailure(TransportError.sshUnreachable(detail: "gone"))
        let outcome = await rig.copy(to: host, kernel: darwin)
        #expect(outcome == .sent(0, failed: true))
        #expect(outcome.needsRetry)
        #expect(rig.store.pending(for: "mac").count == 2)
        #expect(rig.sync.shouldAttempt(hostKey: "mac", generation: 1))

        await host.setFolderFailure(nil)
        #expect(await rig.copy(to: host, kernel: darwin) == .sent(2, failed: false))
    }

    @Test func aTransientWriteFailureKeepsTheRestAndTheNextTryFinishesTheJob() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await host.setReplaceFailure(TransportError.sshUnreachable(detail: "dropped"))
        let outcome = await rig.copy(to: host, kernel: darwin)
        #expect(outcome.needsRetry)
        #expect(rig.store.pending(for: "mac").count == 2)
        #expect(rig.sync.shouldAttempt(hostKey: "mac", generation: 1))

        await host.setReplaceFailure(nil)
        #expect(await rig.copy(to: host, kernel: darwin) == .sent(2, failed: false))
        #expect(await host.files.count == 2)
    }

    @Test func aHostWhoseHomeCannotBeReadIsRetried() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await host.setHomeFailure(TransportError.sshUnreachable(detail: "gone"))
        #expect(await rig.copy(to: host, kernel: darwin).needsRetry)
        #expect(rig.sync.shouldAttempt(hostKey: "mac", generation: 1))
        await host.setHomeFailure(nil)
        #expect(await rig.copy(to: host, kernel: darwin) == .sent(2, failed: false))
    }
}

@MainActor
@Suite("Diagnostics store notices new reports")
struct DiagnosticsStoreNoticeTests {
    private let end = Date(timeIntervalSince1970: 1_796_100_000)

    @Test func theStoreSaysWhenAReportItDidNotHoldArrives() throws {
        let folder = DiagnosticsFixtures.temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder.directory) }
        let store = DiagnosticsStore(folder: folder)
        var calls = 0
        store.didGainReports = { calls += 1 }

        store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        #expect(calls == 1)
        store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        #expect(calls == 1)

        folder.write(.watchdog(date: end, stalledSeconds: 2, context: "Swarms"))
        store.reload()
        #expect(calls == 2)
        store.reload()
        #expect(calls == 2)
    }
}
