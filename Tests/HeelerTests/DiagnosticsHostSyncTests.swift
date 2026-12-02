import Foundation
import Testing
import os

@testable import Heeler

@MainActor
@Suite("Diagnostics copied to a Host")
struct DiagnosticsHostSyncTests {
    private let end = Date(timeIntervalSince1970: 1_796_100_000)
    private let macHome = "/Users/dev"
    private let directory = "/Users/dev/Library/Logs/Kevin/diagnostics"
    private let darwin = HerdrCoreLocator.macOSKernel

    @MainActor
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
            await sync.copyPending(hostKey: key, generation: generation, kernel: { kernel }, services: host)
        }

        func shouldAttempt(key: String = "mac", generation: UInt64 = 1, kernel: String?) -> Bool {
            sync.shouldAttempt(hostKey: key, generation: generation, kernel: kernel)
        }
    }

    private func rig() throws -> Rig {
        let folder = DiagnosticsFixtures.temporaryFolder()
        let store = DiagnosticsStore(folder: folder)
        let reports = store.ingest(payload: try DiagnosticsFixtures.payload(), end: end)
        return Rig(folder: folder, store: store, sync: DiagnosticsHostSync(store: store), reports: reports)
    }

    private func macWithoutKernel(home: String? = nil) -> InMemoryHostFiles {
        InMemoryHostFiles(files: [DiagnosticsHostSync.macMarker: Data("plist".utf8)], home: home ?? macHome)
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
        #expect(!rig.shouldAttempt(kernel: darwin))
    }

    @Test func aRelaunchDoesNotCopyAgain() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await rig.copy(to: host, kernel: darwin)

        let relaunched = DiagnosticsStore(folder: rig.folder)
        await host.clearJournal()
        let again = DiagnosticsHostSync(store: relaunched)
        #expect(
            await again.copyPending(hostKey: "mac", generation: 1, kernel: { HerdrCoreLocator.macOSKernel }, services: host)
                == .nothingPending)
        #expect(await host.journal.isEmpty)
    }

    @Test func aReportThatArrivesOnTheSameConnectionIsTheOnlyOneCopied() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await rig.copy(to: host, kernel: darwin)
        #expect(!rig.shouldAttempt(kernel: darwin))

        let marker = DiagnosticReport.watchdog(date: end.addingTimeInterval(60), stalledSeconds: 2.1, context: "Swarms")
        rig.store.add([marker])
        #expect(rig.shouldAttempt(kernel: darwin))
        #expect(await rig.copy(to: host, kernel: darwin) == .sent(1, failed: false))
        #expect(await host.writes.last?.path == "\(directory)/\(marker.hostFileName)")
        #expect(await host.writes.count == 3)
    }

    @Test func aReportThatArrivesWhileACopyIsWaitingOnTheLinkIsCopiedByTheSameRun() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        let (gate, release) = AsyncStream.makeStream(of: Void.self)
        await host.onNextReplace { _ in for await _ in gate { break } }

        let copy = Task { await rig.copy(to: host, kernel: darwin) }
        let parked = try await waitUntil { await host.replaceCalls >= 1 }
        let marker = DiagnosticReport.watchdog(date: end.addingTimeInterval(60), stalledSeconds: 2.1, context: "Swarms")
        rig.store.add([marker])
        #expect(!rig.shouldAttempt(kernel: darwin))
        release.yield()
        release.finish()

        #expect(parked)
        #expect(await copy.value == .sent(3, failed: false))
        #expect(await host.files["\(directory)/\(marker.hostFileName)"] == marker.file)
        #expect(rig.store.pending(for: "mac").isEmpty)
    }

    /// True once `condition` holds, false after ten seconds, so a copy that never gets there fails the test and does not hang it.
    private func waitUntil(_ condition: () async -> Bool) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            if await condition() { return true }
            try await Task.sleep(for: .milliseconds(5))
        }
        return false
    }

    @Test func aKernelThatArrivesWhileTheHostIsBeingAskedWhatItIsIsUsedByTheSameRun() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        let kernel = KernelBox()
        await host.onNextStatus { _ in kernel.set(HerdrCoreLocator.macOSKernel) }

        let outcome = await rig.sync.copyPending(
            hostKey: "mac", generation: 1, kernel: { kernel.value }, services: host)
        #expect(outcome == .sent(2, failed: false))
        #expect(await host.statusCalls == 1)
        #expect(await host.files.count == 2)
        #expect(rig.store.pending(for: "mac").isEmpty)
    }

    @Test func aKnownLinuxOrWindowsHostGetsNothingAndIsNotAskedAgainOnThatConnection() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let linux = InMemoryHostFiles(home: "/Users/dev")
        let linuxKernel = HerdrCoreLocator.linuxKernel
        #expect(await rig.copy(to: linux, key: "box", kernel: linuxKernel) == .notAMac)
        #expect(await rig.copy(to: linux, key: "win", kernel: HerdrCoreLocator.windowsKernel) == .notAMac)
        #expect(await linux.journal.isEmpty)
        #expect(!rig.shouldAttempt(key: "box", kernel: linuxKernel))
        #expect(rig.shouldAttempt(key: "box", generation: 2, kernel: linuxKernel))
        #expect(rig.store.pending(for: "box").count == 2)
    }

    @Test func aHostWithNoKernelIsAMacOnlyWhenItHasAFileOnlyMacOSHas() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let notMac = InMemoryHostFiles(home: macHome)
        #expect(await rig.copy(to: notMac, key: "a", kernel: nil) == .notAMac)
        #expect(await notMac.journal.isEmpty)
        #expect(await rig.copy(to: macWithoutKernel(), key: "b", kernel: nil) == .sent(2, failed: false))
    }

    @Test func aHostThatCannotSayWhatItIsWaitsForItsKernelAndThenIsCopied() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = InMemoryHostFiles(home: macHome)
        await host.setStatusFailure(TransportError.hostFeatureUnavailable(feature: "Chat"))
        #expect(await rig.copy(to: host, kernel: nil) == .unknownPlatform)
        #expect(await host.journal.isEmpty)
        #expect(!rig.shouldAttempt(kernel: nil))

        #expect(rig.shouldAttempt(kernel: darwin))
        #expect(await rig.copy(to: host, kernel: darwin) == .sent(2, failed: false))
    }

    @Test func aLinkThatFailsWhileAskingWhatTheHostIsIsRetriedNotSetAside() async throws {
        let rig = try rig()
        defer { rig.cleanUp() }
        let host = macWithoutKernel()
        await host.setStatusFailure(TransportError.sshUnreachable(detail: "gone"))
        let outcome = await rig.copy(to: host, kernel: nil)
        #expect(outcome.needsRetry)
        #expect(rig.shouldAttempt(kernel: nil))

        await host.setStatusFailure(nil)
        #expect(await rig.copy(to: host, kernel: nil) == .sent(2, failed: false))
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
        #expect(!rig.shouldAttempt(kernel: darwin))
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
        #expect(rig.shouldAttempt(kernel: darwin))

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
        #expect(rig.shouldAttempt(kernel: darwin))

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
        #expect(rig.shouldAttempt(kernel: darwin))
        await host.setHomeFailure(nil)
        #expect(await rig.copy(to: host, kernel: darwin) == .sent(2, failed: false))
    }
}

/// The kernel a Host's connection has reported so far, changed from the Host's side of a test.
private final class KernelBox: Sendable {
    private let held = OSAllocatedUnfairLock<String?>(initialState: nil)
    var value: String? { held.withLock { $0 } }
    func set(_ kernel: String?) { held.withLock { $0 = kernel } }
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
