import Foundation
import Testing

@testable import Heeler

@MainActor
@Suite("Diagnostics copied to a Host")
struct DiagnosticsHostSyncTests {
    private let end = Date(timeIntervalSince1970: 1_796_100_000)
    private let macHome = "/Users/dev"
    private let directory = "/Users/dev/Library/Logs/Kevin/diagnostics"

    private struct Rig {
        let folder: DiagnosticsFolder
        let store: DiagnosticsStore
        let sync: DiagnosticsHostSync
        let reports: [DiagnosticReport]

        func cleanUp() { try? FileManager.default.removeItem(at: folder.directory) }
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

        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 2)
        let files = await host.files
        #expect(Set(files.keys) == Set(rig.reports.map { "\(directory)/\($0.hostFileName)" }))
        for report in rig.reports { #expect(files["\(directory)/\(report.hostFileName)"] == report.file) }
        #expect(await host.folders.contains(directory))

        await host.clearJournal()
        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 0)
        #expect(await host.journal.isEmpty)
        #expect(!rig.sync.hasPending(for: "mac"))
    }

    @Test func aRelaunchDoesNotCopyAgain() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await rig.sync.copyPending(hostKey: "mac", services: host)

        let relaunched = DiagnosticsStore(folder: rig.folder)
        await host.clearJournal()
        #expect(await DiagnosticsHostSync(store: relaunched).copyPending(hostKey: "mac", services: host) == 0)
        #expect(await host.journal.isEmpty)
    }

    @Test func aNewReportAfterwardsIsTheOnlyOneCopied() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await rig.sync.copyPending(hostKey: "mac", services: host)

        let marker = DiagnosticReport.watchdog(date: end.addingTimeInterval(60), stalledSeconds: 2.1, context: "Swarms")
        rig.store.add([marker])
        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 1)
        #expect(await host.writes.last?.path == "\(directory)/\(marker.hostFileName)")
        #expect(await host.writes.count == 3)
    }

    @Test func aHostThatIsNotAMacGetsNothing() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        for home in ["/home/dev", #"C:\Users\dev"#, "/root"] {
            let host = InMemoryHostFiles(home: home)
            #expect(await rig.sync.copyPending(hostKey: "other", services: host) == 0)
            #expect(await host.journal.isEmpty)
        }
        #expect(rig.store.pending(for: "other").count == 2)
    }

    @Test func eachHostIsSentTheReportsOnItsOwn() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let first = InMemoryHostFiles(home: macHome)
        let second = InMemoryHostFiles(home: "/Users/other")
        await rig.sync.copyPending(hostKey: "first", services: first)
        #expect(await rig.sync.copyPending(hostKey: "second", services: second) == 2)
        #expect(await second.files.count == 2)
    }

    @Test func aReportAlreadyOnTheMacCountsAsCopied() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let existing = "\(directory)/\(rig.reports[0].hostFileName)"
        let host = InMemoryHostFiles(files: [existing: Data("from an earlier install".utf8)], home: macHome)

        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 2)
        #expect(await host.files[existing] == Data("from an earlier install".utf8))
        #expect(await host.writes.count == 1)
        #expect(!rig.sync.hasPending(for: "mac"))
    }

    @Test func aFolderThatCannotBeMadeLeavesEverythingForTheNextTry() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await host.setFolderFailure(TransportError.sshUnreachable(detail: "gone"))
        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 0)
        #expect(rig.store.pending(for: "mac").count == 2)

        await host.setFolderFailure(nil)
        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 2)
    }

    @Test func aFailedWriteStopsThereAndTheRestGoNextTime() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await host.setReplaceFailure(TransportError.sshUnreachable(detail: "dropped"))
        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 0)
        #expect(rig.store.pending(for: "mac").count == 2)

        await host.setReplaceFailure(nil)
        #expect(await rig.sync.copyPending(hostKey: "mac", services: host) == 2)
        #expect(await host.files.count == 2)
    }
}
