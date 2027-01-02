import Foundation
import HeelerSSH
import SwiftUI
import Testing
import UIKit

@testable import Heeler

/// #280 part 2 (UI): the remote-directory browser model against a scripted
/// fake lister — home probe, enter/back, filter scoping, truncation, failure
/// presentation, cancellation, and the store pick that fills the Directory
/// field without starting.
@MainActor
@Suite("Remote directory browser")
struct RemoteDirectoryBrowserTests {
    /// Scripted fake lister: per-path listings, one scripted error, a call
    /// log, and an optional gate that holds in-flight listings open.
    @MainActor
    private final class FakeLister {
        var listings: [String: RemoteDirectoryListing] = [:]
        var error: (any Error)?
        var calls: [String] = []
        var completions = 0
        var gatedPaths: Set<String> = []
        var gateWaiters: [CheckedContinuation<Void, Never>] = []

        func list(_ path: String) async throws -> RemoteDirectoryListing {
            calls.append(path)
            if gatedPaths.contains(path) {
                await withCheckedContinuation { gateWaiters.append($0) }
            }
            completions += 1
            if let error { throw error }
            return listings[path] ?? RemoteDirectoryListing(directories: [], truncated: false)
        }

        func openGate() {
            for waiter in gateWaiters { waiter.resume() }
            gateWaiters = []
        }
    }

    private func makeBrowser(
        _ fake: FakeLister,
        home: String = "/home/you",
        initialPath: String? = nil
    ) -> RemoteDirectoryBrowser {
        RemoteDirectoryBrowser(initialPath: initialPath, resolveHome: { home }, list: fake.list)
    }

    private func waitUntil(
        _ comment: Comment, timeout: Duration = .seconds(5),
        condition: @escaping () async -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if await condition() { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await condition(), comment)
    }

    @Test func startLoadsHomeThenEnterAndBackNavigate() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(directories: ["src", "docs"], truncated: false),
            "/home/you/src": RemoteDirectoryListing(directories: ["app"], truncated: false),
        ]
        let browser = makeBrowser(fake)

        browser.start()
        try await waitUntil("home path loaded") { browser.currentPath == "/home/you" }
        #expect(browser.directories == ["src", "docs"])

        browser.enter("src")
        try await waitUntil("child path loaded") { browser.currentPath == "/home/you/src" }
        #expect(browser.directories == ["app"])

        browser.goBack()
        try await waitUntil("back returns to home") { browser.currentPath == "/home/you" }
        #expect(fake.calls == ["/home/you", "/home/you/src", "/home/you"])
    }

    @Test func filterNarrowsCurrentListingWithoutListingAgain() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(directories: ["alpha", "beta"], truncated: false),
        ]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("home path loaded") { browser.currentPath == "/home/you" }

        browser.filter = "alp"
        #expect(browser.visibleDirectories(hidingDotFolders: false) == ["alpha"])
        #expect(fake.calls == ["/home/you"])

        browser.filter = ""
        #expect(browser.visibleDirectories(hidingDotFolders: false) == ["alpha", "beta"])
    }

    @Test func hidingDotFoldersLeavesThemOutBeforeTheFilterApplies() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(
                directories: [".config", ".repos-cache", "repos", "notes.d"], truncated: false),
        ]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("home path loaded") { browser.currentPath == "/home/you" }

        #expect(browser.visibleDirectories(hidingDotFolders: true) == ["repos", "notes.d"])
        #expect(browser.visibleDirectories(hidingDotFolders: false)
            == [".config", ".repos-cache", "repos", "notes.d"])

        browser.filter = "repos"
        #expect(browser.visibleDirectories(hidingDotFolders: true) == ["repos"])
        #expect(browser.visibleDirectories(hidingDotFolders: false) == [".repos-cache", "repos"])

        browser.filter = ".con"
        #expect(browser.visibleDirectories(hidingDotFolders: true).isEmpty)
        #expect(browser.visibleDirectories(hidingDotFolders: false) == [".config"])
        #expect(fake.calls == ["/home/you"])
    }

    @Test func windowsHomeSupportsEnteringAndReturningToTheDriveRoot() async throws {
        let fake = FakeLister()
        fake.listings = [
            #"C:\Users\dev"#: RemoteDirectoryListing(directories: ["src"], truncated: false),
            #"C:\Users\dev\src"#: RemoteDirectoryListing(directories: [], truncated: false),
        ]
        let browser = makeBrowser(fake, home: #"C:\Users\dev"#)
        browser.start()
        try await waitUntil("Windows home loaded") { browser.currentPath == #"C:\Users\dev"# }
        browser.enter("src")
        try await waitUntil("Windows child loaded") { browser.currentPath == #"C:\Users\dev\src"# }
        #expect(browser.currentFolderName == "src")
        browser.goBack()
        try await waitUntil("Windows home restored") { browser.currentPath == #"C:\Users\dev"# }
        browser.goBack()
        try await waitUntil("Windows parent loaded") { browser.currentPath == #"C:\Users"# }
        browser.goBack()
        try await waitUntil("Windows drive root loaded") { browser.currentPath == #"C:\"# }
        #expect(browser.currentFolderName == #"C:\"#)
        #expect(!browser.canGoBack)
        #expect(fake.calls == [#"C:\Users\dev"#, #"C:\Users\dev\src"#,
            #"C:\Users\dev"#, #"C:\Users"#, #"C:\"#])
    }

    @Test func successfulNavigationClearsThePreviousFoldersFilter() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(directories: ["src"], truncated: false),
            "/home/you/src": RemoteDirectoryListing(directories: ["app"], truncated: false),
        ]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("home loaded") { browser.currentPath == "/home/you" }
        browser.filter = "src"
        browser.enter("src")
        try await waitUntil("child loaded") { browser.currentPath == "/home/you/src" }
        #expect(browser.filter.isEmpty)
        #expect(browser.visibleDirectories(hidingDotFolders: false) == ["app"])
        browser.filter = "app"
        browser.goBack()
        try await waitUntil("parent loaded") { browser.currentPath == "/home/you" }
        #expect(browser.filter.isEmpty)
        #expect(browser.visibleDirectories(hidingDotFolders: false) == ["src"])
    }

    @Test func retryReopensTheFailedChildAndKeepsFilterUntilSuccess() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(directories: ["src"], truncated: false),
            "/home/you/src": RemoteDirectoryListing(directories: ["app"], truncated: false),
        ]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("home loaded") { browser.currentPath == "/home/you" }
        browser.filter = "src"
        fake.error = TransportError.invalidDirectoryPath(path: "/home/you/src")
        browser.enter("src")
        try await waitUntil("error displayed") { browser.errorMessage != nil }
        #expect(browser.currentPath == "/home/you")
        #expect(browser.filter == "src")
        fake.error = nil
        browser.retry()
        try await waitUntil("retry loaded child") { browser.currentPath == "/home/you/src" }
        #expect(browser.filter.isEmpty)
        #expect(browser.errorMessage == nil)
        #expect(fake.calls == ["/home/you", "/home/you/src", "/home/you/src"])
    }

    @Test func truncationFlagTracksEachListing() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(directories: ["a"], truncated: true),
            "/home/you/a": RemoteDirectoryListing(directories: [], truncated: false),
        ]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("home path loaded") { browser.currentPath == "/home/you" }
        #expect(browser.truncated)

        browser.enter("a")
        try await waitUntil("child path loaded") { browser.currentPath == "/home/you/a" }
        #expect(!browser.truncated)
    }

    @Test func failedListingKeepsPriorPathAndError() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(directories: ["src"], truncated: false),
        ]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("home path loaded") { browser.currentPath == "/home/you" }

        let failure = TransportError.invalidDirectoryPath(path: "/home/you/missing")
        fake.error = failure
        browser.enter("missing")
        try await waitUntil("failure surfaced") { browser.errorMessage != nil }

        #expect(browser.currentPath == "/home/you")
        #expect(browser.directories == ["src"])
        #expect(browser.errorMessage == failure.presentation.message)
        #expect(!browser.isLoading)
    }

    @Test func homeProbeFailureShowsPresentationWithoutPath() async throws {
        let failure = TransportError.homeDirectoryUnresolvable(detail: "probe failed")
        let browser = RemoteDirectoryBrowser(
            resolveHome: { throw failure }, list: FakeLister().list)
        browser.start()
        try await waitUntil("home failure surfaced") { browser.errorMessage != nil }

        #expect(browser.currentPath == nil)
        #expect(browser.directories == [])
        #expect(browser.errorMessage == failure.presentation.message)
    }

    @Test func cancelDropsInFlightListing() async throws {
        let fake = FakeLister()
        fake.gatedPaths = ["/home/you"]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("listing started") { !fake.calls.isEmpty }

        browser.cancel()
        fake.openGate()
        try await waitUntil("stale load settled") { fake.completions == 1 }

        #expect(!browser.isLoading)
        #expect(browser.currentPath == nil)
        #expect(browser.errorMessage == nil)
    }

    @Test func aListingThatFollowsLinksKeepsLinksToDirectories() async throws {
        let files = VirtualHostFiles(home: "/home/you")
        await files.makeDirectory("/home/you/.claude")
        await files.write("{}", at: "/home/you/.claude/.claude.json")
        await files.write("notes", at: "/home/you/notes.txt")
        await files.makeDirectory("/Volumes/T7/.claude")
        await files.symlink("/home/you/claude-shared", to: "/Volumes/T7/.claude")
        await files.symlink("/home/you/claude-relative", to: ".claude")
        await files.symlink("/home/you/broken", to: "/home/you/gone")
        await files.symlink("/home/you/notes-link", to: "notes.txt")
        let transport = ScriptedTransport()
        await transport.scriptChat(
            files: files.hostFiles(), agent: Agent(.fixture(paneID: "w1:p1", status: .idle)))

        let listing = try await RemoteDirectoryListing.followingLinks(at: "/home/you", over: transport)

        #expect(listing.directories == [".claude", "claude-relative", "claude-shared"])
        #expect(listing.symbolicLinks == ["claude-relative", "claude-shared"])
        #expect(!listing.truncated)
        await #expect(throws: TransportError.invalidDirectoryPath(path: "/home/you/absent")) {
            _ = try await RemoteDirectoryListing.followingLinks(at: "/home/you/absent", over: transport)
        }
    }

    @Test func linksStayMarkedAndARefusalClearsOnAnotherFolder() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(
                directories: [".claude", "claude-shared"], truncated: false, symbolicLinks: ["claude-shared"]),
            "/home/you/.claude": RemoteDirectoryListing(directories: ["projects"], truncated: false),
        ]
        let browser = makeBrowser(fake)
        browser.start()
        try await waitUntil("home loaded") { browser.currentPath == "/home/you" }
        #expect(browser.isSymbolicLink("claude-shared"))
        #expect(!browser.isSymbolicLink(".claude"))

        browser.refusal = "This directory is already an Account."
        browser.retry()
        try await waitUntil("home listed again") { fake.calls.count == 2 && !browser.isLoading }
        #expect(browser.refusal == "This directory is already an Account.")

        browser.enter(".claude")
        try await waitUntil("child loaded") { browser.currentPath == "/home/you/.claude" }
        #expect(browser.refusal == nil)
        #expect(browser.symbolicLinks.isEmpty)
    }

    @Test func pathHelpersHandleRootAndNonAbsolutePaths() {
        #expect(RemoteDirectoryBrowser.childPath("/", name: "x") == "/x")
        #expect(RemoteDirectoryBrowser.childPath("/home/you", name: "src") == "/home/you/src")
        #expect(RemoteDirectoryBrowser.parentPath(of: "/home/you/src") == "/home/you")
        #expect(RemoteDirectoryBrowser.parentPath(of: "/") == nil)
        #expect(RemoteDirectoryBrowser.parentPath(of: "relative") == nil)
        #expect(RemoteDirectoryBrowser.parentPath(of: "") == nil)

        let browser = makeBrowser(FakeLister())
        #expect(!browser.canGoBack)
    }

    /// Counts submits, so the browse assertion can prove nothing was started.
    @MainActor
    private final class StartCounter {
        var count = 0
    }

    @Test func startLoadsInitialPathWithoutProbingHome() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you/Documents/Heeler": RemoteDirectoryListing(directories: ["Sources"], truncated: false),
            "/home/you/Documents": RemoteDirectoryListing(directories: ["Heeler"], truncated: false),
        ]
        var homeProbes = 0
        let browser = RemoteDirectoryBrowser(
            initialPath: "/home/you/Documents/Heeler",
            resolveHome: {
                homeProbes += 1
                return "/home/you"
            },
            list: fake.list)

        browser.start()
        try await waitUntil("initial path loaded") { browser.currentPath == "/home/you/Documents/Heeler" }
        #expect(homeProbes == 0)
        #expect(browser.directories == ["Sources"])

        browser.goBack()
        try await waitUntil("parent path loaded") { browser.currentPath == "/home/you/Documents" }
        #expect(fake.calls == ["/home/you/Documents/Heeler", "/home/you/Documents"])
    }

    @Test func missingInitialPathFallsBackToHome() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you": RemoteDirectoryListing(directories: ["Documents"], truncated: false),
        ]
        var failedOnce = false
        let browser = RemoteDirectoryBrowser(
            initialPath: "/home/you/Documents/Deleted",
            resolveHome: { "/home/you" },
            list: { path in
                if path == "/home/you/Documents/Deleted", !failedOnce {
                    failedOnce = true
                    throw TransportError.invalidDirectoryPath(path: path)
                }
                return try await fake.list(path)
            })

        browser.start()
        try await waitUntil("fell back to home") { browser.currentPath == "/home/you" }
        #expect(browser.directories == ["Documents"])
        #expect(browser.errorMessage == nil)
        #expect(fake.calls == ["/home/you"])
    }

    @Test func unreachableInitialPathSurfacesErrorWithoutProbingHomeAndRetriesInitialPath() async throws {
        let fake = FakeLister()
        fake.listings = [
            "/home/you/Documents/Heeler": RemoteDirectoryListing(directories: ["Sources"], truncated: false),
        ]
        fake.error = TransportError.timedOut
        var homeProbes = 0
        let browser = RemoteDirectoryBrowser(
            initialPath: "/home/you/Documents/Heeler",
            resolveHome: {
                homeProbes += 1
                return "/home/you"
            },
            list: fake.list)

        browser.start()
        try await waitUntil("timeout surfaced") { browser.errorMessage != nil }
        #expect(homeProbes == 0)
        #expect(browser.currentPath == nil)

        fake.error = nil
        browser.retry()
        try await waitUntil("retry loaded initial path") { browser.currentPath == "/home/you/Documents/Heeler" }
        #expect(homeProbes == 0)
        #expect(fake.calls == ["/home/you/Documents/Heeler", "/home/you/Documents/Heeler"])
    }

    @Test func browsedDirectoryFillsTheFieldWithoutStarting() async throws {
        let starts = StartCounter()
        let suite = "browser-test-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = StartAgentStore(
            hosts: [Host.fixture()], workspaces: { _ in [] },
            existingAgentNames: { _ in [] },
            discoverAgentKinds: { _ in [.claude] },
            remoteHome: { _ in "/home/you" },
            start: { _, _, _ in
                starts.count += 1
                return Agent(.fixture(paneID: "w1:pnew", status: .working))
            },
            awaitAgentVisible: { _ in },
            recents: RecentLaunchStore(defaults: defaults))

        store.applyBrowsedDirectory("/home/you/src/app")

        #expect(store.newWorkspaceDirectory == "/home/you/src/app")
        #expect(store.launchTarget == .newWorkspace)
        #expect(starts.count == 0)
    }

    @Test func followingLinksHonorsOneHundredLinkCapAndReportsTruncated() async throws {
        actor StatCounter {
            var count = 0
            func bump() { count += 1 }
        }
        var entries: [RemoteFileEntry] = [
            RemoteFileEntry(name: "real-a", status: RemoteFileStatus(kind: .directory, size: nil)),
            RemoteFileEntry(name: "real-b", status: RemoteFileStatus(kind: .directory, size: nil)),
        ]
        for idx in 0..<105 {
            entries.append(RemoteFileEntry(
                name: String(format: "link-%03d", idx),
                status: RemoteFileStatus(kind: .symlink, size: nil)))
        }
        let snapshotEntries = entries
        let counter = StatCounter()
        let listing = try await RemoteDirectoryListing.followingLinks(
            at: "/var/empty",
            listEntries: { @Sendable _ in RemoteFileListing(entries: snapshotEntries) },
            fileStatus: { @Sendable _ in
                await counter.bump()
                return RemoteFileStatus(kind: .directory, size: nil)
            })

        let statCalls = await counter.count
        #expect(statCalls == RemoteDirectoryListing.maximumFollowedLinks)
        #expect(listing.truncated)
        #expect(listing.directories.contains("real-a"))
        #expect(listing.directories.contains("real-b"))
        #expect(listing.symbolicLinks.count == RemoteDirectoryListing.maximumFollowedLinks)
        #expect(listing.directories.count == 2 + RemoteDirectoryListing.maximumFollowedLinks)
    }

    @Test func followingLinksSkipsCyclesAndUnfollowableErrorsWhilePropagatingFatalErrors() async throws {
        enum FakeLinkError: Error, Equatable, Sendable {
            case loop
            case connectionDropped
        }
        let entries = [
            RemoteFileEntry(name: "good-dir", status: RemoteFileStatus(kind: .directory, size: nil)),
            RemoteFileEntry(name: "linked-dir", status: RemoteFileStatus(kind: .symlink, size: nil)),
            RemoteFileEntry(name: "self-loop", status: RemoteFileStatus(kind: .symlink, size: nil)),
            RemoteFileEntry(name: "broken", status: RemoteFileStatus(kind: .symlink, size: nil)),
        ]
        let listing = try await RemoteDirectoryListing.followingLinks(
            at: "/var/empty",
            listEntries: { @Sendable _ in RemoteFileListing(entries: entries) },
            fileStatus: { @Sendable path in
                if path.hasSuffix("/self-loop") { throw FakeLinkError.loop }
                if path.hasSuffix("/broken") { return nil }
                return RemoteFileStatus(kind: .directory, size: nil)
            },
            isFatalLinkError: { @Sendable error in (error as? FakeLinkError) == .connectionDropped })

        #expect(listing.directories == ["good-dir", "linked-dir"])
        #expect(listing.symbolicLinks == ["linked-dir"])
        #expect(!listing.truncated)

        await #expect(throws: FakeLinkError.connectionDropped) {
            _ = try await RemoteDirectoryListing.followingLinks(
                at: "/var/empty",
                listEntries: { @Sendable _ in RemoteFileListing(entries: [entries[1]]) },
                fileStatus: { @Sendable _ in throw FakeLinkError.connectionDropped },
                isFatalLinkError: { @Sendable error in (error as? FakeLinkError) == .connectionDropped })
        }
    }

    @Test func followingLinksSupportsWindowsSFTPDrivePath() async throws {
        actor PathLog {
            var paths: [String] = []
            func append(_ path: String) { paths.append(path) }
        }
        let entries = [
            RemoteFileEntry(name: "repo", status: RemoteFileStatus(kind: .directory, size: nil)),
            RemoteFileEntry(name: "repo-link", status: RemoteFileStatus(kind: .symlink, size: nil)),
        ]
        let log = PathLog()
        let resolved = RemoteFilePath.windowsForSFTP(#"C:\Work"#)
        let listing = try await RemoteDirectoryListing.followingLinks(
            at: resolved,
            listEntries: { @Sendable _ in RemoteFileListing(entries: entries) },
            fileStatus: { @Sendable path in
                await log.append(path)
                return RemoteFileStatus(kind: .directory, size: nil)
            })

        let queriedPaths = await log.paths
        #expect(resolved == "/C:/Work")
        #expect(queriedPaths == ["/C:/Work/repo-link"])
        #expect(listing.directories == ["repo", "repo-link"])
        #expect(listing.symbolicLinks == ["repo-link"])
    }

    @Test func productionFatalDirectoryLinkPredicateRetiresChannelErrorsAndSkipsFileErrors() async throws {
        #expect(HeelerSSHTransport.isFatalDirectoryLinkError(SSHError.timedOut))
        #expect(HeelerSSHTransport.isFatalDirectoryLinkError(AsyncDeadlineError.timedOut))
        #expect(HeelerSSHTransport.isFatalDirectoryLinkError(SSHError.cancelled))
        #expect(HeelerSSHTransport.isFatalDirectoryLinkError(SSHError.sftpUnavailable))
        #expect(HeelerSSHTransport.isFatalDirectoryLinkError(SSHError.connectionInvalidated))
        #expect(HeelerSSHTransport.isFatalDirectoryLinkError(CancellationError()))
        for status: UInt64 in [4, 5, 6, 7, 9] {
            #expect(HeelerSSHTransport.isFatalDirectoryLinkError(SSHError.sftpFailure(status: status)))
        }
        for status: UInt64 in [2, 3] {
            #expect(!HeelerSSHTransport.isFatalDirectoryLinkError(SSHError.sftpFailure(status: status)))
        }

        let entries = [
            RemoteFileEntry(name: "linked", status: RemoteFileStatus(kind: .symlink, size: nil)),
        ]
        for fatalError in [SSHError.timedOut, SSHError.sftpFailure(status: 5), SSHError.sftpFailure(status: 7)] {
            await #expect(throws: fatalError) {
                _ = try await RemoteDirectoryListing.followingLinks(
                    at: "/var/empty",
                    listEntries: { @Sendable _ in RemoteFileListing(entries: entries) },
                    fileStatus: { @Sendable _ in throw fatalError },
                    isFatalLinkError: HeelerSSHTransport.isFatalDirectoryLinkError)
            }
        }
    }

    @Test func followingLinksRejectsUnsafeEntryNames() async throws {
        actor PathLog {
            var paths: [String] = []
            func append(_ path: String) { paths.append(path) }
        }
        let entries = [
            RemoteFileEntry(name: "", status: RemoteFileStatus(kind: .directory, size: nil)),
            RemoteFileEntry(name: ".", status: RemoteFileStatus(kind: .directory, size: nil)),
            RemoteFileEntry(name: "..", status: RemoteFileStatus(kind: .directory, size: nil)),
            RemoteFileEntry(name: "../escape", status: RemoteFileStatus(kind: .symlink, size: nil)),
            RemoteFileEntry(name: "win\\escape", status: RemoteFileStatus(kind: .symlink, size: nil)),
            RemoteFileEntry(name: "ctrl\nname", status: RemoteFileStatus(kind: .symlink, size: nil)),
            RemoteFileEntry(name: "safe-link", status: RemoteFileStatus(kind: .symlink, size: nil)),
        ]
        let log = PathLog()
        let listing = try await RemoteDirectoryListing.followingLinks(
            at: "/var/empty",
            listEntries: { @Sendable _ in RemoteFileListing(entries: entries) },
            fileStatus: { @Sendable path in
                await log.append(path)
                return RemoteFileStatus(kind: .directory, size: nil)
            })

        #expect(listing.directories == ["safe-link"])
        #expect(listing.symbolicLinks == ["safe-link"])
        #expect(await log.paths == ["/var/empty/safe-link"])
    }
}
